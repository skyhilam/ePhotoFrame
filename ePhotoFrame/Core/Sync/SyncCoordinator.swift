import Foundation
import Observation
import UIKit

/// 統一協調 iCloud 私有同步與附近裝置加密同步，管理明確分離的狀態與 idempotent 匯入。
@MainActor
@Observable
public final class SyncCoordinator {
    public private(set) var state: SyncState = .unconfigured
    public private(set) var iCloudState: SyncState = .unconfigured
    public private(set) var nearbyState: SyncState = .unconfigured
    public private(set) var discoveredPeers: [SyncPeer] = []
    public private(set) var pendingInvitations: [PendingNearbyInvitation] = []
    public private(set) var lastImportedPhotoCount: Int = 0
    public private(set) var lastReceiveError: String?

    public var pendingInvitation: PendingNearbyInvitation? {
        pendingInvitations.first
    }

    public let libraryStore: LibraryStore
    public weak var slideshowController: SlideshowController?
    public let iCloudTransport: (any PhotoSyncTransport)?
    public let nearbyTransport: (any PhotoSyncTransport)?
    public var onPhotoConfirmed: (@MainActor (SyncTransportKind, UUID, UUID, String) -> Void)?

    private struct RetryContext {
        let retryablePhotoIDs: [UUID]
        let destination: SyncDestination?
        let variantOverride: SyncPhotoVariant?
        let selectionsByPhotoID: [UUID: SyncPhotoSelection]?
    }

    private let importLedger: SyncImportLedger
    private let deviceNameProvider: @MainActor () -> String
    private var retryContexts: [SyncTransportKind: RetryContext] = [:]
    private var lastActiveKind: SyncTransportKind?

    public static func makeDefault(
        libraryStore: LibraryStore,
        slideshowController: SlideshowController? = nil
    ) -> SyncCoordinator {
        let deviceName = SyncPayload.sanitizeDeviceName(UIDevice.current.name)
        return SyncCoordinator(
            libraryStore: libraryStore,
            slideshowController: slideshowController,
            iCloudTransport: ICloudDriveSync(),
            nearbyTransport: NearbySync(displayName: deviceName)
        )
    }

    public convenience init(
        libraryStore: LibraryStore,
        slideshowController: SlideshowController? = nil,
        transport: any PhotoSyncTransport,
        deviceNameProvider: (@MainActor () -> String)? = nil
    ) {
        switch transport.kind {
        case .iCloudDrive:
            self.init(
                libraryStore: libraryStore,
                slideshowController: slideshowController,
                iCloudTransport: transport,
                nearbyTransport: nil,
                deviceNameProvider: deviceNameProvider
            )
        case .nearby:
            self.init(
                libraryStore: libraryStore,
                slideshowController: slideshowController,
                iCloudTransport: nil,
                nearbyTransport: transport,
                deviceNameProvider: deviceNameProvider
            )
        }
    }

    public init(
        libraryStore: LibraryStore,
        slideshowController: SlideshowController? = nil,
        iCloudTransport: (any PhotoSyncTransport)? = nil,
        nearbyTransport: (any PhotoSyncTransport)? = nil,
        deviceNameProvider: (@MainActor () -> String)? = nil
    ) {
        self.libraryStore = libraryStore
        self.slideshowController = slideshowController
        self.iCloudTransport = iCloudTransport
        self.nearbyTransport = nearbyTransport
        self.deviceNameProvider = deviceNameProvider ?? {
            SyncPayload.sanitizeDeviceName(UIDevice.current.name)
        }

        let ledgerURL = libraryStore.storage.baseDirectory
            .appendingPathComponent("sync-imports.json", isDirectory: false)
        self.importLedger = SyncImportLedger(fileURL: ledgerURL)

        if let iCloudTransport {
            bindTransport(iCloudTransport)
            iCloudState = stateFromAvailability(iCloudTransport.availability)
        }
        if let nearbyTransport {
            bindTransport(nearbyTransport)
            nearbyState = stateFromAvailability(nearbyTransport.availability)
            if let nearbySync = nearbyTransport as? NearbySync {
                discoveredPeers = nearbySync.discoveredPeers
                pendingInvitations = nearbySync.pendingInvitations
            }
        }

        if let iCloudTransport, nearbyTransport == nil {
            lastActiveKind = .iCloudDrive
            state = stateFromAvailability(iCloudTransport.availability)
        } else if let nearbyTransport, iCloudTransport == nil {
            lastActiveKind = .nearby
            state = stateFromAvailability(nearbyTransport.availability)
        }
    }

