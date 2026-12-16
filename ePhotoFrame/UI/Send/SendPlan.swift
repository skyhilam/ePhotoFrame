import Foundation
import Observation

/// A fixed batch of originals. Only local, verified versions can replace them.
@MainActor @Observable
final class SendPlan {
    enum Step: Equatable {
        case pending, unreadable, versions, review, destination, sending, result
    }

    let delivery = Delivery()
    let photos: [Photo]
    private let library: LibraryStore
    private(set) var step: Step
    private(set) var existingEdits: [UUID: Photo] = [:]
    private(set) var results: [UUID: PhotoResult] = [:]
    private var selectedOldEdits: Set<UUID> = []
    private var reviewedMaster: [UUID: Bool] = [:]
    private(set) var originals: Set<UUID> = []
    var reviewIndex = 0

    init(library: LibraryStore, pending: PendingSendLoadResult? = nil, resumeImmediately: Bool = false) {
        self.library = library
        photos = library.photos
        step = .pending
        switch pending ?? Self.loadPending(from: PendingSendStore(storage: library.storage)) {
        case .pending(let record):
            delivery.resume(record)
            if resumeImmediately && !record.isAllConfirmed { step = .destination }
        case .corrupted:
            step = .unreadable
        case .none:
            beginNewSend()
        }
    }

    static func loadPending(from store: PendingSendStore) -> PendingSendLoadResult {
        let result = store.load()
        // The app may have exited after saving the final ACK but before cleanup.
        if case .pending(let record) = result, record.isAllConfirmed {
            do {
                try store.clear()
                return .none
            } catch {
                return result
            }
        }
        return result
    }

    func continueNearby() {
        guard let record = delivery.pendingRecord, !record.isAllConfirmed,
              step == .pending || step == .result else { return }
        delivery.resume(record)
        step = .destination
    }

    func returnToPending() {
        guard delivery.pendingRecord != nil, step == .destination else { return }
        step = .pending
    }

    func restartAfterReadError() {
        guard step == .unreadable else { return }
        beginNewSend()
    }

    func returnToVersions() {
        guard step == .destination || step == .review, delivery.total == 0, !existingEdits.isEmpty else { return }
        beginNewSend()
    }

