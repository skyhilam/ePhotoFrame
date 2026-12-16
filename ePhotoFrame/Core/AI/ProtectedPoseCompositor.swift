import CoreGraphics
import Foundation
import ImageIO

/// 驗證遠端回圖的畫幅、人臉對齊（包含防止臉框下沿進入可修身體區）與背景穩定性，並於保留原相 RGB 色彩空間與位深（8-bit 或 16-bit）的直立緩衝區作頭面保護合成並輸出無損 PNG（若原相未攜帶原始 CGImage，則退回 8-bit sRGB 合成路徑）。
///
/// 像素保真保證範圍：
/// - 不透明原相（none / noneSkip*）的受保護頭面與背景像素，與「原相以同一色彩空間及位深解碼」的數值逐位元組相同。
/// - 含透明度的原相（hasAlpha）因 CoreGraphics 僅支援 premultiplied alpha 格式渲染，經 premultiply 與反 premultiply 往返後在半透明像素可能有 ±1 級量子化誤差。
public enum ProtectedPoseCompositor {
    public static let maxAspectRatioDifference: Double = 0.02
    public static let maxFaceCenterShift: Double = 0.05
    public static let minFaceSizeRatio: Double = 0.80
    public static let maxFaceSizeRatio: Double = 1.25
    public static let maxBackgroundMeanDifference: Double = 0.10
    public static let backgroundGridSize: Int = 48

    public struct PixelRect: Equatable, Sendable {
        public let minX: Int
        public let minY: Int
        public let maxX: Int
        public let maxY: Int

        public var width: Int { max(0, maxX - minX) }
        public var height: Int { max(0, maxY - minY) }

        public func contains(x: Int, y: Int) -> Bool {
            x >= minX && x < maxX && y >= minY && y < maxY
        }
    }

    public static func pixelRegions(
        from regions: PoseProtectionRegions,
        width: Int,
        height: Int
    ) -> (protected: PixelRect, editableBody: PixelRect) {
        let pMinX = clamp(Int(floor(regions.protectedBox.minX * CGFloat(width))), 0, width)
        let pMaxX = clamp(Int(ceil(regions.protectedBox.maxX * CGFloat(width))), pMinX, width)
        let pMinY = clamp(Int(floor((1.0 - regions.protectedBox.maxY) * CGFloat(height))), 0, height)
        let pMaxY = clamp(Int(ceil((1.0 - regions.protectedBox.minY) * CGFloat(height))), pMinY, height)
        let protectedRect = PixelRect(minX: pMinX, minY: pMinY, maxX: pMaxX, maxY: pMaxY)

        let bMinX = clamp(Int(floor(regions.editableBodyBox.minX * CGFloat(width))), 0, width)
        let bMaxX = clamp(Int(ceil(regions.editableBodyBox.maxX * CGFloat(width))), bMinX, width)
        // 可修身體區上緣嚴格接續保護區下緣，確保兩者不重疊且不留縫隙。
        let bMinY = protectedRect.maxY
        let bMaxY = clamp(Int(ceil((1.0 - regions.editableBodyBox.minY) * CGFloat(height))), bMinY, height)
        let bodyRect = PixelRect(minX: bMinX, minY: bMinY, maxX: bMaxX, maxY: bMaxY)

        return (protectedRect, bodyRect)
    }

