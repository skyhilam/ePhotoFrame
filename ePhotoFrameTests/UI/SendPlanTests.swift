import SwiftUI
import XCTest
@testable import ePhotoFrame

@MainActor
final class SendPlanTests: XCTestCase {
    private var library: LibraryStore!
    private var probe: SendIsolationProbe!

    override func setUp() async throws {
        library = try makeTestLibrary()
        try library.add(imageDataList: [TestFixtures.makeImageData(width: 64, height: 36)])
        probe = SendIsolationProbe(library: library)
    }

    override func tearDown() async throws {
        await probe?.assertIdle()
    }

    private func makePlan() -> SendPlan { SendPlan(library: library) }

    @discardableResult
    private func saveEdit(at index: Int = 0, legacy: Bool = false) async throws -> Photo {
        let photo = library.photos[index]
        let data = try library.storage.loadOriginalData(filename: photo.originalFilename)
        let digest = EnhancementCoordinator.sha256Hex(for: data)
        let merged = "\(digest)|q=1,e=1,p=0|\(GeminiImageClient.modelName)|\(GeminiImageClient.apiRevision)"
        let fingerprint = legacy ? EnhancementCoordinator.sha256Hex(for: Data(merged.utf8))
            : EnhancementCoordinator.makePoseFingerprint(originalData: data, intent: .posture)
        let name = try library.storage.saveProcessed(
            data: data, photoID: photo.id, fingerprint: fingerprint, fileExtension: "jpg"
        )
        if legacy {
            return try await attachLegacyLocalEdit(at: index, processedFilename: name, fingerprint: fingerprint)
        } else {
            library.attachProtectedPoseResult(
                photoID: photo.id,
                processedFilename: name,
                fingerprint: fingerprint,
                signature: ProtectedPoseSignature.make(intent: .posture)
            )
            return library.photos[index]
        }
    }

    private func attachLegacyLocalEdit(
        at index: Int,
        processedFilename: String,
        fingerprint: String,
        origin: ProcessedOrigin? = .legacyLocal
    ) async throws -> Photo {
        var photos = library.photos
        photos[index].processedFilename = processedFilename
        photos[index].processedFingerprint = fingerprint
        photos[index].processedOrigin = origin
        let manifest = LibraryManifest(
            selectedPhotoID: library.selectedPhotoID,
            aiSettings: library.aiSettings,
            photos: photos
        )
        try library.storage.save(manifest)
        await probe?.assertIdle()
        library = LibraryStore(storage: library.storage)
        probe = SendIsolationProbe(library: library)
        return library.photos[index]
    }

    func testOriginalsGoStraightToDestinationRegardlessOfSettingsAndLaterImports() throws {
        for enabled in [true, false] {
            library.setMaster(enabled)
            let before = library.photos
            let plan = makePlan()
            try library.add(imageDataList: [TestFixtures.makeImageData(width: 64, height: 48)])
            XCTAssertEqual(plan.step, .destination)
            XCTAssertEqual(plan.destinationPhotos, before)
            XCTAssertTrue(plan.selectedEdits.isEmpty)
            XCTAssertEqual(plan.destinationSummary, "原相 \(before.count) 張 · 修圖 0 張")
        }
    }

