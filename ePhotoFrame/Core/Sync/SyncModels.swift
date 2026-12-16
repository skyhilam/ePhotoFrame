import CryptoKit
import Foundation
import UIKit

/// 同步相片所選版本（原相或 AI 處理後版本）。
public enum SyncPhotoVariant: String, Codable, Equatable, Hashable, Sendable {
    case original
    case processed

    public var localizedTitle: String {
        switch self {
        case .original:
            return "原相"
        case .processed:
            return "AI 處理版"
        }
    }
}

/// 單張同步相片的 Manifest 項目描述，不含任何 API Key 或 Keychain 資料。
public struct SyncPhotoItem: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: UUID { photoID }
    public let photoID: UUID
    public let version: Int
    public let variant: SyncPhotoVariant
    public let sha256: String
    public let filename: String
    public let byteCount: Int

    public init(
        photoID: UUID,
        version: Int = 1,
        variant: SyncPhotoVariant,
        sha256: String,
        filename: String,
        byteCount: Int
    ) {
        self.photoID = photoID
        self.version = max(1, version)
        self.variant = variant
        self.sha256 = sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.filename = SyncPayload.sanitizeFilename(filename, fallbackPhotoID: photoID)
        self.byteCount = max(0, byteCount)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let photoID = try container.decode(UUID.self, forKey: .photoID)
        let version = try container.decode(Int.self, forKey: .version)
        let variant = try container.decode(SyncPhotoVariant.self, forKey: .variant)
        let sha256 = try container.decode(String.self, forKey: .sha256)
        let filename = try container.decode(String.self, forKey: .filename)
        let byteCount = try container.decodeIfPresent(Int.self, forKey: .byteCount) ?? 0

        self.init(
            photoID: photoID,
            version: version,
            variant: variant,
            sha256: sha256,
            filename: filename,
            byteCount: byteCount
        )
    }

    enum CodingKeys: String, CodingKey {
        case photoID = "photo_id"
        case version
        case variant
        case sha256
        case filename
        case byteCount = "byte_count"
    }
}

/// 相片同步 Manifest JSON 模型，只記錄相片識別碼、版本、variant、SHA-256、檔名、傳送裝置名稱與時間。
/// 結構上絕對唔包含任何 API Key 或 Keychain 內容。
public struct SyncPayload: Codable, Equatable, Hashable, Sendable {
    public static let currentVersion = 1

    public let version: Int
    public let transferID: UUID
    public let senderDeviceName: String
    public let sentAt: Date
    public let items: [SyncPhotoItem]

    public init(
        version: Int = SyncPayload.currentVersion,
        transferID: UUID = UUID(),
        senderDeviceName: String,
        sentAt: Date = Date(),
        items: [SyncPhotoItem]
    ) {
        self.version = max(1, version)
        self.transferID = transferID
        self.senderDeviceName = Self.sanitizeDeviceName(senderDeviceName)
        self.sentAt = sentAt
        self.items = items
    }

    /// 單張相片便利建構子。
    public init(
        photoID: UUID,
        itemVersion: Int = 1,
        variant: SyncPhotoVariant,
        sha256: String,
        filename: String,
        byteCount: Int,
        senderDeviceName: String,
        sentAt: Date = Date(),
        transferID: UUID = UUID(),
        manifestVersion: Int = SyncPayload.currentVersion
    ) {
        let item = SyncPhotoItem(
            photoID: photoID,
            version: itemVersion,
            variant: variant,
            sha256: sha256,
            filename: filename,
            byteCount: byteCount
        )
        self.init(
            version: manifestVersion,
            transferID: transferID,
            senderDeviceName: senderDeviceName,
            sentAt: sentAt,
            items: [item]
        )
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .version)
        guard (1...Self.currentVersion).contains(version) else {
            throw SyncError.invalidManifest
        }
        let transferID = try container.decode(UUID.self, forKey: .transferID)
        let senderDeviceName = try container.decode(String.self, forKey: .senderDeviceName)
        let sentAt = try container.decode(Date.self, forKey: .sentAt)
        let items = try container.decode([SyncPhotoItem].self, forKey: .items)
        guard !items.isEmpty else {
            throw SyncError.invalidManifest
        }