    public static func verifyAndComposite(
        originalUpright: UprightRGBAImage,
        originalRegions: PoseProtectionRegions,
        returnedImageData: Data,
        subjectDetector: any PoseSubjectDetecting
    ) async throws -> Data {
        let preparedReturned: (
            decodedReturned: UprightRGBAImage,
            rawReturnedImage: CGImage,
            rawReturnedOrientation: CGImagePropertyOrientation
        ) = try await Task.detached(priority: .userInitiated) {
            let returned: UprightRGBAImage
            do {
                returned = try OrientedImageCodec.decodeUpright(from: returnedImageData)
            } catch {
                throw AIError.unsafeResult(reason: "無法讀取模型回傳的圖片")
            }

            let origAspect = Double(originalUpright.width) / Double(max(1, originalUpright.height))
            let retAspect = Double(returned.width) / Double(max(1, returned.height))
            let aspectDiff = abs(retAspect - origAspect) / max(origAspect, 1e-9)
            guard aspectDiff <= maxAspectRatioDifference else {
                throw AIError.unsafeResult(reason: "回圖畫幅比例與原相差異過大")
            }

            let resized8Bit: UprightRGBAImage
            do {
                resized8Bit = try OrientedImageCodec.resizeToRGBA8(
                    returned.cgImage,
                    targetWidth: originalUpright.width,
                    targetHeight: originalUpright.height
                )
            } catch {
                throw AIError.unsafeResult(reason: "無法調整回圖至原相解析度")
            }

            return (
                decodedReturned: resized8Bit,
                rawReturnedImage: returned.rawSourceImage ?? returned.cgImage,
                rawReturnedOrientation: returned.rawSourceOrientation ?? .up
            )
        }.value

        let secondDetection: PoseSubjectDetection
        do {
            secondDetection = try await subjectDetector.detectSubjects(in: preparedReturned.decodedReturned.cgImage)
        } catch {
            throw AIError.unsafeResult(reason: "無法確認回圖中的人物與臉部")
        }

        return try await Task.detached(priority: .userInitiated) {
            try validateSecondDetection(secondDetection, against: originalRegions)

            let (protectedPx, bodyPx) = pixelRegions(
                from: originalRegions,
                width: originalUpright.width,
                height: originalUpright.height
            )
            guard bodyPx.width > 0, bodyPx.height > 0 else {
                throw AIError.unsafeResult(reason: "可修身體範圍不足")
            }

            let backgroundDiff = computeDownsampledBackgroundDifference(
                original: originalUpright,
                returned: preparedReturned.decodedReturned,
                protectedRect: protectedPx,
                editableBodyRect: bodyPx
            )
            if let backgroundDiff, backgroundDiff > maxBackgroundMeanDifference {
                throw AIError.unsafeResult(reason: "回圖背景或構圖位置改變過大")
            }

            if let rawOriginal = originalUpright.rawSourceImage {
                let originalOrientation = originalUpright.rawSourceOrientation ?? .up
                let originalPreserved: UprightPreservedImage
                do {
                    originalPreserved = try OrientedImageCodec.renderUprightPreservingColor(
                        rawOriginal,
                        orientation: originalOrientation
                    )
                } catch {
                    throw AIError.unsafeResult(reason: "無法重建高保真原相緩衝區")
                }

                guard originalPreserved.width == originalUpright.width,
                      originalPreserved.height == originalUpright.height else {
                    throw AIError.unsafeResult(reason: "原相尺寸與高保真緩衝區不一致")
                }

                let returnedPreserved: UprightPreservedImage
                do {
                    returnedPreserved = try OrientedImageCodec.render(
                        preparedReturned.rawReturnedImage,
                        orientation: preparedReturned.rawReturnedOrientation,
                        matching: originalPreserved
                    )
                } catch {
                    throw AIError.unsafeResult(reason: "無法調整回圖至原相色彩空間與解析度")
                }

                let compositedBytes = compositePreserved(
                    original: originalPreserved,
                    returned: returnedPreserved,
                    editableBodyRect: bodyPx
                )

                do {
                    return try OrientedImageCodec.encodeLosslessPNG(
                        bytes: compositedBytes,
                        matching: originalPreserved
                    )
                } catch {
                    throw AIError.unsafeResult(reason: "無法編碼保護合成後的圖片")
                }
            } else {
                let compositedBytes = compositeRGBA8(
                    original: originalUpright,
                    returned: preparedReturned.decodedReturned,
                    editableBodyRect: bodyPx
                )

                do {
                    return try OrientedImageCodec.encodeLosslessPNG(
                        rgbaBytes: compositedBytes,
                        width: originalUpright.width,
                        height: originalUpright.height
                    )
                } catch {
                    throw AIError.unsafeResult(reason: "無法編碼保護合成後的圖片")
                }
            }
        }.value
    }

