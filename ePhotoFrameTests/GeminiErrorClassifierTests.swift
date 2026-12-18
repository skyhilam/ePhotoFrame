import XCTest
@testable import ePhotoFrame

final class GeminiErrorClassifierTests: XCTestCase {
    func testTopLevelArrayAPIKeyInvalidClassifiesAsInvalidKey() {
        let json = """
        [
          {
            "error": {
              "code": 400,
              "message": "API key not valid. Please pass a valid API key.",
              "status": "INVALID_ARGUMENT",
              "details": [
                {
                  "@type": "type.googleapis.com/google.rpc.ErrorInfo",
                  "reason": "API_KEY_INVALID"
                }
              ]
            }
          }
        ]
        """
        let category = GeminiErrorClassifier.classify(statusCode: 400, data: Data(json.utf8), route: .direct)
        XCTAssertEqual(category, .invalidKey)
        XCTAssertEqual(category.code, "GEM-KEY-INVALID")
        XCTAssertTrue(category.needsKeyChange)
    }

    func testTopLevelObjectAndNumericCodeClassification() {
        let json = """
        {
          "error": {
            "code": 400,
            "message": "API key expired. Please renew the API key.",
            "status": "INVALID_ARGUMENT"
          }
        }
        """
        let category = GeminiErrorClassifier.classify(statusCode: 400, data: Data(json.utf8), route: .direct)
        XCTAssertEqual(category, .invalidKey)
        XCTAssertEqual(category.code, "GEM-KEY-INVALID")
        XCTAssertTrue(category.needsKeyChange)
    }

    func testBareNumericCodeAndMessageAreRecognized() {
        let body = #"{"code":400,"message":"User location is not supported for the API use."}"#
        XCTAssertEqual(GeminiErrorClassifier.classify(statusCode: 400, data: Data(body.utf8), route: .direct), .locationUnsupported)
    }

    func testInteractionsStringCodes() {
        let cases: [(String, GeminiErrorCategory, String)] = [
            ("invalid_request", .invalidRequest, "GEM-REQUEST"),
            ("parameter_unknown", .invalidRequest, "GEM-REQUEST"),
            ("failed_precondition", .billingOrPrecondition, "GEM-PRECONDITION"),
            ("permission_denied", .permissionDenied, "GEM-PERMISSION"),
            ("not_found", .modelUnavailable, "GEM-MODEL")
        ]

        for (stringCode, expectedCategory, expectedCode) in cases {
            let json = #"{"error":{"code":"\#(stringCode)","message":"Opaque error detail"}}"#
            let category = GeminiErrorClassifier.classify(statusCode: 400, data: Data(json.utf8), route: .direct)
            XCTAssertEqual(category, expectedCategory, "Failed for string code \(stringCode)")
            XCTAssertEqual(category.code, expectedCode)
            XCTAssertFalse(category.needsKeyChange)
        }
    }

    func testLocationUnsupportedBeatsFailedPrecondition() {
        let json = """
        {
          "error": {
            "code": 400,
            "message": "User location is not supported for the API use.",
            "status": "FAILED_PRECONDITION"
          }
        }
        """
        let category = GeminiErrorClassifier.classify(statusCode: 400, data: Data(json.utf8), route: .direct)
        XCTAssertEqual(category, .locationUnsupported)
        XCTAssertEqual(category.code, "GEM-LOCATION")
        XCTAssertFalse(category.needsKeyChange)
        XCTAssertTrue(category.localizedReason.contains("不支援此所在地"))
        XCTAssertFalse(category.localizedReason.contains("VPN"))
    }

    func testIOSAppRestrictedReason() {
        let json = """
        {
          "error": {
            "code": 403,
            "message": "Requests from this iOS client application <empty> are blocked.",
            "status": "PERMISSION_DENIED",
            "details": [
              {
                "reason": "API_KEY_IOS_APP_BLOCKED"
              }
            ]
          }
        }
        """
        let category = GeminiErrorClassifier.classify(statusCode: 403, data: Data(json.utf8), route: .direct)
        XCTAssertEqual(category, .iosAppRestricted)
        XCTAssertEqual(category.code, "GEM-KEY-IOS")
        XCTAssertTrue(category.needsKeyChange)
    }

