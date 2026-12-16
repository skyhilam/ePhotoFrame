import SwiftUI

struct KeyEditor: View {
    let store: any APIKeyStore
    let onSave: (() -> Void)?
    let connection: RouteSettings?
    private var check: KeyConnectionCheck? { connection?.check }
    @State private var draft = ""
    @State private var hasKey = false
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
            if hasKey {
                Label("已儲存", systemImage: "checkmark.circle")
                    .foregroundStyle(Theme.Status.success)
                    .font(Theme.Typography.label)
                    .privacySensitive()
            } else if deleted {
                Label("已刪除 API Key", systemImage: "checkmark.circle")
            }
            SecureField(hasKey ? "輸入新 Key 以更換" : "輸入 API Key", text: $draft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .privacySensitive()
                .submitLabel(.done)
                .onSubmit(save)
                .padding(Theme.Space.md)
                .frame(minHeight: Theme.Space.tap)
                .background(Theme.Surface.inset, in: RoundedRectangle(cornerRadius: Theme.Radius.element))
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Theme.Accent.gold)
            }
            Text(RouteCopy.keyGuidance(for: connection?.route))
                .font(.subheadline)
                .foregroundStyle(Theme.Text.secondary)
            Button(onSave == nil ? "儲存 Key" : "儲存並繼續", action: save)
                .buttonStyle(GoldButtonStyle())
                .disabled(empty)
                .opacity(empty ? 0.5 : 1)
            if let connection, hasKey {
                Divider()
                if let route = connection.checkRoute {
                    connectionSection(connection, route: route)
                        .fixedSize(horizontal: false, vertical: true)
                } else if connection.route != nil {
                    Text("請先確認上方的 Gemini 路線，再檢查連線。")
                        .font(.subheadline)
                        .foregroundStyle(Theme.Text.secondary)
                }
            }
            Link(destination: URL(string: "https://aistudio.google.com/apikey")!) {
                Label("前往 Google AI Studio 取得 Key", systemImage: "arrow.up.right.square")
                    .frame(minHeight: Theme.Space.tap)
            }
            .font(Theme.Typography.label)
            if hasKey {
                Button(role: .destructive) { confirmDelete = true } label: {
                    Text("刪除 Key").frame(maxWidth: .infinity, minHeight: Theme.Space.tap)
                }
                .foregroundStyle(Theme.Status.danger)
                .confirmationDialog("刪除此裝置的 API Key？", isPresented: $confirmDelete, titleVisibility: .visible) {
                    Button("刪除 Key", role: .destructive) { delete() }
                    Button("取消", role: .cancel) {}
                }
            }
        }
        .padding(Theme.Space.gutter)
        .galleryPanel()
        .onAppear { readStatus() }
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
            Label(copy.modeName, systemImage: "network")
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
                    Text(checking ? state.title : KeyConnectionCheck.State.idle.title)
                        .font(Theme.Typography.action)
                }
                .frame(maxWidth: .infinity, minHeight: Theme.Space.tap)
            }
            .buttonStyle(.bordered)
            .tint(Theme.Accent.gold)
            .disabled(checking)
            .accessibilityHint(copy.checkHint)
            if state != .idle && !checking {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Label(check.title, systemImage: state == .success ? "checkmark.circle" : "exclamationmark.circle")
                        .font(Theme.Typography.label)
                        .foregroundStyle(state == .success ? Theme.Status.success : Theme.Status.warning)
                    Text(state.detail)
                        .font(.subheadline)
                        .foregroundStyle(Theme.Text.secondary)
                }
                .padding(.top, Theme.Space.xs)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(check.accessibilityLabel)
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
            AccessibilityNotification.Announcement(check.accessibilityLabel).post()
        }
    }

    private var empty: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func readStatus() {
        do {
            hasKey = try store.loadAPIKey()?.isEmpty == false
            issue = nil
        } catch {
            hasKey = false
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
            readStatus()
            if hasKey && issue == nil { onSave?() }
        } catch {
            issue = "未能儲存 Key，請解鎖裝置後再試。"
        }
    }

    private func delete() {
        do {
            try store.deleteAPIKey()
            check?.keyChanged()
            hasKey = false
            draft = ""
            issue = nil
            deleted = true
        } catch {
            issue = "未能刪除 Key，請解鎖裝置後再試。"
        }
    }
}
