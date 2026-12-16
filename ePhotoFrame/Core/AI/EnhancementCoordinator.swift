import CryptoKit
import Foundation
import Observation

public enum EnhancementOutcome: Equatable, Sendable {
    case enhanced(processedFilename: String, fingerprint: String)
    case reusedCached(processedFilename: String, fingerprint: String)
    case usedOriginal(reasons: [EnhancementSkipReason])
}

/// 協調 AI 修圖：計算指紋去重、強制上傳前同意、限制每張相同時只有一個進行中請求並支援取消。
@MainActor
@Observable
public final class EnhancementCoordinator {
    public private(set) var inFlightPhotoIDs: Set<UUID> = []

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

    private let libraryStore: LibraryStore
    private let apiKeyStore: any APIKeyStore
    private let routeStore: any GeminiEndpointStore
    private let planner: EnhancementPlanner
    private let client: any ImageEnhancingClient
    private let modelName: String
    private let apiRevision: String

    private var inFlightEntries: [UUID: InFlightEntry] = [:]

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

    public func cancel(photoID: UUID) {
        inFlightEntries[photoID]?.task.cancel()
    }

    public func cancelAll() {
        for entry in inFlightEntries.values {
            entry.task.cancel()
        }
    }

    /// 計算處理版本指紋：sha256(原相) + effectiveOptions + model + revision。
    public static func makeFingerprint(
        originalData: Data,
        effectiveOptions: EnhancementOptions,
        model: String = GeminiImageClient.modelName,
        revision: String = GeminiImageClient.apiRevision
    ) -> String {
        let imageDigest = SHA256.hash(data: originalData)
            .map { String(format: "%02x", $0) }
            .joined()
        let rawSignature = "\(imageDigest)|\(effectiveOptions.fingerprintComponent)|\(model)|\(revision)"
        let signatureDigest = SHA256.hash(data: Data(rawSignature.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return signatureDigest
    }

    /// 執行單張相片修圖；若已存在相同指紋的處理檔則直接重用，避免重複扣費。
    /// - Parameter approvedRoute: 使用者明確確認的連線路線；傳入 `nil` 時只作本機檢查而不發送網絡請求。
    @discardableResult
    public func enhance(
        photoID: UUID,
        approvedRoute: GeminiRoute?
    ) async throws -> EnhancementOutcome {
        guard let photo = libraryStore.photos.first(where: { $0.id == photoID }) else {
            throw LibraryStoreError.photoNotFound(photoID)
        }

        let masterEnabled = libraryStore.aiSettings.masterEnabled
        let signature = RequestSignature(
            options: photo.options,
            originalFilename: photo.originalFilename,
            masterEnabled: masterEnabled,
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

        let originalData = try libraryStore.storage.loadOriginalData(filename: photo.originalFilename)
        let planner = self.planner
        let apiKeyStore = self.apiKeyStore
        let routeStore = self.routeStore
        let client = self.client
        let storage = libraryStore.storage
        let modelName = self.modelName
        let apiRevision = self.apiRevision

        let entryToken = UUID()
        inFlightPhotoIDs.insert(photoID)

        let task = Task<EnhancementOutcome, Error> {
            try Task.checkCancellation()

            let plan = await planner.makePlan(
                for: photo.options,
                masterEnabled: masterEnabled,
                imageData: originalData,
                filename: photo.originalFilename
            )

            try Task.checkCancellation()

            guard plan.shouldCallAPI else {
                return .usedOriginal(reasons: plan.skippedReasons)
            }

            let fingerprint = Self.makeFingerprint(
                originalData: originalData,
                effectiveOptions: plan.effectiveOptions,
                model: modelName,
                revision: apiRevision
            )

            if let existingFilename = photo.processedFilename,
               photo.processedFingerprint == fingerprint,
               storage.processedFileExists(filename: existingFilename) {
                return .reusedCached(processedFilename: existingFilename, fingerprint: fingerprint)
            }

            guard let approvedRoute else {
                throw AIError.consentRequired
            }

            let currentRoute: GeminiRoute
            do {
                currentRoute = try routeStore.loadRoute()
            } catch {
                throw AIError.routeUnavailable
            }

            guard currentRoute == approvedRoute else {
                throw AIError.consentRequired
            }

            let apiKey: String?
            do {
                apiKey = try apiKeyStore.loadAPIKey()
            } catch {
                throw AIError.missingKey
            }

            guard let validKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !validKey.isEmpty else {
                throw AIError.missingKey
            }

            let prompt = PromptBuilder.buildPrompt(for: plan.effectiveOptions)
            try Task.checkCancellation()

            let result = try await client.enhanceImage(
                imageData: originalData,
                mimeType: plan.mimeType,
                prompt: prompt,
                expandToFourByThree: plan.effectiveOptions.expand,
                apiKey: validKey,
                route: currentRoute
            )

            try Task.checkCancellation()

            let savedFilename = try storage.saveProcessed(
                data: result.imageData,
                photoID: photoID,
                fingerprint: fingerprint,
                fileExtension: "jpg"
            )

            try await MainActor.run {
                guard !Task.isCancelled,
                      self.inFlightEntries[photoID]?.token == entryToken else {
                    throw CancellationError()
                }
                self.libraryStore.attachProcessedResult(
                    photoID: photoID,
                    processedFilename: savedFilename,
                    fingerprint: fingerprint
                )
            }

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
        } else {
            inFlightEntries[photoID] = entry
        }
    }
}
