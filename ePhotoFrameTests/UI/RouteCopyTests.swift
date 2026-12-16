import XCTest
@testable import ePhotoFrame

@MainActor
final class RouteCopyTests: XCTestCase {
    private actor Checker: GeminiModelChecking {
        private(set) var destinations: [GeminiRoute] = []

        func checkModelAccess(apiKey: String, route: GeminiRoute) async throws {
            destinations.append(route)
        }
    }

    func testDirectCopyNamesGoogleWithoutProxyOrAllowlist() {
        let copy = RouteCopy(route: .direct)
        XCTAssertEqual(copy.destination, "直連 Google · generativelanguage.googleapis.com")
        XCTAssertTrue(copy.check.contains("不傳送相片或提示詞"))
        XCTAssertTrue(copy.consent(count: 2).contains("2 張原相"))
        for text in [copy.destination + copy.check, copy.consent(count: 2), copy.missingKey, copy.processing, copy.retry] {
            XCTAssertTrue(text.contains("generativelanguage.googleapis.com"))
            XCTAssertFalse(text.contains("代理"))
            XCTAssertFalse(text.contains("白名單"))
        }
    }

    func testCustomCopyDisclosesHostWithoutPathOrKeyValue() throws {
        let base = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid/mock-key-value")
        let copy = RouteCopy(route: .custom(base))
        XCTAssertEqual(copy.destination, "自訂代理 · proxy.example.invalid")
        XCTAssertTrue(copy.check.contains("經此自訂代理"))
        XCTAssertTrue(copy.check.contains("不傳送相片或提示詞"))
        XCTAssertTrue(copy.consent(count: 3).contains("3 張原相"))
        XCTAssertTrue(copy.consent(count: 3).contains("再轉交 Google"))
        for text in [copy.destination + copy.check, copy.consent(count: 3), copy.missingKey,
                     copy.processing, copy.retry, copy.confirmation] {
            XCTAssertTrue(text.contains("proxy.example.invalid"))
            XCTAssertTrue(text.contains("轉交 Google"))
            XCTAssertFalse(text.contains("mock-key-value"))
            XCTAssertFalse(text.contains("/v1beta"))
            XCTAssertFalse(text.contains("白名單"))
        }
    }

    func testUnconfirmedOrChangedRouteNeverChecksAnotherDestination() async throws {
        let routes = InMemoryGeminiEndpointStore()
        let checker = Checker()
        let settings = RouteSettings(keys: InMemoryAPIKeyStore(initialKey: "mock-key"), routes: routes, checker: checker)
        settings.load()
        XCTAssertEqual(settings.checkRoute, .direct)
        await settings.checkConnection(to: .direct)
        XCTAssertEqual(settings.check.state, .success)

        settings.editCustom()
        XCTAssertEqual(settings.check.state, .idle)
        XCTAssertNil(settings.checkRoute)
        XCTAssertTrue(settings.draft.isEmpty)
        settings.draft = "http://proxy.example.invalid"
        XCTAssertNil(settings.validatedBase())
        XCTAssertEqual(settings.validation, GeminiEndpointValidationError.mustUseHTTPS.errorDescription)
        await settings.checkConnection(to: .direct)

        settings.draft = "https://proxy.example.invalid/"
        let base = try XCTUnwrap(settings.validatedBase())
        XCTAssertEqual(try routes.loadRoute(), .direct)
        XCTAssertNil(settings.checkRoute)
        settings.save(base)
        XCTAssertEqual(settings.checkRoute, .custom(base))
        XCTAssertTrue(settings.draft.isEmpty)
        await settings.checkConnection(to: .custom(base))
        XCTAssertEqual(settings.check.state, .success)
        settings.selectDirect()
        XCTAssertEqual(settings.check.state, .idle)
        XCTAssertEqual(settings.checkRoute, .direct)
        XCTAssertEqual(settings.savedBase, base)

        try routes.saveCustom(base)
        await settings.checkConnection(to: .direct)
        XCTAssertEqual(settings.checkRoute, .custom(base))
        let destinations = await checker.destinations
        XCTAssertEqual(destinations, [.direct, .custom(base)])
        settings.delete()
        XCTAssertNil(settings.savedBase)
        XCTAssertEqual(settings.checkRoute, .direct)
    }

    func testUnreadableSettingsRequireExplicitReset() async {
        let routes = InMemoryGeminiEndpointStore()
        routes.injectCorruptedData(Data())
        let checker = Checker()
        let settings = RouteSettings(keys: InMemoryAPIKeyStore(initialKey: "mock-key"), routes: routes, checker: checker)
        settings.load()
        XCTAssertNil(settings.checkRoute)
        XCTAssertTrue(settings.issue?.contains("GEM-ROUTE") == true)
        await settings.checkConnection(to: .direct)
        let destinations = await checker.destinations
        XCTAssertTrue(destinations.isEmpty)
        XCTAssertThrowsError(try routes.loadRoute())
        settings.delete()
        XCTAssertEqual(settings.checkRoute, .direct)
    }
}
