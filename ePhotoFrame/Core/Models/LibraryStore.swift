import Foundation
import Observation
import PhotosUI
import SwiftUI

/// 匯入原相時的原始資料包裝。
public struct ImportedPhotoInput: Sendable {
    public let data: Data
    public let preferredExtension: String?

    public init(data: Data, preferredExtension: String? = nil) {
        self.data = data
        self.preferredExtension = preferredExtension
    }
}

public enum LibraryStoreError: LocalizedError, Equatable, Sendable {
    case noValidImages
    case photoNotFound(UUID)

    public var errorDescription: String? {
        switch self {
        case .noValidImages:
            return "未有可匯入的有效相片。"
        case .photoNotFound:
            return "找不到指定的相片。"
        }
    }
}

private struct LibrarySnapshot: Equatable, Sendable {
    let photos: [Photo]
    let selectedPhotoID: UUID?
    let aiSettings: AISettings
}

/// 管理相片庫狀態、逐張／批量 AI 設定、復原／重做及本機落盤。
@MainActor
@Observable
public final class LibraryStore {
    public static let maxUndoHistory = 50

    public private(set) var photos: [Photo]
    public private(set) var selectedPhotoID: UUID?
    public private(set) var aiSettings: AISettings
    public private(set) var storageError: String?

    public let storage: any PhotoStoring

    private var undoStack: [LibrarySnapshot] = []
    private var redoStack: [LibrarySnapshot] = []
    private var legacyClassificationTask: Task<Void, Never>?

    public init(storage: any PhotoStoring = PhotoStorage()) {
        self.storage = storage
        let loadResult = storage.load()
        self.photos = loadResult.manifest.photos
        self.aiSettings = loadResult.manifest.aiSettings
        self.storageError = loadResult.recoveryError

        if let savedID = loadResult.manifest.selectedPhotoID,
           loadResult.manifest.photos.contains(where: { $0.id == savedID }) {
            self.selectedPhotoID = savedID
        } else {
            self.selectedPhotoID = loadResult.manifest.photos.first?.id
        }

        // 啟動時只於正常載入後清理舊 session 遺留的孤立檔案及分類舊版修圖來源；損毀復原時保留既有相片檔以便人工檢查。
        if loadResult.recoveryError == nil {
            cleanupOrphanedStorageFiles()
            scheduleLegacyProcessedOriginClassification()
        }
    }

    func waitForLegacyClassification() async {
        await legacyClassificationTask?.value
    }

    public var selectedPhoto: Photo? {
        guard let selectedPhotoID else { return nil }
        return photos.first { $0.id == selectedPhotoID }
    }

    public var selectedIndex: Int? {
        guard let selectedPhotoID else { return nil }
        return photos.firstIndex { $0.id == selectedPhotoID }
    }

    public var canUndo: Bool {
        !undoStack.isEmpty
    }

    public var canRedo: Bool {
        !redoStack.isEmpty
    }

    public var undoCount: Int {
        undoStack.count
    }

    public var redoCount: Int {
        redoStack.count
    }

    public func clearStorageError() {
        storageError = nil
    }

    // MARK: - 匯入與移除

    @discardableResult
    public func add(pickerItems: [PhotosPickerItem]) async throws -> [Photo] {
        var inputs: [ImportedPhotoInput] = []
        inputs.reserveCapacity(pickerItems.count)

        for item in pickerItems {
            if let data = try await item.loadTransferable(type: Data.self), !data.isEmpty {
                let ext = item.supportedContentTypes.first?.preferredFilenameExtension
                inputs.append(ImportedPhotoInput(data: data, preferredExtension: ext))
            }
        }

        guard !inputs.isEmpty else {
            throw LibraryStoreError.noValidImages
        }
        return try add(images: inputs)
    }

    @discardableResult
    public func add(imageDataList: [Data]) throws -> [Photo] {
        let inputs = imageDataList.map { ImportedPhotoInput(data: $0) }
        return try add(images: inputs)
    }

