import Foundation

/// 本機預檢跳過自然修姿的具體原因（提供香港繁體中文說明，不含技術名詞）。
public enum PoseSkipReason: Equatable, Hashable, Sendable {
    case masterDisabled
    case poseDisabled
    case noPerson
    case closeMultiplePeople
    case smallFace
    case blurry
    case extremeWideAngle
    case severeOcclusion
    case insufficientJoints
    case analysisUnavailable

    public init(rejection: PoseRejectionReason) {
        switch rejection {
        case .noPerson:
            self = .noPerson
        case .closeMultiplePeople:
            self = .closeMultiplePeople
        case .smallFace:
            self = .smallFace
        case .blurry:
            self = .blurry
        case .extremeWideAngle:
            self = .extremeWideAngle
        case .severeOcclusion:
            self = .severeOcclusion
        case .insufficientJoints:
            self = .insufficientJoints
        }
    }

    public var localizedReason: String {
        switch self {
        case .masterDisabled:
            return "已關閉相片修圖總開關，將直接保留原相。"
        case .poseDisabled:
            return "此相片未開啟「自然修姿」，將直接保留原相。"
        case .noPerson:
            return PoseRejectionReason.noPerson.localizedReason
        case .closeMultiplePeople:
            return PoseRejectionReason.closeMultiplePeople.localizedReason
        case .smallFace:
            return PoseRejectionReason.smallFace.localizedReason
        case .blurry:
            return PoseRejectionReason.blurry.localizedReason
        case .extremeWideAngle:
            return PoseRejectionReason.extremeWideAngle.localizedReason
        case .severeOcclusion:
            return PoseRejectionReason.severeOcclusion.localizedReason
        case .insufficientJoints:
            return PoseRejectionReason.insufficientJoints.localizedReason
        case .analysisUnavailable:
            return "無法在本機讀取或辨識這張相片的人物位置，已先保留原相。"
        }
    }
}

/// 單張相片於自然修姿過程中的各階段上傳項目說明。
public enum PoseUploadStage: String, Equatable, Hashable, Sendable, CaseIterable {
    case planning
    case editing
    case judging
}

/// 同意頁顯示的上傳內容披露（區分原相規劃、原相與可選骨架編輯、原相與候選驗收）。
public struct PoseUploadDisclosure: Equatable, Hashable, Sendable {
    public let stage: PoseUploadStage
    public let includesGuideSkeleton: Bool
    public let title: String
    public let detail: String

    public init(
        stage: PoseUploadStage,
        includesGuideSkeleton: Bool,
        title: String,
        detail: String
    ) {
        self.stage = stage
        self.includesGuideSkeleton = includesGuideSkeleton
        self.title = title
        self.detail = detail
    }

    public static func disclosures(for intent: PoseIntent) -> [PoseUploadDisclosure] {
        let includesGuide = (intent == .arrange)
        return [
            PoseUploadDisclosure(
                stage: .planning,
                includesGuideSkeleton: false,
                title: "動作分析",
                detail: "上傳原相以分析場景、支撐位置及可調整方向（最多 1 次請求）。"
            ),
            PoseUploadDisclosure(
                stage: .editing,
                includesGuideSkeleton: includesGuide,
                title: "生成修姿",
                detail: includesGuide
                    ? "上傳原相及目標骨架位置圖以調整姿勢（最多 \(intent.candidateCount) 次請求）。"
                    : "上傳原相以產生 \(intent.candidateCount) 個修姿候選（最多 \(intent.candidateCount) 次請求）。"
            ),
            PoseUploadDisclosure(
                stage: .judging,
                includesGuideSkeleton: false,
                title: "效果檢查",
                detail: "上傳原相與通過本機檢查的候選圖作自然及保真比對（最多 \(intent.candidateCount) 次請求）。"
            )
        ]
    }
}

/// 全程本機、零網絡請求的修姿預檢結果。
public enum PosePreflight: Equatable, Sendable {
    case cached(processedFilename: String, fingerprint: String)
    case skipped(reasons: [PoseSkipReason], suggestion: PoseIntent?)
    case needsRequests(
        intent: PoseIntent,
        candidateCount: Int,
        maxRequests: Int,
        uploads: [PoseUploadDisclosure]
    )

