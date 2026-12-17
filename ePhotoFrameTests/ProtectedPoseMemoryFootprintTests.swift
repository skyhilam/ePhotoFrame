import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import ePhotoFrame

final class ProtectedPoseMemoryFootprintTests: XCTestCase {
    private static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!
    private static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let rgba16LittleOpaque = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
    )
    private static let rgba8BigOpaque = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    )

    private struct RGBA16Pixel: Equatable {
        let r: UInt16
        let g: UInt16
        let b: UInt16
        let a: UInt16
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

    private static let allEXIFOrientations: [CGImagePropertyOrientation] = [
        .up, .upMirrored, .down, .downMirrored, .leftMirrored, .right, .rightMirrored, .left
    ]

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

    private static func cgRect(fromVisionNormalized box: CGRect, width: Int, height: Int) -> CGRect {
        CGRect(
            x: box.minX * CGFloat(width),
            y: box.minY * CGFloat(height),
            width: box.width * CGFloat(width),
            height: box.height * CGFloat(height)
        )
    }

    private func makePortraitCGImage(
        width: Int,
        height: Int,
        colorSpace: CGColorSpace,
        bitsPerComponent: Int,
        boxes: PortraitBoxes = .default,
        backgroundColor: CGColor,
        quadrantBackgroundColors: (topLeft: CGColor, topRight: CGColor, bottomLeft: CGColor, bottomRight: CGColor)? = nil,
        headColor: CGColor,
        bodyColor: CGColor
    ) throws -> CGImage {
        let bytesPerPixel = bitsPerComponent == 16 ? 8 : 4
        let bitmapInfo = bitsPerComponent == 16 ? Self.rgba16LittleOpaque : Self.rgba8BigOpaque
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
            return true
        }
        guard drawn,
              let provider = CGDataProvider(data: bytes as CFData),
              let cgImage = CGImage(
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
        return cgImage
    }

    private func makeSpatialPatternCGImage(
        width: Int,
        height: Int,
        colorSpace: CGColorSpace,
        bitsPerComponent: Int
    ) throws -> CGImage {
        let bytesPerPixel = bitsPerComponent == 16 ? 8 : 4
        let bitmapInfo = bitsPerComponent == 16 ? Self.rgba16LittleOpaque : Self.rgba8BigOpaque
        let bytesPerRow = width * bytesPerPixel
        var bytes = Data(count: bytesPerRow * height)

        bytes.withUnsafeMutableBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self).baseAddress!
            for y in 0..<height {
                for x in 0..<width {
                    let offset = y * bytesPerRow + x * bytesPerPixel
                    let normX = Double(x) / Double(max(1, width - 1))
                    let normY = Double(y) / Double(max(1, height - 1))
                    let smoothDiag = (normX * 0.6 + normY * 0.4)

                    if bitsPerComponent == 16 {
                        let r = UInt16(round(normX * 65535.0))
                        let g = UInt16(round(normY * 65535.0))
                        let b = UInt16(round(smoothDiag * 65535.0))
                        let a: UInt16 = 65535
                        let channels = [r, g, b, a]
                        for (i, val) in channels.enumerated() {
                            ptr[offset + i * 2] = UInt8(val & 0xFF)
                            ptr[offset + i * 2 + 1] = UInt8(val >> 8)
                        }
                    } else {
                        ptr[offset] = UInt8(round(normX * 255.0))
                        ptr[offset + 1] = UInt8(round(normY * 255.0))
                        ptr[offset + 2] = UInt8(round(smoothDiag * 255.0))
                        ptr[offset + 3] = 255
                    }
                }
            }
        }

        guard let provider = CGDataProvider(data: bytes as CFData),
              let cgImage = CGImage(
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
        return cgImage
    }

    private func encodeOrientedPNG(
        fromUpright uprightImage: CGImage,
        orientation: CGImagePropertyOrientation,
        colorSpace: CGColorSpace,
        bitsPerComponent: Int
    ) throws -> Data {
        let uprightWidth = uprightImage.width
        let uprightHeight = uprightImage.height
        let swapsDimensions = (5...8).contains(orientation.rawValue)
        let rawWidth = swapsDimensions ? uprightHeight : uprightWidth
        let rawHeight = swapsDimensions ? uprightWidth : uprightHeight

        let bytesPerPixel = bitsPerComponent == 16 ? 8 : 4
        let bitmapInfo = bitsPerComponent == 16 ? Self.rgba16LittleOpaque : Self.rgba8BigOpaque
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
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            throw OrientedImageCodecError.encodingFailed
        }
        let props: [CFString: Any] = [
            kCGImagePropertyOrientation: Int(orientation.rawValue)
        ]
        CGImageDestinationAddImage(dest, rawCG, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw OrientedImageCodecError.encodingFailed
        }
        return out as Data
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

    private func pixelSlice(in bytes: Data, bytesPerRow: Int, bytesPerPixel: Int, x: Int, y: Int) -> [UInt8] {
        let offset = y * bytesPerRow + x * bytesPerPixel
        return bytes.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: UInt8.self).baseAddress!
            return Array(UnsafeBufferPointer(start: p.advanced(by: offset), count: bytesPerPixel))
        }
    }

    private func channelValues(
        in bytes: Data,
        bytesPerRow: Int,
        bytesPerPixel: Int,
        bitsPerComponent: Int,
        x: Int,
        y: Int
    ) -> [Int] {
        let offset = y * bytesPerRow + x * bytesPerPixel
        return bytes.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: UInt8.self).baseAddress!
            if bitsPerComponent == 16 {
                return (0..<4).map { ch in
                    let idx = offset + ch * 2
                    return Int(UInt16(p[idx]) | (UInt16(p[idx + 1]) << 8))
                }
            } else {
                return (0..<4).map { ch in
                    Int(p[offset + ch])
                }
            }
        }
    }

    // MARK: - (a) 原地合成不複製

    func testInPlaceCompositeDoesNotCopy8BitBuffer() throws {
        try assertInPlaceCompositeDoesNotCopy(
            label: "8-bit sRGB",
            colorSpace: Self.srgb,
            bitsPerComponent: 8
        )
    }

    func testInPlaceCompositeDoesNotCopy16BitDisplayP3Buffer() throws {
        try assertInPlaceCompositeDoesNotCopy(
            label: "16-bit Display P3",
            colorSpace: Self.displayP3,
            bitsPerComponent: 16
        )
    }

    private func assertInPlaceCompositeDoesNotCopy(
        label: String,
        colorSpace: CGColorSpace,
        bitsPerComponent: Int
    ) throws {
        let boxes = PortraitBoxes.default
        let width = 180
        let height = 240
        let bg = CGColor(colorSpace: colorSpace, components: [0.16, 0.28, 0.44, 1.0])!
        let head = CGColor(colorSpace: colorSpace, components: [1.0, 0.0, 0.0, 1.0])!
        let origBody = CGColor(colorSpace: colorSpace, components: [0.22, 0.48, 0.34, 1.0])!
        let retBody = CGColor(colorSpace: colorSpace, components: [0.10, 0.90, 0.25, 1.0])!

        let origCG = try makePortraitCGImage(
            width: width,
            height: height,
            colorSpace: colorSpace,
            bitsPerComponent: bitsPerComponent,
            boxes: boxes,
            backgroundColor: bg,
            headColor: head,
            bodyColor: origBody
        )
        let retCG = try makePortraitCGImage(
            width: width,
            height: height,
            colorSpace: colorSpace,
            bitsPerComponent: bitsPerComponent,
            boxes: boxes,
            backgroundColor: bg,
            headColor: head,
            bodyColor: retBody
        )

        // 獨立解碼參考緩衝區，避免對 candidateBuffer.bytes 額外 retain 而觸發 CoW。
        let referenceCandidate = try OrientedImageCodec.renderUprightPreservingColor(retCG, orientation: .up)
        let referenceOriginal = try OrientedImageCodec.renderUprightPreservingColor(origCG, orientation: .up)
        var candidateBuffer = try OrientedImageCodec.renderUprightBufferPreservingColor(retCG, orientation: .up)
        let candFormat = candidateBuffer.format

        let facePx = Self.topDownPixelRect(
            fromVisionNormalized: boxes.faceBox,
            width: candFormat.width,
            height: candFormat.height
        )
        let origRegion = try OrientedImageCodec.renderRegion(
            origCG,
            orientation: .up,
            targetWidth: candFormat.width,
            targetHeight: candFormat.height,
            region: facePx,
            format: candFormat
        )
        let innerPolygon = [
            PoseFidelityEvaluator.Vec2(Double(facePx.minX + 2), Double(facePx.minY + 2)),
            PoseFidelityEvaluator.Vec2(Double(facePx.maxX - 2), Double(facePx.minY + 2)),
            PoseFidelityEvaluator.Vec2(Double(facePx.maxX - 2), Double(facePx.maxY - 2)),
            PoseFidelityEvaluator.Vec2(Double(facePx.minX + 2), Double(facePx.maxY - 2))
        ]
        let identity = PoseFidelityEvaluator.SimilarityTransform2D(
            scale: 1.0,
            cosTheta: 1.0,
            sinTheta: 0.0,
            srcMean: .zero,
            dstMean: .zero
        )

        let beforeAddress = candidateBuffer.bytes.withUnsafeBytes { $0.baseAddress }
        XCTAssertNotNil(beforeAddress, "\(label): expected valid baseAddress before composite")

        AlignedFaceCompositor.compositeInnerFaceInPlace(
            into: &candidateBuffer.bytes,
            destFormat: candFormat,
            origRegionBytes: origRegion.bytes,
            origRegionFormat: origRegion.format,
            origRegionOriginX: facePx.minX,
            origRegionOriginY: facePx.minY,
            candPolygon: innerPolygon,
            destBounds: facePx,
            candToOrig: identity
        )

        let afterAddress = candidateBuffer.bytes.withUnsafeBytes { $0.baseAddress }
        XCTAssertEqual(
            afterAddress,
            beforeAddress,
            "\(label): compositeInnerFaceInPlace must write in place without triggering copy-on-write"
        )

        for y in 0..<height {
            for x in 0..<width where !facePx.contains(x: x, y: y) {
                let actual = pixelSlice(
                    in: candidateBuffer.bytes,
                    bytesPerRow: candFormat.bytesPerRow,
                    bytesPerPixel: candFormat.bytesPerPixel,
                    x: x,
                    y: y
                )
                let expected = pixelSlice(
                    in: referenceCandidate.bytes,
                    bytesPerRow: referenceCandidate.bytesPerRow,
                    bytesPerPixel: referenceCandidate.bytesPerPixel,
                    x: x,
                    y: y
                )
                if actual != expected {
                    return XCTFail("\(label): non-face/background mismatch at (\(x), \(y))")
                }
            }
        }

        let centerX = (facePx.minX + facePx.maxX) / 2
        let centerY = (facePx.minY + facePx.maxY) / 2
        let compositedCenter = pixelSlice(
            in: candidateBuffer.bytes,
            bytesPerRow: candFormat.bytesPerRow,
            bytesPerPixel: candFormat.bytesPerPixel,
            x: centerX,
            y: centerY
        )
        let originalCenter = pixelSlice(
            in: referenceOriginal.bytes,
            bytesPerRow: referenceOriginal.bytesPerRow,
            bytesPerPixel: referenceOriginal.bytesPerPixel,
            x: centerX,
            y: centerY
        )
        XCTAssertEqual(compositedCenter, originalCenter, "\(label): inner-face center must match original value")
    }

    // MARK: - (b) 區域渲染 buffer 大小

    func testRenderRegionBufferSizeMatchesTargetRectAndIsSmallerThanFullBuffer() throws {
        let boxes = PortraitBoxes.default
        let width = 240
        let height = 320
        let facePx = Self.topDownPixelRect(fromVisionNormalized: boxes.faceBox, width: width, height: height)

        for (colorSpace, bpc, expectedBpp) in [(Self.srgb, 8, 4), (Self.displayP3, 16, 8)] {
            let sourceCG = try makeSpatialPatternCGImage(
                width: width,
                height: height,
                colorSpace: colorSpace,
                bitsPerComponent: bpc
            )
            let fullPreserved = try OrientedImageCodec.renderUprightPreservingColor(sourceCG, orientation: .up)
            let regionBuffer = try OrientedImageCodec.renderRegion(
                sourceCG,
                orientation: .up,
                targetWidth: width,
                targetHeight: height,
                region: facePx,
                format: fullPreserved.format
            )

            XCTAssertEqual(regionBuffer.format.width, facePx.width)
            XCTAssertEqual(regionBuffer.format.height, facePx.height)
            XCTAssertEqual(regionBuffer.format.bytesPerPixel, expectedBpp)
            XCTAssertEqual(regionBuffer.format.bytesPerRow, facePx.width * expectedBpp)
            XCTAssertEqual(regionBuffer.bytes.count, facePx.height * facePx.width * expectedBpp)
            XCTAssertLessThan(regionBuffer.bytes.count, fullPreserved.bytes.count)
        }
    }

    // MARK: - (c) 區域渲染像素正確性（8 種 EXIF 同尺寸逐位元組 & 非均勻縮放容差）

    func testRenderRegionSameSizeMatchesFullFrameByteForByteAcrossAllEightEXIFOrientations() throws {
        let uprightWidth = 180
        let uprightHeight = 240
        let region = OrientedImageCodec.PixelRect(minX: 29, minY: 43, maxX: 147, maxY: 205)

        for (name, colorSpace, bpc) in [("8-bit sRGB", Self.srgb, 8), ("16-bit Display P3", Self.displayP3, 16)] {
            let patternCG = try makeSpatialPatternCGImage(
                width: uprightWidth,
                height: uprightHeight,
                colorSpace: colorSpace,
                bitsPerComponent: bpc
            )

            for orientation in Self.allEXIFOrientations {
                let encoded = try encodeOrientedPNG(
                    fromUpright: patternCG,
                    orientation: orientation,
                    colorSpace: colorSpace,
                    bitsPerComponent: bpc
                )
                let meta = try decodeImageMetadata(encoded)
                XCTAssertEqual(meta.orientation, orientation)

                let fullPreserved = try OrientedImageCodec.renderUprightPreservingColor(
                    meta.cgImage,
                    orientation: meta.orientation
                )
                XCTAssertEqual(fullPreserved.width, uprightWidth)
                XCTAssertEqual(fullPreserved.height, uprightHeight)

                let regionRendered = try OrientedImageCodec.renderRegion(
                    meta.cgImage,
                    orientation: meta.orientation,
                    targetWidth: uprightWidth,
                    targetHeight: uprightHeight,
                    region: region,
                    format: fullPreserved.format
                )

                for dy in 0..<region.height {
                    for dx in 0..<region.width {
                        let actual = pixelSlice(
                            in: regionRendered.bytes,
                            bytesPerRow: regionRendered.format.bytesPerRow,
                            bytesPerPixel: regionRendered.format.bytesPerPixel,
                            x: dx,
                            y: dy
                        )
                        let expected = pixelSlice(
                            in: fullPreserved.bytes,
                            bytesPerRow: fullPreserved.bytesPerRow,
                            bytesPerPixel: fullPreserved.bytesPerPixel,
                            x: region.minX + dx,
                            y: region.minY + dy
                        )
                        if actual != expected {
                            return XCTFail(
                                "\(name) EXIF \(orientation.rawValue) pixel mismatch at region (\(dx), \(dy)): expected \(expected), got \(actual)"
                            )
                        }
                    }
                }
            }
        }
    }

    func testRenderRegionNonUniformUpscaleAndDownscaleMatchesFullFrameWithinChannelTolerance() throws {
        let targetWidth = 400
        let targetHeight = 320
        let region = OrientedImageCodec.PixelRect(minX: 85, minY: 97, maxX: 311, maxY: 289)

        let configs: [(name: String, colorSpace: CGColorSpace, bpc: Int, tolerance: Int)] = [
            ("8-bit sRGB", Self.srgb, 8, 1),
            ("16-bit Display P3", Self.displayP3, 16, 257)
        ]
        let sourceSizes: [(label: String, width: Int, height: Int)] = [
            ("non-uniform upscale", 202, 160),
            ("non-uniform downscale", 808, 640)
        ]

        for config in configs {
            let bpp = config.bpc == 16 ? 8 : 4
            let bitmapInfo = config.bpc == 16 ? Self.rgba16LittleOpaque : Self.rgba8BigOpaque
            let targetFormat = PreservedImageFormat(
                width: targetWidth,
                height: targetHeight,
                bytesPerRow: targetWidth * bpp,
                bytesPerPixel: bpp,
                bitsPerComponent: config.bpc,
                colorSpace: config.colorSpace,
                bitmapInfo: bitmapInfo
            )

            for sourceSize in sourceSizes {
                let uprightPattern = try makeSpatialPatternCGImage(
                    width: sourceSize.width,
                    height: sourceSize.height,
                    colorSpace: config.colorSpace,
                    bitsPerComponent: config.bpc
                )

                for orientation in Self.allEXIFOrientations {
                    let encoded = try encodeOrientedPNG(
                        fromUpright: uprightPattern,
                        orientation: orientation,
                        colorSpace: config.colorSpace,
                        bitsPerComponent: config.bpc
                    )
                    let meta = try decodeImageMetadata(encoded)

                    let fullRendered = try OrientedImageCodec.render(
                        meta.cgImage,
                        orientation: meta.orientation,
                        targetWidth: targetWidth,
                        targetHeight: targetHeight,
                        colorSpace: config.colorSpace,
                        bitsPerComponent: config.bpc,
                        bytesPerPixel: bpp,
                        bitmapInfo: bitmapInfo
                    )
                    let regionRendered = try OrientedImageCodec.renderRegion(
                        meta.cgImage,
                        orientation: meta.orientation,
                        targetWidth: targetWidth,
                        targetHeight: targetHeight,
                        region: region,
                        format: targetFormat
                    )

                    XCTAssertEqual(regionRendered.bytes.count, region.width * region.height * bpp)

                    for dy in 0..<region.height {
                        for dx in 0..<region.width {
                            let actual = channelValues(
                                in: regionRendered.bytes,
                                bytesPerRow: regionRendered.format.bytesPerRow,
                                bytesPerPixel: bpp,
                                bitsPerComponent: config.bpc,
                                x: dx,
                                y: dy
                            )
                            let expected = channelValues(
                                in: fullRendered.bytes,
                                bytesPerRow: fullRendered.bytesPerRow,
                                bytesPerPixel: bpp,
                                bitsPerComponent: config.bpc,
                                x: region.minX + dx,
                                y: region.minY + dy
                            )
                            for ch in 0..<4 {
                                let diff = abs(actual[ch] - expected[ch])
                                if diff > config.tolerance {
                                    return XCTFail(
                                        "\(config.name) \(sourceSize.label) EXIF \(orientation.rawValue) channel \(ch) diff \(diff) > \(config.tolerance) at (\(dx), \(dy))"
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - (d) 端對端 16-bit Display P3 合成保真

    func testEndToEnd16BitDisplayP3FaceCompositePreservesBackgroundAndFormat() throws {
        let boxes = PortraitBoxes.default
        let p3Bg = CGColor(colorSpace: Self.displayP3, components: [0.16, 0.25, 0.42, 1.0])!
        let p3Quadrants = (
            topLeft: CGColor(colorSpace: Self.displayP3, components: [0.12, 0.22, 0.56, 1.0])!,
            topRight: CGColor(colorSpace: Self.displayP3, components: [0.80, 0.62, 0.20, 1.0])!,
            bottomLeft: CGColor(colorSpace: Self.displayP3, components: [0.42, 0.20, 0.55, 1.0])!,
            bottomRight: CGColor(colorSpace: Self.displayP3, components: [0.15, 0.55, 0.52, 1.0])!
        )
        let p3Head = CGColor(colorSpace: Self.displayP3, components: [1.0, 0.0, 0.0, 1.0])!
        let p3OrigBody = CGColor(colorSpace: Self.displayP3, components: [0.22, 0.48, 0.34, 1.0])!
        let p3RetBody = CGColor(colorSpace: Self.displayP3, components: [0.10, 0.90, 0.25, 1.0])!

        let width = 240
        let height = 320

        let origCG = try makePortraitCGImage(
            width: width,
            height: height,
            colorSpace: Self.displayP3,
            bitsPerComponent: 16,
            boxes: boxes,
            backgroundColor: p3Bg,
            quadrantBackgroundColors: p3Quadrants,
            headColor: p3Head,
            bodyColor: p3OrigBody
        )
        let originalData = try encodeOrientedPNG(
            fromUpright: origCG,
            orientation: .leftMirrored,
            colorSpace: Self.displayP3,
            bitsPerComponent: 16
        )

        let retCG = try makePortraitCGImage(
            width: 120,
            height: 160,
            colorSpace: Self.displayP3,
            bitsPerComponent: 16,
            boxes: boxes,
            backgroundColor: p3Bg,
            quadrantBackgroundColors: p3Quadrants,
            headColor: p3Head,
            bodyColor: p3RetBody
        )
        let returnedData = try encodeOrientedPNG(
            fromUpright: retCG,
            orientation: .right,
            colorSpace: Self.displayP3,
            bitsPerComponent: 16
        )

        let faceCenter = CGPoint(x: boxes.faceBox.midX, y: boxes.faceBox.midY)
        let origAnalyzed = PoseAnalyzedImage(
            analysis: PosePipelineFixtures.makeStaticPortraitAnalysis(
                width: width,
                height: height,
                faceCenter: faceCenter,
                faceWidth: boxes.faceBox.width,
                faceHeight: boxes.faceBox.height
            ),
            image: try OrientedImageCodec.decodeUpright(from: originalData)
        )
        let candAnalyzed = PoseAnalyzedImage(
            analysis: PosePipelineFixtures.makeStaticPortraitAnalysis(
                width: 120,
                height: 160,
                faceCenter: faceCenter,
                faceWidth: boxes.faceBox.width,
                faceHeight: boxes.faceBox.height
            ),
            image: try OrientedImageCodec.decodeUpright(from: returnedData)
        )

        let result = try AlignedFaceCompositor.renderAndCompositeIfEligible(
            original: origAnalyzed,
            candidate: candAnalyzed,
            configuration: .init(requirePostCompositeVerification: false)
        )
        XCTAssertTrue(result.didCompositeFace)

        let outMeta = try decodeImageMetadata(result.pngData)
        XCTAssertEqual(outMeta.orientation, .up)
        XCTAssertEqual(outMeta.cgImage.width, width)
        XCTAssertEqual(outMeta.cgImage.height, height)
        XCTAssertEqual(outMeta.cgImage.colorSpace?.name, CGColorSpace.displayP3)
        XCTAssertEqual(outMeta.cgImage.bitsPerComponent, 16)

        let expectedOrigBuf = try OrientedImageCodec.renderUprightPreservingColor(from: originalData)
        let actualOutBuf = try OrientedImageCodec.renderUprightPreservingColor(from: result.pngData)
        XCTAssertEqual(actualOutBuf.width, expectedOrigBuf.width)
        XCTAssertEqual(actualOutBuf.height, expectedOrigBuf.height)
        XCTAssertEqual(actualOutBuf.bitsPerComponent, 16)

        let headPx = Self.topDownPixelRect(fromVisionNormalized: boxes.headBox, width: width, height: height)
        let bodyPx = Self.topDownPixelRect(fromVisionNormalized: boxes.bodyBox, width: width, height: height)

        let headCenter = pixel16(
            in: actualOutBuf.bytes,
            bytesPerRow: actualOutBuf.bytesPerRow,
            x: (headPx.minX + headPx.maxX) / 2,
            y: (headPx.minY + headPx.maxY) / 2
        )
        XCTAssertEqual(headCenter.r, 65535)
        XCTAssertEqual(headCenter.g, 0)
        XCTAssertEqual(headCenter.b, 0)

        let bodyCenter = pixel16(
            in: actualOutBuf.bytes,
            bytesPerRow: actualOutBuf.bytesPerRow,
            x: (bodyPx.minX + bodyPx.maxX) / 2,
            y: (bodyPx.minY + bodyPx.maxY) / 2
        )
        XCTAssertGreaterThan(bodyCenter.g, 50000)

        for (cx, cy) in [(4, 4), (width - 5, 4), (4, height - 5), (width - 5, height - 5)] {
            XCTAssertEqual(
                pixel16(in: actualOutBuf.bytes, bytesPerRow: actualOutBuf.bytesPerRow, x: cx, y: cy),
                pixel16(in: expectedOrigBuf.bytes, bytesPerRow: expectedOrigBuf.bytesPerRow, x: cx, y: cy),
                "Background quadrant mismatch at (\(cx), \(cy))"
            )
        }
    }
}
