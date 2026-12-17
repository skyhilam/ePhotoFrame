import XCTest
@testable import ePhotoFrame

@MainActor
final class DeliveryTests: XCTestCase {
    private var library: LibraryStore!
    private var cloud: FakeSyncTransport!
    private var session: FrameSync!
    private var delivery: Delivery!
    private var probe: SendIsolationProbe!

    override func setUp() async throws {
        library = try makeTestLibrary()
        try library.add(imageDataList: [
            TestFixtures.makeImageData(width: 64, height: 48, color: .red),
            TestFixtures.makeImageData(width: 64, height: 48, color: .green),
            TestFixtures.makeImageData(width: 64, height: 48, color: .blue)
        ])
        cloud = FakeSyncTransport(kind: .iCloudDrive)
        session = FrameSync(
            library: library, player: SlideshowController(clock: MockSlideshowClock()),
            adapter: LoopbackNearbyNetwork().senderEndpoint, cloud: cloud
        )
        delivery = Delivery()
        probe = SendIsolationProbe(library: library)
    }

    override func tearDown() async throws {
        await probe?.assertIdle()
    }

    private func originalPlan() -> SendPlan {
        let plan = TestFixtures.localPlan(for: library)
        plan.useOriginals()
        delivery.select(.iCloudDrive, photos: plan.photos)
        return plan
    }

    private func installMatchingEdits() throws {
        let edited = TestFixtures.makeImageData(width: 64, height: 48, color: .yellow)
        let signature = ProtectedPoseSignature.make(intent: .posture)
        for photo in library.photos {
            let data = try library.storage.loadOriginalData(filename: photo.originalFilename)
            let fingerprint = EnhancementCoordinator.makePoseFingerprint(
                originalData: data, intent: .posture
            )
            let name = try library.storage.saveProcessed(
                data: edited, photoID: photo.id, fingerprint: fingerprint, fileExtension: "jpg"
            )
            library.attachProtectedPoseResult(
                photoID: photo.id, processedFilename: name, fingerprint: fingerprint, signature: signature
            )
        }
    }

    private func reviewedPlan() async throws -> SendPlan {
        try installMatchingEdits()
        let plan = TestFixtures.localPlan(for: library)
        await plan.loadVersions()
        plan.review()
        XCTAssertEqual(plan.step, .review)
        XCTAssertEqual(plan.reviewPhotos, library.photos)
        delivery.select(.iCloudDrive, photos: plan.photos)
        return plan
    }

    private func savedBatch() throws -> PendingSendRecord {
        let items = try library.photos.enumerated().map { index, photo in
            let original = try library.storage.loadOriginalData(filename: photo.originalFilename)
            let edited = TestFixtures.makeImageData(width: 80, height: 60, color: .yellow)
            let filename = try library.storage.saveProcessed(
                data: edited, photoID: photo.id, fingerprint: "earlier", fileExtension: "jpg"
            )
            library.attachProcessedResult(photoID: photo.id, processedFilename: filename, fingerprint: "earlier")
            return PendingSendItem(
                photoID: photo.id, variant: index == 2 ? .processed : .original,
                originalFilename: photo.originalFilename, originalSHA256: SyncPayload.sha256Hex(for: original),
                processedFilename: filename, processedSHA256: SyncPayload.sha256Hex(for: edited),
                processedFingerprint: "earlier", byteCount: index == 2 ? edited.count : original.count,
                confirmed: index == 1
            )
        }
        return try session.pendingSendStore.create(items: items)
    }

    func testPendingCardAndEditorResumeRequireNewDestinationAndProtectBatch() async throws {
        let saved = try savedBatch()
        library.setMaster(false)
        let plan = TestFixtures.localPlan(for: library)
        XCTAssertEqual(plan.step, .pending)
        plan.useExistingEdits()
        plan.useOriginals()
        plan.startSending()
        XCTAssertEqual(plan.step, .pending)
        XCTAssertTrue(plan.existingEdits.isEmpty)
        plan.continueNearby()
        XCTAssertEqual(plan.step, .destination)
        XCTAssertNil(plan.delivery.destination)
        XCTAssertEqual(plan.delivery.confirmed, 1)
        XCTAssertEqual(plan.destinationSummary, "原相 1 張 · 修圖 1 張")
        XCTAssertEqual(plan.delivery.remaining, [saved.items[0].id, saved.items[2].id])
        XCTAssertEqual(plan.delivery.pendingRecord?.unconfirmedItems.map(\.variant), [.original, .processed])
        plan.delivery.selectDestination(.iCloudDrive)
        XCTAssertNil(plan.delivery.destination)
        plan.returnToPending()
        XCTAssertEqual(plan.step, .pending)
        delivery.select(.iCloudDrive, photos: library.photos)
        await delivery.send(plan: plan, session: session)
        XCTAssertTrue(cloud.sentBatches.isEmpty)

        let direct = TestFixtures.localPlan(for: library, resumeImmediately: true)
        XCTAssertEqual(direct.step, .destination)
        XCTAssertNil(direct.delivery.destination)
        XCTAssertEqual(direct.delivery.activeBatchID, saved.batchID)
        let before = library.photos
        direct.delivery.abandon(session: session)
        XCTAssertEqual(session.loadPendingSend(), .none)
        XCTAssertEqual(library.photos, before)
        for photo in before {
            XCTAssertTrue(library.storage.processedFileExists(filename: try XCTUnwrap(photo.processedFilename)))
            XCTAssertNoThrow(try library.storage.loadOriginalData(filename: photo.originalFilename))
        }
    }

    func testExistingEditsWithMasterOffAllowMixedVersionsWithoutKeyOrRequests() async throws {
        MockURLProtocol.reset()
        defer { MockURLProtocol.reset() }
        let saved = try savedBatch()
        try session.pendingSendStore.clear()
        library.setMaster(false)
        let missing = try XCTUnwrap(library.photos[0].processedFilename)
        try FileManager.default.removeItem(at: library.storage.processedURL(for: missing))
        let plan = TestFixtures.localPlan(for: library)
        XCTAssertEqual(plan.step, .versions)
        await plan.loadVersions()
        XCTAssertEqual(plan.matchingCount, 0)
        plan.review()
        XCTAssertEqual(plan.step, .review)
        XCTAssertEqual(plan.reviewPhotos.map(\.id), Array(library.photos.dropFirst()).map(\.id))
        for photo in plan.reviewPhotos {
            let preview = await EditorPreview.load(photo, masterEnabled: false, storage: library.storage)
            plan.acceptPreview(preview)
            XCTAssertFalse(plan.usesEdit(photo.id))
            plan.selectEdit(photo.id == saved.items[2].id, for: photo.id)
        }
        XCTAssertEqual(Set(plan.selectedEdits.keys), [saved.items[2].id])
        plan.chooseDestination()
        delivery.select(.iCloudDrive, photos: plan.photos)
        await delivery.send(plan: plan, session: session)
        XCTAssertTrue(delivery.fullyConfirmed)
        XCTAssertEqual(cloud.sentBatches.flatMap(\.payload.items).filter { $0.variant == .processed }.map(\.photoID),
                       plan.photos.filter { plan.selectedEdits[$0.id] != nil }.map(\.id))
        XCTAssertEqual(cloud.sentBatches.flatMap(\.payload.items).map(\.variant), [.original, .original, .processed])
        XCTAssertTrue(MockURLProtocol.requests().isEmpty)
        XCTAssertFalse(library.aiSettings.masterEnabled)
    }

    func testOriginalSendAndRetryNeverContactGeminiWithNoKeyAndBrokenRoute() async throws {
        for enabled in [true, false] {
            library.setMaster(enabled)
            let plan = SendPlan(library: library)
            XCTAssertEqual(plan.step, .destination)
            XCTAssertEqual(plan.destinationSummary, "原相 3 張 · 修圖 0 張")
            let delivery = plan.delivery
            delivery.select(.iCloudDrive, photos: plan.destinationPhotos)
            cloud.sendHandler = { _, _ in .unavailable(reason: "離線") }
            plan.startSending()
            XCTAssertEqual(plan.step, .sending)
            await delivery.send(plan: plan, session: session)
            plan.showResult()
            XCTAssertNotNil(delivery.error)
            XCTAssertEqual(plan.step, .result)
            cloud.sendHandler = nil
            plan.startSending()
            XCTAssertEqual(plan.step, .sending)
            await delivery.send(plan: plan, session: session)
            plan.showResult()
            XCTAssertTrue(delivery.fullyConfirmed)
            XCTAssertEqual(plan.step, .result)
            XCTAssertEqual(cloud.sentBatches.last?.payload.items.map(\.variant), [.original, .original, .original])
        }
    }

    func testAllOriginalsBypassLocalReviewEvenWithMatchingEdits() async throws {
        try installMatchingEdits()
        let plan = SendPlan(library: library)
        XCTAssertEqual(plan.step, .versions)
        plan.useOriginals()
        await plan.loadVersions()
        XCTAssertEqual(plan.step, .destination)
        XCTAssertTrue(plan.results.isEmpty)
        XCTAssertEqual(plan.destinationSummary, "原相 3 張 · 修圖 0 張")
        plan.delivery.select(.iCloudDrive, photos: plan.destinationPhotos)
        plan.startSending()
        await plan.delivery.send(plan: plan, session: session)
        XCTAssertTrue(plan.delivery.fullyConfirmed)
        XCTAssertEqual(cloud.sentBatches.flatMap(\.payload.items).map(\.variant), [.original, .original, .original])
        XCTAssertEqual(library.photos, plan.photos)
    }

