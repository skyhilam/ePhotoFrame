import SwiftUI

struct KeyEditor: View {
    let store: any APIKeyStore
    let onSave: (() -> Void)?
    let connection: RouteSettings?
    private var check: KeyConnectionCheck? { connection?.check }
    @State private var draft = ""
    @State private var suffix: String?
    @State private var issue: String?
    @State private var confirmDelete = false
    @State private var deleted = false

    init(store: any APIKeyStore, connection: RouteSettings? = nil, onSave: (() -> Void)? = nil) {
        self.store = store
        self.onSave = onSave
        self.connection = connection
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            Label("Gemini API Key", systemImage: "key")
                .font(Theme.Typography.action)
                .accessibilityAddTraits(.isHeader)
            if let suffix {
                Label("已儲存 · •••• \(suffix)", systemImage: "checkmark.circle")
                    .font(Theme.Typography.label)
                    .privacySensitive()
            } else if deleted {
                Label("已刪除 API Key", systemImage: "checkmark.circle")
            }
            SecureField(suffix == nil ? "輸入 API Key" : "輸入新 Key 以更換", text: $draft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .privacySensitive()
                .submitLabel(.done)
                .onSubmit(save)
                .padding(Theme.Space.md)
                .background(Theme.Surface.inset, in: RoundedRectangle(cornerRadius: Theme.Radius.element))
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Theme.Accent.gold)
            }
            Text("Key 只儲存在此裝置的 Keychain，不會同步至 iCloud。")
                .font(.subheadline)
                .foregroundStyle(Theme.Text.secondary)
            Button(onSave == nil ? "儲存 Key" : "儲存並繼續", action: save)
                .buttonStyle(GoldButtonStyle())
                .disabled(empty)
                .opacity(empty ? 0.5 : 1)
            if let connection, suffix != nil {
                Divider()
                if let route = connection.checkRoute {
                    connectionSection(connection, route: route)
                        .fixedSize(horizontal: false, vertical: true)
                } else if connection.route != nil {
                    Text("請先確認上方的連線設定，再檢查連線。")
                        .font(.subheadline)
                        .foregroundStyle(Theme.Text.secondary)
                }
            }
            Link(destination: URL(string: "https://aistudio.google.com/apikey")!) {
                Label("前往 Google AI Studio 取得 Key", systemImage: "arrow.up.right.square")
            }
            .font(Theme.Typography.label)
            .frame(minHeight: Theme.Space.tap)
            if suffix != nil {
                Button("刪除 Key", role: .destructive) { confirmDelete = true }
                    .frame(maxWidth: .infinity, minHeight: Theme.Space.tap)
                    .confirmationDialog("刪除此裝置的 API Key？", isPresented: $confirmDelete, titleVisibility: .visible) {
                        Button("刪除 Key", role: .destructive) { delete() }
                        Button("取消", role: .cancel) {}
                    }
            }
        }
        .padding(Theme.Space.gutter)
        .galleryPanel()
        .onAppear { readSuffix() }
        .onDisappear {
            draft = ""
            check?.keyChanged()
        }
    }

    private func connectionSection(_ connection: RouteSettings, route: GeminiRoute) -> some View {
        let copy = RouteCopy(route: route)
        let check = connection.check
        let state = check.state
        let checking = state == .checking
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Label(copy.destination, systemImage: "network")
                .font(Theme.Typography.label)
                .privacySensitive()
            Text(copy.check)
                .font(.subheadline)
                .foregroundStyle(Theme.Text.secondary)
            Button {
                Task { await connection.checkConnection(to: route) }
            } label: {
                HStack(spacing: Theme.Space.sm) {
                    if checking {
                        ProgressView().accessibilityHidden(true)
                    } else {
                        Image(systemName: "antenna.radiowaves.left.and.right").accessibilityHidden(true)
                    }
                    Text(checking ? "正在檢查連線" : "檢查連線")
                        .font(Theme.Typography.action)
                }
                .frame(maxWidth: .infinity, minHeight: Theme.Space.tap)
            }
            .buttonStyle(.bordered)
            .tint(Theme.Accent.gold)
            .disabled(checking)
            .accessibilityHint("\(copy.destination)。\(copy.check)")
            if state != .idle && !checking {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Label(state.title, systemImage: state == .success ? "checkmark.circle" : "exclamationmark.circle")
                        .font(Theme.Typography.label)
                        .foregroundStyle(state == .success ? Theme.Text.primary : Theme.Accent.gold)
                    Text(state.detail)
                        .font(.subheadline)
                        .foregroundStyle(Theme.Text.secondary)
                }
                .padding(.top, Theme.Space.xs)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(state.accessibilityLabel)
            }
            if case .failure(.rejected(.locationUnsupported, _)) = state {
                Link(destination: GeminiErrorCategory.availableRegionsURL) {
                    Label("查看 Google 支援地區", systemImage: "arrow.up.right.square")
                        .font(Theme.Typography.label)
                        .frame(minHeight: Theme.Space.tap)
                }
            }
        }
        .onChange(of: state) { _, newState in
            guard newState != .idle else { return }
            AccessibilityNotification.Announcement(newState.accessibilityLabel).post()
        }
    }

    private var empty: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func readSuffix() {
        do {
            suffix = try store.loadAPIKey().map { $0.count > 4 ? String($0.suffix(4)) : "" }
            issue = nil
        } catch {
            suffix = nil
            issue = "無法讀取 Keychain，請解鎖裝置後再試。"
        }
    }

    private func save() {
        guard !empty else { return }
        do {
            try store.saveAPIKey(draft)
            check?.keyChanged()
            draft = ""
            deleted = false
            readSuffix()
            if suffix != nil && issue == nil { onSave?() }
        } catch {
            issue = "未能儲存 Key，請解鎖裝置後再試。"
        }
    }

    private func delete() {
        do {
            try store.deleteAPIKey()
            check?.keyChanged()
            suffix = nil
            draft = ""
            issue = nil
            deleted = true
        } catch {
            issue = "未能刪除 Key，請解鎖裝置後再試。"
        }
    }
}