    func testThreeVersionChoicesCountOnlyMatchingEditsAndRequireExplicitLegacyChoice() async throws {
        try library.add(imageDataList: [
            TestFixtures.makeImageData(width: 64, height: 36, color: .yellow),
            TestFixtures.makeImageData(width: 48, height: 48)
        ])
        let old = try await saveEdit(at: 1, legacy: true)
        let current = try await saveEdit()
        let plan = makePlan()
        XCTAssertEqual(plan.step, .versions)
        plan.useExistingEdits()
        plan.startSending()
        XCTAssertEqual(plan.step, .versions)
        XCTAssertTrue(plan.selectedEdits.isEmpty)
        await plan.loadVersions()
        XCTAssertTrue(plan.versionsReady)
        XCTAssertEqual(plan.matchingCount, 1)
        XCTAssertEqual(plan.oldCount, 1)
        XCTAssertEqual(plan.reviewPhotos, [current, old])
        XCTAssertEqual(plan.photos.count, 3)
        plan.useExistingEdits()
        XCTAssertEqual(plan.step, .destination)
        XCTAssertEqual(plan.selectedEdits, [current.id: current])
        XCTAssertEqual(plan.destinationSummary, "原相 2 張 · 修圖 1 張")

        plan.returnToVersions()
        plan.useOriginals()
        XCTAssertEqual(plan.step, .destination)
        XCTAssertTrue(plan.selectedEdits.isEmpty)
        XCTAssertEqual(plan.destinationSummary, "原相 3 張 · 修圖 0 張")

        plan.returnToVersions()
        await plan.loadVersions()
        plan.review()
        XCTAssertEqual(plan.step, .review)
        XCTAssertEqual(plan.resultTitle(for: current.id), "已選修圖")
        XCTAssertEqual(plan.resultTitle(for: old.id), "原相")
        plan.selectEdit(true, for: old.id)
        XCTAssertEqual(plan.resultTitle(for: old.id), "舊修圖（已明確選用）")
        XCTAssertEqual(plan.destinationSummary, "原相 1 張 · 修圖 2 張")
        plan.selectEdit(false, for: old.id)
        XCTAssertFalse(plan.usesEdit(old.id))
        plan.selectEdit(true, for: old.id)
        plan.selectEdit(false, for: current.id)
        plan.chooseDestination()
        XCTAssertEqual(plan.selectedEdits, [old.id: old])
        XCTAssertEqual(plan.destinationSummary, "原相 2 張 · 修圖 1 張")
        plan.returnToVersions()
        await plan.loadVersions()
        plan.useExistingEdits()
        XCTAssertEqual(plan.selectedEdits, [current.id: current])
        XCTAssertEqual(plan.photos, library.photos)
    }

    func testExistingPreviewChecksEffectiveOptionsAndRejectsLateResult() async throws {
        let photo = try await saveEdit()
        let plan = makePlan()
        plan.review()
        plan.selectEdit(true, for: photo.id)
        XCTAssertTrue(plan.selectedEdits.isEmpty)
        let current = await EditorPreview.load(photo, masterEnabled: true, storage: library.storage)
        plan.acceptPreview(current)
        XCTAssertTrue(current.identical)
        XCTAssertTrue(plan.usesEdit(photo.id))
        plan.chooseDestination()
        XCTAssertNil(plan.outdatedReviewIndex)
        library.setPoseIntent(photo: photo.id, enabled: true, intent: .arrange)
        XCTAssertEqual(plan.outdatedReviewIndex, 0)
        plan.startSending()
        XCTAssertEqual(plan.step, .destination)
        plan.review()
        let stale = await EditorPreview.load(library.photos[0], masterEnabled: true, storage: library.storage)
        plan.acceptPreview(stale)
        XCTAssertNil(plan.outdatedReviewIndex)
        plan.acceptPreview(current)
        XCTAssertEqual(plan.results[photo.id], .stale)
        XCTAssertFalse(plan.usesEdit(photo.id))
        plan.selectEdit(true, for: photo.id)
        plan.acceptPreview(stale)
        XCTAssertEqual(plan.selectedEdits[photo.id]?.processedFilename, photo.processedFilename)
        library.setMaster(false)
        XCTAssertEqual(plan.outdatedReviewIndex, 0)
        plan.acceptPreview(await EditorPreview.load(library.photos[0], masterEnabled: false, storage: library.storage))
        XCTAssertFalse(plan.usesEdit(photo.id))
        plan.selectEdit(true, for: photo.id)
        XCTAssertTrue(plan.usingExistingEdits)
    }

    func testQuickChoiceInvalidatedByOtherWindowBeforeAndAfterSelection() async throws {
        let photo = try await saveEdit()
        let plan = makePlan()
        await plan.loadVersions()
        library.setMaster(false)
        plan.useExistingEdits()
        XCTAssertEqual(plan.step, .versions)
        await plan.loadVersions()
        XCTAssertEqual(plan.matchingCount, 0)
        XCTAssertEqual(plan.oldCount, 1)
        plan.useExistingEdits()
        XCTAssertEqual(plan.step, .versions)
        XCTAssertFalse(plan.usesEdit(photo.id))
        library.setMaster(true)
        await plan.loadVersions()
        plan.useExistingEdits()
        library.setMaster(false)
        XCTAssertEqual(plan.outdatedReviewIndex, 0)
        plan.review()
        plan.acceptPreview(await EditorPreview.load(photo, masterEnabled: false, storage: library.storage))
        XCTAssertTrue(plan.selectedEdits.isEmpty)
    }

