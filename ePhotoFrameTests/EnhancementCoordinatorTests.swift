import CryptoKit
import XCTest
@testable import ePhotoFrame

@MainActor
final class EnhancementCoordinatorTests: XCTestCase {
    private var tempDir: URL!
    private var storage: PhotoStorage!
    private var libraryStore: LibraryStore!
    private var keyStore: InMemoryAPIKeyStore!
    private var routeStore: InMemoryGeminiEndpointStore!
    private var session: URLSession!
    private var client: GeminiImageClient!

    override func setUp() async throws {
        MockURLProtocol.reset()
        tempDir = try TestFixtures.makeTemporaryDirectory(prefix: "EnhancementCoordinatorTests")
        storage = PhotoStorage(baseDirectory: tempDir)
        libraryStore = LibraryStore(storage: storage)
        keyStore = InMemoryAPIKeyStore(initialKey: "AIza-TEST-KEY")
        routeStore = InMemoryGeminiEndpointStore()
        session = MockURLProtocol.makeSession()
        client = GeminiImageClient(session: session)
    }

    override func tearDown() async throws {
        MockURLProtocol.reset()
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testSkipPoseWhenNoPersonAndSkipAllMakesZeroAPICalls() async throws {
        // 4:3 相片，又無人像
        let fourByThree = TestFixtures.makeImageData(width: 400, height: 300, color: .blue)
        let added = try libraryStore.add(imageDataList: [fourByThree])
        let photoID = added[0].id

        // 先關閉畫質修復；擴圖因已 4:3 略過；修姿因無人像略過 -> 全部略過，唔發任何 API 請求
        libraryStore.setOption(photo: photoID, option: .quality, value: false)

        let detector = StubPersonDetector(containsPerson: false)
        let planner = EnhancementPlanner(personDetector: detector)
        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: planner,
            client: client
        )

        MockURLProtocol.setHandler { _, _ in
            XCTFail("All options skipped; API should not be called")
            throw URLError(.badURL)
        }

        let outcome = try await coordinator.enhance(photoID: photoID, approvedRoute: nil)
        XCTAssertEqual(outcome, .usedOriginal(reasons: [.alreadyFourByThree, .noPersonDetected]))
        XCTAssertEqual(MockURLProtocol.requests().count, 0)
        XCTAssertEqual(detector.callCount, 1)
    }

