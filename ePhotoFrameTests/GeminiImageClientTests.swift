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
            let payload: Data
            if request.httpMethod == "GET" {
                payload = Data(#"{"name":"models/gemini-nano-banana-3"}"#.utf8)
            } else {
                payload = responseData
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, payload)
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
            "https://generativelanguage.googleapis.com/v1beta/models/gemini-nano-banana-3"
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

    func testCheckModelAccessAcceptsValidMetadataAndRejectsInvalid200PayloadsWithoutLeakingRawBody() async throws {
        let validPayloads = [
            #"{"name":"models/gemini-nano-banana-3"}"#,
            #"{"name":"models/gemini-nano-banana-3","baseModelId":"gemini-nano-banana-3","version":"001","status":"ACTIVE"}"#,
            #"{"name":"models/gemini-nano-banana-3-001","baseModelId":"gemini-nano-banana-3"}"#
        ]
        for valid in validPayloads {
            MockURLProtocol.setHandler { request, _ in
                (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(valid.utf8))
            }
            try await client.checkModelAccess(apiKey: "AIza-VALID-META")
        }

        let sentinelKey = "AIza-SECRET-200-KEY"
        let secretDetail = "secret-raw-html-or-json-payload"
        let invalidPayloads: [(String, AIError?)] = [
            ("<html><body>Portal \(secretDetail) \(sentinelKey)</body></html>", .invalidResponse),
            ("", .invalidResponse),
            (#"{"steps":[{"type":"model_output"}]}"#, .invalidResponse),
            (#"{}"#, .invalidResponse),
            (#"{"name":"models/gemini-2.5-flash"}"#, .invalidResponse),
            (#"{"name":"gemini-nano-banana-3"}"#, .invalidResponse),
            (#"{"name":"models/gemini-nano-banana-3","error":{"message":"\#(secretDetail) \#(sentinelKey)"}}"#, .invalidResponse),
            (#"{"error":{"message":"\#(secretDetail) \#(sentinelKey)"}}"#, .invalidResponse),
            (
                #"{"error":{"code":400,"message":"API key not valid. \#(secretDetail) \#(sentinelKey)","status":"INVALID_ARGUMENT","details":[{"reason":"API_KEY_INVALID"}]}}"#,
                .rejected(status: 200, category: .invalidKey)
            )
        ]

        for (body, expectedError) in invalidPayloads {
            MockURLProtocol.setHandler { request, _ in
                (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            do {
                try await client.checkModelAccess(apiKey: sentinelKey)
                XCTFail("Expected checkModelAccess to reject invalid 200 payload: \(body)")
            } catch let error as AIError {
                if let expectedError {
                    XCTAssertEqual(error, expectedError, "Mismatch for payload: \(body)")
                }
                XCTAssertFalse(error.localizedDescription.contains(secretDetail))
                XCTAssertFalse(error.localizedDescription.contains(sentinelKey))
                XCTAssertFalse((error.recoverySuggestion ?? "").contains(secretDetail))
                XCTAssertFalse((error.recoverySuggestion ?? "").contains(sentinelKey))
                XCTAssertFalse(String(describing: error).contains(secretDetail))
                XCTAssertFalse(String(describing: error).contains(sentinelKey))
            } catch {
                XCTFail("Unexpected error type: \(error)")
            }
        }
    }

    func testDefaultClientSessionIsEphemeralWithoutURLCacheOrCookies() {
        let defaultClient = GeminiImageClient()
        XCTAssertTrue(defaultClient.session !== URLSession.shared)
        XCTAssertNil(defaultClient.session.configuration.urlCache)
        XCTAssertNil(defaultClient.session.configuration.httpCookieStorage)
        XCTAssertFalse(defaultClient.session.configuration.httpShouldSetCookies)
        XCTAssertEqual(defaultClient.session.configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
    }

    func testRequestsIgnoreAndNeverWriteURLCacheAcrossKeyChanges() async throws {
        CacheableMockURLProtocol.reset()
        defer { CacheableMockURLProtocol.reset() }

        let urlCache = URLCache(memoryCapacity: 1_024_000, diskCapacity: 0)
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = urlCache
        config.requestCachePolicy = .useProtocolCachePolicy
        config.protocolClasses = [CacheableMockURLProtocol.self]
        let cachedSession = URLSession(configuration: config)
        let cachedClient = GeminiImageClient(session: cachedSession)

        let checkRequest = URLRequest(url: GeminiImageClient.modelCheckURL)
        let cachedResponse = HTTPURLResponse(
            url: GeminiImageClient.modelCheckURL,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Cache-Control": "public, max-age=3600"]
        )!
        urlCache.storeCachedResponse(
            CachedURLResponse(
                response: cachedResponse,
                data: Data(#"{"name":"models/gemini-nano-banana-3"}"#.utf8)
            ),
            for: checkRequest
        )
        XCTAssertNotNil(urlCache.cachedResponse(for: checkRequest))

        // 換用新 Key 時，GET 必須忽略舊快取並命中網絡取得 403 Forbidden
        CacheableMockURLProtocol.setHandler { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 403,
                httpVersion: "HTTP/1.1",
                headerFields: ["Cache-Control": "public, max-age=3600"]
            )!
            return (response, Data(#"{"error":"Forbidden"}"#.utf8))
        }

        do {
            try await cachedClient.checkModelAccess(apiKey: "AIza-NEW-KEY")
            XCTFail("Expected 403 proxyForbidden instead of reusing stale URLCache")
        } catch let error as AIError {
            XCTAssertEqual(error, .rejected(status: 403, category: .proxyForbidden))
        }

        // 成功 GET 與 POST（即使伺服器回傳 Cache-Control max-age）都須設忽略快取與停用 cookies；
        // 且使用預設 session 設定與 RedirectBlockingDelegate 時，不會寫入任何 URLCache。
        urlCache.removeAllCachedResponses()
        let outputImage = Data("cache-test-image".utf8)
        let postJSON = try JSONSerialization.data(withJSONObject: [
            "steps": [[
                "type": "model_output",
                "content": [[
                    "type": "image",
                    "mime_type": "image/jpeg",
                    "data": outputImage.base64EncodedString()
                ]]
            ]]
        ])

        CacheableMockURLProtocol.setHandler { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Cache-Control": "public, max-age=3600"]
            )!
            if request.httpMethod == "GET" {
                return (response, Data(#"{"name":"models/gemini-nano-banana-3"}"#.utf8))
            }
            return (response, postJSON)
        }

        let noCacheConfig = GeminiImageClient.makeDefaultSessionConfiguration()
        noCacheConfig.protocolClasses = [CacheableMockURLProtocol.self]
        let noCacheClient = GeminiImageClient(
            session: URLSession(
                configuration: noCacheConfig,
                delegate: RedirectBlockingDelegate(),
                delegateQueue: nil
            )
        )

        try await noCacheClient.checkModelAccess(apiKey: "AIza-KEY-1")
        _ = try await noCacheClient.enhanceImage(
            imageData: Data([1, 2, 3]),
            mimeType: "image/jpeg",
            prompt: "p",
            expandToFourByThree: false,
            apiKey: "AIza-KEY-1"
        )

        let recorded = CacheableMockURLProtocol.requests()
        XCTAssertEqual(recorded.count, 2)
        for request in recorded {
            XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertNil(URLCache.shared.cachedResponse(for: request))
        }

        // 即使某 URLSession 附帶了 URLCache，搭配 RedirectBlockingDelegate 亦不得寫入該 URLCache
        let delegateProtectedConfig = GeminiImageClient.makeDefaultSessionConfiguration()
        delegateProtectedConfig.urlCache = urlCache
        delegateProtectedConfig.protocolClasses = [CacheableMockURLProtocol.self]
        let delegateProtectedClient = GeminiImageClient(
            session: URLSession(
                configuration: delegateProtectedConfig,
                delegate: RedirectBlockingDelegate(),
                delegateQueue: nil
            )
        )

        CacheableMockURLProtocol.reset()
        CacheableMockURLProtocol.setHandler { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Cache-Control": "public, max-age=3600"]
            )!
            if request.httpMethod == "GET" {
                return (response, Data(#"{"name":"models/gemini-nano-banana-3"}"#.utf8))
            }
            return (response, postJSON)
        }

        try await delegateProtectedClient.checkModelAccess(apiKey: "AIza-KEY-2")
        _ = try await delegateProtectedClient.enhanceImage(
            imageData: Data([4, 5, 6]),
            mimeType: "image/jpeg",
            prompt: "p",
            expandToFourByThree: false,
            apiKey: "AIza-KEY-2"
        )

        for request in CacheableMockURLProtocol.requests() {
            XCTAssertNil(urlCache.cachedResponse(for: request))
        }
        XCTAssertEqual(urlCache.currentMemoryUsage, 0)

        // 即使注入的 URLSession 帶有 URLCache 且未設 session delegate，task delegate 亦必須阻止寫入 URLCache
        CacheableMockURLProtocol.reset()
        CacheableMockURLProtocol.setHandler { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Cache-Control": "public, max-age=3600"]
            )!
            if request.httpMethod == "GET" {
                return (response, Data(#"{"name":"models/gemini-nano-banana-3"}"#.utf8))
            }
            return (response, postJSON)
        }

        try await cachedClient.checkModelAccess(apiKey: "AIza-KEY-3")
        _ = try await cachedClient.enhanceImage(
            imageData: Data([7, 8, 9]),
            mimeType: "image/jpeg",
            prompt: "p",
            expandToFourByThree: false,
            apiKey: "AIza-KEY-3"
        )

        for request in CacheableMockURLProtocol.requests() {
            XCTAssertNil(urlCache.cachedResponse(for: request))
        }
        XCTAssertEqual(urlCache.currentMemoryUsage, 0)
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

    func testDirectGooglePOSTClassifiesInvalidKeyArrayWithoutRetryOrLeakage() async throws {
        let sentinelKey = "AIza-SECRET-SENTINEL-400"
        let rawDetail = "private-server-400-detail"
        let payload = #"[{"error":{"code":400,"message":"API key not valid. \#(rawDetail) \#(sentinelKey)","status":"INVALID_ARGUMENT","details":[{"reason":"API_KEY_INVALID"}]}}]"#

        MockURLProtocol.setHandler { request, _ in
            let http = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
            return (http, Data(payload.utf8))
        }

        await assertError(apiKey: sentinelKey) { error in
            XCTAssertTrue(error.localizedDescription.contains("GEM-KEY-INVALID"))
            XCTAssertTrue(error.allowsOriginalFallback)
            XCTAssertFalse(error.localizedDescription.contains(rawDetail))
            XCTAssertFalse(error.localizedDescription.contains(sentinelKey))
            XCTAssertFalse(String(describing: error).contains(rawDetail))
            XCTAssertFalse(String(describing: error).contains(sentinelKey))
        }

        XCTAssertEqual(MockURLProtocol.requests().count, 1)
        let recorded = try XCTUnwrap(MockURLProtocol.requests().first)
        XCTAssertEqual(recorded.request.httpMethod, "POST")
        XCTAssertEqual(recorded.request.value(forHTTPHeaderField: "x-goog-api-key"), sentinelKey)
        XCTAssertEqual(
            recorded.request.url?.absoluteString,
            "https://generativelanguage.googleapis.com/v1beta/interactions"
        )
        XCTAssertEqual(
            recorded.request.value(forHTTPHeaderField: "X-Ios-Bundle-Identifier"),
            Bundle.main.bundleIdentifier
        )
    }

    func testHTTP400DistinguishesLocationFromPrivateImageTextWithoutRetry() async {
        let cases = [
            (#"{"code":400,"message":"User location is not supported for the API use."}"#, "GEM-LOCATION"),
            (#"{"error":{"code":400,"message":"private prompt and image data"}}"#, "GEM-UNKNOWN"),
            (#"{"error":{"code":"parameter_unknown","message":"Unsupported image field"}}"#, "GEM-REQUEST")
        ]
        for (body, code) in cases {
            MockURLProtocol.setHandler { request, _ in
                (HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            await assertError(apiKey: "mock-key") { error in
                XCTAssertTrue(error.localizedDescription.contains(code), "Expected \(code)")
                XCTAssertFalse(error.localizedDescription.contains("private prompt"))
                XCTAssertFalse(error.localizedDescription.contains("重試"))
                XCTAssertTrue(error.allowsOriginalFallback)
            }
            XCTAssertEqual(MockURLProtocol.requests().count, 1)
        }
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

private final class CacheableMockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: Handler?
    nonisolated(unsafe) private static var recordedRequests: [URLRequest] = []

    static func reset() {
        lock.withLock {
            handler = nil
            recordedRequests = []
        }
    }

    static func setHandler(_ newHandler: @escaping Handler) {
        lock.withLock {
            recordedRequests = []
            handler = newHandler
        }
    }

    static func requests() -> [URLRequest] {
        lock.withLock { recordedRequests }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let activeHandler = Self.lock.withLock {
            Self.recordedRequests.append(request)
            return Self.handler
        }
        guard let activeHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try activeHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
