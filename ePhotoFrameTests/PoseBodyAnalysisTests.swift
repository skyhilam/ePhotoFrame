import CoreGraphics
import ImageIO
import UIKit
import Vision
import XCTest
@testable import ePhotoFrame

@MainActor
final class PoseBodyAnalysisTests: XCTestCase {
    private let forbiddenTechnicalTerms = [
        "AI", "VLM", "JSON", "Schema", "Prompt", "ControlNet",
        "Vision", "API", "EXIF", "Laplacian", "Landmark", "Mask",
        "BoundingBox", "35mm", "2D", "3D", "關鍵點", "凸包",
        "方差", "閾值", "啟發式", "座標", "像素"
    ]

    private let forbiddenMedicalTerms = [
        "脊柱", "脊椎", "頸椎", "腰椎", "胸椎", "骨盆", "臨床",
        "診斷", "病理", "病變", "治療", "復健", "骨骼", "肌張力",
        "高低肩症", "駝背症", "上交叉"
    ]

    func testValueTypesDefineAll19BodyJoints21HandJointsAndAreEquatableSendable() {
        XCTAssertEqual(AnalyzedBodyPose.supportedJointNames.count, 19)
        XCTAssertEqual(Set(AnalyzedBodyPose.supportedJointNames).count, 19)
        XCTAssertEqual(AnalyzedHandPose.supportedJointNames.count, 21)
        XCTAssertEqual(Set(AnalyzedHandPose.supportedJointNames).count, 21)

        let analysisA = PoseAnalysisFixtures.makeAnalysis()
        let analysisB = PoseAnalysisFixtures.makeAnalysis()
        XCTAssertEqual(analysisA, analysisB)

        // 確認型別可跨越 @Sendable 邊界傳遞
        let checkSendable: @Sendable (PoseBodyAnalysis) -> PoseGateOutcome = { analysis in
            PoseInputGate.evaluate(analysis, intent: .redesign)
        }
        if case .eligible(let facts) = checkSendable(analysisA) {
            XCTAssertEqual(facts.availableBodyJoints.count, 19)
            XCTAssertEqual(facts.maskSource, .personSegmentation)
            XCTAssertFalse(facts.isSubjectRegionHeuristic)
        } else {
            XCTFail("Standard standing analysis should be eligible for redesign")
        }
    }