        self.init(
            version: version,
            transferID: transferID,
            senderDeviceName: senderDeviceName,
            sentAt: sentAt,
            items: items
        )
    }

    enum CodingKeys: String, CodingKey {
        case version
        case transferID = "transfer_id"
        case senderDeviceName = "sender_device_name"
        case sentAt = "sent_at"
        case items
    }

    public func encodedJSONData() throws -> Data {
        try Self.makeEncoder().encode(self)
    }

    public static func decodeJSON(from data: Data) throws -> SyncPayload {
        do {
            return try makeDecoder().decode(SyncPayload.self, from: data)
        } catch let error as SyncError {
            throw error
        } catch {
            throw SyncError.invalidManifest
        }
    }

    public static func sha256Hex(for data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    public static func isValidSHA256Hex(_ value: String) -> Bool {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.count == 64 else { return false }
        return normalized.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 48...57, 65...70, 97...102:
                return true
            default:
                return false
            }
        }
    }

    public static func sanitizeFilename(_ raw: String, fallbackPhotoID: UUID) -> String {
        let basename = (raw as NSString).lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = basename
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "\(fallbackPhotoID.uuidString).jpg"
        }
        return cleaned
    }

    public static func sanitizeDeviceName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "ePhotoFrame" : trimmed
    }

    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// 準備傳送的單張相片本機檔案配對。
public struct SyncStagedPhoto: Equatable, Sendable, Identifiable {
    public var id: UUID { item.photoID }
    public let item: SyncPhotoItem
    public let fileURL: URL

    public init(item: SyncPhotoItem, fileURL: URL) {
        self.item = item
        self.fileURL = fileURL
    }
}

/// 一次同步傳送批次（manifest + 對應本機相片檔案）。
public struct SyncTransferBatch: Equatable, Sendable {
    public let payload: SyncPayload
    public let stagedPhotos: [SyncStagedPhoto]

    public init(payload: SyncPayload, stagedPhotos: [SyncStagedPhoto]) {
        self.payload = payload
        self.stagedPhotos = stagedPhotos
    }

    public func stagedPhoto(for photoID: UUID) -> SyncStagedPhoto? {
        stagedPhotos.first { $0.item.photoID == photoID }
    }

    public func filtered(photoIDs: Set<UUID>, newTransferID: UUID = UUID()) -> SyncTransferBatch? {
        let matchingStaged = stagedPhotos.filter { photoIDs.contains($0.item.photoID) }
        guard !matchingStaged.isEmpty else { return nil }
        let matchingItems = matchingStaged.map(\.item)
        let filteredPayload = SyncPayload(
            version: payload.version,
            transferID: newTransferID,
            senderDeviceName: payload.senderDeviceName,
            sentAt: Date(),
            items: matchingItems
        )
        return SyncTransferBatch(payload: filteredPayload, stagedPhotos: matchingStaged)
    }
}

/// 同步傳送通道類型。
public enum SyncTransportKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case iCloudDrive
    case nearby

    public var displayName: String {
        switch self {
        case .iCloudDrive:
            return "iCloud 私有同步"
        case .nearby:
            return "附近裝置（點對點加密）"
        }
    }
}

/// 傳送或上載進度。
public struct SyncProgress: Equatable, Sendable {
    public let completedItems: Int
    public let totalItems: Int
    public let currentPhotoID: UUID?
    public let currentFilename: String?
    public let fractionCompleted: Double

    public init(
        completedItems: Int,
        totalItems: Int,
        currentPhotoID: UUID? = nil,
        currentFilename: String? = nil,
        fractionCompleted: Double? = nil
    ) {
        self.completedItems = max(0, completedItems)
        self.totalItems = max(0, totalItems)
        self.currentPhotoID = currentPhotoID
        self.currentFilename = currentFilename
        if let fractionCompleted {
            self.fractionCompleted = min(max(0.0, fractionCompleted), 1.0)
        } else if totalItems > 0 {
            self.fractionCompleted = min(max(0.0, Double(completedItems) / Double(totalItems)), 1.0)
        } else {
            self.fractionCompleted = 0.0
        }
    }
}