    func testUnreadableRecordRequiresRestartAndMissingEditCannotBeSelected() async throws {
        let photo = try await saveEdit()
        let store = PendingSendStore(storage: library.storage)
        try Data("damaged".utf8).write(to: store.fileURL)
        let plan = makePlan()
        plan.useExistingEdits()
        XCTAssertEqual(plan.step, .unreadable)
        plan.restartAfterReadError()
        XCTAssertEqual(plan.step, .versions)
        await plan.loadVersions()
        let filename = try XCTUnwrap(photo.processedFilename)
        try FileManager.default.removeItem(at: library.storage.processedURL(for: filename))
        plan.useExistingEdits()
        XCTAssertEqual(plan.step, .versions)
        XCTAssertEqual(plan.matchingCount, 0)
        plan.review()
        plan.acceptPreview(await EditorPreview.load(photo, masterEnabled: true, storage: library.storage))
        plan.selectEdit(true, for: photo.id)
        XCTAssertTrue(plan.selectedEdits.isEmpty)
        XCTAssertEqual(plan.results[photo.id], .failed("無法讀取預覽"))
        plan.returnToVersions()
        XCTAssertEqual(plan.step, .destination)
        XCTAssertEqual(makePlan().step, .destination)
    }

    func testDeliveryLocksVersionAndDestinationGuards() async throws {
        let edit = try await saveEdit()
        let plan = makePlan()
        await plan.loadVersions()
        plan.useExistingEdits()
        plan.delivery.select(.iCloudDrive, photos: plan.photos)
        plan.review()
        plan.returnToVersions()
        plan.useOriginals()
        XCTAssertEqual(plan.step, .destination)
        XCTAssertEqual(plan.selectedEdits, [edit.id: edit])
        plan.startSending()
        XCTAssertEqual(plan.step, .sending)
    }

    func testReopeningPendingSendPreservesSavedBytesAndExcludesNewPhotos() throws {
        let record = try createPendingBatch()
        let store = PendingSendStore(storage: library.storage)
        let before = try Data(contentsOf: store.fileURL)
        try library.add(imageDataList: [TestFixtures.makeImageData(width: 48, height: 48)])
        let plan = makePlan()
        plan.useExistingEdits()
        plan.useOriginals()
        XCTAssertEqual(plan.step, .pending)
        plan.continueNearby()
        XCTAssertEqual(plan.destinationSummary, "原相 1 張 · 修圖 0 張")
        XCTAssertEqual(plan.delivery.activeBatchID, record.batchID)
        XCTAssertEqual(plan.delivery.pendingRecord?.items, record.items)
        XCTAssertEqual(try Data(contentsOf: store.fileURL), before)
    }

    private func createPendingBatch() throws -> PendingSendRecord {
        let photo = try XCTUnwrap(library.selectedPhoto)
        let data = try library.storage.loadOriginalData(filename: photo.originalFilename)
        let store = PendingSendStore(storage: library.storage)
        return try store.create(items: [
            PendingSendItem(
                photoID: photo.id,
                variant: .original,
                originalFilename: photo.originalFilename,
                originalSHA256: SyncPayload.sha256Hex(for: data),
                byteCount: data.count
            )
        ])
    }

    func testPendingSendStepGuardsAndDestinationResumeTransitions() throws {
        let record = try createPendingBatch()
        let plan = makePlan()

        XCTAssertEqual(plan.step, .pending)
        XCTAssertEqual(plan.delivery.activeBatchID, record.batchID)

        plan.chooseDestination()
        XCTAssertEqual(plan.step, .pending)
        plan.review()
        XCTAssertEqual(plan.step, .pending)
        plan.startSending()
        XCTAssertEqual(plan.step, .pending)
        plan.useOriginals()
        XCTAssertEqual(plan.step, .pending)
        XCTAssertTrue(plan.originals.isEmpty)
        plan.restartAfterReadError()
        XCTAssertEqual(plan.step, .pending)

        plan.continueNearby()
        XCTAssertEqual(plan.step, .destination)
        XCTAssertNil(plan.delivery.destination)

        XCTAssertGreaterThan(plan.delivery.total, 0)
        XCTAssertNotNil(plan.delivery.pendingRecord)
        plan.review()
        XCTAssertEqual(plan.step, .destination)
        plan.useOriginals()
        XCTAssertTrue(plan.originals.isEmpty)
        XCTAssertEqual(plan.step, .destination)
        plan.returnToPending()
        XCTAssertEqual(plan.step, .pending)
    }

