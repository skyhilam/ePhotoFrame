import CoreGraphics
import ImageIO
import Vision
import XCTest
@testable import ePhotoFrame

final class PoseFidelityEvaluatorTests: XCTestCase {
    // MARK: - Synthetic Scene & Portrait Renderer

    private struct PortraitRenderSpec {
        var width: Int = 600
        var height: Int = 800
        var faceCenter: CGPoint = CGPoint(x: 0.50, y: 0.83) // Vision normalized bottom-left
        var faceWidth: CGFloat = 0.14
        var faceHeight: CGFloat = 0.11
        var faceRollDegrees: Double = 0.0
        var faceYawDegrees: Double = 0.0
        var facePitchDegrees: Double = 0.0
        var mouthOpenness: CGFloat = 0.25
        var eyeOpenness: CGFloat = 0.42
        var pupilHorizontalOffset: CGFloat = 0.0
        var eyebrowLift: CGFloat = 0.0
        var swapFaceAppearance: Bool = false
        var joints: [VNHumanBodyPoseObservation.JointName: AnalyzedJoint]
        var hands: [AnalyzedHandPose]? = [PoseAnalysisFixtures.makeHand()]
        var maskRect: CGRect? = nil
        var warpBackgroundLines: Bool = false
        var alterPreservedShadow: Bool = false
        var globalColorTint: (r: CGFloat, g: CGFloat, b: CGFloat)? = nil
        var cropFraction: CGFloat = 1.0
        var backgroundShiftX: CGFloat = 0.0
        var backgroundScale: CGFloat = 1.0
        var sceneTiltDegrees: Double? = nil
        var sittingHint: Bool = false
    }

    private func renderSyntheticPortrait(_ spec: PortraitRenderSpec) throws -> PoseAnalyzedImage {
        let width = spec.width
        let height = spec.height
        let bytesPerRow = width * 4
        var rgba = Data(count: bytesPerRow * height)

        let drawn = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: OrientedImageCodec.srgbColorSpace,
                      bitmapInfo: OrientedImageCodec.rgbaBitmapInfo.rawValue
                  ) else {
                return false
            }

            let w = CGFloat(width)
            let h = CGFloat(height)

            // 1. 繪製建築直條與水平線背景（支援裁切／縮放／平移動模擬）
            ctx.saveGState()
            if spec.cropFraction < 0.999 {
                let s = 1.0 / spec.cropFraction
                ctx.translateBy(x: w * 0.5, y: h * 0.5)
                ctx.scaleBy(x: s, y: s)
                ctx.translateBy(x: -w * 0.5, y: -h * 0.5)
            } else if abs(spec.backgroundScale - 1.0) > 1e-4 || abs(spec.backgroundShiftX) > 1e-4 {
                ctx.translateBy(x: w * 0.5 + spec.backgroundShiftX * w, y: h * 0.5)
                ctx.scaleBy(x: spec.backgroundScale, y: spec.backgroundScale)
                ctx.translateBy(x: -w * 0.5, y: -h * 0.5)
            }

            ctx.setFillColor(red: 0.86, green: 0.88, blue: 0.91, alpha: 1.0)
            ctx.fill(CGRect(x: -w, y: -h, width: w * 3, height: h * 3))

            // 建築牆面垂直線條、非週期性窗框橫線與地平線（位於保留區左右兩側，具備清晰不重複的 2D 角落特徵）
            ctx.setStrokeColor(red: 0.28, green: 0.34, blue: 0.42, alpha: 1.0)
            ctx.setLineWidth(5.0)
            for fracX in [0.08, 0.20, 0.80, 0.91] as [CGFloat] {
                let x = fracX * w
                ctx.beginPath()
                if spec.warpBackgroundLines {
                    ctx.move(to: CGPoint(x: x, y: h * 0.12))
                    ctx.addCurve(
                        to: CGPoint(x: x, y: h * 0.92),
                        control1: CGPoint(x: x + w * 0.08, y: h * 0.38),
                        control2: CGPoint(x: x - w * 0.08, y: h * 0.66)
                    )
                } else {
                    ctx.move(to: CGPoint(x: x, y: h * 0.12))
                    ctx.addLine(to: CGPoint(x: x, y: h * 0.92))
                }
                ctx.strokePath()
            }
            for fracY in [0.22, 0.47, 0.81] as [CGFloat] {
                let y = fracY * h
                ctx.beginPath()
                ctx.move(to: CGPoint(x: 0.04 * w, y: y))
                ctx.addLine(to: CGPoint(x: 0.23 * w, y: y))
                ctx.move(to: CGPoint(x: 0.77 * w, y: y))
                ctx.addLine(to: CGPoint(x: 0.96 * w, y: y))
                ctx.strokePath()
            }
            // 不對稱局部裝飾方塊（避免左右等距線條於縮放後產生週期性誤配準）
            ctx.setFillColor(red: 0.42, green: 0.48, blue: 0.56, alpha: 1.0)
            ctx.fill(CGRect(x: 0.06 * w, y: 0.58 * h, width: 0.07 * w, height: 0.08 * h))
            ctx.fill(CGRect(x: 0.85 * w, y: 0.30 * h, width: 0.08 * w, height: 0.09 * h))

