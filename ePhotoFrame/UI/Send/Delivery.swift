import Foundation
import Observation

@MainActor @Observable
final class Delivery {
    private struct PendingPlanItemInput: Sendable {
        let photoID: UUID
        let variant: SyncPhotoVariant
        let originalFilename: String
        let originalURL: URL
        let processedFilename: String?
        let processedURL: URL?
        let processedFingerprint: String?
    }

    private(set) var destination: SyncDestination?
    private(set) var remaining: [UUID] = []
    private(set) var confirmed = 0
    private(set) var queued = 0
    private(set) var error: String?
    private(set) var total = 0
    private(set) var isSending = false
    private(set) var invalidReasons: [UUID: String] = [:]
    private(set) var pendingRecord: PendingSendRecord?
    var activeBatchID: UUID? { pendingRecord?.batchID }

    @ObservationIgnored private weak var attachedSession: FrameSync?

    var hasInvalidItems: Bool {
        !invalidReasons.isEmpty
    }

    var validRemaining: [UUID] {
        remaining.filter { invalidReasons[$0] == nil }
    }

    var fullyConfirmed: Bool {
        total > 0
            && confirmed == total
            && remaining.isEmpty
            && queued == 0
            && error == nil
            && invalidReasons.isEmpty
    }

    var kind: SyncTransportKind {
        if pendingRecord != nil { return .nearby }
        if case .nearbyPeer = destination { return .nearby }
        return .iCloudDrive
    }

    var target: String {
        if case .nearbyPeer(let peer) = destination { return peer.displayName }
        return "iCloud"
    }

    func select(_ destination: SyncDestination, photos: [Photo]) {
        guard !isSending else { return }
        if activeBatchID != nil {
            selectDestination(destination)
            return
        }
        self.destination = destination
        remaining = photos.map(\.id)
        total = photos.count
        confirmed = 0
        queued = 0
        error = nil
        invalidReasons = [:]
    }

    func selectDestination(_ destination: SyncDestination) {
        guard !isSending else { return }
        if activeBatchID != nil, destination == .iCloudDrive {
            self.destination = nil
            return
        }
        self.destination = destination
        self.error = nil
    }

    func resume(_ record: PendingSendRecord, session: FrameSync? = nil) {
        guard !isSending else { return }
        if let session {
            attachedSession = session
        }
        // 恢復續傳時絕不自動沿用舊裝置，必須重新明確選擇目的地並取得接收端確認。
        destination = nil
        queued = 0
        error = nil
        apply(record: record)
    }

    func validatePendingItems(session: FrameSync) async {
        guard !isSending else { return }
        attachedSession = session
        _ = await loadAndValidatePendingRecord(session: session)
    }

    func send(session: FrameSync) async {
        guard !isSending else { return }
        isSending = true
        defer { isSending = false }
        attachedSession = session

        guard activeBatchID != nil else {
            error = "目前沒有可續傳的傳送紀錄。"
            return
        }
        guard let destination, !remaining.isEmpty else {
            error = "請先明確揀選要傳送的目標裝置。"
            return
        }
        error = nil
        await performPendingNearbySend(destination: destination, session: session)
    }

    func send(plan: SendPlan, session: FrameSync) async {
        guard !isSending else { return }
        isSending = true
        defer { isSending = false }
        attachedSession = session

        guard let destination, !remaining.isEmpty else {
            error = "請返回編輯器，重新選擇要傳送的相片。"
            return
        }
        error = nil

        if activeBatchID != nil {
            await performPendingNearbySend(destination: destination, session: session)
            return
        }

        if kind == .nearby {
            guard session.receipt == nil else {
                error = "請先完成接收，再重新傳送。"
                return
            }

            let created = await createPendingRecordIfNeeded(plan: plan, session: session)
            guard created else { return }

            await performPendingNearbySend(destination: destination, session: session)
            return
        }

        guard case .none = session.pendingSendStore.inspectCleanupProtection() else {
            error = "請先關閉此畫面，處理未完成的附近傳送。"
            return
        }
        await sendViaICloud(plan: plan, session: session, destination: destination)
    }

    func useOriginals(for photoIDs: [UUID], session: FrameSync) async {
        var failure: String?
        for id in photoIDs {
            await useOriginal(for: id, session: session)
            if invalidReasons[id] != nil { failure = error }
        }
        if let failure { error = failure }
    }