    func testQuickChoiceOnlySendsMatchingVersionsAndMissingEditNeverFallsBack() async throws {
        try installMatchingEdits()
        let old = library.photos[1]
        library.setOption(photo: old.id, option: .pose, value: false)
        let plan = SendPlan(library: library)
        await plan.loadVersions()
        XCTAssertEqual(plan.matchingCount, 2)
        plan.useExistingEdits()
        XCTAssertEqual(plan.step, .destination)
        XCTAssertEqual(plan.destinationSummary, "原相 1 張 · 修圖 2 張")
        plan.delivery.select(.iCloudDrive, photos: plan.destinationPhotos)
        await plan.delivery.send(plan: plan, session: session)
        XCTAssertTrue(plan.delivery.fullyConfirmed)
        XCTAssertEqual(cloud.sentBatches.flatMap(\.payload.items).map(\.variant), [.processed, .original, .processed])

        let missing = SendPlan(library: library)
        await missing.loadVersions()
        missing.useExistingEdits()
        let name = try XCTUnwrap(library.photos[0].processedFilename)
        try FileManager.default.removeItem(at: library.storage.processedURL(for: name))
        missing.delivery.select(.iCloudDrive, photos: missing.destinationPhotos)
        await missing.delivery.send(plan: missing, session: session)
        XCTAssertNotNil(missing.delivery.error)
        XCTAssertEqual(missing.delivery.confirmed, 0)
        XCTAssertEqual(cloud.sentBatches.count, 3)
    }

    func testFinalAckLeftOnDiskIsCleanedUpWithoutOfferingZeroPhotos() throws {
        let saved = try savedBatch()
        for item in saved.unconfirmedItems {
            try session.pendingSendStore.markConfirmed(photoID: item.id, sha256: try XCTUnwrap(item.selectedSHA256))
        }
        let plan = TestFixtures.localPlan(for: library)
        XCTAssertEqual(session.loadPendingSend(), .none)
        XCTAssertNil(plan.delivery.pendingRecord)
        XCTAssertEqual(plan.step, .versions)
    }

    func testRestoredEditIsVerifiedAndStaleSheetCannotAbandonAnotherBatch() async throws {
        let saved = try savedBatch()
        let edit = saved.items[2]
        let url = library.storage.processedURL(for: try XCTUnwrap(edit.processedFilename))
        let data = try Data(contentsOf: url)
        try Data("changed".utf8).write(to: url)
        delivery.resume(saved, session: session)
        await delivery.validatePendingItems(session: session)
        XCTAssertEqual(delivery.validRemaining, [saved.items[0].id])
        try data.write(to: url)
        await delivery.validatePendingItems(session: session)
        XCTAssertEqual(delivery.validRemaining, [saved.items[0].id, edit.id])
        XCTAssertEqual(delivery.pendingRecord?.items, saved.items)

        try session.pendingSendStore.clear()
        let next = try session.pendingSendStore.create(items: saved.items)
        delivery.abandon(session: session)
        XCTAssertNotNil(delivery.error)
        guard case .pending(let record) = session.loadPendingSend() else { return XCTFail("Missing batch") }
        XCTAssertEqual(record.batchID, next.batchID)
    }

    func testPartialICloudFailureRetriesWholeUnpublishedBatch() async {
        XCTAssertFalse(delivery.fullyConfirmed)
        let plan = originalPlan()
        let ids = plan.photos.map(\.id)
        cloud.sendHandler = { batch, _ in
            guard let last = batch.payload.items.last else { return .unavailable(reason: "沒有相片") }
            let failure = SyncFailedItem(photoID: last.photoID, filename: last.filename, reason: "離線")
            return .failed(reason: "未發布", failures: [failure], succeededPhotoIDs: Array(ids.prefix(2)))
        }
        await delivery.send(plan: plan, session: session)
        XCTAssertEqual(delivery.error, "未發布")
        XCTAssertEqual(delivery.confirmed, 0)
        XCTAssertEqual(delivery.remaining, ids)
        XCTAssertFalse(delivery.fullyConfirmed)

        cloud.sendHandler = nil
        await delivery.send(plan: plan, session: session)
        XCTAssertEqual(cloud.sentBatches.map { $0.payload.items.map(\.photoID) }, [ids, ids])
        XCTAssertNil(delivery.error)
        XCTAssertEqual(delivery.confirmed, 3)
        XCTAssertTrue(delivery.remaining.isEmpty)
        XCTAssertTrue(delivery.fullyConfirmed)
    }

    func testQueuedIsNotConfirmationEvenAfterUncorrelatedUploadEvent() async {
        let plan = originalPlan()
        cloud.sendHandler = { batch, _ in .queued(totalCount: batch.payload.items.count, reason: "等候網絡") }
        await delivery.send(plan: plan, session: session)
        XCTAssertNil(delivery.error)
        XCTAssertTrue(delivery.remaining.isEmpty)
        XCTAssertEqual(delivery.queued, 3)
        XCTAssertEqual(delivery.confirmed, 0)
        XCTAssertFalse(delivery.fullyConfirmed)
        cloud.emitEvent(.iCloudUploadConfirmed(photoCount: 3, uploadedAt: Date()))
        XCTAssertFalse(delivery.fullyConfirmed)
        XCTAssertEqual(delivery.queued, 3)
    }

    func testWrongCountOrChannelCannotConfirmICloudDelivery() async {
        let plan = originalPlan()
        let outcomes: [SyncTransportSendOutcome] = [
            .uploadedToICloud(photoCount: 2, uploadedAt: Date()),
            .confirmedByPeer(peerName: "iPad", photoCount: 3, confirmedAt: Date()),
            .unavailable(reason: "無法連線")
        ]
        for outcome in outcomes {
            cloud.sendHandler = { _, _ in outcome }
            await delivery.send(plan: plan, session: session)
            XCTAssertNotNil(delivery.error)
            XCTAssertFalse(delivery.fullyConfirmed)
            XCTAssertEqual(delivery.remaining, plan.photos.map(\.id))
            XCTAssertEqual(delivery.confirmed, 0)
        }
    }

    func testReviewChoicesSendOnlySelectedVersionsInOrderWithoutChangingSettings() async throws {
        let plan = try await reviewedPlan()
        plan.selectEdit(false, for: plan.photos[1].id)
        plan.chooseDestination()
        await delivery.send(plan: plan, session: session)
        let items = cloud.sentBatches.flatMap(\.payload.items)
        XCTAssertEqual(items.map(\.photoID), plan.photos.map(\.id))
        XCTAssertEqual(items.map(\.variant), [.processed, .original, .processed])
        XCTAssertEqual(items.map(\.version), [2, 1, 2])
        XCTAssertEqual(library.photos, plan.photos)
        XCTAssertTrue(delivery.fullyConfirmed)
    }

    func testReselectDestinationCountsOnlyRemainingMixedVersions() async throws {
        let plan = try await reviewedPlan()
        plan.selectEdit(false, for: plan.photos[1].id)
        plan.chooseDestination()
        let transfer = plan.delivery
        transfer.select(.iCloudDrive, photos: plan.destinationPhotos)
        cloud.sendHandler = { batch, _ in
            if batch.payload.items.first?.variant == .original { return .unavailable(reason: "離線") }
            return .uploadedToICloud(photoCount: batch.payload.items.count, uploadedAt: Date())
        }
        plan.startSending()
        await transfer.send(plan: plan, session: session)
        plan.showResult()
        XCTAssertEqual(transfer.confirmed, 1)
        plan.chooseDestination()
        XCTAssertEqual(plan.destinationSummary, "原相 1 張 · 修圖 1 張")
        XCTAssertEqual(plan.destinationPhotos, Array(plan.photos.dropFirst()))
        cloud.sendHandler = nil
        transfer.select(.iCloudDrive, photos: plan.destinationPhotos)
        plan.startSending()
        await transfer.send(plan: plan, session: session)
        XCTAssertTrue(transfer.fullyConfirmed)
        XCTAssertEqual(cloud.sentBatches.suffix(2).flatMap(\.payload.items).map(\.variant), [.original, .processed])
    }

    func testMasterOffOrReplacedEditAfterReviewStopsDelivery() async throws {
        let plan = try await reviewedPlan()
        plan.chooseDestination()
        library.setMaster(false)
        await delivery.send(plan: plan, session: session)
        XCTAssertNotNil(delivery.error)
        XCTAssertTrue(cloud.sentBatches.isEmpty)
        XCTAssertFalse(delivery.fullyConfirmed)

        library.setMaster(true)
        let first = plan.photos[0]
        library.attachProcessedResult(
            photoID: first.id, processedFilename: try XCTUnwrap(first.processedFilename), fingerprint: "changed"
        )
        await delivery.send(plan: plan, session: session)
        XCTAssertNotNil(delivery.error)
        XCTAssertTrue(cloud.sentBatches.isEmpty)
        XCTAssertEqual(delivery.remaining, plan.photos.map(\.id))
        XCTAssertFalse(delivery.fullyConfirmed)
    }

