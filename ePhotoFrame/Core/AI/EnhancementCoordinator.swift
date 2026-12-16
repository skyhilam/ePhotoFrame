import CryptoKit
import Foundation
import Observation

public enum EnhancementOutcome: Equatable, Sendable {
    case enhanced(processedFilename: String, fingerprint: String)
    case reusedCached(processedFilename: String, fingerprint: String)
    case usedOriginal(reasons: [EnhancementSkipReason])
}

/// 不發送網絡請求的本機預檢結果，供 UI 顯示預計請求步驟與是否從中斷點續做。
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
        switch self {
        case .needsRequests(let remainingSteps, let totalSteps, _):
            return remainingSteps.count < totalSteps
        case .cached, .skipped:
            return false
        }
    }
}

/// 單張相片進行逐步修圖時的即時進度。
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

/// 協調 AI 修圖：逐步串行執行有效功能、計算多步指紋去重、強制每次請求前驗證同意與路線，並於失敗重試時從斷點續做。
@MainActor
@Observable
public final class EnhancementCoordinator {
    nonisolated public static let pipelineVersion = 2
    static let maxRetainedCheckpoints = 4

    public private(set) var inFlightPhotoIDs: Set<UUID> = []
    public private(set) var currentProgress: EnhancementProgress?
    public private(set) var progressByPhotoID: [UUID: EnhancementProgress] = [:]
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

    private struct Checkpoint: Equatable, Sendable {
        let photoID: UUID
        let originalDigest: String
        let steps: [EnhancementStep]
        let modelName: String
        let apiRevision: String
        let approvedRoute: GeminiRoute
        let completedStepCount: Int
        let lastOutputData: Data
        let lastOutputMimeType: String
    }

    private let libraryStore: LibraryStore
    private let apiKeyStore: any APIKeyStore
    private let routeStore: any GeminiEndpointStore
    private let planner: EnhancementPlanner
    private let client: any ImageEnhancingClient
    private let modelName: String
    private let apiRevision: String

    private var inFlightEntries: [UUID: InFlightEntry] = [:]
    private var checkpoints: [UUID: Checkpoint] = [:]
    private var checkpointOrder: [UUID] = []

    var retainedCheckpointPhotoIDs: [UUID] {
        checkpointOrder
    }

    public init(
        libraryStore: LibraryStore,
        apiKeyStore: any APIKeyStore,
        routeStore: any GeminiEndpointStore,
        planner: EnhancementPlanner = EnhancementPlanner(),
        client: any ImageEnhancingClient = GeminiImageClient(),
        modelName: String = GeminiImageClient.modelName,
        apiRevision: String = GeminiImageClient.apiRevision
    ) {
        self.libraryStore = libraryStore
        self.apiKeyStore = apiKeyStore
        self.routeStore = routeStore
        self.planner = planner
        self.client = client
        self.modelName = modelName
        self.apiRevision = apiRevision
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
    }

    public func cancelAll() {
        for entry in inFlightEntries.values {
            entry.task.cancel()
        }
    }

    /// 清除指定相片於記憶體保留的續做 checkpoint 與次序紀錄，但不會取消進行中的任務，亦不會清除失敗紀錄。
    public func discardCheckpoint(for photoID: UUID) {
        removeCheckpoint(for: photoID)
    }

    /// 清除所有於記憶體保留的續做 checkpoint 與次序紀錄，但不會取消進行中的任務，亦不會清除失敗紀錄。
    public func discardAllCheckpoints() {
        checkpoints.removeAll()
        checkpointOrder.removeAll()
    }