    func testGateRejectsEveryRequiredReasonWithJargonFreeHKChineseCopy() {
        // 1. 無人
        let noPerson = PoseAnalysisFixtures.makeAnalysis(
            faces: [],
            bodies: [],
            hands: nil,
            personMask: nil,
            sharpness: nil
        )
        assertRejected(noPerson, intent: .posture, expectedReason: .noPerson, expectedSuggestion: nil)

        // 2a. 緊貼多人（第二人框與主體重疊）
        let overlappingSecondBody = AnalyzedBodyPose(
            joints: PoseAnalysisFixtures.makeStandingJoints(centerX: 0.62)
        )
        let closeOverlap = PoseAnalysisFixtures.makeAnalysis(
            faces: [
                PoseAnalysisFixtures.makeFace(),
                PoseAnalysisFixtures.makeFace(boundingBox: CGRect(x: 0.56, y: 0.77, width: 0.11, height: 0.10))
            ],
            bodies: [
                AnalyzedBodyPose(joints: PoseAnalysisFixtures.makeStandingJoints(centerX: 0.48)),
                overlappingSecondBody
            ]
        )
        assertRejected(closeOverlap, intent: .posture, expectedReason: .closeMultiplePeople, expectedSuggestion: nil)

        // 2b. 緊貼多人（第二張臉緊靠主體框）
        let closeSecondFace = PoseAnalysisFixtures.makeAnalysis(
            faces: [
                PoseAnalysisFixtures.makeFace(boundingBox: CGRect(x: 0.44, y: 0.78, width: 0.12, height: 0.10)),
                PoseAnalysisFixtures.makeFace(boundingBox: CGRect(x: 0.65, y: 0.72, width: 0.10, height: 0.09))
            ],
            bodies: [AnalyzedBodyPose(joints: PoseAnalysisFixtures.makeStandingJoints(centerX: 0.50))]
        )
        assertRejected(closeSecondFace, intent: .arrange, expectedReason: .closeMultiplePeople, expectedSuggestion: nil)

        // 2c. 遠距背景路人不應誤判為緊貼多人
        let distantOtherBody = AnalyzedBodyPose(
            joints: PoseAnalysisFixtures.makeStandingJoints(centerX: 0.90),
            boundingBox: CGRect(x: 0.85, y: 0.25, width: 0.10, height: 0.35)
        )
        let separatedBystander = PoseAnalysisFixtures.makeAnalysis(
            faces: [
                PoseAnalysisFixtures.makeFace(boundingBox: CGRect(x: 0.24, y: 0.78, width: 0.12, height: 0.10)),
                PoseAnalysisFixtures.makeFace(boundingBox: CGRect(x: 0.87, y: 0.53, width: 0.05, height: 0.05))
            ],
            bodies: [
                AnalyzedBodyPose(
                    joints: PoseAnalysisFixtures.makeStandingJoints(centerX: 0.30),
                    boundingBox: CGRect(x: 0.18, y: 0.06, width: 0.24, height: 0.85)
                ),
                distantOtherBody
            ]
        )
        if case .rejected(.closeMultiplePeople, _) = PoseInputGate.evaluate(separatedBystander, intent: .posture) {
            XCTFail("Distant non-overlapping bystander must not be rejected as closeMultiplePeople")
        }

        // 3. 小臉（臉高比例 < 4%）
        let smallFace = PoseAnalysisFixtures.makeAnalysis(
            faces: [PoseAnalysisFixtures.makeFace(boundingBox: CGRect(x: 0.47, y: 0.83, width: 0.04, height: 0.03))]
        )
        assertRejected(smallFace, intent: .posture, expectedReason: .smallFace, expectedSuggestion: nil)

        // 4. 模糊（臉部及軀幹區 Laplacian 方差低於閾值）
        let blurry = PoseAnalysisFixtures.makeAnalysis(
            sharpness: RegionSharpnessMetrics(faceLaplacianVariance: 8.5, torsoLaplacianVariance: 7.0)
        )
        assertRejected(blurry, intent: .posture, expectedReason: .blurry, expectedSuggestion: nil)

        // 4b. 臉部清晰但身穿素色低紋理上衣（僅軀幹方差偏低）不應誤殺為模糊
        let crispFacePlainShirt = PoseAnalysisFixtures.makeAnalysis(
            sharpness: RegionSharpnessMetrics(faceLaplacianVariance: 135.0, torsoLaplacianVariance: 6.0)
        )
        guard case .eligible = PoseInputGate.evaluate(crispFacePlainShirt, intent: .posture) else {
            return XCTFail("Crisp face with plain solid shirt must remain eligible")
        }

        // 5a. 極端廣角（EXIF 35mm 等效焦距 < 20mm）
        let wideExif = PoseAnalysisFixtures.makeAnalysis(focalLength35mm: 14.0)
        assertRejected(wideExif, intent: .posture, expectedReason: .extremeWideAngle, expectedSuggestion: nil)

        // 5b. 極端廣角（無 EXIF 時頭身投影比例極端：大頭細身俯拍透視）
        let compressedBodyJoints = PoseAnalysisFixtures.makeStandingJoints(
            overrides: [
                .leftShoulder: CGPoint(x: 0.42, y: 0.56),
                .rightShoulder: CGPoint(x: 0.58, y: 0.56),
                .neck: CGPoint(x: 0.50, y: 0.58),
                .leftHip: CGPoint(x: 0.44, y: 0.42),
                .rightHip: CGPoint(x: 0.56, y: 0.42),
                .root: CGPoint(x: 0.50, y: 0.42)
            ]
        )
        let wideNoExif = PoseAnalysisFixtures.makeAnalysis(
            focalLength35mm: nil,
            faces: [PoseAnalysisFixtures.makeFace(boundingBox: CGRect(x: 0.36, y: 0.60, width: 0.28, height: 0.28))],
            bodies: [AnalyzedBodyPose(joints: compressedBodyJoints)]
        )
        assertRejected(wideNoExif, intent: .posture, expectedReason: .extremeWideAngle, expectedSuggestion: nil)

        // 6a. 嚴重遮擋（五官特徵幾乎完全缺失）
        let occludedFace = AnalyzedFace(
            boundingBox: PoseAnalysisFixtures.defaultFaceBox,
            confidence: 0.92,
            landmarks: AnalyzedFaceLandmarks(
                leftEye: [], rightEye: [], leftPupil: [], rightPupil: [],
                leftEyebrow: [], rightEyebrow: [], nose: [], noseCrest: [],
                outerLips: [], innerLips: [], faceContour: [AnalyzedLandmarkPoint(location: CGPoint(x: 0.5, y: 0.8))],
                confidence: 0.8
            )
        )
        let faceCovered = PoseAnalysisFixtures.makeAnalysis(faces: [occludedFace])
        assertRejected(faceCovered, intent: .posture, expectedReason: .severeOcclusion, expectedSuggestion: nil)

        // 6b. 嚴重遮擋（遮罩於軀幹區域前景覆蓋率過低）
        let fragmentedMask = PoseAnalysisFixtures.makeMask(
            foregroundRect: CGRect(x: 0.44, y: 0.78, width: 0.12, height: 0.10) // 僅露出臉部，軀幹位置全為遮擋
        )
        let torsoOccluded = PoseAnalysisFixtures.makeAnalysis(personMask: fragmentedMask)
        assertRejected(torsoOccluded, intent: .posture, expectedReason: .severeOcclusion, expectedSuggestion: nil)

        // 7a. 可用關節不足（大頭特寫無雙髖）
        let headshotJoints = PoseAnalysisFixtures.makeHalfBodyJoints(omitting: [.leftHip, .rightHip, .root])
        let headshot = PoseAnalysisFixtures.makeAnalysis(
            faces: [PoseAnalysisFixtures.makeFace(boundingBox: CGRect(x: 0.32, y: 0.42, width: 0.36, height: 0.34))],
            bodies: [AnalyzedBodyPose(joints: headshotJoints)]
        )
        assertRejected(headshot, intent: .posture, expectedReason: .insufficientJoints, expectedSuggestion: nil)

        // 7b. 僅有雙肩與頸部（3 個關節、無髖）應明確歸類為可用關節不足，而非嚴重遮擋
        let minimalUpperBust = PoseAnalysisFixtures.makeAnalysis(
            bodies: [
                AnalyzedBodyPose(joints: [
                    .leftShoulder: AnalyzedJoint(location: CGPoint(x: 0.61, y: 0.71), confidence: 0.95),
                    .rightShoulder: AnalyzedJoint(location: CGPoint(x: 0.39, y: 0.71), confidence: 0.95),
                    .neck: AnalyzedJoint(location: CGPoint(x: 0.50, y: 0.74), confidence: 0.95)
                ])
            ]
        )
        assertRejected(minimalUpperBust, intent: .posture, expectedReason: .insufficientJoints, expectedSuggestion: nil)
    }

