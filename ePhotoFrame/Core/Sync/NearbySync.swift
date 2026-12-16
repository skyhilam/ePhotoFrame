import Foundation
import MultipeerConnectivity
import Observation

/// 附近裝置連線點對點控制訊息（先傳 Manifest，再傳 Resource，最後逐張回傳 ACK）。
public enum NearbyControlMessage: Codable, Equatable, Sendable {
    case manifest(SyncPayload)
    case ack(NearbyPhotoAck)
}

/// 接收端驗證 SHA-256 並寫入相片庫後，逐張回傳給傳送端的確認訊息。
public struct NearbyPhotoAck: Codable, Equatable, Sendable {
    public let transferID: UUID
    public let photoID: UUID
    public let sha256: String
    public let accepted: Bool
    public let failureReason: String?

    public init(
        transferID: UUID,
        photoID: UUID,
        sha256: String,
        accepted: Bool,
        failureReason: String? = nil
    ) {
        self.transferID = transferID
        self.photoID = photoID
        self.sha256 = sha256.lowercased()
        self.accepted = accepted
        self.failureReason = failureReason
    }
}

public enum NearbyLinkPeerState: Equatable, Sendable {
    case notConnected
    case connecting
    case connected
}

public enum NearbyLinkEvent: Sendable {
    case didFindPeer(SyncPeer)
    case didLosePeer(peerID: String)
    case didReceiveInvitation(invitationID: UUID, peerID: String, peerDisplayName: String, context: Data?)
    case peerStateChanged(peerID: String, peerDisplayName: String, state: NearbyLinkPeerState)
    case didReceiveData(fromPeerID: String, data: Data)
    case didStartReceivingResource(fromPeerID: String, name: String, fractionCompleted: Double)
    case didFinishReceivingResource(fromPeerID: String, name: String, stagedFileURL: URL?, errorDescription: String?)
    case didFailToAdvertise(reason: String)
    case didFailToBrowse(reason: String)
}

/// 抽象化底層 MultipeerConnectivity 連線與資源傳送，方便測試注入迴路適配器。
@MainActor
public protocol NearbyLinkAdapting: AnyObject {
    var localPeerDisplayName: String { get }
    var serviceType: String { get }
    var encryptionPreference: MCEncryptionPreference { get }
    var events: AsyncStream<NearbyLinkEvent> { get }

    func startAdvertising(discoveryInfo: [String: String]?)
    func stopAdvertising()
    func startBrowsing()
    func stopBrowsing()
    func invitePeer(id: String, context: Data?, timeout: TimeInterval)
    func respondToInvitation(id: UUID, accept: Bool)
    func sendReliableData(_ data: Data, toPeerID peerID: String) throws
    func sendResource(
        at fileURL: URL,
        withName resourceName: String,
        toPeerID peerID: String,
        onProgress: @escaping @MainActor (Double) -> Void
    ) async throws
    func disconnect()
}

/// 使用 Apple `MultipeerConnectivity`（強制 `.required` TLS 加密、`epf-sync` Bonjour service）的實作。
@MainActor
public final class MultipeerNearbyLinkAdapter: NearbyLinkAdapting {
    public let localPeerDisplayName: String
    public let serviceType: String
    public let encryptionPreference: MCEncryptionPreference = .required
    public let events: AsyncStream<NearbyLinkEvent>

    public let mcSession: MCSession
    private let localPeerID: MCPeerID
    private let delegateProxy: MultipeerDelegateProxy
    private let activeSendRegistry = ActiveSendBoxRegistry()
    private var advertiser: MCNearbyServiceAdvertiser?
    private var browser: MCNearbyServiceBrowser?

    public init(
        displayName: String,
        serviceType: String = NearbySync.serviceType
    ) {
        let sanitizedName = Self.sanitizeMCPeerDisplayName(displayName)
        self.localPeerDisplayName = sanitizedName
        self.serviceType = serviceType

        let peerID = MCPeerID(displayName: sanitizedName)
        self.localPeerID = peerID
        // 強制點對點加密：.required
        self.mcSession = MCSession(
            peer: peerID,
            securityIdentity: nil,
            encryptionPreference: .required
        )

        let (stream, continuation) = AsyncStream<NearbyLinkEvent>.makeStream()
        self.events = stream
        self.delegateProxy = MultipeerDelegateProxy(continuation: continuation)
        self.mcSession.delegate = delegateProxy
    }

    deinit {
        activeSendRegistry.cancelAll(error: SyncError.disconnected(succeededCount: 0, failedCount: 0))
        delegateProxy.finish()
    }

    public func startAdvertising(discoveryInfo: [String: String]?) {
        stopAdvertising()
        let adv = MCNearbyServiceAdvertiser(
            peer: localPeerID,
            discoveryInfo: discoveryInfo,
            serviceType: serviceType
        )
        adv.delegate = delegateProxy
        adv.startAdvertisingPeer()
        advertiser = adv
    }

    public func stopAdvertising() {
        advertiser?.stopAdvertisingPeer()
        advertiser?.delegate = nil
        advertiser = nil
    }

    public func startBrowsing() {
        stopBrowsing()
        let brw = MCNearbyServiceBrowser(peer: localPeerID, serviceType: serviceType)
        brw.delegate = delegateProxy
        brw.startBrowsingForPeers()
        browser = brw
    }

    public func stopBrowsing() {
        browser?.stopBrowsingForPeers()
        browser?.delegate = nil
        browser = nil
    }

    public func invitePeer(id: String, context: Data?, timeout: TimeInterval) {
        guard let peer = delegateProxy.peer(forID: id) else { return }
        browser?.invitePeer(peer, to: mcSession, withContext: context, timeout: timeout)
    }

    public func respondToInvitation(id: UUID, accept: Bool) {
        guard let handler = delegateProxy.takeInvitationHandler(for: id) else { return }
        handler(accept, accept ? mcSession : nil)
    }

    public func sendReliableData(_ data: Data, toPeerID peerID: String) throws {
        guard let peer = delegateProxy.connectedPeer(forID: peerID, in: mcSession) else {
            throw SyncError.disconnected(succeededCount: 0, failedCount: 0)
        }
        try mcSession.send(data, toPeers: [peer], with: .reliable)
    }

