import Foundation

/// 單項 AI 修圖功能類型。
public enum EnhancementOptionKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case quality
    case expand
    case pose

    /// 目前對使用者介面開放的可見功能清單（高清修復與智能擴圖已暫時收起）。
    public static let visibleCases: [EnhancementOptionKind] = [.pose]

    public var id: String { rawValue }

    /// 香港繁體中文顯示名稱。
    public var title: String {
        switch self {
        case .quality:
            return "畫質修復"
        case .expand:
            return "智能擴圖"
        case .pose:
            return "自然修姿"
        }
    }

    /// 簡短說明文字。
    public var subtitle: String {
        switch self {
        case .quality:
            return "減少雜訊，提升清晰度"
        case .expand:
            return "補齊背景，配合 4:3 相框比例"
        case .pose:
            return "只調整肩膊以下姿勢，保留自然體態"
        }
    }

    public var systemImageName: String {
        switch self {
        case .quality:
            return "viewfinder"
        case .expand:
            return "arrow.up.left.and.arrow.down.right"
        case .pose:
            return "figure.stand"
        }
    }
}

/// 單步有序 AI 修圖項目（目前生產路徑只會產生自然修姿；畫質修復與智能擴圖僅保留作舊資料與測試兼容）。
public enum EnhancementStep: Equatable, Hashable, Sendable, Identifiable {
    case quality
    case expand
    case pose(Set<PoseStyle>)

    public var kind: EnhancementOptionKind {
        switch self {
        case .quality: return .quality
        case .expand: return .expand
        case .pose: return .pose
        }
    }

    public var id: String { kind.rawValue }

    /// 香港繁體中文顯示名稱。
    public var title: String { kind.title }

    /// 只有智能擴圖步驟需要向模型要求輸出 4:3 畫幅。
    public var expandToFourByThree: Bool {
        if case .expand = self { return true }
        return false
    }

    /// 單步指紋組件；修姿樣式依 rawValue 排序，確保勾選次序不影響快取指紋。
    public var fingerprintComponent: String {
        switch self {
        case .quality:
            return "quality"
        case .expand:
            return "expand"
        case .pose(let styles):
            let sortedStyles = styles.map(\.rawValue).sorted().joined(separator: "+")
            return sortedStyles.isEmpty ? "pose" : "pose:\(sortedStyles)"
        }
    }
}

/// 自然修姿的三種互斥意圖檔位，按改動幅度由低至高排列。
public enum PoseIntent: String, Codable, CaseIterable, Equatable, Hashable, Sendable, Identifiable, Comparable {
    case posture
    case arrange
    case redesign

    /// 每次流程的本機規劃模型請求數（每張固定最多 1 次）。
    public static let planningRequestsPerPhoto = 1

    /// 各檔位預設產生的候選相片數量。
    public static let postureCandidateCount = 1
    public static let arrangeCandidateCount = 1
    public static let redesignCandidateCount = 2

    /// 各檔位每張相片的最大請求上限（規劃 1 ＋ 編輯 n ＋ 驗收 n）。
    public static let postureMaxRequestsPerPhoto = planningRequestsPerPhoto + postureCandidateCount * 2
    public static let arrangeMaxRequestsPerPhoto = planningRequestsPerPhoto + arrangeCandidateCount * 2
    public static let redesignMaxRequestsPerPhoto = planningRequestsPerPhoto + redesignCandidateCount * 2

    public static let candidateCountByIntent: [PoseIntent: Int] = [
        .posture: postureCandidateCount,
        .arrange: arrangeCandidateCount,
        .redesign: redesignCandidateCount
    ]

    public static let maxRequestsPerPhotoByIntent: [PoseIntent: Int] = [
        .posture: postureMaxRequestsPerPhoto,
        .arrange: arrangeMaxRequestsPerPhoto,
        .redesign: redesignMaxRequestsPerPhoto
    ]

    public var id: String { rawValue }

    /// 香港繁體中文顯示名稱。
    public var title: String {
        switch self {
        case .posture:
            return "矯正體態"
        case .arrange:
            return "優化擺姿"
        case .redesign:
            return "智能美姿"
        }
    }

