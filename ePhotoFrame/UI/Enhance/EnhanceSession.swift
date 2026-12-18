import Foundation
import Observation

/// One presentation owns one selection, one consent and at most one pending photo.
@MainActor @Observable
final class EnhanceSession {
    enum Scope { case single(UUID), all }
    enum Phase { case checking, missingKey, consent, processing, review, paused, saving, issue, completed }

    enum Result: Equatable {
        case enhanced(Photo)
        case cached(Photo)
        case skipped([PoseSkipReason], suggestion: PoseIntent?)
        case original(String)
        case failed(String)
        case stopped

        var edit: Photo? {
            switch self {
            case .enhanced(let photo), .cached(let photo): photo
            default: nil
            }
        }
    }

    struct Upload: Identifiable {
        let photo: Photo
        let plan: PosePreflight
        var id: UUID { photo.id }
    }

    struct Issue {
        let photo: Photo
        let photoPosition: String
        let error: AIError?
        let duringCheck: Bool
        let stage: PosePipelineStage?
        let detail: GeminiRequestRejectionDetail?
        let localReason: String?

        var stageLabel: String? { stage.map { "\($0.localizedTitle)時" } }

        var code: String? {
            guard case .rejected(let status, let category) = error else { return nil }
            return "HTTP \(status) · \(category.code)"
        }

        var stagedReason: String {
            [stageLabel, reason].compactMap { $0 }.joined(separator: "，")
        }

        var failureSummary: String {
            stagedReason + (code.map { "（\($0)）" } ?? "")
        }

        var position: String {
            duringCheck ? photoPosition : "\(photoPosition) · \(photo.options.poseIntent.title)"
        }

        var reason: String {
            if let localReason { return localReason }
            if let detail { return detail.localizedReason }
            if case .rejected(_, let category) = error { return category.localizedReason }
            switch error {
            case .unsafeResult: return "修姿結果未能通過自動檢查，原相及已有版本不變。"
            case .settingsChanged: return "相片已移除或設定已更改，已停止處理。"
            case .offline: return "目前離線或網絡連接中斷，未能修姿。"
            case .structuredResponseInvalid, .invalidResponse: return "未能讀取 Gemini 的分析或檢查結果。"
            case .modelRefused: return "Gemini 拒絕處理這張相片。"
            case .planNotApplicable: return "這張相片不適合目前的修姿方式。"
            default: return error?.localizedDescription ?? "未能讀取或儲存相片。"
            }
        }

        var suggestion: String {
            if let detail { return detail.recoverySuggestion }
            return switch error {
            case .settingsChanged: "請返回相片頁核對相片及修姿選項。"
            case .librarySaveFailed: "請檢查裝置的可用空間。重新修姿前須再次同意上傳。"
            default: error?.recoverySuggestion ?? "請檢查裝置的可用空間，或返回相片頁重新加入原相。"
            }
        }

        var needsKey: Bool {
            switch error {
            case .missingKey, .unauthorized: true
            case .rejected(_, let category): category.needsKeyChange
            default: false
            }
        }

        var allowsRetry: Bool {
            switch error {
            case .settingsChanged, .missingKey, .unauthorized, .cancelled, .consentRequired: false
            case .rejected(_, let category): category.allowsRetry
            default: true
            }
        }
    }

    private(set) var photos: [Photo]
    let keys: any APIKeyStore
    private let library: LibraryStore
    private let enhancer: EnhancementCoordinator
    private let routes: any GeminiEndpointStore
    private let masterEnabled: Bool
    private(set) var phase = Phase.checking
    private(set) var checked = 0
    private(set) var uploads: [Upload] = []
    private(set) var processed = 0
    private(set) var results: [UUID: Result] = [:]
    private(set) var issue: Issue?
    private(set) var route: GeminiRoute?
    private(set) var notice: String?
    private(set) var review: PoseCandidateSet?
    private(set) var selectedID: UUID?
    private(set) var stopping = false
    private var approval: PoseRunConsent?
    private var waiter: Task<PoseCandidateSet, Error>?
    private var running = false