    public static func sha256Hex(for data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// 計算多步處理版本指紋：sha256(原相)|流程版本|有序步驟|prompt 版本|model|revision。
    public static func makeFingerprint(
        originalData: Data,
        steps: [EnhancementStep],
        model: String = GeminiImageClient.modelName,
        revision: String = GeminiImageClient.apiRevision
    ) -> String {
        let imageDigest = sha256Hex(for: originalData)
        let stepsComponent = steps.isEmpty
            ? "none"
            : steps.map(\.fingerprintComponent).joined(separator: ">")
        let rawSignature = "\(imageDigest)|pipeline=v\(pipelineVersion)|\(stepsComponent)|pv=\(PromptBuilder.version)|\(model)|\(revision)"
        return sha256Hex(for: Data(rawSignature.utf8))
    }

    /// 相容介面：依有效修圖設定展開有序步驟後計算多步指紋。
    public static func makeFingerprint(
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

    /// 只讀本機預檢：判斷相片會重用快取、全數略過，抑或需要發送哪些剩餘步驟（已計入記憶體 checkpoint）。
    public func preflight(photoID: UUID) async throws -> EnhancementPreflight {
        pruneDeletedPhotoCheckpoints()
        guard let photo = libraryStore.photos.first(where: { $0.id == photoID }) else {
            throw LibraryStoreError.photoNotFound(photoID)
        }

        let masterEnabled = libraryStore.aiSettings.masterEnabled
        let originalData = try libraryStore.storage.loadOriginalData(filename: photo.originalFilename)
        let plan = await planner.makePlan(
            for: photo.options,
            masterEnabled: masterEnabled,
            imageData: originalData,
            filename: photo.originalFilename
        )

        guard plan.shouldCallAPI, !plan.steps.isEmpty else {
            return .skipped(reasons: plan.skippedReasons)
        }

        let fingerprint = Self.makeFingerprint(
            originalData: originalData,
            steps: plan.steps,
            model: modelName,
            revision: apiRevision
        )
        let expectedSignature = ProtectedPoseSignature.make(
            styles: Self.poseStyles(in: plan.steps),
            model: modelName,
            revision: apiRevision
        )

        if let existingFilename = photo.processedFilename,
           photo.processedFingerprint == fingerprint,
           photo.processedOrigin == .protectedPose(signature: expectedSignature),
           libraryStore.storage.processedFileExists(filename: existingFilename) {
            return .cached(processedFilename: existingFilename, fingerprint: fingerprint)
        }

        let originalDigest = Self.sha256Hex(for: originalData)
        let currentRoute = try? routeStore.loadRoute()
        if let checkpoint = validCheckpoint(
            for: photoID,
            originalDigest: originalDigest,
            steps: plan.steps,
            route: currentRoute
        ) {
            let remaining = Array(plan.steps.dropFirst(checkpoint.completedStepCount))
            return .needsRequests(
                remainingSteps: remaining,
                totalSteps: plan.steps.count,
                skippedReasons: plan.skippedReasons
            )
        }

        return .needsRequests(
            remainingSteps: plan.steps,
            totalSteps: plan.steps.count,
            skippedReasons: plan.skippedReasons
        )
    }

    /// 執行單張相片逐步串行修圖；若已存在相同多步指紋的處理檔則直接重用，避免重複扣費。
    /// - Parameter approvedRoute: 使用者明確確認的連線路線；傳入 `nil` 時只作本機檢查而不發送網絡請求。
    @discardableResult
    public func enhance(
        photoID: UUID,
        approvedRoute: GeminiRoute?
    ) async throws -> EnhancementOutcome {
        pruneDeletedPhotoCheckpoints()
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

        let originalData = try libraryStore.storage.loadOriginalData(filename: startOriginalFilename)
        let originalDigest = Self.sha256Hex(for: originalData)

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

            let plan = await self.planner.makePlan(
                for: startOptions,
                masterEnabled: startMasterEnabled,
                imageData: originalData,
                filename: startOriginalFilename
            )

            try Task.checkCancellation()
            try self.validateActiveExecution(
                photoID: photoID,
                token: entryToken,
                startOptions: startOptions,
                startOriginalFilename: startOriginalFilename,
                startMasterEnabled: startMasterEnabled
            )

            guard plan.shouldCallAPI, !plan.steps.isEmpty else {
                self.removeCheckpoint(for: photoID)
                self.clearLastFailure(for: photoID)
                return .usedOriginal(reasons: plan.skippedReasons)
            }

            let fingerprint = Self.makeFingerprint(
                originalData: originalData,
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
                self.removeCheckpoint(for: photoID)
                self.clearLastFailure(for: photoID)
                return .reusedCached(processedFilename: existingFilename, fingerprint: fingerprint)
            }

            guard let approvedRoute else {
                throw AIError.consentRequired
            }

            self.clearLastFailure(for: photoID)

            var startIndex = 0
            var currentData = originalData
            var currentMimeType = plan.mimeType

            if let checkpoint = self.checkpoints[photoID] {
                let routeMatchesCheckpoint: Bool
                do {
                    let routeNow = try self.routeStore.loadRoute()
                    routeMatchesCheckpoint = (checkpoint.approvedRoute == approvedRoute && routeNow == approvedRoute)
                } catch {
                    routeMatchesCheckpoint = (checkpoint.approvedRoute == approvedRoute)
                }

                if routeMatchesCheckpoint,
                   checkpoint.originalDigest == originalDigest,
                   checkpoint.steps == plan.steps,
                   checkpoint.modelName == self.modelName,
                   checkpoint.apiRevision == self.apiRevision,
                   checkpoint.completedStepCount > 0,
                   checkpoint.completedStepCount < plan.steps.count {
                    startIndex = checkpoint.completedStepCount
                    currentData = checkpoint.lastOutputData
                    currentMimeType = checkpoint.lastOutputMimeType
                } else {
                    self.removeCheckpoint(for: photoID)
                }
            }

            for stepIndex in startIndex..<plan.steps.count {
                let step = plan.steps[stepIndex]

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
                        self.removeCheckpoint(for: photoID)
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
                        stepIndex: stepIndex + 1,
                        totalSteps: plan.steps.count
                    )

                    let prompt = PromptBuilder.buildPrompt(for: step)
                    let result = try await self.client.enhanceImage(
                        imageData: currentData,
                        mimeType: currentMimeType,
                        prompt: prompt,
                        expandToFourByThree: step.expandToFourByThree,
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

                    currentData = result.imageData
                    currentMimeType = result.mimeType

                    if stepIndex + 1 < plan.steps.count {
                        self.storeCheckpoint(
                            Checkpoint(
                                photoID: photoID,
                                originalDigest: originalDigest,
                                steps: plan.steps,
                                modelName: self.modelName,
                                apiRevision: self.apiRevision,
                                approvedRoute: approvedRoute,
                                completedStepCount: stepIndex + 1,
                                lastOutputData: currentData,
                                lastOutputMimeType: currentMimeType
                            )
                        )
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch let aiError as AIError where aiError == .cancelled {
                    throw AIError.cancelled
                } catch {
                    self.recordFailure(
                        photoID: photoID,
                        token: entryToken,
                        step: step,
                        stepIndex: stepIndex + 1,
                        totalSteps: plan.steps.count,
                        error: error
                    )
                    throw error
                }
            }

            let lastStep = plan.steps[plan.steps.count - 1]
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

                let fileExtension = Self.fileExtension(for: currentData, mimeType: currentMimeType)
                savedFilename = try self.libraryStore.storage.saveProcessed(
                    data: currentData,
                    photoID: photoID,
                    fingerprint: fingerprint,
                    fileExtension: fileExtension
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
                    step: lastStep,
                    stepIndex: plan.steps.count,
                    totalSteps: plan.steps.count,
                    error: error
                )
                throw error
            }

            self.libraryStore.attachProtectedPoseResult(
                photoID: photoID,
                processedFilename: savedFilename,
                fingerprint: fingerprint,
                signature: expectedSignature
            )
            self.removeCheckpoint(for: photoID)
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

    /// 寫入或更新 checkpoint 並將該相片移至次序末端；寫入前先清除已刪除相片的殘留項目，並於超出上限時逐一淘汰最舊項。
    private func storeCheckpoint(_ checkpoint: Checkpoint) {
        pruneDeletedPhotoCheckpoints()
        guard libraryStore.photos.contains(where: { $0.id == checkpoint.photoID }) else {
            removeCheckpoint(for: checkpoint.photoID)
            return
        }

        checkpointOrder.removeAll { $0 == checkpoint.photoID }
        checkpointOrder.append(checkpoint.photoID)
        checkpoints[checkpoint.photoID] = checkpoint

        while checkpoints.count > Self.maxRetainedCheckpoints, !checkpointOrder.isEmpty {
            let oldestPhotoID = checkpointOrder.removeFirst()
            checkpoints.removeValue(forKey: oldestPhotoID)
        }
        if checkpoints.count > Self.maxRetainedCheckpoints {
            for photoID in Array(checkpoints.keys) where checkpoints.count > Self.maxRetainedCheckpoints {
                checkpoints.removeValue(forKey: photoID)
            }
        }
    }

    private func removeCheckpoint(for photoID: UUID) {
        checkpoints.removeValue(forKey: photoID)
        checkpointOrder.removeAll { $0 == photoID }
    }

    private func pruneDeletedPhotoCheckpoints() {
        guard !checkpoints.isEmpty || !checkpointOrder.isEmpty else { return }
        let existingPhotoIDs = Set(libraryStore.photos.map(\.id))
        checkpointOrder.removeAll { !existingPhotoIDs.contains($0) }
        for photoID in Array(checkpoints.keys) where !existingPhotoIDs.contains(photoID) {
            checkpoints.removeValue(forKey: photoID)
        }
    }

    private func validCheckpoint(
        for photoID: UUID,
        originalDigest: String,
        steps: [EnhancementStep],
        route: GeminiRoute?
    ) -> Checkpoint? {
        guard let checkpoint = checkpoints[photoID],
              let route,
              checkpoint.originalDigest == originalDigest,
              checkpoint.steps == steps,
              checkpoint.modelName == modelName,
              checkpoint.apiRevision == apiRevision,
              checkpoint.approvedRoute == route,
              checkpoint.completedStepCount > 0,
              checkpoint.completedStepCount < steps.count else {
            return nil
        }
        return checkpoint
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
            removeCheckpoint(for: photoID)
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

    private static func fileExtension(for data: Data, mimeType: String) -> String {
        let fallback: String
        switch mimeType.lowercased() {
        case "image/png":
            fallback = "png"
        case "image/webp":
            fallback = "webp"
        case "image/heic":
            fallback = "heic"
        default:
            fallback = "jpg"
        }
        return ImageMetadata.preferredExtension(for: data, fallback: fallback)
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
            inFlightPhotoIDs.remove(photoID)
            progressByPhotoID.removeValue(forKey: photoID)
            if currentProgress?.photoID == photoID {
                currentProgress = progressByPhotoID.values.first
            }
        } else {
            inFlightEntries[photoID] = entry
        }
    }
}