    func testInitWithInjectedPendingRecordAndResumeImmediatelyStartsAtDestination() throws {
        let diskRecord = try createPendingBatch()
        let plan = SendPlan(
            library: library,
            pending: .pending(diskRecord),
            resumeImmediately: true
        )
        XCTAssertEqual(plan.step, .destination)
        XCTAssertEqual(plan.delivery.activeBatchID, diskRecord.batchID)
        XCTAssertNil(plan.delivery.destination)
        XCTAssertGreaterThan(plan.delivery.total, 0)

        let injectedRecord = PendingSendRecord(batchID: UUID(), items: diskRecord.items)
        let injectedPlan = SendPlan(
            library: library,
            pending: .pending(injectedRecord),
            resumeImmediately: true
        )
        XCTAssertEqual(injectedPlan.step, .destination)
        XCTAssertEqual(injectedPlan.delivery.activeBatchID, injectedRecord.batchID)
        XCTAssertNil(injectedPlan.delivery.destination)
    }

    func testUnreadablePendingSendGuardsAndRestartAfterReadError() throws {
        let store = PendingSendStore(storage: library.storage)
        try Data("damaged".utf8).write(to: store.fileURL)

        let plan = makePlan()
        XCTAssertEqual(plan.step, .unreadable)

        plan.chooseDestination()
        XCTAssertEqual(plan.step, .unreadable)
        plan.review()
        XCTAssertEqual(plan.step, .unreadable)
        plan.startSending()
        XCTAssertEqual(plan.step, .unreadable)
        plan.useOriginals()
        XCTAssertEqual(plan.step, .unreadable)
        XCTAssertTrue(plan.originals.isEmpty)
        plan.continueNearby()
        XCTAssertEqual(plan.step, .unreadable)
        plan.returnToPending()
        XCTAssertEqual(plan.step, .unreadable)

        plan.restartAfterReadError()
        XCTAssertEqual(plan.step, .destination)

        library.setMaster(false)
        try Data("damaged".utf8).write(to: store.fileURL)
        let masterOffPlan = makePlan()
        XCTAssertEqual(masterOffPlan.step, .unreadable)
        masterOffPlan.restartAfterReadError()
        XCTAssertEqual(masterOffPlan.step, .destination)
    }

    func testAllConfirmedPendingSendClearsOnLoadAndBlocksResumeWhenInjected() throws {
        let record = try createPendingBatch()
        let item = try XCTUnwrap(record.items.first)
        let store = PendingSendStore(storage: library.storage)
        let confirmedRecord = try store.markConfirmed(photoID: item.photoID, sha256: item.originalSHA256)
        XCTAssertTrue(confirmedRecord.isAllConfirmed)

        XCTAssertEqual(SendPlan.loadPending(from: store), .none)
        XCTAssertEqual(store.load(), .none)

        let plan = SendPlan(
            library: library,
            pending: .pending(confirmedRecord),
            resumeImmediately: true
        )
        XCTAssertEqual(plan.step, .pending)
        XCTAssertEqual(plan.delivery.activeBatchID, confirmedRecord.batchID)
        XCTAssertEqual(plan.delivery.total, 1)
        XCTAssertEqual(plan.delivery.confirmed, 1)
        XCTAssertTrue(plan.existingEdits.isEmpty)

        plan.continueNearby()
        XCTAssertEqual(plan.step, .pending)
        plan.useOriginals()
        XCTAssertEqual(plan.step, .pending)
        plan.chooseDestination()
        XCTAssertEqual(plan.step, .pending)
        plan.review()
        XCTAssertEqual(plan.step, .pending)
        plan.startSending()
        XCTAssertEqual(plan.step, .pending)
        XCTAssertNil(plan.delivery.destination)
    }

