import CoreGraphics
import Foundation
import ImageIO

/// `AlignedFaceCompositor` 略過局部臉部保真合成的明確原因。
public enum AlignedFaceCompositeSkipReason: String, Equatable, Sendable {
    case missingLandmarks
    case alignmentResidualTooHigh
    case facePoseOutOfRange
    case expressionMismatch
    case gazeMismatch
    case invalidTransform
    case emptyInnerFaceRegion
}

/// `AlignedFaceCompositor` 發生致命渲染、編碼或合成後重驗失敗的錯誤。
public enum AlignedFaceCompositorError: Error, Equatable, Sendable {
    case invalidInputImage
    case renderFailed
    case encodingFailed
    case postCompositeVerificationFailed
}

/// `AlignedFaceCompositor` 的輸出結果：包含原相直立方向與原解析度之高保真 PNG、合成狀態與合成後重跑第 2 點之臉部指標。
public struct AlignedFaceCompositorResult: Sendable {
    public let pngData: Data
    public let didCompositeFace: Bool
    public let skipReason: AlignedFaceCompositeSkipReason?
    public let compositePixelBounds: ProtectedPoseCompositor.PixelRect?
    public let postCompositeFaceMetrics: FaceFidelityMetrics
    public let outputDimensions: ImageDimensions
    public let outputBitsPerComponent: Int
    public let outputColorSpaceName: String?

    public init(
        pngData: Data,
        didCompositeFace: Bool,
        skipReason: AlignedFaceCompositeSkipReason?,
        compositePixelBounds: ProtectedPoseCompositor.PixelRect?,
        postCompositeFaceMetrics: FaceFidelityMetrics,
        outputDimensions: ImageDimensions,
        outputBitsPerComponent: Int,
        outputColorSpaceName: String?
    ) {
        self.pngData = pngData
        self.didCompositeFace = didCompositeFace
        self.skipReason = skipReason
        self.compositePixelBounds = compositePixelBounds
        self.postCompositeFaceMetrics = postCompositeFaceMetrics
        self.outputDimensions = outputDimensions
        self.outputBitsPerComponent = outputBitsPerComponent
        self.outputColorSpaceName = outputColorSpaceName
    }
}

/// 可選局部臉部保真合成器：
/// 只在前後五官對齊殘差小且表情／視線一致時，將原相內臉區（眉至下巴的 landmark 凸包，不含頸部及髮際）
/// 經 2D 相似變換對齊並配色羽化至候選的新臉位置；絕不貼回舊座標，頸部過渡保留候選像素，
/// 並於保留原相直立方向、解析度、廣色域及 16-bit 位深的單一就地緩衝區合成後，重跑第 2 點臉部指標驗證。
public enum AlignedFaceCompositor {
    public struct Configuration: Equatable, Sendable {
        public let maxProcrustesResidual: Double
        public let maxRollDeltaDegrees: Double
        public let maxYawPitchDeltaDegrees: Double
        public let maxMouthAspectRatioDelta: Double
        public let maxEyeOpennessDelta: Double
        public let maxMouthCornerHeightDelta: Double
        public let maxEyebrowHeightDelta: Double
        public let maxGazeShiftNormalized: Double
        public let requirePostCompositeVerification: Bool

        public static let `default` = Configuration(
            maxProcrustesResidual: 0.08,
            maxRollDeltaDegrees: PoseFidelityEvaluator.maxAllowedHeadRollDegrees,
            maxYawPitchDeltaDegrees: PoseFidelityEvaluator.maxAllowedHeadYawPitchDeltaDegrees,
            maxMouthAspectRatioDelta: 0.08,
            maxEyeOpennessDelta: 0.09,
            maxMouthCornerHeightDelta: 0.07,
            maxEyebrowHeightDelta: 0.08,
            maxGazeShiftNormalized: 0.15,
            requirePostCompositeVerification: true
        )

        public init(
            maxProcrustesResidual: Double = 0.08,
            maxRollDeltaDegrees: Double = PoseFidelityEvaluator.maxAllowedHeadRollDegrees,
            maxYawPitchDeltaDegrees: Double = PoseFidelityEvaluator.maxAllowedHeadYawPitchDeltaDegrees,
            maxMouthAspectRatioDelta: Double = 0.08,
            maxEyeOpennessDelta: Double = 0.09,
            maxMouthCornerHeightDelta: Double = 0.07,
            maxEyebrowHeightDelta: Double = 0.08,
            maxGazeShiftNormalized: Double = 0.15,
            requirePostCompositeVerification: Bool = true
        ) {
            self.maxProcrustesResidual = maxProcrustesResidual
            self.maxRollDeltaDegrees = maxRollDeltaDegrees
            self.maxYawPitchDeltaDegrees = maxYawPitchDeltaDegrees
            self.maxMouthAspectRatioDelta = maxMouthAspectRatioDelta
            self.maxEyeOpennessDelta = maxEyeOpennessDelta
            self.maxMouthCornerHeightDelta = maxMouthCornerHeightDelta
            self.maxEyebrowHeightDelta = maxEyebrowHeightDelta
            self.maxGazeShiftNormalized = maxGazeShiftNormalized
            self.requirePostCompositeVerification = requirePostCompositeVerification
        }
    }

    // MARK: - Public Entry Points