    func useOriginal(for photoID: UUID, session: FrameSync? = nil) async {
        guard !isSending else { return }
        guard let targetSession = session ?? attachedSession else {
            error = "找不到進行中的傳送工作階段。"
            return
        }
        attachedSession = targetSession

        guard let record = pendingRecord, matchesPendingBatch(in: targetSession) else { return }
        guard let item = record.item(for: photoID) else {
            error = "續傳紀錄中找不到指定的相片。"
            return
        }
        guard !item.confirmed else { return }

        let selection = SyncPhotoSelection(
            photoID: photoID,
            variant: .original,
            filename: item.originalFilename,
            expectedSHA256: item.originalSHA256
        )
        let prepared = await SyncPayloadBuilder.prepareValidatedBatch(
            selections: [selection],
            storage: targetSession.sync.libraryStore.storage
        )

        guard !isSending, pendingRecord == record, matchesPendingBatch(in: targetSession) else { return }
        guard let byteCount = prepared.batch?.stagedPhotos.first?.item.byteCount else {
            error = "原相也遺失或已變更，未能改用原相。請還原檔案後再試，或從續傳移除。"
            return
        }

        do {
            let updated = try targetSession.pendingSendStore.useOriginal(for: photoID, byteCount: byteCount)
            apply(record: updated)
            error = updated.invalidItems.first?.invalidReason
        } catch {
            self.error = Self.saveFailure
        }
    }

    func drop<S: Sequence>(photoIDs: S, session: FrameSync? = nil) where S.Element == UUID {
        guard !isSending else { return }
        guard let targetSession = session ?? attachedSession else {
            error = "找不到進行中的傳送工作階段。"
            return
        }
        attachedSession = targetSession

        do {
            guard matchesPendingBatch(in: targetSession) else { return }
            let updated = try targetSession.pendingSendStore.remove(photoIDs: Set(photoIDs).intersection(remaining))
            guard let updated else {
                pendingRecord = nil
                remaining = []
                confirmed = 0
                total = 0
                queued = 0
                invalidReasons = [:]
                error = nil
                return
            }

            apply(record: updated)
            error = updated.invalidItems.first?.invalidReason
            if updated.isAllConfirmed {
                try targetSession.pendingSendStore.clear()
                pendingRecord = nil
            }
        } catch {
            self.error = Self.saveFailure
        }
    }

    func abandon(session: FrameSync? = nil) {
        guard !isSending else { return }
        guard let targetSession = session ?? attachedSession else {
            error = "找不到進行中的傳送工作階段。"
            return
        }
        attachedSession = targetSession

        do {
            if activeBatchID != nil, !matchesPendingBatch(in: targetSession) { return }
            try targetSession.pendingSendStore.clear()
            pendingRecord = nil
            destination = nil
            remaining = []
            confirmed = 0
            queued = 0
            total = 0
            invalidReasons = [:]
            error = nil
        } catch {
            self.error = Self.saveFailure
        }
    }

    // MARK: - Private Helpers

    private static let saveFailure = "未能儲存續傳進度。請檢查裝置的可用空間，關閉後再試。"
    private static let sendSaveFailure = "未能儲存續傳進度，已停止傳送餘下相片。請檢查裝置可用空間後再繼續傳送。"

    private func matchesPendingBatch(in session: FrameSync) -> Bool {
        let result = session.loadPendingSend()
        if case .corrupted = result {
            error = "續傳紀錄已損壞，無法續傳。請關閉後重新選擇相片，或使用已有修圖。"
            return false
        }
        guard case .pending(let current) = result, current.batchID == activeBatchID,
              current.items == pendingRecord?.items else {
            error = "續傳紀錄已更新，請關閉後重新開啟傳送畫面。"
            return false
        }
        return true
    }

    private func apply(record: PendingSendRecord) {
        pendingRecord = record
        total = record.totalCount
        confirmed = record.confirmedCount
        remaining = record.unconfirmedItems.map(\.photoID)
        invalidReasons = Dictionary(
            uniqueKeysWithValues: record.invalidItems.compactMap { item in
                item.invalidReason.map { (item.photoID, $0) }
            }
        )
    }