    func testTierSpecificJointRequirementsAndDowngradeOnlySuggestions() {
        // 半身相（雙肩、鼻／頸及髖齊備，但無膝與踝）：
        // 矯正體態通過；優化擺姿與智能美姿拒絕並僅建議降級至 .posture
        let halfBody = PoseAnalysisFixtures.makeAnalysis(
            bodies: [AnalyzedBodyPose(joints: PoseAnalysisFixtures.makeHalfBodyJoints())]
        )
        if case .eligible(let facts) = PoseInputGate.evaluate(halfBody, intent: .posture) {
            XCTAssertFalse(facts.sittingSupportLikely)
        } else {
            XCTFail("Half body with shoulders, nose/neck, and hips should pass .posture")
        }
        assertRejected(halfBody, intent: .arrange, expectedReason: .insufficientJoints, expectedSuggestion: .posture)
        assertRejected(halfBody, intent: .redesign, expectedReason: .insufficientJoints, expectedSuggestion: .posture)

        // 矯正體態即使只有一邊髖（例如側身遮住另一邊髖）且只剩頸或鼻其中一點仍應通過
        let oneHipOnly = PoseAnalysisFixtures.makeAnalysis(
            bodies: [
                AnalyzedBodyPose(
                    joints: PoseAnalysisFixtures.makeHalfBodyJoints(omitting: [.rightHip, .nose])
                )
            ]
        )
        guard case .eligible = PoseInputGate.evaluate(oneHipOnly, intent: .posture) else {
            return XCTFail("Posture tier should succeed with both shoulders, neck, and at least one hip")
        }
        assertRejected(oneHipOnly, intent: .arrange, expectedReason: .insufficientJoints, expectedSuggestion: .posture)

        // 缺一邊肩膊則連最低檔矯正體態亦不通過，且絕不可建議升檔
        let missingShoulder = PoseAnalysisFixtures.makeAnalysis(
            bodies: [
                AnalyzedBodyPose(
                    joints: PoseAnalysisFixtures.makeStandingJoints(omitting: [.leftShoulder])
                )
            ]
        )
        assertRejected(missingShoulder, intent: .posture, expectedReason: .insufficientJoints, expectedSuggestion: nil)
        assertRejected(missingShoulder, intent: .arrange, expectedReason: .insufficientJoints, expectedSuggestion: nil)
        assertRejected(missingShoulder, intent: .redesign, expectedReason: .insufficientJoints, expectedSuggestion: nil)

        // 只有一邊膝與踝（另一側被擋），優化擺姿與智能美姿仍應通過
        let oneLegVisible = PoseAnalysisFixtures.makeAnalysis(
            bodies: [
                AnalyzedBodyPose(
                    joints: PoseAnalysisFixtures.makeStandingJoints(omitting: [.rightKnee, .rightAnkle])
                )
            ]
        )
        guard case .eligible = PoseInputGate.evaluate(oneLegVisible, intent: .arrange),
              case .eligible = PoseInputGate.evaluate(oneLegVisible, intent: .redesign) else {
            return XCTFail("One visible leg (knee + ankle) should satisfy arrange and redesign")
        }

        // 坐姿支撐判定（雙踝被遮或裁走，但髖與膝呈坐姿水平屈曲）：優化擺姿與智能美姿應通過
        let sittingNoAnkles = PoseAnalysisFixtures.makeAnalysis(
            bodies: [
                AnalyzedBodyPose(
                    joints: PoseAnalysisFixtures.makeSittingJoints(includeAnkles: false)
                )
            ]
        )
        if case .eligible(let arrangeFacts) = PoseInputGate.evaluate(sittingNoAnkles, intent: .arrange),
           case .eligible(let redesignFacts) = PoseInputGate.evaluate(sittingNoAnkles, intent: .redesign) {
            XCTAssertTrue(arrangeFacts.sittingSupportLikely)
            XCTAssertTrue(redesignFacts.sittingSupportLikely)
        } else {
            XCTFail("Sitting support geometry should make arrange and redesign eligible even without ankles")
        }
    }

