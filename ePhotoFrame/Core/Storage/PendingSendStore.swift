import Foundation

/// 續傳紀錄內的單張相片項目，只保存排序、選定版本及用於驗證本機檔案的參照與進度。
/// 結構上絕不包含 API Key、prompt、邀請權限、peer 識別或名稱，亦不複製相片檔案。
public struct PendingSendItem: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: UUID { photoID }
    public let photoID: UUID
    public var variant: SyncPhotoVariant
    public let originalFilename: String
    public let originalSHA256: String
    public var processedFilename: String?
    public var processedSHA256: String?
    public var processedFingerprint: String?
    public var byteCount: Int
    public var confirmed: Bool
    public var invalidReason: String?

    public init(
        photoID: UUID,
        variant: SyncPhotoVariant,
        originalFilename: String,
        originalSHA256: String,
        processedFilename: String? = nil,
        processedSHA256: String? = nil,
        processedFingerprint: String? = nil,
        byteCount: Int,
        confirmed: Bool = false,
        invalidReason: String? = nil
    ) {
        self.photoID = photoID
        self.variant = variant
        self.originalFilename = originalFilename.trimmingCharacters(in: .whitespacesAndNewlines)
        self.originalSHA256 = originalSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if variant == .processed {
            self.processedFilename = processedFilename?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.processedSHA256 = processedSHA256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let trimmedFingerprint = processedFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.processedFingerprint = (trimmedFingerprint?.isEmpty == false) ? trimmedFingerprint : nil
        } else {
            self.processedFilename = nil
            self.processedSHA256 = nil
            self.processedFingerprint = nil
        }

        self.byteCount = max(0, byteCount)
        self.confirmed = confirmed
        let trimmedReason = invalidReason?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.invalidReason = (trimmedReason?.isEmpty == false) ? trimmedReason : nil
    }

    public var selectedFilename: String? {
        switch variant {
        case .original:
            return originalFilename
        case .processed:
            return processedFilename
        }
    }

    public var selectedSHA256: String? {
        switch variant {
        case .original:
            return originalSHA256
        case .processed:
            return processedSHA256
        }
    }

    public var isInvalid: Bool {
        invalidReason != nil
    }

    public var syncSelection: SyncPhotoSelection? {
        guard let filename = selectedFilename, let expectedSHA = selectedSHA256 else {
            return nil
        }
        return SyncPhotoSelection(
            photoID: photoID,
            variant: variant,
            filename: filename,
            expectedSHA256: expectedSHA
        )
    }

    enum CodingKeys: String, CodingKey {
        case photoID = "photo_id"
        case variant
        case originalFilename = "original_filename"
        case originalSHA256 = "original_sha256"
        case processedFilename = "processed_filename"
        case processedSHA256 = "processed_sha256"
        case processedFingerprint = "processed_fingerprint"
        case byteCount = "byte_count"
        case confirmed
        case invalidReason = "invalid_reason"
    }
}

/// 裝置相庫私有的附近傳送中斷續傳清單。
public struct PendingSendRecord: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let batchID: UUID
    public let createdAt: Date
    public var items: [PendingSendItem]

    public init(
        schemaVersion: Int = PendingSendRecord.currentSchemaVersion,
        batchID: UUID = UUID(),
        createdAt: Date = Date(),
        items: [PendingSendItem]
    ) {
        self.schemaVersion = schemaVersion
        self.batchID = batchID
        self.createdAt = createdAt
        self.items = items
    }

    public var totalCount: Int {
        items.count
    }

    public var confirmedCount: Int {
        items.filter(\.confirmed).count
    }

    public var unconfirmedItems: [PendingSendItem] {
        items.filter { !$0.confirmed }
    }

    public var remainingCount: Int {
        unconfirmedItems.count
    }

    public var validUnconfirmedItems: [PendingSendItem] {
        items.filter { !$0.confirmed && $0.invalidReason == nil }
    }

    public var invalidItems: [PendingSendItem] {
        items.filter { !$0.confirmed && $0.invalidReason != nil }
    }

    public var isAllConfirmed: Bool {
        !items.isEmpty && items.allSatisfy(\.confirmed)
    }

    public var referencedOriginalFilenames: Set<String> {
        Set(items.map(\.originalFilename))
    }

    public var referencedProcessedFilenames: Set<String> {
        Set(items.compactMap(\.processedFilename))
    }

    public func item(for photoID: UUID) -> PendingSendItem? {
        items.first { $0.photoID == photoID }
    }

    fileprivate func isValidStructure() -> Bool {
        guard (1...Self.currentSchemaVersion).contains(schemaVersion),
              !items.isEmpty else {
            return false
        }
        var seenPhotoIDs: Set<UUID> = []
        for item in items {
            guard seenPhotoIDs.insert(item.photoID).inserted,
                  item.byteCount >= 0,
                  Self.isSafeFilename(item.originalFilename),
                  SyncPayload.isValidSHA256Hex(item.originalSHA256) else {
                return false
            }
            if item.variant == .processed {
                guard let procName = item.processedFilename,
                      Self.isSafeFilename(procName),
                      let procSHA = item.processedSHA256,
                      SyncPayload.isValidSHA256Hex(procSHA) else {
                    return false
                }
            }
        }
        return true
    }

    fileprivate static func isSafeFilename(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(":") else {
            return false
        }
        return true
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case batchID = "batch_id"
        case createdAt = "created_at"
        case items
    }
}

