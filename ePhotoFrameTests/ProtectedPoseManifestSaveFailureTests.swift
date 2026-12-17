import Foundation
import XCTest
@testable import ePhotoFrame

/// 令本檔可喺修正前嘅基準編譯：基準冇 commitProtectedPoseResult 時會用下面嘅預設實作（舊行為），失敗測試會因斷言失敗而變紅；HEAD 會用 LibraryStore 真正會 throw 嘅方法。
@MainActor
private protocol ProtectedPoseCommitting: AnyObject {
    func commitProtectedPoseResult(
        photoID: UUID,
        processedFilename: String,
        fingerprint: String,
        signature: String
    ) throws
    func attachProtectedPoseResult(
        photoID: UUID,
        processedFilename: String,
        fingerprint: String,
        signature: String
    )
}

extension ProtectedPoseCommitting {
    func commitProtectedPoseResult(
        photoID: UUID,
        processedFilename: String,
        fingerprint: String,
        signature: String
    ) throws {
        attachProtectedPoseResult(
            photoID: photoID,
            processedFilename: processedFilename,
            fingerprint: fingerprint,
            signature: signature
        )
    }
}

extension LibraryStore: ProtectedPoseCommitting {}

@MainActor
private func commitThroughWitness(
    _ store: some ProtectedPoseCommitting,
    photoID: UUID,
    processedFilename: String,
    fingerprint: String,
    signature: String
) throws {
    try store.commitProtectedPoseResult(
        photoID: photoID,
        processedFilename: processedFilename,
        fingerprint: fingerprint,
        signature: signature
    )
}

@MainActor
final class ProtectedPoseManifestSaveFailureTests: XCTestCase {
    private var tempDir: URL!
    private var realStorage: PhotoStorage!
    private var storage: FailingManifestSaveStorage!
    private var libraryStore: LibraryStore!
    private var keyStore: InMemoryAPIKeyStore!
    private var routeStore: InMemoryGeminiEndpointStore!

    override func setUp() async throws {
        tempDir = try TestFixtures.makeTemporaryDirectory(prefix: "ProtectedPoseManifestSaveFailureTests")
        realStorage = PhotoStorage(baseDirectory: tempDir)
        storage = FailingManifestSaveStorage(wrapping: realStorage)
        libraryStore = LibraryStore(storage: storage)
        keyStore = InMemoryAPIKeyStore(initialKey: "AIza-TEST-MANIFEST-FAILURE")
        routeStore = InMemoryGeminiEndpointStore()
    }

