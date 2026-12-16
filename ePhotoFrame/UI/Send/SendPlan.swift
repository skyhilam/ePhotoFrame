import Foundation
import Observation

/// What happened to one photo in this send. A comparison file is not
/// necessarily eligible for delivery.
enum PhotoResult: Equatable {
    case enhanced, reusedCached, stale
    case usedOriginal([EnhancementSkipReason])
    case failed(String)

    var canUseEdit: Bool { self == .enhanced || self == .reusedCached }

    var title: String {
        switch self {
        case .enhanced: "本次已取得 AI 回圖"
        case .reusedCached: "沿用已有修圖"
        case .stale: "舊修圖，未套用"
        case .failed(let detail): "修圖失敗 · \(detail)"
        case .usedOriginal(let reasons):
            reasons.isEmpty ? "本次未修圖" : "未修圖 · " + reasons.map(\.explanation).joined(separator: "、")
        }
    }
}

extension EnhancementSkipReason {
    var explanation: String {
        switch self {
        case .masterDisabled: "AI 修圖已關閉"
        case .allOptionsDisabled: "未選修圖項目"
        case .alreadyFourByThree: "原相已是 4:3"
        case .noPersonDetected: "未偵測到人物"
        }
    }
}

/// Keep the original selection fixed, even if iCloud adds photos while the
/// consent sheet is open. A choice here never changes the editor's AI options.
@MainActor @Observable
final class SendPlan {
    enum Step: Equatable {
        case pending, unreadable
        case checking, missingKey, consent, processing, issue, review, destination, sending, result
    }

    let delivery = Delivery()
    let photos: [Photo]
    private(set) var existingEdits: [UUID: Photo] = [:]
    private(set) var usingExistingEdits = false
    let keys: any APIKeyStore
    let routes: any GeminiEndpointStore
    private let library: LibraryStore
    private let enhancer: EnhancementCoordinator
    private var stopped = false
    private(set) var step: Step
    private(set) var route: GeminiRoute?
    private var approvedRoute: GeminiRoute?
    private(set) var uploads: [Photo] = []
    private(set) var edits: [UUID: Photo] = [:]
    private(set) var results: [UUID: PhotoResult] = [:]
    private(set) var priorFailures: [UUID: String] = [:]
    private var selectedOldEdits: Set<UUID> = []
    private var reviewedMaster: [UUID: Bool] = [:]
    private(set) var checked = 0
    private(set) var processed = 0
    private(set) var issue = ""
    private(set) var needsKey = false
    private(set) var issueCategory: GeminiErrorCategory?
    private(set) var issueSuggestion: String?
    private(set) var issueAllowsRetry = true
    private(set) var issueRecommendsRetry = true
    var originals: Set<UUID> = []
    var reviewIndex = 0

