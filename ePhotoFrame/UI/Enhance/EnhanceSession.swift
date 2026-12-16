import Foundation
import Observation

/// A fixed selection and its settings, owned by one presentation of the editor.
@MainActor @Observable
final class EnhanceSession {
    enum Scope { case single(UUID), all }
    enum Phase { case checking, missingKey, consent, processing, issue, completed }

    enum Result: Equatable {
        case enhanced(Photo, [EnhancementSkipReason])
        case cached(Photo)
        case skipped([EnhancementSkipReason])
        case failed(String)
        case stopped

        var edit: Photo? {
            switch self {
            case .enhanced(let photo, _), .cached(let photo): photo
            default: nil
            }
        }
    }

    struct Upload: Identifiable {
        let photo: Photo
        let plan: EnhancementPreflight
        var id: UUID { photo.id }
    }

    struct Issue {
        let photo: Photo
        let photoPosition: String
        let error: AIError?
        let duringCheck: Bool

        var position: String {
            duringCheck ? photoPosition : "\(photoPosition) · 自然修姿"
        }

        var summary: String { duringCheck ? reason : "自然修姿 · \(reason)" }

        var reason: String {
            switch error {
            case .unsafeResult(let detail):
                "修姿結果未通過保護檢查（\(detail)）。未有儲存，原相及已有版本不變，此請求可能已收費。"
            case .settingsChanged:
                "相片或修姿設定已更改，已停止處理。"
            case .offline:
                "目前離線或網絡連接中斷，未能修姿。"
            default:
                error?.localizedDescription ?? "未能讀取或儲存相片。"
            }
        }

        var suggestion: String {
            switch error {
            case .unsafeResult: "可略過這張，或手動重試。"
            case .settingsChanged: "請返回相片頁核對相片及修姿選項。"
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
            case .unsafeResult, .offline, .rateLimited, .server, .invalidResponse, .noImage, .routeUnavailable, nil: true
            }
        }
    }

    let photos: [Photo]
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
    private(set) var stopped = false
    private var approvedRoute: GeminiRoute?
    private var running = false
    private var waiter: Task<EnhancementOutcome, Error>?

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

    var requestCount: Int { uploads.reduce(0) { $0 + $1.plan.requestCount } }
    var current: Upload? { uploads.indices.contains(processed) ? uploads[processed] : nil }
    var progress: EnhancementProgress? {
        guard let current else { return nil }
        return enhancer.progress(for: current.id)
    }

    // Driven by the sheet's phase task. Re-entering a suspended phase cannot
    // create a second loop, even if the view is refreshed during a request.
    func run() async {
        guard !running, !Task.isCancelled else { return }
        running = true
        defer { running = false }
        switch phase {
        case .checking: await check()
        case .processing: await process()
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
                let plan = try await enhancer.preflight(photoID: photo.id)
                guard phase == .checking, !Task.isCancelled else { return }
                try validate(photo)
                switch plan {
                case .cached(let filename, let fingerprint):
                    results[photo.id] = .cached(try edit(photo, filename, fingerprint))
                case .skipped(let reasons):
                    results[photo.id] = .skipped(reasons)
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
            route = nil
            fail(first.photo, error: .routeUnavailable, checking: true)
            return
        }
        if let key = try? keys.loadAPIKey(), !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            phase = .consent
        } else {
            phase = .missingKey
        }
    }

    func consent(to displayedRoute: GeminiRoute) {
        guard phase == .consent, displayedRoute == route else { return }
        approvedRoute = displayedRoute
        notice = nil
        phase = .processing
    }

    private func process() async {
        guard let approvedRoute else { return }
        while let upload = current {
            guard phase == .processing, !Task.isCancelled else { return }
            let photo = upload.photo
            do {
                try validate(photo)
                // Cancel just this waiter. Other windows can share Core's request.
                let task = Task { [enhancer] in
                    try Task.checkCancellation()
                    try self.validate(photo)
                    return try await enhancer.enhance(photoID: photo.id, approvedRoute: approvedRoute)
                }
                waiter = task
                defer { waiter = nil }
                let outcome = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    task.cancel()
                }
                guard phase == .processing, !Task.isCancelled else { return }
                switch outcome {
                case .enhanced(let filename, let fingerprint):
                    let reasons: [EnhancementSkipReason]
                    if case .needsRequests(_, _, let skipped) = upload.plan { reasons = skipped }
                    else { reasons = [] }
                    results[photo.id] = .enhanced(try edit(photo, filename, fingerprint), reasons)
                case .reusedCached(let filename, let fingerprint):
                    results[photo.id] = .cached(try edit(photo, filename, fingerprint))
                case .usedOriginal(let reasons):
                    results[photo.id] = .skipped(reasons)
                }
                processed += 1
            } catch {
                guard phase == .processing, !Task.isCancelled else { return }
                switch error {
                case AIError.consentRequired:
                    recheck("連線路線已更改，請重新確認上傳原相。")
                case AIError.cancelled, is CancellationError:
                    stop()
                default:
                    fail(photo, error: error as? AIError, checking: false)
                }
                return
            }
        }
        phase = .completed
    }

    // ComparisonView.Local compares the full saved Photo, including processedOrigin.
    private func edit(_ photo: Photo, _ filename: String, _ fingerprint: String) throws -> Photo {
        let saved = try validate(photo)
        guard saved.processedFilename == filename, saved.processedFingerprint == fingerprint else {
            throw AIError.settingsChanged
        }
        return saved
    }

    private func fail(_ photo: Photo, error: AIError?, checking: Bool) {
        let index = checking ? photos.firstIndex(where: { $0.id == photo.id }) ?? 0 : processed
        let position = "第 \(index + 1)／\(checking ? photos.count : uploads.count) 張"
        if error == .routeUnavailable {
            route = nil
            approvedRoute = nil
        }
        issue = Issue(photo: photo, photoPosition: position, error: error, duringCheck: checking)
        phase = .issue
    }

    private func recheck(_ message: String? = nil) {
        notice = message
        approvedRoute = nil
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
        if skipping {
            results[issue.photo.id] = .failed("已略過 · \(issue.summary)")
        }
        self.issue = nil
        if issue.duringCheck || approvedRoute == nil {
            recheck()
        } else {
            if skipping { processed += 1 }
            phase = .processing
        }
    }

    func stop() {
        guard phase != .completed else { return }
        waiter?.cancel()
        stopped = true
        if let issue {
            results[issue.photo.id] = .failed(issue.summary)
        }
        for photo in photos where results[photo.id] == nil {
            results[photo.id] = .stopped
        }
        phase = .completed
    }
}