/// 單張失敗且可重試的同步項目。
public struct SyncFailedItem: Equatable, Hashable, Sendable, Identifiable {
    public var id: UUID { photoID }
    public let photoID: UUID
    public let filename: String
    public let reason: String

    public init(photoID: UUID, filename: String, reason: String) {
        self.photoID = photoID
        self.filename = filename
        self.reason = reason
    }
}

/// 明確分開的同步狀態，絕不混淆「已上載 iCloud」與「對方已確認收到」。
public enum SyncState: Equatable, Sendable {
    /// 尚未設定或未開始傳送
    case unconfigured
    /// 通道不可用（必須附帶原因，例如模擬器無權限、未登入 iCloud、未授權區域網絡）
    case unavailable(reason: String)
    /// 已排隊等待傳送或上載
    case queued(totalCount: Int)
    /// 傳送或上載進行中（附進度）
    case transferring(SyncProgress)
    /// 已上載至 iCloud Drive（僅代表雲端已有完整檔案，不代表 iPad 已下載確認）
    case uploadedToICloud(photoCount: Int, uploadedAt: Date)
    /// 對方裝置已驗證 SHA-256 並回傳逐張確認（ACK）
    case confirmedByPeer(peerName: String, photoCount: Int, confirmedAt: Date)
    /// 失敗或部分失敗，附帶原因、可重試項目清單及已成功張數
    case failed(reason: String, retryableItems: [SyncFailedItem], succeededPhotoIDs: [UUID])

    public var retryablePhotoIDs: [UUID] {
        switch self {
        case .failed(_, let retryableItems, _):
            return retryableItems.map(\.photoID)
        default:
            return []
        }
    }

    public var isBusy: Bool {
        switch self {
        case .queued, .transferring:
            return true
        default:
            return false
        }
    }

    public var localizedSummary: String {
        switch self {
        case .unconfigured:
            return "未設定同步"
        case .unavailable(let reason):
            return "無法使用：\(reason)"
        case .queued(let totalCount):
            return "排隊中（共 \(totalCount) 張相片）"
        case .transferring(let progress):
            let percent = Int((progress.fractionCompleted * 100).rounded())
            return "傳送中 \(progress.completedItems)/\(progress.totalItems)（\(percent)%）"
        case .uploadedToICloud(let photoCount, _):
            return "已上載到 iCloud（共 \(photoCount) 張），等待 iPad 下載匯入"
        case .confirmedByPeer(let peerName, let photoCount, _):
            return "「\(peerName)」已確認收到全部 \(photoCount) 張相片"
        case .failed(let reason, let retryableItems, let succeededPhotoIDs):
            if !succeededPhotoIDs.isEmpty {
                return "部分失敗（已成功 \(succeededPhotoIDs.count) 張，可重試 \(retryableItems.count) 張）：\(reason)"
            }
            return "傳送失敗（可重試 \(retryableItems.count) 張）：\(reason)"
        }
    }
}

/// 同步模組錯誤定義（香港繁體中文）。
public enum SyncError: LocalizedError, Equatable, Sendable {
    case unavailable(String)
    case noPhotosToSend
    case photoNotFound(UUID)
    case missingLocalFile(String)
    case invalidManifest
    case shaMismatch(expected: String, actual: String)
    case invalidImageData
    case peerNotSelected
    case rejectedByPeer
    case invitationTimedOut
    case disconnected(succeededCount: Int, failedCount: Int)
    case missingAck(photoID: UUID)
    case iCloudUploadIncomplete
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .unavailable(let reason):
            return reason
        case .noPhotosToSend:
            return "未有可供傳送的相片。"
        case .photoNotFound:
            return "找不到要傳送的相片。"
        case .missingLocalFile(let filename):
            return "找不到本機相片檔案（\(filename)）。"
        case .invalidManifest:
            return "同步清單（Manifest）格式無效或不受支援。"
        case .shaMismatch:
            return "相片檔案 SHA-256 校驗失敗，為確保完整性已拒絕匯入。"
        case .invalidImageData:
            return "接收到的檔案並非有效圖片格式。"
        case .peerNotSelected:
            return "請先明確揀選要傳送的目標裝置。"
        case .rejectedByPeer:
            return "對方已拒絕接收同步邀請。"
        case .invitationTimedOut:
            return "對方未於 60 秒內確認邀請，已自動取消。"
        case .disconnected(let succeededCount, let failedCount):
            return "裝置連線中途斷開（已確認 \(succeededCount) 張，失敗 \(failedCount) 張）。"
        case .missingAck:
            return "對方未回傳接收確認（ACK），未能確認已收到。"
        case .iCloudUploadIncomplete:
            return "檔案已寫入 iCloud 本機資料夾，但尚未確認上載完成。"
        case .cancelled:
            return "已取消同步傳送。"
        }
    }
}

