import Foundation

/// 經過跳過規則計算後的個別相片修圖計劃。
public enum EnhancementSkipReason: Equatable, Sendable {
    case masterDisabled
    case alreadyFourByThree
    case noPersonDetected
    case allOptionsDisabled
}

public struct EnhancementPlan: Equatable, Sendable {
    public let effectiveOptions: EnhancementOptions
    public let shouldCallAPI: Bool
    public let skippedReasons: [EnhancementSkipReason]
    public let dimensions: ImageDimensions?
    public let mimeType: String

    public init(
        effectiveOptions: EnhancementOptions,
        shouldCallAPI: Bool,
        skippedReasons: [EnhancementSkipReason],
        dimensions: ImageDimensions?,
        mimeType: String
    ) {
        self.effectiveOptions = effectiveOptions
        self.shouldCallAPI = shouldCallAPI
        self.skippedReasons = skippedReasons
        self.dimensions = dimensions
        self.mimeType = mimeType
    }
}

/// 在真正發送網路請求前判斷是否可略過部分或全部 AI 修圖項目。
public struct EnhancementPlanner: Sendable {
    private let personDetector: any PersonDetector

    public init(personDetector: any PersonDetector = VisionPersonDetector()) {
        self.personDetector = personDetector
    }

    public func makePlan(
        for options: EnhancementOptions,
        masterEnabled: Bool,
        imageData: Data,
        filename: String? = nil
    ) async -> EnhancementPlan {
        let dimensions = ImageMetadata.dimensions(of: imageData)
        let mimeType = ImageMetadata.mimeType(for: imageData, filename: filename)

        guard masterEnabled else {
            return EnhancementPlan(
                effectiveOptions: .allOff,
                shouldCallAPI: false,
                skippedReasons: [.masterDisabled],
                dimensions: dimensions,
                mimeType: mimeType
            )
        }

        var effective = options
        var reasons: [EnhancementSkipReason] = []

        if effective.expand, let dimensions, dimensions.isFourByThree {
            effective.expand = false
            reasons.append(.alreadyFourByThree)
        }

        if effective.pose && effective.poseStyles.isEmpty {
            effective.pose = false
        }

        if effective.pose {
            let hasPerson = await personDetector.containsPerson(in: imageData)
            if !hasPerson {
                effective.pose = false
                reasons.append(.noPersonDetected)
            }
        }

        guard effective.hasAnyEnabled else {
            if reasons.isEmpty {
                reasons.append(.allOptionsDisabled)
            }
            return EnhancementPlan(
                effectiveOptions: effective,
                shouldCallAPI: false,
                skippedReasons: reasons,
                dimensions: dimensions,
                mimeType: mimeType
            )
        }

        return EnhancementPlan(
            effectiveOptions: effective,
            shouldCallAPI: true,
            skippedReasons: reasons,
            dimensions: dimensions,
            mimeType: mimeType
        )
    }
}
