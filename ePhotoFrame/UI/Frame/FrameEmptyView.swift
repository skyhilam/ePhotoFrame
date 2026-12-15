import SwiftUI

struct FrameEmptyView: View {
    let sync: SyncCoordinator
    let onEdit: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.Space.lg) {
                RoomPreview(image: nil, empty: true)
                    .aspectRatio(2.21, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card))
                    .accessibilityHidden(true)
                VStack(spacing: Theme.Space.sm) {
                    Text("相框暫時沒有相片")
                        .font(.title2.bold())
                    Text("請從 iPhone 傳送相片，或切換到編輯模式，從這部裝置加入相片。")
                        .font(.body)
                        .foregroundStyle(Theme.Text.secondary)
                }
                .multilineTextAlignment(.center)
                VStack(spacing: Theme.Space.md) {
                    status(
                        "iCloud", symbol: "icloud", transport: sync.iCloudTransport,
                        listening: (sync.iCloudTransport as? ICloudDriveSync)?.isListening == true
                    )
                    Divider()
                    status(
                        "附近裝置", symbol: "antenna.radiowaves.left.and.right", transport: sync.nearbyTransport,
                        listening: (sync.nearbyTransport as? NearbySync)?.isAdvertising == true
                    )
                    if let error = sync.lastReceiveError {
                        Label("未能接收相片。\(error)\n請檢查連線及可用空間，再從 iPhone 傳送。", systemImage: "exclamationmark.triangle")
                            .font(Theme.Typography.detail)
                            .foregroundStyle(Theme.Accent.gold)
                    }
                }
                .padding(Theme.Space.gutter)
                .galleryPanel()
                Button(action: onEdit) {
                    Label("前往編輯加入相片", systemImage: "photo.badge.plus")
                }
                .buttonStyle(GoldButtonStyle())
                .frame(maxWidth: 320)
                .keyboardShortcut(.defaultAction)
            }
            .frame(maxWidth: 560)
            .padding(Theme.Space.lg)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center, for: .alignment)
    }

    private func status(
        _ title: String, symbol: String, transport: (any PhotoSyncTransport)?, listening: Bool
    ) -> some View {
        let message: String
        switch transport?.availability {
        case .available: message = listening ? "等待接收" : "未開始接收"
        case .unavailable(let reason), .unconfigured(let reason): message = reason
        case nil: message = "未設定"
        }
        return ViewThatFits(in: .horizontal) {
            HStack {
                Label(title, systemImage: symbol).fixedSize()
                Spacer(minLength: Theme.Space.md)
                Text(message).fixedSize().foregroundStyle(Theme.Text.secondary)
            }
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Label(title, systemImage: symbol)
                Text(message).foregroundStyle(Theme.Text.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(Theme.Typography.label)
        .foregroundStyle(Theme.Accent.gold)
        .accessibilityElement(children: .combine)
    }
}
