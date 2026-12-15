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

/// 每張相片或批量的 AI 修圖項目開關，預設全部開啟。
public struct EnhancementOptions: Codable, Equatable, Hashable, Sendable {
    public var quality: Bool
    public var expand: Bool
    public var pose: Bool

    public static let `default` = EnhancementOptions(quality: true, expand: true, pose: true)
    public static let allOff = EnhancementOptions(quality: false, expand: false, pose: false)

    public init(quality: Bool = true, expand: Bool = true, pose: Bool = true) {
        self.quality = quality
        self.expand = expand
        self.pose = pose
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

    public var hasAnyEnabled: Bool {
        quality || expand || pose
    }

    /// 用作指紋計算的穩定字串表示。
    public var fingerprintComponent: String {
        "q=\(quality ? 1 : 0),e=\(expand ? 1 : 0),p=\(pose ? 1 : 0)"
    }
}
