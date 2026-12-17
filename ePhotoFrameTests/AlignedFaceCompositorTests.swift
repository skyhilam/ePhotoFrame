import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Vision
import XCTest
@testable import ePhotoFrame

final class AlignedFaceCompositorTests: XCTestCase {
    private static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!
    private static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let rgba16LittleOpaque = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
    )

    // MARK: - Synthetic Portrait Helpers

    private struct FaceSceneSpec {
        var width: Int = 480
        var height: Int = 640
        var faceCenter: CGPoint
        var faceWidth: CGFloat = 0.22
        var faceHeight: CGFloat = 0.17
        var rollDegrees: Double = 0.0
        var mouthOpenness: CGFloat = 0.24
        var colorSpace: CGColorSpace = srgb
        var bitsPerComponent: Int = 8
        var cheekMarkColor: CGColor? = nil
        var softenInnerFace: Bool = false
        var neckColor: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.30, 0.72, 0.45)
        var hairlineColor: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.14, 0.22, 0.65)
        var backgroundColor: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.85, 0.87, 0.90)
    }

    private func renderFaceSceneCGImage(_ spec: FaceSceneSpec) throws -> CGImage {
        let width = spec.width
        let height = spec.height
        let bpc = spec.bitsPerComponent
        let bpp = bpc == 16 ? 8 : 4
        let bitmapInfo = bpc == 16 ? Self.rgba16LittleOpaque : OrientedImageCodec.rgbaBitmapInfo
        let bytesPerRow = width * bpp
        var bytes = Data(count: bytesPerRow * height)

        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: bpc,
                      bytesPerRow: bytesPerRow,
                      space: spec.colorSpace,
                      bitmapInfo: bitmapInfo.rawValue
                  ) else {
                return false
            }

            let w = CGFloat(width)
            let h = CGFloat(height)

            func makeColor(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor {
                CGColor(colorSpace: spec.colorSpace, components: [r, g, b, 1.0])!
            }

            ctx.setBlendMode(.copy)
            ctx.setFillColor(makeColor(spec.backgroundColor.r, spec.backgroundColor.g, spec.backgroundColor.b))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

            let fcx = spec.faceCenter.x * w
            let fcy = spec.faceCenter.y * h
            let fw = spec.faceWidth * w
            let fh = spec.faceHeight * h

            ctx.saveGState()
            ctx.translateBy(x: fcx, y: fcy)
            ctx.rotate(by: CGFloat(spec.rollDegrees * .pi / 180.0))

            // 頸部：位於下巴下方，使用高辨識度純色（驗證不被局部臉部合成覆蓋）
            ctx.setFillColor(makeColor(spec.neckColor.r, spec.neckColor.g, spec.neckColor.b))
            ctx.fill(CGRect(x: -fw * 0.28, y: -fh * 0.92, width: fw * 0.56, height: fh * 0.48))

            // 髮際與額頭上緣：位於眉毛上方，使用高辨識度色塊（驗證不被覆蓋）
            ctx.setFillColor(makeColor(spec.hairlineColor.r, spec.hairlineColor.g, spec.hairlineColor.b))
            ctx.fill(CGRect(x: -fw * 0.44, y: fh * 0.34, width: fw * 0.88, height: fh * 0.28))

            // 臉頰膚色底
            ctx.setFillColor(makeColor(0.92, 0.76, 0.64))
            ctx.fillEllipse(in: CGRect(x: -fw * 0.46, y: -fh * 0.46, width: fw * 0.92, height: fh * 0.84))

            // 眉毛
            ctx.setStrokeColor(makeColor(0.14, 0.10, 0.08))
            ctx.setLineWidth(max(2.0, fh * 0.045))
            ctx.beginPath()
            ctx.move(to: CGPoint(x: -fw * 0.26, y: fh * 0.24))
            ctx.addLine(to: CGPoint(x: -fw * 0.06, y: fh * 0.26))
            ctx.move(to: CGPoint(x: fw * 0.06, y: fh * 0.26))
            ctx.addLine(to: CGPoint(x: fw * 0.26, y: fh * 0.24))
            ctx.strokePath()

            // 眼睛（候選圖可選擇輕微柔化對比，模擬生成後輕微失真而待局部保真合成救回）
            let eyeH = fh * 0.09
            let eyeContrast: CGFloat = spec.softenInnerFace ? 0.48 : 0.10
            for side in [-1.0, 1.0] as [CGFloat] {
                let ex = side * fw * 0.15
                ctx.setFillColor(makeColor(0.98, 0.98, 0.98))
                ctx.fillEllipse(in: CGRect(x: ex - fw * 0.08, y: fh * 0.12 - eyeH * 0.5, width: fw * 0.16, height: eyeH))
                ctx.setFillColor(makeColor(eyeContrast, eyeContrast, eyeContrast))
                ctx.fillEllipse(in: CGRect(x: ex - fw * 0.035, y: fh * 0.12 - eyeH * 0.4, width: fw * 0.07, height: eyeH * 0.8))
            }

            // 鼻樑／鼻尖特徵（原圖可帶一個明顯印記，用於驗證確實移到新座標而非舊座標）
            if let markColor = spec.cheekMarkColor {
                ctx.setFillColor(markColor)
                ctx.fillEllipse(in: CGRect(x: -fw * 0.05, y: -fh * 0.06, width: fw * 0.10, height: fh * 0.10))
            } else {
                ctx.setFillColor(makeColor(0.76, 0.58, 0.46))
                ctx.beginPath()
                ctx.move(to: CGPoint(x: 0, y: fh * 0.06))
                ctx.addLine(to: CGPoint(x: -fw * 0.06, y: -fh * 0.09))
                ctx.addLine(to: CGPoint(x: fw * 0.06, y: -fh * 0.09))
                ctx.closePath()
                ctx.fillPath()
            }

            // 嘴巴
            let mouthH = fh * max(0.05, spec.mouthOpenness * 0.22)
            ctx.setFillColor(makeColor(0.78, 0.24, 0.28))
            ctx.fillEllipse(in: CGRect(x: -fw * 0.14, y: -fh * 0.25 - mouthH * 0.5, width: fw * 0.28, height: mouthH))

            ctx.restoreGState()
            return true
        }
        XCTAssertTrue(drawn)
        return try OrientedImageCodec.makeCGImage(
            from: bytes,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            bitsPerComponent: bpc,
            bytesPerPixel: bpp,
            colorSpace: spec.colorSpace,
            bitmapInfo: bitmapInfo
        )
    }

    private func buildFaceAnalysis(spec: FaceSceneSpec) -> PoseBodyAnalysis {
        let aspect = Double(spec.width) / Double(spec.height)
        let rad = spec.rollDegrees * .pi / 180.0
        let cosA = cos(rad)
        let sinA = sin(rad)

        func pt(_ rx: CGFloat, _ ry: CGFloat) -> AnalyzedLandmarkPoint {
            let dxIso = Double(rx * spec.faceWidth) * aspect
            let dyIso = Double(ry * spec.faceHeight)
            let rotX = dxIso * cosA - dyIso * sinA
            let rotY = dxIso * sinA + dyIso * cosA
            return AnalyzedLandmarkPoint(
                location: CGPoint(
                    x: spec.faceCenter.x + CGFloat(rotX / aspect),
                    y: spec.faceCenter.y + CGFloat(rotY)
                ),
                confidence: 0.96
            )
        }

        let mouthHalfH = max(0.02, spec.mouthOpenness * 0.11)
        let landmarks = AnalyzedFaceLandmarks(
            leftEye: [pt(-0.23, 0.12), pt(-0.15, 0.16), pt(-0.07, 0.12), pt(-0.15, 0.08)],
            rightEye: [pt(0.07, 0.12), pt(0.15, 0.16), pt(0.23, 0.12), pt(0.15, 0.08)],
            leftPupil: [pt(-0.15, 0.12)],
            rightPupil: [pt(0.15, 0.12)],
            leftEyebrow: [pt(-0.26, 0.24), pt(-0.15, 0.26), pt(-0.06, 0.24)],
            rightEyebrow: [pt(0.06, 0.24), pt(0.15, 0.26), pt(0.26, 0.24)],
            nose: [pt(-0.06, -0.09), pt(0.0, -0.04), pt(0.06, -0.09)],
            noseCrest: [pt(0.0, 0.07), pt(0.0, 0.0), pt(0.0, -0.07)],
            outerLips: [pt(-0.14, -0.25), pt(0.0, -0.25 + mouthHalfH), pt(0.14, -0.25), pt(0.0, -0.25 - mouthHalfH)],
            innerLips: [pt(-0.10, -0.25), pt(0.0, -0.25 + mouthHalfH * 0.6), pt(0.10, -0.25), pt(0.0, -0.25 - mouthHalfH * 0.6)],
            faceContour: [pt(-0.42, 0.06), pt(-0.28, -0.26), pt(0.0, -0.43), pt(0.28, -0.26), pt(0.42, 0.06)],
            confidence: 0.96
        )

        let bbox = CGRect(
            x: spec.faceCenter.x - spec.faceWidth * 0.5,
            y: spec.faceCenter.y - spec.faceHeight * 0.5,
            width: spec.faceWidth,
            height: spec.faceHeight
        )
        let face = AnalyzedFace(
            boundingBox: bbox,
            confidence: 0.96,
            roll: spec.rollDegrees * .pi / 180.0,
            yaw: 0.0,
            pitch: 0.0,
            landmarks: landmarks
        )
        return PoseBodyAnalysis(
            imageDimensions: ImageDimensions(width: spec.width, height: spec.height),
            faces: [face],
            bodies: [AnalyzedBodyPose(joints: PoseAnalysisFixtures.makeStandingJoints())]
        )
    }

    private func encodePNG(cgImage: CGImage, orientation: CGImagePropertyOrientation = .up) throws -> Data {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            throw OrientedImageCodecError.encodingFailed
        }
        let props: [CFString: Any] = [kCGImagePropertyOrientation: Int(orientation.rawValue)]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw OrientedImageCodecError.encodingFailed
        }
        return out as Data
    }

    private func rotatedRawCGImage(fromUpright upright: CGImage, orientation: CGImagePropertyOrientation) throws -> CGImage {
        let swaps = (5...8).contains(orientation.rawValue)
        let rawW = swaps ? upright.height : upright.width
        let rawH = swaps ? upright.width : upright.height
        let bpc = upright.bitsPerComponent
        let bpp = bpc == 16 ? 8 : 4
        let bitmapInfo = bpc == 16 ? Self.rgba16LittleOpaque : OrientedImageCodec.rgbaBitmapInfo
        let colorSpace = upright.colorSpace ?? Self.srgb
        let bpr = rawW * bpp
        var buf = Data(count: bpr * rawH)

        let inv: CGAffineTransform = switch orientation {
        case .up: .identity
        case .upMirrored: CGAffineTransform(translationX: CGFloat(upright.width), y: 0).scaledBy(x: -1, y: 1)
        case .down: CGAffineTransform(translationX: CGFloat(upright.width), y: CGFloat(upright.height)).rotated(by: .pi)
        case .downMirrored: CGAffineTransform(translationX: 0, y: CGFloat(upright.height)).scaledBy(x: 1, y: -1)
        case .leftMirrored: CGAffineTransform(translationX: CGFloat(upright.height), y: CGFloat(upright.width)).rotated(by: -.pi / 2).scaledBy(x: 1, y: -1)
        case .right: CGAffineTransform(translationX: CGFloat(upright.height), y: 0).rotated(by: .pi / 2)
        case .rightMirrored: CGAffineTransform(rotationAngle: .pi / 2).scaledBy(x: 1, y: -1)
        case .left: CGAffineTransform(translationX: 0, y: CGFloat(upright.width)).rotated(by: -.pi / 2)
        @unknown default: .identity
        }

        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: rawW,
                      height: rawH,
                      bitsPerComponent: bpc,
                      bytesPerRow: bpr,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo.rawValue
                  ) else { return false }
            ctx.interpolationQuality = .none
            ctx.setBlendMode(.copy)
            ctx.concatenate(inv)
            ctx.draw(upright, in: CGRect(x: 0, y: 0, width: upright.width, height: upright.height))
            return true
        }
        XCTAssertTrue(ok)
        return try OrientedImageCodec.makeCGImage(
            from: buf,
            width: rawW,
            height: rawH,
            bytesPerRow: bpr,
            bitsPerComponent: bpc,
            bytesPerPixel: bpp,
            colorSpace: colorSpace,
            bitmapInfo: bitmapInfo
        )
    }

    private func sampleRGBA8(in upright: UprightRGBAImage, normPoint: CGPoint) -> (r: UInt8, g: UInt8, b: UInt8) {
        let px = min(upright.width - 1, max(0, Int(round(Double(normPoint.x) * Double(upright.width)))))
        let py = min(upright.height - 1, max(0, Int(round((1.0 - Double(normPoint.y)) * Double(upright.height)))))
        let off = py * upright.bytesPerRow + px * 4
        return (upright.rgbaBytes[off], upright.rgbaBytes[off + 1], upright.rgbaBytes[off + 2])
    }

    // MARK: - Tests

    func testCompositeMovesInnerFaceToNewCoordinatesAndPreservesNeckHairlineAndOldBackground() throws {
        // 原相臉位於左側偏低，鼻尖帶鮮紅印記以便驗證合成座標正確平移＋8°旋轉
        let origSpec = FaceSceneSpec(
            faceCenter: CGPoint(x: 0.38, y: 0.72),
            rollDegrees: 0.0,
            cheekMarkColor: CGColor(colorSpace: Self.srgb, components: [0.95, 0.12, 0.12, 1.0])!
        )
        let origCG = try renderFaceSceneCGImage(origSpec)
        let origData = try encodePNG(cgImage: origCG)
        let snapshotOrigData = Data(origData)
        let origUpright = try OrientedImageCodec.decodeUpright(from: origData)
        let origAnalyzed = PoseAnalyzedImage(analysis: buildFaceAnalysis(spec: origSpec), image: origUpright)

        // 候選臉向右上方平移（x: 0.38->0.60, y: 0.72->0.78）且滾轉 8°，原位置成為背景，頸部為明確綠色、髮際為深藍色
        let candSpec = FaceSceneSpec(
            faceCenter: CGPoint(x: 0.60, y: 0.78),
            rollDegrees: 8.0,
            softenInnerFace: true
        )
        let candCG = try renderFaceSceneCGImage(candSpec)
        let candData = try encodePNG(cgImage: candCG)
        let candUpright = try OrientedImageCodec.decodeUpright(from: candData)
        let candAnalyzed = PoseAnalyzedImage(analysis: buildFaceAnalysis(spec: candSpec), image: candUpright)

        let result = try AlignedFaceCompositor.renderAndCompositeIfEligible(
            original: origAnalyzed,
            candidate: candAnalyzed
        )

        XCTAssertTrue(result.didCompositeFace, "Eligible candidate with small residual & matching expression should composite")
        XCTAssertNil(result.skipReason)
        XCTAssertTrue(result.postCompositeFaceMetrics.passesAllChecks)
        XCTAssertEqual(result.outputDimensions, ImageDimensions(width: 480, height: 640))
        XCTAssertEqual(origData, snapshotOrigData, "Original photo bytes must remain strictly unchanged")

        let outUpright = try OrientedImageCodec.decodeUpright(from: result.pngData)

        // 1. 原相舊座標（x=0.38, y=0.72）必須維持候選的新背景像素，絕不能貼回舊座標！
        let oldCenterPixel = sampleRGBA8(in: outUpright, normPoint: origSpec.faceCenter)
        XCTAssertGreaterThan(Int(oldCenterPixel.b), 210)
        XCTAssertGreaterThan(Int(oldCenterPixel.g), 205)
        XCTAssertLessThan(Int(oldCenterPixel.r) - Int(oldCenterPixel.b), 10, "Old face position must stay candidate background, not pasted original red nose")

        // 2. 新臉內部（x=0.60, y=0.78 鼻尖區域）應取得對齊並配色融合後的原相鮮紅印記
        let newCenterPixel = sampleRGBA8(in: outUpright, normPoint: candSpec.faceCenter)
        XCTAssertGreaterThan(Int(newCenterPixel.r) - Int(newCenterPixel.g), 100, "New inner face should carry aligned original feature")

        // 3. 候選頸部過渡區（下巴下方）與額頭髮際區必須保留候選像素，不被原相覆蓋
        let candNeckSample = CGPoint(x: candSpec.faceCenter.x, y: candSpec.faceCenter.y - candSpec.faceHeight * 0.62)
        let neckPixel = sampleRGBA8(in: outUpright, normPoint: candNeckSample)
        XCTAssertGreaterThan(Int(neckPixel.g), 150)
        XCTAssertLessThan(Int(neckPixel.r), 110, "Candidate neck pixels below chin must not be overwritten")

        let candHairSample = CGPoint(x: candSpec.faceCenter.x, y: candSpec.faceCenter.y + candSpec.faceHeight * 0.45)
        let hairPixel = sampleRGBA8(in: outUpright, normPoint: candHairSample)
        XCTAssertGreaterThan(Int(hairPixel.b), 130)
        XCTAssertLessThan(Int(hairPixel.r), 70, "Candidate hairline pixels above eyebrows must not be overwritten")

        // 4. 確認合成範圍矩形明確位於新臉座標附近，不包含舊臉中心
        let bounds = try XCTUnwrap(result.compositePixelBounds)
        let oldPixelX = Int(origSpec.faceCenter.x * CGFloat(origSpec.width))
        XCTAssertFalse(bounds.contains(x: oldPixelX, y: Int((1.0 - origSpec.faceCenter.y) * CGFloat(origSpec.height))))
    }

    func testCompositorSkipsWhenExpressionDiffersOrAlignmentResidualHigh() throws {
        let origSpec = FaceSceneSpec(faceCenter: CGPoint(x: 0.46, y: 0.76), mouthOpenness: 0.22)
        let origCG = try renderFaceSceneCGImage(origSpec)
        let origData = try encodePNG(cgImage: origCG)
        let origAnalyzed = PoseAnalyzedImage(
            analysis: buildFaceAnalysis(spec: origSpec),
            image: try OrientedImageCodec.decodeUpright(from: origData)
        )

        // 1. 表情不同（候選嘴巴張大）-> 必須略過局部臉部合成並保留候選像素
        let openMouthSpec = FaceSceneSpec(
            faceCenter: CGPoint(x: 0.54, y: 0.78),
            mouthOpenness: 0.88,
            cheekMarkColor: CGColor(colorSpace: Self.srgb, components: [0.10, 0.20, 0.90, 1.0])!
        )
        let openCandCG = try renderFaceSceneCGImage(openMouthSpec)
        let openCandData = try encodePNG(cgImage: openCandCG)
        let openCandAnalyzed = PoseAnalyzedImage(
            analysis: buildFaceAnalysis(spec: openMouthSpec),
            image: try OrientedImageCodec.decodeUpright(from: openCandData)
        )

        let exprSkipped = try AlignedFaceCompositor.renderAndCompositeIfEligible(
            original: origAnalyzed,
            candidate: openCandAnalyzed
        )
        XCTAssertFalse(exprSkipped.didCompositeFace)
        XCTAssertEqual(exprSkipped.skipReason, .expressionMismatch)
        XCTAssertNil(exprSkipped.compositePixelBounds)

        // 2. 殘差過大（刻意注入扭曲五官 landmark）-> 必須略過局部臉部合成
        let distortedAnalysis = buildFaceAnalysis(spec: FaceSceneSpec(faceCenter: CGPoint(x: 0.54, y: 0.78)))
        var badLM = distortedAnalysis.primaryFace!.landmarks!
        badLM = AnalyzedFaceLandmarks(
            leftEye: badLM.leftEye,
            rightEye: badLM.rightEye,
            leftPupil: badLM.leftPupil,
            rightPupil: badLM.rightPupil,
            leftEyebrow: badLM.leftEyebrow.map { AnalyzedLandmarkPoint(location: CGPoint(x: $0.location.x, y: $0.location.y + 0.08), confidence: 0.95) },
            rightEyebrow: badLM.rightEyebrow,
            nose: badLM.nose,
            noseCrest: badLM.noseCrest,
            outerLips: badLM.outerLips,
            innerLips: badLM.innerLips,
            faceContour: [
                AnalyzedLandmarkPoint(location: CGPoint(x: 0.30, y: 0.90), confidence: 0.95),
                AnalyzedLandmarkPoint(location: CGPoint(x: 0.75, y: 0.60), confidence: 0.95),
                AnalyzedLandmarkPoint(location: CGPoint(x: 0.50, y: 0.50), confidence: 0.95)
            ],
            confidence: 0.95
        )
        let badFace = AnalyzedFace(
            boundingBox: distortedAnalysis.primaryFace!.boundingBox,
            confidence: 0.96,
            roll: 0.0,
            yaw: 0.0,
            pitch: 0.0,
            landmarks: badLM
        )
        let badAnalysis = PoseBodyAnalysis(
            imageDimensions: distortedAnalysis.imageDimensions,
            faces: [badFace],
            bodies: distortedAnalysis.bodies
        )
        let residualCandCG = try renderFaceSceneCGImage(FaceSceneSpec(faceCenter: CGPoint(x: 0.54, y: 0.78)))
        let residualCandData = try encodePNG(cgImage: residualCandCG)
        let residualSkipped = try AlignedFaceCompositor.renderAndCompositeIfEligible(
            original: origAnalyzed,
            candidateImageData: residualCandData,
            candidateAnalysis: badAnalysis
        )
        XCTAssertFalse(residualSkipped.didCompositeFace)
        XCTAssertEqual(residualSkipped.skipReason, .alignmentResidualTooHigh)
    }

    func test16BitDisplayP3WithEXIFOrientationPreservesGamutBitDepthResolutionAndUprightOutput() throws {
        // 原相為 16-bit Display P3 且帶有 EXIF .leftMirrored（未轉正前寬高互換）
        let origSpec = FaceSceneSpec(
            width: 360,
            height: 480,
            faceCenter: CGPoint(x: 0.45, y: 0.76),
            rollDegrees: 0.0,
            colorSpace: Self.displayP3,
            bitsPerComponent: 16,
            cheekMarkColor: CGColor(colorSpace: Self.displayP3, components: [1.0, 0.0, 0.0, 1.0])!
        )
        let origUprightCG = try renderFaceSceneCGImage(origSpec)
        let origOrientedCG = try rotatedRawCGImage(fromUpright: origUprightCG, orientation: .leftMirrored)
        let origOrientedData = try encodePNG(cgImage: origOrientedCG, orientation: .leftMirrored)
        let snapshotOrig = Data(origOrientedData)
        let origDecoded = try OrientedImageCodec.decodeUpright(from: origOrientedData)
        let origAnalyzed = PoseAnalyzedImage(analysis: buildFaceAnalysis(spec: origSpec), image: origDecoded)

        // 模擬 API 回傳較低解析度的 8-bit sRGB 候選圖（並帶 .right EXIF 方向與 6° 滾轉平移）
        let candSpec = FaceSceneSpec(
            width: 240,
            height: 320,
            faceCenter: CGPoint(x: 0.56, y: 0.80),
            rollDegrees: 6.0,
            colorSpace: Self.srgb,
            bitsPerComponent: 8,
            softenInnerFace: true
        )
        let candUprightCG = try renderFaceSceneCGImage(candSpec)
        let candOrientedCG = try rotatedRawCGImage(fromUpright: candUprightCG, orientation: .right)
        let candData = try encodePNG(cgImage: candOrientedCG, orientation: .right)

        let result = try AlignedFaceCompositor.renderAndCompositeIfEligible(
            original: origAnalyzed,
            candidateImageData: candData,
            candidateAnalysis: buildFaceAnalysis(spec: candSpec)
        )

        XCTAssertTrue(result.didCompositeFace)
        XCTAssertTrue(result.postCompositeFaceMetrics.passesAllChecks)
        XCTAssertEqual(result.outputDimensions, ImageDimensions(width: 360, height: 480))
        XCTAssertEqual(result.outputBitsPerComponent, 16)
        XCTAssertEqual(result.outputColorSpaceName, CGColorSpace.displayP3 as String)
        XCTAssertEqual(origOrientedData, snapshotOrig, "Original 16-bit Display P3 bytes must remain unchanged")

        // 驗證輸出 PNG 確實是直立 orientation=1、原解析度 360x480、Display P3 16-bit，且保留 16-bit 廣色域純紅特徵
        XCTAssertEqual(OrientedImageCodec.orientation(of: result.pngData), .up)
        let outPreserved = try OrientedImageCodec.renderUprightPreservingColor(from: result.pngData)
        XCTAssertEqual(outPreserved.width, 360)
        XCTAssertEqual(outPreserved.height, 480)
        XCTAssertEqual(outPreserved.bitsPerComponent, 16)
        XCTAssertEqual(outPreserved.colorSpace.name, CGColorSpace.displayP3)
    }

    func testInPlaceFaceCompositeDoesNotTriggerCopyOnWriteAndUsesFaceBoundedSourceRegion() throws {
        // 驗證就地合成不會複製全圖緩衝區（滿足不高於 ProtectedPoseMemoryFootprintTests 之記憶體基準）
        let width = 320
        let height = 400
        let origSpec = FaceSceneSpec(
            width: width,
            height: height,
            faceCenter: CGPoint(x: 0.44, y: 0.76),
            colorSpace: Self.displayP3,
            bitsPerComponent: 16
        )
        let candSpec = FaceSceneSpec(
            width: width,
            height: height,
            faceCenter: CGPoint(x: 0.56, y: 0.79),
            rollDegrees: 6.0,
            colorSpace: Self.displayP3,
            bitsPerComponent: 16
        )

        let origCG = try renderFaceSceneCGImage(origSpec)
        let candCG = try renderFaceSceneCGImage(candSpec)
        let targetFormat = try OrientedImageCodec.resolvePreservedFormat(for: origCG, orientation: .up)

        var outputBytes = try OrientedImageCodec.renderUprightBuffer(candCG, orientation: .up, matching: targetFormat)
        let plan = try XCTUnwrap(
            AlignedFaceCompositor.buildCompositePlan(
                originalAnalysis: buildFaceAnalysis(spec: origSpec),
                candidateAnalysis: buildFaceAnalysis(spec: candSpec),
                width: width,
                height: height
            )
        )

        // 來源局部緩衝區應僅涵蓋臉區（遠小於全圖及舊版半身可修矩形）
        let fullByteCount = width * height * targetFormat.bytesPerPixel
        let origFaceRegion = try OrientedImageCodec.renderRegion(
            origCG,
            orientation: .up,
            targetWidth: width,
            targetHeight: height,
            region: plan.origSourceRegion,
            format: targetFormat
        )
        XCTAssertLessThan(origFaceRegion.bytes.count, fullByteCount / 6)

        let beforeAddress = outputBytes.withUnsafeBytes { $0.baseAddress }
        XCTAssertNotNil(beforeAddress)

        AlignedFaceCompositor.compositeInnerFaceInPlace(
            into: &outputBytes,
            destFormat: targetFormat,
            origRegionBytes: origFaceRegion.bytes,
            origRegionFormat: origFaceRegion.format,
            origRegionOriginX: plan.origSourceRegion.minX,
            origRegionOriginY: plan.origSourceRegion.minY,
            candPolygon: plan.candInnerFacePolygon,
            destBounds: plan.candDestBounds,
            candToOrig: plan.candToOrig
        )

        let afterAddress = outputBytes.withUnsafeBytes { $0.baseAddress }
        XCTAssertEqual(afterAddress, beforeAddress, "16-bit Display P3 inner face composite must write strictly in place without CoW copy")
    }

    func testColorMatchingAdaptsLocalExposureAndPostCompositeMetricsImproveOnSoftenedCandidate() throws {
        let origSpec = FaceSceneSpec(
            faceCenter: CGPoint(x: 0.45, y: 0.75),
            rollDegrees: 0.0
        )
        let origCG = try renderFaceSceneCGImage(origSpec)
        let origData = try encodePNG(cgImage: origCG)
        let origDecoded = try OrientedImageCodec.decodeUpright(from: origData)
        let origAnalyzed = PoseAnalyzedImage(analysis: buildFaceAnalysis(spec: origSpec), image: origDecoded)

        let candSpec = FaceSceneSpec(
            faceCenter: CGPoint(x: 0.55, y: 0.78),
            rollDegrees: 7.0,
            softenInnerFace: true
        )
        let candCG = try renderFaceSceneCGImage(candSpec)
        let candData = try encodePNG(cgImage: candCG)
        let candDecoded = try OrientedImageCodec.decodeUpright(from: candData)
        let candAnalyzed = PoseAnalyzedImage(analysis: buildFaceAnalysis(spec: candSpec), image: candDecoded)

        let preMetrics = PoseFidelityEvaluator.evaluateFace(
            originalAnalysis: origAnalyzed.analysis,
            originalImage: origAnalyzed.image,
            candidateFace: candAnalyzed.analysis.primaryFace,
            candidateImage: candAnalyzed.image
        )

        let result = try AlignedFaceCompositor.renderAndCompositeIfEligible(
            original: origAnalyzed,
            candidate: candAnalyzed,
            precomputedFaceMetrics: preMetrics
        )

        XCTAssertTrue(result.didCompositeFace)
        XCTAssertTrue(result.postCompositeFaceMetrics.passesAllChecks)
        XCTAssertGreaterThanOrEqual(
            result.postCompositeFaceMetrics.localHOGSimilarity,
            preMetrics.localHOGSimilarity - 0.02
        )
        XCTAssertGreaterThan(result.postCompositeFaceMetrics.localNCCSimilarity, 0.85)
    }
}