    func testResultStepResumeAndRetryGuards() throws {
        let record = try createPendingBatch()
        let pendingPlan = makePlan()
        pendingPlan.continueNearby()
        XCTAssertEqual(pendingPlan.step, .destination)
        pendingPlan.delivery.selectDestination(.nearbyPeer(SyncPeer(id: "p1", displayName: "iPad")))
        XCTAssertNotNil(pendingPlan.delivery.destination)
        pendingPlan.startSending()
        XCTAssertEqual(pendingPlan.step, .sending)
        pendingPlan.showResult()
        XCTAssertEqual(pendingPlan.step, .result)

        pendingPlan.review()
        XCTAssertEqual(pendingPlan.step, .result)
        pendingPlan.useOriginals()
        XCTAssertEqual(pendingPlan.step, .result)
        XCTAssertTrue(pendingPlan.originals.isEmpty)

        pendingPlan.continueNearby()
        XCTAssertEqual(pendingPlan.step, .destination)
        XCTAssertNil(pendingPlan.delivery.destination)
        XCTAssertEqual(pendingPlan.delivery.activeBatchID, record.batchID)

        let store = PendingSendStore(storage: library.storage)
        try store.clear()
        library.setMaster(false)
        let cloudPlan = makePlan()
        XCTAssertEqual(cloudPlan.step, .destination)
        cloudPlan.delivery.select(.iCloudDrive, photos: cloudPlan.photos)
        cloudPlan.startSending()
        XCTAssertEqual(cloudPlan.step, .sending)
        cloudPlan.showResult()
        XCTAssertEqual(cloudPlan.step, .result)

        cloudPlan.continueNearby()
        XCTAssertEqual(cloudPlan.step, .result)
        cloudPlan.chooseDestination()
        XCTAssertEqual(cloudPlan.step, .destination)
        cloudPlan.startSending()
        cloudPlan.showResult()
        XCTAssertEqual(cloudPlan.step, .result)
        cloudPlan.startSending()
        XCTAssertEqual(cloudPlan.step, .sending)
    }

    func testStaleComparisonIncludesRedoGuidanceAndVersionStatusWithoutAIOrPendingChanges() async throws {
        let differentEdit = TestFixtures.makeImageData(width: 80, height: 60, color: .yellow)
        let photo = library.photos[0]
        let original = try library.storage.loadOriginalData(filename: photo.originalFilename)
        let merged = "\(EnhancementCoordinator.sha256Hex(for: original))|q=1,e=1,p=0|old|old"
        let legacyFingerprint = EnhancementCoordinator.sha256Hex(for: Data(merged.utf8))
        let filename = try library.storage.saveProcessed(
            data: differentEdit, photoID: photo.id, fingerprint: legacyFingerprint, fileExtension: "jpg"
        )
        let legacyPhoto = try await attachLegacyLocalEdit(
            at: 0,
            processedFilename: filename,
            fingerprint: legacyFingerprint
        )

        let plan = makePlan()
        await plan.loadVersions()
        plan.review()
        let stale = await EditorPreview.load(legacyPhoto, masterEnabled: true, storage: library.storage)
        plan.acceptPreview(stale)

        XCTAssertEqual(plan.results[legacyPhoto.id], .stale)
        XCTAssertFalse(plan.usesEdit(legacyPhoto.id))
        XCTAssertNil(stale.changeNotice)
        XCTAssertEqual(ComparisonView.selectionTitle(for: plan, photoID: legacyPhoto.id), "目前用：原相")

        let unselectedMessage = ComparisonView.staleMessage(selected: false, preview: stale)
        XCTAssertTrue(unselectedMessage.contains("舊修圖，未套用"))
        XCTAssertTrue(unselectedMessage.contains("只有選「用舊修圖」才會傳送"))
        XCTAssertTrue(unselectedMessage.contains(stale.redo))
        XCTAssertEqual(stale.redo, "要用目前設定重修，請在「相片」按「開始修姿」。")
        XCTAssertFalse(stale.redo.contains("傳送"))

        let localMessage = ComparisonView.Local.staleMessage(for: stale)
        XCTAssertTrue(localMessage.contains("舊修圖，未套用"))
        XCTAssertTrue(localMessage.contains("修圖與目前設定不符"))
        XCTAssertTrue(localMessage.contains(stale.redo))

        plan.selectEdit(true, for: legacyPhoto.id)
        XCTAssertTrue(plan.usesEdit(legacyPhoto.id))
        XCTAssertEqual(ComparisonView.selectionTitle(for: plan, photoID: legacyPhoto.id), "目前用：舊修圖（已明確選用）")
        let selectedMessage = ComparisonView.staleMessage(selected: true, preview: stale)
        XCTAssertTrue(selectedMessage.contains("舊修圖與目前設定不符"))
        XCTAssertTrue(selectedMessage.contains("已明確選用"))
        XCTAssertFalse(selectedMessage.contains("未套用"))
        XCTAssertTrue(selectedMessage.contains(stale.redo))

        for size in [CGSize(width: 320, height: 568), CGSize(width: 768, height: 1024)] {
            let sendHost = UIHostingController(rootView: ComparisonView(plan: plan).environment(library))
            sendHost.view.frame = CGRect(origin: .zero, size: size)
            sendHost.view.layoutIfNeeded()
            let localHost = UIHostingController(rootView: ComparisonView.Local(photo: legacyPhoto).environment(library))
            localHost.view.frame = CGRect(origin: .zero, size: size)
            localHost.view.layoutIfNeeded()
        }

        library.setMaster(false)
        let masterOff = await EditorPreview.load(library.photos[0], masterEnabled: false, storage: library.storage)
        let enablePose = "請在「相片」為這張相片開啟「自然修姿」，再按「開始修姿」。"
        XCTAssertEqual(masterOff.redo, enablePose)
        XCTAssertTrue(ComparisonView.staleMessage(selected: false, preview: masterOff)
            .contains(enablePose))
        XCTAssertTrue(ComparisonView.Local.staleMessage(for: masterOff)
            .contains(enablePose))

        library.setMaster(true)
        for kind in EnhancementOptionKind.allCases {
            library.setOption(photo: legacyPhoto.id, option: kind, value: false)
        }
        let noEffect = await EditorPreview.load(library.photos[0], masterEnabled: true, storage: library.storage)
        XCTAssertEqual(noEffect.redo, enablePose)
        XCTAssertTrue(ComparisonView.staleMessage(selected: false, preview: noEffect)
            .contains(enablePose))
        XCTAssertTrue(ComparisonView.Local.staleMessage(for: noEffect).contains(enablePose))

        _ = try createPendingBatch()
        let store = PendingSendStore(storage: library.storage)
        let pendingBytes = try Data(contentsOf: store.fileURL)
        let afterPending = await EditorPreview.load(library.photos[0], masterEnabled: true, storage: library.storage)
        XCTAssertTrue(ComparisonView.staleMessage(selected: false, preview: afterPending).contains(afterPending.redo))
        XCTAssertEqual(try Data(contentsOf: store.fileURL), pendingBytes)
    }

