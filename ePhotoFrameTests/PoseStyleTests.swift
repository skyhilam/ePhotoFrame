import CryptoKit
import XCTest
@testable import ePhotoFrame

@MainActor
final class PoseStyleTests: XCTestCase {
    func testEditorOffersOnlyThreePoseIntentsWithPerPhotoEstimates() {
        XCTAssertEqual(EnhancementOptionKind.visibleCases, [.pose])
        XCTAssertFalse(EnhancementOptions.default.quality)
        XCTAssertFalse(EnhancementOptions.default.expand)
        XCTAssertEqual(EnhancementOptions.default.activePoseIntent, .posture)
        let choices = PoseIntent.allCases
        XCTAssertEqual(choices.map(\.title), ["矯正體態", "優化擺姿", "智能美姿"])
        XCTAssertEqual(choices.map(\.editorEstimate), ["預計 1 張候選", "預計 1 張候選", "預計 2 張候選"])
        XCTAssertEqual(choices.map(\.editorLimit), ["每張最多 3 次請求", "每張最多 3 次請求", "每張最多 5 次請求"])
        XCTAssertEqual(Set(choices.map(\.editorSummary)).count, 3)
        for intent in choices {
            XCTAssertFalse(intent.editorSummary.isEmpty)
            XCTAssertFalse(intent.editorSummary.contains("肩膊以下"))
            XCTAssertFalse(intent.subtitle.contains("肩膊以下"))
        }
    }

    func testIntentReplacementSurvivesRoundTripAndUndo() throws {
        let store = try makeTestLibrary()
        let photo = try XCTUnwrap(store.add(imageDataList: [TestFixtures.makeImageData(width: 64, height: 48)]).first)
        let edits = EditorEdits()
        for intent in [PoseIntent.arrange, .redesign, .posture] {
            edits.changePhotoPose(photo, intent: intent, in: store)
            let encoded = try JSONEncoder().encode(store.photos[0].options)
            let decoded = try JSONDecoder().decode(EnhancementOptions.self, from: encoded)
            XCTAssertEqual(decoded.activePoseIntent, intent)
            XCTAssertEqual(decoded.activePoseIntent?.candidateCount, intent.candidateCount)
        }
        edits.undo(store)
        XCTAssertEqual(store.photos[0].options.activePoseIntent, .redesign)
        edits.redo(store)
        XCTAssertEqual(store.photos[0].options.activePoseIntent, .posture)
    }

    func testLegacyOptionsReopenAtLowestIntentWithoutEnablingDisabledPhotos() throws {
        XCTAssertEqual(LibraryManifest.currentSchemaVersion, 1)
        let oldStyles = ["", "slim", "sculpt", "arrange", "posture", "arrange,slim,sculpt,posture"]
        for styles in oldStyles {
            for enabled in [false, true] {
                var legacy: [String: Any] = ["quality": true, "expand": true, "pose": enabled]
                if !styles.isEmpty { legacy["poseStyles"] = styles.components(separatedBy: ",") }
                let data = try JSONSerialization.data(withJSONObject: legacy)
                let decoded = try JSONDecoder().decode(EnhancementOptions.self, from: data)
                let reopened = try JSONDecoder().decode(EnhancementOptions.self, from: JSONEncoder().encode(decoded))
                for options in [decoded, reopened] {
                    XCTAssertEqual(options.poseIntent, .posture)
                    XCTAssertEqual(options.activePoseIntent, enabled ? .posture : nil)
                    XCTAssertEqual(options.hasAnyEnabled, enabled)
                    XCTAssertEqual(options.fingerprintComponent, enabled
                        ? EnhancementOptions.default.fingerprintComponent
                        : EnhancementOptions.allOff.fingerprintComponent)
                }
            }
        }
    }