    func testGooglePermissionDeniedAndProxyForbiddenAreDistinctByRoute() throws {
        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let customRoute = GeminiRoute.custom(customBase)

        let proxyJSON = #"{"error":"Forbidden"}"#
        let proxyCategory = GeminiErrorClassifier.classify(statusCode: 403, data: Data(proxyJSON.utf8), route: customRoute)
        XCTAssertEqual(proxyCategory, .proxyForbidden)
        XCTAssertEqual(proxyCategory.code, "GEM-PROXY-FORBIDDEN")
        XCTAssertTrue(proxyCategory.needsKeyChange)
        XCTAssertTrue(proxyCategory.localizedReason.contains("自訂代理拒絕存取，請向代理管理者確認此 Key，或改回直連 Google"))
        XCTAssertFalse(proxyCategory.localizedReason.contains("白名單"))
        XCTAssertFalse(proxyCategory.recoverySuggestion.contains("白名單"))

        // 直連時 403 {"error":"Forbidden"} 必須歸為 permissionDenied，且不可出現代理或白名單字眼
        let directForbidden = GeminiErrorClassifier.classify(statusCode: 403, data: Data(proxyJSON.utf8), route: .direct)
        XCTAssertEqual(directForbidden, .permissionDenied)
        XCTAssertEqual(directForbidden.code, "GEM-PERMISSION")
        XCTAssertFalse(directForbidden.needsKeyChange)
        XCTAssertFalse(directForbidden.localizedReason.contains("代理"))
        XCTAssertFalse(directForbidden.localizedReason.contains("白名單"))
        XCTAssertFalse(directForbidden.recoverySuggestion.contains("代理"))
        XCTAssertFalse(directForbidden.recoverySuggestion.contains("白名單"))

        let googleJSON = #"{"error":{"code":403,"message":"Caller does not have permission","status":"PERMISSION_DENIED"}}"#
        let googleCategory = GeminiErrorClassifier.classify(statusCode: 403, data: Data(googleJSON.utf8), route: .direct)
        XCTAssertEqual(googleCategory, .permissionDenied)
        XCTAssertEqual(googleCategory.code, "GEM-PERMISSION")
        XCTAssertFalse(googleCategory.needsKeyChange)

        let serviceBlockedJSON = #"{"error":{"code":403,"message":"Blocked","status":"PERMISSION_DENIED","details":[{"reason":"API_KEY_SERVICE_BLOCKED"}]}}"#
        XCTAssertEqual(
            GeminiErrorClassifier.classify(statusCode: 403, data: Data(serviceBlockedJSON.utf8), route: .direct),
            .permissionDenied
        )

        let empty403Category = GeminiErrorClassifier.classify(statusCode: 403, data: Data(), route: .direct)
        XCTAssertEqual(empty403Category, .permissionDenied)
    }

