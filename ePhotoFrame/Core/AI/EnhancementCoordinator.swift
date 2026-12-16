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

/// 協調單步自然修姿：本機確認單人頭面與身體資格、上傳直立圖、驗證回圖安全後在 RGBA8 sRGB 無損合成並儲存 PNG。
@MainActor
@Observable
public final class EnhancementCoordinator {
    nonisolated public static let pipelineVersion = 3
    static let maxRetainedAnalyses = 32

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

    private struct AnalysisCacheKey: Hashable, Sendable {
        let photoID: UUID
        let originalDigest: String
    }

    private struct CachedPoseAnalysis: Sendable {
        let dimensions: ImageDimensions
        let detection: PoseSubjectDetection
    }

    private let libraryStore: LibraryStore
    private let apiKeyStore: any APIKeyStore
    private let routeStore: any GeminiEndpointStore
    private let planner: EnhancementPlanner
    private let client: any ImageEnhancingClient
    private let modelName: String
    private let apiRevision: String

    private var inFlightEntries: [UUID: InFlightEntry] = [:]
    private var analysisCache: [AnalysisCacheKey: CachedPoseAnalysis] = [:]
    private var analysisCacheOrder: [AnalysisCacheKey] = []

    var retainedCheckpointPhotoIDs: [UUID] { [] }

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
        guard !analysisCache.isEmpty || !analysisCacheOrder.isEmpty else { return }
        let existingPhotoIDs = Set(libraryStore.photos.map(\.id))
        analysisCacheOrder.removeAll { !existingPhotoIDs.contains($0.photoID) }
        for key in Array(analysisCache.keys) where !existingPhotoIDs.contains(key.photoID) {
            analysisCache.removeValue(forKey: key)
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
