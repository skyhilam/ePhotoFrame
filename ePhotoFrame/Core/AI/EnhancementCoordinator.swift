import CryptoKit
import Foundation
import Observation

public enum EnhancementOutcome: Equatable, Sendable {
    case enhanced(processedFilename: String, fingerprint: String)
    case reusedCached(processedFilename: String, fingerprint: String)
    case usedOriginal(reasons: [EnhancementSkipReason])
}

/// 不發送網絡請求的本機預檢結果，供 UI 顯示預計請求步驟。
public enum EnhancementPreflight: Equatable, Sendable {
    case cached(processedFilename: String, fingerprint: String)
    case skipped(reasons: [EnhancementSkipReason])
    case needsRequests(
        remainingSteps: [EnhancementStep],
        totalSteps: Int,
        skippedReasons: [EnhancementSkipReason]
    )

    public var requestCount: Int {
        switch self {
        case .cached, .skipped:
            return 0
        case .needsRequests(let remainingSteps, _, _):
            return remainingSteps.count
        }
    }

    public var remainingSteps: [EnhancementStep] {
        switch self {
        case .cached, .skipped:
            return []
        case .needsRequests(let remainingSteps, _, _):
            return remainingSteps
        }
    }

    public var isResumingFromCheckpoint: Bool {
        false
    }
}

/// 單張相片進行自然修姿時的即時進度。
public struct EnhancementProgress: Equatable, Sendable {
    public let photoID: UUID
    public let step: EnhancementStep
    public let stepIndex: Int
    public let totalSteps: Int

    public init(photoID: UUID, step: EnhancementStep, stepIndex: Int, totalSteps: Int) {
        self.photoID = photoID
        self.step = step
        self.stepIndex = stepIndex
        self.totalSteps = totalSteps
    }
}

/// 最近一次在步驟執行期間失敗的紀錄。
public struct EnhancementStepFailure: Equatable, Sendable {
    public let photoID: UUID
    public let step: EnhancementStep
    public let stepIndex: Int
    public let totalSteps: Int
    public let error: AIError?
    public let message: String

    public init(
        photoID: UUID,
        step: EnhancementStep,
        stepIndex: Int,
        totalSteps: Int,
        error: AIError?,
        message: String
    ) {
        self.photoID = photoID
        self.step = step
        self.stepIndex = stepIndex
        self.totalSteps = totalSteps
        self.error = error
        self.message = message
    }
}

/// 協調單步自然修姿與新版三段式動態修姿管線（本機分析閘門、規劃、平行獨立編輯、保真驗收、私有暫存與明確選用）。
@MainActor
@Observable
public final class EnhancementCoordinator {
    nonisolated public static let pipelineVersion = 4
    static let maxRetainedAnalyses = 32
    static let maxRetainedBodyAnalyses = 16

    public private(set) var inFlightPhotoIDs: Set<UUID> = []
    public private(set) var currentProgress: EnhancementProgress?
    public private(set) var progressByPhotoID: [UUID: EnhancementProgress] = [:]
    public private(set) var poseStageByPhotoID: [UUID: PosePipelineStage] = [:]
    public private(set) var lastFailure: EnhancementStepFailure?
    public private(set) var lastFailureByPhotoID: [UUID: EnhancementStepFailure] = [:]

    public var currentPhotoID: UUID? { currentProgress?.photoID }
    public var currentStep: EnhancementStep? { currentProgress?.step }
    public var currentStepIndex: Int? { currentProgress?.stepIndex }
    public var totalSteps: Int? { currentProgress?.totalSteps }

    private struct RequestSignature: Hashable {
        let options: EnhancementOptions
        let originalFilename: String
        let masterEnabled: Bool
        let approvedRoute: GeminiRoute?
    }

    private struct InFlightEntry {
        let token: UUID
        let signature: RequestSignature
        let task: Task<EnhancementOutcome, Error>
        var activeWaiters: Int
    }

    private struct InFlightPoseEntry {
        let token: UUID
        let runID: UUID
        let task: Task<PoseCandidateSet, Error>
    }

    private struct ConsentPhotoKey: Hashable, Sendable {
        let consentID: UUID
        let photoID: UUID
    }

    private struct PendingPoseRun: Sendable {
        let runID: UUID
        let photoID: UUID
        let intent: PoseIntent
        let startOptions: EnhancementOptions
        let originalFilename: String
        let originalDigest: String
        let masterEnabled: Bool
        let route: GeminiRoute
        let fingerprint: String
        let signature: String
        let candidateIDs: Set<UUID>
    }

    private struct AnalysisCacheKey: Hashable, Sendable {
        let photoID: UUID
        let originalDigest: String
    }

    private struct CachedPoseAnalysis: Sendable {
        let dimensions: ImageDimensions
        let detection: PoseSubjectDetection
    }

    private struct CachedBodyAnalysis: Sendable {
        let dimensions: ImageDimensions
        let analysis: PoseBodyAnalysis
    }

    private let libraryStore: LibraryStore
    private let apiKeyStore: any APIKeyStore
    private let routeStore: any GeminiEndpointStore
    private let planner: EnhancementPlanner
    private let client: any ImageEnhancingClient
    private let structuredClient: any StructuredVisionClient
    private let modelName: String
    private let plannerModelName: String
    private let apiRevision: String
    public let candidateStore: PoseCandidateStore

    private var inFlightEntries: [UUID: InFlightEntry] = [:]
    private var inFlightPoseEntries: [UUID: InFlightPoseEntry] = [:]
    private var pendingPoseRunsByPhotoID: [UUID: PendingPoseRun] = [:]
    private var consumedConsentPhotos: Set<ConsentPhotoKey> = []
    private var consumedBatchConsents: Set<UUID> = []
    private var budgetsByConsentID: [UUID: PoseRequestBudget] = [:]
    private var analysisCache: [AnalysisCacheKey: CachedPoseAnalysis] = [:]
    private var analysisCacheOrder: [AnalysisCacheKey] = []
    private var bodyAnalysisCache: [AnalysisCacheKey: CachedBodyAnalysis] = [:]
    private var bodyAnalysisCacheOrder: [AnalysisCacheKey] = []

    var retainedCheckpointPhotoIDs: [UUID] { [] }

