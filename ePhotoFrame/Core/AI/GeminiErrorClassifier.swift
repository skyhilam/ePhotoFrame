import Foundation

/// Gemini 與自訂代理回應的安全錯誤分類，僅輸出受控預設說明與固定代號。
public enum GeminiErrorCategory: Equatable, Sendable {
    public static let availableRegionsURL = URL(string: "https://ai.google.dev/gemini-api/docs/available-regions")!

    case locationUnsupported
    case invalidKey
    case iosAppRestricted
    case proxyForbidden
    case permissionDenied
    case billingOrPrecondition
    case modelUnavailable
    case imageRejected
    case payloadTooLarge
    case invalidRequest
    case unknown

    public var code: String {
        switch self {
        case .locationUnsupported:
            return "GEM-LOCATION"
        case .invalidKey:
            return "GEM-KEY-INVALID"
        case .iosAppRestricted:
            return "GEM-KEY-IOS"
        case .proxyForbidden:
            return "GEM-PROXY-FORBIDDEN"
        case .permissionDenied:
            return "GEM-PERMISSION"
        case .billingOrPrecondition:
            return "GEM-PRECONDITION"
        case .modelUnavailable:
            return "GEM-MODEL"
        case .imageRejected:
            return "GEM-IMAGE"
        case .payloadTooLarge:
            return "GEM-PAYLOAD-TOO-LARGE"
        case .invalidRequest:
            return "GEM-REQUEST"
        case .unknown:
            return "GEM-UNKNOWN"
        }
    }

    public var needsKeyChange: Bool {
        switch self {
        case .invalidKey, .iosAppRestricted, .proxyForbidden:
            return true
        case .locationUnsupported,
             .permissionDenied,
             .billingOrPrecondition,
             .modelUnavailable,
             .imageRejected,
             .payloadTooLarge,
             .invalidRequest,
             .unknown:
            return false
        }
    }

    public var allowsRetry: Bool {
        switch self {
        case .iosAppRestricted,
             .proxyForbidden,
             .permissionDenied,
             .billingOrPrecondition,
             .modelUnavailable:
            return true
        case .locationUnsupported,
             .invalidKey,
             .imageRejected,
             .payloadTooLarge,
             .invalidRequest,
             .unknown:
            return false
        }
    }

    public var localizedReason: String {
        switch self {
        case .locationUnsupported:
            return "Google 目前不支援此所在地使用該 Gemini API，請勿嘗試繞過地區限制。"
        case .invalidKey:
            return "Gemini API Key 無效或格式不正確，請檢查並更換有效的 API Key。"
        case .iosAppRestricted:
            return "此 Gemini API Key 受 iOS 應用程式限制，目前的 Bundle ID 未獲授權，請檢查金鑰設定或更換 API Key。"
        case .proxyForbidden:
            return "自訂代理拒絕存取，請向代理管理者確認此 Key，或改回直連 Google。"
        case .permissionDenied:
            return "Google 拒絕存取此請求，請檢查 API Key 權限或專案服務是否已啟用。"
        case .billingOrPrecondition:
            return "Gemini 專案尚未符合使用前置條件（例如未啟用帳單或服務限制），目前無法使用，請檢查帳戶設定。"
        case .modelUnavailable:
            return "找不到或無法存取指定的 Gemini 模型，請確認帳戶權限與設定。"
        case .imageRejected:
            return "Gemini 無法處理這張相片的格式或內容，請更換其他相片。"
        case .payloadTooLarge:
            return "相片或請求檔案過大，超出伺服器傳輸上限，請改用較小的相片。"
        case .invalidRequest:
            return "送往 Gemini 的請求參數不被接受，請檢查設定或 App 版本。"
        case .unknown:
            return "Gemini 未能完成請求，系統無法安全判斷具體原因。"
        }
    }

