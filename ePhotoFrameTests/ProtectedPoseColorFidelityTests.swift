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

    private struct PortraitBoxes {
        let faceBox: CGRect
        let headBox: CGRect
        let bodyBox: CGRect

        static let `default` = PortraitBoxes(
            faceBox: CGRect(x: 0.40, y: 0.66, width: 0.20, height: 0.18),
            headBox: CGRect(x: 0.33, y: 0.58, width: 0.34, height: 0.36),
            bodyBox: CGRect(x: 0.18, y: 0.05, width: 0.64, height: 0.50)
        )
    }

    private static func topDownPixelRect(
        fromVisionNormalized box: CGRect,
        width: Int,
        height: Int
    ) -> OrientedImageCodec.PixelRect {
        let minX = max(0, min(width, Int(floor(box.minX * CGFloat(width)))))
        let maxX = max(minX, min(width, Int(ceil(box.maxX * CGFloat(width)))))
        let minY = max(0, min(height, Int(floor((1.0 - box.maxY) * CGFloat(height)))))
        let maxY = max(minY, min(height, Int(ceil((1.0 - box.minY) * CGFloat(height)))))
        return OrientedImageCodec.PixelRect(minX: minX, minY: minY, maxX: maxX, maxY: maxY)
    }

    private static func makeAnalyzed(
        from imageData: Data,
        boxes: PortraitBoxes = .default
    ) throws -> PoseAnalyzedImage {
        let upright = try OrientedImageCodec.decodeUpright(from: imageData)
        let analysis = PosePipelineFixtures.makeStaticPortraitAnalysis(
            width: upright.width,
            height: upright.height,
            faceCenter: CGPoint(x: boxes.faceBox.midX, y: boxes.faceBox.midY),
            faceWidth: boxes.faceBox.width,
            faceHeight: boxes.faceBox.height
        )
        return PoseAnalyzedImage(analysis: analysis, image: upright)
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
        boxes: PortraitBoxes = .default,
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
            ctx.fill(Self.cgRect(fromVisionNormalized: boxes.bodyBox, width: width, height: height))

            ctx.setFillColor(headColor)
            ctx.fill(Self.cgRect(fromVisionNormalized: boxes.headBox, width: width, height: height))

            if let faceAccentColor {
                ctx.setFillColor(faceAccentColor)
                ctx.fill(Self.cgRect(fromVisionNormalized: boxes.faceBox, width: width, height: height).insetBy(dx: 2, dy: 2))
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

    func testDisplayP316BitOpaquePreservesColorSpaceBitDepthAndOutOfGamutHeadPixels() throws {
        let boxes = PortraitBoxes.default
        let p3Background = CGColor(colorSpace: Self.displayP3, components: [0.18, 0.28, 0.42, 1.0])!
        let p3Head = CGColor(colorSpace: Self.displayP3, components: [1.0, 0.0, 0.0, 1.0])!
        let p3Body = CGColor(colorSpace: Self.displayP3, components: [0.22, 0.50, 0.35, 1.0])!

        let originalData = try makePortraitPNGData(
            width: 240,
            height: 320,
            colorSpace: Self.displayP3,
            bitsPerComponent: 16,
            hasAlpha: false,
            boxes: boxes,
            backgroundColor: p3Background,
            headColor: p3Head,
            bodyColor: p3Body
        )

        let returnedData = try makePortraitPNGData(
            width: 240,
            height: 320,
            colorSpace: Self.displayP3,
            bitsPerComponent: 16,
            hasAlpha: false,
            boxes: boxes,
            backgroundColor: p3Background,
            headColor: p3Head,
            bodyColor: CGColor(colorSpace: Self.displayP3, components: [0.10, 0.88, 0.30, 1.0])!
        )

        let origAnalyzed = try Self.makeAnalyzed(from: originalData, boxes: boxes)
        let candAnalyzed = try Self.makeAnalyzed(from: returnedData, boxes: boxes)
        let result = try AlignedFaceCompositor.renderAndCompositeIfEligible(
            original: origAnalyzed,
            candidate: candAnalyzed,
            configuration: .init(requirePostCompositeVerification: false)
        )
        XCTAssertTrue(result.didCompositeFace)

        let decodedMeta = try decodeImageMetadata(result.pngData)
        XCTAssertEqual(decodedMeta.orientation, .up)
        XCTAssertEqual(decodedMeta.cgImage.colorSpace?.name, CGColorSpace.displayP3)
        XCTAssertEqual(decodedMeta.cgImage.bitsPerComponent, 16)

        let origBuf = try decodeRGBA16Buffer(from: originalData, colorSpace: Self.displayP3)
        let outBuf = try decodeRGBA16Buffer(from: result.pngData, colorSpace: Self.displayP3)
        XCTAssertEqual(outBuf.width, origBuf.width)
        XCTAssertEqual(outBuf.height, origBuf.height)

        let headPx = Self.topDownPixelRect(fromVisionNormalized: boxes.headBox, width: origBuf.width, height: origBuf.height)
        let bodyPx = Self.topDownPixelRect(fromVisionNormalized: boxes.bodyBox, width: origBuf.width, height: origBuf.height)

        // 原相內臉區及 P3 背景保持 16-bit Display P3（P3 (1,0,0) 未被裁成 sRGB 紅 ≈ 60127, 13120, 9088）。
        let headCenterX = (headPx.minX + headPx.maxX) / 2
        let headCenterY = (headPx.minY + headPx.maxY) / 2
        let headPixel = pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: headCenterX, y: headCenterY)
        XCTAssertEqual(headPixel.r, 65535)
        XCTAssertEqual(headPixel.g, 0)
        XCTAssertEqual(headPixel.b, 0)

        let bgOrig = pixel16(in: origBuf.bytes, bytesPerRow: origBuf.bytesPerRow, x: 8, y: 8)
        let bgOut = pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: 8, y: 8)
        XCTAssertEqual(bgOut, bgOrig)

        let bodyCenterX = (bodyPx.minX + bodyPx.maxX) / 2
        let bodyCenterY = (bodyPx.minY + bodyPx.maxY) / 2
        let origBody = pixel16(in: origBuf.bytes, bytesPerRow: origBuf.bytesPerRow, x: bodyCenterX, y: bodyCenterY)
        let outBody = pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: bodyCenterX, y: bodyCenterY)
        XCTAssertNotEqual(outBody, origBody)
        XCTAssertGreaterThan(outBody.g, 50000)
    }

    func testDisplayP316BitWithEXIFOrientation5MirroringPreservesP3AndHeadPixels() throws {
        let boxes = PortraitBoxes.default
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
            boxes: boxes,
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
            boxes: boxes,
            backgroundColor: p3Background,
            headColor: p3Head,
            bodyColor: CGColor(colorSpace: Self.displayP3, components: [0.10, 0.90, 0.25, 1.0])!
        )

        let origAnalyzed = try Self.makeAnalyzed(from: orientedP3Data, boxes: boxes)
        XCTAssertEqual(origAnalyzed.image.width, 180)
        XCTAssertEqual(origAnalyzed.image.height, 240)
        let candAnalyzed = try Self.makeAnalyzed(from: returnedData, boxes: boxes)

        let result = try AlignedFaceCompositor.renderAndCompositeIfEligible(
            original: origAnalyzed,
            candidate: candAnalyzed,
            configuration: .init(requirePostCompositeVerification: false)
        )
        XCTAssertTrue(result.didCompositeFace)

        let meta = try decodeImageMetadata(result.pngData)
        XCTAssertEqual(meta.orientation, .up)
        XCTAssertEqual(meta.cgImage.width, 180)
        XCTAssertEqual(meta.cgImage.height, 240)
        XCTAssertEqual(meta.cgImage.colorSpace?.name, CGColorSpace.displayP3)
        XCTAssertEqual(meta.cgImage.bitsPerComponent, 16)

        let origBuf = try decodeRGBA16Buffer(from: orientedP3Data, colorSpace: Self.displayP3)
        let outBuf = try decodeRGBA16Buffer(from: result.pngData, colorSpace: Self.displayP3)
        let headPx = Self.topDownPixelRect(fromVisionNormalized: boxes.headBox, width: 180, height: 240)
        let bodyPx = Self.topDownPixelRect(fromVisionNormalized: boxes.bodyBox, width: 180, height: 240)

        for y in 0..<240 {
            for x in 0..<180 where !bodyPx.contains(x: x, y: y) {
                let actual = pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: x, y: y)
                let expected = pixel16(in: origBuf.bytes, bytesPerRow: origBuf.bytesPerRow, x: x, y: y)
                if actual != expected {
                    return XCTFail("16-bit EXIF-5 pixel mismatch at (\(x), \(y)): expected \(expected) actual \(actual)")
                }
            }
        }
        let hx = (headPx.minX + headPx.maxX) / 2
        let hy = (headPx.minY + headPx.maxY) / 2
        let hp = pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: hx, y: hy)
        XCTAssertEqual(hp.r, 65535)
        XCTAssertEqual(hp.g, 0)
        XCTAssertEqual(hp.b, 0)
    }

    func testDisplayP316BitWithSemiTransparentAlphaPreservesBitDepthAndAlpha() throws {
        let boxes = PortraitBoxes.default
        let p3Background = CGColor(colorSpace: Self.displayP3, components: [0.2, 0.3, 0.5, 0.5])!
        let p3Head = CGColor(colorSpace: Self.displayP3, components: [1.0, 0.0, 0.0, 0.5])!
        let p3Body = CGColor(colorSpace: Self.displayP3, components: [0.2, 0.5, 0.3, 0.5])!

        let originalData = try makePortraitPNGData(
            width: 160,
            height: 200,
            colorSpace: Self.displayP3,
            bitsPerComponent: 16,
            hasAlpha: true,
            boxes: boxes,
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
            boxes: boxes,
            backgroundColor: p3Background,
            headColor: p3Head,
            bodyColor: CGColor(colorSpace: Self.displayP3, components: [0.1, 0.9, 0.2, 0.5])!
        )

        let origAnalyzed = try Self.makeAnalyzed(from: originalData, boxes: boxes)
        let candAnalyzed = try Self.makeAnalyzed(from: returnedData, boxes: boxes)
        let result = try AlignedFaceCompositor.renderAndCompositeIfEligible(
            original: origAnalyzed,
            candidate: candAnalyzed,
            configuration: .init(requirePostCompositeVerification: false)
        )
        XCTAssertTrue(result.didCompositeFace)

        let meta = try decodeImageMetadata(result.pngData)
        XCTAssertEqual(meta.cgImage.colorSpace?.name, CGColorSpace.displayP3)
        XCTAssertEqual(meta.cgImage.bitsPerComponent, 16)
        XCTAssertNotEqual(meta.cgImage.alphaInfo, .none)

        let origBuf = try decodeRGBA16Buffer(from: originalData, colorSpace: Self.displayP3, hasAlpha: true)
        let outBuf = try decodeRGBA16Buffer(from: result.pngData, colorSpace: Self.displayP3, hasAlpha: true)
        let headPx = Self.topDownPixelRect(fromVisionNormalized: boxes.headBox, width: 160, height: 200)
        let bodyPx = Self.topDownPixelRect(fromVisionNormalized: boxes.bodyBox, width: 160, height: 200)

        let hx = (headPx.minX + headPx.maxX) / 2
        let hy = (headPx.minY + headPx.maxY) / 2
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

    func testEightBitSRGBRegressionPreserves8BitAndByteExactHead() throws {
        let boxes = PortraitBoxes.default
        let bg = CGColor(colorSpace: Self.srgb, components: [0.16, 0.24, 0.38, 1.0])!
        let head = CGColor(colorSpace: Self.srgb, components: [0.90, 0.72, 0.60, 1.0])!
        let body = CGColor(colorSpace: Self.srgb, components: [0.20, 0.45, 0.32, 1.0])!

        let originalData = try makePortraitPNGData(
            width: 240,
            height: 320,
            colorSpace: Self.srgb,
            bitsPerComponent: 8,
            boxes: boxes,
            backgroundColor: bg,
            headColor: head,
            bodyColor: body
        )
        let returnedData = try makePortraitPNGData(
            width: 240,
            height: 320,
            colorSpace: Self.srgb,
            bitsPerComponent: 8,
            boxes: boxes,
            backgroundColor: bg,
            headColor: head,
            bodyColor: CGColor(colorSpace: Self.srgb, components: [0.10, 0.90, 0.25, 1.0])!
        )

        let origAnalyzed = try Self.makeAnalyzed(from: originalData, boxes: boxes)
        let candAnalyzed = try Self.makeAnalyzed(from: returnedData, boxes: boxes)
        let result = try AlignedFaceCompositor.renderAndCompositeIfEligible(
            original: origAnalyzed,
            candidate: candAnalyzed,
            configuration: .init(requirePostCompositeVerification: false)
        )
        XCTAssertTrue(result.didCompositeFace)

        let meta = try decodeImageMetadata(result.pngData)
        XCTAssertEqual(meta.cgImage.bitsPerComponent, 8)
        XCTAssertEqual(meta.cgImage.colorSpace?.name, CGColorSpace.sRGB)

        let savedUpright = try OrientedImageCodec.decodeUpright(from: result.pngData)
        let bodyPx = Self.topDownPixelRect(fromVisionNormalized: boxes.bodyBox, width: 240, height: 320)
        for y in 0..<320 {
            for x in 0..<240 where !bodyPx.contains(x: x, y: y) {
                XCTAssertEqual(pixel8(in: savedUpright, x: x, y: y), pixel8(in: origAnalyzed.image, x: x, y: y))
            }
        }
        let cx = (bodyPx.minX + bodyPx.maxX) / 2
        let cy = (bodyPx.minY + bodyPx.maxY) / 2
        XCTAssertNotEqual(pixel8(in: savedUpright, x: cx, y: cy), pixel8(in: origAnalyzed.image, x: cx, y: cy))

        let originalJPEGData = try encodeImage(
            fromUpright: origAnalyzed.image.cgImage,
            orientation: .up,
            format: .jpeg,
            colorSpace: Self.srgb,
            bitsPerComponent: 8,
            hasAlpha: false
        )
        let originalJPEGUpright = try OrientedImageCodec.decodeUpright(from: originalJPEGData)
        let jpegOrigAnalyzed = PoseAnalyzedImage(analysis: origAnalyzed.analysis, image: originalJPEGUpright)
        let jpegResult = try AlignedFaceCompositor.renderAndCompositeIfEligible(
            original: jpegOrigAnalyzed,
            candidate: candAnalyzed,
            configuration: .init(requirePostCompositeVerification: false)
        )
        XCTAssertTrue(jpegResult.didCompositeFace)
        let jpegMeta = try decodeImageMetadata(jpegResult.pngData)
        XCTAssertEqual(jpegMeta.cgImage.bitsPerComponent, 8)
        XCTAssertEqual(jpegMeta.cgImage.colorSpace?.name, CGColorSpace.sRGB)
        let savedJPEG = try OrientedImageCodec.decodeUpright(from: jpegResult.pngData)
        let hx = Int(boxes.faceBox.midX * 240)
        let hy = Int((1.0 - boxes.faceBox.midY) * 320)
        let savedFacePx = pixel8(in: savedJPEG, x: hx, y: hy)
        let origFacePx = pixel8(in: originalJPEGUpright, x: hx, y: hy)
        XCTAssertLessThanOrEqual(abs(Int(savedFacePx.r) - Int(origFacePx.r)), 3)
        XCTAssertLessThanOrEqual(abs(Int(savedFacePx.g) - Int(origFacePx.g)), 3)
        XCTAssertLessThanOrEqual(abs(Int(savedFacePx.b) - Int(origFacePx.b)), 3)
    }

    func testGrayscale16BitFallsBackToSRGBWhilePreserving16BitAndHeadPixels() throws {
        let boxes = PortraitBoxes.default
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
            ctx.fill(Self.cgRect(fromVisionNormalized: boxes.bodyBox, width: width, height: height))
            ctx.setFillColor(gray: 0.85, alpha: 1.0)
            ctx.fill(Self.cgRect(fromVisionNormalized: boxes.headBox, width: width, height: height))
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
            boxes: boxes,
            backgroundColor: CGColor(colorSpace: Self.srgb, components: [0.25, 0.25, 0.25, 1.0])!,
            headColor: CGColor(colorSpace: Self.srgb, components: [0.85, 0.85, 0.85, 1.0])!,
            bodyColor: CGColor(colorSpace: Self.srgb, components: [0.10, 0.90, 0.25, 1.0])!
        )

        let origAnalyzed = try Self.makeAnalyzed(from: originalData, boxes: boxes)
        let candAnalyzed = try Self.makeAnalyzed(from: returnedData, boxes: boxes)
        let result = try AlignedFaceCompositor.renderAndCompositeIfEligible(
            original: origAnalyzed,
            candidate: candAnalyzed,
            configuration: .init(requirePostCompositeVerification: false)
        )
        let meta = try decodeImageMetadata(result.pngData)
        XCTAssertEqual(meta.cgImage.colorSpace?.name, CGColorSpace.sRGB)
        XCTAssertEqual(meta.cgImage.bitsPerComponent, 16)

        let origBuf = try decodeRGBA16Buffer(from: originalData, colorSpace: Self.srgb)
        let outBuf = try decodeRGBA16Buffer(from: result.pngData, colorSpace: Self.srgb)
        let headPx = Self.topDownPixelRect(fromVisionNormalized: boxes.headBox, width: width, height: height)
        let bodyPx = Self.topDownPixelRect(fromVisionNormalized: boxes.bodyBox, width: width, height: height)
        let hx = (headPx.minX + headPx.maxX) / 2
        let hy = (headPx.minY + headPx.maxY) / 2
        let origHead = pixel16(in: origBuf.bytes, bytesPerRow: origBuf.bytesPerRow, x: hx, y: hy)
        let outHead = pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: hx, y: hy)
        // 16-bit 灰階原相轉 sRGB 後對齊 8-bit 候選光影做局部配色合成，容許 1/255 級距（≤ 256）內色彩微調。
        XCTAssertLessThanOrEqual(abs(Int(outHead.r) - Int(origHead.r)), 256)
        XCTAssertLessThanOrEqual(abs(Int(outHead.g) - Int(origHead.g)), 256)
        let bx = (bodyPx.minX + bodyPx.maxX) / 2
        let by = (bodyPx.minY + bodyPx.maxY) / 2
        XCTAssertGreaterThan(pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: bx, y: by).g, 50000)
    }

    func testFallbackTo8BitSRGBWhenOriginalUprightHasNoRawSourceImage() throws {
        let boxes = PortraitBoxes.default
        let bg = CGColor(colorSpace: Self.srgb, components: [0.18, 0.28, 0.42, 1.0])!
        let head = CGColor(colorSpace: Self.srgb, components: [0.92, 0.74, 0.62, 1.0])!
        let body = CGColor(colorSpace: Self.srgb, components: [0.22, 0.48, 0.34, 1.0])!

        let originalData = try makePortraitPNGData(
            width: 180,
            height: 240,
            colorSpace: Self.srgb,
            bitsPerComponent: 8,
            boxes: boxes,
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
            boxes: boxes,
            backgroundColor: bg,
            headColor: head,
            bodyColor: CGColor(colorSpace: Self.srgb, components: [0.10, 0.88, 0.25, 1.0])!
        )

        let origAnalysis = PosePipelineFixtures.makeStaticPortraitAnalysis(
            width: 180,
            height: 240,
            faceCenter: CGPoint(x: boxes.faceBox.midX, y: boxes.faceBox.midY),
            faceWidth: boxes.faceBox.width,
            faceHeight: boxes.faceBox.height
        )
        let candAnalyzed = try Self.makeAnalyzed(from: returnedData, boxes: boxes)
        let result = try AlignedFaceCompositor.renderAndCompositeIfEligible(
            original: PoseAnalyzedImage(analysis: origAnalysis, image: legacyConstructed),
            candidate: candAnalyzed,
            configuration: .init(requirePostCompositeVerification: false)
        )
        let saved = try OrientedImageCodec.decodeUpright(from: result.pngData)
        let meta = try decodeImageMetadata(result.pngData)
        XCTAssertEqual(meta.cgImage.bitsPerComponent, 8)
        XCTAssertEqual(meta.cgImage.colorSpace?.name, CGColorSpace.sRGB)
        let bodyPx = Self.topDownPixelRect(fromVisionNormalized: boxes.bodyBox, width: 180, height: 240)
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

        // 以 16-bit Display P3 渲染與合成人像相容的直立畫布（帶 8-bit sRGB 改善後候選回圖）
        let pair = try PosePipelineFixtures.renderPostureImprovementPair(width: 480, height: 640)
        let baseOrig = pair.original
        let baseCand = pair.candidate

        // 將原圖轉存為 16-bit Display P3 PNG，並保留原始臉部視覺結構，驗證 Coordinator -> disk 全程保真
        let p3Format = PreservedImageFormat(
            width: baseOrig.analyzed.image.width,
            height: baseOrig.analyzed.image.height,
            bytesPerRow: baseOrig.analyzed.image.width * 8,
            bytesPerPixel: 8,
            bitsPerComponent: 16,
            colorSpace: Self.displayP3,
            bitmapInfo: Self.rgba16LittleOpaque
        )
        let p3OrigBytes = try OrientedImageCodec.renderUprightBuffer(
            baseOrig.analyzed.image.cgImage,
            orientation: .up,
            matching: p3Format
        )
        let originalP3Data = try OrientedImageCodec.encodeLosslessPNG(bytes: p3OrigBytes, matching: p3Format)
        let p3OrigDecoded = try OrientedImageCodec.decodeUpright(from: originalP3Data)

        let photo = try libraryStore.add(imageDataList: [originalP3Data])[0]
        let analyzer = PosePipelineFixtures.makeMatchingAnalyzer(
            [
                (p3OrigDecoded.cgImage, baseOrig.analyzed.analysis),
                (baseCand.analyzed.image.cgImage, baseCand.analyzed.analysis)
            ],
            fallback: baseOrig.analyzed.analysis
        )
        let structuredClient = PosePipelineFixtures.makeDefaultStructuredClient()
        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(bodyAnalyzer: analyzer),
            client: StubEnhancingClient(responseData: baseCand.pngData),
            structuredClient: structuredClient
        )

        let preflight = try await coordinator.preflightPose(photoID: photo.id)
        let consent = try PoseRunConsent(photoID: photo.id, preflight: preflight, route: .direct)
        let candidateSet = try await coordinator.runPose(photoID: photo.id, consent: consent)
        let candidateID = try XCTUnwrap(candidateSet.candidates.first?.id)
        let outcome = try await coordinator.adopt(candidateID: candidateID, photoID: photo.id)
        guard case .enhanced(let filename, _) = outcome else {
            return XCTFail("Expected .enhanced, got \(outcome)")
        }

        let savedBytes = try storage.loadProcessedData(filename: filename)
        let meta = try decodeImageMetadata(savedBytes)
        XCTAssertEqual(meta.cgImage.colorSpace?.name, CGColorSpace.displayP3)
        XCTAssertEqual(meta.cgImage.bitsPerComponent, 16)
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

    func testCompositeWithDownscaledAndUpscaledNonUniformReturnedImagesAcrossAllEightEXIFOrientations() throws {
        let boxes = PortraitBoxes.default
        let p3Bg = CGColor(colorSpace: Self.displayP3, components: [0.16, 0.26, 0.44, 1.0])!
        let p3Quadrants = (
            topLeft: CGColor(colorSpace: Self.displayP3, components: [0.12, 0.22, 0.56, 1.0])!,
            topRight: CGColor(colorSpace: Self.displayP3, components: [0.80, 0.62, 0.20, 1.0])!,
            bottomLeft: CGColor(colorSpace: Self.displayP3, components: [0.42, 0.20, 0.55, 1.0])!,
            bottomRight: CGColor(colorSpace: Self.displayP3, components: [0.15, 0.55, 0.52, 1.0])!
        )
        let p3Head = CGColor(colorSpace: Self.displayP3, components: [1.0, 0.0, 0.0, 1.0])!
        let p3Body = CGColor(colorSpace: Self.displayP3, components: [0.22, 0.48, 0.34, 1.0])!

        // 1) 原相 1448x1086、候選圖 724x543 的完整高保真合成（四角不同背景象限、無空白、內臉無損、身體更新）。
        let originalLarge = try makePortraitPNGData(
            width: 1448,
            height: 1086,
            colorSpace: Self.displayP3,
            bitsPerComponent: 16,
            boxes: boxes,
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
            boxes: boxes,
            backgroundColor: p3Bg,
            quadrantBackgroundColors: p3Quadrants,
            headColor: p3Head,
            bodyColor: CGColor(colorSpace: Self.displayP3, components: [0.10, 0.90, 0.25, 1.0])!
        )

        let origLargeAnalyzed = try Self.makeAnalyzed(from: originalLarge, boxes: boxes)
        let candHalfAnalyzed = try Self.makeAnalyzed(from: returnedHalf, boxes: boxes)
        let largeResult = try AlignedFaceCompositor.renderAndCompositeIfEligible(
            original: origLargeAnalyzed,
            candidate: candHalfAnalyzed,
            configuration: .init(requirePostCompositeVerification: false)
        )
        let compositedLargeBuf = try decodeRGBA16Buffer(from: largeResult.pngData, colorSpace: Self.displayP3)
        XCTAssertEqual(compositedLargeBuf.width, 1448)
        XCTAssertEqual(compositedLargeBuf.height, 1086)
        let largeHeadPx = Self.topDownPixelRect(fromVisionNormalized: boxes.headBox, width: 1448, height: 1086)
        let largeBodyPx = Self.topDownPixelRect(fromVisionNormalized: boxes.bodyBox, width: 1448, height: 1086)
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
            x: (largeHeadPx.minX + largeHeadPx.maxX) / 2,
            y: (largeHeadPx.minY + largeHeadPx.maxY) / 2
        )
        XCTAssertEqual(largeHeadCenter.r, 65535)
        XCTAssertEqual(largeHeadCenter.g, 0)

        // 2) 非均勻放大（原 400x320，候選 202x160）及非均勻縮小（候選 808x640）涵蓋 8 種 EXIF 方向。
        let origMedium = try makePortraitPNGData(
            width: 400,
            height: 320,
            colorSpace: Self.displayP3,
            bitsPerComponent: 16,
            boxes: boxes,
            backgroundColor: p3Bg,
            quadrantBackgroundColors: p3Quadrants,
            headColor: p3Head,
            bodyColor: p3Body
        )
        let origMediumAnalyzed = try Self.makeAnalyzed(from: origMedium, boxes: boxes)
        let origMediumBuf = try decodeRGBA16Buffer(from: origMedium, colorSpace: Self.displayP3)
        let medHeadPx = Self.topDownPixelRect(fromVisionNormalized: boxes.headBox, width: 400, height: 320)
        let medBodyPx = Self.topDownPixelRect(fromVisionNormalized: boxes.bodyBox, width: 400, height: 320)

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
                    boxes: boxes,
                    backgroundColor: p3Bg,
                    quadrantBackgroundColors: p3Quadrants,
                    headColor: p3Head,
                    bodyColor: CGColor(colorSpace: Self.displayP3, components: [0.10, 0.90, 0.25, 1.0])!
                )

                let candAnalyzed = try Self.makeAnalyzed(from: returnedOriented, boxes: boxes)
                let result = try AlignedFaceCompositor.renderAndCompositeIfEligible(
                    original: origMediumAnalyzed,
                    candidate: candAnalyzed,
                    configuration: .init(requirePostCompositeVerification: false)
                )
                let outBuf = try decodeRGBA16Buffer(from: result.pngData, colorSpace: Self.displayP3)
                XCTAssertEqual(outBuf.width, 400)
                XCTAssertEqual(outBuf.height, 320)

                let corners = [(0, 0), (399, 0), (0, 319), (399, 319)]
                for (cx, cy) in corners {
                    XCTAssertEqual(
                        pixel16(in: outBuf.bytes, bytesPerRow: outBuf.bytesPerRow, x: cx, y: cy),
                        pixel16(in: origMediumBuf.bytes, bytesPerRow: origMediumBuf.bytesPerRow, x: cx, y: cy),
                        "Corner (\(cx),\(cy)) mismatch for \(retW)x\(retH) exif=\(orientation.rawValue)"
                    )
                }
                let hx = (medHeadPx.minX + medHeadPx.maxX) / 2
                let hy = (medHeadPx.minY + medHeadPx.maxY) / 2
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
}
