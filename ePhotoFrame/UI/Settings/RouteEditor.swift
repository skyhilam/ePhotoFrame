import SwiftUI

/// Local UI copy uses the destination only, never the base path or a stored Key.
struct RouteCopy {
    let route: GeminiRoute

    var destination: String {
        "\(route.isCustom ? "自訂代理" : "直連 Google") · \(route.displayHost)"
    }

    var check: String {
        let action = route.isCustom
            ? "檢查時，已儲存的 API Key 會經此自訂代理轉交 Google。"
            : "檢查時，已儲存的 API Key 會直接傳送至 Google。"
        return action + "只查詢模型資料，不傳送相片或提示詞，也不會生成圖片。"
    }

    var confirmation: String {
        "檢查連線時，API Key 會經 \(route.displayHost) 轉交 Google。你同意修圖後，API Key 和原相也會經此主機轉交 Google。"
    }

    func consent(count: Int) -> String {
        if route.isCustom {
            return "同意後，API Key 和這 \(count) 張原相會先傳送至你設定的自訂代理（\(route.displayHost)），再轉交 Google。請只使用你信任的服務。"
        }
        return "同意後，App 會直接將 API Key 和這 \(count) 張原相傳送至 Google Gemini（\(route.displayHost)）。"
    }

    private var delivery: String {
        route.isCustom ? "經自訂代理（\(route.displayHost)）轉交 Google" : "直接傳送至 Google Gemini（\(route.displayHost)）"
    }

    var missingKey: String {
        "API Key 只存於本機 Keychain。你同意修圖後，Key 和相片才會\(delivery)。"
    }

    var processing: String {
        "API Key 和原相正\(delivery)。取消可停止餘下的修圖，已送出的請求仍可能收費。"
    }

    var retry: String {
        "按「重試」會將已儲存的 API Key 和這張相片再次\(delivery)，可能會收費。"
    }
}

@MainActor @Observable
final class RouteSettings {
    private let routes: any GeminiEndpointStore
    let check: KeyConnectionCheck
    private(set) var route: GeminiRoute?
    private(set) var savedBase: URL?
    private(set) var editingCustom = false
    private(set) var issue: String?
    var draft = "" {
        didSet {
            if oldValue.isEmpty && !draft.isEmpty { check.configurationChanged() }
            validation = nil
        }
    }
    private(set) var validation: String?

    init(keys: any APIKeyStore, routes: any GeminiEndpointStore, checker: any GeminiModelChecking) {
        self.routes = routes
        check = KeyConnectionCheck(store: keys, routes: routes, checker: checker)
    }

    // An unfinished selection must never send the Key via the previous route.
    var checkRoute: GeminiRoute? {
        guard let route, route.isCustom == editingCustom, draft.isEmpty, validation == nil, issue == nil else {
            return nil
        }
        return route
    }

    func load() {
        check.configurationChanged()
        draft = ""
        issue = nil
        do {
            route = try routes.loadRoute()
            savedBase = try routes.loadSavedCustomBase()
            editingCustom = route?.isCustom == true
        } catch {
            route = nil
            savedBase = nil
            issue = "無法讀取連線設定，AI 請求已暫停。請解鎖裝置後重試。（GEM-ROUTE）"
        }
    }

    func editCustom() {
        guard !editingCustom else { return }
        check.configurationChanged()
        editingCustom = true
    }

    func validatedBase() -> URL? {
        do {
            return try GeminiEndpoint.normalizeCustomBase(draft)
        } catch let error as GeminiEndpointValidationError {
            validation = error.localizedDescription
        } catch {
            validation = "請檢查自訂代理基址。"
        }
        return nil
    }

    func save(_ url: URL) { update { try routes.saveCustom(url) } }
    func selectDirect() { update { try routes.selectDirect() } }
    func delete() { update { try routes.deleteCustom() } }

    private func update(_ change: () throws -> Void) {
        do {
            try change()
            load()
        } catch {
            check.configurationChanged()
            issue = "未能更新連線設定，請解鎖裝置後重試。（GEM-ROUTE）"
        }
    }

    func checkConnection(to displayed: GeminiRoute) async {
        guard checkRoute == displayed else { return }
        guard (try? routes.loadRoute()) == displayed else {
            load()
            return
        }
        await check.run()
    }
}

