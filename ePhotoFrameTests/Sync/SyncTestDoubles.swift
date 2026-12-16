import Foundation
import MultipeerConnectivity
@testable import ePhotoFrame

@MainActor
final class FakeSyncTransport: PhotoSyncTransport {
    let kind: SyncTransportKind
    var availability: SyncAvailability
    var onEvent: (@MainActor (SyncTransportEvent) -> Void)?
    var onReceivePhoto: (@MainActor (SyncReceivedPhoto) -> SyncImportOutcome)?

    private(set) var sentBatches: [SyncTransferBatch] = []
    private(set) var startListeningCount = 0
    private(set) var stopListeningCount = 0
    var sendHandler: (@MainActor (SyncTransferBatch, SyncDestination?) async -> SyncTransportSendOutcome)?

    init(
        kind: SyncTransportKind,
        availability: SyncAvailability = .available
    ) {
        self.kind = kind
        self.availability = availability
    }

    func checkAvailability() async -> SyncAvailability {
        availability
    }

    func startListening() async {
        startListeningCount += 1
    }

    func stopListening() {
        stopListeningCount += 1
    }

    func send(batch: SyncTransferBatch, to destination: SyncDestination?) async -> SyncTransportSendOutcome {
        sentBatches.append(batch)
        if let sendHandler {
            return await sendHandler(batch, destination)
        }
        switch kind {
        case .iCloudDrive:
            return .uploadedToICloud(photoCount: batch.stagedPhotos.count, uploadedAt: Date())
        case .nearby:
            let peerName: String
            if case .nearbyPeer(let peer) = destination {
                peerName = peer.displayName
            } else {
                peerName = "iPad"
            }
            return .confirmedByPeer(peerName: peerName, photoCount: batch.stagedPhotos.count, confirmedAt: Date())
        }
    }

    func emitEvent(_ event: SyncTransportEvent) {
        onEvent?(event)
    }

    func simulateReceive(_ received: SyncReceivedPhoto) -> SyncImportOutcome {
        onReceivePhoto?(received) ?? .rejected(reason: "No handler")
    }
}

final class MockICloudContainerDriver: ICloudContainerDriver, @unchecked Sendable {
    let usesMetadataQuery: Bool = false

    private let lock = NSLock()
    private var containerURL: URL?
    private var signedIn: Bool
    private var metadataOverrides: [String: ICloudFileMetadata] = [:]
    private var defaultIsUploaded: Bool = false
    private(set) var resolveCallCount = 0
    private(set) var coordinatedWriteURLs: [URL] = []
    private(set) var coordinatedReadURLs: [URL] = []
    private(set) var startDownloadURLs: [URL] = []

    init(
        containerURL: URL?,
        signedIn: Bool = true,
        defaultIsUploaded: Bool = false
    ) {
        self.containerURL = containerURL
        self.signedIn = signedIn
        self.defaultIsUploaded = defaultIsUploaded
    }

    func setContainerURL(_ url: URL?) {
        lock.withLock { containerURL = url }
    }

    func setSignedIn(_ value: Bool) {
        lock.withLock { signedIn = value }
    }

    func setDefaultIsUploaded(_ value: Bool) {
        lock.withLock { defaultIsUploaded = value }
    }

    func setMetadata(_ meta: ICloudFileMetadata, for url: URL) {
        lock.withLock {
            metadataOverrides[url.standardizedFileURL.path] = meta
        }
    }

    func resolveContainerURL(identifier: String?) async -> URL? {
        lock.withLock {
            resolveCallCount += 1
            return containerURL
        }
    }

    func isUserSignedIntoICloud() -> Bool {
        lock.withLock { signedIn }
    }

