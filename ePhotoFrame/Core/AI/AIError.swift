import Foundation

/// AI 修圖流程錯誤類型，提供香港繁體中文說明，且所有錯誤均可退回使用原相。
public enum AIError: LocalizedError, Equatable, Sendable {
    case missingKey
    case routeUnavailable
    case consentRequired
    case offline
    case unauthorized
    case rateLimited
    case rejected(status: Int, category: GeminiErrorCategory)
    case server(status: Int, message: String)
    case invalidResponse
    case noImage
    case settingsChanged
    case cancelled

    /// 任何 AI 錯誤都不應阻斷使用者直接傳送原相。
    public var allowsOriginalFallback: Bool {
        true
    }

    public var errorDescription: String? {
        switch self {
        case .missingKey:
            return "未設定 Gemini API Key，請先喺設定輸入，或者改為直接傳送原相。"
        case .routeUnavailable:
            return "無法讀取本機連線路線設定，請到設定重新選擇連線路線，或改為直接傳送原相。"
        case .consentRequired:
            return "需你同意後才會將相片與 API Key 傳送至所選路線。"
        case .offline:
            return "目前離線或網絡連接中斷，未能執行 AI 修圖，你可以改為直接傳送原相。"
        case .unauthorized:
            return "Gemini API Key 無效或未獲授權（HTTP 401），請檢查設定或改用原相。"
        case .rateLimited:
            return "Gemini API 請求過於頻繁（HTTP 429），請稍後再試或改用原相。"
        case .rejected(let status, let category):
            return "\(category.localizedReason)（HTTP \(status) · \(category.code)）"
        case .server(let status, _):
            return "Gemini 伺服器錯誤（HTTP \(status)），你可以改為直接傳送原相。"
        case .invalidResponse:
            return "未能解析 Gemini API 回傳資料，你可以改為直接傳送原相。"
        case .noImage:
            return "Gemini API 未有回傳處理後相片，你可以改為直接傳送原相。"
        case .settingsChanged:
            return "相片或修圖設定在處理期間已更改，已停止後續步驟。"
        case .cancelled:
            return "已取消 AI 修圖。"
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .missingKey, .unauthorized:
            return "請到設定頁面輸入有效的 Gemini API Key，或選擇「直接用原相」。"
        case .routeUnavailable:
            return "請到設定重新選擇「直連 Google」或「自訂代理」，或選擇「直接用原相」。"
        case .consentRequired:
            return "請閱讀上傳私隱說明並點選同意，或關閉 AI 直接使用原相。"
        case .settingsChanged:
            return "請按目前設定重新檢查並開始修圖，或改用原相。"
        case .rejected(_, let category):
            return category.recoverySuggestion
        case .offline, .rateLimited, .server, .invalidResponse, .noImage, .cancelled:
            return "可稍後重試，或直接保留並傳送原相。"
        }
    }

    /// 清除任何可能意外出現在伺服器錯誤內的 API Key 字串，避免洩漏到 UI 或記錄。
    public static func sanitizeServerMessage(_ raw: String, redacting apiKey: String?) -> String {
        var sanitized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let apiKey, !apiKey.isEmpty {
            sanitized = sanitized.replacingOccurrences(of: apiKey, with: "[REDACTED]")
        }
        if sanitized.count > 240 {
            let end = sanitized.index(sanitized.startIndex, offsetBy: 240)
            sanitized = String(sanitized[..<end]) + "…"
        }
        return sanitized
    }
}

extension AIError {
    var httpStatus: Int? {
        switch self {
        case .unauthorized: 401
        case .rateLimited: 429
        case .rejected(let status, _), .server(let status, _): status
        default: nil
        }
    }

    // The send sheet shows the approved route and HTTP status separately.
    var sendReason: String {
        switch self {
        case .unauthorized: "API Key 無效或未獲授權，請檢查設定或改用原相。"
        case .rateLimited: "請求過於頻繁，請稍後再試或改用原相。"
        case .rejected(_, let category): "\(category.localizedReason)（\(category.code)）"
        case .server: "伺服器未能完成修圖，請稍後再試或改用原相。"
        case .settingsChanged: "相片或修圖設定已更改，請按目前設定重新檢查或改用原相。"
        default: localizedDescription
        }
    }
}
