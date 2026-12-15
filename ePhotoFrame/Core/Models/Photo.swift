import Foundation

/// 相片庫內的單張相片模型，原相與處理後版本分開記錄。
public struct Photo: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let createdAt: Date
    public var originalFilename: String
    public var processedFilename: String?
    public var processedFingerprint: String?
    public var options: EnhancementOptions
    public var isCustomized: Bool

    public init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        originalFilename: String,
        processedFilename: String? = nil,
        processedFingerprint: String? = nil,
        options: EnhancementOptions = .default,
        isCustomized: Bool = false
    ) {
        self.id = id
        self.createdAt = createdAt
        self.originalFilename = originalFilename
        self.processedFilename = processedFilename
        self.processedFingerprint = processedFingerprint
        self.options = options
        self.isCustomized = isCustomized
    }

    public func hasMatchingProcessedVersion(for expectedFingerprint: String) -> Bool {
        processedFilename != nil && processedFingerprint == expectedFingerprint
    }
}