/// 指定本機檔案與預期校驗值的傳送項目，支援在同一批內混合原相與修圖版且不依賴目前 AI 設定。
public struct SyncPhotoSelection: Equatable, Hashable, Sendable, Identifiable {
    public var id: UUID { photoID }
    public let photoID: UUID
    public let variant: SyncPhotoVariant
    public let filename: String
    public let expectedSHA256: String?

    public init(
        photoID: UUID,
        variant: SyncPhotoVariant,
        filename: String,
        expectedSHA256: String? = nil
    ) {
        self.photoID = photoID
        self.variant = variant
        self.filename = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = expectedSHA256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.expectedSHA256 = (normalized?.isEmpty == false) ? normalized : nil
    }
}

/// 分段串流計算後的單檔 SHA-256 與大小摘要。
public struct SyncFileDigest: Equatable, Sendable {
    public let sha256: String
    public let byteCount: Int

    public init(sha256: String, byteCount: Int) {
        self.sha256 = sha256.lowercased()
        self.byteCount = max(0, byteCount)
    }
}

/// 驗證指定檔案項目時發現的缺檔或內容變更原因。
public enum SyncSelectionIssueKind: Equatable, Sendable {
    case missingFile(filename: String)
    case fileChanged(filename: String, expectedSHA256: String, actualSHA256: String)
}

public struct SyncSelectionIssue: Equatable, Sendable, Identifiable {
    public var id: UUID { photoID }
    public let photoID: UUID
    public let variant: SyncPhotoVariant
    public let filename: String
    public let kind: SyncSelectionIssueKind

    public init(
        photoID: UUID,
        variant: SyncPhotoVariant,
        filename: String,
        kind: SyncSelectionIssueKind
    ) {
        self.photoID = photoID
        self.variant = variant
        self.filename = filename
        self.kind = kind
    }

    public var localizedReason: String {
        switch kind {
        case .missingFile(let filename):
            return variant == .processed
                ? "找不到已選的修圖檔案（\(filename)）。"
                : "找不到已選的原相檔案（\(filename)）。"
        case .fileChanged(let filename, _, _):
            return variant == .processed
                ? "已選的修圖檔案（\(filename)）內容已變更，請改用原相或移除此相片。"
                : "已選的原相檔案（\(filename)）內容已變更，請重新確認此相片。"
        }
    }
}

/// 指定檔案批次建構結果：包含可傳送的有效批次，以及缺檔或已變更項目的診斷結果。
public struct SyncPreparedSelectionBatch: Equatable, Sendable {
    public let batch: SyncTransferBatch?
    public let issues: [SyncSelectionIssue]

    public init(batch: SyncTransferBatch?, issues: [SyncSelectionIssue]) {
        self.batch = batch
        self.issues = issues
    }
}

/// 從 `LibraryStore` 依使用者開關與版本狀態安全組裝同步批次，絕不接觸 Keychain 或 API Key。
@MainActor
public enum SyncPayloadBuilder {
    nonisolated public static let streamingChunkSize = 256 * 1024

    private struct ResolvedFileTask: Sendable {
        let photoID: UUID
        let variant: SyncPhotoVariant
        let filename: String
        let fileURL: URL
        let expectedSHA256: String?
    }

