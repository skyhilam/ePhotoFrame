import CoreGraphics
import Foundation
import XCTest
@testable import ePhotoFrame

private final class CountingPhotoStorage: PhotoStoring, @unchecked Sendable {
    private let wrapped: PhotoStorage
    private let lock = NSLock()

    private(set) var loadOriginalDataCalls = 0
    private(set) var loadProcessedDataCalls = 0
    private(set) var thumbnailCalls: [(filename: String, isProcessed: Bool, maxPixelSize: Int)] = []

    init(wrapped: PhotoStorage) {
        self.wrapped = wrapped
    }

    var baseDirectory: URL { wrapped.baseDirectory }
    var originalsDirectory: URL { wrapped.originalsDirectory }
    var processedDirectory: URL { wrapped.processedDirectory }
    var libraryFileURL: URL { wrapped.libraryFileURL }

    func resetCounts() {
        lock.withLock {
            loadOriginalDataCalls = 0
            loadProcessedDataCalls = 0
            thumbnailCalls = []
        }
    }

    func load() -> LibraryLoadResult { wrapped.load() }
    func save(_ manifest: LibraryManifest) throws { try wrapped.save(manifest) }

    func saveOriginal(data: Data, preferredExtension: String?, id: UUID) throws -> String {
        try wrapped.saveOriginal(data: data, preferredExtension: preferredExtension, id: id)
    }

    func saveProcessed(data: Data, photoID: UUID, fingerprint: String, fileExtension: String) throws -> String {
        try wrapped.saveProcessed(data: data, photoID: photoID, fingerprint: fingerprint, fileExtension: fileExtension)
    }

    func loadOriginalData(filename: String) throws -> Data {
        lock.withLock { loadOriginalDataCalls += 1 }
        return try wrapped.loadOriginalData(filename: filename)
    }

    func loadProcessedData(filename: String) throws -> Data {
        lock.withLock { loadProcessedDataCalls += 1 }
        return try wrapped.loadProcessedData(filename: filename)
    }

    func originalURL(for filename: String) -> URL { wrapped.originalURL(for: filename) }
    func processedURL(for filename: String) -> URL { wrapped.processedURL(for: filename) }
    func processedFileExists(filename: String) -> Bool { wrapped.processedFileExists(filename: filename) }

    func thumbnail(for filename: String, isProcessed: Bool, maxPixelSize: Int) -> CGImage? {
        lock.withLock {
            thumbnailCalls.append((filename: filename, isProcessed: isProcessed, maxPixelSize: maxPixelSize))
        }
        return wrapped.thumbnail(for: filename, isProcessed: isProcessed, maxPixelSize: maxPixelSize)
    }

    func cleanupUnreferencedFiles(referencedOriginals: Set<String>, referencedProcessed: Set<String>) {
        wrapped.cleanupUnreferencedFiles(referencedOriginals: referencedOriginals, referencedProcessed: referencedProcessed)
    }
}

@MainActor
final class DefaultVersionPolicyTests: XCTestCase {
    private var tempDir: URL!
    private var storage: PhotoStorage!
    private var countingStorage: CountingPhotoStorage!
    private var originalBytes: Data!
    private var processedBytes: Data!

    override func setUp() async throws {
        tempDir = try TestFixtures.makeTemporaryDirectory(prefix: "DefaultVersionPolicy")
        storage = PhotoStorage(baseDirectory: tempDir)
        countingStorage = CountingPhotoStorage(wrapped: storage)
        originalBytes = TestFixtures.makeImageData(width: 64, height: 48, color: .systemBlue, format: .png)
        processedBytes = TestFixtures.makeImageData(width: 96, height: 72, color: .systemYellow, format: .png)
    }

