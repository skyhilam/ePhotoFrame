import Foundation

/// 同步通道目前可用性狀態。
public enum SyncAvailability: Equatable, Sendable {
    case available
    case unconfigured(reason: String)
    case unavailable(reason: String)
}

/// 附近裝置目前的連線狀態。
public enum SyncPeerConnectionState: String, Codable, Equatable, Hashable, Sendable {
    case discovered
    case connecting
    case connected
    case disconnected
}

/// 透過附近裝置探索到的對端裝置摘要（不含任何敏感資訊）。
public struct SyncPeer: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let displayName: String
    public let roleHint: String?
    public var connectionState: SyncPeerConnectionState

    public init(
        id: String,
        displayName: String,
        roleHint: String? = nil,
        connectionState: SyncPeerConnectionState = .discovered
    ) {
        self.id = id
        self.displayName = SyncPayload.sanitizeDeviceName(displayName)
        self.roleHint = roleHint
        self.connectionState = connectionState
    }
}

/// 相框端收到附近裝置連線邀請時，等待 UI 明確確認的待處理項目（60 秒逾時）。
public struct PendingNearbyInvitation: Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let peerID: String
    public let peerDisplayName: String
    public let receivedAt: Date
    public let expiresAt: Date

    public init(
        id: UUID,
        peerID: String,
        peerDisplayName: String,
        receivedAt: Date = Date(),
        expiresAt: Date
    ) {
        self.id = id
        self.peerID = peerID
        self.peerDisplayName = SyncPayload.sanitizeDeviceName(peerDisplayName)
        self.receivedAt = receivedAt
        self.expiresAt = expiresAt
    }

    public func isExpired(at date: Date = Date()) -> Bool {
        date >= expiresAt
    }
}

/// 同步傳送目標。
public enum SyncDestination: Equatable, Sendable {
    case iCloudDrive
    case nearbyPeer(SyncPeer)
}

/// 通過 SHA-256 初步校驗、準備寫入本機相片庫的接收項目。
public struct SyncReceivedPhoto: Equatable, Sendable {
    public let payload: SyncPayload
    public let item: SyncPhotoItem
    public let data: Data
    public let source: SyncTransportKind

    public init(
        payload: SyncPayload,
        item: SyncPhotoItem,
        data: Data,
        source: SyncTransportKind
    ) {
        self.payload = payload
        self.item = item
        self.data = data
        self.source = source
    }
}

/// 接收端寫入 `LibraryStore` 的結果。
public enum SyncImportOutcome: Equatable, Sendable {
    case importedNew(localPhotoID: UUID)
    case updatedExisting(localPhotoID: UUID)
    case duplicateSkipped
    case rejected(reason: String)

    public var isAccepted: Bool {
        switch self {
        case .importedNew, .updatedExisting, .duplicateSkipped:
            return true
        case .rejected:
            return false
        }
    }
}

/// 單次通道傳送的回傳結果，嚴格區分「已上載 iCloud」與「對方已確認收到」。
public enum SyncTransportSendOutcome: Equatable, Sendable {
    case uploadedToICloud(photoCount: Int, uploadedAt: Date)
    case queued(totalCount: Int, reason: String)
    case confirmedByPeer(peerName: String, photoCount: Int, confirmedAt: Date)
    case failed(reason: String, failures: [SyncFailedItem], succeededPhotoIDs: [UUID])
    case unavailable(reason: String)
}

/// 同步通道主動發出的非同步事件。
public enum SyncTransportEvent: Equatable, Sendable {
    case availabilityChanged(SyncAvailability)
    case progress(SyncProgress)
    case photoConfirmed(transferID: UUID, photoID: UUID, sha256: String)
    case iCloudUploadConfirmed(photoCount: Int, uploadedAt: Date)
    case receiveError(String)
    case peersUpdated([SyncPeer])
    case pendingInvitationsUpdated([PendingNearbyInvitation])
}

/// 所有同步傳送通道（iCloud Drive、Nearby Multipeer 及測試用 Fake）的統一協定。
@MainActor
public protocol PhotoSyncTransport: AnyObject {
    var kind: SyncTransportKind { get }
    var availability: SyncAvailability { get }
    var onEvent: (@MainActor (SyncTransportEvent) -> Void)? { get set }
    var onReceivePhoto: (@MainActor (SyncReceivedPhoto) -> SyncImportOutcome)? { get set }

    func checkAvailability() async -> SyncAvailability
    func startListening() async
    func stopListening()
    func send(batch: SyncTransferBatch, to destination: SyncDestination?) async -> SyncTransportSendOutcome
}