    func testDeliverySendRejectsReentrantCallWhileSending() async throws {
        let plan = originalPlan()
        var continuations: [CheckedContinuation<SyncTransportSendOutcome, Never>] = []
        defer {
            while !continuations.isEmpty {
                continuations.removeFirst().resume(
                    returning: .uploadedToICloud(photoCount: plan.photos.count, uploadedAt: Date())
                )
            }
        }

        cloud.sendHandler = { _, _ in
            await withCheckedContinuation { cont in
                continuations.append(cont)
            }
        }

        let firstTask = Task {
            await delivery.send(plan: plan, session: session)
        }

        let deadline = ContinuousClock.now + .seconds(2)
        while continuations.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(continuations.count, 1)

        // 仍在傳送中時重入 send() 必須被忽略，不可重複送出第二批
        let secondTask = Task {
            await delivery.send(plan: plan, session: session)
        }
        try await Task.sleep(for: .milliseconds(50))

        while !continuations.isEmpty {
            continuations.removeFirst().resume(
                returning: .uploadedToICloud(photoCount: plan.photos.count, uploadedAt: Date())
            )
        }
        await firstTask.value
        await secondTask.value

        XCTAssertEqual(cloud.sentBatches.count, 1)
        XCTAssertTrue(delivery.fullyConfirmed)
    }

    // MARK: - Nearby Persistence, Kill/Restart Recovery, & Stability Tests

    func testNearbyPersistencePerAckKillRestartResumesMixedAndConsecutiveVariantsWithoutAIOrKey() async throws {
        let dir = try TestFixtures.makeTemporaryDirectory(prefix: "DeliveryKillRestart")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let senderStorage = PhotoStorage(baseDirectory: dir)
        let senderLibrary = LibraryStore(storage: senderStorage)
        let orig1 = TestFixtures.makeImageData(width: 64, height: 48, color: .red)
        let orig2 = TestFixtures.makeImageData(width: 64, height: 48, color: .green)
        let orig3 = TestFixtures.makeImageData(width: 64, height: 48, color: .blue)
        let orig4 = TestFixtures.makeImageData(width: 64, height: 48, color: .brown)
        let photos = try senderLibrary.add(imageDataList: [orig1, orig2, orig3, orig4])

        // 混合且含連續同版：[processed, processed, original, processed]
        let proc1Data = TestFixtures.makeImageData(width: 80, height: 60, color: .yellow)
        let proc2Data = TestFixtures.makeImageData(width: 80, height: 60, color: .cyan)
        let proc4Data = TestFixtures.makeImageData(width: 80, height: 60, color: .magenta)

        let senderProbe = SendIsolationProbe(library: senderLibrary)
        senderLibrary.setOption(photo: photos[2].id, option: .pose, value: false)
        let signature = ProtectedPoseSignature.make(intent: .posture)
        for idx in [0, 1, 3] {
            let photo = senderLibrary.photos[idx]
            let origData = try senderStorage.loadOriginalData(filename: photo.originalFilename)
            let fp = EnhancementCoordinator.makePoseFingerprint(
                originalData: origData,
                intent: .posture
            )
            let procData = idx == 0 ? proc1Data : (idx == 1 ? proc2Data : proc4Data)
            let procName = try senderStorage.saveProcessed(
                data: procData, photoID: photo.id, fingerprint: fp, fileExtension: "jpg"
            )
            senderLibrary.attachProtectedPoseResult(
                photoID: photo.id, processedFilename: procName, fingerprint: fp, signature: signature
            )
        }
        let plan1 = SendPlan(library: senderLibrary)
        await plan1.loadVersions()
        XCTAssertEqual(plan1.matchingCount, 3)
        plan1.useExistingEdits()
        XCTAssertEqual(plan1.step, .destination)
        XCTAssertEqual(plan1.destinationSummary, "原相 1 張 · 修圖 3 張")

        // 建立接收端與迴路網路：在第 3 張時斷線（前 2 張已個別 ACK）
        let receiverDir = try TestFixtures.makeTemporaryDirectory(prefix: "DeliveryReceiver")
        addTeardownBlock { try? FileManager.default.removeItem(at: receiverDir) }
        let receiverLibrary = LibraryStore(storage: PhotoStorage(baseDirectory: receiverDir))

        let network1 = LoopbackNearbyNetwork()
        network1.disconnectAfterResourceSendCount = 3
        let session1 = FrameSync(
            library: senderLibrary,
            player: SlideshowController(clock: MockSlideshowClock()),
            adapter: network1.senderEndpoint,
            cloud: FakeSyncTransport(kind: .iCloudDrive)
        )
        let receiverSession1 = FrameSync(
            library: receiverLibrary,
            player: SlideshowController(clock: MockSlideshowClock()),
            adapter: network1.receiverEndpoint,
            cloud: FakeSyncTransport(kind: .iCloudDrive)
        )
        receiverSession1.setVisibility(true)
        session1.sync.startNearbyBrowsing()
        try await waitUntil { !session1.peers.isEmpty }

        let peer1 = try XCTUnwrap(session1.peers.first)
        let delivery1 = Delivery()
        delivery1.select(.nearbyPeer(peer1), photos: plan1.photos)

        let sendTask1 = Task {
            await delivery1.send(plan: plan1, session: session1)
        }
        try await waitUntil { receiverSession1.invitation != nil }
        let inv1 = try XCTUnwrap(receiverSession1.invitation)
        XCTAssertEqual(receiverSession1.count(for: inv1), 4)
        receiverSession1.accept(inv1)
        await sendTask1.value

        XCTAssertNotNil(delivery1.error)
        XCTAssertEqual(delivery1.total, 4)
        XCTAssertEqual(delivery1.confirmed, 2)
        XCTAssertEqual(delivery1.remaining, [photos[2].id, photos[3].id])
        XCTAssertFalse(delivery1.fullyConfirmed)
        XCTAssertEqual(receiverLibrary.photos.count, 2)

        // 驗證磁碟在每張 ACK 後已即時寫入前 2 張確認狀態，第 3、4 張仍未確認
        guard case .pending(let diskRecordAfterKill) = PendingSendStore(storage: senderStorage).load() else {
            return XCTFail("Expected persisted pending record after disconnect")
        }
        XCTAssertEqual(diskRecordAfterKill.items.map(\.confirmed), [true, true, false, false])
        XCTAssertEqual(diskRecordAfterKill.items.map(\.variant), [.processed, .processed, .original, .processed])

        // 模擬 App 被強殺並於重啟前發生環境變動：
        // 1. 新增第 5 張相片 2. 關閉 AI 總開關 3. 修改第 4 張 fingerprint（模擬 prompt 版本升級）
        _ = try senderLibrary.add(imageDataList: [TestFixtures.makeImageData(width: 64, height: 48, color: .gray)])
        senderLibrary.setMaster(false)
        if let fourthProc = senderLibrary.photos[3].processedFilename {
            senderLibrary.attachProcessedResult(
                photoID: photos[3].id,
                processedFilename: fourthProc,
                fingerprint: "legacy-pv1-fingerprint"
            )
        }

        // 重建全新 storage / library / store / session / delivery 模擬重開 App（零 Key、零 AI、零 Vision）
        let restartedStorage = PhotoStorage(baseDirectory: dir)
        let restartedLibrary = LibraryStore(storage: restartedStorage)
        XCTAssertEqual(restartedLibrary.photos.count, 5)
        XCTAssertFalse(restartedLibrary.aiSettings.masterEnabled)

        let network2 = LoopbackNearbyNetwork()
        let restartedSession = FrameSync(
            library: restartedLibrary,
            player: SlideshowController(clock: MockSlideshowClock()),
            adapter: network2.senderEndpoint,
            cloud: FakeSyncTransport(kind: .iCloudDrive)
        )
        let restartedReceiverStorage = PhotoStorage(baseDirectory: receiverDir)
        let restartedReceiverLibrary = LibraryStore(storage: restartedReceiverStorage)
        let restartedReceiver = FrameSync(
            library: restartedReceiverLibrary,
            player: SlideshowController(clock: MockSlideshowClock()),
            adapter: network2.receiverEndpoint,
            cloud: FakeSyncTransport(kind: .iCloudDrive)
        )
        restartedReceiver.setVisibility(true)

        guard case .pending(let resumedRecord) = restartedSession.loadPendingSend() else {
            return XCTFail("Expected pending record after restart")
        }

        let restartedProbe = SendIsolationProbe(library: restartedLibrary)
        let resumedPlan = SendPlan(library: restartedLibrary, pending: .pending(resumedRecord), resumeImmediately: true)
        XCTAssertEqual(resumedPlan.step, .destination)
        XCTAssertEqual(resumedPlan.destinationSummary, "原相 1 張 · 修圖 1 張")
        let resumedDelivery = resumedPlan.delivery
        // 必須清空舊目的地，不可自動發送
        XCTAssertNil(resumedDelivery.destination)
        XCTAssertEqual(resumedDelivery.total, 4)
        XCTAssertEqual(resumedDelivery.confirmed, 2)
        XCTAssertEqual(resumedDelivery.remaining, [photos[2].id, photos[3].id])
        XCTAssertTrue(network2.sentControlEvents.isEmpty)

        await resumedDelivery.send(session: restartedSession)
        XCTAssertNotNil(resumedDelivery.error)
        XCTAssertTrue(network2.sentControlEvents.isEmpty)

        // 重新搜尋並選擇 iPad，只補傳未確認的 2 張（[original, processed]）
        restartedSession.sync.startNearbyBrowsing()
        try await waitUntil { !restartedSession.peers.isEmpty }
        let peer2 = try XCTUnwrap(restartedSession.peers.first)
        resumedDelivery.selectDestination(.nearbyPeer(peer2))

        var manifestedPayloads: [SyncPayload] = []
        network2.onSentManifest = { payload in
            manifestedPayloads.append(payload)
        }

        let sendTask2 = Task {
            await resumedDelivery.send(plan: resumedPlan, session: restartedSession)
        }
        try await waitUntil { restartedReceiver.invitation != nil }
        let inv2 = try XCTUnwrap(restartedReceiver.invitation)
        XCTAssertEqual(restartedReceiver.count(for: inv2), 2)
        restartedReceiver.accept(inv2)
        await sendTask2.value

        XCTAssertNil(resumedDelivery.error)
        XCTAssertTrue(resumedDelivery.fullyConfirmed)
        XCTAssertEqual(resumedDelivery.total, 4)
        XCTAssertEqual(resumedDelivery.confirmed, 4)
        XCTAssertTrue(resumedDelivery.remaining.isEmpty)

        // 續傳僅送出未確認的第 3、4 張（依原次序與原選版本），第 1、2 與新增的第 5 張均未送出
        XCTAssertEqual(manifestedPayloads.count, 1)
        XCTAssertEqual(manifestedPayloads[0].items.map(\.photoID), [photos[2].id, photos[3].id])
        XCTAssertEqual(manifestedPayloads[0].items.map(\.variant), [.original, .processed])
        XCTAssertEqual(manifestedPayloads[0].items[1].sha256, SyncPayload.sha256Hex(for: proc4Data))

        // 續傳全程零 Vision、零 Gemini、零 API Key
        await senderProbe.assertIdle()
        await restartedProbe.assertIdle()

        // 完成後只清續傳紀錄，保留相庫與相片；接收端共 4 張不重複
        XCTAssertEqual(restartedSession.loadPendingSend(), .none)
        XCTAssertEqual(restartedReceiverLibrary.photos.count, 4)
        XCTAssertNotNil(restartedReceiverLibrary.photos[3].processedFilename)
        XCTAssertEqual(restartedLibrary.photos.count, 5)
    }

