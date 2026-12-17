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
        store.setOption(photo: customizedID, option: .pose, value: false)
        XCTAssertEqual(store.photos[1].options.pose, false)
        XCTAssertTrue(store.photos[1].isCustomized)

        // 批量套用（未確認覆寫）：應略過第 2 張，更新第 1 及第 3 張
        let skipped = store.applyToAll(.pose, value: false, overrideCustomized: false)
        XCTAssertEqual(skipped, 1)
        XCTAssertEqual(store.photos[0].options.pose, false)
        XCTAssertEqual(store.photos[1].options.pose, false)
        XCTAssertEqual(store.photos[2].options.pose, false)
        XCTAssertFalse(store.photos[0].isCustomized)
        XCTAssertTrue(store.photos[1].isCustomized)
        XCTAssertEqual(store.aiSettings.batchOptions.pose, false)

        // 批量設回 true（未確認覆寫）：仍應略過第 2 張並保留其個別設定 false
        let skippedAgain = store.applyToAll(.pose, value: true, overrideCustomized: false)
        XCTAssertEqual(skippedAgain, 1)
        XCTAssertEqual(store.photos[0].options.pose, true)
        XCTAssertEqual(store.photos[1].options.pose, false)
        XCTAssertEqual(store.photos[2].options.pose, true)

        // 確認覆寫：應該連第 2 張都改為 true，回傳略過數為 0
        let skippedAfterOverride = store.applyToAll(.pose, value: true, overrideCustomized: true)
        XCTAssertEqual(skippedAfterOverride, 0)
        XCTAssertEqual(store.photos[1].options.pose, true)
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
            store.setOption(photo: store.photos[0].id, option: .pose, value: i.isMultiple(of: 2))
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

        // 持久化後重開保留 pose 開關及尚未退役前所選 poseStyles，不悄悄改變設定
        let reopened = LibraryStore(storage: PhotoStorage(baseDirectory: tempDir))
        XCTAssertFalse(reopened.photos[0].options.pose)
        XCTAssertEqual(reopened.photos[0].options.poseStyles, [.slim, .arrange])
        XCTAssertEqual(reopened.photos[0].options.poseIntent, .posture)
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

    func testQualityAndExpandOptionsAreNoOpsAndLegacyPoseOffRemainsDisabled() throws {
        let photoID = UUID()
        let img = TestFixtures.makeImageData(width: 240, height: 180, color: .systemBlue)
        let origName = try storage.saveOriginal(data: img, preferredExtension: "jpg", id: photoID)

        let legacyJSON = """
        {
          "schemaVersion": 1,
          "aiSettings": {
            "masterEnabled": true,
            "batchOptions": {
              "quality": true,
              "expand": true,
              "pose": false,
              "poseStyles": ["posture"]
            }
          },
          "photos": [
            {
              "id": "\(photoID.uuidString)",
              "createdAt": "2026-01-01T00:00:00Z",
              "originalFilename": "\(origName)",
              "options": {
                "quality": true,
                "expand": true,
                "pose": false,
                "poseStyles": ["posture"]
              },
              "isCustomized": false
            }
          ]
        }
        """
        try Data(legacyJSON.utf8).write(to: storage.libraryFileURL, options: [.atomic])

        let legacyStore = LibraryStore(storage: storage)
        XCTAssertEqual(legacyStore.photos.count, 1)
        XCTAssertEqual(legacyStore.undoCount, 0)

        legacyStore.setOption(photo: photoID, option: .quality, value: false)
        legacyStore.setOption(photo: photoID, option: .expand, value: false)
        XCTAssertEqual(legacyStore.undoCount, 0)
        XCTAssertFalse(legacyStore.photos[0].isCustomized)
        XCTAssertTrue(legacyStore.photos[0].options.quality)
        XCTAssertTrue(legacyStore.photos[0].options.expand)
        XCTAssertFalse(legacyStore.photos[0].options.pose)

        let skippedQ = legacyStore.applyToAll(.quality, value: false, overrideCustomized: true)
        let skippedE = legacyStore.applyToAll(.expand, value: false, overrideCustomized: true)
        XCTAssertEqual(skippedQ, 0)
        XCTAssertEqual(skippedE, 0)
        XCTAssertEqual(legacyStore.undoCount, 0)
        XCTAssertTrue(legacyStore.photos[0].options.quality)
        XCTAssertTrue(legacyStore.photos[0].options.expand)

        // 新匯入相片沿用 batchOptions（pose=false），且不可靜默把舊相變成 pose=true
        let img2 = TestFixtures.makeImageData(width: 240, height: 180, color: .systemRed)
        let added = try legacyStore.add(imageDataList: [img2])
        XCTAssertFalse(added[0].options.pose)
        XCTAssertFalse(legacyStore.photos[0].options.pose)

        // 總開關關後再開、undo/redo、重開後仍然 pose=false
        legacyStore.setMaster(false)
        legacyStore.setMaster(true)
        XCTAssertFalse(legacyStore.photos[0].options.pose)
        legacyStore.undo()
        legacyStore.redo()
        XCTAssertFalse(legacyStore.photos[0].options.pose)

        let reopened = LibraryStore(storage: PhotoStorage(baseDirectory: tempDir))
        XCTAssertFalse(reopened.photos[0].options.pose)
        XCTAssertTrue(reopened.photos[0].options.quality)
        XCTAssertTrue(reopened.photos[0].options.expand)
    }

    func testAttachProcessedResultMarksReceivedAndAttachProtectedPoseMarksProtectedPose() throws {
        let img = TestFixtures.makeImageData(width: 240, height: 180, color: .systemMint)
        let added = try store.add(imageDataList: [img, img])
        let proc0 = try storage.saveProcessed(data: img, photoID: added[0].id, fingerprint: "sha-sync", fileExtension: "jpg")
        let proc1 = try storage.saveProcessed(data: img, photoID: added[1].id, fingerprint: "fp-pose", fileExtension: "png")

        store.attachProcessedResult(photoID: added[0].id, processedFilename: proc0, fingerprint: "sha-sync")
        XCTAssertEqual(store.photos[0].processedOrigin, .received)

        let sig = ProtectedPoseSignature.make(styles: [.posture])
        store.attachProtectedPoseResult(
            photoID: added[1].id,
            processedFilename: proc1,
            fingerprint: "fp-pose",
            signature: sig
        )
        XCTAssertEqual(store.photos[1].processedOrigin, .protectedPose(signature: sig))
    }

    func testLegacyOriginClassificationMarksReceivedAndLegacyLocalAndKeepsMissingNil() async throws {
        let origData = TestFixtures.makeImageData(width: 240, height: 180, color: .systemBlue)
        let procReceivedData = TestFixtures.makeImageData(width: 240, height: 180, color: .systemGreen)
        let procLegacyData = TestFixtures.makeImageData(width: 240, height: 180, color: .systemOrange)

        let idReceived = UUID()
        let idLegacy = UUID()
        let idMissing = UUID()

        let orig0 = try storage.saveOriginal(data: origData, preferredExtension: "jpg", id: idReceived)
        let orig1 = try storage.saveOriginal(data: origData, preferredExtension: "jpg", id: idLegacy)
        let orig2 = try storage.saveOriginal(data: origData, preferredExtension: "jpg", id: idMissing)

        let receivedSHA = SyncPayload.sha256Hex(for: procReceivedData)
        let proc0 = try storage.saveProcessed(data: procReceivedData, photoID: idReceived, fingerprint: receivedSHA, fileExtension: "jpg")
        let proc1 = try storage.saveProcessed(data: procLegacyData, photoID: idLegacy, fingerprint: "old-pipeline-fp", fileExtension: "jpg")
        let missingName = "\(idMissing.uuidString)-missing.jpg"

        let manifestJSON = """
        {
          "schemaVersion": 1,
          "aiSettings": {
            "masterEnabled": true,
            "batchOptions": {
              "quality": false,
              "expand": false,
              "pose": true,
              "poseStyles": ["posture"]
            }
          },
          "photos": [
            {
              "id": "\(idReceived.uuidString)",
              "createdAt": "2026-01-01T00:00:00Z",
              "originalFilename": "\(orig0)",
              "processedFilename": "\(proc0)",
              "processedFingerprint": "\(receivedSHA)",
              "options": { "quality": false, "expand": false, "pose": true, "poseStyles": ["posture"] },
              "isCustomized": false
            },
            {
              "id": "\(idLegacy.uuidString)",
              "createdAt": "2026-01-01T00:00:01Z",
              "originalFilename": "\(orig1)",
              "processedFilename": "\(proc1)",
              "processedFingerprint": "old-pipeline-fp",
              "options": { "quality": true, "expand": true, "pose": true, "poseStyles": ["posture"] },
              "isCustomized": false
            },
            {
              "id": "\(idMissing.uuidString)",
              "createdAt": "2026-01-01T00:00:02Z",
              "originalFilename": "\(orig2)",
              "processedFilename": "\(missingName)",
              "processedFingerprint": "missing-fp",
              "options": { "quality": false, "expand": false, "pose": true, "poseStyles": ["posture"] },
              "isCustomized": false
            }
          ]
        }
        """
        try Data(manifestJSON.utf8).write(to: storage.libraryFileURL, options: [.atomic])

        let loaded = LibraryStore(storage: storage)
        // 分類完成前，processedOrigin 仍為 nil，全部當作冇預設修圖
        XCTAssertNil(loaded.photos[0].processedOrigin)
        XCTAssertNil(loaded.photos[1].processedOrigin)
        XCTAssertNil(loaded.photos[2].processedOrigin)
        XCTAssertNil(loaded.photos[0].defaultProcessedFilename(masterEnabled: true))
        XCTAssertNil(loaded.photos[1].defaultProcessedFilename(masterEnabled: true))
        XCTAssertNil(loaded.photos[2].defaultProcessedFilename(masterEnabled: true))

        await loaded.waitForLegacyClassification()

        XCTAssertEqual(loaded.photos[0].processedOrigin, .received)
        XCTAssertEqual(loaded.photos[1].processedOrigin, .legacyLocal)
        XCTAssertNil(loaded.photos[2].processedOrigin)
        XCTAssertEqual(loaded.photos[0].defaultProcessedFilename(masterEnabled: true), proc0)
        XCTAssertNil(loaded.photos[1].defaultProcessedFilename(masterEnabled: true))
        XCTAssertNil(loaded.photos[2].defaultProcessedFilename(masterEnabled: true))
        XCTAssertEqual(loaded.undoCount, 0)
        XCTAssertTrue(storage.processedFileExists(filename: proc0))
        XCTAssertTrue(storage.processedFileExists(filename: proc1))

        // 結果已持久化，重開後無需重新分類亦直接保留來源標記
        let reopened = LibraryStore(storage: PhotoStorage(baseDirectory: tempDir))
        XCTAssertEqual(reopened.photos[0].processedOrigin, .received)
        XCTAssertEqual(reopened.photos[1].processedOrigin, .legacyLocal)
        XCTAssertNil(reopened.photos[2].processedOrigin)
    }

    func testLegacyClassificationSkipsWriteIfProcessedFilenameChangedBeforeCompletion() async throws {
        let origData = TestFixtures.makeImageData(width: 240, height: 180, color: .systemBlue)
        let oldProcData = TestFixtures.makeImageData(width: 240, height: 180, color: .systemGray)
        let newProcData = TestFixtures.makeImageData(width: 240, height: 180, color: .systemYellow)
        let photoID = UUID()
        let orig = try storage.saveOriginal(data: origData, preferredExtension: "jpg", id: photoID)
        let oldProc = try storage.saveProcessed(data: oldProcData, photoID: photoID, fingerprint: "old-fp", fileExtension: "jpg")

        let manifestJSON = """
        {
          "schemaVersion": 1,
          "aiSettings": {
            "masterEnabled": true,
            "batchOptions": { "quality": false, "expand": false, "pose": true, "poseStyles": ["posture"] }
          },
          "photos": [
            {
              "id": "\(photoID.uuidString)",
              "createdAt": "2026-01-01T00:00:00Z",
              "originalFilename": "\(orig)",
              "processedFilename": "\(oldProc)",
              "processedFingerprint": "old-fp",
              "options": { "quality": false, "expand": false, "pose": true, "poseStyles": ["posture"] },
              "isCustomized": false
            }
          ]
        }
        """
        try Data(manifestJSON.utf8).write(to: storage.libraryFileURL, options: [.atomic])

        let loaded = LibraryStore(storage: storage)
        let newProc = try storage.saveProcessed(data: newProcData, photoID: photoID, fingerprint: "new-fp", fileExtension: "png")
        let sig = ProtectedPoseSignature.make(styles: [.posture])
        loaded.attachProtectedPoseResult(
            photoID: photoID,
            processedFilename: newProc,
            fingerprint: "new-fp",
            signature: sig
        )

        await loaded.waitForLegacyClassification()
        XCTAssertEqual(loaded.photos[0].processedFilename, newProc)
        XCTAssertEqual(loaded.photos[0].processedOrigin, .protectedPose(signature: sig))
    }

    func testLegacyPoseStylesManifestDowngradesToPostureAndWritesPoseIntentOnResave() throws {
        let photoID = UUID()
        let img = TestFixtures.makeImageData(width: 240, height: 180, color: .systemIndigo)
        let origName = try storage.saveOriginal(data: img, preferredExtension: "jpg", id: photoID)

        let legacyJSON = """
        {
          "schemaVersion": 1,
          "aiSettings": {
            "masterEnabled": true,
            "batchOptions": {
              "quality": true,
              "expand": true,
              "pose": true,
              "poseStyles": ["arrange", "slim", "sculpt"]
            }
          },
          "photos": [
            {
              "id": "\(photoID.uuidString)",
              "createdAt": "2026-01-01T00:00:00Z",
              "originalFilename": "\(origName)",
              "options": {
                "quality": true,
                "expand": true,
                "pose": true,
                "poseStyles": ["arrange", "slim", "sculpt"]
              },
              "isCustomized": true
            }
          ]
        }
        """
        try Data(legacyJSON.utf8).write(to: storage.libraryFileURL, options: [.atomic])

        let legacyStore = LibraryStore(storage: storage)
        XCTAssertEqual(legacyStore.aiSettings.batchOptions.activePoseStyles, [.posture])
        XCTAssertEqual(legacyStore.aiSettings.batchOptions.orderedSteps, [.pose([.posture])])
        XCTAssertEqual(legacyStore.photos[0].options.activePoseStyles, [.posture])
        XCTAssertEqual(legacyStore.photos[0].options.orderedSteps, [.pose([.posture])])
        let initialFingerprint = EnhancementCoordinator.makeFingerprint(
            originalData: img,
            effectiveOptions: legacyStore.photos[0].options
        )

        legacyStore.setMaster(false)

        let savedData = try Data(contentsOf: storage.libraryFileURL)
        let savedJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: savedData) as? [String: Any])
        let aiSettings = try XCTUnwrap(savedJSON["aiSettings"] as? [String: Any])
        let batchOptions = try XCTUnwrap(aiSettings["batchOptions"] as? [String: Any])
        XCTAssertEqual(batchOptions["poseIntent"] as? String, "posture")
        XCTAssertEqual(batchOptions["poseStyles"] as? [String], ["posture"])

        let photos = try XCTUnwrap(savedJSON["photos"] as? [[String: Any]])
        let photoOptions = try XCTUnwrap(photos.first?["options"] as? [String: Any])
        XCTAssertEqual(photoOptions["poseIntent"] as? String, "posture")
        XCTAssertEqual(photoOptions["poseStyles"] as? [String], ["posture"])

        let reopened = LibraryStore(storage: PhotoStorage(baseDirectory: tempDir))
        XCTAssertEqual(reopened.photos[0].options.activePoseStyles, [.posture])
        XCTAssertEqual(reopened.photos[0].options.orderedSteps, [.pose([.posture])])
        XCTAssertEqual(
            EnhancementCoordinator.makeFingerprint(
                originalData: img,
                effectiveOptions: reopened.photos[0].options
            ),
            initialFingerprint
        )
    }

    func testSetPoseIntentSingleStepUndoRedoNoOpSkipAndPersistence() throws {
        let img = TestFixtures.makeImageData(width: 240, height: 180, color: .systemTeal)
        let added = try store.add(imageDataList: [img])
        let photoID = added[0].id
        let initialUndoCount = store.undoCount

        // 同預設完全一樣（enabled=true, intent=.posture）不產生 undo snapshot 亦不標記自訂
        store.setPoseIntent(photo: photoID, enabled: true, intent: .posture)
        XCTAssertEqual(store.undoCount, initialUndoCount)
        XCTAssertFalse(store.photos[0].isCustomized)

        // 改為 .redesign：標記為已自訂並只記 1 個 snapshot
        store.setPoseIntent(photo: photoID, enabled: true, intent: .redesign)
        XCTAssertEqual(store.undoCount, initialUndoCount + 1)
        XCTAssertTrue(store.photos[0].isCustomized)
        XCTAssertTrue(store.photos[0].options.pose)
        XCTAssertEqual(store.photos[0].options.poseIntent, .redesign)
        XCTAssertEqual(store.photos[0].options.activePoseIntent, .redesign)

        // 重複設定相同狀態不額外記錄 snapshot
        store.setPoseIntent(photo: photoID, enabled: true, intent: .redesign)
        XCTAssertEqual(store.undoCount, initialUndoCount + 1)

        // 關閉開關同時保留所選檔位，activePoseIntent 回傳 nil
        store.setPoseIntent(photo: photoID, enabled: false, intent: .redesign)
        XCTAssertEqual(store.undoCount, initialUndoCount + 2)
        XCTAssertFalse(store.photos[0].options.pose)
        XCTAssertEqual(store.photos[0].options.poseIntent, .redesign)
        XCTAssertNil(store.photos[0].options.activePoseIntent)
        XCTAssertFalse(store.photos[0].options.hasAnyEnabled)

        // Undo / Redo 單步還原
        store.undo()
        XCTAssertTrue(store.photos[0].options.pose)
        XCTAssertEqual(store.photos[0].options.poseIntent, .redesign)

        store.undo()
        XCTAssertTrue(store.photos[0].options.pose)
        XCTAssertEqual(store.photos[0].options.poseIntent, .posture)
        XCTAssertFalse(store.photos[0].isCustomized)

        store.redo()
        XCTAssertTrue(store.photos[0].options.pose)
        XCTAssertEqual(store.photos[0].options.poseIntent, .redesign)

        store.redo()
        XCTAssertFalse(store.photos[0].options.pose)
        XCTAssertEqual(store.photos[0].options.poseIntent, .redesign)

        // 持久化重開後保留開關及所選意圖
        let reopened = LibraryStore(storage: PhotoStorage(baseDirectory: tempDir))
        XCTAssertFalse(reopened.photos[0].options.pose)
        XCTAssertEqual(reopened.photos[0].options.poseIntent, .redesign)
        XCTAssertNil(reopened.photos[0].options.activePoseIntent)
        XCTAssertTrue(reopened.photos[0].isCustomized)
    }

    func testApplyPoseIntentToAllSkipsCustomizedOverridesWhenConfirmedAndInheritsOnAdd() throws {
        let img1 = TestFixtures.makeImageData(width: 200, height: 150, color: .red)
        let img2 = TestFixtures.makeImageData(width: 200, height: 150, color: .blue)
        let added = try store.add(imageDataList: [img1, img2])

        store.setPoseIntent(photo: added[1].id, enabled: true, intent: .redesign)
        let undoBeforeBatch = store.undoCount

        // 與現況一致不記錄 snapshot，仍準確回傳略過數
        let noOpSkipped = store.applyPoseIntentToAll(enabled: true, intent: .posture, overrideCustomized: false)
        XCTAssertEqual(noOpSkipped, 1)
        XCTAssertEqual(store.undoCount, undoBeforeBatch)

        // 批量套用：保留已個別設定第 2 張，更新第 1 張與 batchOptions
        let skipped = store.applyPoseIntentToAll(enabled: true, intent: .arrange, overrideCustomized: false)
        XCTAssertEqual(skipped, 1)
        XCTAssertEqual(store.undoCount, undoBeforeBatch + 1)
        XCTAssertEqual(store.photos[0].options.poseIntent, .arrange)
        XCTAssertFalse(store.photos[0].isCustomized)
        XCTAssertEqual(store.photos[1].options.poseIntent, .redesign)
        XCTAssertTrue(store.photos[1].isCustomized)
        XCTAssertTrue(store.aiSettings.batchOptions.pose)
        XCTAssertEqual(store.aiSettings.batchOptions.poseIntent, .arrange)

        // 新匯入相片繼承 batchOptions.poseIntent
        let img3 = TestFixtures.makeImageData(width: 200, height: 150, color: .green)
        let added3 = try store.add(imageDataList: [img3])
        XCTAssertTrue(added3[0].options.pose)
        XCTAssertEqual(added3[0].options.poseIntent, .arrange)
        XCTAssertFalse(added3[0].isCustomized)

        // 確認覆寫：全部相片更新為關閉 + .posture，只記 1 個 snapshot
        let undoBeforeOverride = store.undoCount
        let overrideSkipped = store.applyPoseIntentToAll(enabled: false, intent: .posture, overrideCustomized: true)
        XCTAssertEqual(overrideSkipped, 0)
        XCTAssertEqual(store.undoCount, undoBeforeOverride + 1)
        XCTAssertTrue(store.photos.allSatisfy { !$0.options.pose && $0.options.poseIntent == .posture })
        XCTAssertFalse(store.aiSettings.batchOptions.pose)
        XCTAssertEqual(store.aiSettings.batchOptions.poseIntent, .posture)

        // Undo / Redo 同時還原全部相片與 batchOptions
        store.undo()
        XCTAssertEqual(store.photos[0].options.poseIntent, .arrange)
        XCTAssertEqual(store.photos[1].options.poseIntent, .redesign)
        XCTAssertEqual(store.photos[2].options.poseIntent, .arrange)
        XCTAssertTrue(store.photos.allSatisfy { $0.options.pose })
        XCTAssertTrue(store.aiSettings.batchOptions.pose)
        XCTAssertEqual(store.aiSettings.batchOptions.poseIntent, .arrange)

        store.redo()
        XCTAssertTrue(store.photos.allSatisfy { !$0.options.pose && $0.options.poseIntent == .posture })
        XCTAssertFalse(store.aiSettings.batchOptions.pose)

        // 重開驗證落盤
        let reopened = LibraryStore(storage: PhotoStorage(baseDirectory: tempDir))
        XCTAssertTrue(reopened.photos.allSatisfy { !$0.options.pose && $0.options.poseIntent == .posture })
        XCTAssertEqual(reopened.aiSettings.batchOptions.poseIntent, .posture)
    }

    func testLegacyManifestWithVariousPoseStylesAndDormantOptionsMapsToPostureAndNeverRevivesDisabled() throws {
        let ids = [UUID(), UUID(), UUID(), UUID()]
        let img = TestFixtures.makeImageData(width: 240, height: 180, color: .systemBrown)
        let origNames = try ids.map { try storage.saveOriginal(data: img, preferredExtension: "jpg", id: $0) }

        let legacyJSON = """
        {
          "schemaVersion": 1,
          "aiSettings": {
            "masterEnabled": true,
            "batchOptions": {
              "quality": true,
              "expand": true,
              "pose": true,
              "poseStyles": ["arrange", "sculpt"]
            }
          },
          "photos": [
            {
              "id": "\(ids[0].uuidString)",
              "createdAt": "2026-01-01T00:00:00Z",
              "originalFilename": "\(origNames[0])",
              "options": { "quality": true, "expand": false, "pose": false },
              "isCustomized": true
            },
            {
              "id": "\(ids[1].uuidString)",
              "createdAt": "2026-01-01T00:00:01Z",
              "originalFilename": "\(origNames[1])",
              "options": { "quality": false, "expand": true, "pose": false, "poseStyles": ["arrange"] },
              "isCustomized": true
            },
            {
              "id": "\(ids[2].uuidString)",
              "createdAt": "2026-01-01T00:00:02Z",
              "originalFilename": "\(origNames[2])",
              "options": { "quality": true, "expand": true, "pose": true, "poseStyles": ["slim", "arrange"] },
              "isCustomized": false
            },
            {
              "id": "\(ids[3].uuidString)",
              "createdAt": "2026-01-01T00:00:03Z",
              "originalFilename": "\(origNames[3])",
              "options": { "quality": false, "expand": false, "pose": true, "poseStyles": [] },
              "isCustomized": false
            }
          ]
        }
        """
        try Data(legacyJSON.utf8).write(to: storage.libraryFileURL, options: [.atomic])

        let loaded = LibraryStore(storage: storage)
        XCTAssertEqual(loaded.aiSettings.batchOptions.poseIntent, .posture)
        XCTAssertEqual(loaded.photos[0].options.pose, false)
        XCTAssertNil(loaded.photos[0].options.activePoseIntent)
        XCTAssertFalse(loaded.photos[0].options.hasAnyEnabled)
        XCTAssertEqual(loaded.photos[1].options.pose, false)
        XCTAssertNil(loaded.photos[1].options.activePoseIntent)
        XCTAssertFalse(loaded.photos[1].options.hasAnyEnabled)
        XCTAssertEqual(loaded.photos[2].options.poseIntent, .posture)
        XCTAssertEqual(loaded.photos[2].options.activePoseIntent, .posture)
        XCTAssertEqual(loaded.photos[2].options.activePoseStyles, [.posture])
        XCTAssertEqual(loaded.photos[2].options.orderedSteps, [.pose([.posture])])
        XCTAssertEqual(loaded.photos[3].options.poseIntent, .posture)
        XCTAssertEqual(loaded.photos[3].options.orderedSteps, [.pose([.posture])])

        // 新匯入相片繼承最低檔 .posture，不可繼承舊 arrange
        let newAdded = try loaded.add(imageDataList: [img])
        XCTAssertEqual(newAdded[0].options.poseIntent, .posture)

        // 切換總開關不復活舊關閉（高清/擴圖）相片
        loaded.setMaster(false)
        loaded.setMaster(true)
        XCTAssertFalse(loaded.photos[0].options.pose)
        XCTAssertFalse(loaded.photos[1].options.pose)

        let reopened = LibraryStore(storage: PhotoStorage(baseDirectory: tempDir))
        XCTAssertFalse(reopened.photos[0].options.pose)
        XCTAssertFalse(reopened.photos[1].options.pose)
        XCTAssertEqual(reopened.photos[2].options.poseIntent, .posture)
        XCTAssertEqual(reopened.photos[2].options.orderedSteps, [.pose([.posture])])
        XCTAssertEqual(reopened.aiSettings.batchOptions.poseIntent, .posture)
        XCTAssertEqual(reopened.aiSettings.batchOptions.orderedSteps, [.pose([.posture])])
    }
}
