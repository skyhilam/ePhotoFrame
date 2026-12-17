import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 已處理 EXIF 方向（包含鏡像方向 2/4/5/7）並正規化為 RGBA8 sRGB（byteOrder32Big + premultipliedLast）的直立影像緩衝區。
/// 此 8-bit sRGB 緩衝區專供本機主體偵測、模型上傳與背景比較；若經 `decodeUpright` 解碼，亦會選擇性保留原始 CGImage 與 EXIF 方向，供後續高保真合成重新渲染。
public struct UprightRGBAImage: Sendable {
    public let width: Int
    public let height: Int
    public let bytesPerRow: Int
    public let rgbaBytes: Data
    public let cgImage: CGImage
    public let sourceTypeIdentifier: String?
    public let rawSourceImage: CGImage?
    public let rawSourceOrientation: CGImagePropertyOrientation?

    public var dimensions: ImageDimensions {
        ImageDimensions(width: width, height: height)
    }

    public init(
        width: Int,
        height: Int,
        bytesPerRow: Int,
        rgbaBytes: Data,
        cgImage: CGImage,
        sourceTypeIdentifier: String? = nil,
        rawSourceImage: CGImage? = nil,
        rawSourceOrientation: CGImagePropertyOrientation? = nil
    ) {
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.rgbaBytes = rgbaBytes
        self.cgImage = cgImage
        self.sourceTypeIdentifier = sourceTypeIdentifier
        self.rawSourceImage = rawSourceImage
        self.rawSourceOrientation = rawSourceOrientation
    }
}

/// 高保真緩衝區（全圖或局部區域）的尺寸與像素格式描述，供無 `CGImage` 持有之原地合成與 PNG 編碼使用。
struct PreservedImageFormat: Sendable {
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let bytesPerPixel: Int
    let bitsPerComponent: Int
    let colorSpace: CGColorSpace
    let bitmapInfo: CGBitmapInfo
}

/// 保留來源 RGB 色彩空間與位深（8-bit 或 16-bit）的直立影像緩衝區，供頭面保護無損合成與 PNG 輸出使用。
public struct UprightPreservedImage: Sendable {
    public let width: Int
    public let height: Int
    public let bytesPerRow: Int
    public let bytesPerPixel: Int
    public let bitsPerComponent: Int
    public let colorSpace: CGColorSpace
    public let bitmapInfo: CGBitmapInfo
    public let bytes: Data
    public let cgImage: CGImage

    public var dimensions: ImageDimensions {
        ImageDimensions(width: width, height: height)
    }

    var format: PreservedImageFormat {
        PreservedImageFormat(
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            bytesPerPixel: bytesPerPixel,
            bitsPerComponent: bitsPerComponent,
            colorSpace: colorSpace,
            bitmapInfo: bitmapInfo
        )
    }

    public init(
        width: Int,
        height: Int,
        bytesPerRow: Int,
        bytesPerPixel: Int,
        bitsPerComponent: Int,
        colorSpace: CGColorSpace,
        bitmapInfo: CGBitmapInfo,
        bytes: Data,
        cgImage: CGImage
    ) {
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.bytesPerPixel = bytesPerPixel
        self.bitsPerComponent = bitsPerComponent
        self.colorSpace = colorSpace
        self.bitmapInfo = bitmapInfo
        self.bytes = bytes
        self.cgImage = cgImage
    }
}

public enum OrientedImageCodecError: Error, Equatable, Sendable {
    case invalidImageData
    case renderFailed
    case encodingFailed
}

/// 負責處理任意 EXIF 方向的圖片解碼、8-bit sRGB 偵測／上傳／比較緩衝區生成、高保真色彩空間與位深渲染，以及無損 PNG 編碼。
public enum OrientedImageCodec {
    /// 直立影像座標系下的整數像素矩形（由上而下、`maxX` 與 `maxY` 為開區間上限）。
    public struct PixelRect: Equatable, Sendable {
        public let minX: Int
        public let minY: Int
        public let maxX: Int
        public let maxY: Int

        public init(minX: Int, minY: Int, maxX: Int, maxY: Int) {
            self.minX = minX
            self.minY = minY
            self.maxX = maxX
            self.maxY = maxY
        }

        public var width: Int { max(0, maxX - minX) }
        public var height: Int { max(0, maxY - minY) }

