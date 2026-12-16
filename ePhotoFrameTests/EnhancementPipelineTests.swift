import CryptoKit
import XCTest
@testable import ePhotoFrame

@MainActor
final class EnhancementPipelineTests: XCTestCase {
    private var tempDir: URL!
    private var storage: PhotoStorage!
    private var libraryStore: LibraryStore!
    private var keyStore: InMemoryAPIKeyStore!
    private var routeStore: InMemoryGeminiEndpointStore!

    override func setUp() async throws {
        tempDir = try TestFixtures.makeTemporaryDirectory(prefix: "EnhancementPipelineTests")
        storage = PhotoStorage(baseDirectory: tempDir)
        libraryStore = LibraryStore(storage: storage)
        keyStore = InMemoryAPIKeyStore(initialKey: "AIza-TEST-PIPELINE")
        routeStore = InMemoryGeminiEndpointStore()
    }

    override func tearDown() async throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func processedFilesOnDisk() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: storage.processedDirectory.path)) ?? []
    }

    func testThreeStepOrderRelayAndSingleFeaturePromptsAndExpandFlag() async throws {
        let originalData = TestFixtures.makeImageData(width: 640, height: 360, color: .orange, format: .jpeg)
        let photo = try libraryStore.add(imageDataList: [originalData])[0]

        let step1Output = TestFixtures.makeImageData(width: 640, height: 360, color: .yellow, format: .png)
        let step2Output = TestFixtures.makeImageData(width: 640, height: 480, color: .green, format: .jpeg)
        let step3Output = TestFixtures.makeImageData(width: 640, height: 480, color: .blue, format: .jpeg)

        let detector = RecordingPersonDetector(containsPerson: true)
        let client = RecordingImageEnhancingClient(responses: [
            EnhancedImageResult(imageData: step1Output, mimeType: "image/png"),
            EnhancedImageResult(imageData: step2Output, mimeType: "image/jpeg"),
            EnhancedImageResult(imageData: step3Output, mimeType: "image/jpeg")
        ])

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: detector),
            client: client
        )

        let outcome = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
        guard case .enhanced(let filename, _) = outcome else {
            return XCTFail("Expected .enhanced, got \(outcome)")
        }

        let calls = await client.calls
        XCTAssertEqual(calls.count, 3)
        guard calls.count == 3 else { return }

        // Step 1: 畫質修復
        XCTAssertEqual(calls[0].imageData, originalData)
        XCTAssertEqual(calls[0].mimeType, "image/jpeg")
        XCTAssertFalse(calls[0].expandToFourByThree)
        XCTAssertTrue(calls[0].prompt.contains("畫質修復"))
        XCTAssertFalse(calls[0].prompt.contains("擴圖"))
        XCTAssertFalse(calls[0].prompt.contains("修姿"))

        // Step 2: 智能擴圖 (input = step 1 output & mime)
        XCTAssertEqual(calls[1].imageData, step1Output)
        XCTAssertEqual(calls[1].mimeType, "image/png")
        XCTAssertTrue(calls[1].expandToFourByThree)
        XCTAssertTrue(calls[1].prompt.contains("智能擴圖"))
        XCTAssertTrue(calls[1].prompt.contains("4:3"))
        XCTAssertFalse(calls[1].prompt.contains("畫質"))
        XCTAssertFalse(calls[1].prompt.contains("修姿"))

        // Step 3: 自然修姿 (input = step 2 output & mime)
        XCTAssertEqual(calls[2].imageData, step2Output)
        XCTAssertEqual(calls[2].mimeType, "image/jpeg")
        XCTAssertFalse(calls[2].expandToFourByThree)
        XCTAssertTrue(calls[2].prompt.contains("自然修姿"))
        XCTAssertTrue(calls[2].prompt.contains("保留現有畫幅"))
        XCTAssertTrue(calls[2].prompt.contains("前面步驟"))
        XCTAssertFalse(calls[2].prompt.contains("畫質修復"))
        XCTAssertFalse(calls[2].prompt.contains("智能擴圖"))
        XCTAssertFalse(calls[2].prompt.contains("擴圖"))

        XCTAssertEqual(detector.callCount, 1)
        XCTAssertEqual(detector.recordedInputs, [originalData])

        let savedData = try storage.loadProcessedData(filename: filename)
        XCTAssertEqual(savedData, step3Output)
        let persistedOriginal = try storage.loadOriginalData(filename: photo.originalFilename)
        XCTAssertEqual(persistedOriginal, originalData)
    }

    func testPersonDetectionRunsOnceOnOriginalAndPoseStillRunsAfterExpand() async throws {
        let originalData = TestFixtures.makeImageData(width: 640, height: 360, color: .cyan, format: .jpeg)
        let photo = try libraryStore.add(imageDataList: [originalData])[0]
        libraryStore.setOption(photo: photo.id, option: .quality, value: false)

        let expandedOutput = TestFixtures.makeImageData(width: 640, height: 480, color: .magenta, format: .png)
        let posedOutput = TestFixtures.makeImageData(width: 640, height: 480, color: .purple, format: .jpeg)

        let detector = RecordingPersonDetector(containsPerson: true)
        let client = RecordingImageEnhancingClient { index, _ in
            if index == 0 {
                // 即使之後偵測器改為 false，修姿仍必須依原相計畫執行
                detector.setResult(false)
                return EnhancedImageResult(imageData: expandedOutput, mimeType: "image/png")
            }
            return EnhancedImageResult(imageData: posedOutput, mimeType: "image/jpeg")
        }

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: detector),
            client: client
        )

        let outcome = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
        guard case .enhanced(let filename, _) = outcome else {
            return XCTFail("Expected .enhanced")
        }

        let calls = await client.calls
        XCTAssertEqual(calls.count, 2)
        guard calls.count == 2 else { return }

        XCTAssertTrue(calls[0].expandToFourByThree)
        XCTAssertTrue(calls[0].prompt.contains("智能擴圖"))
        XCTAssertEqual(calls[1].imageData, expandedOutput)
        XCTAssertEqual(calls[1].mimeType, "image/png")
        XCTAssertFalse(calls[1].expandToFourByThree)
        XCTAssertTrue(calls[1].prompt.contains("自然修姿"))

        XCTAssertEqual(detector.callCount, 1)
        XCTAssertEqual(detector.recordedInputs, [originalData])
        XCTAssertEqual(try storage.loadProcessedData(filename: filename), posedOutput)
    }

    func testSingleEnabledOptionMakesSingleRequest() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .red)
        let photos = try libraryStore.add(imageDataList: [wide, wide, wide])

        // 1. 僅畫質
        libraryStore.setOption(photo: photos[0].id, option: .expand, value: false)
        libraryStore.setOption(photo: photos[0].id, option: .pose, value: false)
        // 2. 僅擴圖
        libraryStore.setOption(photo: photos[1].id, option: .quality, value: false)
        libraryStore.setOption(photo: photos[1].id, option: .pose, value: false)
        // 3. 僅修姿
        libraryStore.setOption(photo: photos[2].id, option: .quality, value: false)
        libraryStore.setOption(photo: photos[2].id, option: .expand, value: false)

        let client = RecordingImageEnhancingClient()
        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: RecordingPersonDetector(containsPerson: true)),
            client: client
        )

        _ = try await coordinator.enhance(photoID: photos[0].id, approvedRoute: .direct)
        _ = try await coordinator.enhance(photoID: photos[1].id, approvedRoute: .direct)
        _ = try await coordinator.enhance(photoID: photos[2].id, approvedRoute: .direct)

        let calls = await client.calls
        XCTAssertEqual(calls.count, 3)
        guard calls.count == 3 else { return }

        XCTAssertFalse(calls[0].expandToFourByThree)
        XCTAssertTrue(calls[0].prompt.contains("畫質修復"))
        XCTAssertFalse(calls[0].prompt.contains("智能擴圖"))
        XCTAssertFalse(calls[0].prompt.contains("自然修姿"))

        XCTAssertTrue(calls[1].expandToFourByThree)
        XCTAssertTrue(calls[1].prompt.contains("智能擴圖"))
        XCTAssertFalse(calls[1].prompt.contains("畫質"))
        XCTAssertFalse(calls[1].prompt.contains("修姿"))

        XCTAssertFalse(calls[2].expandToFourByThree)
        XCTAssertTrue(calls[2].prompt.contains("自然修姿"))
        XCTAssertTrue(calls[2].prompt.contains("保留現有畫幅"))
        XCTAssertFalse(calls[2].prompt.contains("畫質"))
        XCTAssertFalse(calls[2].prompt.contains("擴圖"))
    }

    func testSkipRulesFourByThreeNoPersonAndAllDisabled() async throws {
        let fourByThree = TestFixtures.makeImageData(width: 400, height: 300, color: .blue)
        let wide = TestFixtures.makeImageData(width: 400, height: 225, color: .green)
        let photos = try libraryStore.add(imageDataList: [fourByThree, wide, wide])

        // Photo 0: 4:3 with person -> skips expand (2 requests: quality, pose)
        let client43 = RecordingImageEnhancingClient()
        let coord43 = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: RecordingPersonDetector(containsPerson: true)),
            client: client43
        )
        _ = try await coord43.enhance(photoID: photos[0].id, approvedRoute: .direct)
        let calls43 = await client43.calls
        XCTAssertEqual(calls43.count, 2)
        if calls43.count == 2 {
            XCTAssertTrue(calls43[0].prompt.contains("畫質修復"))
            XCTAssertTrue(calls43[1].prompt.contains("自然修姿"))
            XCTAssertFalse(calls43[0].expandToFourByThree)
            XCTAssertFalse(calls43[1].expandToFourByThree)
        }

        // Photo 1: wide without person -> skips pose (2 requests: quality, expand)
        let clientNoPerson = RecordingImageEnhancingClient()
        let coordNoPerson = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: RecordingPersonDetector(containsPerson: false)),
            client: clientNoPerson
        )
        _ = try await coordNoPerson.enhance(photoID: photos[1].id, approvedRoute: .direct)
        let callsNoPerson = await clientNoPerson.calls
        XCTAssertEqual(callsNoPerson.count, 2)
        if callsNoPerson.count == 2 {
            XCTAssertTrue(callsNoPerson[0].prompt.contains("畫質修復"))
            XCTAssertTrue(callsNoPerson[1].prompt.contains("智能擴圖"))
            XCTAssertFalse(callsNoPerson[0].expandToFourByThree)
            XCTAssertTrue(callsNoPerson[1].expandToFourByThree)
        }

        // Photo 2: all disabled -> 0 requests
        libraryStore.setOption(photo: photos[2].id, option: .quality, value: false)
        libraryStore.setOption(photo: photos[2].id, option: .expand, value: false)
        libraryStore.setOption(photo: photos[2].id, option: .pose, value: false)
        let clientOff = RecordingImageEnhancingClient()
        let coordOff = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: RecordingPersonDetector(containsPerson: true)),
            client: clientOff
        )
        let offOutcome = try await coordOff.enhance(photoID: photos[2].id, approvedRoute: .direct)
        XCTAssertEqual(offOutcome, .usedOriginal(reasons: [.allOptionsDisabled]))
        let callsOff = await clientOff.calls
        XCTAssertEqual(callsOff.count, 0)
    }

    func testCancellationBetweenStepsMakesNoFurtherRequestsAndSavesNothing() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .systemTeal)
        let photo = try libraryStore.add(imageDataList: [wide])[0]

        @MainActor final class CoordinatorHolder: Sendable {
            weak var value: EnhancementCoordinator?
        }
        let holder = CoordinatorHolder()
        let step1Output = TestFixtures.makeImageData(width: 640, height: 360, color: .gray)
        let client = RecordingImageEnhancingClient { index, _ in
            if index == 0 {
                await MainActor.run {
                    holder.value?.cancel(photoID: photo.id)
                }
                return EnhancedImageResult(imageData: step1Output, mimeType: "image/png")
            }
            XCTFail("Should not invoke step 2 after cancellation between steps")
            return EnhancedImageResult(imageData: Data(), mimeType: "image/jpeg")
        }

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: RecordingPersonDetector(containsPerson: true)),
            client: client
        )
        holder.value = coordinator

        do {
            _ = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
            XCTFail("Expected AIError.cancelled")
        } catch let error as AIError {
            XCTAssertEqual(error, .cancelled)
        }

        let calls = await client.calls
        XCTAssertEqual(calls.count, 1)
        let stored = try XCTUnwrap(libraryStore.photos.first(where: { $0.id == photo.id }))
        XCTAssertNil(stored.processedFilename)
        XCTAssertNil(stored.processedFingerprint)
        XCTAssertTrue(processedFilesOnDisk().isEmpty)
        XCTAssertFalse(coordinator.isProcessing(photoID: photo.id))
    }

    func testStep2FailureStopsBeforeStep3AndRetryResumesFromStep2WithoutRepeatingStep1() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .brown)
        let photo = try libraryStore.add(imageDataList: [wide])[0]

        let step1Output = TestFixtures.makeImageData(width: 640, height: 360, color: .yellow, format: .png)
        let step2Output = TestFixtures.makeImageData(width: 640, height: 480, color: .green, format: .jpeg)
        let step3Output = TestFixtures.makeImageData(width: 640, height: 480, color: .blue, format: .jpeg)

        let client = RecordingImageEnhancingClient { index, _ in
            switch index {
            case 0:
                return EnhancedImageResult(imageData: step1Output, mimeType: "image/png")
            case 1:
                throw AIError.server(status: 502, message: "GEM-UPSTREAM")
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
            client: client
        )

        do {
            _ = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
            XCTFail("Expected step 2 failure")
        } catch let error as AIError {
            XCTAssertEqual(error, .server(status: 502, message: "GEM-UPSTREAM"))
        }

        var calls = await client.calls
        XCTAssertEqual(calls.count, 2)
        let midPhoto = try XCTUnwrap(libraryStore.photos.first(where: { $0.id == photo.id }))
        XCTAssertNil(midPhoto.processedFilename)
        XCTAssertNil(midPhoto.processedFingerprint)
        XCTAssertTrue(processedFilesOnDisk().isEmpty)

        // 重試同一路線與設定：由第 2 步繼續，不重做第 1 步
        let retryOutcome = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
        guard case .enhanced(let filename, _) = retryOutcome else {
            return XCTFail("Expected .enhanced after retry")
        }

        calls = await client.calls
        XCTAssertEqual(calls.count, 4)
        guard calls.count == 4 else { return }

        XCTAssertEqual(calls[2].imageData, step1Output)
        XCTAssertEqual(calls[2].mimeType, "image/png")
        XCTAssertTrue(calls[2].expandToFourByThree)
        XCTAssertTrue(calls[2].prompt.contains("智能擴圖"))

        XCTAssertEqual(calls[3].imageData, step2Output)
        XCTAssertEqual(calls[3].mimeType, "image/jpeg")
        XCTAssertFalse(calls[3].expandToFourByThree)
        XCTAssertTrue(calls[3].prompt.contains("自然修姿"))

        XCTAssertEqual(try storage.loadProcessedData(filename: filename), step3Output)
    }

    func testRouteChangeBetweenStepsThrowsConsentRequiredAndInvalidatesCheckpoint() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .systemIndigo)
        let photo = try libraryStore.add(imageDataList: [wide])[0]

        let proxyURL = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let customRoute = GeminiRoute.custom(proxyURL)

        let step1Output = TestFixtures.makeImageData(width: 640, height: 360, color: .orange, format: .png)
        let step2Output = TestFixtures.makeImageData(width: 640, height: 480, color: .cyan, format: .jpeg)
        let step3Output = TestFixtures.makeImageData(width: 640, height: 480, color: .magenta, format: .jpeg)

        let localRouteStore = routeStore!
        let client = RecordingImageEnhancingClient { index, _ in
            if index == 0 {
                try localRouteStore.saveCustom(proxyURL)
                return EnhancedImageResult(imageData: step1Output, mimeType: "image/png")
            }
            if index == 1 {
                return EnhancedImageResult(imageData: step1Output, mimeType: "image/png")
            }
            if index == 2 {
                return EnhancedImageResult(imageData: step2Output, mimeType: "image/jpeg")
            }
            return EnhancedImageResult(imageData: step3Output, mimeType: "image/jpeg")
        }

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: RecordingPersonDetector(containsPerson: true)),
            client: client
        )

        do {
            _ = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
            XCTFail("Expected AIError.consentRequired when route changed after step 1")
        } catch let error as AIError {
            XCTAssertEqual(error, .consentRequired)
        }

        var calls = await client.calls
        XCTAssertEqual(calls.count, 1)
        let midPhoto = try XCTUnwrap(libraryStore.photos.first(where: { $0.id == photo.id }))
        XCTAssertNil(midPhoto.processedFilename)

        // 切換至新路線並重新同意：checkpoint 必須作廢，從第 1 步起重新跑完整 3 步
        let outcome = try await coordinator.enhance(photoID: photo.id, approvedRoute: customRoute)
        guard case .enhanced(let filename, _) = outcome else {
            return XCTFail("Expected .enhanced on custom route")
        }

        calls = await client.calls
        XCTAssertEqual(calls.count, 4)
        guard calls.count == 4 else { return }

        XCTAssertEqual(calls[1].imageData, wide)
        XCTAssertEqual(calls[1].route, customRoute)
        XCTAssertTrue(calls[1].prompt.contains("畫質修復"))
        XCTAssertEqual(calls[2].route, customRoute)
        XCTAssertTrue(calls[2].prompt.contains("智能擴圖"))
        XCTAssertEqual(calls[3].route, customRoute)
        XCTAssertTrue(calls[3].prompt.contains("自然修姿"))
        XCTAssertEqual(try storage.loadProcessedData(filename: filename), step3Output)
    }

    func testCheckpointInvalidatedWhenOptionsOrOriginalChange() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .systemBlue)
        let photo = try libraryStore.add(imageDataList: [wide])[0]

        let step1Output = TestFixtures.makeImageData(width: 640, height: 360, color: .yellow, format: .png)
        let finalOutput = TestFixtures.makeImageData(width: 640, height: 480, color: .green, format: .jpeg)

        let client = RecordingImageEnhancingClient { index, _ in
            if index == 0 {
                return EnhancedImageResult(imageData: step1Output, mimeType: "image/png")
            }
            if index == 1 {
                throw AIError.offline
            }
            if index == 2 {
                return EnhancedImageResult(imageData: step1Output, mimeType: "image/png")
            }
            return EnhancedImageResult(imageData: finalOutput, mimeType: "image/jpeg")
        }

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: RecordingPersonDetector(containsPerson: true)),
            client: client
        )

        do {
            _ = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
            return XCTFail("Expected AIError.offline at step 2")
        } catch let error as AIError {
            XCTAssertEqual(error, .offline)
        }

        // 1. 更改設定（關閉修姿）：舊 checkpoint 必須作廢，從第 1 步原相重新執行
        libraryStore.setOption(photo: photo.id, option: .pose, value: false)
        let outcome = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
        guard case .enhanced = outcome else {
            return XCTFail("Expected .enhanced after option change")
        }

        var calls = await client.calls
        XCTAssertEqual(calls.count, 4)
        guard calls.count == 4 else { return }
        XCTAssertEqual(calls[2].imageData, wide)
        XCTAssertTrue(calls[2].prompt.contains("畫質修復"))
        XCTAssertEqual(calls[3].imageData, step1Output)
        XCTAssertTrue(calls[3].prompt.contains("智能擴圖"))

        // 2. 建立新相片模擬原相更換：步驟 2 失敗後若原相內容改變，checkpoint 同樣作廢並從第 1 步重跑
        let photo2 = try libraryStore.add(imageDataList: [wide])[0]
        libraryStore.setOption(photo: photo2.id, option: .pose, value: false)
        let replacedOriginal = TestFixtures.makeImageData(width: 640, height: 360, color: .systemRed)
        let client2 = RecordingImageEnhancingClient { index, _ in
            if index == 1 {
                throw AIError.offline
            }
            if index == 0 || index == 2 {
                return EnhancedImageResult(imageData: step1Output, mimeType: "image/png")
            }
            return EnhancedImageResult(imageData: finalOutput, mimeType: "image/jpeg")
        }
        let coordinator2 = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: RecordingPersonDetector(containsPerson: true)),
            client: client2
        )

        do {
            _ = try await coordinator2.enhance(photoID: photo2.id, approvedRoute: .direct)
            return XCTFail("Expected AIError.offline at step 2 for photo2")
        } catch let error as AIError {
            XCTAssertEqual(error, .offline)
        }

        try replacedOriginal.write(to: storage.originalURL(for: photo2.originalFilename), options: [.atomic])
        _ = try await coordinator2.enhance(photoID: photo2.id, approvedRoute: .direct)
        calls = await client2.calls
        XCTAssertEqual(calls.count, 4)
        guard calls.count == 4 else { return }
        XCTAssertEqual(calls[2].imageData, replacedOriginal)
        XCTAssertTrue(calls[2].prompt.contains("畫質修復"))
        XCTAssertTrue(calls[3].prompt.contains("智能擴圖"))
    }

    func testLegacyMergedFingerprintNotReusedWhileMultiStepCacheReusedAndInFlightDeduplicated() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .systemPink)
        let photo = try libraryStore.add(imageDataList: [wide])[0]

        // 模擬舊版合併請求（v2 pose 合併）嘅指紋與檔案
        let imageDigest = SHA256.hash(data: wide).map { String(format: "%02x", $0) }.joined()
        let legacyMergedRaw = "\(imageDigest)|q=1,e=1,p=1;ps=posture;pv=2|\(GeminiImageClient.modelName)|\(GeminiImageClient.apiRevision)"
        let legacyMergedFP = SHA256.hash(data: Data(legacyMergedRaw.utf8)).map { String(format: "%02x", $0) }.joined()
        let legacyData = TestFixtures.makeImageData(width: 640, height: 480, color: .gray)
        let legacyFile = try storage.saveProcessed(
            data: legacyData, photoID: photo.id, fingerprint: legacyMergedFP, fileExtension: "jpg"
        )
        libraryStore.attachProcessedResult(photoID: photo.id, processedFilename: legacyFile, fingerprint: legacyMergedFP)

        let step1Output = TestFixtures.makeImageData(width: 640, height: 360, color: .yellow, format: .png)
        let step2Output = TestFixtures.makeImageData(width: 640, height: 480, color: .green, format: .jpeg)
        let step3Output = TestFixtures.makeImageData(width: 640, height: 480, color: .blue, format: .jpeg)

        let client = RecordingImageEnhancingClient { index, _ in
            if index == 0 {
                try? await Task.sleep(nanoseconds: 80_000_000)
                return EnhancedImageResult(imageData: step1Output, mimeType: "image/png")
            } else if index == 1 {
                return EnhancedImageResult(imageData: step2Output, mimeType: "image/jpeg")
            }
            return EnhancedImageResult(imageData: step3Output, mimeType: "image/jpeg")
        }

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: RecordingPersonDetector(containsPerson: true)),
            client: client
        )

        // 同時發出兩個相同流程請求（in-flight 去重），且不應重用舊合併快取
        async let first = coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
        async let second = coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
        let (r1, r2) = try await (first, second)
        XCTAssertEqual(r1, r2)
        guard case .enhanced(let newFile, let newFP) = r1 else {
            return XCTFail("Expected .enhanced rather than reusing legacy merged cache")
        }
        XCTAssertNotEqual(newFP, legacyMergedFP)
        XCTAssertNotEqual(newFile, legacyFile)

        var calls = await client.calls
        XCTAssertEqual(calls.count, 3)

        // 新指紋快取應重用且零請求
        let cachedOutcome = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
        XCTAssertEqual(cachedOutcome, .reusedCached(processedFilename: newFile, fingerprint: newFP))
        calls = await client.calls
        XCTAssertEqual(calls.count, 3)
    }
}