struct RouteEditor: View {
    @Bindable var settings: RouteSettings
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var pendingBase: URL?
    @State private var confirmDelete = false
    @FocusState private var editingURL: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            Label("Gemini 連線", systemImage: "network")
                .font(Theme.Typography.action)
                .accessibilityAddTraits(.isHeader)
            if let route = settings.route {
                GallerySegments {
                    if typeSize.isAccessibilitySize {
                        VStack(spacing: 0) { segments }
                    } else {
                        segments
                    }
                }
                if settings.editingCustom {
                    custom(route)
                } else {
                    Text("直接連接 \(route.displayHost)，Key 只經 header 傳送。")
                        .font(.subheadline)
                        .foregroundStyle(Theme.Text.secondary)
                }
            } else if settings.issue == nil {
                ProgressView("正在讀取連線設定")
            }
            if let issue = settings.issue {
                warning(issue)
                Button { settings.load() } label: {
                    Text("重新讀取").frame(minHeight: Theme.Space.tap)
                }
                .buttonStyle(.bordered)
            }
            if settings.route == nil && settings.issue != nil {
                deleteButton(reset: true)
            } else if settings.editingCustom && settings.savedBase != nil {
                deleteButton(reset: false)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(Theme.Space.gutter)
        .frame(maxWidth: .infinity, alignment: .leading)
        .galleryPanel()
        .onAppear { settings.load() }
    }

    @ViewBuilder private var segments: some View {
        GallerySegment(title: "直連 Google（預設）", selected: !settings.editingCustom) {
            if settings.editingCustom { settings.selectDirect() }
        }
        GallerySegment(title: "自訂代理", selected: settings.editingCustom) {
            settings.editCustom()
        }
    }

    @ViewBuilder
    private func custom(_ route: GeminiRoute) -> some View {
        if let base = settings.savedBase {
            Label("\(route.isCustom ? "使用中" : "已儲存") · \(GeminiRoute.custom(base).displayHost)",
                  systemImage: route.isCustom ? "checkmark.circle" : "lock")
                .font(Theme.Typography.label)
                .privacySensitive()
        }
        TextField("https://proxy.example.com", text: $settings.draft)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .privacySensitive()
            .focused($editingURL)
            .submitLabel(.done)
            .onSubmit(prepareSave)
            .padding(Theme.Space.md)
            .frame(minHeight: Theme.Space.tap)
            .background(Theme.Surface.inset, in: RoundedRectangle(cornerRadius: Theme.Radius.element))
            .accessibilityLabel("自訂代理 HTTPS 基址")
        if let validation = settings.validation {
            warning(validation)
        }
        Text("只填寫你信任的 Gemini 相容 HTTPS 基址，可帶或不帶 /v1beta。確認儲存後才生效，設定只存於此裝置。")
            .font(.subheadline)
            .foregroundStyle(Theme.Text.secondary)
        if !route.isCustom || !settings.draft.isEmpty {
            Button(settings.draft.isEmpty && settings.savedBase != nil ? "使用已儲存的代理" : "儲存代理",
                   action: prepareSave)
            .buttonStyle(GoldButtonStyle())
            .confirmationDialog("使用此自訂代理？", isPresented: Binding(
                get: { pendingBase != nil }, set: { if !$0 { pendingBase = nil } }
            ), titleVisibility: .visible, presenting: pendingBase) { base in
                Button("確認並儲存") { settings.save(base) }
                Button("取消", role: .cancel) {}
            } message: { base in
                Text(RouteCopy(route: .custom(base)).confirmation)
                    .privacySensitive()
            }
        }
        if route.isCustom {
            Button { settings.selectDirect() } label: {
                Text("改用直連 Google").frame(maxWidth: .infinity, minHeight: Theme.Space.tap)
            }
        }
    }

    private func prepareSave() {
        editingURL = false
        if settings.draft.isEmpty, let saved = settings.savedBase {
            if settings.route == .direct { pendingBase = saved }
        } else {
            pendingBase = settings.validatedBase()
        }
    }

    private func deleteButton(reset: Bool) -> some View {
        let title = reset ? "重設為直連 Google" : "刪除自訂代理"
        return Button(role: .destructive) { confirmDelete = true } label: {
            Text(title).frame(maxWidth: .infinity, minHeight: Theme.Space.tap)
        }
        .confirmationDialog("刪除此裝置的自訂代理並改用直連 Google？",
                            isPresented: $confirmDelete, titleVisibility: .visible) {
            Button(title, role: .destructive) { settings.delete() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("已儲存的 API Key 會保留。")
        }
    }

    private func warning(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .font(.subheadline)
            .foregroundStyle(Theme.Accent.gold)
            .onChange(of: message, initial: true) { _, value in
                AccessibilityNotification.Announcement(value).post()
            }
    }
}