    nonisolated public static func computeSHA256AndByteCount(
        forFileAt fileURL: URL,
        chunkSize: Int = streamingChunkSize
    ) throws -> SyncFileDigest {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            throw SyncError.missingLocalFile(fileURL.lastPathComponent)
        }

        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        let effectiveChunkSize = max(1024, chunkSize)
        var hasher = SHA256()
        var totalBytes = 0

        while true {
            let chunk: Data? = try autoreleasepool {
                try handle.read(upToCount: effectiveChunkSize)
            }
            guard let chunk, !chunk.isEmpty else {
                break
            }
            hasher.update(data: chunk)
            totalBytes += chunk.count
        }

        let digest = hasher.finalize()
            .map { String(format: "%02x", $0) }
            .joined()
        return SyncFileDigest(sha256: digest, byteCount: totalBytes)
    }

    public static func prepareBatch(
        from libraryStore: LibraryStore,
        photoIDs: [UUID]? = nil,
        variantOverride: SyncPhotoVariant? = nil,
        senderDeviceName: String? = nil
    ) throws -> SyncTransferBatch {
        let resolvedDeviceName = SyncPayload.sanitizeDeviceName(
            senderDeviceName ?? UIDevice.current.name
        )
        let tasks = try resolveTasks(
            from: libraryStore,
            photoIDs: photoIDs,
            variantOverride: variantOverride
        )

        var manifestItems: [SyncPhotoItem] = []
        var stagedPhotos: [SyncStagedPhoto] = []
        manifestItems.reserveCapacity(tasks.count)
        stagedPhotos.reserveCapacity(tasks.count)

        for task in tasks {
            let digest = try computeSHA256AndByteCount(forFileAt: task.fileURL)
            let item = SyncPhotoItem(
                photoID: task.photoID,
                version: task.variant == .processed ? 2 : 1,
                variant: task.variant,
                sha256: digest.sha256,
                filename: task.filename,
                byteCount: digest.byteCount
            )
            manifestItems.append(item)
            stagedPhotos.append(SyncStagedPhoto(item: item, fileURL: task.fileURL))
        }

        let payload = SyncPayload(
            senderDeviceName: resolvedDeviceName,
            sentAt: Date(),
            items: manifestItems
        )
        return SyncTransferBatch(payload: payload, stagedPhotos: stagedPhotos)
    }

    /// 於背景執行緒以 FileHandle 分段串流計算 SHA-256，避免將整批相片讀入主執行緒記憶體。
    public static func prepareBatchAsync(
        from libraryStore: LibraryStore,
        photoIDs: [UUID]? = nil,
        variantOverride: SyncPhotoVariant? = nil,
        senderDeviceName: String? = nil
    ) async throws -> SyncTransferBatch {
        let resolvedDeviceName = SyncPayload.sanitizeDeviceName(
            senderDeviceName ?? UIDevice.current.name
        )
        let tasks = try resolveTasks(
            from: libraryStore,
            photoIDs: photoIDs,
            variantOverride: variantOverride
        )
        return try await Task.detached(priority: .userInitiated) {
            try buildBatchOnBackground(
                tasks: tasks,
                senderDeviceName: resolvedDeviceName,
                transferID: UUID()
            )
        }.value
    }

    /// 依明確指定的檔案清單建構混合版本同步批次；缺檔或 SHA 不符的項目回報於 `issues`，絕不改用其他版本。
    public static func prepareValidatedBatch(
        selections: [SyncPhotoSelection],
        storage: any PhotoStoring,
        senderDeviceName: String? = nil,
        transferID: UUID = UUID()
    ) async -> SyncPreparedSelectionBatch {
        let resolvedDeviceName = SyncPayload.sanitizeDeviceName(
            senderDeviceName ?? UIDevice.current.name
        )

        var seen: Set<UUID> = []
        var tasks: [ResolvedFileTask] = []
        var earlyIssues: [SyncSelectionIssue] = []

        for selection in selections where seen.insert(selection.photoID).inserted {
            guard isSafeFilename(selection.filename) else {
                earlyIssues.append(SyncSelectionIssue(
                    photoID: selection.photoID,
                    variant: selection.variant,
                    filename: selection.filename,
                    kind: .missingFile(filename: selection.filename)
                ))
                continue
            }

            let fileURL: URL
            switch selection.variant {
            case .original:
                fileURL = storage.originalURL(for: selection.filename)
            case .processed:
                fileURL = storage.processedURL(for: selection.filename)
            }

            tasks.append(ResolvedFileTask(
                photoID: selection.photoID,
                variant: selection.variant,
                filename: selection.filename,
                fileURL: fileURL,
                expectedSHA256: selection.expectedSHA256
            ))
        }

        return await Task.detached(priority: .userInitiated) {
            buildSelectionBatchOnBackground(
                tasks: tasks,
                earlyIssues: earlyIssues,
                senderDeviceName: resolvedDeviceName,
                transferID: transferID
            )
        }.value
    }

    /// 嚴格建構指定檔案批次：若有缺檔或 SHA 不符項目立即拋出對應 `SyncError`。
    public static func prepareBatch(
        selections: [SyncPhotoSelection],
        storage: any PhotoStoring,
        senderDeviceName: String? = nil,
        transferID: UUID = UUID()
    ) async throws -> SyncTransferBatch {
        guard !selections.isEmpty else {
            throw SyncError.noPhotosToSend
        }

        let prepared = await prepareValidatedBatch(
            selections: selections,
            storage: storage,
            senderDeviceName: senderDeviceName,
            transferID: transferID
        )
        if let firstIssue = prepared.issues.first {
            switch firstIssue.kind {
            case .missingFile(let filename):
                throw SyncError.missingLocalFile(filename)
            case .fileChanged(_, let expected, let actual):
                throw SyncError.shaMismatch(expected: expected, actual: actual)
            }
        }
        guard let batch = prepared.batch else {
            throw SyncError.noPhotosToSend
        }
        return batch
    }

    nonisolated private static func buildBatchOnBackground(
        tasks: [ResolvedFileTask],
        senderDeviceName: String,
        transferID: UUID
    ) throws -> SyncTransferBatch {
        var manifestItems: [SyncPhotoItem] = []
        var stagedPhotos: [SyncStagedPhoto] = []
        manifestItems.reserveCapacity(tasks.count)
        stagedPhotos.reserveCapacity(tasks.count)

        for task in tasks {
            let digest: SyncFileDigest
            do {
                digest = try computeSHA256AndByteCount(forFileAt: task.fileURL)
            } catch {
                throw SyncError.missingLocalFile(task.filename)
            }
            let item = SyncPhotoItem(
                photoID: task.photoID,
                version: task.variant == .processed ? 2 : 1,
                variant: task.variant,
                sha256: digest.sha256,
                filename: task.filename,
                byteCount: digest.byteCount
            )
            manifestItems.append(item)
            stagedPhotos.append(SyncStagedPhoto(item: item, fileURL: task.fileURL))
        }

        let payload = SyncPayload(
            transferID: transferID,
            senderDeviceName: senderDeviceName,
            sentAt: Date(),
            items: manifestItems
        )
        return SyncTransferBatch(payload: payload, stagedPhotos: stagedPhotos)
    }

    nonisolated private static func buildSelectionBatchOnBackground(
        tasks: [ResolvedFileTask],
        earlyIssues: [SyncSelectionIssue],
        senderDeviceName: String,
        transferID: UUID
    ) -> SyncPreparedSelectionBatch {
        var manifestItems: [SyncPhotoItem] = []
        var stagedPhotos: [SyncStagedPhoto] = []
        var issues = earlyIssues

        for task in tasks {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: task.fileURL.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue else {
                issues.append(SyncSelectionIssue(
                    photoID: task.photoID,
                    variant: task.variant,
                    filename: task.filename,
                    kind: .missingFile(filename: task.filename)
                ))
                continue
            }

            let digest: SyncFileDigest
            do {
                digest = try computeSHA256AndByteCount(forFileAt: task.fileURL)
            } catch {
                issues.append(SyncSelectionIssue(
                    photoID: task.photoID,
                    variant: task.variant,
                    filename: task.filename,
                    kind: .missingFile(filename: task.filename)
                ))
                continue
            }

            if let expectedSHA = task.expectedSHA256,
               digest.sha256.lowercased() != expectedSHA.lowercased() {
                issues.append(SyncSelectionIssue(
                    photoID: task.photoID,
                    variant: task.variant,
                    filename: task.filename,
                    kind: .fileChanged(
                        filename: task.filename,
                        expectedSHA256: expectedSHA.lowercased(),
                        actualSHA256: digest.sha256.lowercased()
                    )
                ))
                continue
            }

            let item = SyncPhotoItem(
                photoID: task.photoID,
                version: task.variant == .processed ? 2 : 1,
                variant: task.variant,
                sha256: digest.sha256,
                filename: task.filename,
                byteCount: digest.byteCount
            )
            manifestItems.append(item)
            stagedPhotos.append(SyncStagedPhoto(item: item, fileURL: task.fileURL))
        }

        guard !stagedPhotos.isEmpty else {
            return SyncPreparedSelectionBatch(batch: nil, issues: issues)
        }

        let payload = SyncPayload(
            transferID: transferID,
            senderDeviceName: senderDeviceName,
            sentAt: Date(),
            items: manifestItems
        )
        return SyncPreparedSelectionBatch(
            batch: SyncTransferBatch(payload: payload, stagedPhotos: stagedPhotos),
            issues: issues
        )
    }

    private static func resolveTasks(
        from libraryStore: LibraryStore,
        photoIDs: [UUID]?,
        variantOverride: SyncPhotoVariant?
    ) throws -> [ResolvedFileTask] {
        let targetPhotos: [Photo]
        if let photoIDs {
            var seen: Set<UUID> = []
            var resolved: [Photo] = []
            for id in photoIDs where seen.insert(id).inserted {
                guard let match = libraryStore.photos.first(where: { $0.id == id }) else {
                    throw SyncError.photoNotFound(id)
                }
                resolved.append(match)
            }
            targetPhotos = resolved
        } else {
            targetPhotos = libraryStore.photos
        }

        guard !targetPhotos.isEmpty else {
            throw SyncError.noPhotosToSend
        }

        let storage = libraryStore.storage
        let masterEnabled = libraryStore.aiSettings.masterEnabled
        var tasks: [ResolvedFileTask] = []
        tasks.reserveCapacity(targetPhotos.count)

        for photo in targetPhotos {
            let selection = try resolveFile(
                for: photo,
                storage: storage,
                masterEnabled: masterEnabled,
                variantOverride: variantOverride
            )
            tasks.append(ResolvedFileTask(
                photoID: photo.id,
                variant: selection.variant,
                filename: selection.filename,
                fileURL: selection.fileURL,
                expectedSHA256: nil
            ))
        }
        return tasks
    }

    private static func isSafeFilename(_ raw: String) -> Bool {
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

    private static func resolveFile(
        for photo: Photo,
        storage: any PhotoStoring,
        masterEnabled: Bool,
        variantOverride: SyncPhotoVariant?
    ) throws -> (variant: SyncPhotoVariant, filename: String, fileURL: URL) {
        switch variantOverride {
        case .original:
            break
        case .processed:
            guard let processedFilename = photo.processedFilename,
                  !processedFilename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw SyncError.missingLocalFile("\(photo.id.uuidString)-processed")
            }
            let processedURL = storage.processedURL(for: processedFilename)
            guard storage.processedFileExists(filename: processedFilename),
                  FileManager.default.fileExists(atPath: processedURL.path) else {
                throw SyncError.missingLocalFile(processedFilename)
            }
            return (.processed, processedFilename, processedURL)
        case nil:
            if let processedFilename = photo.defaultProcessedFilename(masterEnabled: masterEnabled),
               !processedFilename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               storage.processedFileExists(filename: processedFilename) {
                let processedURL = storage.processedURL(for: processedFilename)
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: processedURL.path, isDirectory: &isDirectory),
                   !isDirectory.boolValue {
                    return (.processed, processedFilename, processedURL)
                }
            }
        }

        let originalURL = storage.originalURL(for: photo.originalFilename)
        guard FileManager.default.fileExists(atPath: originalURL.path) else {
            throw SyncError.missingLocalFile(photo.originalFilename)
        }
        return (.original, photo.originalFilename, originalURL)
    }
}