    override func tearDown() async throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func makePhoto(
        origin: ProcessedOrigin?,
        options: EnhancementOptions = .default,
        fingerprint: String? = nil,
        createProcessedFile: Bool = true
    ) throws -> (photo: Photo, originalFilename: String, processedFilename: String) {
        let id = UUID()
        let origName = try storage.saveOriginal(data: originalBytes, preferredExtension: "png", id: id)
        let resolvedFP = fingerprint ?? EnhancementCoordinator.makePoseFingerprint(
            originalData: originalBytes,
            intent: options.poseIntent
        )
        let procName = "\(id.uuidString)-\(String(resolvedFP.prefix(12))).png"
        if createProcessedFile {
            let savedName = try storage.saveProcessed(
                data: processedBytes,
                photoID: id,
                fingerprint: resolvedFP,
                fileExtension: "png"
            )
            XCTAssertEqual(savedName, procName)
        }
        let photo = Photo(
            id: id,
            originalFilename: origName,
            processedFilename: procName,
            processedFingerprint: resolvedFP,
            processedOrigin: origin,
            options: options,
            isCustomized: false
        )
        return (photo, origName, procName)
    }

    private func assertDefaultSelection(
        for photo: Photo,
        masterEnabled: Bool,
        expectProcessedDefault: Bool,
        expectedPreviewResult: PhotoResult,
        expectedSkippedReasons: [EnhancementSkipReason] = [],
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let expectedFilename = expectProcessedDefault ? photo.processedFilename : nil
        XCTAssertEqual(
            photo.defaultProcessedFilename(masterEnabled: masterEnabled),
            expectedFilename,
            file: file,
            line: line
        )
        XCTAssertEqual(
            FrameCanvas.processedFilename(for: photo, masterEnabled: masterEnabled),
            expectedFilename,
            file: file,
            line: line
        )

        countingStorage.resetCounts()
        let frameRequest = FrameCanvas.makeRequest(for: photo, masterEnabled: masterEnabled, pixels: 320)
        XCTAssertEqual(frameRequest.processed, expectedFilename, file: file, line: line)
        let frameImage = await frameRequest.load(from: countingStorage)
        XCTAssertEqual(frameImage?.width, expectProcessedDefault ? 96 : 64, file: file, line: line)
        XCTAssertEqual(countingStorage.loadOriginalDataCalls, 0, file: file, line: line)
        XCTAssertEqual(countingStorage.loadProcessedDataCalls, 0, file: file, line: line)
        if !expectProcessedDefault {
            XCTAssertTrue(
                countingStorage.thumbnailCalls.allSatisfy { !$0.isProcessed },
                "FrameCanvas must not touch processed thumbnail when policy is nil",
                file: file,
                line: line
            )
        }

        countingStorage.resetCounts()
        let thumbImage = await EditorPreview.thumbnail(photo, showCurrentEdit: masterEnabled, storage: countingStorage)
        XCTAssertEqual(thumbImage?.width, expectProcessedDefault ? 96 : 64, file: file, line: line)
        XCTAssertEqual(countingStorage.loadOriginalDataCalls, 0, file: file, line: line)
        XCTAssertEqual(countingStorage.loadProcessedDataCalls, 0, file: file, line: line)

        let preview = await EditorPreview.load(photo, masterEnabled: masterEnabled, storage: storage)
        XCTAssertEqual(preview.matchesSettings, expectProcessedDefault, file: file, line: line)
        XCTAssertEqual(preview.result, expectedPreviewResult, file: file, line: line)
        XCTAssertEqual(preview.skippedReasons, expectedSkippedReasons, file: file, line: line)
        let expectedDisplay = expectProcessedDefault ? preview.processed : preview.original
        XCTAssertTrue(try XCTUnwrap(preview.display, file: file, line: line) === expectedDisplay, file: file, line: line)

        try storage.save(LibraryManifest(
            selectedPhotoID: photo.id,
            aiSettings: AISettings(masterEnabled: masterEnabled),
            photos: [photo]
        ))
        let reloadedLibrary = LibraryStore(storage: storage)
        XCTAssertEqual(reloadedLibrary.photos.first?.processedOrigin, photo.processedOrigin, file: file, line: line)
        let batch = try SyncPayloadBuilder.prepareBatch(from: reloadedLibrary, photoIDs: [photo.id])
        await reloadedLibrary.waitForLegacyClassification()
        XCTAssertEqual(
            batch.payload.items.first?.variant,
            expectProcessedDefault ? .processed : .original,
            file: file,
            line: line
        )
        XCTAssertEqual(
            batch.payload.items.first?.sha256,
            SyncPayload.sha256Hex(for: expectProcessedDefault ? processedBytes : originalBytes),
            file: file,
            line: line
        )
    }

