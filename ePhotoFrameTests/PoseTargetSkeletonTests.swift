import CoreGraphics
import ImageIO
import Vision
import XCTest
@testable import ePhotoFrame

final class PoseTargetSkeletonTests: XCTestCase {
    // MARK: - Fixtures

    private func makeStandingJoints() -> [VNHumanBodyPoseObservation.JointName: CGPoint] {
        [
            .nose: CGPoint(x: 0.50, y: 0.84),
            .leftEye: CGPoint(x: 0.52, y: 0.86),
            .rightEye: CGPoint(x: 0.48, y: 0.86),
            .leftEar: CGPoint(x: 0.55, y: 0.85),
            .rightEar: CGPoint(x: 0.45, y: 0.85),
            .neck: CGPoint(x: 0.50, y: 0.74),
            .leftShoulder: CGPoint(x: 0.62, y: 0.72),
            .rightShoulder: CGPoint(x: 0.38, y: 0.70),
            .leftElbow: CGPoint(x: 0.66, y: 0.58),
            .rightElbow: CGPoint(x: 0.34, y: 0.57),
            .leftWrist: CGPoint(x: 0.68, y: 0.44),
            .rightWrist: CGPoint(x: 0.32, y: 0.43),
            .root: CGPoint(x: 0.50, y: 0.48),
            .leftHip: CGPoint(x: 0.57, y: 0.48),
            .rightHip: CGPoint(x: 0.43, y: 0.48),
            .leftKnee: CGPoint(x: 0.57, y: 0.28),
            .rightKnee: CGPoint(x: 0.43, y: 0.28),
            .leftAnkle: CGPoint(x: 0.57, y: 0.08),
            .rightAnkle: CGPoint(x: 0.43, y: 0.08)
        ]
    }

    private func isoDistance(
        _ a: CGPoint,
        _ b: CGPoint,
        aspectRatio: Double
    ) -> Double {
        hypot((Double(a.x) - Double(b.x)) * aspectRatio, Double(a.y) - Double(b.y))
    }

    private func isoAngleDegrees(
        from parent: CGPoint,
        to child: CGPoint,
        aspectRatio: Double
    ) -> Double {
        atan2(Double(child.y - parent.y), (Double(child.x - parent.x)) * aspectRatio) * 180.0 / .pi
    }

    private func normalizedAngleDelta(_ a: Double, _ b: Double) -> Double {
        var d = (a - b).truncatingRemainder(dividingBy: 360.0)
        if d > 180.0 { d -= 360.0 }
        if d < -180.0 { d += 360.0 }
        return abs(d)
    }

    // MARK: - Bone Conservation & Fixed Point Pinning