    func testLegacyLibraryManifestJSONDecodesCleanlyWithDefaultPosture() throws {
        let photoID = UUID()
        let legacyManifestJSON = """
        {
          "schemaVersion": 1,
          "aiSettings": {
            "masterEnabled": true,
            "batchOptions": {
              "quality": true,
              "expand": true,
              "pose": true
            }
          },
          "photos": [
            {
              "id": "\(photoID.uuidString)",
              "createdAt": "2026-01-01T00:00:00Z",
              "originalFilename": "\(photoID.uuidString).jpg",
              "options": {
                "quality": true,
                "expand": false,
                "pose": false
              },
              "isCustomized": true
            }
          ]
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(LibraryManifest.self, from: Data(legacyManifestJSON.utf8))
        XCTAssertEqual(manifest.schemaVersion, 1)
        XCTAssertEqual(manifest.aiSettings.batchOptions.activePoseIntent, .posture)
        XCTAssertEqual(manifest.photos.count, 1)
        XCTAssertEqual(manifest.photos[0].options.pose, false)
        XCTAssertEqual(manifest.photos[0].options.poseIntent, .posture)
        XCTAssertNil(manifest.photos[0].options.activePoseIntent)
        XCTAssertNil(manifest.photos[0].processedOrigin)
    }

    func testFingerprintsSeparateIntentsAndExcludeOldVersions() {
        let sampleImage = TestFixtures.makeImageData(width: 200, height: 150, color: .cyan)
        let fingerprints = PoseIntent.allCases.map {
            EnhancementCoordinator.makePoseFingerprint(originalData: sampleImage, intent: $0)
        }
        XCTAssertEqual(Set(fingerprints).count, 3)
        let imageDigest = SHA256.hash(data: sampleImage).map { String(format: "%02x", $0) }.joined()
        let legacyPoseV1Raw = "\(imageDigest)|q=1,e=0,p=1|\(GeminiImageClient.modelName)|\(GeminiImageClient.apiRevision)"
        let legacyPoseV1FP = SHA256.hash(data: Data(legacyPoseV1Raw.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertNotEqual(
            EnhancementCoordinator.makePoseFingerprint(originalData: sampleImage, intent: .posture),
            legacyPoseV1FP
        )

        let legacyPoseV2Raw = "\(imageDigest)|pipeline=v2|pose:posture|pv=3|\(GeminiImageClient.modelName)|\(GeminiImageClient.apiRevision)"
        let legacyPoseV2FP = SHA256.hash(data: Data(legacyPoseV2Raw.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertNotEqual(
            EnhancementCoordinator.makePoseFingerprint(originalData: sampleImage, intent: .posture),
            legacyPoseV2FP
        )
    }

    func testDisabledAndHiddenOptionsSkipAnalysisAndNoPersonStopsLocally() async {
        let image = TestFixtures.makeImageData(width: 400, height: 300, color: .green)
        let analyzer = ControllablePoseBodyAnalyzer(analysis: PoseAnalysisFixtures.makeAnalysis(faces: [], bodies: []))
        let planner = EnhancementPlanner(bodyAnalyzer: analyzer)
        let disabled = await planner.makePosePreflight(
            for: EnhancementOptions(quality: true, expand: true, pose: false),
            masterEnabled: true,
            imageData: image
        )
        XCTAssertFalse(disabled.isEligible)
        XCTAssertEqual(disabled.skipReasons, [.poseDisabled])
        XCTAssertEqual(analyzer.callCount, 0)

        let noPerson = await planner.makePosePreflight(
            for: EnhancementOptions(quality: true, expand: true, pose: true),
            masterEnabled: true,
            imageData: image
        )
        XCTAssertFalse(noPerson.isEligible)
        XCTAssertEqual(noPerson.skipReasons, [.noPerson])
        XCTAssertEqual(analyzer.callCount, 1)
    }

    func testDefaultProcessedFilenameTruthTableAndProtectedPoseSignature() {
        let signature = ProtectedPoseSignature.make(intent: .redesign)
        XCTAssertTrue(signature.contains(GeminiImageClient.modelName))
        XCTAssertTrue(signature.contains(GeminiImageClient.apiRevision))
        XCTAssertNotEqual(signature, ProtectedPoseSignature.make(intent: .posture))
        XCTAssertNotEqual(signature, ProtectedPoseSignature.make(intent: .redesign, pipelineVersion: 99))
        XCTAssertNotEqual(signature, ProtectedPoseSignature.make(intent: .redesign, editorPromptVersion: 99))
        XCTAssertNotEqual(signature, ProtectedPoseSignature.make(intent: .redesign, editorModel: "other-model"))
        XCTAssertNotEqual(signature, ProtectedPoseSignature.make(intent: .redesign, revision: "other-rev"))

        let poseOptions = EnhancementOptions(poseIntent: .redesign)
        let poseOffOptions = EnhancementOptions(pose: false, poseIntent: .redesign)

        // 1. origin == nil -> 永遠 nil
        let nilOrigin = Photo(
            originalFilename: "o.jpg",
            processedFilename: "p.jpg",
            processedOrigin: nil,
            options: poseOptions
        )
        XCTAssertNil(nilOrigin.defaultProcessedFilename(masterEnabled: true))
        XCTAssertNil(nilOrigin.defaultProcessedFilename(masterEnabled: false))

        // 2. origin == .legacyLocal -> 永遠 nil
        let legacyOrigin = Photo(
            originalFilename: "o.jpg",
            processedFilename: "p.jpg",
            processedOrigin: .legacyLocal,
            options: poseOptions
        )
        XCTAssertNil(legacyOrigin.defaultProcessedFilename(masterEnabled: true))
        XCTAssertNil(legacyOrigin.defaultProcessedFilename(masterEnabled: false))

        // 3. origin == .received -> masterEnabled 為 true 即回傳（即使本機 pose 關閉），false 回傳 nil
        let received = Photo(
            originalFilename: "o.jpg",
            processedFilename: "p.jpg",
            processedOrigin: .received,
            options: poseOffOptions
        )
        XCTAssertEqual(received.defaultProcessedFilename(masterEnabled: true), "p.jpg")
        XCTAssertNil(received.defaultProcessedFilename(masterEnabled: false))

        // 4. origin == .protectedPose(sig) -> 須同時符合 masterEnabled、pose 有效且簽名一致
        let protectedMatch = Photo(
            originalFilename: "o.jpg",
            processedFilename: "p.jpg",
            processedOrigin: .protectedPose(signature: signature),
            options: poseOptions
        )
        XCTAssertEqual(protectedMatch.defaultProcessedFilename(masterEnabled: true), "p.jpg")
        XCTAssertNil(protectedMatch.defaultProcessedFilename(masterEnabled: false))

        let protectedPoseOff = Photo(
            originalFilename: "o.jpg",
            processedFilename: "p.jpg",
            processedOrigin: .protectedPose(signature: signature),
            options: poseOffOptions
        )
        XCTAssertNil(protectedPoseOff.defaultProcessedFilename(masterEnabled: true))

        let protectedMismatch = Photo(
            originalFilename: "o.jpg",
            processedFilename: "p.jpg",
            processedOrigin: .protectedPose(signature: ProtectedPoseSignature.make(intent: .arrange)),
            options: poseOptions
        )
        XCTAssertNil(protectedMismatch.defaultProcessedFilename(masterEnabled: true))

        // 5. processedFilename 為 nil -> 永遠 nil
        let missingFilename = Photo(
            originalFilename: "o.jpg",
            processedFilename: nil,
            processedOrigin: .received,
            options: poseOptions
        )
        XCTAssertNil(missingFilename.defaultProcessedFilename(masterEnabled: true))
    }
}