    public func sendResource(
        at fileURL: URL,
        withName resourceName: String,
        toPeerID peerID: String,
        onProgress: @escaping @MainActor (Double) -> Void
    ) async throws {
        guard let peer = delegateProxy.connectedPeer(forID: peerID, in: mcSession) else {
            throw SyncError.disconnected(succeededCount: 0, failedCount: 0)
        }
        let session = mcSession
        try await performSendResource(onProgress: onProgress) { completionHandler in
            session.sendResource(
                at: fileURL,
                withName: resourceName,
                toPeer: peer,
                withCompletionHandler: completionHandler
            )
        }
    }

    func performSendResource(
        onProgress: @escaping @MainActor (Double) -> Void,
        startTransfer: (@escaping @Sendable (Error?) -> Void) -> Progress?
    ) async throws {
        let box = SendResourceStateBox()
        let sendID = activeSendRegistry.register(box)
        defer {
            activeSendRegistry.unregister(sendID)
        }

        let progressRelay = SendResourceProgressRelay(onProgress)
        let completionHandler = Self.makeSendResourceCompletionHandler(box: box)
        let progressHandler = Self.makeSendResourceProgressHandler(
            box: box,
            onProgress: progressRelay.makeHandler()
        )
        let cancellationHandler = Self.makeSendResourceCancellationHandler(box: box)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                box.setContinuation(continuation)
                guard !box.finished else { return }

                let progress = startTransfer(completionHandler)
                guard let progress else {
                    box.finish(error: SyncError.unavailable("無法啟動附近裝置資源傳送。"))
                    return
                }

                if box.beginTracking(progress: progress) {
                    let observation = Self.observeFractionCompleted(of: progress, handler: progressHandler)
                    box.attach(observation: observation)
                }
            }
        } onCancel: {
            cancellationHandler()
        }
    }

    nonisolated static func makeSendResourceCompletionHandler(
        box: SendResourceStateBox
    ) -> @Sendable (Error?) -> Void {
        { error in
            box.finish(error: error)
        }
    }

    nonisolated static func makeSendResourceProgressHandler(
        box: SendResourceStateBox,
        onProgress: @escaping @MainActor @Sendable (Double) -> Void
    ) -> @Sendable (Progress, NSKeyValueObservedChange<Double>) -> Void {
        { progress, _ in
            guard !box.finished else { return }
            let fraction = progress.fractionCompleted
            Task { @MainActor in
                guard !box.finished else { return }
                onProgress(fraction)
            }
        }
    }

    nonisolated static func makeSendResourceCancellationHandler(
        box: SendResourceStateBox
    ) -> @Sendable () -> Void {
        {
            box.cancel(error: CancellationError())
        }
    }

    nonisolated static func observeFractionCompleted(
        of progress: Progress,
        handler: @escaping @Sendable (Progress, NSKeyValueObservedChange<Double>) -> Void
    ) -> NSKeyValueObservation {
        progress.observe(\.fractionCompleted, options: [.new], changeHandler: handler)
    }

    public func disconnect() {
        stopAdvertising()
        stopBrowsing()
        activeSendRegistry.cancelAll(error: SyncError.disconnected(succeededCount: 0, failedCount: 0))
        mcSession.disconnect()
        delegateProxy.clearAllPeers()
    }

    /// `MCPeerID` displayName 不可為空，且 UTF-8 長度不得超過 63 bytes，否則會拋出 Obj-C 例外。
    public static func sanitizeMCPeerDisplayName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "ePhotoFrame" : trimmed
        var result = ""
        for ch in base {
            let candidate = result + String(ch)
            if candidate.utf8.count > 63 {
                break
            }
            result = candidate
        }
        return result.isEmpty ? "ePhotoFrame" : result
    }
}

final class SendResourceStateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var observation: NSKeyValueObservation?
    private var progress: Progress?
    private var isFinished = false
    private var wasCancelled = false
    private var pendingResult: Result<Void, Error>?

    init(continuation: CheckedContinuation<Void, Error>? = nil) {
        self.continuation = continuation
    }

    var finished: Bool {
        lock.withLock { isFinished }
    }

    func setContinuation(_ continuation: CheckedContinuation<Void, Error>) {
        let earlyResult: Result<Void, Error>? = lock.withLock {
            if let pendingResult {
                self.pendingResult = nil
                return pendingResult
            }
            if isFinished {
                return .failure(CancellationError())
            }
            self.continuation = continuation
            return nil
        }
        if let earlyResult {
            continuation.resume(with: earlyResult)
        }
    }

    func beginTracking(progress: Progress) -> Bool {
        enum Decision {
            case track
            case alreadyFinished
            case cancelledBeforeTracking
        }
        let decision = lock.withLock { () -> Decision in
            if isFinished {
                return wasCancelled ? .cancelledBeforeTracking : .alreadyFinished
            }
            self.progress = progress
            return .track
        }
        switch decision {
        case .track:
            return true
        case .alreadyFinished:
            return false
        case .cancelledBeforeTracking:
            progress.cancel()
            return false
        }
    }

    func attach(observation: NSKeyValueObservation) {
        let shouldInvalidate = lock.withLock { () -> Bool in
            if isFinished {
                return true
            }
            self.observation = observation
            return false
        }
        if shouldInvalidate {
            observation.invalidate()
        }
    }

    func finish(error: Error?) {
        let result: Result<Void, Error> = error.map { .failure($0) } ?? .success(())
        let cleanup = lock.withLock { () -> (CheckedContinuation<Void, Error>?, NSKeyValueObservation?) in
            guard !isFinished else { return (nil, nil) }
            isFinished = true
            let cont = continuation
            continuation = nil
            if cont == nil {
                pendingResult = result
            }
            let obs = observation
            observation = nil
            progress = nil
            return (cont, obs)
        }
        cleanup.1?.invalidate()
        cleanup.0?.resume(with: result)
    }

    func cancel(error: Error = CancellationError()) {
        let cleanup = lock.withLock { () -> (CheckedContinuation<Void, Error>?, NSKeyValueObservation?, Progress?) in
            guard !isFinished else { return (nil, nil, nil) }
            isFinished = true
            wasCancelled = true
            let cont = continuation
            continuation = nil
            if cont == nil {
                pendingResult = .failure(error)
            }
            let obs = observation
            observation = nil
            let prog = progress
            progress = nil
            return (cont, obs, prog)
        }
        cleanup.1?.invalidate()
        cleanup.2?.cancel()
        cleanup.0?.resume(throwing: error)
    }
}

private final class SendResourceProgressRelay: @unchecked Sendable {
    private let onProgress: @MainActor (Double) -> Void

