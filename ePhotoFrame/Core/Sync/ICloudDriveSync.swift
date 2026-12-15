import Foundation
import Observation

/// 單個 iCloud 檔案的同步狀態快照（從 `NSMetadataItem` 或 `URLResourceValues` 萃取）。
public struct ICloudFileMetadata: Equatable, Sendable {
    public enum DownloadingStatus: Equatable, Sendable {
        case current
        case downloaded
        case notDownloaded
        case unknown
    }

    public let url: URL
    public let isUploaded: Bool
    public let uploadingError: String?
    public let downloadingStatus: DownloadingStatus
    public let downloadingError: String?

    public init(
        url: URL,
        isUploaded: Bool,
        uploadingError: String? = nil,
        downloadingStatus: DownloadingStatus = .current,
        downloadingError: String? = nil
    ) {
        self.url = url
        self.isUploaded = isUploaded
        self.uploadingError = uploadingError
        self.downloadingStatus = downloadingStatus
        self.downloadingError = downloadingError
    }
}

/// 抽象化底層 iCloud 容器與 `NSFileCoordinator` 操作，方便於無真機權限的模擬器測試中注入暫存目錄。
public protocol ICloudContainerDriver: Sendable {
    var usesMetadataQuery: Bool { get }
    func resolveContainerURL(identifier: String?) async -> URL?
    func isUserSignedIntoICloud() -> Bool
    func createDirectoryIfNeeded(at url: URL) async throws
    func writeFileCoordinated(_ data: Data, to url: URL) async throws
    func readFileCoordinated(at url: URL) async throws -> Data
    func listFiles(in directoryURL: URL) async throws -> [URL]
    func metadata(for url: URL) async -> ICloudFileMetadata?
    func startDownloadingItem(at url: URL) async throws
}

/// 使用真實 `FileManager`、`NSFileCoordinator` 與背景執行緒查詢的 iCloud Drive 實作。
public final class LiveICloudContainerDriver: ICloudContainerDriver, @unchecked Sendable {
    public let usesMetadataQuery: Bool

    public init(usesMetadataQuery: Bool = true) {
        self.usesMetadataQuery = usesMetadataQuery
    }

    /// 依 Apple 官方建議，於背景執行緒呼叫 `FileManager.url(forUbiquityContainerIdentifier:)`。
    public func resolveContainerURL(identifier: String?) async -> URL? {
        await Task.detached(priority: .utility) {
            FileManager.default.url(forUbiquityContainerIdentifier: identifier)
        }.value
    }

    public func isUserSignedIntoICloud() -> Bool {
        FileManager.default.ubiquityIdentityToken != nil
    }

    public func createDirectoryIfNeeded(at url: URL) async throws {
        try await Task.detached(priority: .utility) {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }.value
    }

    public func writeFileCoordinated(_ data: Data, to url: URL) async throws {
        try await Task.detached(priority: .utility) {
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
            if let coordinatorError {
                throw coordinatorError
            }
            if let writeError {
                throw writeError
            }
        }.value
    }

    public func readFileCoordinated(at url: URL) async throws -> Data {
        try await Task.detached(priority: .utility) {
            var coordinatorError: NSError?
            var readError: Error?
            var loadedData: Data?
            let coordinator = NSFileCoordinator(filePresenter: nil)
            coordinator.coordinate(readingItemAt: url, options: [], error: &coordinatorError) { targetURL in
                do {
                    loadedData = try Data(contentsOf: targetURL)
                } catch {
                    readError = error
                }
            }
            if let coordinatorError {
                throw coordinatorError
            }
            if let readError {
                throw readError
            }
            guard let loadedData else {
                throw SyncError.missingLocalFile(url.lastPathComponent)
            }
            return loadedData
        }.value
    }

    public func listFiles(in directoryURL: URL) async throws -> [URL] {
        try await Task.detached(priority: .utility) {
            guard FileManager.default.fileExists(atPath: directoryURL.path) else {
                return []
            }
            return try FileManager.default.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
        }.value
    }