    private func createPendingRecordIfNeeded(plan: SendPlan, session: FrameSync) async -> Bool {
        let selected = plan.selectedEdits
        let library = session.sync.libraryStore
        let photoLookup = Dictionary(
            plan.photos.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var inputs: [PendingPlanItemInput] = []
        inputs.reserveCapacity(remaining.count)

        for id in remaining {
            let isEdited = selected[id] != nil
            let photo: Photo
            if isEdited {
                guard library.aiSettings.masterEnabled || plan.usingExistingEdits,
                      let editedPhoto = selected[id],
                      let processedFilename = editedPhoto.processedFilename,
                      library.photos.contains(editedPhoto),
                      library.storage.processedFileExists(filename: processedFilename) else {
                    error = "修圖設定或版本已更改，或檔案已遺失。請關閉後重新確認相片。"
                    return false
                }
                photo = editedPhoto
            } else if let matched = photoLookup[id] ?? library.photos.first(where: { $0.id == id }) {
                photo = matched
            } else {
                error = SyncError.photoNotFound(id).localizedDescription
                return false
            }

            let originalURL = library.storage.originalURL(for: photo.originalFilename)
            guard FileManager.default.fileExists(atPath: originalURL.path) else {
                error = SyncError.missingLocalFile(photo.originalFilename).localizedDescription
                return false
            }

            let processedURL = photo.processedFilename.map { library.storage.processedURL(for: $0) }
            inputs.append(PendingPlanItemInput(
                photoID: photo.id,
                variant: isEdited ? .processed : .original,
                originalFilename: photo.originalFilename,
                originalURL: originalURL,
                processedFilename: isEdited ? photo.processedFilename : nil,
                processedURL: isEdited ? processedURL : nil,
                processedFingerprint: isEdited ? photo.processedFingerprint : nil
            ))
        }

        // 先檢查是否已有未完成或損毀紀錄，避免無聲覆蓋或在失敗時耗費多餘雜湊計算。
        switch session.pendingSendStore.inspectCleanupProtection() {
        case .none:
            break
        case .preserve:
            if case .pending(let existing) = session.pendingSendStore.load(), !existing.isAllConfirmed {
                error = PendingSendStoreError.existingUnfinished(
                    batchID: existing.batchID,
                    remainingCount: existing.remainingCount
                ).localizedDescription
                return false
            }
        case .unreadable:
            error = "偵測到無法讀取或已損毀的續傳紀錄，請先確認或放棄後再開始新傳送。"
            return false
        }

        let items: [PendingSendItem]
        do {
            items = try await Task.detached(priority: .userInitiated) {
                try Self.buildPendingItemsOnBackground(from: inputs)
            }.value
        } catch {
            self.error = "未能讀取所選檔案，請關閉後重新確認相片。"
            return false
        }

        do {
            let record = try session.pendingSendStore.create(items: items, replacingExisting: false)
            apply(record: record)
            return true
        } catch {
            self.error = Self.saveFailure
            return false
        }
    }

    nonisolated private static func buildPendingItemsOnBackground(
        from inputs: [PendingPlanItemInput]
    ) throws -> [PendingSendItem] {
        var result: [PendingSendItem] = []
        result.reserveCapacity(inputs.count)

        for input in inputs {
            let originalDigest: SyncFileDigest
            do {
                originalDigest = try SyncPayloadBuilder.computeSHA256AndByteCount(forFileAt: input.originalURL)
            } catch {
                throw SyncError.missingLocalFile(input.originalFilename)
            }

            if input.variant == .processed {
                guard let processedFilename = input.processedFilename,
                      let processedURL = input.processedURL else {
                    throw SyncError.missingLocalFile("\(input.photoID.uuidString)-processed")
                }
                let processedDigest: SyncFileDigest
                do {
                    processedDigest = try SyncPayloadBuilder.computeSHA256AndByteCount(forFileAt: processedURL)
                } catch {
                    throw SyncError.missingLocalFile(processedFilename)
                }
                result.append(PendingSendItem(
                    photoID: input.photoID,
                    variant: .processed,
                    originalFilename: input.originalFilename,
                    originalSHA256: originalDigest.sha256,
                    processedFilename: processedFilename,
                    processedSHA256: processedDigest.sha256,
                    processedFingerprint: input.processedFingerprint,
                    byteCount: processedDigest.byteCount,
                    confirmed: false
                ))
            } else {
                result.append(PendingSendItem(
                    photoID: input.photoID,
                    variant: .original,
                    originalFilename: input.originalFilename,
                    originalSHA256: originalDigest.sha256,
                    byteCount: originalDigest.byteCount,
                    confirmed: false
                ))
            }
        }
        return result
    }

    private func loadAndValidatePendingRecord(session: FrameSync) async -> PendingSendRecord? {
        guard let loadedRecord = pendingRecord, matchesPendingBatch(in: session) else { return nil }

        var selectionsToValidate: [SyncPhotoSelection] = []
        var missingSelectionReasons: [UUID: String] = [:]

        for item in loadedRecord.unconfirmedItems {
            if let selection = item.syncSelection {
                selectionsToValidate.append(selection)
            } else {
                missingSelectionReasons[item.photoID] = item.variant == .processed
                    ? "遺失已選修圖檔紀錄。"
                    : "遺失原相檔紀錄。"
            }
        }

        if !selectionsToValidate.isEmpty {
            let prepared = await SyncPayloadBuilder.prepareValidatedBatch(
                selections: selectionsToValidate,
                storage: session.sync.libraryStore.storage
            )
            for issue in prepared.issues {
                switch issue.kind {
                case .missingFile: missingSelectionReasons[issue.photoID] = "找不到檔案"
                case .fileChanged: missingSelectionReasons[issue.photoID] = "檔案已變更"
                }
            }
        }

        guard !Task.isCancelled, pendingRecord == loadedRecord, matchesPendingBatch(in: session) else { return nil }
        var currentRecord = loadedRecord
        // A previously unavailable file can become readable again. Only remove
        // its warning after rechecking the saved SHA, never by changing variant.
        if loadedRecord.invalidItems.contains(where: { missingSelectionReasons[$0.photoID] == nil }) {
            var items = loadedRecord.items
            for index in items.indices where !items[index].confirmed {
                items[index].invalidReason = missingSelectionReasons[items[index].photoID]
            }
            do {
                currentRecord = try session.pendingSendStore.create(
                    items: items, batchID: loadedRecord.batchID, createdAt: loadedRecord.createdAt, replacingExisting: true
                )
            } catch {
                self.error = Self.saveFailure
                return nil
            }
        } else if !missingSelectionReasons.isEmpty {
            do {
                currentRecord = try session.pendingSendStore.markInvalid(missingSelectionReasons)
            } catch {
                self.error = Self.saveFailure
                return nil
            }
        }

        apply(record: currentRecord)
        return currentRecord
    }

    private func performPendingNearbySend(destination: SyncDestination, session: FrameSync) async {
        guard case .nearbyPeer = destination else {
            error = "續傳批次只支援附近裝置傳送，請揀選目標裝置。"
            return
        }
        guard session.receipt == nil else {
            error = "請先完成接收，再重新傳送。"
            return
        }

        guard let currentRecord = await loadAndValidatePendingRecord(session: session) else {
            return
        }

        guard session.receipt == nil, !session.sendingNearby else {
            error = "附近傳送正在使用中，請先完成目前的傳送或接收。"
            return
        }
        let validSelections = currentRecord.validUnconfirmedItems.compactMap(\.syncSelection)
        guard !validSelections.isEmpty else {
            if let firstInvalid = currentRecord.invalidItems.first?.invalidReason {
                error = firstInvalid
            } else if currentRecord.isAllConfirmed {
                do {
                    try session.pendingSendStore.clear()
                    pendingRecord = nil
                    confirmed = total
                    remaining = []
                    invalidReasons = [:]
                    error = nil
                } catch {
                    self.error = Self.saveFailure
                }
            } else {
                error = "沒有可傳送的有效相片。"
            }
            return
        }

        var persistenceErrorDuringSend: String?
        var sendTask: Task<SyncState, Never>?
        var disconnectTask: Task<Void, Never>?
        session.beginNearbySend(count: validSelections.count)
        session.activePendingPhotoIDs = Set(validSelections.map(\.photoID))
        session.onPendingSendConfirmed = { [weak self] updatedRecord in
            guard updatedRecord.batchID == currentRecord.batchID else { return }
            self?.apply(record: updatedRecord)
        }
        session.onPendingSendPersistenceError = { _ in
            if persistenceErrorDuringSend == nil {
                persistenceErrorDuringSend = Self.sendSaveFailure
            }
            sendTask?.cancel()
            if disconnectTask == nil {
                disconnectTask = Task { @MainActor in
                    session.nearby.disconnect()
                }
            }
        }

        defer {
            disconnectTask?.cancel()
            session.activePendingPhotoIDs = nil
            session.onPendingSendConfirmed = nil
            session.onPendingSendPersistenceError = nil
            session.endNearbySend()
        }

        let task = Task { @MainActor in
            await session.sync.send(
                selections: validSelections,
                via: .nearby,
                to: destination
            )
        }
        sendTask = task

        let outcome = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }

        if let persistenceErrorDuringSend {
            if case .pending(let latest) = session.pendingSendStore.load() {
                apply(record: latest)
            }
            error = persistenceErrorDuringSend
            return
        }

        switch outcome {
        case .confirmedByPeer(_, let count, _) where count == validSelections.count:
            do {
                var latestRecord = currentRecord
                for selection in validSelections {
                    if let sha = selection.expectedSHA256 {
                        latestRecord = try session.pendingSendStore.markConfirmed(
                            photoID: selection.photoID,
                            sha256: sha
                        )
                    }
                }
                if case .pending(let refreshed) = session.pendingSendStore.load() {
                    latestRecord = refreshed
                }
                if latestRecord.isAllConfirmed {
                    try session.pendingSendStore.clear()
                    pendingRecord = nil
                    total = latestRecord.totalCount
                    confirmed = latestRecord.confirmedCount
                    remaining = []
                    invalidReasons = [:]
                    error = nil
                } else {
                    apply(record: latestRecord)
                    error = latestRecord.invalidItems.first?.invalidReason
                        ?? "已確認 \(latestRecord.confirmedCount) 張，尚有 \(latestRecord.remainingCount) 張檔案遺失或已變更。"
                }
            } catch {
                self.error = Self.saveFailure
            }

        case .failed(let reason, _, let successes):
            let validByID = Dictionary(uniqueKeysWithValues: validSelections.map { ($0.photoID, $0) })
            for photoID in successes {
                if let selection = validByID[photoID], let sha = selection.expectedSHA256 {
                    do {
                        _ = try session.pendingSendStore.markConfirmed(photoID: photoID, sha256: sha)
                    } catch {
                        persistenceErrorDuringSend = Self.sendSaveFailure
                        break
                    }
                }
            }
            if case .pending(let latest) = session.pendingSendStore.load() {
                apply(record: latest)
            }
            error = persistenceErrorDuringSend ?? reason

        case .unavailable(let reason):
            if case .pending(let latest) = session.pendingSendStore.load() {
                apply(record: latest)
            }
            error = reason

        default:
            if case .pending(let latest) = session.pendingSendStore.load() {
                apply(record: latest)
            }
            error = "尚未收到確認，請檢查連線後再試。"
        }
    }