    func createDirectoryIfNeeded(at url: URL) async throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func writeFileCoordinated(_ data: Data, to url: URL) async throws {
        var coordinatorError: NSError?
        var writeError: Error?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordinatorError) { targetURL in
            do {
                try data.write(to: targetURL, options: [.atomic])
            } catch {
                writeError = error
            }
        }
        if let coordinatorError { throw coordinatorError }
        if let writeError { throw writeError }
        lock.withLock { coordinatedWriteURLs.append(url) }
    }

    func readFileCoordinated(at url: URL) async throws -> Data {
        var coordinatorError: NSError?
        var readError: Error?
        var loaded: Data?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinatorError) { targetURL in
            do {
                loaded = try Data(contentsOf: targetURL)
            } catch {
                readError = error
            }
        }
        if let coordinatorError { throw coordinatorError }
        if let readError { throw readError }
        lock.withLock { coordinatedReadURLs.append(url) }
        return loaded ?? Data()
    }

    func listFiles(in directoryURL: URL) async throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directoryURL.path) else {
            return []
        }
        return try FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
    }

    func metadata(for url: URL) async -> ICloudFileMetadata? {
        let key = url.standardizedFileURL.path
        return lock.withLock {
            if let override = metadataOverrides[key] {
                return override
            }
            if FileManager.default.fileExists(atPath: url.path) {
                return ICloudFileMetadata(
                    url: url,
                    isUploaded: defaultIsUploaded,
                    downloadingStatus: .current
                )
            }
            return nil
        }
    }

    func startDownloadingItem(at url: URL) async throws {
        lock.withLock {
            startDownloadURLs.append(url)
            let key = url.standardizedFileURL.path
            if let existing = metadataOverrides[key] {
                metadataOverrides[key] = ICloudFileMetadata(
                    url: existing.url,
                    isUploaded: existing.isUploaded,
                    uploadingError: existing.uploadingError,
                    downloadingStatus: .current,
                    downloadingError: existing.downloadingError
                )
            }
        }
    }
}

/// 連接兩個真實 `NearbySync` 實例的記憶體迴路雙向適配器，方便精準測試所有握手、傳送、校驗、ACK 與斷線情境。
@MainActor
final class LoopbackNearbyNetwork {
    final class Endpoint: NearbyLinkAdapting {
        let peerID: String
        let localPeerDisplayName: String
        let serviceType: String = NearbySync.serviceType
        let encryptionPreference: MCEncryptionPreference = .required
        let events: AsyncStream<NearbyLinkEvent>

        fileprivate let continuation: AsyncStream<NearbyLinkEvent>.Continuation
        fileprivate weak var network: LoopbackNearbyNetwork?

        init(peerID: String, displayName: String, network: LoopbackNearbyNetwork) {
            self.peerID = peerID
            self.localPeerDisplayName = displayName
            self.network = network
            let (stream, cont) = AsyncStream<NearbyLinkEvent>.makeStream()
            self.events = stream
            self.continuation = cont
        }

        func startAdvertising(discoveryInfo: [String: String]?) {
            network?.setAdvertising(for: peerID, active: true, info: discoveryInfo)
        }

        func stopAdvertising() {
            network?.setAdvertising(for: peerID, active: false, info: nil)
        }

        func startBrowsing() {
            network?.setBrowsing(for: peerID, active: true)
        }

        func stopBrowsing() {
            network?.setBrowsing(for: peerID, active: false)
        }

        func invitePeer(id: String, context: Data?, timeout: TimeInterval) {
            network?.invite(from: peerID, to: id, context: context)
        }

        func respondToInvitation(id: UUID, accept: Bool) {
            network?.respond(invitationID: id, from: peerID, accept: accept)
        }

        func sendReliableData(_ data: Data, toPeerID targetPeerID: String) throws {
            try network?.routeReliableData(data, from: peerID, to: targetPeerID)
        }

        func sendResource(
            at fileURL: URL,
            withName resourceName: String,
            toPeerID targetPeerID: String,
            onProgress: @escaping @MainActor (Double) -> Void
        ) async throws {
            try await network?.routeResource(
                at: fileURL,
                withName: resourceName,
                from: peerID,
                to: targetPeerID,
                onProgress: onProgress
            )
        }

        func disconnect() {
            network?.disconnectPeer(peerID)
        }
    }

    private(set) var senderEndpoint: Endpoint!
    private(set) var receiverEndpoint: Endpoint!

