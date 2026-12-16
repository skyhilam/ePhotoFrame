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

        // 同意後依固定次序逐步呼叫：畫質修復 -> 智能擴圖（無人像略過修姿，共 2 次請求）
        let firstOutcome = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        guard case .enhanced(let filename1, let fp1) = firstOutcome else {
            return XCTFail("Expected .enhanced")
        }
        let initialRequests = MockURLProtocol.requests()
        XCTAssertEqual(initialRequests.count, 2)

        let step1JSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(initialRequests[0].bodyData)) as? [String: Any])
        let step1Prompt = try XCTUnwrap((step1JSON["input"] as? [[String: Any]])?.first?["text"] as? String)
        XCTAssertTrue(step1Prompt.contains("畫質修復"))
        XCTAssertFalse(step1Prompt.contains("擴圖"))
        XCTAssertFalse(step1Prompt.contains("修姿"))
        XCTAssertNil((step1JSON["response_format"] as? [String: Any])?["aspect_ratio"])

        let step2JSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(initialRequests[1].bodyData)) as? [String: Any])
        let step2Prompt = try XCTUnwrap((step2JSON["input"] as? [[String: Any]])?.first?["text"] as? String)
        XCTAssertTrue(step2Prompt.contains("智能擴圖"))
        XCTAssertFalse(step2Prompt.contains("畫質"))
        XCTAssertFalse(step2Prompt.contains("修姿"))
        XCTAssertEqual((step2JSON["response_format"] as? [String: Any])?["aspect_ratio"] as? String, "4:3")

        // 再次觸發同一張相相同設定：應重用指紋快取，唔重複呼叫 API
        let secondOutcome = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        XCTAssertEqual(secondOutcome, .reusedCached(processedFilename: filename1, fingerprint: fp1))
        XCTAssertEqual(MockURLProtocol.requests().count, 2)

        // 關閉擴圖後指紋改變，只餘畫質修復 1 步，應再次呼叫 API 1 次
        libraryStore.setOption(photo: photoID, option: .expand, value: false)
        let thirdOutcome = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        guard case .enhanced(let filename2, let fp2) = thirdOutcome else {
            return XCTFail("Expected .enhanced after option change")
        }
        XCTAssertNotEqual(fp1, fp2)
        XCTAssertNotEqual(filename1, filename2)
        XCTAssertEqual(MockURLProtocol.requests().count, 3)

        let step3JSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(MockURLProtocol.requests().last?.bodyData)) as? [String: Any])
        let step3Prompt = try XCTUnwrap((step3JSON["input"] as? [[String: Any]])?.first?["text"] as? String)
        XCTAssertTrue(step3Prompt.contains("畫質修復"))
        XCTAssertFalse(step3Prompt.contains("擴圖"))
        XCTAssertFalse(step3Prompt.contains("修姿"))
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

        // 同時觸發兩個請求同一張相，實際只應跑 1 次 3 步流程（共 3 次請求而非 6 次）
        async let first = coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        async let second = coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        let (r1, r2) = try await (first, second)
        XCTAssertEqual(r1, r2)
        XCTAssertEqual(MockURLProtocol.requests().count, 3)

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

        let allRequests = MockURLProtocol.requests()
        XCTAssertGreaterThanOrEqual(allRequests.count, 2)
        let lastTwo = Array(allRequests.suffix(2))
        let expandJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(lastTwo[0].bodyData)) as? [String: Any])
        let expandPrompt = try XCTUnwrap((expandJSON["input"] as? [[String: Any]])?.first?["text"] as? String)
        XCTAssertTrue(expandPrompt.contains("智能擴圖"))
        XCTAssertFalse(expandPrompt.contains("畫質修復"))
        XCTAssertFalse(expandPrompt.contains("自然修姿"))

        let poseJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(lastTwo[1].bodyData)) as? [String: Any])
        let posePrompt = try XCTUnwrap((poseJSON["input"] as? [[String: Any]])?.first?["text"] as? String)
        XCTAssertTrue(posePrompt.contains("自然修姿"))
        XCTAssertFalse(posePrompt.contains("畫質修復"))
        XCTAssertFalse(posePrompt.contains("智能擴圖"))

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
        XCTAssertEqual(MockURLProtocol.requests().count, 3)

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
        XCTAssertEqual(MockURLProtocol.requests().count, 3)

        // 相同組合不同次序：應重用快取，不重送 API
        libraryStore.setPose(photo: photoID, enabled: true, styles: [.slim, .posture])
        let sameOrderless = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        XCTAssertEqual(sameOrderless, .reusedCached(processedFilename: filename1, fingerprint: fp1))
        XCTAssertEqual(MockURLProtocol.requests().count, 3)

        // 切換組合後不得誤重用快取，需發出新請求並更新修姿 step prompt
        libraryStore.setPose(photo: photoID, enabled: true, styles: [.posture, .sculpt])
        let second = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        guard case .enhanced(_, let fp2) = second else {
            return XCTFail("Expected .enhanced when pose style combination changed")
        }
        XCTAssertNotEqual(fp1, fp2)
        XCTAssertEqual(MockURLProtocol.requests().count, 6)

        let lastBody = try XCTUnwrap(MockURLProtocol.requests().last?.bodyData)
        let lastJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: lastBody) as? [String: Any])
        let lastInput = try XCTUnwrap(lastJSON["input"] as? [[String: Any]])
        let lastPrompt = try XCTUnwrap(lastInput.first?["text"] as? String)
        XCTAssertTrue(lastPrompt.contains("矯正體姿"))
        XCTAssertTrue(lastPrompt.contains("明顯修身"))
        XCTAssertTrue(lastPrompt.contains("保留現有畫幅"))
        XCTAssertFalse(lastPrompt.contains("保持原有身形"))
        XCTAssertFalse(lastPrompt.contains("畫質修復"))
        XCTAssertFalse(lastPrompt.contains("智能擴圖"))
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

        // 先產生非修姿快取（畫質修復 -> 智能擴圖，共 2 步）
        let first = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        guard case .enhanced(let cachedName, let cachedFP) = first else {
            return XCTFail("Expected .enhanced")
        }
        XCTAssertEqual(MockURLProtocol.requests().count, 2)

        // 開啟多種修姿效果，但無人像會略過修姿：指紋保持不變，仍應直接命中快取且零 API 呼叫
        libraryStore.setPose(photo: photoID, enabled: true, styles: [.slim, .sculpt, .arrange])
        let second = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        XCTAssertEqual(second, .reusedCached(processedFilename: cachedName, fingerprint: cachedFP))
        XCTAssertEqual(MockURLProtocol.requests().count, 2)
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
        XCTAssertEqual(MockURLProtocol.requests().count, 3)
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

        // 1. 預設直連（2 步）
        _ = try await coordinator.enhance(photoID: added[0].id, approvedRoute: .direct)
        XCTAssertEqual(
            MockURLProtocol.requests().last?.request.url?.absoluteString,
            "https://generativelanguage.googleapis.com/v1beta/interactions"
        )

        // 2. 不重建 coordinator，於 store 中途切換自訂代理，下次請求即時生效（2 步）
        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid/gateway")
        let customRoute = GeminiRoute.custom(customBase)
        try routeStore.saveCustom(customBase)

        _ = try await coordinator.enhance(photoID: added[1].id, approvedRoute: customRoute)
        XCTAssertEqual(
            MockURLProtocol.requests().last?.request.url?.absoluteString,
            "https://proxy.example.invalid/gateway/v1beta/interactions"
        )

        // 3. 切回直連（2 步）
        try routeStore.selectDirect()
        _ = try await coordinator.enhance(photoID: added[2].id, approvedRoute: .direct)
        XCTAssertEqual(
            MockURLProtocol.requests().last?.request.url?.absoluteString,
            "https://generativelanguage.googleapis.com/v1beta/interactions"
        )
        XCTAssertEqual(MockURLProtocol.requests().count, 6)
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
        XCTAssertEqual(MockURLProtocol.requests().count, 3)
        XCTAssertEqual(
            Set(MockURLProtocol.requests().map { $0.request.url?.host }),
            ["proxy.example.invalid"]
        )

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

    func testPreflightReportsSkippedNeedsRequestsWithCheckpointAndCachedWithoutNetworkCalls() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .systemTeal)
        let fourByThree = TestFixtures.makeImageData(width: 400, height: 300, color: .systemGreen)
        let photos = try libraryStore.add(imageDataList: [wide, fourByThree])
        let photoID = photos[0].id
        let skipPhotoID = photos[1].id

        libraryStore.setOption(photo: skipPhotoID, option: .quality, value: false)

        let step1Output = TestFixtures.makeImageData(width: 640, height: 360, color: .yellow, format: .png)
        let step2Output = TestFixtures.makeImageData(width: 640, height: 480, color: .cyan, format: .jpeg)
        let step3Output = TestFixtures.makeImageData(width: 640, height: 480, color: .blue, format: .jpeg)

        let recordingClient = RecordingImageEnhancingClient { index, _ in
            switch index {
            case 0:
                return EnhancedImageResult(imageData: step1Output, mimeType: "image/png")
            case 1:
                throw AIError.rateLimited
            case 2:
                return EnhancedImageResult(imageData: step2Output, mimeType: "image/jpeg")
            default:
                return EnhancedImageResult(imageData: step3Output, mimeType: "image/jpeg")
            }
        }

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: RecordingPersonDetector(containsPerson: true)),
            client: recordingClient
        )

        // 1. 4:3 + 無品質修復 -> 略過擴圖；無人像？此處有人，故剩餘自然修姿
        let partialSkipPreflight = try await coordinator.preflight(photoID: skipPhotoID)
        XCTAssertEqual(
            partialSkipPreflight,
            .needsRequests(
                remainingSteps: [.pose([.posture])],
                totalSteps: 1,
                skippedReasons: [.alreadyFourByThree]
            )
        )
        XCTAssertEqual(partialSkipPreflight.requestCount, 1)
        XCTAssertFalse(partialSkipPreflight.isResumingFromCheckpoint)

        // 2. 關閉總開關 -> 全部略過
        libraryStore.setMaster(false)
        let masterOffPreflight = try await coordinator.preflight(photoID: photoID)
        XCTAssertEqual(masterOffPreflight, .skipped(reasons: [.masterDisabled]))
        XCTAssertEqual(masterOffPreflight.requestCount, 0)
        libraryStore.setMaster(true)

        // 3. 完整 3 步預檢（無網絡請求）
        let initialPreflight = try await coordinator.preflight(photoID: photoID)
        XCTAssertEqual(
            initialPreflight,
            .needsRequests(
                remainingSteps: [.quality, .expand, .pose([.posture])],
                totalSteps: 3,
                skippedReasons: []
            )
        )
        XCTAssertEqual(initialPreflight.requestCount, 3)
        XCTAssertFalse(initialPreflight.isResumingFromCheckpoint)
        let initialCallCount = await recordingClient.calls.count
        XCTAssertEqual(initialCallCount, 0)

        // 4. 第 2 步失敗後，preflight 應計入記憶體 checkpoint，只餘第 2、3 步
        do {
            _ = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
            XCTFail("Expected rateLimited at step 2")
        } catch let error as AIError {
            XCTAssertEqual(error, .rateLimited)
        }

        let resumePreflight = try await coordinator.preflight(photoID: photoID)
        XCTAssertEqual(
            resumePreflight,
            .needsRequests(
                remainingSteps: [.expand, .pose([.posture])],
                totalSteps: 3,
                skippedReasons: []
            )
        )
        XCTAssertEqual(resumePreflight.requestCount, 2)
        XCTAssertTrue(resumePreflight.isResumingFromCheckpoint)

        // 5. 若切換路線，checkpoint 對新路線不適用，preflight 應回報完整 3 步
        let proxyURL = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        try routeStore.saveCustom(proxyURL)
        let switchedRoutePreflight = try await coordinator.preflight(photoID: photoID)
        XCTAssertEqual(switchedRoutePreflight.requestCount, 3)
        XCTAssertFalse(switchedRoutePreflight.isResumingFromCheckpoint)

        // 切回直連並完成重試後，preflight 應回傳 cached 且不再發網絡請求
        try routeStore.selectDirect()
        let outcome = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        guard case .enhanced(let filename, let fingerprint) = outcome else {
            return XCTFail("Expected .enhanced")
        }
        let cachedPreflight = try await coordinator.preflight(photoID: photoID)
        XCTAssertEqual(cachedPreflight, .cached(processedFilename: filename, fingerprint: fingerprint))
        XCTAssertEqual(cachedPreflight.requestCount, 0)
        let totalCalls = await recordingClient.calls.count
        XCTAssertEqual(totalCalls, 4)
    }

    func testObservableProgressAndLastFailureAcrossStepsAndRecovery() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .systemOrange)
        let photo = try libraryStore.add(imageDataList: [wide])[0]

        @MainActor final class Recorder: Sendable {
            var coordinator: EnhancementCoordinator?
            var observedProgress: [EnhancementProgress?] = []
        }
        let recorder = Recorder()

        let step1Output = TestFixtures.makeImageData(width: 640, height: 360, color: .yellow, format: .png)
        let step2Output = TestFixtures.makeImageData(width: 640, height: 480, color: .green, format: .jpeg)
        let step3Output = TestFixtures.makeImageData(width: 640, height: 480, color: .blue, format: .jpeg)

        let recordingClient = RecordingImageEnhancingClient { index, _ in
            await MainActor.run {
                recorder.observedProgress.append(recorder.coordinator?.currentProgress)
            }
            switch index {
            case 0:
                return EnhancedImageResult(imageData: step1Output, mimeType: "image/png")
            case 1:
                throw AIError.server(status: 503, message: "busy")
            case 2:
                return EnhancedImageResult(imageData: step2Output, mimeType: "image/jpeg")
            default:
                return EnhancedImageResult(imageData: step3Output, mimeType: "image/jpeg")
            }
        }

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: RecordingPersonDetector(containsPerson: true)),
            client: recordingClient
        )
        recorder.coordinator = coordinator

        XCTAssertNil(coordinator.currentProgress)
        XCTAssertNil(coordinator.lastFailure)

        // 1. 首次執行於第 2 步失敗
        do {
            _ = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
            XCTFail("Expected step 2 failure")
        } catch let error as AIError {
            XCTAssertEqual(error, .server(status: 503, message: "busy"))
        }

        XCTAssertNil(coordinator.currentProgress)
        XCTAssertEqual(
            recorder.observedProgress,
            [
                EnhancementProgress(photoID: photo.id, step: .quality, stepIndex: 1, totalSteps: 3),
                EnhancementProgress(photoID: photo.id, step: .expand, stepIndex: 2, totalSteps: 3)
            ]
        )
        let failure = try XCTUnwrap(coordinator.lastFailure)
        XCTAssertEqual(failure.photoID, photo.id)
        XCTAssertEqual(failure.step, .expand)
        XCTAssertEqual(failure.stepIndex, 2)
        XCTAssertEqual(failure.totalSteps, 3)
        XCTAssertEqual(failure.error, .server(status: 503, message: "busy"))
        XCTAssertEqual(coordinator.lastFailure(for: photo.id), failure)

        // 2. 重試應從第 2/3 步續做至第 3/3 步，完成後清除進度與最近失敗
        _ = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)

        XCTAssertNil(coordinator.currentProgress)
        XCTAssertNil(coordinator.lastFailure)
        XCTAssertNil(coordinator.lastFailure(for: photo.id))
        XCTAssertEqual(
            recorder.observedProgress,
            [
                EnhancementProgress(photoID: photo.id, step: .quality, stepIndex: 1, totalSteps: 3),
                EnhancementProgress(photoID: photo.id, step: .expand, stepIndex: 2, totalSteps: 3),
                EnhancementProgress(photoID: photo.id, step: .expand, stepIndex: 2, totalSteps: 3),
                EnhancementProgress(photoID: photo.id, step: .pose([.posture]), stepIndex: 3, totalSteps: 3)
            ]
        )
    }

    func testMidFlightSettingsMutationStopsNextStepWithSettingsChanged() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .systemBrown)
        let photo = try libraryStore.add(imageDataList: [wide])[0]

        let step1Output = TestFixtures.makeImageData(width: 640, height: 360, color: .yellow, format: .png)
        let localStore = libraryStore!
        let recordingClient = RecordingImageEnhancingClient { _, _ in
            await MainActor.run {
                localStore.setOption(photo: photo.id, option: .pose, value: false)
            }
            return EnhancedImageResult(imageData: step1Output, mimeType: "image/png")
        }

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: RecordingPersonDetector(containsPerson: true)),
            client: recordingClient
        )

        do {
            _ = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
            XCTFail("Expected AIError.settingsChanged")
        } catch let error as AIError {
            XCTAssertEqual(error, .settingsChanged)
            XCTAssertTrue(error.allowsOriginalFallback)
        }

        let calls = await recordingClient.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(coordinator.lastFailure?.error, .settingsChanged)
        let stored = try XCTUnwrap(libraryStore.photos.first(where: { $0.id == photo.id }))
        XCTAssertNil(stored.processedFilename)
    }

    func testEditorPreviewMarksLegacyMergedEditStaleAndMatchesMultiStepFingerprint() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .systemTeal)
        let photo = try libraryStore.add(imageDataList: [wide])[0]
        // 關閉修姿以避免 EditorPreview 使用真實 Vision 偵測人物，保留「畫質修復 + 智能擴圖」兩步
        libraryStore.setOption(photo: photo.id, option: .pose, value: false)

        let imageDigest = EnhancementCoordinator.sha256Hex(for: wide)
        let legacyMergedRaw = "\(imageDigest)|q=1,e=1,p=0|\(GeminiImageClient.modelName)|\(GeminiImageClient.apiRevision)"
        let legacyMergedFP = EnhancementCoordinator.sha256Hex(for: Data(legacyMergedRaw.utf8))
        let legacyData = TestFixtures.makeImageData(width: 640, height: 480, color: .gray)
        let legacyFile = try storage.saveProcessed(
            data: legacyData, photoID: photo.id, fingerprint: legacyMergedFP, fileExtension: "jpg"
        )
        libraryStore.attachProcessedResult(photoID: photo.id, processedFilename: legacyFile, fingerprint: legacyMergedFP)

        let stalePreview = await EditorPreview.load(libraryStore.photos[0], masterEnabled: true, storage: storage)
        XCTAssertFalse(stalePreview.matchesSettings)
        XCTAssertEqual(stalePreview.result, .stale)
        XCTAssertNotNil(stalePreview.processed)

        let multiStepFP = EnhancementCoordinator.makeFingerprint(
            originalData: wide,
            steps: [.quality, .expand]
        )
        let newData = TestFixtures.makeImageData(width: 640, height: 480, color: .green)
        let newFile = try storage.saveProcessed(
            data: newData, photoID: photo.id, fingerprint: multiStepFP, fileExtension: "jpg"
        )
        libraryStore.attachProcessedResult(photoID: photo.id, processedFilename: newFile, fingerprint: multiStepFP)

        let matchedPreview = await EditorPreview.load(libraryStore.photos[0], masterEnabled: true, storage: storage)
        XCTAssertTrue(matchedPreview.matchesSettings)
        XCTAssertEqual(matchedPreview.result, .reusedCached)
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