    @discardableResult
    public func add(images: [ImportedPhotoInput]) throws -> [Photo] {
        guard !images.isEmpty else {
            throw LibraryStoreError.noValidImages
        }

        var newlyCreated: [Photo] = []
        newlyCreated.reserveCapacity(images.count)

        for input in images {
            let photoID = UUID()
            let originalFilename = try storage.saveOriginal(
                data: input.data,
                preferredExtension: input.preferredExtension,
                id: photoID
            )
            let photo = Photo(
                id: photoID,
                createdAt: Date(),
                originalFilename: originalFilename,
                processedFilename: nil,
                processedFingerprint: nil,
                options: aiSettings.batchOptions,
                isCustomized: false
            )
            newlyCreated.append(photo)
        }

        recordUndoSnapshot()
        photos.append(contentsOf: newlyCreated)
        if selectedPhotoID == nil || !photos.contains(where: { $0.id == selectedPhotoID }) {
            selectedPhotoID = newlyCreated.first?.id ?? photos.first?.id
        }
        persistAndCleanup()
        return newlyCreated
    }

    public func remove(id: UUID) {
        guard let index = photos.firstIndex(where: { $0.id == id }) else { return }

        recordUndoSnapshot()
        photos.remove(at: index)

        if selectedPhotoID == id {
            if photos.isEmpty {
                selectedPhotoID = nil
            } else {
                let clampedIndex = min(index, photos.count - 1)
                selectedPhotoID = photos[clampedIndex].id
            }
        }

        persistAndCleanup()
        PoseCandidateStore.discardRuns(forPhotoID: id, in: storage.baseDirectory)
    }

    public func removeSelected() {
        guard let selectedPhotoID else { return }
        remove(id: selectedPhotoID)
    }

    // MARK: - 選取瀏覽

    public func select(id: UUID?) {
        guard let id else {
            if selectedPhotoID != nil {
                selectedPhotoID = nil
                persistOnly()
            }
            return
        }
        guard photos.contains(where: { $0.id == id }) else { return }
        if selectedPhotoID != id {
            selectedPhotoID = id
            persistOnly()
        }
    }

    public func select(at index: Int) {
        guard !photos.isEmpty else {
            select(id: nil)
            return
        }
        let clamped = min(max(0, index), photos.count - 1)
        select(id: photos[clamped].id)
    }

    public func selectNext() {
        guard !photos.isEmpty else { return }
        let current = selectedIndex ?? 0
        let nextIndex = (current + 1) % photos.count
        select(id: photos[nextIndex].id)
    }

    public func selectPrevious() {
        guard !photos.isEmpty else { return }
        let current = selectedIndex ?? 0
        let prevIndex = (current - 1 + photos.count) % photos.count
        select(id: photos[prevIndex].id)
    }

    // MARK: - AI 開關設定

    public func setOption(photo id: UUID, option: EnhancementOptionKind, value: Bool) {
        guard option == .pose else { return }
        guard let index = photos.firstIndex(where: { $0.id == id }) else { return }

        var updated = photos[index]
        updated.options[option] = value
        updated.isCustomized = true

        guard updated != photos[index] else { return }
        recordUndoSnapshot()
        photos[index] = updated
        persistAndCleanup()
        PoseCandidateStore.discardRuns(forPhotoID: id, in: storage.baseDirectory)
    }

    /// 設定單張相片的「自然修姿」開關及多選組合，並標記為已個別設定。若 styles 為空集則視同關閉並保留上一次非空組合。
    public func setPose(photo id: UUID, enabled: Bool, styles: Set<PoseStyle>) {
        guard let index = photos.firstIndex(where: { $0.id == id }) else { return }

        var updated = photos[index]
        let resolved = Self.resolvedPose(
            enabled: enabled,
            styles: styles,
            fallback: updated.options.poseStyles
        )
        updated.options.pose = resolved.pose
        updated.options.poseStyles = resolved.styles

        guard updated.options != photos[index].options else { return }
        updated.isCustomized = true
        recordUndoSnapshot()
        photos[index] = updated
        persistAndCleanup()
        PoseCandidateStore.discardRuns(forPhotoID: id, in: storage.baseDirectory)
    }

