import CoreGraphics
import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import ePhotoFrame

final class ProtectedPoseColorFidelityTests: XCTestCase {
    private static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!
    private static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let rgba16LittleOpaque = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
    )
    private static let rgba16LittlePremul = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
    )
    private static let rgba8BigOpaque = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    )
    private static let rgba8BigPremul = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    )

    private struct RGBA16Pixel: Equatable {
        let r: UInt16
        let g: UInt16
        let b: UInt16
        let a: UInt16
    }

    private struct RGBA8Pixel: Equatable {
        let r: UInt8
        let g: UInt8
        let b: UInt8
        let a: UInt8
    }

    private struct StubPoseSubjectDetector: PoseSubjectDetecting {
        let detections: [PoseSubjectDetection]

        init(detection: PoseSubjectDetection) {
            self.detections = [detection]
        }

        init(detections: [PoseSubjectDetection]) {
            self.detections = detections
        }

        func detectSubjects(in uprightImage: CGImage) async throws -> PoseSubjectDetection {
            detections.first ?? PoseSubjectDetection(faces: [], humans: [])
        }
    }

    private actor StubEnhancingClient: ImageEnhancingClient {
        let responseData: Data
        let mimeType: String

        init(responseData: Data, mimeType: String = "image/png") {
            self.responseData = responseData
            self.mimeType = mimeType
        }

        func enhanceImage(
            imageData: Data,
            mimeType: String,
            prompt: String,
            expandToFourByThree: Bool,
            apiKey: String,
            route: GeminiRoute
        ) async throws -> EnhancedImageResult {
            EnhancedImageResult(imageData: responseData, mimeType: self.mimeType)
        }
    }

    // MARK: - Helpers

    private static let defaultFaceBox = CGRect(x: 0.40, y: 0.66, width: 0.20, height: 0.18)
    private static let defaultHumanBox = CGRect(x: 0.22, y: 0.08, width: 0.56, height: 0.84)
    private static let defaultDetection = PoseSubjectDetection(
        faces: [DetectedSubjectBox(boundingBox: defaultFaceBox, confidence: 0.96)],
        humans: [DetectedSubjectBox(boundingBox: defaultHumanBox, confidence: 0.95)]
    )

    private static func evaluateDefaultRegions(
        detection: PoseSubjectDetection = defaultDetection
    ) throws -> PoseProtectionRegions {
        switch PoseSubjectEligibility.evaluate(detection) {
        case .eligible(let regions):
            return regions
        case .skipped(let reason):
            throw XCTSkip("Regions unexpectedly skipped: \(reason)")
        }
    }

    private static func cgRect(fromVisionNormalized box: CGRect, width: Int, height: Int) -> CGRect {
        // CGContext 預設為左下角原點，與 Vision 標準化座標一致。
        CGRect(
            x: box.minX * CGFloat(width),
            y: box.minY * CGFloat(height),
            width: box.width * CGFloat(width),
            height: box.height * CGFloat(height)
        )
    }

    private func makePortraitPNGData(
        width: Int,
        height: Int,
        colorSpace: CGColorSpace,
        bitsPerComponent: Int,
        hasAlpha: Bool = false,
        orientation: CGImagePropertyOrientation = .up,
        regions: PoseProtectionRegions,
        backgroundColor: CGColor,
        quadrantBackgroundColors: (topLeft: CGColor, topRight: CGColor, bottomLeft: CGColor, bottomRight: CGColor)? = nil,
        headColor: CGColor,
        bodyColor: CGColor,
        faceAccentColor: CGColor? = nil
    ) throws -> Data {
        let bytesPerPixel = bitsPerComponent == 16 ? 8 : 4
        let alphaInfo: CGImageAlphaInfo = hasAlpha ? .premultipliedLast : .noneSkipLast
        let byteOrder: CGBitmapInfo = bitsPerComponent == 16 ? .byteOrder16Little : .byteOrder32Big
        let bitmapInfo = CGBitmapInfo(rawValue: alphaInfo.rawValue | byteOrder.rawValue)
        let bytesPerRow = width * bytesPerPixel
        var bytes = Data(count: bytesPerRow * height)

        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: bitsPerComponent,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo.rawValue
                  ) else {
                return false
            }
            ctx.setBlendMode(.copy)
            if let q = quadrantBackgroundColors {
                let halfW = CGFloat(width) / 2.0
                let halfH = CGFloat(height) / 2.0
                ctx.setFillColor(q.topLeft)
                ctx.fill(CGRect(x: 0, y: halfH, width: halfW, height: CGFloat(height) - halfH))
                ctx.setFillColor(q.topRight)
                ctx.fill(CGRect(x: halfW, y: halfH, width: CGFloat(width) - halfW, height: CGFloat(height) - halfH))
                ctx.setFillColor(q.bottomLeft)
                ctx.fill(CGRect(x: 0, y: 0, width: halfW, height: halfH))
                ctx.setFillColor(q.bottomRight)
                ctx.fill(CGRect(x: halfW, y: 0, width: CGFloat(width) - halfW, height: halfH))
            } else {
                ctx.setFillColor(backgroundColor)
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            }

            ctx.setFillColor(bodyColor)
            ctx.fill(Self.cgRect(fromVisionNormalized: regions.editableBodyBox, width: width, height: height))

            ctx.setFillColor(headColor)
            ctx.fill(Self.cgRect(fromVisionNormalized: regions.protectedBox, width: width, height: height))

            if let faceAccentColor {
                ctx.setFillColor(faceAccentColor)
                ctx.fill(Self.cgRect(fromVisionNormalized: regions.faceBox, width: width, height: height).insetBy(dx: 2, dy: 2))
            }
            return true
        }
        guard drawn else {
            throw OrientedImageCodecError.renderFailed
        }

        guard let provider = CGDataProvider(data: bytes as CFData),
              let uprightCG = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: bitsPerComponent,
                  bitsPerPixel: bytesPerPixel * 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: bitmapInfo,
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else {
            throw OrientedImageCodecError.renderFailed
        }

        return try encodeImage(
            fromUpright: uprightCG,
            orientation: orientation,
            format: UTType.png,
            colorSpace: colorSpace,
            bitsPerComponent: bitsPerComponent,
            hasAlpha: hasAlpha
        )
    }

    private func makeFourQuadrantCGImage(
        width: Int,
        height: Int,
        colorSpace: CGColorSpace = srgb
    ) throws -> CGImage {
        let bytesPerRow = width * 4
        var bytes = Data(count: bytesPerRow * height)
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: Self.rgba8BigOpaque.rawValue
                  ) else {
                return false
            }
            ctx.setBlendMode(.copy)
            let halfW = CGFloat(width) / 2.0
            let halfH = CGFloat(height) / 2.0
            // CGContext 原點在左下角：
            // Top-Left (高 Y，低 X) -> 紅
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.90, 0.15, 0.15, 1.0])!)
            ctx.fill(CGRect(x: 0, y: halfH, width: halfW, height: CGFloat(height) - halfH))
            // Top-Right (高 Y，高 X) -> 綠
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.15, 0.85, 0.25, 1.0])!)
            ctx.fill(CGRect(x: halfW, y: halfH, width: CGFloat(width) - halfW, height: CGFloat(height) - halfH))
            // Bottom-Left (低 Y，低 X) -> 藍
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.15, 0.30, 0.92, 1.0])!)
            ctx.fill(CGRect(x: 0, y: 0, width: halfW, height: halfH))
            // Bottom-Right (低 Y，高 X) -> 黃
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.95, 0.85, 0.15, 1.0])!)
            ctx.fill(CGRect(x: halfW, y: 0, width: CGFloat(width) - halfW, height: halfH))
            return true
        }
        guard drawn,
              let provider = CGDataProvider(data: bytes as CFData),
              let image = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: Self.rgba8BigOpaque,
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else {
            throw OrientedImageCodecError.renderFailed
        }
        return image
    }

    private func encodeImage(
        fromUpright uprightImage: CGImage,
        orientation: CGImagePropertyOrientation,
        format: UTType,
        colorSpace: CGColorSpace,
        bitsPerComponent: Int,
        hasAlpha: Bool
    ) throws -> Data {
        let uprightWidth = uprightImage.width
        let uprightHeight = uprightImage.height
        let swapsDimensions = (5...8).contains(orientation.rawValue)
        let rawWidth = swapsDimensions ? uprightHeight : uprightWidth
        let rawHeight = swapsDimensions ? uprightWidth : uprightHeight

        let bytesPerPixel = bitsPerComponent == 16 ? 8 : 4
        let alphaInfo: CGImageAlphaInfo = hasAlpha ? .premultipliedLast : .noneSkipLast
        let byteOrder: CGBitmapInfo = bitsPerComponent == 16 ? .byteOrder16Little : .byteOrder32Big
        let bitmapInfo = CGBitmapInfo(rawValue: alphaInfo.rawValue | byteOrder.rawValue)
        let bytesPerRow = rawWidth * bytesPerPixel
        var rawBytes = Data(count: bytesPerRow * rawHeight)

        let inverse = Self.inverseTransform(
            for: orientation,
            uprightWidth: CGFloat(uprightWidth),
            uprightHeight: CGFloat(uprightHeight)
        )

        let drawn = rawBytes.withUnsafeMutableBytes { buf -> Bool in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: rawWidth,
                      height: rawHeight,
                      bitsPerComponent: bitsPerComponent,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .none
            ctx.setBlendMode(.copy)
            ctx.concatenate(inverse)
            ctx.draw(uprightImage, in: CGRect(x: 0, y: 0, width: uprightWidth, height: uprightHeight))
            return true
        }
        guard drawn,
              let provider = CGDataProvider(data: rawBytes as CFData),
              let rawCG = CGImage(
                  width: rawWidth,
                  height: rawHeight,
                  bitsPerComponent: bitsPerComponent,
                  bitsPerPixel: bytesPerPixel * 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: bitmapInfo,
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else {
            throw OrientedImageCodecError.renderFailed
        }

        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, format.identifier as CFString, 1, nil) else {
            throw OrientedImageCodecError.encodingFailed
        }
        var props: [CFString: Any] = [
            kCGImagePropertyOrientation: Int(orientation.rawValue)
        ]
        if format == .jpeg {
            props[kCGImageDestinationLossyCompressionQuality] = 0.98
        }
        CGImageDestinationAddImage(dest, rawCG, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw OrientedImageCodecError.encodingFailed
        }
        return out as Data
    }

    private static func inverseTransform(
        for orientation: CGImagePropertyOrientation,
        uprightWidth: CGFloat,
        uprightHeight: CGFloat
    ) -> CGAffineTransform {
        switch orientation {
        case .up:
            return .identity
        case .upMirrored:
            return CGAffineTransform(translationX: uprightWidth, y: 0).scaledBy(x: -1, y: 1)
        case .down:
            return CGAffineTransform(translationX: uprightWidth, y: uprightHeight).rotated(by: .pi)
        case .downMirrored:
            return CGAffineTransform(translationX: 0, y: uprightHeight).scaledBy(x: 1, y: -1)
        case .leftMirrored:
            return CGAffineTransform(translationX: uprightHeight, y: uprightWidth)
                .rotated(by: -.pi / 2)
                .scaledBy(x: 1, y: -1)
        case .right:
            return CGAffineTransform(translationX: uprightHeight, y: 0).rotated(by: .pi / 2)
        case .rightMirrored:
            return CGAffineTransform(rotationAngle: .pi / 2).scaledBy(x: 1, y: -1)
        case .left:
            return CGAffineTransform(translationX: 0, y: uprightWidth).rotated(by: -.pi / 2)
        @unknown default:
            return .identity
        }
    }

    private func decodeImageMetadata(_ data: Data) throws -> (
        cgImage: CGImage,
        orientation: CGImagePropertyOrientation
    ) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let raw = CGImageSourceCreateImageAtIndex(
                  source,
                  0,
                  [
                      kCGImageSourceShouldCache: false,
                      kCGImageSourceShouldAllowFloat: false
                  ] as CFDictionary
              ) else {
            throw OrientedImageCodecError.invalidImageData
        }
        return (raw, OrientedImageCodec.orientation(of: data))
    }

    private func decodeRGBA16Buffer(
        from data: Data,
        colorSpace: CGColorSpace,
        hasAlpha: Bool = false
    ) throws -> (bytes: Data, width: Int, height: Int, bytesPerRow: Int) {
        let (raw, orientation) = try decodeImageMetadata(data)
        let swaps = (5...8).contains(orientation.rawValue)
        let width = swaps ? raw.height : raw.width
        let height = swaps ? raw.width : raw.height
        let bytesPerRow = width * 8
        let bitmapInfo = hasAlpha ? Self.rgba16LittlePremul : Self.rgba16LittleOpaque
        var buffer = Data(count: bytesPerRow * height)

        let ok = buffer.withUnsafeMutableBytes { buf -> Bool in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 16,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .none
            ctx.setBlendMode(.copy)
            ctx.concatenate(Self.forwardTransform(for: orientation, rawWidth: CGFloat(raw.width), rawHeight: CGFloat(raw.height)))
            ctx.draw(raw, in: CGRect(x: 0, y: 0, width: raw.width, height: raw.height))
            return true
        }
        guard ok else {
            throw OrientedImageCodecError.renderFailed
        }
        return (buffer, width, height, bytesPerRow)
    }

    private static func forwardTransform(
        for orientation: CGImagePropertyOrientation,
        rawWidth: CGFloat,
        rawHeight: CGFloat
    ) -> CGAffineTransform {
        switch orientation {
        case .up:
            return .identity
        case .upMirrored:
            return CGAffineTransform(translationX: rawWidth, y: 0).scaledBy(x: -1, y: 1)
        case .down:
            return CGAffineTransform(translationX: rawWidth, y: rawHeight).rotated(by: .pi)
        case .downMirrored:
            return CGAffineTransform(translationX: 0, y: rawHeight).scaledBy(x: 1, y: -1)
        case .leftMirrored:
            return CGAffineTransform(translationX: rawHeight, y: rawWidth)
                .rotated(by: -.pi / 2)
                .scaledBy(x: 1, y: -1)
        case .right:
            return CGAffineTransform(translationX: 0, y: rawWidth).rotated(by: -.pi / 2)
        case .rightMirrored:
            return CGAffineTransform(rotationAngle: .pi / 2).scaledBy(x: 1, y: -1)
        case .left:
            return CGAffineTransform(translationX: rawHeight, y: 0).rotated(by: .pi / 2)
        @unknown default:
            return .identity
        }
    }

    private func pixel16(in bytes: Data, bytesPerRow: Int, x: Int, y: Int) -> RGBA16Pixel {
        let offset = y * bytesPerRow + x * 8
        return bytes.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: UInt8.self).baseAddress!
            let r = UInt16(p[offset]) | (UInt16(p[offset + 1]) << 8)
            let g = UInt16(p[offset + 2]) | (UInt16(p[offset + 3]) << 8)
            let b = UInt16(p[offset + 4]) | (UInt16(p[offset + 5]) << 8)
            let a = UInt16(p[offset + 6]) | (UInt16(p[offset + 7]) << 8)
            return RGBA16Pixel(r: r, g: g, b: b, a: a)
        }
    }

    private func pixel8(in upright: UprightRGBAImage, x: Int, y: Int) -> RGBA8Pixel {
        let offset = y * upright.bytesPerRow + x * 4
        return upright.rgbaBytes.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: UInt8.self).baseAddress!
            return RGBA8Pixel(r: p[offset], g: p[offset + 1], b: p[offset + 2], a: p[offset + 3])
        }
    }

    // MARK: - 1. 廣色域與高位元保真測試

    func testDisplayP316BitOpaquePreservesColorSpaceBitDepthAndOutOfGamutHeadPixels() async throws {
        let regions = try Self.evaluateDefaultRegions()
        let p3Background = CGColor(colorSpace: Self.displayP3, components: [0.18, 0.28, 0.42, 1.0])!
        let p3Head = CGColor(colorSpace: Self.displayP3, components: [1.0, 0.0, 0.0, 1.0])!
        let p3Body = CGColor(colorSpace: Self.displayP3, components: [0.22, 0.50, 0.35, 1.0])!

        let originalData = try makePortraitPNGData(
            width: 240,
            height: 320,
            colorSpace: Self.displayP3,
            bitsPerComponent: 16,
            hasAlpha: false,
            regions: regions,
            backgroundColor: p3Background,
            headColor: p3Head,
            bodyColor: p3Body
        )

        // 假回圖：同尺寸，頭面塗成綠色（應被頭面保護擋下），身體改為亮藍綠，背景保持一致。
        let returnedData = try makePortraitPNGData(
            width: 240,
            height: 320,
            colorSpace: Self.displayP3,
            bitsPerComponent: 16,
            hasAlpha: false,
            regions: regions,
            backgroundColor: p3Background,
            headColor: CGColor(colorSpace: Self.displayP3, components: [0.0, 1.0, 0.2, 1.0])!,
            bodyColor: CGColor(colorSpace: Self.displayP3, components: [0.10, 0.88, 0.30, 1.0])!
        )

        let originalUpright = try OrientedImageCodec.decodeUpright(from: originalData)
        let detector = StubPoseSubjectDetector(detection: Self.defaultDetection)

        let outputPNG = try await ProtectedPoseCompositor.verifyAndComposite(
            originalUpright: originalUpright,
            originalRegions: regions,
            returnedImageData: returnedData,
            subjectDetector: detector
        )

        let decodedMeta = try decodeImageMetadata(outputPNG)
        XCTAssertEqual(decodedMeta.orientation, .up)
        XCTAssertEqual(decodedMeta.cgImage.colorSpace?.name, CGColorSpace.displayP3)
        XCTAssertEqual(decodedMeta.cgImage.bitsPerComponent, 16)

        let origBuf = try decodeRGBA16Buffer(from: originalData, colorSpace: Self.displayP3)
        let outBuf = try decodeRGBA16Buffer(from: outputPNG, colorSpace: Self.displayP3)
        XCTAssertEqual(outBuf.width, origBuf.width)
        XCTAssertEqual(outBuf.height, origBuf.height)

        let (protectedPx, bodyPx) = ProtectedPoseCompositor.pixelRegions(
            from: regions,
            width: origBuf.width,
            height: origBuf.height
        )

        // 頭面保護區及背景區逐位元組（16-bit）與原相一致，且 P3 (1,0,0) 未被裁成 sRGB 紅（sRGB 紅轉回 P3 約 60127, 13120, 9088）。
        for y in 0..<origBuf.height {
            for x in 0..<origBuf.width where !bodyPx.contains(x: x, y: y) {
                let expected = pixel16(in: origBuf.bytes, bytesPerRow: origBuf.bytesPerRow, x: x, y: y)
                let actual = pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: x, y: y)
                if expected != actual {
                    return XCTFail("16-bit pixel mismatch at (\(x), \(y)): expected \(expected) actual \(actual)")
                }
            }
        }

        let headCenterX = (protectedPx.minX + protectedPx.maxX) / 2
        let headCenterY = (protectedPx.minY + protectedPx.maxY) / 2
        let headPixel = pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: headCenterX, y: headCenterY)
        XCTAssertEqual(headPixel.r, 65535)
        XCTAssertEqual(headPixel.g, 0)
        XCTAssertEqual(headPixel.b, 0)

        // 身體中心確實已更新，而且保護交界線有柔和 feather 過渡。
        let bodyCenterX = (bodyPx.minX + bodyPx.maxX) / 2
        let bodyCenterY = (bodyPx.minY + bodyPx.maxY) / 2
        let origBody = pixel16(in: origBuf.bytes, bytesPerRow: origBuf.bytesPerRow, x: bodyCenterX, y: bodyCenterY)
        let outBody = pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: bodyCenterX, y: bodyCenterY)
        XCTAssertNotEqual(outBody, origBody)
        XCTAssertGreaterThan(outBody.g, 50000)

        let seamSaved = pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: bodyCenterX, y: bodyPx.minY)
        let seamOrig = pixel16(in: origBuf.bytes, bytesPerRow: origBuf.bytesPerRow, x: bodyCenterX, y: bodyPx.minY)
        XCTAssertEqual(seamSaved, seamOrig)

        let transitionY = min(bodyPx.maxY - 1, bodyPx.minY + 3)
        let transitionSaved = pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: bodyCenterX, y: transitionY)
        XCTAssertNotEqual(transitionSaved, seamOrig)
        XCTAssertNotEqual(transitionSaved, outBody)
    }

    func testDisplayP316BitWithEXIFOrientation5MirroringPreservesP3AndHeadPixels() async throws {
        let regions = try Self.evaluateDefaultRegions()
        let p3Background = CGColor(colorSpace: Self.displayP3, components: [0.14, 0.25, 0.45, 1.0])!
        let p3Head = CGColor(colorSpace: Self.displayP3, components: [1.0, 0.0, 0.0, 1.0])!
        let p3Body = CGColor(colorSpace: Self.displayP3, components: [0.22, 0.48, 0.34, 1.0])!

        let orientedP3Data = try makePortraitPNGData(
            width: 180,
            height: 240,
            colorSpace: Self.displayP3,
            bitsPerComponent: 16,
            hasAlpha: false,
            orientation: .leftMirrored, // EXIF 5
            regions: regions,
            backgroundColor: p3Background,
            headColor: p3Head,
            bodyColor: p3Body
        )
        XCTAssertEqual(OrientedImageCodec.orientation(of: orientedP3Data), .leftMirrored)

        let returnedData = try makePortraitPNGData(
            width: 180,
            height: 240,
            colorSpace: Self.displayP3,
            bitsPerComponent: 16,
            hasAlpha: false,
            orientation: .up,
            regions: regions,
            backgroundColor: p3Background,
            headColor: CGColor(colorSpace: Self.displayP3, components: [0.9, 0.1, 0.9, 1.0])!,
            bodyColor: CGColor(colorSpace: Self.displayP3, components: [0.10, 0.90, 0.25, 1.0])!
        )

        let originalUpright = try OrientedImageCodec.decodeUpright(from: orientedP3Data)
        XCTAssertEqual(originalUpright.width, 180)
        XCTAssertEqual(originalUpright.height, 240)

        let outputPNG = try await ProtectedPoseCompositor.verifyAndComposite(
            originalUpright: originalUpright,
            originalRegions: regions,
            returnedImageData: returnedData,
            subjectDetector: StubPoseSubjectDetector(detection: Self.defaultDetection)
        )

        let meta = try decodeImageMetadata(outputPNG)
        XCTAssertEqual(meta.orientation, .up)
        XCTAssertEqual(meta.cgImage.width, 180)
        XCTAssertEqual(meta.cgImage.height, 240)
        XCTAssertEqual(meta.cgImage.colorSpace?.name, CGColorSpace.displayP3)
        XCTAssertEqual(meta.cgImage.bitsPerComponent, 16)

        let origBuf = try decodeRGBA16Buffer(from: orientedP3Data, colorSpace: Self.displayP3)
        let outBuf = try decodeRGBA16Buffer(from: outputPNG, colorSpace: Self.displayP3)
        let (protectedPx, bodyPx) = ProtectedPoseCompositor.pixelRegions(from: regions, width: 180, height: 240)

        for y in 0..<240 {
            for x in 0..<180 where !bodyPx.contains(x: x, y: y) {
                let actual = pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: x, y: y)
                let expected = pixel16(in: origBuf.bytes, bytesPerRow: origBuf.bytesPerRow, x: x, y: y)
                if actual != expected {
                    return XCTFail("16-bit EXIF-5 pixel mismatch at (\(x), \(y)): expected \(expected) actual \(actual)")
                }
            }
        }
        let hx = (protectedPx.minX + protectedPx.maxX) / 2
        let hy = (protectedPx.minY + protectedPx.maxY) / 2
        let hp = pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: hx, y: hy)
        XCTAssertEqual(hp.r, 65535)
        XCTAssertEqual(hp.g, 0)
        XCTAssertEqual(hp.b, 0)
    }

    func testDisplayP316BitWithSemiTransparentAlphaPreservesBitDepthAndAlpha() async throws {
        let regions = try Self.evaluateDefaultRegions()
        let p3Background = CGColor(colorSpace: Self.displayP3, components: [0.2, 0.3, 0.5, 0.5])!
        let p3Head = CGColor(colorSpace: Self.displayP3, components: [1.0, 0.0, 0.0, 0.5])!
        let p3Body = CGColor(colorSpace: Self.displayP3, components: [0.2, 0.5, 0.3, 0.5])!

        let originalData = try makePortraitPNGData(
            width: 160,
            height: 200,
            colorSpace: Self.displayP3,
            bitsPerComponent: 16,
            hasAlpha: true,
            regions: regions,
            backgroundColor: p3Background,
            headColor: p3Head,
            bodyColor: p3Body
        )
        let returnedData = try makePortraitPNGData(
            width: 160,
            height: 200,
            colorSpace: Self.displayP3,
            bitsPerComponent: 16,
            hasAlpha: true,
            regions: regions,
            backgroundColor: p3Background,
            headColor: CGColor(colorSpace: Self.displayP3, components: [0.0, 1.0, 0.0, 0.5])!,
            bodyColor: CGColor(colorSpace: Self.displayP3, components: [0.1, 0.9, 0.2, 0.5])!
        )

        let originalUpright = try OrientedImageCodec.decodeUpright(from: originalData)
        let outputPNG = try await ProtectedPoseCompositor.verifyAndComposite(
            originalUpright: originalUpright,
            originalRegions: regions,
            returnedImageData: returnedData,
            subjectDetector: StubPoseSubjectDetector(detection: Self.defaultDetection)
        )

        let meta = try decodeImageMetadata(outputPNG)
        XCTAssertEqual(meta.cgImage.colorSpace?.name, CGColorSpace.displayP3)
        XCTAssertEqual(meta.cgImage.bitsPerComponent, 16)
        XCTAssertNotEqual(meta.cgImage.alphaInfo, .none)

        let origBuf = try decodeRGBA16Buffer(from: originalData, colorSpace: Self.displayP3, hasAlpha: true)
        let outBuf = try decodeRGBA16Buffer(from: outputPNG, colorSpace: Self.displayP3, hasAlpha: true)
        let (protectedPx, bodyPx) = ProtectedPoseCompositor.pixelRegions(from: regions, width: 160, height: 200)

        let hx = (protectedPx.minX + protectedPx.maxX) / 2
        let hy = (protectedPx.minY + protectedPx.maxY) / 2
        let origHeadPx = pixel16(in: origBuf.bytes, bytesPerRow: origBuf.bytesPerRow, x: hx, y: hy)
        let outHeadPx = pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: hx, y: hy)
        XCTAssertLessThanOrEqual(abs(Int(outHeadPx.r) - Int(origHeadPx.r)), 1)
        XCTAssertLessThanOrEqual(abs(Int(outHeadPx.a) - Int(origHeadPx.a)), 1)
        XCTAssertGreaterThan(outHeadPx.r, 30000)
        XCTAssertLessThan(outHeadPx.a, 40000)

        let bx = (bodyPx.minX + bodyPx.maxX) / 2
        let by = (bodyPx.minY + bodyPx.maxY) / 2
        XCTAssertNotEqual(
            pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: bx, y: by),
            pixel16(in: origBuf.bytes, bytesPerRow: origBuf.bytesPerRow, x: bx, y: by)
        )
    }

    func testEightBitSRGBRegressionPreserves8BitAndByteExactHead() async throws {
        let regions = try Self.evaluateDefaultRegions()
        let bg = CGColor(colorSpace: Self.srgb, components: [0.16, 0.24, 0.38, 1.0])!
        let head = CGColor(colorSpace: Self.srgb, components: [0.90, 0.72, 0.60, 1.0])!
        let body = CGColor(colorSpace: Self.srgb, components: [0.20, 0.45, 0.32, 1.0])!

        let originalData = try makePortraitPNGData(
            width: 240,
            height: 320,
            colorSpace: Self.srgb,
            bitsPerComponent: 8,
            regions: regions,
            backgroundColor: bg,
            headColor: head,
            bodyColor: body
        )
        let returnedData = try makePortraitPNGData(
            width: 240,
            height: 320,
            colorSpace: Self.srgb,
            bitsPerComponent: 8,
            regions: regions,
            backgroundColor: bg,
            headColor: CGColor(colorSpace: Self.srgb, components: [1.0, 0.0, 1.0, 1.0])!,
            bodyColor: CGColor(colorSpace: Self.srgb, components: [0.10, 0.90, 0.25, 1.0])!
        )

        let originalUpright = try OrientedImageCodec.decodeUpright(from: originalData)
        let outputPNG = try await ProtectedPoseCompositor.verifyAndComposite(
            originalUpright: originalUpright,
            originalRegions: regions,
            returnedImageData: returnedData,
            subjectDetector: StubPoseSubjectDetector(detection: Self.defaultDetection)
        )

        let meta = try decodeImageMetadata(outputPNG)
        XCTAssertEqual(meta.cgImage.bitsPerComponent, 8)
        XCTAssertEqual(meta.cgImage.colorSpace?.name, CGColorSpace.sRGB)

        let savedUpright = try OrientedImageCodec.decodeUpright(from: outputPNG)
        let (_, bodyPx) = ProtectedPoseCompositor.pixelRegions(from: regions, width: 240, height: 320)
        for y in 0..<320 {
            for x in 0..<240 where !bodyPx.contains(x: x, y: y) {
                XCTAssertEqual(pixel8(in: savedUpright, x: x, y: y), pixel8(in: originalUpright, x: x, y: y))
            }
        }
        let cx = (bodyPx.minX + bodyPx.maxX) / 2
        let cy = (bodyPx.minY + bodyPx.maxY) / 2
        XCTAssertNotEqual(pixel8(in: savedUpright, x: cx, y: cy), pixel8(in: originalUpright, x: cx, y: cy))

        let originalJPEGData = try encodeImage(
            fromUpright: originalUpright.cgImage,
            orientation: .up,
            format: .jpeg,
            colorSpace: Self.srgb,
            bitsPerComponent: 8,
            hasAlpha: false
        )
        let originalJPEGUpright = try OrientedImageCodec.decodeUpright(from: originalJPEGData)
        let jpegOutputPNG = try await ProtectedPoseCompositor.verifyAndComposite(
            originalUpright: originalJPEGUpright,
            originalRegions: regions,
            returnedImageData: returnedData,
            subjectDetector: StubPoseSubjectDetector(detection: Self.defaultDetection)
        )
        let jpegMeta = try decodeImageMetadata(jpegOutputPNG)
        XCTAssertEqual(jpegMeta.cgImage.bitsPerComponent, 8)
        XCTAssertEqual(jpegMeta.cgImage.colorSpace?.name, CGColorSpace.sRGB)
        let savedJPEG = try OrientedImageCodec.decodeUpright(from: jpegOutputPNG)
        for y in 0..<320 {
            for x in 0..<240 where !bodyPx.contains(x: x, y: y) {
                let actual = pixel8(in: savedJPEG, x: x, y: y)
                let expected = pixel8(in: originalJPEGUpright, x: x, y: y)
                if actual != expected {
                    return XCTFail("8-bit JPEG pixel mismatch at (\(x), \(y)): expected \(expected) actual \(actual)")
                }
            }
        }
    }

    func testGrayscale16BitFallsBackToSRGBWhilePreserving16BitAndHeadPixels() async throws {
        let regions = try Self.evaluateDefaultRegions()
        let graySpace = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!
        let width = 160
        let height = 200
        let bytesPerRow = width * 2
        var grayBytes = Data(count: bytesPerRow * height)
        let grayBitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        )
        grayBytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 16,
                      bytesPerRow: bytesPerRow,
                      space: graySpace,
                      bitmapInfo: grayBitmapInfo.rawValue
                  ) else {
                return
            }
            ctx.setFillColor(gray: 0.25, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.setFillColor(gray: 0.45, alpha: 1.0)
            ctx.fill(Self.cgRect(fromVisionNormalized: regions.editableBodyBox, width: width, height: height))
            ctx.setFillColor(gray: 0.85, alpha: 1.0)
            ctx.fill(Self.cgRect(fromVisionNormalized: regions.protectedBox, width: width, height: height))
        }
        let grayProvider = try XCTUnwrap(CGDataProvider(data: grayBytes as CFData))
        let grayCG = try XCTUnwrap(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 16,
            bitsPerPixel: 16,
            bytesPerRow: bytesPerRow,
            space: graySpace,
            bitmapInfo: grayBitmapInfo,
            provider: grayProvider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let grayOut = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(grayOut, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, grayCG, [kCGImagePropertyOrientation: 1] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let originalData = grayOut as Data

        let returnedData = try makePortraitPNGData(
            width: width,
            height: height,
            colorSpace: Self.srgb,
            bitsPerComponent: 8,
            regions: regions,
            backgroundColor: CGColor(colorSpace: Self.srgb, components: [0.25, 0.25, 0.25, 1.0])!,
            headColor: CGColor(colorSpace: Self.srgb, components: [1.0, 0.0, 1.0, 1.0])!,
            bodyColor: CGColor(colorSpace: Self.srgb, components: [0.10, 0.90, 0.25, 1.0])!
        )

        let originalUpright = try OrientedImageCodec.decodeUpright(from: originalData)
        let outputPNG = try await ProtectedPoseCompositor.verifyAndComposite(
            originalUpright: originalUpright,
            originalRegions: regions,
            returnedImageData: returnedData,
            subjectDetector: StubPoseSubjectDetector(detection: Self.defaultDetection)
        )
        let meta = try decodeImageMetadata(outputPNG)
        XCTAssertEqual(meta.cgImage.colorSpace?.name, CGColorSpace.sRGB)
        XCTAssertEqual(meta.cgImage.bitsPerComponent, 16)

        let origBuf = try decodeRGBA16Buffer(from: originalData, colorSpace: Self.srgb)
        let outBuf = try decodeRGBA16Buffer(from: outputPNG, colorSpace: Self.srgb)
        let (protectedPx, bodyPx) = ProtectedPoseCompositor.pixelRegions(from: regions, width: width, height: height)
        let hx = (protectedPx.minX + protectedPx.maxX) / 2
        let hy = (protectedPx.minY + protectedPx.maxY) / 2
        XCTAssertEqual(
            pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: hx, y: hy),
            pixel16(in: origBuf.bytes, bytesPerRow: origBuf.bytesPerRow, x: hx, y: hy)
        )
        let bx = (bodyPx.minX + bodyPx.maxX) / 2
        let by = (bodyPx.minY + bodyPx.maxY) / 2
        XCTAssertGreaterThan(pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: bx, y: by).g, 50000)
    }

    func testFallbackTo8BitSRGBWhenOriginalUprightHasNoRawSourceImage() async throws {
        let regions = try Self.evaluateDefaultRegions()
        let bg = CGColor(colorSpace: Self.srgb, components: [0.18, 0.28, 0.42, 1.0])!
        let head = CGColor(colorSpace: Self.srgb, components: [0.92, 0.74, 0.62, 1.0])!
        let body = CGColor(colorSpace: Self.srgb, components: [0.22, 0.48, 0.34, 1.0])!

        let originalData = try makePortraitPNGData(
            width: 180,
            height: 240,
            colorSpace: Self.srgb,
            bitsPerComponent: 8,
            regions: regions,
            backgroundColor: bg,
            headColor: head,
            bodyColor: body
        )
        let decoded = try OrientedImageCodec.decodeUpright(from: originalData)
        // 使用舊式建構子，不帶來源 CGImage 與 EXIF 方向，驗證退回 8-bit sRGB 合成路徑。
        let legacyConstructed = UprightRGBAImage(
            width: decoded.width,
            height: decoded.height,
            bytesPerRow: decoded.bytesPerRow,
            rgbaBytes: decoded.rgbaBytes,
            cgImage: decoded.cgImage,
            sourceTypeIdentifier: decoded.sourceTypeIdentifier
        )

        let returnedData = try makePortraitPNGData(
            width: 180,
            height: 240,
            colorSpace: Self.srgb,
            bitsPerComponent: 8,
            regions: regions,
            backgroundColor: bg,
            headColor: CGColor(colorSpace: Self.srgb, components: [1.0, 0.0, 1.0, 1.0])!,
            bodyColor: CGColor(colorSpace: Self.srgb, components: [0.10, 0.88, 0.25, 1.0])!
        )

        let outputPNG = try await ProtectedPoseCompositor.verifyAndComposite(
            originalUpright: legacyConstructed,
            originalRegions: regions,
            returnedImageData: returnedData,
            subjectDetector: StubPoseSubjectDetector(detection: Self.defaultDetection)
        )
        let saved = try OrientedImageCodec.decodeUpright(from: outputPNG)
        let (_, bodyPx) = ProtectedPoseCompositor.pixelRegions(from: regions, width: 180, height: 240)
        for y in 0..<240 {
            for x in 0..<180 where !bodyPx.contains(x: x, y: y) {
                XCTAssertEqual(pixel8(in: saved, x: x, y: y), pixel8(in: legacyConstructed, x: x, y: y))
            }
        }
    }

    @MainActor
    func testEnhancementCoordinatorEndToEndPreservesDisplayP316BitThroughDiskStorage() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProtectedPoseColorFidelityTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storage = PhotoStorage(baseDirectory: tempDir)
        let libraryStore = LibraryStore(storage: storage)
        let keyStore = InMemoryAPIKeyStore(initialKey: "AIza-TEST-P3")
        let routeStore = InMemoryGeminiEndpointStore()

        let regions = try Self.evaluateDefaultRegions()
        let p3Bg = CGColor(colorSpace: Self.displayP3, components: [0.16, 0.24, 0.40, 1.0])!
        let p3Head = CGColor(colorSpace: Self.displayP3, components: [1.0, 0.0, 0.0, 1.0])!
        let p3Body = CGColor(colorSpace: Self.displayP3, components: [0.22, 0.46, 0.34, 1.0])!

        let originalData = try makePortraitPNGData(
            width: 240,
            height: 320,
            colorSpace: Self.displayP3,
            bitsPerComponent: 16,
            regions: regions,
            backgroundColor: p3Bg,
            headColor: p3Head,
            bodyColor: p3Body
        )
        let returnedData = try makePortraitPNGData(
            width: 240,
            height: 320,
            colorSpace: Self.srgb,
            bitsPerComponent: 8,
            regions: regions,
            backgroundColor: CGColor(colorSpace: Self.srgb, components: [0.06, 0.24, 0.41, 1.0])!,
            headColor: CGColor(colorSpace: Self.srgb, components: [1.0, 0.0, 1.0, 1.0])!,
            bodyColor: CGColor(colorSpace: Self.srgb, components: [0.1, 0.9, 0.25, 1.0])!
        )

        let photo = try libraryStore.add(imageDataList: [originalData])[0]
        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(subjectDetector: StubPoseSubjectDetector(detection: Self.defaultDetection)),
            client: StubEnhancingClient(responseData: returnedData)
        )

        let outcome = try await coordinator.enhance(photoID: photo.id, approvedRoute: .direct)
        guard case .enhanced(let filename, _) = outcome else {
            return XCTFail("Expected .enhanced, got \(outcome)")
        }

        let savedBytes = try storage.loadProcessedData(filename: filename)
        let meta = try decodeImageMetadata(savedBytes)
        XCTAssertEqual(meta.cgImage.colorSpace?.name, CGColorSpace.displayP3)
        XCTAssertEqual(meta.cgImage.bitsPerComponent, 16)

        let origBuf = try decodeRGBA16Buffer(from: originalData, colorSpace: Self.displayP3)
        let outBuf = try decodeRGBA16Buffer(from: savedBytes, colorSpace: Self.displayP3)
        let (protectedPx, _) = ProtectedPoseCompositor.pixelRegions(from: regions, width: 240, height: 320)
        let hx = (protectedPx.minX + protectedPx.maxX) / 2
        let hy = (protectedPx.minY + protectedPx.maxY) / 2
        XCTAssertEqual(
            pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: hx, y: hy),
            pixel16(in: origBuf.bytes, bytesPerRow: origBuf.bytesPerRow, x: hx, y: hy)
        )
        XCTAssertEqual(pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: hx, y: hy).r, 65535)
    }

    // MARK: - 2. 回圖不同尺寸／非均勻縮放與八種 EXIF 方向測試

    func testResizeToRGBA8Upscale724x543To1448x1086HasNoTransparentPixelsAndFillsAllCorners() throws {
        let smallImage = try makeFourQuadrantCGImage(width: 724, height: 543)
        let resized = try OrientedImageCodec.resizeToRGBA8(smallImage, targetWidth: 1448, targetHeight: 1086)

        XCTAssertEqual(resized.width, 1448)
        XCTAssertEqual(resized.height, 1086)

        var transparentPixelCount = 0
        resized.rgbaBytes.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self)
            for i in stride(from: 3, to: ptr.count, by: 4) {
                if ptr[i] == 0 {
                    transparentPixelCount += 1
                }
            }
        }
        XCTAssertEqual(transparentPixelCount, 0, "Resized image must not contain transparent blank pixels")

        // 檢查四角均為非空且符合對應象限色（左上紅、右上綠、左下藍、右下黃）。
        let tl = pixel8(in: resized, x: 0, y: 0)
        let tr = pixel8(in: resized, x: resized.width - 1, y: 0)
        let bl = pixel8(in: resized, x: 0, y: resized.height - 1)
        let br = pixel8(in: resized, x: resized.width - 1, y: resized.height - 1)

        XCTAssertEqual(tl.a, 255)
        XCTAssertEqual(tr.a, 255)
        XCTAssertEqual(bl.a, 255)
        XCTAssertEqual(br.a, 255)
        XCTAssertGreaterThan(tl.r, 180)
        XCTAssertGreaterThan(tr.g, 180)
        XCTAssertGreaterThan(bl.b, 180)
        XCTAssertGreaterThan(br.r, 180)
        XCTAssertGreaterThan(br.g, 180)

        // 非均勻放大及非均勻縮小
        let nonUniformUp = try OrientedImageCodec.resizeToRGBA8(
            try makeFourQuadrantCGImage(width: 120, height: 160),
            targetWidth: 300,
            targetHeight: 200
        )
        XCTAssertEqual(pixel8(in: nonUniformUp, x: 0, y: 0).a, 255)
        XCTAssertGreaterThan(pixel8(in: nonUniformUp, x: 0, y: 0).r, 180)
        XCTAssertGreaterThan(pixel8(in: nonUniformUp, x: 299, y: 0).g, 180)
        XCTAssertGreaterThan(pixel8(in: nonUniformUp, x: 0, y: 199).b, 180)
        XCTAssertGreaterThan(pixel8(in: nonUniformUp, x: 299, y: 199).r, 180)

        let nonUniformDown = try OrientedImageCodec.resizeToRGBA8(
            try makeFourQuadrantCGImage(width: 300, height: 200),
            targetWidth: 90,
            targetHeight: 150
        )
        XCTAssertEqual(pixel8(in: nonUniformDown, x: 0, y: 0).a, 255)
        XCTAssertGreaterThan(pixel8(in: nonUniformDown, x: 0, y: 0).r, 180)
        XCTAssertGreaterThan(pixel8(in: nonUniformDown, x: 89, y: 0).g, 180)
        XCTAssertGreaterThan(pixel8(in: nonUniformDown, x: 0, y: 149).b, 180)
        XCTAssertGreaterThan(pixel8(in: nonUniformDown, x: 89, y: 149).r, 180)

        // 八種 EXIF 方向經 decodeUpright 後做非均勻放大與縮小，四角均無空白且象限正確。
        let quadUpright = try makeFourQuadrantCGImage(width: 120, height: 160)
        let allOrientations: [CGImagePropertyOrientation] = [
            .up, .upMirrored, .down, .downMirrored, .leftMirrored, .right, .rightMirrored, .left
        ]
        for orientation in allOrientations {
            let encoded = try encodeImage(
                fromUpright: quadUpright,
                orientation: orientation,
                format: .png,
                colorSpace: Self.srgb,
                bitsPerComponent: 8,
                hasAlpha: false
            )
            let upright = try OrientedImageCodec.decodeUpright(from: encoded)
            for (targetW, targetH) in [(300, 200), (70, 90)] {
                let scaled = try OrientedImageCodec.resizeToRGBA8(
                    upright.cgImage,
                    targetWidth: targetW,
                    targetHeight: targetH
                )
                let qTL = pixel8(in: scaled, x: 0, y: 0)
                let qTR = pixel8(in: scaled, x: targetW - 1, y: 0)
                let qBL = pixel8(in: scaled, x: 0, y: targetH - 1)
                let qBR = pixel8(in: scaled, x: targetW - 1, y: targetH - 1)
                XCTAssertEqual(qTL.a, 255, "EXIF \(orientation.rawValue) \(targetW)x\(targetH) TL alpha")
                XCTAssertEqual(qTR.a, 255, "EXIF \(orientation.rawValue) \(targetW)x\(targetH) TR alpha")
                XCTAssertEqual(qBL.a, 255, "EXIF \(orientation.rawValue) \(targetW)x\(targetH) BL alpha")
                XCTAssertEqual(qBR.a, 255, "EXIF \(orientation.rawValue) \(targetW)x\(targetH) BR alpha")
                XCTAssertGreaterThan(qTL.r, 180, "EXIF \(orientation.rawValue) \(targetW)x\(targetH) TL red")
                XCTAssertGreaterThan(qTR.g, 180, "EXIF \(orientation.rawValue) \(targetW)x\(targetH) TR green")
                XCTAssertGreaterThan(qBL.b, 180, "EXIF \(orientation.rawValue) \(targetW)x\(targetH) BL blue")
                XCTAssertGreaterThan(qBR.r, 180, "EXIF \(orientation.rawValue) \(targetW)x\(targetH) BR yellow-r")
                XCTAssertGreaterThan(qBR.g, 180, "EXIF \(orientation.rawValue) \(targetW)x\(targetH) BR yellow-g")
            }
        }
    }

    func testCompositeWithDownscaledAndUpscaledNonUniformReturnedImagesAcrossAllEightEXIFOrientations() async throws {
        let regions = try Self.evaluateDefaultRegions()
        let p3Bg = CGColor(colorSpace: Self.displayP3, components: [0.16, 0.26, 0.44, 1.0])!
        let p3Quadrants = (
            topLeft: CGColor(colorSpace: Self.displayP3, components: [0.12, 0.22, 0.56, 1.0])!,
            topRight: CGColor(colorSpace: Self.displayP3, components: [0.80, 0.62, 0.20, 1.0])!,
            bottomLeft: CGColor(colorSpace: Self.displayP3, components: [0.42, 0.20, 0.55, 1.0])!,
            bottomRight: CGColor(colorSpace: Self.displayP3, components: [0.15, 0.55, 0.52, 1.0])!
        )
        let p3Head = CGColor(colorSpace: Self.displayP3, components: [1.0, 0.0, 0.0, 1.0])!
        let p3Body = CGColor(colorSpace: Self.displayP3, components: [0.22, 0.48, 0.34, 1.0])!

        // 1) 重現原相 1448x1086、回圖 724x543 嘅完整合成（四角不同背景象限、無空白、頭面無損、身體更新）。
        let originalLarge = try makePortraitPNGData(
            width: 1448,
            height: 1086,
            colorSpace: Self.displayP3,
            bitsPerComponent: 16,
            regions: regions,
            backgroundColor: p3Bg,
            quadrantBackgroundColors: p3Quadrants,
            headColor: p3Head,
            bodyColor: p3Body
        )
        let returnedHalf = try makePortraitPNGData(
            width: 724,
            height: 543,
            colorSpace: Self.displayP3,
            bitsPerComponent: 16,
            regions: regions,
            backgroundColor: p3Bg,
            quadrantBackgroundColors: p3Quadrants,
            headColor: CGColor(colorSpace: Self.displayP3, components: [1.0, 0.0, 1.0, 1.0])!,
            bodyColor: CGColor(colorSpace: Self.displayP3, components: [0.10, 0.90, 0.25, 1.0])!
        )

        let origLargeUpright = try OrientedImageCodec.decodeUpright(from: originalLarge)
        let compositedLarge = try await ProtectedPoseCompositor.verifyAndComposite(
            originalUpright: origLargeUpright,
            originalRegions: regions,
            returnedImageData: returnedHalf,
            subjectDetector: StubPoseSubjectDetector(detection: Self.defaultDetection)
        )
        let compositedLargeBuf = try decodeRGBA16Buffer(from: compositedLarge, colorSpace: Self.displayP3)
        XCTAssertEqual(compositedLargeBuf.width, 1448)
        XCTAssertEqual(compositedLargeBuf.height, 1086)
        let (largeProtectedPx, largeBodyPx) = ProtectedPoseCompositor.pixelRegions(from: regions, width: 1448, height: 1086)
        let largeBodyCenter = pixel16(
            in: compositedLargeBuf.bytes,
            bytesPerRow: compositedLargeBuf.bytesPerRow,
            x: (largeBodyPx.minX + largeBodyPx.maxX) / 2,
            y: (largeBodyPx.minY + largeBodyPx.maxY) / 2
        )
        XCTAssertGreaterThan(largeBodyCenter.g, 50000)
        let largeHeadCenter = pixel16(
            in: compositedLargeBuf.bytes,
            bytesPerRow: compositedLargeBuf.bytesPerRow,
            x: (largeProtectedPx.minX + largeProtectedPx.maxX) / 2,
            y: (largeProtectedPx.minY + largeProtectedPx.maxY) / 2
        )
        XCTAssertEqual(largeHeadCenter.r, 65535)
        XCTAssertEqual(largeHeadCenter.g, 0)

        // 2) 非均勻放大（原 400x320，回圖 202x160，差異 1% 內）及非均勻縮小（回圖 808x640）涵蓋 8 種 EXIF 方向，並用四角不同背景色驗證無方向/鏡像錯位。
        let origMedium = try makePortraitPNGData(
            width: 400,
            height: 320,
            colorSpace: Self.displayP3,
            bitsPerComponent: 16,
            regions: regions,
            backgroundColor: p3Bg,
            quadrantBackgroundColors: p3Quadrants,
            headColor: p3Head,
            bodyColor: p3Body
        )
        let origMediumUpright = try OrientedImageCodec.decodeUpright(from: origMedium)
        let origMediumBuf = try decodeRGBA16Buffer(from: origMedium, colorSpace: Self.displayP3)
        let (medProtectedPx, medBodyPx) = ProtectedPoseCompositor.pixelRegions(from: regions, width: 400, height: 320)

        let allOrientations: [CGImagePropertyOrientation] = [
            .up, .upMirrored, .down, .downMirrored, .leftMirrored, .right, .rightMirrored, .left
        ]

        for (retW, retH) in [(202, 160), (808, 640)] {
            for orientation in allOrientations {
                let returnedOriented = try makePortraitPNGData(
                    width: retW,
                    height: retH,
                    colorSpace: Self.displayP3,
                    bitsPerComponent: 16,
                    orientation: orientation,
                    regions: regions,
                    backgroundColor: p3Bg,
                    quadrantBackgroundColors: p3Quadrants,
                    headColor: CGColor(colorSpace: Self.displayP3, components: [0.9, 0.1, 0.9, 1.0])!,
                    bodyColor: CGColor(colorSpace: Self.displayP3, components: [0.10, 0.90, 0.25, 1.0])!
                )

                let outPNG = try await ProtectedPoseCompositor.verifyAndComposite(
                    originalUpright: origMediumUpright,
                    originalRegions: regions,
                    returnedImageData: returnedOriented,
                    subjectDetector: StubPoseSubjectDetector(detection: Self.defaultDetection)
                )
                let outBuf = try decodeRGBA16Buffer(from: outPNG, colorSpace: Self.displayP3)
                XCTAssertEqual(outBuf.width, 400)
                XCTAssertEqual(outBuf.height, 320)

                // 四角及頭面必須與原相一致且無空白。
                let corners = [(0, 0), (399, 0), (0, 319), (399, 319)]
                for (cx, cy) in corners {
                    XCTAssertEqual(
                        pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: cx, y: cy),
                        pixel16(in: origMediumBuf.bytes, bytesPerRow: origMediumBuf.bytesPerRow, x: cx, y: cy),
                        "Corner (\(cx),\(cy)) mismatch for \(retW)x\(retH) exif=\(orientation.rawValue)"
                    )
                }
                let hx = (medProtectedPx.minX + medProtectedPx.maxX) / 2
                let hy = (medProtectedPx.minY + medProtectedPx.maxY) / 2
                XCTAssertEqual(
                    pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: hx, y: hy),
                    pixel16(in: origMediumBuf.bytes, bytesPerRow: origMediumBuf.bytesPerRow, x: hx, y: hy),
                    "Head mismatch for \(retW)x\(retH) exif=\(orientation.rawValue)"
                )
                let bx = (medBodyPx.minX + medBodyPx.maxX) / 2
                let by = (medBodyPx.minY + medBodyPx.maxY) / 2
                XCTAssertGreaterThan(
                    pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: bx, y: by).g,
                    50000,
                    "Body not updated for \(retW)x\(retH) exif=\(orientation.rawValue)"
                )
            }
        }
    }

    // MARK: - 3. 拒絕回圖臉框下沿落入身體可寫區

    func testRejectsReturnedFaceBottomEdgeEnteringEditableBodyIncludingSmallDownwardShift() async throws {
        // 實例：原臉中心 y = 0.80, 高 = 0.041 -> minY = 0.7795, protectedBox.minY = 0.76228
        // 回圖臉中心 y = 0.776, 高 = 0.05 -> minY = 0.751 < 0.76228
        // dy = 0.024 <= 0.025, heightRatio = 1.2195 <= 1.25（中心和比例均通過，但下巴進入可修身體區）。
        let smallOrigFace = CGRect(x: 0.4795, y: 0.7795, width: 0.041, height: 0.041)
        let smallOrigHuman = CGRect(x: 0.30, y: 0.10, width: 0.40, height: 0.80)
        let smallOrigDetection = PoseSubjectDetection(
            faces: [DetectedSubjectBox(boundingBox: smallOrigFace, confidence: 0.96)],
            humans: [DetectedSubjectBox(boundingBox: smallOrigHuman, confidence: 0.95)]
        )
        let smallRegions = try Self.evaluateDefaultRegions(detection: smallOrigDetection)

        let shiftedDownFace = CGRect(x: 0.475, y: 0.751, width: 0.05, height: 0.05)
        let shiftedDownDetection = PoseSubjectDetection(
            faces: [DetectedSubjectBox(boundingBox: shiftedDownFace, confidence: 0.96)],
            humans: [DetectedSubjectBox(boundingBox: smallOrigHuman, confidence: 0.95)]
        )

        let bg = CGColor(colorSpace: Self.srgb, components: [0.16, 0.24, 0.40, 1.0])!
        let head = CGColor(colorSpace: Self.srgb, components: [0.90, 0.72, 0.60, 1.0])!
        let body = CGColor(colorSpace: Self.srgb, components: [0.22, 0.48, 0.34, 1.0])!

        let originalData = try makePortraitPNGData(
            width: 320,
            height: 480,
            colorSpace: Self.srgb,
            bitsPerComponent: 8,
            regions: smallRegions,
            backgroundColor: bg,
            headColor: head,
            bodyColor: body
        )
        let returnedData = try makePortraitPNGData(
            width: 320,
            height: 480,
            colorSpace: Self.srgb,
            bitsPerComponent: 8,
            regions: smallRegions,
            backgroundColor: bg,
            headColor: head,
            bodyColor: CGColor(colorSpace: Self.srgb, components: [0.10, 0.88, 0.25, 1.0])!
        )

        let originalUpright = try OrientedImageCodec.decodeUpright(from: originalData)

        do {
            _ = try await ProtectedPoseCompositor.verifyAndComposite(
                originalUpright: originalUpright,
                originalRegions: smallRegions,
                returnedImageData: returnedData,
                subjectDetector: StubPoseSubjectDetector(detection: shiftedDownDetection)
            )
            XCTFail("Expected AIError.unsafeResult when returned face chin enters editable body region")
        } catch let error as AIError {
            guard case .unsafeResult = error else {
                return XCTFail("Expected AIError.unsafeResult, got \(error)")
            }
        }

        // 若細臉向下輕微移動但下沿仍高於 protectedBox.minY，應該可以安全通過合成。
        let safeShiftedFace = CGRect(x: 0.4795, y: 0.768, width: 0.041, height: 0.041)
        let safeDetection = PoseSubjectDetection(
            faces: [DetectedSubjectBox(boundingBox: safeShiftedFace, confidence: 0.96)],
            humans: [DetectedSubjectBox(boundingBox: smallOrigHuman, confidence: 0.95)]
        )
        let safeResult = try await ProtectedPoseCompositor.verifyAndComposite(
            originalUpright: originalUpright,
            originalRegions: smallRegions,
            returnedImageData: returnedData,
            subjectDetector: StubPoseSubjectDetector(detection: safeDetection)
        )
        XCTAssertFalse(safeResult.isEmpty)
    }
}
