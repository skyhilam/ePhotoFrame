import ImageIO
import XCTest
@testable import ePhotoFrame

@MainActor
final class PhotoStorageTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = try TestFixtures.makeTemporaryDirectory(prefix: "PhotoStorageTests")
    }

    override func tearDown() async throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testPersistencePreservesOriginalBytesSeparateProcessedFileAndSelection() throws {
        let storage = PhotoStorage(baseDirectory: tempDir)
        let store = LibraryStore(storage: storage)

        let rawBytes = TestFixtures.makeImageData(width: 640, height: 480, color: .cyan, format: .png)
        let rawBytes2 = TestFixtures.makeImageData(width: 800, height: 450, color: .magenta, format: .jpeg)
        let added = try store.add(imageDataList: [rawBytes, rawBytes2])

        // 選取第二張並寫入處理版本及個別設定
        store.select(id: added[1].id)
        store.setOption(photo: added[1].id, option: .pose, value: false)
        store.setMaster(false)

        let processedBytes = TestFixtures.makeImageData(width: 800, height: 600, color: .white, format: .jpeg)
        let processedName = try storage.saveProcessed(
            data: processedBytes,
            photoID: added[1].id,
            fingerprint: "abcdef1234567890",
            fileExtension: "jpg"
        )
        store.attachProcessedResult(
            photoID: added[1].id,
            processedFilename: processedName,
            fingerprint: "abcdef1234567890"
        )

        // 確認檔案結構與原相 bytes 原封不動
        XCTAssertTrue(FileManager.default.fileExists(atPath: storage.libraryFileURL.path))
        XCTAssertEqual(try storage.loadOriginalData(filename: added[0].originalFilename), rawBytes)
        XCTAssertEqual(try storage.loadOriginalData(filename: added[1].originalFilename), rawBytes2)
        XCTAssertEqual(try storage.loadProcessedData(filename: processedName), processedBytes)
        XCTAssertNotEqual(storage.originalURL(for: added[1].originalFilename), storage.processedURL(for: processedName))

        // 重開另一個 LibraryStore 驗證狀態與 selection 還原
        let reopenedStorage = PhotoStorage(baseDirectory: tempDir)
        let reopenedStore = LibraryStore(storage: reopenedStorage)
        XCTAssertNil(reopenedStore.storageError)
        XCTAssertEqual(reopenedStore.photos.count, 2)
        XCTAssertEqual(reopenedStore.selectedPhotoID, added[1].id)
        XCTAssertEqual(reopenedStore.aiSettings.masterEnabled, false)
        XCTAssertEqual(reopenedStore.photos[1].options.pose, false)
        XCTAssertTrue(reopenedStore.photos[1].isCustomized)
        XCTAssertEqual(reopenedStore.photos[1].processedFilename, processedName)
        XCTAssertEqual(reopenedStore.photos[1].processedFingerprint, "abcdef1234567890")
    }

    func testCorruptedJSONIsBackedUpAndStartsEmptyWithError() throws {
        let storage = PhotoStorage(baseDirectory: tempDir)
        let badJSON = Data("{ corrupted json !!!".utf8)
        try badJSON.write(to: storage.libraryFileURL, options: [.atomic])

        let recoveredStore = LibraryStore(storage: storage)
        XCTAssertTrue(recoveredStore.photos.isEmpty)
        XCTAssertNil(recoveredStore.selectedPhotoID)
        XCTAssertNotNil(recoveredStore.storageError)

        // 確認壞檔已被備份保留
        let contents = try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
        let backupFiles = contents.filter { $0.lastPathComponent.hasPrefix("library.corrupted.") }
        XCTAssertEqual(backupFiles.count, 1)
        XCTAssertEqual(try Data(contentsOf: backupFiles[0]), badJSON)
    }

    func testThumbnailDownsamplingRespectsMaxPixelSize() throws {
        let storage = PhotoStorage(baseDirectory: tempDir)
        let store = LibraryStore(storage: storage)
        let largeBytes = TestFixtures.makeImageData(width: 1200, height: 900, color: .brown, format: .jpeg)
        let added = try store.add(imageDataList: [largeBytes])

        let thumb = storage.thumbnail(
            for: added[0].originalFilename,
            isProcessed: false,
            maxPixelSize: 160
        )
        XCTAssertNotNil(thumb)
        XCTAssertLessThanOrEqual(max(thumb?.width ?? 999, thumb?.height ?? 999), 160)
    }

    func testLaunchArgumentsResolveEphemeralAndCustomStorageDirectories() {
        let custom = ePhotoFrameApp.resolveStorageDirectory(arguments: ["app", "--storage-dir", "/tmp/epf-custom"])
        XCTAssertEqual(custom.path, "/tmp/epf-custom")

        let ephemeral1 = ePhotoFrameApp.resolveStorageDirectory(arguments: ["app", "--ephemeral-storage"])
        let ephemeral2 = ePhotoFrameApp.resolveStorageDirectory(arguments: ["app", "--ephemeral-storage"])
        XCTAssertNotEqual(ephemeral1, ephemeral2)
        XCTAssertTrue(ephemeral1.lastPathComponent.hasPrefix("ePhotoFrame-ephemeral-"))
    }

    func testImageMetadataRespectsExifOrientationForFourByThreeCheck() throws {
        // 建立 400x300 JPEG 並寫入 EXIF 方向 6（直向旋轉 90 度，實際顯示為 300x400 直相）
        let rawJPEG = TestFixtures.makeImageData(width: 400, height: 300, color: .systemBlue, format: .jpeg)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(rawJPEG as CFData, nil))
        let uti = try XCTUnwrap(CGImageSourceGetType(source))
        let outData = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(outData, uti, 1, nil))
        let props: [CFString: Any] = [kCGImagePropertyOrientation: 6]
        CGImageDestinationAddImageFromSource(dest, source, 0, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))

        let dims = try XCTUnwrap(ImageMetadata.dimensions(of: outData as Data))
        XCTAssertEqual(dims.width, 300)
        XCTAssertEqual(dims.height, 400)
        XCTAssertFalse(dims.isFourByThree)
    }

    func testCleanupUnreferencedFilesPreservesPendingSendFilesAndConservativelySkipsWhenUnreadable() throws {
        let storage = PhotoStorage(baseDirectory: tempDir)
        let pendingStore = PendingSendStore(storage: storage)

        let origKeepID = UUID()
        let origDropID = UUID()
        let img1 = TestFixtures.makeImageData(width: 120, height: 90, color: .red)
        let img2 = TestFixtures.makeImageData(width: 120, height: 90, color: .blue)
        let procKeep = TestFixtures.makeImageData(width: 160, height: 120, color: .green)
        let procDrop = TestFixtures.makeImageData(width: 160, height: 120, color: .yellow)

        let origKeepName = try storage.saveOriginal(data: img1, preferredExtension: "jpg", id: origKeepID)
        let origDropName = try storage.saveOriginal(data: img2, preferredExtension: "jpg", id: origDropID)
        let procKeepName = try storage.saveProcessed(
            data: procKeep, photoID: origKeepID, fingerprint: "fp-keep", fileExtension: "jpg"
        )
        let procDropName = try storage.saveProcessed(
            data: procDrop, photoID: origDropID, fingerprint: "fp-drop", fileExtension: "jpg"
        )

        _ = try pendingStore.create(items: [
            PendingSendItem(
                photoID: origKeepID,
                variant: .processed,
                originalFilename: origKeepName,
                originalSHA256: SyncPayload.sha256Hex(for: img1),
                processedFilename: procKeepName,
                processedSHA256: SyncPayload.sha256Hex(for: procKeep),
                processedFingerprint: "fp-keep",
                byteCount: procKeep.count,
                confirmed: false
            )
        ])

        // 即使 LibraryStore 不再引用 origKeepName / procKeepName，清理亦必須保留續傳引用檔
        storage.cleanupUnreferencedFiles(referencedOriginals: [], referencedProcessed: [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: storage.originalURL(for: origKeepName).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: storage.processedURL(for: procKeepName).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.originalURL(for: origDropName).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.processedURL(for: procDropName).path))

        // 新增一個未被引用的 processed 檔，並將 pending-send.json 設為損毀／不可讀
        let extraProcName = try storage.saveProcessed(
            data: procDrop, photoID: UUID(), fingerprint: "fp-extra", fileExtension: "jpg"
        )
        try Data("{ corrupted".utf8).write(to: pendingStore.fileURL, options: [.atomic])

        storage.cleanupUnreferencedFiles(referencedOriginals: [], referencedProcessed: [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: storage.processedURL(for: procKeepName).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: storage.processedURL(for: extraProcName).path))
        // 清理過程中不可搬走或刪除損毀的續傳紀錄，以便 UI 之後載入提示使用者
        XCTAssertTrue(FileManager.default.fileExists(atPath: pendingStore.fileURL.path))
    }
}