    /// 將候選圖依原相直立方向、解析度及高保真色彩格式渲染；若通過殘差與表情門檻則執行局部對齊臉部保真合成並重驗第 2 點指標。
    public static func renderAndCompositeIfEligible(
        original: PoseAnalyzedImage,
        candidate: PoseAnalyzedImage,
        precomputedFaceMetrics: FaceFidelityMetrics? = nil,
        configuration: Configuration = .default
    ) throws -> AlignedFaceCompositorResult {
        let rawOriginal = original.image.rawSourceImage ?? original.image.cgImage
        let origOrientation = original.image.rawSourceImage != nil ? (original.image.rawSourceOrientation ?? .up) : .up
        let rawCandidate = candidate.image.rawSourceImage ?? candidate.image.cgImage
        let candOrientation = candidate.image.rawSourceImage != nil ? (candidate.image.rawSourceOrientation ?? .up) : .up

        return try executeRenderAndComposite(
            originalAnalysis: original.analysis,
            originalRGBAForFallbackCheck: original.image,
            rawOriginal: rawOriginal,
            originalOrientation: origOrientation,
            candidateAnalysis: candidate.analysis,
            candidateRGBAForPrecheck: candidate.image,
            rawCandidate: rawCandidate,
            candidateOrientation: candOrientation,
            precomputedFaceMetrics: precomputedFaceMetrics,
            configuration: configuration
        )
    }

    /// 便利多載：直接接受候選原始編碼位元組（例如遠端回傳 JPEG/PNG `Data`），解碼一次後立即釋放多餘 8-bit 緩衝區以降低峰值記憶體。
    public static func renderAndCompositeIfEligible(
        original: PoseAnalyzedImage,
        candidateImageData: Data,
        candidateAnalysis: PoseBodyAnalysis,
        precomputedFaceMetrics: FaceFidelityMetrics? = nil,
        configuration: Configuration = .default
    ) throws -> AlignedFaceCompositorResult {
        let candDecoded: UprightRGBAImage
        do {
            candDecoded = try OrientedImageCodec.decodeUpright(from: candidateImageData)
        } catch {
            throw AlignedFaceCompositorError.invalidInputImage
        }

        let rawOriginal = original.image.rawSourceImage ?? original.image.cgImage
        let origOrientation = original.image.rawSourceImage != nil ? (original.image.rawSourceOrientation ?? .up) : .up
        let rawCandidate = candDecoded.rawSourceImage ?? candDecoded.cgImage
        let candOrientation = candDecoded.rawSourceImage != nil ? (candDecoded.rawSourceOrientation ?? .up) : .up

        return try executeRenderAndComposite(
            originalAnalysis: original.analysis,
            originalRGBAForFallbackCheck: original.image,
            rawOriginal: rawOriginal,
            originalOrientation: origOrientation,
            candidateAnalysis: candidateAnalysis,
            candidateRGBAForPrecheck: candDecoded,
            rawCandidate: rawCandidate,
            candidateOrientation: candOrientation,
            precomputedFaceMetrics: precomputedFaceMetrics,
            configuration: configuration
        )
    }

    // MARK: - Core Low-Memory High-Fidelity Execution