    public func metadata(for url: URL) async -> ICloudFileMetadata? {
        await Task.detached(priority: .utility) {
            var mutableURL = url
            mutableURL.removeCachedResourceValue(forKey: .ubiquitousItemIsUploadedKey)
            mutableURL.removeCachedResourceValue(forKey: .ubiquitousItemUploadingErrorKey)
            mutableURL.removeCachedResourceValue(forKey: .ubiquitousItemDownloadingStatusKey)
            mutableURL.removeCachedResourceValue(forKey: .ubiquitousItemDownloadingErrorKey)

            let keys: Set<URLResourceKey> = [
                .ubiquitousItemIsUploadedKey,
                .ubiquitousItemUploadingErrorKey,
                .ubiquitousItemDownloadingStatusKey,
                .ubiquitousItemDownloadingErrorKey
            ]
            guard let values = try? mutableURL.resourceValues(forKeys: keys) else {
                return nil
            }

            let isUploaded = values.ubiquitousItemIsUploaded ?? false
            let uploadingError = values.ubiquitousItemUploadingError?.localizedDescription
            let downloadingError = values.ubiquitousItemDownloadingError?.localizedDescription

            let status: ICloudFileMetadata.DownloadingStatus
            switch values.ubiquitousItemDownloadingStatus {
            case .current:
                status = .current
            case .downloaded:
                status = .downloaded
            case .notDownloaded:
                status = .notDownloaded
            default:
                status = FileManager.default.fileExists(atPath: url.path) ? .current : .unknown
            }

            return ICloudFileMetadata(
                url: url,
                isUploaded: isUploaded,
                uploadingError: uploadingError,
                downloadingStatus: status,
                downloadingError: downloadingError
            )
        }.value
    }

    public func startDownloadingItem(at url: URL) async throws {
        try await Task.detached(priority: .utility) {
            try FileManager.default.startDownloadingUbiquitousItem(at: url)
        }.value
    }
}

/// 透過 iCloud Drive 私有容器的 `Frames/` 資料夾同步相片與 Manifest。
/// - 絕不於主執行緒呼叫 `FileManager.url(forUbiquityContainerIdentifier:)`。
/// - 只有 `NSMetadataUbiquitousItemIsUploadedKey == true` 才回報「已上載到 iCloud」，絕不謊稱對方裝置已收到。
@MainActor
@Observable
public final class ICloudDriveSync: PhotoSyncTransport {
    public static let framesDirectoryName = "Frames"
    public static let defaultUploadPollIntervalNanoseconds: UInt64 = 200_000_000
    public static let defaultUploadPollTimeoutSeconds: TimeInterval = 4.0

    public let kind: SyncTransportKind = .iCloudDrive
    public private(set) var availability: SyncAvailability = .unconfigured(reason: "尚未檢查 iCloud Drive 狀態。")
    public private(set) var isListening: Bool = false
    public private(set) var activeFramesDirectoryURL: URL?

    public var onEvent: (@MainActor (SyncTransportEvent) -> Void)?
    public var onReceivePhoto: (@MainActor (SyncReceivedPhoto) -> SyncImportOutcome)?

    private struct OutboundUploadTracking {
        let transferID: UUID
        let itemCount: Int
        let fileURLs: [URL]
    }

    private let containerIdentifier: String?
    private let driver: any ICloudContainerDriver
    private let uploadPollIntervalNanoseconds: UInt64
    private let uploadPollTimeoutSeconds: TimeInterval

    private var metadataQuery: NSMetadataQuery?
    private var queryObservers: [NSObjectProtocol] = []
    private var latestMetadataByPath: [String: ICloudFileMetadata] = [:]
    private var pendingUploads: [UUID: OutboundUploadTracking] = [:]
    private var processedIncomingManifestKeys: Set<String> = []
    private var sentTransferIDs: Set<UUID> = []

    public init(
        containerIdentifier: String? = nil,
        driver: any ICloudContainerDriver = LiveICloudContainerDriver(),
        uploadPollIntervalNanoseconds: UInt64 = ICloudDriveSync.defaultUploadPollIntervalNanoseconds,
        uploadPollTimeoutSeconds: TimeInterval = ICloudDriveSync.defaultUploadPollTimeoutSeconds
    ) {
        self.containerIdentifier = containerIdentifier
        self.driver = driver
        self.uploadPollIntervalNanoseconds = uploadPollIntervalNanoseconds
        self.uploadPollTimeoutSeconds = uploadPollTimeoutSeconds
    }

