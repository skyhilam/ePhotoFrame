import CoreGraphics
import CryptoKit
import Vision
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
        let originalData = TestFixtures.makePortraitSceneData(width: 240, height: 320, format: .png)
        let photo = try libraryStore.add(imageDataList: [originalData])[0]

        let detector = ControllablePoseSubjectDetector.singlePerson
        let client = PosePaintingImageClient(headColor: .magenta, bodyColor: .systemGreen)

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(subjectDetector: detector),
            client: client
        )

        let outcome = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
        guard case .enhanced(let filename, _) = outcome else {
            return XCTFail("Expected .enhanced, got \(outcome)")
        }
        XCTAssertTrue(filename.hasSuffix(".png"))

        let calls = await client.calls
        XCTAssertEqual(calls.count, 1)
        guard calls.count == 1 else { return }

        XCTAssertEqual(ImageMetadata.dimensions(of: calls[0].imageData), ImageDimensions(width: 240, height: 320))
        XCTAssertEqual(OrientedImageCodec.orientation(of: calls[0].imageData), .up)
        XCTAssertFalse(calls[0].expandToFourByThree)
        XCTAssertTrue(calls[0].prompt.contains("自然修姿"))
        XCTAssertTrue(calls[0].prompt.contains("保留現有畫幅"))
        XCTAssertTrue(calls[0].prompt.contains("肩膊以下"))
        XCTAssertFalse(calls[0].prompt.contains("頭前傾"))
        XCTAssertFalse(calls[0].prompt.contains("畫質修復"))
        XCTAssertFalse(calls[0].prompt.contains("智能擴圖"))
        XCTAssertFalse(calls[0].prompt.contains("擴圖"))

        // 1 次原相偵測 + 1 次回圖對齊驗證
        XCTAssertEqual(detector.callCount, 2)
        XCTAssertEqual(detector.recordedImages.map(\.width), [240, 240])
        XCTAssertEqual(detector.recordedImages.map(\.height), [320, 320])

        let savedData = try storage.loadProcessedData(filename: filename)
        XCTAssertEqual(OrientedImageCodec.orientation(of: savedData), .up)
        XCTAssertEqual(ImageMetadata.dimensions(of: savedData), ImageDimensions(width: 240, height: 320))
        let persistedOriginal = try storage.loadOriginalData(filename: photo.originalFilename)
        XCTAssertEqual(persistedOriginal, originalData)
        XCTAssertEqual(
            libraryStore.photos[0].processedOrigin,
            .protectedPose(signature: ProtectedPoseSignature.make(styles: [.posture]))
        )
    }

    func testPersonDetectionRunsOnceOnOriginalEvenWithLegacyQualityExpandFlags() async throws {
        let originalData = TestFixtures.makePortraitSceneData(width: 320, height: 180, format: .png)
        let photoID = UUID()
        let origName = try storage.saveOriginal(data: originalData, preferredExtension: "png", id: photoID)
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

        let detector = ControllablePoseSubjectDetector.singlePerson
        let client = RecordingImageEnhancingClient { _, call in
            try PosePaintingImageClient.paintResponse(for: call.imageData)
        }

        let coordinator = EnhancementCoordinator(
            libraryStore: legacyStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(subjectDetector: detector),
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
        XCTAssertEqual(detector.callCount, 2)
        XCTAssertTrue(filename.hasSuffix(".png"))
        XCTAssertEqual(ImageMetadata.dimensions(of: try storage.loadProcessedData(filename: filename)), ImageDimensions(width: 320, height: 180))
    }

    func testPoseOnlyAndLegacyDormantOptionsRequestCounts() async throws {
        let wide = TestFixtures.makePortraitSceneData(width: 320, height: 180)
        let ids = [UUID(), UUID(), UUID(), UUID()]
        let filenames = try ids.map { try storage.saveOriginal(data: wide, preferredExtension: "png", id: $0) }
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

        let client = PosePaintingImageClient()
        let coordinator = EnhancementCoordinator(
            libraryStore: legacyStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(subjectDetector: ControllablePoseSubjectDetector.singlePerson),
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
        let fourByThree = TestFixtures.makePortraitSceneData(width: 240, height: 180)
        let wide = TestFixtures.makePortraitSceneData(width: 320, height: 180)
        let photos = try libraryStore.add(imageDataList: [fourByThree, wide, wide])

        let client43 = PosePaintingImageClient()
        let coord43 = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(subjectDetector: ControllablePoseSubjectDetector.singlePerson),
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

        let clientNoPerson = PosePaintingImageClient()
        let coordNoPerson = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(subjectDetector: ControllablePoseSubjectDetector.noPerson),
            client: clientNoPerson
        )
        let outNoPerson = try await coordNoPerson.enhance(photoID: photos[1].id, approvedRoute: .direct)
        XCTAssertEqual(outNoPerson, .usedOriginal(reasons: [.noPersonDetected]))
        let callsNoPerson = await clientNoPerson.calls
        XCTAssertEqual(callsNoPerson.count, 0)

        libraryStore.setOption(photo: photos[2].id, option: .pose, value: false)
        let clientOff = PosePaintingImageClient()
        let coordOff = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(subjectDetector: ControllablePoseSubjectDetector.singlePerson),
            client: clientOff
        )
        let offOutcome = try await coordOff.enhance(photoID: photos[2].id, approvedRoute: .direct)
        XCTAssertEqual(offOutcome, .usedOriginal(reasons: [.allOptionsDisabled]))
        let callsOff = await clientOff.calls
        XCTAssertEqual(callsOff.count, 0)
    }

    func testCancellationDuringPoseSavesNothing() async throws {
        let wide = TestFixtures.makePortraitSceneData(width: 320, height: 180)
        let photo = try libraryStore.add(imageDataList: [wide])[0]

        @MainActor final class CoordinatorHolder: Sendable {
            weak var value: EnhancementCoordinator?
        }
        let holder = CoordinatorHolder()
        let client = RecordingImageEnhancingClient { _, call in
            await MainActor.run {
                holder.value?.cancel(photoID: photo.id)
            }
            return try PosePaintingImageClient.paintResponse(for: call.imageData)
        }

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(subjectDetector: ControllablePoseSubjectDetector.singlePerson),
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
        let wide = TestFixtures.makePortraitSceneData(width: 320, height: 180)
        let photo = try libraryStore.add(imageDataList: [wide])[0]

        let client = RecordingImageEnhancingClient { index, call in
            if index == 0 {
                throw AIError.server(status: 502, message: "GEM-UPSTREAM")
            }
            return try PosePaintingImageClient.paintResponse(for: call.imageData)
        }

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(subjectDetector: ControllablePoseSubjectDetector.singlePerson),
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

        let retryOutcome = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
        guard case .enhanced(let filename, _) = retryOutcome else {
            return XCTFail("Expected .enhanced after retry")
        }

        calls = await client.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertFalse(calls[1].expandToFourByThree)
        XCTAssertTrue(calls[1].prompt.contains("自然修姿"))
        XCTAssertTrue(filename.hasSuffix(".png"))
        XCTAssertEqual(ImageMetadata.dimensions(of: try storage.loadProcessedData(filename: filename)), ImageDimensions(width: 320, height: 180))
    }

    func testRouteChangeBetweenFailureAndRetryRequiresFreshConsent() async throws {
        let wide = TestFixtures.makePortraitSceneData(width: 320, height: 180)
        let photo = try libraryStore.add(imageDataList: [wide])[0]

        let proxyURL = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let customRoute = GeminiRoute.custom(proxyURL)

        let localRouteStore = routeStore!
        let client = RecordingImageEnhancingClient { index, call in
            if index == 0 {
                try localRouteStore.saveCustom(proxyURL)
                throw AIError.offline
            }
            return try PosePaintingImageClient.paintResponse(for: call.imageData)
        }

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(subjectDetector: ControllablePoseSubjectDetector.singlePerson),
            client: client
        )

        do {
            _ = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
            XCTFail("Expected AIError.offline")
        } catch let error as AIError {
            XCTAssertEqual(error, .offline)
        }

        do {
            _ = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
            XCTFail("Expected AIError.consentRequired when route changed before retry")
        } catch let error as AIError {
            XCTAssertEqual(error, .consentRequired)
        }

        var calls = await client.calls
        XCTAssertEqual(calls.count, 1)

        let outcome = try await coordinator.enhance(photoID: photo.id, approvedRoute: customRoute)
        guard case .enhanced(let filename, _) = outcome else {
            return XCTFail("Expected .enhanced on custom route")
        }

        calls = await client.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[1].route, customRoute)
        XCTAssertTrue(calls[1].prompt.contains("自然修姿"))
        XCTAssertTrue(filename.hasSuffix(".png"))
    }

    func testRetryUsesUpdatedStylesAndReplacedOriginalBytes() async throws {
        let wide = TestFixtures.makePortraitSceneData(width: 320, height: 180, backgroundColor: .systemBlue)
        let photo = try libraryStore.add(imageDataList: [wide])[0]

        let client = RecordingImageEnhancingClient { index, call in
            if index == 0 {
                throw AIError.offline
            }
            return try PosePaintingImageClient.paintResponse(for: call.imageData)
        }

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(subjectDetector: ControllablePoseSubjectDetector.singlePerson),
            client: client
        )

        do {
            _ = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
            return XCTFail("Expected AIError.offline")
        } catch let error as AIError {
            XCTAssertEqual(error, .offline)
        }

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

        let photo2 = try libraryStore.add(imageDataList: [wide])[0]
        let replacedOriginal = TestFixtures.makePortraitSceneData(width: 320, height: 180, backgroundColor: .systemRed)
        let client2 = RecordingImageEnhancingClient { index, call in
            if index == 0 {
                throw AIError.offline
            }
            return try PosePaintingImageClient.paintResponse(for: call.imageData)
        }
        let coordinator2 = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(subjectDetector: ControllablePoseSubjectDetector.singlePerson),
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
        XCTAssertEqual(ImageMetadata.dimensions(of: calls[1].imageData), ImageDimensions(width: 320, height: 180))
    }

    func testLegacyMergedFingerprintNotReusedWhileProtectedPoseCacheReusedAndInFlightDeduplicated() async throws {
        let wide = TestFixtures.makePortraitSceneData(width: 320, height: 180)
        let photo = try libraryStore.add(imageDataList: [wide])[0]

        let imageDigest = SHA256.hash(data: wide).map { String(format: "%02x", $0) }.joined()
        let legacyMergedRaw = "\(imageDigest)|pipeline=v2|pose:posture|pv=3|\(GeminiImageClient.modelName)|\(GeminiImageClient.apiRevision)"
        let legacyMergedFP = SHA256.hash(data: Data(legacyMergedRaw.utf8)).map { String(format: "%02x", $0) }.joined()
        let legacyData = TestFixtures.makeImageData(width: 320, height: 240, color: .gray)
        let legacyFile = try storage.saveProcessed(
            data: legacyData, photoID: photo.id, fingerprint: legacyMergedFP, fileExtension: "jpg"
        )
        libraryStore.attachProcessedResult(photoID: photo.id, processedFilename: legacyFile, fingerprint: legacyMergedFP)

        let client = PosePaintingImageClient(delayNanoseconds: 80_000_000)

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(subjectDetector: ControllablePoseSubjectDetector.singlePerson),
            client: client
        )

        async let first = coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
        async let second = coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
        let (r1, r2) = try await (first, second)
        XCTAssertEqual(r1, r2)
        guard case .enhanced(let newFile, let newFP) = r1 else {
            return XCTFail("Expected .enhanced rather than reusing legacy cache")
        }
        XCTAssertNotEqual(newFP, legacyMergedFP)
        XCTAssertNotEqual(newFile, legacyFile)

        var calls = await client.calls
        XCTAssertEqual(calls.count, 1)

        let cachedOutcome = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
        XCTAssertEqual(cachedOutcome, .reusedCached(processedFilename: newFile, fingerprint: newFP))
        calls = await client.calls
        XCTAssertEqual(calls.count, 1)
    }

    func testLegacyQualityExpandOnlyMakesZeroRequestsAndMixedMakesOnePoseRequest() async throws {
        let wide = TestFixtures.makePortraitSceneData(width: 320, height: 180)
        let qeOnlyID = UUID()
        let mixedID = UUID()
        let qeOrig = try storage.saveOriginal(data: wide, preferredExtension: "png", id: qeOnlyID)
        let mixedOrig = try storage.saveOriginal(data: wide, preferredExtension: "png", id: mixedID)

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

        let detector = ControllablePoseSubjectDetector.singlePerson
        let client = PosePaintingImageClient()
        let coordinator = EnhancementCoordinator(
            libraryStore: legacyStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(subjectDetector: detector),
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

    func testPoseOptionSubtitleReflectsThreeIntentsWithoutShoulderRestriction() {
        let subtitle = EnhancementOptionKind.pose.subtitle
        XCTAssertFalse(subtitle.contains("肩膊"), "Pose subtitle must not restrict edits below shoulders: \(subtitle)")
        XCTAssertFalse(subtitle.contains("只調整"), "Pose subtitle must not say 只調整: \(subtitle)")
        XCTAssertTrue(subtitle.contains(PoseIntent.posture.title), "Expected \(PoseIntent.posture.title) in subtitle: \(subtitle)")
        XCTAssertTrue(subtitle.contains(PoseIntent.arrange.title), "Expected \(PoseIntent.arrange.title) in subtitle: \(subtitle)")
        XCTAssertTrue(subtitle.contains(PoseIntent.redesign.title), "Expected \(PoseIntent.redesign.title) in subtitle: \(subtitle)")
        XCTAssertFalse(
            EnhancementSkipReason.noEditableBody.explanation.contains("肩膊"),
            "Skip explanation must not mention 肩膊: \(EnhancementSkipReason.noEditableBody.explanation)"
        )
    }

    func testV4PipelineAllowsNaturalHeadShiftAndRejectsLegacyStyleAutoAdoptionWhileAllowingExplicitSend() async throws {
        MockURLProtocol.reset()
        defer { MockURLProtocol.reset() }

        let origJoints = PoseAnalysisFixtures.makeStandingJoints(
            overrides: [
                .leftShoulder: CGPoint(x: 0.61, y: 0.74),
                .rightShoulder: CGPoint(x: 0.39, y: 0.68),
                .neck: CGPoint(x: 0.45, y: 0.74),
                .nose: CGPoint(x: 0.43, y: 0.82)
            ]
        )
        let orig = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(
                faceCenter: CGPoint(x: 0.43, y: 0.82),
                joints: origJoints
            )
        )

        let candJoints = PoseAnalysisFixtures.makeStandingJoints(
            overrides: [
                .leftShoulder: CGPoint(x: 0.61, y: 0.71),
                .rightShoulder: CGPoint(x: 0.39, y: 0.71),
                .neck: CGPoint(x: 0.50, y: 0.75),
                .nose: CGPoint(x: 0.50, y: 0.85)
            ]
        )
        let cand = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(
                faceCenter: CGPoint(x: 0.50, y: 0.85),
                faceRollDegrees: 3.0,
                joints: candJoints
            )
        )

        let photos = try libraryStore.add(imageDataList: [orig.pngData, orig.pngData])
        let v4Photo = photos[0]
        let legacyPhoto = photos[1]
        libraryStore.setPoseIntent(photo: v4Photo.id, enabled: true, intent: .posture)

        let planObj = PosePipelineFixtures.makePlanDictionary(
            postureIssues: ["shoulder_tilt", "forward_head"],
            proposals: [
                [
                    "joint_targets": [
                        ["joint": "left_shoulder", "direction": "down", "amplitude": 0.03],
                        ["joint": "right_shoulder", "direction": "up", "amplitude": 0.03]
                    ],
                    "summary": "水平調整雙肩並自然帶動頭頸。"
                ]
            ]
        )
        let judgeObj = PosePipelineFixtures.makeJudgeDictionary()
        let planEnvelope = try PosePipelineFixtures.makeStructuredEnvelopeData(payloadObject: planObj)
        let editEnvelope = try PosePipelineFixtures.makeImageEnvelopeData(imageData: cand.pngData, mimeType: "image/png")
        let judgeEnvelope = try PosePipelineFixtures.makeStructuredEnvelopeData(payloadObject: judgeObj)

        MockURLProtocol.setHandler { request, bodyData in
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(bodyData)) as? [String: Any])
            let responseFormat = body["response_format"] as? [String: Any]
            if (responseFormat?["type"] as? String) == "image" {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, editEnvelope)
            }
            let required = ((responseFormat?["schema"] as? [String: Any])?["required"] as? [String]) ?? []
            let env = required.contains("proposals") ? planEnvelope : judgeEnvelope
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, env)
        }

        let session = MockURLProtocol.makeSession()
        let analyzer = PosePipelineFixtures.makeMatchingAnalyzer(
            [
                (orig.analyzed.image.cgImage, orig.analyzed.analysis),
                (cand.analyzed.image.cgImage, cand.analyzed.analysis)
            ],
            fallback: orig.analyzed.analysis
        )
        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(bodyAnalyzer: analyzer),
            client: GeminiImageClient(session: session),
            structuredClient: GeminiStructuredClient(session: session)
        )

        let preflight = try await coordinator.preflightPose(photoID: v4Photo.id)
        let consent = try PoseRunConsent(photoID: v4Photo.id, preflight: preflight, route: .direct)
        let candidateSet = try await coordinator.runPose(photoID: v4Photo.id, consent: consent)
        XCTAssertEqual(candidateSet.candidates.count, 1)
        let adoptedCandidate = try XCTUnwrap(candidateSet.candidates.first)

        let outcome = try await coordinator.adopt(candidateID: adoptedCandidate.id, photoID: v4Photo.id)
        guard case .enhanced(let v4Filename, let v4Fingerprint) = outcome else {
            return XCTFail("Expected .enhanced for natural head-shift v4 pipeline, got \(outcome)")
        }
        XCTAssertEqual(try storage.loadOriginalData(filename: v4Photo.originalFilename), orig.pngData)

        let updatedV4Photo = try XCTUnwrap(libraryStore.photos.first(where: { $0.id == v4Photo.id }))
        XCTAssertEqual(updatedV4Photo.defaultProcessedFilename(masterEnabled: true), v4Filename)
        XCTAssertEqual(updatedV4Photo.processedFingerprint, v4Fingerprint)

        // 舊版以 PoseStyle／單一請求寫入之成果不得再被自動採用為當前設定成果，但在傳送流程仍可顯式查看與選用
        let legacyFP = EnhancementCoordinator.makeFingerprint(
            originalData: orig.pngData,
            steps: [.pose([.posture])]
        )
        let legacySig = ProtectedPoseSignature.make(styles: [.posture])
        let legacyFile = try storage.saveProcessed(
            data: cand.pngData,
            photoID: legacyPhoto.id,
            fingerprint: legacyFP,
            fileExtension: "png"
        )
        try libraryStore.commitProtectedPoseResult(
            photoID: legacyPhoto.id,
            processedFilename: legacyFile,
            fingerprint: legacyFP,
            signature: legacySig
        )

        let savedLegacyPhoto = try XCTUnwrap(libraryStore.photos.first(where: { $0.id == legacyPhoto.id }))
        XCTAssertNil(
            savedLegacyPhoto.defaultProcessedFilename(masterEnabled: true),
            "Legacy PoseStyle processed result must not auto-adopt as active current edit"
        )

        let legacyPreview = await EditorPreview.load(savedLegacyPhoto, masterEnabled: true, storage: storage)
        XCTAssertFalse(legacyPreview.matchesSettings, "Legacy PoseStyle edit must not auto-match v4 preview settings")
        XCTAssertEqual(legacyPreview.result, .stale)

        let sendPlan = SendPlan(library: libraryStore)
        await sendPlan.loadVersions()
        sendPlan.review()
        XCTAssertTrue(sendPlan.usesEdit(v4Photo.id))
        XCTAssertFalse(sendPlan.usesEdit(legacyPhoto.id), "SendPlan must not auto-select legacy PoseStyle edit")

        sendPlan.selectEdit(true, for: legacyPhoto.id)
        XCTAssertTrue(sendPlan.usesEdit(legacyPhoto.id), "User must still be able to explicitly choose legacy edit in Send")
    }
}