    /// 設定單張相片的「自然修姿」開關及互斥意圖檔位，並標記為已個別設定。
    public func setPoseIntent(photo id: UUID, enabled: Bool, intent: PoseIntent) {
        guard let index = photos.firstIndex(where: { $0.id == id }) else { return }

        var updated = photos[index]
        updated.options.pose = enabled
        updated.options.poseIntent = intent

        guard updated.options != photos[index].options else { return }
        updated.isCustomized = true
        recordUndoSnapshot()
        photos[index] = updated
        persistAndCleanup()
        PoseCandidateStore.discardRuns(forPhotoID: id, in: storage.baseDirectory)
    }

    /// 批量套用單項修圖設定。預設只套用至未個別設定的相片，並回傳被略過的已個別設定相片數。
    @discardableResult
    public func applyToAll(
        _ option: EnhancementOptionKind,
        value: Bool,
        overrideCustomized: Bool = false
    ) -> Int {
        guard option == .pose else { return 0 }
        return applyBatchOptionsMutation(overrideCustomized: overrideCustomized) { options in
            options[option] = value
        }
    }

    /// 批量套用「自然修姿」開關及多選組合。預設略過已個別設定的相片並更新 batchOptions；若 styles 為空集則視同關閉並保留上次非空組合。
    @discardableResult
    public func applyPoseToAll(
        enabled: Bool,
        styles: Set<PoseStyle>,
        overrideCustomized: Bool = false
    ) -> Int {
        applyBatchOptionsMutation(overrideCustomized: overrideCustomized) { options in
            let resolved = Self.resolvedPose(
                enabled: enabled,
                styles: styles,
                fallback: options.poseStyles
            )
            options.pose = resolved.pose
            options.poseStyles = resolved.styles
        }
    }

    /// 批量套用「自然修姿」開關及互斥意圖檔位。預設略過已個別設定的相片並回傳略過數，同時更新 `batchOptions`。
    @discardableResult
    public func applyPoseIntentToAll(
        enabled: Bool,
        intent: PoseIntent,
        overrideCustomized: Bool = false
    ) -> Int {
        applyBatchOptionsMutation(overrideCustomized: overrideCustomized) { options in
            options.pose = enabled
            options.poseIntent = intent
        }
    }

    @discardableResult
    private func applyBatchOptionsMutation(
        overrideCustomized: Bool,
        mutate: (inout EnhancementOptions) -> Void
    ) -> Int {
        var skippedCount = 0
        var updatedPhotos = photos
        var anyPhotoChanged = false

        for index in updatedPhotos.indices {
            if updatedPhotos[index].isCustomized && !overrideCustomized {
                skippedCount += 1
                continue
            }
            var candidate = updatedPhotos[index].options
            mutate(&candidate)
            if candidate != updatedPhotos[index].options {
                updatedPhotos[index].options = candidate
                anyPhotoChanged = true
            }
        }

        var updatedSettings = aiSettings
        var candidateBatch = updatedSettings.batchOptions
        mutate(&candidateBatch)
        let batchChanged = candidateBatch != updatedSettings.batchOptions
        updatedSettings.batchOptions = candidateBatch

        if anyPhotoChanged || batchChanged {
            recordUndoSnapshot()
            photos = updatedPhotos
            aiSettings = updatedSettings
            persistAndCleanup()
            PoseCandidateStore.cleanupInvalidRuns(
                validPhotos: photos,
                masterEnabled: aiSettings.masterEnabled,
                in: storage.baseDirectory
            )
        }

        return skippedCount
    }

    private static func resolvedPose(
        enabled: Bool,
        styles: Set<PoseStyle>,
        fallback: Set<PoseStyle>
    ) -> (pose: Bool, styles: Set<PoseStyle>) {
        if styles.isEmpty {
            let preserved = fallback.isEmpty ? Set([PoseStyle.posture]) : fallback
            return (false, preserved)
        }
        return (enabled, styles)
    }

    public func setMaster(_ enabled: Bool) {
        guard aiSettings.masterEnabled != enabled else { return }
        recordUndoSnapshot()
        aiSettings.masterEnabled = enabled
        persistOnly()
        PoseCandidateStore.cleanupInvalidRuns(
            validPhotos: photos,
            masterEnabled: aiSettings.masterEnabled,
            in: storage.baseDirectory
        )
    }