    public static func framesDirectory(in containerURL: URL) -> URL {
        containerURL
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent(framesDirectoryName, isDirectory: true)
    }

    public func checkAvailability() async -> SyncAvailability {
        let containerURL = await driver.resolveContainerURL(identifier: containerIdentifier)
        guard let containerURL else {
            activeFramesDirectoryURL = nil
            let reason = makeUnavailableReason()
            let state = SyncAvailability.unavailable(reason: reason)
            updateAvailability(state)
            return state
        }

        let framesURL = Self.framesDirectory(in: containerURL)
        activeFramesDirectoryURL = framesURL
        let state = SyncAvailability.available
        updateAvailability(state)
        return state
    }

    public func startListening() async {
        let state = await checkAvailability()
        guard case .available = state, let framesURL = activeFramesDirectoryURL else {
            return
        }

        do {
            try await driver.createDirectoryIfNeeded(at: framesURL)
        } catch {
            updateAvailability(.unavailable(reason: "無法建立 iCloud Frames 資料夾：\(error.localizedDescription)"))
            return
        }

        if driver.usesMetadataQuery {
            startMetadataQueryIfNeeded()
        }
        isListening = true
        await scanFramesDirectory()
    }

    public func stopListening() {
        stopMetadataQuery()
        isListening = false
    }

    public func send(batch: SyncTransferBatch, to destination: SyncDestination?) async -> SyncTransportSendOutcome {
        let currentAvailability = await checkAvailability()
        guard case .available = currentAvailability, let framesURL = activeFramesDirectoryURL else {
            if case .unavailable(let reason) = currentAvailability {
                return .unavailable(reason: reason)
            }
            return .unavailable(reason: makeUnavailableReason())
        }

        do {
            try await driver.createDirectoryIfNeeded(at: framesURL)
        } catch {
            let reason = "建立 iCloud Frames 目錄失敗：\(error.localizedDescription)"
            return .failed(
                reason: reason,
                failures: batch.stagedPhotos.map {
                    SyncFailedItem(photoID: $0.item.photoID, filename: $0.item.filename, reason: reason)
                },
                succeededPhotoIDs: []
            )
        }

        sentTransferIDs.insert(batch.payload.transferID)

        let totalCount = batch.stagedPhotos.count
        var writtenPhotoURLs: [URL] = []
        var succeededPhotoIDs: [UUID] = []
        var failures: [SyncFailedItem] = []

        onEvent?(.progress(SyncProgress(
            completedItems: 0,
            totalItems: totalCount,
            currentPhotoID: batch.stagedPhotos.first?.item.photoID,
            currentFilename: batch.stagedPhotos.first?.item.filename
        )))

        for (index, staged) in batch.stagedPhotos.enumerated() {
            do {
                let data = try Data(contentsOf: staged.fileURL)
                let destURL = framesURL.appendingPathComponent(staged.item.filename, isDirectory: false)
                try await driver.writeFileCoordinated(data, to: destURL)
                writtenPhotoURLs.append(destURL)
                succeededPhotoIDs.append(staged.item.photoID)

                onEvent?(.progress(SyncProgress(
                    completedItems: index + 1,
                    totalItems: totalCount,
                    currentPhotoID: staged.item.photoID,
                    currentFilename: staged.item.filename
                )))
            } catch {
                failures.append(SyncFailedItem(
                    photoID: staged.item.photoID,
                    filename: staged.item.filename,
                    reason: "寫入 iCloud 失敗：\(error.localizedDescription)"
                ))
            }
        }

        guard failures.isEmpty else {
            return .failed(
                reason: "寫入 iCloud Drive 時有 \(failures.count) 張相片失敗。",
                failures: failures,
                succeededPhotoIDs: succeededPhotoIDs
            )
        }

        let manifestURL = framesURL.appendingPathComponent(
            "manifest-\(batch.payload.transferID.uuidString).json",
            isDirectory: false
        )
        do {
            let manifestData = try batch.payload.encodedJSONData()
            try await driver.writeFileCoordinated(manifestData, to: manifestURL)
        } catch {
            let allFailures = batch.stagedPhotos.map {
                SyncFailedItem(
                    photoID: $0.item.photoID,
                    filename: $0.item.filename,
                    reason: "寫入 Manifest 失敗：\(error.localizedDescription)"
                )
            }
            return .failed(
                reason: "寫入 iCloud Manifest 失敗：\(error.localizedDescription)",
                failures: allFailures,
                succeededPhotoIDs: []
            )
        }

        let trackedURLs = writtenPhotoURLs + [manifestURL]
        pendingUploads[batch.payload.transferID] = OutboundUploadTracking(
            transferID: batch.payload.transferID,
            itemCount: totalCount,
            fileURLs: trackedURLs
        )
        if driver.usesMetadataQuery {
            startMetadataQueryIfNeeded()
        }

        let verification = await waitForUploadConfirmation(urls: trackedURLs, batch: batch)
        switch verification {
        case .uploaded:
            pendingUploads.removeValue(forKey: batch.payload.transferID)
            return .uploadedToICloud(photoCount: totalCount, uploadedAt: Date())
        case .failed(let reason):
            pendingUploads.removeValue(forKey: batch.payload.transferID)
            let allFailures = batch.stagedPhotos.map {
                SyncFailedItem(photoID: $0.item.photoID, filename: $0.item.filename, reason: reason)
            }
            return .failed(reason: reason, failures: allFailures, succeededPhotoIDs: [])
        case .pending:
            // NSMetadataUbiquitousItemIsUploadedKey 尚未為 true：只能回報排隊中，不可謊稱已上載。
            return .queued(
                totalCount: totalCount,
                reason: "已寫入 Frames/，正等待 iCloud 完成上載（NSMetadataUbiquitousItemIsUploadedKey 尚未為 true）。"
            )
        }
    }

