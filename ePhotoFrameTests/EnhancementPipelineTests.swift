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

    private func makeV4Coordinator(
        store: LibraryStore? = nil,
        analyzer: any PoseBodyAnalyzing,
        client: any ImageEnhancingClient,
        structuredClient: (any StructuredVisionClient)? = nil
    ) -> EnhancementCoordinator {
        let structured = structuredClient ?? PosePipelineFixtures.makeDefaultStructuredClient()
        return EnhancementCoordinator(
            libraryStore: store ?? libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(bodyAnalyzer: analyzer),
            client: client,
            structuredClient: structured
        )
    }

    func testPosePipelinePromptNoExpandAndProtectedPoseOrigin() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 240, height: 320)
        )
        let cand = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 240, height: 320)
        )
        let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]

        let analyzer = PosePipelineFixtures.makeMatchingAnalyzer(
            [
                (orig.analyzed.image.cgImage, orig.analyzed.analysis),
                (cand.analyzed.image.cgImage, cand.analyzed.analysis)
            ],
            fallback: orig.analyzed.analysis
        )
        let client = RecordingImageEnhancingClient(
            responses: [EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")]
        )
        let coordinator = makeV4Coordinator(analyzer: analyzer, client: client)

        let preflight = try await coordinator.preflightPose(photoID: photo.id)
        let consent = try PoseRunConsent(photoID: photo.id, preflight: preflight, route: .direct)
        let candidateSet = try await coordinator.runPose(photoID: photo.id, consent: consent)
        let candidateID = try XCTUnwrap(candidateSet.candidates.first?.id)
        let outcome = try await coordinator.adopt(candidateID: candidateID, photoID: photo.id)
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
        XCTAssertFalse(calls[0].prompt.contains("肩膊以下"))
        XCTAssertFalse(calls[0].prompt.contains("畫質修復"))
        XCTAssertFalse(calls[0].prompt.contains("智能擴圖"))

        // 1 次原相分析 + 1 次候選分析
        XCTAssertEqual(analyzer.callCount, 2)
        XCTAssertEqual(analyzer.recordedImages.map(\.width), [240, 240])
        XCTAssertEqual(analyzer.recordedImages.map(\.height), [320, 320])

        let savedData = try storage.loadProcessedData(filename: filename)
        XCTAssertEqual(OrientedImageCodec.orientation(of: savedData), .up)
        XCTAssertEqual(ImageMetadata.dimensions(of: savedData), ImageDimensions(width: 240, height: 320))
        let persistedOriginal = try storage.loadOriginalData(filename: photo.originalFilename)
        XCTAssertEqual(persistedOriginal, orig.pngData)
        XCTAssertEqual(
            libraryStore.photos[0].processedOrigin,
            .protectedPose(signature: ProtectedPoseSignature.make(intent: .posture))
        )
    }

    func testBodyAnalysisRunsOnceOnOriginalEvenWithLegacyQualityExpandFlags() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 240, height: 320)
        )
        let cand = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 240, height: 320)
        )
        let photoID = UUID()
        let origName = try storage.saveOriginal(data: orig.pngData, preferredExtension: "png", id: photoID)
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

        let analyzer = PosePipelineFixtures.makeMatchingAnalyzer(
            [
                (orig.analyzed.image.cgImage, orig.analyzed.analysis),
                (cand.analyzed.image.cgImage, cand.analyzed.analysis)
            ],
            fallback: orig.analyzed.analysis
        )
        let client = RecordingImageEnhancingClient(
            responses: [EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")]
        )
        let coordinator = makeV4Coordinator(store: legacyStore, analyzer: analyzer, client: client)

        let preflight = try await coordinator.preflightPose(photoID: photoID)
        let consent = try PoseRunConsent(photoID: photoID, preflight: preflight, route: .direct)
        let candidateSet = try await coordinator.runPose(photoID: photoID, consent: consent)
        let outcome = try await coordinator.adopt(candidateID: try XCTUnwrap(candidateSet.candidates.first?.id), photoID: photoID)
        guard case .enhanced(let filename, _) = outcome else {
            return XCTFail("Expected .enhanced")
        }

        let calls = await client.calls
        XCTAssertEqual(calls.count, 1)
        guard calls.count == 1 else { return }

        XCTAssertFalse(calls[0].expandToFourByThree)
        XCTAssertEqual(analyzer.callCount, 2)
        XCTAssertTrue(filename.hasSuffix(".png"))
        XCTAssertEqual(ImageMetadata.dimensions(of: try storage.loadProcessedData(filename: filename)), ImageDimensions(width: 240, height: 320))
    }

    func testPoseOnlyAndLegacyDormantOptionsRequestCounts() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 240, height: 320)
        )
        let cand = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 240, height: 320)
        )
        let ids = [UUID(), UUID(), UUID(), UUID()]
        let filenames = try ids.map { try storage.saveOriginal(data: orig.pngData, preferredExtension: "png", id: $0) }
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

        let analyzer = PosePipelineFixtures.makeMatchingAnalyzer(
            [
                (orig.analyzed.image.cgImage, orig.analyzed.analysis),
                (cand.analyzed.image.cgImage, cand.analyzed.analysis)
            ],
            fallback: orig.analyzed.analysis
        )
        let client = RecordingImageEnhancingClient(
            responses: [EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")]
        )
        let coordinator = makeV4Coordinator(store: legacyStore, analyzer: analyzer, client: client)

        for skippedID in [ids[0], ids[1]] {
            let pf = try await coordinator.preflightPose(photoID: skippedID)
            XCTAssertEqual(pf.maxRequests, 0)
        }

        for enabledID in [ids[2], ids[3]] {
            let pf = try await coordinator.preflightPose(photoID: enabledID)
            let consent = try PoseRunConsent(photoID: enabledID, preflight: pf, route: .direct)
            let candidates = try await coordinator.runPose(photoID: enabledID, consent: consent)
            let outcome = try await coordinator.adopt(candidateID: try XCTUnwrap(candidates.candidates.first?.id), photoID: enabledID)
            guard case .enhanced = outcome else {
                return XCTFail("Expected .enhanced for pose-enabled photo")
            }
        }

        let calls = await client.calls
        XCTAssertEqual(calls.count, 2)
        for call in calls {
            XCTAssertFalse(call.expandToFourByThree)
            XCTAssertFalse(call.prompt.contains("畫質修復"))
            XCTAssertFalse(call.prompt.contains("智能擴圖"))
        }
    }

    func testSkipRulesFourByThreeRunsPoseNoPersonAndAllDisabledMakeZeroRequests() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 240, height: 180)
        )
        let cand = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 240, height: 180)
        )
        let photos = try libraryStore.add(imageDataList: [orig.pngData, orig.pngData, orig.pngData])

        let client43 = RecordingImageEnhancingClient(
            responses: [EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")]
        )
        let coord43 = makeV4Coordinator(
            analyzer: PosePipelineFixtures.makeMatchingAnalyzer(
                [(orig.analyzed.image.cgImage, orig.analyzed.analysis), (cand.analyzed.image.cgImage, cand.analyzed.analysis)],
                fallback: orig.analyzed.analysis
            ),
            client: client43
        )
        let pf43 = try await coord43.preflightPose(photoID: photos[0].id)
        let c43 = try PoseRunConsent(photoID: photos[0].id, preflight: pf43, route: .direct)
        let set43 = try await coord43.runPose(photoID: photos[0].id, consent: c43)
        let out43 = try await coord43.adopt(candidateID: try XCTUnwrap(set43.candidates.first?.id), photoID: photos[0].id)
        guard case .enhanced = out43 else {
            return XCTFail("Expected .enhanced on 4:3 photo with person")
        }
        let calls43 = await client43.calls
        XCTAssertEqual(calls43.count, 1)
        XCTAssertFalse(calls43[0].expandToFourByThree)

        let clientNoPerson = RecordingImageEnhancingClient()
        let coordNoPerson = makeV4Coordinator(
            analyzer: ControllablePoseBodyAnalyzer(analysis: PoseAnalysisFixtures.makeAnalysis(faces: [], bodies: [])),
            client: clientNoPerson
        )
        let pfNoPerson = try await coordNoPerson.preflightPose(photoID: photos[1].id)
        guard case .skipped(let reasons, _) = pfNoPerson else {
            return XCTFail("Expected .skipped for no-person photo")
        }
        XCTAssertTrue(reasons.contains(.noPerson))
        let callsNoPerson = await clientNoPerson.calls
        XCTAssertEqual(callsNoPerson.count, 0)

        libraryStore.setOption(photo: photos[2].id, option: .pose, value: false)
        let clientOff = RecordingImageEnhancingClient()
        let coordOff = makeV4Coordinator(
            analyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis),
            client: clientOff
        )
        let pfOff = try await coordOff.preflightPose(photoID: photos[2].id)
        XCTAssertEqual(pfOff, .skipped(reasons: [.poseDisabled], suggestion: nil))
        let callsOff = await clientOff.calls
        XCTAssertEqual(callsOff.count, 0)
    }

    func testCancellationDuringPoseSavesNothing() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 240, height: 320)
        )
        let cand = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 240, height: 320)
        )
        let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]

        @MainActor final class CoordinatorHolder: Sendable {
            weak var value: EnhancementCoordinator?
        }
        let holder = CoordinatorHolder()
        let client = RecordingImageEnhancingClient { _, _ in
            await MainActor.run {
                holder.value?.cancel(photoID: photo.id)
            }
            return EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")
        }

        let coordinator = makeV4Coordinator(
            analyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis),
            client: client
        )
        holder.value = coordinator

        let preflight = try await coordinator.preflightPose(photoID: photo.id)
        let consent = try PoseRunConsent(photoID: photo.id, preflight: preflight, route: .direct)
        do {
            _ = try await coordinator.runPose(photoID: photo.id, consent: consent)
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
        let orig = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 240, height: 320)
        )
        let cand = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 240, height: 320)
        )
        let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]

        let client = RecordingImageEnhancingClient { index, _ in
            if index == 0 {
                throw AIError.server(status: 502, message: "GEM-UPSTREAM")
            }
            return EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")
        }
        let coordinator = makeV4Coordinator(
            analyzer: PosePipelineFixtures.makeMatchingAnalyzer(
                [(orig.analyzed.image.cgImage, orig.analyzed.analysis), (cand.analyzed.image.cgImage, cand.analyzed.analysis)],
                fallback: orig.analyzed.analysis
            ),
            client: client
        )

        let pf1 = try await coordinator.preflightPose(photoID: photo.id)
        let consent1 = try PoseRunConsent(photoID: photo.id, preflight: pf1, route: .direct)
        do {
            _ = try await coordinator.runPose(photoID: photo.id, consent: consent1)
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

        let pf2 = try await coordinator.preflightPose(photoID: photo.id)
        let consent2 = try PoseRunConsent(photoID: photo.id, preflight: pf2, route: .direct)
        let candidateSet = try await coordinator.runPose(photoID: photo.id, consent: consent2)
        let retryOutcome = try await coordinator.adopt(candidateID: try XCTUnwrap(candidateSet.candidates.first?.id), photoID: photo.id)
        guard case .enhanced(let filename, _) = retryOutcome else {
            return XCTFail("Expected .enhanced after retry")
        }

        calls = await client.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertFalse(calls[1].expandToFourByThree)
        XCTAssertTrue(filename.hasSuffix(".png"))
        XCTAssertEqual(ImageMetadata.dimensions(of: try storage.loadProcessedData(filename: filename)), ImageDimensions(width: 240, height: 320))
    }

    func testRouteChangeBetweenFailureAndRetryRequiresFreshConsent() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 240, height: 320)
        )
        let cand = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 240, height: 320)
        )
        let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]

        let proxyURL = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let customRoute = GeminiRoute.custom(proxyURL)

        let localRouteStore = routeStore!
        let client = RecordingImageEnhancingClient { index, _ in
            if index == 0 {
                try localRouteStore.saveCustom(proxyURL)
                throw AIError.offline
            }
            return EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")
        }

        let coordinator = makeV4Coordinator(
            analyzer: PosePipelineFixtures.makeMatchingAnalyzer(
                [(orig.analyzed.image.cgImage, orig.analyzed.analysis), (cand.analyzed.image.cgImage, cand.analyzed.analysis)],
                fallback: orig.analyzed.analysis
            ),
            client: client
        )

        let pf1 = try await coordinator.preflightPose(photoID: photo.id)
        let directConsent = try PoseRunConsent(photoID: photo.id, preflight: pf1, route: .direct)
        do {
            _ = try await coordinator.runPose(photoID: photo.id, consent: directConsent)
            XCTFail("Expected AIError.offline")
        } catch let error as AIError {
            XCTAssertEqual(error, .offline)
        }

        let pf2 = try await coordinator.preflightPose(photoID: photo.id)
        let staleConsent = try PoseRunConsent(photoID: photo.id, preflight: pf2, route: .direct)
        do {
            _ = try await coordinator.runPose(photoID: photo.id, consent: staleConsent)
            XCTFail("Expected AIError.consentRequired when route changed before retry")
        } catch let error as AIError {
            XCTAssertEqual(error, .consentRequired)
        }

        var calls = await client.calls
        XCTAssertEqual(calls.count, 1)

        let customConsent = try PoseRunConsent(photoID: photo.id, preflight: pf2, route: customRoute)
        let candidateSet = try await coordinator.runPose(photoID: photo.id, consent: customConsent)
        let outcome = try await coordinator.adopt(candidateID: try XCTUnwrap(candidateSet.candidates.first?.id), photoID: photo.id)
        guard case .enhanced(let filename, _) = outcome else {
            return XCTFail("Expected .enhanced on custom route")
        }

        calls = await client.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[1].route, customRoute)
        XCTAssertTrue(filename.hasSuffix(".png"))
    }

    func testRetryUsesUpdatedIntentAndReplacedOriginalBytes() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 240, height: 320)
        )
        let cand = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 240, height: 320)
        )
        let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]

        let client = RecordingImageEnhancingClient { index, _ in
            if index == 0 {
                throw AIError.offline
            }
            return EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")
        }
        let coordinator = makeV4Coordinator(
            analyzer: PosePipelineFixtures.makeMatchingAnalyzer(
                [(orig.analyzed.image.cgImage, orig.analyzed.analysis), (cand.analyzed.image.cgImage, cand.analyzed.analysis)],
                fallback: orig.analyzed.analysis
            ),
            client: client
        )

        let pf1 = try await coordinator.preflightPose(photoID: photo.id)
        let consent1 = try PoseRunConsent(photoID: photo.id, preflight: pf1, route: .direct)
        do {
            _ = try await coordinator.runPose(photoID: photo.id, consent: consent1)
            return XCTFail("Expected AIError.offline")
        } catch let error as AIError {
            XCTAssertEqual(error, .offline)
        }

        libraryStore.setPoseIntent(photo: photo.id, enabled: true, intent: .arrange)
        let pf2 = try await coordinator.preflightPose(photoID: photo.id)
        let consent2 = try PoseRunConsent(photoID: photo.id, preflight: pf2, route: .direct)
        let set2 = try await coordinator.runPose(photoID: photo.id, consent: consent2)
        let outcome = try await coordinator.adopt(candidateID: try XCTUnwrap(set2.candidates.first?.id), photoID: photo.id)
        guard case .enhanced(_, let fp) = outcome else {
            return XCTFail("Expected .enhanced after intent change")
        }
        XCTAssertEqual(fp, EnhancementCoordinator.makePoseFingerprint(originalData: orig.pngData, intent: .arrange))
        var calls = await client.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(calls[1].prompt.contains("優化擺姿"))

        let photo2 = try libraryStore.add(imageDataList: [orig.pngData])[0]
        let replacedOrig = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 200, height: 280)
        )
        let client2 = RecordingImageEnhancingClient { index, _ in
            if index == 0 {
                throw AIError.offline
            }
            return EnhancedImageResult(imageData: replacedOrig.pngData, mimeType: "image/png")
        }
        let coordinator2 = makeV4Coordinator(
            analyzer: PosePipelineFixtures.makeMatchingAnalyzer(
                [(orig.analyzed.image.cgImage, orig.analyzed.analysis), (replacedOrig.analyzed.image.cgImage, replacedOrig.analyzed.analysis)],
                fallback: replacedOrig.analyzed.analysis
            ),
            client: client2
        )

        let pfA = try await coordinator2.preflightPose(photoID: photo2.id)
        let consentA = try PoseRunConsent(photoID: photo2.id, preflight: pfA, route: .direct)
        do {
            _ = try await coordinator2.runPose(photoID: photo2.id, consent: consentA)
            return XCTFail("Expected AIError.offline for photo2")
        } catch let error as AIError {
            XCTAssertEqual(error, .offline)
        }

        try replacedOrig.pngData.write(to: storage.originalURL(for: photo2.originalFilename), options: [.atomic])
        let pfB = try await coordinator2.preflightPose(photoID: photo2.id)
        let consentB = try PoseRunConsent(photoID: photo2.id, preflight: pfB, route: .direct)
        let setB = try await coordinator2.runPose(photoID: photo2.id, consent: consentB)
        let outcome2 = try await coordinator2.adopt(candidateID: try XCTUnwrap(setB.candidates.first?.id), photoID: photo2.id)
        guard case .enhanced(_, let fp2) = outcome2 else {
            return XCTFail("Expected .enhanced")
        }
        XCTAssertEqual(
            fp2,
            EnhancementCoordinator.makePoseFingerprint(originalData: replacedOrig.pngData, intent: .posture)
        )
        calls = await client2.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(ImageMetadata.dimensions(of: calls[1].imageData), ImageDimensions(width: 200, height: 280))
    }

    func testLegacyMergedFingerprintNotReusedWhileProtectedPoseCacheReused() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 240, height: 320)
        )
        let cand = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 240, height: 320)
        )
        let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]

        let imageDigest = SHA256.hash(data: orig.pngData).map { String(format: "%02x", $0) }.joined()
        let legacyMergedRaw = "\(imageDigest)|pipeline=v2|pose:posture|pv=3|\(GeminiImageClient.modelName)|\(GeminiImageClient.apiRevision)"
        let legacyMergedFP = SHA256.hash(data: Data(legacyMergedRaw.utf8)).map { String(format: "%02x", $0) }.joined()
        let legacyData = TestFixtures.makeImageData(width: 240, height: 320, color: .gray)
        let legacyFile = try storage.saveProcessed(
            data: legacyData, photoID: photo.id, fingerprint: legacyMergedFP, fileExtension: "jpg"
        )
        libraryStore.attachProcessedResult(photoID: photo.id, processedFilename: legacyFile, fingerprint: legacyMergedFP)

        let client = RecordingImageEnhancingClient(
            responses: [EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")]
        )
        let coordinator = makeV4Coordinator(
            analyzer: PosePipelineFixtures.makeMatchingAnalyzer(
                [(orig.analyzed.image.cgImage, orig.analyzed.analysis), (cand.analyzed.image.cgImage, cand.analyzed.analysis)],
                fallback: orig.analyzed.analysis
            ),
            client: client
        )

        let pf = try await coordinator.preflightPose(photoID: photo.id)
        let consent = try PoseRunConsent(photoID: photo.id, preflight: pf, route: .direct)
        let set = try await coordinator.runPose(photoID: photo.id, consent: consent)
        let outcome = try await coordinator.adopt(candidateID: try XCTUnwrap(set.candidates.first?.id), photoID: photo.id)
        guard case .enhanced(let newFile, let newFP) = outcome else {
            return XCTFail("Expected .enhanced rather than reusing legacy cache")
        }
        XCTAssertNotEqual(newFP, legacyMergedFP)
        XCTAssertNotEqual(newFile, legacyFile)

        let cachedPreflight = try await coordinator.preflightPose(photoID: photo.id)
        XCTAssertEqual(cachedPreflight, .cached(processedFilename: newFile, fingerprint: newFP))
        let calls = await client.calls
        XCTAssertEqual(calls.count, 1)
    }

    func testLegacyQualityExpandOnlyMakesZeroRequestsAndMixedNeedsPoseRequests() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 240, height: 320)
        )
        let cand = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 240, height: 320)
        )
        let qeOnlyID = UUID()
        let mixedID = UUID()
        let qeOrig = try storage.saveOriginal(data: orig.pngData, preferredExtension: "png", id: qeOnlyID)
        let mixedOrig = try storage.saveOriginal(data: orig.pngData, preferredExtension: "png", id: mixedID)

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

        let client = RecordingImageEnhancingClient(
            responses: [EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")]
        )
        let coordinator = makeV4Coordinator(
            store: legacyStore,
            analyzer: PosePipelineFixtures.makeMatchingAnalyzer(
                [(orig.analyzed.image.cgImage, orig.analyzed.analysis), (cand.analyzed.image.cgImage, cand.analyzed.analysis)],
                fallback: orig.analyzed.analysis
            ),
            client: client
        )

        let qePreflight = try await coordinator.preflightPose(photoID: qeOnlyID)
        XCTAssertEqual(qePreflight, .skipped(reasons: [.poseDisabled], suggestion: nil))
        XCTAssertEqual(qePreflight.maxRequests, 0)

        let mixedPreflight = try await coordinator.preflightPose(photoID: mixedID)
        guard case .needsRequests(let intent, _, let maxRequests, _) = mixedPreflight else {
            return XCTFail("Expected .needsRequests for legacy mixed options")
        }
        XCTAssertEqual(intent, .posture)
        XCTAssertEqual(maxRequests, PoseIntent.posture.maxRequestsPerPhoto)

        let consent = try PoseRunConsent(photoID: mixedID, preflight: mixedPreflight, route: .direct)
        let set = try await coordinator.runPose(photoID: mixedID, consent: consent)
        let outcome = try await coordinator.adopt(candidateID: try XCTUnwrap(set.candidates.first?.id), photoID: mixedID)
        guard case .enhanced = outcome else {
            return XCTFail("Expected .enhanced for legacy mixed options")
        }
        let calls = await client.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertFalse(calls[0].expandToFourByThree)
        XCTAssertFalse(calls[0].prompt.contains("肩膊以下"))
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
        let legacyDigest = EnhancementCoordinator.sha256Hex(for: orig.pngData)
        let legacyFP = EnhancementCoordinator.sha256Hex(
            for: Data("\(legacyDigest)|pipeline=v3|pose:posture|pv=3|\(GeminiImageClient.modelName)|\(GeminiImageClient.apiRevision)".utf8)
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