    func testMissingMaskFallsBackToKeypointHullAndMarksHeuristic() {
        let standingJoints = PoseAnalysisFixtures.makeStandingJoints()
        let noMaskAnalysis = PoseAnalysisFixtures.makeAnalysis(
            hands: nil,
            personMask: nil,
            maskSource: nil
        )

        XCTAssertNil(noMaskAnalysis.personMask)
        XCTAssertNil(noMaskAnalysis.hands)
        XCTAssertEqual(noMaskAnalysis.maskSource, .keypointHull)
        XCTAssertTrue(noMaskAnalysis.isSubjectRegionHeuristic)
        XCTAssertGreaterThanOrEqual(noMaskAnalysis.keypointHull.count, 3)

        let hullBox = try! XCTUnwrap(noMaskAnalysis.subjectRegionBox)
        for joint in standingJoints.values {
            XCTAssertTrue(
                hullBox.contains(joint.location),
                "Keypoint hull bounding box \(hullBox) must enclose joint at \(joint.location)"
            )
        }

        guard case .eligible(let facts) = PoseInputGate.evaluate(noMaskAnalysis, intent: .posture) else {
            return XCTFail("Missing mask with valid skeleton must remain eligible via keypoint hull fallback")
        }
        XCTAssertEqual(facts.maskSource, .keypointHull)
        XCTAssertTrue(facts.isSubjectRegionHeuristic)
    }