    private static func validateSecondDetection(
        _ detection: PoseSubjectDetection,
        against originalRegions: PoseProtectionRegions
    ) throws {
        let validHumans = detection.humans.filter {
            isFinitePositive($0.boundingBox) && $0.confidence >= PoseSubjectEligibility.minimumHumanConfidence
        }
        let validFaces = detection.faces.filter {
            isFinitePositive($0.boundingBox) && $0.confidence >= PoseSubjectEligibility.minimumHumanConfidence
        }

        if validHumans.count > 1 || validFaces.count > 1 {
            throw AIError.unsafeResult(reason: "回圖出現多於一位人物或人臉")
        }
        guard validHumans.count == 1, validFaces.count == 1,
              let humanObs = validHumans.first, let faceObs = validFaces.first else {
            throw AIError.unsafeResult(reason: "回圖未能安全辨識單一人物與臉部")
        }

        let unitRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        let humanBox = humanObs.boundingBox.intersection(unitRect)
        let faceBox = faceObs.boundingBox.intersection(unitRect)
        guard !humanBox.isNull, !faceBox.isNull,
              faceObs.confidence >= PoseSubjectEligibility.minimumFaceConfidence,
              faceBox.height >= PoseSubjectEligibility.minimumFaceHeightFraction,
              PoseSubjectEligibility.isFace(faceBox, inside: humanBox) else {
            throw AIError.unsafeResult(reason: "回圖臉部不明確或位置異常")
        }

        let origFace = originalRegions.faceBox
        let dx = abs(faceBox.midX - origFace.midX)
        let dy = abs(faceBox.midY - origFace.midY)
        let centerShift = hypot(dx, dy)
        let maxAxisX = max(0.025, origFace.width * 0.45)
        let maxAxisY = max(0.025, origFace.height * 0.45)
        guard centerShift <= maxFaceCenterShift, dx <= maxAxisX, dy <= maxAxisY else {
            throw AIError.unsafeResult(reason: "回圖臉部位置偏移過大")
        }

        let widthRatio = faceBox.width / max(origFace.width, 1e-6)
        let heightRatio = faceBox.height / max(origFace.height, 1e-6)
        guard (minFaceSizeRatio...maxFaceSizeRatio).contains(widthRatio),
              (minFaceSizeRatio...maxFaceSizeRatio).contains(heightRatio) else {
            throw AIError.unsafeResult(reason: "回圖臉部比例改變過大")
        }

        // 回圖臉框下沿不得落入身體可寫區（protectedBox 下緣即為可修身體區上緣），防止細臉下移或放大後下巴進入合成。
        guard faceBox.minY >= originalRegions.protectedBox.minY else {
            throw AIError.unsafeResult(reason: "回圖臉部下沿進入可修身體範圍")
        }
    }

    static func computeDownsampledBackgroundDifference(
        original: UprightRGBAImage,
        returned: UprightRGBAImage,
        protectedRect: PixelRect,
        editableBodyRect: PixelRect
    ) -> Double? {
        let width = original.width
        let height = original.height
        guard width == returned.width,
              height == returned.height,
              width > 0,
              height > 0,
              original.bytesPerRow >= width * 4,
              returned.bytesPerRow >= width * 4,
              original.rgbaBytes.count >= height * original.bytesPerRow,
              returned.rgbaBytes.count >= height * returned.bytesPerRow else {
            return 1.0
        }

        let gridCols = min(width, backgroundGridSize)
        let gridRows = min(height, backgroundGridSize)
        var totalCellDiff = 0.0
        var validCellCount = 0

        original.rgbaBytes.withUnsafeBytes { origRaw in
            returned.rgbaBytes.withUnsafeBytes { retRaw in
                guard let origPtr = origRaw.bindMemory(to: UInt8.self).baseAddress,
                      let retPtr = retRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return
                }

                for gy in 0..<gridRows {
                    let y0 = gy * height / gridRows
                    let y1 = max(y0 + 1, (gy + 1) * height / gridRows)
                    for gx in 0..<gridCols {
                        let x0 = gx * width / gridCols
                        let x1 = max(x0 + 1, (gx + 1) * width / gridCols)

                        var origR = 0
                        var origG = 0
                        var origB = 0
                        var retR = 0
                        var retG = 0
                        var retB = 0
                        var sampleCount = 0

                        for y in y0..<y1 {
                            let origRowBase = y * original.bytesPerRow
                            let retRowBase = y * returned.bytesPerRow
                            for x in x0..<x1 {
                                if protectedRect.contains(x: x, y: y) || editableBodyRect.contains(x: x, y: y) {
                                    continue
                                }
                                let origOffset = origRowBase + x * 4
                                let retOffset = retRowBase + x * 4
                                origR += Int(origPtr[origOffset])
                                origG += Int(origPtr[origOffset + 1])
                                origB += Int(origPtr[origOffset + 2])
                                retR += Int(retPtr[retOffset])
                                retG += Int(retPtr[retOffset + 1])
                                retB += Int(retPtr[retOffset + 2])
                                sampleCount += 1
                            }
                        }

                        guard sampleCount > 0 else { continue }
                        let countDouble = Double(sampleCount)
                        let diffR = abs(Double(origR) - Double(retR)) / countDouble
                        let diffG = abs(Double(origG) - Double(retG)) / countDouble
                        let diffB = abs(Double(origB) - Double(retB)) / countDouble
                        totalCellDiff += (diffR + diffG + diffB) / (3.0 * 255.0)
                        validCellCount += 1
                    }
                }
            }
        }