    public var recoverySuggestion: String {
        switch self {
        case .locationUnsupported:
            return "請查閱 Google Gemini 支援地區文件。"
        case .invalidKey:
            return "請到設定檢查並更換有效的 Gemini API Key。"
        case .iosAppRestricted:
            return "請到 Google Cloud 主控台確認 iOS Bundle ID 限制，或更換未受限的 API Key。"
        case .proxyForbidden:
            return "請向自訂代理管理者確認此 Key，或在設定改回「直連 Google」。"
        case .permissionDenied:
            return "請檢查 Google Cloud 專案的 API 權限與服務啟用狀態。"
        case .billingOrPrecondition:
            return "請檢查 Google Cloud 帳單或專案前置條件設定。"
        case .modelUnavailable:
            return "請確認帳號可使用 \(GeminiImageClient.modelName) 模型。"
        case .imageRejected:
            return "請改用另一張相片或調整格式。"
        case .payloadTooLarge:
            return "請改用檔案較小的相片。"
        case .invalidRequest:
            return "請檢查 App 更新或請求設定。"
        case .unknown:
            return "請檢查修圖設定或略過這張。"
        }
    }
}

/// HTTP 400 / 請求參數被拒（GEM-REQUEST）的受控細分原因；僅對應固定香港繁體中文提示與固定子代號，
/// 絕不存入或顯示伺服器原文、欄位值、參數值、URL、主機、API Key、相片或 prompt。
public enum GeminiRequestRejectionDetail: String, Equatable, Sendable, CaseIterable {
    case schemaRejected
    case fieldNotAccepted
    case unlocated

    public var code: String {
        switch self {
        case .schemaRejected:
            return "GEM-REQUEST-SCHEMA"
        case .fieldNotAccepted:
            return "GEM-REQUEST-FIELD"
        case .unlocated:
            return "GEM-REQUEST-UNLOCATED"
        }
    }

    public var localizedReason: String {
        switch self {
        case .schemaRejected:
            return "結構化輸出格式（Schema）過於複雜或不受支援。"
        case .fieldNotAccepted:
            return "請求中有已知欄位或參數不被接受。"
        case .unlocated:
            return "伺服器拒絕此請求參數，但未能定位具體欄位。"
        }
    }

    public var recoverySuggestion: String {
        switch self {
        case .schemaRejected:
            return "請檢查 App 版本或改用其他修姿檔位，或略過這張相片。"
        case .fieldNotAccepted:
            return "請檢查 App 版本或請求設定，或略過這張相片。"
        case .unlocated:
            return "請檢查 App 版本或請求設定，或略過這張相片。"
        }
    }
}

/// 受控分類結果，於保留既有 `GeminiErrorCategory` 同時安全附帶 `invalidRequest` 的細分原因。
public struct GeminiErrorClassification: Equatable, Sendable {
    public let category: GeminiErrorCategory
    public let requestRejectionDetail: GeminiRequestRejectionDetail?

    public init(category: GeminiErrorCategory, requestRejectionDetail: GeminiRequestRejectionDetail? = nil) {
        self.category = category
        self.requestRejectionDetail = requestRejectionDetail
    }
}

/// 容錯解析 Google REST / Interactions 與代理錯誤回應並依固定優先序分類。
///
/// 絕不依裝置時區、Locale 或語言封鎖請求，亦不把伺服器原文回傳給 UI。
public enum GeminiErrorClassifier {
    private struct BadRequestFieldSignals {
        var hasSchemaPath = false
        var hasKnownNonInputFieldPath = false
        var hasKnownInputFieldPath = false

        var hasAnyKnownFieldPath: Bool {
            hasKnownNonInputFieldPath || hasKnownInputFieldPath
        }
    }

    public static func classify(statusCode: Int, data: Data, route: GeminiRoute) -> GeminiErrorCategory {
        classifyDetailed(statusCode: statusCode, data: data, route: route).category
    }

    public static func classifyRequestRejectionDetail(
        statusCode: Int,
        data: Data,
        route: GeminiRoute
    ) -> GeminiRequestRejectionDetail? {
        classifyDetailed(statusCode: statusCode, data: data, route: route).requestRejectionDetail
    }

    public static func classifyDetailed(
        statusCode: Int,
        data: Data,
        route: GeminiRoute
    ) -> GeminiErrorClassification {
        if statusCode == 413 {
            return GeminiErrorClassification(category: .payloadTooLarge)
        }

        let jsonObject: Any? = data.isEmpty ? nil : (try? JSONSerialization.jsonObject(with: data, options: []))

        if statusCode == 403, isProxyForbidden(jsonObject: jsonObject) {
            return GeminiErrorClassification(category: route.isCustom ? .proxyForbidden : .permissionDenied)
        }

        if let errorDict = extractErrorDictionary(from: jsonObject),
           let classification = classifyDetailed(errorDict: errorDict) {
            return classification
        }

        return GeminiErrorClassification(category: classify(httpStatus: statusCode))
    }