    // MARK: - AI 處理版本與同步接收寫回

    /// 寫入經本機頭面保護管線驗證的自然修姿成果；須待 `library.json` 成功落盤後才發佈新引用並清理舊檔。
    public func commitProtectedPoseResult(
        photoID: UUID,
        processedFilename: String,
        fingerprint: String,
        signature: String
    ) throws {
        guard let index = photos.firstIndex(where: { $0.id == photoID }) else {
            throw LibraryStoreError.photoNotFound(photoID)
        }

        var updatedPhotos = photos
        updatedPhotos[index].processedFilename = processedFilename
        updatedPhotos[index].processedFingerprint = fingerprint
        updatedPhotos[index].processedOrigin = .protectedPose(signature: signature)

        let manifest = LibraryManifest(
            schemaVersion: LibraryManifest.currentSchemaVersion,
            selectedPhotoID: selectedPhotoID,
            aiSettings: aiSettings,
            photos: updatedPhotos
        )

        do {
            try storage.save(manifest)
        } catch {
            // 寫入失敗時保留原有引用與復原堆疊，並只以原有引用清理未被保護的新檔。
            cleanupOrphanedStorageFiles()
            throw error
        }

        photos = updatedPhotos
        cleanupOrphanedStorageFiles()
    }

    /// 寫入經本機頭面保護管線驗證的自然修姿成果；儲存失敗時保留原有資料並記錄錯誤訊息。
    public func attachProtectedPoseResult(
        photoID: UUID,
        processedFilename: String,
        fingerprint: String,
        signature: String
    ) {
        do {
            try commitProtectedPoseResult(
                photoID: photoID,
                processedFilename: processedFilename,
                fingerprint: fingerprint,
                signature: signature
            )
        } catch LibraryStoreError.photoNotFound {
            return
        } catch {
            storageError = "儲存相片庫設定時發生錯誤：\(error.localizedDescription)"
        }
    }

    /// 寫入同步收件的處理版本並標記為 `.received`（僅供 SyncCoordinator 收件呼叫）。
    public func attachProcessedResult(
        photoID: UUID,
        processedFilename: String,
        fingerprint: String
    ) {
        guard let index = photos.firstIndex(where: { $0.id == photoID }) else { return }
        photos[index].processedFilename = processedFilename
        photos[index].processedFingerprint = fingerprint
        photos[index].processedOrigin = .received
        persistAndCleanup()
    }

    // MARK: - 復原／重做

    public func undo() {
        guard let previous = undoStack.popLast() else { return }
        let current = currentSnapshot()
        redoStack.append(current)
        if redoStack.count > Self.maxUndoHistory {
            redoStack.removeFirst(redoStack.count - Self.maxUndoHistory)
        }
        applySnapshot(previous)
        persistAndCleanup()
        PoseCandidateStore.cleanupInvalidRuns(
            validPhotos: photos,
            masterEnabled: aiSettings.masterEnabled,
            in: storage.baseDirectory
        )
    }

    public func redo() {
        guard let next = redoStack.popLast() else { return }
        let current = currentSnapshot()
        undoStack.append(current)
        if undoStack.count > Self.maxUndoHistory {
            undoStack.removeFirst(undoStack.count - Self.maxUndoHistory)
        }
        applySnapshot(next)
        persistAndCleanup()
        PoseCandidateStore.cleanupInvalidRuns(
            validPhotos: photos,
            masterEnabled: aiSettings.masterEnabled,
            in: storage.baseDirectory
        )
    }

    // MARK: - 輔助方法

    public func referencedFilenames() -> (originals: Set<String>, processed: Set<String>) {
        var originals: Set<String> = []
        var processed: Set<String> = []

        func collect(from photoList: [Photo]) {
            for photo in photoList {
                originals.insert(photo.originalFilename)
                if let proc = photo.processedFilename {
                    processed.insert(proc)
                }
            }
        }

        collect(from: photos)
        for snapshot in undoStack {
            collect(from: snapshot.photos)
        }
        for snapshot in redoStack {
            collect(from: snapshot.photos)
        }
        return (originals, processed)
    }