            // 地面線
            ctx.setStrokeColor(red: 0.35, green: 0.30, blue: 0.28, alpha: 1.0)
            ctx.setLineWidth(5.0)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: 0.04 * w, y: 0.10 * h))
            ctx.addLine(to: CGPoint(x: 0.96 * w, y: 0.10 * h))
            ctx.strokePath()

            // 若要模擬保留區陰影／區塊被竄改，於右側背景加入不自然深色陰影塊
            if spec.alterPreservedShadow {
                ctx.setFillColor(red: 0.10, green: 0.10, blue: 0.14, alpha: 1.0)
                ctx.fill(CGRect(x: 0.72 * w, y: 0.20 * h, width: 0.20 * w, height: 0.35 * h))
            }

            // 2. 繪製人物骨架四肢與軀幹（CGContext 左下角原點與 Vision 一致）
            func px(_ pt: CGPoint) -> CGPoint {
                CGPoint(x: pt.x * w, y: pt.y * h)
            }

            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            if let ls = spec.joints[.leftShoulder]?.location,
               let rs = spec.joints[.rightShoulder]?.location,
               let lh = spec.joints[.leftHip]?.location,
               let rh = spec.joints[.rightHip]?.location {
                // 頸部
                if let neck = spec.joints[.neck]?.location {
                    ctx.setStrokeColor(red: 0.88, green: 0.72, blue: 0.60, alpha: 1.0)
                    ctx.setLineWidth(w * 0.045)
                    ctx.beginPath()
                    ctx.move(to: px(neck))
                    ctx.addLine(to: px(spec.faceCenter))
                    ctx.strokePath()
                }
                // 軀幹多邊形
                ctx.setFillColor(red: 0.22, green: 0.44, blue: 0.68, alpha: 1.0)
                ctx.beginPath()
                ctx.move(to: px(ls))
                ctx.addLine(to: px(rs))
                ctx.addLine(to: px(rh))
                ctx.addLine(to: px(lh))
                ctx.closePath()
                ctx.fillPath()
            }

            let limbPairs: [(VNHumanBodyPoseObservation.JointName, VNHumanBodyPoseObservation.JointName, CGFloat)] = [
                (.leftShoulder, .leftElbow, 0.032),
                (.leftElbow, .leftWrist, 0.026),
                (.rightShoulder, .rightElbow, 0.032),
                (.rightElbow, .rightWrist, 0.026),
                (.leftHip, .leftKnee, 0.038),
                (.leftKnee, .leftAnkle, 0.030),
                (.rightHip, .rightKnee, 0.038),
                (.rightKnee, .rightAnkle, 0.030)
            ]
            for (a, b, relWidth) in limbPairs {
                guard let pa = spec.joints[a]?.location, let pb = spec.joints[b]?.location else { continue }
                ctx.setStrokeColor(red: 0.20, green: 0.26, blue: 0.36, alpha: 1.0)
                ctx.setLineWidth(w * relWidth)
                ctx.beginPath()
                ctx.move(to: px(pa))
                ctx.addLine(to: px(pb))
                ctx.strokePath()
            }

            // 3. 繪製具清晰五官結構之人物臉部（支援旋轉與換臉局部紋理差異）
            let fcx = spec.faceCenter.x * w
            let fcy = spec.faceCenter.y * h
            let fw = spec.faceWidth * w
            let fh = spec.faceHeight * h

            ctx.saveGState()
            ctx.translateBy(x: fcx, y: fcy)
            ctx.rotate(by: CGFloat(spec.faceRollDegrees * .pi / 180.0))

            // 臉蛋膚色底
            if spec.swapFaceAppearance {
                ctx.setFillColor(red: 0.56, green: 0.38, blue: 0.30, alpha: 1.0)
            } else {
                ctx.setFillColor(red: 0.94, green: 0.78, blue: 0.66, alpha: 1.0)
            }
            ctx.fillEllipse(in: CGRect(x: -fw * 0.5, y: -fh * 0.5, width: fw, height: fh))

            // 眉毛
            ctx.setStrokeColor(red: 0.16, green: 0.12, blue: 0.10, alpha: 1.0)
            ctx.setLineWidth(max(2.0, fh * 0.04))
            let browY = fh * (0.24 + spec.eyebrowLift)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: -fw * 0.26, y: browY))
            ctx.addLine(to: CGPoint(x: -fw * 0.06, y: browY + fh * 0.02))
            ctx.move(to: CGPoint(x: fw * 0.06, y: browY + fh * 0.02))
            ctx.addLine(to: CGPoint(x: fw * 0.26, y: browY))
            ctx.strokePath()

            // 眼睛（眼白 + 瞳孔；換臉時改為粗黑方框墨鏡外觀）
            let eyeY = fh * 0.12
            let eyeH = fh * max(0.06, spec.eyeOpenness * 0.18)
            for side in [-1.0, 1.0] as [CGFloat] {
                let ex = side * fw * 0.15
                if spec.swapFaceAppearance {
                    ctx.setFillColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0)
                    ctx.fill(CGRect(x: ex - fw * 0.11, y: eyeY - eyeH * 0.8, width: fw * 0.22, height: eyeH * 1.6))
                } else {
                    ctx.setFillColor(red: 0.98, green: 0.98, blue: 0.98, alpha: 1.0)
                    ctx.fillEllipse(in: CGRect(x: ex - fw * 0.08, y: eyeY - eyeH * 0.5, width: fw * 0.16, height: eyeH))
                    ctx.setFillColor(red: 0.12, green: 0.10, blue: 0.09, alpha: 1.0)
                    let pxOff = spec.pupilHorizontalOffset * fw * 0.08
                    ctx.fillEllipse(in: CGRect(x: ex + pxOff - fw * 0.035, y: eyeY - eyeH * 0.4, width: fw * 0.07, height: eyeH * 0.8))
                }
            }

            // 鼻子陰影
            if spec.swapFaceAppearance {
                ctx.setFillColor(red: 0.95, green: 0.85, blue: 0.30, alpha: 1.0)
                ctx.fill(CGRect(x: -fw * 0.08, y: -fh * 0.12, width: fw * 0.16, height: fh * 0.16))
            } else {
                ctx.setFillColor(red: 0.78, green: 0.58, blue: 0.46, alpha: 1.0)
                ctx.beginPath()
                ctx.move(to: CGPoint(x: 0, y: fh * 0.06))
                ctx.addLine(to: CGPoint(x: -fw * 0.06, y: -fh * 0.10))
                ctx.addLine(to: CGPoint(x: fw * 0.06, y: -fh * 0.10))
                ctx.closePath()
                ctx.fillPath()
            }

            // 嘴巴
            let mouthY = -fh * 0.25
            let mouthH = fh * max(0.04, spec.mouthOpenness * 0.22)
            if spec.swapFaceAppearance {
                ctx.setFillColor(red: 0.12, green: 0.25, blue: 0.82, alpha: 1.0)
                ctx.fill(CGRect(x: -fw * 0.15, y: mouthY - mouthH * 0.6, width: fw * 0.30, height: mouthH * 1.2))
            } else {
                ctx.setFillColor(red: 0.76, green: 0.26, blue: 0.28, alpha: 1.0)
                ctx.fillEllipse(in: CGRect(x: -fw * 0.14, y: mouthY - mouthH * 0.5, width: fw * 0.28, height: mouthH))
            }

            ctx.restoreGState()

            if let tint = spec.globalColorTint {
                ctx.setFillColor(red: tint.r, green: tint.g, blue: tint.b, alpha: 0.32)
                ctx.fill(CGRect(x: -w, y: -h, width: w * 3, height: h * 3))
            }
            ctx.restoreGState()
            return true
        }

        XCTAssertTrue(drawn)
        let cgImage = try OrientedImageCodec.makeCGImage(from: rgba, width: width, height: height)
        let upright = UprightRGBAImage(width: width, height: height, bytesPerRow: bytesPerRow, rgbaBytes: rgba, cgImage: cgImage)

        // 建構精確對應圖像繪製位置（加上裁切變換）的注入分析結果
        let aspect = Double(width) / Double(height)
        func applyFrameTransform(_ pt: CGPoint) -> CGPoint {
            var p = pt
            if spec.cropFraction < 0.999 {
                let s = 1.0 / spec.cropFraction
                p = CGPoint(x: 0.5 + (p.x - 0.5) * s, y: 0.5 + (p.y - 0.5) * s)
            } else if abs(spec.backgroundScale - 1.0) > 1e-4 || abs(spec.backgroundShiftX) > 1e-4 {
                p = CGPoint(
                    x: 0.5 + spec.backgroundShiftX + (p.x - 0.5) * spec.backgroundScale,
                    y: 0.5 + (p.y - 0.5) * spec.backgroundScale
                )
            }
            return p
        }

        let transformedJoints = spec.joints.mapValues { j in
            AnalyzedJoint(location: applyFrameTransform(j.location), confidence: j.confidence)
        }

        let faceBoxRaw = CGRect(
            x: spec.faceCenter.x - spec.faceWidth * 0.5,
            y: spec.faceCenter.y - spec.faceHeight * 0.5,
            width: spec.faceWidth,
            height: spec.faceHeight
        )
        let faceBoxCenter = applyFrameTransform(CGPoint(x: faceBoxRaw.midX, y: faceBoxRaw.midY))
        let scaleFactor: CGFloat = spec.cropFraction < 0.999 ? (1.0 / spec.cropFraction) : CGFloat(spec.backgroundScale)
        let finalFaceBox = CGRect(
            x: faceBoxCenter.x - (spec.faceWidth * scaleFactor) * 0.5,
            y: faceBoxCenter.y - (spec.faceHeight * scaleFactor) * 0.5,
            width: spec.faceWidth * scaleFactor,
            height: spec.faceHeight * scaleFactor
        )

        let landmarks = buildRotatedFaceLandmarks(
            faceCenter: spec.faceCenter,
            faceWidth: spec.faceWidth,
            faceHeight: spec.faceHeight,
            rollDegrees: spec.faceRollDegrees,
            aspectRatio: aspect,
            mouthOpenness: spec.mouthOpenness,
            eyeOpenness: spec.eyeOpenness,
            pupilOffset: spec.pupilHorizontalOffset,
            eyebrowLift: spec.eyebrowLift,
            frameTransform: applyFrameTransform
        )

        let face = AnalyzedFace(
            boundingBox: finalFaceBox,
            confidence: 0.96,
            roll: spec.faceRollDegrees * .pi / 180.0,
            yaw: spec.faceYawDegrees * .pi / 180.0,
            pitch: spec.facePitchDegrees * .pi / 180.0,
            landmarks: landmarks
        )

        let maskBox: CGRect = {
            if let explicit = spec.maskRect {
                return explicit
            }
            var pts = spec.joints.values.map(\.location)
            pts.append(CGPoint(x: spec.faceCenter.x - spec.faceWidth * 0.5, y: spec.faceCenter.y - spec.faceHeight * 0.5))
            pts.append(CGPoint(x: spec.faceCenter.x + spec.faceWidth * 0.5, y: spec.faceCenter.y + spec.faceHeight * 0.5))
            let minX = max(0.0, (pts.map(\.x).min() ?? 0.30) - 0.03)
            let maxX = min(1.0, (pts.map(\.x).max() ?? 0.70) + 0.03)
            let minY = max(0.0, (pts.map(\.y).min() ?? 0.06) - 0.03)
            let maxY = min(1.0, (pts.map(\.y).max() ?? 0.92) + 0.03)
            return CGRect(x: minX, y: minY, width: max(0.05, maxX - minX), height: max(0.05, maxY - minY))
        }()
        let transformedMaskMin = applyFrameTransform(CGPoint(x: maskBox.minX, y: maskBox.minY))
        let transformedMaskMax = applyFrameTransform(CGPoint(x: maskBox.maxX, y: maskBox.maxY))
        let clampedMask = CGRect(
            x: max(0.0, transformedMaskMin.x),
            y: max(0.0, transformedMaskMin.y),
            width: min(1.0, transformedMaskMax.x) - max(0.0, transformedMaskMin.x),
            height: min(1.0, transformedMaskMax.y) - max(0.0, transformedMaskMin.y)
        )
        let mask = PoseAnalysisFixtures.makeMask(foregroundRect: clampedMask)

        let analysis = PoseBodyAnalysis(
            imageDimensions: ImageDimensions(width: width, height: height),
            focalLength35mm: 35.0,
            faces: [face],
            bodies: [AnalyzedBodyPose(joints: transformedJoints, confidence: 0.95)],
            hands: spec.hands,
            personMask: mask,
            sharpness: PoseAnalysisFixtures.defaultSharpness,
            sceneTiltDegrees: spec.sceneTiltDegrees,
            sittingSupportHint: spec.sittingHint
        )

        return PoseAnalyzedImage(analysis: analysis, image: upright)
    }

    private func buildRotatedFaceLandmarks(
        faceCenter: CGPoint,
        faceWidth: CGFloat,
        faceHeight: CGFloat,
        rollDegrees: Double,
        aspectRatio: Double,
        mouthOpenness: CGFloat,
        eyeOpenness: CGFloat,
        pupilOffset: CGFloat,
        eyebrowLift: CGFloat,
        frameTransform: (CGPoint) -> CGPoint
    ) -> AnalyzedFaceLandmarks {
        let rad = rollDegrees * .pi / 180.0
        let cosA = cos(rad)
        let sinA = sin(rad)

        func pt(_ rx: CGFloat, _ ry: CGFloat) -> AnalyzedLandmarkPoint {
            // 相對臉中心轉成等向比例後旋轉，再換回標準化左下角座標
            let dxIso = Double(rx * faceWidth) * aspectRatio
            let dyIso = Double(ry * faceHeight)
            let rotX = dxIso * cosA - dyIso * sinA
            let rotY = dxIso * sinA + dyIso * cosA
            let rawPt = CGPoint(
                x: faceCenter.x + CGFloat(rotX / aspectRatio),
                y: faceCenter.y + CGFloat(rotY)
            )
            return AnalyzedLandmarkPoint(location: frameTransform(rawPt), confidence: 0.96)
        }

        let eyeHalfH = max(0.02, eyeOpenness * 0.09)
        let mouthHalfH = max(0.02, mouthOpenness * 0.11)
        let browY = 0.24 + eyebrowLift

        return AnalyzedFaceLandmarks(
            leftEye: [pt(-0.23, 0.12), pt(-0.15, 0.12 + eyeHalfH), pt(-0.07, 0.12), pt(-0.15, 0.12 - eyeHalfH)],
            rightEye: [pt(0.07, 0.12), pt(0.15, 0.12 + eyeHalfH), pt(0.23, 0.12), pt(0.15, 0.12 - eyeHalfH)],
            leftPupil: [pt(-0.15 + pupilOffset * 0.07, 0.12)],
            rightPupil: [pt(0.15 + pupilOffset * 0.07, 0.12)],
            leftEyebrow: [pt(-0.25, browY), pt(-0.15, browY + 0.02), pt(-0.06, browY)],
            rightEyebrow: [pt(0.06, browY), pt(0.15, browY + 0.02), pt(0.25, browY)],
            nose: [pt(-0.06, -0.09), pt(0.0, -0.06), pt(0.06, -0.09)],
            noseCrest: [pt(0.0, 0.08), pt(0.0, 0.0), pt(0.0, -0.08)],
            outerLips: [pt(-0.14, -0.25), pt(0.0, -0.25 + mouthHalfH), pt(0.14, -0.25), pt(0.0, -0.25 - mouthHalfH)],
            innerLips: [pt(-0.10, -0.25), pt(0.0, -0.25 + mouthHalfH * 0.6), pt(0.10, -0.25), pt(0.0, -0.25 - mouthHalfH * 0.6)],
            faceContour: [pt(-0.42, 0.05), pt(-0.28, -0.28), pt(0.0, -0.44), pt(0.28, -0.28), pt(0.42, 0.05)],
            confidence: 0.96
        )
    }

    private func makePassingJudge() -> PoseJudge {
        PoseJudge(
            identitySame: true,
            expressionSame: true,
            gazeSame: true,
            bodyShapeSame: true,
            headBodyRatioOK: true,
            handsOK: true,
            feetGrounded: true,
            supportsContinuous: true,
            heldObjectsIntact: true,
            clothingLogoIntact: true,
            backgroundLinesOK: true,
            occlusionFillOK: true,
            lightingShadowOK: true,
            poseChanged: true,
            poseImproved: true,
            confidence: 0.93,
            rejectReasons: []
        )
    }

    private func makeDefaultPlan(
        postureIssues: [PostureIssue] = [.shoulderTilt],
        supports: [PosePlan.Support] = [
            PosePlan.Support(
                type: .ground,
                position: PosePlan.NormalizedPoint(x: 0.50, y: 0.09),
                contactJoints: [.leftAnkle, .rightAnkle]
            )
        ],
        movableJoints: [PlanJoint] = [.neck, .leftShoulder, .rightShoulder, .leftElbow, .leftWrist, .rightElbow, .rightWrist, .nose, .leftEye, .rightEye, .leftEar, .rightEar],
        fixedJoints: [PlanJoint] = [.leftHip, .rightHip, .root, .leftKnee, .rightKnee, .leftAnkle, .rightAnkle],
        noClearImprovement: Bool = false,
        proposals: [PosePlan.Proposal] = [
            PosePlan.Proposal(
                jointTargets: [.init(joint: .leftElbow, direction: .outward, amplitude: 0.08)],
                summary: "自然調整姿勢並維持原支撐。"
            )
        ]
    ) -> PosePlan {
        PosePlan(
            scene: PosePlan.Scene(environment: .indoor, sceneType: .homeInterior),
            postureIssues: postureIssues,
            bodySupport: .standing,
            supports: supports,
            heldObjects: [],
            occlusions: [],
            lighting: PosePlan.Lighting(direction: .front, quality: .soft),
            movableJoints: movableJoints,
            fixedJoints: fixedJoints,
            noClearImprovement: noClearImprovement,
            proposals: proposals
        )
    }

    // MARK: - Core Passing & Head Movement Tests

    func testReasonableHeadTranslationWithEightDegreeRollPasses() throws {
        let origJoints = PoseAnalysisFixtures.makeStandingJoints()
        let orig = try renderSyntheticPortrait(PortraitRenderSpec(joints: origJoints))

        let plan = makeDefaultPlan()
        let target = PoseTargetSkeleton.compute(
            originalJoints: origJoints.mapValues(\.location),
            proposal: PosePlan.Proposal(
                jointTargets: [
                    .init(joint: .leftElbow, direction: .outward, amplitude: 0.07),
                    .init(joint: .leftWrist, direction: .upRight, amplitude: 0.10)
                ],
                summary: "自然微調左臂與頭頸姿態。"
            ),
            fixedJoints: [.leftHip, .rightHip, .root, .leftKnee, .rightKnee, .leftAnkle, .rightAnkle],
            movableJoints: [.leftElbow, .leftWrist],
            intent: .arrange,
            aspectRatio: 600.0 / 800.0
        )

        var candJoints = PoseAnalysisFixtures.makeStandingJoints(
            overrides: [
                .nose: CGPoint(x: 0.53, y: 0.85),
                .leftEye: CGPoint(x: 0.555, y: 0.873),
                .rightEye: CGPoint(x: 0.505, y: 0.867),
                .leftEar: CGPoint(x: 0.575, y: 0.862),
                .rightEar: CGPoint(x: 0.485, y: 0.857),
                .neck: CGPoint(x: 0.52, y: 0.755),
                .leftElbow: target.joints[.leftElbow]!,
                .leftWrist: target.joints[.leftWrist]!
            ]
        )
        // 雙腳保持穩定接地（約 2px 微動）
        candJoints[.leftAnkle] = AnalyzedJoint(location: CGPoint(x: 0.58, y: 0.092), confidence: 0.94)
        candJoints[.rightAnkle] = AnalyzedJoint(location: CGPoint(x: 0.42, y: 0.091), confidence: 0.94)

        let cand = try renderSyntheticPortrait(
            PortraitRenderSpec(
                faceCenter: CGPoint(x: 0.53, y: 0.85),
                faceRollDegrees: 8.0,
                faceYawDegrees: 5.0,
                facePitchDegrees: -4.0,
                joints: candJoints
            )
        )

        let arrangeReport = PoseFidelityEvaluator.evaluate(
            original: orig,
            candidate: cand,
            intent: .arrange,
            target: target,
            plan: plan,
            judge: makePassingJudge()
        )
        XCTAssertTrue(arrangeReport.isAccepted, "Reasonable translation + 8 deg roll in arrange should pass, rejects: \(arrangeReport.hardRejects)")
        XCTAssertEqual(arrangeReport.metrics.face.rollDeltaDegrees, 8.0, accuracy: 0.8)
        XCTAssertGreaterThan(arrangeReport.metrics.face.localHOGSimilarity, 0.72)
        XCTAssertGreaterThan(arrangeReport.metrics.face.localNCCSimilarity, 0.65)
        XCTAssertGreaterThan(arrangeReport.heuristicScore, 0.5)

        let postureReport = PoseFidelityEvaluator.evaluate(
            original: orig,
            candidate: cand,
            intent: .posture,
            plan: makeDefaultPlan(postureIssues: [.none]),
            judge: makePassingJudge()
        )
        XCTAssertTrue(postureReport.isAccepted, "Reasonable translation + 8 deg roll in posture should pass, rejects: \(postureReport.hardRejects)")
    }

    // MARK: - Requester Correction Regressions (Posture vs Arrange)

    func testPostureAcceptsVisibleShoulderTiltCorrectionAndNaturalNeckMoveEvenWithMismatchedArrangeTarget() throws {
        // 原圖為 900x1200（比例 0.75），呈現 13.2 度可見肩斜
        let aspect = 900.0 / 1200.0
        let shoulderCenter = CGPoint(x: 0.50, y: 0.71)
        let tiltRad = 13.2 * Double.pi / 180.0
        let halfSpanIso = 0.11 * aspect
        let origLeftShoulder = CGPoint(
            x: shoulderCenter.x + CGFloat((halfSpanIso * cos(tiltRad)) / aspect),
            y: shoulderCenter.y + CGFloat(halfSpanIso * sin(tiltRad))
        )
        let origRightShoulder = CGPoint(
            x: shoulderCenter.x - CGFloat((halfSpanIso * cos(tiltRad)) / aspect),
            y: shoulderCenter.y - CGFloat(halfSpanIso * sin(tiltRad))
        )

        let origJoints = PoseAnalysisFixtures.makeStandingJoints(
            overrides: [
                .leftShoulder: origLeftShoulder,
                .rightShoulder: origRightShoulder,
                .neck: CGPoint(x: 0.50, y: 0.74)
            ]
        )
        let orig = try renderSyntheticPortrait(
            PortraitRenderSpec(
                width: 900,
                height: 1200,
                joints: origJoints
            )
        )

        // 候選圖將肩斜修正至 0.3 度，頸關節自然移動 23px（約 23/1200），雙腳移動約 2px（約 2/1200）
        let fixedRad = 0.3 * Double.pi / 180.0
        let candLeftShoulder = CGPoint(
            x: shoulderCenter.x + CGFloat((halfSpanIso * cos(fixedRad)) / aspect),
            y: shoulderCenter.y + CGFloat(halfSpanIso * sin(fixedRad))
        )
        let candRightShoulder = CGPoint(
            x: shoulderCenter.x - CGFloat((halfSpanIso * cos(fixedRad)) / aspect),
            y: shoulderCenter.y - CGFloat(halfSpanIso * sin(fixedRad))
        )
        let neckShiftY = CGFloat(23.0 / 1200.0)
        let footShiftY = CGFloat(2.0 / 1200.0)

        let candJoints = PoseAnalysisFixtures.makeStandingJoints(
            overrides: [
                .leftShoulder: candLeftShoulder,
                .rightShoulder: candRightShoulder,
                .neck: CGPoint(x: 0.508, y: 0.74 + neckShiftY),
                .nose: CGPoint(x: 0.508, y: 0.83 + neckShiftY),
                .leftEye: CGPoint(x: 0.533, y: 0.85 + neckShiftY),
                .rightEye: CGPoint(x: 0.483, y: 0.85 + neckShiftY),
                .leftEar: CGPoint(x: 0.553, y: 0.84 + neckShiftY),
                .rightEar: CGPoint(x: 0.463, y: 0.84 + neckShiftY),
                .leftAnkle: CGPoint(x: 0.58, y: 0.09 + footShiftY),
                .rightAnkle: CGPoint(x: 0.42, y: 0.09 + footShiftY)
            ]
        )
        let cand = try renderSyntheticPortrait(
            PortraitRenderSpec(
                width: 900,
                height: 1200,
                faceCenter: CGPoint(x: 0.508, y: 0.83 + neckShiftY),
                joints: candJoints
            )
        )

        // 手動指派一個針對手臂大幅擺動（與體態修正無關）的特定 arrange 目標骨架，使其 jointError 達成度為 0
        let mismatchedArrangeTarget = PoseTargetSkeleton.compute(
            originalJoints: origJoints.mapValues(\.location),
            proposal: PosePlan.Proposal(
                jointTargets: [
                    .init(joint: .leftElbow, direction: .upLeft, amplitude: 0.14),
                    .init(joint: .leftWrist, direction: .upLeft, amplitude: 0.15)
                ],
                summary: "大幅抬起左手擺拍"
            ),
            fixedJoints: [.leftHip, .rightHip, .root, .leftKnee, .rightKnee, .leftAnkle, .rightAnkle],
            movableJoints: [.leftElbow, .leftWrist],
            intent: .arrange,
            aspectRatio: aspect
        )
        let mismatchedError = try mismatchedArrangeTarget.jointError(returned: candJoints.mapValues(\.location))
        XCTAssertEqual(mismatchedError.achievement, 0.0, accuracy: 1e-6)

        let posturePlan = makeDefaultPlan(
            postureIssues: [.shoulderTilt],
            movableJoints: [.neck, .leftShoulder, .rightShoulder, .nose, .leftEye, .rightEye, .leftEar, .rightEar],
            proposals: [
                PosePlan.Proposal(
                    jointTargets: [
                        .init(joint: .leftShoulder, direction: .down, amplitude: 0.02),
                        .init(joint: .rightShoulder, direction: .up, amplitude: 0.02)
                    ],
                    summary: "平衡雙肩傾側並自然帶動頭頸。"
                )
            ]
        )

        let report = PoseFidelityEvaluator.evaluate(
            original: orig,
            candidate: cand,
            intent: .posture,
            target: mismatchedArrangeTarget,
            plan: posturePlan,
            judge: makePassingJudge()
        )

        XCTAssertTrue(
            report.isAccepted,
            "Posture mode must judge visible posture improvement and allow natural neck movement without false rejection by an unrelated arrange target, got: \(report.hardRejects)"
        )
        XCTAssertGreaterThan(report.metrics.body.postureOriginalShoulderTiltDegrees ?? 0.0, 12.0)
        XCTAssertLessThan(report.metrics.body.postureCandidateShoulderTiltDegrees ?? 99.0, 1.0)
    }

    func testArrangeRejectsUnchangedOriginalWhenTargetHasZeroIntendedDisplacementOrZeroComparedJoints() throws {
        let origJoints = PoseAnalysisFixtures.makeStandingJoints()
        let orig = try renderSyntheticPortrait(PortraitRenderSpec(joints: origJoints))
        let unchangedCand = try renderSyntheticPortrait(PortraitRenderSpec(joints: origJoints))

        // 情況 1：零預期位移之 target（jointTargets 為空 -> PoseTargetSkeleton.jointError 原生會回退到 achievement = 1.0）
        let zeroTarget = PoseTargetSkeleton.compute(
            originalJoints: origJoints.mapValues(\.location),
            proposal: PosePlan.Proposal(jointTargets: [], summary: "無改動目標"),
            fixedJoints: [.leftHip, .rightHip, .root, .leftKnee, .rightKnee, .leftAnkle, .rightAnkle],
            movableJoints: [.leftElbow, .leftWrist],
            intent: .arrange,
            aspectRatio: 600.0 / 800.0
        )
        let rawZeroJE = try zeroTarget.jointError(returned: origJoints.mapValues(\.location))
        XCTAssertEqual(rawZeroJE.achievement, 1.0, accuracy: 1e-6, "Confirm baseline jointError tolerance fallback triggers on zero intended move")

        let zeroTargetReport = PoseFidelityEvaluator.evaluate(
            original: orig,
            candidate: unchangedCand,
            intent: .arrange,
            target: zeroTarget,
            plan: makeDefaultPlan()
        )
        XCTAssertFalse(zeroTargetReport.isAccepted)
        XCTAssertTrue(zeroTargetReport.hardRejects.contains(.poseNotImproved))
        XCTAssertFalse(zeroTargetReport.metrics.body.arrangeHasObservableTarget)
        XCTAssertEqual(zeroTargetReport.metrics.body.arrangeAchievement, 0.0)

        // 情況 2：零比較關節（target 僅指定左腕為 movable，但候選圖缺失左腕關節 -> comparedMovableCount == 0）
        let wristOnlyTarget = PoseTargetSkeleton.compute(
            originalJoints: origJoints.mapValues(\.location),
            proposal: PosePlan.Proposal(
                jointTargets: [.init(joint: .leftWrist, direction: .upLeft, amplitude: 0.12)],
                summary: "抬起左手腕"
            ),
            fixedJoints: [.leftHip, .rightHip, .root, .leftKnee, .rightKnee, .leftAnkle, .rightAnkle],
            movableJoints: [.leftWrist],
            intent: .arrange,
            aspectRatio: 600.0 / 800.0
        )
        let candMissingWristJoints = PoseAnalysisFixtures.makeStandingJoints(omitting: [.leftWrist])
        let candMissingWrist = try renderSyntheticPortrait(PortraitRenderSpec(joints: candMissingWristJoints))
        let rawEmptyCompareJE = try wristOnlyTarget.jointError(returned: candMissingWristJoints.mapValues(\.location))
        XCTAssertEqual(rawEmptyCompareJE.comparedMovableCount, 0)
        XCTAssertEqual(rawEmptyCompareJE.achievement, 1.0, accuracy: 1e-6)

        let zeroComparedReport = PoseFidelityEvaluator.evaluate(
            original: orig,
            candidate: candMissingWrist,
            intent: .arrange,
            target: wristOnlyTarget,
            plan: makeDefaultPlan()
        )
        XCTAssertFalse(zeroComparedReport.isAccepted)
        XCTAssertTrue(zeroComparedReport.hardRejects.contains(.poseNotImproved))
        XCTAssertFalse(zeroComparedReport.metrics.body.arrangeHasObservableTarget)
        XCTAssertEqual(zeroComparedReport.metrics.body.arrangeAchievement, 0.0)

        // 情況 3：具明確可觀測目標但回圖完全未動原圖
        let unchangedWithObservableTarget = PoseFidelityEvaluator.evaluate(
            original: orig,
            candidate: unchangedCand,
            intent: .arrange,
            target: wristOnlyTarget,
            plan: makeDefaultPlan()
        )
        XCTAssertFalse(unchangedWithObservableTarget.isAccepted)
        XCTAssertTrue(unchangedWithObservableTarget.hardRejects.contains(.poseUnchanged))
        XCTAssertTrue(unchangedWithObservableTarget.hardRejects.contains(.poseNotImproved))
    }

    func testPostureDoesNotStraightenNormalCameraTilt() throws {
        let origAnalysis = PoseAnalysisFixtures.makeRotatedAnalysis(
            tiltDegrees: 10.0,
            dimensions: ImageDimensions(width: 600, height: 800),
            sceneTiltDegrees: 10.0
        )
        let orig = try renderSyntheticPortrait(
            PortraitRenderSpec(
                faceCenter: CGPoint(x: origAnalysis.primaryFace!.boundingBox.midX, y: origAnalysis.primaryFace!.boundingBox.midY),
                faceRollDegrees: 10.0,
                joints: origAnalysis.primaryBody!.joints,
                sceneTiltDegrees: 10.0
            )
        )
        // 強行將原本傾斜的雙肩與頭擺正至 0 度
        let straightenedJoints = PoseAnalysisFixtures.makeStandingJoints()
        let cand = try renderSyntheticPortrait(
            PortraitRenderSpec(
                faceRollDegrees: 0.0,
                joints: straightenedJoints,
                sceneTiltDegrees: 0.0
            )
        )
        let plan = makeDefaultPlan(postureIssues: [.none], noClearImprovement: true)

        let report = PoseFidelityEvaluator.evaluate(
            original: PoseAnalyzedImage(analysis: origAnalysis, image: orig.image),
            candidate: cand,
            intent: .posture,
            target: nil,
            plan: plan
        )
        XCTAssertFalse(report.isAccepted)
        XCTAssertTrue(report.metrics.body.postureCameraTiltOvercorrected)
        XCTAssertTrue(report.hardRejects.contains(.poseNotImproved))
    }

    // MARK: - Hard Reject Regression Cases (Acceptance 7)

    func testSamePositionFaceSwapWithIdenticalLandmarksIsRejected() throws {
        let origJoints = PoseAnalysisFixtures.makeStandingJoints()
        let orig = try renderSyntheticPortrait(PortraitRenderSpec(joints: origJoints))

        var candJoints = origJoints
        candJoints[.leftWrist] = AnalyzedJoint(location: CGPoint(x: 0.74, y: 0.56), confidence: 0.94)
        candJoints[.leftElbow] = AnalyzedJoint(location: CGPoint(x: 0.69, y: 0.62), confidence: 0.94)

        // 完全相同五官 landmark 座標，但臉部局部紋理／色彩／外觀已被替換
        let swapped = try renderSyntheticPortrait(
            PortraitRenderSpec(
                swapFaceAppearance: true,
                joints: candJoints
            )
        )

        let report = PoseFidelityEvaluator.evaluate(
            original: orig,
            candidate: swapped,
            intent: .posture,
            target: nil,
            plan: makeDefaultPlan(postureIssues: [.none])
        )
        XCTAssertFalse(report.isAccepted)
        XCTAssertTrue(report.hardRejects.contains(.faceAppearanceMismatch), "Got: \(report.hardRejects)")
        XCTAssertEqual(report.heuristicScore, 0.0)
    }

    func testExpressionDriftAndGazeDriftAreRejected() throws {
        let origJoints = PoseAnalysisFixtures.makeStandingJoints()
        let orig = try renderSyntheticPortrait(PortraitRenderSpec(joints: origJoints))

        var movedJoints = origJoints
        movedJoints[.leftElbow] = AnalyzedJoint(location: CGPoint(x: 0.69, y: 0.61), confidence: 0.94)
        movedJoints[.leftWrist] = AnalyzedJoint(location: CGPoint(x: 0.73, y: 0.53), confidence: 0.94)

        // 嘴張大（表情漂移）
        let openMouth = try renderSyntheticPortrait(
            PortraitRenderSpec(
                mouthOpenness: 0.95,
                joints: movedJoints
            )
        )
        let exprReport = PoseFidelityEvaluator.evaluate(
            original: orig,
            candidate: openMouth,
            intent: .posture,
            plan: makeDefaultPlan(postureIssues: [.none])
        )
        XCTAssertFalse(exprReport.isAccepted)
        XCTAssertTrue(exprReport.hardRejects.contains(.expressionDrift), "Got: \(exprReport.hardRejects)")

        // 視線偏移（瞳孔相對眼輪廓大幅左移）
        let shiftedGaze = try renderSyntheticPortrait(
            PortraitRenderSpec(
                pupilHorizontalOffset: -0.65,
                joints: movedJoints
            )
        )
        let gazeReport = PoseFidelityEvaluator.evaluate(
            original: orig,
            candidate: shiftedGaze,
            intent: .posture,
            plan: makeDefaultPlan(postureIssues: [.none])
        )
        XCTAssertFalse(gazeReport.isAccepted)
        XCTAssertTrue(gazeReport.hardRejects.contains(.gazeDrift), "Got: \(gazeReport.hardRejects)")
    }

    func testColorOnlyEditAndCropOnlyEditAreRejected() throws {
        let origJoints = PoseAnalysisFixtures.makeStandingJoints()
        let orig = try renderSyntheticPortrait(PortraitRenderSpec(joints: origJoints))

        // 只改色調
        let tinted = try renderSyntheticPortrait(
            PortraitRenderSpec(
                joints: origJoints,
                globalColorTint: (r: 0.98, g: 0.62, b: 0.18)
            )
        )
        let colorReport = PoseFidelityEvaluator.evaluate(
            original: orig,
            candidate: tinted,
            intent: .posture,
            plan: makeDefaultPlan()
        )
        XCTAssertFalse(colorReport.isAccepted)
        XCTAssertTrue(colorReport.hardRejects.contains(.colorOnlyEdit), "Got: \(colorReport.hardRejects)")

        // 只裁切（中心 80% 放大構圖，關節相對位置與夾角不變）
        let cropped = try renderSyntheticPortrait(
            PortraitRenderSpec(
                joints: origJoints,
                cropFraction: 0.80
            )
        )
        let cropReport = PoseFidelityEvaluator.evaluate(
            original: orig,
            candidate: cropped,
            intent: .posture,
            plan: makeDefaultPlan()
        )
        XCTAssertFalse(cropReport.isAccepted)
        XCTAssertTrue(cropReport.hardRejects.contains(.cropOnlyEdit), "Got: \(cropReport.hardRejects)")
    }

    func testSittingFloatingAndHandOffRailingAreRejected() throws {
        // 坐姿懸空測試
        let sitOrigJoints = PoseAnalysisFixtures.makeSittingJoints(includeAnkles: true)
        let sitOrig = try renderSyntheticPortrait(
            PortraitRenderSpec(
                joints: sitOrigJoints,
                sittingHint: true
            )
        )
        var floatingHipJoints = sitOrigJoints
        floatingHipJoints[.leftHip] = AnalyzedJoint(location: CGPoint(x: 0.54, y: 0.55), confidence: 0.94)
        floatingHipJoints[.rightHip] = AnalyzedJoint(location: CGPoint(x: 0.38, y: 0.55), confidence: 0.94)
        floatingHipJoints[.root] = AnalyzedJoint(location: CGPoint(x: 0.46, y: 0.55), confidence: 0.94)
        floatingHipJoints[.leftWrist] = AnalyzedJoint(location: CGPoint(x: 0.69, y: 0.56), confidence: 0.94)
        let sitFloating = try renderSyntheticPortrait(
            PortraitRenderSpec(
                joints: floatingHipJoints,
                sittingHint: true
            )
        )
        let sitPlan = PosePlan(
            scene: .init(environment: .indoor, sceneType: .cafeRestaurant),
            postureIssues: [.slouching],
            bodySupport: .sitting,
            supports: [.init(type: .chair, position: .init(x: 0.46, y: 0.46), contactJoints: [.leftHip, .rightHip])],
            heldObjects: [],
            occlusions: [],
            lighting: .init(direction: .front, quality: .soft),
            movableJoints: [.neck, .leftShoulder, .rightShoulder, .leftElbow, .leftWrist],
            fixedJoints: [.leftHip, .rightHip, .root],
            noClearImprovement: false,
            proposals: [.init(jointTargets: [.init(joint: .leftWrist, direction: .up, amplitude: 0.06)], summary: "坐姿挺背微動手臂")]
        )
        let sitReport = PoseFidelityEvaluator.evaluate(
            original: sitOrig,
            candidate: sitFloating,
            intent: .posture,
            plan: sitPlan
        )
        XCTAssertFalse(sitReport.isAccepted)
        XCTAssertTrue(sitReport.hardRejects.contains(.supportContactLost), "Got: \(sitReport.hardRejects)")

        // 手離欄杆測試
        let railOrigJoints = PoseAnalysisFixtures.makeStandingJoints()
        let railOrig = try renderSyntheticPortrait(PortraitRenderSpec(joints: railOrigJoints))
        var handOffJoints = railOrigJoints
        handOffJoints[.rightWrist] = AnalyzedJoint(location: CGPoint(x: 0.18, y: 0.62), confidence: 0.94)
        handOffJoints[.rightElbow] = AnalyzedJoint(location: CGPoint(x: 0.25, y: 0.66), confidence: 0.94)
        let handOffCand = try renderSyntheticPortrait(PortraitRenderSpec(joints: handOffJoints))
        let railPlan = makeDefaultPlan(
            supports: [
                .init(type: .ground, position: .init(x: 0.50, y: 0.09), contactJoints: [.leftAnkle, .rightAnkle]),
                .init(type: .railing, position: .init(x: 0.33, y: 0.46), contactJoints: [.rightWrist])
            ],
            fixedJoints: [.leftHip, .rightHip, .root, .leftAnkle, .rightAnkle, .rightWrist]
        )
        let railReport = PoseFidelityEvaluator.evaluate(
            original: railOrig,
            candidate: handOffCand,
            intent: .arrange,
            target: PoseTargetSkeleton.compute(
                originalJoints: railOrigJoints.mapValues(\.location),
                proposal: railPlan.proposals[0],
                fixedJoints: Set(railPlan.fixedJoints),
                supportContactJoints: [.leftAnkle, .rightAnkle, .rightWrist],
                intent: .arrange
            ),
            plan: railPlan
        )
        XCTAssertFalse(railReport.isAccepted)
        XCTAssertTrue(railReport.hardRejects.contains(.supportContactLost), "Got: \(railReport.hardRejects)")
    }

    func testBackgroundLineWarpAndShadowModificationAreRejected() throws {
        let origJoints = PoseAnalysisFixtures.makeStandingJoints()
        let orig = try renderSyntheticPortrait(PortraitRenderSpec(joints: origJoints))

        var movedJoints = origJoints
        movedJoints[.leftElbow] = AnalyzedJoint(location: CGPoint(x: 0.69, y: 0.61), confidence: 0.94)
        movedJoints[.leftWrist] = AnalyzedJoint(location: CGPoint(x: 0.74, y: 0.54), confidence: 0.94)

        // 背景直線扭曲
        let warpedBg = try renderSyntheticPortrait(
            PortraitRenderSpec(
                joints: movedJoints,
                warpBackgroundLines: true
            )
        )
        let warpReport = PoseFidelityEvaluator.evaluate(
            original: orig,
            candidate: warpedBg,
            intent: .posture,
            plan: makeDefaultPlan(postureIssues: [.none])
        )
        XCTAssertFalse(warpReport.isAccepted)
        XCTAssertTrue(warpReport.hardRejects.contains(.backgroundStructureDistorted), "Got: \(warpReport.hardRejects)")

        // 保留區陰影／區塊被竄改
        let shadowAltered = try renderSyntheticPortrait(
            PortraitRenderSpec(
                joints: movedJoints,
                alterPreservedShadow: true
            )
        )
        let shadowReport = PoseFidelityEvaluator.evaluate(
            original: orig,
            candidate: shadowAltered,
            intent: .posture,
            plan: makeDefaultPlan(postureIssues: [.none])
        )
        XCTAssertFalse(shadowReport.isAccepted)
        XCTAssertTrue(
            shadowReport.hardRejects.contains(.backgroundStructureDistorted) ||
            shadowReport.hardRejects.contains(.lightingOrShadowMismatch),
            "Got: \(shadowReport.hardRejects)"
        )
    }

    func testHeadBodyRatioDistortionIsRejectedAndOriginalBytesAreImmutable() throws {
        let origJoints = PoseAnalysisFixtures.makeStandingJoints()
        let orig = try renderSyntheticPortrait(PortraitRenderSpec(joints: origJoints))
        let snapshotOrigBytes = Data(orig.image.rgbaBytes)

        var movedJoints = origJoints
        movedJoints[.leftElbow] = AnalyzedJoint(location: CGPoint(x: 0.69, y: 0.61), confidence: 0.94)
        movedJoints[.leftWrist] = AnalyzedJoint(location: CGPoint(x: 0.73, y: 0.53), confidence: 0.94)

        // 頭身比極端畸變（頭部放大逾 1.6 倍）
        let distortedHead = try renderSyntheticPortrait(
            PortraitRenderSpec(
                faceWidth: 0.24,
                faceHeight: 0.20,
                joints: movedJoints
            )
        )

        let report = PoseFidelityEvaluator.evaluate(
            original: orig,
            candidate: distortedHead,
            intent: .posture,
            plan: makeDefaultPlan(postureIssues: [.none])
        )
        XCTAssertFalse(report.isAccepted)
        XCTAssertTrue(report.hardRejects.contains(.headBodyRatioDistorted), "Got: \(report.hardRejects)")
        XCTAssertEqual(orig.image.rgbaBytes, snapshotOrigBytes, "Original image bytes must remain strictly unchanged")
    }

    func testFeetFloatingLimbDistortionHandLossAndJudgeGatesAreRejected() throws {
        let origJoints = PoseAnalysisFixtures.makeStandingJoints()
        let orig = try renderSyntheticPortrait(PortraitRenderSpec(joints: origJoints))

        // 雙腳懸空＋前臂過長畸變＋手部缺損＋VLM 拒收
        var badJoints = origJoints
        badJoints[.leftAnkle] = AnalyzedJoint(location: CGPoint(x: 0.58, y: 0.20), confidence: 0.94)
        badJoints[.rightAnkle] = AnalyzedJoint(location: CGPoint(x: 0.42, y: 0.20), confidence: 0.94)
        badJoints[.leftWrist] = AnalyzedJoint(location: CGPoint(x: 0.92, y: 0.30), confidence: 0.94)

        let badCand = try renderSyntheticPortrait(
            PortraitRenderSpec(
                joints: badJoints,
                hands: []
            )
        )

        let failingJudge = PoseJudge(
            identitySame: true,
            expressionSame: true,
            gazeSame: true,
            bodyShapeSame: true,
            headBodyRatioOK: true,
            handsOK: false,
            feetGrounded: false,
            supportsContinuous: true,
            heldObjectsIntact: false,
            clothingLogoIntact: true,
            backgroundLinesOK: true,
            occlusionFillOK: true,
            lightingShadowOK: true,
            poseChanged: true,
            poseImproved: true,
            confidence: 0.40,
            rejectReasons: [.handsMalformed, .feetFloating, .heldObjectDistorted, .lowConfidence]
        )

        let report = PoseFidelityEvaluator.evaluate(
            original: orig,
            candidate: badCand,
            intent: .posture,
            plan: makeDefaultPlan(postureIssues: [.none]),
            judge: failingJudge
        )

        XCTAssertFalse(report.isAccepted)
        XCTAssertTrue(report.hardRejects.contains(.feetNotGrounded))
        XCTAssertTrue(report.hardRejects.contains(.limbProportionDistorted))
        XCTAssertTrue(report.hardRejects.contains(.handMalformed))
        XCTAssertTrue(report.hardRejects.contains(.heldObjectOrClothingBroken))
        XCTAssertTrue(report.hardRejects.contains(.lowJudgeConfidence))
        XCTAssertEqual(report.heuristicScore, 0.0)
    }

    func testRedesignAllowsReasonableBackgroundRecompositionAndRanksAcceptedCandidatesFirst() throws {
        let origJoints = PoseAnalysisFixtures.makeStandingJoints()
        let orig = try renderSyntheticPortrait(PortraitRenderSpec(joints: origJoints))

        // Redesign 允許合理構圖微縮退／平移 + 明顯姿勢改變
        var goodRedesignJoints = origJoints
        goodRedesignJoints[.leftElbow] = AnalyzedJoint(location: CGPoint(x: 0.72, y: 0.66), confidence: 0.94)
        goodRedesignJoints[.leftWrist] = AnalyzedJoint(location: CGPoint(x: 0.76, y: 0.78), confidence: 0.94)
        goodRedesignJoints[.rightElbow] = AnalyzedJoint(location: CGPoint(x: 0.29, y: 0.62), confidence: 0.94)
        goodRedesignJoints[.rightWrist] = AnalyzedJoint(location: CGPoint(x: 0.34, y: 0.50), confidence: 0.94)

        let goodRedesign = try renderSyntheticPortrait(
            PortraitRenderSpec(
                joints: goodRedesignJoints,
                backgroundShiftX: 0.04,
                backgroundScale: 0.94
            )
        )

        let redesignPlan = makeDefaultPlan(
            postureIssues: [.none],
            proposals: [
                .init(
                    jointTargets: [.init(joint: .leftWrist, direction: .upRight, amplitude: 0.14)],
                    compositionChange: .slightStepBack,
                    summary: "自然舉臂並微調退後構圖。"
                ),
                .init(
                    jointTargets: [.init(joint: .rightWrist, direction: .outward, amplitude: 0.14)],
                    compositionChange: .shiftRight,
                    summary: "向右側舒展站姿。"
                )
            ]
        )

        let goodReport = PoseFidelityEvaluator.evaluate(
            original: orig,
            candidate: goodRedesign,
            intent: .redesign,
            plan: redesignPlan,
            proposalIndex: 0,
            judge: makePassingJudge()
        )
        XCTAssertTrue(goodReport.isAccepted, "Valid redesign with mild step-back should pass, got: \(goodReport.hardRejects)")
        XCTAssertGreaterThan(goodReport.heuristicScore, 0.5)

        // 被硬拒的候選即使局部外表相似，總分必須壓至 0，保證排序在合格候選之後
        let rejected = try renderSyntheticPortrait(
            PortraitRenderSpec(
                mouthOpenness: 0.95,
                joints: goodRedesignJoints
            )
        )
        let badReport = PoseFidelityEvaluator.evaluate(
            original: orig,
            candidate: rejected,
            intent: .redesign,
            plan: redesignPlan,
            proposalIndex: 0
        )
        XCTAssertFalse(badReport.isAccepted)
        XCTAssertGreaterThan(goodReport.heuristicScore, badReport.heuristicScore)
    }

    func testHeadPoseOutOfRangeNeckDistortionWallShiftAndUnbalancedCoMAreRejected() throws {
        let origJoints = PoseAnalysisFixtures.makeStandingJoints()
        let orig = try renderSyntheticPortrait(PortraitRenderSpec(joints: origJoints))

        var movedJoints = origJoints
        movedJoints[.leftElbow] = AnalyzedJoint(location: CGPoint(x: 0.69, y: 0.61), confidence: 0.94)
        movedJoints[.leftWrist] = AnalyzedJoint(location: CGPoint(x: 0.73, y: 0.53), confidence: 0.94)

        // 1. 頭部 roll 超過 10°（14°）及 yaw 變化超過 12°（16°）
        let overRotatedHead = try renderSyntheticPortrait(
            PortraitRenderSpec(
                faceRollDegrees: 14.0,
                faceYawDegrees: 16.0,
                joints: movedJoints
            )
        )
        let poseRangeReport = PoseFidelityEvaluator.evaluate(
            original: orig,
            candidate: overRotatedHead,
            intent: .posture,
            plan: makeDefaultPlan(postureIssues: [.none])
        )
        XCTAssertFalse(poseRangeReport.isAccepted)
        XCTAssertTrue(poseRangeReport.hardRejects.contains(.facePoseOutOfRange), "Got: \(poseRangeReport.hardRejects)")

        // 2. 頸長畸變（鼻至肩中點相對肩寬過度拉長）+ 重心明顯偏離支撐雙腳多邊形
        var stretchedAndUnbalancedJoints = movedJoints
        stretchedAndUnbalancedJoints[.nose] = AnalyzedJoint(location: CGPoint(x: 0.50, y: 0.95), confidence: 0.94)
        stretchedAndUnbalancedJoints[.leftHip] = AnalyzedJoint(location: CGPoint(x: 0.86, y: 0.46), confidence: 0.94)
        stretchedAndUnbalancedJoints[.rightHip] = AnalyzedJoint(location: CGPoint(x: 0.70, y: 0.46), confidence: 0.94)
        stretchedAndUnbalancedJoints[.root] = AnalyzedJoint(location: CGPoint(x: 0.78, y: 0.46), confidence: 0.94)

        let neckAndComCand = try renderSyntheticPortrait(
            PortraitRenderSpec(
                faceCenter: CGPoint(x: 0.50, y: 0.95),
                joints: stretchedAndUnbalancedJoints
            )
        )
        let neckComReport = PoseFidelityEvaluator.evaluate(
            original: orig,
            candidate: neckAndComCand,
            intent: .posture,
            plan: makeDefaultPlan(postureIssues: [.none])
        )
        XCTAssertFalse(neckComReport.isAccepted)
        XCTAssertTrue(neckComReport.hardRejects.contains(.neckLengthDistorted), "Got: \(neckComReport.hardRejects)")
        XCTAssertTrue(neckComReport.hardRejects.contains(.centerOfMassUnbalanced), "Got: \(neckComReport.hardRejects)")

        // 3. 靠牆支撐移動（靠牆肩／髖離開原牆面接觸點）
        var wallMovedJoints = movedJoints
        wallMovedJoints[.rightShoulder] = AnalyzedJoint(location: CGPoint(x: 0.50, y: 0.71), confidence: 0.94)
        let wallCand = try renderSyntheticPortrait(PortraitRenderSpec(joints: wallMovedJoints))
        let wallPlan = makeDefaultPlan(
            supports: [
                .init(type: .ground, position: .init(x: 0.50, y: 0.09), contactJoints: [.leftAnkle, .rightAnkle]),
                .init(type: .wall, position: .init(x: 0.39, y: 0.71), contactJoints: [.rightShoulder])
            ],
            fixedJoints: [.leftHip, .rightHip, .root, .leftAnkle, .rightAnkle, .rightShoulder]
        )
        let wallReport = PoseFidelityEvaluator.evaluate(
            original: orig,
            candidate: wallCand,
            intent: .posture,
            plan: wallPlan
        )
        XCTAssertFalse(wallReport.isAccepted)
        XCTAssertTrue(wallReport.hardRejects.contains(.supportContactLost), "Got: \(wallReport.hardRejects)")
    }

    func testHeadTranslatingBeyondLegacyFixedBoxPassesWithoutRectangleTruncation() throws {
        // 模擬修正頭前傾與肩斜時，頭部明顯向上與右側平移（位移 > 舊版 0.05 死鎖門檻），不可被固定矩形誤殺
        let origJoints = PoseAnalysisFixtures.makeStandingJoints(
            overrides: [
                .leftShoulder: CGPoint(x: 0.61, y: 0.74),
                .rightShoulder: CGPoint(x: 0.39, y: 0.68),
                .neck: CGPoint(x: 0.45, y: 0.74),
                .nose: CGPoint(x: 0.43, y: 0.82)
            ]
        )
        let orig = try renderSyntheticPortrait(
            PortraitRenderSpec(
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
        let cand = try renderSyntheticPortrait(
            PortraitRenderSpec(
                faceCenter: CGPoint(x: 0.50, y: 0.85),
                faceRollDegrees: 4.0,
                joints: candJoints
            )
        )

        let report = PoseFidelityEvaluator.evaluate(
            original: orig,
            candidate: cand,
            intent: .posture,
            plan: makeDefaultPlan(postureIssues: [.shoulderTilt, .forwardHead]),
            judge: makePassingJudge()
        )
        XCTAssertTrue(report.isAccepted, "Natural head shift beyond legacy 0.05 box should pass, got: \(report.hardRejects)")
        XCTAssertGreaterThan(report.metrics.face.faceCenterShiftNormalized, ProtectedPoseCompositor.maxFaceCenterShift)
    }
}
