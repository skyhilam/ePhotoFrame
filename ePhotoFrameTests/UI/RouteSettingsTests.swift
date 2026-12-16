import XCTest
@testable import ePhotoFrame

@MainActor
final class RouteSettingsTests: XCTestCase {
    private actor Checker: GeminiModelChecking {
        private(set) var destinations: [GeminiRoute] = []

        func checkModelAccess(apiKey: String, route: GeminiRoute) async throws {
            destinations.append(route)
        }
    }

    private func makeSettings(_ routes: any GeminiEndpointStore, checker: Checker = Checker()) -> RouteSettings {
        let settings = RouteSettings(keys: InMemoryAPIKeyStore(initialKey: "mock-key"), routes: routes, checker: checker)
        settings.load()
        return settings
    }

    func testConnectionAnnouncementDescribesModelCheckWithoutExposingHostOrKey() async throws {
        let base = try GeminiEndpoint.normalizeCustomBase("https://private.invalid:8443/edge")
        for route in [GeminiRoute.direct, .custom(base)] {
            let settings = makeSettings(InMemoryGeminiEndpointStore(initialRoute: route))
            await settings.checkConnection(to: route)
            let check = settings.check
            XCTAssertEqual(check.state, .success)
            XCTAssertEqual(check.accessibilityLabel, "\(check.title)。\(check.state.detail)")
            XCTAssertTrue(check.accessibilityLabel.contains(RouteCopy(route: route).modeName))
            XCTAssertTrue(check.accessibilityLabel.contains("沒有上傳相片"))
            XCTAssertTrue(check.accessibilityLabel.contains("不保證可以修圖"))
            for token in [GeminiEndpoint.officialHost, "private.invalid", "8443", "edge", "mock-key"] {
                XCTAssertFalse(check.accessibilityLabel.contains(token))
            }
        }
    }

    func testDirectTapCannotReplaceActiveProxyWithoutConfirmation() throws {
        let base = try GeminiEndpoint.normalizeCustomBase("https://proxy.invalid")
        let routes = InMemoryGeminiEndpointStore(initialRoute: .custom(base))
        let settings = makeSettings(routes)
        settings.selectDirect()
        settings.selectDirect()
        XCTAssertEqual(settings.route, .custom(base))
        XCTAssertEqual(try routes.loadRoute(), .custom(base))
        XCTAssertNil(settings.checkRoute)
    }

    func testSavedProxyTapConfirmsOnceOrCancelsWithoutChangingSelection() async throws {
        let base = try GeminiEndpoint.normalizeCustomBase("https://proxy.invalid/edge")
        let routes = InMemoryGeminiEndpointStore(savedCustomBase: base)
        let settings = makeSettings(routes)
        await settings.checkConnection(to: .direct)
        settings.selectDirect()
        XCTAssertNil(settings.pending)
        XCTAssertEqual(settings.check.state, .success)

        settings.selectCustom()
        XCTAssertEqual(settings.pending, .activate(base))
        XCTAssertEqual(settings.pending?.message, RouteCopy.proxy.confirmation)
        XCTAssertFalse(try XCTUnwrap(settings.pending).message.contains("proxy.invalid"))
        XCTAssertEqual(settings.route, .direct)
        XCTAssertNil(settings.checkRoute)
        settings.selectCustom()
        settings.selectDirect()
        settings.requestDelete()
        settings.edit("https://other.invalid")
        XCTAssertEqual(settings.pending, .activate(base))
        XCTAssertTrue(settings.draft.isEmpty)
        settings.cancel()
        XCTAssertEqual(settings.checkRoute, .direct)
        XCTAssertEqual(try routes.loadRoute(), .direct)

        settings.selectCustom()
        settings.confirm()
        settings.confirm()
        settings.selectCustom()
        XCTAssertNil(settings.pending)
        XCTAssertEqual(settings.route, .custom(base))
        XCTAssertEqual(settings.check.state, .idle)
        XCTAssertEqual(makeSettings(routes).checkRoute, .custom(base))
    }

    func testFirstProxyDraftBlocksDismissAndCheckUntilSavedOrDiscarded() async throws {
        let routes = InMemoryGeminiEndpointStore()
        let checker = Checker()
        let settings = makeSettings(routes, checker: checker)
        settings.selectCustom()
        XCTAssertTrue(settings.hasChanges)
        XCTAssertEqual(settings.route, .direct)
        XCTAssertNil(settings.checkRoute)
        settings.edit("http://proxy.invalid")
        settings.requestSave()
        XCTAssertEqual(settings.validation, GeminiEndpointValidationError.mustUseHTTPS.errorDescription)
        XCTAssertFalse(settings.requestDismiss())
        XCTAssertEqual(settings.pending, .unsaved)
        XCTAssertFalse(settings.confirm())
        XCTAssertTrue(settings.hasChanges)
        settings.edit("https://proxy.invalid/v1beta/path")
        settings.requestSave()
        XCTAssertFalse(try XCTUnwrap(settings.validation).contains("v1beta"))
        let input = "https://proxy.invalid/edge"
        settings.edit(input)
        settings.selectCustom()
        settings.selectDirect()
        settings.load()
        XCTAssertEqual(settings.draft, input)
        XCTAssertFalse(settings.requestDismiss())
        XCTAssertTrue(try XCTUnwrap(settings.pending).message.contains(RouteCopy.proxy.confirmation))
        XCTAssertFalse(try XCTUnwrap(settings.pending).message.contains("proxy.invalid"))
        settings.cancel()
        XCTAssertEqual(settings.draft, input)
        await settings.checkConnection(to: .direct)
        let destinations = await checker.destinations
        XCTAssertTrue(destinations.isEmpty)
        XCTAssertEqual(try routes.loadRoute(), .direct)
        XCTAssertFalse(settings.requestDismiss())
        XCTAssertTrue(settings.confirm())
        let base = try GeminiEndpoint.normalizeCustomBase(input)
        XCTAssertEqual(settings.checkRoute, .custom(base))
        XCTAssertTrue(settings.requestDismiss())
        settings.edit("https://replacement.invalid")
        XCTAssertFalse(settings.requestDismiss())
        XCTAssertTrue(settings.discard())
        XCTAssertTrue(settings.draft.isEmpty)
        XCTAssertEqual(try routes.loadRoute(), .custom(base))
    }