    func testSendPlanSeparatesProtectedAndReceivedFromLegacyNilAndMismatchedSignature() async throws {
        try library.add(imageDataList: [
            TestFixtures.makeImageData(width: 64, height: 36, color: .systemTeal),
            TestFixtures.makeImageData(width: 64, height: 36, color: .systemPink),
            TestFixtures.makeImageData(width: 64, height: 36, color: .systemPurple),
            TestFixtures.makeImageData(width: 64, height: 36, color: .systemIndigo)
        ])

        // p0: .protectedPose v4 簽名相符
        let p0 = try await saveEdit(at: 0, legacy: false)

        // p1: .received（即使本機關閉 pose，masterEnabled=true 時仍視為符合預設）
        let p1ID = library.photos[1].id
        let p1Edited = TestFixtures.makeImageData(width: 80, height: 60, color: .systemGreen)
        let p1Proc = try library.storage.saveProcessed(data: p1Edited, photoID: p1ID, fingerprint: "sync-sha-1", fileExtension: "jpg")
        library.attachProcessedResult(photoID: p1ID, processedFilename: p1Proc, fingerprint: "sync-sha-1")
        library.setOption(photo: p1ID, option: .pose, value: false)
        let p1 = library.photos[1]

        // p2: 舊版未標記來源的相片，重載後由 LibraryStore 分類為 .legacyLocal（即使指紋與目前設定一致仍屬 stale）
        let p2Orig = try library.storage.loadOriginalData(filename: library.photos[2].originalFilename)
        let p2FP = EnhancementCoordinator.makePoseFingerprint(originalData: p2Orig, intent: .posture)
        let p2Proc = try library.storage.saveProcessed(data: p1Edited, photoID: library.photos[2].id, fingerprint: p2FP, fileExtension: "jpg")
        _ = try await attachLegacyLocalEdit(at: 2, processedFilename: p2Proc, fingerprint: p2FP, origin: nil)
        await library.waitForLegacyClassification()
        let p2 = library.photos[2]
        XCTAssertEqual(p2.processedOrigin, .legacyLocal)

        // p3: .protectedPose v4 但簽名不符目前檔位（儲存時為 redesign，目前為 posture）
        let p3ID = library.photos[3].id
        let p3Proc = try library.storage.saveProcessed(data: p1Edited, photoID: p3ID, fingerprint: "fp-redesign", fileExtension: "jpg")
        library.attachProtectedPoseResult(
            photoID: p3ID,
            processedFilename: p3Proc,
            fingerprint: "fp-redesign",
            signature: ProtectedPoseSignature.make(intent: .redesign)
        )
        let p3 = library.photos[3]

        // p4: 舊版 v3 .protectedPose 簽名 -> 不預設採用（stale），仍可於比較頁明確選用
        let p4ID = library.photos[4].id
        let p4Proc = try library.storage.saveProcessed(data: p1Edited, photoID: p4ID, fingerprint: "fp-v3", fileExtension: "jpg")
        library.attachProtectedPoseResult(
            photoID: p4ID,
            processedFilename: p4Proc,
            fingerprint: "fp-v3",
            signature: ProtectedPoseSignature.make(styles: [.posture])
        )
        let p4 = library.photos[4]

        let plan = makePlan()
        await plan.loadVersions()
        XCTAssertTrue(plan.versionsReady)
        XCTAssertEqual(plan.matchingCount, 2)
        XCTAssertEqual(plan.oldCount, 3)
        XCTAssertEqual(plan.results[p0.id], .reusedCached)
        XCTAssertEqual(plan.results[p1.id], .reusedCached)
        XCTAssertEqual(plan.results[p2.id], .stale)
        XCTAssertEqual(plan.results[p3.id], .stale)
        XCTAssertEqual(plan.results[p4.id], .stale)

        plan.useExistingEdits()
        XCTAssertEqual(plan.step, .destination)
        XCTAssertEqual(Set(plan.selectedEdits.keys), [p0.id, p1.id])

        // 進入比較頁可明確選用 nil origin、簽名不符及舊 v3 簽名版本
        plan.returnToVersions()
        await plan.loadVersions()
        plan.review()
        XCTAssertEqual(plan.resultTitle(for: p2.id), "原相")
        XCTAssertEqual(plan.resultTitle(for: p3.id), "原相")
        XCTAssertEqual(plan.resultTitle(for: p4.id), "原相")
        plan.selectEdit(true, for: p2.id)
        plan.selectEdit(true, for: p3.id)
        plan.selectEdit(true, for: p4.id)
        XCTAssertEqual(plan.resultTitle(for: p2.id), "舊修圖（已明確選用）")
        XCTAssertEqual(plan.resultTitle(for: p3.id), "舊修圖（已明確選用）")
        XCTAssertEqual(plan.resultTitle(for: p4.id), "舊修圖（已明確選用）")
        XCTAssertEqual(Set(plan.selectedEdits.keys), [p0.id, p1.id, p2.id, p3.id, p4.id])
        XCTAssertFalse(plan.usingExistingEdits)

        // 關閉 AI 總掣後，所有版本皆顯示為舊修圖；明確選用後仍可傳送且標記 usingExistingEdits
        library.setMaster(false)
        let pausedPlan = makePlan()
        await pausedPlan.loadVersions()
        XCTAssertEqual(pausedPlan.matchingCount, 0)
        XCTAssertEqual(pausedPlan.oldCount, 5)
        pausedPlan.review()
        pausedPlan.selectEdit(true, for: p1.id)
        pausedPlan.selectEdit(true, for: p2.id)
        pausedPlan.selectEdit(true, for: p4.id)
        XCTAssertTrue(pausedPlan.usingExistingEdits)
        XCTAssertEqual(Set(pausedPlan.selectedEdits.keys), [p1.id, p2.id, p4.id])
    }

