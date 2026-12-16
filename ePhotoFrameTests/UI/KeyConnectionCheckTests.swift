import XCTest
@testable import ePhotoFrame

@MainActor
final class KeyConnectionCheckTests: XCTestCase {
    private let keys = InMemoryAPIKeyStore(initialKey: "mock-saved-key")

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
        return KeyConnectionCheck(store: keys, checker: client)
    }

    func testManualCheckReadsModelOnceThroughProxyWithoutPhotoOrPrompt() async throws {
        let check = makeCheck(status: 200, body: #"{"name":"models/gemini-nano-banana-3"}"#)
        XCTAssertEqual(check.state, .idle)
        XCTAssertTrue(MockURLProtocol.requests().isEmpty)
        await check.run()
        XCTAssertEqual(check.state, .success)
        let requests = MockURLProtocol.requests()
        XCTAssertEqual(requests.count, 1)
        let recorded = try XCTUnwrap(requests.first)
        let request = recorded.request
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.absoluteString,
                       "https://gemini-proxy-7q2xnikoga-uc.a.run.app/v1beta/models/gemini-nano-banana-3")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "mock-saved-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Ios-Bundle-Identifier"), Bundle.main.bundleIdentifier)
        XCTAssertNil(recorded.bodyData)
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)

        try keys.deleteAPIKey()
        check.keyChanged()
        XCTAssertEqual(check.state, .idle)
        await check.run()
        XCTAssertEqual(check.state, .failure(.missingKey))
        XCTAssertEqual(MockURLProtocol.requests().count, 1)
    }

    func testArrayInvalidKeyAndRegionUseSafeCategoriesWithoutRetry() async {
        let cases: [(Int, String, GeminiErrorCategory)] = [
            (400, #"[{"error":{"code":400,"status":"INVALID_ARGUMENT","details":[{"reason":"API_KEY_INVALID"}]}}]"#, .invalidKey),
            (400, #"{"error":{"message":"User location is not supported for the API use."}}"#, .locationUnsupported),
            (403, #"{"error":{"details":[{"reason":"API_KEY_IOS_APP_BLOCKED"}]}}"#, .iosAppRestricted),
            (403, #"{"error":"Forbidden"}"#, .proxyForbidden),
            (403, #"{"error":{"status":"PERMISSION_DENIED"}}"#, .permissionDenied),
            (413, "too large", .payloadTooLarge),
            (400, #"{"error":{"message":"private-text mock-saved-key"}}"#, .unknown)
        ]
        for (status, body, category) in cases {
            let check = makeCheck(status: status, body: body)
            await check.run()
            XCTAssertEqual(check.state, .failure(.rejected(category, status: status)))
            let label = check.state.accessibilityLabel
            XCTAssertTrue(label.contains(category.code))
            XCTAssertFalse(label.contains("private-text"))
            XCTAssertFalse(label.contains("mock-saved-key"))
            XCTAssertEqual(MockURLProtocol.requests().count, 1)
            check.keyChanged()
            XCTAssertEqual(check.state, .idle)
        }
    }

    func testInvalidMetadataCannotReportSuccessOrExposeResponse() async {
        for body in ["<html>private-text</html>", #"{"name":"models/private-text"}"#,
                     #"{"name":"models/gemini-nano-banana-3","error":{"message":"private-text"}}"#] {
            let check = makeCheck(status: 200, body: body)
            await check.run()
            XCTAssertEqual(check.state, .failure(.invalidResponse))
            XCTAssertFalse(check.state.accessibilityLabel.contains("private-text"))
            XCTAssertEqual(MockURLProtocol.requests().count, 1)
        }
    }

    func testKeyChangeDiscardsLateResultAndPreventsDuplicateChecks() async throws {
        let started = AsyncStream<Void>.makeStream()
        let finish = AsyncStream<Void>.makeStream()
        let checker = SuspendedCheck(started: started.continuation, finish: finish.stream)
        let check = KeyConnectionCheck(store: keys, checker: checker)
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
}

private struct SuspendedCheck: GeminiModelChecking {
    let started: AsyncStream<Void>.Continuation
    let finish: AsyncStream<Void>

    func checkModelAccess(apiKey: String) async throws {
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
