import Foundation

/// 全域 AI 設定，包含總開關及批量預設選項。
public struct AISettings: Codable, Equatable, Hashable, Sendable {
    public var masterEnabled: Bool
    public var batchOptions: EnhancementOptions

    public static let `default` = AISettings(
        masterEnabled: true,
        batchOptions: .default
    )

    public init(
        masterEnabled: Bool = true,
        batchOptions: EnhancementOptions = .default
    ) {
        self.masterEnabled = masterEnabled
        self.batchOptions = batchOptions
    }
}
