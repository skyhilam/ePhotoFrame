import Foundation
import XCTest
@testable import ePhotoFrame

@MainActor
final class PendingSendStoreTests: XCTestCase {
    private var tempDir: URL!
    private var storage: PhotoStorage!
    private var store: PendingSendStore!

    override func setUp() async throws {
        tempDir = try TestFixtures.makeTemporaryDirectory(prefix: "PendingSendStoreTests")
        storage = PhotoStorage(baseDirectory: tempDir)
        store = PendingSendStore(storage: storage)
    }

    override func tearDown() async throws {
        if let tempDir {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tempDir.path)
            if FileManager.default.fileExists(atPath: store.fileURL.path) {
                try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.fileURL.path)
            }
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func makeSampleItems() -> [PendingSendItem] {
        let id1 = UUID()
        let id2 = UUID()
        let origSHA1 = SyncPayload.sha256Hex(for: Data("orig-1".utf8))
        let procSHA1 = SyncPayload.sha256Hex(for: Data("proc-1".utf8))
        let origSHA2 = SyncPayload.sha256Hex(for: Data("orig-2".utf8))
        return [
            PendingSendItem(
                photoID: id1,
                variant: .processed,
                originalFilename: "\(id1.uuidString).jpg",
                originalSHA256: origSHA1,
                processedFilename: "\(id1.uuidString)-fp1.jpg",
                processedSHA256: procSHA1,
                processedFingerprint: "fp-v1-abc",
                byteCount: 2048,
                confirmed: false
            ),
            PendingSendItem(
                photoID: id2,
                variant: .original,
                originalFilename: "\(id2.uuidString).jpg",
                originalSHA256: origSHA2,
                processedFilename: "should-be-ignored-for-original.jpg",
                processedSHA256: procSHA1,
                processedFingerprint: "should-be-nil",
                byteCount: 1024,
                confirmed: false
            )
        ]
    }

    func testCreatePersistsPrivatelyExcludedFromBackupWithoutSensitiveMetadata() throws {
        XCTAssertEqual(store.load(), .none)

        let items = makeSampleItems()
        let created = try store.create(
            items: items,
            createdAt: Date(timeIntervalSince1970: 1_790_000_000)
        )
        XCTAssertEqual(created.schemaVersion, PendingSendRecord.currentSchemaVersion)
        XCTAssertEqual(created.items.count, 2)
        XCTAssertEqual(created.items[0].variant, .processed)
        XCTAssertEqual(created.items[1].variant, .original)
        XCTAssertNil(created.items[1].processedFilename)
        XCTAssertNil(created.items[1].processedSHA256)
        XCTAssertNil(created.items[1].processedFingerprint)

        // 檔案位於本機相庫私有目錄且設為 isExcludedFromBackup
        XCTAssertEqual(store.fileURL.deletingLastPathComponent(), storage.baseDirectory)
        let resourceValues = try store.fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(resourceValues.isExcludedFromBackup, true)

        // 不可包含 API Key、prompt、邀請權限、peer 名稱或識別碼
        let rawJSON = try XCTUnwrap(String(data: try Data(contentsOf: store.fileURL), encoding: .utf8))
        XCTAssertFalse(rawJSON.localizedCaseInsensitiveContains("apiKey"))
        XCTAssertFalse(rawJSON.localizedCaseInsensitiveContains("api_key"))
        XCTAssertFalse(rawJSON.localizedCaseInsensitiveContains("prompt"))
        XCTAssertFalse(rawJSON.localizedCaseInsensitiveContains("peer"))
        XCTAssertFalse(rawJSON.localizedCaseInsensitiveContains("invitation"))
        XCTAssertFalse(rawJSON.localizedCaseInsensitiveContains("destination"))

        // 重新建立 store 應可完整還原原次序與欄位
        let reopened = PendingSendStore(baseDirectory: tempDir)
        guard case .pending(let loaded) = reopened.load() else {
            return XCTFail("Expected .pending record after reopen")
        }
        XCTAssertEqual(loaded, created)
    }

    func testCreateRefusesOverwriteWhenUnfinishedUnlessReplacingExisting() throws {
        let items1 = makeSampleItems()
        let first = try store.create(items: items1)

        let items2 = [makeSampleItems()[1]]
        XCTAssertThrowsError(try store.create(items: items2)) { error in
            XCTAssertEqual(
                error as? PendingSendStoreError,
                .existingUnfinished(batchID: first.batchID, remainingCount: 2)
            )
        }

        // 未完成紀錄仍完好保留
        if case .pending(let retained) = store.load() {
            XCTAssertEqual(retained.batchID, first.batchID)
        } else {
            XCTFail("Expected original pending record to remain intact")
        }

        let replaced = try store.create(items: items2, replacingExisting: true)
        XCTAssertNotEqual(replaced.batchID, first.batchID)
        XCTAssertEqual(replaced.items.count, 1)
    }

