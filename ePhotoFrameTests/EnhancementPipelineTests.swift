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

    func testSinglePoseStepPromptNoExpandAndProtectedPoseOrigin() async throws {
        let originalData = TestFixtures.makeImageData(width: 640, height: 360, color: .orange, format: .jpeg)
        let photo = try libraryStore.add(imageDataList: [originalData])[0]

        let poseOutput = TestFixtures.makeImageData(width: 640, height: 360, color: .blue, format: .jpeg)
        let detector = RecordingPersonDetector(containsPerson: true)
        let client = RecordingImageEnhancingClient(responses: [
            EnhancedImageResult(imageData: poseOutput, mimeType: "image/jpeg")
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
        XCTAssertEqual(calls.count, 1)
        guard calls.count == 1 else { return }

        XCTAssertEqual(calls[0].imageData, originalData)
        XCTAssertEqual(calls[0].mimeType, "image/jpeg")
        XCTAssertFalse(calls[0].expandToFourByThree)
        XCTAssertTrue(calls[0].prompt.contains("自然修姿"))
        XCTAssertTrue(calls[0].prompt.contains("保留現有畫幅"))
        XCTAssertFalse(calls[0].prompt.contains("畫質修復"))
        XCTAssertFalse(calls[0].prompt.contains("智能擴圖"))
        XCTAssertFalse(calls[0].prompt.contains("擴圖"))

        XCTAssertEqual(detector.callCount, 1)
        XCTAssertEqual(detector.recordedInputs, [originalData])

        let savedData = try storage.loadProcessedData(filename: filename)
        XCTAssertEqual(savedData, poseOutput)
        let persistedOriginal = try storage.loadOriginalData(filename: photo.originalFilename)
        XCTAssertEqual(persistedOriginal, originalData)
        XCTAssertEqual(
            libraryStore.photos[0].processedOrigin,
            .protectedPose(signature: ProtectedPoseSignature.make(styles: [.posture]))
        )
    }

    func testPersonDetectionRunsOnceOnOriginalEvenWithLegacyQualityExpandFlags() async throws {
        let originalData = TestFixtures.makeImageData(width: 640, height: 360, color: .cyan, format: .jpeg)
        let photoID = UUID()
        let origName = try storage.saveOriginal(data: originalData, preferredExtension: "jpg", id: photoID)
        let manifestJSON = """
        {
          "schemaVersion": 1,
          "aiSettings": {
            "masterEnabled": true,
            "batchOptions": { "quality": false, "expand": false, "pose": true, "poseStyles": ["posture"] }
          },
          "photos": [
            {
              "id": "\(photoID.uuidString)",
              "createdAt": "2026-01-01T00:00:00Z",
              "originalFilename": "\(origName)",
              "options": { "quality": true, "expand": true, "pose": true, "poseStyles": ["posture"] },
              "isCustomized": true
            }
          ]
        }
        """
        try Data(manifestJSON.utf8).write(to: storage.libraryFileURL, options: [.atomic])
        let legacyStore = LibraryStore(storage: storage)

        let posedOutput = TestFixtures.makeImageData(width: 640, height: 360, color: .purple, format: .jpeg)
        let detector = RecordingPersonDetector(containsPerson: true)
        let client = RecordingImageEnhancingClient { _, _ in
            // 即使之後偵測器改為 false，單次流程仍依原相計畫執行
            detector.setResult(false)
            return EnhancedImageResult(imageData: posedOutput, mimeType: "image/jpeg")
        }

        let coordinator = EnhancementCoordinator(
            libraryStore: legacyStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: detector),
            client: client
        )

        let outcome = try await coordinator.enhance(photoID: photoID, approvedRoute: .direct)
        guard case .enhanced(let filename, _) = outcome else {
            return XCTFail("Expected .enhanced")
        }

        let calls = await client.calls
        XCTAssertEqual(calls.count, 1)
        guard calls.count == 1 else { return }

        XCTAssertFalse(calls[0].expandToFourByThree)
        XCTAssertTrue(calls[0].prompt.contains("自然修姿"))
        XCTAssertEqual(calls[0].imageData, originalData)
        XCTAssertEqual(detector.callCount, 1)
        XCTAssertEqual(detector.recordedInputs, [originalData])
        XCTAssertEqual(try storage.loadProcessedData(filename: filename), posedOutput)
    }

    func testPoseOnlyAndLegacyDormantOptionsRequestCounts() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .red)
        let ids = [UUID(), UUID(), UUID(), UUID()]
        let filenames = try ids.map { try storage.saveOriginal(data: wide, preferredExtension: "jpg", id: $0) }
        let manifestJSON = """
        {
          "schemaVersion": 1,
          "aiSettings": {
            "masterEnabled": true,
            "batchOptions": { "quality": false, "expand": false, "pose": true, "poseStyles": ["posture"] }
          },
          "photos": [
            { "id": "\(ids[0].uuidString)", "createdAt": "2026-01-01T00:00:00Z", "originalFilename": "\(filenames[0])", "options": { "quality": true, "expand": false, "pose": false, "poseStyles": ["posture"] }, "isCustomized": true },
            { "id": "\(ids[1].uuidString)", "createdAt": "2026-01-01T00:00:01Z", "originalFilename": "\(filenames[1])", "options": { "quality": false, "expand": true, "pose": false, "poseStyles": ["posture"] }, "isCustomized": true },
            { "id": "\(ids[2].uuidString)", "createdAt": "2026-01-01T00:00:02Z", "originalFilename": "\(filenames[2])", "options": { "quality": false, "expand": false, "pose": true, "poseStyles": ["posture"] }, "isCustomized": false },
            { "id": "\(ids[3].uuidString)", "createdAt": "2026-01-01T00:00:03Z", "originalFilename": "\(filenames[3])", "options": { "quality": true, "expand": true, "pose": true, "poseStyles": ["posture"] }, "isCustomized": true }
          ]
        }
        """
        try Data(manifestJSON.utf8).write(to: storage.libraryFileURL, options: [.atomic])
        let legacyStore = LibraryStore(storage: storage)

        let client = RecordingImageEnhancingClient()
        let coordinator = EnhancementCoordinator(
            libraryStore: legacyStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: RecordingPersonDetector(containsPerson: true)),
            client: client
        )

        let r0 = try await coordinator.enhance(photoID: ids[0], approvedRoute: .direct)
        let r1 = try await coordinator.enhance(photoID: ids[1], approvedRoute: .direct)
        let r2 = try await coordinator.enhance(photoID: ids[2], approvedRoute: .direct)
        let r3 = try await coordinator.enhance(photoID: ids[3], approvedRoute: .direct)

        XCTAssertEqual(r0, .usedOriginal(reasons: [.allOptionsDisabled]))
        XCTAssertEqual(r1, .usedOriginal(reasons: [.allOptionsDisabled]))
        guard case .enhanced = r2, case .enhanced = r3 else {
            return XCTFail("Expected .enhanced for pose-enabled photos")
        }

        let calls = await client.calls
        XCTAssertEqual(calls.count, 2)
        for call in calls {
            XCTAssertFalse(call.expandToFourByThree)
            XCTAssertTrue(call.prompt.contains("自然修姿"))
            XCTAssertFalse(call.prompt.contains("畫質修復"))
            XCTAssertFalse(call.prompt.contains("擴圖"))
        }
    }

    func testSkipRulesFourByThreeRunsPoseNoPersonAndAllDisabledMakeZeroRequests() async throws {
        let fourByThree = TestFixtures.makeImageData(width: 400, height: 300, color: .blue)
        let wide = TestFixtures.makeImageData(width: 400, height: 225, color: .green)
        let photos = try libraryStore.add(imageDataList: [fourByThree, wide, wide])

        // Photo 0: 4:3 with person -> runs 1 pose request (no .alreadyFourByThree skip)
        let client43 = RecordingImageEnhancingClient()
        let coord43 = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: RecordingPersonDetector(containsPerson: true)),
            client: client43
        )
        let out43 = try await coord43.enhance(photoID: photos[0].id, approvedRoute: .direct)
        guard case .enhanced = out43 else {
            return XCTFail("Expected .enhanced on 4:3 photo with person")
        }
        let calls43 = await client43.calls
        XCTAssertEqual(calls43.count, 1)
        XCTAssertFalse(calls43[0].expandToFourByThree)
        XCTAssertTrue(calls43[0].prompt.contains("自然修姿"))

        // Photo 1: wide without person -> 0 requests, .noPersonDetected
        let clientNoPerson = RecordingImageEnhancingClient()
        let coordNoPerson = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: RecordingPersonDetector(containsPerson: false)),
            client: clientNoPerson
        )
        let outNoPerson = try await coordNoPerson.enhance(photoID: photos[1].id, approvedRoute: .direct)
        XCTAssertEqual(outNoPerson, .usedOriginal(reasons: [.noPersonDetected]))
        let callsNoPerson = await clientNoPerson.calls
        XCTAssertEqual(callsNoPerson.count, 0)

        // Photo 2: pose disabled -> 0 requests, .allOptionsDisabled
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

    func testCancellationDuringPoseSavesNothing() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .systemTeal)
        let photo = try libraryStore.add(imageDataList: [wide])[0]

        @MainActor final class CoordinatorHolder: Sendable {
            weak var value: EnhancementCoordinator?
        }
        let holder = CoordinatorHolder()
        let step1Output = TestFixtures.makeImageData(width: 640, height: 360, color: .gray)
        let client = RecordingImageEnhancingClient { _, _ in
            await MainActor.run {
                holder.value?.cancel(photoID: photo.id)
            }
            return EnhancedImageResult(imageData: step1Output, mimeType: "image/png")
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
        XCTAssertNil(stored.processedOrigin)
        XCTAssertTrue(processedFilesOnDisk().isEmpty)
        XCTAssertFalse(coordinator.isProcessing(photoID: photo.id))
    }

    func testFailureSavesNothingAndManualRetryRunsPoseCleanly() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .brown)
        let photo = try libraryStore.add(imageDataList: [wide])[0]

        let poseOutput = TestFixtures.makeImageData(width: 640, height: 360, color: .blue, format: .jpeg)

        let client = RecordingImageEnhancingClient { index, _ in
            if index == 0 {
                throw AIError.server(status: 502, message: "GEM-UPSTREAM")
            }
            return EnhancedImageResult(imageData: poseOutput, mimeType: "image/jpeg")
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
            XCTFail("Expected failure")
        } catch let error as AIError {
            XCTAssertEqual(error, .server(status: 502, message: "GEM-UPSTREAM"))
        }

        var calls = await client.calls
        XCTAssertEqual(calls.count, 1)
        let midPhoto = try XCTUnwrap(libraryStore.photos.first(where: { $0.id == photo.id }))
        XCTAssertNil(midPhoto.processedFilename)
        XCTAssertNil(midPhoto.processedFingerprint)
        XCTAssertTrue(processedFilesOnDisk().isEmpty)

        // 重試同一路線與設定：發出一次自然修姿請求並成功存檔
        let retryOutcome = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
        guard case .enhanced(let filename, _) = retryOutcome else {
            return XCTFail("Expected .enhanced after retry")
        }

        calls = await client.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertFalse(calls[1].expandToFourByThree)
        XCTAssertTrue(calls[1].prompt.contains("自然修姿"))
        XCTAssertEqual(try storage.loadProcessedData(filename: filename), poseOutput)
    }

    func testRouteChangeBetweenFailureAndRetryRequiresFreshConsent() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .systemIndigo)
        let photo = try libraryStore.add(imageDataList: [wide])[0]

        let proxyURL = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let customRoute = GeminiRoute.custom(proxyURL)
        let poseOutput = TestFixtures.makeImageData(width: 640, height: 360, color: .magenta, format: .jpeg)

        let localRouteStore = routeStore!
        let client = RecordingImageEnhancingClient { index, _ in
            if index == 0 {
                try localRouteStore.saveCustom(proxyURL)
                throw AIError.offline
            }
            return EnhancedImageResult(imageData: poseOutput, mimeType: "image/jpeg")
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
            XCTFail("Expected AIError.offline")
        } catch let error as AIError {
            XCTAssertEqual(error, .offline)
        }

        // 路線已切換，再用舊直連同意重試必須被拒並要求重新同意
        do {
            _ = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
            XCTFail("Expected AIError.consentRequired when route changed before retry")
        } catch let error as AIError {
            XCTAssertEqual(error, .consentRequired)
        }

        var calls = await client.calls
        XCTAssertEqual(calls.count, 1)

        // 重新同意新路線後才執行
        let outcome = try await coordinator.enhance(photoID: photo.id, approvedRoute: customRoute)
        guard case .enhanced(let filename, _) = outcome else {
            return XCTFail("Expected .enhanced on custom route")
        }

        calls = await client.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[1].route, customRoute)
        XCTAssertTrue(calls[1].prompt.contains("自然修姿"))
        XCTAssertEqual(try storage.loadProcessedData(filename: filename), poseOutput)
    }

    func testRetryUsesUpdatedStylesAndReplacedOriginalBytes() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .systemBlue)
        let photo = try libraryStore.add(imageDataList: [wide])[0]

        let finalOutput = TestFixtures.makeImageData(width: 640, height: 360, color: .green, format: .jpeg)
        let client = RecordingImageEnhancingClient { index, _ in
            if index == 0 {
                throw AIError.offline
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
            return XCTFail("Expected AIError.offline")
        } catch let error as AIError {
            XCTAssertEqual(error, .offline)
        }

        // 1. 更改修姿組合後重試：應使用新組合提示詞與指紋
        libraryStore.setPose(photo: photo.id, enabled: true, styles: [.sculpt])
        let outcome = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
        guard case .enhanced(_, let fp) = outcome else {
            return XCTFail("Expected .enhanced after option change")
        }
        XCTAssertEqual(
            fp,
            EnhancementCoordinator.makeFingerprint(originalData: wide, steps: [.pose([.sculpt])])
        )
        var calls = await client.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(calls[1].prompt.contains("明顯修身"))

        // 2. 建立新相片模擬原相更換：失敗後若原相內容改變，重試讀入新原相並產生新指紋
        let photo2 = try libraryStore.add(imageDataList: [wide])[0]
        let replacedOriginal = TestFixtures.makeImageData(width: 640, height: 360, color: .systemRed)
        let client2 = RecordingImageEnhancingClient { index, _ in
            if index == 0 {
                throw AIError.offline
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
            return XCTFail("Expected AIError.offline for photo2")
        } catch let error as AIError {
            XCTAssertEqual(error, .offline)
        }

        try replacedOriginal.write(to: storage.originalURL(for: photo2.originalFilename), options: [.atomic])
        let outcome2 = try await coordinator2.enhance(photoID: photo2.id, approvedRoute: .direct)
        guard case .enhanced(_, let fp2) = outcome2 else {
            return XCTFail("Expected .enhanced")
        }
        XCTAssertEqual(
            fp2,
            EnhancementCoordinator.makeFingerprint(originalData: replacedOriginal, steps: [.pose([.posture])])
        )
        calls = await client2.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[1].imageData, replacedOriginal)
    }

    func testLegacyMergedFingerprintNotReusedWhileProtectedPoseCacheReusedAndInFlightDeduplicated() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .systemPink)
        let photo = try libraryStore.add(imageDataList: [wide])[0]

        // 模擬舊版合併請求（v2 pose 合併）或未受保護來源的快取檔與指紋
        let imageDigest = SHA256.hash(data: wide).map { String(format: "%02x", $0) }.joined()
        let legacyMergedRaw = "\(imageDigest)|q=1,e=1,p=1;ps=posture;pv=2|\(GeminiImageClient.modelName)|\(GeminiImageClient.apiRevision)"
        let legacyMergedFP = SHA256.hash(data: Data(legacyMergedRaw.utf8)).map { String(format: "%02x", $0) }.joined()
        let legacyData = TestFixtures.makeImageData(width: 640, height: 480, color: .gray)
        let legacyFile = try storage.saveProcessed(
            data: legacyData, photoID: photo.id, fingerprint: legacyMergedFP, fileExtension: "jpg"
        )
        libraryStore.attachProcessedResult(photoID: photo.id, processedFilename: legacyFile, fingerprint: legacyMergedFP)

        let poseOutput = TestFixtures.makeImageData(width: 640, height: 360, color: .blue, format: .jpeg)
        let client = RecordingImageEnhancingClient { _, _ in
            try? await Task.sleep(nanoseconds: 80_000_000)
            return EnhancedImageResult(imageData: poseOutput, mimeType: "image/jpeg")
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
        XCTAssertEqual(calls.count, 1)

        // 新指紋 + .protectedPose 來源快取應重用且零請求
        let cachedOutcome = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
        XCTAssertEqual(cachedOutcome, .reusedCached(processedFilename: newFile, fingerprint: newFP))
        calls = await client.calls
        XCTAssertEqual(calls.count, 1)
    }

    func testLegacyQualityExpandOnlyMakesZeroRequestsAndMixedMakesOnePoseRequest() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .systemTeal)
        let qeOnlyID = UUID()
        let mixedID = UUID()
        let qeOrig = try storage.saveOriginal(data: wide, preferredExtension: "jpg", id: qeOnlyID)
        let mixedOrig = try storage.saveOriginal(data: wide, preferredExtension: "jpg", id: mixedID)

        let manifestJSON = """
        {
          "schemaVersion": 1,
          "aiSettings": {
            "masterEnabled": true,
            "batchOptions": {
              "quality": false,
              "expand": false,
              "pose": true,
              "poseStyles": ["posture"]
            }
          },
          "photos": [
            {
              "id": "\(qeOnlyID.uuidString)",
              "createdAt": "2026-01-01T00:00:00Z",
              "originalFilename": "\(qeOrig)",
              "options": {
                "quality": true,
                "expand": true,
                "pose": false,
                "poseStyles": ["posture"]
              },
              "isCustomized": true
            },
            {
              "id": "\(mixedID.uuidString)",
              "createdAt": "2026-01-01T00:00:01Z",
              "originalFilename": "\(mixedOrig)",
              "options": {
                "quality": true,
                "expand": true,
                "pose": true,
                "poseStyles": ["posture"]
              },
              "isCustomized": true
            }
          ]
        }
        """
        try Data(manifestJSON.utf8).write(to: storage.libraryFileURL, options: [.atomic])
        let legacyStore = LibraryStore(storage: storage)

        let detector = RecordingPersonDetector(containsPerson: true)
        let poseOutput = TestFixtures.makeImageData(width: 640, height: 360, color: .systemGreen, format: .jpeg)
        let client = RecordingImageEnhancingClient(responses: [
            EnhancedImageResult(imageData: poseOutput, mimeType: "image/jpeg")
        ])
        let coordinator = EnhancementCoordinator(
            libraryStore: legacyStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: detector),
            client: client
        )

        let qePreflight = try await coordinator.preflight(photoID: qeOnlyID)
        XCTAssertEqual(qePreflight, .skipped(reasons: [.allOptionsDisabled]))
        XCTAssertEqual(qePreflight.requestCount, 0)

        let qeOutcome = try await coordinator.enhance(photoID: qeOnlyID, approvedRoute: .direct)
        XCTAssertEqual(qeOutcome, .usedOriginal(reasons: [.allOptionsDisabled]))
        var calls = await client.calls
        XCTAssertEqual(calls.count, 0)

        let mixedPreflight = try await coordinator.preflight(photoID: mixedID)
        XCTAssertEqual(
            mixedPreflight,
            .needsRequests(
                remainingSteps: [.pose([.posture])],
                totalSteps: 1,
                skippedReasons: []
            )
        )
        XCTAssertEqual(mixedPreflight.requestCount, 1)

        let mixedOutcome = try await coordinator.enhance(photoID: mixedID, approvedRoute: .direct)
        guard case .enhanced = mixedOutcome else {
            return XCTFail("Expected .enhanced for legacy mixed options")
        }
        calls = await client.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertFalse(calls[0].expandToFourByThree)
        XCTAssertTrue(calls[0].prompt.contains("自然修姿"))
    }
}
