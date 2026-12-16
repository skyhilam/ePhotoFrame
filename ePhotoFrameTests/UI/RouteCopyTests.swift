import XCTest
@testable import ePhotoFrame

@MainActor
final class RouteCopyTests: XCTestCase {
    func testDefaultCopyHidesBothDestinationsAndPrivateComponents() throws {
        let base = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid:8443/mock-private")
        for route in [GeminiRoute.direct, .custom(base)] {
            let copy = RouteCopy(route: route)
            let messages = [copy.destination, copy.check, copy.confirmation, copy.consent(count: 3),
                            copy.missingKey, copy.processing, copy.retry]
            for message in messages {
                for token in [GeminiEndpoint.officialHost, "proxy", "example", ".invalid", "8443",
                              "mock-private", "://", "v1beta", "白名單"] {
                    XCTAssertFalse(message.localizedCaseInsensitiveContains(token))
                }
                XCTAssertEqual(message.contains("代理"), route.isCustom)
            }
            XCTAssertEqual(copy.destination, route.isCustom ? "自訂代理" : "直連 Google")
            XCTAssertTrue(copy.check.contains("不傳送相片或提示詞"))
            XCTAssertTrue(copy.consent(count: 3).contains("3 張原相"))
            for message in messages.dropFirst() {
                XCTAssertTrue(message.contains("Key"))
                XCTAssertTrue(message.contains(route.isCustom ? "轉交 Google" : "直接傳送至 Google"))
            }
            if route.isCustom {
                XCTAssertTrue(copy.confirmation.contains("可讀取"))
                XCTAssertTrue(copy.consent(count: 3).contains("可讀取"))
            }
        }
    }
}
