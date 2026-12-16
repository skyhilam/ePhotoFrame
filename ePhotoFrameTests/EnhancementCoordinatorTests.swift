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

    func testSkipPoseWhenNoPersonAndAllDisabledMakeZeroAPICalls() async throws {
        // 4:3 相片，無人像；加上舊擴圖/畫質設定但 pose=false 時同樣略過
        let fourByThree = TestFixtures.makeImageData(width: 400, height: 300, color: .blue)
        let added = try libraryStore.add(imageDataList: [fourByThree, fourByThree])
        let noPersonID = added[0].id
        let disabledID = added[1].id
        libraryStore.setOption(photo: disabledID, option: .pose, value: false)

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

        let noPersonOutcome = try await coordinator.enhance(photoID: noPersonID, approvedRoute: nil)
        XCTAssertEqual(noPersonOutcome, .usedOriginal(reasons: [.noPersonDetected]))
        XCTAssertEqual(detector.callCount, 1)

        let disabledOutcome = try await coordinator.enhance(photoID: disabledID, approvedRoute: nil)
        XCTAssertEqual(disabledOutcome, .usedOriginal(reasons: [.allOptionsDisabled]))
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

        let detector = StubPersonDetector(containsPerson: true)
        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: detector),
            client: client
        )

        let processedImage = TestFixtures.makeImageData(width: 640, height: 360, color: .yellow)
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

        // 同意後只發出單次自然修姿請求（不帶 4:3 aspect_ratio）
        let firstOutcome = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        guard case .enhanced(let filename1, let fp1) = firstOutcome else {
            return XCTFail("Expected .enhanced")
        }
        let initialRequests = MockURLProtocol.requests()
        XCTAssertEqual(initialRequests.count, 1)

        let step1JSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(initialRequests[0].bodyData)) as? [String: Any])
        let step1Prompt = try XCTUnwrap((step1JSON["input"] as? [[String: Any]])?.first?["text"] as? String)
        XCTAssertTrue(step1Prompt.contains("自然修姿"))
        XCTAssertFalse(step1Prompt.contains("畫質修復"))
        XCTAssertFalse(step1Prompt.contains("智能擴圖"))
        XCTAssertNil((step1JSON["response_format"] as? [String: Any])?["aspect_ratio"])

        // 再次觸發同一張相相同設定：應重用指紋與來源快取，唔重複呼叫 API
        let secondOutcome = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        XCTAssertEqual(secondOutcome, .reusedCached(processedFilename: filename1, fingerprint: fp1))
        XCTAssertEqual(MockURLProtocol.requests().count, 1)

        // 切換修姿組合後指紋改變，應再次呼叫 API 1 次
        libraryStore.setPose(photo: photoID, enabled: true, styles: [.sculpt])
        let thirdOutcome = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        guard case .enhanced(let filename2, let fp2) = thirdOutcome else {
            return XCTFail("Expected .enhanced after option change")
        }
        XCTAssertNotEqual(fp1, fp2)
        XCTAssertNotEqual(filename1, filename2)
        XCTAssertEqual(MockURLProtocol.requests().count, 2)

        let step2JSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(MockURLProtocol.requests().last?.bodyData)) as? [String: Any])
        let step2Prompt = try XCTUnwrap((step2JSON["input"] as? [[String: Any]])?.first?["text"] as? String)
        XCTAssertTrue(step2Prompt.contains("明顯修身"))
        XCTAssertFalse(step2Prompt.contains("畫質"))
        XCTAssertFalse(step2Prompt.contains("擴圖"))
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

        let processedImage = TestFixtures.makeImageData(width: 640, height: 360, color: .cyan)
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

        // 同時觸發兩個請求同一張相，實際只應跑 1 次請求而非 2 次
        async let first = coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        async let second = coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        let (r1, r2) = try await (first, second)
        XCTAssertEqual(r1, r2)
        XCTAssertEqual(MockURLProtocol.requests().count, 1)

        // 更改修姿組合觸發新請求並取消
        libraryStore.setPose(photo: photoID, enabled: true, styles: [.slim])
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

        libraryStore.setPose(photo: photoID, enabled: true, styles: [.slim])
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
            effectiveOptions: EnhancementOptions(pose: true, poseStyles: [.slim])
        )
        guard case .enhanced(_, let secondFingerprint) = secondOutcome else {
            return XCTFail("Expected .enhanced for replanned request")
        }
        XCTAssertEqual(secondFingerprint, expectedFingerprint)

        let lastRequest = try XCTUnwrap(MockURLProtocol.requests().last)
        let poseJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(lastRequest.bodyData)) as? [String: Any])
        let posePrompt = try XCTUnwrap((poseJSON["input"] as? [[String: Any]])?.first?["text"] as? String)
        XCTAssertTrue(posePrompt.contains("自然顯瘦"))
        XCTAssertFalse(posePrompt.contains("畫質修復"))
        XCTAssertFalse(posePrompt.contains("智能擴圖"))

        let storedPhoto = try XCTUnwrap(libraryStore.photos.first(where: { $0.id == photoID }))
        XCTAssertEqual(storedPhoto.processedFingerprint, secondFingerprint)
        XCTAssertEqual(
            storedPhoto.processedOrigin,
            .protectedPose(signature: ProtectedPoseSignature.make(styles: [.slim]))
        )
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
            effectiveOptions: EnhancementOptions(pose: true)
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

        // 切換組合後不得誤重用快取，需發出新請求並更新修姿 step prompt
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
        XCTAssertTrue(lastPrompt.contains("保留現有畫幅"))
        XCTAssertFalse(lastPrompt.contains("保持原有身形"))
        XCTAssertFalse(lastPrompt.contains("畫質修復"))
        XCTAssertFalse(lastPrompt.contains("智能擴圖"))
    }

    func testUnprotectedLocalOriginIsNotReusedEvenWithMatchingFingerprint() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .systemBrown)
        let added = try libraryStore.add(imageDataList: [wide])
        let photoID = added[0].id

        // 即使磁碟上有與新指紋相同的檔案，若來源並非 .protectedPose（例如同步收件或未分類舊檔），不得直接當成受保護修姿快取重用
        let matchingFP = EnhancementCoordinator.makeFingerprint(originalData: wide, steps: [.pose([.posture])])
        let unprotectedData = TestFixtures.makeImageData(width: 640, height: 360, color: .white)
        let unprotectedName = try storage.saveProcessed(
            data: unprotectedData, photoID: photoID, fingerprint: matchingFP, fileExtension: "jpg"
        )
        libraryStore.attachProcessedResult(photoID: photoID, processedFilename: unprotectedName, fingerprint: matchingFP)
        XCTAssertEqual(libraryStore.photos[0].processedOrigin, .received)

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: true)),
            client: client
        )

        let preflight = try await coordinator.preflight(photoID: photoID)
        XCTAssertEqual(
            preflight,
            .needsRequests(remainingSteps: [.pose([.posture])], totalSteps: 1, skippedReasons: [])
        )

        let responseData = try makeSuccessResponseData(color: .green)
        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, responseData)
        }

        let outcome = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        guard case .enhanced(_, let newFP) = outcome else {
            return XCTFail("Expected .enhanced rather than reusing non-protectedPose origin")
        }
        XCTAssertEqual(newFP, matchingFP)
        XCTAssertEqual(MockURLProtocol.requests().count, 1)
        XCTAssertEqual(
            libraryStore.photos[0].processedOrigin,
            .protectedPose(signature: ProtectedPoseSignature.make(styles: [.posture]))
        )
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
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: true)),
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
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: true)), client: spy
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
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: true)),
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
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: true)),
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
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: true)),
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

    func testPreflightReportsSkippedNeedsRequestsAndCachedWithoutNetworkCalls() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .systemTeal)
        let fourByThree = TestFixtures.makeImageData(width: 400, height: 300, color: .systemGreen)
        let photos = try libraryStore.add(imageDataList: [wide, fourByThree, wide])
        let photoID = photos[0].id
        let fourByThreeID = photos[1].id
        let disabledID = photos[2].id

        libraryStore.setOption(photo: disabledID, option: .pose, value: false)

        let poseOutput = TestFixtures.makeImageData(width: 640, height: 360, color: .blue, format: .jpeg)
        let recordingClient = RecordingImageEnhancingClient { index, _ in
            if index == 0 {
                throw AIError.rateLimited
            }
            return EnhancedImageResult(imageData: poseOutput, mimeType: "image/jpeg")
        }

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: RecordingPersonDetector(containsPerson: true)),
            client: recordingClient
        )

        // 1. 4:3 相片不再略過，只餘 1 步自然修姿
        let fourByThreePreflight = try await coordinator.preflight(photoID: fourByThreeID)
        XCTAssertEqual(
            fourByThreePreflight,
            .needsRequests(
                remainingSteps: [.pose([.posture])],
                totalSteps: 1,
                skippedReasons: []
            )
        )
        XCTAssertEqual(fourByThreePreflight.requestCount, 1)

        // 2. pose 關閉 -> 全部略過
        let disabledPreflight = try await coordinator.preflight(photoID: disabledID)
        XCTAssertEqual(disabledPreflight, .skipped(reasons: [.allOptionsDisabled]))
        XCTAssertEqual(disabledPreflight.requestCount, 0)

        // 3. 關閉總開關 -> 全部略過
        libraryStore.setMaster(false)
        let masterOffPreflight = try await coordinator.preflight(photoID: photoID)
        XCTAssertEqual(masterOffPreflight, .skipped(reasons: [.masterDisabled]))
        XCTAssertEqual(masterOffPreflight.requestCount, 0)
        libraryStore.setMaster(true)

        // 4. 完整單步預檢（無網絡請求）
        let initialPreflight = try await coordinator.preflight(photoID: photoID)
        XCTAssertEqual(
            initialPreflight,
            .needsRequests(
                remainingSteps: [.pose([.posture])],
                totalSteps: 1,
                skippedReasons: []
            )
        )
        XCTAssertEqual(initialPreflight.requestCount, 1)
        let initialCallCount = await recordingClient.calls.count
        XCTAssertEqual(initialCallCount, 0)

        // 5. 限流失敗後切換路線，用舊路線同意會被拒；切回並完成後，preflight 回傳 cached
        do {
            _ = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
            XCTFail("Expected rateLimited")
        } catch let error as AIError {
            XCTAssertEqual(error, .rateLimited)
        }

        let proxyURL = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        try routeStore.saveCustom(proxyURL)
        do {
            _ = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
            XCTFail("Expected consentRequired across route change")
        } catch let error as AIError {
            XCTAssertEqual(error, .consentRequired)
        }

        try routeStore.selectDirect()
        let outcome = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        guard case .enhanced(let filename, let fingerprint) = outcome else {
            return XCTFail("Expected .enhanced")
        }
        let cachedPreflight = try await coordinator.preflight(photoID: photoID)
        XCTAssertEqual(cachedPreflight, .cached(processedFilename: filename, fingerprint: fingerprint))
        XCTAssertEqual(cachedPreflight.requestCount, 0)
        let totalCalls = await recordingClient.calls.count
        XCTAssertEqual(totalCalls, 2)
    }

    func testObservableProgressAndLastFailureAcrossRetryAndRecovery() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .systemOrange)
        let photo = try libraryStore.add(imageDataList: [wide])[0]

        @MainActor final class Recorder: Sendable {
            var coordinator: EnhancementCoordinator?
            var observedProgress: [EnhancementProgress?] = []
        }
        let recorder = Recorder()

        let poseOutput = TestFixtures.makeImageData(width: 640, height: 360, color: .blue, format: .jpeg)
        let recordingClient = RecordingImageEnhancingClient { index, _ in
            await MainActor.run {
                recorder.observedProgress.append(recorder.coordinator?.currentProgress)
            }
            if index == 0 {
                throw AIError.server(status: 503, message: "busy")
            }
            return EnhancedImageResult(imageData: poseOutput, mimeType: "image/jpeg")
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

        // 1. 首次執行失敗
        do {
            _ = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
            XCTFail("Expected step failure")
        } catch let error as AIError {
            XCTAssertEqual(error, .server(status: 503, message: "busy"))
        }

        XCTAssertNil(coordinator.currentProgress)
        XCTAssertEqual(
            recorder.observedProgress,
            [
                EnhancementProgress(photoID: photo.id, step: .pose([.posture]), stepIndex: 1, totalSteps: 1)
            ]
        )
        let failure = try XCTUnwrap(coordinator.lastFailure)
        XCTAssertEqual(failure.photoID, photo.id)
        XCTAssertEqual(failure.step, .pose([.posture]))
        XCTAssertEqual(failure.stepIndex, 1)
        XCTAssertEqual(failure.totalSteps, 1)
        XCTAssertEqual(failure.error, .server(status: 503, message: "busy"))
        XCTAssertEqual(coordinator.lastFailure(for: photo.id), failure)

        // 2. 重試成功後清除進度與最近失敗
        _ = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)

        XCTAssertNil(coordinator.currentProgress)
        XCTAssertNil(coordinator.lastFailure)
        XCTAssertNil(coordinator.lastFailure(for: photo.id))
        XCTAssertEqual(
            recorder.observedProgress,
            [
                EnhancementProgress(photoID: photo.id, step: .pose([.posture]), stepIndex: 1, totalSteps: 1),
                EnhancementProgress(photoID: photo.id, step: .pose([.posture]), stepIndex: 1, totalSteps: 1)
            ]
        )
    }

    func testMidFlightSettingsMutationStopsSavingWithSettingsChanged() async throws {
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
        XCTAssertNil(stored.processedOrigin)
    }

    func testEditorPreviewMarksLegacyMergedEditStaleAndCoordinatorReusesProtectedPose() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .systemTeal)
        let photo = try libraryStore.add(imageDataList: [wide])[0]

        let imageDigest = EnhancementCoordinator.sha256Hex(for: wide)
        let legacyMergedRaw = "\(imageDigest)|q=1,e=1,p=0|\(GeminiImageClient.modelName)|\(GeminiImageClient.apiRevision)"
        let legacyMergedFP = EnhancementCoordinator.sha256Hex(for: Data(legacyMergedRaw.utf8))
        let legacyData = TestFixtures.makeImageData(width: 640, height: 480, color: .gray)
        let legacyFile = try storage.saveProcessed(
            data: legacyData, photoID: photo.id, fingerprint: legacyMergedFP, fileExtension: "jpg"
        )
        var legacyPhoto = libraryStore.photos[0]
        legacyPhoto.processedFilename = legacyFile
        legacyPhoto.processedFingerprint = legacyMergedFP
        legacyPhoto.processedOrigin = .legacyLocal
        try storage.save(LibraryManifest(
            selectedPhotoID: libraryStore.selectedPhotoID,
            aiSettings: libraryStore.aiSettings,
            photos: [legacyPhoto]
        ))
        libraryStore = LibraryStore(storage: storage)

        let stalePreview = await EditorPreview.load(libraryStore.photos[0], masterEnabled: true, storage: storage)
        XCTAssertFalse(stalePreview.matchesSettings)
        XCTAssertEqual(stalePreview.result, .stale)
        XCTAssertNotNil(stalePreview.processed)

        let poseFP = EnhancementCoordinator.makeFingerprint(
            originalData: wide,
            steps: [.pose([.posture])]
        )
        let sig = ProtectedPoseSignature.make(styles: [.posture])
        let newData = TestFixtures.makeImageData(width: 640, height: 360, color: .green)
        let newFile = try storage.saveProcessed(
            data: newData, photoID: photo.id, fingerprint: poseFP, fileExtension: "jpg"
        )
        libraryStore.attachProtectedPoseResult(
            photoID: photo.id,
            processedFilename: newFile,
            fingerprint: poseFP,
            signature: sig
        )
        let freshPreview = await EditorPreview.load(libraryStore.photos[0], masterEnabled: true, storage: storage)
        XCTAssertTrue(freshPreview.matchesSettings)
        XCTAssertEqual(freshPreview.result, .reusedCached)

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: RecordingPersonDetector(containsPerson: true)),
            client: RecordingImageEnhancingClient()
        )
        let cachedOutcome = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
        XCTAssertEqual(cachedOutcome, .reusedCached(processedFilename: newFile, fingerprint: poseFP))
    }

    func testMultiPhotoFailuresTrackEachPhotoAndNeverCrossRoutesOnRetry() async throws {
        let images = [
            UIColor.systemRed,
            UIColor.systemBlue,
            UIColor.systemGreen,
            UIColor.systemOrange,
            UIColor.systemPurple
        ].map { TestFixtures.makeImageData(width: 640, height: 360, color: $0) }
        let photos = try libraryStore.add(imageDataList: images)

        actor Mode {
            var shouldFail = true
            func setShouldFail(_ value: Bool) { shouldFail = value }
        }
        let mode = Mode()
        let poseOutput = TestFixtures.makeImageData(width: 640, height: 360, color: .yellow, format: .jpeg)
        let recordingClient = RecordingImageEnhancingClient { _, _ in
            if await mode.shouldFail {
                throw AIError.offline
            }
            return EnhancedImageResult(imageData: poseOutput, mimeType: "image/jpeg")
        }

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: RecordingPersonDetector(containsPerson: true)),
            client: recordingClient
        )

        for photo in photos {
            do {
                _ = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
                XCTFail("Expected AIError.offline")
            } catch let error as AIError {
                XCTAssertEqual(error, .offline)
            }
            XCTAssertEqual(coordinator.lastFailure(for: photo.id)?.error, .offline)
        }

        let proxyURL = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let customRoute = GeminiRoute.custom(proxyURL)
        try routeStore.saveCustom(proxyURL)
        await mode.setShouldFail(false)

        do {
            _ = try await coordinator.enhance(photoID: photos[0].id, approvedRoute: .direct)
            XCTFail("Expected AIError.consentRequired when route switched")
        } catch let error as AIError {
            XCTAssertEqual(error, .consentRequired)
        }

        let retryOutcome = try await coordinator.enhance(photoID: photos[0].id, approvedRoute: customRoute)
        guard case .enhanced = retryOutcome else {
            return XCTFail("Expected .enhanced after fresh route consent")
        }
        XCTAssertNil(coordinator.lastFailure(for: photos[0].id))
        XCTAssertEqual(coordinator.lastFailure(for: photos[photos.count - 1].id)?.error, .offline)
    }

    func testDeletedPhotoThrowsNotFoundOnPreflightAndSettingsChangedMidFlight() async throws {
        let images = [UIColor.systemRed, UIColor.systemBlue].map {
            TestFixtures.makeImageData(width: 640, height: 360, color: $0)
        }
        let photos = try libraryStore.add(imageDataList: images)
        let photoA = photos[0]
        let photoB = photos[1]

        let gate = StepGate()
        let poseOutput = TestFixtures.makeImageData(width: 640, height: 360, color: .yellow, format: .jpeg)
        let recordingClient = RecordingImageEnhancingClient { _, _ in
            await gate.waitIfArmed()
            return EnhancedImageResult(imageData: poseOutput, mimeType: "image/jpeg")
        }

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: RecordingPersonDetector(containsPerson: true)),
            client: recordingClient
        )

        libraryStore.remove(id: photoA.id)
        do {
            _ = try await coordinator.preflight(photoID: photoA.id)
            XCTFail("Expected photoNotFound")
        } catch let error as LibraryStoreError {
            XCTAssertEqual(error, .photoNotFound(photoA.id))
        }

        await gate.arm()
        let taskB = Task {
            try await coordinator.enhance(photoID: photoB.id, approvedRoute: .direct)
        }
        await gate.waitUntilEntered()
        libraryStore.remove(id: photoB.id)
        await gate.release()

        do {
            _ = try await taskB.value
            XCTFail("Expected AIError.settingsChanged when deleted mid-flight")
        } catch let error as AIError {
            XCTAssertEqual(error, .settingsChanged)
        }
        XCTAssertFalse(coordinator.isProcessing(photoID: photoB.id))
    }

    func testDiscardCheckpointAndDiscardAllCheckpointsPreserveFailuresAndInFlightTasks() async throws {
        let images = [UIColor.systemRed, UIColor.systemBlue, UIColor.systemGreen].map {
            TestFixtures.makeImageData(width: 640, height: 360, color: $0)
        }
        let photos = try libraryStore.add(imageDataList: images)
        let photo1 = photos[0]
        let photo2 = photos[1]
        let photo3 = photos[2]

        let poseOutput = TestFixtures.makeImageData(width: 640, height: 360, color: .white, format: .jpeg)
        let gate = StepGate()
        actor Mode {
            var shouldSucceed = false
            func setShouldSucceed(_ value: Bool) { shouldSucceed = value }
        }
        let mode = Mode()

        let recordingClient = RecordingImageEnhancingClient { _, _ in
            if !(await mode.shouldSucceed) {
                throw AIError.offline
            }
            await gate.waitIfArmed()
            return EnhancedImageResult(imageData: poseOutput, mimeType: "image/jpeg")
        }

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: RecordingPersonDetector(containsPerson: true)),
            client: recordingClient
        )

        for photo in [photo1, photo2] {
            do {
                _ = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
                XCTFail("Expected AIError.offline")
            } catch let error as AIError {
                XCTAssertEqual(error, .offline)
            }
        }

        coordinator.discardCheckpoint(for: photo1.id)
        XCTAssertEqual(coordinator.lastFailure(for: photo1.id)?.error, .offline)
        XCTAssertEqual(coordinator.lastFailure(for: photo2.id)?.error, .offline)
        XCTAssertEqual(coordinator.lastFailure?.photoID, photo2.id)

        // discardAllCheckpoints() 不會取消進行中嘅 task，亦唔會改 lastFailure
        await mode.setShouldSucceed(true)
        await gate.arm()
        let inFlightTask = Task {
            try await coordinator.enhance(photoID: photo3.id, approvedRoute: .direct)
        }
        await gate.waitUntilEntered()
        XCTAssertTrue(coordinator.isProcessing(photoID: photo3.id))

        coordinator.discardCheckpoint(for: photo3.id)
        coordinator.discardAllCheckpoints()

        XCTAssertTrue(coordinator.retainedCheckpointPhotoIDs.isEmpty)
        XCTAssertTrue(coordinator.isProcessing(photoID: photo3.id))
        XCTAssertEqual(coordinator.lastFailure(for: photo1.id)?.error, .offline)
        XCTAssertEqual(coordinator.lastFailure(for: photo2.id)?.error, .offline)
        XCTAssertEqual(coordinator.lastFailure?.photoID, photo2.id)

        await gate.release()
        let outcome = try await inFlightTask.value
        guard case .enhanced = outcome else {
            return XCTFail("Expected in-flight task to finish with .enhanced after discardAllCheckpoints")
        }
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

private actor StepGate {
    private var armed = false
    private var entered = false
    private var released = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func arm() {
        armed = true
        entered = false
        released = false
    }

    func waitIfArmed() async {
        guard armed else { return }
        entered = true
        let waiters = enteredWaiters
        enteredWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }

        if !released {
            await withCheckedContinuation { continuation in
                releaseWaiters.append(continuation)
            }
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            enteredWaiters.append(continuation)
        }
    }

    func release() {
        armed = false
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}
