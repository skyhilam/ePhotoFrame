import Foundation

/// 單項 AI 修圖功能類型。
public enum EnhancementOptionKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case quality
    case expand
    case pose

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
            return "微調肩頸姿勢，保留自然體態"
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

/// 單步有序 AI 修圖項目（固定執行次序：畫質修復 → 智能擴圖 → 自然修姿）。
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

/// 自然修姿可多選的獨立效果項目。
public enum PoseStyle: String, CaseIterable, Codable, Sendable, Identifiable {
    case slim
    case posture
    case sculpt
    case arrange

    public var id: String { rawValue }

    /// 供介面顯示的組合規則簡短說明。
    public static let combinationNote = "可自由多選或全關：同時選「自然顯瘦」與「明顯修身」會以較明顯強度修飾腰腹及四肢，不疊加過度；配搭修身時「矯正體姿」仍矯正寒背肩頸；「優化擺姿」獨立運作。"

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
            return "改善寒背、圓肩、頭前傾及站姿；未選修身時保持原有身形。"
        case .sculpt:
            return "腰線更俐落、腿部修長、時尚人像比例，仍要自然可信。"
        case .arrange:
            return "改善手腳位置、重心及拍照角度，保留場景構圖和動作意圖。"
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

/// 每張相片或批量的 AI 修圖項目開關，預設全部開啟。
public struct EnhancementOptions: Codable, Equatable, Hashable, Sendable {
    public var quality: Bool
    public var expand: Bool
    public var pose: Bool
    public var poseStyles: Set<PoseStyle>

    public static let `default` = EnhancementOptions(
        quality: true,
        expand: true,
        pose: true,
        poseStyles: [.posture]
    )
    public static let allOff = EnhancementOptions(
        quality: false,
        expand: false,
        pose: false,
        poseStyles: [.posture]
    )

    public init(
        quality: Bool = true,
        expand: Bool = true,
        pose: Bool = true,
        poseStyles: Set<PoseStyle> = [.posture]
    ) {
        self.quality = quality
        self.expand = expand
        self.pose = pose
        self.poseStyles = poseStyles
    }

    private enum CodingKeys: String, CodingKey {
        case quality
        case expand
        case pose
        case poseStyles
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let quality = try container.decode(Bool.self, forKey: .quality)
        let expand = try container.decode(Bool.self, forKey: .expand)
        let pose = try container.decode(Bool.self, forKey: .pose)
        let decodedStyles = try container.decodeIfPresent(Set<PoseStyle>.self, forKey: .poseStyles)
        let poseStyles: Set<PoseStyle> = if let decodedStyles, !decodedStyles.isEmpty {
            decodedStyles
        } else {
            [.posture]
        }
        self.init(quality: quality, expand: expand, pose: pose, poseStyles: poseStyles)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(quality, forKey: .quality)
        try container.encode(expand, forKey: .expand)
        try container.encode(pose, forKey: .pose)
        let orderedStyles = poseStyles.sorted { $0.rawValue < $1.rawValue }
        try container.encode(orderedStyles, forKey: .poseStyles)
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

    public var hasAnyEnabled: Bool {
        quality || expand || !activePoseStyles.isEmpty
    }

    /// 依固定 UI 次序（畫質修復 → 智能擴圖 → 自然修姿）展開有效的獨立修圖步驟。
    public var orderedSteps: [EnhancementStep] {
        var steps: [EnhancementStep] = []
        for kind in EnhancementOptionKind.allCases {
            switch kind {
            case .quality:
                if quality {
                    steps.append(.quality)
                }
            case .expand:
                if expand {
                    steps.append(.expand)
                }
            case .pose:
                let styles = activePoseStyles
                if !styles.isEmpty {
                    steps.append(.pose(styles))
                }
            }
        }
        return steps
    }

    /// 用作指紋計算的穩定字串表示（包含步驟次序、修姿樣式排序及 Prompt 版本）。
    public var fingerprintComponent: String {
        let steps = orderedSteps
        let stepsComponent = steps.isEmpty
            ? "none"
            : steps.map(\.fingerprintComponent).joined(separator: ">")
        return "steps=\(stepsComponent);pv=\(PromptBuilder.version)"
    }
}
