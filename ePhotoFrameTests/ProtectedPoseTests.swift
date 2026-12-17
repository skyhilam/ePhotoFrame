import CoreGraphics
import CryptoKit
import ImageIO
import UIKit
import XCTest
@testable import ePhotoFrame

@MainActor
final class ProtectedPoseTests: XCTestCase {
    private var tempDir: URL!
    private var storage: PhotoStorage!
    private var libraryStore: LibraryStore!
    private var keyStore: InMemoryAPIKeyStore!
    private var routeStore: InMemoryGeminiEndpointStore!

    override func setUp() async throws {
        tempDir = try TestFixtures.makeTemporaryDirectory(prefix: "ProtectedPoseTests")
        storage = PhotoStorage(baseDirectory: tempDir)
        libraryStore = LibraryStore(storage: storage)
        keyStore = InMemoryAPIKeyStore(initialKey: "AIza-TEST-PROTECTED-POSE")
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

    func testOrientedOriginalsEXIF6RotationAndEXIF5And2MirrorsDecodeUprightAndOutputCorrectSize() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 240, height: 320)
        )
        let cand = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 240, height: 320)
        )

        let orientations: [CGImagePropertyOrientation] = [.right, .leftMirrored, .upMirrored]
        for orientation in orientations {
            let orientedData = try TestFixtures.makeOrientedData(
                fromUpright: orig.analyzed.image.cgImage,
                orientation: orientation,
                format: .png
            )
            XCTAssertEqual(OrientedImageCodec.orientation(of: orientedData), orientation)

            let photo = try libraryStore.add(imageDataList: [orientedData])[0]
            let decodedOriented = try OrientedImageCodec.decodeUpright(from: orientedData)
            let analyzer = PosePipelineFixtures.makeMatchingAnalyzer(
                [
                    (decodedOriented.cgImage, orig.analyzed.analysis),
                    (cand.analyzed.image.cgImage, cand.analyzed.analysis)
                ],
                fallback: orig.analyzed.analysis
            )
            let client = RecordingImageEnhancingClient(
                responses: [EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")]
            )
            let structuredClient = PosePipelineFixtures.makeDefaultStructuredClient()
            let coordinator = EnhancementCoordinator(
                libraryStore: libraryStore,
                apiKeyStore: keyStore,
                routeStore: routeStore,
                planner: EnhancementPlanner(bodyAnalyzer: analyzer),
                client: client,
                structuredClient: structuredClient
            )

            let preflight = try await coordinator.preflightPose(photoID: photo.id)
            let consent = try PoseRunConsent(photoID: photo.id, preflight: preflight, route: .direct)
            let candidateSet = try await coordinator.runPose(photoID: photo.id, consent: consent)
            let candidateID = try XCTUnwrap(candidateSet.candidates.first?.id)
            let outcome = try await coordinator.adopt(candidateID: candidateID, photoID: photo.id)
            guard case .enhanced(let filename, _) = outcome else {
                return XCTFail("Expected .enhanced for orientation \(orientation.rawValue)")
            }

            // 分析器收到的必須是直立 240x320 圖
            let firstAnalyzed = try XCTUnwrap(analyzer.recordedImages.first)
            XCTAssertEqual(firstAnalyzed.width, 240)
            XCTAssertEqual(firstAnalyzed.height, 320)

            let calls = await client.calls
            let uploadedImageData = try XCTUnwrap(calls.first?.imageData)
            let uploaded = try OrientedImageCodec.decodeUpright(from: uploadedImageData)
            XCTAssertEqual(uploaded.width, 240)
            XCTAssertEqual(uploaded.height, 320)
            XCTAssertEqual(OrientedImageCodec.orientation(of: uploadedImageData), .up)

            let savedBytes = try storage.loadProcessedData(filename: filename)
            XCTAssertEqual(OrientedImageCodec.orientation(of: savedBytes), .up)
            let savedUpright = try OrientedImageCodec.decodeUpright(from: savedBytes)
            XCTAssertEqual(savedUpright.width, 240)
            XCTAssertEqual(savedUpright.height, 320)
        }
    }

    func testUnsafeModelOutputsRejectWithoutSavingAndPreservePreviousProcessedFile() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(width: 240, height: 320)
        )
        let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]
        let existingEditBytes = TestFixtures.makeImageData(width: 240, height: 320, color: .gray, format: .png)
        let existingFilename = try storage.saveProcessed(
            data: existingEditBytes,
            photoID: photo.id,
            fingerprint: "prev-fp",
            fileExtension: "png"
        )
        let prevSig = ProtectedPoseSignature.make(intent: .posture, editorPromptVersion: 0)
        libraryStore.attachProtectedPoseResult(
            photoID: photo.id,
            processedFilename: existingFilename,
            fingerprint: "prev-fp",
            signature: prevSig
        )

        let wrongAspectOutput = TestFixtures.makeImageData(width: 400, height: 200, color: .systemRed, format: .jpeg)
        let analyzer = PosePipelineFixtures.makeMatchingAnalyzer(
            [(orig.analyzed.image.cgImage, orig.analyzed.analysis)],
            fallback: orig.analyzed.analysis
        )
        let structuredClient = PosePipelineFixtures.makeDefaultStructuredClient()
        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(bodyAnalyzer: analyzer),
            client: RecordingImageEnhancingClient(responses: [
                EnhancedImageResult(imageData: wrongAspectOutput, mimeType: "image/jpeg")
            ]),
            structuredClient: structuredClient
        )

        let preflight = try await coordinator.preflightPose(photoID: photo.id)
        let consent = try PoseRunConsent(photoID: photo.id, preflight: preflight, route: .direct)
        do {
            _ = try await coordinator.runPose(photoID: photo.id, consent: consent)
            XCTFail("Expected mismatched aspect ratio candidate set to fail")
        } catch {
            // Expected rejection
        }

        let stored = try XCTUnwrap(libraryStore.photos.first(where: { $0.id == photo.id }))
        XCTAssertEqual(stored.processedFilename, existingFilename)
        XCTAssertEqual(stored.processedFingerprint, "prev-fp")
        XCTAssertEqual(stored.processedOrigin, .protectedPose(signature: prevSig))
        XCTAssertEqual(processedFilesOnDisk(), [existingFilename])
        XCTAssertEqual(try storage.loadProcessedData(filename: existingFilename), existingEditBytes)
    }

    func testOldV2LegacyV3AndLocalCachesAreNeverTreatedAsCached() async throws {
        let original = TestFixtures.makePortraitSceneData(width: 240, height: 320)
        let photos = try libraryStore.add(imageDataList: [original, original, original])
        let v2Photo = photos[0]
        let v3Photo = photos[1]
        let legacyPhoto = photos[2]

        let digest = EnhancementCoordinator.sha256Hex(for: original)
        let v2FP = EnhancementCoordinator.sha256Hex(
            for: Data("\(digest)|pipeline=v2|pose:posture|pv=3|\(GeminiImageClient.modelName)|\(GeminiImageClient.apiRevision)".utf8)
        )
        let v2File = try storage.saveProcessed(data: original, photoID: v2Photo.id, fingerprint: v2FP, fileExtension: "png")
        libraryStore.attachProtectedPoseResult(
            photoID: v2Photo.id,
            processedFilename: v2File,
            fingerprint: v2FP,
            signature: ProtectedPoseSignature.make(styles: [.posture], pipelineVersion: 2, promptVersion: 3)
        )

        let v3Sig = ProtectedPoseSignature.make(styles: [.posture], pipelineVersion: 3, promptVersion: 3)
        let v3File = try storage.saveProcessed(data: original, photoID: v3Photo.id, fingerprint: "v3-fp", fileExtension: "png")
        libraryStore.attachProtectedPoseResult(
            photoID: v3Photo.id,
            processedFilename: v3File,
            fingerprint: "v3-fp",
            signature: v3Sig
        )

        let v4MatchingFP = EnhancementCoordinator.makePoseFingerprint(originalData: original, intent: .posture)
        let legacyFile = try storage.saveProcessed(data: original, photoID: legacyPhoto.id, fingerprint: v4MatchingFP, fileExtension: "jpg")
        var editedPhotos = libraryStore.photos
        editedPhotos[2].processedFilename = legacyFile
        editedPhotos[2].processedFingerprint = v4MatchingFP
        editedPhotos[2].processedOrigin = .legacyLocal
        try storage.save(LibraryManifest(
            selectedPhotoID: libraryStore.selectedPhotoID,
            aiSettings: libraryStore.aiSettings,
            photos: editedPhotos
        ))
        libraryStore = LibraryStore(storage: storage)

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(bodyAnalyzer: ControllablePoseBodyAnalyzer(analysis: PoseAnalysisFixtures.makeAnalysis())),
            client: RecordingImageEnhancingClient(),
            structuredClient: PosePipelineFixtures.makeDefaultStructuredClient()
        )

        for (label, photo) in [("v2", v2Photo), ("v3", v3Photo), ("legacyLocal", legacyPhoto)] {
            let pf = try await coordinator.preflightPose(photoID: photo.id)
            guard case .needsRequests(let intent, _, let maxRequests, _) = pf else {
                return XCTFail("Expected .needsRequests for \(label), got \(pf)")
            }
            XCTAssertEqual(intent, .posture)
            XCTAssertEqual(maxRequests, PoseIntent.posture.maxRequestsPerPhoto)
        }
    }

    func testLegacyQualityExpandOnlyZeroRequestsAndLegacyMixedNeedsPoseRequests() async throws {
        let original = TestFixtures.makePortraitSceneData(width: 240, height: 320)
        let qeID = UUID()
        let mixedID = UUID()
        let qeOrig = try storage.saveOriginal(data: original, preferredExtension: "png", id: qeID)
        let mixedOrig = try storage.saveOriginal(data: original, preferredExtension: "png", id: mixedID)

        let manifestJSON = """
        {
          "schemaVersion": 1,
          "aiSettings": {
            "masterEnabled": true,
            "batchOptions": { "quality": false, "expand": false, "pose": true, "poseStyles": ["posture"] }
          },
          "photos": [
            {
              "id": "\(qeID.uuidString)",
              "createdAt": "2026-01-01T00:00:00Z",
              "originalFilename": "\(qeOrig)",
              "options": { "quality": true, "expand": true, "pose": false, "poseStyles": ["posture"] },
              "isCustomized": true
            },
            {
              "id": "\(mixedID.uuidString)",
              "createdAt": "2026-01-01T00:00:01Z",
              "originalFilename": "\(mixedOrig)",
              "options": { "quality": true, "expand": true, "pose": true, "poseStyles": ["posture"] },
              "isCustomized": true
            }
          ]
        }
        """
        try Data(manifestJSON.utf8).write(to: storage.libraryFileURL, options: [.atomic])
        let legacyStore = LibraryStore(storage: storage)

        let coordinator = EnhancementCoordinator(
            libraryStore: legacyStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(bodyAnalyzer: ControllablePoseBodyAnalyzer(analysis: PoseAnalysisFixtures.makeAnalysis())),
            client: RecordingImageEnhancingClient(),
            structuredClient: RecordingStructuredVisionClient { _, _ in PosePipelineFixtures.makeValidPlan() }
        )

        let qePreflight = try await coordinator.preflightPose(photoID: qeID)
        guard case .skipped = qePreflight else {
            return XCTFail("Expected .skipped for legacy quality/expand only, got \(qePreflight)")
        }
        XCTAssertEqual(qePreflight.maxRequests, 0)

        let mixedPreflight = try await coordinator.preflightPose(photoID: mixedID)
        guard case .needsRequests(let intent, _, let maxRequests, _) = mixedPreflight else {
            return XCTFail("Expected .needsRequests for legacy mixed options, got \(mixedPreflight)")
        }
        XCTAssertEqual(intent, .posture)
        XCTAssertEqual(maxRequests, PoseIntent.posture.maxRequestsPerPhoto)
    }

    func testRealVisionPoseAnalyzersSafelyHandleBlankSyntheticImageWithoutCrashing() async throws {
        let blankLandscape = TestFixtures.makeImageData(width: 320, height: 240, color: .systemTeal, format: .png)
        let photo = try libraryStore.add(imageDataList: [blankLandscape])[0]

        let client = RecordingImageEnhancingClient()
        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(bodyAnalyzer: VisionPoseBodyAnalyzer()),
            client: client,
            structuredClient: RecordingStructuredVisionClient { _, _ in PosePipelineFixtures.makeValidPlan() }
        )

        let preflight = try await coordinator.preflightPose(photoID: photo.id)
        guard case .skipped(let reasons, _) = preflight else {
            return XCTFail("Blank synthetic image must safely skip without calling API, got \(preflight)")
        }
        XCTAssertTrue(
            reasons.contains(.noPerson) || reasons.contains(.analysisUnavailable),
            "Expected noPerson or analysisUnavailable, got \(reasons)"
        )

        let calls = await client.calls
        XCTAssertEqual(calls.count, 0)
    }

    func testPreflightPoseCachesBodyAnalysisForRunPoseSoOriginalIsNotReanalyzed() async throws {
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
        let structuredClient = PosePipelineFixtures.makeDefaultStructuredClient()
        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(bodyAnalyzer: analyzer),
            client: client,
            structuredClient: structuredClient
        )

        let preflight = try await coordinator.preflightPose(photoID: photo.id)
        guard case .needsRequests = preflight else {
            return XCTFail("Expected .needsRequests, got \(preflight)")
        }
        XCTAssertEqual(analyzer.callCount, 1)

        let consent = try PoseRunConsent(photoID: photo.id, preflight: preflight, route: .direct)
        let candidateSet = try await coordinator.runPose(photoID: photo.id, consent: consent)
        XCTAssertEqual(candidateSet.candidates.count, 1)
        // preflightPose 已暫存 (photoID, 原相摘要)，runPose 不會重跑原相分析，僅於候選圖驗證呼叫第 2 次分析
        XCTAssertEqual(analyzer.callCount, 2)
        let calls = await client.calls
        XCTAssertEqual(calls.count, 1)
    }

    func testOrientedDecoderMatchesAllEightEXIFOrientations() throws {
        let upright = TestFixtures.makePortraitSceneData(
            width: 120,
            height: 160,
            backgroundColor: UIColor(red: 0.1, green: 0.3, blue: 0.7, alpha: 1.0),
            rightBackgroundColor: UIColor(red: 0.9, green: 0.8, blue: 0.2, alpha: 1.0),
            format: .png
        )
        let ref = try OrientedImageCodec.decodeUpright(from: upright)
        let allOrientations: [CGImagePropertyOrientation] = [
            .up, .upMirrored, .down, .downMirrored, .leftMirrored, .right, .rightMirrored, .left
        ]

        for orientation in allOrientations {
            let encoded = try TestFixtures.makeOrientedData(fromUpright: ref.cgImage, orientation: orientation, format: .png)
            let decoded = try OrientedImageCodec.decodeUpright(from: encoded)
            XCTAssertEqual(decoded.width, ref.width, "width mismatch for orientation \(orientation.rawValue)")
            XCTAssertEqual(decoded.height, ref.height, "height mismatch for orientation \(orientation.rawValue)")
            XCTAssertEqual(decoded.rgbaBytes, ref.rgbaBytes, "pixel mismatch for orientation \(orientation.rawValue)")
        }
    }
}
