import Foundation

/// 相片庫落盤 JSON 的版本化結構。
public struct LibraryManifest: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var selectedPhotoID: UUID?
    public var aiSettings: AISettings
    public var photos: [Photo]

    public init(
        schemaVersion: Int = LibraryManifest.currentSchemaVersion,
        selectedPhotoID: UUID? = nil,
        aiSettings: AISettings = .default,
        photos: [Photo] = []
    ) {
        self.schemaVersion = schemaVersion
        self.selectedPhotoID = selectedPhotoID
        self.aiSettings = aiSettings
        self.photos = photos
    }
}
