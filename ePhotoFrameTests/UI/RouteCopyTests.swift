import XCTest
@testable import ePhotoFrame

@MainActor
final class RouteCopyTests: XCTestCase {
    func testDefaultCopyHidesBothDestinationsAndPrivateComponents() throws {
        let base = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid:8443/mock-private")
        for route in [GeminiRoute.direct, .custom(base)] {
            let copy = RouteCopy(route: route)
            let messages = [copy.modeName, copy.check, copy.checkHint, copy.confirmation,
                            RouteCopy.keyGuidance(for: route), copy.upload, copy.retry]
            for message in messages {
                for token in [GeminiEndpoint.officialHost, "proxy", "example", ".invalid", "8443",
                              "mock-private", "://", "v1beta", "白名單"] {
                    XCTAssertFalse(message.localizedCaseInsensitiveContains(token))
                }
                XCTAssertEqual(message.contains("代理"), route.isCustom)
            }
            XCTAssertEqual(copy.modeName, route.isCustom ? "自訂代理" : "直連 Google")
            for message in messages.dropFirst() {
                XCTAssertTrue(message.contains("Key"))
                XCTAssertTrue(message.contains(route.isCustom ? "經你確認的自訂代理轉交 Google Gemini" : "直接傳送至 Google Gemini"))
            }
        }
    }

    func testConsentDisclosesModeLimitsAndRequiresFreshApprovalForRetry() throws {
        let base = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        for route in [GeminiRoute.direct, .custom(base)] {
            let copy = RouteCopy(route: route)
            for message in [RouteCopy.keyGuidance(for: route), copy.confirmation] {
                XCTAssertTrue(message.contains("按「開始修姿」並確認後"))
                XCTAssertTrue(message.contains("矯正體態、優化擺姿每張最多 3 次請求"))
                XCTAssertTrue(message.contains("智能美姿每張最多 5 次請求"))
                XCTAssertTrue(message.contains("可能收費，失敗不會自動重試"))
                XCTAssertTrue(message.contains("修圖結果"))
                XCTAssertFalse(message.contains("每張最多一次"))
                XCTAssertTrue(message.contains("API Key 和原相"))
                XCTAssertEqual(message.contains("代理可讀取 Key 及原相"), route.isCustom)
                XCTAssertTrue(message.contains("同步、傳送到相框及輪播毋須開啟 AI 或設定 Key"))
                XCTAssertFalse(message.contains("每步"))
                XCTAssertFalse(message.contains("上一步"))
            }
            XCTAssertTrue(copy.retry.contains("重試前須重新確認上傳內容及請求上限"))
            XCTAssertTrue(copy.retry.contains(copy.uploadDetails))
            XCTAssertEqual(copy.retry.contains("代理可讀取 Key 及原相"), route.isCustom)
            XCTAssertTrue(copy.check.contains("只查詢模型資料，不傳送相片或提示詞"))
            XCTAssertEqual(copy.check.contains("代理可讀取 Key"), route.isCustom)
            XCTAssertEqual(copy.checkHint, "\(copy.modeName)。\(copy.check)")
            XCTAssertTrue(copy.confirmation.contains(copy.check))
        }
    }

    func testKeyGuidanceWithoutRouteDoesNotAssumeDirectConnection() {
        let message = RouteCopy.keyGuidance(for: nil)
        XCTAssertTrue(message.contains("Keychain，不會同步至 iCloud"))
        XCTAssertTrue(message.contains("儲存 Key 不會上傳相片"))
        XCTAssertTrue(message.contains(RouteCopy.frameTransfer))
        XCTAssertFalse(message.contains("Google"))
        XCTAssertFalse(message.contains("代理"))
    }
}

// Route consent and request errors belong to the standalone editor.
@MainActor
final class EnhancementRouteTests: XCTestCase {
    private var library: LibraryStore!
    private var keys: InMemoryAPIKeyStore!
    private var routes: InMemoryGeminiEndpointStore!

    override func setUp() async throws {
        library = try makeTestLibrary()
        try library.add(imageDataList: [TestFixtures.makeImageData(width: 64, height: 36)])
        keys = InMemoryAPIKeyStore(initialKey: UUID().uuidString)
        routes = InMemoryGeminiEndpointStore()
        MockURLProtocol.reset()
    }

    override func tearDown() async throws {
        MockURLProtocol.reset()
    }

    private func makeSession() -> EnhanceSession {
        let coordinator = EnhancementCoordinator(
            libraryStore: library, apiKeyStore: keys, routeStore: routes,
            planner: EnhancementPlanner(bodyAnalyzer: ControllablePoseBodyAnalyzer(analysis: PoseAnalysisFixtures.makeAnalysis())),
            client: GeminiImageClient(session: MockURLProtocol.makeSession()),
            structuredClient: GeminiStructuredClient(session: MockURLProtocol.makeSession())
        )
        return EnhanceSession(library: library, enhancer: coordinator, keys: keys, routes: routes, scope: .all)
    }

