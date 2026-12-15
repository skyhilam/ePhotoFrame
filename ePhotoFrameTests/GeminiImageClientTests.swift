import XCTest
@testable import ePhotoFrame

final class GeminiImageClientTests: XCTestCase {
    private var session: URLSession!
    private var client: GeminiImageClient!

    override func setUp() {
        super.setUp()
        MockURLProtocol.reset()
        session = MockURLProtocol.makeSession()
        client = GeminiImageClient(session: session)
    }

    override func tearDown() {
        MockURLProtocol.reset()
        super.tearDown()
    }

    func testRequestURLHeadersAndJSONBodyWithAndWithoutExpand() async throws {
        let inputImage = Data("fake-jpeg-input".utf8)
        let outputImage = Data("fake-jpeg-output".utf8)
        let responseJSON: [String: Any] = [
            "steps": [
                ["type": "thought", "content": [["type": "text", "text": "thinking"]]],
                ["type": "model_output", "content": [[
                    "type": "image",
                    "mime_type": "image/jpeg",
                    "data": outputImage.base64EncodedString()
                ]]]
            ]
        ]
        let responseData = try JSONSerialization.data(withJSONObject: responseJSON)

        MockURLProtocol.setHandler { request, _ in
            let http = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            return (http, responseData)
        }

        // 1. 啟用擴圖：response_format 必須有 aspect_ratio: "4:3"
        let resultWithExpand = try await client.enhanceImage(
            imageData: inputImage,
            mimeType: "image/png",
            prompt: "test prompt expand",
            expandToFourByThree: true,
            apiKey: "AIza-TEST-KEY"
        )
        XCTAssertEqual(resultWithExpand.imageData, outputImage)

        // 2. 停用擴圖：response_format 唔可以有 aspect_ratio
        let resultNoExpand = try await client.enhanceImage(
            imageData: inputImage,
            mimeType: "image/jpeg",
            prompt: "test prompt no expand",
            expandToFourByThree: false,
            apiKey: "AIza-TEST-KEY"
        )
        XCTAssertEqual(resultNoExpand.imageData, outputImage)

        let recorded = MockURLProtocol.requests()
        XCTAssertEqual(recorded.count, 2)

        for (index, item) in recorded.enumerated() {
            XCTAssertEqual(item.request.httpMethod, "POST")
            XCTAssertEqual(
                item.request.url?.absoluteString,
                "https://generativelanguage.googleapis.com/v1beta/interactions"
            )
            XCTAssertEqual(item.request.value(forHTTPHeaderField: "x-goog-api-key"), "AIza-TEST-KEY")
            XCTAssertEqual(item.request.value(forHTTPHeaderField: "Api-Revision"), "2026-05-20")
            XCTAssertEqual(item.request.value(forHTTPHeaderField: "Content-Type"), "application/json")

            let bodyData = try XCTUnwrap(item.bodyData)
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
            XCTAssertEqual(json["model"] as? String, "gemini-nano-banana-3")
            XCTAssertEqual(json["store"] as? Bool, false)

            let input = try XCTUnwrap(json["input"] as? [[String: Any]])
            XCTAssertEqual(input.count, 2)
            XCTAssertEqual(input[0]["type"] as? String, "text")
            XCTAssertEqual(input[1]["type"] as? String, "image")
            XCTAssertEqual(input[1]["data"] as? String, inputImage.base64EncodedString())
            XCTAssertEqual(input[1]["mime_type"] as? String, index == 0 ? "image/png" : "image/jpeg")

            let format = try XCTUnwrap(json["response_format"] as? [String: Any])
            XCTAssertEqual(format["type"] as? String, "image")
            XCTAssertEqual(format["mime_type"] as? String, "image/jpeg")
            if index == 0 {
                XCTAssertEqual(format["aspect_ratio"] as? String, "4:3")
            } else {
                XCTAssertNil(format["aspect_ratio"])
            }
        }
    }