    public init(
        libraryStore: LibraryStore,
        apiKeyStore: any APIKeyStore,
        routeStore: any GeminiEndpointStore,
        planner: EnhancementPlanner = EnhancementPlanner(),
        client: any ImageEnhancingClient = GeminiImageClient(),
        structuredClient: any StructuredVisionClient = GeminiStructuredClient(),
        modelName: String = GeminiImageClient.modelName,
        plannerModelName: String? = nil,
        apiRevision: String = GeminiImageClient.apiRevision,
        candidateStore: PoseCandidateStore? = nil
    ) {
        self.libraryStore = libraryStore
        self.apiKeyStore = apiKeyStore
        self.routeStore = routeStore
        self.planner = planner
        self.client = client
        self.structuredClient = structuredClient
        self.modelName = modelName
        if let explicitPlannerModel = plannerModelName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicitPlannerModel.isEmpty {
            self.plannerModelName = explicitPlannerModel
        } else if let concrete = structuredClient as? GeminiStructuredClient, !concrete.modelName.isEmpty {
            self.plannerModelName = concrete.modelName
        } else {
            self.plannerModelName = GeminiStructuredClient.defaultModelName
        }
        self.apiRevision = apiRevision
        let resolvedStore = candidateStore ?? PoseCandidateStore(baseDirectory: libraryStore.storage.baseDirectory)
        self.candidateStore = resolvedStore
        // App／Coordinator 啟動時清除前次遺留的私有候選暫存。
        resolvedStore.clearAll()
    }

    public func isProcessing(photoID: UUID) -> Bool {
        inFlightPhotoIDs.contains(photoID)
    }

    public func progress(for photoID: UUID) -> EnhancementProgress? {
        progressByPhotoID[photoID]
    }

    public func lastFailure(for photoID: UUID) -> EnhancementStepFailure? {
        lastFailureByPhotoID[photoID]
    }

    public func clearLastFailure(for photoID: UUID? = nil) {
        if let photoID {
            lastFailureByPhotoID.removeValue(forKey: photoID)
            if lastFailure?.photoID == photoID {
                lastFailure = nil
            }
        } else {
            lastFailureByPhotoID.removeAll()
            lastFailure = nil
        }
    }

    public func cancel(photoID: UUID) {
        inFlightEntries[photoID]?.task.cancel()
        inFlightPoseEntries[photoID]?.task.cancel()
        pendingPoseRunsByPhotoID.removeValue(forKey: photoID)
        candidateStore.discardRuns(forPhotoID: photoID)
    }

    public func cancelAll() {
        for entry in inFlightEntries.values {
            entry.task.cancel()
        }
        for entry in inFlightPoseEntries.values {
            entry.task.cancel()
        }
        pendingPoseRunsByPhotoID.removeAll()
        candidateStore.clearAll()
    }

    /// 單一步驟管線已不再保留多步續做 checkpoint；保留方法供舊呼叫做安全空操作。
    public func discardCheckpoint(for photoID: UUID) {}

    /// 單一步驟管線已不再保留多步續做 checkpoint；保留方法供舊呼叫做安全空操作。
    public func discardAllCheckpoints() {}