    @MainActor
    init(_ onProgress: @escaping @MainActor (Double) -> Void) {
        self.onProgress = onProgress
    }

    nonisolated func makeHandler() -> @MainActor @Sendable (Double) -> Void {
        { @MainActor @Sendable fraction in
            self.onProgress(fraction)
        }
    }
}

private final class ActiveSendBoxRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var boxes: [UUID: SendResourceStateBox] = [:]

    func register(_ box: SendResourceStateBox) -> UUID {
        let id = UUID()
        lock.withLock {
            boxes[id] = box
        }
        return id
    }

    func unregister(_ id: UUID) {
        lock.withLock {
            _ = boxes.removeValue(forKey: id)
        }
    }

    func cancelAll(error: Error) {
        let pending = lock.withLock { () -> [SendResourceStateBox] in
            let values = Array(boxes.values)
            boxes.removeAll()
            return values
        }
        for box in pending {
            box.cancel(error: error)
        }
    }
}

private final class MultipeerDelegateProxy: NSObject,
    MCSessionDelegate,
    MCNearbyServiceAdvertiserDelegate,
    MCNearbyServiceBrowserDelegate,
    @unchecked Sendable
{
    private let lock = NSLock()
    private let continuation: AsyncStream<NearbyLinkEvent>.Continuation
    private var peerIDToToken: [MCPeerID: String] = [:]
    private var tokenToPeerID: [String: MCPeerID] = [:]
    private var invitationHandlers: [UUID: (Bool, MCSession?) -> Void] = [:]

    init(continuation: AsyncStream<NearbyLinkEvent>.Continuation) {
        self.continuation = continuation
    }

    func finish() {
        let handlers = lock.withLock { () -> [(Bool, MCSession?) -> Void] in
            let values = Array(invitationHandlers.values)
            invitationHandlers.removeAll()
            return values
        }
        for handler in handlers {
            handler(false, nil)
        }
        continuation.finish()
    }

    func peer(forID id: String) -> MCPeerID? {
        lock.withLock { tokenToPeerID[id] }
    }

    func connectedPeer(forID id: String, in session: MCSession) -> MCPeerID? {
        if let mapped = peer(forID: id), session.connectedPeers.contains(mapped) {
            return mapped
        }
        return session.connectedPeers.first { token(for: $0) == id }
    }

    func takeInvitationHandler(for id: UUID) -> ((Bool, MCSession?) -> Void)? {
        lock.withLock { invitationHandlers.removeValue(forKey: id) }
    }

    func clearAllPeers() {
        let handlers = lock.withLock { () -> [(Bool, MCSession?) -> Void] in
            peerIDToToken.removeAll()
            tokenToPeerID.removeAll()
            let pending = Array(invitationHandlers.values)
            invitationHandlers.removeAll()
            return pending
        }
        for handler in handlers {
            handler(false, nil)
        }
    }

    private func token(for peerID: MCPeerID) -> String {
        lock.withLock {
            if let existing = peerIDToToken[peerID] {
                return existing
            }
            let newToken = "\(peerID.displayName)#\(UUID().uuidString.prefix(8))"
            peerIDToToken[peerID] = newToken
            tokenToPeerID[newToken] = peerID
            return newToken
        }
    }

    // MARK: - MCSessionDelegate

    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        let id = token(for: peerID)
        let mapped: NearbyLinkPeerState
        switch state {
        case .notConnected:
            mapped = .notConnected
        case .connecting:
            mapped = .connecting
        case .connected:
            mapped = .connected
        @unknown default:
            mapped = .notConnected
        }
        continuation.yield(.peerStateChanged(peerID: id, peerDisplayName: peerID.displayName, state: mapped))
    }

    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        let id = token(for: peerID)
        continuation.yield(.didReceiveData(fromPeerID: id, data: data))
    }

    func session(
        _ session: MCSession,
        didReceive stream: InputStream,
        withName streamName: String,
        fromPeer peerID: MCPeerID
    ) {
        stream.close()
    }

    func session(
        _ session: MCSession,
        didStartReceivingResourceWithName resourceName: String,
        fromPeer peerID: MCPeerID,
        with progress: Progress
    ) {
        let id = token(for: peerID)
        continuation.yield(.didStartReceivingResource(
            fromPeerID: id,
            name: resourceName,
            fractionCompleted: progress.fractionCompleted
        ))
    }

    func session(
        _ session: MCSession,
        didFinishReceivingResourceWithName resourceName: String,
        fromPeer peerID: MCPeerID,
        at localURL: URL?,
        withError error: (any Error)?
    ) {
        let id = token(for: peerID)
        if let error {
            continuation.yield(.didFinishReceivingResource(
                fromPeerID: id,
                name: resourceName,
                stagedFileURL: nil,
                errorDescription: error.localizedDescription
            ))
            return
        }

        // 必須喺 delegate 返回前即時複製／搬移暫存檔，否則系統會立即刪除 localURL。
        var stagedURL: URL?
        var copyErrorDescription: String?
        if let localURL {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("epf-nearby-\(UUID().uuidString)", isDirectory: false)
            do {
                try FileManager.default.copyItem(at: localURL, to: tempURL)
                stagedURL = tempURL
            } catch {
                copyErrorDescription = error.localizedDescription
            }
        } else {
            copyErrorDescription = "未收到本機資源檔案路徑。"
        }

        continuation.yield(.didFinishReceivingResource(
            fromPeerID: id,
            name: resourceName,
            stagedFileURL: stagedURL,
            errorDescription: copyErrorDescription
        ))
    }

    func session(
        _ session: MCSession,
        didReceiveCertificate certificate: [Any]?,
        fromPeer peerID: MCPeerID,
        certificateHandler: @escaping (Bool) -> Void
    ) {
        certificateHandler(true)
    }

    // MARK: - MCNearbyServiceAdvertiserDelegate

    func advertiser(
        _ advertiser: MCNearbyServiceAdvertiser,
        didReceiveInvitationFromPeer peerID: MCPeerID,
        withContext context: Data?,
        invitationHandler: @escaping (Bool, MCSession?) -> Void
    ) {
        let peerToken = token(for: peerID)
        let invitationID = UUID()
        lock.withLock {
            invitationHandlers[invitationID] = invitationHandler
        }
        continuation.yield(.didReceiveInvitation(
            invitationID: invitationID,
            peerID: peerToken,
            peerDisplayName: peerID.displayName,
            context: context
        ))
    }

    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: any Error) {
        continuation.yield(.didFailToAdvertise(reason: error.localizedDescription))
    }

    // MARK: - MCNearbyServiceBrowserDelegate

    func browser(
        _ browser: MCNearbyServiceBrowser,
        foundPeer peerID: MCPeerID,
        withDiscoveryInfo info: [String: String]?
    ) {
        let id = token(for: peerID)
        let peer = SyncPeer(
            id: id,
            displayName: peerID.displayName,
            roleHint: info?["role"],
            connectionState: .discovered
        )
        continuation.yield(.didFindPeer(peer))
    }

    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        let id = token(for: peerID)
        continuation.yield(.didLosePeer(peerID: id))
    }

    func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: any Error) {
        continuation.yield(.didFailToBrowse(reason: error.localizedDescription))
    }
}