    func testPolicyTruthTableAcrossAllDefaultConsumers() async throws {
        // 1. .received：masterEnabled=true 時預設採用（即使本機 pose 關閉）；masterEnabled=false 退回原相
        let receivedOptions = EnhancementOptions(quality: true, expand: true, pose: false, poseIntent: .redesign)
        let received = try makePhoto(origin: .received, options: receivedOptions, fingerprint: "sync-sha-1")
        try await assertDefaultSelection(
            for: received.photo,
            masterEnabled: true,
            expectProcessedDefault: true,
            expectedPreviewResult: .reusedCached,
            expectedSkippedReasons: [.allOptionsDisabled]
        )
        try await assertDefaultSelection(
            for: received.photo,
            masterEnabled: false,
            expectProcessedDefault: false,
            expectedPreviewResult: .stale,
            expectedSkippedReasons: [.masterDisabled]
        )

        // 2. .protectedPose v4 簽名相符（涵蓋三種檔位）：masterEnabled=true 且 pose 開時採用；masterEnabled=false 時退回原相
        for intent in PoseIntent.allCases {
            let matchingOptions = EnhancementOptions(
                quality: false,
                expand: false,
                pose: true,
                poseIntent: intent
            )
            let matchingSig = ProtectedPoseSignature.make(intent: intent)
            let protectedMatch = try makePhoto(origin: .protectedPose(signature: matchingSig), options: matchingOptions)
            try await assertDefaultSelection(
                for: protectedMatch.photo,
                masterEnabled: true,
                expectProcessedDefault: true,
                expectedPreviewResult: .reusedCached
            )
            try await assertDefaultSelection(
                for: protectedMatch.photo,
                masterEnabled: false,
                expectProcessedDefault: false,
                expectedPreviewResult: .stale,
                expectedSkippedReasons: [.masterDisabled]
            )
        }
        let matchingOptions = EnhancementOptions(
            quality: false,
            expand: false,
            pose: true,
            poseIntent: .posture
        )
        let matchingSig = ProtectedPoseSignature.make(intent: .posture)

        // 3. .protectedPose 簽名不符（舊 v3 樣式、不同意圖、pipeline、planner/editor 模型、schema/prompt 或 revision 任一改變）-> 不預設採用
        let mismatchedSignatures = [
            ProtectedPoseSignature.make(styles: [.posture]),
            ProtectedPoseSignature.make(styles: [.slim]),
            ProtectedPoseSignature.make(intent: .arrange),
            ProtectedPoseSignature.make(intent: .redesign),
            ProtectedPoseSignature.make(intent: .posture, pipelineVersion: 3),
            ProtectedPoseSignature.make(intent: .posture, plannerModel: "legacy-planner"),
            ProtectedPoseSignature.make(intent: .posture, planSchemaVersion: 99),
            ProtectedPoseSignature.make(intent: .posture, editorPromptVersion: 99),
            ProtectedPoseSignature.make(intent: .posture, editorModel: "legacy-model"),
            ProtectedPoseSignature.make(intent: .posture, judgeSchemaVersion: 99),
            ProtectedPoseSignature.make(intent: .posture, revision: "legacy-rev")
        ]
        for badSig in mismatchedSignatures {
            let mismatch = try makePhoto(origin: .protectedPose(signature: badSig), options: matchingOptions)
            try await assertDefaultSelection(
                for: mismatch.photo,
                masterEnabled: true,
                expectProcessedDefault: false,
                expectedPreviewResult: .stale
            )
        }

        // 4. .protectedPose 但 pose 關（即使有舊 quality/expand 或較高 poseIntent）或簽名為空 -> 不預設採用
        let poseOff = try makePhoto(
            origin: .protectedPose(signature: matchingSig),
            options: EnhancementOptions(
                quality: true,
                expand: true,
                pose: false,
                poseIntent: .redesign
            )
        )
        try await assertDefaultSelection(
            for: poseOff.photo,
            masterEnabled: true,
            expectProcessedDefault: false,
            expectedPreviewResult: .stale,
            expectedSkippedReasons: [.allOptionsDisabled]
        )

        let emptySignature = try makePhoto(
            origin: .protectedPose(signature: ""),
            options: EnhancementOptions(quality: true, expand: true, pose: true, poseIntent: .posture)
        )
        try await assertDefaultSelection(
            for: emptySignature.photo,
            masterEnabled: true,
            expectProcessedDefault: false,
            expectedPreviewResult: .stale,
            expectedSkippedReasons: []
        )

        // 5. .legacyLocal（即使指紋與目前設定一致）-> 絕不預設採用
        let legacy = try makePhoto(origin: .legacyLocal, options: .default)
        try await assertDefaultSelection(
            for: legacy.photo,
            masterEnabled: true,
            expectProcessedDefault: false,
            expectedPreviewResult: .stale
        )

        // 6. nil（未分類來源，即使指紋與目前設定一致）-> 絕不預設採用
        let nilOrigin = try makePhoto(origin: nil, options: .default)
        try await assertDefaultSelection(
            for: nilOrigin.photo,
            masterEnabled: true,
            expectProcessedDefault: false,
            expectedPreviewResult: .stale
        )
    }

