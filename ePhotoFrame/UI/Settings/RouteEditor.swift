import SwiftUI

/// Keep hosts out of both visible copy and VoiceOver until explicitly revealed.
enum RouteCopy {
    case direct, proxy

    init(route: GeminiRoute) {
        self = route.isCustom ? .proxy : .direct
    }

    static let proxyGuidance = "只使用你信任的 HTTPS 代理。設定只存於此裝置。"
    static let keyStorage = "Key 只存於此裝置的 Keychain，不會同步至 iCloud。"
    static let frameTransfer = "同步、傳送到相框及輪播毋須開啟 AI 或設定 Key，也不會使用修姿路線。"
    static let fees = "矯正體態、優化擺姿每張最多 3 次請求，智能美姿每張最多 5 次請求。沿用已有版本或本機略過的相片為 0 次。可能收費，失敗不會自動重試。"

    static func keyGuidance(for route: GeminiRoute?) -> String {
        let usage = route.map { RouteCopy(route: $0).upload } ?? "儲存 Key 不會上傳相片。"
        return "\(keyStorage)\n\(usage)\n\(frameTransfer)"
    }

    var modeName: String { self == .proxy ? "自訂代理" : "直連 Google" }

    private var delivery: String {
        self == .proxy ? "經你確認的自訂代理轉交 Google Gemini" : "直接傳送至 Google Gemini"
    }

    var uploadDetails: String {
        "API Key 和原相、修圖結果及所需的姿勢引導圖會\(delivery)。" + (self == .proxy ? "代理可讀取 Key 及原相、引導圖和修圖結果。" : "")
    }

    var upload: String {
        "按「開始修姿」並確認後，\(uploadDetails)\(Self.fees)"
    }

    var check: String {
        "檢查連線只查詢模型資料，不傳送相片或提示詞。已儲存的 API Key 會\(delivery)。"
            + (self == .proxy ? "代理可讀取 Key。" : "")
    }

    var checkHint: String { "\(modeName)。\(check)" }

    var confirmation: String {
        "\(check)\n\n\(upload)\n\n\(Self.frameTransfer)"
    }

    var retry: String {
        "重試前須重新確認上傳內容及請求上限，可能另行收費。\(uploadDetails)"
    }
}

@MainActor @Observable
final class RouteSettings {
    enum Pending: Equatable {
        case activate(URL), direct, delete, unsaved, discard
    }

    private let routes: any GeminiEndpointStore
    let check: KeyConnectionCheck
    private(set) var route: GeminiRoute?
    private(set) var savedBase: URL?
    private(set) var pending: Pending?
    private(set) var isWriting = false
    private(set) var addingProxy = false
    private(set) var draft = ""
    private(set) var validation: String?
    private(set) var issue: String?

    init(keys: any APIKeyStore, routes: any GeminiEndpointStore, checker: any GeminiModelChecking) {
        self.routes = routes
        check = KeyConnectionCheck(store: keys, routes: routes, checker: checker)
    }

    var hasChanges: Bool { addingProxy || !draft.isEmpty }
    var busy: Bool { pending != nil || isWriting }
    var canDelete: Bool { !hasChanges && (savedBase != nil || route == nil && issue != nil) }
    var checkRoute: GeminiRoute? {
        guard !busy, !hasChanges, issue == nil else { return nil }
        return route
    }

    func load() {
        guard !busy else { return }
        refresh()
    }

    private func refresh() {
        check.configurationChanged()
        do {
            let active = try routes.loadRoute()
            savedBase = active.isCustom ? active.baseURL : try routes.loadSavedCustomBase()
            route = active
            issue = nil
        } catch {
            route = nil
            savedBase = nil
            issue = "無法讀取連線設定，AI 請求已暫停。請解鎖裝置後重試。（GEM-ROUTE）"
        }
    }

    func selectCustom() {
        guard !busy, route == .direct, !hasChanges else { return }
        if let savedBase {
            pending = .activate(savedBase)
        } else {
            addingProxy = true
            check.configurationChanged()
        }
    }