    func testReplaceDirectAndDeleteEachRequireConfirmationAndInvalidateCheck() async throws {
        let base = try GeminiEndpoint.normalizeCustomBase("https://proxy.invalid")
        let routes = InMemoryGeminiEndpointStore(initialRoute: .custom(base))
        let settings = makeSettings(routes)
        await settings.checkConnection(to: .custom(base))
        settings.selectCustom()
        XCTAssertEqual(settings.check.state, .success)
        let input = "https://replacement.invalid"
        let replacement = try GeminiEndpoint.normalizeCustomBase(input)
        settings.edit(input)
        settings.requestSave()
        XCTAssertEqual(settings.pending, .activate(replacement))
        XCTAssertEqual(settings.route, .custom(base))
        settings.cancel()
        XCTAssertTrue(settings.hasChanges)
        settings.requestSave()
        settings.confirm()
        XCTAssertEqual(settings.route, .custom(replacement))
        XCTAssertEqual(settings.check.state, .idle)

        await settings.checkConnection(to: .custom(replacement))
        settings.selectDirect()
        XCTAssertEqual(settings.pending, .direct)
        XCTAssertTrue(try XCTUnwrap(settings.pending).message.contains(RouteCopy.direct.confirmation))
        settings.cancel()
        XCTAssertEqual(try routes.loadRoute(), .custom(replacement))
        settings.selectDirect()
        settings.confirm()
        XCTAssertEqual(settings.check.state, .idle)
        XCTAssertEqual(makeSettings(routes).route, .direct)
        XCTAssertEqual(settings.savedBase, replacement)

        await settings.checkConnection(to: .direct)
        settings.requestDelete()
        XCTAssertEqual(settings.pending, .delete)
        XCTAssertTrue(try XCTUnwrap(settings.pending).message.contains(RouteCopy.direct.confirmation))
        settings.cancel()
        XCTAssertEqual(try routes.loadSavedCustomBase(), replacement)
        settings.requestDelete()
        settings.confirm()
        XCTAssertNil(try routes.loadSavedCustomBase())
        XCTAssertEqual(settings.checkRoute, .direct)
        XCTAssertEqual(settings.check.state, .idle)
    }

    func testUnreadableSettingsRequireExplicitResetAndChangedRouteCannotSend() async throws {
        let routes = InMemoryGeminiEndpointStore()
        let checker = Checker()
        let settings = makeSettings(routes, checker: checker)
        let base = try GeminiEndpoint.normalizeCustomBase("https://proxy.invalid")
        try routes.saveCustom(base)
        await settings.checkConnection(to: .direct)
        XCTAssertEqual(settings.checkRoute, .custom(base))
        routes.injectCorruptedData(Data())
        settings.load()
        XCTAssertNil(settings.route)
        XCTAssertNil(settings.checkRoute)
        XCTAssertTrue(settings.issue?.contains("GEM-ROUTE") == true)
        await settings.checkConnection(to: .direct)
        let destinations = await checker.destinations
        XCTAssertTrue(destinations.isEmpty)
        settings.requestDelete()
        settings.cancel()
        XCTAssertThrowsError(try routes.loadRoute())
        settings.requestDelete()
        settings.confirm()
        XCTAssertEqual(settings.checkRoute, .direct)
    }

    func testFailedSaveKeepsDraftAndDoesNotDismissOrCheckDirect() async {
        struct WriteFailure: GeminiEndpointStore {
            func loadRoute() throws -> GeminiRoute { .direct }
            func loadSavedCustomBase() throws -> URL? { nil }
            func saveCustom(_ url: URL) throws { throw GeminiEndpointStoreError.keychainFailure(status: -1) }
            func selectDirect() throws { XCTFail("Unexpected switch") }
            func deleteCustom() throws { XCTFail("Unexpected deletion") }
        }

        let checker = Checker()
        let settings = makeSettings(WriteFailure(), checker: checker)
        settings.selectCustom()
        settings.edit("https://proxy.invalid")
        XCTAssertFalse(settings.requestDismiss())
        XCTAssertFalse(settings.confirm())
        XCTAssertEqual(settings.draft, "https://proxy.invalid")
        XCTAssertEqual(settings.route, .direct)
        XCTAssertTrue(settings.hasChanges)
        XCTAssertTrue(settings.issue?.contains("GEM-ROUTE") == true)
        XCTAssertNil(settings.checkRoute)
        await settings.checkConnection(to: .direct)
        let attempted = await checker.destinations
        XCTAssertTrue(attempted.isEmpty)

        settings.requestDiscard()
        settings.cancel()
        XCTAssertTrue(settings.hasChanges)
        settings.requestDiscard()
        XCTAssertFalse(settings.discard())
        XCTAssertTrue(settings.requestDismiss())
    }
}
