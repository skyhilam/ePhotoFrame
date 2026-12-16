import SwiftUI

struct SettingsView: View {
    let session: FrameSync
    let keys: any APIKeyStore
    @Binding var visible: Bool
    @Environment(\.dismiss) private var dismiss

    @State private var connection: RouteSettings

    init(session: FrameSync, keys: any APIKeyStore, routes: any GeminiEndpointStore, visible: Binding<Bool>) {
        self.session = session
        self.keys = keys
        _visible = visible
        _connection = State(initialValue: RouteSettings(keys: keys, routes: routes, checker: GeminiImageClient()))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.lg) {
                    RouteEditor(settings: connection)
                    KeyEditor(store: keys, connection: connection)
                    VStack(alignment: .leading, spacing: Theme.Space.md) {
                        Label("iCloud Drive", systemImage: "icloud")
                            .font(Theme.Typography.action)
                        Label(session.cloudIssue ?? "可用 · 同一 Apple ID",
                              systemImage: session.cloudIssue == nil ? "checkmark.circle" : "exclamationmark.circle")
                            .foregroundStyle(Theme.Text.secondary)
                        Divider()
                        Toggle("讓附近裝置看見我", isOn: $visible)
                            .toggleStyle(GallerySwitch())
                            .font(Theme.Typography.action)
                        Text("開啟後，附近裝置可看到裝置名稱。每次傳送都需要你確認。")
                            .font(.subheadline)
                            .foregroundStyle(Theme.Text.secondary)
                        if visible, let issue = session.nearbyIssue {
                            Label(issue, systemImage: "exclamationmark.triangle")
                            Button("重新開啟") { session.setVisibility(true) }
                                .frame(minHeight: Theme.Space.tap)
                        }
                    }
                    .padding(Theme.Space.gutter)
                    .galleryPanel()
                    VStack(alignment: .leading, spacing: Theme.Space.sm) {
                        Text("真機能力與模擬器限制")
                            .font(Theme.Typography.action)
                            .accessibilityAddTraits(.isHeader)
                        Text("真機請登入同一 Apple ID 並開啟 iCloud Drive。附近傳送只需允許區域網絡，毋須 iCloud。")
                        Text("模擬器沒有 iCloud 權限，附近連線亦受 Mac 網絡環境影響。離線仍可在本機管理及播放相片。")
                    }
                    .font(.subheadline)
                    .foregroundStyle(Theme.Text.secondary)
                    .padding(.horizontal, Theme.Space.xs)
                }
                .padding(Theme.Space.lg)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
            .background(GalleryBackground())
            .navigationTitle("設定")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }
    }
}