public enum PendingSendLoadResult: Equatable, Sendable {
    case none
    case pending(PendingSendRecord)
    case corrupted(message: String, backupURL: URL?)
}

public enum PendingSendCleanupProtection: Equatable, Sendable {
    case none
    case preserve(originals: Set<String>, processed: Set<String>)
    case unreadable
}

public enum PendingSendStoreError: LocalizedError, Equatable, Sendable {
    case existingUnfinished(batchID: UUID, remainingCount: Int)
    case emptyItems
    case invalidItem(UUID)
    case noPendingRecord
    case corruptedRecord(String)
    case itemNotFound(UUID)
    case shaMismatch(photoID: UUID, expected: String, actual: String)
    case persistenceFailed(String)

    public var errorDescription: String? {
        switch self {
        case .existingUnfinished(_, let remainingCount):
            return "目前仍有 \(remainingCount) 張相片的未完成傳送紀錄，請先繼續傳送或明確放棄後再開始新傳送。"
        case .emptyItems:
            return "未有可寫入續傳紀錄的相片。"
        case .invalidItem:
            return "續傳項目資料無效，無法寫入紀錄。"
        case .noPendingRecord:
            return "目前沒有進行中的續傳紀錄。"
        case .corruptedRecord(let message):
            return message
        case .itemNotFound:
            return "續傳紀錄中找不到指定的相片。"
        case .shaMismatch:
            return "確認回執的檔案指紋與續傳紀錄不一致，已忽略此次確認。"
        case .persistenceFailed(let detail):
            return "未能寫入本機續傳紀錄（\(detail)），為避免資料不一致已停止傳送。"
        }
    }
}

/// 原子持久化並管理裝置私有的附近傳送續傳紀錄（排除於 iCloud 備份外，不經 iCloud Drive 同步）。
public final class PendingSendStore: @unchecked Sendable {
    public static let defaultFilename = "pending-send.json"

    public let baseDirectory: URL
    public let fileURL: URL

    private let fileManager: FileManager
    private let lock = NSLock()
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(
        baseDirectory: URL,
        filename: String = PendingSendStore.defaultFilename,
        fileManager: FileManager = .default
    ) {
        self.baseDirectory = baseDirectory
        self.fileURL = baseDirectory.appendingPathComponent(filename, isDirectory: false)
        self.fileManager = fileManager

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
    }

    public convenience init(
        storage: any PhotoStoring,
        fileManager: FileManager = .default
    ) {
        self.init(baseDirectory: storage.baseDirectory, fileManager: fileManager)
    }

    public func load() -> PendingSendLoadResult {
        lock.withLock {
            loadLocked(quarantineCorrupted: true)
        }
    }

    /// 供儲存清理以唯讀方式檢查續傳紀錄是否仍引用檔案；若紀錄存在但無法讀取，不會移動或刪除該檔案。
    public nonisolated static func inspectForCleanup(
        baseDirectory: URL,
        filename: String = PendingSendStore.defaultFilename,
        fileManager: FileManager = .default
    ) -> PendingSendCleanupProtection {
        let store = PendingSendStore(baseDirectory: baseDirectory, filename: filename, fileManager: fileManager)
        return store.inspectCleanupProtection()
    }

