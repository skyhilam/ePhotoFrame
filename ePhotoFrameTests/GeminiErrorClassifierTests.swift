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
        let category = GeminiErrorClassifier.classify(statusCode: 400, data: Data(json.utf8))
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
        let category = GeminiErrorClassifier.classify(statusCode: 400, data: Data(json.utf8))
        XCTAssertEqual(category, .invalidKey)
        XCTAssertEqual(category.code, "GEM-KEY-INVALID")
        XCTAssertTrue(category.needsKeyChange)
    }

    func testBareNumericCodeAndMessageAreRecognized() {
        let body = #"{"code":400,"message":"User location is not supported for the API use."}"#
        XCTAssertEqual(GeminiErrorClassifier.classify(statusCode: 400, data: Data(body.utf8)), .locationUnsupported)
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
            let category = GeminiErrorClassifier.classify(statusCode: 400, data: Data(json.utf8))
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
        let category = GeminiErrorClassifier.classify(statusCode: 400, data: Data(json.utf8))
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
        let category = GeminiErrorClassifier.classify(statusCode: 403, data: Data(json.utf8))
        XCTAssertEqual(category, .iosAppRestricted)
        XCTAssertEqual(category.code, "GEM-KEY-IOS")
        XCTAssertTrue(category.needsKeyChange)
    }

    func testGooglePermissionDeniedAndProxyForbiddenAreDistinct() {
        let proxyJSON = #"{"error":"Forbidden"}"#
        let proxyCategory = GeminiErrorClassifier.classify(statusCode: 403, data: Data(proxyJSON.utf8))
        XCTAssertEqual(proxyCategory, .proxyForbidden)
        XCTAssertEqual(proxyCategory.code, "GEM-PROXY-FORBIDDEN")
        XCTAssertTrue(proxyCategory.needsKeyChange)
        XCTAssertTrue(proxyCategory.localizedReason.contains("白名單"))

        let googleJSON = #"{"error":{"code":403,"message":"Caller does not have permission","status":"PERMISSION_DENIED"}}"#
        let googleCategory = GeminiErrorClassifier.classify(statusCode: 403, data: Data(googleJSON.utf8))
        XCTAssertEqual(googleCategory, .permissionDenied)
        XCTAssertEqual(googleCategory.code, "GEM-PERMISSION")
        XCTAssertFalse(googleCategory.needsKeyChange)

        let serviceBlockedJSON = #"{"error":{"code":403,"message":"Blocked","status":"PERMISSION_DENIED","details":[{"reason":"API_KEY_SERVICE_BLOCKED"}]}}"#
        XCTAssertEqual(
            GeminiErrorClassifier.classify(statusCode: 403, data: Data(serviceBlockedJSON.utf8)),
            .permissionDenied
        )

        let empty403Category = GeminiErrorClassifier.classify(statusCode: 403, data: Data())
        XCTAssertEqual(empty403Category, .permissionDenied)
    }

    func testBillingDisabledAndModelAndPayloadTooLargeAndImageMessages() {
        let billingJSON = #"{"error":{"code":400,"message":"Billing must be enabled","status":"FAILED_PRECONDITION","details":[{"reason":"BILLING_DISABLED"}]}}"#
        let billingCategory = GeminiErrorClassifier.classify(statusCode: 400, data: Data(billingJSON.utf8))
        XCTAssertEqual(billingCategory, .billingOrPrecondition)
        XCTAssertEqual(billingCategory.code, "GEM-PRECONDITION")
        XCTAssertFalse(billingCategory.needsKeyChange)

        let notFound404 = GeminiErrorClassifier.classify(statusCode: 404, data: Data())
        XCTAssertEqual(notFound404, .modelUnavailable)
        XCTAssertEqual(notFound404.code, "GEM-MODEL")
        XCTAssertFalse(notFound404.needsKeyChange)

        let payload413 = GeminiErrorClassifier.classify(statusCode: 413, data: Data("Payload Too Large".utf8))
        XCTAssertEqual(payload413, .payloadTooLarge)
        XCTAssertEqual(payload413.code, "GEM-PAYLOAD-TOO-LARGE")
        XCTAssertFalse(payload413.needsKeyChange)
        XCTAssertTrue(payload413.localizedReason.contains("過大"))

        let imageMessages = [
            "Unable to process input image.",
            "Unsupported MIME type: image/heic",
            "Invalid inline_data in request."
        ]
        for msg in imageMessages {
            let json = #"{"error":{"code":400,"message":"\#(msg)","status":"INVALID_ARGUMENT"}}"#
            let category = GeminiErrorClassifier.classify(statusCode: 400, data: Data(json.utf8))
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
            let category = GeminiErrorClassifier.classify(statusCode: 400, data: payload)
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
        let validModel = try JSONSerialization.jsonObject(
            with: Data(#"{"name":"models/gemini-nano-banana-3","status":"ACTIVE"}"#.utf8)
        )
        XCTAssertNil(GeminiErrorClassifier.classifyExplicitErrorPayload(jsonObject: validModel))

        let embeddedError = try JSONSerialization.jsonObject(
            with: Data(#"{"error":{"code":400,"message":"API key not valid.","details":[{"reason":"API_KEY_INVALID"}]}}"#.utf8)
        )
        XCTAssertEqual(GeminiErrorClassifier.classifyExplicitErrorPayload(jsonObject: embeddedError), .invalidKey)

        let proxyForbidden = try JSONSerialization.jsonObject(
            with: Data(#"{"error":"Forbidden"}"#.utf8)
        )
        XCTAssertEqual(GeminiErrorClassifier.classifyExplicitErrorPayload(jsonObject: proxyForbidden), .proxyForbidden)

        let nullErrorModel = try JSONSerialization.jsonObject(
            with: Data(#"{"name":"models/gemini-nano-banana-3","error":null}"#.utf8)
        )
        XCTAssertNil(GeminiErrorClassifier.classifyExplicitErrorPayload(jsonObject: nullErrorModel))
    }

    func testUnknownParameterWithImageFieldTokenClassifiesAsInvalidRequest() {
        let json = #"{"error":{"code":400,"message":"Invalid JSON payload received. Unknown name \"aspect_ratio\" at 'response_format': Cannot find field.","status":"INVALID_ARGUMENT"}}"#
        let category = GeminiErrorClassifier.classify(statusCode: 400, data: Data(json.utf8))
        XCTAssertEqual(category, .invalidRequest)
        XCTAssertEqual(category.code, "GEM-REQUEST")
        XCTAssertEqual(
            GeminiErrorCategory.availableRegionsURL.absoluteString,
            "https://ai.google.dev/gemini-api/docs/available-regions"
        )
    }
}
