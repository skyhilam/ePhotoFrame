import XCTest
@testable import ePhotoFrame

@MainActor
final class LibraryStoreTests: XCTestCase {
    private var tempDir: URL!
    private var storage: PhotoStorage!
    private var store: LibraryStore!

    override func setUp() async throws {
        tempDir = try TestFixtures.makeTemporaryDirectory(prefix: "LibraryStoreTests")
        storage = PhotoStorage(baseDirectory: tempDir)
        store = LibraryStore(storage: storage)
    }

    override func tearDown() async throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testDefaultsAndPerPhotoCustomizationDoesNotGetOverwrittenWithoutConfirmation() throws {
        let img1 = TestFixtures.makeImageData(width: 400, height: 300, color: .red)
        let img2 = TestFixtures.makeImageData(width: 400, height: 225, color: .blue)
        let img3 = TestFixtures.makeImageData(width: 300, height: 400, color: .green)

        let added = try store.add(imageDataList: [img1, img2, img3])
        XCTAssertEqual(added.count, 3)
        XCTAssertTrue(store.aiSettings.masterEnabled)
        XCTAssertTrue(store.photos.allSatisfy { $0.options == .default && !$0.isCustomized })

        // 個別設定第 2 張相片
        let customizedID = added[1].id
        store.setOption(photo: customizedID, option: .expand, value: false)
        XCTAssertEqual(store.photos[1].options.expand, false)
        XCTAssertTrue(store.photos[1].isCustomized)

        // 批量套用（未確認覆寫）：應略過第 2 張，更新第 1 及第 3 張
        let skipped = store.applyToAll(.expand, value: false, overrideCustomized: false)
        XCTAssertEqual(skipped, 1)
        XCTAssertEqual(store.photos[0].options.expand, false)
        XCTAssertEqual(store.photos[1].options.expand, false)
        XCTAssertEqual(store.photos[2].options.expand, false)
        XCTAssertFalse(store.photos[0].isCustomized)
        XCTAssertTrue(store.photos[1].isCustomized)
        XCTAssertEqual(store.aiSettings.batchOptions.expand, false)

        // 批量設回 true（未確認覆寫）：仍應略過第 2 張並保留其個別設定 false
        let skippedAgain = store.applyToAll(.expand, value: true, overrideCustomized: false)
        XCTAssertEqual(skippedAgain, 1)
        XCTAssertEqual(store.photos[0].options.expand, true)
        XCTAssertEqual(store.photos[1].options.expand, false)
        XCTAssertEqual(store.photos[2].options.expand, true)

        // 確認覆寫：應該連第 2 張都改為 true，回傳略過數為 0
        let skippedAfterOverride = store.applyToAll(.expand, value: true, overrideCustomized: true)
        XCTAssertEqual(skippedAfterOverride, 0)
        XCTAssertEqual(store.photos[1].options.expand, true)
    }

    func testMasterSwitchAndNavigation() throws {
        let img1 = TestFixtures.makeImageData(width: 200, height: 200, color: .red)
        let img2 = TestFixtures.makeImageData(width: 200, height: 200, color: .blue)
        let added = try store.add(imageDataList: [img1, img2])

        XCTAssertEqual(store.selectedPhotoID, added[0].id)
        store.selectNext()
        XCTAssertEqual(store.selectedPhotoID, added[1].id)
        store.selectNext()
        XCTAssertEqual(store.selectedPhotoID, added[0].id)
        store.selectPrevious()
        XCTAssertEqual(store.selectedPhotoID, added[1].id)

        store.setMaster(false)
        XCTAssertFalse(store.aiSettings.masterEnabled)
        store.undo()
        XCTAssertTrue(store.aiSettings.masterEnabled)
        store.redo()
        XCTAssertFalse(store.aiSettings.masterEnabled)
    }