    func testFaceLandmarksAndSegmentationMaskNormalizedGeometry() throws {
        let faceBox = CGRect(x: 0.40, y: 0.72, width: 0.16, height: 0.14)
        let landmarks = PoseAnalysisFixtures.makeFaceLandmarks(in: faceBox)
        XCTAssertFalse(landmarks.leftEye.isEmpty)
        XCTAssertFalse(landmarks.rightEye.isEmpty)
        XCTAssertFalse(landmarks.leftPupil.isEmpty)
        XCTAssertFalse(landmarks.rightPupil.isEmpty)
        XCTAssertFalse(landmarks.leftEyebrow.isEmpty)
        XCTAssertFalse(landmarks.rightEyebrow.isEmpty)
        XCTAssertFalse(landmarks.nose.isEmpty)
        XCTAssertFalse(landmarks.noseCrest.isEmpty)
        XCTAssertFalse(landmarks.outerLips.isEmpty)
        XCTAssertFalse(landmarks.innerLips.isEmpty)
        XCTAssertFalse(landmarks.faceContour.isEmpty)
        XCTAssertTrue(landmarks.hasCoreFacialRegions)
        for point in landmarks.allPoints {
            XCTAssertTrue(faceBox.insetBy(dx: -0.01, dy: -0.01).contains(point.location))
            XCTAssertGreaterThan(point.confidence, 0)
        }

        let maskRect = CGRect(x: 0.25, y: 0.10, width: 0.50, height: 0.80)
        let mask = PoseAnalysisFixtures.makeMask(width: 80, height: 100, foregroundRect: maskRect)
        XCTAssertTrue(mask.isValid)
        XCTAssertEqual(mask.alpha(atNormalizedPoint: CGPoint(x: 0.50, y: 0.50)), 1.0, accuracy: 0.01)
        XCTAssertEqual(mask.alpha(atNormalizedPoint: CGPoint(x: 0.05, y: 0.95)), 0.0, accuracy: 0.01)
        XCTAssertGreaterThan(mask.foregroundFraction(in: CGRect(x: 0.30, y: 0.20, width: 0.40, height: 0.60)), 0.95)
        XCTAssertLessThan(mask.foregroundFraction(in: CGRect(x: 0.0, y: 0.0, width: 0.20, height: 0.20)), 0.05)
        let derivedBox = try XCTUnwrap(mask.boundingBox())
        XCTAssertEqual(derivedBox.minX, maskRect.minX, accuracy: 0.03)
        XCTAssertEqual(derivedBox.maxX, maskRect.maxX, accuracy: 0.03)
        XCTAssertEqual(derivedBox.minY, maskRect.minY, accuracy: 0.03)
        XCTAssertEqual(derivedBox.maxY, maskRect.maxY, accuracy: 0.03)
    }

