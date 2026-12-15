import Foundation
import MultipeerConnectivity
import Observation

/// Core's NearbySync accepts a NearbyLinkAdapting. Carry just the count in the
/// invitation context, before the encrypted connection and manifest exist.
@MainActor @Observable
final class InvitationLink: NearbyLinkAdapting {
    private let base: any NearbyLinkAdapting
    let events: AsyncStream<NearbyLinkEvent>
    @ObservationIgnored private var forwarding: Task<Void, Never>?
    private(set) var invitationCounts: [UUID: Int] = [:]
    private(set) var discovered: [String: SyncPeer] = [:]
    var outgoingCount = 0

    var localPeerDisplayName: String { base.localPeerDisplayName }
    var serviceType: String { base.serviceType }
    var encryptionPreference: MCEncryptionPreference { base.encryptionPreference }

    init(base: any NearbyLinkAdapting) {
        self.base = base
        let (events, continuation) = AsyncStream<NearbyLinkEvent>.makeStream()
        self.events = events
        forwarding = Task { [weak self, source = base.events] in
            defer { continuation.finish() }
            for await event in source {
                guard let self else { break }
                switch event {
                case .didFindPeer(let peer):
                    discovered[peer.id] = peer
                case .didLosePeer(let id):
                    discovered[id] = nil
                case let .didReceiveInvitation(id, _, _, context):
                    guard let context, let count = try? JSONDecoder().decode(Int.self, from: context),
                          count > 0 else {
                        base.respondToInvitation(id: id, accept: false)
                        continue
                    }
                    invitationCounts[id] = count
                default:
                    break
                }
                continuation.yield(event)
            }
        }
    }

    deinit { forwarding?.cancel() }

    func invitePeer(id: String, context: Data?, timeout: TimeInterval) {
        base.invitePeer(id: id, context: try? JSONEncoder().encode(outgoingCount), timeout: timeout)
    }

    func respondToInvitation(id: UUID, accept: Bool) {
        invitationCounts.removeValue(forKey: id)
        base.respondToInvitation(id: id, accept: accept)
    }

    func startAdvertising(discoveryInfo: [String: String]?) { base.startAdvertising(discoveryInfo: discoveryInfo) }
    func stopAdvertising() { base.stopAdvertising() }
    func startBrowsing() {
        discovered.removeAll()
        base.startBrowsing()
    }
    func stopBrowsing() { base.stopBrowsing() }
    func disconnect() {
        invitationCounts.removeAll()
        base.disconnect()
    }

    func sendReliableData(_ data: Data, toPeerID peerID: String) throws {
        try base.sendReliableData(data, toPeerID: peerID)
    }

    func sendResource(
        at fileURL: URL, withName resourceName: String, toPeerID peerID: String,
        onProgress: @escaping @MainActor (Double) -> Void
    ) async throws {
        try await base.sendResource(at: fileURL, withName: resourceName, toPeerID: peerID, onProgress: onProgress)
    }
}