        guard validCellCount > 0 else { return nil }
        return totalCellDiff / Double(validCellCount)
    }

    static func compositePreserved(
        original: UprightPreservedImage,
        returned: UprightPreservedImage,
        editableBodyRect: PixelRect
    ) -> Data {
        guard original.width == returned.width,
              original.height == returned.height,
              original.bitsPerComponent == returned.bitsPerComponent else {
            return original.bytes
        }
        return compositeBytes(
            originalBytes: original.bytes,
            returnedBytes: returned.bytes,
            width: original.width,
            height: original.height,
            bitsPerComponent: original.bitsPerComponent,
            origBytesPerRow: original.bytesPerRow,
            origBytesPerPixel: original.bytesPerPixel,
            retBytesPerRow: returned.bytesPerRow,
            retBytesPerPixel: returned.bytesPerPixel,
            editableBodyRect: editableBodyRect
        )
    }

    static func compositeRGBA8(
        original: UprightRGBAImage,
        returned: UprightRGBAImage,
        editableBodyRect: PixelRect
    ) -> Data {
        guard original.width == returned.width,
              original.height == returned.height else {
            return original.rgbaBytes
        }
        return compositeBytes(
            originalBytes: original.rgbaBytes,
            returnedBytes: returned.rgbaBytes,
            width: original.width,
            height: original.height,
            bitsPerComponent: 8,
            origBytesPerRow: original.bytesPerRow,
            origBytesPerPixel: 4,
            retBytesPerRow: returned.bytesPerRow,
            retBytesPerPixel: 4,
            editableBodyRect: editableBodyRect
        )
    }

    private struct BodyFeatherMask {
        let topWeights: [Double]
        let bottomWeights: [Double]
        let leftWeights: [Double]
        let rightWeights: [Double]

        init(width: Int, height: Int, editableBodyRect: PixelRect) {
            let bodyWidth = editableBodyRect.width
            let bodyHeight = editableBodyRect.height
            let maxFeather = max(8, Int(round(Double(min(width, height)) * 0.03)))
            let featherTop = min(maxFeather, max(1, bodyHeight / 3))
            let featherBottom = (editableBodyRect.maxY < height) ? min(maxFeather, max(1, bodyHeight / 3)) : 0
            let featherSide = min(maxFeather, max(1, bodyWidth / 4))
            let featherLeft = (editableBodyRect.minX > 0) ? featherSide : 0
            let featherRight = (editableBodyRect.maxX < width) ? featherSide : 0

            self.topWeights = (0..<bodyHeight).map { dy in
                ProtectedPoseCompositor.smoothstepWeight(distance: dy, feather: featherTop)
            }
            self.bottomWeights = (0..<bodyHeight).map { dy in
                let dist = (bodyHeight - 1) - dy
                return featherBottom > 0
                    ? ProtectedPoseCompositor.smoothstepWeight(distance: dist, feather: featherBottom)
                    : 1.0
            }
            self.leftWeights = (0..<bodyWidth).map { dx in
                featherLeft > 0
                    ? ProtectedPoseCompositor.smoothstepWeight(distance: dx, feather: featherLeft)
                    : 1.0
            }
            self.rightWeights = (0..<bodyWidth).map { dx in
                let dist = (bodyWidth - 1) - dx
                return featherRight > 0
                    ? ProtectedPoseCompositor.smoothstepWeight(distance: dist, feather: featherRight)
                    : 1.0
            }
        }
    }

    private static func compositeBytes(
        originalBytes: Data,
        returnedBytes: Data,
        width: Int,
        height: Int,
        bitsPerComponent: Int,
        origBytesPerRow: Int,
        origBytesPerPixel: Int,
        retBytesPerRow: Int,
        retBytesPerPixel: Int,
        editableBodyRect: PixelRect
    ) -> Data {
        var output = originalBytes
        let bodyWidth = editableBodyRect.width
        let bodyHeight = editableBodyRect.height
        let minBytesPerPixel = bitsPerComponent == 16 ? 8 : 4
        guard width > 0,
              height > 0,
              bodyWidth > 0,
              bodyHeight > 0,
              (bitsPerComponent == 8 || bitsPerComponent == 16),
              origBytesPerPixel >= minBytesPerPixel,
              retBytesPerPixel >= minBytesPerPixel,
              origBytesPerRow >= width * origBytesPerPixel,
              retBytesPerRow >= width * retBytesPerPixel,
              originalBytes.count >= height * origBytesPerRow,
              returnedBytes.count >= height * retBytesPerRow else {
            return output
        }

        let mask = BodyFeatherMask(width: width, height: height, editableBodyRect: editableBodyRect)
        let is16Bit = bitsPerComponent == 16

        output.withUnsafeMutableBytes { outRaw in
            originalBytes.withUnsafeBytes { origRaw in
                returnedBytes.withUnsafeBytes { retRaw in
                    guard let outPtr = outRaw.bindMemory(to: UInt8.self).baseAddress,
                          let origPtr = origRaw.bindMemory(to: UInt8.self).baseAddress,
                          let retPtr = retRaw.bindMemory(to: UInt8.self).baseAddress else {
                        return
                    }

                    for dy in 0..<bodyHeight {
                        let wV = mask.topWeights[dy] * mask.bottomWeights[dy]
                        if wV <= 0.0 { continue }

                        let y = editableBodyRect.minY + dy
                        let origRowBase = y * origBytesPerRow
                        let retRowBase = y * retBytesPerRow

                        for dx in 0..<bodyWidth {
                            let w = wV * mask.leftWeights[dx] * mask.rightWeights[dx]
                            if w <= 0.0 { continue }

                            let x = editableBodyRect.minX + dx
                            let origOffset = origRowBase + x * origBytesPerPixel
                            let retOffset = retRowBase + x * retBytesPerPixel

                            if w >= 1.0 {
                                if is16Bit {
                                    for byteIdx in 0..<8 {
                                        outPtr[origOffset + byteIdx] = retPtr[retOffset + byteIdx]
                                    }
                                } else {
                                    for byteIdx in 0..<4 {
                                        outPtr[origOffset + byteIdx] = retPtr[retOffset + byteIdx]
                                    }
                                }
                            } else {
                                let invW = 1.0 - w
                                if is16Bit {
                                    for channel in 0..<4 {
                                        let byteIdx = channel * 2
                                        let origVal = UInt16(origPtr[origOffset + byteIdx])
                                            | (UInt16(origPtr[origOffset + byteIdx + 1]) << 8)
                                        let retVal = UInt16(retPtr[retOffset + byteIdx])
                                            | (UInt16(retPtr[retOffset + byteIdx + 1]) << 8)
                                        let blended = Int(round(Double(origVal) * invW + Double(retVal) * w))
                                        let clamped = UInt16(clamping: max(0, min(65535, blended)))
                                        outPtr[origOffset + byteIdx] = UInt8(clamped & 0xFF)
                                        outPtr[origOffset + byteIdx + 1] = UInt8(clamped >> 8)
                                    }
                                } else {
                                    for channel in 0..<4 {
                                        let blended = Int(round(
                                            Double(origPtr[origOffset + channel]) * invW
                                                + Double(retPtr[retOffset + channel]) * w
                                        ))
                                        outPtr[origOffset + channel] = UInt8(clamping: max(0, min(255, blended)))
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        return output
    }

    private static func smoothstepWeight(distance: Int, feather: Int) -> Double {
        guard feather > 0, distance < feather else { return 1.0 }
        guard distance > 0 else { return 0.0 }
        let t = Double(distance) / Double(feather)
        return min(1.0, max(0.0, t * t * (3.0 - 2.0 * t)))
    }

    private static func clamp(_ value: Int, _ lower: Int, _ upper: Int) -> Int {
        min(max(value, lower), upper)
    }

    private static func isFinitePositive(_ rect: CGRect) -> Bool {
        rect.origin.x.isFinite &&
        rect.origin.y.isFinite &&
        rect.size.width.isFinite &&
        rect.size.height.isFinite &&
        rect.size.width > 0 &&
        rect.size.height > 0
    }
}