    func testAckLossRetransmissionDeduplicatedByReceiverLedgerAndProgressDoesNotConfirm() async throws {
        let senderDir = try TestFixtures.makeTemporaryDirectory(prefix: "AckLossSender")
        let receiverDir = try TestFixtures.makeTemporaryDirectory(prefix: "AckLossReceiver")
        addTeardownBlock {
            try? FileManager.default.removeItem(at: senderDir)
            try? FileManager.default.removeItem(at: receiverDir)
        }

        let senderLibrary = LibraryStore(storage: PhotoStorage(baseDirectory: senderDir))
        let img1 = TestFixtures.makeImageData(width: 64, height: 48, color: .red)
        let img2 = TestFixtures.makeImageData(width: 64, height: 48, color: .green)
        let img3 = TestFixtures.makeImageData(width: 64, height: 48, color: .blue)
        let photos = try senderLibrary.add(imageDataList: [img1, img2, img3])
        let plan = TestFixtures.localPlan(for: senderLibrary)
        plan.useOriginals()

        // 1. 先驗證單純 progress 事件與失敗結果絕不會將項目記為已確認
        let progressOnlyTransport = FakeSyncTransport(kind: .nearby)
        let progressDir = try TestFixtures.makeTemporaryDirectory(prefix: "ProgressOnly")
        addTeardownBlock { try? FileManager.default.removeItem(at: progressDir) }
        let progressStorage = PhotoStorage(baseDirectory: progressDir)
        let progressLibrary = LibraryStore(storage: progressStorage)
        let progressPhotos = try progressLibrary.add(imageDataList: [img1, img2])
        let progressStore = PendingSendStore(storage: progressStorage)
        let progressCoordinator = SyncCoordinator(libraryStore: progressLibrary, transport: progressOnlyTransport)
        let progressRecord = try progressStore.create(items: [
            PendingSendItem(
                photoID: progressPhotos[0].id,
                variant: .original,
                originalFilename: progressPhotos[0].originalFilename,
                originalSHA256: SyncPayload.sha256Hex(for: img1),
                byteCount: img1.count
            ),
            PendingSendItem(
                photoID: progressPhotos[1].id,
                variant: .original,
                originalFilename: progressPhotos[1].originalFilename,
                originalSHA256: SyncPayload.sha256Hex(for: img2),
                byteCount: img2.count
            )
        ])
        progressCoordinator.onPhotoConfirmed = { kind, _, photoID, sha in
            guard kind == .nearby else { return }
            _ = try? progressStore.markConfirmed(photoID: photoID, sha256: sha)
        }
        progressOnlyTransport.sendHandler = { batch, _ in
            progressOnlyTransport.emitEvent(.progress(SyncProgress(
                completedItems: 1,
                totalItems: batch.stagedPhotos.count,
                currentPhotoID: progressPhotos[0].id,
                currentFilename: progressPhotos[0].originalFilename,
                fractionCompleted: 1.0
            )))
            return .failed(
                reason: "連線逾時",
                failures: batch.stagedPhotos.map {
                    SyncFailedItem(photoID: $0.item.photoID, filename: $0.item.filename, reason: "逾時")
                },
                succeededPhotoIDs: []
            )
        }
        _ = await progressCoordinator.send(
            selections: progressRecord.items.compactMap(\.syncSelection),
            via: .nearby,
            to: .nearbyPeer(SyncPeer(id: "ipad", displayName: "iPad"))
        )
        if case .pending(let afterProgress) = progressStore.load() {
            XCTAssertEqual(afterProgress.confirmedCount, 0)
            XCTAssertEqual(afterProgress.items.map(\.confirmed), [false, false])
        } else {
            XCTFail("Expected unconfirmed pending record after progress-only failure")
        }

        // 2. 用真實迴路測試 ACK 遺失：第 2 張接收端匯入成功但 ACK 被吞掉，接著斷線
        let receiverLibrary = LibraryStore(storage: PhotoStorage(baseDirectory: receiverDir))
        let network1 = LoopbackNearbyNetwork()
        network1.onResourceBeforeSenderCompletion = { resourceName in
            if resourceName.contains(photos[1].id.uuidString) {
                network1.suppressAcks = true
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(30))
                    network1.simulateDisconnect()
                }
            }
        }

        let sender1 = FrameSync(
            library: senderLibrary,
            player: SlideshowController(clock: MockSlideshowClock()),
            adapter: network1.senderEndpoint,
            cloud: FakeSyncTransport(kind: .iCloudDrive)
        )
        let receiver1 = FrameSync(
            library: receiverLibrary,
            player: SlideshowController(clock: MockSlideshowClock()),
            adapter: network1.receiverEndpoint,
            cloud: FakeSyncTransport(kind: .iCloudDrive)
        )
        receiver1.setVisibility(true)
        sender1.sync.startNearbyBrowsing()
        try await waitUntil { !sender1.peers.isEmpty }

        let delivery1 = Delivery()
        delivery1.select(.nearbyPeer(try XCTUnwrap(sender1.peers.first)), photos: photos)
        let task1 = Task { await delivery1.send(plan: plan, session: sender1) }
        try await waitUntil { receiver1.invitation != nil }
        receiver1.accept(try XCTUnwrap(receiver1.invitation))
        await task1.value

        // 接收端已匯入 2 張，但傳送端只收到第 1 張 ACK，第 2 張因 ACK 遺失仍留在未確認清單
        XCTAssertEqual(receiverLibrary.photos.count, 2)
        XCTAssertEqual(delivery1.confirmed, 1)
        XCTAssertEqual(delivery1.remaining, [photos[1].id, photos[2].id])
        XCTAssertNotNil(delivery1.error)

        if case .pending(let pending) = sender1.loadPendingSend() {
            XCTAssertEqual(pending.items.map(\.confirmed), [true, false, false])
        } else {
            XCTFail("Expected pending record")
        }

        // 2. 重開 sender 與 receiver 續傳：第 2 張由 SyncImportLedger 去重（duplicateSkipped -> accepted）不重複匯入
        let network2 = LoopbackNearbyNetwork()
        let sender2 = FrameSync(
            library: LibraryStore(storage: PhotoStorage(baseDirectory: senderDir)),
            player: SlideshowController(clock: MockSlideshowClock()),
            adapter: network2.senderEndpoint,
            cloud: FakeSyncTransport(kind: .iCloudDrive)
        )
        let receiver2Library = LibraryStore(storage: PhotoStorage(baseDirectory: receiverDir))
        let receiver2 = FrameSync(
            library: receiver2Library,
            player: SlideshowController(clock: MockSlideshowClock()),
            adapter: network2.receiverEndpoint,
            cloud: FakeSyncTransport(kind: .iCloudDrive)
        )
        receiver2.setVisibility(true)
        sender2.sync.startNearbyBrowsing()
        try await waitUntil { !sender2.peers.isEmpty }

        guard case .pending(let record) = sender2.loadPendingSend() else {
            return XCTFail("Expected pending record")
        }
        let delivery2 = Delivery()
        delivery2.resume(record, session: sender2)
        delivery2.selectDestination(.nearbyPeer(try XCTUnwrap(sender2.peers.first)))

        let task2 = Task { await delivery2.send(session: sender2) }
        try await waitUntil { receiver2.invitation != nil }
        let inv2 = try XCTUnwrap(receiver2.invitation)
        XCTAssertEqual(receiver2.count(for: inv2), 2)
        receiver2.accept(inv2)
        await task2.value

        XCTAssertTrue(delivery2.fullyConfirmed)
        XCTAssertEqual(delivery2.confirmed, 3)
        XCTAssertEqual(receiver2Library.photos.count, 3)
        XCTAssertEqual(sender2.loadPendingSend(), .none)
    }

    func testNonContiguousSuccessesMissingOrTamperedFilesNeverFallbackThenUseOriginalOrDrop() async throws {
        let dir = try TestFixtures.makeTemporaryDirectory(prefix: "MissingOrTampered")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let storage = PhotoStorage(baseDirectory: dir)
        let library = LibraryStore(storage: storage)
        let orig1 = TestFixtures.makeImageData(width: 64, height: 48, color: .red)
        let orig2 = TestFixtures.makeImageData(width: 64, height: 48, color: .green)
        let orig3 = TestFixtures.makeImageData(width: 64, height: 48, color: .blue)
        let orig4 = TestFixtures.makeImageData(width: 64, height: 48, color: .orange)
        let photos = try library.add(imageDataList: [orig1, orig2, orig3, orig4])

        let proc2 = TestFixtures.makeImageData(width: 80, height: 60, color: .yellow)
        let proc3 = TestFixtures.makeImageData(width: 80, height: 60, color: .cyan)
        let proc4 = TestFixtures.makeImageData(width: 80, height: 60, color: .purple)
        let proc2Name = try storage.saveProcessed(data: proc2, photoID: photos[1].id, fingerprint: "fp2", fileExtension: "jpg")
        let proc3Name = try storage.saveProcessed(data: proc3, photoID: photos[2].id, fingerprint: "fp3", fileExtension: "jpg")
        let proc4Name = try storage.saveProcessed(data: proc4, photoID: photos[3].id, fingerprint: "fp4", fileExtension: "jpg")

        // 建立 4 張續傳紀錄：第 1 張（原相）已確認、第 3 張（原相）模擬非連續成功亦已確認、第 2/4 張（修圖）未確認
        let store = PendingSendStore(storage: storage)
        let items = [
            PendingSendItem(
                photoID: photos[0].id,
                variant: .original,
                originalFilename: photos[0].originalFilename,
                originalSHA256: SyncPayload.sha256Hex(for: orig1),
                byteCount: orig1.count,
                confirmed: true
            ),
            PendingSendItem(
                photoID: photos[1].id,
                variant: .processed,
                originalFilename: photos[1].originalFilename,
                originalSHA256: SyncPayload.sha256Hex(for: orig2),
                processedFilename: proc2Name,
                processedSHA256: SyncPayload.sha256Hex(for: proc2),
                processedFingerprint: "fp2",
                byteCount: proc2.count,
                confirmed: false
            ),
            PendingSendItem(
                photoID: photos[2].id,
                variant: .processed,
                originalFilename: photos[2].originalFilename,
                originalSHA256: SyncPayload.sha256Hex(for: orig3),
                processedFilename: proc3Name,
                processedSHA256: SyncPayload.sha256Hex(for: proc3),
                processedFingerprint: "fp3",
                byteCount: proc3.count,
                confirmed: false
            ),
            PendingSendItem(
                photoID: photos[3].id,
                variant: .processed,
                originalFilename: photos[3].originalFilename,
                originalSHA256: SyncPayload.sha256Hex(for: orig4),
                processedFilename: proc4Name,
                processedSHA256: SyncPayload.sha256Hex(for: proc4),
                processedFingerprint: "fp4",
                byteCount: proc4.count,
                confirmed: false
            )
        ]
        _ = try store.create(items: items)

        // 先驗證非連續確認（第 1 與第 3 張已確認，第 2 與第 4 張未確認）
        _ = try store.markConfirmed(photoID: photos[2].id, sha256: SyncPayload.sha256Hex(for: proc3))
        guard case .pending(let nonContiguous) = store.load() else {
            return XCTFail("Expected pending record")
        }
        XCTAssertEqual(nonContiguous.confirmedCount, 2)
        XCTAssertEqual(nonContiguous.unconfirmedItems.map(\.photoID), [photos[1].id, photos[3].id])

        // 另立一組：第 1 張已確認，第 2 張缺修圖檔，第 3 張修圖檔正常，第 4 張修圖檔被竄改
        let freshRecord = try store.create(items: items, replacingExisting: true)
        try FileManager.default.removeItem(at: storage.processedURL(for: proc2Name))
        try Data("tampered-processed-file".utf8).write(to: storage.processedURL(for: proc4Name), options: [.atomic])

        let receiverDir = try TestFixtures.makeTemporaryDirectory(prefix: "MissingOrTamperedReceiver")
        addTeardownBlock { try? FileManager.default.removeItem(at: receiverDir) }
        let receiverLibrary = LibraryStore(storage: PhotoStorage(baseDirectory: receiverDir))

        let network = LoopbackNearbyNetwork()
        let sender = FrameSync(
            library: library,
            player: SlideshowController(clock: MockSlideshowClock()),
            adapter: network.senderEndpoint,
            cloud: FakeSyncTransport(kind: .iCloudDrive)
        )
        let receiver = FrameSync(
            library: receiverLibrary,
            player: SlideshowController(clock: MockSlideshowClock()),
            adapter: network.receiverEndpoint,
            cloud: FakeSyncTransport(kind: .iCloudDrive)
        )
        receiver.setVisibility(true)
        sender.sync.startNearbyBrowsing()
        try await waitUntil { !sender.peers.isEmpty }

        let delivery = Delivery()
        delivery.resume(freshRecord, session: sender)
        delivery.selectDestination(.nearbyPeer(try XCTUnwrap(sender.peers.first)))

        var sentItems: [SyncPhotoItem] = []
        network.onSentManifest = { payload in
            sentItems.append(contentsOf: payload.items)
        }

        let sendTask = Task { await delivery.send(session: sender) }
        try await waitUntil { receiver.invitation != nil }
        let inv = try XCTUnwrap(receiver.invitation)
        // 只傳第 3 張有效修圖，絕不偷偷以原相替代第 2、4 張
        XCTAssertEqual(receiver.count(for: inv), 1)
        receiver.accept(inv)
        await sendTask.value

        XCTAssertEqual(sentItems.map(\.photoID), [photos[2].id])
        XCTAssertEqual(sentItems.map(\.variant), [.processed])
        XCTAssertEqual(delivery.confirmed, 2)
        XCTAssertEqual(delivery.total, 4)
        XCTAssertEqual(delivery.remaining, [photos[1].id, photos[3].id])
        XCTAssertEqual(Set(delivery.invalidReasons.keys), [photos[1].id, photos[3].id])
        XCTAssertNotNil(delivery.error)
        XCTAssertFalse(delivery.fullyConfirmed)

        // 紀錄必須保留直至無效項目獲明確處理
        guard case .pending = sender.loadPendingSend() else {
            return XCTFail("Expected pending record to remain while invalid items are unresolved")
        }

        // 用戶明確選擇：第 2 張改用原相、第 4 張移除
        await delivery.useOriginal(for: photos[1].id, session: sender)
        XCTAssertNil(delivery.invalidReasons[photos[1].id])
        delivery.drop(photoIDs: [photos[3].id], session: sender)
        XCTAssertEqual(delivery.total, 3)
        XCTAssertEqual(delivery.confirmed, 2)
        XCTAssertEqual(delivery.remaining, [photos[1].id])
        XCTAssertTrue(delivery.invalidReasons.isEmpty)

        // 再次選擇裝置傳送第 2 張原相，完成後清除紀錄
        receiver.closeReceipt()
        let network2 = LoopbackNearbyNetwork()
        let sender2 = FrameSync(
            library: library,
            player: SlideshowController(clock: MockSlideshowClock()),
            adapter: network2.senderEndpoint,
            cloud: FakeSyncTransport(kind: .iCloudDrive)
        )
        let receiver2 = FrameSync(
            library: receiverLibrary,
            player: SlideshowController(clock: MockSlideshowClock()),
            adapter: network2.receiverEndpoint,
            cloud: FakeSyncTransport(kind: .iCloudDrive)
        )
        receiver2.setVisibility(true)
        sender2.sync.startNearbyBrowsing()
        try await waitUntil { !sender2.peers.isEmpty }

        var finalSent: [SyncPhotoItem] = []
        network2.onSentManifest = { payload in finalSent.append(contentsOf: payload.items) }
        delivery.selectDestination(.nearbyPeer(try XCTUnwrap(sender2.peers.first)))

        let sendTask2 = Task { await delivery.send(session: sender2) }
        try await waitUntil { receiver2.invitation != nil }
        receiver2.accept(try XCTUnwrap(receiver2.invitation))
        await sendTask2.value

        XCTAssertEqual(finalSent.map(\.photoID), [photos[1].id])
        XCTAssertEqual(finalSent.map(\.variant), [.original])
        XCTAssertTrue(delivery.fullyConfirmed)
        XCTAssertEqual(delivery.confirmed, 3)
        XCTAssertEqual(delivery.total, 3)
        XCTAssertEqual(sender2.loadPendingSend(), .none)
    }

    func testUnfinishedBatchBlocksSilentOverwritePersistenceFailureStopsSendAndAbandonOnlyClearsRecord() async throws {
        let dir = try TestFixtures.makeTemporaryDirectory(prefix: "OverwriteAndAbandon")
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }

        let storage = PhotoStorage(baseDirectory: dir)
        let library = LibraryStore(storage: storage)
        let img1 = TestFixtures.makeImageData(width: 64, height: 48, color: .red)
        let img2 = TestFixtures.makeImageData(width: 64, height: 48, color: .blue)
        let photos = try library.add(imageDataList: [img1, img2])

        let store = PendingSendStore(storage: storage)
        let existing = try store.create(items: [
            PendingSendItem(
                photoID: photos[0].id,
                variant: .original,
                originalFilename: photos[0].originalFilename,
                originalSHA256: SyncPayload.sha256Hex(for: img1),
                byteCount: img1.count,
                confirmed: false
            )
        ])

        let network = LoopbackNearbyNetwork()
        let sender = FrameSync(
            library: library,
            player: SlideshowController(clock: MockSlideshowClock()),
            adapter: network.senderEndpoint,
            cloud: FakeSyncTransport(kind: .iCloudDrive)
        )
        let plan = TestFixtures.localPlan(for: library)
        plan.useOriginals()
        let peer = SyncPeer(id: "peer-receiver", displayName: "iPad")

        // 1. 已有未完成紀錄時，新傳送絕不可無聲覆蓋，且不應送出任何連線邀請
        let blockedDelivery = Delivery()
        blockedDelivery.select(.nearbyPeer(peer), photos: photos)
        await blockedDelivery.send(plan: plan, session: sender)
        XCTAssertNotNil(blockedDelivery.error)
        XCTAssertTrue(network.sentControlEvents.isEmpty)
        if case .pending(let stillThere) = sender.loadPendingSend() {
            XCTAssertEqual(stillThere.batchID, existing.batchID)
        } else {
            XCTFail("Existing pending record should not be overwritten")
        }

        // 2. abandon() 只清續傳紀錄，不動相庫與檔案
        blockedDelivery.abandon(session: sender)
        XCTAssertEqual(sender.loadPendingSend(), .none)
        XCTAssertEqual(library.photos.count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: storage.originalURL(for: photos[0].originalFilename).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: storage.originalURL(for: photos[1].originalFilename).path))

        // 3. 存檔失敗時停止傳送並顯示安全錯誤（以唯讀目錄模擬無法寫入 pending-send.json）
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        let failDelivery = Delivery()
        failDelivery.select(.nearbyPeer(peer), photos: photos)
        await failDelivery.send(plan: plan, session: sender)
        XCTAssertEqual(failDelivery.error, "未能儲存續傳進度。請檢查裝置的可用空間，關閉後再試。")
        XCTAssertTrue(network.sentControlEvents.isEmpty)
        XCTAssertEqual(sender.loadPendingSend(), .none)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)

        // 4. 損毀紀錄時，載入須備份並提供安全提示
        try Data("{ bad pending json".utf8).write(to: store.fileURL, options: [.atomic])
        guard case .corrupted(let msg, let backupURL) = sender.loadPendingSend() else {
            return XCTFail("Expected corrupted result")
        }
        XCTAssertFalse(msg.isEmpty)
        XCTAssertNotNil(backupURL)
    }

    private static let sendInterruptedSaveMessage =
        "未能儲存續傳進度，已停止傳送餘下相片。請檢查裝置可用空間後再繼續傳送。"

    private func makeNearbyLibraries(prefix: String) throws -> (
        senderDir: URL,
        senderLibrary: LibraryStore,
        receiverLibrary: LibraryStore,
        photos: [Photo]
    ) {
        let senderDir = try TestFixtures.makeTemporaryDirectory(prefix: "\(prefix)Sender")
        let receiverDir = try TestFixtures.makeTemporaryDirectory(prefix: "\(prefix)Receiver")
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: senderDir.path)
            try? FileManager.default.removeItem(at: senderDir)
            try? FileManager.default.removeItem(at: receiverDir)
        }

        let senderLibrary = LibraryStore(storage: PhotoStorage(baseDirectory: senderDir))
        let photos = try senderLibrary.add(imageDataList: [
            TestFixtures.makeImageData(width: 64, height: 48, color: .red),
            TestFixtures.makeImageData(width: 64, height: 48, color: .green),
            TestFixtures.makeImageData(width: 64, height: 48, color: .blue)
        ])
        let receiverLibrary = LibraryStore(storage: PhotoStorage(baseDirectory: receiverDir))
        return (senderDir, senderLibrary, receiverLibrary, photos)
    }

    private func connectNearbyPair(
        senderLibrary: LibraryStore,
        receiverLibrary: LibraryStore,
        network: LoopbackNearbyNetwork = LoopbackNearbyNetwork()
    ) async throws -> (network: LoopbackNearbyNetwork, sender: FrameSync, receiver: FrameSync, peer: SyncPeer) {
        let senderSession = FrameSync(
            library: senderLibrary,
            player: SlideshowController(clock: MockSlideshowClock()),
            adapter: network.senderEndpoint,
            cloud: FakeSyncTransport(kind: .iCloudDrive)
        )
        let receiverSession = FrameSync(
            library: receiverLibrary,
            player: SlideshowController(clock: MockSlideshowClock()),
            adapter: network.receiverEndpoint,
            cloud: FakeSyncTransport(kind: .iCloudDrive)
        )
        receiverSession.setVisibility(true)
        senderSession.sync.startNearbyBrowsing()
        try await waitUntil { !senderSession.peers.isEmpty }
        let peer = try XCTUnwrap(senderSession.peers.first)
        return (network, senderSession, receiverSession, peer)
    }

    private func acceptAndAwaitNearbySend(
        receiverSession: FrameSync,
        expectedInvitationCount: Int? = nil,
        timeout: Duration = .seconds(5),
        operation: @escaping @MainActor () async -> Void
    ) async throws {
        var completedWithinTimeout = false
        let sendTask = Task {
            await operation()
            completedWithinTimeout = true
        }
        defer { sendTask.cancel() }

        try await waitUntil { receiverSession.invitation != nil }
        let invitation = try XCTUnwrap(receiverSession.invitation)
        if let expectedInvitationCount {
            XCTAssertEqual(receiverSession.count(for: invitation), expectedInvitationCount)
        }
        receiverSession.accept(invitation)
        try await waitUntil(timeout: timeout) { completedWithinTimeout }
        await sendTask.value
    }

    func testPersistenceFailureDuringNearbySendStopsRemainingTransfers() async throws {
        let setup = try makeNearbyLibraries(prefix: "PersistFail")
        let plan = TestFixtures.localPlan(for: setup.senderLibrary)
        plan.useOriginals()

        let network = LoopbackNearbyNetwork()
        var lockedOnFirstResource = false
        network.onResourceBeforeSenderCompletion = { resourceName in
            guard !lockedOnFirstResource, resourceName.contains(setup.photos[0].id.uuidString) else { return }
            lockedOnFirstResource = true
            try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: setup.senderDir.path)
        }

        let pair = try await connectNearbyPair(
            senderLibrary: setup.senderLibrary,
            receiverLibrary: setup.receiverLibrary,
            network: network
        )
        let testDelivery = Delivery()
        testDelivery.select(.nearbyPeer(pair.peer), photos: setup.photos)

        try await acceptAndAwaitNearbySend(receiverSession: pair.receiver) {
            await testDelivery.send(plan: plan, session: pair.sender)
        }

        XCTAssertTrue(lockedOnFirstResource)
        XCTAssertLessThan(setup.receiverLibrary.photos.count, setup.photos.count)
        XCTAssertEqual(network.sentResourceNames.count, 1)
        XCTAssertEqual(network.sentControlEvents.filter { $0 == "manifest" }.count, 1)
        XCTAssertEqual(testDelivery.error, Self.sendInterruptedSaveMessage)
        XCTAssertFalse(testDelivery.isSending)
        XCTAssertFalse(pair.sender.sendingNearby)
        XCTAssertNil(pair.sender.activePendingPhotoIDs)
        XCTAssertNil(pair.sender.onPendingSendConfirmed)
        XCTAssertNil(pair.sender.onPendingSendPersistenceError)
        XCTAssertEqual(testDelivery.total, setup.photos.count)
        XCTAssertEqual(testDelivery.confirmed, 0)
        XCTAssertEqual(testDelivery.remaining, setup.photos.map(\.id))

        guard case .pending(let pendingOnDisk) = pair.sender.loadPendingSend() else {
            return XCTFail("Expected .pending record on disk after persistence failure")
        }
        XCTAssertEqual(pendingOnDisk.items.map(\.confirmed), [false, false, false])
        XCTAssertEqual(testDelivery.remaining, pendingOnDisk.unconfirmedItems.map(\.photoID))
    }

    func testPersistenceFailureAfterPartialConfirmPreservesConfirmedAndFailedBranchSaveError() async throws {
        let setup = try makeNearbyLibraries(prefix: "PartialPersist")
        let plan = TestFixtures.localPlan(for: setup.senderLibrary)
        plan.useOriginals()

        let network = LoopbackNearbyNetwork()
        var lockedOnSecondResource = false
        network.onResourceBeforeSenderCompletion = { resourceName in
            guard !lockedOnSecondResource, resourceName.contains(setup.photos[1].id.uuidString) else { return }
            lockedOnSecondResource = true
            try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: setup.senderDir.path)
        }

        let pair = try await connectNearbyPair(
            senderLibrary: setup.senderLibrary,
            receiverLibrary: setup.receiverLibrary,
            network: network
        )
        let testDelivery = Delivery()
        testDelivery.select(.nearbyPeer(pair.peer), photos: setup.photos)

        try await acceptAndAwaitNearbySend(receiverSession: pair.receiver) {
            await testDelivery.send(plan: plan, session: pair.sender)
        }

        XCTAssertTrue(lockedOnSecondResource)
        XCTAssertEqual(network.sentResourceNames.count, 2)
        XCTAssertEqual(setup.receiverLibrary.photos.count, 2)
        XCTAssertEqual(testDelivery.error, Self.sendInterruptedSaveMessage)
        XCTAssertFalse(testDelivery.isSending)
        XCTAssertEqual(testDelivery.total, 3)
        XCTAssertEqual(testDelivery.confirmed, 1)
        XCTAssertEqual(testDelivery.remaining, [setup.photos[1].id, setup.photos[2].id])

        guard case .pending(let pendingOnDisk) = pair.sender.loadPendingSend() else {
            return XCTFail("Expected .pending record on disk")
        }
        XCTAssertEqual(pendingOnDisk.items.map(\.confirmed), [true, false, false])

        // 恢復可寫權限後，繼續傳送並驗證接收端 ledger 去重不重複匯入第 2 張
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: setup.senderDir.path)
        pair.receiver.closeReceipt()

        let resumedPair = try await connectNearbyPair(
            senderLibrary: setup.senderLibrary,
            receiverLibrary: setup.receiverLibrary
        )
        testDelivery.resume(pendingOnDisk, session: resumedPair.sender)
        testDelivery.selectDestination(.nearbyPeer(resumedPair.peer))

        try await acceptAndAwaitNearbySend(receiverSession: resumedPair.receiver, expectedInvitationCount: 2) {
            await testDelivery.send(session: resumedPair.sender)
        }

        XCTAssertTrue(testDelivery.fullyConfirmed)
        XCTAssertEqual(setup.receiverLibrary.photos.count, 3)
        XCTAssertEqual(resumedPair.sender.loadPendingSend(), .none)
    }

    func testFailedOutcomeMarkConfirmedPersistenceFailureUsesSendInterruptedSaveMessage() async throws {
        let setup = try makeNearbyLibraries(prefix: "FailedBranch")
        let plan = TestFixtures.localPlan(for: setup.senderLibrary)
        plan.useOriginals()

        let network = LoopbackNearbyNetwork()
        network.disconnectAfterResourceSendCount = 2
        var lockedOnFirstResource = false
        network.onResourceBeforeSenderCompletion = { resourceName in
            guard !lockedOnFirstResource, resourceName.contains(setup.photos[0].id.uuidString) else { return }
            lockedOnFirstResource = true
            try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: setup.senderDir.path)
        }

        let pair = try await connectNearbyPair(
            senderLibrary: setup.senderLibrary,
            receiverLibrary: setup.receiverLibrary,
            network: network
        )
        // 模擬即時 ACK 回調未寫入，留待 .failed 分支補寫入時才遇到磁碟失敗
        pair.sender.sync.onPhotoConfirmed = nil

        let testDelivery = Delivery()
        testDelivery.select(.nearbyPeer(pair.peer), photos: setup.photos)

        try await acceptAndAwaitNearbySend(receiverSession: pair.receiver) {
            await testDelivery.send(plan: plan, session: pair.sender)
        }

        XCTAssertTrue(lockedOnFirstResource)
        XCTAssertEqual(testDelivery.error, Self.sendInterruptedSaveMessage)
        XCTAssertFalse(testDelivery.isSending)
        XCTAssertEqual(testDelivery.confirmed, 0)
        XCTAssertEqual(testDelivery.remaining, setup.photos.map(\.id))
        guard case .pending(let diskRecord) = pair.sender.loadPendingSend() else {
            return XCTFail("Expected .pending record on disk")
        }
        XCTAssertEqual(diskRecord.items.map(\.confirmed), [false, false, false])
    }

    func testExplicitSelectionOfLegacyLocalAndNilOriginEditsSendsProcessedAndFreezesPendingBatch() async throws {
        let dir = try TestFixtures.makeTemporaryDirectory(prefix: "ExplicitLegacyDelivery")
        let receiverDir = try TestFixtures.makeTemporaryDirectory(prefix: "ExplicitLegacyReceiver")
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: receiverDir)
        }

        let storage = PhotoStorage(baseDirectory: dir)
        var senderLibrary = LibraryStore(storage: storage)
        let orig0 = TestFixtures.makeImageData(width: 64, height: 48, color: .red)
        let orig1 = TestFixtures.makeImageData(width: 64, height: 48, color: .green)
        let orig2 = TestFixtures.makeImageData(width: 64, height: 48, color: .blue)
        let added = try senderLibrary.add(imageDataList: [orig0, orig1, orig2])

        let legacyProcData = TestFixtures.makeImageData(width: 80, height: 60, color: .yellow)
        let nilOriginProcData = TestFixtures.makeImageData(width: 80, height: 60, color: .cyan)
        let protectedProcData = TestFixtures.makeImageData(width: 80, height: 60, color: .magenta)

        let legacyFP = "legacy-merged-fp"
        let nilOriginFP = EnhancementCoordinator.makePoseFingerprint(originalData: orig1, intent: .posture)
        let protectedFP = EnhancementCoordinator.makePoseFingerprint(originalData: orig2, intent: .posture)

        let proc0Name = try storage.saveProcessed(data: legacyProcData, photoID: added[0].id, fingerprint: legacyFP, fileExtension: "jpg")
        let proc1Name = try storage.saveProcessed(data: nilOriginProcData, photoID: added[1].id, fingerprint: nilOriginFP, fileExtension: "jpg")
        let proc2Name = try storage.saveProcessed(data: protectedProcData, photoID: added[2].id, fingerprint: protectedFP, fileExtension: "png")

        var updatedPhotos = senderLibrary.photos
        updatedPhotos[0].processedFilename = proc0Name
        updatedPhotos[0].processedFingerprint = legacyFP
        updatedPhotos[0].processedOrigin = .legacyLocal
        updatedPhotos[1].processedFilename = proc1Name
        updatedPhotos[1].processedFingerprint = nilOriginFP
        updatedPhotos[1].processedOrigin = nil
        updatedPhotos[2].processedFilename = proc2Name
        updatedPhotos[2].processedFingerprint = protectedFP
        updatedPhotos[2].processedOrigin = .protectedPose(signature: ProtectedPoseSignature.make(intent: .posture))
        try storage.save(LibraryManifest(
            selectedPhotoID: senderLibrary.selectedPhotoID,
            aiSettings: senderLibrary.aiSettings,
            photos: updatedPhotos
        ))
        senderLibrary = LibraryStore(storage: storage)
        await senderLibrary.waitForLegacyClassification()
        XCTAssertEqual(senderLibrary.photos[1].processedOrigin, .legacyLocal)
        let senderProbe = SendIsolationProbe(library: senderLibrary)

        // 1. iCloud 傳送：預設只識別 protectedPose，於比較頁明確選用 .legacyLocal 及 nil origin 仍可混合送出
        let cloudPlan = SendPlan(library: senderLibrary)
        await cloudPlan.loadVersions()
        XCTAssertEqual(cloudPlan.matchingCount, 1)
        XCTAssertEqual(cloudPlan.oldCount, 2)
        cloudPlan.review()
        cloudPlan.selectEdit(true, for: added[0].id)
        cloudPlan.selectEdit(true, for: added[1].id)
        cloudPlan.selectEdit(false, for: added[2].id)
        cloudPlan.chooseDestination()

        let cloudTransport = FakeSyncTransport(kind: .iCloudDrive)
        let cloudSession = FrameSync(
            library: senderLibrary,
            player: SlideshowController(clock: MockSlideshowClock()),
            adapter: LoopbackNearbyNetwork().senderEndpoint,
            cloud: cloudTransport
        )
        let cloudDelivery = Delivery()
        cloudDelivery.select(.iCloudDrive, photos: cloudPlan.photos)
        await cloudDelivery.send(plan: cloudPlan, session: cloudSession)
        XCTAssertTrue(cloudDelivery.fullyConfirmed)
        XCTAssertEqual(cloudTransport.sentBatches.flatMap(\.payload.items).map(\.variant), [.processed, .processed, .original])
        XCTAssertEqual(
            cloudTransport.sentBatches.flatMap(\.payload.items).map(\.sha256),
            [
                SyncPayload.sha256Hex(for: legacyProcData),
                SyncPayload.sha256Hex(for: nilOriginProcData),
                SyncPayload.sha256Hex(for: orig2)
            ]
        )

        // 2. 關閉 AI 總掣後明確選用舊修圖並凍結至 Nearby 續傳紀錄：斷線重開再改選項仍依凍結版本補傳
        senderLibrary.setMaster(false)
        let pausedPlan = SendPlan(library: senderLibrary)
        await pausedPlan.loadVersions()
        XCTAssertEqual(pausedPlan.matchingCount, 0)
        XCTAssertEqual(pausedPlan.oldCount, 3)
        pausedPlan.review()
        pausedPlan.selectEdit(true, for: added[0].id)
        pausedPlan.selectEdit(true, for: added[1].id)
        XCTAssertTrue(pausedPlan.usingExistingEdits)
        pausedPlan.chooseDestination()

        let receiverLibrary1 = LibraryStore(storage: PhotoStorage(baseDirectory: receiverDir))
        let network1 = LoopbackNearbyNetwork()
        network1.disconnectAfterResourceSendCount = 2
        let pair1 = try await connectNearbyPair(
            senderLibrary: senderLibrary,
            receiverLibrary: receiverLibrary1,
            network: network1
        )

        let nearbyDelivery1 = Delivery()
        nearbyDelivery1.select(.nearbyPeer(pair1.peer), photos: pausedPlan.photos)
        try await acceptAndAwaitNearbySend(receiverSession: pair1.receiver, expectedInvitationCount: 3) {
            await nearbyDelivery1.send(plan: pausedPlan, session: pair1.sender)
        }
        XCTAssertEqual(nearbyDelivery1.confirmed, 1)
        XCTAssertEqual(nearbyDelivery1.remaining, [added[1].id, added[2].id])

        // 模擬重開 App 並更改設定（重新打開總掣及關閉 p1 修姿），凍結中的續傳依然送出已選的 nil-origin processed 與 original
        let reopenedStorage = PhotoStorage(baseDirectory: dir)
        let reopenedLibrary = LibraryStore(storage: reopenedStorage)
        reopenedLibrary.setMaster(true)
        reopenedLibrary.setOption(photo: added[1].id, option: .pose, value: false)
        let reopenedProbe = SendIsolationProbe(library: reopenedLibrary)

        let receiverLibrary2 = LibraryStore(storage: PhotoStorage(baseDirectory: receiverDir))
        let pair2 = try await connectNearbyPair(
            senderLibrary: reopenedLibrary,
            receiverLibrary: receiverLibrary2
        )
        guard case .pending(let pendingRecord) = pair2.sender.loadPendingSend() else {
            return XCTFail("Expected frozen pending record")
        }
        XCTAssertEqual(pendingRecord.unconfirmedItems.map(\.variant), [.processed, .original])

        let resumedPlan = SendPlan(library: reopenedLibrary, pending: .pending(pendingRecord), resumeImmediately: true)
        resumedPlan.delivery.selectDestination(.nearbyPeer(pair2.peer))

        var resumedItems: [SyncPhotoItem] = []
        pair2.network.onSentManifest = { payload in resumedItems.append(contentsOf: payload.items) }

        try await acceptAndAwaitNearbySend(receiverSession: pair2.receiver, expectedInvitationCount: 2) {
            await resumedPlan.delivery.send(plan: resumedPlan, session: pair2.sender)
        }

        XCTAssertTrue(resumedPlan.delivery.fullyConfirmed)
        XCTAssertEqual(resumedItems.map(\.photoID), [added[1].id, added[2].id])
        XCTAssertEqual(resumedItems.map(\.variant), [.processed, .original])
        XCTAssertEqual(resumedItems[0].sha256, SyncPayload.sha256Hex(for: nilOriginProcData))
        XCTAssertEqual(receiverLibrary2.photos.count, 3)
        XCTAssertEqual(receiverLibrary2.photos[0].processedOrigin, .received)
        XCTAssertEqual(receiverLibrary2.photos[1].processedOrigin, .received)

        await senderProbe.assertIdle()
        await reopenedProbe.assertIdle()
    }

    func testDeliveryIgnoresUnselectedAndDiscardedCandidatesAndPreservesIntentAndResume() async throws {
        let setup = try makeNearbyLibraries(prefix: "CandidateIso")
        let senderStorage = setup.senderLibrary.storage
        let candidateStore = PoseCandidateStore(baseDirectory: setup.senderDir)
        let candidateData = TestFixtures.makeImageData(width: 140, height: 105, color: .systemRed, format: .png)
        let adoptedRedesignData = TestFixtures.makeImageData(width: 96, height: 72, color: .systemGreen, format: .png)
        let legacyV3Data = TestFixtures.makeImageData(width: 80, height: 60, color: .systemPurple, format: .png)

        let extraOrig = TestFixtures.makeImageData(width: 64, height: 48, color: .systemTeal)
        _ = try setup.senderLibrary.add(imageDataList: [extraOrig])
        let photos = setup.senderLibrary.photos // 4 photos
        let senderProbe = SendIsolationProbe(library: setup.senderLibrary)

        let orig0 = try senderStorage.loadOriginalData(filename: photos[0].originalFilename)
        let orig1 = try senderStorage.loadOriginalData(filename: photos[1].originalFilename)
        let orig2 = try senderStorage.loadOriginalData(filename: photos[2].originalFilename)
        let orig3 = try senderStorage.loadOriginalData(filename: photos[3].originalFilename)

        // p0: 未修圖 + 未選候選暫存 -> 應傳送 orig0
        _ = try candidateStore.saveCandidate(
            runID: UUID(),
            candidateID: UUID(),
            proposalIndex: 0,
            photoID: photos[0].id,
            intent: .posture,
            originalFilename: photos[0].originalFilename,
            originalDigest: EnhancementCoordinator.sha256Hex(for: orig0),
            masterEnabled: true,
            options: photos[0].options,
            route: .direct,
            pngData: candidateData
        )

        // p1: 已正式採用 .redesign v4 + 未選候選暫存 -> 應傳送 adoptedRedesignData
        setup.senderLibrary.setPoseIntent(photo: photos[1].id, enabled: true, intent: .redesign)
        let fp1 = EnhancementCoordinator.makePoseFingerprint(originalData: orig1, intent: .redesign)
        let proc1Name = try senderStorage.saveProcessed(data: adoptedRedesignData, photoID: photos[1].id, fingerprint: fp1, fileExtension: "png")
        setup.senderLibrary.attachProtectedPoseResult(
            photoID: photos[1].id,
            processedFilename: proc1Name,
            fingerprint: fp1,
            signature: ProtectedPoseSignature.make(intent: .redesign)
        )
        _ = try candidateStore.saveCandidate(
            runID: UUID(),
            candidateID: UUID(),
            proposalIndex: 0,
            photoID: photos[1].id,
            intent: .redesign,
            originalFilename: photos[1].originalFilename,
            originalDigest: EnhancementCoordinator.sha256Hex(for: orig1),
            masterEnabled: true,
            options: setup.senderLibrary.photos[1].options,
            route: .direct,
            pngData: candidateData
        )

        // p2: 未修圖 + 已放棄候選暫存 -> 應傳送 orig2
        let discardedRun = UUID()
        _ = try candidateStore.saveCandidate(
            runID: discardedRun,
            candidateID: UUID(),
            proposalIndex: 0,
            photoID: photos[2].id,
            intent: .posture,
            originalFilename: photos[2].originalFilename,
            originalDigest: EnhancementCoordinator.sha256Hex(for: orig2),
            masterEnabled: true,
            options: photos[2].options,
            route: .direct,
            pngData: candidateData
        )
        candidateStore.discard(runID: discardedRun)

        // p3: 舊 v3 簽名 + 未選候選暫存 -> 使用已有修圖不自動採用，應傳送 orig3
        let proc3Name = try senderStorage.saveProcessed(data: legacyV3Data, photoID: photos[3].id, fingerprint: "fp-v3", fileExtension: "png")
        setup.senderLibrary.attachProtectedPoseResult(
            photoID: photos[3].id,
            processedFilename: proc3Name,
            fingerprint: "fp-v3",
            signature: ProtectedPoseSignature.make(styles: [.posture])
        )
        _ = try candidateStore.saveCandidate(
            runID: UUID(),
            candidateID: UUID(),
            proposalIndex: 0,
            photoID: photos[3].id,
            intent: .posture,
            originalFilename: photos[3].originalFilename,
            originalDigest: EnhancementCoordinator.sha256Hex(for: orig3),
            masterEnabled: true,
            options: setup.senderLibrary.photos[3].options,
            route: .direct,
            pngData: candidateData
        )

        let plan = SendPlan(library: setup.senderLibrary)
        await plan.loadVersions()
        XCTAssertEqual(plan.matchingCount, 1)
        XCTAssertEqual(plan.oldCount, 1)
        plan.useExistingEdits()
        XCTAssertEqual(plan.destinationSummary, "原相 3 張 · 修圖 1 張")

        let pair = try await connectNearbyPair(
            senderLibrary: setup.senderLibrary,
            receiverLibrary: setup.receiverLibrary
        )
        var manifestedPayloads: [SyncPayload] = []
        pair.network.onSentManifest = { manifestedPayloads.append($0) }

        let delivery1 = Delivery()
        delivery1.select(.nearbyPeer(pair.peer), photos: plan.photos)
        try await acceptAndAwaitNearbySend(receiverSession: pair.receiver, expectedInvitationCount: 4) {
            await delivery1.send(plan: plan, session: pair.sender)
        }

        XCTAssertTrue(delivery1.fullyConfirmed)
        XCTAssertEqual(manifestedPayloads.count, 1)
        let sentItems = manifestedPayloads[0].items
        XCTAssertEqual(sentItems.map(\.variant), [.original, .processed, .original, .original])
        XCTAssertEqual(
            sentItems.map(\.sha256),
            [
                SyncPayload.sha256Hex(for: orig0),
                SyncPayload.sha256Hex(for: adoptedRedesignData),
                SyncPayload.sha256Hex(for: orig2),
                SyncPayload.sha256Hex(for: orig3)
            ]
        )

        // 接收端 .received 語義不變（即使接收端關閉自然修姿）
        XCTAssertEqual(setup.receiverLibrary.photos.count, 4)
        XCTAssertEqual(setup.receiverLibrary.photos[1].processedOrigin, .received)
        setup.receiverLibrary.setOption(photo: setup.receiverLibrary.photos[1].id, option: .pose, value: false)
        XCTAssertNotNil(setup.receiverLibrary.photos[1].defaultProcessedFilename(masterEnabled: true))
        XCTAssertNil(setup.receiverLibrary.photos[1].defaultProcessedFilename(masterEnabled: false))

        await senderProbe.assertIdle()
    }

    private func waitUntil(
        timeout: Duration = .seconds(3),
        _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