    public func inspectCleanupProtection() -> PendingSendCleanupProtection {
        lock.withLock {
            switch loadLocked(quarantineCorrupted: false) {
            case .none:
                return .none
            case .pending(let record):
                return .preserve(
                    originals: record.referencedOriginalFilenames,
                    processed: record.referencedProcessedFilenames
                )
            case .corrupted:
                return .unreadable
            }
        }
    }

    @discardableResult
    public func create(
        items: [PendingSendItem],
        batchID: UUID = UUID(),
        createdAt: Date = Date(),
        replacingExisting: Bool = false
    ) throws -> PendingSendRecord {
        guard !items.isEmpty else {
            throw PendingSendStoreError.emptyItems
        }

        let record = PendingSendRecord(
            schemaVersion: PendingSendRecord.currentSchemaVersion,
            batchID: batchID,
            createdAt: createdAt,
            items: items
        )
        guard record.isValidStructure() else {
            let badID = items.first?.photoID ?? UUID()
            throw PendingSendStoreError.invalidItem(badID)
        }

        return try lock.withLock {
            if !replacingExisting {
                switch loadLocked(quarantineCorrupted: false) {
                case .none:
                    break
                case .pending(let existing):
                    if !existing.isAllConfirmed {
                        throw PendingSendStoreError.existingUnfinished(
                            batchID: existing.batchID,
                            remainingCount: existing.remainingCount
                        )
                    }
                case .corrupted:
                    throw PendingSendStoreError.corruptedRecord(
                        "偵測到無法讀取或已損毀的續傳紀錄，請先確認或放棄後再建立新傳送。"
                    )
                }
            }

            try writeAtomicallyLocked(record)
            return record
        }
    }

    @discardableResult
    public func markConfirmed(photoID: UUID, sha256: String) throws -> PendingSendRecord {
        let normalizedSHA = sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        return try lock.withLock {
            var record = try requirePendingRecordLocked()
            guard let index = record.items.firstIndex(where: { $0.photoID == photoID }) else {
                throw PendingSendStoreError.itemNotFound(photoID)
            }
            guard !record.items[index].isInvalid else {
                throw PendingSendStoreError.invalidItem(photoID)
            }
            guard let expectedSHA = record.items[index].selectedSHA256?.lowercased() else {
                throw PendingSendStoreError.invalidItem(photoID)
            }
            guard normalizedSHA == expectedSHA else {
                throw PendingSendStoreError.shaMismatch(
                    photoID: photoID,
                    expected: expectedSHA,
                    actual: normalizedSHA
                )
            }

            if record.items[index].confirmed {
                return record
            }

            record.items[index].confirmed = true
            try writeAtomicallyLocked(record)
            return record
        }
    }

    @discardableResult
    public func markInvalid(photoID: UUID, reason: String) throws -> PendingSendRecord {
        try markInvalid([photoID: reason])
    }

    @discardableResult
    public func markInvalid(_ reasonsByPhotoID: [UUID: String]) throws -> PendingSendRecord {
        guard !reasonsByPhotoID.isEmpty else {
            return try lock.withLock { try requirePendingRecordLocked() }
        }

        return try lock.withLock {
            var record = try requirePendingRecordLocked()
            var changed = false

            for (photoID, reason) in reasonsByPhotoID {
                guard let index = record.items.firstIndex(where: { $0.photoID == photoID }) else {
                    throw PendingSendStoreError.itemNotFound(photoID)
                }
                guard !record.items[index].confirmed else {
                    continue
                }
                let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedReason = trimmed.isEmpty ? "相片檔案遺失或已變更。" : trimmed
                if record.items[index].invalidReason != resolvedReason {
                    record.items[index].invalidReason = resolvedReason
                    changed = true
                }
            }

            if changed {
                try writeAtomicallyLocked(record)
            }
            return record
        }
    }

    @discardableResult
    public func useOriginal(for photoID: UUID, byteCount: Int) throws -> PendingSendRecord {
        try lock.withLock {
            var record = try requirePendingRecordLocked()
            guard let index = record.items.firstIndex(where: { $0.photoID == photoID }) else {
                throw PendingSendStoreError.itemNotFound(photoID)
            }
            guard !record.items[index].confirmed else {
                return record
            }

            record.items[index].variant = .original
            record.items[index].processedFilename = nil
            record.items[index].processedSHA256 = nil
            record.items[index].processedFingerprint = nil
            record.items[index].invalidReason = nil
            record.items[index].byteCount = max(0, byteCount)

            try writeAtomicallyLocked(record)
            return record
        }
    }