    /// 供介面顯示的香港繁體中文短說明。
    public var subtitle: String {
        switch self {
        case .posture:
            return "微修原本動作，按實際情況改善寒背、圓肩或頭前傾，保留原本構圖與身形。"
        case .arrange:
            return "維持場景、支撐位置及手持物，按環境調整四肢與站坐姿勢。"
        case .redesign:
            return "在同一場景重新設計自然動作與構圖，保留身份、神態、穿搭及真實互動。"
        }
    }

    public var systemImageName: String {
        switch self {
        case .posture:
            return "figure.stand"
        case .arrange:
            return "figure.arms.open"
        case .redesign:
            return "sparkles"
        }
    }

    /// 該檔位每次產生的候選數量。
    public var candidateCount: Int {
        switch self {
        case .posture: return Self.postureCandidateCount
        case .arrange: return Self.arrangeCandidateCount
        case .redesign: return Self.redesignCandidateCount
        }
    }

    /// 該檔位每張相片最多發出的網絡請求次數上限（規劃 1 ＋ 編輯 n ＋ 驗收 n）。
    public var maxRequestsPerPhoto: Int {
        switch self {
        case .posture: return Self.postureMaxRequestsPerPhoto
        case .arrange: return Self.arrangeMaxRequestsPerPhoto
        case .redesign: return Self.redesignMaxRequestsPerPhoto
        }
    }

    private var changeMagnitudeRank: Int {
        switch self {
        case .posture: return 0
        case .arrange: return 1
        case .redesign: return 2
        }
    }

    public static func < (lhs: PoseIntent, rhs: PoseIntent) -> Bool {
        lhs.changeMagnitudeRank < rhs.changeMagnitudeRank
    }
}

/// 自然修姿可多選的獨立效果項目。
public enum PoseStyle: String, CaseIterable, Codable, Sendable, Identifiable {
    case slim
    case posture
    case sculpt
    case arrange

    public var id: String { rawValue }

    /// 供介面顯示的組合規則簡短說明。
    public static let combinationNote = "可自由多選或全關：只調整肩膊以下；同時選「自然顯瘦」與「明顯修身」會以較明顯強度修飾腰腹及四肢，不疊加過度；配搭修身時「矯正體姿」仍矯正寒背與圓肩；「優化擺姿」獨立運作。"

    /// 香港繁體中文顯示名稱。
    public var title: String {
        switch self {
        case .slim:
            return "自然顯瘦"
        case .posture:
            return "矯正體姿"
        case .sculpt:
            return "明顯修身"
        case .arrange:
            return "優化擺姿"
        }
    }

    /// 簡短說明文字。
    public var subtitle: String {
        switch self {
        case .slim:
            return "自然挺身、適度收腰腹，修飾手臂及腿部線條。"
        case .posture:
            return "改善寒背、圓肩及站姿，只調整肩膊以下；未選修身時保持原有身形。"
        case .sculpt:
            return "腰線更俐落、腿部修長、時尚人像比例，仍要自然可信。"
        case .arrange:
            return "微調手腳位置及重心，保留原有視角和動作意圖。"
        }
    }

    public var systemImageName: String {
        switch self {
        case .slim:
            return "figure"
        case .posture:
            return "figure.stand"
        case .sculpt:
            return "wand.and.sparkles"
        case .arrange:
            return "figure.arms.open"
        }
    }
}

/// 每張相片或批量的 AI 修圖項目開關；預設只開啟自然修姿並選用最低檔「矯正體態」（高清與擴圖欄位僅保留作舊資料解碼與寫回兼容）。
public struct EnhancementOptions: Codable, Equatable, Hashable, Sendable {
    public var quality: Bool
    public var expand: Bool
    public var pose: Bool
    public var poseStyles: Set<PoseStyle>
    public var poseIntent: PoseIntent

    public static let `default` = EnhancementOptions(
        quality: false,
        expand: false,
        pose: true,
        poseStyles: [.posture],
        poseIntent: .posture
    )
    public static let allOff = EnhancementOptions(
        quality: false,
        expand: false,
        pose: false,
        poseStyles: [.posture],
        poseIntent: .posture
    )

