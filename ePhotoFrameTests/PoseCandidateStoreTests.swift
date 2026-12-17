import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import ePhotoFrame

@MainActor
final class PoseCandidateStoreTests: XCTestCase {
    private var tempDir: URL!
    private var storage: PhotoStorage!

    override func setUp() async throws {
        tempDir = try TestFixtures.makeTemporaryDirectory(prefix: "PoseCandidateStoreTests")
        storage = PhotoStorage(baseDirectory: tempDir)
    }

    override func tearDown() async throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func makeFullResPNGData(width: Int = 640, height: Int = 800, color: UIColor = .systemIndigo) -> Data {
        TestFixtures.makeImageData(width: width, height: height, color: color, format: .png)
    }

    func testStorePathBackupExclusionThumbnailOnlyInMemoryAndProtection() throws {
        let store = PoseCandidateStore(baseDirectory: tempDir)
        let runID = UUID()
        let candidateID = UUID()
        let photoID = UUID()
        let pngData = makeFullResPNGData(width: 900, height: 1200, color: .systemTeal)

        let stored = try store.saveCandidate(
            runID: runID,
            candidateID: candidateID,
            proposalIndex: 0,
            photoID: photoID,
            intent: .posture,
            originalFilename: "\(photoID.uuidString).png",
            originalDigest: "digest-1",
            masterEnabled: true,
            options: .default,
            route: .direct,
            pngData: pngData,
            thumbnailMaxPixelSize: 200
        )

        // 路徑須位於 <baseDirectory>/candidates/<runID>/
        XCTAssertEqual(store.candidatesDirectory.path, tempDir.appendingPathComponent("candidates").path)
        XCTAssertEqual(stored.fullResolutionURL.deletingLastPathComponent().lastPathComponent, runID.uuidString)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stored.fullResolutionURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stored.thumbnailURL.path))

        // 設 isExcludedFromBackup 保護
        for url in [store.candidatesDirectory, store.runDirectory(for: runID), stored.fullResolutionURL, stored.thumbnailURL] {
            let rv = try url.resourceValues(forKeys: [.isExcludedFromBackupKey])
            XCTAssertEqual(rv.isExcludedFromBackup, true, "Expected isExcludedFromBackup=true on \(url.lastPathComponent)")
        }

        // 磁碟上保留完整原解像 PNG，記憶體回傳僅含縮圖 CGImage（長邊 <= 200）
        let diskPNG = try store.loadFullResolutionPNG(runID: runID, candidateID: candidateID)
        XCTAssertEqual(diskPNG, pngData)
        XCTAssertEqual(ImageMetadata.dimensions(of: diskPNG), ImageDimensions(width: 900, height: 1200))

        let thumb = try XCTUnwrap(stored.thumbnail)
        XCTAssertLessThanOrEqual(max(thumb.width, thumb.height), 200)
        XCTAssertLessThan(thumb.width, 900)
        XCTAssertLessThan(thumb.height, 1200)
    }

    func testStorageTotalByteCapEvictsOldestRunsAndRejectsOversizedSingleRun() throws {
        let pngA = makeFullResPNGData(width: 320, height: 400, color: .systemRed)
        let pngB = makeFullResPNGData(width: 320, height: 400, color: .systemBlue)
        let pngC = makeFullResPNGData(width: 320, height: 400, color: .systemGreen)

        // 先用較寬鬆上限量度單輪實際落盤大小，再設定總量上限僅能容納約 1.5 輪（足以放 1 輪但必淘汰舊輪）
        let probeDir = try TestFixtures.makeTemporaryDirectory(prefix: "PoseCandidateProbe")
        defer { try? FileManager.default.removeItem(at: probeDir) }
        let probeStore = PoseCandidateStore(baseDirectory: probeDir)
        let probeRun = UUID()
        _ = try probeStore.saveCandidate(
            runID: probeRun,
            candidateID: UUID(),
            proposalIndex: 0,
            photoID: UUID(),
            intent: .posture,
            originalFilename: "a.png",
            originalDigest: "d",
            masterEnabled: true,
            options: .default,
            route: .direct,
            pngData: pngA
        )
        let oneRunBytes = probeStore.totalStoredBytes()
        XCTAssertGreaterThan(oneRunBytes, 0)

        let capBytes = Int(Double(oneRunBytes) * 1.6)
        let store = PoseCandidateStore(baseDirectory: tempDir, maxTotalBytes: capBytes, maxRunCount: 8)

        let run1 = UUID()
        let cand1 = UUID()
        _ = try store.saveCandidate(
            runID: run1,
            candidateID: cand1,
            proposalIndex: 0,
            photoID: UUID(),
            intent: .posture,
            originalFilename: "1.png",
            originalDigest: "d1",
            masterEnabled: true,
            options: .default,
            route: .direct,
            pngData: pngA
        )
        XCTAssertEqual(store.storedRunIDs(), [run1])
        XCTAssertLessThanOrEqual(store.totalStoredBytes(), capBytes)

        // 稍微間隔確保建立時間順序清晰，寫入 run2 時應自動淘汰 run1，總量仍不超 capBytes
        Thread.sleep(forTimeInterval: 0.02)
        let run2 = UUID()
        let cand2 = UUID()
        _ = try store.saveCandidate(
            runID: run2,
            candidateID: cand2,
            proposalIndex: 0,
            photoID: UUID(),
            intent: .arrange,
            originalFilename: "2.png",
            originalDigest: "d2",
            masterEnabled: true,
            options: .default,
            route: .direct,
            pngData: pngB
        )
        XCTAssertFalse(store.candidateExists(runID: run1, candidateID: cand1))
        XCTAssertTrue(store.candidateExists(runID: run2, candidateID: cand2))
        XCTAssertEqual(store.storedRunIDs(), [run2])
        XCTAssertLessThanOrEqual(store.totalStoredBytes(), capBytes)

        // 超過 maxRunCount 時亦應淘汰最舊 run
        let countLimitedStore = PoseCandidateStore(
            baseDirectory: try TestFixtures.makeTemporaryDirectory(prefix: "PoseCandidateRunLimit"),
            maxTotalBytes: 64 * 1024 * 1024,
            maxRunCount: 2
        )
        defer { try? FileManager.default.removeItem(at: countLimitedStore.baseDirectory) }
        let rA = UUID()
        let rB = UUID()
        let rC = UUID()
        _ = try countLimitedStore.saveCandidate(
            runID: rA, candidateID: UUID(), proposalIndex: 0, photoID: UUID(),
            intent: .posture, originalFilename: "a.png", originalDigest: "da",
            masterEnabled: true, options: .default, route: .direct, pngData: pngA
        )
        Thread.sleep(forTimeInterval: 0.02)
        _ = try countLimitedStore.saveCandidate(
            runID: rB, candidateID: UUID(), proposalIndex: 0, photoID: UUID(),
            intent: .posture, originalFilename: "b.png", originalDigest: "db",
            masterEnabled: true, options: .default, route: .direct, pngData: pngB
        )
        Thread.sleep(forTimeInterval: 0.02)
        _ = try countLimitedStore.saveCandidate(
            runID: rC, candidateID: UUID(), proposalIndex: 0, photoID: UUID(),
            intent: .posture, originalFilename: "c.png", originalDigest: "dc",
            masterEnabled: true, options: .default, route: .direct, pngData: pngC
        )
        XCTAssertEqual(countLimitedStore.storedRunIDs().count, 2)
        XCTAssertFalse(countLimitedStore.storedRunIDs().contains(rA))
        XCTAssertTrue(countLimitedStore.storedRunIDs().contains(rB))
        XCTAssertTrue(countLimitedStore.storedRunIDs().contains(rC))

        // 單張候選即超過上限：必須拒絕並拋出 storageLimitExceeded，不可留殘餘檔案
        let tinyStore = PoseCandidateStore(
            baseDirectory: try TestFixtures.makeTemporaryDirectory(prefix: "PoseCandidateTiny"),
            maxTotalBytes: 256,
            maxRunCount: 4
        )
        defer { try? FileManager.default.removeItem(at: tinyStore.baseDirectory) }
        XCTAssertThrowsError(
            try tinyStore.saveCandidate(
                runID: UUID(), candidateID: UUID(), proposalIndex: 0, photoID: UUID(),
                intent: .posture, originalFilename: "t.png", originalDigest: "dt",
                masterEnabled: true, options: .default, route: .direct, pngData: pngA
            )
        ) { error in
            XCTAssertEqual(error as? PoseCandidateStoreError, .storageLimitExceeded)
        }
        XCTAssertEqual(tinyStore.totalStoredBytes(), 0)
        XCTAssertTrue(tinyStore.storedRunIDs().isEmpty)
    }

    func testCleanupTriggersAndIsolationFromLibraryAndPhotoStorage() throws {
        let library = LibraryStore(storage: storage)
        let img1 = TestFixtures.makePortraitSceneData(width: 240, height: 320, backgroundColor: .systemBlue)
        let img2 = TestFixtures.makePortraitSceneData(width: 240, height: 320, backgroundColor: .systemPurple)
        let added = try library.add(imageDataList: [img1, img2])
        let photo1 = added[0]
        let photo2 = added[1]

        let store = PoseCandidateStore(baseDirectory: tempDir)
        let run1 = UUID()
        let cand1 = UUID()
        let run2 = UUID()
        let cand2 = UUID()

        let candData1 = makeFullResPNGData(width: 240, height: 320, color: .systemCyan)
        let candData2 = makeFullResPNGData(width: 240, height: 320, color: .systemYellow)

        _ = try store.saveCandidate(
            runID: run1,
            candidateID: cand1,
            proposalIndex: 0,
            photoID: photo1.id,
            intent: photo1.options.poseIntent,
            originalFilename: photo1.originalFilename,
            originalDigest: EnhancementCoordinator.sha256Hex(for: img1),
            masterEnabled: library.aiSettings.masterEnabled,
            options: photo1.options,
            route: .direct,
            pngData: candData1
        )
        _ = try store.saveCandidate(
            runID: run2,
            candidateID: cand2,
            proposalIndex: 0,
            photoID: photo2.id,
            intent: photo2.options.poseIntent,
            originalFilename: photo2.originalFilename,
            originalDigest: EnhancementCoordinator.sha256Hex(for: img2),
            masterEnabled: library.aiSettings.masterEnabled,
            options: photo2.options,
            route: .direct,
            pngData: candData2
        )

        // 隔離檢查：候選絕不進入 processed/、manifest、referencedFilenames 或 PhotoStorage 縮圖快取
        let refs = library.referencedFilenames()
        XCTAssertTrue(refs.processed.isEmpty)
        XCTAssertFalse(refs.originals.contains("\(cand1.uuidString).png"))
        XCTAssertFalse(refs.processed.contains("\(cand1.uuidString).png"))
        XCTAssertTrue(((try? FileManager.default.contentsOfDirectory(atPath: storage.processedDirectory.path)) ?? []).isEmpty)
        XCTAssertNil(photo1.defaultProcessedFilename(masterEnabled: true))
        XCTAssertNil(storage.thumbnail(for: "\(cand1.uuidString).png", isProcessed: true, maxPixelSize: 200))

        // PhotoStorage.cleanupUnreferencedFiles 絕不誤刪或干擾 candidates/
        storage.cleanupUnreferencedFiles(referencedOriginals: refs.originals, referencedProcessed: refs.processed)
        XCTAssertTrue(store.candidateExists(runID: run1, candidateID: cand1))
        XCTAssertTrue(store.candidateExists(runID: run2, candidateID: cand2))

        // 1. 變更 photo1 意圖檔位 -> 立即清除 photo1 暫存，保留 photo2
        library.setPoseIntent(photo: photo1.id, enabled: true, intent: .arrange)
        XCTAssertFalse(store.candidateExists(runID: run1, candidateID: cand1))
        XCTAssertTrue(store.candidateExists(runID: run2, candidateID: cand2))

        // 2. 刪除 photo2 -> 立即清除 photo2 暫存
        library.remove(id: photo2.id)
        XCTAssertFalse(store.candidateExists(runID: run2, candidateID: cand2))
        XCTAssertTrue(store.storedRunIDs().isEmpty)
        XCTAssertEqual(store.totalStoredBytes(), 0)

        // 3. 關閉 master 或變更路線時的清理與 clearAll()
        let photo3 = try library.add(imageDataList: [img1])[0]
        let run3 = UUID()
        let cand3 = UUID()
        _ = try store.saveCandidate(
            runID: run3,
            candidateID: cand3,
            proposalIndex: 0,
            photoID: photo3.id,
            intent: .posture,
            originalFilename: photo3.originalFilename,
            originalDigest: EnhancementCoordinator.sha256Hex(for: img1),
            masterEnabled: true,
            options: photo3.options,
            route: .direct,
            pngData: candData1
        )
        let customProxy = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        store.cleanupInvalidRuns(validPhotos: library.photos, masterEnabled: true, currentRoute: .custom(customProxy))
        XCTAssertFalse(store.candidateExists(runID: run3, candidateID: cand3))

        let run4 = UUID()
        _ = try store.saveCandidate(
            runID: run4,
            candidateID: UUID(),
            proposalIndex: 0,
            photoID: photo3.id,
            intent: .posture,
            originalFilename: photo3.originalFilename,
            originalDigest: EnhancementCoordinator.sha256Hex(for: img1),
            masterEnabled: true,
            options: photo3.options,
            route: .direct,
            pngData: candData1
        )
        library.setMaster(false)
        XCTAssertTrue(store.storedRunIDs().isEmpty)

        // 4. discard(runID:) 及 clearAll()
        library.setMaster(true)
        let run5 = UUID()
        let run6 = UUID()
        _ = try store.saveCandidate(
            runID: run5, candidateID: UUID(), proposalIndex: 0, photoID: photo3.id,
            intent: .posture, originalFilename: photo3.originalFilename,
            originalDigest: EnhancementCoordinator.sha256Hex(for: img1),
            masterEnabled: true, options: photo3.options, route: .direct, pngData: candData1
        )
        _ = try store.saveCandidate(
            runID: run6, candidateID: UUID(), proposalIndex: 0, photoID: photo3.id,
            intent: .posture, originalFilename: photo3.originalFilename,
            originalDigest: EnhancementCoordinator.sha256Hex(for: img1),
            masterEnabled: true, options: photo3.options, route: .direct, pngData: candData2
        )
        store.discard(runID: run5)
        XCTAssertEqual(store.storedRunIDs(), [run6])
        store.clearAll()
        XCTAssertTrue(store.storedRunIDs().isEmpty)
        XCTAssertEqual(store.totalStoredBytes(), 0)
    }
}
