import SwiftUI

/// One session is shared by editing, playback and the presented sheets.
@MainActor @Observable
final class FrameSync {
    struct Receipt {
        let peerID: String
        let name: String
        let count: Int
        var accepted = 0
        var error: String?
        var finished: Bool { accepted == count || error != nil }
    }

    let sync: SyncCoordinator
    let nearby: NearbySync
    let cloud: any PhotoSyncTransport
    let pendingSendStore: PendingSendStore
    private let link: InvitationLink
    private(set) var receipt: Receipt?
    private(set) var sendingNearby = false
    private(set) var lastPendingSendError: String?
    private var visible = false

    var activePendingPhotoIDs: Set<UUID>?
    var onPendingSendConfirmed: ((PendingSendRecord) -> Void)?
    var onPendingSendPersistenceError: ((String) -> Void)?

    init(
        library: LibraryStore, player: SlideshowController,
        adapter: any NearbyLinkAdapting = MultipeerNearbyLinkAdapter(displayName: UIDevice.current.name),
        cloud: any PhotoSyncTransport = ICloudDriveSync(),
        onPhotoAdded: @escaping @MainActor () -> Void = {}
    ) {
        link = InvitationLink(base: adapter)
        nearby = NearbySync(linkAdapter: link)
        self.cloud = cloud
        self.pendingSendStore = PendingSendStore(baseDirectory: library.storage.baseDirectory)
        sync = SyncCoordinator(
            libraryStore: library, slideshowController: player,
            iCloudTransport: cloud, nearbyTransport: nearby
        )

        sync.onPhotoConfirmed = { [weak self] kind, transferID, photoID, sha256 in
            self?.handlePhotoConfirmed(
                kind: kind,
                transferID: transferID,
                photoID: photoID,
                sha256: sha256
            )
        }

        // At the undo limit a new import evicts a snapshot without changing
        // undoCount. Record it separately from the previous editor gesture.
        for transport in [cloud, nearby] {
            guard let receive = transport.onReceivePhoto else { continue }
            transport.onReceivePhoto = { photo in
                let before = library.photos.count
                let result = receive(photo)
                if library.photos.count > before { onPhotoAdded() }
                return result
            }
        }

        // Count only this connection's actual import outcomes, including
        // already-present photos that Core acknowledges without adding again.
        let receive = nearby.onReceivePhoto
        nearby.onReceivePhoto = { [weak self] photo in
            guard let self, let receipt = self.receipt, !receipt.finished, let receive else {
                return .rejected(reason: "未確認接收這批相片。")
            }
            let outcome = receive(photo)
            if outcome.isAccepted {
                self.receipt?.accepted += 1
            } else if case .rejected(let reason) = outcome {
                self.receipt?.error = reason
            }
            return outcome
        }
        let forward = nearby.onEvent
        nearby.onEvent = { [weak self] event in
            forward?(event)
            guard let self, let receipt = self.receipt, !receipt.finished else { return }
            switch event {
            case .peersUpdated(let peers):
                if peers.contains(where: { $0.id == receipt.peerID && $0.connectionState == .disconnected }) {
                    self.receipt?.error = "裝置已斷線，請對方重新傳送未確認的相片。"
                }
            case .receiveError(let reason):
                self.receipt?.error = reason
            default: break
            }
        }
    }

    var peers: [SyncPeer] {
        link.discovered.values.sorted { $0.displayName < $1.displayName }
    }

    var cloudIssue: String? {
        #if targetEnvironment(simulator)
        return "模擬器不支援 iCloud 同步，請使用真機。"
        #else
        switch cloud.availability {
        case .available: return nil
        case .unconfigured: return "正在檢查 iCloud Drive…"
        case .unavailable(let reason):
            if FileManager.default.ubiquityIdentityToken == nil {
                return "未登入 iCloud 或未開啟 iCloud Drive，請在系統設定檢查。"
            }
            return "未獲授權或無法存取。\(reason)"
        }
        #endif
    }

    var nearbyIssue: String? {
        if case .unavailable(let reason) = nearby.availability { return reason }
        return nil
    }

    func setVisibility(_ enabled: Bool) {
        visible = enabled
        if enabled && !sendingNearby && receipt?.finished != false {
            if !nearby.isAdvertising { nearby.startAdvertising() }
        } else {
            nearby.stopAdvertising()
            for invitation in sync.pendingInvitations { sync.rejectInvitation(id: invitation.id) }
        }
    }

    var invitation: PendingNearbyInvitation? {
        visible && !sendingNearby && receipt == nil ? sync.pendingInvitation : nil
    }

    func count(for invitation: PendingNearbyInvitation) -> Int? {
        link.invitationCounts[invitation.id]
    }

    func accept(_ invitation: PendingNearbyInvitation) {
        guard invitation == self.invitation, !invitation.isExpired(),
              let count = count(for: invitation) else { return }
        receipt = Receipt(peerID: invitation.peerID, name: invitation.peerDisplayName, count: count)
        sync.acceptInvitation(id: invitation.id)
        setVisibility(visible)
    }

    func closeReceipt() {
        let browsing = nearby.isBrowsing
        receipt = nil
        nearby.disconnect()
        if browsing { nearby.startBrowsing() }
        setVisibility(visible)
    }

    func beginNearbySend(count: Int) {
        sendingNearby = true
        link.outgoingCount = count
        setVisibility(visible)
    }

    func endNearbySend() {
        // A later batch must get a new explicit invitation, even to the same peer.
        nearby.disconnect()
        sendingNearby = false
        link.outgoingCount = 0
        setVisibility(visible)
    }

    func loadPendingSend() -> PendingSendLoadResult {
        pendingSendStore.load()
    }

    private func handlePhotoConfirmed(
        kind: SyncTransportKind,
        transferID: UUID,
        photoID: UUID,
        sha256: String
    ) {
        _ = transferID
        guard kind == .nearby else { return }
        if let activePendingPhotoIDs, !activePendingPhotoIDs.contains(photoID) {
            return
        }

        do {
            let updated = try pendingSendStore.markConfirmed(photoID: photoID, sha256: sha256)
            lastPendingSendError = nil
            onPendingSendConfirmed?(updated)
        } catch PendingSendStoreError.noPendingRecord,
                PendingSendStoreError.itemNotFound,
                PendingSendStoreError.shaMismatch,
                PendingSendStoreError.invalidItem {
            return
        } catch {
            let message = error.localizedDescription
            lastPendingSendError = message
            onPendingSendPersistenceError?(message)
        }
    }
}