    func testMarkConfirmedValidatesSelectedVariantSHAAndPersistsImmediately() throws {
        let items = makeSampleItems()
        let processedItem = items[0]
        let originalItem = items[1]
        _ = try store.create(items: items)

        // 選修圖版時若傳來原相 SHA 必須拒絕且不改確認狀態
        XCTAssertThrowsError(
            try store.markConfirmed(photoID: processedItem.photoID, sha256: processedItem.originalSHA256)
        ) { error in
            guard case PendingSendStoreError.shaMismatch = error else {
                return XCTFail("Expected shaMismatch, got \(error)")
            }
        }

        // 不屬於此批的 photoID 必須拒絕
        XCTAssertThrowsError(
            try store.markConfirmed(photoID: UUID(), sha256: originalItem.originalSHA256)
        ) { error in
            guard case PendingSendStoreError.itemNotFound = error else {
                return XCTFail("Expected itemNotFound, got \(error)")
            }
        }

        // 傳入正確的修圖版 SHA（即使大小寫混合）應立即寫入磁碟
        let procSHA = try XCTUnwrap(processedItem.processedSHA256)
        let afterFirst = try store.markConfirmed(photoID: processedItem.photoID, sha256: procSHA.uppercased())
        XCTAssertEqual(afterFirst.confirmedCount, 1)
        XCTAssertEqual(afterFirst.remainingCount, 1)

        // 模擬立即重開新 store
        let reopened = PendingSendStore(baseDirectory: tempDir)
        guard case .pending(let reloaded) = reopened.load() else {
            return XCTFail("Expected persisted confirmation")
        }
        XCTAssertEqual(reloaded.items[0].confirmed, true)
        XCTAssertEqual(reloaded.items[1].confirmed, false)
    }

    func testMarkInvalidUseOriginalRemoveAndClearPreserveLibraryFiles() throws {
        let img = TestFixtures.makeImageData(width: 120, height: 90, color: .red)
        let library = LibraryStore(storage: storage)
        let added = try library.add(imageDataList: [img])
        let photo = added[0]
        let origURL = storage.originalURL(for: photo.originalFilename)
        let procName = try storage.saveProcessed(
            data: img, photoID: photo.id, fingerprint: "fp-test", fileExtension: "jpg"
        )
        let procURL = storage.processedURL(for: procName)

        let items = makeSampleItems()
        let firstID = items[0].photoID
        let secondID = items[1].photoID
        _ = try store.create(items: items)

        let invalidated = try store.markInvalid(photoID: firstID, reason: "修圖檔案遺失")
        XCTAssertEqual(invalidated.invalidItems.count, 1)
        XCTAssertEqual(invalidated.invalidItems.first?.photoID, firstID)

        let switched = try store.useOriginal(for: firstID, byteCount: 777)
        XCTAssertEqual(switched.items[0].variant, .original)
        XCTAssertNil(switched.items[0].processedFilename)
        XCTAssertNil(switched.items[0].processedSHA256)
        XCTAssertNil(switched.items[0].processedFingerprint)
        XCTAssertNil(switched.items[0].invalidReason)
        XCTAssertEqual(switched.items[0].byteCount, 777)

        let removedOne = try store.remove(photoIDs: [firstID])
        XCTAssertEqual(removedOne?.items.map(\.photoID), [secondID])

        // 移除最後一張應自動清除檔案
        let removedAll = try store.remove(photoIDs: [secondID])
        XCTAssertNil(removedAll)
        XCTAssertEqual(store.load(), .none)

        // 重建再明確 clear()：只刪紀錄，不動相庫或相片檔案
        _ = try store.create(items: items)
        try store.clear()
        XCTAssertEqual(store.load(), .none)
        XCTAssertTrue(FileManager.default.fileExists(atPath: origURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: procURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: storage.libraryFileURL.path))
    }

    func testCorruptedOrUnsupportedRecordMovesAsideBackupAndReportsSafely() throws {
        // 1. 損毀 JSON
        let badBytes = Data("{ not valid json !!!".utf8)
        try badBytes.write(to: store.fileURL, options: [.atomic])

        guard case .corrupted(let message, let backupURL) = store.load() else {
            return XCTFail("Expected .corrupted for invalid JSON")
        }
        XCTAssertFalse(message.isEmpty)
        XCTAssertFalse(message.contains(tempDir.path))
        let unwrappedBackup = try XCTUnwrap(backupURL)
        XCTAssertTrue(unwrappedBackup.lastPathComponent.hasPrefix("pending-send.corrupted."))
        XCTAssertEqual(try Data(contentsOf: unwrappedBackup), badBytes)
        XCTAssertEqual(store.load(), .none)

        // 2. 不受支援的 schemaVersion
        let unsupportedJSON = """
        {
          "schema_version": 99,
          "batch_id": "\(UUID().uuidString)",
          "created_at": "2026-12-16T00:00:00Z",
          "items": []
        }
        """.data(using: .utf8)!
        try unsupportedJSON.write(to: store.fileURL, options: [.atomic])

        guard case .corrupted(let vMsg, let vBackup) = store.load() else {
            return XCTFail("Expected .corrupted for unsupported version")
        }
        XCTAssertTrue(vMsg.contains("99"))
        XCTAssertNotNil(vBackup)
    }

    func testCreateFailureThrowsPersistenceErrorSafely() throws {
        // 用一般檔案佔用 baseDirectory 路徑模擬寫入失敗
        let blockingFile = tempDir.appendingPathComponent("not-a-directory")
        try Data("block".utf8).write(to: blockingFile, options: [.atomic])
        let failingStore = PendingSendStore(baseDirectory: blockingFile)

        XCTAssertThrowsError(try failingStore.create(items: makeSampleItems())) { error in
            guard case PendingSendStoreError.persistenceFailed(let detail) = error,
                  let storeError = error as? PendingSendStoreError else {
                return XCTFail("Expected PendingSendStoreError.persistenceFailed, got \(error)")
            }
            XCTAssertFalse(detail.isEmpty)
            let description = storeError.errorDescription ?? ""
            XCTAssertFalse(description.isEmpty)
            XCTAssertFalse(description.contains("已停止傳送"))
            XCTAssertTrue(description.contains("未能寫入本機續傳紀錄"))
        }
    }
}
