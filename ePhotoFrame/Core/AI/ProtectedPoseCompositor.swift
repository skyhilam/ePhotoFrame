import CoreGraphics
import Foundation

/// 驗證遠端回圖的畫幅、人臉對齊與背景穩定性，並於 RGBA8 sRGB 直立緩衝區作無損頭面保護合成。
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
        let decodedReturned: UprightRGBAImage = try await Task.detached(priority: .userInitiated) {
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

            do {
                return try OrientedImageCodec.resizeToRGBA8(
                    returned.cgImage,
                    targetWidth: originalUpright.width,
                    targetHeight: originalUpright.height
                )
            } catch {
                throw AIError.unsafeResult(reason: "無法調整回圖至原相解析度")
            }
        }.value

        let secondDetection: PoseSubjectDetection
        do {
            secondDetection = try await subjectDetector.detectSubjects(in: decodedReturned.cgImage)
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
                returned: decodedReturned,
                protectedRect: protectedPx,
                editableBodyRect: bodyPx
            )
            if let backgroundDiff, backgroundDiff > maxBackgroundMeanDifference {
                throw AIError.unsafeResult(reason: "回圖背景或構圖位置改變過大")
            }

            let compositedBytes = compositeRGBA8(
                original: originalUpright,
                returned: decodedReturned,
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
    }

    static func computeDownsampledBackgroundDifference(
        original: UprightRGBAImage,
        returned: UprightRGBAImage,
        protectedRect: PixelRect,
        editableBodyRect: PixelRect
    ) -> Double? {
        let width = original.width
        let height = original.height
        guard width == returned.width, height == returned.height, width > 0, height > 0 else {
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
                            let rowBase = y * width * 4
                            for x in x0..<x1 {
                                if protectedRect.contains(x: x, y: y) || editableBodyRect.contains(x: x, y: y) {
                                    continue
                                }
                                let offset = rowBase + x * 4
                                origR += Int(origPtr[offset])
                                origG += Int(origPtr[offset + 1])
                                origB += Int(origPtr[offset + 2])
                                retR += Int(retPtr[offset])
                                retG += Int(retPtr[offset + 1])
                                retB += Int(retPtr[offset + 2])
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

    static func compositeRGBA8(
        original: UprightRGBAImage,
        returned: UprightRGBAImage,
        editableBodyRect: PixelRect
    ) -> Data {
        var output = original.rgbaBytes
        let width = original.width
        let height = original.height
        let bodyWidth = editableBodyRect.width
        let bodyHeight = editableBodyRect.height
        guard bodyWidth > 0, bodyHeight > 0 else {
            return output
        }

        let maxFeather = max(8, Int(round(Double(min(width, height)) * 0.03)))
        let featherTop = min(maxFeather, max(1, bodyHeight / 3))
        let featherBottom = (editableBodyRect.maxY < height) ? min(maxFeather, max(1, bodyHeight / 3)) : 0
        let featherSide = min(maxFeather, max(1, bodyWidth / 4))
        let featherLeft = (editableBodyRect.minX > 0) ? featherSide : 0
        let featherRight = (editableBodyRect.maxX < width) ? featherSide : 0

        let topWeights = (0..<bodyHeight).map { dy in
            smoothstepWeight(distance: dy, feather: featherTop)
        }
        let bottomWeights = (0..<bodyHeight).map { dy in
            let dist = (bodyHeight - 1) - dy
            return featherBottom > 0 ? smoothstepWeight(distance: dist, feather: featherBottom) : 255
        }
        let leftWeights = (0..<bodyWidth).map { dx in
            featherLeft > 0 ? smoothstepWeight(distance: dx, feather: featherLeft) : 255
        }
        let rightWeights = (0..<bodyWidth).map { dx in
            let dist = (bodyWidth - 1) - dx
            return featherRight > 0 ? smoothstepWeight(distance: dist, feather: featherRight) : 255
        }

        output.withUnsafeMutableBytes { outRaw in
            original.rgbaBytes.withUnsafeBytes { origRaw in
                returned.rgbaBytes.withUnsafeBytes { retRaw in
                    guard let outPtr = outRaw.bindMemory(to: UInt8.self).baseAddress,
                          let origPtr = origRaw.bindMemory(to: UInt8.self).baseAddress,
                          let retPtr = retRaw.bindMemory(to: UInt8.self).baseAddress else {
                        return
                    }

                    for dy in 0..<bodyHeight {
                        let y = editableBodyRect.minY + dy
                        let rowBase = y * width * 4
                        let wV = (topWeights[dy] * bottomWeights[dy] + 127) / 255

                        for dx in 0..<bodyWidth {
                            let x = editableBodyRect.minX + dx
                            let offset = rowBase + x * 4
                            let wH = (leftWeights[dx] * rightWeights[dx] + 127) / 255
                            let w = (wV * wH + 127) / 255

                            if w == 0 {
                                continue
                            } else if w == 255 {
                                outPtr[offset] = retPtr[offset]
                                outPtr[offset + 1] = retPtr[offset + 1]
                                outPtr[offset + 2] = retPtr[offset + 2]
                                outPtr[offset + 3] = retPtr[offset + 3]
                            } else {
                                let invW = 255 - w
                                outPtr[offset] = UInt8((Int(origPtr[offset]) * invW + Int(retPtr[offset]) * w + 127) / 255)
                                outPtr[offset + 1] = UInt8((Int(origPtr[offset + 1]) * invW + Int(retPtr[offset + 1]) * w + 127) / 255)
                                outPtr[offset + 2] = UInt8((Int(origPtr[offset + 2]) * invW + Int(retPtr[offset + 2]) * w + 127) / 255)
                                outPtr[offset + 3] = UInt8((Int(origPtr[offset + 3]) * invW + Int(retPtr[offset + 3]) * w + 127) / 255)
                            }
                        }
                    }
                }
            }
        }

        return output
    }

    private static func smoothstepWeight(distance: Int, feather: Int) -> Int {
        guard feather > 0, distance < feather else { return 255 }
        guard distance > 0 else { return 0 }
        let t = Double(distance) / Double(feather)
        let smooth = t * t * (3.0 - 2.0 * t)
        return max(0, min(255, Int(round(smooth * 255.0))))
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
