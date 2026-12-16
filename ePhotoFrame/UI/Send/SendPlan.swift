import Foundation
import Observation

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

    // 暫時為 routes 設預設值，待下一步 RootView 更新注入後再行移除。
    init(
        library: LibraryStore,
        enhancer: EnhancementCoordinator,
        keys: any APIKeyStore,
        routes: any GeminiEndpointStore = KeychainGeminiEndpointStore(),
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
        step = library.aiSettings.masterEnabled && photos.contains(where: { $0.options.hasAnyEnabled })
            ? .checking : .destination
    }

    func restartAfterReadError() {
        guard step == .unreadable else { return }
        beginNewSend()
    }

    private func findExistingEdits() {
        existingEdits = [:]
        for photo in photos {
            let candidate = edits[photo.id] ?? photo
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
        case .destination: return edits.isEmpty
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
        edits = existingEdits
        originals = []
        reviewIndex = 0
        step = .review
    }

    var reviewPhotos: [Photo] { photos.compactMap { edits[$0.id] } }
    var selectedEdits: [UUID: Photo] { edits.filter { !originals.contains($0.key) } }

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
            do {
                let outcome = try await enhancer.enhance(photoID: photo.id, approvedRoute: approvedRoute)
                guard step == .processing, !stopped, !Task.isCancelled, validateSettings(for: photo) else { return }
                record(outcome, for: photo)
                processed += 1
            } catch {
                guard !stopped, !Task.isCancelled else { return }
                switch error {
                case AIError.consentRequired:
                    handleConsentRequiredInProcess()
                    return
                case AIError.routeUnavailable:
                    setRouteUnavailableIssue()
                    return
                case let AIError.rejected(_, category):
                    needsKey = category.needsKeyChange
                    issueCategory = category
                    issue = error.localizedDescription
                    issueSuggestion = category.recoverySuggestion
                    issueAllowsRetry = category.allowsRetry
                    issueRecommendsRetry = false
                case AIError.server(let status, _) where status >= 500:
                    issue = "Gemini 伺服器暫時未能完成修圖（HTTP \(status)），請稍後再試或改用原相。"
                    issueSuggestion = AIError.server(status: status, message: "").recoverySuggestion
                    issueAllowsRetry = true
                    issueRecommendsRetry = true
                case let error as AIError:
                    needsKey = error == .unauthorized || error == .missingKey
                    issue = error.localizedDescription
                    issueSuggestion = error.recoverySuggestion
                    issueAllowsRetry = !needsKey
                    issueRecommendsRetry = !needsKey
                default:
                    issue = "未能讀取或儲存相片，請檢查裝置的可用空間。"
                    issueAllowsRetry = true
                    issueRecommendsRetry = true
                }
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
        issue = AIError.routeUnavailable.localizedDescription
        issueSuggestion = AIError.routeUnavailable.recoverySuggestion
        issueAllowsRetry = false
        issueRecommendsRetry = false
        step = .issue
    }

    private func record(_ outcome: EnhancementOutcome, for photo: Photo) {
        switch outcome {
        case let .enhanced(filename, fingerprint), let .reusedCached(filename, fingerprint):
            var result = photo
            result.processedFilename = filename
            result.processedFingerprint = fingerprint
            edits[photo.id] = result
            existingEdits[photo.id] = result
        case .usedOriginal: break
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
        originals = Set(photos.map(\.id))
        step = .destination
    }

    func chooseDestination() {
        guard step == .review || step == .result else { return }
        step = .destination
    }

    func review() {
        guard step == .destination, delivery.total == 0, !edits.isEmpty else { return }
        step = .review
    }

    func startSending() {
        guard step == .destination || step == .result else { return }
        step = .sending
    }
    func showResult() { step = .result }
}
