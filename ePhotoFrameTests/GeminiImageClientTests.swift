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
                "https://gemini-proxy-7q2xnikoga-uc.a.run.app/v1beta/interactions"
            )
            XCTAssertFalse(item.request.url?.absoluteString.contains("/v1beta/v1beta") ?? true)
            XCTAssertNil(URLComponents(url: item.request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "key" }))
            XCTAssertEqual(item.request.value(forHTTPHeaderField: "x-goog-api-key"), "AIza-TEST-KEY")
            XCTAssertEqual(item.request.value(forHTTPHeaderField: "Api-Revision"), "2026-05-20")
            XCTAssertEqual(item.request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            XCTAssertEqual(
                item.request.value(forHTTPHeaderField: "X-Ios-Bundle-Identifier"),
                Bundle.main.bundleIdentifier
            )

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

    func testOmitsBundleIdentifierHeaderWhenNilOrEmpty() async throws {
        let outputImage = Data("ok-img".utf8)
        let responseData = try JSONSerialization.data(withJSONObject: [
            "steps": [[
                "type": "model_output",
                "content": [[
                    "type": "image",
                    "mime_type": "image/jpeg",
                    "data": outputImage.base64EncodedString()
                ]]
            ]]
        ])
        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, responseData)
        }

        let nilBundleClient = GeminiImageClient(session: session, bundleIdentifier: nil)
        _ = try await nilBundleClient.enhanceImage(
            imageData: Data([1, 2, 3]),
            mimeType: "image/jpeg",
            prompt: "p",
            expandToFourByThree: false,
            apiKey: "AIza-TEST"
        )
        try await nilBundleClient.checkModelAccess(apiKey: "AIza-TEST")

        let requests = MockURLProtocol.requests()
        XCTAssertEqual(requests.count, 2)
        for item in requests {
            XCTAssertNil(item.request.value(forHTTPHeaderField: "X-Ios-Bundle-Identifier"))
        }
    }

    func testCheckModelAccessUsesReadOnlyGETWithoutBodyOrPhoto() async throws {
        MockURLProtocol.setHandler { request, _ in
            let body = Data(#"{"name":"models/gemini-nano-banana-3"}"#.utf8)
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }

        try await client.checkModelAccess(apiKey: "  AIza-CHECK-KEY  ")

        let requests = MockURLProtocol.requests()
        XCTAssertEqual(requests.count, 1)
        let recorded = try XCTUnwrap(requests.first)
        XCTAssertEqual(recorded.request.httpMethod, "GET")
        XCTAssertEqual(
            recorded.request.url?.absoluteString,
            "https://gemini-proxy-7q2xnikoga-uc.a.run.app/v1beta/models/gemini-nano-banana-3"
        )
        XCTAssertFalse(recorded.request.url?.absoluteString.contains("/v1beta/v1beta") ?? true)
        XCTAssertFalse(recorded.request.url?.absoluteString.contains("key=") ?? true)
        XCTAssertEqual(recorded.request.value(forHTTPHeaderField: "x-goog-api-key"), "AIza-CHECK-KEY")
        XCTAssertEqual(
            recorded.request.value(forHTTPHeaderField: "X-Ios-Bundle-Identifier"),
            Bundle.main.bundleIdentifier
        )
        XCTAssertNil(recorded.request.value(forHTTPHeaderField: "Content-Type"))
        XCTAssertTrue(recorded.bodyData?.isEmpty ?? true)

        // 空 Key 必須拋出 missingKey 且不得發送網絡請求
        MockURLProtocol.reset()
        do {
            try await client.checkModelAccess(apiKey: "   \n")
            XCTFail("Expected AIError.missingKey")
        } catch let error as AIError {
            XCTAssertEqual(error, .missingKey)
        }
        XCTAssertEqual(MockURLProtocol.requests().count, 0)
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

        // 500 Server Error (even if server echoes key, must never appear in message or error strings)
        MockURLProtocol.setHandler { request, _ in
            let body = Data("{\"error\":{\"message\":\"Internal fail private-detail for \(sentinelKey)\"}}".utf8)
            return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, body)
        }
        await assertError(apiKey: sentinelKey) { error in
            guard case .server(let status, let message) = error else {
                return XCTFail("Expected server error, got \(error)")
            }
            XCTAssertEqual(status, 500)
            XCTAssertEqual(message, "GEM-UNKNOWN")
            XCTAssertFalse(message.contains(sentinelKey))
            XCTAssertFalse(message.contains("private-detail"))
            XCTAssertFalse(error.localizedDescription.contains(sentinelKey))
            XCTAssertFalse(error.localizedDescription.contains("private-detail"))
            XCTAssertFalse(String(describing: error).contains(sentinelKey))
            XCTAssertFalse(String(describing: error).contains("private-detail"))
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

    func testDefaultProxyURLBundleHeaderAndHTTP400DoesNotLeakRawMessage() async throws {
        let sentinelKey = "AIza-SECRET-SENTINEL-400"
        let rawDetail = "private-server-400-detail"
        let payload = #"[{"error":{"code":400,"message":"API key not valid. \#(rawDetail) \#(sentinelKey)","status":"INVALID_ARGUMENT","details":[{"reason":"API_KEY_INVALID"}]}}]"#

        MockURLProtocol.setHandler { request, _ in
            let http = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
            return (http, Data(payload.utf8))
        }

        await assertError(apiKey: sentinelKey) { error in
            XCTAssertEqual(error, .rejected(status: 400, category: .invalidKey))
            XCTAssertFalse(error.localizedDescription.contains(rawDetail))
            XCTAssertFalse(error.localizedDescription.contains(sentinelKey))
            XCTAssertFalse(String(describing: error).contains(rawDetail))
            XCTAssertFalse(String(describing: error).contains(sentinelKey))
        }

        let recorded = try XCTUnwrap(MockURLProtocol.requests().first)
        XCTAssertEqual(
            recorded.request.url?.absoluteString,
            "https://gemini-proxy-7q2xnikoga-uc.a.run.app/v1beta/interactions"
        )
        XCTAssertEqual(
            recorded.request.value(forHTTPHeaderField: "X-Ios-Bundle-Identifier"),
            Bundle.main.bundleIdentifier
        )
    }

    func testClassifiedErrorsForPOSTAndGETAndNoRawLeakage() async throws {
        let sentinelKey = "AIza-SECRET-CLASSIFY-123"
        let secretDetail = "private-detail-do-not-expose"

        let cases: [(Int, String, GeminiErrorCategory)] = [
            (
                400,
                #"[{"error":{"code":400,"message":"API key not valid. \#(secretDetail) \#(sentinelKey)","status":"INVALID_ARGUMENT","details":[{"reason":"API_KEY_INVALID"}]}}]"#,
                .invalidKey
            ),
            (
                400,
                #"{"error":{"code":400,"message":"User location is not supported for the API use. \#(secretDetail)","status":"FAILED_PRECONDITION"}}"#,
                .locationUnsupported
            ),
            (
                400,
                #"{"error":{"code":"invalid_request","message":"\#(secretDetail) \#(sentinelKey)"}}"#,
                .invalidRequest
            ),
            (
                400,
                #"{"error":{"code":400,"message":"Unable to process input image. \#(secretDetail)"}}"#,
                .imageRejected
            ),
            (
                400,
                #"{"error":{"code":400,"message":"\#(secretDetail) \#(sentinelKey)"}}"#,
                .unknown
            ),
            (
                403,
                #"{"error":"Forbidden"}"#,
                .proxyForbidden
            ),
            (
                403,
                #"{"error":{"code":403,"message":"Requests from this iOS client application are blocked. \#(secretDetail)","status":"PERMISSION_DENIED","details":[{"reason":"API_KEY_IOS_APP_BLOCKED"}]}}"#,
                .iosAppRestricted
            ),
            (
                403,
                #"{"error":{"code":403,"message":"Caller does not have permission \#(secretDetail)","status":"PERMISSION_DENIED"}}"#,
                .permissionDenied
            ),
            (
                404,
                #"{"error":{"code":404,"message":"Model not found \#(secretDetail)","status":"NOT_FOUND"}}"#,
                .modelUnavailable
            ),
            (
                413,
                #"{"error":"Payload too large \#(secretDetail)"}"#,
                .payloadTooLarge
            )
        ]

        for (status, body, expectedCategory) in cases {
            MockURLProtocol.setHandler { request, _ in
                (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }

            await assertError(apiKey: sentinelKey) { error in
                XCTAssertEqual(error, .rejected(status: status, category: expectedCategory))
                XCTAssertFalse(error.localizedDescription.contains(secretDetail))
                XCTAssertFalse(error.localizedDescription.contains(sentinelKey))
                XCTAssertFalse((error.recoverySuggestion ?? "").contains(secretDetail))
                XCTAssertFalse((error.recoverySuggestion ?? "").contains(sentinelKey))
                XCTAssertFalse(String(describing: error).contains(secretDetail))
                XCTAssertFalse(String(describing: error).contains(sentinelKey))
            }

            do {
                try await client.checkModelAccess(apiKey: sentinelKey)
                XCTFail("Expected checkModelAccess error for status \(status)")
            } catch let error as AIError {
                XCTAssertEqual(error, .rejected(status: status, category: expectedCategory))
                XCTAssertFalse(error.localizedDescription.contains(secretDetail))
                XCTAssertFalse(error.localizedDescription.contains(sentinelKey))
                XCTAssertFalse(String(describing: error).contains(secretDetail))
                XCTAssertFalse(String(describing: error).contains(sentinelKey))
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testBlocksRedirectsWithoutFollowingOrLeakingKeyOrPhoto() async throws {
        MockURLProtocol.setHandler { request, _ in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 302,
                httpVersion: nil,
                headerFields: ["Location": "https://attacker.example/steal"]
            )!
            return (response, Data())
        }

        await assertError(apiKey: "AIza-REDIRECT-TEST") { error in
            XCTAssertEqual(error, .server(status: 302, message: "GEM-REDIRECT-BLOCKED"))
        }
        XCTAssertEqual(MockURLProtocol.requests().count, 1)

        MockURLProtocol.reset()
        MockURLProtocol.setHandler { request, _ in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 307,
                httpVersion: nil,
                headerFields: ["Location": "https://generativelanguage.googleapis.com/v1beta/models/gemini-nano-banana-3"]
            )!
            return (response, Data())
        }

        do {
            try await client.checkModelAccess(apiKey: "AIza-REDIRECT-TEST")
            XCTFail("Expected redirect to be rejected")
        } catch let error as AIError {
            XCTAssertEqual(error, .server(status: 307, message: "GEM-REDIRECT-BLOCKED"))
        }
        XCTAssertEqual(MockURLProtocol.requests().count, 1)

        let blocker = RedirectBlockingDelegate()
        let task = session.dataTask(with: URLRequest(url: GeminiImageClient.endpointURL))
        let redirectResponse = HTTPURLResponse(
            url: GeminiImageClient.endpointURL,
            statusCode: 307,
            httpVersion: nil,
            headerFields: ["Location": "https://attacker.example/steal"]
        )!
        let redirectedRequest = URLRequest(url: URL(string: "https://attacker.example/steal")!)
        let decision = await withCheckedContinuation { continuation in
            blocker.urlSession(
                session,
                task: task,
                willPerformHTTPRedirection: redirectResponse,
                newRequest: redirectedRequest
            ) { result in
                continuation.resume(returning: result)
            }
        }
        XCTAssertNil(decision)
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
