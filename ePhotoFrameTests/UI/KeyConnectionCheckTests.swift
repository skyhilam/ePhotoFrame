import XCTest
@testable import ePhotoFrame

@MainActor
final class KeyConnectionCheckTests: XCTestCase {
    private var keys: InMemoryAPIKeyStore!
    private var routes: InMemoryGeminiEndpointStore!

    override func setUp() async throws {
        MockURLProtocol.reset()
        keys = InMemoryAPIKeyStore(initialKey: "mock-saved-key")
        routes = InMemoryGeminiEndpointStore()
    }

    override func tearDown() async throws {
        MockURLProtocol.reset()
    }

    private func makeCheck(status: Int, body: String) -> KeyConnectionCheck {
        MockURLProtocol.setHandler { request, _ in
            let url = try XCTUnwrap(request.url)
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
            return (try XCTUnwrap(response), Data(body.utf8))
        }
        let client = GeminiImageClient(session: MockURLProtocol.makeSession())
        return KeyConnectionCheck(store: keys, routes: routes, checker: client)
    }

    func testManualCheckReadsModelOnceDirectAndCustomWithoutPhotoOrPrompt() async throws {
        let check = makeCheck(status: 200, body: #"{"name":"models/gemini-nano-banana-3"}"#)
        XCTAssertEqual(check.state, .idle)
        XCTAssertNil(check.route)
        XCTAssertTrue(MockURLProtocol.requests().isEmpty)

        // 1. 預設直連官方
        await check.run()
        XCTAssertEqual(check.state, .success)
        XCTAssertEqual(check.route, .direct)
        XCTAssertTrue(check.accessibilityLabel.contains("直連 Google"))
        let directRequests = MockURLProtocol.requests()
        XCTAssertEqual(directRequests.count, 1)
        let directRecorded = try XCTUnwrap(directRequests.first)
        XCTAssertEqual(directRecorded.request.httpMethod, "GET")
        XCTAssertEqual(
            directRecorded.request.url?.absoluteString,
            "https://generativelanguage.googleapis.com/v1beta/models/gemini-nano-banana-3"
        )
        XCTAssertEqual(directRecorded.request.value(forHTTPHeaderField: "x-goog-api-key"), "mock-saved-key")
        XCTAssertEqual(directRecorded.request.value(forHTTPHeaderField: "X-Ios-Bundle-Identifier"), Bundle.main.bundleIdentifier)
        XCTAssertNil(directRecorded.bodyData)
        XCTAssertEqual(directRecorded.request.cachePolicy, .reloadIgnoringLocalCacheData)

        // 2. 同一 KeyConnectionCheck 於 store 切換至自訂代理後，下次檢查即時改用新路線
        MockURLProtocol.reset()
        MockURLProtocol.setHandler { request, _ in
            let url = try XCTUnwrap(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
            return (try XCTUnwrap(response), Data(#"{"name":"models/gemini-nano-banana-3"}"#.utf8))
        }
        let customBase = try XCTUnwrap(URL(string: "https://proxy.example.invalid/gw"))
        try routes.saveCustom(customBase)
        check.configurationChanged()
        XCTAssertEqual(check.state, .idle)
        XCTAssertNil(check.route)

        await check.run()
        XCTAssertEqual(check.state, .success)
        let expectedNormalized = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid/gw")
        XCTAssertEqual(check.route, .custom(expectedNormalized))
        XCTAssertTrue(check.accessibilityLabel.contains("自訂代理"))
        XCTAssertFalse(check.accessibilityLabel.contains(".invalid"))
        let customRequests = MockURLProtocol.requests()
        XCTAssertEqual(customRequests.count, 1)
        XCTAssertEqual(
            customRequests.first?.request.url?.absoluteString,
            "https://proxy.example.invalid/gw/v1beta/models/gemini-nano-banana-3"
        )
        XCTAssertFalse(customRequests.first?.request.url?.absoluteString.contains("/v1beta/v1beta") ?? true)

        // 3. 刪除 Key 後不發送網絡請求
        MockURLProtocol.reset()
        try keys.deleteAPIKey()
        check.keyChanged()
        XCTAssertEqual(check.state, .idle)
        XCTAssertNil(check.route)
        await check.run()
        XCTAssertEqual(check.state, .failure(.missingKey))
        XCTAssertEqual(MockURLProtocol.requests().count, 0)
    }

    func testRouteReadFailureReturnsGEMRouteWithZeroRequests() async {
        routes.setSimulatedReadError(.corruptedData)
        let check = makeCheck(status: 200, body: #"{"name":"models/gemini-nano-banana-3"}"#)

        await check.run()
        XCTAssertEqual(check.state, .failure(.route))
        XCTAssertEqual(check.state.detail, "GEM-ROUTE")
        XCTAssertNil(check.route)
        XCTAssertEqual(MockURLProtocol.requests().count, 0)
        XCTAssertFalse(check.accessibilityLabel.contains("proxy.example.invalid"))
        XCTAssertFalse(check.accessibilityLabel.contains("https://"))
    }

    func testArrayInvalidKeyAndRegionUseSafeCategoriesWithoutRetry() async throws {
        let customURL = try XCTUnwrap(URL(string: "https://proxy.example.invalid"))
        let cases: [(GeminiRoute, Int, String, GeminiErrorCategory)] = [
            (.direct, 400, #"[{"error":{"code":400,"status":"INVALID_ARGUMENT","details":[{"reason":"API_KEY_INVALID"}]}}]"#, .invalidKey),
            (.direct, 400, #"{"error":{"message":"User location is not supported for the API use."}}"#, .locationUnsupported),
            (.direct, 403, #"{"error":{"details":[{"reason":"API_KEY_IOS_APP_BLOCKED"}]}}"#, .iosAppRestricted),
            (.custom(try GeminiEndpoint.normalizeCustomBase(customURL.absoluteString)), 400, #"{"error":{"message":"private-text mock-saved-key"}}"#, .unknown),
            (.custom(try GeminiEndpoint.normalizeCustomBase(customURL.absoluteString)), 403, #"{"error":"Forbidden"}"#, .proxyForbidden),
            (.direct, 403, #"{"error":"Forbidden"}"#, .permissionDenied),
            (.direct, 403, #"{"error":{"status":"PERMISSION_DENIED"}}"#, .permissionDenied),
            (.direct, 413, "too large", .payloadTooLarge),
            (.direct, 400, #"{"error":{"message":"private-text mock-saved-key"}}"#, .unknown)
        ]

        for (route, status, body, category) in cases {
            switch route {
            case .direct:
                try routes.selectDirect()
            case .custom(let url):
                try routes.saveCustom(url)
            }

            let check = makeCheck(status: status, body: body)
            await check.run()
            XCTAssertEqual(check.state, .failure(.rejected(category, status: status)))
            XCTAssertEqual(check.route, route)

            let label = check.accessibilityLabel
            XCTAssertTrue(label.contains(route.isCustom ? "自訂代理" : "直連 Google"))
            XCTAssertTrue(label.contains("HTTP \(status)"))
            XCTAssertTrue(label.contains(category.code))
            XCTAssertFalse(label.contains("private-text"))
            XCTAssertFalse(label.contains("mock-saved-key"))
            XCTAssertFalse(label.contains("proxy.example.invalid"))
            XCTAssertFalse(label.contains("generativelanguage.googleapis.com"))
            XCTAssertFalse(label.contains("https://"))
            XCTAssertFalse(label.contains("白名單"))
            if !route.isCustom && status == 403 {
                XCTAssertFalse(label.contains("代理"))
            }
            if category == .proxyForbidden {
                XCTAssertTrue(label.contains("自訂代理拒絕存取"))
            }
            if category == .payloadTooLarge {
                XCTAssertTrue(label.contains("超出伺服器傳輸上限"))
                XCTAssertFalse(label.contains("代理"))
            }

            XCTAssertEqual(MockURLProtocol.requests().count, 1)
            check.configurationChanged()
            XCTAssertEqual(check.state, .idle)
            XCTAssertNil(check.route)
        }
    }

    func testInvalidMetadataCannotReportSuccessOrExposeResponse() async {
        for body in ["<html>private-text</html>", #"{"name":"models/private-text"}"#,
                     #"{"name":"models/gemini-nano-banana-3","error":{"message":"private-text"}}"#] {
            let check = makeCheck(status: 200, body: body)
            await check.run()
            XCTAssertEqual(check.state, .failure(.invalidResponse))
            XCTAssertFalse(check.accessibilityLabel.contains("private-text"))
            XCTAssertEqual(MockURLProtocol.requests().count, 1)
        }
    }

    func testKeyChangeDiscardsLateResultAndPreventsDuplicateChecks() async throws {
        let started = AsyncStream<Void>.makeStream()
        let finish = AsyncStream<Void>.makeStream()
        let checker = SuspendedCheck(started: started.continuation, finish: finish.stream)
        let check = KeyConnectionCheck(store: keys, routes: routes, checker: checker)
        let first = Task { await check.run() }
        for await _ in started.stream { break }
        XCTAssertEqual(check.state, .checking)
        await check.run()
        XCTAssertEqual(check.state, .checking)

        try keys.saveAPIKey("mock-new-key")
        check.keyChanged()
        XCTAssertEqual(check.state, .idle)
        await check.run()
        XCTAssertEqual(check.state, .success)
        finish.continuation.finish()
        await first.value
        XCTAssertEqual(check.state, .success)
    }

    func testConfigurationChangedForRouteDiscardsLateResult() async throws {
        let started = AsyncStream<Void>.makeStream()
        let finish = AsyncStream<Void>.makeStream()
        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let checker = RouteSuspendedCheck(
            suspendedRoute: .direct,
            started: started.continuation,
            finish: finish.stream
        )
        let check = KeyConnectionCheck(store: keys, routes: routes, checker: checker)
        let first = Task { await check.run() }
        for await _ in started.stream { break }
        XCTAssertEqual(check.state, .checking)
        XCTAssertEqual(check.route, .direct)

        try routes.saveCustom(customBase)
        check.configurationChanged()
        XCTAssertEqual(check.state, .idle)
        XCTAssertNil(check.route)

        await check.run()
        XCTAssertEqual(check.state, .success)
        XCTAssertEqual(check.route, .custom(customBase))

        finish.continuation.finish()
        await first.value
        XCTAssertEqual(check.state, .success)
        XCTAssertEqual(check.route, .custom(customBase))
    }

    func testSilentRouteChangeMidFlightDiscardsStaleResult() async throws {
        let started = AsyncStream<Void>.makeStream()
        let finish = AsyncStream<Void>.makeStream()
        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let checker = RouteSuspendedCheck(
            suspendedRoute: .direct,
            succeedOnRelease: true,
            started: started.continuation,
            finish: finish.stream
        )
        let check = KeyConnectionCheck(store: keys, routes: routes, checker: checker)
        let first = Task { await check.run() }
        for await _ in started.stream { break }
        XCTAssertEqual(check.state, .checking)

        // 不呼叫 configurationChanged() 直接於 store 切換路線
        try routes.saveCustom(customBase)
        finish.continuation.finish()
        await first.value

        XCTAssertEqual(check.state, .idle)
        XCTAssertNil(check.route)
    }
}

private struct SuspendedCheck: GeminiModelChecking {
    let started: AsyncStream<Void>.Continuation
    let finish: AsyncStream<Void>

    func checkModelAccess(apiKey: String, route: GeminiRoute) async throws {
        if apiKey == "mock-saved-key" {
            if case .terminated = started.yield(()) {
                XCTFail("Duplicate check")
                return
            }
            started.finish()
            for await _ in finish {}
            throw AIError.rejected(status: 400, category: .invalidKey)
        }
        XCTAssertEqual(apiKey, "mock-new-key")
    }
}

private struct RouteSuspendedCheck: GeminiModelChecking {
    let suspendedRoute: GeminiRoute
    var succeedOnRelease = false
    let started: AsyncStream<Void>.Continuation
    let finish: AsyncStream<Void>

    func checkModelAccess(apiKey: String, route: GeminiRoute) async throws {
        if route == suspendedRoute {
            if case .terminated = started.yield(()) {
                XCTFail("Duplicate check")
                return
            }
            started.finish()
            for await _ in finish {}
            if !succeedOnRelease {
                throw AIError.rejected(status: 403, category: .permissionDenied)
            }
        }
    }
}
