import Foundation

/// AI 修圖流程錯誤類型，提供香港繁體中文說明。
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
    case unsafeResult(reason: String)
    case settingsChanged
    case librarySaveFailed
    case cancelled
    case structuredResponseInvalid
    case modelRefused
    case budgetExceeded
    case noUsableCandidate
    case planNotApplicable(reason: String)

    /// 任何 AI 錯誤都不應阻斷使用者直接傳送原相。
    public var allowsOriginalFallback: Bool {
        true
    }

    public var errorDescription: String? {
        switch self {
        case .missingKey:
            return "未設定 Gemini API Key。"
        case .routeUnavailable:
            return "無法讀取本機連線路線設定。"
        case .consentRequired:
            return "你同意後，才會按所選路線上傳相片和 API Key。"
        case .offline:
            return "目前離線或網絡連接中斷，未能執行 AI 修圖。"
        case .unauthorized:
            return "Gemini API Key 無效或未獲授權（HTTP 401）。"
        case .rateLimited:
            return "Gemini API 請求過於頻繁（HTTP 429）。"
        case .rejected(let status, let category):
            return "\(category.localizedReason)（HTTP \(status) · \(category.code)）"
        case .server(let status, _):
            return "Gemini 伺服器錯誤（HTTP \(status)）。"
        case .invalidResponse:
            return "未能解析 Gemini API 回傳資料。"
        case .noImage:
            return "Gemini API 未有回傳處理後相片。"
        case .unsafeResult(let reason):
            return "修圖結果未通過頭面與構圖保護檢查（\(reason)）。未有儲存，已送出的請求可能已收費。"
        case .settingsChanged:
            return "相片或修圖設定在處理期間已更改，已停止後續步驟。"
        case .librarySaveFailed:
            return "未能儲存相簿清單，因此未有更新修圖版本。已保留原相及原有版本，已送出的請求可能已收費。"
        case .cancelled:
            return "已取消 AI 修圖。"
        case .structuredResponseInvalid:
            return "未能解析 Gemini 結構化分析結果。"
        case .modelRefused:
            return "Gemini 拒絕處理此請求或封鎖了回應。"
        case .budgetExceeded:
            return "已達是次修姿請求次數上限，未有送出額外請求。"
        case .noUsableCandidate:
            return "未能產生符合保真及姿勢要求的修姿結果。"
        case .planNotApplicable(let reason):
            let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "此相片不適用目前的修姿方案。"
            }
            return "此相片不適用目前的修姿方案（\(trimmed)）。"
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .missingKey, .unauthorized:
            return "請輸入有效的 Gemini API Key。"
        case .routeUnavailable:
            return "請到設定重新選擇「直連 Google」或「自訂代理」。"
        case .consentRequired:
            return "請先核對上傳資料和連線路線，再決定是否開始修圖。"
        case .settingsChanged:
            return "請返回相片頁，核對設定後重新開始修圖。"
        case .rejected(_, let category):
            return category.recoverySuggestion
        case .unsafeResult:
            return "已保留原相及原有版本，可保留原相或稍後重試。"
        case .librarySaveFailed:
            return "已保留原相及原有版本。請檢查裝置可用空間後再自行決定是否重試，重試會再送出一次請求。"
        case .modelRefused:
            return "已保留原相，請更換相片或改用其他修姿檔位。"
        case .budgetExceeded:
            return "已停止送出額外請求，請核對設定或略過這張。"
        case .noUsableCandidate:
            return "已保留原相及原有版本，可保留原相或改用其他修姿檔位。"
        case .planNotApplicable:
            return "已保留原相，請更換相片或按建議調整修姿檔位。"
        case .offline, .rateLimited, .server, .invalidResponse, .noImage, .cancelled, .structuredResponseInvalid:
            return "可稍後重試或略過這張。"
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
        case .unauthorized: "API Key 無效或未獲授權。"
        case .rateLimited: "請求過於頻繁。"
        case .rejected(_, let category): "\(category.localizedReason)（\(category.code)）"
        case .server: "伺服器未能完成修圖。"
        case .settingsChanged: "相片或修圖設定已更改。"
        default: localizedDescription
        }
    }
}