    func testBillingDisabledAndModelAndPayloadTooLargeAndImageMessages() {
        let billingJSON = #"{"error":{"code":400,"message":"Billing must be enabled","status":"FAILED_PRECONDITION","details":[{"reason":"BILLING_DISABLED"}]}}"#
        let billingCategory = GeminiErrorClassifier.classify(statusCode: 400, data: Data(billingJSON.utf8), route: .direct)
        XCTAssertEqual(billingCategory, .billingOrPrecondition)
        XCTAssertEqual(billingCategory.code, "GEM-PRECONDITION")
        XCTAssertFalse(billingCategory.needsKeyChange)

        let notFound404 = GeminiErrorClassifier.classify(statusCode: 404, data: Data(), route: .direct)
        XCTAssertEqual(notFound404, .modelUnavailable)
        XCTAssertEqual(notFound404.code, "GEM-MODEL")
        XCTAssertFalse(notFound404.needsKeyChange)

        let payload413 = GeminiErrorClassifier.classify(statusCode: 413, data: Data("Payload Too Large".utf8), route: .direct)
        XCTAssertEqual(payload413, .payloadTooLarge)
        XCTAssertEqual(payload413.code, "GEM-PAYLOAD-TOO-LARGE")
        XCTAssertFalse(payload413.needsKeyChange)
        XCTAssertTrue(payload413.localizedReason.contains("超出伺服器傳輸上限"))
        XCTAssertFalse(payload413.localizedReason.contains("代理"))

        let imageMessages = [
            "Unable to process input image.",
            "Unsupported MIME type: image/heic",
            "Invalid inline_data in request."
        ]
        for msg in imageMessages {
            let json = #"{"error":{"code":400,"message":"\#(msg)","status":"INVALID_ARGUMENT"}}"#
            let category = GeminiErrorClassifier.classify(statusCode: 400, data: Data(json.utf8), route: .direct)
            XCTAssertEqual(category, .imageRejected, "Failed for image message: \(msg)")
            XCTAssertEqual(category.code, "GEM-IMAGE")
            XCTAssertFalse(category.needsKeyChange)
        }
    }