    func testMissingProcessedFileFallsBackSafelyAcrossConsumersWithoutVisionOrOriginalHashing() async throws {
        let sig = ProtectedPoseSignature.make(intent: .posture)
        let cases: [(String, ProcessedOrigin)] = [
            ("protected", .protectedPose(signature: sig)),
            ("received", .received)
        ]

        for (label, origin) in cases {
            let built = try makePhoto(origin: origin, options: .default, createProcessedFile: false)
            let photo = built.photo

            XCTAssertEqual(photo.defaultProcessedFilename(masterEnabled: true), built.processedFilename, label)
            XCTAssertEqual(FrameCanvas.processedFilename(for: photo, masterEnabled: true), built.processedFilename, label)

            countingStorage.resetCounts()
            let frameReq = FrameCanvas.makeRequest(for: photo, masterEnabled: true, pixels: 320)
            let frameImg = await frameReq.load(from: countingStorage)
            XCTAssertEqual(frameImg?.width, 64, label)
            XCTAssertEqual(countingStorage.loadOriginalDataCalls, 0, label)
            XCTAssertEqual(countingStorage.loadProcessedDataCalls, 0, label)

            countingStorage.resetCounts()
            let thumbImg = await EditorPreview.thumbnail(photo, showCurrentEdit: true, storage: countingStorage)
            XCTAssertEqual(thumbImg?.width, 64, label)
            XCTAssertEqual(countingStorage.loadOriginalDataCalls, 0, label)
            XCTAssertEqual(countingStorage.loadProcessedDataCalls, 0, label)

            let preview = await EditorPreview.load(photo, masterEnabled: true, storage: storage)
            XCTAssertFalse(preview.matchesSettings, label)
            XCTAssertNil(preview.processed, label)
            XCTAssertEqual(preview.result, .failed("無法讀取修圖"), label)
            XCTAssertTrue(try XCTUnwrap(preview.display, label) === preview.original, label)

            try storage.save(LibraryManifest(
                selectedPhotoID: photo.id,
                aiSettings: AISettings(masterEnabled: true),
                photos: [photo]
            ))
            let lib = LibraryStore(storage: storage)
            let batch = try SyncPayloadBuilder.prepareBatch(from: lib, photoIDs: [photo.id])
            XCTAssertEqual(batch.payload.items.first?.variant, .original, label)

            XCTAssertThrowsError(
                try SyncPayloadBuilder.prepareBatch(from: lib, photoIDs: [photo.id], variantOverride: .processed)
            ) { error in
                XCTAssertEqual(error as? SyncError, .missingLocalFile(built.processedFilename))
            }
        }
    }

