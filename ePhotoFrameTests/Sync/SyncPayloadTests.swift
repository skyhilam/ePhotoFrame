import XCTest
@testable import ePhotoFrame

@MainActor
final class SyncPayloadTests: XCTestCase {
    private var tempDir: URL!
    private var storage: PhotoStorage!
    private var libraryStore: LibraryStore!

    override func setUp() async throws {
        tempDir = try TestFixtures.makeTemporaryDirectory(prefix: "SyncPayloadTests")
        storage = PhotoStorage(baseDirectory: tempDir)
        libraryStore = LibraryStore(storage: storage)
    }

    override func tearDown() async throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testManifestEncodingDecodingRoundTripAndSanitizesPathTraversal() throws {
        let photoID = UUID()
        let transferID = UUID()
        let sentAt = Date(timeIntervalSince1970: 1_790_000_000)
        let data = TestFixtures.makeImageData(width: 400, height: 300, color: .systemBlue)
        let expectedSHA = SyncPayload.sha256Hex(for: data)

        let payload = SyncPayload(
            photoID: photoID,
            itemVersion: 2,
            variant: .processed,
            sha256: expectedSHA.uppercased(),
            filename: "../../etc/evil-photo.jpg",
            byteCount: data.count,
            senderDeviceName: "  Jason 的 iPhone  ",
            sentAt: sentAt,
            transferID: transferID
        )

        let encoded = try payload.encodedJSONData()
        let decoded = try SyncPayload.decodeJSON(from: encoded)

        XCTAssertEqual(decoded.version, SyncPayload.currentVersion)
        XCTAssertEqual(decoded.transferID, transferID)
        XCTAssertEqual(decoded.senderDeviceName, "Jason 的 iPhone")
        XCTAssertEqual(decoded.sentAt, sentAt)
        XCTAssertEqual(decoded.items.count, 1)

        let item = try XCTUnwrap(decoded.items.first)
        XCTAssertEqual(item.photoID, photoID)
        XCTAssertEqual(item.version, 2)
        XCTAssertEqual(item.variant, .processed)
        XCTAssertEqual(item.sha256, expectedSHA)
        XCTAssertEqual(item.filename, "evil-photo.jpg")
        XCTAssertFalse(item.filename.contains(".."))
        XCTAssertFalse(item.filename.contains("/"))
        XCTAssertEqual(item.byteCount, data.count)

        let rawJSON = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertTrue(rawJSON.contains("\"photo_id\""))
        XCTAssertTrue(rawJSON.contains("\"version\""))
        XCTAssertTrue(rawJSON.contains("\"variant\""))
        XCTAssertTrue(rawJSON.contains("\"sha256\""))
        XCTAssertTrue(rawJSON.contains("\"filename\""))
        XCTAssertTrue(rawJSON.contains("\"sender_device_name\""))
        XCTAssertTrue(rawJSON.contains("\"sent_at\""))
    }

    func testManifestDecodingRejectsUnsupportedVersionOrEmptyItems() throws {
        let badVersionJSON = """
        {
          "version": 99,
          "transfer_id": "\(UUID().uuidString)",
          "sender_device_name": "iPhone",
          "sent_at": "2026-12-15T10:00:00Z",
          "items": []
        }
        """.data(using: .utf8)!

        XCTAssertThrowsError(try SyncPayload.decodeJSON(from: badVersionJSON)) { error in
            XCTAssertEqual(error as? SyncError, .invalidManifest)
        }
    }

    func testPayloadNeverContainsAPIKeyOrKeychainContent() throws {
        let sentinelAPIKey = "AIza-SECRET-KEYCHAIN-DO-NOT-SYNC-987654"
        let keyStore = InMemoryAPIKeyStore()
        try keyStore.saveAPIKey(sentinelAPIKey)
        XCTAssertEqual(try keyStore.loadAPIKey(), sentinelAPIKey)

        let original = TestFixtures.makeImageData(width: 600, height: 400, color: .systemTeal)
        let processed = TestFixtures.makeImageData(width: 800, height: 600, color: .systemYellow)
        let added = try libraryStore.add(imageDataList: [original])
        let photoID = added[0].id
        let processedName = try storage.saveProcessed(
            data: processed,
            photoID: photoID,
            fingerprint: "fp-test-001",
            fileExtension: "jpg"
        )
        libraryStore.attachProcessedResult(
            photoID: photoID,
            processedFilename: processedName,
            fingerprint: "fp-test-001"
        )

        let batch = try SyncPayloadBuilder.prepareBatch(
            from: libraryStore,
            senderDeviceName: "iPhone 17 Pro"
        )
        let jsonData = try batch.payload.encodedJSONData()
        let jsonString = try XCTUnwrap(String(data: jsonData, encoding: .utf8))

        XCTAssertFalse(jsonString.contains(sentinelAPIKey))
        XCTAssertFalse(jsonString.localizedCaseInsensitiveContains("apiKey"))
        XCTAssertFalse(jsonString.localizedCaseInsensitiveContains("api_key"))
        XCTAssertFalse(jsonString.localizedCaseInsensitiveContains("keychain"))
        XCTAssertFalse(jsonString.localizedCaseInsensitiveContains("gemini"))

        let controlData = try SyncPayload.makeEncoder().encode(NearbyControlMessage.manifest(batch.payload))
        let controlString = try XCTUnwrap(String(data: controlData, encoding: .utf8))
        XCTAssertFalse(controlString.contains(sentinelAPIKey))
    }

    func testPayloadBuilderSelectsProcessedWhenAIEnabledAndOriginalWhenDisabled() throws {
        let original = TestFixtures.makeImageData(width: 400, height: 225, color: .red)
        let processed = TestFixtures.makeImageData(width: 400, height: 300, color: .green)

        let added = try libraryStore.add(imageDataList: [original])
        let photoID = added[0].id
        let procName = try storage.saveProcessed(
            data: processed,
            photoID: photoID,
            fingerprint: "fp-xyz",
            fileExtension: "jpg"
        )
        libraryStore.attachProcessedResult(photoID: photoID, processedFilename: procName, fingerprint: "fp-xyz")

        // AI 開啟且有處理版本 -> 傳送 processed
        let processedBatch = try SyncPayloadBuilder.prepareBatch(from: libraryStore)
        XCTAssertEqual(processedBatch.payload.items.first?.variant, .processed)
        XCTAssertEqual(
            processedBatch.payload.items.first?.sha256,
            SyncPayload.sha256Hex(for: processed)
        )

        // 關閉 AI 總開關 -> 直接傳送原相
        libraryStore.setMaster(false)
        let originalBatch = try SyncPayloadBuilder.prepareBatch(from: libraryStore)
        XCTAssertEqual(originalBatch.payload.items.first?.variant, .original)
        XCTAssertEqual(
            originalBatch.payload.items.first?.sha256,
            SyncPayload.sha256Hex(for: original)
        )
    }
}
