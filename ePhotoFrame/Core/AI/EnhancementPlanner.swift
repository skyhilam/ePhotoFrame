import CoreGraphics
import Foundation

/// 經過跳過規則計算後的個別相片修圖計劃。
public enum EnhancementSkipReason: Equatable, Sendable {
    case masterDisabled
    case alreadyFourByThree
    case noPersonDetected
    case multiplePeople
    case faceUnclear
    case noEditableBody
    case detectionUnavailable
    case allOptionsDisabled
}

/// 新版修姿管線使用的本機預檢與輸入閘門結果。
public struct PosePlanPreflightResult: Sendable {
    public let intent: PoseIntent?
    public let gateOutcome: PoseGateOutcome?
    public let skipReasons: [PoseSkipReason]
    public let suggestion: PoseIntent?
    public let dimensions: ImageDimensions?
    public let mimeType: String
    public let bodyAnalysis: PoseBodyAnalysis?
    public let uprightImage: UprightRGBAImage?

    public var isEligible: Bool {
        if case .eligible = gateOutcome {
            return true
        }
        return false
    }

    public var gateFacts: PoseGateFacts? {
        if case .eligible(let facts) = gateOutcome {
            return facts
        }
        return nil
    }
}

/// 在真正發送網路請求前於本機分析人體姿勢與輸入閘門。
public struct EnhancementPlanner: Sendable {
    let bodyAnalyzer: any PoseBodyAnalyzing

    public init(
        bodyAnalyzer: any PoseBodyAnalyzing = VisionPoseBodyAnalyzer()
    ) {
        self.bodyAnalyzer = bodyAnalyzer
    }

    public func makePosePreflight(
        for options: EnhancementOptions,
        masterEnabled: Bool,
        imageData: Data,
        filename: String? = nil
    ) async -> PosePlanPreflightResult {
        await analyzePose(
            for: options,
            masterEnabled: masterEnabled,
            imageData: imageData,
            filename: filename,
            cachedAnalysis: nil,
            cachedDimensions: nil
        )
    }

    func analyzePose(
        for options: EnhancementOptions,
        masterEnabled: Bool,
        imageData: Data,
        filename: String? = nil,
        cachedAnalysis: PoseBodyAnalysis?,
        cachedDimensions: ImageDimensions?
    ) async -> PosePlanPreflightResult {
        let metadata = await Task.detached(priority: .userInitiated) {
            (
                dimensions: cachedDimensions ?? ImageMetadata.dimensions(of: imageData),
                mimeType: ImageMetadata.mimeType(for: imageData, filename: filename)
            )
        }.value

        guard masterEnabled else {
            return PosePlanPreflightResult(
                intent: nil,
                gateOutcome: nil,
                skipReasons: [.masterDisabled],
                suggestion: nil,
                dimensions: metadata.dimensions,
                mimeType: metadata.mimeType,
                bodyAnalysis: nil,
                uprightImage: nil
            )
        }

        guard let intent = options.activePoseIntent else {
            return PosePlanPreflightResult(
                intent: nil,
                gateOutcome: nil,
                skipReasons: [.poseDisabled],
                suggestion: nil,
                dimensions: metadata.dimensions,
                mimeType: metadata.mimeType,
                bodyAnalysis: nil,
                uprightImage: nil
            )
        }

        let resolvedAnalysis: PoseBodyAnalysis
        var uprightImage: UprightRGBAImage?
        var resolvedDimensions = metadata.dimensions

        if let cachedAnalysis {
            resolvedAnalysis = cachedAnalysis
            resolvedDimensions = cachedAnalysis.imageDimensions
        } else {
            let prepared: (upright: UprightRGBAImage, focalLength35mm: Double?)? = await Task.detached(priority: .userInitiated) {
                guard let upright = try? OrientedImageCodec.decodeUpright(from: imageData) else {
                    return nil
                }
                let focal = VisionPoseBodyAnalyzer.focalLength35mm(of: imageData)
                return (upright, focal)
            }.value

            guard let prepared else {
                return PosePlanPreflightResult(
                    intent: intent,
                    gateOutcome: nil,
                    skipReasons: [.analysisUnavailable],
                    suggestion: nil,
                    dimensions: metadata.dimensions,
                    mimeType: metadata.mimeType,
                    bodyAnalysis: nil,
                    uprightImage: nil
                )
            }

            uprightImage = prepared.upright
            resolvedDimensions = prepared.upright.dimensions

            do {
                resolvedAnalysis = try await bodyAnalyzer.analyze(
                    in: prepared.upright.cgImage,
                    focalLength35mm: prepared.focalLength35mm
                )
            } catch {
                return PosePlanPreflightResult(
                    intent: intent,
                    gateOutcome: nil,
                    skipReasons: [.analysisUnavailable],
                    suggestion: nil,
                    dimensions: resolvedDimensions,
                    mimeType: metadata.mimeType,
                    bodyAnalysis: nil,
                    uprightImage: nil
                )
            }
        }

        let outcome = PoseInputGate.evaluate(resolvedAnalysis, intent: intent)
        switch outcome {
        case .eligible:
            return PosePlanPreflightResult(
                intent: intent,
                gateOutcome: outcome,
                skipReasons: [],
                suggestion: nil,
                dimensions: resolvedDimensions,
                mimeType: metadata.mimeType,
                bodyAnalysis: resolvedAnalysis,
                uprightImage: uprightImage
            )
        case .rejected(let reason, let suggestion):
            return PosePlanPreflightResult(
                intent: intent,
                gateOutcome: outcome,
                skipReasons: [PoseSkipReason(rejection: reason)],
                suggestion: suggestion,
                dimensions: resolvedDimensions,
                mimeType: metadata.mimeType,
                bodyAnalysis: resolvedAnalysis,
                uprightImage: nil
            )
        }
    }
}