    func testEditorPreviewLoadUsesLocalFlagsAndFullResolutionPixelComparisonOnly() async throws {
        // 空白藍圖（無人物）：EditorPreview.load 絕不可跑 Vision 回傳 .noPersonDetected
        let id = UUID()
        let origName = try storage.saveOriginal(data: originalBytes, preferredExtension: "png", id: id)
        let unedited = Photo(id: id, originalFilename: origName, options: .default)
        let uneditedPreview = await EditorPreview.load(unedited, masterEnabled: true, storage: storage)
        XCTAssertEqual(uneditedPreview.result, .usedOriginal([]))
        XCTAssertTrue(uneditedPreview.skippedReasons.isEmpty)

        let poseOff = Photo(
            id: id,
            originalFilename: origName,
            options: EnhancementOptions(pose: false, poseIntent: .posture)
        )
        let poseOffPreview = await EditorPreview.load(poseOff, masterEnabled: true, storage: storage)
        XCTAssertEqual(poseOffPreview.result, .usedOriginal([.allOptionsDisabled]))

        // 大圖 load 保留 sameImage 完整像素比較（縮圖路徑絕不觸碰 loadProcessedData/loadOriginalData）
        let identicalBytes = originalBytes + Data([0])
        let sig = ProtectedPoseSignature.make(intent: .posture)
        let fp = EnhancementCoordinator.makePoseFingerprint(originalData: originalBytes, intent: .posture)
        let procName = try storage.saveProcessed(
            data: identicalBytes,
            photoID: id,
            fingerprint: fp,
            fileExtension: "png"
        )
        let samePixelPhoto = Photo(
            id: id,
            originalFilename: origName,
            processedFilename: procName,
            processedFingerprint: fp,
            processedOrigin: .protectedPose(signature: sig),
            options: .default
        )

        countingStorage.resetCounts()
        let thumb = await EditorPreview.thumbnail(samePixelPhoto, showCurrentEdit: true, storage: countingStorage)
        XCTAssertEqual(thumb?.width, 64)
        XCTAssertEqual(countingStorage.loadOriginalDataCalls, 0)
        XCTAssertEqual(countingStorage.loadProcessedDataCalls, 0)

        countingStorage.resetCounts()
        let loaded = await EditorPreview.load(samePixelPhoto, masterEnabled: true, storage: countingStorage)
        XCTAssertTrue(loaded.matchesSettings)
        XCTAssertTrue(loaded.identical)
        XCTAssertEqual(loaded.changeNotice, EditorPreview.unchanged)
        XCTAssertEqual(countingStorage.loadOriginalDataCalls, 1)
        XCTAssertEqual(countingStorage.loadProcessedDataCalls, 1)
    }