    private static func executeRenderAndComposite(
        originalAnalysis: PoseBodyAnalysis,
        originalRGBAForFallbackCheck: UprightRGBAImage,
        rawOriginal: CGImage,
        originalOrientation: CGImagePropertyOrientation,
        candidateAnalysis: PoseBodyAnalysis,
        candidateRGBAForPrecheck: UprightRGBAImage,
        rawCandidate: CGImage,
        candidateOrientation: CGImagePropertyOrientation,
        precomputedFaceMetrics: FaceFidelityMetrics?,
        configuration: Configuration
    ) throws -> AlignedFaceCompositorResult {
        // 1. 解析原相直立高保真格式（不預先配置全圖緩衝區）
        let targetFormat: PreservedImageFormat
        do {
            targetFormat = try OrientedImageCodec.resolvePreservedFormat(
                for: rawOriginal,
                orientation: originalOrientation
            )
        } catch {
            throw AlignedFaceCompositorError.renderFailed
        }

        // 2. 預先檢查對齊殘差、頭部姿態與表情／視線是否符合局部合成資格
        let preMetrics = precomputedFaceMetrics ?? PoseFidelityEvaluator.evaluateFace(
            originalAnalysis: originalAnalysis,
            originalImage: originalRGBAForFallbackCheck,
            candidateFace: candidateAnalysis.primaryFace,
            candidateImage: candidateRGBAForPrecheck
        )

        let skipReason = checkEligibility(preMetrics: preMetrics, configuration: configuration)

        // 3. 將候選圖渲染至單一就地高保真緩衝區（原相直立方向、原解析度、原色彩空間與 8/16-bit 位深）
        var outputBytes: Data
        do {
            outputBytes = try OrientedImageCodec.renderUprightBuffer(
                rawCandidate,
                orientation: candidateOrientation,
                matching: targetFormat
            )
        } catch {
            throw AlignedFaceCompositorError.renderFailed
        }

        var didComposite = false
        var finalSkipReason = skipReason
        var compositeBounds: ProtectedPoseCompositor.PixelRect? = nil

        // 4. 若符合條件，計算眉至下巴（不含頸與髮際）之原相凸包，對齊至候選新臉位置並局部渲染原相臉區後就地合成
        if finalSkipReason == nil {
            if let plan = buildCompositePlan(
                originalAnalysis: originalAnalysis,
                candidateAnalysis: candidateAnalysis,
                width: targetFormat.width,
                height: targetFormat.height
            ) {
                // 在有限作用域內渲染僅涵蓋原相臉區的局部緩衝區，合成完畢立即釋放
                do {
                    let origFaceRegion: (bytes: Data, format: PreservedImageFormat)
                    do {
                        origFaceRegion = try OrientedImageCodec.renderRegion(
                            rawOriginal,
                            orientation: originalOrientation,
                            targetWidth: targetFormat.width,
                            targetHeight: targetFormat.height,
                            region: plan.origSourceRegion,
                            format: targetFormat
                        )
                    } catch {
                        throw AlignedFaceCompositorError.renderFailed
                    }

                    compositeInnerFaceInPlace(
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
                    didComposite = true
                    compositeBounds = plan.candDestBounds
                }
            } else {
                finalSkipReason = .emptyInnerFaceRegion
            }
        }

        // 5. 若有執行局部合成，於合成後的緩衝區截取小範圍臉部 sRGB 區塊重跑第 2 點全部臉部指標（極低記憶體開銷）
        let postMetrics: FaceFidelityMetrics
        if didComposite, let candFace = candidateAnalysis.primaryFace {
            postMetrics = try evaluateFaceOnPreservedBuffer(
                originalAnalysis: originalAnalysis,
                originalImage: originalRGBAForFallbackCheck,
                candidateFace: candFace,
                compositedBytes: outputBytes,
                format: targetFormat
            )
            if configuration.requirePostCompositeVerification && !postMetrics.passesAllChecks {
                throw AlignedFaceCompositorError.postCompositeVerificationFailed
            }
        } else {
            postMetrics = preMetrics
        }

        // 6. 以 OrientedImageCodec 無損 PNG（orientation = 1，含原相 ICC profile 與 8/16-bit 位深）編碼輸出
        let pngData: Data
        do {
            pngData = try OrientedImageCodec.encodeLosslessPNG(
                bytes: outputBytes,
                matching: targetFormat
            )
        } catch {
            throw AlignedFaceCompositorError.encodingFailed
        }

        return AlignedFaceCompositorResult(
            pngData: pngData,
            didCompositeFace: didComposite,
            skipReason: finalSkipReason,
            compositePixelBounds: compositeBounds,
            postCompositeFaceMetrics: postMetrics,
            outputDimensions: ImageDimensions(width: targetFormat.width, height: targetFormat.height),
            outputBitsPerComponent: targetFormat.bitsPerComponent,
            outputColorSpaceName: targetFormat.colorSpace.name as String?
        )
    }

    // MARK: - Eligibility & Geometry

    private static func checkEligibility(
        preMetrics: FaceFidelityMetrics,
        configuration: Configuration
    ) -> AlignedFaceCompositeSkipReason? {
        guard preMetrics.available else {
            return .missingLandmarks
        }
        if preMetrics.rollDeltaDegrees > configuration.maxRollDeltaDegrees + 0.25 ||
           (preMetrics.yawDeltaDegrees ?? 0.0) > configuration.maxYawPitchDeltaDegrees + 0.25 ||
           (preMetrics.pitchDeltaDegrees ?? 0.0) > configuration.maxYawPitchDeltaDegrees + 0.25 {
            return .facePoseOutOfRange
        }
        if preMetrics.procrustesResidual > configuration.maxProcrustesResidual {
            return .alignmentResidualTooHigh
        }
        if preMetrics.mouthAspectRatioDelta > configuration.maxMouthAspectRatioDelta ||
           preMetrics.eyeOpennessDelta > configuration.maxEyeOpennessDelta ||
           preMetrics.mouthCornerHeightDelta > configuration.maxMouthCornerHeightDelta ||
           preMetrics.eyebrowHeightDelta > configuration.maxEyebrowHeightDelta {
            return .expressionMismatch
        }
        if let gazeShift = preMetrics.gazeShiftNormalized,
           gazeShift > configuration.maxGazeShiftNormalized {
            return .gazeMismatch
        }
        return nil
    }

    struct CompositePlan {
        let candInnerFacePolygon: [PoseFidelityEvaluator.Vec2]
        let candDestBounds: ProtectedPoseCompositor.PixelRect
        let origSourceRegion: ProtectedPoseCompositor.PixelRect
        let candToOrig: PoseFidelityEvaluator.SimilarityTransform2D
    }

    static func buildCompositePlan(
        originalAnalysis: PoseBodyAnalysis,
        candidateAnalysis: PoseBodyAnalysis,
        width: Int,
        height: Int
    ) -> CompositePlan? {
        guard width > 0, height > 0,
              let origFace = originalAnalysis.primaryFace,
              let candFace = candidateAnalysis.primaryFace,
              let origLM = origFace.landmarks,
              let candLM = candFace.landmarks,
              let origAnchors = PoseFidelityEvaluator.extractFaceAnchors(
                  from: origLM,
                  width: Double(width),
                  height: Double(height)
              ),
              let candAnchors = PoseFidelityEvaluator.extractFaceAnchors(
                  from: candLM,
                  width: Double(width),
                  height: Double(height)
              ),
              let origToCand = PoseFidelityEvaluator.fitSimilarityTransform(
                  from: origAnchors.asArray,
                  to: candAnchors.asArray
              ),
              let candToOrig = PoseFidelityEvaluator.fitSimilarityTransform(
                  from: candAnchors.asArray,
                  to: origAnchors.asArray
              ) else {
            return nil
        }

        // 建立原相內臉區（眉至下巴 landmark 凸包，嚴格排除頸部與髮際），並以相似變換移到候選新臉位置
        let origInnerPoints = extractInnerFaceBoundaryPoints(
            landmarks: origLM,
            faceBox: origFace.boundingBox,
            anchors: origAnchors,
            width: Double(width),
            height: Double(height)
        )
        guard origInnerPoints.count >= 3 else { return nil }

        let mappedToCand = origInnerPoints.map { origToCand.apply($0) }
        // 同時對候選下巴底線與眉頂線做雙重安全裁剪，確保新臉位置下的頸部及髮際絕不被覆蓋
        let candBounds = computeBrowAndChinVerticalLimits(
            landmarks: candLM,
            faceBox: candFace.boundingBox,
            anchors: candAnchors,
            width: Double(width),
            height: Double(height)
        )
        let clippedCandPoints = mappedToCand.map { pt in
            clipPointToBrowChinBand(pt, limits: candBounds)
        }
        let hull = convexHull(of: clippedCandPoints)
        guard hull.count >= 3, polygonArea(hull) > 9.0 else {
            return nil
        }

        let minX = max(0, Int(floor(hull.map(\.x).min() ?? 0)))
        let maxX = min(width, Int(ceil(hull.map(\.x).max() ?? 0)))
        let minY = max(0, Int(floor(hull.map(\.y).min() ?? 0)))
        let maxY = min(height, Int(ceil(hull.map(\.y).max() ?? 0)))
        let destBounds = ProtectedPoseCompositor.PixelRect(minX: minX, minY: minY, maxX: maxX, maxY: maxY)
        guard destBounds.width > 2, destBounds.height > 2 else {
            return nil
        }

        // 反推原相局部取樣所需矩形（加 3px 邊界容許旋轉及雙線性插值），只解碼此局部區塊
        let destCorners = [
            PoseFidelityEvaluator.Vec2(Double(destBounds.minX), Double(destBounds.minY)),
            PoseFidelityEvaluator.Vec2(Double(destBounds.maxX), Double(destBounds.minY)),
            PoseFidelityEvaluator.Vec2(Double(destBounds.maxX), Double(destBounds.maxY)),
            PoseFidelityEvaluator.Vec2(Double(destBounds.minX), Double(destBounds.maxY))
        ]
        let mappedOrigCorners = destCorners.map { candToOrig.apply($0) }
        let oMinX = max(0, Int(floor((mappedOrigCorners.map(\.x).min() ?? 0) - 3.0)))
        let oMaxX = min(width, Int(ceil((mappedOrigCorners.map(\.x).max() ?? 0) + 3.0)))
        let oMinY = max(0, Int(floor((mappedOrigCorners.map(\.y).min() ?? 0) - 3.0)))
        let oMaxY = min(height, Int(ceil((mappedOrigCorners.map(\.y).max() ?? 0) + 3.0)))
        let origSourceRegion = ProtectedPoseCompositor.PixelRect(minX: oMinX, minY: oMinY, maxX: oMaxX, maxY: oMaxY)
        guard origSourceRegion.width > 2, origSourceRegion.height > 2 else {
            return nil
        }

        return CompositePlan(
            candInnerFacePolygon: hull,
            candDestBounds: destBounds,
            origSourceRegion: origSourceRegion,
            candToOrig: candToOrig
        )
    }

    private struct BrowChinBand {
        let upAxis: PoseFidelityEvaluator.Vec2 // 由嘴巴指向眼睛之臉部正上方單位向量
        let origin: PoseFidelityEvaluator.Vec2
        let minUpProj: Double                  // 下巴底緣（高於頸部）
        let maxUpProj: Double                  // 眉毛上緣（低於髮際）
    }

    private static func computeBrowAndChinVerticalLimits(
        landmarks: AnalyzedFaceLandmarks,
        faceBox: CGRect,
        anchors: PoseFidelityEvaluator.FaceAnchors,
        width: Double,
        height: Double
    ) -> BrowChinBand {
        func toPixel(_ pt: CGPoint) -> PoseFidelityEvaluator.Vec2 {
            PoseFidelityEvaluator.Vec2(Double(pt.x) * width, (1.0 - Double(pt.y)) * height)
        }

        let eyeMid = (anchors.leftEye + anchors.rightEye) * 0.5
        let mouthMid = (anchors.mouthLeft + anchors.mouthRight) * 0.5
        let upVec = eyeMid - mouthMid
        let upAxis = upVec.length > 1.0 ? upVec.normalized : PoseFidelityEvaluator.Vec2(0.0, -1.0)
        let origin = anchors.noseTip

        func proj(_ p: PoseFidelityEvaluator.Vec2) -> Double {
            let d = p - origin
            return d.x * upAxis.x + d.y * upAxis.y
        }

        let faceH = Double(faceBox.height) * height
        let iod = PoseFidelityEvaluator.Vec2.distance(anchors.leftEye, anchors.rightEye)

        // 眉毛上緣上限（絕不向上延伸至額頭髮際）
        let browPts = (landmarks.leftEyebrow + landmarks.rightEyebrow).map { toPixel($0.location) }
        let maxUpProj: Double = if let browTop = browPts.map(proj).max() {
            browTop + max(2.0, iod * 0.10)
        } else {
            proj(eyeMid) + max(4.0, iod * 0.34)
        }

        // 下巴底緣下限（嚴格停在下巴輪廓內側，絕不向下延伸至頸部）
        let contourPts = landmarks.faceContour.map { toPixel($0.location) }
        let boxBottomSafety = proj(toPixel(CGPoint(x: faceBox.midX, y: faceBox.minY))) + max(1.5, faceH * 0.03)
        let minUpProj: Double = if let contourBottom = contourPts.map(proj).min() {
            max(contourBottom, boxBottomSafety)
        } else {
            max(proj(mouthMid) - max(4.0, iod * 0.38), boxBottomSafety)
        }

        return BrowChinBand(
            upAxis: upAxis,
            origin: origin,
            minUpProj: min(minUpProj, maxUpProj - 2.0),
            maxUpProj: maxUpProj
        )
    }

    private static func clipPointToBrowChinBand(
        _ p: PoseFidelityEvaluator.Vec2,
        limits: BrowChinBand
    ) -> PoseFidelityEvaluator.Vec2 {
        let d = p - limits.origin
        let proj = d.x * limits.upAxis.x + d.y * limits.upAxis.y
        let clamped = min(max(proj, limits.minUpProj), limits.maxUpProj)
        return p + limits.upAxis * (clamped - proj)
    }

    private static func extractInnerFaceBoundaryPoints(
        landmarks: AnalyzedFaceLandmarks,
        faceBox: CGRect,
        anchors: PoseFidelityEvaluator.FaceAnchors,
        width: Double,
        height: Double
    ) -> [PoseFidelityEvaluator.Vec2] {
        func toPixel(_ pt: CGPoint) -> PoseFidelityEvaluator.Vec2 {
            PoseFidelityEvaluator.Vec2(Double(pt.x) * width, (1.0 - Double(pt.y)) * height)
        }

        let band = computeBrowAndChinVerticalLimits(
            landmarks: landmarks,
            faceBox: faceBox,
            anchors: anchors,
            width: width,
            height: height
        )

        var raw: [PoseFidelityEvaluator.Vec2] = []
        let candidateRegions = [
            landmarks.leftEyebrow,
            landmarks.rightEyebrow,
            landmarks.leftEye,
            landmarks.rightEye,
            landmarks.nose,
            landmarks.outerLips,
            landmarks.faceContour
        ]
        for region in candidateRegions {
            for pt in region where pt.location.x.isFinite && pt.location.y.isFinite {
                raw.append(clipPointToBrowChinBand(toPixel(pt.location), limits: band))
            }
        }

        // 若未提供 faceContour，依左右眼眶外側與下巴估計安全內臉側邊界（不含髮際與頸部）
        if landmarks.faceContour.isEmpty {
            let eyeAxis = (anchors.rightEye - anchors.leftEye).normalized
            let iod = PoseFidelityEvaluator.Vec2.distance(anchors.leftEye, anchors.rightEye)
            let cheekSpread = iod * 0.72
            let centerMid = (anchors.leftEye + anchors.rightEye) * 0.5
            let chinCenter = band.origin + band.upAxis * band.minUpProj
            raw.append(clipPointToBrowChinBand(centerMid - eyeAxis * cheekSpread, limits: band))
            raw.append(clipPointToBrowChinBand(centerMid + eyeAxis * cheekSpread, limits: band))
            raw.append(clipPointToBrowChinBand(chinCenter - eyeAxis * (cheekSpread * 0.45), limits: band))
            raw.append(clipPointToBrowChinBand(chinCenter + eyeAxis * (cheekSpread * 0.45), limits: band))
            raw.append(chinCenter)
        }

        return convexHull(of: raw)
    }

    // MARK: - In-Place Color-Matched Feathered Composite (8-bit & 16-bit)

    /// 供生產路徑及單元測試呼叫的就地局部臉部合成核心（確保零 CoW 複製、支援 8-bit sRGB 與 16-bit Display P3）。
    static func compositeInnerFaceInPlace(
        into outputBytes: inout Data,
        destFormat: PreservedImageFormat,
        origRegionBytes: Data,
        origRegionFormat: PreservedImageFormat,
        origRegionOriginX: Int,
        origRegionOriginY: Int,
        candPolygon: [PoseFidelityEvaluator.Vec2],
        destBounds: ProtectedPoseCompositor.PixelRect,
        candToOrig: PoseFidelityEvaluator.SimilarityTransform2D
    ) {
        let width = destFormat.width
        let height = destFormat.height
        let bpc = destFormat.bitsPerComponent
        let destBpr = destFormat.bytesPerRow
        let destBpp = destFormat.bytesPerPixel
        let origBpr = origRegionFormat.bytesPerRow
        let origBpp = origRegionFormat.bytesPerPixel

        guard width > 0, height > 0,
              (bpc == 8 || bpc == 16),
              origRegionFormat.bitsPerComponent == bpc,
              candPolygon.count >= 3,
              outputBytes.count >= height * destBpr,
              origRegionBytes.count >= origRegionFormat.height * origBpr else {
            return
        }

        let maxChannelValue = (bpc == 16) ? 65535.0 : 255.0
        let featherWidth = max(4.0, Double(min(destBounds.width, destBounds.height)) * 0.14)

        // 1. 先估計內臉區的局部色調／曝光統計（gain + offset），讓原相臉區融入候選光影
        let colorMatch = estimateLocalColorMatch(
            destBytes: outputBytes,
            destFormat: destFormat,
            origRegionBytes: origRegionBytes,
            origRegionFormat: origRegionFormat,
            origRegionOriginX: origRegionOriginX,
            origRegionOriginY: origRegionOriginY,
            candPolygon: candPolygon,
            destBounds: destBounds,
            candToOrig: candToOrig,
            maxChannelValue: maxChannelValue
        )

        // 2. 嚴格就地寫入 `&outputBytes`，僅更新凸包內部像素（凸包外與頸部／髮際維持 100% 候選像素）
        outputBytes.withUnsafeMutableBytes { destRaw in
            origRegionBytes.withUnsafeBytes { origRaw in
                guard let destPtr = destRaw.bindMemory(to: UInt8.self).baseAddress,
                      let origPtr = origRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return
                }

                for y in destBounds.minY..<destBounds.maxY {
                    let py = Double(y) + 0.5
                    let destRowBase = y * destBpr
                    for x in destBounds.minX..<destBounds.maxX {
                        let px = Double(x) + 0.5
                        let inwardDist = inwardDistanceToConvexPolygon(
                            point: PoseFidelityEvaluator.Vec2(px, py),
                            polygon: candPolygon
                        )
                        if inwardDist <= 0.0 {
                            continue
                        }

                        let t = min(1.0, inwardDist / featherWidth)
                        let w = t * t * (3.0 - 2.0 * t)
                        guard w > 0.0 else { continue }

                        let srcFull = candToOrig.apply(PoseFidelityEvaluator.Vec2(px, py))
                        let localX = srcFull.x - Double(origRegionOriginX) - 0.5
                        let localY = srcFull.y - Double(origRegionOriginY) - 0.5

                        let sampled = sampleBilinearNormalized(
                            ptr: origPtr,
                            width: origRegionFormat.width,
                            height: origRegionFormat.height,
                            bytesPerRow: origBpr,
                            bytesPerPixel: origBpp,
                            bitsPerComponent: bpc,
                            maxVal: maxChannelValue,
                            x: localX,
                            y: localY
                        )

                        let destOff = destRowBase + x * destBpp
                        let invW = 1.0 - w

                        for ch in 0..<3 {
                            let matchedSrc = min(max(sampled[ch] * colorMatch.gains[ch] + colorMatch.offsets[ch], 0.0), 1.0)
                            let dstVal = readChannelNormalized(
                                ptr: destPtr,
                                offset: destOff,
                                channel: ch,
                                bitsPerComponent: bpc,
                                maxVal: maxChannelValue
                            )
                            let blended = min(max(dstVal * invW + matchedSrc * w, 0.0), 1.0)
                            writeChannelNormalized(
                                ptr: destPtr,
                                offset: destOff,
                                channel: ch,
                                value: blended,
                                bitsPerComponent: bpc,
                                maxVal: maxChannelValue
                            )
                        }
                    }
                }
            }
        }
    }

