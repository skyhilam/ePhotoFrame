import Foundation

/// 同步匯入賬本的單筆紀錄，記錄來源相片 ID 與本機 `LibraryStore` 中相片 ID 的對應及已匯入的 SHA-256。
public struct SyncImportRecord: Codable, Equatable, Sendable {
    public let syncPhotoID: UUID
    public var localPhotoID: UUID
    public var importedSHAs: Set<String>
    public var lastVariant: SyncPhotoVariant
    public var lastUpdatedAt: Date

    public init(
        syncPhotoID: UUID,
        localPhotoID: UUID,
        importedSHAs: Set<String>,
        lastVariant: SyncPhotoVariant,
        lastUpdatedAt: Date = Date()
    ) {
        self.syncPhotoID = syncPhotoID
        self.localPhotoID = localPhotoID
        self.importedSHAs = importedSHAs
        self.lastVariant = lastVariant
        self.lastUpdatedAt = lastUpdatedAt
    }
}

public enum SyncImportDecision: Equatable, Sendable {
    case importAsNew
    case updateExisting(localPhotoID: UUID)
    case skipDuplicate
}

/// 持久化同步匯入紀錄，確保同一 `(photoID, sha256)` 重複匯入時保持 idempotent（跨重啟亦有效）。
@MainActor
public final class SyncImportLedger {
    private struct Snapshot: Codable, Equatable, Sendable {
        var schemaVersion: Int = 1
        var recordsBySyncPhotoID: [String: SyncImportRecord] = [:]
        var processedTransferItemKeys: [String] = []
        var outboundTransferIDs: [String] = []
    }

    private static let maxHistoryCount = 2000

    public let fileURL: URL
    private let fileManager: FileManager
    private var snapshot: Snapshot

    public init(fileURL: URL, fileManager: FileManager = .default) {
        self.fileURL = fileURL
        self.fileManager = fileManager
        self.snapshot = Self.loadSnapshot(from: fileURL, fileManager: fileManager)
    }

    public func recordOutboundTransfer(_ transferID: UUID) {
        let key = transferID.uuidString
        if !snapshot.outboundTransferIDs.contains(key) {
            snapshot.outboundTransferIDs.append(key)
            if snapshot.outboundTransferIDs.count > Self.maxHistoryCount {
                snapshot.outboundTransferIDs.removeFirst(snapshot.outboundTransferIDs.count - Self.maxHistoryCount)
            }
            persist()
        }
    }

    public func isOutboundTransfer(_ transferID: UUID) -> Bool {
        snapshot.outboundTransferIDs.contains(transferID.uuidString)
    }

    public func decision(
        forTransferID transferID: UUID,
        item: SyncPhotoItem,
        source: SyncTransportKind,
        libraryPhotos: [Photo],
        storage: any PhotoStoring
    ) -> SyncImportDecision {
        if isOutboundTransfer(transferID) {
            return .skipDuplicate
        }

        let normalizedSHA = item.sha256.lowercased()

        // 若本機相片庫已直接擁有同 ID 且同內容 SHA 的相片，直接略過（例如本機自己上傳至 iCloud 的相片）。
        if let localSameID = libraryPhotos.first(where: { $0.id == item.photoID }) {
            if matchesLocalPhotoBytes(localSameID, expectedSHA256: normalizedSHA, storage: storage) {
                return .skipDuplicate
            }
            return .updateExisting(localPhotoID: localSameID.id)
        }

        let transferItemKey = Self.makeTransferItemKey(
            transferID: transferID,
            photoID: item.photoID,
            sha256: normalizedSHA
        )

        if let record = snapshot.recordsBySyncPhotoID[item.photoID.uuidString] {
            let localExists = libraryPhotos.contains { $0.id == record.localPhotoID }
            if localExists {
                if record.importedSHAs.contains(normalizedSHA) {
                    return .skipDuplicate
                }
                return .updateExisting(localPhotoID: record.localPhotoID)
            }

            // 若本機已刪除該相片，iCloud 舊 manifest 不應反覆自動復活；但若為全新 transferID 主動重傳則允許再次匯入。
            if source == .iCloudDrive && snapshot.processedTransferItemKeys.contains(transferItemKey) {
                return .skipDuplicate
            }
        }

        if source == .iCloudDrive && snapshot.processedTransferItemKeys.contains(transferItemKey) {
            return .skipDuplicate
        }

        return .importAsNew
    }

    public func markImported(
        transferID: UUID,
        syncPhotoID: UUID,
        localPhotoID: UUID,
        sha256: String,
        variant: SyncPhotoVariant
    ) {
        let normalizedSHA = sha256.lowercased()
        let key = syncPhotoID.uuidString
        var record = snapshot.recordsBySyncPhotoID[key] ?? SyncImportRecord(
            syncPhotoID: syncPhotoID,
            localPhotoID: localPhotoID,
            importedSHAs: [],
            lastVariant: variant
        )
        record.localPhotoID = localPhotoID
        record.importedSHAs.insert(normalizedSHA)
        record.lastVariant = variant
        record.lastUpdatedAt = Date()
        snapshot.recordsBySyncPhotoID[key] = record

        let transferItemKey = Self.makeTransferItemKey(
            transferID: transferID,
            photoID: syncPhotoID,
            sha256: normalizedSHA
        )
        if !snapshot.processedTransferItemKeys.contains(transferItemKey) {
            snapshot.processedTransferItemKeys.append(transferItemKey)
            if snapshot.processedTransferItemKeys.count > Self.maxHistoryCount {
                snapshot.processedTransferItemKeys.removeFirst(
                    snapshot.processedTransferItemKeys.count - Self.maxHistoryCount
                )
            }
        }

        persist()
    }

    private func matchesLocalPhotoBytes(
        _ photo: Photo,
        expectedSHA256: String,
        storage: any PhotoStoring
    ) -> Bool {
        if let originalData = try? storage.loadOriginalData(filename: photo.originalFilename),
           SyncPayload.sha256Hex(for: originalData) == expectedSHA256 {
            return true
        }
        if let processedFilename = photo.processedFilename,
           let processedData = try? storage.loadProcessedData(filename: processedFilename),
           SyncPayload.sha256Hex(for: processedData) == expectedSHA256 {
            return true
        }
        return false
    }

    private static func makeTransferItemKey(transferID: UUID, photoID: UUID, sha256: String) -> String {
        "\(transferID.uuidString):\(photoID.uuidString):\(sha256.lowercased())"
    }

    private func persist() {
        let dir = fileURL.deletingLastPathComponent()
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = SyncPayload.makeEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(snapshot) else { return }
        try? data.write(to: fileURL, options: [.atomic])
    }

    private static func loadSnapshot(from url: URL, fileManager: FileManager) -> Snapshot {
        guard fileManager.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let decoded = try? SyncPayload.makeDecoder().decode(Snapshot.self, from: data) else {
            return Snapshot()
        }
        return decoded
    }
}