    init(
        library: LibraryStore, enhancer: EnhancementCoordinator, keys: any APIKeyStore,
        routes: any GeminiEndpointStore, scope: Scope
    ) {
        self.library = library
        self.enhancer = enhancer
        self.keys = keys
        self.routes = routes
        masterEnabled = library.aiSettings.masterEnabled
        switch scope {
        case .single(let id): photos = library.photos.filter { $0.id == id }
        case .all: photos = library.photos
        }
    }

    var requestCount: Int { uploads.reduce(0) { $0 + $1.plan.maxRequests } }
    var current: Upload? { uploads.indices.contains(processed) ? uploads[processed] : nil }
    var position: String { "第 \(processed + 1)／\(uploads.count) 張" }
    var candidateStore: PoseCandidateStore { enhancer.candidateStore }
    var stage: PosePipelineStage? { current.flatMap { enhancer.poseStageByPhotoID[$0.id] } }

    // SwiftUI starts a new task for each phase. A refresh cannot duplicate a request.
    func run() async {
        guard !running, !Task.isCancelled else { return }
        running = true
        defer { running = false }
        switch phase {
        case .checking: await check()
        case .processing: await process()
        case .saving: await save()
        default: break
        }
    }

    @discardableResult
    private func validate(_ photo: Photo) throws -> Photo {
        guard masterEnabled == library.aiSettings.masterEnabled,
              let live = library.photos.first(where: { $0.id == photo.id }),
              live.originalFilename == photo.originalFilename, live.options == photo.options else {
            throw AIError.settingsChanged
        }
        return live
    }