    override func tearDown() async throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func processedFilesOnDisk() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: realStorage.processedDirectory.path)) ?? []
    }

    /// 令本檔喺基準無需直接引用新增 enum case 亦可編譯，同時於 HEAD 精準辨識儲存失敗錯誤。
    private func isLibrarySaveFailed(_ error: AIError) -> Bool {
        String(describing: error) == "librarySaveFailed"
    }

    // MARK: - (a) & (b) Coordinator 層失敗防護與模擬重啟

    func testEnhanceWhenManifestSaveFailsPreservesOldEditOriginalAndSurvivesRestart() async throws {
        let pair = try PosePipelineFixtures.renderPostureImprovementPair(width: 240, height: 320)
        let orig = pair.original
        let cand = pair.candidate
        let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]
        let originalBytes = try realStorage.loadOriginalData(filename: photo.originalFilename)

        let oldEditBytes = TestFixtures.makeImageData(width: 240, height: 320, color: .systemTeal)
        let oldFingerprint = "old-protected-fp"
        let oldOriginSignature = ProtectedPoseSignature.make(styles: [.slim])
        let oldFilename = try realStorage.saveProcessed(
            data: oldEditBytes,
            photoID: photo.id,
            fingerprint: oldFingerprint,
            fileExtension: "png"
        )
        libraryStore.attachProtectedPoseResult(
            photoID: photo.id,
            processedFilename: oldFilename,
            fingerprint: oldFingerprint,
            signature: oldOriginSignature
        )
        XCTAssertEqual(Set(processedFilesOnDisk()), [oldFilename])

        let client = RecordingImageEnhancingClient(
            responses: [EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")]
        )
        let structuredClient = PosePipelineFixtures.makeDefaultStructuredClient()
        let analyzer = PosePipelineFixtures.makeMatchingAnalyzer(
            [(orig.analyzed.image.cgImage, orig.analyzed.analysis), (cand.analyzed.image.cgImage, cand.analyzed.analysis)],
            fallback: orig.analyzed.analysis
        )
        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(bodyAnalyzer: analyzer),
            client: client,
            structuredClient: structuredClient
        )

        let preflight = try await coordinator.preflightPose(photoID: photo.id)
        let consent = try PoseRunConsent(photoID: photo.id, preflight: preflight, route: .direct)
        let candidateSet = try await coordinator.runPose(photoID: photo.id, consent: consent)
        let candidateID = try XCTUnwrap(candidateSet.candidates.first?.id)

        storage.resetSaveCallCount()
        storage.shouldFailSave = true

        let thrownError: AIError
        do {
            let outcome = try await coordinator.adopt(candidateID: candidateID, photoID: photo.id)
            return XCTFail("Expected librarySaveFailed, got \(outcome)")
        } catch let error as AIError {
            XCTAssertTrue(isLibrarySaveFailed(error), "Unexpected AIError: \(error)")
            thrownError = error
        } catch {
            return XCTFail("Expected AIError, got \(error)")
        }

        // 不得自動重試，假 client 與 storage.save(manifest) 各只應被呼叫 1 次
        let calls = await client.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(storage.saveCallCount, 1)

        // lastFailure(for:) 應記錄本次儲存失敗，且不應留下處理中狀態
        let recordedFailure = try XCTUnwrap(coordinator.lastFailure(for: photo.id))
        XCTAssertEqual(recordedFailure.error, thrownError)
        XCTAssertTrue(isLibrarySaveFailed(try XCTUnwrap(recordedFailure.error)))
        XCTAssertEqual(recordedFailure.stepIndex, 1)
        XCTAssertEqual(recordedFailure.totalSteps, 1)
        XCTAssertEqual(coordinator.lastFailure?.error, thrownError)
        XCTAssertTrue(isLibrarySaveFailed(try XCTUnwrap(coordinator.lastFailure?.error)))
        XCTAssertFalse(coordinator.isProcessing(photoID: photo.id))

        // 記憶體資料保持原有原相及舊修圖版本
        let currentPhoto = try XCTUnwrap(libraryStore.photos.first(where: { $0.id == photo.id }))
        XCTAssertEqual(currentPhoto.originalFilename, photo.originalFilename)
        XCTAssertEqual(currentPhoto.processedFilename, oldFilename)
        XCTAssertEqual(currentPhoto.processedFingerprint, oldFingerprint)
        XCTAssertEqual(currentPhoto.processedOrigin, .protectedPose(signature: oldOriginSignature))

        // 舊修圖與原相 bytes 完整保留，未被採用的新 PNG 應已刪除
        XCTAssertEqual(try realStorage.loadOriginalData(filename: photo.originalFilename), originalBytes)
        XCTAssertEqual(try realStorage.loadProcessedData(filename: oldFilename), oldEditBytes)
        XCTAssertEqual(Set(processedFilesOnDisk()), [oldFilename])

        // (b) 模擬重啟：用同目錄健康 PhotoStorage 建新 LibraryStore，舊修圖引用與檔案仍完好
        let restartedStore = LibraryStore(storage: PhotoStorage(baseDirectory: tempDir))
        XCTAssertNil(restartedStore.storageError)
        XCTAssertEqual(restartedStore.photos.count, 1)
        let reloadedPhoto = restartedStore.photos[0]
        XCTAssertEqual(reloadedPhoto.originalFilename, photo.originalFilename)
        XCTAssertEqual(reloadedPhoto.processedFilename, oldFilename)
        XCTAssertEqual(reloadedPhoto.processedFingerprint, oldFingerprint)
        XCTAssertEqual(reloadedPhoto.processedOrigin, .protectedPose(signature: oldOriginSignature))
        XCTAssertEqual(try realStorage.loadProcessedData(filename: oldFilename), oldEditBytes)
    }

    func testEnhanceWhenManifestSaveFailsPreservesPendingSendFrozenFiles() async throws {
        let pair = try PosePipelineFixtures.renderPostureImprovementPair(width: 240, height: 320)
        let orig = pair.original
        let cand = pair.candidate
        let originalB = TestFixtures.makePortraitSceneData(width: 240, height: 320, backgroundColor: .systemOrange)
        let added = try libraryStore.add(imageDataList: [orig.pngData, originalB])

        let oldBytes = TestFixtures.makeImageData(width: 240, height: 320, color: .systemTeal)
        let oldFilename = try realStorage.saveProcessed(
            data: oldBytes,
            photoID: added[0].id,
            fingerprint: "old-fp",
            fileExtension: "png"
        )
        let oldSig = ProtectedPoseSignature.make(styles: [.slim])
        libraryStore.attachProtectedPoseResult(
            photoID: added[0].id,
            processedFilename: oldFilename,
            fingerprint: "old-fp",
            signature: oldSig
        )

        let frozenOnlyBytes = TestFixtures.makeImageData(width: 120, height: 160, color: .systemPurple)
        let frozenOnlyName = try realStorage.saveProcessed(
            data: frozenOnlyBytes,
            photoID: added[1].id,
            fingerprint: "frozen-only",
            fileExtension: "jpg"
        )
        let pendingStore = PendingSendStore(storage: realStorage)
        try pendingStore.create(items: [
            PendingSendItem(
                photoID: added[1].id,
                variant: .processed,
                originalFilename: added[1].originalFilename,
                originalSHA256: SyncPayload.sha256Hex(for: originalB),
                processedFilename: frozenOnlyName,
                processedSHA256: SyncPayload.sha256Hex(for: frozenOnlyBytes),
                processedFingerprint: "frozen-only",
                byteCount: frozenOnlyBytes.count
            )
        ])
        let pendingDataBefore = try Data(contentsOf: pendingStore.fileURL)

        let client = RecordingImageEnhancingClient(
            responses: [EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")]
        )
        let structuredClient = PosePipelineFixtures.makeDefaultStructuredClient()
        let analyzer = PosePipelineFixtures.makeMatchingAnalyzer(
            [(orig.analyzed.image.cgImage, orig.analyzed.analysis), (cand.analyzed.image.cgImage, cand.analyzed.analysis)],
            fallback: orig.analyzed.analysis
        )
        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(bodyAnalyzer: analyzer),
            client: client,
            structuredClient: structuredClient
        )

        let preflight = try await coordinator.preflightPose(photoID: added[0].id)
        let consent = try PoseRunConsent(photoID: added[0].id, preflight: preflight, route: .direct)
        let candidateSet = try await coordinator.runPose(photoID: added[0].id, consent: consent)
        let candidateID = try XCTUnwrap(candidateSet.candidates.first?.id)

        storage.shouldFailSave = true

        do {
            let outcome = try await coordinator.adopt(candidateID: candidateID, photoID: added[0].id)
            XCTFail("Expected librarySaveFailed, got \(outcome)")
        } catch let error as AIError {
            XCTAssertTrue(isLibrarySaveFailed(error), "Unexpected AIError: \(error)")
        } catch {
            XCTFail("Expected AIError, got \(error)")
        }

        XCTAssertEqual(try Data(contentsOf: pendingStore.fileURL), pendingDataBefore)
        XCTAssertEqual(try realStorage.loadProcessedData(filename: frozenOnlyName), frozenOnlyBytes)
        XCTAssertEqual(try realStorage.loadProcessedData(filename: oldFilename), oldBytes)
        XCTAssertEqual(Set(processedFilesOnDisk()), Set([oldFilename, frozenOnlyName]))
    }

    func testCommitProtectedPoseResultFailurePreservesAllFilesWhenPendingSendIsUnreadable() throws {
        let img = TestFixtures.makeImageData(width: 200, height: 240, color: .systemMint)
        let photo = try libraryStore.add(imageDataList: [img])[0]

        let oldBytes = TestFixtures.makeImageData(width: 200, height: 240, color: .systemGray)
        let oldFilename = try realStorage.saveProcessed(
            data: oldBytes,
            photoID: photo.id,
            fingerprint: "old-fp",
            fileExtension: "png"
        )
        let oldSig = ProtectedPoseSignature.make(styles: [.posture])
        try commitThroughWitness(
            libraryStore,
            photoID: photo.id,
            processedFilename: oldFilename,
            fingerprint: "old-fp",
            signature: oldSig
        )

        let pendingStore = PendingSendStore(storage: realStorage)
        let corruptedBytes = Data("{not valid pending json".utf8)
        try corruptedBytes.write(to: pendingStore.fileURL, options: [.atomic])

        let candidateBytes = TestFixtures.makeImageData(width: 200, height: 240, color: .systemOrange)
        let candidateFilename = try realStorage.saveProcessed(
            data: candidateBytes,
            photoID: photo.id,
            fingerprint: "candidate-fp",
            fileExtension: "png"
        )

        storage.resetSaveCallCount()
        storage.shouldFailSave = true

        XCTAssertThrowsError(
            try commitThroughWitness(
                libraryStore,
                photoID: photo.id,
                processedFilename: candidateFilename,
                fingerprint: "candidate-fp",
                signature: ProtectedPoseSignature.make(styles: [.slim])
            )
        )

        XCTAssertEqual(storage.saveCallCount, 1)
        XCTAssertEqual(libraryStore.photos[0].processedFilename, oldFilename)
        XCTAssertEqual(libraryStore.photos[0].processedOrigin, .protectedPose(signature: oldSig))
        XCTAssertEqual(try Data(contentsOf: pendingStore.fileURL), corruptedBytes)
        XCTAssertEqual(Set(processedFilesOnDisk()), Set([oldFilename, candidateFilename]))
    }

    // MARK: - (c) LibraryStore 層：同名已引用檔案保護與不變更狀態

    func testCommitProtectedPoseResultFailurePreservesSameNamedFileReferencedByOtherPhotoAndUndoSnapshot() throws {
        let imgA = TestFixtures.makeImageData(width: 200, height: 240, color: .systemRed)
        let imgB = TestFixtures.makeImageData(width: 200, height: 240, color: .systemBlue)
        let added = try libraryStore.add(imageDataList: [imgA, imgB])
        let photoA = added[0]
        let photoB = added[1]

        let sharedBytes = TestFixtures.makeImageData(width: 200, height: 240, color: .systemPink)
        let sharedFilename = try realStorage.saveProcessed(
            data: sharedBytes,
            photoID: photoA.id,
            fingerprint: "shared-fp",
            fileExtension: "png"
        )
        let sigA = ProtectedPoseSignature.make(styles: [.posture])
        try commitThroughWitness(
            libraryStore,
            photoID: photoA.id,
            processedFilename: sharedFilename,
            fingerprint: "shared-fp",
            signature: sigA
        )

        let photosBefore = libraryStore.photos
        let selectedBefore = libraryStore.selectedPhotoID
        let settingsBefore = libraryStore.aiSettings
        let undoCountBefore = libraryStore.undoCount
        let redoCountBefore = libraryStore.redoCount

        storage.shouldFailSave = true

        XCTAssertThrowsError(
            try commitThroughWitness(
                libraryStore,
                photoID: photoB.id,
                processedFilename: sharedFilename,
                fingerprint: "new-fp-b",
                signature: ProtectedPoseSignature.make(styles: [.slim])
            )
        )

        // 被其他相片引用的同名檔案必須保留，資料與 undo/redo 一律不變
        XCTAssertEqual(try realStorage.loadProcessedData(filename: sharedFilename), sharedBytes)
        XCTAssertEqual(libraryStore.photos, photosBefore)
        XCTAssertEqual(libraryStore.selectedPhotoID, selectedBefore)
        XCTAssertEqual(libraryStore.aiSettings, settingsBefore)
        XCTAssertEqual(libraryStore.undoCount, undoCountBefore)
        XCTAssertEqual(libraryStore.redoCount, redoCountBefore)
        XCTAssertNil(libraryStore.storageError)

        // 再驗證：若檔案僅被 undo 快照引用（已不在現行 photos），同樣不可被刪除
        storage.shouldFailSave = false
        libraryStore.remove(id: photoA.id)
        XCTAssertEqual(libraryStore.photos.map(\.id), [photoB.id])
        XCTAssertTrue(realStorage.processedFileExists(filename: sharedFilename))

        let photosAfterRemove = libraryStore.photos
        let undoAfterRemove = libraryStore.undoCount
        let redoAfterRemove = libraryStore.redoCount
        storage.shouldFailSave = true

        XCTAssertThrowsError(
            try commitThroughWitness(
                libraryStore,
                photoID: photoB.id,
                processedFilename: sharedFilename,
                fingerprint: "new-fp-b-2",
                signature: ProtectedPoseSignature.make(styles: [.sculpt])
            )
        )

        XCTAssertEqual(try realStorage.loadProcessedData(filename: sharedFilename), sharedBytes)
        XCTAssertEqual(libraryStore.photos, photosAfterRemove)
        XCTAssertEqual(libraryStore.undoCount, undoAfterRemove)
        XCTAssertEqual(libraryStore.redoCount, redoAfterRemove)
    }

    func testCommitProtectedPoseResultThrowsPhotoNotFoundForUnknownID() {
        let missingID = UUID()
        XCTAssertThrowsError(
            try commitThroughWitness(
                libraryStore,
                photoID: missingID,
                processedFilename: "missing.png",
                fingerprint: "fp",
                signature: "sig"
            )
        ) { error in
            XCTAssertEqual(error as? LibraryStoreError, .photoNotFound(missingID))
        }
    }

    func testAttachProtectedPoseResultCompatibilitySetsStorageErrorWithoutMutatingOrDeletingOnFailure() throws {
        let img = TestFixtures.makeImageData(width: 200, height: 240, color: .systemIndigo)
        let photo = try libraryStore.add(imageDataList: [img])[0]

        let oldBytes = TestFixtures.makeImageData(width: 200, height: 240, color: .systemGreen)
        let oldFilename = try realStorage.saveProcessed(
            data: oldBytes,
            photoID: photo.id,
            fingerprint: "old-fp",
            fileExtension: "png"
        )
        let oldSig = ProtectedPoseSignature.make(styles: [.posture])
        try commitThroughWitness(
            libraryStore,
            photoID: photo.id,
            processedFilename: oldFilename,
            fingerprint: "old-fp",
            signature: oldSig
        )

        let newBytes = TestFixtures.makeImageData(width: 200, height: 240, color: .systemYellow)
        let newFilename = try realStorage.saveProcessed(
            data: newBytes,
            photoID: photo.id,
            fingerprint: "new-fp",
            fileExtension: "png"
        )

        storage.shouldFailSave = true
        libraryStore.attachProtectedPoseResult(
            photoID: photo.id,
            processedFilename: newFilename,
            fingerprint: "new-fp",
            signature: ProtectedPoseSignature.make(styles: [.slim])
        )

        XCTAssertNotNil(libraryStore.storageError)
        XCTAssertEqual(libraryStore.photos[0].processedFilename, oldFilename)
        XCTAssertEqual(libraryStore.photos[0].processedFingerprint, "old-fp")
        XCTAssertEqual(libraryStore.photos[0].processedOrigin, .protectedPose(signature: oldSig))
        XCTAssertEqual(try realStorage.loadProcessedData(filename: oldFilename), oldBytes)
        XCTAssertFalse(realStorage.processedFileExists(filename: newFilename))
    }

    // MARK: - (d) 成功路徑回歸

    func testCommitProtectedPoseResultSuccessPublishesNewReferenceDeletesOldEditAndPersistsAcrossRestart() throws {
        let img = TestFixtures.makeImageData(width: 200, height: 240, color: .systemBrown)
        let photo = try libraryStore.add(imageDataList: [img])[0]

        let oldBytes = TestFixtures.makeImageData(width: 200, height: 240, color: .systemGray)
        let oldFilename = try realStorage.saveProcessed(
            data: oldBytes,
            photoID: photo.id,
            fingerprint: "old-fp",
            fileExtension: "png"
        )
        let oldSig = ProtectedPoseSignature.make(styles: [.posture])
        try commitThroughWitness(
            libraryStore,
            photoID: photo.id,
            processedFilename: oldFilename,
            fingerprint: "old-fp",
            signature: oldSig
        )
        XCTAssertEqual(Set(processedFilesOnDisk()), [oldFilename])

        let newBytes = TestFixtures.makeImageData(width: 200, height: 240, color: .systemCyan)
        let newFilename = try realStorage.saveProcessed(
            data: newBytes,
            photoID: photo.id,
            fingerprint: "new-fp",
            fileExtension: "png"
        )
        let newSig = ProtectedPoseSignature.make(styles: [.slim, .arrange])

        try commitThroughWitness(
            libraryStore,
            photoID: photo.id,
            processedFilename: newFilename,
            fingerprint: "new-fp",
            signature: newSig
        )

        XCTAssertEqual(libraryStore.photos[0].processedFilename, newFilename)
        XCTAssertEqual(libraryStore.photos[0].processedFingerprint, "new-fp")
        XCTAssertEqual(libraryStore.photos[0].processedOrigin, .protectedPose(signature: newSig))
        XCTAssertEqual(Set(processedFilesOnDisk()), [newFilename])
        XCTAssertFalse(realStorage.processedFileExists(filename: oldFilename))

        let restartedStore = LibraryStore(storage: PhotoStorage(baseDirectory: tempDir))
        XCTAssertNil(restartedStore.storageError)
        XCTAssertEqual(restartedStore.photos[0].processedFilename, newFilename)
        XCTAssertEqual(restartedStore.photos[0].processedFingerprint, "new-fp")
        XCTAssertEqual(restartedStore.photos[0].processedOrigin, .protectedPose(signature: newSig))
        XCTAssertEqual(try realStorage.loadProcessedData(filename: newFilename), newBytes)
    }

    // MARK: - AIError 文案檢查

    func testLibrarySaveFailedErrorCopyAndMetadata() async throws {
        let pair = try PosePipelineFixtures.renderPostureImprovementPair(width: 240, height: 320)
        let orig = pair.original
        let cand = pair.candidate
        let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]
        let client = RecordingImageEnhancingClient(
            responses: [EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")]
        )
        let structuredClient = PosePipelineFixtures.makeDefaultStructuredClient()
        let analyzer = PosePipelineFixtures.makeMatchingAnalyzer(
            [(orig.analyzed.image.cgImage, orig.analyzed.analysis), (cand.analyzed.image.cgImage, cand.analyzed.analysis)],
            fallback: orig.analyzed.analysis
        )
        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(bodyAnalyzer: analyzer),
            client: client,
            structuredClient: structuredClient
        )

        let preflight = try await coordinator.preflightPose(photoID: photo.id)
        let consent = try PoseRunConsent(photoID: photo.id, preflight: preflight, route: .direct)
        let candidateSet = try await coordinator.runPose(photoID: photo.id, consent: consent)
        let candidateID = try XCTUnwrap(candidateSet.candidates.first?.id)

        storage.shouldFailSave = true

        let error: AIError
        do {
            let outcome = try await coordinator.adopt(candidateID: candidateID, photoID: photo.id)
            return XCTFail("Expected librarySaveFailed error, got \(outcome)")
        } catch let aiError as AIError {
            XCTAssertTrue(isLibrarySaveFailed(aiError), "Unexpected AIError: \(aiError)")
            error = aiError
        } catch {
            return XCTFail("Expected AIError, got \(error)")
        }

        XCTAssertTrue(error.allowsOriginalFallback)
        let description = error.errorDescription ?? ""
        let suggestion = error.recoverySuggestion ?? ""
        XCTAssertEqual(error.sendReason, error.localizedDescription)

        XCTAssertTrue(description.contains("未能儲存相簿清單"))
        XCTAssertTrue(description.contains("未有更新修圖版本"))
        XCTAssertTrue(description.contains("已保留原相及原有版本"))
        XCTAssertTrue(description.contains("可能已收費"))

        XCTAssertTrue(suggestion.contains("已保留原相及原有版本"))
        XCTAssertTrue(suggestion.contains("空間"))
        XCTAssertTrue(suggestion.contains("決定是否重試"))
        XCTAssertTrue(suggestion.contains("再送出一次請求"))

        for copy in [description, suggestion, error.sendReason] {
            XCTAssertFalse(copy.contains("傳送原相"))
            XCTAssertFalse(copy.contains("用原相"))
            XCTAssertFalse(copy.contains("代理"))
            XCTAssertFalse(copy.contains("白名單"))
            XCTAssertFalse(copy.contains("://"))
            XCTAssertNil(copy.range(of: #"[A-Za-z0-9-]+\.[A-Za-z]{2,}"#, options: .regularExpression))
        }
    }
}