    public func attachSlideshowController(_ controller: SlideshowController?) {
        self.slideshowController = controller
    }

    public func state(for kind: SyncTransportKind) -> SyncState {
        switch kind {
        case .iCloudDrive:
            return iCloudState
        case .nearby:
            return nearbyState
        }
    }

    public func retryableItems(for kind: SyncTransportKind) -> [SyncFailedItem] {
        switch state(for: kind) {
        case .failed(_, let items, _):
            return items
        default:
            return []
        }
    }

    public func canRetry(via kind: SyncTransportKind) -> Bool {
        !retryableItems(for: kind).isEmpty
    }

    // MARK: - Availability & Listening

    public func refreshAvailability() async {
        if let iCloudTransport {
            let availability = await iCloudTransport.checkAvailability()
            applyAvailability(availability, for: .iCloudDrive)
        } else {
            setChannelState(.unconfigured, for: .iCloudDrive)
        }

        if let nearbyTransport {
            let availability = await nearbyTransport.checkAvailability()
            applyAvailability(availability, for: .nearby)
        } else {
            setChannelState(.unconfigured, for: .nearby)
        }
    }

    public func startReceiving(for kind: SyncTransportKind) async {
        guard let transport = transport(for: kind) else {
            setChannelState(.unavailable(reason: "尚未配置「\(kind.displayName)」通道。"), for: kind)
            return
        }
        await transport.startListening()
        applyAvailability(transport.availability, for: kind)
    }

    public func stopReceiving(for kind: SyncTransportKind) {
        transport(for: kind)?.stopListening()
    }

    // MARK: - Nearby Peer Discovery & Invitation Confirmation

    public func startNearbyBrowsing() {
        (nearbyTransport as? NearbySync)?.startBrowsing()
    }

    public func stopNearbyBrowsing() {
        (nearbyTransport as? NearbySync)?.stopBrowsing()
    }

    public func acceptInvitation(id: UUID) {
        (nearbyTransport as? NearbySync)?.acceptInvitation(id: id)
    }

    public func rejectInvitation(id: UUID) {
        (nearbyTransport as? NearbySync)?.rejectInvitation(id: id)
    }

    // MARK: - Sending & Selective Retry

    @discardableResult
    public func send(
        photoIDs: [UUID]? = nil,
        via kind: SyncTransportKind,
        to destination: SyncDestination? = nil,
        variantOverride: SyncPhotoVariant? = nil
    ) async -> SyncState {
        lastActiveKind = kind

        guard let transport = transport(for: kind) else {
            let missing = SyncState.unavailable(reason: "尚未配置「\(kind.displayName)」同步通道。")
            setChannelState(missing, for: kind)
            return missing
        }

        let availability = await transport.checkAvailability()
        switch availability {
        case .available:
            break
        case .unconfigured(let reason):
            let unavailableState = SyncState.unavailable(reason: reason)
            setChannelState(unavailableState, for: kind)
            return unavailableState
        case .unavailable(let reason):
            let unavailableState = SyncState.unavailable(reason: reason)
            setChannelState(unavailableState, for: kind)
            return unavailableState
        }

        let batch: SyncTransferBatch
        do {
            batch = try await SyncPayloadBuilder.prepareBatchAsync(
                from: libraryStore,
                photoIDs: photoIDs,
                variantOverride: variantOverride,
                senderDeviceName: deviceNameProvider()
            )
        } catch {
            let failedState = SyncState.failed(
                reason: error.localizedDescription,
                retryableItems: [],
                succeededPhotoIDs: []
            )
            setChannelState(failedState, for: kind)
            return failedState
        }

        return await sendPreparedBatch(
            batch,
            via: kind,
            transport: transport,
            to: destination,
            variantOverride: variantOverride,
            selectionsByPhotoID: nil
        )
    }