    func testBoneSegmentLengthsAreConservedAndFixedSupportJointsStayPinnedAcrossAspectRatios() {
        let original = makeStandingJoints()
        let fixed: Set<PlanJoint> = [.leftHip, .rightHip, .root, .leftKnee, .rightKnee, .leftAnkle, .rightAnkle]
        let supportContacts: Set<PlanJoint> = [.leftAnkle, .rightAnkle]
        let movable: Set<PlanJoint> = [.neck, .leftShoulder, .rightShoulder, .leftElbow, .leftWrist, .rightElbow, .rightWrist, .nose, .leftEye, .rightEye, .leftEar, .rightEar]

        let proposal = PosePlan.Proposal(
            jointTargets: [
                .init(joint: .leftShoulder, direction: .down, amplitude: 0.04),
                .init(joint: .rightShoulder, direction: .up, amplitude: 0.04),
                .init(joint: .leftElbow, direction: .outward, amplitude: 0.10),
                .init(joint: .leftWrist, direction: .upLeft, amplitude: 0.14),
                .init(joint: .rightElbow, direction: .inward, amplitude: 0.07),
                .init(joint: .rightWrist, direction: .upRight, amplitude: 0.11),
                .init(joint: .neck, direction: .right, amplitude: 0.03),
                // 即使傳入企圖移動固定關節的 target，也必須保持固定點完全不動
                .init(joint: .leftAnkle, direction: .up, amplitude: 0.12)
            ],
            summary: "開肩並自然抬舉手臂，雙腳與骨盆維持原位。"
        )

        for aspect in [0.75, 1.0, 1.5] {
            let skeleton = PoseTargetSkeleton.compute(
                originalJoints: original,
                proposal: proposal,
                fixedJoints: fixed,
                supportContactJoints: supportContacts,
                movableJoints: movable,
                intent: .arrange,
                aspectRatio: aspect
            )

            // 1. 固定與支撐關節零位移
            for pinned in fixed.union(supportContacts) {
                let visionKey = pinned.visionJointName
                XCTAssertEqual(skeleton.joints[visionKey]!.x, original[visionKey]!.x, accuracy: 1e-12)
                XCTAssertEqual(skeleton.joints[visionKey]!.y, original[visionKey]!.y, accuracy: 1e-12)
            }

            // 2. 全部樹狀骨段長度於等向比例空間嚴格守恆
            for (parent, child) in PoseTargetSkeleton.kinematicTreeSegments {
                guard let origA = original[parent], let origB = original[child],
                      let newA = skeleton.joints[parent], let newB = skeleton.joints[child] else {
                    continue
                }
                let origLen = isoDistance(origA, origB, aspectRatio: aspect)
                let newLen = isoDistance(newA, newB, aspectRatio: aspect)
                XCTAssertEqual(
                    newLen,
                    origLen,
                    accuracy: 1e-5,
                    "骨段 \(parent.rawValue)->\(child.rawValue) 於 aspect=\(aspect) 長度應守恆"
                )
            }

            // 3. 活動關節確實依指令移動
            XCTAssertGreaterThan(isoDistance(skeleton.joints[.leftWrist]!, original[.leftWrist]!, aspectRatio: aspect), 0.01)
            XCTAssertGreaterThan(isoDistance(skeleton.joints[.leftShoulder]!, original[.leftShoulder]!, aspectRatio: aspect), 0.005)
        }
    }

    func testTwoBoneIKPreservesLegLengthsWhenHipMovesOverPinnedAnkle() {
        var original = makeStandingJoints()
        // 讓膝部帶自然微屈，使髖部向下／側微移時兩段腿長可解
        original[.leftKnee] = CGPoint(x: 0.59, y: 0.28)
        let fixed: Set<PlanJoint> = [.rightHip, .rightKnee, .rightAnkle, .leftAnkle]
        let supportContacts: Set<PlanJoint> = [.leftAnkle, .rightAnkle]
        let proposal = PosePlan.Proposal(
            jointTargets: [
                .init(joint: .root, direction: .down, amplitude: 0.03),
                .init(joint: .leftHip, direction: .down, amplitude: 0.03)
            ],
            summary: "重心微沉而雙腳維持踩地。"
        )

        let skeleton = PoseTargetSkeleton.compute(
            originalJoints: original,
            proposal: proposal,
            fixedJoints: fixed,
            supportContactJoints: supportContacts,
            intent: .redesign,
            aspectRatio: 0.75
        )

        XCTAssertEqual(skeleton.joints[.leftAnkle], original[.leftAnkle])
        let origThigh = isoDistance(original[.leftHip]!, original[.leftKnee]!, aspectRatio: 0.75)
        let newThigh = isoDistance(skeleton.joints[.leftHip]!, skeleton.joints[.leftKnee]!, aspectRatio: 0.75)
        let origShin = isoDistance(original[.leftKnee]!, original[.leftAnkle]!, aspectRatio: 0.75)
        let newShin = isoDistance(skeleton.joints[.leftKnee]!, skeleton.joints[.leftAnkle]!, aspectRatio: 0.75)
        XCTAssertEqual(newThigh, origThigh, accuracy: 1e-5)
        XCTAssertEqual(newShin, origShin, accuracy: 1e-5)
    }

    // MARK: - Head/Neck Translation & <= 10° Tilt + Rotation Cap + Frame Clamp

