import Security
import XCTest
@testable import ePhotoFrame

final class GeminiEndpointTests: XCTestCase {
    private var testService: String!
    private var testAccount: String!
    private var keychainStore: KeychainGeminiEndpointStore!

    override func setUp() {
        super.setUp()
        testService = "com.example.ePhotoFrameTests.gemini-route.\(UUID().uuidString)"
        testAccount = "test-gemini-route"
        keychainStore = KeychainGeminiEndpointStore(service: testService, account: testAccount)
    }

    override func tearDown() {
        try? keychainStore?.deleteCustom()
        if let testService, let testAccount {
            let cleanupQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: testService,
                kSecAttrAccount as String: testAccount,
                kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
            ]
            SecItemDelete(cleanupQuery as CFDictionary)
        }
        keychainStore = nil
        super.tearDown()
    }

    // MARK: - Direct Route & Official URLs

    func testDirectRouteDefaultsAndOfficialURLs() {
        let route = GeminiRoute.direct

        XCTAssertFalse(route.isCustom)
        XCTAssertEqual(
            GeminiEndpoint.officialBaseURL.absoluteString,
            "https://generativelanguage.googleapis.com/v1beta"
        )
        XCTAssertEqual(route.baseURL, GeminiEndpoint.officialBaseURL)
        XCTAssertEqual(
            route.interactionsURL.absoluteString,
            "https://generativelanguage.googleapis.com/v1beta/interactions"
        )
        XCTAssertEqual(
            route.modelURL("gemini-3-pro-image-preview").absoluteString,
            "https://generativelanguage.googleapis.com/v1beta/models/gemini-3-pro-image-preview"
        )
        XCTAssertEqual(route.displayHost, "generativelanguage.googleapis.com")
    }

    func testCustomRouteURLsAndDisplayHost() throws {
        let baseWithoutPort = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let routeWithoutPort = GeminiRoute.custom(baseWithoutPort)

        XCTAssertTrue(routeWithoutPort.isCustom)
        XCTAssertEqual(routeWithoutPort.baseURL.absoluteString, "https://proxy.example.invalid/v1beta")
        XCTAssertEqual(
            routeWithoutPort.interactionsURL.absoluteString,
            "https://proxy.example.invalid/v1beta/interactions"
        )
        XCTAssertEqual(
            routeWithoutPort.modelURL("nano-banana-test").absoluteString,
            "https://proxy.example.invalid/v1beta/models/nano-banana-test"
        )
        XCTAssertEqual(routeWithoutPort.displayHost, "proxy.example.invalid")

        let baseWithPortAndPrefix = try GeminiEndpoint.normalizeCustomBase(
            "https://Proxy.Example.Invalid:8443/gateway/v1beta/"
        )
        let routeWithPort = GeminiRoute.custom(baseWithPortAndPrefix)

        XCTAssertEqual(
            routeWithPort.baseURL.absoluteString,
            "https://proxy.example.invalid:8443/gateway/v1beta"
        )
        XCTAssertEqual(
            routeWithPort.interactionsURL.absoluteString,
            "https://proxy.example.invalid:8443/gateway/v1beta/interactions"
        )
        XCTAssertEqual(
            routeWithPort.modelURL("/nano-banana-test/").absoluteString,
            "https://proxy.example.invalid:8443/gateway/v1beta/models/nano-banana-test"
        )
        XCTAssertEqual(routeWithPort.displayHost, "proxy.example.invalid:8443")
    }

    // MARK: - Valid Custom Base Normalization

    func testValidCustomBaseNormalizationVariants() throws {
        let bareCases = [
            "https://proxy.example.invalid",
            "https://proxy.example.invalid/",
            "https://proxy.example.invalid/v1beta",
            "https://proxy.example.invalid/v1beta/",
            "  https://PROXY.EXAMPLE.INVALID/v1beta/  ",
            "HTTPS://proxy.example.invalid/V1BETA",
            "\n\tHTTPS://Proxy.Example.Invalid/\t\n"
        ]

        for input in bareCases {
            let normalized = try GeminiEndpoint.normalizeCustomBase(input)
            XCTAssertEqual(
                normalized.absoluteString,
                "https://proxy.example.invalid/v1beta",
                "Failed to normalize input: \(input)"
            )
        }

        let prefixedCases = [
            "https://proxy.example.invalid/gemini",
            "https://proxy.example.invalid/gemini/",
            "https://proxy.example.invalid/gemini/v1beta",
            "https://proxy.example.invalid/gemini/v1beta/"
        ]

        for input in prefixedCases {
            let normalized = try GeminiEndpoint.normalizeCustomBase(input)
            XCTAssertEqual(
                normalized.absoluteString,
                "https://proxy.example.invalid/gemini/v1beta",
                "Failed to normalize prefixed input: \(input)"
            )
        }

        XCTAssertEqual(
            try GeminiEndpoint.normalizeCustomBase("https://sub-1.proxy.example.invalid:1/api_v2.edge-1~beta").absoluteString,
            "https://sub-1.proxy.example.invalid:1/api_v2.edge-1~beta/v1beta"
        )
        XCTAssertEqual(
            try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid:65535/v1beta").absoluteString,
            "https://proxy.example.invalid:65535/v1beta"
        )
    }

    // MARK: - Invalid Custom Base Rejection

    func testInvalidCustomBaseRejections() {
        let cases: [(String, GeminiEndpointValidationError)] = [
            ("", .empty),
            ("   \n\t ", .empty),
            ("http://proxy.example.invalid", .mustUseHTTPS),
            ("HTTP://proxy.example.invalid/v1beta", .mustUseHTTPS),
            ("ftp://proxy.example.invalid", .mustUseHTTPS),
            ("proxy.example.invalid", .mustUseHTTPS),
            ("https:proxy.example.invalid", .mustUseHTTPS),
            ("https://", .missingHost),
            ("https:///v1beta", .missingHost),
            ("https://:8443/v1beta", .missingHost),
            ("https://user@proxy.example.invalid", .userInfoNotAllowed),
            ("https://user:pass@proxy.example.invalid/v1beta", .userInfoNotAllowed),
            ("https://proxy.example.invalid/@user", .userInfoNotAllowed),
            ("https://proxy.example.invalid?key=test", .queryNotAllowed),
            ("https://proxy.example.invalid?", .queryNotAllowed),
            ("https://proxy.example.invalid/v1beta?", .queryNotAllowed),
            ("https://proxy.example.invalid#frag", .fragmentNotAllowed),
            ("https://proxy.example.invalid#", .fragmentNotAllowed),
            ("https://proxy.example.invalid/v1beta#", .fragmentNotAllowed),
            ("https://proxy.example.invalid\\v1beta", .backslashNotAllowed),
            ("https://evil.invalid\\@proxy.example.invalid", .backslashNotAllowed),
            ("https://proxy.example.invalid x.invalid", .whitespaceOrControlCharacters),
            ("https://proxy.example.invalid/v1 beta", .whitespaceOrControlCharacters),
            ("https://proxy.example.invalid/v1beta\u{0007}", .whitespaceOrControlCharacters),
            ("https://proxy.example.invalid/%761beta", .percentEncodingNotAllowed),
            ("https://proxy%2eexample.invalid", .percentEncodingNotAllowed),
            ("https://例子.invalid", .nonASCIIOrIDNNotAllowed),
            ("https://proxy.example.invalid/路徑", .nonASCIIOrIDNNotAllowed),
            ("https://xn--fsq.invalid", .nonASCIIOrIDNNotAllowed),
            // 刻意的主機允許清單例外：localhost 與單段主機 proxy 僅用作拒絕驗證（.invalidHost），
            // 驗證單段／本機名稱會被拒絕；並非真實主機，亦不會發出任何請求。
            ("https://localhost", .invalidHost),
            ("https://proxy", .invalidHost),
            ("https://proxy.example.invalid.", .invalidHost),
            ("https://.example.invalid", .invalidHost),
            ("https://proxy..example.invalid", .invalidHost),
            ("https://-proxy.example.invalid", .invalidHost),
            ("https://proxy-.example.invalid", .invalidHost),
            ("https://my_proxy.example.invalid", .invalidHost),
            // 刻意的主機允許清單例外：以下 IP 位址與數字 TLD 僅用作拒絕驗證（.ipAddressNotAllowed），
            // 屬 loopback（127.0.0.1、127.1、127.0.1、2130706433、0x7f…、0177…、[::1]、::1）、
            // RFC 5737 TEST-NET-1（192.0.2.1、[::ffff:192.0.2.1]、::ffff:192.0.2.1）、
            // RFC 3849 文件 IPv6（[2001:db8::1]）或數字 TLD（proxy.invalid.123）測試向量，
            // 並非真實主機，亦不會發出任何請求。
            ("https://127.0.0.1", .ipAddressNotAllowed),
            ("https://192.0.2.1/v1beta", .ipAddressNotAllowed),
            ("https://127.1", .ipAddressNotAllowed),
            ("https://127.0.1", .ipAddressNotAllowed),
            ("https://2130706433", .ipAddressNotAllowed),
            ("https://0x7f000001", .ipAddressNotAllowed),
            ("https://0x7f.0x0.0x0.0x1", .ipAddressNotAllowed),
            ("https://0x7f.0.0.1", .ipAddressNotAllowed),
            ("https://0x7f.1", .ipAddressNotAllowed),
            ("https://0177.0.0.1", .ipAddressNotAllowed),
            ("https://017700000001", .ipAddressNotAllowed),
            ("https://[::1]", .ipAddressNotAllowed),
            ("https://[::ffff:192.0.2.1]", .ipAddressNotAllowed),
            ("https://[2001:db8::1]:8443/v1beta", .ipAddressNotAllowed),
            ("https://::1", .ipAddressNotAllowed),
            ("https://::ffff:192.0.2.1", .ipAddressNotAllowed),
            ("https://proxy.invalid.123", .ipAddressNotAllowed),
            ("https://proxy.example.invalid:0", .invalidPort),
            ("https://proxy.example.invalid:65536", .invalidPort),
            ("https://proxy.example.invalid:abc", .invalidPort),
            ("https://proxy.example.invalid:", .invalidPort),
            ("https://proxy.example.invalid:0443", .invalidPort),
            ("https://proxy.example.invalid:80:80", .invalidPort),
            ("https://proxy.example.invalid//", .invalidPath),
            ("https://proxy.example.invalid/a//b", .invalidPath),
            ("https://proxy.example.invalid/v1beta//", .invalidPath),
            ("https://proxy.example.invalid/..", .invalidPath),
            ("https://proxy.example.invalid/../v1beta", .invalidPath),
            ("https://proxy.example.invalid/v1beta/..", .invalidPath),
            ("https://proxy.example.invalid/.", .invalidPath),
            ("https://proxy.example.invalid/./v1beta", .invalidPath),
            ("https://proxy.example.invalid/a;b", .invalidPath),
            ("https://proxy.example.invalid/v1beta/v1beta", .misplacedVersionSegment),
            ("https://proxy.example.invalid/V1BETA/v1beta", .misplacedVersionSegment),
            ("https://proxy.example.invalid/v1beta/models", .misplacedVersionSegment),
            ("https://proxy.example.invalid/gateway/v1beta/extra", .misplacedVersionSegment)
        ]

        for (input, expectedError) in cases {
            XCTAssertThrowsError(try GeminiEndpoint.normalizeCustomBase(input), "Expected error for: \(input)") { error in
                guard let validationError = error as? GeminiEndpointValidationError else {
                    XCTFail("Unexpected error type \(type(of: error)) for input: \(input)")
                    return
                }
                XCTAssertEqual(validationError, expectedError, "Wrong error case for input: \(input)")
                XCTAssertFalse(
                    (validationError.errorDescription ?? "").isEmpty,
                    "Missing localized description for \(validationError)"
                )
            }
        }
    }

    // MARK: - InMemoryGeminiEndpointStore

    func testInMemoryStoreLifecycle() throws {
        let store = InMemoryGeminiEndpointStore()
        XCTAssertEqual(try store.loadRoute(), .direct)
        XCTAssertNil(try store.loadSavedCustomBase())

        // 儲存未正規化網址時會自動驗證並正規化
        let rawURL = try XCTUnwrap(URL(string: "https://PROXY.EXAMPLE.INVALID/"))
        try store.saveCustom(rawURL)

        let expectedNormalized = try XCTUnwrap(URL(string: "https://proxy.example.invalid/v1beta"))
        XCTAssertEqual(try store.loadRoute(), .custom(expectedNormalized))
        XCTAssertEqual(try store.loadSavedCustomBase(), expectedNormalized)

        // 切換直連時會保留已存自訂基址
        try store.selectDirect()
        XCTAssertEqual(try store.loadRoute(), .direct)
        XCTAssertEqual(try store.loadSavedCustomBase(), expectedNormalized)

        // 儲存無效網址會拋錯並保留現有設定
        let invalidURL = try XCTUnwrap(URL(string: "http://proxy.example.invalid"))
        XCTAssertThrowsError(try store.saveCustom(invalidURL)) { error in
            XCTAssertEqual(error as? GeminiEndpointStoreError, .invalidCustomBase(.mustUseHTTPS))
        }
        XCTAssertEqual(try store.loadRoute(), .direct)
        XCTAssertEqual(try store.loadSavedCustomBase(), expectedNormalized)

        // 刪除後清除自訂基址並維持直連
        try store.deleteCustom()
        XCTAssertEqual(try store.loadRoute(), .direct)
        XCTAssertNil(try store.loadSavedCustomBase())
        XCTAssertNoThrow(try store.deleteCustom())
    }

    func testInMemoryStoreThrowsOnCorruptionAndInjectedReadFailure() throws {
        let store = InMemoryGeminiEndpointStore()

        // 損壞 JSON
        store.injectCorruptedData(Data("{not-json".utf8))
        XCTAssertThrowsError(try store.loadRoute()) { error in
            XCTAssertEqual(error as? GeminiEndpointStoreError, .corruptedData)
        }
        XCTAssertThrowsError(try store.loadSavedCustomBase()) { error in
            XCTAssertEqual(error as? GeminiEndpointStoreError, .corruptedData)
        }
        XCTAssertThrowsError(try store.selectDirect()) { error in
            XCTAssertEqual(error as? GeminiEndpointStoreError, .corruptedData)
        }

        // custom 模式但缺少 URL
        store.injectCorruptedData(Data(#"{"mode":"custom"}"#.utf8))
        XCTAssertThrowsError(try store.loadRoute()) { error in
            XCTAssertEqual(error as? GeminiEndpointStoreError, .missingCustomBase)
        }

        // custom 模式但 URL 驗證失敗（絕不暗中改走直連）
        store.injectCorruptedData(Data(#"{"mode":"custom","customBase":"http://proxy.example.invalid"}"#.utf8))
        XCTAssertThrowsError(try store.loadRoute()) { error in
            XCTAssertEqual(error as? GeminiEndpointStoreError, .invalidCustomBase(.mustUseHTTPS))
        }

        // 注入讀取失敗
        let customURL = try XCTUnwrap(URL(string: "https://proxy.example.invalid/v1beta"))
        try store.saveCustom(customURL)
        store.setSimulatedReadError(.keychainFailure(status: errSecInteractionNotAllowed))

        XCTAssertThrowsError(try store.loadRoute()) { error in
            XCTAssertEqual(error as? GeminiEndpointStoreError, .keychainFailure(status: errSecInteractionNotAllowed))
        }
        XCTAssertThrowsError(try store.loadSavedCustomBase()) { error in
            XCTAssertEqual(error as? GeminiEndpointStoreError, .keychainFailure(status: errSecInteractionNotAllowed))
        }
        XCTAssertThrowsError(try store.selectDirect()) { error in
            XCTAssertEqual(error as? GeminiEndpointStoreError, .keychainFailure(status: errSecInteractionNotAllowed))
        }

        store.setSimulatedReadError(nil)
        XCTAssertEqual(try store.loadRoute(), .custom(customURL))
    }

    // MARK: - KeychainGeminiEndpointStore

    func testKeychainUsesSeparateServiceFromAPIKeyStore() {
        XCTAssertNotEqual(KeychainGeminiEndpointStore.defaultService, KeychainAPIKeyStore.defaultService)
    }

    func testKeychainStoreLifecycleAndSecurityAttributes() throws {
        // 新裝或尚未儲存時預設為直連
        XCTAssertEqual(try keychainStore.loadRoute(), .direct)
        XCTAssertNil(try keychainStore.loadSavedCustomBase())

        let firstInput = try XCTUnwrap(URL(string: "https://PROXY.EXAMPLE.INVALID/"))
        try keychainStore.saveCustom(firstInput)

        let expectedFirst = try XCTUnwrap(URL(string: "https://proxy.example.invalid/v1beta"))
        XCTAssertEqual(try keychainStore.loadRoute(), .custom(expectedFirst))
        XCTAssertEqual(try keychainStore.loadSavedCustomBase(), expectedFirst)

        // 檢查 Keychain 屬性：ThisDeviceOnly、非同步，且為單一 JSON generic password item
        let inspectQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: testService!,
            kSecAttrAccount as String: testAccount!,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnAttributes as String: kCFBooleanTrue!,
            kSecReturnData as String: kCFBooleanTrue!,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var inspectResult: AnyObject?
        let inspectStatus = SecItemCopyMatching(inspectQuery as CFDictionary, &inspectResult)
        XCTAssertEqual(inspectStatus, errSecSuccess)

        let attributes = try XCTUnwrap(inspectResult as? [String: Any])
        XCTAssertEqual(
            attributes[kSecAttrAccessible as String] as? String,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String
        )
        let syncNumber = attributes[kSecAttrSynchronizable as String] as? NSNumber
        XCTAssertEqual(syncNumber?.boolValue ?? false, false)

        let rawData = try XCTUnwrap(attributes[kSecValueData as String] as? Data)
        let jsonObject = try XCTUnwrap(JSONSerialization.jsonObject(with: rawData) as? [String: Any])
        XCTAssertEqual(jsonObject["mode"] as? String, "custom")
        XCTAssertEqual(jsonObject["customBase"] as? String, "https://proxy.example.invalid/v1beta")

        // 切換直連時保留已存自訂 URL
        try keychainStore.selectDirect()
        XCTAssertEqual(try keychainStore.loadRoute(), .direct)
        XCTAssertEqual(try keychainStore.loadSavedCustomBase(), expectedFirst)

        // 覆寫更新另一個合法自訂代理
        let secondInput = try XCTUnwrap(URL(string: "https://alt.proxy.example.invalid:8443/gw"))
        try keychainStore.saveCustom(secondInput)
        let expectedSecond = try XCTUnwrap(URL(string: "https://alt.proxy.example.invalid:8443/gw/v1beta"))
        XCTAssertEqual(try keychainStore.loadRoute(), .custom(expectedSecond))
        XCTAssertEqual(try keychainStore.loadSavedCustomBase(), expectedSecond)

        // 刪除後項目完全清除並回到直連
        try keychainStore.deleteCustom()
        XCTAssertEqual(try keychainStore.loadRoute(), .direct)
        XCTAssertNil(try keychainStore.loadSavedCustomBase())
        XCTAssertNoThrow(try keychainStore.deleteCustom())

        var postDeleteResult: AnyObject?
        let postDeleteStatus = SecItemCopyMatching(inspectQuery as CFDictionary, &postDeleteResult)
        XCTAssertEqual(postDeleteStatus, errSecItemNotFound)
    }

    func testKeychainStoreThrowsOnCorruptedOrInvalidStoredPayload() throws {
        let payloads: [(Data, GeminiEndpointStoreError)] = [
            (Data("corrupted-json".utf8), .corruptedData),
            (Data(#"{"mode":"custom"}"#.utf8), .missingCustomBase),
            (Data(#"{"mode":"custom","customBase":"http://proxy.example.invalid"}"#.utf8), .invalidCustomBase(.mustUseHTTPS))
        ]

        for (payload, expectedError) in payloads {
            try keychainStore.deleteCustom()

            let addQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: testService!,
                kSecAttrAccount as String: testAccount!,
                kSecAttrSynchronizable as String: kCFBooleanFalse!,
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                kSecValueData as String: payload
            ]
            XCTAssertEqual(SecItemAdd(addQuery as CFDictionary, nil), errSecSuccess)

            XCTAssertThrowsError(try keychainStore.loadRoute()) { error in
                XCTAssertEqual(error as? GeminiEndpointStoreError, expectedError)
                XCTAssertFalse((error as? LocalizedError)?.errorDescription?.isEmpty ?? true)
            }
        }

        XCTAssertFalse((GeminiEndpointStoreError.readFailed.errorDescription ?? "").isEmpty)
    }
}