    func selectDirect() {
        guard !busy, route?.isCustom == true, !hasChanges else { return }
        pending = .direct
    }

    func edit(_ value: String) {
        guard !busy, hasChanges || route?.isCustom == true, value != draft else { return }
        if draft.isEmpty { check.configurationChanged() }
        draft = value
        validation = nil
    }

    private func validatedBase() -> URL? {
        do {
            return try GeminiEndpoint.normalizeCustomBase(draft)
        } catch GeminiEndpointValidationError.misplacedVersionSegment {
            validation = "請核對代理網址的路徑。"
        } catch let error as GeminiEndpointValidationError {
            validation = error.localizedDescription
        } catch {
            validation = "請檢查自訂代理網址。"
        }
        return nil
    }

    func requestSave() {
        guard !busy, hasChanges, let base = validatedBase() else { return }
        pending = .activate(base)
    }

    func requestDelete() {
        guard !busy, canDelete else { return }
        pending = .delete
    }

    func requestDiscard() {
        guard !busy, hasChanges else { return }
        pending = .discard
    }

    func requestDismiss() -> Bool {
        guard !busy else { return false }
        guard hasChanges else { return true }
        pending = .unsaved
        return false
    }

    func cancel() {
        guard !isWriting else { return }
        pending = nil
    }

    @discardableResult
    func discard() -> Bool {
        guard !isWriting, pending == .unsaved || pending == .discard else { return false }
        let closing = pending == .unsaved
        pending = nil
        clearDraft()
        return closing
    }

    private func clearDraft() {
        draft = ""
        addingProxy = false
        validation = nil
    }

    /// Only a successful save from the exit prompt may close settings.
    @discardableResult
    func confirm() -> Bool {
        guard !isWriting, let action = pending else { return false }
        isWriting = true
        pending = nil
        defer { isWriting = false }
        do {
            switch action {
            case .activate(let base): try routes.saveCustom(base)
            case .unsaved:
                guard let base = validatedBase() else { return false }
                try routes.saveCustom(base)
            case .direct: try routes.selectDirect()
            case .delete: try routes.deleteCustom()
            case .discard: return false
            }
            clearDraft()
            refresh()
            return action == .unsaved && issue == nil
        } catch {
            check.configurationChanged()
            issue = "未能更新連線設定，請解鎖裝置後重試。（GEM-ROUTE）"
            return false
        }
    }

    func checkConnection(to displayed: GeminiRoute) async {
        guard checkRoute == displayed else { return }
        await check.run(expectedRoute: displayed)
        if checkRoute == displayed, check.route == nil { load() }
    }
}

struct RouteEditor: View {
    let settings: RouteSettings
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
    @State private var showingHost = false
    @State private var showingURL = false
    @FocusState private var editingURL: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            Label("Gemini 連線", systemImage: "network")
                .font(Theme.Typography.action)
                .accessibilityAddTraits(.isHeader)
            if let route = settings.route {
                status(route)
                GallerySegments {
                    if typeSize.isAccessibilitySize {
                        VStack(spacing: 0) { segments(route) }
                    } else {
                        segments(route)
                    }
                }
            } else if settings.issue == nil {
                ProgressView("正在讀取連線設定")
            }
            if settings.route?.isCustom == true || settings.hasChanges { proxyEditor }
            if let issue = settings.issue {
                warning(issue)
                Button { settings.load() } label: {
                    Text("重新讀取").frame(maxWidth: .infinity, minHeight: Theme.Space.tap)
                }
                .buttonStyle(.bordered)
            }
            if settings.canDelete {
                Button(role: .destructive, action: settings.requestDelete) {
                    Text(settings.route == nil ? "重設為直連 Google" : "刪除自訂代理")
                        .frame(maxWidth: .infinity, minHeight: Theme.Space.tap)
                }
                .foregroundStyle(Theme.Status.danger)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(Theme.Space.gutter)
        .frame(maxWidth: .infinity, alignment: .leading)
        .galleryPanel()
        .onAppear { settings.load() }
        .onDisappear(perform: conceal)
        .onChange(of: scenePhase) { _, phase in if phase != .active { conceal() } }
        .onChange(of: settings.route) { _, _ in conceal() }
        .onChange(of: settings.pending) { _, action in if action != nil { conceal() } }
        .onChange(of: settings.addingProxy) { _, adding in editingURL = adding }
    }