    private func beginNewSend() {
        let current = Dictionary(library.photos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        existingEdits = [:]
        results = [:]
        reviewedMaster = [:]
        originals = []
        selectedOldEdits = []
        reviewIndex = 0
        for photo in photos {
            guard let candidate = current[photo.id], candidate.originalFilename == photo.originalFilename,
                  let name = candidate.processedFilename, !name.isEmpty,
                  library.storage.processedFileExists(filename: name) else { continue }
            existingEdits[photo.id] = candidate
        }
        step = existingEdits.isEmpty ? .destination : .versions
    }

    var reviewPhotos: [Photo] { photos.compactMap { existingEdits[$0.id] } }
    var matchingCount: Int { results.values.filter { $0 == .reusedCached }.count }
    var oldCount: Int { results.values.filter { $0 == .stale }.count }
    var versionsReady: Bool { results.count == existingEdits.count && outdatedReviewIndex == nil }

    // Keep only the verdict, never a batch of decoded images. The user can
    // choose all originals or enter comparison while this task is running.
    func loadVersions() async {
        guard step == .versions, !Task.isCancelled else { return }
        beginNewSend()
        let enabled = library.aiSettings.masterEnabled
        for photo in reviewPhotos {
            guard step == .versions, !Task.isCancelled else { return }
            let preview = await EditorPreview.load(photo, masterEnabled: enabled, storage: library.storage)
            guard step == .versions, !Task.isCancelled else { return }
            acceptPreview(preview)
        }
    }

    func useExistingEdits() {
        guard step == .versions, versionsReady, matchingCount > 0 else { return }
        // A file can disappear without a library change. Show the revised
        // count and require another choice instead of silently substituting.
        let missing = existingEdits.values.filter { photo in
            guard results[photo.id] == .reusedCached, let name = photo.processedFilename else { return false }
            return !library.storage.processedFileExists(filename: name)
        }
        for photo in missing { results[photo.id] = .failed("找不到修圖") }
        guard missing.isEmpty else { return }
        step = .destination
    }

    func useOriginals() {
        guard step == .versions || step == .review, delivery.total == 0 else { return }
        originals = Set(photos.map(\.id))
        selectedOldEdits = []
        reviewedMaster = [:]
        step = .destination
    }

    func review() {
        guard step == .versions || step == .destination, delivery.total == 0, !existingEdits.isEmpty else { return }
        reviewIndex = outdatedReviewIndex ?? 0
        step = .review
    }

    // A second window may change an earlier page or the master setting.
    var outdatedReviewIndex: Int? {
        guard delivery.total == 0, !reviewedMaster.isEmpty else { return nil }
        let current = Set(library.photos)
        return reviewPhotos.firstIndex { photo in
            guard let enabled = reviewedMaster[photo.id] else { return false }
            return enabled != library.aiSettings.masterEnabled || !current.contains(photo)
        }
    }

    func acceptPreview(_ preview: EditorPreview) {
        let photo = preview.photo
        let id = photo.id
        guard step == .review || step == .versions, let previous = existingEdits[id],
              previous.originalFilename == photo.originalFilename, library.photos.contains(photo),
              library.aiSettings.masterEnabled == preview.masterEnabled else { return }
        if previous != photo || reviewedMaster[id] != preview.masterEnabled || preview.matchesSettings {
            selectedOldEdits.remove(id)
        }
        reviewedMaster[id] = preview.masterEnabled
        existingEdits[id] = photo
        if preview.original == nil || preview.processed == nil {
            selectedOldEdits.remove(id)
            results[id] = .failed("無法讀取預覽")
        } else {
            results[id] = preview.result
        }
    }

    func selectEdit(_ selected: Bool, for id: UUID) {
        guard step == .review, let photo = existingEdits[id], library.photos.contains(photo),
              reviewedMaster[id] == library.aiSettings.masterEnabled else { return }
        if selected {
            guard results[id] == .stale || results[id] == .reusedCached else { return }
            if results[id] == .stale { selectedOldEdits.insert(id) }
            originals.remove(id)
        } else {
            selectedOldEdits.remove(id)
            originals.insert(id)
        }
    }

    func usesEdit(_ id: UUID) -> Bool {
        guard step != .versions, !originals.contains(id) else { return false }
        if step == .review, reviewedMaster[id] != library.aiSettings.masterEnabled { return false }
        return results[id] == .reusedCached || selectedOldEdits.contains(id)
    }

    // Keep the selected snapshots through retries. Delivery checks the exact
    // files again and must never silently substitute originals on failure.
    var selectedEdits: [UUID: Photo] { existingEdits.filter { usesEdit($0.key) } }

    // Delivery may bypass a disabled master only for explicitly approved old edits.
    var usingExistingEdits: Bool {
        !selectedOldEdits.isEmpty && selectedEdits.keys.allSatisfy {
            selectedOldEdits.contains($0) && reviewedMaster[$0] == false
        }
    }

    func resultTitle(for id: UUID) -> String {
        guard usesEdit(id) else { return "原相" }
        return selectedOldEdits.contains(id) ? "舊修圖（已明確選用）" : "已選修圖"
    }

    var destinationPhotos: [Photo] {
        guard delivery.total > 0 else { return photos }
        let remaining = Set(delivery.remaining)
        return photos.filter { remaining.contains($0.id) }
    }

    var destinationSummary: String {
        let total: Int
        let edited: Int
        if let record = delivery.pendingRecord {
            let targets = record.validUnconfirmedItems
            total = targets.count
            edited = targets.filter { $0.variant == .processed }.count
        } else {
            let targets = destinationPhotos
            total = targets.count
            edited = targets.filter { usesEdit($0.id) }.count
        }
        return "原相 \(total - edited) 張 · 修圖 \(edited) 張"
    }

    func chooseDestination() {
        guard step == .review || (step == .result && delivery.pendingRecord == nil) else { return }
        step = .destination
    }

    func startSending() {
        guard step == .destination || (step == .result && delivery.pendingRecord == nil),
              outdatedReviewIndex == nil else { return }
        step = .sending
    }

    func showResult() { step = .result }
}
