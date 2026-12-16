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
            case .success: "此 Key 可讀取 \(GeminiImageClient.modelName) 的模型資料。檢查沒有上傳相片，亦不保證可以修圖。"
            case .failure(let failure): failure.detail
            }
        }
    }

    // Retain only local categories and status codes, never the error or response body.
    enum Failure: Equatable {
        case rejected(GeminiErrorCategory, status: Int)
        case missingKey, keychain, route, offline, invalidResponse
        case server(status: Int)

        var reason: String {
            switch self {
            case .rejected(let category, _): category.connectionReason
            case .missingKey: "請先儲存 API Key"
            case .keychain: "無法讀取 Keychain，請解鎖裝置後再試"
            case .route: "無法讀取 Gemini 路線，請解鎖裝置後再試"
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
            case .route: return "GEM-ROUTE"
            case .offline: return "GEM-OFFLINE"
            case .invalidResponse: return "GEM-INVALID-RESPONSE"
            case .server(let status): return "HTTP \(status)"
            }
        }
    }

    private let store: any APIKeyStore
    private let routes: any GeminiEndpointStore
    private let checker: any GeminiModelChecking
    private var generation = UUID()
    private(set) var state = State.idle
    private(set) var route: GeminiRoute?

    init(
        store: any APIKeyStore,
        routes: any GeminiEndpointStore,
        checker: any GeminiModelChecking
    ) {
        self.store = store
        self.routes = routes
        self.checker = checker
    }

    func configurationChanged() {
        generation = UUID()
        state = .idle
        route = nil
    }

    func keyChanged() {
        configurationChanged()
    }

    var title: String {
        guard let route else { return state.title }
        return "\(RouteCopy(route: route).modeName) · \(state.title)"
    }

    var accessibilityLabel: String {
        state.detail.isEmpty ? title : "\(title)。\(state.detail)"
    }

    func run(expectedRoute: GeminiRoute? = nil) async {
        guard state != .checking else { return }
        let token = generation

        let activeRoute: GeminiRoute
        do {
            activeRoute = try routes.loadRoute()
        } catch {
            route = nil
            state = .failure(.route)
            return
        }
        // Check the snapshot used for the request, not a separate preflight read.
        if let expectedRoute, expectedRoute != activeRoute {
            configurationChanged()
            return
        }
        route = activeRoute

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
            try await checker.checkModelAccess(apiKey: key, route: activeRoute)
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
        } catch AIError.routeUnavailable {
            result = .failure(.route)
        } catch AIError.cancelled, is CancellationError {
            result = .idle
        } catch {
            result = .failure(.invalidResponse)
        }

        guard token == generation else { return }
        guard let latestRoute = try? routes.loadRoute(), latestRoute == activeRoute else {
            route = nil
            state = .idle
            return
        }

        if result == .idle {
            route = nil
        }
        state = result
    }
}

// The shared recovery suggestions refer to sending originals. This GET has no photo.
private extension GeminiErrorCategory {
    var connectionReason: String {
        switch self {
        case .invalidKey: "API Key 無效或未獲授權"
        case .iosAppRestricted: "請檢查 Key 的 iOS Bundle ID 限制"
        case .proxyForbidden: "自訂代理拒絕存取，請向代理管理者確認此 Key，或改回直連 Google"
        case .locationUnsupported: "Google 暫不支援在此地區使用 Gemini API"
        case .permissionDenied: "請檢查 Google 專案權限及 API 啟用狀態"
        case .billingOrPrecondition: "請檢查 Google 專案的帳單及使用條件"
        case .modelUnavailable: "無法存取模型，請檢查帳戶權限"
        case .payloadTooLarge: "請求過大，超出伺服器傳輸上限"
        case .invalidRequest: "請求參數不獲接受，請檢查 App 版本"
        case .imageRejected, .unknown: "未能讀取模型資料，原因未明"
        }
    }
}