    @discardableResult
    public func send(
        selections: [SyncPhotoSelection],
        via kind: SyncTransportKind,
        to destination: SyncDestination? = nil
    ) async -> SyncState {
        lastActiveKind = kind

        var seen: Set<UUID> = []
        let uniqueSelections = selections.filter { seen.insert($0.photoID).inserted }
        guard !uniqueSelections.isEmpty else {
            let failedState = SyncState.failed(
                reason: SyncError.noPhotosToSend.localizedDescription,
                retryableItems: [],
                succeededPhotoIDs: []
            )
            setChannelState(failedState, for: kind)
            return failedState
        }

        guard let transport = transport(for: kind) else {
            let missing = SyncState.unavailable(reason: "尚未配置「\(kind.displayName)」同步通道。")
            setChannelState(missing, for: kind)
            return missing
        }

        let availability = await transport.checkAvailability()
        switch availability {
        case .available:
            break
        case .unconfigured(let reason):
            let unavailableState = SyncState.unavailable(reason: reason)
            setChannelState(unavailableState, for: kind)
            return unavailableState
        case .unavailable(let reason):
            let unavailableState = SyncState.unavailable(reason: reason)
            setChannelState(unavailableState, for: kind)
            return unavailableState
        }

        let prepared = await SyncPayloadBuilder.prepareValidatedBatch(
            selections: uniqueSelections,
            storage: libraryStore.storage,
            senderDeviceName: deviceNameProvider()
        )
        let issueFailures = prepared.issues.map { issue in
            SyncFailedItem(
                photoID: issue.photoID,
                filename: issue.filename,
                reason: issue.localizedReason
            )
        }

        guard let batch = prepared.batch else {
            let failedState = SyncState.failed(
                reason: issueFailures.first?.reason ?? SyncError.noPhotosToSend.localizedDescription,
                retryableItems: issueFailures,
                succeededPhotoIDs: []
            )
            retryContexts.removeValue(forKey: kind)
            setChannelState(failedState, for: kind)
            return failedState
        }

        let selectionsMap = Dictionary(uniqueKeysWithValues: uniqueSelections.map { ($0.photoID, $0) })
        let sentState = await sendPreparedBatch(
            batch,
            via: kind,
            transport: transport,
            to: destination,
            variantOverride: nil,
            selectionsByPhotoID: selectionsMap
        )

        guard !issueFailures.isEmpty else {
            return sentState
        }

        let finalState: SyncState
        switch sentState {
        case .confirmedByPeer, .uploadedToICloud:
            finalState = .failed(
                reason: issueFailures.first?.reason ?? "部分相片檔案遺失或已變更。",
                retryableItems: issueFailures,
                succeededPhotoIDs: batch.stagedPhotos.map(\.item.photoID)
            )
        case .failed(let reason, let failures, let succeededPhotoIDs):
            finalState = .failed(
                reason: reason,
                retryableItems: failures + issueFailures,
                succeededPhotoIDs: succeededPhotoIDs
            )
        case .queued, .unavailable, .unconfigured, .transferring:
            finalState = sentState
        }

        setChannelState(finalState, for: kind)
        return finalState
    }

    @discardableResult
    public func retryFailed(
        via kind: SyncTransportKind,
        to overrideDestination: SyncDestination? = nil
    ) async -> SyncState {
        guard let context = retryContexts[kind], !context.retryablePhotoIDs.isEmpty else {
            return state(for: kind)
        }

        if let selectionsMap = context.selectionsByPhotoID {
            let retrySelections = context.retryablePhotoIDs.compactMap { selectionsMap[$0] }
            guard !retrySelections.isEmpty else {
                let failedState = SyncState.failed(
                    reason: SyncError.noPhotosToSend.localizedDescription,
                    retryableItems: [],
                    succeededPhotoIDs: []
                )
                retryContexts.removeValue(forKey: kind)
                setChannelState(failedState, for: kind)
                return failedState
            }
            return await send(
                selections: retrySelections,
                via: kind,
                to: overrideDestination ?? context.destination
            )
        }

        let availableIDs = Set(libraryStore.photos.map(\.id))
        let existingRetryIDs = context.retryablePhotoIDs.filter { availableIDs.contains($0) }
        guard !existingRetryIDs.isEmpty else {
            let failedState = SyncState.failed(
                reason: SyncError.noPhotosToSend.localizedDescription,
                retryableItems: [],
                succeededPhotoIDs: []
            )
            retryContexts.removeValue(forKey: kind)
            setChannelState(failedState, for: kind)
            return failedState
        }

        return await send(
            photoIDs: existingRetryIDs,
            via: kind,
            to: overrideDestination ?? context.destination,
            variantOverride: context.variantOverride
        )
    }