    func testUndoRedoCoversAddRemoveOptionsAndLimitsTo50AndDelaysFileCleanup() throws {
        let img1 = TestFixtures.makeImageData(width: 200, height: 150, color: .yellow)
        let added = try store.add(imageDataList: [img1])
        let photo = added[0]
        let originalURL = storage.originalURL(for: photo.originalFilename)
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalURL.path))

        // 移除相片後，因為仍被 undo stack 引用，原相檔不得立即刪除
        store.remove(id: photo.id)
        XCTAssertTrue(store.photos.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalURL.path))

        // 復原移除，相片與檔案皆完整存在
        store.undo()
        XCTAssertEqual(store.photos.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalURL.path))

        // 再復原「加入」，此時相片雖已離開 photos，但仍被 redoStack 引用，因此檔案仍未刪除
        store.undo()
        XCTAssertTrue(store.photos.isEmpty)
        XCTAssertTrue(store.canRedo)
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalURL.path))

        // 進行新操作清掉 redoStack，原相唔再被 undo/redo 引用，檔案應隨即清理
        let img2 = TestFixtures.makeImageData(width: 200, height: 150, color: .purple)
        _ = try store.add(imageDataList: [img2])
        XCTAssertFalse(store.canRedo)
        XCTAssertFalse(FileManager.default.fileExists(atPath: originalURL.path))

        // 驗證移除後被 undoStack 保留的檔案，在超過 50 步復原上限被擠出後亦會清理
        let img3 = TestFixtures.makeImageData(width: 200, height: 150, color: .orange)
        let added3 = try store.add(imageDataList: [img3])
        let evictedOriginalURL = storage.originalURL(for: added3[0].originalFilename)
        store.remove(id: added3[0].id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: evictedOriginalURL.path))

        // 驗證復原上限 50 步，並把 img3 的快照擠出 undoStack
        for i in 0..<60 {
            store.setOption(photo: store.photos[0].id, option: .quality, value: i.isMultiple(of: 2))
        }
        XCTAssertEqual(store.undoCount, LibraryStore.maxUndoHistory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: evictedOriginalURL.path))

        while store.canUndo {
            store.undo()
        }
        XCTAssertEqual(store.redoCount, LibraryStore.maxUndoHistory)
    }

    func testSetPoseSingleStepUndoRedoEmptySetPreservationAndNoOpSkip() throws {
        let img = TestFixtures.makeImageData(width: 240, height: 180, color: .systemTeal)
        let added = try store.add(imageDataList: [img])
        let photoID = added[0].id
        let initialUndoCount = store.undoCount

        // 同預設完全一樣唔應該產生 undo snapshot，亦唔標記為自訂
        store.setPose(photo: photoID, enabled: true, styles: [.posture])
        XCTAssertEqual(store.undoCount, initialUndoCount)
        XCTAssertFalse(store.photos[0].isCustomized)

        // 設定多選組合：標記為已自訂並只記 1 個 snapshot
        store.setPose(photo: photoID, enabled: true, styles: [.slim, .arrange])
        XCTAssertEqual(store.undoCount, initialUndoCount + 1)
        XCTAssertTrue(store.photos[0].isCustomized)
        XCTAssertEqual(store.photos[0].options.pose, true)
        XCTAssertEqual(store.photos[0].options.poseStyles, [.slim, .arrange])

        // 相同數值再設一次唔會多記 snapshot
        store.setPose(photo: photoID, enabled: true, styles: [.arrange, .slim])
        XCTAssertEqual(store.undoCount, initialUndoCount + 1)

        // 選空集視同關閉，並保留上一次非空組合
        store.setPose(photo: photoID, enabled: true, styles: [])
        XCTAssertEqual(store.undoCount, initialUndoCount + 2)
        XCTAssertFalse(store.photos[0].options.pose)
        XCTAssertEqual(store.photos[0].options.poseStyles, [.slim, .arrange])

        // 再次用空集或相同關閉狀態呼叫唔會多記 snapshot
        store.setPose(photo: photoID, enabled: true, styles: [])
        XCTAssertEqual(store.undoCount, initialUndoCount + 2)

        // Undo / Redo 單步還原
        store.undo()
        XCTAssertTrue(store.photos[0].options.pose)
        XCTAssertEqual(store.photos[0].options.poseStyles, [.slim, .arrange])

        store.undo()
        XCTAssertTrue(store.photos[0].options.pose)
        XCTAssertEqual(store.photos[0].options.poseStyles, [.posture])
        XCTAssertFalse(store.photos[0].isCustomized)

        store.redo()
        XCTAssertEqual(store.photos[0].options.poseStyles, [.slim, .arrange])
        store.redo()
        XCTAssertFalse(store.photos[0].options.pose)
        XCTAssertEqual(store.photos[0].options.poseStyles, [.slim, .arrange])

        // 持久化後重開仍保留 pose 開關與記憶中嘅 poseStyles
        let reopened = LibraryStore(storage: PhotoStorage(baseDirectory: tempDir))
        XCTAssertFalse(reopened.photos[0].options.pose)
        XCTAssertEqual(reopened.photos[0].options.poseStyles, [.slim, .arrange])
        XCTAssertTrue(reopened.photos[0].isCustomized)
    }

    func testApplyPoseToAllSkipsCustomizedOverridesWhenConfirmedAndInheritsOnAdd() throws {
        let img1 = TestFixtures.makeImageData(width: 200, height: 150, color: .red)
        let img2 = TestFixtures.makeImageData(width: 200, height: 150, color: .blue)
        let added = try store.add(imageDataList: [img1, img2])

        store.setPose(photo: added[1].id, enabled: true, styles: [.arrange])
        let undoBeforeBatch = store.undoCount

        // 無變化唔記 snapshot
        let noOpSkipped = store.applyPoseToAll(enabled: true, styles: [.posture], overrideCustomized: false)
        XCTAssertEqual(noOpSkipped, 1)
        XCTAssertEqual(store.undoCount, undoBeforeBatch)

        // 批量套用：略過已個別設定第 2 張，更新第 1 張同 batchOptions，只記 1 個 snapshot
        let skipped = store.applyPoseToAll(enabled: true, styles: [.slim, .posture], overrideCustomized: false)
        XCTAssertEqual(skipped, 1)
        XCTAssertEqual(store.undoCount, undoBeforeBatch + 1)
        XCTAssertEqual(store.photos[0].options.poseStyles, [.slim, .posture])
        XCTAssertFalse(store.photos[0].isCustomized)
        XCTAssertEqual(store.photos[1].options.poseStyles, [.arrange])
        XCTAssertTrue(store.photos[1].isCustomized)
        XCTAssertEqual(store.aiSettings.batchOptions.pose, true)
        XCTAssertEqual(store.aiSettings.batchOptions.poseStyles, [.slim, .posture])

        // 新匯入相片繼承 batchOptions（包含 poseStyles）
        let img3 = TestFixtures.makeImageData(width: 200, height: 150, color: .green)
        let added3 = try store.add(imageDataList: [img3])
        XCTAssertEqual(added3[0].options.pose, true)
        XCTAssertEqual(added3[0].options.poseStyles, [.slim, .posture])
        XCTAssertFalse(added3[0].isCustomized)

        // 確認覆寫：全部更新並記 1 個 snapshot
        let undoBeforeOverride = store.undoCount
        let overrideSkipped = store.applyPoseToAll(enabled: true, styles: [.sculpt], overrideCustomized: true)
        XCTAssertEqual(overrideSkipped, 0)
        XCTAssertEqual(store.undoCount, undoBeforeOverride + 1)
        XCTAssertTrue(store.photos.allSatisfy { $0.options.pose && $0.options.poseStyles == [.sculpt] })

        // 單步 Undo 同時還原全部相片與 batchOptions
        store.undo()
        XCTAssertEqual(store.photos[0].options.poseStyles, [.slim, .posture])
        XCTAssertEqual(store.photos[1].options.poseStyles, [.arrange])
        XCTAssertEqual(store.photos[2].options.poseStyles, [.slim, .posture])
        XCTAssertEqual(store.aiSettings.batchOptions.poseStyles, [.slim, .posture])

        store.redo()
        XCTAssertTrue(store.photos.allSatisfy { $0.options.poseStyles == [.sculpt] })
        XCTAssertEqual(store.aiSettings.batchOptions.poseStyles, [.sculpt])

        // 批量空選視同關閉，保留上一次非空組合
        let undoBeforeEmpty = store.undoCount
        let emptySkipped = store.applyPoseToAll(enabled: true, styles: [], overrideCustomized: true)
        XCTAssertEqual(emptySkipped, 0)
        XCTAssertEqual(store.undoCount, undoBeforeEmpty + 1)
        XCTAssertTrue(store.photos.allSatisfy { !$0.options.pose && $0.options.poseStyles == [.sculpt] })
        XCTAssertFalse(store.aiSettings.batchOptions.pose)
        XCTAssertEqual(store.aiSettings.batchOptions.poseStyles, [.sculpt])
    }
}