    func testLegacyUpgradeAndPoseIntentSelectionRemainConsistentAcrossSaveAndReopen() throws {
        // 1. 現行互斥檔位設定儲存並重開後，不可靜默變回 .posture 或令已處理受保護版本失效
        let activeDir = try TestFixtures.makeTemporaryDirectory(prefix: "PoseIntentPersist")
        defer { try? FileManager.default.removeItem(at: activeDir) }

        let activeStore = LibraryStore(storage: PhotoStorage(baseDirectory: activeDir))
        let added = try activeStore.add(imageDataList: [originalBytes])
        let photoID = added[0].id
        activeStore.setPoseIntent(photo: photoID, enabled: true, intent: .arrange)

        let fp = EnhancementCoordinator.makePoseFingerprint(originalData: originalBytes, intent: .arrange)
        let sig = ProtectedPoseSignature.make(intent: .arrange)
        let procName = try activeStore.storage.saveProcessed(
            data: processedBytes,
            photoID: photoID,
            fingerprint: fp,
            fileExtension: "png"
        )
        activeStore.attachProtectedPoseResult(
            photoID: photoID,
            processedFilename: procName,
            fingerprint: fp,
            signature: sig
        )
        XCTAssertEqual(activeStore.photos[0].defaultProcessedFilename(masterEnabled: true), procName)

        let reopenedActive = LibraryStore(storage: PhotoStorage(baseDirectory: activeDir))
        let reopenedOptions = try XCTUnwrap(reopenedActive.photos.first?.options)
        XCTAssertEqual(reopenedOptions.poseIntent, .arrange)
        XCTAssertEqual(reopenedOptions.activePoseIntent, .arrange)
        XCTAssertEqual(
            EnhancementCoordinator.makePoseFingerprint(originalData: originalBytes, intent: reopenedOptions.poseIntent),
            fp
        )
        XCTAssertEqual(reopenedActive.photos[0].defaultProcessedFilename(masterEnabled: true), procName)

        // 2. 舊版未含 poseIntent 的 manifest：首開即正規化為 .posture（最低檔），不自動採用舊 v3 瘦身/修身版，重開後指紋一致
        let legacyDir = try TestFixtures.makeTemporaryDirectory(prefix: "LegacyUpgradePolicy")
        defer { try? FileManager.default.removeItem(at: legacyDir) }

        let legacyStorage = PhotoStorage(baseDirectory: legacyDir)
        let legacyID = UUID()
        let legacyOrig = try legacyStorage.saveOriginal(data: originalBytes, preferredExtension: "png", id: legacyID)
        let legacyDigest = EnhancementCoordinator.sha256Hex(for: originalBytes)
        let legacyFP = EnhancementCoordinator.sha256Hex(
            for: Data("\(legacyDigest)|pipeline=v3|pose:arrange+slim|pv=3|\(GeminiImageClient.modelName)|\(GeminiImageClient.apiRevision)".utf8)
        )
        let legacyProc = try legacyStorage.saveProcessed(
            data: processedBytes,
            photoID: legacyID,
            fingerprint: legacyFP,
            fileExtension: "png"
        )
        let legacySig = ProtectedPoseSignature.make(styles: [.slim, .arrange])
        let legacyJSON = """
        {
          "schemaVersion": 1,
          "aiSettings": {
            "masterEnabled": true,
            "batchOptions": { "quality": true, "expand": true, "pose": true, "poseStyles": ["arrange", "slim", "sculpt"] }
          },
          "photos": [
            {
              "id": "\(legacyID.uuidString)",
              "createdAt": "2026-01-01T00:00:00Z",
              "originalFilename": "\(legacyOrig)",
              "processedFilename": "\(legacyProc)",
              "processedFingerprint": "\(legacyFP)",
              "processedOrigin": { "protectedPose": { "signature": "\(legacySig)" } },
              "options": { "quality": true, "expand": true, "pose": true, "poseStyles": ["arrange", "slim", "sculpt"] },
              "isCustomized": true
            }
          ]
        }
        """
        try Data(legacyJSON.utf8).write(to: legacyStorage.libraryFileURL, options: [.atomic])

        let upgradedStore = LibraryStore(storage: legacyStorage)
        XCTAssertEqual(upgradedStore.aiSettings.batchOptions.activePoseIntent, .posture)
        XCTAssertEqual(upgradedStore.photos[0].options.activePoseIntent, .posture)
        XCTAssertNil(upgradedStore.photos[0].defaultProcessedFilename(masterEnabled: true))
        let upgradedFP = EnhancementCoordinator.makePoseFingerprint(
            originalData: originalBytes,
            intent: try XCTUnwrap(upgradedStore.photos[0].options.activePoseIntent)
        )

        upgradedStore.setMaster(false)
        upgradedStore.setMaster(true)

        let reopenedUpgraded = LibraryStore(storage: PhotoStorage(baseDirectory: legacyDir))
        XCTAssertEqual(reopenedUpgraded.photos[0].options.activePoseIntent, .posture)
        XCTAssertNil(reopenedUpgraded.photos[0].defaultProcessedFilename(masterEnabled: true))
        XCTAssertEqual(
            EnhancementCoordinator.makePoseFingerprint(
                originalData: originalBytes,
                intent: try XCTUnwrap(reopenedUpgraded.photos[0].options.activePoseIntent)
            ),
            upgradedFP
        )
    }

