import SwiftUI
import UIKit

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
                            Button { session.setVisibility(true) } label: {
                                Text("重新開啟").frame(minHeight: Theme.Space.tap)
                            }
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
                    Button(action: finish) {
                        Text("完成").frame(minWidth: Theme.Space.tap, minHeight: Theme.Space.tap)
                    }
                    .keyboardShortcut(.cancelAction)
                }
            }
        }
        .interactiveDismissDisabled(connection.hasChanges || connection.busy)
        .background(DismissAttempt(enabled: connection.hasChanges, attempt: finish))
        // Each alert action consumes the pending decision, including keyboard cancellation.
        .alert(connection.pending?.title ?? "", isPresented: Binding(
            get: { connection.pending != nil }, set: { _ in }
        ), presenting: connection.pending) { action in
            switch action {
            case .unsaved:
                Button("儲存並使用") { if connection.confirm() { dismiss() } }
                Button("捨棄修改", role: .destructive) { if connection.discard() { dismiss() } }
                Button("繼續編輯", role: .cancel, action: connection.cancel)
            case .discard:
                Button("捨棄修改", role: .destructive) { connection.discard() }
                Button("繼續編輯", role: .cancel, action: connection.cancel)
            case .delete:
                Button("刪除代理", role: .destructive) { connection.confirm() }
                Button("取消", role: .cancel, action: connection.cancel)
            case .activate, .direct:
                Button(action == .direct ? "確認直連" : "確認並使用") { connection.confirm() }
                Button("取消", role: .cancel, action: connection.cancel)
            }
        } message: { action in
            Text(action.message)
        }
    }

    private func finish() {
        if connection.requestDismiss() { dismiss() }
    }
}

private extension RouteSettings.Pending {
    var title: String {
        switch self {
        case .activate: "儲存並使用自訂代理？"
        case .direct: "切換至直連 Google？"
        case .delete: "刪除自訂代理並使用直連 Google？"
        case .unsaved: "代理設定尚未儲存"
        case .discard: "捨棄代理修改？"
        }
    }

    var message: String {
        switch self {
        case .activate(let base): RouteCopy(route: .custom(base)).confirmation
        case .direct: RouteCopy(route: .direct).confirmation + "已儲存的代理會保留。"
        case .delete: RouteCopy(route: .direct).confirmation + "已儲存的 API Key 會保留。"
        case .unsaved: "儲存後會使用自訂代理。" + RouteCopy.proxyConfirmation
        case .discard: "目前使用的路線不會改變。"
        }
    }
}

// SwiftUI blocks the swipe but doesn't report the attempt. Listen only while
// editing and return control to the sheet's original delegate before dismissal.
private struct DismissAttempt: UIViewControllerRepresentable {
    let enabled: Bool
    let attempt: () -> Void

    func makeUIViewController(context: Context) -> Observer { Observer() }

    func updateUIViewController(_ controller: Observer, context: Context) {
        controller.attempt = enabled ? attempt : nil
        controller.installIfNeeded()
    }

    static func dismantleUIViewController(_ controller: Observer, coordinator: ()) {
        controller.restore()
    }

    final class Observer: UIViewController, UIAdaptivePresentationControllerDelegate {
        var attempt: (() -> Void)?
        private weak var sheet: UIPresentationController?
        private weak var original: (any UIAdaptivePresentationControllerDelegate)?

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            installIfNeeded()
        }

        func installIfNeeded() {
            guard attempt != nil, var host = parent else { return restore() }
            while let parent = host.parent { host = parent }
            guard let presentation = host.presentationController, presentation.delegate !== self else { return }
            sheet = presentation
            original = presentation.delegate
            presentation.delegate = self
        }

        func restore() {
            if sheet?.delegate === self { sheet?.delegate = original }
            sheet = nil
            original = nil
        }

        func presentationControllerShouldDismiss(_ presentationController: UIPresentationController) -> Bool {
            false
        }

        func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
            attempt?()
        }
    }
}