    private static func estimateLocalColorMatch(
        destBytes: Data,
        destFormat: PreservedImageFormat,
        origRegionBytes: Data,
        origRegionFormat: PreservedImageFormat,
        origRegionOriginX: Int,
        origRegionOriginY: Int,
        candPolygon: [PoseFidelityEvaluator.Vec2],
        destBounds: ProtectedPoseCompositor.PixelRect,
        candToOrig: PoseFidelityEvaluator.SimilarityTransform2D,
        maxChannelValue: Double
    ) -> (gains: SIMD3<Double>, offsets: SIMD3<Double>) {
        var sumSrc = SIMD3<Double>(repeating: 0.0)
        var sumDst = SIMD3<Double>(repeating: 0.0)
        var sumSqSrc = SIMD3<Double>(repeating: 0.0)
        var sumSqDst = SIMD3<Double>(repeating: 0.0)
        var count = 0

        let step = max(1, min(destBounds.width, destBounds.height) / 32)
        destBytes.withUnsafeBytes { destRaw in
            origRegionBytes.withUnsafeBytes { origRaw in
                guard let destPtr = destRaw.bindMemory(to: UInt8.self).baseAddress,
                      let origPtr = origRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return
                }

                for y in stride(from: destBounds.minY, to: destBounds.maxY, by: step) {
                    let py = Double(y) + 0.5
                    let destRowBase = y * destFormat.bytesPerRow
                    for x in stride(from: destBounds.minX, to: destBounds.maxX, by: step) {
                        let px = Double(x) + 0.5
                        let inward = inwardDistanceToConvexPolygon(
                            point: PoseFidelityEvaluator.Vec2(px, py),
                            polygon: candPolygon
                        )
                        guard inward > 0.0 else { continue }

                        let srcFull = candToOrig.apply(PoseFidelityEvaluator.Vec2(px, py))
                        let localX = srcFull.x - Double(origRegionOriginX) - 0.5
                        let localY = srcFull.y - Double(origRegionOriginY) - 0.5
                        let s = sampleBilinearNormalized(
                            ptr: origPtr,
                            width: origRegionFormat.width,
                            height: origRegionFormat.height,
                            bytesPerRow: origRegionFormat.bytesPerRow,
                            bytesPerPixel: origRegionFormat.bytesPerPixel,
                            bitsPerComponent: origRegionFormat.bitsPerComponent,
                            maxVal: maxChannelValue,
                            x: localX,
                            y: localY
                        )
                        let destOff = destRowBase + x * destFormat.bytesPerPixel
                        for ch in 0..<3 {
                            let d = readChannelNormalized(
                                ptr: destPtr,
                                offset: destOff,
                                channel: ch,
                                bitsPerComponent: destFormat.bitsPerComponent,
                                maxVal: maxChannelValue
                            )
                            sumSrc[ch] += s[ch]
                            sumDst[ch] += d
                            sumSqSrc[ch] += s[ch] * s[ch]
                            sumSqDst[ch] += d * d
                        }
                        count += 1
                    }
                }
            }
        }