    public init(
        quality: Bool = false,
        expand: Bool = false,
        pose: Bool = true,
        poseStyles: Set<PoseStyle> = [.posture],
        poseIntent: PoseIntent = .posture
    ) {
        self.quality = quality
        self.expand = expand
        self.pose = pose
        self.poseStyles = poseStyles
        self.poseIntent = poseIntent
    }

    private enum CodingKeys: String, CodingKey {
        case quality
        case expand
        case pose
        case poseStyles
        case poseIntent
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let quality = try container.decodeIfPresent(Bool.self, forKey: .quality) ?? false
        let expand = try container.decodeIfPresent(Bool.self, forKey: .expand) ?? false
        let pose = try container.decode(Bool.self, forKey: .pose)
        // 舊版沒有 poseIntent 或遇上不明字串時一律回落最低檔 .posture，並同步將 poseStyles 正規化為 [.posture]，
        // 確保升級後首次開啟與重開後的指令、簽名及指紋一致；已附有效 poseIntent 的存檔則保留目前尚未退役的樣式。
        let decodedIntentRaw = try container.decodeIfPresent(String.self, forKey: .poseIntent)
        let decodedIntent = decodedIntentRaw.flatMap(PoseIntent.init(rawValue:))
        let poseIntent = decodedIntent ?? .posture
        let decodedStyles = try container.decodeIfPresent(Set<PoseStyle>.self, forKey: .poseStyles)
        let poseStyles: Set<PoseStyle> = if decodedIntent != nil, let decodedStyles, !decodedStyles.isEmpty {
            decodedStyles
        } else {
            [.posture]
        }
        self.init(
            quality: quality,
            expand: expand,
            pose: pose,
            poseStyles: poseStyles,
            poseIntent: poseIntent
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(quality, forKey: .quality)
        try container.encode(expand, forKey: .expand)
        try container.encode(pose, forKey: .pose)
        // 第 4 部分退役舊樣式多選介面之前，如實寫出目前的 poseStyles（空集回落 ["posture"]，依 rawValue 排序）。
        let stylesToEncode = (poseStyles.isEmpty ? [PoseStyle.posture] : Array(poseStyles))
            .sorted { $0.rawValue < $1.rawValue }
        try container.encode(stylesToEncode, forKey: .poseStyles)
        try container.encode(poseIntent, forKey: .poseIntent)
    }

    public subscript(kind: EnhancementOptionKind) -> Bool {
        get {
            switch kind {
            case .quality: return quality
            case .expand: return expand
            case .pose: return pose
            }
        }
        set {
            switch kind {
            case .quality: quality = newValue
            case .expand: expand = newValue
            case .pose: pose = newValue
            }
        }
    }

    /// 實際會生效的修姿選項；總開關關閉時回傳空集，保留原本記憶中的組合。
    public var activePoseStyles: Set<PoseStyle> {
        pose ? poseStyles : []
    }

    /// 實際會生效的互斥修姿意圖；總開關關閉時回傳 `nil`，保留原本記憶中的檔位。
    public var activePoseIntent: PoseIntent? {
        pose ? poseIntent : nil
    }

    public var hasAnyEnabled: Bool {
        activePoseIntent != nil
    }

    /// 展開目前有效的修圖步驟；高清與擴圖已停用，因此只會產生 `[.pose(activePoseStyles)]` 或 `[]`。
    public var orderedSteps: [EnhancementStep] {
        let styles = activePoseStyles
        return styles.isEmpty ? [] : [.pose(styles)]
    }

    /// 用作指紋計算的穩定字串表示（包含意圖、步驟次序、修姿樣式排序及 Prompt 版本）。
    public var fingerprintComponent: String {
        let steps = orderedSteps
        let stepsComponent = steps.isEmpty
            ? "none"
            : steps.map(\.fingerprintComponent).joined(separator: ">")
        let intentComponent = activePoseIntent?.rawValue ?? "none"
        return "intent=\(intentComponent);steps=\(stepsComponent);pv=\(PromptBuilder.version)"
    }
}