    func testMasterDisabledUsesOriginalDirectly() async throws {
        let wide = TestFixtures.makeImageData(width: 400, height: 225, color: .green)
        let added = try libraryStore.add(imageDataList: [wide])
        libraryStore.setMaster(false)

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: true)),
            client: client
        )

        let outcome = try await coordinator.enhance(photoID: added[0].id, approvedRoute: nil)
        XCTAssertEqual(outcome, .usedOriginal(reasons: [.masterDisabled]))
        XCTAssertEqual(MockURLProtocol.requests().count, 0)
    }

    func testConsentRequiredBeforeUploadAndFingerprintDeduplicationPreventsDoubleBilling() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .orange)
        let added = try libraryStore.add(imageDataList: [wide])
        let photoID = added[0].id

        let detector = StubPersonDetector(containsPerson: false)
        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: detector),
            client: client
        )

        let processedImage = TestFixtures.makeImageData(width: 640, height: 480, color: .yellow)
        let responseJSON: [String: Any] = [
            "steps": [[
                "type": "model_output",
                "content": [[
                    "type": "image",
                    "mime_type": "image/jpeg",
                    "data": processedImage.base64EncodedString()
                ]]
            ]]
        ]
        let responseData = try JSONSerialization.data(withJSONObject: responseJSON)
        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, responseData)
        }

        // 未同意上傳前不得呼叫 API
        do {
            _ = try await coordinator.enhance(photoID: photoID, approvedRoute: nil)
            XCTFail("Expected consentRequired")
        } catch let error as AIError {
            XCTAssertEqual(error, .consentRequired)
        }
        XCTAssertEqual(MockURLProtocol.requests().count, 0)

        // 同意後呼叫 1 次 API
        let firstOutcome = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        guard case .enhanced(let filename1, let fp1) = firstOutcome else {
            return XCTFail("Expected .enhanced")
        }
        XCTAssertEqual(MockURLProtocol.requests().count, 1)

        // 確認 Prompt 無包含「自然修姿」（因無人）但包含畫質修復及智能擴圖
        let reqBody = try XCTUnwrap(MockURLProtocol.requests().first?.bodyData)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: reqBody) as? [String: Any])
        let input = try XCTUnwrap(json["input"] as? [[String: Any]])
        let prompt = try XCTUnwrap(input.first?["text"] as? String)
        XCTAssertTrue(prompt.contains("畫質修復"))
        XCTAssertTrue(prompt.contains("智能擴圖"))
        XCTAssertFalse(prompt.contains("自然修姿"))

        // 再次觸發同一張相相同設定：應重用指紋快取，唔重複呼叫 API
        let secondOutcome = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        XCTAssertEqual(secondOutcome, .reusedCached(processedFilename: filename1, fingerprint: fp1))
        XCTAssertEqual(MockURLProtocol.requests().count, 1)

        // 關閉擴圖後指紋改變，應再次呼叫 API
        libraryStore.setOption(photo: photoID, option: .expand, value: false)
        let thirdOutcome = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        guard case .enhanced(let filename2, let fp2) = thirdOutcome else {
            return XCTFail("Expected .enhanced after option change")
        }
        XCTAssertNotEqual(fp1, fp2)
        XCTAssertNotEqual(filename1, filename2)
        XCTAssertEqual(MockURLProtocol.requests().count, 2)
    }

    func testSingleInFlightRequestPerPhotoAndCancellation() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .systemTeal)
        let added = try libraryStore.add(imageDataList: [wide])
        let photoID = added[0].id

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: true)),
            client: client
        )

        let processedImage = TestFixtures.makeImageData(width: 640, height: 480, color: .cyan)
        let responseJSON: [String: Any] = [
            "steps": [[
                "type": "model_output",
                "content": [[
                    "type": "image",
                    "mime_type": "image/jpeg",
                    "data": processedImage.base64EncodedString()
                ]]
            ]]
        ]
        let responseData = try JSONSerialization.data(withJSONObject: responseJSON)
        MockURLProtocol.setHandler(delayNanoseconds: 150_000_000) { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, responseData)
        }

        // 同時觸發兩個請求同一張相，實際只應發送 1 次網路請求
        async let first = coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        async let second = coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        let (r1, r2) = try await (first, second)
        XCTAssertEqual(r1, r2)
        XCTAssertEqual(MockURLProtocol.requests().count, 1)

        // 更改設定觸發新請求並取消
        libraryStore.setOption(photo: photoID, option: .quality, value: false)
        MockURLProtocol.setHandler(delayNanoseconds: 500_000_000) { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, responseData)
        }

        let cancelTask = Task {
            try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        coordinator.cancel(photoID: photoID)

        do {
            _ = try await cancelTask.value
            XCTFail("Expected cancellation error")
        } catch let error as AIError {
            XCTAssertEqual(error, .cancelled)
        }
    }

    private func makeSuccessResponseData(color: UIColor) throws -> Data {
        let processedImage = TestFixtures.makeImageData(width: 640, height: 480, color: color)
        let responseJSON: [String: Any] = [
            "steps": [[
                "type": "model_output",
                "content": [[
                    "type": "image",
                    "mime_type": "image/jpeg",
                    "data": processedImage.base64EncodedString()
                ]]
            ]]
        ]
        return try JSONSerialization.data(withJSONObject: responseJSON)
    }

    func testOptionChangeWhileInFlightReplansWithNewOptions() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .orange)
        let added = try libraryStore.add(imageDataList: [wide])
        let photoID = added[0].id

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: true)),
            client: client
        )

        let responseData = try makeSuccessResponseData(color: .yellow)
        MockURLProtocol.setHandler(delayNanoseconds: 300_000_000) { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, responseData)
        }

        let firstTask = Task {
            try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        }
        try await Task.sleep(nanoseconds: 50_000_000)

        libraryStore.setOption(photo: photoID, option: .quality, value: false)
        let secondTask = Task {
            try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        }

        do {
            _ = try await firstTask.value
            XCTFail("Expected first in-flight request to be cancelled after option change")
        } catch let error as AIError {
            XCTAssertEqual(error, .cancelled)
        }

        // 舊 entry 被取代退出後，新 entry 仍在進行中，photoID 應保持處理中狀態
        XCTAssertTrue(coordinator.isProcessing(photoID: photoID))

        let secondOutcome = try await secondTask.value
        let expectedFingerprint = EnhancementCoordinator.makeFingerprint(
            originalData: wide,
            effectiveOptions: EnhancementOptions(quality: false, expand: true, pose: true)
        )
        guard case .enhanced(_, let secondFingerprint) = secondOutcome else {
            return XCTFail("Expected .enhanced for replanned request")
        }
        XCTAssertEqual(secondFingerprint, expectedFingerprint)

        let lastBody = try XCTUnwrap(MockURLProtocol.requests().last?.bodyData)
        let lastJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: lastBody) as? [String: Any])
        let lastInput = try XCTUnwrap(lastJSON["input"] as? [[String: Any]])
        let lastPrompt = try XCTUnwrap(lastInput.first?["text"] as? String)
        XCTAssertFalse(lastPrompt.contains("畫質修復"))
        XCTAssertTrue(lastPrompt.contains("智能擴圖"))
        XCTAssertTrue(lastPrompt.contains("自然修姿"))

        let storedPhoto = try XCTUnwrap(libraryStore.photos.first(where: { $0.id == photoID }))
        XCTAssertEqual(storedPhoto.processedFingerprint, secondFingerprint)
        XCTAssertFalse(coordinator.isProcessing(photoID: photoID))
    }

    func testConsentChangeWhileInFlightStartsNewRequest() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .purple)
        let added = try libraryStore.add(imageDataList: [wide])
        let photoID = added[0].id

        let detector = GatedPersonDetector()
        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: detector),
            client: client
        )

        let responseData = try makeSuccessResponseData(color: .magenta)
        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, responseData)
        }

        let firstTask = Task {
            try await coordinator.enhance(photoID: photoID, approvedRoute: nil)
        }
        await detector.waitUntilFirstCallStarted()

        // 在確定 firstTask 停於 planner 後安排釋放，避免在未修復前共用 task 時永久等待
        let releaseTask = Task {
            try? await Task.sleep(nanoseconds: 50_000_000)
            await detector.releaseFirstCall()
        }

        let secondOutcome = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        _ = await releaseTask.value

        let expectedFingerprint = EnhancementCoordinator.makeFingerprint(
            originalData: wide,
            effectiveOptions: EnhancementOptions(quality: true, expand: true, pose: true)
        )
        guard case .enhanced(_, let secondFingerprint) = secondOutcome else {
            return XCTFail("Expected .enhanced for request with consentGranted = true")
        }
        XCTAssertEqual(secondFingerprint, expectedFingerprint)
        XCTAssertEqual(MockURLProtocol.requests().count, 1)

        do {
            _ = try await firstTask.value
            XCTFail("Expected initial unconsented request to be cancelled")
        } catch let error as AIError {
            XCTAssertEqual(error, .cancelled)
        }

        XCTAssertFalse(coordinator.isProcessing(photoID: photoID))
    }

    func testCancelledTaskAfterSaveProcessedDoesNotAttachResult() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .brown)
        let hookStorage = SaveProcessedHookStorage(wrapping: storage)
        let localStore = LibraryStore(storage: hookStorage)
        let added = try localStore.add(imageDataList: [wide])
        let photoID = added[0].id

        let coordinator = EnhancementCoordinator(
            libraryStore: localStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: true)),
            client: client
        )

        let responseData = try makeSuccessResponseData(color: .gray)
        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, responseData)
        }

        hookStorage.onSaveProcessed = {
            MainActor.assumeIsolated {
                coordinator.cancel(photoID: photoID)
            }
        }

        do {
            _ = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
            XCTFail("Expected AIError.cancelled when cancelled before MainActor attachProcessedResult")
        } catch let error as AIError {
            XCTAssertEqual(error, .cancelled)
        }

        let storedPhoto = try XCTUnwrap(localStore.photos.first(where: { $0.id == photoID }))
        XCTAssertNil(storedPhoto.processedFilename)
        XCTAssertNil(storedPhoto.processedFingerprint)
        XCTAssertFalse(coordinator.isProcessing(photoID: photoID))
    }

    func testChangingPoseStyleCombinationInvalidatesCacheWhileOrderDifferencesReuseCache() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .systemIndigo)
        let added = try libraryStore.add(imageDataList: [wide])
        let photoID = added[0].id
        libraryStore.setPose(photo: photoID, enabled: true, styles: [.posture, .slim])

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: true)),
            client: client
        )

        let responseData = try makeSuccessResponseData(color: .systemMint)
        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, responseData)
        }

        let first = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        guard case .enhanced(let filename1, let fp1) = first else {
            return XCTFail("Expected .enhanced for initial pose style set")
        }
        XCTAssertEqual(MockURLProtocol.requests().count, 1)

        // 相同組合不同次序：應重用快取，不重送 API
        libraryStore.setPose(photo: photoID, enabled: true, styles: [.slim, .posture])
        let sameOrderless = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        XCTAssertEqual(sameOrderless, .reusedCached(processedFilename: filename1, fingerprint: fp1))
        XCTAssertEqual(MockURLProtocol.requests().count, 1)

        // 切換組合後不得誤重用快取，需發出新請求並更新 prompt
        libraryStore.setPose(photo: photoID, enabled: true, styles: [.posture, .sculpt])
        let second = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        guard case .enhanced(_, let fp2) = second else {
            return XCTFail("Expected .enhanced when pose style combination changed")
        }
        XCTAssertNotEqual(fp1, fp2)
        XCTAssertEqual(MockURLProtocol.requests().count, 2)

        let lastBody = try XCTUnwrap(MockURLProtocol.requests().last?.bodyData)
        let lastJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: lastBody) as? [String: Any])
        let lastInput = try XCTUnwrap(lastJSON["input"] as? [[String: Any]])
        let lastPrompt = try XCTUnwrap(lastInput.first?["text"] as? String)
        XCTAssertTrue(lastPrompt.contains("矯正體姿"))
        XCTAssertTrue(lastPrompt.contains("明顯修身"))
        XCTAssertFalse(lastPrompt.contains("保持原有身形"))
    }

    func testSkippedPoseStillHitsNonPoseCacheWithZeroAPICalls() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .systemBrown)
        let added = try libraryStore.add(imageDataList: [wide])
        let photoID = added[0].id
        libraryStore.setOption(photo: photoID, option: .pose, value: false)

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: false)),
            client: client
        )

        let responseData = try makeSuccessResponseData(color: .white)
        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, responseData)
        }

        // 先產生非修姿快取（q=1,e=1,p=0）
        let first = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        guard case .enhanced(let cachedName, let cachedFP) = first else {
            return XCTFail("Expected .enhanced")
        }
        XCTAssertEqual(MockURLProtocol.requests().count, 1)

        // 開啟多種修姿效果，但無人像會略過修姿：指紋保持不變，仍應直接命中快取且零 API 呼叫
        libraryStore.setPose(photo: photoID, enabled: true, styles: [.slim, .sculpt, .arrange])
        let second = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        XCTAssertEqual(second, .reusedCached(processedFilename: cachedName, fingerprint: cachedFP))
        XCTAssertEqual(MockURLProtocol.requests().count, 1)
    }

    func testPoseStyleChangeWhileInFlightReplansWithNewStyles() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .systemPink)
        let added = try libraryStore.add(imageDataList: [wide])
        let photoID = added[0].id

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: true)),
            client: client
        )

        let responseData = try makeSuccessResponseData(color: .cyan)
        MockURLProtocol.setHandler(delayNanoseconds: 300_000_000) { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, responseData)
        }

        let firstTask = Task {
            try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        }
        try await Task.sleep(nanoseconds: 50_000_000)

        libraryStore.setPose(photo: photoID, enabled: true, styles: [.sculpt, .arrange])
        let secondTask = Task {
            try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        }

        do {
            _ = try await firstTask.value
            XCTFail("Expected first in-flight request to cancel after pose style change")
        } catch let error as AIError {
            XCTAssertEqual(error, .cancelled)
        }

        let secondOutcome = try await secondTask.value
        let expectedFP = EnhancementCoordinator.makeFingerprint(
            originalData: wide,
            effectiveOptions: EnhancementOptions(quality: true, expand: true, pose: true, poseStyles: [.sculpt, .arrange])
        )
        guard case .enhanced(_, let fp2) = secondOutcome else {
            return XCTFail("Expected .enhanced for replanned pose styles")
        }
        XCTAssertEqual(fp2, expectedFP)
    }

    func testLegacyShoulderOnlyCacheIsNotReusedForV2Posture() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .systemBlue)
        let added = try libraryStore.add(imageDataList: [wide])
        let photoID = added[0].id

        // 模擬舊版只有 p=1（無 ps/pv）嘅快取檔與指紋
        let imageDigest = SHA256.hash(data: wide).map { String(format: "%02x", $0) }.joined()
        let legacyRaw = "\(imageDigest)|q=1,e=1,p=1|\(GeminiImageClient.modelName)|\(GeminiImageClient.apiRevision)"
        let legacyFP = SHA256.hash(data: Data(legacyRaw.utf8)).map { String(format: "%02x", $0) }.joined()
        let legacyData = TestFixtures.makeImageData(width: 640, height: 480, color: .gray)
        let legacyFile = try storage.saveProcessed(
            data: legacyData,
            photoID: photoID,
            fingerprint: legacyFP,
            fileExtension: "jpg"
        )
        libraryStore.attachProcessedResult(photoID: photoID, processedFilename: legacyFile, fingerprint: legacyFP)

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: true)),
            client: client
        )

        let responseData = try makeSuccessResponseData(color: .green)
        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, responseData)
        }

        let outcome = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        guard case .enhanced(let newFile, let newFP) = outcome else {
            return XCTFail("Expected .enhanced rather than reusing legacy v1 shoulder-only cache")
        }
        XCTAssertNotEqual(newFP, legacyFP)
        XCTAssertNotEqual(newFile, legacyFile)
        XCTAssertEqual(MockURLProtocol.requests().count, 1)
    }

    func testLongLivedCoordinatorSwitchesRouteDynamicallyBetweenRequests() async throws {
        let img1 = TestFixtures.makeImageData(width: 640, height: 360, color: .orange)
        let img2 = TestFixtures.makeImageData(width: 640, height: 360, color: .blue)
        let img3 = TestFixtures.makeImageData(width: 640, height: 360, color: .purple)
        let added = try libraryStore.add(imageDataList: [img1, img2, img3])

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: false)),
            client: client
        )

        let responseData = try makeSuccessResponseData(color: .yellow)
        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, responseData)
        }

        // 1. 預設直連
        _ = try await coordinator.enhance(photoID: added[0].id, approvedRoute: .direct)
        XCTAssertEqual(
            MockURLProtocol.requests().last?.request.url?.absoluteString,
            "https://generativelanguage.googleapis.com/v1beta/interactions"
        )

        // 2. 不重建 coordinator，於 store 中途切換自訂代理，下次請求即時生效
        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid/gateway")
        let customRoute = GeminiRoute.custom(customBase)
        try routeStore.saveCustom(customBase)

        _ = try await coordinator.enhance(photoID: added[1].id, approvedRoute: customRoute)
        XCTAssertEqual(
            MockURLProtocol.requests().last?.request.url?.absoluteString,
            "https://proxy.example.invalid/gateway/v1beta/interactions"
        )

        // 3. 切回直連
        try routeStore.selectDirect()
        _ = try await coordinator.enhance(photoID: added[2].id, approvedRoute: .direct)
        XCTAssertEqual(
            MockURLProtocol.requests().last?.request.url?.absoluteString,
            "https://generativelanguage.googleapis.com/v1beta/interactions"
        )
        XCTAssertEqual(MockURLProtocol.requests().count, 3)
    }

    func testChangedProxyRequiresFreshConsentBeforeCallingClient() async throws {
        let photo = try libraryStore.add(imageDataList: [TestFixtures.makeImageData(width: 64, height: 36)])[0]
        let approved = try GeminiEndpoint.normalizeCustomBase("https://first.invalid")
        try routeStore.saveCustom(approved)
        let spy = UnapprovedClient()
        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore, apiKeyStore: keyStore, routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: false)), client: spy
        )
        try routeStore.saveCustom(try GeminiEndpoint.normalizeCustomBase("https://second.invalid"))
        do {
            _ = try await coordinator.enhance(photoID: photo.id, approvedRoute: .custom(approved))
            XCTFail("Expected consentRequired")
        } catch let error as AIError {
            XCTAssertEqual(error, .consentRequired)
        }
        let calls = await spy.calls
        XCTAssertEqual(calls, 0)
    }

    private actor UnapprovedClient: ImageEnhancingClient {
        private(set) var calls = 0

        func enhanceImage(
            imageData: Data, mimeType: String, prompt: String, expandToFourByThree: Bool,
            apiKey: String, route: GeminiRoute
        ) async throws -> EnhancedImageResult {
            calls += 1
            throw AIError.invalidResponse
        }
    }

    func testMismatchedApprovedRouteMakesZeroRequestsAndRequiresConsent() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .red)
        let added = try libraryStore.add(imageDataList: [wide])
        let photoID = added[0].id

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: false)),
            client: client
        )

        MockURLProtocol.setHandler { _, _ in
            XCTFail("Mismatched route must not send network requests")
            throw URLError(.badURL)
        }

        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let customRoute = GeminiRoute.custom(customBase)

        // Store 為直連，傳入自訂同意 -> consentRequired 且 0 請求
        do {
            _ = try await coordinator.enhance(photoID: photoID, approvedRoute: customRoute)
            XCTFail("Expected AIError.consentRequired")
        } catch let error as AIError {
            XCTAssertEqual(error, .consentRequired)
        }
        XCTAssertEqual(MockURLProtocol.requests().count, 0)

        // Store 改為自訂，傳入直連同意 -> consentRequired 且 0 請求
        try routeStore.saveCustom(customBase)
        do {
            _ = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
            XCTFail("Expected AIError.consentRequired")
        } catch let error as AIError {
            XCTAssertEqual(error, .consentRequired)
        }
        XCTAssertEqual(MockURLProtocol.requests().count, 0)
    }

    func testRouteStoreFailureMakesZeroRequestsAndThrowsRouteUnavailable() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .cyan)
        let added = try libraryStore.add(imageDataList: [wide])
        let photoID = added[0].id

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: false)),
            client: client
        )

        MockURLProtocol.setHandler { _, _ in
            XCTFail("Route store failure must not send network requests")
            throw URLError(.badURL)
        }

        routeStore.setSimulatedReadError(.corruptedData)

        // 本機檢查（approvedRoute == nil）仍只檢查是否需要同意，不發請求
        do {
            _ = try await coordinator.enhance(photoID: photoID, approvedRoute: nil)
            XCTFail("Expected AIError.consentRequired")
        } catch let error as AIError {
            XCTAssertEqual(error, .consentRequired)
        }

        // 真正需要送出時讀路線失敗 -> routeUnavailable 且 0 請求
        do {
            _ = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
            XCTFail("Expected AIError.routeUnavailable")
        } catch let error as AIError {
            XCTAssertEqual(error, .routeUnavailable)
            XCTAssertTrue(error.allowsOriginalFallback)
        }
        XCTAssertEqual(MockURLProtocol.requests().count, 0)
    }

    func testApprovedRouteChangeWhileInFlightCancelsStaleSignature() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .purple)
        let added = try libraryStore.add(imageDataList: [wide])
        let photoID = added[0].id

        let detector = GatedPersonDetector()
        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: detector),
            client: client
        )

        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let customRoute = GeminiRoute.custom(customBase)
        try routeStore.saveCustom(customBase)

        let responseData = try makeSuccessResponseData(color: .magenta)
        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, responseData)
        }

        let firstTask = Task {
            try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        }
        await detector.waitUntilFirstCallStarted()

        let releaseTask = Task {
            try? await Task.sleep(nanoseconds: 50_000_000)
            await detector.releaseFirstCall()
        }

        let secondOutcome = try await coordinator.enhance(photoID: photoID, approvedRoute: customRoute)
        _ = await releaseTask.value

        guard case .enhanced = secondOutcome else {
            return XCTFail("Expected .enhanced for custom route request")
        }
        XCTAssertEqual(MockURLProtocol.requests().count, 1)
        XCTAssertEqual(MockURLProtocol.requests().first?.request.url?.host, "proxy.example.invalid")

        do {
            _ = try await firstTask.value
            XCTFail("Expected first in-flight request with old approvedRoute to cancel")
        } catch let error as AIError {
            XCTAssertEqual(error, .cancelled)
        }
    }

    func testFailedEnhancementMakesSingleRequestWithoutCrossHostFallback() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .gray)
        let added = try libraryStore.add(imageDataList: [wide])
        let photoID = added[0].id

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: false)),
            client: client
        )

        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let customRoute = GeminiRoute.custom(customBase)
        try routeStore.saveCustom(customBase)

        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 502, httpVersion: nil, headerFields: nil)!, Data())
        }

        do {
            _ = try await coordinator.enhance(photoID: photoID, approvedRoute: customRoute)
            XCTFail("Expected server error")
        } catch let error as AIError {
            XCTAssertEqual(error, .server(status: 502, message: "GEM-UNKNOWN"))
        }

        XCTAssertEqual(MockURLProtocol.requests().map { $0.request.url?.host }, ["proxy.example.invalid"])
    }
}