    private var advertisingPeers: [String: [String: String]?] = [:]
    private var browsingPeers: Set<String> = []
    private var activeInvitations: [UUID: (from: String, to: String)] = [:]
    private var isConnected = false

    // 測試控制開關
    private(set) var invitationResponses: [Bool] = []
    var sentControlEvents: [String] = []
    var sentResourceNames: [String] = []
    var suppressAcks = false
    var corruptNextResourceCount = 0
    var disconnectAfterResourceSendCount: Int?
    var resourceTransferDelay: TimeInterval = 0
    var senderCompletionDelayAfterDelivery: TimeInterval = 0
    var onSentManifest: ((SyncPayload) -> Void)?
    var onResourceBeforeSenderCompletion: ((String) -> Void)?

    func injectIncomingControlMessage(
        _ message: NearbyControlMessage,
        fromPeerID senderPeerID: String,
        toPeerID targetPeerID: String
    ) throws {
        guard let target = endpoint(for: targetPeerID) else { return }
        let data = try SyncPayload.makeEncoder().encode(message)
        target.continuation.yield(.didReceiveData(fromPeerID: senderPeerID, data: data))
    }

    init(senderName: String = "我的 iPhone", receiverName: String = "客廳的 iPad") {
        let sender = Endpoint(peerID: "peer-sender", displayName: senderName, network: self)
        let receiver = Endpoint(peerID: "peer-receiver", displayName: receiverName, network: self)
        self.senderEndpoint = sender
        self.receiverEndpoint = receiver
    }

    func endpoint(for id: String) -> Endpoint? {
        if id == senderEndpoint.peerID { return senderEndpoint }
        if id == receiverEndpoint.peerID { return receiverEndpoint }
        return nil
    }

    func remoteEndpoint(from id: String) -> Endpoint? {
        if id == senderEndpoint.peerID { return receiverEndpoint }
        if id == receiverEndpoint.peerID { return senderEndpoint }
        return nil
    }

    func setAdvertising(for peerID: String, active: Bool, info: [String: String]?) {
        if active {
            advertisingPeers[peerID] = info
            if let src = endpoint(for: peerID), let browser = remoteEndpoint(from: peerID), browsingPeers.contains(browser.peerID) {
                browser.continuation.yield(.didFindPeer(SyncPeer(
                    id: src.peerID,
                    displayName: src.localPeerDisplayName,
                    roleHint: info?["role"],
                    connectionState: .discovered
                )))
            }
        } else {
            advertisingPeers.removeValue(forKey: peerID)
        }
    }

    func setBrowsing(for peerID: String, active: Bool) {
        if active {
            browsingPeers.insert(peerID)
            for (advID, info) in advertisingPeers where advID != peerID {
                if let adv = endpoint(for: advID), let browser = endpoint(for: peerID) {
                    browser.continuation.yield(.didFindPeer(SyncPeer(
                        id: adv.peerID,
                        displayName: adv.localPeerDisplayName,
                        roleHint: info?["role"],
                        connectionState: .discovered
                    )))
                }
            }
        } else {
            browsingPeers.remove(peerID)
        }
    }

    func invite(from senderID: String, to receiverID: String, context: Data?) {
        guard let sender = endpoint(for: senderID),
              let receiver = endpoint(for: receiverID),
              advertisingPeers[receiverID] != nil else {
            endpoint(for: senderID)?.continuation.yield(.peerStateChanged(
                peerID: receiverID,
                peerDisplayName: remoteEndpoint(from: senderID)?.localPeerDisplayName ?? "iPad",
                state: .notConnected
            ))
            return
        }

        let invID = UUID()
        activeInvitations[invID] = (from: senderID, to: receiverID)
        receiver.continuation.yield(.didReceiveInvitation(
            invitationID: invID,
            peerID: sender.peerID,
            peerDisplayName: sender.localPeerDisplayName,
            context: context
        ))
    }