    public var requestCount: Int {
        maxRequests
    }

    public var maxRequests: Int {
        switch self {
        case .cached, .skipped:
            return 0
        case .needsRequests(_, _, let maxRequests, _):
            return maxRequests
        }
    }

    public var intent: PoseIntent? {
        switch self {
        case .cached, .skipped:
            return nil
        case .needsRequests(let intent, _, _, _):
            return intent
        }
    }

    public var candidateCount: Int {
        switch self {
        case .cached, .skipped:
            return 0
        case .needsRequests(_, let candidateCount, _, _):
            return candidateCount
        }
    }

    public var uploads: [PoseUploadDisclosure] {
        switch self {
        case .cached, .skipped:
            return []
        case .needsRequests(_, _, _, let uploads):
            return uploads
        }
    }

    public var skippedReasons: [PoseSkipReason] {
        switch self {
        case .skipped(let reasons, _):
            return reasons
        case .cached, .needsRequests:
            return []
        }
    }

    public var downgradeSuggestion: PoseIntent? {
        switch self {
        case .skipped(_, let suggestion):
            return suggestion
        case .cached, .needsRequests:
            return nil
        }
    }
}

/// 使用者針對單張或一批可上傳相片明確同意後的執行授權；只可由 `PosePreflight` 結果建立。
public struct PoseRunConsent: Equatable, Sendable {
    public let id: UUID
    public let intent: PoseIntent
    public let route: GeminiRoute
    public let perPhotoMax: Int
    public let totalMax: Int
    public let photoIDs: [UUID]
    public let intentsByPhotoID: [UUID: PoseIntent]
    public let perPhotoMaxByPhotoID: [UUID: Int]
    public let uploadsByPhotoID: [UUID: [PoseUploadDisclosure]]

    private init(
        id: UUID = UUID(),
        intent: PoseIntent,
        route: GeminiRoute,
        perPhotoMax: Int,
        totalMax: Int,
        photoIDs: [UUID],
        intentsByPhotoID: [UUID: PoseIntent],
        perPhotoMaxByPhotoID: [UUID: Int],
        uploadsByPhotoID: [UUID: [PoseUploadDisclosure]]
    ) {
        self.id = id
        self.intent = intent
        self.route = route
        self.perPhotoMax = perPhotoMax
        self.totalMax = totalMax
        self.photoIDs = photoIDs
        self.intentsByPhotoID = intentsByPhotoID
        self.perPhotoMaxByPhotoID = perPhotoMaxByPhotoID
        self.uploadsByPhotoID = uploadsByPhotoID
    }

    /// 由單張相片的 `.needsRequests` 預檢結果建立授權；若為 `.cached` 或 `.skipped` 則拒絕建立並拋出 `AIError.consentRequired`。
    public init(
        photoID: UUID,
        preflight: PosePreflight,
        route: GeminiRoute
    ) throws {
        guard case .needsRequests(let intent, _, let maxRequests, let uploads) = preflight,
              maxRequests > 0 else {
            throw AIError.consentRequired
        }
        let cappedMax = min(maxRequests, intent.maxRequestsPerPhoto)
        self.init(
            intent: intent,
            route: route,
            perPhotoMax: cappedMax,
            totalMax: cappedMax,
            photoIDs: [photoID],
            intentsByPhotoID: [photoID: intent],
            perPhotoMaxByPhotoID: [photoID: cappedMax],
            uploadsByPhotoID: [photoID: uploads]
        )
    }

    /// 由一批預檢結果建立授權；自動略過 `.cached` 及 `.skipped` 項目（計 0 次請求），若無任何需上傳相片則拋出 `AIError.consentRequired`。
    public init(
        preflightResults: [(photoID: UUID, preflight: PosePreflight)],
        route: GeminiRoute
    ) throws {
        guard let consent = Self.makeIfNeeded(preflightResults: preflightResults, route: route) else {
            throw AIError.consentRequired
        }
        self = consent
    }