    func testHeadTranslatesWithTorsoAndLimitsTiltToTenDegrees() {
        let original = makeStandingJoints()
        let fixed: Set<PlanJoint> = [.leftHip, .rightHip, .root, .leftKnee, .rightKnee, .leftAnkle, .rightAnkle]

        // 要求頸部向右移 0.05（隨軀幹帶動），同時故意對鼻尖要求 0.15 極大橫移，應被限制在 ≤10°
        let proposal = PosePlan.Proposal(
            jointTargets: [
                .init(joint: .neck, direction: .right, amplitude: 0.05),
                .init(joint: .nose, direction: .left, amplitude: 0.15)
            ],
            summary: "軀幹微傾並保持頭頸自然角度。"
        )

        let aspect = 0.75
        let skeleton = PoseTargetSkeleton.compute(
            originalJoints: original,
            proposal: proposal,
            fixedJoints: fixed,
            intent: .arrange,
            aspectRatio: aspect
        )

        let origNeck = original[.neck]!
        let newNeck = skeleton.joints[.neck]!
        XCTAssertGreaterThan(Double(newNeck.x - origNeck.x), 0.01, "頸部應隨軀幹移動")

        // 驗證頭頸角度變化 ≤ 10°
        let origHeadAngle = isoAngleDegrees(from: origNeck, to: original[.nose]!, aspectRatio: aspect)
        let newHeadAngle = isoAngleDegrees(from: newNeck, to: skeleton.joints[.nose]!, aspectRatio: aspect)
        let tiltDelta = normalizedAngleDelta(newHeadAngle, origHeadAngle)
        XCTAssertLessThanOrEqual(tiltDelta, PoseTargetSkeleton.maxHeadTiltDegrees + 1e-5)
        XCTAssertGreaterThan(tiltDelta, 5.0, "有明確頭部目標時應在上限內實際微調")

        // 驗證五官內部相對距離完全守恆（剛體平移+旋轉）
        let origEyeSpan = isoDistance(original[.leftEye]!, original[.rightEye]!, aspectRatio: aspect)
        let newEyeSpan = isoDistance(skeleton.joints[.leftEye]!, skeleton.joints[.rightEye]!, aspectRatio: aspect)
        XCTAssertEqual(newEyeSpan, origEyeSpan, accuracy: 1e-5)
    }

    func testRotationAngleCapAndFrameClamping() {
        var original = makeStandingJoints()
        // 把右腕設於靠近右邊界且前臂較短，觸發角度上限與邊界 clamp
        original[.leftElbow] = CGPoint(x: 0.90, y: 0.55)
        original[.leftWrist] = CGPoint(x: 0.98, y: 0.48)

        let proposal = PosePlan.Proposal(
            jointTargets: [
                .init(joint: .leftWrist, direction: .upRight, amplitude: 0.15)
            ],
            summary: "極限振幅與邊界測試。"
        )

        let postureSkeleton = PoseTargetSkeleton.compute(
            originalJoints: original,
            proposal: proposal,
            fixedJoints: [.leftHip, .rightHip, .root, .leftShoulder, .rightShoulder, .neck],
            intent: .posture,
            aspectRatio: 1.0
        )

        let origForearmAngle = isoAngleDegrees(from: original[.leftElbow]!, to: original[.leftWrist]!, aspectRatio: 1.0)
        let newForearmAngle = isoAngleDegrees(
            from: postureSkeleton.joints[.leftElbow]!,
            to: postureSkeleton.joints[.leftWrist]!,
            aspectRatio: 1.0
        )
        XCTAssertLessThanOrEqual(
            normalizedAngleDelta(newForearmAngle, origForearmAngle),
            PoseTargetSkeleton.maxBoneRotationDegrees(for: .posture) + 1e-4
        )

        // 確認所有輸出關節座標均落在 [0, 1] 畫幅內
        for (_, pt) in postureSkeleton.joints {
            XCTAssertGreaterThanOrEqual(pt.x, 0.0)
            XCTAssertLessThanOrEqual(pt.x, 1.0)
            XCTAssertGreaterThanOrEqual(pt.y, 0.0)
            XCTAssertLessThanOrEqual(pt.y, 1.0)
        }
    }

    // MARK: - Render Guide PNG

