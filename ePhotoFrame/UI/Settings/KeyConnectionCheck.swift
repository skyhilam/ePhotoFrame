import Foundation
import Observation

@MainActor @Observable
final class KeyConnectionCheck {
    enum State: Equatable {
        case idle, checking, success
        case failure(Failure)

        var title: String {
            switch self {
            case .idle: "檢查連線"
            case .checking: "正在檢查連線"
            case .success: "可讀取模型資料"
            case .failure(let failure): failure.reason
            }
        }

        var detail: String {
            switch self {
            case .idle, .checking: ""
            case .success: "只代表此 Key 可讀取 \(GeminiImageClient.modelName) 模型資料，並不保證可以生成或修圖。"
            case .failure(let failure): failure.detail
            }
        }

        var accessibilityLabel: String {
            detail.isEmpty ? title : "\(title)。\(detail)"
        }
    }

    // Retain only local categories and status codes, never the error or response body.
    enum Failure: Equatable {
        case rejected(GeminiErrorCategory, status: Int)
        case missingKey, keychain, offline, invalidResponse
        case server(status: Int)

        var reason: String {
            switch self {
            case .rejected(let category, _): category.connectionReason
            case .missingKey: "請先儲存 API Key"
            case .keychain: "無法讀取 Keychain，請解鎖裝置後再試"
            case .offline: "連線中斷，請檢查網絡"
            case .invalidResponse: "未能驗證模型資料"
            case .server(429): "請求過於頻繁，請稍後再試"
            case .server: "未能讀取模型資料"
            }
        }

        var detail: String {
            switch self {
            case .rejected(let category, let status):
                let code = "\(category.code) · HTTP \(status)"
                return category.needsKeyChange ? "可在上方輸入並儲存新 Key。\n\(code)" : code
            case .missingKey: return "GEM-KEY-MISSING"
            case .keychain: return "GEM-KEYCHAIN"
            case .offline: return "GEM-OFFLINE"
            case .invalidResponse: return "GEM-INVALID-RESPONSE"
            case .server(let status): return "HTTP \(status)"
            }
        }
    }

    private let store: any APIKeyStore
    private let checker: any GeminiModelChecking
    private var generation = UUID()
    private(set) var state = State.idle

    init(store: any APIKeyStore, checker: any GeminiModelChecking) {
        self.store = store
        self.checker = checker
    }

    func keyChanged() {
        generation = UUID()
        state = .idle
    }

    func run() async {
        guard state != .checking else { return }
        let token = generation
        let key: String
        do {
            guard let saved = try store.loadAPIKey(), !saved.isEmpty else {
                state = .failure(.missingKey)
                return
            }
            key = saved
        } catch {
            state = .failure(.keychain)
            return
        }

        state = .checking
        let result: State
        do {
            try await checker.checkModelAccess(apiKey: key)
            result = .success
        } catch AIError.rejected(let status, let category) {
            result = .failure(.rejected(category, status: status))
        } catch AIError.unauthorized {
            result = .failure(.rejected(.invalidKey, status: 401))
        } catch AIError.rateLimited {
            result = .failure(.server(status: 429))
        } catch AIError.server(let status, _) {
            result = .failure(.server(status: status))
        } catch AIError.offline {
            result = .failure(.offline)
        } catch AIError.missingKey {
            result = .failure(.missingKey)
        } catch AIError.cancelled, is CancellationError {
            result = .idle
        } catch {
            result = .failure(.invalidResponse)
        }
        guard token == generation else { return }
        state = result
    }
}

// The shared recovery suggestions refer to sending originals. This GET has no photo.
private extension GeminiErrorCategory {
    var connectionReason: String {
        switch self {
        case .invalidKey: "API Key 無效或未獲授權"
        case .iosAppRestricted: "請檢查 Key 的 iOS Bundle ID 限制"
        case .proxyForbidden: "代理拒絕存取，請確認 Key 已列入白名單"
        case .locationUnsupported: "Google 暫不支援在此地區使用 Gemini API"
        case .permissionDenied: "請檢查 Google 專案權限及 API 啟用狀態"
        case .billingOrPrecondition: "請檢查 Google 專案的帳單及使用條件"
        case .modelUnavailable: "無法存取模型，請檢查帳戶權限"
        case .payloadTooLarge: "請求過大，超出代理上限"
        case .invalidRequest: "請求參數不獲接受，請檢查 App 版本"
        case .imageRejected, .unknown: "未能讀取模型資料，原因未明"
        }
    }
}