    func testEmptyNonJSONAndUnknown400ReturnUnknownWithoutRetryAdvice() {
        let inputs: [Data] = [
            Data(),
            Data("<html>502 Bad Gateway</html>".utf8),
            Data(#"{"error":{"code":400,"message":"private prompt and image data"}}"#.utf8),
            Data(#"{"error":{"code":400,"message":"Completely unexpected failure"}}"#.utf8)
        ]

        for payload in inputs {
            let category = GeminiErrorClassifier.classify(statusCode: 400, data: payload, route: .direct)
            XCTAssertEqual(category, .unknown)
            XCTAssertEqual(category.code, "GEM-UNKNOWN")
            XCTAssertFalse(category.needsKeyChange)
            XCTAssertFalse(category.localizedReason.contains("稍後再試"))
            XCTAssertFalse(category.localizedReason.contains("重試"))
            XCTAssertFalse((category.recoverySuggestion).contains("稍後再試"))
            XCTAssertFalse((category.recoverySuggestion).contains("重試"))
        }
    }

    func testAIErrorServerNeverInsertsMessageAndRejectedUsesWhitelistOnly() {
        let serverError = AIError.server(status: 500, message: "secret-raw-body")
        XCTAssertFalse(serverError.localizedDescription.contains("secret-raw-body"))
        XCTAssertTrue(serverError.localizedDescription.contains("500"))

        let rejected = AIError.rejected(status: 400, category: .locationUnsupported)
        XCTAssertTrue(rejected.allowsOriginalFallback)
        XCTAssertTrue(rejected.localizedDescription.contains("HTTP 400"))
        XCTAssertTrue(rejected.localizedDescription.contains("GEM-LOCATION"))
        XCTAssertTrue(rejected.localizedDescription.contains("不支援此所在地"))
    }

    func testExplicitErrorPayloadIgnoresValidModelMetadataWithStatusField() throws {
        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let customRoute = GeminiRoute.custom(customBase)

        let validModel = try JSONSerialization.jsonObject(
            with: Data(#"{"name":"models/gemini-nano-banana-3","status":"ACTIVE"}"#.utf8)
        )
        XCTAssertNil(GeminiErrorClassifier.classifyExplicitErrorPayload(jsonObject: validModel, route: .direct))

        let embeddedError = try JSONSerialization.jsonObject(
            with: Data(#"{"error":{"code":400,"message":"API key not valid.","details":[{"reason":"API_KEY_INVALID"}]}}"#.utf8)
        )
        XCTAssertEqual(GeminiErrorClassifier.classifyExplicitErrorPayload(jsonObject: embeddedError, route: .direct), .invalidKey)

        let proxyForbidden = try JSONSerialization.jsonObject(
            with: Data(#"{"error":"Forbidden"}"#.utf8)
        )
        XCTAssertEqual(GeminiErrorClassifier.classifyExplicitErrorPayload(jsonObject: proxyForbidden, route: customRoute), .proxyForbidden)
        XCTAssertEqual(GeminiErrorClassifier.classifyExplicitErrorPayload(jsonObject: proxyForbidden, route: .direct), .permissionDenied)

        let nullErrorModel = try JSONSerialization.jsonObject(
            with: Data(#"{"name":"models/gemini-nano-banana-3","error":null}"#.utf8)
        )
        XCTAssertNil(GeminiErrorClassifier.classifyExplicitErrorPayload(jsonObject: nullErrorModel, route: .direct))
    }

    func testUnknownParameterWithImageFieldTokenClassifiesAsInvalidRequest() {
        let json = #"{"error":{"code":400,"message":"Invalid JSON payload received. Unknown name \"aspect_ratio\" at 'response_format': Cannot find field.","status":"INVALID_ARGUMENT"}}"#
        let category = GeminiErrorClassifier.classify(statusCode: 400, data: Data(json.utf8), route: .direct)
        XCTAssertEqual(category, .invalidRequest)
        XCTAssertEqual(category.code, "GEM-REQUEST")
        XCTAssertEqual(
            GeminiErrorCategory.availableRegionsURL.absoluteString,
            "https://ai.google.dev/gemini-api/docs/available-regions"
        )
    }

    /// 僅使用合成 mock fixture，不代表 Google 或代理真實會如此回覆。
    func testSchemaViolationMentioningImageIsNotImageRejected() throws {
        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let customRoute = GeminiRoute.custom(customBase)

        let mockFixtures: [(GeminiRoute, String)] = [
            (
                .direct,
                #"{"error":{"code":400,"status":"INVALID_ARGUMENT","message":"Invalid response_format.schema for image pose property: unable to process image field constraint.","details":[{"@type":"type.googleapis.com/google.rpc.BadRequest","fieldViolations":[{"field":"response_format.schema.properties.image","description":"too many states for constrained decoding"}]}]}}"#
            ),
            (
                customRoute,
                #"{"error":{"code":"invalid_request","message":"The specified schema for image output is too complex and has too many states for constrained decoding."}}"#
            ),
            (
                .custom(customBase),
                #"{"error":{"code":"invalid_request_error","message":"Unsupported image schema nesting depth exceeds limit."}}"#
            )
        ]

        for (route, json) in mockFixtures {
            let category = GeminiErrorClassifier.classify(statusCode: 400, data: Data(json.utf8), route: route)
            XCTAssertEqual(category, .invalidRequest, "Schema violation mentioning image must not become GEM-IMAGE: \(json)")
            XCTAssertNotEqual(category, .imageRejected)
            XCTAssertEqual(category.code, "GEM-REQUEST")
            XCTAssertFalse(category.needsKeyChange)
            XCTAssertFalse(category.allowsRetry)
        }
    }

    /// 僅使用合成 mock fixture，不代表 Google 或代理真實會如此回覆。
    func testRequestRejectionDetailClassificationPriorityAndControlledCopy() throws {
        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let customRoute = GeminiRoute.custom(customBase)

        let sentinelKey = "AIza-SENTINEL-DETAIL-KEY"
        let sentinelHost = "secret-proxy.example.invalid"
        let sentinelParam = "secret_param_val_999"

        let cases: [(GeminiRoute, String, GeminiErrorCategory, GeminiRequestRejectionDetail?)] = [
            // 高優先序 reason 仍須最先判斷（即使同時出現 BadRequest fieldViolations）
            (
                .direct,
                #"{"error":{"code":400,"status":"INVALID_ARGUMENT","message":"API key not valid","details":[{"reason":"API_KEY_INVALID"},{"@type":"type.googleapis.com/google.rpc.BadRequest","fieldViolations":[{"field":"response_format.schema"}]}]}}"#,
                .invalidKey,
                nil
            ),
            (
                .direct,
                #"{"error":{"code":400,"status":"FAILED_PRECONDITION","message":"User location is not supported for the API use.","details":[{"reason":"USER_LOCATION_UNSUPPORTED"}]}}"#,
                .locationUnsupported,
                nil
            ),
            (
                .direct,
                #"{"error":{"code":400,"status":"FAILED_PRECONDITION","details":[{"reason":"BILLING_DISABLED"}]}}"#,
                .billingOrPrecondition,
                nil
            ),
            // Schema 細分（Google INVALID_ARGUMENT 與代理 invalid_request / invalid_request_error）
            (
                .direct,
                #"{"error":{"code":400,"status":"INVALID_ARGUMENT","message":"Schema error \#(sentinelParam)","details":[{"@type":"type.googleapis.com/google.rpc.BadRequest","fieldViolations":[{"field":"response_format.schema.properties.proposals","description":"too complex \#(sentinelKey) \#(sentinelHost)"}]}]}}"#,
                .invalidRequest,
                .schemaRejected
            ),
            (
                customRoute,
                #"{"error":{"code":"invalid_request_error","message":"The specified schema is not supported by this model because constrained decoding has too many states."}}"#,
                .invalidRequest,
                .schemaRejected
            ),
            // 已知欄位不被接受
            (
                .direct,
                #"{"error":{"code":400,"status":"INVALID_ARGUMENT","message":"Invalid JSON payload received. Unknown name \"aspect_ratio\" at 'response_format': Cannot find field."}}"#,
                .invalidRequest,
                .fieldNotAccepted
            ),
            (
                customRoute,
                #"{"error":{"code":"invalid_request","message":"Unsupported field value","details":[{"@type":"type.googleapis.com/google.rpc.BadRequest","fieldViolations":[{"field":"response_format.mime_type","description":"\#(sentinelParam)"}]}]}}"#,
                .invalidRequest,
                .fieldNotAccepted
            ),
            (
                customRoute,
                #"{"error":{"code":"PARAMETER_UNKNOWN","message":"Unknown parameter","details":[{"@type":"BadRequest","fieldViolations":[{"field":"store","description":"\#(sentinelParam)"}]}]}}"#,
                .invalidRequest,
                .fieldNotAccepted
            ),
            // 未能定位的一般參數拒絕（含未知私有欄位名稱不得回顯）
            (
                .direct,
                #"{"error":{"code":400,"status":"INVALID_ARGUMENT","message":"Validation failed for \#(sentinelParam) at \#(sentinelHost)"}}"#,
                .invalidRequest,
                .unlocated
            ),
            (
                customRoute,
                #"{"error":{"code":"invalid_request_error","message":"Bad request","details":[{"@type":"type.googleapis.com/google.rpc.BadRequest","fieldViolations":[{"field":"\#(sentinelParam)","description":"\#(sentinelKey)"}]}]}}"#,
                .invalidRequest,
                .unlocated
            ),
            (
                customRoute,
                #"{"error":{"code":"PARAMETER_UNKNOWN","message":"Opaque parameter rejection"}}"#,
                .invalidRequest,
                .unlocated
            )
        ]

        for (route, json, expectedCategory, expectedDetail) in cases {
            let result = GeminiErrorClassifier.classifyDetailed(statusCode: 400, data: Data(json.utf8), route: route)
            XCTAssertEqual(result.category, expectedCategory, "Failed category for: \(json)")
            XCTAssertEqual(result.requestRejectionDetail, expectedDetail, "Failed detail for: \(json)")
            XCTAssertEqual(
                GeminiErrorClassifier.classifyRequestRejectionDetail(statusCode: 400, data: Data(json.utf8), route: route),
                expectedDetail
            )
        }

        // 所有 GeminiRequestRejectionDetail 文案須受控、固定、無域名/重試/更換 Key 字眼
        let allSubcodes = Set(GeminiRequestRejectionDetail.allCases.map(\.code))
        XCTAssertEqual(allSubcodes.count, GeminiRequestRejectionDetail.allCases.count)
        for detail in GeminiRequestRejectionDetail.allCases {
            for text in [detail.code, detail.localizedReason, detail.recoverySuggestion] {
                XCTAssertFalse(text.isEmpty)
                XCTAssertFalse(text.contains("重試"))
                XCTAssertFalse(text.contains("稍後再試"))
                XCTAssertFalse(text.contains("Key"))
                XCTAssertFalse(text.contains("代理"))
                XCTAssertFalse(text.contains("白名單"))
                XCTAssertFalse(text.contains("://"))
                XCTAssertFalse(text.contains(sentinelKey))
                XCTAssertFalse(text.contains(sentinelHost))
                XCTAssertFalse(text.contains(sentinelParam))
                XCTAssertNil(text.range(of: #"[A-Za-z0-9-]+\.[A-Za-z]{2,}"#, options: .regularExpression))
            }
        }
    }

    func testAllErrorCopyNeverContainsURLHostOrWhitelistAssumptions() {
        let categories: [GeminiErrorCategory] = [
            .locationUnsupported, .invalidKey, .iosAppRestricted, .proxyForbidden,
            .permissionDenied, .billingOrPrecondition, .modelUnavailable,
            .imageRejected, .payloadTooLarge, .invalidRequest, .unknown
        ]
        let aiErrors: [AIError] = [
            .missingKey, .routeUnavailable, .consentRequired, .offline,
            .unauthorized, .rateLimited,
            .server(status: 500, message: "https://proxy.example.invalid/raw"),
            .invalidResponse, .noImage, .settingsChanged, .cancelled
        ] + categories.map { .rejected(status: 400, category: $0) }

        let forbiddenTokens = [
            "http://", "https://", "://",
            "generativelanguage.googleapis.com",
            "proxy.example.invalid",
            "白名單"
        ]

        let assertNoHostOrURL: (String, String) -> Void = { label, copy in
            XCTAssertFalse(copy.isEmpty, "Empty copy for \(label)")
            for token in forbiddenTokens {
                XCTAssertFalse(copy.contains(token), "\(label) leaked \(token): \(copy)")
            }
            XCTAssertNil(
                copy.range(of: #"[A-Za-z0-9-]+\.[A-Za-z]{2,}"#, options: .regularExpression),
                "\(label) contained domain-like text: \(copy)"
            )
        }

        for category in categories {
            assertNoHostOrURL("category.localizedReason(\(category))", category.localizedReason)
            assertNoHostOrURL("category.recoverySuggestion(\(category))", category.recoverySuggestion)
        }

        for error in aiErrors {
            XCTAssertTrue(error.allowsOriginalFallback)
            for copy in [error.localizedDescription, error.recoverySuggestion ?? "", error.sendReason] {
                XCTAssertFalse(copy.contains("傳送原相"))
                XCTAssertFalse(copy.contains("用原相"))
            }
            assertNoHostOrURL("error.description(\(error))", error.errorDescription ?? "")
            assertNoHostOrURL("error.suggestion(\(error))", error.recoverySuggestion ?? "")
        }

        let checkFailures: [KeyConnectionCheck.Failure] = [
            .missingKey, .keychain, .route, .offline, .invalidResponse,
            .server(status: 429), .server(status: 500)
        ] + categories.map { .rejected($0, status: 400) }
        for failure in checkFailures {
            assertNoHostOrURL("checkFailure.reason(\(failure))", failure.reason)
            assertNoHostOrURL("checkFailure.detail(\(failure))", failure.detail)
        }

        XCTAssertTrue(AIError.consentRequired.localizedDescription.contains("你同意後，才會按所選路線上傳相片和 API Key"))
        XCTAssertFalse(AIError.consentRequired.localizedDescription.contains("代理"))
    }
}