    func testPostureFindingsDistinguishesNoIssueNormalCameraTiltAndRealPostureDeviations() {
        // 1. 平衡直立姿勢：明確判定沒有問題（原相優先）
        let balanced = PoseAnalysisFixtures.makeRotatedAnalysis(tiltDegrees: 0)
        let balancedFindings = postureFindings(balanced)
        XCTAssertFalse(balancedFindings.needsImprovement)
        XCTAssertFalse(balancedFindings.hasCameraTiltCompensation)
        XCTAssertLessThan(balancedFindings.shoulderTiltDegrees ?? 99, 2.0)
        XCTAssertLessThan(balancedFindings.torsoLeanDegrees ?? 99, 2.0)
        assertNoMedicalTerms(balancedFindings.observations)

        // 2a. 正常相機斜角（肩線、髖線及臉部滾轉同向傾斜 12 度）：不得判為體態問題
        let cameraTilted = PoseAnalysisFixtures.makeRotatedAnalysis(tiltDegrees: 12.0)
        let tiltedFindings = postureFindings(cameraTilted)
        XCTAssertTrue(tiltedFindings.hasCameraTiltCompensation)
        XCTAssertFalse(tiltedFindings.needsImprovement)
        XCTAssertGreaterThan(abs(tiltedFindings.rawShoulderTiltDegrees ?? 0), 9.0)
        XCTAssertLessThan(tiltedFindings.shoulderTiltDegrees ?? 99, 2.0)
        XCTAssertLessThan(tiltedFindings.torsoLeanDegrees ?? 99, 2.0)
        assertNoMedicalTerms(tiltedFindings.observations)

        // 2b. 地平／場景顯式傾斜 14 度：同樣不得誤判為體態問題
        let sceneTilted = PoseAnalysisFixtures.makeRotatedAnalysis(tiltDegrees: 14.0, sceneTiltDegrees: 14.0)
        let sceneFindings = postureFindings(sceneTilted)
        XCTAssertTrue(sceneFindings.hasCameraTiltCompensation)
        XCTAssertFalse(sceneFindings.needsImprovement)
        assertNoMedicalTerms(sceneFindings.observations)

        // 3. 真實高低肩傾斜（髖水平但雙肩傾側 11 度）：必須判定需要改善
        let unevenShoulders = PoseAnalysisFixtures.makeRotatedAnalysis(
            tiltDegrees: 0,
            extraShoulderTiltDegrees: 11.0
        )
        let shoulderFindings = postureFindings(unevenShoulders)
        XCTAssertTrue(shoulderFindings.needsImprovement)
        XCTAssertGreaterThanOrEqual(shoulderFindings.shoulderTiltDegrees ?? 0, 8.0)
        assertNoMedicalTerms(shoulderFindings.observations)

        // 4. 真實軀幹前傾（14 度）：必須判定需要改善
        let leaningTorso = PoseAnalysisFixtures.makeRotatedAnalysis(
            tiltDegrees: 0,
            torsoLeanDegrees: 14.0
        )
        let leanFindings = postureFindings(leaningTorso)
        XCTAssertTrue(leanFindings.needsImprovement)
        XCTAssertGreaterThanOrEqual(leanFindings.torsoLeanDegrees ?? 0, 11.0)
        assertNoMedicalTerms(leanFindings.observations)

        // 5. 真實 3/4 側身頭前傾（頭部相對肩中點前移）：必須判定需要改善
        let headForward = PoseAnalysisFixtures.makeRotatedAnalysis(
            tiltDegrees: 0,
            headHorizontalOffset: 0.08,
            yaw: 0.55
        )
        let headFindings = postureFindings(headForward)
        XCTAssertTrue(headFindings.needsImprovement)
        XCTAssertGreaterThanOrEqual(headFindings.headForwardOffsetRatio ?? 0, 0.16)
        assertNoMedicalTerms(headFindings.observations)
    }

    func testOrientedInputsEXIF6And8AndMirrorsDecodeUprightDownsampleTo2048AndPreserveNormalizedCoordinates() async throws {
        // 製作 1800x2600 直立彩色對比圖（長邊 2600 > 2048，左藍右金黃，驗證旋轉與鏡像後方向完全正確）
        let uprightSourceData = TestFixtures.makePortraitSceneData(
            width: 1800,
            height: 2600,
            backgroundColor: UIColor(red: 0.10, green: 0.25, blue: 0.85, alpha: 1.0),
            rightBackgroundColor: UIColor(red: 0.90, green: 0.78, blue: 0.15, alpha: 1.0),
            format: .png
        )
        let uprightRef = try OrientedImageCodec.decodeUpright(from: uprightSourceData)

        let orientations: [CGImagePropertyOrientation] = [.right, .left, .upMirrored, .leftMirrored, .rightMirrored]
        for orientation in orientations {
            let orientedData = try TestFixtures.makeOrientedData(
                fromUpright: uprightRef.cgImage,
                orientation: orientation,
                format: .jpeg,
                focalLength35mm: 28.0
            )
            XCTAssertEqual(OrientedImageCodec.orientation(of: orientedData), orientation)

            let prepared = try VisionPoseBodyAnalyzer.prepareInput(from: orientedData)
            XCTAssertEqual(prepared.originalDimensions, ImageDimensions(width: 1800, height: 2600))
            XCTAssertEqual(max(prepared.analyzedDimensions.width, prepared.analyzedDimensions.height), 2048)
            XCTAssertEqual(prepared.analyzedDimensions.height, 2048)
            XCTAssertEqual(prepared.analyzedDimensions.width, 1418)
            XCTAssertEqual(prepared.focalLength35mm, 28.0)

            let fakeAnalyzer = ControllablePoseBodyAnalyzer { uprightCGImage, focal in
                // 驗證傳入的直立圖已經轉正（左藍右黃，且長邊降採樣至 <= 2048）
                XCTAssertEqual(uprightCGImage.width, 1418)
                XCTAssertEqual(uprightCGImage.height, 2048)
                let uprightRGBA = try OrientedImageCodec.resizeToRGBA8(
                    uprightCGImage,
                    targetWidth: uprightCGImage.width,
                    targetHeight: uprightCGImage.height
                )
                let leftPixel = Self.rgbaPixel(in: uprightRGBA, x: 20, y: 20)
                let rightPixel = Self.rgbaPixel(in: uprightRGBA, x: uprightRGBA.width - 20, y: 20)
                XCTAssertGreaterThan(Int(leftPixel.b), Int(leftPixel.r), "Orientation \(orientation.rawValue) left side should remain blue")
                XCTAssertGreaterThan(Int(rightPixel.r), Int(rightPixel.b), "Orientation \(orientation.rawValue) right side should remain yellow")

                return PoseAnalysisFixtures.makeAnalysis(
                    dimensions: ImageDimensions(width: uprightCGImage.width, height: uprightCGImage.height),
                    focalLength35mm: focal
                )
            }

            let result = try await fakeAnalyzer.analyze(imageData: orientedData)
            XCTAssertEqual(fakeAnalyzer.callCount, 1)
            XCTAssertEqual(fakeAnalyzer.recordedFocalLengths, [28.0])
            XCTAssertEqual(result.focalLength35mm, 28.0)
            guard case .eligible = PoseInputGate.evaluate(result, intent: .redesign) else {
                return XCTFail("Expected oriented upright fixture to be eligible for \(orientation.rawValue)")
            }
        }

        // 驗證 EXIF < 20mm 廣角透過 prepareInput 與 analyze 正確傳遞並被閘門攔截
        let wideExifData = try TestFixtures.makeOrientedData(
            fromUpright: uprightRef.cgImage,
            orientation: .right,
            format: .jpeg,
            focalLength35mm: 16.0
        )
        let wideAnalyzer = ControllablePoseBodyAnalyzer { uprightCGImage, focal in
            PoseAnalysisFixtures.makeAnalysis(
                dimensions: ImageDimensions(width: uprightCGImage.width, height: uprightCGImage.height),
                focalLength35mm: focal
            )
        }
        let wideAnalysis = try await wideAnalyzer.analyze(imageData: wideExifData)
        XCTAssertEqual(wideAnalysis.focalLength35mm, 16.0)
        assertRejected(wideAnalysis, intent: .posture, expectedReason: .extremeWideAngle, expectedSuggestion: nil)
    }

