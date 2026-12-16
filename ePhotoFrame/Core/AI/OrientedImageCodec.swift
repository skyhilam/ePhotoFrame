import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 已處理 EXIF 方向（包含鏡像方向 2/4/5/7）並正規化為 RGBA8 sRGB（byteOrder32Big + premultipliedLast）的直立影像緩衝區。
public struct UprightRGBAImage: Sendable {
    public let width: Int
    public let height: Int
    public let bytesPerRow: Int
    public let rgbaBytes: Data
    public let cgImage: CGImage
    public let sourceTypeIdentifier: String?

    public var dimensions: ImageDimensions {
        ImageDimensions(width: width, height: height)
    }

    public init(
        width: Int,
        height: Int,
        bytesPerRow: Int,
        rgbaBytes: Data,
        cgImage: CGImage,
        sourceTypeIdentifier: String? = nil
    ) {
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.rgbaBytes = rgbaBytes
        self.cgImage = cgImage
        self.sourceTypeIdentifier = sourceTypeIdentifier
    }
}

public enum OrientedImageCodecError: Error, Equatable, Sendable {
    case invalidImageData
    case renderFailed
    case encodingFailed
}

/// 負責把任意 EXIF 方向的圖片解碼成直立 RGBA8 sRGB 緩衝區，以及編碼直立上傳圖與無損 PNG。
public enum OrientedImageCodec {
    public static let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    public static let rgbaBitmapInfo = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    )

    /// 讀取圖片中繼資料的 EXIF 方向（1...8，預設為 1）。
    public static func orientation(of data: Data) -> CGImagePropertyOrientation {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return .up
        }
        return extractOrientation(from: properties)
    }

    /// 依 EXIF 方向解碼為直立 RGBA8 sRGB 緩衝區與對應 CGImage。
    public static func decodeUpright(from data: Data) throws -> UprightRGBAImage {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0 else {
            throw OrientedImageCodecError.invalidImageData
        }

        let sourceType = CGImageSourceGetType(source) as String?
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = properties.map(extractOrientation(from:)) ?? .up

        let decodeOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldAllowFloat: false
        ]
        guard let rawImage = CGImageSourceCreateImageAtIndex(source, 0, decodeOptions as CFDictionary) else {
            throw OrientedImageCodecError.invalidImageData
        }

        let rawWidth = rawImage.width
        let rawHeight = rawImage.height
        guard rawWidth > 0, rawHeight > 0 else {
            throw OrientedImageCodecError.invalidImageData
        }

        let swapsDimensions = (5...8).contains(orientation.rawValue)
        let uprightWidth = swapsDimensions ? rawHeight : rawWidth
        let uprightHeight = swapsDimensions ? rawWidth : rawHeight

        let buffer = try renderToRGBA8(
            rawImage,
            targetWidth: uprightWidth,
            targetHeight: uprightHeight,
            orientation: orientation,
            interpolationQuality: .none
        )

        return UprightRGBAImage(
            width: uprightWidth,
            height: uprightHeight,
            bytesPerRow: buffer.bytesPerRow,
            rgbaBytes: buffer.bytes,
            cgImage: buffer.cgImage,
            sourceTypeIdentifier: sourceType
        )
    }

    /// 把直立 CGImage 縮放成指定解析度的 RGBA8 sRGB 緩衝區。
    public static func resizeToRGBA8(
        _ uprightCGImage: CGImage,
        targetWidth: Int,
        targetHeight: Int
    ) throws -> UprightRGBAImage {
        guard targetWidth > 0, targetHeight > 0 else {
            throw OrientedImageCodecError.renderFailed
        }

        let sameSize = uprightCGImage.width == targetWidth && uprightCGImage.height == targetHeight
        let buffer = try renderToRGBA8(
            uprightCGImage,
            targetWidth: targetWidth,
            targetHeight: targetHeight,
            orientation: .up,
            interpolationQuality: sameSize ? .none : .high
        )

        return UprightRGBAImage(
            width: targetWidth,
            height: targetHeight,
            bytesPerRow: buffer.bytesPerRow,
            rgbaBytes: buffer.bytes,
            cgImage: buffer.cgImage
        )
    }

    /// 把 RGBA8 sRGB 緩衝區建立成 CGImage。
    public static func makeCGImage(from rgbaBytes: Data, width: Int, height: Int) throws -> CGImage {
        let bytesPerRow = width * 4
        guard width > 0, height > 0, rgbaBytes.count == bytesPerRow * height,
              let provider = CGDataProvider(data: rgbaBytes as CFData),
              let cgImage = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: bytesPerRow,
                  space: srgbColorSpace,
                  bitmapInfo: rgbaBitmapInfo,
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else {
            throw OrientedImageCodecError.renderFailed
        }
        return cgImage
    }

    /// 編碼為直立上傳圖（orientation = 1），供送往遠端模型。
    public static func encodeUprightUploadImage(
        _ upright: UprightRGBAImage
    ) throws -> (data: Data, mimeType: String) {
        if upright.sourceTypeIdentifier == UTType.png.identifier {
            let png = try encodeLosslessPNG(cgImage: upright.cgImage)
            return (png, "image/png")
        }
        let jpeg = try encodeJPEG(cgImage: upright.cgImage, quality: 0.92)
        return (jpeg, "image/jpeg")
    }

    /// 輸出無損 PNG（orientation = 1）。
    public static func encodeLosslessPNG(rgbaBytes: Data, width: Int, height: Int) throws -> Data {
        let cgImage = try makeCGImage(from: rgbaBytes, width: width, height: height)
        return try encodeLosslessPNG(cgImage: cgImage)
    }

    public static func encodeLosslessPNG(cgImage: CGImage) throws -> Data {
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw OrientedImageCodecError.encodingFailed
        }
        let properties: [CFString: Any] = [
            kCGImagePropertyOrientation: 1
        ]
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw OrientedImageCodecError.encodingFailed
        }
        return mutableData as Data
    }

    private static func encodeJPEG(cgImage: CGImage, quality: CGFloat) throws -> Data {
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw OrientedImageCodecError.encodingFailed
        }
        let properties: [CFString: Any] = [
            kCGImagePropertyOrientation: 1,
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw OrientedImageCodecError.encodingFailed
        }
        return mutableData as Data
    }

    private static func renderToRGBA8(
        _ image: CGImage,
        targetWidth: Int,
        targetHeight: Int,
        orientation: CGImagePropertyOrientation,
        interpolationQuality: CGInterpolationQuality
    ) throws -> (bytes: Data, bytesPerRow: Int, cgImage: CGImage) {
        let bytesPerRow = targetWidth * 4
        var bytes = Data(count: bytesPerRow * targetHeight)
        let rawWidth = CGFloat(image.width)
        let rawHeight = CGFloat(image.height)

        let rendered: Bool = bytes.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: targetWidth,
                      height: targetHeight,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: srgbColorSpace,
                      bitmapInfo: rgbaBitmapInfo.rawValue
                  ) else {
                return false
            }

            context.interpolationQuality = interpolationQuality
            context.setBlendMode(.copy)
            applyOrientationTransform(
                orientation,
                rawWidth: rawWidth,
                rawHeight: rawHeight,
                in: context
            )
            context.draw(image, in: CGRect(x: 0, y: 0, width: rawWidth, height: rawHeight))
            return true
        }

        guard rendered else {
            throw OrientedImageCodecError.renderFailed
        }

        let cgImage = try makeCGImage(from: bytes, width: targetWidth, height: heightOrZero(targetHeight))
        return (bytes, bytesPerRow, cgImage)
    }

    private static func heightOrZero(_ value: Int) -> Int {
        max(0, value)
    }

    private static func extractOrientation(from properties: [CFString: Any]) -> CGImagePropertyOrientation {
        if let raw = properties[kCGImagePropertyOrientation] as? UInt32,
           let parsed = CGImagePropertyOrientation(rawValue: raw) {
            return parsed
        }
        if let rawInt = properties[kCGImagePropertyOrientation] as? Int,
           let rawUInt = UInt32(exactly: rawInt),
           let parsed = CGImagePropertyOrientation(rawValue: rawUInt) {
            return parsed
        }
        if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            if let raw = tiff[kCGImagePropertyTIFFOrientation] as? UInt32,
               let parsed = CGImagePropertyOrientation(rawValue: raw) {
                return parsed
            }
            if let rawInt = tiff[kCGImagePropertyTIFFOrientation] as? Int,
               let rawUInt = UInt32(exactly: rawInt),
               let parsed = CGImagePropertyOrientation(rawValue: rawUInt) {
                return parsed
            }
        }
        return .up
    }

    private static func applyOrientationTransform(
        _ orientation: CGImagePropertyOrientation,
        rawWidth: CGFloat,
        rawHeight: CGFloat,
        in context: CGContext
    ) {
        switch orientation {
        case .up:
            break
        case .upMirrored:
            context.translateBy(x: rawWidth, y: 0)
            context.scaleBy(x: -1, y: 1)
        case .down:
            context.translateBy(x: rawWidth, y: rawHeight)
            context.rotate(by: .pi)
        case .downMirrored:
            context.translateBy(x: 0, y: rawHeight)
            context.scaleBy(x: 1, y: -1)
        case .leftMirrored:
            context.translateBy(x: rawHeight, y: rawWidth)
            context.rotate(by: -.pi / 2)
            context.scaleBy(x: 1, y: -1)
        case .right:
            context.translateBy(x: 0, y: rawWidth)
            context.rotate(by: -.pi / 2)
        case .rightMirrored:
            context.rotate(by: .pi / 2)
            context.scaleBy(x: 1, y: -1)
        case .left:
            context.translateBy(x: rawHeight, y: 0)
            context.rotate(by: .pi / 2)
        @unknown default:
            break
        }
    }
}
