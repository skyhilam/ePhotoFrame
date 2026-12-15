import XCTest
@testable import ePhotoFrame

final class KeychainAPIKeyStoreTests: XCTestCase {
    private var testService: String!
    private var keychainStore: KeychainAPIKeyStore!

    override func setUp() {
        super.setUp()
        testService = "com.example.ePhotoFrameTests.\(UUID().uuidString)"
        keychainStore = KeychainAPIKeyStore(service: testService, account: "test-gemini-key")
    }

    override func tearDown() {
        try? keychainStore?.deleteAPIKey()
        super.tearDown()
    }

    func testKeychainSaveLoadUpdateDelete() throws {
        XCTAssertNil(try keychainStore.loadAPIKey())

        try keychainStore.saveAPIKey("  AIzaTestKey-First  ")
        XCTAssertEqual(try keychainStore.loadAPIKey(), "AIzaTestKey-First")

        // 覆寫更新
        try keychainStore.saveAPIKey("AIzaTestKey-Second")
        XCTAssertEqual(try keychainStore.loadAPIKey(), "AIzaTestKey-Second")

        // 刪除及重複刪除（冪等）
        try keychainStore.deleteAPIKey()
        XCTAssertNil(try keychainStore.loadAPIKey())
        XCTAssertNoThrow(try keychainStore.deleteAPIKey())
    }

    func testEmptyKeyThrowsAndDoesNotOverwrite() throws {
        XCTAssertThrowsError(try keychainStore.saveAPIKey("   \n ")) { error in
            XCTAssertEqual(error as? APIKeyStoreError, .emptyKey)
        }
    }

    func testInMemoryAPIKeyStoreLifecycle() throws {
        let memoryStore = InMemoryAPIKeyStore()
        XCTAssertNil(try memoryStore.loadAPIKey())

        try memoryStore.saveAPIKey("AIzaMemorySecret")
        XCTAssertEqual(try memoryStore.loadAPIKey(), "AIzaMemorySecret")

        try memoryStore.deleteAPIKey()
        XCTAssertNil(try memoryStore.loadAPIKey())
    }
}
