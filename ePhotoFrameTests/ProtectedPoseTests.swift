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

    private struct RGBAPixel: Equatable {
        let r: UInt8
        let g: UInt8
        let b: UInt8
        let a: UInt8
    }

    private func rgbaPixel(in image: UprightRGBAImage, x: Int, y: Int) -> RGBAPixel {
        let offset = y * image.bytesPerRow + x * 4
        return image.rgbaBytes.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self).baseAddress!
            return RGBAPixel(r: ptr[offset], g: ptr[offset + 1], b: ptr[offset + 2], a: ptr[offset + 3])
        }
    }

    func testSavedPNGPreservesProtectedHeadPixelsByteForByteWhileUpdatingBody() async throws {
        let originalData = TestFixtures.makePortraitSceneData(
            width: 240,
            height: 320,
            backgroundColor: UIColor(red: 0.16, green: 0.24, blue: 0.38, alpha: 1.0),
            rightBackgroundColor: UIColor(red: 0.72, green: 0.64, blue: 0.50, alpha: 1.0),
            headColor: UIColor(red: 0.90, green: 0.72, blue: 0.60, alpha: 1.0),
            bodyColor: UIColor(red: 0.20, green: 0.45, blue: 0.32, alpha: 1.0),
            format: .png
        )
        let photo = try libraryStore.add(imageDataList: [originalData])[0]

        let detector = ControllablePoseSubjectDetector.singlePerson
        // 假 client 故意把頭面區塗成洋紅色，身體區改為亮綠色
        let client = PosePaintingImageClient(
            headColor: UIColor(red: 1.0, green: 0.0, blue: 1.0, alpha: 1.0),
            bodyColor: UIColor(red: 0.10, green: 0.90, blue: 0.25, alpha: 1.0),
            format: .png
        )

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(subjectDetector: detector),
            client: client
        )

        let outcome = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
        guard case .enhanced(let filename, let fingerprint) = outcome else {
            return XCTFail("Expected .enhanced, got \(outcome)")
        }
        XCTAssertTrue(filename.hasSuffix(".png"))
        XCTAssertEqual(libraryStore.photos[0].processedFilename, filename)
        XCTAssertEqual(libraryStore.photos[0].processedFingerprint, fingerprint)
        XCTAssertEqual(
            libraryStore.photos[0].processedOrigin,
            .protectedPose(signature: ProtectedPoseSignature.make(styles: [.posture]))
        )

        // 從磁碟讀回並解碼比較每個受保護頭面位元組及身體區
        let savedBytes = try storage.loadProcessedData(filename: filename)
        XCTAssertEqual(OrientedImageCodec.orientation(of: savedBytes), .up)

        let originalUpright = try OrientedImageCodec.decodeUpright(from: originalData)
        let savedUpright = try OrientedImageCodec.decodeUpright(from: savedBytes)
        XCTAssertEqual(savedUpright.width, originalUpright.width)
        XCTAssertEqual(savedUpright.height, originalUpright.height)

        let regions = PoseSubjectDetection.defaultRegions
        let (protectedPx, bodyPx) = ProtectedPoseCompositor.pixelRegions(
            from: regions,
            width: originalUpright.width,
            height: originalUpright.height
        )

        // 1. 頭面保護區及身體區以外全部逐位元組相同（絕不被假 client 塗成洋紅色）
        for y in 0..<originalUpright.height {
            for x in 0..<originalUpright.width {
                if bodyPx.contains(x: x, y: y) { continue }
                let orig = rgbaPixel(in: originalUpright, x: x, y: y)
                let saved = rgbaPixel(in: savedUpright, x: x, y: y)
                if orig != saved {
                    return XCTFail("Pixel mismatch outside body at (\(x), \(y)): orig=\(orig) saved=\(saved)")
                }
            }
        }

        // 2. 身體區內部確實更新為綠色，並存在柔和過渡漸變帶
        let centerX = (bodyPx.minX + bodyPx.maxX) / 2
        let centerY = (bodyPx.minY + bodyPx.maxY) / 2
        let origBody = rgbaPixel(in: originalUpright, x: centerX, y: centerY)
        let savedBody = rgbaPixel(in: savedUpright, x: centerX, y: centerY)
        XCTAssertNotEqual(savedBody, origBody)
        XCTAssertGreaterThan(Int(savedBody.g), 200)

        // 檢查保護區與身體區交界（僅在身體區內）並非硬切變
        let seamRowOrig = rgbaPixel(in: originalUpright, x: centerX, y: bodyPx.minY)
        let seamRowSaved = rgbaPixel(in: savedUpright, x: centerX, y: bodyPx.minY)
        XCTAssertEqual(seamRowSaved, seamRowOrig)
        XCTAssertEqual(protectedPx.maxY, bodyPx.minY)

        let transitionRow = min(bodyPx.maxY - 1, bodyPx.minY + 3)
        let transitionSaved = rgbaPixel(in: savedUpright, x: centerX, y: transitionRow)
        XCTAssertNotEqual(transitionSaved, seamRowOrig)
        XCTAssertNotEqual(transitionSaved, savedBody)
    }

    func testOrientedOriginalsEXIF6RotationAndEXIF5And2MirrorsDecodeUprightAndOutputCorrectSize() async throws {
        let uprightData = TestFixtures.makePortraitSceneData(
            width: 240,
            height: 320,
            backgroundColor: UIColor(red: 0.12, green: 0.22, blue: 0.48, alpha: 1.0),
            rightBackgroundColor: UIColor(red: 0.85, green: 0.72, blue: 0.30, alpha: 1.0),
            format: .png
        )
        let uprightRef = try OrientedImageCodec.decodeUpright(from: uprightData)

        let orientations: [CGImagePropertyOrientation] = [.right, .leftMirrored, .upMirrored]
        for orientation in orientations {
            let orientedData = try TestFixtures.makeOrientedData(
                fromUpright: uprightRef.cgImage,
                orientation: orientation,
                format: .png
            )
            XCTAssertEqual(OrientedImageCodec.orientation(of: orientedData), orientation)

            let photo = try libraryStore.add(imageDataList: [orientedData])[0]
            let detector = ControllablePoseSubjectDetector.singlePerson
            let client = PosePaintingImageClient(headColor: .magenta, bodyColor: .systemGreen, format: .png)
            let coordinator = EnhancementCoordinator(
                libraryStore: libraryStore,
                apiKeyStore: keyStore,
                routeStore: routeStore,
                planner: EnhancementPlanner(subjectDetector: detector),
                client: client
            )

            let outcome = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
            guard case .enhanced(let filename, _) = outcome else {
                return XCTFail("Expected .enhanced for orientation \(orientation.rawValue)")
            }

            // 偵測器收到的必須是直立 240x320 圖，且左側保持深藍、右側保持金黃（無旋轉或左右鏡像反轉）
            let firstDetected = try XCTUnwrap(detector.recordedImages.first)
            XCTAssertEqual(firstDetected.width, 240)
            XCTAssertEqual(firstDetected.height, 320)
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

            // 驗證直立左上角與右上角像素分別符合原直立圖左藍右黃，且頭面保護區逐位元組相同
            let leftBgSaved = rgbaPixel(in: savedUpright, x: 10, y: 10)
            let rightBgSaved = rgbaPixel(in: savedUpright, x: 230, y: 10)
            XCTAssertGreaterThan(Int(leftBgSaved.b), Int(leftBgSaved.r))
            XCTAssertGreaterThan(Int(rightBgSaved.r), Int(rightBgSaved.b))

            let (_, bodyPx) = ProtectedPoseCompositor.pixelRegions(
                from: PoseSubjectDetection.defaultRegions,
                width: 240,
                height: 320
            )
            for y in 0..<320 {
                for x in 0..<240 where !bodyPx.contains(x: x, y: y) {
                    XCTAssertEqual(rgbaPixel(in: savedUpright, x: x, y: y), rgbaPixel(in: uprightRef, x: x, y: y))
                }
            }
        }
    }

    func testIneligibleScenesAndDetectionErrorMakeZeroRequestsAndExplainSkipReasons() async throws {
        let image = TestFixtures.makePortraitSceneData(width: 240, height: 320)
        let scenarios: [(String, ControllablePoseSubjectDetector.Outcome, EnhancementSkipReason)] = [
            (
                "無人",
                .success(PoseSubjectDetection(faces: [], humans: [])),
                .noPersonDetected
            ),
            (
                "多人（兩個人物框）",
                .success(PoseSubjectDetection(
                    faces: [DetectedSubjectBox(boundingBox: PoseSubjectDetection.defaultFaceBox, confidence: 0.95)],
                    humans: [
                        DetectedSubjectBox(boundingBox: CGRect(x: 0.1, y: 0.1, width: 0.35, height: 0.8), confidence: 0.95),
                        DetectedSubjectBox(boundingBox: CGRect(x: 0.55, y: 0.1, width: 0.35, height: 0.8), confidence: 0.90)
                    ]
                )),
                .multiplePeople
            ),
            (
                "多人（兩張臉）",
                .success(PoseSubjectDetection(
                    faces: [
                        DetectedSubjectBox(boundingBox: PoseSubjectDetection.defaultFaceBox, confidence: 0.95),
                        DetectedSubjectBox(boundingBox: CGRect(x: 0.70, y: 0.70, width: 0.12, height: 0.12), confidence: 0.88)
                    ],
                    humans: [DetectedSubjectBox(boundingBox: PoseSubjectDetection.defaultHumanBox, confidence: 0.95)]
                )),
                .multiplePeople
            ),
            (
                "臉不明（太細 < 4%）",
                .success(PoseSubjectDetection(
                    faces: [DetectedSubjectBox(boundingBox: CGRect(x: 0.45, y: 0.80, width: 0.05, height: 0.025), confidence: 0.90)],
                    humans: [DetectedSubjectBox(boundingBox: PoseSubjectDetection.defaultHumanBox, confidence: 0.95)]
                )),
                .faceUnclear
            ),
            (
                "臉不明（有身無臉）",
                .success(PoseSubjectDetection(
                    faces: [],
                    humans: [DetectedSubjectBox(boundingBox: PoseSubjectDetection.defaultHumanBox, confidence: 0.95)]
                )),
                .faceUnclear
            ),
            (
                "無身體（大頭照）",
                .success(PoseSubjectDetection(
                    faces: [DetectedSubjectBox(boundingBox: CGRect(x: 0.25, y: 0.30, width: 0.50, height: 0.50), confidence: 0.95)],
                    humans: [DetectedSubjectBox(boundingBox: CGRect(x: 0.15, y: 0.10, width: 0.70, height: 0.85), confidence: 0.95)]
                )),
                .noEditableBody
            ),
            (
                "偵測出錯",
                .failure(PoseSubjectDetectionError.detectionFailed),
                .detectionUnavailable
            )
        ]

        for (label, outcome, expectedReason) in scenarios {
            let photo = try libraryStore.add(imageDataList: [image])[0]
            let detector = ControllablePoseSubjectDetector(outcomes: [outcome])
            let client = PosePaintingImageClient()
            let coordinator = EnhancementCoordinator(
                libraryStore: libraryStore,
                apiKeyStore: keyStore,
                routeStore: routeStore,
                planner: EnhancementPlanner(subjectDetector: detector),
                client: client
            )

            let preflight = try await coordinator.preflight(photoID: photo.id)
            XCTAssertEqual(preflight, .skipped(reasons: [expectedReason]), "preflight mismatch for \(label)")

            let enhanceOutcome = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
            XCTAssertEqual(enhanceOutcome, .usedOriginal(reasons: [expectedReason]), "enhance mismatch for \(label)")

            let calls = await client.calls
            XCTAssertEqual(calls.count, 0, "Client must not be called for \(label)")
            XCTAssertFalse(expectedReason.explanation.isEmpty)
        }
    }

    func testRejectsMismatchedAspectRatioWithoutSaving() async throws {
        let original = TestFixtures.makeImageData(width: 240, height: 320, color: .systemBlue, format: .png)
        let photo = try libraryStore.add(imageDataList: [original])[0]

        let wrongAspectOutput = TestFixtures.makeImageData(width: 400, height: 200, color: .systemRed, format: .jpeg)
        let client = RecordingImageEnhancingClient(responses: [
            EnhancedImageResult(imageData: wrongAspectOutput, mimeType: "image/jpeg")
        ])

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(personDetector: RecordingPersonDetector(containsPerson: true)),
            client: client
        )

        do {
            _ = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
            XCTFail("Expected mismatched aspect ratio to be rejected")
        } catch let error as AIError {
            XCTAssertTrue(error.localizedDescription.contains("未有儲存"))
            XCTAssertTrue(error.localizedDescription.contains("可能已收費"))
        }

        let stored = try XCTUnwrap(libraryStore.photos.first(where: { $0.id == photo.id }))
        XCTAssertNil(stored.processedFilename)
        XCTAssertNil(stored.processedFingerprint)
        XCTAssertNil(stored.processedOrigin)
        XCTAssertTrue(processedFilesOnDisk().isEmpty)
    }

    func testUnsafeModelOutputsRejectAfterOneCallAndPreservePreviousProcessedFile() async throws {
        let original = TestFixtures.makePortraitSceneData(
            width: 240,
            height: 320,
            backgroundColor: UIColor(red: 0.14, green: 0.25, blue: 0.45, alpha: 1.0),
            rightBackgroundColor: UIColor(red: 0.85, green: 0.78, blue: 0.45, alpha: 1.0),
            format: .png
        )

        let existingEditBytes = TestFixtures.makeImageData(width: 240, height: 320, color: .gray, format: .png)

        let badCases: [(String, ControllablePoseSubjectDetector.Outcome, PosePaintingImageClient)] = [
            (
                "回圖比例改變",
                .success(.defaultSingleSubject),
                PosePaintingImageClient(overrideSize: CGSize(width: 320, height: 240))
            ),
            (
                "回圖出現兩張臉",
                .success(PoseSubjectDetection(
                    faces: [
                        DetectedSubjectBox(boundingBox: PoseSubjectDetection.defaultFaceBox, confidence: 0.95),
                        DetectedSubjectBox(boundingBox: CGRect(x: 0.65, y: 0.66, width: 0.18, height: 0.18), confidence: 0.90)
                    ],
                    humans: [DetectedSubjectBox(boundingBox: PoseSubjectDetection.defaultHumanBox, confidence: 0.95)]
                )),
                PosePaintingImageClient()
            ),
            (
                "回圖臉部移位",
                .success(PoseSubjectDetection(
                    faces: [DetectedSubjectBox(boundingBox: CGRect(x: 0.60, y: 0.66, width: 0.20, height: 0.18), confidence: 0.95)],
                    humans: [DetectedSubjectBox(boundingBox: PoseSubjectDetection.defaultHumanBox, confidence: 0.95)]
                )),
                PosePaintingImageClient()
            ),
            (
                "回圖背景移位",
                .success(.defaultSingleSubject),
                PosePaintingImageClient(backgroundShiftPixels: 80)
            )
        ]

        for (label, secondDetection, badClient) in badCases {
            let photo = try libraryStore.add(imageDataList: [original])[0]
            let oldName = try storage.saveProcessed(
                data: existingEditBytes,
                photoID: photo.id,
                fingerprint: "legacy-fp-\(photo.id.uuidString)",
                fileExtension: "png"
            )
            let manifestPhoto = libraryStore.photos.first(where: { $0.id == photo.id })!
            var updatedPhotos = libraryStore.photos
            let idx = updatedPhotos.firstIndex(where: { $0.id == photo.id })!
            updatedPhotos[idx].processedFilename = oldName
            updatedPhotos[idx].processedFingerprint = "legacy-fp-\(manifestPhoto.id.uuidString)"
            updatedPhotos[idx].processedOrigin = .legacyLocal
            try storage.save(LibraryManifest(
                selectedPhotoID: libraryStore.selectedPhotoID,
                aiSettings: libraryStore.aiSettings,
                photos: updatedPhotos
            ))
            libraryStore = LibraryStore(storage: storage)
            let beforeFiles = Set(processedFilesOnDisk())

            let detector = ControllablePoseSubjectDetector(
                first: .success(.defaultSingleSubject),
                second: secondDetection
            )
            let coordinator = EnhancementCoordinator(
                libraryStore: libraryStore,
                apiKeyStore: keyStore,
                routeStore: routeStore,
                planner: EnhancementPlanner(subjectDetector: detector),
                client: badClient
            )

            do {
                _ = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
                XCTFail("Expected unsafeResult failure for \(label)")
            } catch let error as AIError {
                guard case .unsafeResult = error else {
                    return XCTFail("Expected AIError.unsafeResult for \(label), got \(error)")
                }
                XCTAssertTrue(error.localizedDescription.contains("未有儲存"), "Missing unsaved note for \(label)")
                XCTAssertTrue(error.localizedDescription.contains("可能已收費"), "Missing billing note for \(label)")
                XCTAssertEqual(coordinator.lastFailure(for: photo.id)?.error, error)
            }

            let calls = await badClient.calls
            XCTAssertEqual(calls.count, 1, "Expected 1 client call for \(label)")

            let afterFiles = Set(processedFilesOnDisk())
            XCTAssertEqual(afterFiles, beforeFiles, "No new processed files should exist for \(label)")
            XCTAssertEqual(try storage.loadProcessedData(filename: oldName), existingEditBytes)

            let persistedPhoto = try XCTUnwrap(libraryStore.photos.first(where: { $0.id == photo.id }))
            XCTAssertEqual(persistedPhoto.processedFilename, oldName)
            XCTAssertEqual(persistedPhoto.processedOrigin, .legacyLocal)
        }
    }

    func testOldV2AndLegacyLocalCachesAreNeverTreatedAsCached() async throws {
        let original = TestFixtures.makePortraitSceneData(width: 240, height: 320)
        let photos = try libraryStore.add(imageDataList: [original, original])
        let v2Photo = photos[0]
        let legacyPhoto = photos[1]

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

        let currentFP = EnhancementCoordinator.makeFingerprint(originalData: original, steps: [.pose([.posture])])
        let legacyFile = try storage.saveProcessed(data: original, photoID: legacyPhoto.id, fingerprint: currentFP, fileExtension: "jpg")
        var editedPhotos = libraryStore.photos
        editedPhotos[1].processedFilename = legacyFile
        editedPhotos[1].processedFingerprint = currentFP
        editedPhotos[1].processedOrigin = .legacyLocal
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
            planner: EnhancementPlanner(subjectDetector: ControllablePoseSubjectDetector.singlePerson),
            client: PosePaintingImageClient()
        )

        let v2Preflight = try await coordinator.preflight(photoID: v2Photo.id)
        XCTAssertEqual(v2Preflight, .needsRequests(remainingSteps: [.pose([.posture])], totalSteps: 1, skippedReasons: []))

        let legacyPreflight = try await coordinator.preflight(photoID: legacyPhoto.id)
        XCTAssertEqual(legacyPreflight, .needsRequests(remainingSteps: [.pose([.posture])], totalSteps: 1, skippedReasons: []))
    }

    func testLegacyQualityExpandOnlyZeroRequestsAndLegacyMixedOneRequest() async throws {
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

        let client = PosePaintingImageClient()
        let coordinator = EnhancementCoordinator(
            libraryStore: legacyStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(subjectDetector: ControllablePoseSubjectDetector.singlePerson),
            client: client
        )

        let qeOutcome = try await coordinator.enhance(photoID: qeID, approvedRoute: .direct)
        XCTAssertEqual(qeOutcome, .usedOriginal(reasons: [.allOptionsDisabled]))
        let callsAfterQE = await client.calls
        XCTAssertEqual(callsAfterQE.count, 0)

        let mixedOutcome = try await coordinator.enhance(photoID: mixedID, approvedRoute: .direct)
        guard case .enhanced = mixedOutcome else {
            return XCTFail("Expected .enhanced for legacy mixed options")
        }
        let callsAfterMixed = await client.calls
        XCTAssertEqual(callsAfterMixed.count, 1)
        XCTAssertFalse(callsAfterMixed[0].expandToFourByThree)
    }

    func testRealVisionPoseSubjectDetectorSafelyHandlesBlankSyntheticImageWithoutCrashing() async throws {
        let blankLandscape = TestFixtures.makeImageData(width: 320, height: 240, color: .systemTeal, format: .png)
        let photo = try libraryStore.add(imageDataList: [blankLandscape])[0]

        let realDetector = VisionPoseSubjectDetector()
        let client = PosePaintingImageClient()
        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(subjectDetector: realDetector),
            client: client
        )

        let outcome = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
        switch outcome {
        case .usedOriginal(let reasons):
            XCTAssertTrue(
                reasons == [.noPersonDetected] || reasons == [.detectionUnavailable],
                "Expected noPersonDetected or detectionUnavailable, got \(reasons)"
            )
        default:
            XCTFail("Blank synthetic image must safely skip without calling API, got \(outcome)")
        }

        let calls = await client.calls
        XCTAssertEqual(calls.count, 0)
    }

    func testPreflightCachesAnalysisForEnhanceSoOriginalIsNotRedetected() async throws {
        let original = TestFixtures.makePortraitSceneData(width: 240, height: 320)
        let photo = try libraryStore.add(imageDataList: [original])[0]

        let detector = ControllablePoseSubjectDetector.singlePerson
        let client = PosePaintingImageClient()
        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(subjectDetector: detector),
            client: client
        )

        let preflight = try await coordinator.preflight(photoID: photo.id)
        XCTAssertEqual(
            preflight,
            .needsRequests(remainingSteps: [.pose([.posture])], totalSteps: 1, skippedReasons: [])
        )
        XCTAssertEqual(detector.callCount, 1)

        let outcome = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
        guard case .enhanced = outcome else {
            return XCTFail("Expected .enhanced")
        }
        // preflight 已暫存 (photoID, 原相摘要)，enhance 不會重跑原相偵測，僅於回圖驗證呼叫第 2 次偵測
        XCTAssertEqual(detector.callCount, 2)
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