    /// 手動掃描 `Frames/` 內的清單與相片（於啟動或模擬測試時使用）。
    public func scanFramesDirectory() async {
        guard let framesURL = activeFramesDirectoryURL else { return }
        guard let files = try? await driver.listFiles(in: framesURL) else { return }

        var snapshots: [ICloudFileMetadata] = []
        snapshots.reserveCapacity(files.count)
        for fileURL in files {
            if let meta = await driver.metadata(for: fileURL) {
                snapshots.append(meta)
            } else {
                snapshots.append(ICloudFileMetadata(url: fileURL, isUploaded: false, downloadingStatus: .current))
            }
        }
        await processMetadataSnapshots(snapshots)
    }

    /// 處理來自 `NSMetadataQuery` 或測試快照的檔案中繼資料更新。
    public func processMetadataSnapshots(_ snapshots: [ICloudFileMetadata]) async {
        guard let framesURL = activeFramesDirectoryURL else { return }

        for snapshot in snapshots {
            latestMetadataByPath[snapshot.url.standardizedFileURL.path] = snapshot
        }

        evaluatePendingUploads()

        guard isListening else { return }

        let framesPrefix = framesURL.standardizedFileURL.path
        let frameItems = snapshots.filter { item in
            let path = item.url.standardizedFileURL.path
            return path.hasPrefix(framesPrefix + "/") || item.url.deletingLastPathComponent().lastPathComponent == Self.framesDirectoryName
        }

        // 先要求下載尚未在本機的檔案（startDownloadingUbiquitousItem）。
        for item in frameItems where item.downloadingStatus == .notDownloaded {
            try? await driver.startDownloadingItem(at: item.url)
        }

        let manifestItems = frameItems.filter { item in
            let name = item.url.lastPathComponent
            return name.hasPrefix("manifest-") && name.hasSuffix(".json")
        }

        for manifestMeta in manifestItems {
            guard manifestMeta.downloadingStatus != .notDownloaded else {
                continue
            }
            if let err = manifestMeta.downloadingError {
                onEvent?(.receiveError("下載 iCloud Manifest 失敗：\(err)"))
                continue
            }
            await importManifestIfReady(at: manifestMeta.url, in: framesURL)
        }
    }

    // MARK: - Private Helpers

    private enum UploadCheckResult {
        case uploaded
        case pending
        case failed(String)
    }