    /// 僅於至少有一張相片為 `.needsRequests` 時建立批次授權；全部為 `.cached` 或 `.skipped` 時回傳 `nil`。
    public static func makeIfNeeded(
        preflightResults: [(photoID: UUID, preflight: PosePreflight)],
        route: GeminiRoute
    ) -> PoseRunConsent? {
        var eligibleIDs: [UUID] = []
        var intentsByID: [UUID: PoseIntent] = [:]
        var perPhotoMaxByID: [UUID: Int] = [:]
        var uploadsByID: [UUID: [PoseUploadDisclosure]] = [:]
        var seenIDs: Set<UUID> = []
        var totalMax = 0
        var highestIntent: PoseIntent?
        var maxPerPhoto = 0

        for entry in preflightResults {
            guard seenIDs.insert(entry.photoID).inserted else { continue }
            guard case .needsRequests(let intent, _, let maxRequests, let uploads) = entry.preflight,
                  maxRequests > 0 else {
                continue
            }
            let boundedMax = min(maxRequests, intent.maxRequestsPerPhoto)
            eligibleIDs.append(entry.photoID)
            intentsByID[entry.photoID] = intent
            perPhotoMaxByID[entry.photoID] = boundedMax
            uploadsByID[entry.photoID] = uploads
            totalMax += boundedMax
            maxPerPhoto = max(maxPerPhoto, boundedMax)
            if let existing = highestIntent {
                if existing < intent {
                    highestIntent = intent
                }
            } else {
                highestIntent = intent
            }
        }

        guard !eligibleIDs.isEmpty, let resolvedIntent = highestIntent, totalMax > 0 else {
            return nil
        }

        return PoseRunConsent(
            intent: resolvedIntent,
            route: route,
            perPhotoMax: maxPerPhoto,
            totalMax: totalMax,
            photoIDs: eligibleIDs,
            intentsByPhotoID: intentsByID,
            perPhotoMaxByPhotoID: perPhotoMaxByID,
            uploadsByPhotoID: uploadsByID
        )
    }

    public func intent(for photoID: UUID) -> PoseIntent? {
        intentsByPhotoID[photoID]
    }

    public func maxRequests(for photoID: UUID) -> Int {
        perPhotoMaxByPhotoID[photoID] ?? 0
    }
}

/// 以 Swift actor 嚴格序列化並強制扣減的修姿網絡請求預算器；每次發出網絡請求前必先呼叫 `consume(for:)`。
public actor PoseRequestBudget {
    public let consentID: UUID
    public let totalMax: Int
    public let defaultPerPhotoMax: Int
    public let perPhotoMaxByPhotoID: [UUID: Int]

    public private(set) var usedTotal: Int = 0
    public private(set) var usedByPhoto: [UUID: Int] = [:]

    public init(consent: PoseRunConsent) {
        self.consentID = consent.id
        self.totalMax = consent.totalMax
        self.defaultPerPhotoMax = consent.perPhotoMax
        self.perPhotoMaxByPhotoID = consent.perPhotoMaxByPhotoID
    }

    public init(
        consentID: UUID = UUID(),
        totalMax: Int,
        perPhotoMax: Int,
        perPhotoMaxByPhotoID: [UUID: Int] = [:]
    ) {
        self.consentID = consentID
        self.totalMax = max(0, totalMax)
        self.defaultPerPhotoMax = max(0, perPhotoMax)
        self.perPhotoMaxByPhotoID = perPhotoMaxByPhotoID
    }

    public var remainingTotal: Int {
        max(0, totalMax - usedTotal)
    }

    public func usedCount(for photoID: UUID) -> Int {
        usedByPhoto[photoID, default: 0]
    }

    public func remaining(for photoID: UUID) -> Int {
        let photoLimit = perPhotoMaxByPhotoID[photoID] ?? defaultPerPhotoMax
        let photoUsed = usedByPhoto[photoID, default: 0]
        return min(remainingTotal, max(0, photoLimit - photoUsed))
    }

    /// 在任何遠端 API 請求送出前預先扣減；超出單張或總量上限時立即拋出 `AIError.budgetExceeded`，絕不發送請求。
    public func consume(for photoID: UUID) throws {
        let photoLimit = perPhotoMaxByPhotoID[photoID] ?? defaultPerPhotoMax
        let photoUsed = usedByPhoto[photoID, default: 0]
        guard usedTotal < totalMax, photoUsed < photoLimit else {
            throw AIError.budgetExceeded
        }
        usedTotal += 1
        usedByPhoto[photoID] = photoUsed + 1
    }
}