    private func sendViaICloud(
        plan: SendPlan,
        session: FrameSync,
        destination: SyncDestination
    ) async {
        let selected = plan.selectedEdits
        let library = session.sync.libraryStore

        // Core takes one variant override per batch. Send adjacent choices in
        // library order on the same connection.
        while let first = remaining.first {
            let edited = selected[first] != nil
            let ids = Array(remaining.prefix { (selected[$0] != nil) == edited })
            if edited {
                for id in ids {
                    guard library.aiSettings.masterEnabled || plan.usingExistingEdits,
                          let photo = selected[id], let filename = photo.processedFilename,
                          library.photos.contains(photo), library.storage.processedFileExists(filename: filename) else {
                        error = "修圖設定或版本已更改，或檔案已遺失。請關閉後重新確認相片。"
                        return
                    }
                }
            }
            let outcome = await session.sync.send(
                photoIDs: ids, via: .iCloudDrive, to: destination, variantOverride: edited ? .processed : .original
            )
            switch outcome {
            case .uploadedToICloud(let count, _) where count == ids.count:
                confirmed += count
            case .queued(let count) where count == ids.count:
                queued += count
            case .failed(let reason, _, _):
                // A partial iCloud write has no published manifest. Its whole
                // batch needs retrying.
                error = reason
                return
            case .unavailable(let reason):
                error = reason
                return
            default:
                error = "尚未收到確認，請檢查連線後再試。"
                return
            }
            let sentIDs = Set(ids)
            remaining.removeAll { sentIDs.contains($0) }
        }
    }
}