    private func waitForUploadConfirmation(urls: [URL], batch: SyncTransferBatch) async -> UploadCheckResult {
        let deadline = Date().addingTimeInterval(max(0, uploadPollTimeoutSeconds))

        while true {
            let status = await evaluateUploadStatus(for: urls)
            switch status {
            case .uploaded, .failed:
                return status
            case .pending:
                if Date() >= deadline {
                    return .pending
                }
                let sleepNs = max(10_000_000, uploadPollIntervalNanoseconds)
                try? await Task.sleep(nanoseconds: sleepNs)
                if Task.isCancelled {
                    return .pending
                }
            }
        }
    }

    private func evaluateUploadStatus(for urls: [URL]) async -> UploadCheckResult {
        var allUploaded = true

        for url in urls {
            let pathKey = url.standardizedFileURL.path
            let queryMeta = latestMetadataByPath[pathKey]
            let driverMeta = await driver.metadata(for: url)

            if let err = queryMeta?.uploadingError ?? driverMeta?.uploadingError {
                return .failed("iCloud 上載錯誤：\(err)")
            }

            // 必須明確見證 NSMetadataUbiquitousItemIsUploadedKey 為 true 先算已上載。
            let isUploaded = (queryMeta?.isUploaded ?? false) || (driverMeta?.isUploaded ?? false)
            if !isUploaded {
                allUploaded = false
            }
        }

        return allUploaded ? .uploaded : .pending
    }

    private func evaluatePendingUploads() {
        var completedIDs: [UUID] = []
        for (transferID, tracking) in pendingUploads {
            var allUploaded = true
            for url in tracking.fileURLs {
                let meta = latestMetadataByPath[url.standardizedFileURL.path]
                if let err = meta?.uploadingError {
                    onEvent?(.receiveError("iCloud 上載錯誤：\(err)"))
                    completedIDs.append(transferID)
                    allUploaded = false
                    break
                }
                if meta?.isUploaded != true {
                    allUploaded = false
                }
            }
            if allUploaded {
                completedIDs.append(transferID)
                onEvent?(.iCloudUploadConfirmed(photoCount: tracking.itemCount, uploadedAt: Date()))
            }
        }
        for id in completedIDs {
            pendingUploads.removeValue(forKey: id)
        }
    }

    private func importManifestIfReady(at manifestURL: URL, in framesURL: URL) async {
        let manifestData: Data
        let payload: SyncPayload
        do {
            manifestData = try await driver.readFileCoordinated(at: manifestURL)
            payload = try SyncPayload.decodeJSON(from: manifestData)
        } catch {
            onEvent?(.receiveError("讀取 iCloud Manifest 失敗：\(error.localizedDescription)"))
            return
        }

        if sentTransferIDs.contains(payload.transferID) {
            return
        }

        var allItemsHandled = true
        for item in payload.items {
            let itemKey = "\(payload.transferID.uuidString):\(item.photoID.uuidString):\(item.sha256)"
            if processedIncomingManifestKeys.contains(itemKey) {
                continue
            }

            let photoURL = framesURL.appendingPathComponent(item.filename, isDirectory: false)
            let photoMeta: ICloudFileMetadata?
            if let cachedMeta = latestMetadataByPath[photoURL.standardizedFileURL.path] {
                photoMeta = cachedMeta
            } else {
                photoMeta = await driver.metadata(for: photoURL)
            }

            if let photoMeta {
                if photoMeta.downloadingStatus == .notDownloaded {
                    try? await driver.startDownloadingItem(at: photoURL)
                    allItemsHandled = false
                    continue
                }
                if let err = photoMeta.downloadingError {
                    onEvent?(.receiveError("下載 iCloud 相片「\(item.filename)」失敗：\(err)"))
                    allItemsHandled = false
                    continue
                }
            }

            let fileData: Data
            do {
                fileData = try await driver.readFileCoordinated(at: photoURL)
            } catch {
                try? await driver.startDownloadingItem(at: photoURL)
                allItemsHandled = false
                continue
            }

            let actualSHA = SyncPayload.sha256Hex(for: fileData)
            guard actualSHA == item.sha256.lowercased() else {
                processedIncomingManifestKeys.insert(itemKey)
                onEvent?(.receiveError("iCloud 相片「\(item.filename)」SHA-256 校驗失敗，已拒絕匯入。"))
                continue
            }

            let received = SyncReceivedPhoto(
                payload: payload,
                item: item,
                data: fileData,
                source: .iCloudDrive
            )
            let outcome = onReceivePhoto?(received) ?? .rejected(reason: "尚未連接接收端相片庫。")
            switch outcome {
            case .importedNew, .updatedExisting, .duplicateSkipped:
                processedIncomingManifestKeys.insert(itemKey)
            case .rejected(let reason):
                onEvent?(.receiveError("無法匯入 iCloud 相片「\(item.filename)」：\(reason)"))
                allItemsHandled = false
            }
        }

        if allItemsHandled {
            processedIncomingManifestKeys.insert("manifest:\(payload.transferID.uuidString)")
        }
    }