private final class FailingManifestSaveStorage: PhotoStoring, @unchecked Sendable {
    struct SimulatedSaveError: LocalizedError {
        var errorDescription: String? { "Simulated disk full error" }
    }

    private let wrapped: PhotoStorage
    private let lock = NSLock()
    private var failSave = false
    private var saveCalls = 0

    init(wrapping wrapped: PhotoStorage) {
        self.wrapped = wrapped
    }

    var shouldFailSave: Bool {
        get { lock.withLock { failSave } }
        set { lock.withLock { failSave = newValue } }
    }

    var saveCallCount: Int {
        lock.withLock { saveCalls }
    }

    func resetSaveCallCount() {
        lock.withLock { saveCalls = 0 }
    }

    var baseDirectory: URL { wrapped.baseDirectory }
    var originalsDirectory: URL { wrapped.originalsDirectory }
    var processedDirectory: URL { wrapped.processedDirectory }
    var libraryFileURL: URL { wrapped.libraryFileURL }

    func load() -> LibraryLoadResult { wrapped.load() }

    func save(_ manifest: LibraryManifest) throws {
        let shouldFail = lock.withLock { () -> Bool in
            saveCalls += 1
            return failSave
        }
        if shouldFail {
            throw SimulatedSaveError()
        }
        try wrapped.save(manifest)
    }