    func testVisionPoseBodyAnalyzerExecutesOnSimulatorMeasuresSharpnessVsBlurAndHandlesBlankImage() async throws {
        let analyzer = VisionPoseBodyAnalyzer()

        // 1. 空白圖：在支援骨架權重的環境應回傳無人且 maskSource == .none；若 Simulator 缺少 Vision 模型權重則必須明確回傳 analysisFailed，不可誤判為無人或崩潰
        let blankData = TestFixtures.makeImageData(width: 320, height: 400, color: .systemBlue, format: .png)
        do {
            let blankAnalysis = try await analyzer.analyze(imageData: blankData)
            XCTAssertTrue(blankAnalysis.faces.isEmpty)
            XCTAssertTrue(blankAnalysis.bodies.isEmpty)
            XCTAssertNil(blankAnalysis.hands)
            XCTAssertNil(blankAnalysis.personMask)
            XCTAssertEqual(blankAnalysis.maskSource, .none)
            assertRejected(blankAnalysis, intent: .posture, expectedReason: .noPerson, expectedSuggestion: nil)
        } catch let error as PoseBodyAnalysisError {
            XCTAssertEqual(error, .analysisFailed)
        }

        // 2. 清晰人像與高斯模糊人像之 Laplacian 方差比較，以及旋轉 90 度 EXIF 6 實測可正常執行
        let sharpPortraitData = TestFixtures.makeTexturedPortraitData(width: 360, height: 480, blurRadius: 0, format: .png)
        let blurredPortraitData = TestFixtures.makeTexturedPortraitData(width: 360, height: 480, blurRadius: 10.0, format: .png)

        let sharpUpright = try OrientedImageCodec.decodeUpright(from: sharpPortraitData)
        let blurredUpright = try OrientedImageCodec.decodeUpright(from: blurredPortraitData)

        let sharpFaceVar = try XCTUnwrap(
            VisionPoseBodyAnalyzer.computeLaplacianVariance(
                in: sharpUpright.cgImage,
                normalizedRect: PoseSubjectDetection.defaultFaceBox
            )
        )
        let blurredFaceVar = try XCTUnwrap(
            VisionPoseBodyAnalyzer.computeLaplacianVariance(
                in: blurredUpright.cgImage,
                normalizedRect: PoseSubjectDetection.defaultFaceBox
            )
        )
        XCTAssertGreaterThan(sharpFaceVar, PoseInputGate.minimumLaplacianVariance)
        XCTAssertLessThan(blurredFaceVar, PoseInputGate.minimumLaplacianVariance)
        XCTAssertGreaterThan(sharpFaceVar, blurredFaceVar * 3.0)

        let sharpTorsoVar = try XCTUnwrap(
            VisionPoseBodyAnalyzer.computeLaplacianVariance(
                in: sharpUpright.cgImage,
                normalizedRect: PoseSubjectDetection.defaultRegions.editableBodyBox
            )
        )
        let blurredTorsoVar = try XCTUnwrap(
            VisionPoseBodyAnalyzer.computeLaplacianVariance(
                in: blurredUpright.cgImage,
                normalizedRect: PoseSubjectDetection.defaultRegions.editableBodyBox
            )
        )
        XCTAssertGreaterThan(sharpTorsoVar, PoseInputGate.minimumLaplacianVariance)
        XCTAssertLessThan(blurredTorsoVar, PoseInputGate.minimumLaplacianVariance)

        let orientedPortraitData = try TestFixtures.makeOrientedData(
            fromUpright: sharpUpright.cgImage,
            orientation: .right,
            format: .png,
            focalLength35mm: 35.0
        )
        do {
            let orientedAnalysis = try await analyzer.analyze(imageData: orientedPortraitData)
            XCTAssertEqual(orientedAnalysis.imageDimensions, ImageDimensions(width: 360, height: 480))
            XCTAssertEqual(orientedAnalysis.analyzedDimensions, ImageDimensions(width: 360, height: 480))
            XCTAssertEqual(orientedAnalysis.focalLength35mm, 35.0)
        } catch let error as PoseBodyAnalysisError {
            XCTAssertEqual(error, .analysisFailed)
        }
    }

