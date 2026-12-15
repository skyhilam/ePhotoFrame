import SwiftUI

/// Applied to the topmost presentation as well as the full-screen player.
extension View {
    func receivePanel(_ session: FrameSync, enabled: Bool = true) -> some View {
        let active = enabled && (session.invitation != nil || session.receipt != nil)
        return self
            .disabled(active)
            .accessibilityHidden(active)
            .overlay {
                if active { ReceiveView(session: session) }
            }
    }
}

private struct ReceiveView: View {
    let session: FrameSync
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    var body: some View {
        ZStack {
            Color.black.opacity(0.62).ignoresSafeArea()
            ScrollView {
                VStack(spacing: Theme.Space.gutter) {
                    if let receipt = session.receipt {
                        progress(receipt)
                    } else if let invitation = session.invitation, let count = session.count(for: invitation) {
                        Image(systemName: "square.and.arrow.down")
                            .font(.largeTitle)
                            .foregroundStyle(Theme.Accent.gradient)
                        Text("「\(invitation.peerDisplayName)」想傳送 \(count) 張相片")
                            .font(Theme.Typography.title)
                            .accessibilityAddTraits(.isHeader)
                        Text("請確認你認識這部裝置。接受後，相片會透過加密連線加入相片庫。")
                            .foregroundStyle(Theme.Text.secondary)
                        Button("接受") { session.accept(invitation) }
                            .buttonStyle(GoldButtonStyle())
                        Button("拒絕", role: .cancel) { session.sync.rejectInvitation(id: invitation.id) }
                            .keyboardShortcut(.cancelAction)
                            .frame(minHeight: Theme.Space.tap)
                    }
                }
                .multilineTextAlignment(.center)
                .padding(Theme.Space.lg)
                .background(Theme.Surface.raised, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
                .galleryPanel()
                .frame(maxWidth: 400)
                .padding(Theme.Space.lg)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.center, for: .alignment)
        }
        .accessibilityAddTraits(.isModal)
    }

    @ViewBuilder
    private func progress(_ receipt: FrameSync.Receipt) -> some View {
        if let error = receipt.error {
            Label("接收中斷", systemImage: "exclamationmark.triangle")
                .font(Theme.Typography.title)
            Text(error)
        } else if receipt.finished {
            Label("已確認接收", systemImage: "checkmark.circle")
                .font(Theme.Typography.title)
        } else {
            Text("正在接收「\(receipt.name)」的相片")
                .font(Theme.Typography.title)
        }
        ProgressView(value: Double(receipt.accepted), total: Double(receipt.count)) {
            Text("已確認 \(receipt.accepted) / \(receipt.count) 張")
                .monospacedDigit()
        }
        Button(receipt.finished ? "完成" : "停止接收") { session.closeReceipt() }
            .frame(minHeight: Theme.Space.tap)
            .keyboardShortcut(.cancelAction)
            .task(id: receipt.finished) {
                guard !voiceOver, receipt.finished, receipt.error == nil else { return }
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { session.closeReceipt() }
            }
    }
}