    func testUnselectedAndDiscardedPoseCandidatesNeverLeakIntoDefaultVersionPolicies() async throws {
        let candidateStore = PoseCandidateStore(baseDirectory: tempDir)
        let candidateBytes = TestFixtures.makeImageData(width: 120, height: 90, color: .systemRed, format: .png)
        let origDigest = EnhancementCoordinator.sha256Hex(for: originalBytes)

        // Photo A: 未正式選用（有未選候選暫存）-> 所有預設消費者都只見原相 (64px)
        let idA = UUID()
        let origA = try storage.saveOriginal(data: originalBytes, preferredExtension: "png", id: idA)
        let photoA = Photo(id: idA, originalFilename: origA, options: .default)
        let runA = UUID()
        let candA = UUID()
        _ = try candidateStore.saveCandidate(
            runID: runA,
            candidateID: candA,
            proposalIndex: 0,
            photoID: idA,
            intent: .posture,
            originalFilename: origA,
            originalDigest: origDigest,
            masterEnabled: true,
            options: .default,
            route: .direct,
            pngData: candidateBytes
        )
        XCTAssertTrue(candidateStore.candidateExists(runID: runA, candidateID: candA))
        try await assertDefaultSelection(
            for: photoA,
            masterEnabled: true,
            expectProcessedDefault: false,
            expectedPreviewResult: .usedOriginal([])
        )

        // Photo B: 已有正式採用的 v4 修圖 (96px)，其後產生但未選用的新候選暫存 (120px) -> 仍只見已採用版本
        let builtB = try makePhoto(
            origin: .protectedPose(signature: ProtectedPoseSignature.make(intent: .posture)),
            options: .default
        )
        let runB = UUID()
        let candB = UUID()
        _ = try candidateStore.saveCandidate(
            runID: runB,
            candidateID: candB,
            proposalIndex: 0,
            photoID: builtB.photo.id,
            intent: .posture,
            originalFilename: builtB.originalFilename,
            originalDigest: origDigest,
            masterEnabled: true,
            options: .default,
            route: .direct,
            pngData: candidateBytes
        )
        try await assertDefaultSelection(
            for: builtB.photo,
            masterEnabled: true,
            expectProcessedDefault: true,
            expectedPreviewResult: .reusedCached
        )

        // Photo C: 曾產生候選暫存後被捨棄 -> 仍只見原相 (64px)
        let idC = UUID()
        let origC = try storage.saveOriginal(data: originalBytes, preferredExtension: "png", id: idC)
        let photoC = Photo(id: idC, originalFilename: origC, options: .default)
        let runC = UUID()
        _ = try candidateStore.saveCandidate(
            runID: runC,
            candidateID: UUID(),
            proposalIndex: 0,
            photoID: idC,
            intent: .posture,
            originalFilename: origC,
            originalDigest: origDigest,
            masterEnabled: true,
            options: .default,
            route: .direct,
            pngData: candidateBytes
        )
        candidateStore.discard(runID: runC)
        XCTAssertNil(candidateStore.metadata(for: runC))
        try await assertDefaultSelection(
            for: photoC,
            masterEnabled: true,
            expectProcessedDefault: false,
            expectedPreviewResult: .usedOriginal([])
        )
    }
}