    func testRouteChangeBeforeConsentRequiresFreshApprovalAndRouteReadErrorStopsUpload() async throws {
        let session = makeSession()
        await session.run()
        XCTAssertEqual(session.route, .direct)
        let base = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        try routes.saveCustom(base)
        session.consent(to: .direct)
        await session.run()
        XCTAssertEqual(session.phase, .checking)
        await session.run()
        XCTAssertEqual(session.phase, .consent)
        XCTAssertEqual(session.route, .custom(base))
        XCTAssertFalse(try XCTUnwrap(session.notice).contains("proxy.example.invalid"))
        session.consent(to: .direct)
        XCTAssertEqual(session.phase, .consent)
        session.consent(to: .custom(base))
        routes.setSimulatedReadError(.missingCustomBase)
        await session.run()
        XCTAssertEqual(session.issue?.error, .routeUnavailable)
        XCTAssertNil(session.route)
        XCTAssertTrue(MockURLProtocol.requests().isEmpty)
    }

    func testKeyRemovedAfterConsentRequiresNewKeyAndConsent() async throws {
        let session = makeSession()
        await session.run()
        session.consent(to: .direct)
        try keys.deleteAPIKey()
        await session.run()
        XCTAssertEqual(session.issue?.error, .missingKey)
        XCTAssertTrue(try XCTUnwrap(session.issue).needsKey)
        try keys.saveAPIKey(UUID().uuidString)
        session.keySaved()
        XCTAssertNil(session.issue)
        await session.run()
        XCTAssertEqual(session.phase, .consent)
        XCTAssertTrue(MockURLProtocol.requests().isEmpty)
    }

    func testEnhancementErrorsHideHostsAndServerDetailsAndNeverRetryAutomatically() async throws {
        let cases: [(Int?, String, AIError, Bool, Bool)] = [
            (nil, "", .offline, false, true),
            (401, "", .unauthorized, true, false),
            (429, "", .rateLimited, false, true),
            (503, #"{"error":{"message":"private-detail"}}"#, .server(status: 503, message: ""), false, true),
            (400, #"{"error":{"message":"User location is not supported for the API use."}}"#,
             .rejected(status: 400, category: .locationUnsupported), false, false),
            (400, #"{"error":{"details":[{"reason":"API_KEY_IOS_APP_BLOCKED"}]}}"#,
             .rejected(status: 400, category: .iosAppRestricted), true, true),
            (400, #"[{"error":{"details":[{"reason":"API_KEY_INVALID"}]}}]"#,
             .rejected(status: 400, category: .invalidKey), true, false),
            (400, #"{"error":{"message":"Unsupported MIME type: image/heic"}}"#,
             .rejected(status: 400, category: .imageRejected), false, false),
            (400, #"{"error":{"code":"parameter_unknown","message":"Unknown field"}}"#,
             .rejected(status: 400, category: .invalidRequest), false, false),
            (400, #"{"error":{"message":"private-detail"}}"#,
             .rejected(status: 400, category: .unknown), false, false),
            (413, "", .rejected(status: 413, category: .payloadTooLarge), false, false),
            (403, #"{"error":"Forbidden"}"#, .rejected(status: 403, category: .permissionDenied), false, true),
            (403, #"{"error":"Forbidden"}"#, .rejected(status: 403, category: .proxyForbidden), true, true)
        ]
        let base = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        for (status, body, expected, needsKey, retry) in cases {
            let proxy = expected == .rejected(status: 403, category: .proxyForbidden)
            if proxy { try routes.saveCustom(base) } else { try routes.selectDirect() }
            MockURLProtocol.setHandler { request, _ in
                guard let status else { throw URLError(.notConnectedToInternet) }
                let url = try XCTUnwrap(request.url)
                let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
                return (try XCTUnwrap(response), Data(body.utf8))
            }
            let session = makeSession()
            await session.run()
            XCTAssertEqual(session.phase, .consent)
            XCTAssertTrue(MockURLProtocol.requests().isEmpty)
            session.consent(to: try XCTUnwrap(session.route))
            await session.run()
            XCTAssertEqual(session.phase, .issue)
            let issue = try XCTUnwrap(session.issue)
            if case .rejected(let httpStatus, let category) = expected {
                let reason = category == .invalidRequest
                    ? "伺服器拒絕此請求參數，但未能定位具體欄位。"
                    : category.localizedReason
                let code = "HTTP \(httpStatus) · \(category.code)"
                XCTAssertEqual(issue.error, expected)
                XCTAssertEqual(issue.stageLabel, "分析原相時")
                XCTAssertEqual(issue.reason, reason)
                XCTAssertEqual(issue.code, code)
                XCTAssertEqual(issue.failureSummary, "分析原相時，\(reason)（\(code)）")
            } else {
                let reason = expected == .offline ? "目前離線或網絡連接中斷，未能修姿。" : expected.localizedDescription
                XCTAssertEqual(issue.reason, reason)
                XCTAssertNil(issue.code)
            }
            XCTAssertEqual(issue.needsKey, needsKey)
            XCTAssertEqual(issue.allowsRetry, retry)
            XCTAssertEqual(session.route?.isCustom, proxy)
            let message = issue.position + issue.failureSummary + issue.suggestion
            for token in ["private-detail", "白名單", "proxy.example.invalid", GeminiEndpoint.officialHost, "https://"] {
                XCTAssertFalse(message.contains(token))
            }
            if !proxy { XCTAssertFalse(message.contains("代理")) }
            if !retry { XCTAssertFalse(issue.reason.contains("重試")) }
            await session.run()
            session.resume(skipping: true)
            await session.run()
            XCTAssertEqual(session.phase, .completed)
            XCTAssertEqual(session.results[issue.photo.id], .failed(issue.failureSummary))
            XCTAssertEqual(MockURLProtocol.requests().count, 1)
        }
    }
}