    func testResponseParsingMissingImageAndInvalidJSON() async throws {
        // 合法 JSON 但無 image step -> noImage
        let noImageJSON = Data("{\"steps\":[{\"type\":\"model_output\",\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}]}".utf8)
        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, noImageJSON)
        }

        do {
            _ = try await client.enhanceImage(
                imageData: Data([1, 2, 3]),
                mimeType: "image/jpeg",
                prompt: "p",
                expandToFourByThree: false,
                apiKey: "key"
            )
            XCTFail("Expected AIError.noImage")
        } catch let error as AIError {
            XCTAssertEqual(error, .noImage)
            XCTAssertTrue(error.allowsOriginalFallback)
        }

        // 壞 JSON -> invalidResponse
        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("<html>not json</html>".utf8))
        }

        do {
            _ = try await client.enhanceImage(
                imageData: Data([1, 2, 3]),
                mimeType: "image/jpeg",
                prompt: "p",
                expandToFourByThree: false,
                apiKey: "key"
            )
            XCTFail("Expected AIError.invalidResponse")
        } catch let error as AIError {
            XCTAssertEqual(error, .invalidResponse)
        }
    }

    func testHTTPErrorMappingOfflineAndKeyNeverLeaksInErrors() async {
        let sentinelKey = "AIza-SECRET-SENTINEL-KEY-99999"

        // 401 Unauthorized
        MockURLProtocol.setHandler { request, _ in
            let body = Data("{\"error\":{\"message\":\"Bad key \(sentinelKey)\"}}".utf8)
            return (HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!, body)
        }
        await assertError(apiKey: sentinelKey) { error in
            XCTAssertEqual(error, .unauthorized)
            XCTAssertFalse(error.localizedDescription.contains(sentinelKey))
            XCTAssertFalse(String(describing: error).contains(sentinelKey))
        }

        // 429 Rate Limited
        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: nil)!, Data())
        }
        await assertError(apiKey: sentinelKey) { error in
            XCTAssertEqual(error, .rateLimited)
            XCTAssertFalse(error.localizedDescription.contains(sentinelKey))
        }

        // 500 Server Error (even if server echoes key, must be redacted)
        MockURLProtocol.setHandler { request, _ in
            let body = Data("{\"error\":{\"message\":\"Internal fail for \(sentinelKey)\"}}".utf8)
            return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, body)
        }
        await assertError(apiKey: sentinelKey) { error in
            guard case .server(let status, let message) = error else {
                return XCTFail("Expected server error, got \(error)")
            }
            XCTAssertEqual(status, 500)
            XCTAssertFalse(message.contains(sentinelKey))
            XCTAssertFalse(error.localizedDescription.contains(sentinelKey))
            XCTAssertFalse(String(describing: error).contains(sentinelKey))
        }

        // Offline
        MockURLProtocol.setHandler { _, _ in
            throw URLError(.notConnectedToInternet)
        }
        await assertError(apiKey: sentinelKey) { error in
            XCTAssertEqual(error, .offline)
            XCTAssertTrue(error.allowsOriginalFallback)
        }

        // Missing Key -> 0 network requests
        MockURLProtocol.reset()
        await assertError(apiKey: "   ") { error in
            XCTAssertEqual(error, .missingKey)
        }
        XCTAssertEqual(MockURLProtocol.requests().count, 0)
    }

    func testPromptBuilderIncludesOnlyEnabledOptions() {
        let allPrompt = PromptBuilder.buildPrompt(for: .default)
        XCTAssertTrue(allPrompt.contains("畫質修復"))
        XCTAssertTrue(allPrompt.contains("智能擴圖"))
        XCTAssertTrue(allPrompt.contains("自然修姿"))

        let qualityOnly = PromptBuilder.buildPrompt(
            for: EnhancementOptions(quality: true, expand: false, pose: false)
        )
        XCTAssertTrue(qualityOnly.contains("畫質修復"))
        XCTAssertFalse(qualityOnly.contains("智能擴圖"))
        XCTAssertFalse(qualityOnly.contains("自然修姿"))
    }

    private func assertError(apiKey: String, verify: (AIError) -> Void) async {
        do {
            _ = try await client.enhanceImage(
                imageData: Data([1, 2, 3]),
                mimeType: "image/jpeg",
                prompt: "p",
                expandToFourByThree: false,
                apiKey: apiKey
            )
            XCTFail("Expected AIError")
        } catch let error as AIError {
            verify(error)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }
}