    private func currentSnapshot() -> LibrarySnapshot {
        LibrarySnapshot(
            photos: photos,
            selectedPhotoID: selectedPhotoID,
            aiSettings: aiSettings
        )
    }

    private func recordUndoSnapshot() {
        undoStack.append(currentSnapshot())
        if undoStack.count > Self.maxUndoHistory {
            undoStack.removeFirst(undoStack.count - Self.maxUndoHistory)
        }
        redoStack.removeAll()
    }

    private func applySnapshot(_ snapshot: LibrarySnapshot) {
        photos = snapshot.photos
        aiSettings = snapshot.aiSettings
        if let id = snapshot.selectedPhotoID,
           snapshot.photos.contains(where: { $0.id == id }) {
            selectedPhotoID = id
        } else {
            selectedPhotoID = snapshot.photos.first?.id
        }
    }

    private func persistOnly() {
        let manifest = LibraryManifest(
            schemaVersion: LibraryManifest.currentSchemaVersion,
            selectedPhotoID: selectedPhotoID,
            aiSettings: aiSettings,
            photos: photos
        )
        do {
            try storage.save(manifest)
        } catch {
            storageError = "儲存相片庫設定時發生錯誤：\(error.localizedDescription)"
        }
    }

    private func persistAndCleanup() {
        persistOnly()
        cleanupOrphanedStorageFiles()
    }

    private func cleanupOrphanedStorageFiles() {
        let refs = referencedFilenames()
        storage.cleanupUnreferencedFiles(
            referencedOriginals: refs.originals,
            referencedProcessed: refs.processed
        )
    }

    // MARK: - 舊資料一次性來源分類

    private struct LegacyClassificationCandidate: Sendable {
        let photoID: UUID
        let processedFilename: String
        let processedFingerprint: String?
        let fileURL: URL
    }

    private func scheduleLegacyProcessedOriginClassification() {
        let candidates: [LegacyClassificationCandidate] = photos.compactMap { photo in
            guard photo.processedOrigin == nil,
                  let filename = photo.processedFilename,
                  !filename.isEmpty else {
                return nil
            }
            return LegacyClassificationCandidate(
                photoID: photo.id,
                processedFilename: filename,
                processedFingerprint: photo.processedFingerprint,
                fileURL: storage.processedURL(for: filename)
            )
        }
        guard !candidates.isEmpty else { return }

        legacyClassificationTask = Task { [weak self] in
            let classified: [(photoID: UUID, processedFilename: String, origin: ProcessedOrigin)] =
                await Task.detached(priority: .utility) {
                    var results: [(UUID, String, ProcessedOrigin)] = []
                    for candidate in candidates {
                        if Task.isCancelled { break }
                        guard let digest = try? SyncPayloadBuilder.computeSHA256AndByteCount(
                            forFileAt: candidate.fileURL
                        ) else {
                            // 檔案缺失或無法讀取時保持 nil，不作預設標記。
                            continue
                        }
                        let origin: ProcessedOrigin = (digest.sha256 == candidate.processedFingerprint?.lowercased())
                            ? .received
                            : .legacyLocal
                        results.append((candidate.photoID, candidate.processedFilename, origin))
                    }
                    return results
                }.value

            guard !Task.isCancelled, let self else { return }
            self.applyLegacyProcessedOriginClassification(classified)
        }
    }

    private func applyLegacyProcessedOriginClassification(
        _ classified: [(photoID: UUID, processedFilename: String, origin: ProcessedOrigin)]
    ) {
        guard !classified.isEmpty else { return }
        var didChange = false
        for entry in classified {
            guard let index = photos.firstIndex(where: { $0.id == entry.photoID }),
                  photos[index].processedOrigin == nil,
                  photos[index].processedFilename == entry.processedFilename else {
                continue
            }
            photos[index].processedOrigin = entry.origin
            didChange = true
        }
        if didChange {
            persistOnly()
        }
    }
}