    private func conceal() {
        editingURL = false
        showingURL = false
        showingHost = false
    }

    private func status(_ route: GeminiRoute) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Label("使用中", systemImage: "checkmark.circle.fill")
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Status.success)
            Text(RouteCopy(route: route).modeName)
                .font(Theme.Typography.status)
                .foregroundStyle(Theme.Text.primary)
            Button { showingHost.toggle() } label: {
                Label(showingHost ? "收起目的地" : "核對目的地", systemImage: showingHost ? "eye.slash" : "eye")
                    .font(Theme.Typography.label)
                    .frame(minHeight: Theme.Space.tap)
            }
            if showingHost {
                Text(route.displayHost).privacySensitive()
                if !route.isCustom, let saved = settings.savedBase {
                    Text("已儲存的代理（未使用）").foregroundStyle(Theme.Text.secondary)
                    Text(GeminiRoute.custom(saved).displayHost).privacySensitive()
                }
            }
        }
        .font(Theme.Typography.body)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Space.gutter)
        .background(Theme.Surface.inset, in: RoundedRectangle(cornerRadius: Theme.Radius.element))
    }

    @ViewBuilder
    private func segments(_ route: GeminiRoute) -> some View {
        GallerySegment(title: "直連 Google", selected: !route.isCustom, action: settings.selectDirect)
            .disabled(route.isCustom && settings.hasChanges)
        GallerySegment(title: "自訂代理", selected: route.isCustom, action: settings.selectCustom)
    }

    @ViewBuilder
    private var proxyEditor: some View {
        if settings.hasChanges {
            Label("待儲存", systemImage: "clock")
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Status.warning)
        }
        HStack(spacing: Theme.Space.xs) {
            let title = settings.savedBase == nil ? "輸入代理網址" : "輸入新網址以更換代理"
            let input = Binding(get: { settings.draft }, set: { value in settings.edit(value) })
            Group {
                if showingURL {
                    TextField(title, text: input)
                } else {
                    SecureField(title, text: input)
                }
            }
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .privacySensitive()
            .focused($editingURL)
            .submitLabel(.done)
            .onSubmit { if settings.hasChanges { settings.requestSave() } }
            .frame(minHeight: Theme.Space.tap)
            .accessibilityLabel("自訂代理網址")
            Button { showingURL.toggle() } label: {
                Image(systemName: showingURL ? "eye.slash" : "eye")
                    .frame(width: Theme.Space.tap, height: Theme.Space.tap)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(showingURL ? "隱藏輸入的網址" : "顯示輸入的網址")
        }
        .padding(.leading, Theme.Space.md)
        .padding(.vertical, Theme.Space.xs)
        .background(Theme.Surface.inset, in: RoundedRectangle(cornerRadius: Theme.Radius.element))
        if let validation = settings.validation { warning(validation) }
        Text(RouteCopy.proxyGuidance)
            .font(Theme.Typography.body)
            .foregroundStyle(Theme.Text.secondary)
        if settings.hasChanges {
            Button("儲存並使用", action: settings.requestSave)
                .buttonStyle(GoldButtonStyle())
            Button(action: settings.requestDiscard) {
                Text("取消修改").frame(maxWidth: .infinity, minHeight: Theme.Space.tap)
            }
        }
    }

    private func warning(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .font(Theme.Typography.body)
            .foregroundStyle(Theme.Status.warning)
            .onChange(of: message, initial: true) { _, value in
                AccessibilityNotification.Announcement(value).post()
            }
    }
}
