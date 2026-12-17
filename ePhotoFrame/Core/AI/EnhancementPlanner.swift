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

/// 依偵測臉框及人物框擴展出的受保護頭面區與可修身體區（標準化座標，左下角原點 0...1）。
public struct PoseProtectionRegions: Equatable, Sendable {
    public let faceBox: CGRect
    public let humanBox: CGRect
    public let protectedBox: CGRect
    public let editableBodyBox: CGRect

    public init(
        faceBox: CGRect,
        humanBox: CGRect,
        protectedBox: CGRect,
        editableBodyBox: CGRect
    ) {
        self.faceBox = faceBox
        self.humanBox = humanBox
        self.protectedBox = protectedBox
        self.editableBodyBox = editableBodyBox
    }
}

/// 本機單人頭面保護資格判斷結果。
public enum PoseEligibilityOutcome: Equatable, Sendable {
    case eligible(PoseProtectionRegions)
    case skipped(EnhancementSkipReason)
}

/// 本機單人頭面保護資格判斷常數與純函式計算。
public enum PoseSubjectEligibility {
    public static let minimumFaceHeightFraction: CGFloat = 0.04
    public static let minimumFaceConfidence: Float = 0.30
    public static let minimumHumanConfidence: Float = 0.20
    public static let minimumEditableBodyHeightFraction: CGFloat = 0.14
    public static let minimumEditableBodyWidthFraction: CGFloat = 0.05

    public static let protectedHorizontalPaddingRatio: CGFloat = 0.35
    public static let protectedTopPaddingRatio: CGFloat = 0.60
    public static let protectedBottomPaddingRatio: CGFloat = 0.42

    public static let bodyHorizontalMarginRatio: CGFloat = 0.06
    public static let bodyBottomMarginRatio: CGFloat = 0.04

    public static func evaluate(_ detection: PoseSubjectDetection) -> PoseEligibilityOutcome {
        let validHumans = detection.humans.filter {
            isFinitePositive($0.boundingBox) && $0.confidence >= minimumHumanConfidence
        }
        let validFaces = detection.faces.filter {
            isFinitePositive($0.boundingBox) && $0.confidence >= minimumHumanConfidence
        }

        if validHumans.count > 1 || validFaces.count > 1 {
            return .skipped(.multiplePeople)
        }

        if validHumans.isEmpty && validFaces.isEmpty {
            return .skipped(.noPersonDetected)
        }

        if validHumans.isEmpty {
            return .skipped(.noEditableBody)
        }

        guard validFaces.count == 1, let humanObs = validHumans.first, let faceObs = validFaces.first else {
            return .skipped(.faceUnclear)
        }

        let unitRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        let humanBox = humanObs.boundingBox.intersection(unitRect)
        let faceBox = faceObs.boundingBox.intersection(unitRect)

        guard !humanBox.isNull, !faceBox.isNull,
              faceObs.confidence >= minimumFaceConfidence,
              faceBox.height >= minimumFaceHeightFraction,
              faceBox.width > 0 else {
            return .skipped(.faceUnclear)
        }

        guard isFace(faceBox, inside: humanBox) else {
            return .skipped(.faceUnclear)
        }

        let protectedMinX = max(0, faceBox.minX - faceBox.width * protectedHorizontalPaddingRatio)
        let protectedMaxX = min(1, faceBox.maxX + faceBox.width * protectedHorizontalPaddingRatio)
        let protectedMinY = max(0, faceBox.minY - faceBox.height * protectedBottomPaddingRatio)
        let protectedMaxY = min(1, faceBox.maxY + faceBox.height * protectedTopPaddingRatio)
        let protectedBox = CGRect(
            x: protectedMinX,
            y: protectedMinY,
            width: max(0, protectedMaxX - protectedMinX),
            height: max(0, protectedMaxY - protectedMinY)
        )

        let bodyMinX = max(0, humanBox.minX - humanBox.width * bodyHorizontalMarginRatio)
        let bodyMaxX = min(1, humanBox.maxX + humanBox.width * bodyHorizontalMarginRatio)
        let bodyMinY = max(0, humanBox.minY - humanBox.height * bodyBottomMarginRatio)
        let bodyMaxY = protectedBox.minY

        let bodyWidth = bodyMaxX - bodyMinX
        let bodyHeight = bodyMaxY - bodyMinY
        guard bodyWidth >= minimumEditableBodyWidthFraction,
              bodyHeight >= minimumEditableBodyHeightFraction else {
            return .skipped(.noEditableBody)
        }

        let editableBodyBox = CGRect(
            x: bodyMinX,
            y: bodyMinY,
            width: bodyWidth,
            height: bodyHeight
        )

        return .eligible(
            PoseProtectionRegions(
                faceBox: faceBox,
                humanBox: humanBox,
                protectedBox: protectedBox,
                editableBodyBox: editableBodyBox
            )
        )
    }