    nonisolated public static func sha256Hex(for data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// 計算處理版本指紋：sha256(原相)|流程版本|有序步驟|prompt 版本|model|revision。
    nonisolated public static func makeFingerprint(
        originalData: Data,
        steps: [EnhancementStep],
        model: String = GeminiImageClient.modelName,
        revision: String = GeminiImageClient.apiRevision
    ) -> String {
        let imageDigest = sha256Hex(for: originalData)
        return makeFingerprint(
            originalDigest: imageDigest,
            steps: steps,
            model: model,
            revision: revision
        )
    }

    nonisolated static func makeFingerprint(
        originalDigest: String,
        steps: [EnhancementStep],
        model: String = GeminiImageClient.modelName,
        revision: String = GeminiImageClient.apiRevision
    ) -> String {
        let stepsComponent = steps.isEmpty
            ? "none"
            : steps.map(\.fingerprintComponent).joined(separator: ">")
        let rawSignature = "\(originalDigest)|pipeline=v\(pipelineVersion)|\(stepsComponent)|pv=\(PromptBuilder.version)|\(model)|\(revision)"
        return sha256Hex(for: Data(rawSignature.utf8))
    }

    /// 相容介面：依有效修圖設定展開有序步驟後計算指紋。
    nonisolated public static func makeFingerprint(
        originalData: Data,
        effectiveOptions: EnhancementOptions,
        model: String = GeminiImageClient.modelName,
        revision: String = GeminiImageClient.apiRevision
    ) -> String {
        makeFingerprint(
            originalData: originalData,
            steps: effectiveOptions.orderedSteps,
            model: model,
            revision: revision
        )
    }

    /// 計算新版三段式修姿指紋，納入意圖檔位、管線版本、規劃模型／schema、編輯提示／模型、驗收 schema 與 API 修訂版本。
    nonisolated public static func makePoseFingerprint(
        originalData: Data,
        intent: PoseIntent,
        pipelineVersion: Int = EnhancementCoordinator.pipelineVersion,
        plannerModel: String = GeminiStructuredClient.defaultModelName,
        planSchemaVersion: Int = PosePlanSchema.planSchemaVersion,
        editorPromptVersion: Int = PoseEditPromptBuilder.promptVersion,
        editorModel: String = GeminiImageClient.modelName,
        judgeSchemaVersion: Int = PoseJudgeSchema.judgeSchemaVersion,
        revision: String = GeminiImageClient.apiRevision
    ) -> String {
        makePoseFingerprint(
            originalDigest: sha256Hex(for: originalData),
            intent: intent,
            pipelineVersion: pipelineVersion,
            plannerModel: plannerModel,
            planSchemaVersion: planSchemaVersion,
            editorPromptVersion: editorPromptVersion,
            editorModel: editorModel,
            judgeSchemaVersion: judgeSchemaVersion,
            revision: revision
        )
    }

    nonisolated public static func makePoseFingerprint(
        originalDigest: String,
        intent: PoseIntent,
        pipelineVersion: Int = EnhancementCoordinator.pipelineVersion,
        plannerModel: String = GeminiStructuredClient.defaultModelName,
        planSchemaVersion: Int = PosePlanSchema.planSchemaVersion,
        editorPromptVersion: Int = PoseEditPromptBuilder.promptVersion,
        editorModel: String = GeminiImageClient.modelName,
        judgeSchemaVersion: Int = PoseJudgeSchema.judgeSchemaVersion,
        revision: String = GeminiImageClient.apiRevision
    ) -> String {
        let signature = ProtectedPoseSignature.make(
            intent: intent,
            pipelineVersion: pipelineVersion,
            plannerModel: plannerModel,
            planSchemaVersion: planSchemaVersion,
            editorPromptVersion: editorPromptVersion,
            editorModel: editorModel,
            judgeSchemaVersion: judgeSchemaVersion,
            revision: revision
        )
        return sha256Hex(for: Data("\(originalDigest)|\(signature)".utf8))
    }

    // MARK: - 新版修姿預檢、平行候選管線、選用與暫存管理

    /// 全程本機預檢（不發任何網絡請求）：判斷會重用快取、因輸入閘門略過（附建議降級檔位），抑或須同意後上傳。
    public func preflightPose(photoID: UUID) async throws -> PosePreflight {
        pruneDeletedPhotoAnalyses()
        pruneInvalidPoseRuns()
        guard let photo = libraryStore.photos.first(where: { $0.id == photoID }) else {
            throw LibraryStoreError.photoNotFound(photoID)
        }

        let masterEnabled = libraryStore.aiSettings.masterEnabled
        guard masterEnabled else {
            return .skipped(reasons: [.masterDisabled], suggestion: nil)
        }
        guard let intent = photo.options.activePoseIntent else {
            return .skipped(reasons: [.poseDisabled], suggestion: nil)
        }

        let storage = libraryStore.storage
        let originalFilename = photo.originalFilename
        let plannerModel = plannerModelName
        let editorModel = modelName
        let revision = apiRevision

        let prepared = try await Task.detached(priority: .userInitiated) {
            let originalData = try storage.loadOriginalData(filename: originalFilename)
            let originalDigest = Self.sha256Hex(for: originalData)
            let fingerprint = Self.makePoseFingerprint(
                originalDigest: originalDigest,
                intent: intent,
                plannerModel: plannerModel,
                editorModel: editorModel,
                revision: revision
            )
            return (originalData: originalData, originalDigest: originalDigest, fingerprint: fingerprint)
        }.value

        let expectedSignature = ProtectedPoseSignature.make(
            intent: intent,
            plannerModel: plannerModel,
            editorModel: editorModel,
            revision: revision
        )

        if let latestPhoto = libraryStore.photos.first(where: { $0.id == photoID }),
           let existingFilename = latestPhoto.processedFilename,
           latestPhoto.processedFingerprint == prepared.fingerprint,
           latestPhoto.processedOrigin == .protectedPose(signature: expectedSignature),
           storage.processedFileExists(filename: existingFilename) {
            return .cached(processedFilename: existingFilename, fingerprint: prepared.fingerprint)
        }

        let cacheKey = AnalysisCacheKey(photoID: photoID, originalDigest: prepared.originalDigest)
        let cached = bodyAnalysisCache[cacheKey]
        let analysisResult = await planner.analyzePose(
            for: photo.options,
            masterEnabled: masterEnabled,
            imageData: prepared.originalData,
            filename: originalFilename,
            cachedAnalysis: cached?.analysis,
            cachedDimensions: cached?.dimensions
        )

        if let bodyAnalysis = analysisResult.bodyAnalysis, cached == nil {
            storeBodyAnalysis(
                CachedBodyAnalysis(dimensions: bodyAnalysis.imageDimensions, analysis: bodyAnalysis),
                for: cacheKey
            )
        }

        guard analysisResult.isEligible else {
            return .skipped(reasons: analysisResult.skipReasons, suggestion: analysisResult.suggestion)
        }

        return .needsRequests(
            intent: intent,
            candidateCount: intent.candidateCount,
            maxRequests: intent.maxRequestsPerPhoto,
            uploads: PoseUploadDisclosure.disclosures(for: intent)
        )
    }

    /// 逐張執行新版預檢，避免一次載入整批原相佔用記憶體。
    public func preflightPoseBatch(photoIDs: [UUID]) async throws -> [(photoID: UUID, preflight: PosePreflight)] {
        var results: [(photoID: UUID, preflight: PosePreflight)] = []
        results.reserveCapacity(photoIDs.count)
        for photoID in photoIDs {
            try Task.checkCancellation()
            let preflight = try await preflightPose(photoID: photoID)
            results.append((photoID: photoID, preflight: preflight))
        }
        return results
    }

    /// 執行單張相片的新版三段式修姿管線；必須提供有效 `PoseRunConsent`，失敗、取消或未選用時絕不寫入正式版本。
    public func runPose(
        photoID: UUID,
        consent: PoseRunConsent
    ) async throws -> PoseCandidateSet {
        let budget = budgetForConsent(consent)
        return try await executePoseRun(
            photoID: photoID,
            consent: consent,
            budget: budget,
            allowBatchReuse: false
        )
    }

    /// 依已同意批次逐張執行修姿管線（共用同一 `PoseRequestBudget` 總預算，絕不一次載入整批原相）。
    public func runPoseBatch(
        consent: PoseRunConsent
    ) async throws -> [UUID: PoseCandidateSet] {
        guard !consumedBatchConsents.contains(consent.id) else {
            throw AIError.consentRequired
        }
        consumedBatchConsents.insert(consent.id)
        let budget = budgetForConsent(consent)

        var results: [UUID: PoseCandidateSet] = [:]
        for photoID in consent.photoIDs {
            try Task.checkCancellation()
            let set = try await executePoseRun(
                photoID: photoID,
                consent: consent,
                budget: budget,
                allowBatchReuse: true
            )
            results[photoID] = set
        }
        return results
    }

    /// 將使用者明確挑選的候選圖透過既有 `storage.saveProcessed` + `LibraryStore.commitProtectedPoseResult` 原子寫入，成功後清除暫存。
    @discardableResult
    public func adopt(
        candidateID: UUID,
        photoID: UUID
    ) async throws -> EnhancementOutcome {
        pruneInvalidPoseRuns(excludingPhotoID: photoID)
        guard let pending = pendingPoseRunsByPhotoID[photoID],
              pending.candidateIDs.contains(candidateID) else {
            throw PosePipelineError.candidateUnavailable
        }

        guard let photo = libraryStore.photos.first(where: { $0.id == photoID }) else {
            discardPendingPoseRun(for: photoID)
            throw LibraryStoreError.photoNotFound(photoID)
        }

        let currentMaster = libraryStore.aiSettings.masterEnabled
        guard currentMaster,
              currentMaster == pending.masterEnabled,
              photo.options == pending.startOptions,
              photo.options.activePoseIntent == pending.intent,
              photo.originalFilename == pending.originalFilename else {
            discardPendingPoseRun(for: photoID)
            throw AIError.settingsChanged
        }

        let currentRoute: GeminiRoute
        do {
            currentRoute = try routeStore.loadRoute()
        } catch {
            discardPendingPoseRun(for: photoID)
            throw AIError.routeUnavailable
        }
        guard currentRoute == pending.route else {
            discardPendingPoseRun(for: photoID)
            throw AIError.consentRequired
        }

        let storage = libraryStore.storage
        let originalFilename = photo.originalFilename
        let originalDigest: String
        do {
            originalDigest = try await Task.detached(priority: .userInitiated) {
                let data = try storage.loadOriginalData(filename: originalFilename)
                return Self.sha256Hex(for: data)
            }.value
        } catch {
            discardPendingPoseRun(for: photoID)
            throw AIError.settingsChanged
        }

        try Task.checkCancellation()
        guard originalDigest == pending.originalDigest else {
            discardPendingPoseRun(for: photoID)
            throw AIError.settingsChanged
        }

        guard pendingPoseRunsByPhotoID[photoID]?.runID == pending.runID else {
            throw PosePipelineError.candidateUnavailable
        }

        guard candidateStore.candidateExists(runID: pending.runID, candidateID: candidateID) else {
            discardPendingPoseRun(for: photoID)
            throw PosePipelineError.candidateUnavailable
        }

        let candidatePNGData: Data
        do {
            let store = candidateStore
            let runID = pending.runID
            candidatePNGData = try await Task.detached(priority: .userInitiated) {
                try store.loadFullResolutionPNG(runID: runID, candidateID: candidateID)
            }.value
        } catch {
            discardPendingPoseRun(for: photoID)
            throw PosePipelineError.candidateUnavailable
        }

        try Task.checkCancellation()
        guard pendingPoseRunsByPhotoID[photoID]?.runID == pending.runID,
              let latestPhoto = libraryStore.photos.first(where: { $0.id == photoID }),
              libraryStore.aiSettings.masterEnabled == pending.masterEnabled,
              latestPhoto.options == pending.startOptions,
              latestPhoto.originalFilename == pending.originalFilename else {
            discardPendingPoseRun(for: photoID)
            throw AIError.settingsChanged
        }

        let savedFilename: String
        do {
            savedFilename = try libraryStore.storage.saveProcessed(
                data: candidatePNGData,
                photoID: photoID,
                fingerprint: pending.fingerprint,
                fileExtension: "png"
            )
        } catch {
            throw AIError.librarySaveFailed
        }

        do {
            try libraryStore.commitProtectedPoseResult(
                photoID: photoID,
                processedFilename: savedFilename,
                fingerprint: pending.fingerprint,
                signature: pending.signature
            )
        } catch {
            throw AIError.librarySaveFailed
        }

        discardPendingPoseRun(for: photoID)
        clearLastFailure(for: photoID)
        return .enhanced(processedFilename: savedFilename, fingerprint: pending.fingerprint)
    }

    /// 清除指定 `runID` 之私有暫存候選與待選狀態；若選擇保留原相，可呼叫本方法或 `keepOriginal(runID:)`。
    public func discard(runID: UUID) {
        for (photoID, pending) in pendingPoseRunsByPhotoID where pending.runID == runID {
            pendingPoseRunsByPhotoID.removeValue(forKey: photoID)
        }
        candidateStore.discard(runID: runID)
    }

    /// 明確選擇保留原相：清除此輪私有暫存而不寫入或變更相片庫。
    public func keepOriginal(runID: UUID) {
        discard(runID: runID)
    }

    private func budgetForConsent(_ consent: PoseRunConsent) -> PoseRequestBudget {
        if let existing = budgetsByConsentID[consent.id] {
            return existing
        }
        let created = PoseRequestBudget(consent: consent)
        budgetsByConsentID[consent.id] = created
        return created
    }

    private func executePoseRun(
        photoID: UUID,
        consent: PoseRunConsent,
        budget: PoseRequestBudget,
        allowBatchReuse: Bool
    ) async throws -> PoseCandidateSet {
        pruneDeletedPhotoAnalyses()
        pruneInvalidPoseRuns()

        guard consent.photoIDs.contains(photoID),
              let consentedIntent = consent.intent(for: photoID) else {
            throw AIError.consentRequired
        }
        if !allowBatchReuse, consumedBatchConsents.contains(consent.id) {
            throw AIError.consentRequired
        }
        let consentKey = ConsentPhotoKey(consentID: consent.id, photoID: photoID)
        guard !consumedConsentPhotos.contains(consentKey) else {
            throw AIError.consentRequired
        }
        consumedConsentPhotos.insert(consentKey)

        guard let photo = libraryStore.photos.first(where: { $0.id == photoID }) else {
            throw LibraryStoreError.photoNotFound(photoID)
        }

        let startOptions = photo.options
        let startOriginalFilename = photo.originalFilename
        let startMasterEnabled = libraryStore.aiSettings.masterEnabled
        guard startMasterEnabled else {
            return PoseCandidateSet(
                runID: UUID(),
                photoID: photoID,
                intent: consentedIntent,
                fingerprint: "",
                signature: "",
                plan: nil,
                expectedCandidateCount: 0,
                candidates: [],
                rejectedCandidates: [],
                stopReason: .skipped([.masterDisabled], suggestion: nil)
            )
        }
        guard let activeIntent = startOptions.activePoseIntent,
              activeIntent == consentedIntent else {
            throw AIError.settingsChanged
        }

        // 取消任何仍在進行的舊任務，並清除同相片舊候選暫存（令舊 runID 立即過期）。
        inFlightEntries[photoID]?.task.cancel()
        inFlightPoseEntries[photoID]?.task.cancel()
        discardPendingPoseRun(for: photoID)

        let runID = UUID()
        let entryToken = UUID()
        let storage = libraryStore.storage
        let plannerModel = plannerModelName
        let editorModel = modelName
        let revision = apiRevision

        inFlightPhotoIDs.insert(photoID)

        let task = Task<PoseCandidateSet, Error> { [weak self] in
            guard let self else { throw CancellationError() }
            defer {
                self.poseStageByPhotoID.removeValue(forKey: photoID)
            }

            try Task.checkCancellation()
            try self.validateActivePoseExecution(
                photoID: photoID,
                token: entryToken,
                startOptions: startOptions,
                startOriginalFilename: startOriginalFilename,
                startMasterEnabled: startMasterEnabled,
                expectedRoute: consent.route
            )

            let loaded = try await Task.detached(priority: .userInitiated) {
                let data = try storage.loadOriginalData(filename: startOriginalFilename)
                let digest = Self.sha256Hex(for: data)
                return (data: data, digest: digest)
            }.value
            let originalData = loaded.data
            let originalDigest = loaded.digest

            try Task.checkCancellation()
            try self.validateActivePoseExecution(
                photoID: photoID,
                token: entryToken,
                startOptions: startOptions,
                startOriginalFilename: startOriginalFilename,
                startMasterEnabled: startMasterEnabled,
                expectedRoute: consent.route
            )

            let fingerprint = Self.makePoseFingerprint(
                originalDigest: originalDigest,
                intent: activeIntent,
                plannerModel: plannerModel,
                editorModel: editorModel,
                revision: revision
            )
            let expectedSignature = ProtectedPoseSignature.make(
                intent: activeIntent,
                plannerModel: plannerModel,
                editorModel: editorModel,
                revision: revision
            )

            if let latestPhoto = self.libraryStore.photos.first(where: { $0.id == photoID }),
               let existingFilename = latestPhoto.processedFilename,
               latestPhoto.processedFingerprint == fingerprint,
               latestPhoto.processedOrigin == .protectedPose(signature: expectedSignature),
               storage.processedFileExists(filename: existingFilename) {
                self.clearLastFailure(for: photoID)
                return PoseCandidateSet(
                    runID: runID,
                    photoID: photoID,
                    intent: activeIntent,
                    fingerprint: fingerprint,
                    signature: expectedSignature,
                    plan: nil,
                    expectedCandidateCount: 0,
                    candidates: [],
                    rejectedCandidates: [],
                    stopReason: .reusedCached(processedFilename: existingFilename, fingerprint: fingerprint)
                )
            }

            let cacheKey = AnalysisCacheKey(photoID: photoID, originalDigest: originalDigest)
            let cached = self.bodyAnalysisCache[cacheKey]
            let analysisResult = await self.planner.analyzePose(
                for: startOptions,
                masterEnabled: startMasterEnabled,
                imageData: originalData,
                filename: startOriginalFilename,
                cachedAnalysis: cached?.analysis,
                cachedDimensions: cached?.dimensions
            )

            try Task.checkCancellation()
            try self.validateActivePoseExecution(
                photoID: photoID,
                token: entryToken,
                startOptions: startOptions,
                startOriginalFilename: startOriginalFilename,
                startMasterEnabled: startMasterEnabled,
                expectedRoute: consent.route
            )

            if let bodyAnalysis = analysisResult.bodyAnalysis, cached == nil {
                self.storeBodyAnalysis(
                    CachedBodyAnalysis(dimensions: bodyAnalysis.imageDimensions, analysis: bodyAnalysis),
                    for: cacheKey
                )
            }

            guard let gateFacts = analysisResult.gateFacts,
                  let bodyAnalysis = analysisResult.bodyAnalysis else {
                self.clearLastFailure(for: photoID)
                return PoseCandidateSet(
                    runID: runID,
                    photoID: photoID,
                    intent: activeIntent,
                    fingerprint: fingerprint,
                    signature: expectedSignature,
                    plan: nil,
                    expectedCandidateCount: 0,
                    candidates: [],
                    rejectedCandidates: [],
                    stopReason: .skipped(analysisResult.skipReasons, suggestion: analysisResult.suggestion)
                )
            }

            let originalUpright: UprightRGBAImage
            if let existingUpright = analysisResult.uprightImage {
                originalUpright = existingUpright
            } else {
                originalUpright = try await Task.detached(priority: .userInitiated) {
                    do {
                        return try OrientedImageCodec.decodeUpright(from: originalData)
                    } catch {
                        throw AIError.invalidResponse
                    }
                }.value
            }

            let apiKey: String?
            do {
                apiKey = try self.apiKeyStore.loadAPIKey()
            } catch {
                throw AIError.missingKey
            }
            guard let validKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !validKey.isEmpty else {
                throw AIError.missingKey
            }

            self.clearLastFailure(for: photoID)

            do {
                let candidateSet = try await PosePipeline.execute(
                    runID: runID,
                    photoID: photoID,
                    intent: activeIntent,
                    originalFilename: startOriginalFilename,
                    originalDigest: originalDigest,
                    fingerprint: fingerprint,
                    signature: expectedSignature,
                    masterEnabled: startMasterEnabled,
                    options: startOptions,
                    originalUpright: originalUpright,
                    originalAnalysis: bodyAnalysis,
                    gateFacts: gateFacts,
                    route: consent.route,
                    apiKey: validKey,
                    budget: budget,
                    structuredClient: self.structuredClient,
                    imageClient: self.client,
                    bodyAnalyzer: self.planner.bodyAnalyzer,
                    candidateStore: self.candidateStore,
                    validateActive: { @MainActor [weak self] in
                        try Task.checkCancellation()
                        guard let self else { throw CancellationError() }
                        try self.validateActivePoseExecution(
                            photoID: photoID,
                            token: entryToken,
                            startOptions: startOptions,
                            startOriginalFilename: startOriginalFilename,
                            startMasterEnabled: startMasterEnabled,
                            expectedRoute: consent.route
                        )
                    },
                    onStageUpdate: { @MainActor [weak self] stage, _, _ in
                        guard let self, self.inFlightPoseEntries[photoID]?.token == entryToken else { return }
                        self.poseStageByPhotoID[photoID] = stage
                    }
                )

                try Task.checkCancellation()
                try self.validateActivePoseExecution(
                    photoID: photoID,
                    token: entryToken,
                    startOptions: startOptions,
                    startOriginalFilename: startOriginalFilename,
                    startMasterEnabled: startMasterEnabled,
                    expectedRoute: consent.route
                )

                if candidateSet.candidates.isEmpty {
                    self.candidateStore.discard(runID: runID)
                    self.pendingPoseRunsByPhotoID.removeValue(forKey: photoID)
                } else {
                    self.pendingPoseRunsByPhotoID[photoID] = PendingPoseRun(
                        runID: candidateSet.runID,
                        photoID: photoID,
                        intent: activeIntent,
                        startOptions: startOptions,
                        originalFilename: startOriginalFilename,
                        originalDigest: originalDigest,
                        masterEnabled: startMasterEnabled,
                        route: consent.route,
                        fingerprint: fingerprint,
                        signature: expectedSignature,
                        candidateIDs: Set(candidateSet.candidates.map(\.id))
                    )
                }
                self.clearLastFailure(for: photoID)
                return candidateSet
            } catch is CancellationError {
                self.candidateStore.discard(runID: runID)
                throw CancellationError()
            } catch let aiError as AIError where aiError == .cancelled {
                self.candidateStore.discard(runID: runID)
                throw AIError.cancelled
            } catch {
                self.candidateStore.discard(runID: runID)
                if self.inFlightPoseEntries[photoID]?.token == entryToken {
                    let failure = EnhancementStepFailure(
                        photoID: photoID,
                        step: .pose([.posture]),
                        stepIndex: 1,
                        totalSteps: activeIntent.maxRequestsPerPhoto,
                        error: error as? AIError,
                        message: error.localizedDescription
                    )
                    self.lastFailure = failure
                    self.lastFailureByPhotoID[photoID] = failure
                }
                throw error
            }
        }

        let entry = InFlightPoseEntry(token: entryToken, runID: runID, task: task)
        inFlightPoseEntries[photoID] = entry

        defer {
            if inFlightPoseEntries[photoID]?.token == entryToken {
                inFlightPoseEntries.removeValue(forKey: photoID)
                if inFlightEntries[photoID] == nil {
                    inFlightPhotoIDs.remove(photoID)
                }
            }
        }

        do {
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                Task { @MainActor [weak self] in
                    guard let self, self.inFlightPoseEntries[photoID]?.token == entryToken else { return }
                    self.inFlightPoseEntries[photoID]?.task.cancel()
                    self.candidateStore.discard(runID: runID)
                }
            }
        } catch is CancellationError {
            candidateStore.discard(runID: runID)
            throw AIError.cancelled
        } catch {
            throw error
        }
    }