    func respond(invitationID: UUID, from responderID: String, accept: Bool) {
        guard let pair = activeInvitations.removeValue(forKey: invitationID),
              pair.to == responderID,
              let sender = endpoint(for: pair.from),
              let receiver = endpoint(for: pair.to) else {
            return
        }

        invitationResponses.append(accept)
        if accept {
            isConnected = true
            sender.continuation.yield(.peerStateChanged(
                peerID: receiver.peerID,
                peerDisplayName: receiver.localPeerDisplayName,
                state: .connected
            ))
            receiver.continuation.yield(.peerStateChanged(
                peerID: sender.peerID,
                peerDisplayName: sender.localPeerDisplayName,
                state: .connected
            ))
        } else {
            isConnected = false
            sender.continuation.yield(.peerStateChanged(
                peerID: receiver.peerID,
                peerDisplayName: receiver.localPeerDisplayName,
                state: .notConnected
            ))
        }
    }

    func routeReliableData(_ data: Data, from senderID: String, to targetID: String) throws {
        guard isConnected,
              let target = endpoint(for: targetID),
              let sender = endpoint(for: senderID) else {
            throw SyncError.disconnected(succeededCount: 0, failedCount: 0)
        }

        if let msg = try? SyncPayload.makeDecoder().decode(NearbyControlMessage.self, from: data) {
            switch msg {
            case .manifest(let payload):
                sentControlEvents.append("manifest")
                onSentManifest?(payload)
            case .ack(let ack):
                sentControlEvents.append("ack:\(ack.photoID.uuidString):\(ack.accepted)")
                if suppressAcks && senderID == receiverEndpoint.peerID {
                    return
                }
            }
        }

        target.continuation.yield(.didReceiveData(fromPeerID: sender.peerID, data: data))
    }

    func routeResource(
        at fileURL: URL,
        withName resourceName: String,
        from senderID: String,
        to targetID: String,
        onProgress: @escaping @MainActor (Double) -> Void
    ) async throws {
        guard isConnected,
              let target = endpoint(for: targetID),
              let sender = endpoint(for: senderID) else {
            throw SyncError.disconnected(succeededCount: 0, failedCount: 0)
        }

        sentControlEvents.append("resource:\(resourceName)")
        sentResourceNames.append(resourceName)
        let currentSendNumber = sentResourceNames.count

        onProgress(0.5)
        try await Task.sleep(nanoseconds: 10_000_000)

        if resourceTransferDelay > 0 {
            try await Task.sleep(nanoseconds: UInt64(resourceTransferDelay * 1_000_000_000))
        }

        if let disconnectAfter = disconnectAfterResourceSendCount,
           currentSendNumber >= disconnectAfter {
            simulateDisconnect()
            throw SyncError.disconnected(succeededCount: currentSendNumber - 1, failedCount: 1)
        }

        var data = try Data(contentsOf: fileURL)
        if corruptNextResourceCount > 0 {
            corruptNextResourceCount -= 1
            data.append(contentsOf: [0xFF, 0x00, 0xAA])
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("loopback-rx-\(UUID().uuidString)", isDirectory: false)
        try data.write(to: tempURL, options: [.atomic])

        onProgress(1.0)
        target.continuation.yield(.didStartReceivingResource(
            fromPeerID: sender.peerID,
            name: resourceName,
            fractionCompleted: 1.0
        ))
        target.continuation.yield(.didFinishReceivingResource(
            fromPeerID: sender.peerID,
            name: resourceName,
            stagedFileURL: tempURL,
            errorDescription: nil
        ))
        onResourceBeforeSenderCompletion?(resourceName)

        if senderCompletionDelayAfterDelivery > 0 {
            try await Task.sleep(nanoseconds: UInt64(senderCompletionDelayAfterDelivery * 1_000_000_000))
        }
    }

    func simulateDisconnect() {
        isConnected = false
        senderEndpoint.continuation.yield(.peerStateChanged(
            peerID: receiverEndpoint.peerID,
            peerDisplayName: receiverEndpoint.localPeerDisplayName,
            state: .notConnected
        ))
        receiverEndpoint.continuation.yield(.peerStateChanged(
            peerID: senderEndpoint.peerID,
            peerDisplayName: senderEndpoint.localPeerDisplayName,
            state: .notConnected
        ))
    }

    func disconnectPeer(_ peerID: String) {
        simulateDisconnect()
    }
}
