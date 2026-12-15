import SwiftUI

struct KeyEditor: View {
    let store: any APIKeyStore
    var onSave: (() -> Void)?
    @State private var draft = ""
    @State private var suffix: String?
    @State private var issue: String?
    @State private var confirmDelete = false
    @State private var deleted = false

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
            Text("只存於此裝置 Keychain，不會同步或上傳至 iCloud。修圖時會使用此 Key 向 Google 驗證。")
                .font(.subheadline)
                .foregroundStyle(Theme.Text.secondary)
            Link(destination: URL(string: "https://aistudio.google.com/apikey")!) {
                Label("前往 Google AI Studio 取得 Key", systemImage: "arrow.up.right.square")
            }
            .font(Theme.Typography.label)
            .frame(minHeight: Theme.Space.tap)
            Button(onSave == nil ? "儲存 Key" : "儲存並繼續", action: save)
                .buttonStyle(GoldButtonStyle())
                .disabled(empty)
                .opacity(empty ? 0.5 : 1)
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
        .onDisappear { draft = "" }
    }

    private var empty: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func readSuffix() {
        do {
            suffix = try store.loadAPIKey().map { $0.count > 4 ? String($0.suffix(4)) : "" }
            issue = nil
        } catch {
            issue = "無法讀取 Keychain，請解鎖裝置後再試。"
        }
    }

    private func save() {
        guard !empty else { return }
        do {
            try store.saveAPIKey(draft)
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
            suffix = nil
            draft = ""
            issue = nil
            deleted = true
        } catch {
            issue = "未能刪除 Key，請解鎖裝置後再試。"
        }
    }
}