    /// 只讀本機預檢：判斷相片會重用快取、因頭面保護資格不足略過，抑或需要發送 1 次自然修姿請求。
    public func preflight(photoID: UUID) async throws -> EnhancementPreflight {
        pruneDeletedPhotoAnalyses()
        guard let photo = libraryStore.photos.first(where: { $0.id == photoID }) else {
            throw LibraryStoreError.photoNotFound(photoID)
        }

        let masterEnabled = libraryStore.aiSettings.masterEnabled
        guard masterEnabled else {
            return .skipped(reasons: [.masterDisabled])
        }
        guard !photo.options.activePoseStyles.isEmpty else {
            return .skipped(reasons: [.allOptionsDisabled])
        }

        let storage = libraryStore.storage
        let originalFilename = photo.originalFilename
        let activeStyles = photo.options.activePoseStyles
        let steps: [EnhancementStep] = [.pose(activeStyles)]
        let model = modelName
        let revision = apiRevision

        let prepared = try await Task.detached(priority: .userInitiated) {
            let originalData = try storage.loadOriginalData(filename: originalFilename)
            let originalDigest = Self.sha256Hex(for: originalData)
            let fingerprint = Self.makeFingerprint(
                originalDigest: originalDigest,
                steps: steps,
                model: model,
                revision: revision
            )
            return (originalData: originalData, originalDigest: originalDigest, fingerprint: fingerprint)
        }.value

        let expectedSignature = ProtectedPoseSignature.make(
            styles: activeStyles,
            model: modelName,
            revision: apiRevision
        )

        if let latestPhoto = libraryStore.photos.first(where: { $0.id == photoID }),
           let existingFilename = latestPhoto.processedFilename,
           latestPhoto.processedFingerprint == prepared.fingerprint,
           latestPhoto.processedOrigin == .protectedPose(signature: expectedSignature),
           storage.processedFileExists(filename: existingFilename) {
            return .cached(processedFilename: existingFilename, fingerprint: prepared.fingerprint)
        }

        let cacheKey = AnalysisCacheKey(photoID: photoID, originalDigest: prepared.originalDigest)
        let cached = analysisCache[cacheKey]
        let analysis = await planner.analyze(
            for: photo.options,
            masterEnabled: masterEnabled,
            imageData: prepared.originalData,
            filename: originalFilename,
            cachedDetection: cached?.detection,
            cachedDimensions: cached?.dimensions
        )

        if let detection = analysis.detection,
           let dimensions = analysis.plan.dimensions,
           cached == nil {
            storeAnalysis(
                CachedPoseAnalysis(dimensions: dimensions, detection: detection),
                for: cacheKey
            )
        }

        let plan = analysis.plan
        guard plan.shouldCallAPI, !plan.steps.isEmpty else {
            return .skipped(reasons: plan.skippedReasons)
        }

        return .needsRequests(
            remainingSteps: plan.steps,
            totalSteps: plan.steps.count,
            skippedReasons: plan.skippedReasons
        )
    }