    /// 僅在 JSON 明確帶有 `error` 結構時分類錯誤（用於 2xx 回應防衛，不誤判模型 metadata 欄位）。
    static func classifyExplicitErrorPayload(jsonObject: Any, route: GeminiRoute) -> GeminiErrorCategory? {
        classifyExplicitErrorPayloadDetailed(jsonObject: jsonObject, route: route)?.category
    }

    static func classifyExplicitErrorPayloadDetailed(
        jsonObject: Any,
        route: GeminiRoute
    ) -> GeminiErrorClassification? {
        if isProxyForbidden(jsonObject: jsonObject) {
            return GeminiErrorClassification(category: route.isCustom ? .proxyForbidden : .permissionDenied)
        }

        if let errorDict = extractExplicitErrorDictionary(from: jsonObject) {
            return classifyDetailed(errorDict: errorDict) ?? GeminiErrorClassification(category: .unknown)
        }

        if let dict = jsonObject as? [String: Any],
           let errorValue = dict["error"],
           !(errorValue is NSNull) {
            return GeminiErrorClassification(category: .unknown)
        }

        return nil
    }

    private static func isProxyForbidden(jsonObject: Any?) -> Bool {
        guard let topDict = jsonObject as? [String: Any],
              let proxyError = topDict["error"] as? String else {
            return false
        }
        return proxyError.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare("forbidden") == .orderedSame
    }

