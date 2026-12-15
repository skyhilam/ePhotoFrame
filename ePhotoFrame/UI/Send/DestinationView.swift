import SwiftUI

struct DestinationView: View {
    let session: FrameSync
    let plan: SendPlan
    let delivery: Delivery

    private var photos: [Photo] {
        guard delivery.error != nil else { return plan.photos }
        let pending = Set(delivery.remaining)
        return plan.photos.filter { pending.contains($0.id) }
    }

    var body: some View {
        let edits = plan.selectedEdits
        let count = photos.filter { edits[$0.id] != nil }.count
        VStack(alignment: .leading, spacing: Theme.Space.gutter) {
            Text("選擇目的地").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Text("原相 \(photos.count - count) 張 · 修圖 \(count) 張")
                .font(Theme.Typography.label.monospacedDigit())
                .foregroundStyle(Theme.Text.secondary)
            destination("iCloud（同一 Apple ID）", symbol: "icloud.and.arrow.up",
                        detail: session.cloudIssue ?? "上載至私人 iCloud Drive", target: .iCloudDrive)
                .disabled(session.cloudIssue != nil)
            Label("附近裝置", systemImage: "antenna.radiowaves.left.and.right")
                .font(Theme.Typography.action)
                .accessibilityAddTraits(.isHeader)
            Text("點選裝置以傳送。對方接受邀請後，才會透過加密連線接收相片。")
                .font(.subheadline)
                .foregroundStyle(Theme.Text.secondary)
            if let issue = session.nearbyIssue {
                Label(issue, systemImage: "exclamationmark.triangle")
            } else if session.peers.isEmpty {
                HStack(spacing: Theme.Space.md) {
                    ProgressView()
                    Text("正在搜尋… 請在對方裝置開啟「讓附近裝置看見我」，並允許區域網絡。")
                        .font(.subheadline)
                }
                .padding(Theme.Space.gutter)
                .galleryPanel()
            } else {
                ForEach(session.peers) { peer in
                    destination(peer.displayName, symbol: "ipad.landscape", detail: "傳送 \(photos.count) 張相片",
                                target: .nearbyPeer(peer))
                }
            }
            Button("重新搜尋", systemImage: "arrow.clockwise") {
                session.sync.startNearbyBrowsing()
                Task { await session.sync.refreshAvailability() }
            }
            .frame(minHeight: Theme.Space.tap)
            if !plan.edits.isEmpty && delivery.error == nil {
                Button("返回比較預覽") { plan.review() }.frame(minHeight: Theme.Space.tap)
            }
        }
        .multilineTextAlignment(.leading)
    }

    private func destination(_ name: String, symbol: String, detail: String, target: SyncDestination) -> some View {
        let unavailable = target == .iCloudDrive && session.cloudIssue != nil
        return Button {
            delivery.select(target, photos: photos)
            plan.startSending()
        } label: {
            HStack(spacing: Theme.Space.md) {
                Image(systemName: symbol)
                    .font(.title2)
                    .foregroundStyle(unavailable ? Theme.Text.secondary : Theme.Accent.gold)
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text(name).font(Theme.Typography.action)
                        .foregroundStyle(unavailable ? Theme.Text.secondary : Theme.Text.primary)
                    Text(detail).font(.subheadline).foregroundStyle(Theme.Text.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: unavailable ? "exclamationmark.circle" : "chevron.right")
                    .foregroundStyle(Theme.Text.secondary)
            }
            .padding(Theme.Space.gutter)
            .galleryPanel()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