/// 透過 `MultipeerConnectivity` (`serviceType: "epf-sync"`, `encryptionPreference: .required`) 進行附近裝置加密點對點同步。
@MainActor
@Observable
public final class NearbySync: PhotoSyncTransport {
    public static let serviceType = "epf-sync"
    public static let requiredEncryptionPreference: MCEncryptionPreference = .required
    public static let defaultInvitationTimeout: TimeInterval = 60.0
    public static let defaultAckTimeout: TimeInterval = 15.0

    public let kind: SyncTransportKind = .nearby
    public let encryptionPreference: MCEncryptionPreference
    public private(set) var availability: SyncAvailability = .available
    public private(set) var discoveredPeers: [SyncPeer] = []
    public private(set) var pendingInvitations: [PendingNearbyInvitation] = []
    public private(set) var isAdvertising: Bool = false
    public private(set) var isBrowsing: Bool = false

    public var pendingInvitation: PendingNearbyInvitation? {
        pendingInvitations.first
    }

    public var onEvent: (@MainActor (SyncTransportEvent) -> Void)?
    public var onReceivePhoto: (@MainActor (SyncReceivedPhoto) -> SyncImportOutcome)?

    private final class CancelBox: @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<Void, Never>?

        func replace(with newTask: Task<Void, Never>?) {
            let old = lock.withLock { () -> Task<Void, Never>? in
                let prev = task
                task = newTask
                return prev
            }
            old?.cancel()
        }