    // MARK: - Helpers

    private func assertRejected(
        _ analysis: PoseBodyAnalysis,
        intent: PoseIntent,
        expectedReason: PoseRejectionReason,
        expectedSuggestion: PoseIntent?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let outcome = PoseInputGate.evaluate(analysis, intent: intent)
        guard case .rejected(let reason, let suggestion) = outcome else {
            return XCTFail("Expected .rejected(\(expectedReason)) but got \(outcome)", file: file, line: line)
        }
        XCTAssertEqual(reason, expectedReason, file: file, line: line)
        XCTAssertEqual(suggestion, expectedSuggestion, file: file, line: line)
        if let suggestion {
            XCTAssertLessThan(suggestion, intent, "Suggestion must always be strictly lower than requested intent", file: file, line: line)
        }

        let summary = try? XCTUnwrap(outcome.localizedSummary, file: file, line: line)
        XCTAssertFalse(reason.localizedReason.isEmpty, file: file, line: line)
        if let summary {
            XCTAssertFalse(summary.isEmpty, file: file, line: line)
            for term in forbiddenTechnicalTerms {
                XCTAssertFalse(
                    summary.localizedCaseInsensitiveContains(term),
                    "Rejection text must not contain technical term '\(term)': \(summary)",
                    file: file,
                    line: line
                )
            }
        }
    }

    private func assertNoMedicalTerms(
        _ observations: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertFalse(observations.isEmpty, file: file, line: line)
        for text in observations {
            XCTAssertFalse(text.isEmpty, file: file, line: line)
            for term in forbiddenMedicalTerms {
                XCTAssertFalse(
                    text.localizedCaseInsensitiveContains(term),
                    "Posture finding must not contain medical term '\(term)': \(text)",
                    file: file,
                    line: line
                )
            }
        }
    }

    nonisolated private static func rgbaPixel(
        in image: UprightRGBAImage,
        x: Int,
        y: Int
    ) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let offset = y * image.bytesPerRow + x * 4
        return image.rgbaBytes.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self).baseAddress!
            return (ptr[offset], ptr[offset + 1], ptr[offset + 2], ptr[offset + 3])
        }
    }
}