    func testRenderGuidePNGProducesBlackBackgroundWithColoredBonesAtRequestedDimensions() throws {
        let skeleton = PoseTargetSkeleton.compute(
            originalJoints: makeStandingJoints(),
            proposal: PosePlan.Proposal(
                jointTargets: [.init(joint: .leftElbow, direction: .outward, amplitude: 0.06)],
                summary: "引導圖輸出測試"
            ),
            fixedJoints: [.leftHip, .rightHip, .root, .leftAnkle, .rightAnkle],
            intent: .arrange,
            aspectRatio: 0.75
        )

        let pngData = try skeleton.render(guideSize: CGSize(width: 240, height: 320))
        XCTAssertFalse(pngData.isEmpty)
        XCTAssertEqual(Array(pngData.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        let decoded = try OrientedImageCodec.decodeUpright(from: pngData)
        XCTAssertEqual(decoded.width, 240)
        XCTAssertEqual(decoded.height, 320)

        // 檢查左上角落為純黑背景（RGBA = 0,0,0,255）
        let bytes = decoded.rgbaBytes
        XCTAssertEqual(bytes[0], 0)
        XCTAssertEqual(bytes[1], 0)
        XCTAssertEqual(bytes[2], 0)
        XCTAssertEqual(bytes[3], 255)

        // 統計非黑像素並確認上半部（頭部）與下半部（下肢）皆有彩色骨段，確保無上下翻轉
        var topHalfColored = 0
        var bottomHalfColored = 0
        var uniqueColors: Set<UInt32> = []
        for y in 0..<decoded.height {
            for x in 0..<decoded.width {
                let offset = (y * decoded.width + x) * 4
                let r = bytes[offset]
                let g = bytes[offset + 1]
                let b = bytes[offset + 2]
                if r > 20 || g > 20 || b > 20 {
                    if y < decoded.height / 2 {
                        topHalfColored += 1
                    } else {
                        bottomHalfColored += 1
                    }
                    uniqueColors.insert((UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b))
                }
            }
        }
        XCTAssertGreaterThan(topHalfColored, 50)
        XCTAssertGreaterThan(bottomHalfColored, 50)
        XCTAssertGreaterThan(uniqueColors.count, 4, "應繪出多種顏色的骨段")

        // 非法畫布尺寸須拒絕
        XCTAssertThrowsError(try skeleton.render(guideSize: CGSize(width: 0, height: 100))) { error in
            XCTAssertEqual(error as? PoseTargetSkeletonError, .invalidGuideSize)
        }
    }

    // MARK: - JointError Similarity Alignment & Translation/Scale Invariance

    func testJointErrorIsInvariantToTranslationScalingAndRotation() throws {
        let original = makeStandingJoints()
        let fixed: Set<PlanJoint> = [.leftHip, .rightHip, .root, .leftKnee, .rightKnee, .leftAnkle, .rightAnkle]
        let movable: Set<PlanJoint> = [.leftShoulder, .rightShoulder, .leftElbow, .leftWrist, .rightElbow, .rightWrist, .neck, .nose]

        let proposal = PosePlan.Proposal(
            jointTargets: [
                .init(joint: .leftElbow, direction: .outward, amplitude: 0.08),
                .init(joint: .leftWrist, direction: .upLeft, amplitude: 0.12)
            ],
            summary: "調整左臂動作"
        )

        let aspect = 0.75
        let targetSkeleton = PoseTargetSkeleton.compute(
            originalJoints: original,
            proposal: proposal,
            fixedJoints: fixed,
            movableJoints: movable,
            intent: .arrange,
            aspectRatio: aspect
        )

        // 1. 完美達成回圖：誤差近 0、達成度 1.0
        let perfect = try targetSkeleton.jointError(returned: targetSkeleton.joints)
        XCTAssertLessThan(perfect.movableMeanError, 1e-6)
        XCTAssertLessThan(perfect.fixedDrift, 1e-6)
        XCTAssertEqual(perfect.achievement, 1.0, accuracy: 1e-6)

        // 2. 構造「半達成＋帶固定腳踝微偏移」回圖作為基準
        var baselineReturned = targetSkeleton.joints
        baselineReturned[.leftWrist] = CGPoint(
            x: (original[.leftWrist]!.x + targetSkeleton.joints[.leftWrist]!.x) * 0.5,
            y: (original[.leftWrist]!.y + targetSkeleton.joints[.leftWrist]!.y) * 0.5
        )
        baselineReturned[.leftElbow] = CGPoint(
            x: (original[.leftElbow]!.x + targetSkeleton.joints[.leftElbow]!.x) * 0.5,
            y: (original[.leftElbow]!.y + targetSkeleton.joints[.leftElbow]!.y) * 0.5
        )
        baselineReturned[.leftAnkle] = CGPoint(
            x: targetSkeleton.joints[.leftAnkle]!.x + 0.03,
            y: targetSkeleton.joints[.leftAnkle]!.y
        )

        let baseError = try targetSkeleton.jointError(returned: baselineReturned)
        XCTAssertGreaterThan(baseError.movableMeanError, 0.01)
        XCTAssertGreaterThan(baseError.fixedDrift, 0.005)
        XCTAssertGreaterThan(baseError.achievement, 0.2)
        XCTAssertLessThan(baseError.achievement, 0.95)

        // 3. 對回圖施加任意平移 + 均勻縮放 + 等向旋轉，結果必須不變
        let scale = 0.68
        let dx = 0.19
        let dy = -0.13
        let angleRad = 12.0 * Double.pi / 180.0
        let cosA = cos(angleRad)
        let sinA = sin(angleRad)

        let transformedReturned = baselineReturned.mapValues { pt -> CGPoint in
            let isoX = Double(pt.x) * aspect
            let isoY = Double(pt.y)
            let rotX = isoX * cosA - isoY * sinA
            let rotY = isoX * sinA + isoY * cosA
            return CGPoint(
                x: (rotX * scale) / aspect + dx,
                y: rotY * scale + dy
            )
        }

        let transformedError = try targetSkeleton.jointError(returned: transformedReturned)
        XCTAssertEqual(transformedError.movableMeanError, baseError.movableMeanError, accuracy: 1e-6)
        XCTAssertEqual(transformedError.fixedDrift, baseError.fixedDrift, accuracy: 1e-6)
        XCTAssertEqual(transformedError.maxFixedDrift, baseError.maxFixedDrift, accuracy: 1e-6)
        XCTAssertEqual(transformedError.achievement, baseError.achievement, accuracy: 1e-6)

        // 4. 若原圖、目標與回圖全體一併平移與縮放，標準化誤差與達成度仍不變
        let shiftedOrig = original.mapValues { CGPoint(x: Double($0.x) * 1.4 + 0.1, y: Double($0.y) * 1.4 - 0.05) }
        let shiftedTarget = targetSkeleton.joints.mapValues { CGPoint(x: Double($0.x) * 1.4 + 0.1, y: Double($0.y) * 1.4 - 0.05) }
        let shiftedRet = baselineReturned.mapValues { CGPoint(x: Double($0.x) * 1.4 + 0.1, y: Double($0.y) * 1.4 - 0.05) }
        let globalScaledError = try PoseTargetSkeleton.jointError(
            returned: shiftedRet,
            target: shiftedTarget,
            original: shiftedOrig,
            movableJoints: targetSkeleton.movableJoints,
            fixedJoints: targetSkeleton.fixedJoints,
            aspectRatio: aspect
        )
        XCTAssertEqual(globalScaledError.movableMeanError, baseError.movableMeanError, accuracy: 1e-6)
        XCTAssertEqual(globalScaledError.fixedDrift, baseError.fixedDrift, accuracy: 1e-6)
        XCTAssertEqual(globalScaledError.achievement, baseError.achievement, accuracy: 1e-6)

        // 5. 若回圖姿勢完全沒改變（等於原關節），達成度應為 0
        let unchangedError = try targetSkeleton.jointError(returned: original)
        XCTAssertEqual(unchangedError.achievement, 0.0, accuracy: 1e-6)
    }

    func testJointErrorRejectsInsufficientAnchorJoints() {
        let target = PoseTargetSkeleton.compute(
            originalJoints: makeStandingJoints(),
            proposal: PosePlan.Proposal(jointTargets: [], summary: "無改動"),
            fixedJoints: [.leftHip, .rightHip]
        )
        let tooFew: [VNHumanBodyPoseObservation.JointName: CGPoint] = [.leftShoulder: CGPoint(x: 0.6, y: 0.7)]
        XCTAssertThrowsError(try target.jointError(returned: tooFew)) { error in
            XCTAssertEqual(error as? PoseTargetSkeletonError, .insufficientJoints)
        }
    }
}