    /// 執行單張相片受頭面保護的自然修姿；失敗或驗證不安全時絕不存檔或修改已有版本。
    /// - Parameter approvedRoute: 使用者明確確認的連線路線；傳入 `nil` 時只作本機檢查而不發送網絡請求。
    @discardableResult
    public func enhance(
        photoID: UUID,
        approvedRoute: GeminiRoute?
    ) async throws -> EnhancementOutcome {
        pruneDeletedPhotoAnalyses()
        guard let photo = libraryStore.photos.first(where: { $0.id == photoID }) else {
            throw LibraryStoreError.photoNotFound(photoID)
        }

        let startOptions = photo.options
        let startOriginalFilename = photo.originalFilename
        let startMasterEnabled = libraryStore.aiSettings.masterEnabled
        let signature = RequestSignature(
            options: startOptions,
            originalFilename: startOriginalFilename,
            masterEnabled: startMasterEnabled,
            approvedRoute: approvedRoute
        )

        if var existing = inFlightEntries[photoID] {
            if existing.signature == signature, !existing.task.isCancelled {
                existing.activeWaiters += 1
                inFlightEntries[photoID] = existing
                return try await awaitEntry(existing, photoID: photoID)
            }
            existing.task.cancel()
        }

        let storage = libraryStore.storage
        let entryToken = UUID()
        inFlightPhotoIDs.insert(photoID)

        let task = Task<EnhancementOutcome, Error> { [weak self] in
            guard let self else { throw CancellationError() }
            defer {
                self.clearProgress(for: photoID, token: entryToken)
            }

            try Task.checkCancellation()
            try self.validateActiveExecution(
                photoID: photoID,
                token: entryToken,
                startOptions: startOptions,
                startOriginalFilename: startOriginalFilename,
                startMasterEnabled: startMasterEnabled
            )

            let loaded = try await Task.detached(priority: .userInitiated) {
                let data = try storage.loadOriginalData(filename: startOriginalFilename)
                let digest = Self.sha256Hex(for: data)
                return (data: data, digest: digest)
            }.value
            let originalData = loaded.data
            let originalDigest = loaded.digest

            try Task.checkCancellation()
            try self.validateActiveExecution(
                photoID: photoID,
                token: entryToken,
                startOptions: startOptions,
                startOriginalFilename: startOriginalFilename,
                startMasterEnabled: startMasterEnabled
            )

            let cacheKey = AnalysisCacheKey(photoID: photoID, originalDigest: originalDigest)
            let cached = self.analysisCache[cacheKey]
            let analysis = await self.planner.analyze(
                for: startOptions,
                masterEnabled: startMasterEnabled,
                imageData: originalData,
                filename: startOriginalFilename,
                cachedDetection: cached?.detection,
                cachedDimensions: cached?.dimensions
            )

            try Task.checkCancellation()
            try self.validateActiveExecution(
                photoID: photoID,
                token: entryToken,
                startOptions: startOptions,
                startOriginalFilename: startOriginalFilename,
                startMasterEnabled: startMasterEnabled
            )

            if let detection = analysis.detection,
               let dimensions = analysis.plan.dimensions,
               cached == nil {
                self.storeAnalysis(
                    CachedPoseAnalysis(dimensions: dimensions, detection: detection),
                    for: cacheKey
                )
            }

            let plan = analysis.plan
            guard plan.shouldCallAPI,
                  let step = plan.steps.first,
                  let originalRegions = plan.poseRegions else {
                self.clearLastFailure(for: photoID)
                return .usedOriginal(reasons: plan.skippedReasons)
            }

            let fingerprint = Self.makeFingerprint(
                originalDigest: originalDigest,
                steps: plan.steps,
                model: self.modelName,
                revision: self.apiRevision
            )
            let expectedSignature = ProtectedPoseSignature.make(
                styles: Self.poseStyles(in: plan.steps),
                model: self.modelName,
                revision: self.apiRevision
            )

            if let latestPhoto = self.libraryStore.photos.first(where: { $0.id == photoID }),
               let existingFilename = latestPhoto.processedFilename,
               latestPhoto.processedFingerprint == fingerprint,
               latestPhoto.processedOrigin == .protectedPose(signature: expectedSignature),
               self.libraryStore.storage.processedFileExists(filename: existingFilename) {
                self.clearLastFailure(for: photoID)
                return .reusedCached(processedFilename: existingFilename, fingerprint: fingerprint)
            }

            guard let approvedRoute else {
                throw AIError.consentRequired
            }

            self.clearLastFailure(for: photoID)

            let savedFilename: String
            do {
                try Task.checkCancellation()
                try self.validateActiveExecution(
                    photoID: photoID,
                    token: entryToken,
                    startOptions: startOptions,
                    startOriginalFilename: startOriginalFilename,
                    startMasterEnabled: startMasterEnabled
                )

                let currentRoute: GeminiRoute
                do {
                    currentRoute = try self.routeStore.loadRoute()
                } catch {
                    throw AIError.routeUnavailable
                }

                guard currentRoute == approvedRoute else {
                    throw AIError.consentRequired
                }

                let apiKey: String?
                do {
                    apiKey = try self.apiKeyStore.loadAPIKey()
                } catch {
                    throw AIError.missingKey
                }

                guard let validKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !validKey.isEmpty else {
                    throw AIError.missingKey
                }

                self.updateProgress(
                    photoID: photoID,
                    token: entryToken,
                    step: step,
                    stepIndex: 1,
                    totalSteps: 1
                )

                let preparedUpload = try await Task.detached(priority: .userInitiated) {
                    let upright: UprightRGBAImage
                    if let cachedUpright = analysis.uprightImage {
                        upright = cachedUpright
                    } else {
                        do {
                            upright = try OrientedImageCodec.decodeUpright(from: originalData)
                        } catch {
                            throw AIError.invalidResponse
                        }
                    }
                    let uploadPayload = try OrientedImageCodec.encodeUprightUploadImage(upright)
                    return (upright: upright, uploadData: uploadPayload.data, uploadMimeType: uploadPayload.mimeType)
                }.value

                try Task.checkCancellation()
                try self.validateActiveExecution(
                    photoID: photoID,
                    token: entryToken,
                    startOptions: startOptions,
                    startOriginalFilename: startOriginalFilename,
                    startMasterEnabled: startMasterEnabled
                )

                let prompt = PromptBuilder.buildPrompt(for: step)
                let result = try await self.client.enhanceImage(
                    imageData: preparedUpload.uploadData,
                    mimeType: preparedUpload.uploadMimeType,
                    prompt: prompt,
                    expandToFourByThree: false,
                    apiKey: validKey,
                    route: currentRoute
                )

                try Task.checkCancellation()
                try self.validateActiveExecution(
                    photoID: photoID,
                    token: entryToken,
                    startOptions: startOptions,
                    startOriginalFilename: startOriginalFilename,
                    startMasterEnabled: startMasterEnabled
                )

                let compositedPNG = try await ProtectedPoseCompositor.verifyAndComposite(
                    originalUpright: preparedUpload.upright,
                    originalRegions: originalRegions,
                    returnedImageData: result.imageData,
                    subjectDetector: self.planner.subjectDetector
                )

                try Task.checkCancellation()
                try self.validateActiveExecution(
                    photoID: photoID,
                    token: entryToken,
                    startOptions: startOptions,
                    startOriginalFilename: startOriginalFilename,
                    startMasterEnabled: startMasterEnabled
                )

                savedFilename = try self.libraryStore.storage.saveProcessed(
                    data: compositedPNG,
                    photoID: photoID,
                    fingerprint: fingerprint,
                    fileExtension: "png"
                )

                try Task.checkCancellation()
                try self.validateActiveExecution(
                    photoID: photoID,
                    token: entryToken,
                    startOptions: startOptions,
                    startOriginalFilename: startOriginalFilename,
                    startMasterEnabled: startMasterEnabled
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let aiError as AIError where aiError == .cancelled {
                throw AIError.cancelled
            } catch {
                self.recordFailure(
                    photoID: photoID,
                    token: entryToken,
                    step: step,
                    stepIndex: 1,
                    totalSteps: 1,
                    error: error
                )
                throw error
            }

            do {
                try self.libraryStore.commitProtectedPoseResult(
                    photoID: photoID,
                    processedFilename: savedFilename,
                    fingerprint: fingerprint,
                    signature: expectedSignature
                )
            } catch {
                let saveError = AIError.librarySaveFailed
                self.recordFailure(
                    photoID: photoID,
                    token: entryToken,
                    step: step,
                    stepIndex: 1,
                    totalSteps: 1,
                    error: saveError
                )
                throw saveError
            }
            self.clearLastFailure(for: photoID)

            return .enhanced(processedFilename: savedFilename, fingerprint: fingerprint)
        }

        let entry = InFlightEntry(
            token: entryToken,
            signature: signature,
            task: task,
            activeWaiters: 1
        )
        inFlightEntries[photoID] = entry
        return try await awaitEntry(entry, photoID: photoID)
    }

    private func storeBodyAnalysis(_ analysis: CachedBodyAnalysis, for key: AnalysisCacheKey) {
        pruneDeletedPhotoAnalyses()
        guard libraryStore.photos.contains(where: { $0.id == key.photoID }) else { return }

        bodyAnalysisCacheOrder.removeAll { $0 == key }
        bodyAnalysisCacheOrder.append(key)
        bodyAnalysisCache[key] = analysis

        while bodyAnalysisCache.count > Self.maxRetainedBodyAnalyses, !bodyAnalysisCacheOrder.isEmpty {
            let oldest = bodyAnalysisCacheOrder.removeFirst()
            bodyAnalysisCache.removeValue(forKey: oldest)
        }
    }

    private func storeAnalysis(_ analysis: CachedPoseAnalysis, for key: AnalysisCacheKey) {
        pruneDeletedPhotoAnalyses()
        guard libraryStore.photos.contains(where: { $0.id == key.photoID }) else { return }

        analysisCacheOrder.removeAll { $0 == key }
        analysisCacheOrder.append(key)
        analysisCache[key] = analysis

        while analysisCache.count > Self.maxRetainedAnalyses, !analysisCacheOrder.isEmpty {
            let oldest = analysisCacheOrder.removeFirst()
            analysisCache.removeValue(forKey: oldest)
        }
    }

    private func pruneDeletedPhotoAnalyses() {
        let existingPhotoIDs = Set(libraryStore.photos.map(\.id))
        if !analysisCache.isEmpty || !analysisCacheOrder.isEmpty {
            analysisCacheOrder.removeAll { !existingPhotoIDs.contains($0.photoID) }
            for key in Array(analysisCache.keys) where !existingPhotoIDs.contains(key.photoID) {
                analysisCache.removeValue(forKey: key)
            }
        }
        if !bodyAnalysisCache.isEmpty || !bodyAnalysisCacheOrder.isEmpty {
            bodyAnalysisCacheOrder.removeAll { !existingPhotoIDs.contains($0.photoID) }
            for key in Array(bodyAnalysisCache.keys) where !existingPhotoIDs.contains(key.photoID) {
                bodyAnalysisCache.removeValue(forKey: key)
            }
        }
    }

    private func pruneInvalidPoseRuns(excludingPhotoID excludedPhotoID: UUID? = nil) {
        let currentRoute = try? routeStore.loadRoute()
        candidateStore.cleanupInvalidRuns(
            validPhotos: libraryStore.photos,
            masterEnabled: libraryStore.aiSettings.masterEnabled,
            currentRoute: currentRoute
        )
        let photosByID = Dictionary(uniqueKeysWithValues: libraryStore.photos.map { ($0.id, $0) })
        let master = libraryStore.aiSettings.masterEnabled
        for (photoID, pending) in pendingPoseRunsByPhotoID where photoID != excludedPhotoID {
            guard let photo = photosByID[photoID],
                  master,
                  master == pending.masterEnabled,
                  photo.options == pending.startOptions,
                  photo.options.activePoseIntent == pending.intent,
                  photo.originalFilename == pending.originalFilename,
                  currentRoute == pending.route else {
                pendingPoseRunsByPhotoID.removeValue(forKey: photoID)
                candidateStore.discard(runID: pending.runID)
                continue
            }
        }
    }

    private func discardPendingPoseRun(for photoID: UUID) {
        if let pending = pendingPoseRunsByPhotoID.removeValue(forKey: photoID) {
            candidateStore.discard(runID: pending.runID)
        }
        candidateStore.discardRuns(forPhotoID: photoID)
    }

    private func validateActivePoseExecution(
        photoID: UUID,
        token: UUID,
        startOptions: EnhancementOptions,
        startOriginalFilename: String,
        startMasterEnabled: Bool,
        expectedRoute: GeminiRoute
    ) throws {
        guard inFlightPoseEntries[photoID]?.token == token else {
            throw CancellationError()
        }
        guard let currentPhoto = libraryStore.photos.first(where: { $0.id == photoID }),
              currentPhoto.options == startOptions,
              currentPhoto.originalFilename == startOriginalFilename,
              libraryStore.aiSettings.masterEnabled == startMasterEnabled else {
            throw AIError.settingsChanged
        }
        let currentRoute: GeminiRoute
        do {
            currentRoute = try routeStore.loadRoute()
        } catch {
            throw AIError.routeUnavailable
        }
        guard currentRoute == expectedRoute else {
            throw AIError.consentRequired
        }
    }

    private func validateActiveExecution(
        photoID: UUID,
        token: UUID,
        startOptions: EnhancementOptions,
        startOriginalFilename: String,
        startMasterEnabled: Bool
    ) throws {
        guard inFlightEntries[photoID]?.token == token else {
            throw CancellationError()
        }
        guard let currentPhoto = libraryStore.photos.first(where: { $0.id == photoID }),
              currentPhoto.options == startOptions,
              currentPhoto.originalFilename == startOriginalFilename,
              libraryStore.aiSettings.masterEnabled == startMasterEnabled else {
            throw AIError.settingsChanged
        }
    }

    private func updateProgress(
        photoID: UUID,
        token: UUID,
        step: EnhancementStep,
        stepIndex: Int,
        totalSteps: Int
    ) {
        guard inFlightEntries[photoID]?.token == token else { return }
        let progress = EnhancementProgress(
            photoID: photoID,
            step: step,
            stepIndex: stepIndex,
            totalSteps: totalSteps
        )
        progressByPhotoID[photoID] = progress
        currentProgress = progress
    }

    private func clearProgress(for photoID: UUID, token: UUID) {
        guard inFlightEntries[photoID]?.token == token else { return }
        progressByPhotoID.removeValue(forKey: photoID)
        if currentProgress?.photoID == photoID {
            currentProgress = progressByPhotoID.values.first
        }
    }

    private func recordFailure(
        photoID: UUID,
        token: UUID,
        step: EnhancementStep,
        stepIndex: Int,
        totalSteps: Int,
        error: any Error
    ) {
        guard inFlightEntries[photoID]?.token == token else { return }
        let failure = EnhancementStepFailure(
            photoID: photoID,
            step: step,
            stepIndex: stepIndex,
            totalSteps: totalSteps,
            error: error as? AIError,
            message: error.localizedDescription
        )
        lastFailure = failure
        lastFailureByPhotoID[photoID] = failure
    }

    private static func poseStyles(in steps: [EnhancementStep]) -> Set<PoseStyle> {
        steps.reduce(into: Set<PoseStyle>()) { result, step in
            if case .pose(let styles) = step {
                result.formUnion(styles)
            }
        }
    }

    private func awaitEntry(_ entry: InFlightEntry, photoID: UUID) async throws -> EnhancementOutcome {
        defer {
            releaseWaiter(photoID: photoID, token: entry.token)
        }

        do {
            return try await withTaskCancellationHandler {
                try await entry.task.value
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.cancelWaiter(photoID: photoID, token: entry.token)
                }
            }
        } catch is CancellationError {
            throw AIError.cancelled
        } catch {
            throw error
        }
    }

    private func cancelWaiter(photoID: UUID, token: UUID) {
        guard let entry = inFlightEntries[photoID], entry.token == token else { return }
        if entry.activeWaiters <= 1 {
            entry.task.cancel()
        }
    }

    private func releaseWaiter(photoID: UUID, token: UUID) {
        guard var entry = inFlightEntries[photoID], entry.token == token else { return }
        entry.activeWaiters -= 1
        if entry.activeWaiters <= 0 {
            inFlightEntries.removeValue(forKey: photoID)
            if inFlightPoseEntries[photoID] == nil {
                inFlightPhotoIDs.remove(photoID)
            }
            progressByPhotoID.removeValue(forKey: photoID)
            if currentProgress?.photoID == photoID {
                currentProgress = progressByPhotoID.values.first
            }
        } else {
            inFlightEntries[photoID] = entry
        }
    }
}
