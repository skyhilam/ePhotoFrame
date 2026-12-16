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
            return "Google 目前不支援此所在地使用該 Gemini API，請勿嘗試繞過地區限制，你可以改為直接傳送原相。"
        case .invalidKey:
            return "Gemini API Key 無效或格式不正確，請檢查並更換有效的 API Key，或直接改用原相。"
        case .iosAppRestricted:
            return "此 Gemini API Key 受 iOS 應用程式限制，目前的 Bundle ID 未獲授權，請檢查金鑰設定或更換 API Key。"
        case .proxyForbidden:
            return "自訂代理拒絕存取，請向代理管理者確認此 Key，或改回直連 Google。"
        case .permissionDenied:
            return "Google 拒絕存取此請求，請檢查 API Key 權限或專案服務是否已啟用，亦可改用原相。"
        case .billingOrPrecondition:
            return "Gemini 專案尚未符合使用前置條件（例如未啟用帳單或服務限制），目前無法使用，請檢查帳戶設定或改用原相。"
        case .modelUnavailable:
            return "找不到或無法存取指定的 Gemini 模型，請確認帳戶權限與設定，或直接改用原相。"
        case .imageRejected:
            return "Gemini 無法處理這張相片的格式或內容，請更換其他相片或直接改用原相。"
        case .payloadTooLarge:
            return "相片或請求檔案過大，超出伺服器傳輸上限，請改用較小的相片或直接傳送原相。"
        case .invalidRequest:
            return "送往 Gemini 的請求參數不被接受，請檢查設定或 App 版本，亦可直接改用原相。"
        case .unknown:
            return "Gemini 未能完成請求，系統無法安全判斷具體原因，建議直接改用原相或查看設定。"
        }
    }

    public var recoverySuggestion: String {
        switch self {
        case .locationUnsupported:
            return "請查閱 Google Gemini 支援地區文件，或直接保留並傳送原相。"
        case .invalidKey:
            return "請到設定檢查並更換有效的 Gemini API Key，或直接改用原相。"
        case .iosAppRestricted:
            return "請到 Google Cloud 主控台確認 iOS Bundle ID 限制，或更換未受限的 API Key，亦可直接用原相。"
        case .proxyForbidden:
            return "請向自訂代理管理者確認此 Key，或在設定改回「直連 Google」，亦可直接用原相。"
        case .permissionDenied:
            return "請檢查 Google Cloud 專案的 API 權限與服務啟用狀態，或直接保留並傳送原相。"
        case .billingOrPrecondition:
            return "請檢查 Google Cloud 帳單或專案前置條件設定，或直接保留並傳送原相。"
        case .modelUnavailable:
            return "請確認帳號可使用 \(GeminiImageClient.modelName) 模型，或直接保留並傳送原相。"
        case .imageRejected:
            return "請改用另一張相片或調整格式，亦可直接保留並傳送原相。"
        case .payloadTooLarge:
            return "請改用檔案較小的相片，或直接保留並傳送原相。"
        case .invalidRequest:
            return "請檢查 App 更新或請求設定，亦可直接保留並傳送原相。"
        case .unknown:
            return "建議直接保留並傳送原相，或稍後查看設定。"
        }
    }
}

/// 容錯解析 Google REST / Interactions 與代理錯誤回應並依固定優先序分類。
///
/// 絕不依裝置時區、Locale 或語言封鎖請求，亦不把伺服器原文回傳給 UI。
public enum GeminiErrorClassifier {
    public static func classify(statusCode: Int, data: Data, route: GeminiRoute) -> GeminiErrorCategory {
        if statusCode == 413 {
            return .payloadTooLarge
        }

        let jsonObject: Any? = data.isEmpty ? nil : (try? JSONSerialization.jsonObject(with: data, options: []))

        if statusCode == 403, isProxyForbidden(jsonObject: jsonObject) {
            return route.isCustom ? .proxyForbidden : .permissionDenied
        }

        if let errorDict = extractErrorDictionary(from: jsonObject),
           let category = classify(errorDict: errorDict) {
            return category
        }

        return classify(httpStatus: statusCode)
    }

    /// 僅在 JSON 明確帶有 `error` 結構時分類錯誤（用於 2xx 回應防衛，不誤判模型 metadata 欄位）。
    static func classifyExplicitErrorPayload(jsonObject: Any, route: GeminiRoute) -> GeminiErrorCategory? {
        if isProxyForbidden(jsonObject: jsonObject) {
            return route.isCustom ? .proxyForbidden : .permissionDenied
        }

        if let errorDict = extractExplicitErrorDictionary(from: jsonObject) {
            return classify(errorDict: errorDict) ?? .unknown
        }

        if let dict = jsonObject as? [String: Any],
           let errorValue = dict["error"],
           !(errorValue is NSNull) {
            return .unknown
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

    private static func classify(errorDict: [String: Any]) -> GeminiErrorCategory? {
        let reasons = extractReasons(from: errorDict)
        for reason in reasons {
            if let category = classify(reason: reason) {
                return category
            }
        }

        // 未知參數的訊息可能包含 image 或 mime_type 等欄位名稱。
        let code = (errorDict["code"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if code?.uppercased() == "PARAMETER_UNKNOWN" {
            return .invalidRequest
        }

        if let message = (errorDict["message"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !message.isEmpty,
           let category = classify(message: message) {
            return category
        }

        if let status = (errorDict["status"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !status.isEmpty,
           let category = classify(statusOrCode: status) {
            return category
        }

        return code.flatMap { classify(statusOrCode: $0) }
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

    private static func classify(message: String) -> GeminiErrorCategory? {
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

        if lower.contains("unknown parameter") ||
            lower.contains("parameter_unknown") ||
            lower.contains("unknown name") ||
            lower.contains("cannot find field") ||
            lower.contains("invalid json") ||
            lower.contains("missing required field") {
            return .invalidRequest
        }

        // 只提及相片或欄位名稱不足以判定是圖片錯誤。
        let mentionsImage = lower.contains("mime type") ||
            lower.contains("inline data") ||
            lower.contains("aspect ratio") ||
            containsToken(in: lower, tokens: ["image", "images", "mime", "mime_type", "inline_data", "aspect_ratio"])
        let imageFailures = [
            "unable to process", "cannot process", "could not process", "failed to process",
            "invalid", "unsupported", "not supported", "corrupt", "decode", "too large", "too small"
        ]
        if mentionsImage && imageFailures.contains(where: lower.contains) {
            return .imageRejected
        }

        return nil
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
        case "INVALID_ARGUMENT", "INVALID_REQUEST", "PARAMETER_UNKNOWN":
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
