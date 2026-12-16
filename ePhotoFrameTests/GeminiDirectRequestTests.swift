import XCTest
@testable import ePhotoFrame

final class GeminiDirectRequestTests: XCTestCase {
    func testInvalidKeyArrayReturnsSafeReasonAfterOneDirectGoogleRequest() async throws {
        defer { MockURLProtocol.reset() }
        let payload = #"[{"error":{"code":400,"message":"API key not valid. Please pass a valid API key.","status":"INVALID_ARGUMENT","details":[{"reason":"API_KEY_INVALID"}]}}]"#
        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }

        let client = GeminiImageClient(session: MockURLProtocol.makeSession())
        do {
            _ = try await client.enhanceImage(
                imageData: Data([0]), mimeType: "image/jpeg", prompt: "test",
                expandToFourByThree: false, apiKey: "test-key"
            )
            XCTFail("Expected an invalid key error")
        } catch let error as AIError {
            XCTAssertTrue(error.localizedDescription.contains("GEM-KEY-INVALID"))
            XCTAssertTrue(error.localizedDescription.contains("無效"))
            XCTAssertFalse(error.localizedDescription.contains("API key not valid"))
            XCTAssertTrue(error.allowsOriginalFallback)
        }

        let requests = MockURLProtocol.requests()
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first?.request)
        XCTAssertEqual(request.url?.absoluteString, "https://generativelanguage.googleapis.com/v1beta/interactions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Ios-Bundle-Identifier"), Bundle.main.bundleIdentifier)
    }
}