    // MARK: - Idempotent Import

    /// 驗證 SHA-256 並以 idempotent 方式寫入 `LibraryStore`，成功後即時更新 `SlideshowController`。
    public func importReceivedPhoto(_ received: SyncReceivedPhoto) -> SyncImportOutcome {
        guard !received.data.isEmpty else {
            let reason = SyncError.invalidImageData.localizedDescription
            lastReceiveError = reason
            return .rejected(reason: reason)
        }

        let actualSHA = SyncPayload.sha256Hex(for: received.data)
        let expectedSHA = received.item.sha256.lowercased()
        guard actualSHA == expectedSHA else {
            let reason = SyncError.shaMismatch(expected: expectedSHA, actual: actualSHA).localizedDescription
            lastReceiveError = reason
            return .rejected(reason: reason)
        }

        guard ImageMetadata.isValidImageData(received.data) else {
            let reason = SyncError.invalidImageData.localizedDescription
            lastReceiveError = reason
            return .rejected(reason: reason)
        }

        let decision = importLedger.decision(
            forTransferID: received.payload.transferID,
            item: received.item,
            source: received.source,
            libraryPhotos: libraryStore.photos,
            storage: libraryStore.storage
        )

        let ext = ImageMetadata.preferredExtension(
            for: received.data,
            fallback: (received.item.filename as NSString).pathExtension
        )

        switch decision {
        case .skipDuplicate:
            return .duplicateSkipped

        case .updateExisting(let localPhotoID):
            if received.item.variant == .processed {
                do {
                    let processedFilename = try libraryStore.storage.saveProcessed(
                        data: received.data,
                        photoID: localPhotoID,
                        fingerprint: expectedSHA,
                        fileExtension: ext
                    )
                    libraryStore.attachProcessedResult(
                        photoID: localPhotoID,
                        processedFilename: processedFilename,
                        fingerprint: expectedSHA
                    )
                } catch {
                    let reason = "儲存處理版相片失敗：\(error.localizedDescription)"
                    lastReceiveError = reason
                    return .rejected(reason: reason)
                }
            }

            importLedger.markImported(
                transferID: received.payload.transferID,
                syncPhotoID: received.item.photoID,
                localPhotoID: localPhotoID,
                sha256: expectedSHA,
                variant: received.item.variant
            )
            lastImportedPhotoCount += 1
            lastReceiveError = nil
            slideshowController?.updatePhotoCount(libraryStore.photos.count)
            return .updatedExisting(localPhotoID: localPhotoID)

        case .importAsNew:
            do {
                let added = try libraryStore.add(images: [
                    ImportedPhotoInput(data: received.data, preferredExtension: ext)
                ])
                guard let localPhoto = added.first else {
                    let reason = "寫入相片庫失敗。"
                    lastReceiveError = reason
                    return .rejected(reason: reason)
                }

                if received.item.variant == .processed {
                    let processedFilename = try libraryStore.storage.saveProcessed(
                        data: received.data,
                        photoID: localPhoto.id,
                        fingerprint: expectedSHA,
                        fileExtension: ext
                    )
                    libraryStore.attachProcessedResult(
                        photoID: localPhoto.id,
                        processedFilename: processedFilename,
                        fingerprint: expectedSHA
                    )
                }

                importLedger.markImported(
                    transferID: received.payload.transferID,
                    syncPhotoID: received.item.photoID,
                    localPhotoID: localPhoto.id,
                    sha256: expectedSHA,
                    variant: received.item.variant
                )
                lastImportedPhotoCount += 1
                lastReceiveError = nil
                slideshowController?.updatePhotoCount(libraryStore.photos.count)
                return .importedNew(localPhotoID: localPhoto.id)
            } catch {
                let reason = "寫入相片庫失敗：\(error.localizedDescription)"
                lastReceiveError = reason
                return .rejected(reason: reason)
            }
        }
    }

    // MARK: - Private Helpers