        guard count >= 8 else {
            return (SIMD3<Double>(repeating: 1.0), SIMD3<Double>(repeating: 0.0))
        }

        let n = Double(count)
        var gains = SIMD3<Double>(repeating: 1.0)
        var offsets = SIMD3<Double>(repeating: 0.0)

        for ch in 0..<3 {
            let muS = sumSrc[ch] / n
            let muD = sumDst[ch] / n
            let varS = max(0.0, (sumSqSrc[ch] / n) - muS * muS)
            let varD = max(0.0, (sumSqDst[ch] / n) - muD * muD)
            let stdS = sqrt(varS)
            let stdD = sqrt(varD)

            let gain: Double = (stdS > 0.02 && stdD > 0.02)
                ? min(max(stdD / stdS, 0.85), 1.18)
                : 1.0
            let rawOffset = muD - gain * muS
            let clampedOffset = min(max(rawOffset, -0.15), 0.15)
            gains[ch] = gain
            offsets[ch] = clampedOffset
        }

        return (gains, offsets)
    }

    // MARK: - Post-Composite Step 2 Re-Evaluation

    private static func evaluateFaceOnPreservedBuffer(
        originalAnalysis: PoseBodyAnalysis,
        originalImage: UprightRGBAImage,
        candidateFace: AnalyzedFace,
        compositedBytes: Data,
        format: PreservedImageFormat
    ) throws -> FaceFidelityMetrics {
        // 只擷取候選臉框周圍小區域並色彩管理轉成 8-bit sRGB 供第 2 點指標重跑（記憶體 < 1 MB）
        let padW = candidateFace.boundingBox.width * 0.25
        let padH = candidateFace.boundingBox.height * 0.25
        let minX = max(0, Int(floor((candidateFace.boundingBox.minX - padW) * CGFloat(format.width))))
        let maxX = min(format.width, Int(ceil((candidateFace.boundingBox.maxX + padW) * CGFloat(format.width))))
        let minY = max(0, Int(floor((1.0 - (candidateFace.boundingBox.maxY + padH)) * CGFloat(format.height))))
        let maxY = min(format.height, Int(ceil((1.0 - (candidateFace.boundingBox.minY - padH)) * CGFloat(format.height))))

        let region = ProtectedPoseCompositor.PixelRect(minX: minX, minY: minY, maxX: maxX, maxY: maxY)
        guard region.width >= 8, region.height >= 8 else {
            throw AlignedFaceCompositorError.postCompositeVerificationFailed
        }

        let regionRowBytes = region.width * format.bytesPerPixel
        var cropBytes = Data(count: regionRowBytes * region.height)
        compositedBytes.withUnsafeBytes { srcRaw in
            cropBytes.withUnsafeMutableBytes { dstRaw in
                guard let srcPtr = srcRaw.bindMemory(to: UInt8.self).baseAddress,
                      let dstPtr = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return }
                for dy in 0..<region.height {
                    let sy = region.minY + dy
                    let srcOff = sy * format.bytesPerRow + region.minX * format.bytesPerPixel
                    let dstOff = dy * regionRowBytes
                    memcpy(dstPtr.advanced(by: dstOff), srcPtr.advanced(by: srcOff), regionRowBytes)
                }
            }
        }

        let cropCG: CGImage
        do {
            cropCG = try OrientedImageCodec.makeCGImage(
                from: cropBytes,
                width: region.width,
                height: region.height,
                bytesPerRow: regionRowBytes,
                bitsPerComponent: format.bitsPerComponent,
                bytesPerPixel: format.bytesPerPixel,
                colorSpace: format.colorSpace,
                bitmapInfo: format.bitmapInfo
            )
        } catch {
            throw AlignedFaceCompositorError.postCompositeVerificationFailed
        }

        let cropSRGB: UprightRGBAImage
        do {
            cropSRGB = try OrientedImageCodec.resizeToRGBA8(
                cropCG,
                targetWidth: region.width,
                targetHeight: region.height
            )
        } catch {
            throw AlignedFaceCompositorError.postCompositeVerificationFailed
        }

        return PoseFidelityEvaluator.evaluateFace(
            originalAnalysis: originalAnalysis,
            originalImage: originalImage,
            candidateFace: candidateFace,
            candidateImage: cropSRGB,
            candidateFullDimensions: ImageDimensions(width: format.width, height: format.height),
            candidatePixelOffset: CGPoint(x: region.minX, y: region.minY)
        )
    }

    // MARK: - Polygon & Pixel Helpers

    private static func convexHull(of points: [PoseFidelityEvaluator.Vec2]) -> [PoseFidelityEvaluator.Vec2] {
        let sorted = points
            .filter { $0.x.isFinite && $0.y.isFinite }
            .sorted { lhs, rhs in
                if abs(lhs.x - rhs.x) > 1e-9 { return lhs.x < rhs.x }
                return lhs.y < rhs.y
            }

        var unique: [PoseFidelityEvaluator.Vec2] = []
        for p in sorted {
            if let last = unique.last, abs(last.x - p.x) < 1e-9, abs(last.y - p.y) < 1e-9 {
                continue
            }
            unique.append(p)
        }
        guard unique.count >= 3 else { return unique }

        func cross(_ o: PoseFidelityEvaluator.Vec2, _ a: PoseFidelityEvaluator.Vec2, _ b: PoseFidelityEvaluator.Vec2) -> Double {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }

        var lower: [PoseFidelityEvaluator.Vec2] = []
        for p in unique {
            while lower.count >= 2 && cross(lower[lower.count - 2], lower[lower.count - 1], p) <= 0 {
                lower.removeLast()
            }
            lower.append(p)
        }

        var upper: [PoseFidelityEvaluator.Vec2] = []
        for p in unique.reversed() {
            while upper.count >= 2 && cross(upper[upper.count - 2], upper[upper.count - 1], p) <= 0 {
                upper.removeLast()
            }
            upper.append(p)
        }

        lower.removeLast()
        upper.removeLast()
        return lower + upper
    }

    private static func polygonArea(_ polygon: [PoseFidelityEvaluator.Vec2]) -> Double {
        guard polygon.count >= 3 else { return 0.0 }
        var sum = 0.0
        for i in 0..<polygon.count {
            let a = polygon[i]
            let b = polygon[(i + 1) % polygon.count]
            sum += a.x * b.y - b.x * a.y
        }
        return abs(sum) * 0.5
    }

    /// 計算點到逆時針凸多邊形邊界的有號內側距離（>0 代表在凸包內，<=0 代表在外部）。
    private static func inwardDistanceToConvexPolygon(
        point: PoseFidelityEvaluator.Vec2,
        polygon: [PoseFidelityEvaluator.Vec2]
    ) -> Double {
        var minDist = Double.infinity
        for i in 0..<polygon.count {
            let a = polygon[i]
            let b = polygon[(i + 1) % polygon.count]
            let edge = b - a
            let len = edge.length
            guard len > 1e-9 else { continue }
            // 凸包頂點依逆時針排列，(b - a) × (p - a) > 0 代表在內側
            let crossVal = edge.x * (point.y - a.y) - edge.y * (point.x - a.x)
            let signedDist = crossVal / len
            if signedDist <= 0.0 {
                return signedDist
            }
            if signedDist < minDist {
                minDist = signedDist
            }
        }
        return minDist.isFinite ? minDist : 0.0
    }

    private static func sampleBilinearNormalized(
        ptr: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        bytesPerPixel: Int,
        bitsPerComponent: Int,
        maxVal: Double,
        x: Double,
        y: Double
    ) -> SIMD3<Double> {
        let sx = min(max(x, 0.0), Double(max(0, width - 1)))
        let sy = min(max(y, 0.0), Double(max(0, height - 1)))
        let x0 = Int(floor(sx))
        let y0 = Int(floor(sy))
        let x1 = min(width - 1, x0 + 1)
        let y1 = min(height - 1, y0 + 1)
        let fx = sx - Double(x0)
        let fy = sy - Double(y0)

        let o00 = y0 * bytesPerRow + x0 * bytesPerPixel
        let o10 = y0 * bytesPerRow + x1 * bytesPerPixel
        let o01 = y1 * bytesPerRow + x0 * bytesPerPixel
        let o11 = y1 * bytesPerRow + x1 * bytesPerPixel

        @inline(__always)
        func interp(_ ch: Int) -> Double {
            let v00 = readChannelNormalized(ptr: ptr, offset: o00, channel: ch, bitsPerComponent: bitsPerComponent, maxVal: maxVal)
            let v10 = readChannelNormalized(ptr: ptr, offset: o10, channel: ch, bitsPerComponent: bitsPerComponent, maxVal: maxVal)
            let v01 = readChannelNormalized(ptr: ptr, offset: o01, channel: ch, bitsPerComponent: bitsPerComponent, maxVal: maxVal)
            let v11 = readChannelNormalized(ptr: ptr, offset: o11, channel: ch, bitsPerComponent: bitsPerComponent, maxVal: maxVal)
            let top = v00 + (v10 - v00) * fx
            let bot = v01 + (v11 - v01) * fx
            return top + (bot - top) * fy
        }

        return SIMD3<Double>(interp(0), interp(1), interp(2))
    }

    @inline(__always)
    private static func readChannelNormalized(
        ptr: UnsafePointer<UInt8>,
        offset: Int,
        channel: Int,
        bitsPerComponent: Int,
        maxVal: Double
    ) -> Double {
        if bitsPerComponent == 16 {
            let idx = offset + channel * 2
            let raw = UInt16(ptr[idx]) | (UInt16(ptr[idx + 1]) << 8)
            return Double(raw) / maxVal
        } else {
            return Double(ptr[offset + channel]) / maxVal
        }
    }

    @inline(__always)
    private static func writeChannelNormalized(
        ptr: UnsafeMutablePointer<UInt8>,
        offset: Int,
        channel: Int,
        value: Double,
        bitsPerComponent: Int,
        maxVal: Double
    ) {
        if bitsPerComponent == 16 {
            let idx = offset + channel * 2
            let clamped = UInt16(clamping: Int(round(min(max(value, 0.0), 1.0) * maxVal)))
            ptr[idx] = UInt8(clamped & 0xFF)
            ptr[idx + 1] = UInt8(clamped >> 8)
        } else {
            let clamped = UInt8(clamping: Int(round(min(max(value, 0.0), 1.0) * maxVal)))
            ptr[offset + channel] = clamped
        }
    }
}