private actor GatedPersonDetector: PersonDetector {
    private var callIndex = 0
    private var firstCallStarted = false
    private var firstCallReleased = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func containsPerson(in imageData: Data) async -> Bool {
        callIndex += 1
        if callIndex == 1 {
            firstCallStarted = true
            let waiters = startedWaiters
            startedWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }

            if !firstCallReleased {
                await withCheckedContinuation { continuation in
                    releaseWaiters.append(continuation)
                }
            }
        }
        return true
    }

    func waitUntilFirstCallStarted() async {
        if firstCallStarted { return }
        await withCheckedContinuation { continuation in
            startedWaiters.append(continuation)
        }
    }

    func releaseFirstCall() {
        firstCallReleased = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}

private final class SaveProcessedHookStorage: PhotoStoring, @unchecked Sendable {
    private let wrapped: PhotoStorage
    var onSaveProcessed: (@Sendable () -> Void)?

    init(wrapping wrapped: PhotoStorage) {
        self.wrapped = wrapped
    }

    var baseDirectory: URL { wrapped.baseDirectory }
    var originalsDirectory: URL { wrapped.originalsDirectory }
    var processedDirectory: URL { wrapped.processedDirectory }
    var libraryFileURL: URL { wrapped.libraryFileURL }

    func load() -> LibraryLoadResult { wrapped.load() }
    func save(_ manifest: LibraryManifest) throws { try wrapped.save(manifest) }