    private func check() async {
        uploads = []
        processed = 0
        checked = 0
        for photo in photos {
            guard phase == .checking, !Task.isCancelled else { return }
            defer { checked += 1 }
            guard results[photo.id] == nil else { continue }
            do {
                try validate(photo)
                let plan = try await enhancer.preflightPose(photoID: photo.id)
                guard phase == .checking, !Task.isCancelled else { return }
                try validate(photo)
                switch plan {
                case .cached(let filename, let fingerprint):
                    results[photo.id] = .cached(try edit(photo, filename, fingerprint))
                case .skipped(let reasons, let suggestion):
                    results[photo.id] = .skipped(reasons, suggestion: suggestion)
                case .needsRequests:
                    uploads.append(Upload(photo: photo, plan: plan))
                }
            } catch {
                guard phase == .checking, !Task.isCancelled else { return }
                fail(photo, error: error as? AIError, checking: true)
                return
            }
        }
        guard let first = uploads.first else {
            phase = .completed
            return
        }
        do {
            route = try routes.loadRoute()
        } catch {
            fail(first.photo, error: .routeUnavailable, checking: true)
            return
        }
        if let key = try? keys.loadAPIKey(), !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            phase = .consent
        } else {
            phase = .missingKey
        }
    }

    func downgrade(_ photo: Photo, edits: EditorEdits) {
        guard phase == .consent || phase == .completed || phase == .missingKey,
              case .skipped(_, .posture) = results[photo.id],
              let index = photos.firstIndex(of: photo) else { return }
        do {
            try validate(photo)
            edits.changePhotoPose(photo, intent: .posture, in: library)
            guard let updated = library.photos.first(where: { $0.id == photo.id }),
                  updated.options.activePoseIntent == .posture else { throw AIError.settingsChanged }
            photos[index] = updated
            results[photo.id] = nil
            recheck("已為這張相片改用矯正體態，請核對新的上傳安排。")
        } catch {
            fail(photo, error: .settingsChanged, checking: true)
        }
    }

    func consent(to displayedRoute: GeminiRoute) {
        guard phase == .consent, displayedRoute == route,
              let consent = PoseRunConsent.makeIfNeeded(
                preflightResults: uploads.map { ($0.id, $0.plan) }, route: displayedRoute
              ), consent.totalMax == requestCount, consent.photoIDs == uploads.map(\.id) else { return }
        approval = consent
        notice = nil
        phase = .processing
    }

    private func process() async {
        guard let approval else { return }
        // Consent covers the whole displayed batch. A change to a later photo
        // must invalidate the plan before we spend even the first request.
        if processed == 0 {
            let live = Dictionary(uniqueKeysWithValues: library.photos.map { ($0.id, $0) })
            for upload in uploads {
                guard masterEnabled == library.aiSettings.masterEnabled,
                      live[upload.id] == upload.photo else {
                    fail(upload.photo, error: .settingsChanged)
                    return
                }
            }
        }
        defer {
            // Publish .checking only once the previous task has unwound. Otherwise
            // SwiftUI's new .task can hit the running guard and never check again.
            if stopping && phase == .processing { recheck(Self.stoppedNotice) }
            stopping = false
        }
        while let upload = current {
            guard phase == .processing, !Task.isCancelled else { return }
            let photo = upload.photo
            do {
                let task = Task {
                    try Task.checkCancellation()
                    try validate(photo)
                    return try await enhancer.runPose(photoID: photo.id, consent: approval)
                }
                waiter = task
                defer { waiter = nil }
                let set = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    task.cancel()
                }
                guard phase == .processing, !stopping, !Task.isCancelled else {
                    enhancer.discard(runID: set.runID)
                    return
                }
                review = set
                try validate(photo)
                switch set.stopReason {
                case .reusedCached(let name, let fingerprint):
                    results[photo.id] = .cached(try edit(photo, name, fingerprint))
                case .skipped(let reasons, let suggestion):
                    results[photo.id] = .skipped(reasons, suggestion: suggestion)
                case .noClearImprovement:
                    results[photo.id] = .original("未見明確可改善的地方，沒有再修圖。")
                case .planNotApplicable(let reason):
                    fail(photo, error: .planNotApplicable(reason: reason), localReason: reason)
                    return
                case .allCandidatesRejected:
                    fail(photo, error: .noUsableCandidate, localReason: set.rejectionSummary)
                    return
                case nil:
                    guard !set.candidates.isEmpty else { throw AIError.noUsableCandidate }
                    phase = .review
                    return
                }
                clearReview()
                processed += 1
            } catch {
                guard phase == .processing, !stopping, !Task.isCancelled else { return }
                handle(error, for: photo)
                return
            }
        }
        phase = .completed
    }

    func pauseReview() {
        guard phase == .review else { return }
        selectedID = nil
        phase = .paused
    }

    func returnToReview() {
        guard phase == .paused else { return }
        phase = .review
        checkReview()
    }

    func checkReview() {
        guard phase == .review || phase == .paused, let photo = current?.photo, let review else { return }
        do {
            try validate(photo)
            guard let liveRoute = try? routes.loadRoute() else { throw AIError.routeUnavailable }
            guard liveRoute == approval?.route else { throw AIError.consentRequired }
            guard review.candidates.allSatisfy({
                candidateStore.candidateExists(runID: review.runID, candidateID: $0.id)
            }) else { throw PosePipelineError.candidateUnavailable }
        } catch {
            handle(error, for: photo)
        }
    }

    func select(_ id: UUID?) {
        guard phase == .review, id == nil || review?.candidates.contains(where: { $0.id == id }) == true else { return }
        selectedID = id
    }

    func adoptSelected() {
        guard phase == .review, selectedID != nil else { return }
        phase = .saving
    }

    private func save() async {
        guard let photo = current?.photo, let selectedID else { return }
        do {
            try validate(photo)
            let outcome = try await enhancer.adopt(candidateID: selectedID, photoID: photo.id)
            guard phase == .saving else { return }
            guard case .enhanced(let name, let fingerprint) = outcome else { throw AIError.librarySaveFailed }
            finishReview(.enhanced(try edit(photo, name, fingerprint)))
        } catch {
            guard phase == .saving else { return }
            handle(error, for: photo)
        }
    }

    func keepOriginal() {
        guard phase == .review else { return }
        finishReview(.original("未有選用候選，已有版本不變。"))
    }

    private func finishReview(_ result: Result) {
        guard let current else { return }
        results[current.id] = result
        clearReview()
        processed += 1
        phase = self.current == nil ? .completed : .processing
    }

    private func clearReview() {
        if let review { enhancer.discard(runID: review.runID) }
        review = nil
        selectedID = nil
    }

    private func edit(_ photo: Photo, _ filename: String, _ fingerprint: String) throws -> Photo {
        let saved = try validate(photo)
        guard saved.processedFilename == filename, saved.processedFingerprint == fingerprint else {
            throw AIError.settingsChanged
        }
        return saved
    }

    private func handle(_ error: Error, for photo: Photo) {
        let wrapped = error as? PosePipelineStageError
        let underlying = wrapped?.underlyingError ?? error
        switch underlying {
        case AIError.consentRequired:
            recheck("連線路線已更改，已清除未選用的候選。請重新確認上傳安排。")
        case AIError.cancelled, is CancellationError:
            stop()
        case PosePipelineError.candidateUnavailable:
            fail(photo, error: .noUsableCandidate, localReason: "候選已過期，未有儲存。請重新檢查或保留原相。")
        case LibraryStoreError.photoNotFound:
            fail(photo, error: .settingsChanged)
        default:
            let aiError = wrapped?.aiError ?? (underlying as? AIError)
            // runPose rethrows the underlying error and records the failing request per photo.
            // Live progress may already refer to the other candidate.
            let report = phase == .processing ? enhancer.lastFailure(for: photo.id) : nil
            let matching = report?.error == aiError ? report : nil
            fail(photo, error: aiError, stage: wrapped?.stage ?? matching?.stage,
                 detail: wrapped?.rejectionDetail ?? matching?.rejectionDetail)
        }
    }

    private func fail(
        _ photo: Photo, error: AIError?, checking: Bool = false, localReason: String? = nil,
        stage: PosePipelineStage? = nil, detail: GeminiRequestRejectionDetail? = nil
    ) {
        clearReview()
        approval = nil
        if error == .routeUnavailable { route = nil }
        let index = checking ? photos.firstIndex(where: { $0.id == photo.id }) ?? 0
                             : uploads.firstIndex(where: { $0.id == photo.id }) ?? processed
        let position = "第 \(index + 1)／\(checking ? photos.count : uploads.count) 張"
        let rejection: GeminiRequestRejectionDetail?
        if case .rejected(_, .invalidRequest) = error {
            rejection = detail ?? .unlocated
        } else {
            rejection = nil
        }
        issue = Issue(photo: photo, photoPosition: position, error: error, duringCheck: checking,
                      stage: stage, detail: rejection, localReason: localReason)
        phase = .issue
    }

    private func recheck(_ message: String? = nil) {
        clearReview()
        notice = message
        approval = nil
        route = nil
        issue = nil
        phase = .checking
    }

    func keySaved() {
        guard phase == .missingKey || (phase == .issue && issue?.needsKey == true) else { return }
        recheck()
    }

    func resume(skipping: Bool) {
        guard phase == .issue, let issue, skipping || issue.allowsRetry else { return }
        if skipping { results[issue.photo.id] = .failed(issue.failureSummary) }
        recheck()
    }

    private static let stoppedNotice = "已停止修姿。已選用的版本會保留，已送出的請求仍可能收費。"

    func stop() {
        guard phase != .completed else { return }
        if let waiter {
            stopping = true
            waiter.cancel()
        } else {
            recheck(Self.stoppedNotice)
        }
    }

    func discardAll() {
        waiter?.cancel()
        clearReview()
        approval = nil
        if let issue { results[issue.photo.id] = .failed(issue.failureSummary) }
        issue = nil
        notice = nil
        for photo in photos where results[photo.id] == nil {
            results[photo.id] = .stopped
        }
        phase = .completed
    }
}

extension PoseCandidateSet {
    var rejectionSummary: String {
        let reasons = localizedRejectionReasons.joined(separator: "、")
        return "自動檢查淘汰了 \(rejectedCandidates.count) 張候選。" + reasons
    }
}