    private static func classifyDetailed(errorDict: [String: Any]) -> GeminiErrorClassification? {
        let reasons = extractReasons(from: errorDict)
        for reason in reasons {
            if let category = classify(reason: reason) {
                return GeminiErrorClassification(category: category)
            }
        }

        let fieldSignals = extractBadRequestFieldSignals(from: errorDict)
        let code = (errorDict["code"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let status = (errorDict["status"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = (errorDict["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyMessage = (message?.isEmpty == false) ? message : nil

        // 帳號／地區／權限／帳單等高優先序訊息保持最先判斷。
        if let nonEmptyMessage,
           let highPriority = classifyHighPriorityMessage(nonEmptyMessage) {
            return GeminiErrorClassification(category: highPriority)
        }

        // Schema 偵測必須排在 modelUnavailable（例如 schema not supported by model）及 image 啟發式之前。
        if fieldSignals.hasSchemaPath || (nonEmptyMessage.map(isSchemaRejectionMessage) ?? false) {
            return GeminiErrorClassification(category: .invalidRequest, requestRejectionDetail: .schemaRejected)
        }

        if let nonEmptyMessage,
           let modelCategory = classifyModelUnavailableMessage(nonEmptyMessage) {
            return GeminiErrorClassification(category: modelCategory)
        }

        // 未知參數的訊息可能包含 image 或 mime_type 等欄位名稱。
        if code?.uppercased() == "PARAMETER_UNKNOWN" {
            let detail: GeminiRequestRejectionDetail = (fieldSignals.hasAnyKnownFieldPath ||
                (nonEmptyMessage.map(isKnownFieldRejectionMessage) ?? false))
                ? .fieldNotAccepted
                : .unlocated
            return GeminiErrorClassification(category: .invalidRequest, requestRejectionDetail: detail)
        }

        // BadRequest 指向明確的非輸入請求欄位（例如 response_format / store / model）。
        if fieldSignals.hasKnownNonInputFieldPath {
            return GeminiErrorClassification(category: .invalidRequest, requestRejectionDetail: .fieldNotAccepted)
        }

        if fieldSignals.hasKnownInputFieldPath {
            if let nonEmptyMessage, isImageRejectedMessage(nonEmptyMessage), !isGeneralInvalidRequestMessage(nonEmptyMessage) {
                return GeminiErrorClassification(category: .imageRejected)
            }
            return GeminiErrorClassification(category: .invalidRequest, requestRejectionDetail: .fieldNotAccepted)
        }

        if let nonEmptyMessage, isKnownFieldRejectionMessage(nonEmptyMessage) {
            return GeminiErrorClassification(category: .invalidRequest, requestRejectionDetail: .fieldNotAccepted)
        }

        if let nonEmptyMessage, isGeneralInvalidRequestMessage(nonEmptyMessage) {
            return GeminiErrorClassification(category: .invalidRequest, requestRejectionDetail: .unlocated)
        }

        if let nonEmptyMessage, isImageRejectedMessage(nonEmptyMessage) {
            return GeminiErrorClassification(category: .imageRejected)
        }

        if let status, !status.isEmpty,
           let category = classify(statusOrCode: status) {
            return GeminiErrorClassification(
                category: category,
                requestRejectionDetail: category == .invalidRequest ? .unlocated : nil
            )
        }

        if let code, let category = classify(statusOrCode: code) {
            return GeminiErrorClassification(
                category: category,
                requestRejectionDetail: category == .invalidRequest ? .unlocated : nil
            )
        }

        return nil
    }

    private static func extractExplicitErrorDictionary(from jsonObject: Any?) -> [String: Any]? {
        if let array = jsonObject as? [Any] {
            for element in array {
                if let dict = element as? [String: Any],
                   let nested = dict["error"] as? [String: Any] {
                    return nested
                }
            }
            return nil
        }

        guard let dict = jsonObject as? [String: Any],
              let nested = dict["error"] as? [String: Any] else {
            return nil
        }
        return nested
    }

    private static func extractErrorDictionary(from jsonObject: Any?) -> [String: Any]? {
        if let explicit = extractExplicitErrorDictionary(from: jsonObject) {
            return explicit
        }

        guard let dict = jsonObject as? [String: Any] else {
            return nil
        }

        if dict["error"] == nil,
           dict["details"] != nil || dict["status"] != nil || dict["code"] is String || dict["code"] is Int {
            return dict
        }

        return nil
    }

    private static func extractReasons(from errorDict: [String: Any]) -> [String] {
        guard let details = errorDict["details"] as? [Any] else {
            return []
        }
        return details.compactMap { item -> String? in
            guard let detail = item as? [String: Any],
                  let reason = detail["reason"] as? String else {
                return nil
            }
            let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed.uppercased()
        }
    }

    /// 僅當 `details[].@type` 為 `BadRequest` 時讀取 `fieldViolations[].field` 並以路徑前綴分類，絕不保留欄位原文或 description。
    private static func extractBadRequestFieldSignals(from errorDict: [String: Any]) -> BadRequestFieldSignals {
        var signals = BadRequestFieldSignals()
        guard let details = errorDict["details"] as? [Any] else {
            return signals
        }

        let knownNonInputRoots: Set<String> = [
            "response_format", "responseformat",
            "model", "store",
            "generation_config", "generationconfig",
            "system_instruction", "systeminstruction",
            "tools", "tool_config", "toolconfig",
            "safety_settings", "safetysettings",
            "api_revision", "apirevision",
            "parameters", "config", "contents",
            "aspect_ratio", "aspectratio",
            "response_mime_type", "responsemimetype"
        ]

        for item in details {
            guard let detail = item as? [String: Any],
                  let rawType = (detail["@type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  isBadRequestDetailType(rawType),
                  let violations = detail["fieldViolations"] as? [Any] else {
                continue
            }

            for rawViolation in violations {
                guard let violation = rawViolation as? [String: Any],
                      let rawField = violation["field"] as? String else {
                    continue
                }
                let segments = normalizedFieldPathSegments(rawField)
                guard let first = segments.first else { continue }

                if isSchemaFieldPath(segments) {
                    signals.hasSchemaPath = true
                } else if knownNonInputRoots.contains(first) {
                    signals.hasKnownNonInputFieldPath = true
                } else if first == "input" {
                    signals.hasKnownInputFieldPath = true
                }
            }
        }

        return signals
    }

    private static func isBadRequestDetailType(_ lowerType: String) -> Bool {
        lowerType == "badrequest" ||
            lowerType.hasSuffix("/google.rpc.badrequest") ||
            lowerType.hasSuffix(".badrequest")
    }

    private static func normalizedFieldPathSegments(_ rawField: String) -> [String] {
        rawField
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split { character in
                character == "." || character == "[" || character == "]"
            }
            .map(String.init)
            .filter { !$0.isEmpty && !$0.allSatisfy(\.isNumber) }
    }

    private static func isSchemaFieldPath(_ segments: [String]) -> Bool {
        if segments.first == "schema" {
            return true
        }
        let schemaRootTokens: Set<String> = [
            "response_schema", "responseschema",
            "response_json_schema", "responsejsonschema"
        ]
        if let first = segments.first, schemaRootTokens.contains(first) {
            return true
        }
        if segments.count >= 2 {
            let pair = (segments[0], segments[1])
            if pair == ("response_format", "schema") ||
                pair == ("responseformat", "schema") ||
                pair == ("response_format", "response_schema") ||
                pair == ("response_format", "response_json_schema") ||
                pair == ("generation_config", "response_schema") ||
                pair == ("generation_config", "response_json_schema") ||
                pair == ("generationconfig", "responseschema") ||
                pair == ("generationconfig", "responsejsonschema") {
                return true
            }
            for idx in 0..<(segments.count - 1) {
                if (segments[idx] == "response_format" || segments[idx] == "responseformat") &&
                    segments[idx + 1] == "schema" {
                    return true
                }
            }
        }
        return false
    }

    private static func classify(reason: String) -> GeminiErrorCategory? {
        switch reason {
        case "API_KEY_INVALID":
            return .invalidKey
        case "API_KEY_IOS_APP_BLOCKED":
            return .iosAppRestricted
        case "API_KEY_SERVICE_BLOCKED", "SERVICE_DISABLED":
            return .permissionDenied
        case "BILLING_DISABLED", "ACCOUNT_STATE_INVALID":
            return .billingOrPrecondition
        case "USER_LOCATION_UNSUPPORTED", "LOCATION_UNSUPPORTED":
            return .locationUnsupported
        case "MODEL_NOT_FOUND":
            return .modelUnavailable
        default:
            return nil
        }
    }

    private static func classifyHighPriorityMessage(_ message: String) -> GeminiErrorCategory? {
        let lower = message.lowercased()

        if lower.contains("user location is not supported") ||
            lower.contains("location is not supported") ||
            lower.contains("not available in your country") ||
            lower.contains("not available in your region") ||
            lower.contains("country, region, or territory not supported") {
            return .locationUnsupported
        }

        if lower.contains("ios client application") ||
            lower.contains("api_key_ios_app_blocked") ||
            lower.contains("x-ios-bundle-identifier") ||
            (lower.contains("ios app") && (lower.contains("blocked") || lower.contains("restricted"))) {
            return .iosAppRestricted
        }

        if lower.contains("api key not valid") ||
            lower.contains("api key is invalid") ||
            lower.contains("invalid api key") ||
            lower.contains("please pass a valid api key") ||
            lower.contains("api key expired") ||
            lower.contains("api key revoked") ||
            lower.contains("api key has been revoked") ||
            lower.contains("api key was not found") ||
            lower.contains("api_key_invalid") {
            return .invalidKey
        }

        if (lower.contains("requests to this api") && lower.contains("blocked")) ||
            lower.contains("has not been used in project") ||
            lower.contains("api has not been enabled") ||
            lower.contains("caller does not have permission") ||
            lower.contains("permission denied") {
            return .permissionDenied
        }

        if lower.contains("billing") ||
            lower.contains("failed precondition") ||
            lower.contains("precondition") {
            return .billingOrPrecondition
        }

        return nil
    }

    private static func classifyModelUnavailableMessage(_ message: String) -> GeminiErrorCategory? {
        let lower = message.lowercased()
        if (lower.contains("model") && (
            lower.contains("not found") ||
            lower.contains("unavailable") ||
            lower.contains("not supported") ||
            lower.contains("does not exist") ||
            lower.contains("not enabled") ||
            lower.contains("not open") ||
            lower.contains("retired") ||
            lower.contains("deprecated") ||
            lower.contains("access")
        )) || (lower.contains("models/") && lower.contains("not found")) {
            return .modelUnavailable
        }
        return nil
    }

    private static func isSchemaRejectionMessage(_ message: String) -> Bool {
        let lower = message.lowercased()
        let mentionsStructuredSchema = lower.contains("response_format.schema") ||
            lower.contains("response_schema") ||
            lower.contains("response_json_schema") ||
            lower.contains("json_schema") ||
            lower.contains("json schema") ||
            lower.contains("structured output") ||
            lower.contains("structured_output")
        let mentionsSchema = mentionsStructuredSchema || containsToken(in: lower, tokens: ["schema"])
        guard mentionsSchema else {
            return false
        }

        let schemaComplexityAndFailureKeywords = [
            "too complex", "complexity", "too many states", "too many",
            "constrained decoding", "grammar", "nesting", "too deep", "depth",
            "exceeds", "exceeded", "limit", "too large", "size",
            "invalid", "unsupported", "not supported",
            "unable to compile", "cannot compile", "failed to compile",
            "unable to process", "cannot process", "rejected"
        ]
        return schemaComplexityAndFailureKeywords.contains(where: lower.contains)
    }

    private static func isKnownFieldRejectionMessage(_ message: String) -> Bool {
        let lower = message.lowercased()
        let knownFieldTokens = [
            "response_format", "responseformat", "aspect_ratio", "aspectratio",
            "generation_config", "generationconfig", "system_instruction",
            "systeminstruction", "safety_settings", "safetysettings",
            "api_revision", "apirevision", "store", "model", "input"
        ]
        let knownNonInputTokens = [
            "response_format", "responseformat", "aspect_ratio", "aspectratio",
            "generation_config", "generationconfig", "system_instruction",
            "systeminstruction", "safety_settings", "safetysettings",
            "api_revision", "apirevision", "store"
        ]
        let fieldErrorKeywords = [
            "unknown parameter", "parameter_unknown", "unknown name",
            "cannot find field", "missing required field", "unrecognized field",
            "unexpected field", "extra inputs are not permitted",
            "additional properties are not allowed", "unknown field"
        ]
        if fieldErrorKeywords.contains(where: lower.contains) {
            return containsToken(in: lower, tokens: knownFieldTokens) ||
                lower.contains("response_format.") ||
                lower.contains("'response_format'")
        }

        let mentionsStructuralField = containsToken(in: lower, tokens: knownNonInputTokens) ||
            lower.contains("response_format.") ||
            lower.contains("'response_format'")
        let rejectionKeywords = [
            "invalid", "unsupported", "not supported", "not allowed",
            "cannot find", "unknown", "rejected", "disallowed", "unexpected", "missing"
        ]
        return mentionsStructuralField && rejectionKeywords.contains(where: lower.contains)
    }

    private static func isGeneralInvalidRequestMessage(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("unknown parameter") ||
            lower.contains("parameter_unknown") ||
            lower.contains("unknown name") ||
            lower.contains("cannot find field") ||
            lower.contains("invalid json") ||
            lower.contains("missing required field") ||
            lower.contains("unrecognized field") ||
            lower.contains("unexpected field") ||
            lower.contains("unknown field")
    }

    private static func isImageRejectedMessage(_ message: String) -> Bool {
        let lower = message.lowercased()
        // 只提及相片或欄位名稱不足以判定是圖片錯誤。
        let mentionsImage = lower.contains("mime type") ||
            lower.contains("inline data") ||
            lower.contains("aspect ratio") ||
            containsToken(in: lower, tokens: ["image", "images", "mime", "mime_type", "inline_data", "aspect_ratio"])
        let imageFailures = [
            "unable to process", "cannot process", "could not process", "failed to process",
            "invalid", "unsupported", "not supported", "corrupt", "decode", "too large", "too small"
        ]
        return mentionsImage && imageFailures.contains(where: lower.contains)
    }

    private static func containsToken(in text: String, tokens: [String]) -> Bool {
        let words = text.split { character in
            !(character.isLetter || character.isNumber || character == "_")
        }
        return words.contains { word in
            tokens.contains(String(word))
        }
    }

    private static func classify(statusOrCode value: String) -> GeminiErrorCategory? {
        switch value.uppercased() {
        case "INVALID_ARGUMENT", "INVALID_REQUEST", "INVALID_REQUEST_ERROR", "PARAMETER_UNKNOWN":
            return .invalidRequest
        case "FAILED_PRECONDITION", "RESOURCE_EXHAUSTED":
            return .billingOrPrecondition
        case "PERMISSION_DENIED":
            return .permissionDenied
        case "NOT_FOUND":
            return .modelUnavailable
        case "UNAUTHENTICATED":
            return .invalidKey
        default:
            return nil
        }
    }

    private static func classify(httpStatus statusCode: Int) -> GeminiErrorCategory {
        switch statusCode {
        case 403:
            return .permissionDenied
        case 404:
            return .modelUnavailable
        case 413:
            return .payloadTooLarge
        default:
            return .unknown
        }
    }
}