    func saveOriginal(data: Data, preferredExtension: String?, id: UUID) throws -> String {
        try wrapped.saveOriginal(data: data, preferredExtension: preferredExtension, id: id)
    }

    func saveProcessed(data: Data, photoID: UUID, fingerprint: String, fileExtension: String) throws -> String {
        try wrapped.saveProcessed(data: data, photoID: photoID, fingerprint: fingerprint, fileExtension: fileExtension)
    }

    func loadOriginalData(filename: String) throws -> Data { try wrapped.loadOriginalData(filename: filename) }
    func loadProcessedData(filename: String) throws -> Data { try wrapped.loadProcessedData(filename: filename) }
    func originalURL(for filename: String) -> URL { wrapped.originalURL(for: filename) }
    func processedURL(for filename: String) -> URL { wrapped.processedURL(for: filename) }
    func processedFileExists(filename: String) -> Bool { wrapped.processedFileExists(filename: filename) }

    func thumbnail(for filename: String, isProcessed: Bool, maxPixelSize: Int) -> CGImage? {
        wrapped.thumbnail(for: filename, isProcessed: isProcessed, maxPixelSize: maxPixelSize)
    }

    func cleanupUnreferencedFiles(referencedOriginals: Set<String>, referencedProcessed: Set<String>) {
        wrapped.cleanupUnreferencedFiles(referencedOriginals: referencedOriginals, referencedProcessed: referencedProcessed)
    }
}