    static func isFace(_ faceBox: CGRect, inside humanBox: CGRect) -> Bool {
        let expandedHuman = humanBox.insetBy(
            dx: -humanBox.width * 0.08,
            dy: -humanBox.height * 0.06
        )
        let center = CGPoint(x: faceBox.midX, y: faceBox.midY)
        guard expandedHuman.contains(center) else {
            return false
        }
        let faceArea = faceBox.width * faceBox.height
        guard faceArea > 0 else { return false }
        let intersection = faceBox.intersection(humanBox)
        guard !intersection.isNull else { return false }
        let overlapArea = intersection.width * intersection.height
        return (overlapArea / faceArea) >= 0.50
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

public struct EnhancementPlan: Equatable, Sendable {
    public let effectiveOptions: EnhancementOptions
    public let steps: [EnhancementStep]
    public let shouldCallAPI: Bool
    public let skippedReasons: [EnhancementSkipReason]
    public let dimensions: ImageDimensions?
    public let mimeType: String
    public let poseRegions: PoseProtectionRegions?

    public init(
        effectiveOptions: EnhancementOptions,
        steps: [EnhancementStep]? = nil,
        shouldCallAPI: Bool,
        skippedReasons: [EnhancementSkipReason],
        dimensions: ImageDimensions?,
        mimeType: String,
        poseRegions: PoseProtectionRegions? = nil
    ) {
        self.effectiveOptions = effectiveOptions
        self.steps = steps ?? effectiveOptions.orderedSteps
        self.shouldCallAPI = shouldCallAPI
        self.skippedReasons = skippedReasons
        self.dimensions = dimensions
        self.mimeType = mimeType
        self.poseRegions = poseRegions
    }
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

/// 在真正發送網路請求前依原相判斷有序步驟，並於本機確認是否符合單人頭面保護條件。
public struct EnhancementPlanner: Sendable {
    let subjectDetector: any PoseSubjectDetecting
    let bodyAnalyzer: any PoseBodyAnalyzing

    public init(
        subjectDetector: any PoseSubjectDetecting = VisionPoseSubjectDetector(),
        bodyAnalyzer: any PoseBodyAnalyzing = VisionPoseBodyAnalyzer()
    ) {
        self.subjectDetector = subjectDetector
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

    public func makePlan(
        for options: EnhancementOptions,
        masterEnabled: Bool,
        imageData: Data,
        filename: String? = nil
    ) async -> EnhancementPlan {
        await analyze(
            for: options,
            masterEnabled: masterEnabled,
            imageData: imageData,
            filename: filename,
            cachedDetection: nil,
            cachedDimensions: nil
        ).plan
    }

    struct AnalysisResult: Sendable {
        let plan: EnhancementPlan
        let detection: PoseSubjectDetection?
        let uprightImage: UprightRGBAImage?
    }

    func analyze(
        for options: EnhancementOptions,
        masterEnabled: Bool,
        imageData: Data,
        filename: String? = nil,
        cachedDetection: PoseSubjectDetection?,
        cachedDimensions: ImageDimensions?
    ) async -> AnalysisResult {
        let metadata = await Task.detached(priority: .userInitiated) {
            (
                dimensions: cachedDimensions ?? ImageMetadata.dimensions(of: imageData),
                mimeType: ImageMetadata.mimeType(for: imageData, filename: filename)
            )
        }.value

        guard masterEnabled else {
            return AnalysisResult(
                plan: EnhancementPlan(
                    effectiveOptions: .allOff,
                    steps: [],
                    shouldCallAPI: false,
                    skippedReasons: [.masterDisabled],
                    dimensions: metadata.dimensions,
                    mimeType: metadata.mimeType
                ),
                detection: nil,
                uprightImage: nil
            )
        }

        var effective = options
        effective.quality = false
        effective.expand = false
        var reasons: [EnhancementSkipReason] = []

        if effective.pose && effective.poseStyles.isEmpty {
            effective.pose = false
        }

        var latestDetection: PoseSubjectDetection? = cachedDetection
        var uprightImage: UprightRGBAImage?
        var resolvedDimensions = metadata.dimensions
        var poseRegions: PoseProtectionRegions?

        if effective.pose {
            if let cachedDetection {
                switch PoseSubjectEligibility.evaluate(cachedDetection) {
                case .eligible(let regions):
                    poseRegions = regions
                case .skipped(let reason):
                    effective.pose = false
                    reasons.append(reason)
                }
            } else {
                let decoded: UprightRGBAImage? = await Task.detached(priority: .userInitiated) {
                    try? OrientedImageCodec.decodeUpright(from: imageData)
                }.value

                guard let decoded else {
                    effective.pose = false
                    reasons.append(.detectionUnavailable)
                    return AnalysisResult(
                        plan: EnhancementPlan(
                            effectiveOptions: effective,
                            steps: [],
                            shouldCallAPI: false,
                            skippedReasons: reasons,
                            dimensions: metadata.dimensions,
                            mimeType: metadata.mimeType
                        ),
                        detection: nil,
                        uprightImage: nil
                    )
                }

                uprightImage = decoded
                resolvedDimensions = decoded.dimensions

                do {
                    let detection = try await subjectDetector.detectSubjects(in: decoded.cgImage)
                    latestDetection = detection
                    switch PoseSubjectEligibility.evaluate(detection) {
                    case .eligible(let regions):
                        poseRegions = regions
                    case .skipped(let reason):
                        effective.pose = false
                        reasons.append(reason)
                    }
                } catch {
                    effective.pose = false
                    reasons.append(.detectionUnavailable)
                }
            }
        }

        let orderedSteps = effective.orderedSteps
        guard !orderedSteps.isEmpty else {
            if reasons.isEmpty {
                reasons.append(.allOptionsDisabled)
            }
            return AnalysisResult(
                plan: EnhancementPlan(
                    effectiveOptions: effective,
                    steps: [],
                    shouldCallAPI: false,
                    skippedReasons: reasons,
                    dimensions: resolvedDimensions,
                    mimeType: metadata.mimeType
                ),
                detection: latestDetection,
                uprightImage: uprightImage
            )
        }

        return AnalysisResult(
            plan: EnhancementPlan(
                effectiveOptions: effective,
                steps: orderedSteps,
                shouldCallAPI: true,
                skippedReasons: reasons,
                dimensions: resolvedDimensions,
                mimeType: metadata.mimeType,
                poseRegions: poseRegions
            ),
            detection: latestDetection,
            uprightImage: uprightImage
        )
    }
}