    init(
        library: LibraryStore,
        enhancer: EnhancementCoordinator,
        keys: any APIKeyStore,
        routes: any GeminiEndpointStore,
        pending: PendingSendLoadResult? = nil,
        resumeImmediately: Bool = false
    ) {
        self.library = library
        self.enhancer = enhancer
        self.keys = keys
        self.routes = routes
        photos = library.photos
        step = .pending
        switch pending ?? Self.loadPending(from: PendingSendStore(storage: library.storage)) {
        case .pending(let record):
            delivery.resume(record)
            if resumeImmediately && !record.isAllConfirmed { step = .destination }
        case .corrupted:
            step = .unreadable
            findExistingEdits()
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

    private func beginNewSend() {
        findExistingEdits()
        for photo in photos {
            if !library.aiSettings.masterEnabled {
                results[photo.id] = .usedOriginal([.masterDisabled])
            } else if !photo.options.hasAnyEnabled {
                results[photo.id] = .usedOriginal([.allOptionsDisabled])
            }
        }
        step = library.aiSettings.masterEnabled && photos.contains(where: { $0.options.hasAnyEnabled })
            ? .checking : .destination
    }

    func restartAfterReadError() {
        guard step == .unreadable else { return }
        beginNewSend()
    }

    private func findExistingEdits() {
        existingEdits = [:]
        let current = Dictionary(library.photos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for photo in photos {
            guard let candidate = current[photo.id],
                  candidate.originalFilename == photo.originalFilename else { continue }
            if let name = candidate.processedFilename, !name.isEmpty,
               library.storage.processedFileExists(filename: name) {
                existingEdits[photo.id] = candidate
            }
        }
    }

    var offersExistingEdits: Bool {
        guard !usingExistingEdits, delivery.total == 0, !existingEdits.isEmpty else { return false }
        switch step {
        case .checking, .missingKey, .consent, .issue, .unreadable: return true
        case .destination: return existingEdits.count > edits.count || results.values.contains(.stale)
        default: return false
        }
    }

    func useExistingEdits() {
        guard offersExistingEdits else { return }
        findExistingEdits()
        guard !existingEdits.isEmpty else { return }
        if step == .checking, photos.indices.contains(checked) {
            enhancer.cancel(photoID: photos[checked].id)
        }
        usingExistingEdits = true
        // Files found before the local check completes stay comparison-only
        // until their page verifies the effective fingerprint.
        for photo in photos {
            let id = photo.id
            if let candidate = existingEdits[id] {
                if case .failed(let detail) = results[id] { priorFailures[id] = detail }
                if candidate != edits[id], results[id]?.canUseEdit == true { results[id] = nil }
            } else if results[id] == nil || results[id]?.canUseEdit == true {
                results[id] = .usedOriginal([])
            }
        }
        edits = existingEdits
        originals = []
        reviewIndex = 0
        step = .review
    }

    var reviewPhotos: [Photo] { photos.compactMap { edits[$0.id] } }
    var selectedEdits: [UUID: Photo] { edits.filter { usesEdit($0.key) } }

    // Another window can change a previously reviewed photo while a later
    // page is visible. Require a new local comparison before choosing a target.
    var outdatedReviewIndex: Int? {
        guard delivery.total == 0, !reviewedMaster.isEmpty else { return nil }
        let current = Set(library.photos)
        return reviewPhotos.firstIndex { photo in
            guard let enabled = reviewedMaster[photo.id] else { return false }
            return enabled != library.aiSettings.masterEnabled || !current.contains(photo)
        }
    }

    func usesEdit(_ id: UUID) -> Bool {
        guard edits[id] != nil, !originals.contains(id) else { return false }
        // Delivery allows the existing-edits path even with AI off. Only
        // an explicit choice on a stale preview may bypass the master switch.
        if usingExistingEdits {
            if results[id] == .stale { return selectedOldEdits.contains(id) }
            guard library.aiSettings.masterEnabled else { return false }
        }
        return results[id]?.canUseEdit == true
    }

    func selectEdit(_ selected: Bool, for id: UUID) {
        guard step == .review, let photo = edits[id], library.photos.contains(photo) else { return }
        if selected {
            if results[id] == .stale && usingExistingEdits {
                selectedOldEdits.insert(id)
            } else if results[id]?.canUseEdit != true {
                return
            }
            originals.remove(id)
        } else {
            selectedOldEdits.remove(id)
            originals.insert(id)
        }
    }

    func resultTitle(for id: UUID) -> String {
        if results[id] == .stale && usesEdit(id) { return "已選舊修圖" }
        if results[id] == .reusedCached && !usesEdit(id) { return "已有符合設定的修圖" }
        return results[id]?.title ?? "本次未修圖"
    }

    func acceptPreview(_ preview: EditorPreview) {
        let photo = preview.photo
        let id = photo.id
        guard step == .review, let previous = edits[id],
              library.photos.contains(photo), library.aiSettings.masterEnabled == preview.masterEnabled else { return }
        if previous != photo || preview.matchesSettings { selectedOldEdits.remove(id) }
        reviewedMaster[id] = preview.masterEnabled
        edits[id] = photo
        if preview.original == nil || preview.processed == nil {
            selectedOldEdits.remove(id)
            results[id] = .failed("無法讀取預覽")
        } else if !preview.matchesSettings {
            results[id] = .stale
        } else if results[id] != .enhanced || previous.processedFilename != photo.processedFilename
                    || previous.processedFingerprint != photo.processedFingerprint {
            results[id] = .reusedCached
        }
    }

    func check() async {
        while step == .checking && checked < photos.count && !stopped && !Task.isCancelled {
            let photo = photos[checked]
            if photo.options.hasAnyEnabled {
                guard validateSettings(for: photo) else { return }
                // Core checks effective options and the cached fingerprint
                // before requiring consent. This pass cannot make API calls.
                do {
                    let outcome = try await enhancer.enhance(photoID: photo.id, approvedRoute: nil)
                    guard step == .checking, !stopped, !Task.isCancelled, validateSettings(for: photo) else { return }
                    record(outcome, for: photo)
                } catch AIError.consentRequired {
                    guard step == .checking, !stopped, !Task.isCancelled, validateSettings(for: photo) else { return }
                    uploads.append(photo)
                } catch {
                    guard step == .checking, !stopped, !Task.isCancelled else { return }
                    needsKey = false
                    issueCategory = nil
                    issueSuggestion = nil
                    issueAllowsRetry = true
                    issueRecommendsRetry = true
                    results[photo.id] = .failed("無法讀取原相")
                    issue = "未能讀取第 \(checked + 1) 張原相，請檢查本機儲存空間或重新加入相片。"
                    step = .issue
                    return
                }
            }
            checked += 1
        }
        guard step == .checking, !stopped, !Task.isCancelled else { return }
        if uploads.isEmpty {
            finishEditing()
        } else {
            checkKey()
        }
    }

    func keySaved() {
        if step == .missingKey {
            checkKey()
        } else {
            needsKey = false
            issueCategory = nil
            issueSuggestion = nil
            issueAllowsRetry = true
            issueRecommendsRetry = true
            issue = "已儲存新 Key，請按「重試」再次處理這張相片。"
        }
    }

    func checkKey() {
        do {
            route = try routes.loadRoute()
        } catch {
            setRouteUnavailableIssue()
            return
        }

        do {
            let hasKey = try keys.loadAPIKey() != nil
            issue = hasKey ? "" : "尚未設定 Gemini API Key。你也可以跳過修圖，直接傳原相。"
            step = hasKey ? .consent : .missingKey
        } catch {
            issue = "未能讀取 Keychain，請解鎖裝置後再試，或直接傳原相。"
            step = .missingKey
        }
    }

    func cancel() {
        stopped = true
        if step == .processing, uploads.indices.contains(processed) {
            enhancer.cancel(photoID: uploads[processed].id)
        }
    }

    func consent() {
        guard step == .consent else { return }
        guard let route else {
            setRouteUnavailableIssue()
            return
        }
        approvedRoute = route
        issue = ""
        step = .processing
    }

    private func validateSettings(for photo: Photo) -> Bool {
        guard library.aiSettings.masterEnabled,
              let current = library.photos.first(where: { $0.id == photo.id }),
              current.options == photo.options, current.originalFilename == photo.originalFilename else {
            needsKey = false
            issueCategory = nil
            issueSuggestion = "你已在開始傳送後改動修圖設定，請改用原相或關閉後重新傳送。"
            issueAllowsRetry = false
            issueRecommendsRetry = false
            results[photo.id] = .failed("相片或設定已更改")
            issue = "這張相片或設定已更改，請改用原相或關閉後重新傳送。"
            step = .issue
            return false
        }
        return true
    }

    func process() async {
        guard step == .processing else { return }
        while processed < uploads.count && !stopped && !Task.isCancelled {
            let photo = uploads[processed]
            needsKey = false
            issueCategory = nil
            issueSuggestion = nil
            issueAllowsRetry = true
            issueRecommendsRetry = true
            guard validateSettings(for: photo) else { return }
            guard let approvedRoute else {
                handleConsentRequiredInProcess()
                return
            }
            do {
                let outcome = try await enhancer.enhance(photoID: photo.id, approvedRoute: approvedRoute)
                guard step == .processing, !stopped, !Task.isCancelled, validateSettings(for: photo) else { return }
                record(outcome, for: photo)
                processed += 1
            } catch {
                guard !stopped, !Task.isCancelled else { return }
                guard let failure = error as? AIError else {
                    results[photo.id] = .failed("無法讀取或儲存相片")
                    issue = "未能讀取或儲存相片，請檢查裝置的可用空間。"
                    step = .issue
                    return
                }
                switch failure {
                case .consentRequired:
                    handleConsentRequiredInProcess()
                    return
                case .routeUnavailable:
                    setRouteUnavailableIssue()
                    return
                case .rejected(_, let category):
                    needsKey = category.needsKeyChange
                    issueCategory = category
                    issueAllowsRetry = category.allowsRetry
                    issueRecommendsRetry = false
                default:
                    needsKey = failure == .unauthorized || failure == .missingKey
                    issueAllowsRetry = !needsKey
                    issueRecommendsRetry = !needsKey
                }
                issueSuggestion = failure.recoverySuggestion
                let mode = RouteCopy(route: approvedRoute).modeName
                let detail = failure.httpStatus.map { "\(mode) · HTTP \($0)" } ?? mode
                results[photo.id] = .failed(detail)
                issue = failure == .missingKey ? failure.sendReason : "\(detail)\n" + failure.sendReason
                step = .issue
                return
            }
        }
        if !stopped && !Task.isCancelled { finishEditing() }
    }

    private func handleConsentRequiredInProcess() {
        approvedRoute = nil
        do {
            route = try routes.loadRoute()
            needsKey = false
            issueCategory = nil
            issueSuggestion = nil
            issueAllowsRetry = true
            issueRecommendsRetry = true
            issue = "連線路線已更改，請重新確認"
            step = .consent
        } catch {
            setRouteUnavailableIssue()
        }
    }

    private func setRouteUnavailableIssue() {
        route = nil
        approvedRoute = nil
        needsKey = false
        issueCategory = nil
        if uploads.indices.contains(processed) {
            results[uploads[processed].id] = .failed("無法讀取路線")
        }
        issue = AIError.routeUnavailable.localizedDescription
        issueSuggestion = AIError.routeUnavailable.recoverySuggestion
        issueAllowsRetry = false
        issueRecommendsRetry = false
        step = .issue
    }

    private func record(_ outcome: EnhancementOutcome, for photo: Photo) {
        switch outcome {
        case let .enhanced(filename, fingerprint), let .reusedCached(filename, fingerprint):
            if case .enhanced = outcome {
                results[photo.id] = .enhanced
            } else {
                results[photo.id] = .reusedCached
            }
            var result = photo
            result.processedFilename = filename
            result.processedFingerprint = fingerprint
            edits[photo.id] = result
            existingEdits[photo.id] = result
        case .usedOriginal(let reasons): results[photo.id] = .usedOriginal(reasons)
        }
    }

    func resume(skipCurrent: Bool) {
        guard step == .issue else { return }
        if checked < photos.count {
            if skipCurrent { checked += 1 }
            step = .checking
        } else {
            if skipCurrent { processed += 1 }
            step = .processing
        }
    }

    private func finishEditing() {
        step = edits.isEmpty ? .destination : .review
    }

    func useOriginals() {
        guard step != .pending, step != .unreadable, delivery.pendingRecord == nil else { return }
        for photo in photos where results[photo.id] == nil {
            results[photo.id] = .usedOriginal([])
        }
        originals = Set(photos.map(\.id))
        step = .destination
    }

    func chooseDestination() {
        guard step == .review || step == .result else { return }
        step = .destination
    }

    func review() {
        guard step == .destination, delivery.total == 0, !edits.isEmpty else { return }
        if let index = outdatedReviewIndex { reviewIndex = index }
        step = .review
    }

    func startSending() {
        guard step == .destination || step == .result else { return }
        step = .sending
    }
    func showResult() { step = .result }
}