    private func sendPreparedBatch(
        _ batch: SyncTransferBatch,
        via kind: SyncTransportKind,
        transport: any PhotoSyncTransport,
        to destination: SyncDestination?,
        variantOverride: SyncPhotoVariant?,
        selectionsByPhotoID: [UUID: SyncPhotoSelection]?
    ) async -> SyncState {
        importLedger.recordOutboundTransfer(batch.payload.transferID)
        setChannelState(.queued(totalCount: batch.stagedPhotos.count), for: kind)

        let outcome = await transport.send(batch: batch, to: destination)
        let resultingState: SyncState

        switch outcome {
        case .uploadedToICloud(let photoCount, let uploadedAt):
            retryContexts.removeValue(forKey: kind)
            resultingState = .uploadedToICloud(photoCount: photoCount, uploadedAt: uploadedAt)

        case .confirmedByPeer(let peerName, let photoCount, let confirmedAt):
            retryContexts.removeValue(forKey: kind)
            resultingState = .confirmedByPeer(
                peerName: peerName,
                photoCount: photoCount,
                confirmedAt: confirmedAt
            )

        case .queued(let totalCount, _):
            resultingState = .queued(totalCount: totalCount)

        case .unavailable(let reason):
            resultingState = .unavailable(reason: reason)

        case .failed(let reason, let failures, let succeededPhotoIDs):
            let retryIDs = failures.map(\.photoID)
            if !retryIDs.isEmpty {
                retryContexts[kind] = RetryContext(
                    retryablePhotoIDs: retryIDs,
                    destination: destination,
                    variantOverride: variantOverride,
                    selectionsByPhotoID: selectionsByPhotoID
                )
            } else {
                retryContexts.removeValue(forKey: kind)
            }
            resultingState = .failed(
                reason: reason,
                retryableItems: failures,
                succeededPhotoIDs: succeededPhotoIDs
            )
        }

        setChannelState(resultingState, for: kind)
        return resultingState
    }

    private func bindTransport(_ transport: any PhotoSyncTransport) {
        let kind = transport.kind
        transport.onReceivePhoto = { [weak self] received in
            guard let self else {
                return .rejected(reason: "同步協調器已釋放。")
            }
            return self.importReceivedPhoto(received)
        }
        transport.onEvent = { [weak self] event in
            self?.handleTransportEvent(event, from: kind)
        }
    }

    private func handleTransportEvent(_ event: SyncTransportEvent, from kind: SyncTransportKind) {
        switch event {
        case .availabilityChanged(let availability):
            applyAvailability(availability, for: kind)

        case .progress(let progress):
            setChannelState(.transferring(progress), for: kind)

        case .photoConfirmed(let transferID, let photoID, let sha256):
            onPhotoConfirmed?(kind, transferID, photoID, sha256)

        case .iCloudUploadConfirmed(let photoCount, let uploadedAt):
            if kind == .iCloudDrive {
                retryContexts.removeValue(forKey: .iCloudDrive)
                setChannelState(.uploadedToICloud(photoCount: photoCount, uploadedAt: uploadedAt), for: .iCloudDrive)
            }

        case .receiveError(let message):
            lastReceiveError = message

        case .peersUpdated(let peers):
            if kind == .nearby {
                discoveredPeers = peers
            }

        case .pendingInvitationsUpdated(let invitations):
            if kind == .nearby {
                pendingInvitations = invitations
            }
        }
    }

    private func applyAvailability(_ availability: SyncAvailability, for kind: SyncTransportKind) {
        let current = state(for: kind)
        switch availability {
        case .available:
            if case .unavailable = current {
                setChannelState(.unconfigured, for: kind)
            }
        case .unconfigured:
            if case .unavailable = current {
                setChannelState(.unconfigured, for: kind)
            }
        case .unavailable(let reason):
            if !current.isBusy {
                setChannelState(.unavailable(reason: reason), for: kind)
            }
        }
    }

    private func stateFromAvailability(_ availability: SyncAvailability) -> SyncState {
        switch availability {
        case .available, .unconfigured:
            return .unconfigured
        case .unavailable(let reason):
            return .unavailable(reason: reason)
        }
    }

    private func setChannelState(_ newState: SyncState, for kind: SyncTransportKind) {
        switch kind {
        case .iCloudDrive:
            iCloudState = newState
        case .nearby:
            nearbyState = newState
        }
        if lastActiveKind == nil || lastActiveKind == kind {
            state = newState
        }
    }

    private func transport(for kind: SyncTransportKind) -> (any PhotoSyncTransport)? {
        switch kind {
        case .iCloudDrive:
            return iCloudTransport
        case .nearby:
            return nearbyTransport
        }
    }
}