    func saveOriginal(data: Data, preferredExtension: String?, id: UUID) throws -> String {
        try wrapped.saveOriginal(data: data, preferredExtension: preferredExtension, id: id)
    }

    func saveProcessed(data: Data, photoID: UUID, fingerprint: String, fileExtension: String) throws -> String {
        let filename = try wrapped.saveProcessed(
            data: data,
            photoID: photoID,
            fingerprint: fingerprint,
            fileExtension: fileExtension
        )
        onSaveProcessed?()
        return filename
    }

    func loadOriginalData(filename: String) throws -> Data { try wrapped.loadOriginalData(filename: filename) }
    func loadProcessedData(filename: String) throws -> Data { try wrapped.loadProcessedData(filename: filename) }
    func originalURL(for filename: String) -> URL { wrapped.originalURL(for: filename) }
    func processedURL(for filename: String) -> URL { wrapped.processedURL(for: filename) }
    func processedFileExists(filename: String) -> Bool { wrapped.processedFileExists(filename: filename) }

    func thumbnail(for filename: String, isProcessed: Bool, maxPixelSize: Int) -> CGImage? {
        wrapped.thumbnail(for: filename, isProcessed: isProcessed, maxPixelSize: maxPixelSize)
    }

    func cleanupUnreferencedFiles(referencedOriginals: Set<String>, referencedProcessed: Set<String>) {
        wrapped.cleanupUnreferencedFiles(referencedOriginals: referencedOriginals, referencedProcessed: referencedProcessed)
    }
}