        public func contains(x: Int, y: Int) -> Bool {
            x >= minX && x < maxX && y >= minY && y < maxY
        }
    }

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

    /// 依 EXIF 方向解碼為直立 8-bit RGBA sRGB 緩衝區（供偵測、上傳與比較使用），並保存原始解碼影像與方向供高保真重新渲染。
    public static func decodeUpright(from data: Data) throws -> UprightRGBAImage {
        let (rawImage, orientation, sourceType) = try decodeRawImage(from: data)

        let swapsDimensions = (5...8).contains(orientation.rawValue)
        let uprightWidth = swapsDimensions ? rawImage.height : rawImage.width
        let uprightHeight = swapsDimensions ? rawImage.width : rawImage.height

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
            sourceTypeIdentifier: sourceType,
            rawSourceImage: rawImage,
            rawSourceOrientation: orientation
        )
    }

    /// 把直立 CGImage 縮放成指定解析度的 8-bit RGBA sRGB 緩衝區（供偵測與比較使用）。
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

    /// 依原相色彩空間與位深將 `UprightRGBAImage`（優先採用原始解碼影像與方向）重新渲染為直立高保真緩衝區。
    public static func renderUprightPreservingColor(
        _ upright: UprightRGBAImage
    ) throws -> UprightPreservedImage {
        let sourceImage = upright.rawSourceImage ?? upright.cgImage
        let sourceOrientation = upright.rawSourceImage != nil ? (upright.rawSourceOrientation ?? .up) : .up
        return try renderUprightPreservingColor(sourceImage, orientation: sourceOrientation)
    }

    /// 從原始檔案資料解碼並依來源 RGB 色彩空間與位深渲染為直立高保真緩衝區。
    public static func renderUprightPreservingColor(from data: Data) throws -> UprightPreservedImage {
        let (rawImage, orientation, _) = try decodeRawImage(from: data)
        return try renderUprightPreservingColor(rawImage, orientation: orientation)
    }

    /// 保留來源 RGB 色彩空間（不支援時退回 sRGB）、位深（> 8 位用 16-bit byteOrder16Little，否則 8-bit byteOrder32Big）及無 alpha 時採用 noneSkipLast 渲染為直立緩衝區。
    public static func renderUprightPreservingColor(
        _ rawImage: CGImage,
        orientation: CGImagePropertyOrientation = .up
    ) throws -> UprightPreservedImage {
        let spec = try resolvePreservedSpec(for: rawImage, orientation: orientation)
        return try render(
            rawImage,
            orientation: orientation,
            targetWidth: spec.width,
            targetHeight: spec.height,
            colorSpace: spec.colorSpace,
            bitsPerComponent: spec.bitsPerComponent,
            bytesPerPixel: spec.bytesPerPixel,
            bitmapInfo: spec.bitmapInfo
        )
    }

    /// 取得來源 CGImage 在直立方向下對應的高保真像素格式描述（不配置像素緩衝區）。
    static func resolvePreservedFormat(
        for rawImage: CGImage,
        orientation: CGImagePropertyOrientation = .up
    ) throws -> PreservedImageFormat {
        let spec = try resolvePreservedSpec(for: rawImage, orientation: orientation)
        let (bytesPerRow, overflow) = spec.width.multipliedReportingOverflow(by: spec.bytesPerPixel)
        guard !overflow else {
            throw OrientedImageCodecError.renderFailed
        }
        return PreservedImageFormat(
            width: spec.width,
            height: spec.height,
            bytesPerRow: bytesPerRow,
            bytesPerPixel: spec.bytesPerPixel,
            bitsPerComponent: spec.bitsPerComponent,
            colorSpace: spec.colorSpace,
            bitmapInfo: spec.bitmapInfo
        )
    }

    /// 依指定的直立高保真格式渲染任意 CGImage（不建立 CGImage，確保 Data 唯一持有可供原地合成）。
    static func renderUprightBuffer(
        _ image: CGImage,
        orientation: CGImagePropertyOrientation = .up,
        matching format: PreservedImageFormat
    ) throws -> Data {
        let swapsDimensions = (5...8).contains(orientation.rawValue)
        let uprightSourceWidth = swapsDimensions ? image.height : image.width
        let uprightSourceHeight = swapsDimensions ? image.width : image.height
        let sameSize = uprightSourceWidth == format.width && uprightSourceHeight == format.height
        let interpolationQuality: CGInterpolationQuality = sameSize ? .none : .high

        return try renderRawBuffer(
            image,
            orientation: orientation,
            targetWidth: format.width,
            targetHeight: format.height,
            region: nil,
            colorSpace: format.colorSpace,
            bitsPerComponent: format.bitsPerComponent,
            bytesPerPixel: format.bytesPerPixel,
            bitmapInfo: format.bitmapInfo,
            interpolationQuality: interpolationQuality
        ).bytes
    }

    /// 保留來源 RGB 色彩空間與位深將原始 CGImage 渲染為直立位元組緩衝區（不建立 CGImage，確保 Data 唯一持有可供原地合成）。
    static func renderUprightBufferPreservingColor(
        _ rawImage: CGImage,
        orientation: CGImagePropertyOrientation = .up
    ) throws -> (bytes: Data, format: PreservedImageFormat) {
        let spec = try resolvePreservedSpec(for: rawImage, orientation: orientation)
        return try renderRawBuffer(
            rawImage,
            orientation: orientation,
            targetWidth: spec.width,
            targetHeight: spec.height,
            region: nil,
            colorSpace: spec.colorSpace,
            bitsPerComponent: spec.bitsPerComponent,
            bytesPerPixel: spec.bytesPerPixel,
            bitmapInfo: spec.bitmapInfo,
            interpolationQuality: .none
        )
    }

    /// 僅將來源 CGImage 經縮放與 EXIF 方向變換後的指定直立區域（top-down `PixelRect`）渲染至 `region.width × region.height` 緩衝區，不建立 CGImage。
    static func renderRegion(
        _ image: CGImage,
        orientation: CGImagePropertyOrientation = .up,
        targetWidth: Int,
        targetHeight: Int,
        region: PixelRect,
        format: PreservedImageFormat
    ) throws -> (bytes: Data, format: PreservedImageFormat) {
        let swapsDimensions = (5...8).contains(orientation.rawValue)
        let uprightSourceWidth = swapsDimensions ? image.height : image.width
        let uprightSourceHeight = swapsDimensions ? image.width : image.height
        let sameSize = uprightSourceWidth == targetWidth && uprightSourceHeight == targetHeight
        let interpolationQuality: CGInterpolationQuality = sameSize ? .none : .high

        return try renderRawBuffer(
            image,
            orientation: orientation,
            targetWidth: targetWidth,
            targetHeight: targetHeight,
            region: region,
            colorSpace: format.colorSpace,
            bitsPerComponent: format.bitsPerComponent,
            bytesPerPixel: format.bytesPerPixel,
            bitmapInfo: format.bitmapInfo,
            interpolationQuality: interpolationQuality
        )
    }

    /// 把任意 CGImage（可帶來源 EXIF 方向）渲染成指定尺寸與格式的高保真直立緩衝區；同尺寸用 `.none`，否則用 `.high`。
    public static func render(
        _ image: CGImage,
        orientation: CGImagePropertyOrientation = .up,
        targetWidth: Int,
        targetHeight: Int,
        colorSpace: CGColorSpace,
        bitsPerComponent: Int,
        bytesPerPixel: Int,
        bitmapInfo: CGBitmapInfo
    ) throws -> UprightPreservedImage {
        let swapsDimensions = (5...8).contains(orientation.rawValue)
        let uprightSourceWidth = swapsDimensions ? image.height : image.width
        let uprightSourceHeight = swapsDimensions ? image.width : image.height
        let sameSize = uprightSourceWidth == targetWidth && uprightSourceHeight == targetHeight
        let interpolationQuality: CGInterpolationQuality = sameSize ? .none : .high

        let rendered = try renderBuffer(
            image,
            targetWidth: targetWidth,
            targetHeight: targetHeight,
            orientation: orientation,
            colorSpace: colorSpace,
            bitsPerComponent: bitsPerComponent,
            bytesPerPixel: bytesPerPixel,
            bitmapInfo: bitmapInfo,
            interpolationQuality: interpolationQuality
        )

        return UprightPreservedImage(
            width: targetWidth,
            height: targetHeight,
            bytesPerRow: rendered.bytesPerRow,
            bytesPerPixel: bytesPerPixel,
            bitsPerComponent: bitsPerComponent,
            colorSpace: colorSpace,
            bitmapInfo: bitmapInfo,
            bytes: rendered.bytes,
            cgImage: rendered.cgImage
        )
    }

    /// 把任意 CGImage（可帶來源 EXIF 方向）渲染成與參考高保真緩衝區相同色彩空間、位深、格式與解析度。
    public static func render(
        _ image: CGImage,
        orientation: CGImagePropertyOrientation = .up,
        matching template: UprightPreservedImage
    ) throws -> UprightPreservedImage {
        try render(
            image,
            orientation: orientation,
            targetWidth: template.width,
            targetHeight: template.height,
            colorSpace: template.colorSpace,
            bitsPerComponent: template.bitsPerComponent,
            bytesPerPixel: template.bytesPerPixel,
            bitmapInfo: template.bitmapInfo
        )
    }

    /// 把 8-bit RGBA sRGB 緩衝區建立成 CGImage。
    public static func makeCGImage(from rgbaBytes: Data, width: Int, height: Int) throws -> CGImage {
        guard width > 0, height > 0 else {
            throw OrientedImageCodecError.renderFailed
        }
        let bytesPerRow = width * 4
        guard rgbaBytes.count == bytesPerRow * height else {
            throw OrientedImageCodecError.renderFailed
        }
        return try makeCGImage(
            from: rgbaBytes,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            bitsPerComponent: 8,
            bytesPerPixel: 4,
            colorSpace: srgbColorSpace,
            bitmapInfo: rgbaBitmapInfo
        )
    }

    /// 把指定色彩空間、位深與像素格式的緩衝區建立成 CGImage。
    public static func makeCGImage(
        from bytes: Data,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        bitsPerComponent: Int,
        bytesPerPixel: Int,
        colorSpace: CGColorSpace,
        bitmapInfo: CGBitmapInfo
    ) throws -> CGImage {
        guard width > 0,
              height > 0,
              (bitsPerComponent == 8 || bitsPerComponent == 16),
              bytesPerPixel > 0,
              bytesPerPixel * 8 >= bitsPerComponent * 4,
              bytesPerRow >= width * bytesPerPixel,
              bytes.count >= bytesPerRow * height,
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

    /// 編碼為直立 8-bit sRGB 上傳圖（orientation = 1），供送往遠端模型。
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

    /// 輸出 8-bit sRGB 無損 PNG（orientation = 1）。
    public static func encodeLosslessPNG(rgbaBytes: Data, width: Int, height: Int) throws -> Data {
        let cgImage = try makeCGImage(from: rgbaBytes, width: width, height: height)
        return try encodeLosslessPNG(cgImage: cgImage)
    }

    /// 由高保真直立緩衝區與合成位元組輸出無損 PNG（orientation = 1），保留色彩空間並由 ImageIO 嵌入 ICC profile。
    public static func encodeLosslessPNG(
        bytes: Data,
        matching format: UprightPreservedImage
    ) throws -> Data {
        try encodeLosslessPNG(
            bytes: bytes,
            width: format.width,
            height: format.height,
            bytesPerRow: format.bytesPerRow,
            bitsPerComponent: format.bitsPerComponent,
            bytesPerPixel: format.bytesPerPixel,
            colorSpace: format.colorSpace,
            bitmapInfo: format.bitmapInfo
        )
    }

    /// 由無 `CGImage` 持有的高保真緩衝區與格式描述輸出無損 PNG（orientation = 1），保留色彩空間並由 ImageIO 嵌入 ICC profile。
    static func encodeLosslessPNG(
        bytes: Data,
        matching format: PreservedImageFormat
    ) throws -> Data {
        try encodeLosslessPNG(
            bytes: bytes,
            width: format.width,
            height: format.height,
            bytesPerRow: format.bytesPerRow,
            bitsPerComponent: format.bitsPerComponent,
            bytesPerPixel: format.bytesPerPixel,
            colorSpace: format.colorSpace,
            bitmapInfo: format.bitmapInfo
        )
    }

    /// 由高保真緩衝區本身輸出無損 PNG（orientation = 1），保留色彩空間並由 ImageIO 嵌入 ICC profile。
    public static func encodeLosslessPNG(_ image: UprightPreservedImage) throws -> Data {
        try encodeLosslessPNG(bytes: image.bytes, matching: image)
    }

    /// 由指定色彩空間、位深與格式的緩衝區輸出無損 PNG（orientation = 1），保留 ICC profile。
    public static func encodeLosslessPNG(
        bytes: Data,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        bitsPerComponent: Int,
        bytesPerPixel: Int,
        colorSpace: CGColorSpace,
        bitmapInfo: CGBitmapInfo
    ) throws -> Data {
        let cgImage = try makeCGImage(
            from: bytes,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            bitsPerComponent: bitsPerComponent,
            bytesPerPixel: bytesPerPixel,
            colorSpace: colorSpace,
            bitmapInfo: bitmapInfo
        )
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

    /// 解析原始影像資料的未旋轉 CGImage、EXIF 方向與格式識別碼（不預先轉為 8-bit 緩衝區）。
    static func decodeRawSource(
        from data: Data
    ) throws -> (rawImage: CGImage, orientation: CGImagePropertyOrientation, sourceType: String?) {
        try decodeRawImage(from: data)
    }

    private static func decodeRawImage(
        from data: Data
    ) throws -> (rawImage: CGImage, orientation: CGImagePropertyOrientation, sourceType: String?) {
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
        guard let rawImage = CGImageSourceCreateImageAtIndex(source, 0, decodeOptions as CFDictionary),
              rawImage.width > 0,
              rawImage.height > 0 else {
            throw OrientedImageCodecError.invalidImageData
        }

        return (rawImage, orientation, sourceType)
    }

    private static func resolvePreservedColorSpace(
        for source: CGImage,
        bitsPerComponent: Int,
        bytesPerPixel: Int,
        bitmapInfo: CGBitmapInfo
    ) -> CGColorSpace {
        guard let candidate = source.colorSpace, candidate.model == .rgb else {
            return srgbColorSpace
        }
        var probe = [UInt8](repeating: 0, count: bytesPerPixel)
        let supported = probe.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            return CGContext(
                data: base,
                width: 1,
                height: 1,
                bitsPerComponent: bitsPerComponent,
                bytesPerRow: bytesPerPixel,
                space: candidate,
                bitmapInfo: bitmapInfo.rawValue
            ) != nil
        }
        return supported ? candidate : srgbColorSpace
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
        try renderBuffer(
            image,
            targetWidth: targetWidth,
            targetHeight: targetHeight,
            orientation: orientation,
            colorSpace: srgbColorSpace,
            bitsPerComponent: 8,
            bytesPerPixel: 4,
            bitmapInfo: rgbaBitmapInfo,
            interpolationQuality: interpolationQuality
        )
    }

    private static func resolvePreservedSpec(
        for rawImage: CGImage,
        orientation: CGImagePropertyOrientation
    ) throws -> (
        width: Int,
        height: Int,
        bitsPerComponent: Int,
        bytesPerPixel: Int,
        colorSpace: CGColorSpace,
        bitmapInfo: CGBitmapInfo
    ) {
        guard rawImage.width > 0, rawImage.height > 0 else {
            throw OrientedImageCodecError.renderFailed
        }

        let bitsPerComponent = rawImage.bitsPerComponent > 8 ? 16 : 8
        let bytesPerPixel = bitsPerComponent == 16 ? 8 : 4
        let alphaInfo: CGImageAlphaInfo
        switch rawImage.alphaInfo {
        case .none, .noneSkipLast, .noneSkipFirst:
            alphaInfo = .noneSkipLast
        case .premultipliedLast, .premultipliedFirst, .last, .first, .alphaOnly:
            alphaInfo = .premultipliedLast
        @unknown default:
            alphaInfo = .premultipliedLast
        }
        let byteOrder: CGBitmapInfo = bitsPerComponent == 16 ? .byteOrder16Little : .byteOrder32Big
        let bitmapInfo = CGBitmapInfo(rawValue: alphaInfo.rawValue | byteOrder.rawValue)
        let colorSpace = resolvePreservedColorSpace(
            for: rawImage,
            bitsPerComponent: bitsPerComponent,
            bytesPerPixel: bytesPerPixel,
            bitmapInfo: bitmapInfo
        )

        let swapsDimensions = (5...8).contains(orientation.rawValue)
        let uprightWidth = swapsDimensions ? rawImage.height : rawImage.width
        let uprightHeight = swapsDimensions ? rawImage.width : rawImage.height

        return (uprightWidth, uprightHeight, bitsPerComponent, bytesPerPixel, colorSpace, bitmapInfo)
    }

    private static func renderRawBuffer(
        _ image: CGImage,
        orientation: CGImagePropertyOrientation,
        targetWidth: Int,
        targetHeight: Int,
        region: PixelRect?,
        colorSpace: CGColorSpace,
        bitsPerComponent: Int,
        bytesPerPixel: Int,
        bitmapInfo: CGBitmapInfo,
        interpolationQuality: CGInterpolationQuality
    ) throws -> (bytes: Data, format: PreservedImageFormat) {
        let minBytesPerPixel = bitsPerComponent == 16 ? 8 : 4
        guard image.width > 0,
              image.height > 0,
              targetWidth > 0,
              targetHeight > 0,
              (bitsPerComponent == 8 || bitsPerComponent == 16),
              bytesPerPixel >= minBytesPerPixel else {
            throw OrientedImageCodecError.renderFailed
        }

        let outWidth: Int
        let outHeight: Int
        if let region {
            guard region.minX >= 0,
                  region.minY >= 0,
                  region.maxX <= targetWidth,
                  region.maxY <= targetHeight,
                  region.width > 0,
                  region.height > 0 else {
                throw OrientedImageCodecError.renderFailed
            }
            outWidth = region.width
            outHeight = region.height
        } else {
            outWidth = targetWidth
            outHeight = targetHeight
        }

        let (bytesPerRow, rowOverflow) = outWidth.multipliedReportingOverflow(by: bytesPerPixel)
        guard !rowOverflow else {
            throw OrientedImageCodecError.renderFailed
        }
        let (byteCount, countOverflow) = bytesPerRow.multipliedReportingOverflow(by: outHeight)
        guard !countOverflow else {
            throw OrientedImageCodecError.renderFailed
        }

        var bytes = Data(count: byteCount)
        let rawWidth = CGFloat(image.width)
        let rawHeight = CGFloat(image.height)
        let swapsDimensions = (5...8).contains(orientation.rawValue)
        let uprightSourceWidth = swapsDimensions ? image.height : image.width
        let uprightSourceHeight = swapsDimensions ? image.width : image.height

        let rendered: Bool = bytes.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: outWidth,
                      height: outHeight,
                      bitsPerComponent: bitsPerComponent,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo.rawValue
                  ) else {
                return false
            }

            context.interpolationQuality = interpolationQuality
            context.setBlendMode(.copy)
            if let region {
                // PixelRect 為由上而下的像素座標，而 CGContext 原點在左下角，先平移再套用縮放與 EXIF 變換。
                context.translateBy(x: -CGFloat(region.minX), y: -CGFloat(targetHeight - region.maxY))
            }
            if targetWidth != uprightSourceWidth || targetHeight != uprightSourceHeight {
                context.scaleBy(
                    x: CGFloat(targetWidth) / CGFloat(uprightSourceWidth),
                    y: CGFloat(targetHeight) / CGFloat(uprightSourceHeight)
                )
            }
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

        let format = PreservedImageFormat(
            width: outWidth,
            height: outHeight,
            bytesPerRow: bytesPerRow,
            bytesPerPixel: bytesPerPixel,
            bitsPerComponent: bitsPerComponent,
            colorSpace: colorSpace,
            bitmapInfo: bitmapInfo
        )
        return (bytes, format)
    }

    private static func renderBuffer(
        _ image: CGImage,
        targetWidth: Int,
        targetHeight: Int,
        orientation: CGImagePropertyOrientation,
        colorSpace: CGColorSpace,
        bitsPerComponent: Int,
        bytesPerPixel: Int,
        bitmapInfo: CGBitmapInfo,
        interpolationQuality: CGInterpolationQuality
    ) throws -> (bytes: Data, bytesPerRow: Int, cgImage: CGImage) {
        let rendered = try renderRawBuffer(
            image,
            orientation: orientation,
            targetWidth: targetWidth,
            targetHeight: targetHeight,
            region: nil,
            colorSpace: colorSpace,
            bitsPerComponent: bitsPerComponent,
            bytesPerPixel: bytesPerPixel,
            bitmapInfo: bitmapInfo,
            interpolationQuality: interpolationQuality
        )

        let cgImage = try makeCGImage(
            from: rendered.bytes,
            width: targetWidth,
            height: targetHeight,
            bytesPerRow: rendered.format.bytesPerRow,
            bitsPerComponent: bitsPerComponent,
            bytesPerPixel: bytesPerPixel,
            colorSpace: colorSpace,
            bitmapInfo: bitmapInfo
        )
        return (rendered.bytes, rendered.format.bytesPerRow, cgImage)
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