        func cancelAll() {
            replace(with: nil)
        }
    }

    private struct AckKey: Hashable {
        let transferID: UUID
        let photoID: UUID
    }

    private struct EarlyAck {
        let fromPeerID: String
        let ack: NearbyPhotoAck
    }

    private struct BufferedResource {
        let fromPeerID: String
        let name: String
        let stagedFileURL: URL
        let receivedAt: Date
    }

    private let linkAdapter: any NearbyLinkAdapting
    private let invitationTimeout: TimeInterval
    private let ackTimeout: TimeInterval
    private let eventTaskBox = CancelBox()

    private var connectedPeerIDs: Set<String> = []
    private var invitationTimeoutTasks: [UUID: Task<Void, Never>] = [:]
    private var connectionWaiters: [String: CheckedContinuation<Bool, Never>] = [:]
    private var ackWaiters: [AckKey: CheckedContinuation<NearbyPhotoAck?, Never>] = [:]
    private var ackTimeouts: [AckKey: Task<Void, Never>] = [:]
    private var ackPeerBindings: [AckKey: String] = [:]
    private var expectedAckKeys: Set<AckKey> = []
    private var earlyAcks: [AckKey: EarlyAck] = [:]
    private var receivedManifests: [UUID: SyncPayload] = [:]
    private var bufferedResources: [UUID: [BufferedResource]] = [:]

    public convenience init(
        displayName: String? = nil,
        invitationTimeout: TimeInterval = NearbySync.defaultInvitationTimeout,
        ackTimeout: TimeInterval = NearbySync.defaultAckTimeout
    ) {
        let resolvedName = displayName ?? "ePhotoFrame"
        let adapter = MultipeerNearbyLinkAdapter(displayName: resolvedName, serviceType: Self.serviceType)
        self.init(
            linkAdapter: adapter,
            invitationTimeout: invitationTimeout,
            ackTimeout: ackTimeout
        )
    }

    public init(
        linkAdapter: any NearbyLinkAdapting,
        invitationTimeout: TimeInterval = NearbySync.defaultInvitationTimeout,
        ackTimeout: TimeInterval = NearbySync.defaultAckTimeout
    ) {
        self.linkAdapter = linkAdapter
        self.encryptionPreference = linkAdapter.encryptionPreference
        self.invitationTimeout = max(0.05, invitationTimeout)
        self.ackTimeout = max(0.05, ackTimeout)

        if linkAdapter.encryptionPreference != .required {
            self.availability = .unavailable(reason: "附近裝置同步必須啟用 .required 點對點加密。")
        } else {
            self.availability = .available
        }

        startEventLoop()
    }

    deinit {
        eventTaskBox.cancelAll()
    }

    public func checkAvailability() async -> SyncAvailability {
        guard linkAdapter.encryptionPreference == .required else {
            let state = SyncAvailability.unavailable(reason: "附近裝置同步必須啟用 .required 加密。")
            updateAvailability(state)
            return state
        }
        guard linkAdapter.serviceType == Self.serviceType else {
            let state = SyncAvailability.unavailable(reason: "Bonjour serviceType 與 Info.plist 設定不一致。")
            updateAvailability(state)
            return state
        }
        return availability
    }

    public func startListening() async {
        startAdvertising()
    }

    public func stopListening() {
        stopAdvertising()
        stopBrowsing()
    }

    /// 相框端開始廣播，等待傳送端搜尋並發起邀請。
    public func startAdvertising(discoveryInfo: [String: String]? = ["role": "frame"]) {
        guard linkAdapter.encryptionPreference == .required else { return }
        linkAdapter.startAdvertising(discoveryInfo: discoveryInfo)
        isAdvertising = true
        updateAvailability(.available)
    }

    public func stopAdvertising() {
        linkAdapter.stopAdvertising()
        isAdvertising = false
    }

    /// 傳送端開始搜尋附近相框裝置，須由用戶明確揀選目標。
    public func startBrowsing() {
        guard linkAdapter.encryptionPreference == .required else { return }
        linkAdapter.startBrowsing()
        isBrowsing = true
        updateAvailability(.available)
    }

    public func stopBrowsing() {
        linkAdapter.stopBrowsing()
        isBrowsing = false
    }

    /// 接收端於 UI 明確接受邀請。
    public func acceptInvitation(id: UUID) {
        guard let index = pendingInvitations.firstIndex(where: { $0.id == id }) else { return }
        pendingInvitations.remove(at: index)
        invitationTimeoutTasks.removeValue(forKey: id)?.cancel()
        linkAdapter.respondToInvitation(id: id, accept: true)
        onEvent?(.pendingInvitationsUpdated(pendingInvitations))
    }

    /// 接收端於 UI 明確拒絕邀請；拒絕後絕不會建立連線或傳送任何資料。
    public func rejectInvitation(id: UUID) {
        guard let index = pendingInvitations.firstIndex(where: { $0.id == id }) else { return }
        pendingInvitations.remove(at: index)
        invitationTimeoutTasks.removeValue(forKey: id)?.cancel()
        linkAdapter.respondToInvitation(id: id, accept: false)
        onEvent?(.pendingInvitationsUpdated(pendingInvitations))
    }

    public func disconnect() {
        for (_, task) in invitationTimeoutTasks {
            task.cancel()
        }
        invitationTimeoutTasks.removeAll()
        pendingInvitations.removeAll()
        connectedPeerIDs.removeAll()
        for (peerID, waiter) in connectionWaiters {
            connectionWaiters.removeValue(forKey: peerID)
            waiter.resume(returning: false)
        }
        failAllAckWaiters()
        linkAdapter.disconnect()
        isAdvertising = false
        isBrowsing = false
        for idx in discoveredPeers.indices {
            discoveredPeers[idx].connectionState = .disconnected
        }
        onEvent?(.peersUpdated(discoveredPeers))
        onEvent?(.pendingInvitationsUpdated(pendingInvitations))
    }

    public func send(batch: SyncTransferBatch, to destination: SyncDestination?) async -> SyncTransportSendOutcome {
        guard linkAdapter.encryptionPreference == .required else {
            return .unavailable(reason: "附近裝置加密設定必須為 .required。")
        }

        guard case .nearbyPeer(let targetPeer) = destination else {
            return .failed(
                reason: SyncError.peerNotSelected.localizedDescription,
                failures: makeFailures(for: batch.stagedPhotos, reason: SyncError.peerNotSelected.localizedDescription),
                succeededPhotoIDs: []
            )
        }

        let allItems = batch.stagedPhotos
        guard !allItems.isEmpty else {
            return .failed(reason: SyncError.noPhotosToSend.localizedDescription, failures: [], succeededPhotoIDs: [])
        }

        // 若尚未連線，發起邀請並等候接收端明確確認（60 秒逾時）。
        if !connectedPeerIDs.contains(targetPeer.id) {
            let connected = await connectToPeer(targetPeer)
            if !connected {
                let reason = "對方未接受連線邀請或邀請已逾時（\(Int(invitationTimeout)) 秒），未傳送任何相片。"
                return .failed(
                    reason: reason,
                    failures: makeFailures(for: allItems, reason: reason),
                    succeededPhotoIDs: []
                )
            }
        }

        onEvent?(.progress(SyncProgress(
            completedItems: 0,
            totalItems: allItems.count,
            currentPhotoID: allItems.first?.item.photoID,
            currentFilename: allItems.first?.item.filename
        )))

        // 步驟 1：先傳送 Manifest JSON。
        do {
            let manifestData = try SyncPayload.makeEncoder().encode(NearbyControlMessage.manifest(batch.payload))
            try linkAdapter.sendReliableData(manifestData, toPeerID: targetPeer.id)
        } catch {
            let reason = "傳送 Manifest 失敗：\(error.localizedDescription)"
            return .failed(
                reason: reason,
                failures: makeFailures(for: allItems, reason: reason),
                succeededPhotoIDs: []
            )
        }

        // 步驟 2：逐張用 sendResource 傳送並等待對方 SHA-256 驗證後回傳之 ACK。
        var succeededPhotoIDs: [UUID] = []
        var failures: [SyncFailedItem] = []

        for (index, staged) in allItems.enumerated() {
            if Task.isCancelled {
                let remaining = Array(allItems[index...])
                failures.append(contentsOf: makeFailures(for: remaining, reason: "已取消傳送。"))
                break
            }

            guard connectedPeerIDs.contains(targetPeer.id) else {
                let remaining = Array(allItems[index...])
                failures.append(contentsOf: makeFailures(
                    for: remaining,
                    reason: "與「\(targetPeer.displayName)」的連線已中斷，未收到確認（ACK）。"
                ))
                break
            }

            onEvent?(.progress(SyncProgress(
                completedItems: index,
                totalItems: allItems.count,
                currentPhotoID: staged.item.photoID,
                currentFilename: staged.item.filename
            )))

            let ackKey = AckKey(transferID: batch.payload.transferID, photoID: staged.item.photoID)
            let resourceName = Self.makeResourceName(
                transferID: batch.payload.transferID,
                photoID: staged.item.photoID,
                filename: staged.item.filename
            )

            // 預先登記 key，ACK 逾時由 sendResource 完成之後先開始計。
            let ackResult = await sendSingleResourceAndAwaitAck(
                staged: staged,
                resourceName: resourceName,
                targetPeer: targetPeer,
                ackKey: ackKey,
                itemIndex: index,
                totalCount: allItems.count
            )

            switch ackResult {
            case .confirmed:
                succeededPhotoIDs.append(staged.item.photoID)
                onEvent?(.progress(SyncProgress(
                    completedItems: index + 1,
                    totalItems: allItems.count,
                    currentPhotoID: staged.item.photoID,
                    currentFilename: staged.item.filename
                )))
            case .failed(let reason, let connectionLost):
                failures.append(SyncFailedItem(
                    photoID: staged.item.photoID,
                    filename: staged.item.filename,
                    reason: reason
                ))
                if connectionLost || !connectedPeerIDs.contains(targetPeer.id) {
                    let nextIndex = index + 1
                    if nextIndex < allItems.count {
                        let remaining = Array(allItems[nextIndex...])
                        failures.append(contentsOf: makeFailures(
                            for: remaining,
                            reason: "連線中途斷開，尚未傳送。"
                        ))
                    }
                    return .failed(
                        reason: makeFailureSummary(
                            peerName: targetPeer.displayName,
                            succeededCount: succeededPhotoIDs.count,
                            failures: failures
                        ),
                        failures: failures,
                        succeededPhotoIDs: succeededPhotoIDs
                    )
                }
            }
        }

        if failures.isEmpty && succeededPhotoIDs.count == allItems.count {
            return .confirmedByPeer(
                peerName: targetPeer.displayName,
                photoCount: succeededPhotoIDs.count,
                confirmedAt: Date()
            )
        }

        return .failed(
            reason: makeFailureSummary(
                peerName: targetPeer.displayName,
                succeededCount: succeededPhotoIDs.count,
                failures: failures
            ),
            failures: failures,
            succeededPhotoIDs: succeededPhotoIDs
        )
    }

    // MARK: - Private Send Helpers

    private enum SinglePhotoSendResult {
        case confirmed
        case failed(reason: String, connectionLost: Bool)
    }

    private func connectToPeer(_ peer: SyncPeer) async -> Bool {
        if connectedPeerIDs.contains(peer.id) {
            return true
        }
        updatePeerState(peerID: peer.id, displayName: peer.displayName, state: .connecting)

        return await withCheckedContinuation { continuation in
            if let existing = connectionWaiters.removeValue(forKey: peer.id) {
                existing.resume(returning: false)
            }
            connectionWaiters[peer.id] = continuation
            linkAdapter.invitePeer(id: peer.id, context: nil, timeout: invitationTimeout)

            let timeoutDuration = invitationTimeout + 0.5
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutDuration * 1_000_000_000))
                guard let self else { return }
                if let waiter = self.connectionWaiters.removeValue(forKey: peer.id) {
                    waiter.resume(returning: self.connectedPeerIDs.contains(peer.id))
                }
            }
        }
    }

    private func sendSingleResourceAndAwaitAck(
        staged: SyncStagedPhoto,
        resourceName: String,
        targetPeer: SyncPeer,
        ackKey: AckKey,
        itemIndex: Int,
        totalCount: Int
    ) async -> SinglePhotoSendResult {
        // 預先登記預期 ACK 鍵，以免接收端極快回覆時遺漏；此階段尚未開始計算 ACK 逾時。
        expectedAckKeys.insert(ackKey)
        ackPeerBindings[ackKey] = targetPeer.id

        do {
            try await linkAdapter.sendResource(
                at: staged.fileURL,
                withName: resourceName,
                toPeerID: targetPeer.id
            ) { [weak self] itemFraction in
                guard let self else { return }
                let overall = (Double(itemIndex) + itemFraction) / Double(max(1, totalCount))
                self.onEvent?(.progress(SyncProgress(
                    completedItems: itemIndex,
                    totalItems: totalCount,
                    currentPhotoID: staged.item.photoID,
                    currentFilename: staged.item.filename,
                    fractionCompleted: overall
                )))
            }
        } catch {
            expectedAckKeys.remove(ackKey)
            earlyAcks.removeValue(forKey: ackKey)
            cancelAckWaiter(for: ackKey)
            let lost = !connectedPeerIDs.contains(targetPeer.id)
            return .failed(
                reason: lost ? "傳送期間裝置斷線：\(error.localizedDescription)" : "傳送檔案失敗：\(error.localizedDescription)",
                connectionLost: lost
            )
        }

        // 檔案傳輸完成後，才開始等候 ACK 並計算 ackTimeout。
        let ack = await awaitAck(for: ackKey, peerID: targetPeer.id)
        guard let ack else {
            let lost = !connectedPeerIDs.contains(targetPeer.id)
            return .failed(
                reason: lost ? "裝置連線中斷，未收到對方確認（ACK）。" : "未收到對方接收確認（ACK）。",
                connectionLost: lost
            )
        }

        guard ack.accepted else {
            return .failed(
                reason: ack.failureReason ?? "對方驗證失敗或拒絕匯入。",
                connectionLost: false
            )
        }

        let expectedSHA = staged.item.sha256.lowercased()
        guard ack.sha256.lowercased() == expectedSHA else {
            return .failed(
                reason: "對方回傳的 ACK SHA-256 與原傳送檔不一致。",
                connectionLost: false
            )
        }

        onEvent?(.photoConfirmed(
            transferID: ackKey.transferID,
            photoID: ackKey.photoID,
            sha256: expectedSHA
        ))
        return .confirmed
    }

    private func awaitAck(for key: AckKey, peerID: String) async -> NearbyPhotoAck? {
        if let early = earlyAcks.removeValue(forKey: key) {
            expectedAckKeys.remove(key)
            ackPeerBindings.removeValue(forKey: key)
            guard early.fromPeerID == peerID else {
                return nil
            }
            return early.ack
        }

        guard connectedPeerIDs.contains(peerID) else {
            expectedAckKeys.remove(key)
            ackPeerBindings.removeValue(forKey: key)
            return nil
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let existing = ackWaiters.removeValue(forKey: key) {
                    existing.resume(returning: nil)
                }
                if Task.isCancelled {
                    expectedAckKeys.remove(key)
                    ackPeerBindings.removeValue(forKey: key)
                    continuation.resume(returning: nil)
                    return
                }
                expectedAckKeys.insert(key)
                ackWaiters[key] = continuation
                ackPeerBindings[key] = peerID

                let timeoutTask = Task { @MainActor [weak self] in
                    let timeoutSeconds = self?.ackTimeout ?? NearbySync.defaultAckTimeout
                    try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                    guard !Task.isCancelled, let self else { return }
                    self.resolveAckWaiter(for: key, ack: nil)
                }
                ackTimeouts[key]?.cancel()
                ackTimeouts[key] = timeoutTask
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelAckWaiter(for: key)
            }
        }
    }

    private func resolveAckWaiter(for key: AckKey, ack: NearbyPhotoAck?) {
        ackTimeouts.removeValue(forKey: key)?.cancel()
        ackPeerBindings.removeValue(forKey: key)
        expectedAckKeys.remove(key)
        if let waiter = ackWaiters.removeValue(forKey: key) {
            waiter.resume(returning: ack)
        }
    }

    private func cancelAckWaiter(for key: AckKey) {
        resolveAckWaiter(for: key, ack: nil)
    }

    private func failAckWaiters(forPeerID peerID: String) {
        let keys = ackPeerBindings.filter { $0.value == peerID }.map(\.key)
        for key in keys {
            earlyAcks.removeValue(forKey: key)
            resolveAckWaiter(for: key, ack: nil)
        }
    }

    private func failAllAckWaiters() {
        let keys = Set(ackWaiters.keys)
            .union(ackPeerBindings.keys)
            .union(expectedAckKeys)
            .union(earlyAcks.keys)
        for key in keys {
            resolveAckWaiter(for: key, ack: nil)
        }
        expectedAckKeys.removeAll()
        earlyAcks.removeAll()
        ackPeerBindings.removeAll()
    }

    // MARK: - Event Handling

    private func startEventLoop() {
        let stream = linkAdapter.events
        let task = Task { @MainActor [weak self] in
            for await event in stream {
                guard !Task.isCancelled, let self else { break }
                self.handleLinkEvent(event)
            }
        }
        eventTaskBox.replace(with: task)
    }

    private func handleLinkEvent(_ event: NearbyLinkEvent) {
        switch event {
        case .didFindPeer(let peer):
            if let idx = discoveredPeers.firstIndex(where: { $0.id == peer.id }) {
                var updated = peer
                updated.connectionState = connectedPeerIDs.contains(peer.id) ? .connected : discoveredPeers[idx].connectionState
                discoveredPeers[idx] = updated
            } else {
                discoveredPeers.append(peer)
            }
            onEvent?(.peersUpdated(discoveredPeers))

        case .didLosePeer(let peerID):
            if !connectedPeerIDs.contains(peerID) {
                discoveredPeers.removeAll { $0.id == peerID }
                onEvent?(.peersUpdated(discoveredPeers))
            }

        case .didReceiveInvitation(let invitationID, let peerID, let peerDisplayName, _):
            let now = Date()
            let invitation = PendingNearbyInvitation(
                id: invitationID,
                peerID: peerID,
                peerDisplayName: peerDisplayName,
                receivedAt: now,
                expiresAt: now.addingTimeInterval(invitationTimeout)
            )
            pendingInvitations.append(invitation)
            scheduleInvitationTimeout(for: invitationID)
            onEvent?(.pendingInvitationsUpdated(pendingInvitations))

        case .peerStateChanged(let peerID, let displayName, let state):
            switch state {
            case .connected:
                connectedPeerIDs.insert(peerID)
                updatePeerState(peerID: peerID, displayName: displayName, state: .connected)
                if let waiter = connectionWaiters.removeValue(forKey: peerID) {
                    waiter.resume(returning: true)
                }
            case .connecting:
                updatePeerState(peerID: peerID, displayName: displayName, state: .connecting)
            case .notConnected:
                connectedPeerIDs.remove(peerID)
                updatePeerState(peerID: peerID, displayName: displayName, state: .disconnected)
                if let waiter = connectionWaiters.removeValue(forKey: peerID) {
                    waiter.resume(returning: false)
                }
                failAckWaiters(forPeerID: peerID)
            }

        case .didReceiveData(let fromPeerID, let data):
            handleIncomingControlData(data, fromPeerID: fromPeerID)

        case .didStartReceivingResource(let fromPeerID, let name, let fractionCompleted):
            if let parsed = Self.parseResourceName(name) {
                onEvent?(.progress(SyncProgress(
                    completedItems: 0,
                    totalItems: receivedManifests[parsed.transferID]?.items.count ?? 1,
                    currentPhotoID: parsed.photoID,
                    currentFilename: parsed.filename,
                    fractionCompleted: fractionCompleted
                )))
            } else {
                _ = fromPeerID
            }

        case .didFinishReceivingResource(let fromPeerID, let name, let stagedFileURL, let errorDescription):
            handleFinishedResource(
                fromPeerID: fromPeerID,
                name: name,
                stagedFileURL: stagedFileURL,
                errorDescription: errorDescription
            )

        case .didFailToAdvertise(let reason):
            isAdvertising = false
            updateAvailability(.unavailable(reason: "無法廣播相框裝置（請檢查區域網絡權限）：\(reason)"))

        case .didFailToBrowse(let reason):
            isBrowsing = false
            updateAvailability(.unavailable(reason: "無法搜尋附近裝置（請檢查區域網絡權限）：\(reason)"))
        }
    }

    private func scheduleInvitationTimeout(for invitationID: UUID) {
        let timeoutNs = UInt64(invitationTimeout * 1_000_000_000)
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNs)
            guard !Task.isCancelled, let self else { return }
            if let index = self.pendingInvitations.firstIndex(where: { $0.id == invitationID }) {
                self.pendingInvitations.remove(at: index)
                self.invitationTimeoutTasks.removeValue(forKey: invitationID)
                self.linkAdapter.respondToInvitation(id: invitationID, accept: false)
                self.onEvent?(.pendingInvitationsUpdated(self.pendingInvitations))
            }
        }
        invitationTimeoutTasks[invitationID]?.cancel()
        invitationTimeoutTasks[invitationID] = task
    }

    private func handleIncomingControlData(_ data: Data, fromPeerID: String) {
        guard let message = try? SyncPayload.makeDecoder().decode(NearbyControlMessage.self, from: data) else {
            onEvent?(.receiveError("收到無法解析的附近裝置控制訊息。"))
            return
        }

        switch message {
        case .manifest(let payload):
            receivedManifests[payload.transferID] = payload
            if let pending = bufferedResources.removeValue(forKey: payload.transferID) {
                for entry in pending {
                    processVerifiedResource(
                        payload: payload,
                        fromPeerID: entry.fromPeerID,
                        name: entry.name,
                        stagedFileURL: entry.stagedFileURL
                    )
                }
            }

        case .ack(let ack):
            let key = AckKey(transferID: ack.transferID, photoID: ack.photoID)
            guard let expectedPeerID = ackPeerBindings[key], expectedPeerID == fromPeerID else {
                return
            }
            if ackWaiters[key] != nil {
                resolveAckWaiter(for: key, ack: ack)
            } else if expectedAckKeys.contains(key) {
                earlyAcks[key] = EarlyAck(fromPeerID: fromPeerID, ack: ack)
            }
        }
    }

    private func handleFinishedResource(
        fromPeerID: String,
        name: String,
        stagedFileURL: URL?,
        errorDescription: String?
    ) {
        guard let parsed = Self.parseResourceName(name) else {
            if let stagedFileURL {
                try? FileManager.default.removeItem(at: stagedFileURL)
            }
            onEvent?(.receiveError("收到格式無效的相片資源名稱（\(name)）。"))
            return
        }

        if let errorDescription {
            if let stagedFileURL {
                try? FileManager.default.removeItem(at: stagedFileURL)
            }
            sendAck(
                NearbyPhotoAck(
                    transferID: parsed.transferID,
                    photoID: parsed.photoID,
                    sha256: "",
                    accepted: false,
                    failureReason: errorDescription
                ),
                toPeerID: fromPeerID
            )
            onEvent?(.receiveError("接收相片「\(parsed.filename)」失敗：\(errorDescription)"))
            return
        }

        guard let stagedFileURL else {
            sendAck(
                NearbyPhotoAck(
                    transferID: parsed.transferID,
                    photoID: parsed.photoID,
                    sha256: "",
                    accepted: false,
                    failureReason: "找不到接收到的暫存檔案。"
                ),
                toPeerID: fromPeerID
            )
            return
        }

        if let payload = receivedManifests[parsed.transferID] {
            processVerifiedResource(
                payload: payload,
                fromPeerID: fromPeerID,
                name: name,
                stagedFileURL: stagedFileURL
            )
        } else {
            // 若 Resource 先於 Manifest 到達，短暫緩衝等待 Manifest。
            var list = bufferedResources[parsed.transferID] ?? []
            list.append(BufferedResource(
                fromPeerID: fromPeerID,
                name: name,
                stagedFileURL: stagedFileURL,
                receivedAt: Date()
            ))
            bufferedResources[parsed.transferID] = list
        }
    }

    private func processVerifiedResource(
        payload: SyncPayload,
        fromPeerID: String,
        name: String,
        stagedFileURL: URL
    ) {
        defer {
            try? FileManager.default.removeItem(at: stagedFileURL)
        }

        guard let parsed = Self.parseResourceName(name),
              let item = payload.items.first(where: { $0.photoID == parsed.photoID }) else {
            sendAck(
                NearbyPhotoAck(
                    transferID: payload.transferID,
                    photoID: Self.parseResourceName(name)?.photoID ?? UUID(),
                    sha256: "",
                    accepted: false,
                    failureReason: "Manifest 找不到對應相片項目。"
                ),
                toPeerID: fromPeerID
            )
            onEvent?(.receiveError("接收到的相片不在 Manifest 清單內，已拒絕匯入。"))
            return
        }

        let fileData: Data
        do {
            fileData = try Data(contentsOf: stagedFileURL)
        } catch {
            sendAck(
                NearbyPhotoAck(
                    transferID: payload.transferID,
                    photoID: item.photoID,
                    sha256: "",
                    accepted: false,
                    failureReason: "無法讀取已接收檔案：\(error.localizedDescription)"
                ),
                toPeerID: fromPeerID
            )
            return
        }

        let actualSHA = SyncPayload.sha256Hex(for: fileData)
        guard actualSHA == item.sha256.lowercased() else {
            sendAck(
                NearbyPhotoAck(
                    transferID: payload.transferID,
                    photoID: item.photoID,
                    sha256: actualSHA,
                    accepted: false,
                    failureReason: SyncError.shaMismatch(expected: item.sha256, actual: actualSHA).localizedDescription
                ),
                toPeerID: fromPeerID
            )
            onEvent?(.receiveError("相片「\(item.filename)」SHA-256 校驗失敗，已拒絕匯入。"))
            return
        }

        let received = SyncReceivedPhoto(
            payload: payload,
            item: item,
            data: fileData,
            source: .nearby
        )
        let importOutcome = onReceivePhoto?(received) ?? .rejected(reason: "接收端相片庫尚未就緒。")

        switch importOutcome {
        case .importedNew, .updatedExisting, .duplicateSkipped:
            sendAck(
                NearbyPhotoAck(
                    transferID: payload.transferID,
                    photoID: item.photoID,
                    sha256: actualSHA,
                    accepted: true,
                    failureReason: nil
                ),
                toPeerID: fromPeerID
            )
        case .rejected(let reason):
            sendAck(
                NearbyPhotoAck(
                    transferID: payload.transferID,
                    photoID: item.photoID,
                    sha256: actualSHA,
                    accepted: false,
                    failureReason: reason
                ),
                toPeerID: fromPeerID
            )
            onEvent?(.receiveError("相片「\(item.filename)」匯入失敗：\(reason)"))
        }
    }

    private func sendAck(_ ack: NearbyPhotoAck, toPeerID peerID: String) {
        guard let data = try? SyncPayload.makeEncoder().encode(NearbyControlMessage.ack(ack)) else {
            return
        }
        try? linkAdapter.sendReliableData(data, toPeerID: peerID)
    }

    private func updatePeerState(peerID: String, displayName: String, state: SyncPeerConnectionState) {
        if let idx = discoveredPeers.firstIndex(where: { $0.id == peerID }) {
            discoveredPeers[idx].connectionState = state
        } else {
            discoveredPeers.append(SyncPeer(
                id: peerID,
                displayName: displayName,
                roleHint: nil,
                connectionState: state
            ))
        }
        onEvent?(.peersUpdated(discoveredPeers))
    }

    private func updateAvailability(_ newAvailability: SyncAvailability) {
        if availability != newAvailability {
            availability = newAvailability
            onEvent?(.availabilityChanged(newAvailability))
        }
    }

    private func makeFailures(for staged: [SyncStagedPhoto], reason: String) -> [SyncFailedItem] {
        staged.map {
            SyncFailedItem(photoID: $0.item.photoID, filename: $0.item.filename, reason: reason)
        }
    }

    private func makeFailureSummary(
        peerName: String,
        succeededCount: Int,
        failures: [SyncFailedItem]
    ) -> String {
        let firstReason = failures.first?.reason ?? "未知錯誤"
        if succeededCount > 0 {
            return "傳送至「\(peerName)」部分失敗（已確認 \(succeededCount) 張，失敗 \(failures.count) 張）：\(firstReason)"
        }
        return "傳送至「\(peerName)」失敗（共 \(failures.count) 張）：\(firstReason)"
    }

    public static func makeResourceName(transferID: UUID, photoID: UUID, filename: String) -> String {
        "\(transferID.uuidString)|\(photoID.uuidString)|\(filename)"
    }

    public static func parseResourceName(_ resourceName: String) -> (transferID: UUID, photoID: UUID, filename: String)? {
        let parts = resourceName.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3,
              let transferID = UUID(uuidString: String(parts[0])),
              let photoID = UUID(uuidString: String(parts[1])) else {
            return nil
        }
        return (transferID, photoID, String(parts[2]))
    }
}
