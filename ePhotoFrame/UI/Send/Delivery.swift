import Foundation
import Observation

@MainActor @Observable
final class Delivery {
    private(set) var destination: SyncDestination?
    private(set) var remaining: [UUID] = []
    private(set) var confirmed = 0
    private(set) var queued = 0
    private(set) var error: String?
    private(set) var total = 0

    var fullyConfirmed: Bool {
        total > 0 && confirmed == total && remaining.isEmpty && queued == 0 && error == nil
    }

    var kind: SyncTransportKind {
        if case .nearbyPeer = destination { return .nearby }
        return .iCloudDrive
    }

    var target: String {
        if case .nearbyPeer(let peer) = destination { return peer.displayName }
        return "iCloud"
    }

    func select(_ destination: SyncDestination, photos: [Photo]) {
        self.destination = destination
        remaining = photos.map(\.id)
        total = photos.count
        confirmed = 0
        queued = 0
        error = nil
    }

    func send(plan: SendPlan, session: FrameSync) async {
        guard let destination, !remaining.isEmpty else {
            error = "請返回編輯器，重新選擇要傳送的相片。"
            return
        }
        error = nil
        let nearby = kind == .nearby
        if nearby {
            guard session.receipt == nil else {
                error = "請先完成接收，再重新傳送。"
                return
            }
            session.beginNearbySend(count: remaining.count)
        }
        defer {
            if nearby { session.endNearbySend() }
        }
        let selected = plan.selectedEdits
        let library = session.sync.libraryStore
        // Core takes one variant override per batch. Send adjacent choices in
        // library order on the same connection, with one invitation in total.
        while let first = remaining.first {
            let edited = selected[first] != nil
            let ids = Array(remaining.prefix { (selected[$0] != nil) == edited })
            if edited {
                for id in ids {
                    guard library.aiSettings.masterEnabled,
                          let photo = selected[id], let filename = photo.processedFilename,
                          library.photos.contains(photo), library.storage.processedFileExists(filename: filename) else {
                        error = "修圖設定或版本已更改，或檔案已遺失。請關閉後重新確認相片。"
                        return
                    }
                }
            }
            let outcome = await session.sync.send(
                photoIDs: ids, via: kind, to: destination, variantOverride: edited ? .processed : .original
            )
            switch outcome {
            case .confirmedByPeer(_, let count, _) where nearby && count == ids.count,
                 .uploadedToICloud(let count, _) where !nearby && count == ids.count:
                confirmed += count
            case .queued(let count) where !nearby && count == ids.count:
                queued += count
            case .failed(let reason, _, let successes):
                // A partial iCloud write has no published manifest. Its whole
                // batch needs retrying. For nearby, keep only unacknowledged IDs.
                if nearby {
                    let acknowledged = Set(ids).intersection(successes)
                    remaining.removeAll { acknowledged.contains($0) }
                    confirmed += acknowledged.count
                }
                error = reason
                return
            case .unavailable(let reason):
                error = reason
                return
            default:
                error = "尚未收到確認，請檢查連線後再試。"
                return
            }
            remaining.removeFirst(ids.count)
        }
    }
}