    func testSendPlanIgnoresUnselectedAndDiscardedPoseCandidatesAcrossVersionsAndReview() async throws {
        let candidateStore = PoseCandidateStore(baseDirectory: library.storage.baseDirectory)
        let candidateBytes = TestFixtures.makeImageData(width: 140, height: 105, color: .systemRed, format: .png)

        let p0 = library.photos[0]
        let orig0 = try library.storage.loadOriginalData(filename: p0.originalFilename)
        let run0 = UUID()
        _ = try candidateStore.saveCandidate(
            runID: run0,
            candidateID: UUID(),
            proposalIndex: 0,
            photoID: p0.id,
            intent: .posture,
            originalFilename: p0.originalFilename,
            originalDigest: EnhancementCoordinator.sha256Hex(for: orig0),
            masterEnabled: true,
            options: p0.options,
            route: .direct,
            pngData: candidateBytes
        )

        // 僅有未選暫存候選時：SendPlan 應直接前往選擇目的地且修圖張數為 0
        let uneditedPlan = makePlan()
        XCTAssertEqual(uneditedPlan.step, .destination)
        XCTAssertTrue(uneditedPlan.existingEdits.isEmpty)
        XCTAssertEqual(uneditedPlan.destinationSummary, "原相 1 張 · 修圖 0 張")

        // 加入第 2 張（已採用 .arrange v4 修圖 + 另有未選暫存候選）、第 3 張（未修圖 + 已放棄候選）、第 4 張（舊 v3 簽名 + 未選暫存候選）
        let origExtra = TestFixtures.makeImageData(width: 64, height: 36, color: .systemTeal, format: .png)
        let added = try library.add(imageDataList: [origExtra, origExtra, origExtra])
        let p1 = added[0]
        let p2 = added[1]
        let p3 = added[2]

        library.setPoseIntent(photo: p1.id, enabled: true, intent: .arrange)
        let adoptedBytes = TestFixtures.makeImageData(width: 96, height: 72, color: .systemYellow, format: .png)
        let fp1 = EnhancementCoordinator.makePoseFingerprint(originalData: origExtra, intent: .arrange)
        let proc1Name = try library.storage.saveProcessed(data: adoptedBytes, photoID: p1.id, fingerprint: fp1, fileExtension: "png")
        library.attachProtectedPoseResult(
            photoID: p1.id,
            processedFilename: proc1Name,
            fingerprint: fp1,
            signature: ProtectedPoseSignature.make(intent: .arrange)
        )
        _ = try candidateStore.saveCandidate(
            runID: UUID(),
            candidateID: UUID(),
            proposalIndex: 0,
            photoID: p1.id,
            intent: .arrange,
            originalFilename: p1.originalFilename,
            originalDigest: EnhancementCoordinator.sha256Hex(for: origExtra),
            masterEnabled: true,
            options: library.photos[1].options,
            route: .direct,
            pngData: candidateBytes
        )

        let discardedRun2 = UUID()
        _ = try candidateStore.saveCandidate(
            runID: discardedRun2,
            candidateID: UUID(),
            proposalIndex: 0,
            photoID: p2.id,
            intent: .posture,
            originalFilename: p2.originalFilename,
            originalDigest: EnhancementCoordinator.sha256Hex(for: origExtra),
            masterEnabled: true,
            options: p2.options,
            route: .direct,
            pngData: candidateBytes
        )
        candidateStore.discard(runID: discardedRun2)

        let legacyBytes = TestFixtures.makeImageData(width: 80, height: 60, color: .systemPurple, format: .png)
        let proc3Name = try library.storage.saveProcessed(data: legacyBytes, photoID: p3.id, fingerprint: "fp-v3-legacy", fileExtension: "png")
        library.attachProtectedPoseResult(
            photoID: p3.id,
            processedFilename: proc3Name,
            fingerprint: "fp-v3-legacy",
            signature: ProtectedPoseSignature.make(styles: [.arrange])
        )
        _ = try candidateStore.saveCandidate(
            runID: UUID(),
            candidateID: UUID(),
            proposalIndex: 0,
            photoID: p3.id,
            intent: .posture,
            originalFilename: p3.originalFilename,
            originalDigest: EnhancementCoordinator.sha256Hex(for: origExtra),
            masterEnabled: true,
            options: p3.options,
            route: .direct,
            pngData: candidateBytes
        )

        let plan = makePlan()
        XCTAssertEqual(plan.step, .versions)
        await plan.loadVersions()
        XCTAssertEqual(plan.matchingCount, 1)
        XCTAssertEqual(plan.oldCount, 1)
        XCTAssertEqual(plan.reviewPhotos.map(\.id), [p1.id, p3.id])

        plan.review()
        let p1Preview = await EditorPreview.load(library.photos[1], masterEnabled: true, storage: library.storage)
        XCTAssertEqual(p1Preview.processed?.width, 96)
        plan.acceptPreview(p1Preview)
        XCTAssertTrue(plan.usesEdit(p1.id))
        XCTAssertFalse(plan.usesEdit(p3.id))

        let p3Preview = await EditorPreview.load(library.photos[3], masterEnabled: true, storage: library.storage)
        XCTAssertEqual(p3Preview.result, .stale)
        plan.acceptPreview(p3Preview)
        XCTAssertFalse(plan.usesEdit(p3.id))
        XCTAssertEqual(plan.resultTitle(for: p3.id), "原相")

        plan.selectEdit(true, for: p3.id)
        XCTAssertEqual(plan.resultTitle(for: p3.id), "舊修圖（已明確選用）")
        XCTAssertEqual(plan.selectedEdits[p1.id]?.processedFilename, proc1Name)
        XCTAssertEqual(plan.selectedEdits[p3.id]?.processedFilename, proc3Name)
    }
}