    @discardableResult
    public func remove<S: Sequence>(photoIDs: S) throws -> PendingSendRecord? where S.Element == UUID {
        let targetIDs = Set(photoIDs)
        return try lock.withLock {
            var record = try requirePendingRecordLocked()
            guard !targetIDs.isEmpty else {
                return record
            }
            record.items.removeAll { targetIDs.contains($0.photoID) }
            if record.items.isEmpty {
                try clearLocked()
                return nil
            }
            try writeAtomicallyLocked(record)
            return record
        }
    }

    public func clear() throws {
        try lock.withLock {
            try clearLocked()
        }
    }

    // MARK: - Private Helpers (must be called under lock)

    private func loadLocked(quarantineCorrupted: Bool) -> PendingSendLoadResult {
        guard fileManager.fileExists(atPath: fileURL.path) else {
            return .none
        }

        do {
            let data = try Data(contentsOf: fileURL)
            let record = try decoder.decode(PendingSendRecord.self, from: data)
            guard (1...PendingSendRecord.currentSchemaVersion).contains(record.schemaVersion) else {
                return handleCorruptedLocked(
                    reason: "續傳紀錄版本不受支援（v\(record.schemaVersion)）",
                    quarantine: quarantineCorrupted
                )
            }
            guard record.isValidStructure() else {
                return handleCorruptedLocked(
                    reason: "續傳紀錄內容格式無效或已損毀",
                    quarantine: quarantineCorrupted
                )
            }
            return .pending(record)
        } catch {
            return handleCorruptedLocked(
                reason: "續傳紀錄資料損毀或無法讀取",
                quarantine: quarantineCorrupted
            )
        }
    }

    private func handleCorruptedLocked(reason: String, quarantine: Bool) -> PendingSendLoadResult {
        guard quarantine else {
            return .corrupted(
                message: "\(reason)，無法自動載入待續傳清單。",
                backupURL: nil
            )
        }

        let movedBackupURL = backupCorruptedFileLocked()
        let backupNote = movedBackupURL.map { "，已備份至 \($0.lastPathComponent)" } ?? ""
        let message = "\(reason)\(backupNote)。請重新選擇相片再傳送。"
        return .corrupted(message: message, backupURL: movedBackupURL)
    }

    private func backupCorruptedFileLocked() -> URL? {
        guard fileManager.fileExists(atPath: fileURL.path) else {
            return nil
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let timestamp = formatter.string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        var backupURL = baseDirectory.appendingPathComponent("pending-send.corrupted.\(timestamp).json")
        if fileManager.fileExists(atPath: backupURL.path) {
            backupURL = baseDirectory.appendingPathComponent(
                "pending-send.corrupted.\(timestamp)-\(UUID().uuidString.prefix(8)).json"
            )
        }

        do {
            try fileManager.moveItem(at: fileURL, to: backupURL)
            return backupURL
        } catch {
            if let rawData = try? Data(contentsOf: fileURL) {
                do {
                    try rawData.write(to: backupURL, options: [.atomic])
                    try? fileManager.removeItem(at: fileURL)
                    return backupURL
                } catch {
                    return nil
                }
            }
            return nil
        }
    }

    private func requirePendingRecordLocked() throws -> PendingSendRecord {
        switch loadLocked(quarantineCorrupted: false) {
        case .none:
            throw PendingSendStoreError.noPendingRecord
        case .pending(let record):
            return record
        case .corrupted(let message, _):
            throw PendingSendStoreError.corruptedRecord(message)
        }
    }

    private func writeAtomicallyLocked(_ record: PendingSendRecord) throws {
        do {
            try fileManager.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
            let data = try encoder.encode(record)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])

            var resourceURL = fileURL
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            try resourceURL.setResourceValues(resourceValues)
        } catch let storeError as PendingSendStoreError {
            throw storeError
        } catch {
            throw PendingSendStoreError.persistenceFailed(error.localizedDescription)
        }
    }

    private func clearLocked() throws {
        guard fileManager.fileExists(atPath: fileURL.path) else {
            return
        }
        do {
            try fileManager.removeItem(at: fileURL)
        } catch {
            throw PendingSendStoreError.persistenceFailed(error.localizedDescription)
        }
    }
}