    private func startMetadataQueryIfNeeded() {
        guard metadataQuery == nil else { return }

        let query = NSMetadataQuery()
        query.searchScopes = [
            NSMetadataQueryUbiquitousDocumentsScope,
            NSMetadataQueryUbiquitousDataScope
        ]
        query.predicate = NSPredicate(format: "%K LIKE '*'", NSMetadataItemFSNameKey)

        let center = NotificationCenter.default
        let finishObserver = center.addObserver(
            forName: .NSMetadataQueryDidFinishGathering,
            object: query,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMetadataQueryNotification()
            }
        }
        let updateObserver = center.addObserver(
            forName: .NSMetadataQueryDidUpdate,
            object: query,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMetadataQueryNotification()
            }
        }

        queryObservers = [finishObserver, updateObserver]
        metadataQuery = query
        query.start()
    }

    private func stopMetadataQuery() {
        for observer in queryObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        queryObservers.removeAll()
        metadataQuery?.stop()
        metadataQuery = nil
    }

    private func handleMetadataQueryNotification() {
        guard let query = metadataQuery else { return }
        query.disableUpdates()
        var snapshots: [ICloudFileMetadata] = []
        if let items = query.results as? [NSMetadataItem] {
            snapshots.reserveCapacity(items.count)
            for item in items {
                guard let url = item.value(forAttribute: NSMetadataItemURLKey) as? URL else {
                    continue
                }
                let isUploaded = (item.value(forAttribute: NSMetadataUbiquitousItemIsUploadedKey) as? Bool) ?? false
                let uploadingError = (item.value(forAttribute: NSMetadataUbiquitousItemUploadingErrorKey) as? NSError)?.localizedDescription
                let downloadingError = (item.value(forAttribute: NSMetadataUbiquitousItemDownloadingErrorKey) as? NSError)?.localizedDescription

                let rawDownloadStatus = item.value(forAttribute: NSMetadataUbiquitousItemDownloadingStatusKey) as? String
                let downloadStatus: ICloudFileMetadata.DownloadingStatus
                switch rawDownloadStatus {
                case NSMetadataUbiquitousItemDownloadingStatusCurrent:
                    downloadStatus = .current
                case NSMetadataUbiquitousItemDownloadingStatusDownloaded:
                    downloadStatus = .downloaded
                case NSMetadataUbiquitousItemDownloadingStatusNotDownloaded:
                    downloadStatus = .notDownloaded
                default:
                    downloadStatus = .unknown
                }

                snapshots.append(ICloudFileMetadata(
                    url: url,
                    isUploaded: isUploaded,
                    uploadingError: uploadingError,
                    downloadingStatus: downloadStatus,
                    downloadingError: downloadingError
                ))
            }
        }
        query.enableUpdates()

        Task { @MainActor [weak self] in
            await self?.processMetadataSnapshots(snapshots)
        }
    }

    private func updateAvailability(_ newAvailability: SyncAvailability) {
        if availability != newAvailability {
            availability = newAvailability
            onEvent?(.availabilityChanged(newAvailability))
        }
    }

    private func makeUnavailableReason() -> String {
        if !driver.isUserSignedIntoICloud() {
            return "未登入 iCloud、未開啟 iCloud Drive，或目前環境（例如模擬器）未具備 iCloud 權限。"
        }
        return "未能存取 iCloud 容器（請確認已設定開發者 Team 與 iCloud Documents 權限）。"
    }
}
