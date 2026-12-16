import XCTest
@testable import ePhotoFrame

@MainActor
final class SyncCoordinatorTests: XCTestCase {
    private var tempDir: URL!
    private var storage: PhotoStorage!
    private var libraryStore: LibraryStore!
    private var slideshowController: SlideshowController!

    override func setUp() async throws {
        tempDir = try TestFixtures.makeTemporaryDirectory(prefix: "SyncCoordinatorTests")
        storage = PhotoStorage(baseDirectory: tempDir)
        libraryStore = LibraryStore(storage: storage)
        slideshowController = SlideshowController(clock: MockSlideshowClock())
    }

    override func tearDown() async throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testSeparatedSyncStatesAreDistinctAndReachable() async throws {
        let img = TestFixtures.makeImageData(width: 400, height: 300, color: .systemIndigo)
        _ = try libraryStore.add(imageDataList: [img])

        let fakeICloud = FakeSyncTransport(kind: .iCloudDrive, availability: .available)
        let fakeNearby = FakeSyncTransport(kind: .nearby, availability: .available)

        let coordinator = SyncCoordinator(
            libraryStore: libraryStore,
            slideshowController: slideshowController,
            iCloudTransport: fakeICloud,
            nearbyTransport: fakeNearby,
            deviceNameProvider: { "我的 iPhone" }
        )

        // 1. 初始未設定
        XCTAssertEqual(coordinator.iCloudState, .unconfigured)
        XCTAssertEqual(coordinator.nearbyState, .unconfigured)

        // 2. 不可用（附原因）
        fakeICloud.availability = .unavailable(reason: "模擬器無 iCloud 權限")
        await coordinator.refreshAvailability()
        XCTAssertEqual(coordinator.iCloudState, .unavailable(reason: "模擬器無 iCloud 權限"))

        // 3. 排隊 & 傳送中（進度）& 已上載 iCloud（絕不等於對方已收到）
        fakeICloud.availability = .available
        fakeICloud.sendHandler = { batch, _ in
            fakeICloud.emitEvent(.progress(SyncProgress(
                completedItems: 0,
                totalItems: batch.stagedPhotos.count,
                currentPhotoID: batch.stagedPhotos.first?.item.photoID,
                currentFilename: batch.stagedPhotos.first?.item.filename
            )))
            return .uploadedToICloud(photoCount: batch.stagedPhotos.count, uploadedAt: Date(timeIntervalSince1970: 1000))
        }
        let iCloudResult = await coordinator.send(via: .iCloudDrive)
        XCTAssertEqual(iCloudResult, .uploadedToICloud(photoCount: 1, uploadedAt: Date(timeIntervalSince1970: 1000)))
        if case .confirmedByPeer = coordinator.iCloudState {
            XCTFail("iCloud state must never report confirmedByPeer")
        }

        // 4. 對方已確認收到
        let targetPeer = SyncPeer(id: "ipad-1", displayName: "客廳的 iPad")
        let nearbyResult = await coordinator.send(via: .nearby, to: .nearbyPeer(targetPeer))
        if case .confirmedByPeer(let peerName, let count, _) = nearbyResult {
            XCTAssertEqual(peerName, "客廳的 iPad")
            XCTAssertEqual(count, 1)
        } else {
            XCTFail("Expected confirmedByPeer, got \(nearbyResult)")
        }

        // 5. 失敗（附原因與可重試清單）
        let photoID = libraryStore.photos[0].id
        fakeNearby.sendHandler = { batch, _ in
            let failed = SyncFailedItem(
                photoID: photoID,
                filename: batch.stagedPhotos[0].item.filename,
                reason: "連線中斷"
            )
            return .failed(reason: "傳送失敗", failures: [failed], succeededPhotoIDs: [])
        }
        let failedResult = await coordinator.send(via: .nearby, to: .nearbyPeer(targetPeer))
        XCTAssertEqual(failedResult.retryablePhotoIDs, [photoID])
        XCTAssertTrue(coordinator.canRetry(via: .nearby))
    }

    func testIdempotentImportUpdatesSlideshowImmediatelyAndSurvivesRestart() throws {
        let fakeNearby = FakeSyncTransport(kind: .nearby)
        let coordinator = SyncCoordinator(
            libraryStore: libraryStore,
            slideshowController: slideshowController,
            transport: fakeNearby
        )
        XCTAssertEqual(slideshowController.photoCount, 0)

        let syncPhotoID = UUID()
        let originalBytes = TestFixtures.makeImageData(width: 400, height: 300, color: .systemOrange)
        let originalSHA = SyncPayload.sha256Hex(for: originalBytes)
        let item1 = SyncPhotoItem(
            photoID: syncPhotoID,
            version: 1,
            variant: .original,
            sha256: originalSHA,
            filename: "\(syncPhotoID.uuidString).jpg",
            byteCount: originalBytes.count
        )
        let payload1 = SyncPayload(
            transferID: UUID(),
            senderDeviceName: "iPhone",
            items: [item1]
        )

        // 第一次匯入：新增相片並即時更新輪播數量
        let outcome1 = fakeNearby.simulateReceive(SyncReceivedPhoto(
            payload: payload1,
            item: item1,
            data: originalBytes,
            source: .nearby
        ))
        guard case .importedNew(let localPhotoID) = outcome1 else {
            return XCTFail("Expected importedNew, got \(outcome1)")
        }
        XCTAssertEqual(libraryStore.photos.count, 1)
        XCTAssertEqual(slideshowController.photoCount, 1)

        // 同一 ID、同一 SHA 再次匯入（即使不同 transferID）：必須 idempotent 唔重複
        let duplicatePayload = SyncPayload(
            transferID: UUID(),
            senderDeviceName: "iPhone",
            items: [item1]
        )
        let outcome2 = fakeNearby.simulateReceive(SyncReceivedPhoto(
            payload: duplicatePayload,
            item: item1,
            data: originalBytes,
            source: .iCloudDrive
        ))
        XCTAssertEqual(outcome2, .duplicateSkipped)
        XCTAssertEqual(coordinator.lastImportedPhotoCount, 1)
        XCTAssertEqual(libraryStore.photos.count, 1)
        XCTAssertEqual(slideshowController.photoCount, 1)

        // 模擬 App 重開（重新建立 LibraryStore、SlideshowController 同 SyncCoordinator）再匯入同 id 同 sha
        let restartedStorage = PhotoStorage(baseDirectory: tempDir)
        let restartedLibrary = LibraryStore(storage: restartedStorage)
        let restartedSlideshow = SlideshowController(clock: MockSlideshowClock())
        restartedSlideshow.updatePhotoCount(restartedLibrary.photos.count)
        let restartedCoordinator = SyncCoordinator(
            libraryStore: restartedLibrary,
            slideshowController: restartedSlideshow,
            transport: FakeSyncTransport(kind: .nearby)
        )
        let outcomeAfterRestart = restartedCoordinator.importReceivedPhoto(SyncReceivedPhoto(
            payload: duplicatePayload,
            item: item1,
            data: originalBytes,
            source: .nearby
        ))
        XCTAssertEqual(outcomeAfterRestart, .duplicateSkipped)
        XCTAssertEqual(restartedLibrary.photos.count, 1)
        XCTAssertEqual(restartedSlideshow.photoCount, 1)

        // 同 ID 但不同 SHA 的處理版本到達：就地更新現有相片，唔會新增重複相片
        let processedBytes = TestFixtures.makeImageData(width: 640, height: 480, color: .systemPink)
        let processedSHA = SyncPayload.sha256Hex(for: processedBytes)
        let itemProcessed = SyncPhotoItem(
            photoID: syncPhotoID,
            version: 2,
            variant: .processed,
            sha256: processedSHA,
            filename: "\(syncPhotoID.uuidString)-proc.jpg",
            byteCount: processedBytes.count
        )
        let outcomeUpdated = restartedCoordinator.importReceivedPhoto(SyncReceivedPhoto(
            payload: SyncPayload(senderDeviceName: "iPhone", items: [itemProcessed]),
            item: itemProcessed,
            data: processedBytes,
            source: .nearby
        ))
        XCTAssertEqual(outcomeUpdated, .updatedExisting(localPhotoID: localPhotoID))
        XCTAssertEqual(restartedLibrary.photos.count, 1)
        XCTAssertNotNil(restartedLibrary.photos.first?.processedFilename)
        XCTAssertEqual(restartedLibrary.photos.first?.processedFingerprint, processedSHA)

        // 匯入第 2 張新相片：輪播數量即時變為 2
        let secondID = UUID()
        let secondBytes = TestFixtures.makeImageData(width: 500, height: 375, color: .systemGreen)
        let secondItem = SyncPhotoItem(
            photoID: secondID,
            variant: .original,
            sha256: SyncPayload.sha256Hex(for: secondBytes),
            filename: "\(secondID.uuidString).jpg",
            byteCount: secondBytes.count
        )
        let outcomeSecond = restartedCoordinator.importReceivedPhoto(SyncReceivedPhoto(
            payload: SyncPayload(senderDeviceName: "iPhone", items: [secondItem]),
            item: secondItem,
            data: secondBytes,
            source: .nearby
        ))
        if case .importedNew = outcomeSecond {
            XCTAssertEqual(restartedLibrary.photos.count, 2)
            XCTAssertEqual(restartedSlideshow.photoCount, 2)
        } else {
            XCTFail("Expected second photo importedNew, got \(outcomeSecond)")
        }
    }

    func testImportRejectsSHAMismatchAndInvalidImageBytes() throws {
        let coordinator = SyncCoordinator(
            libraryStore: libraryStore,
            slideshowController: slideshowController,
            transport: FakeSyncTransport(kind: .nearby)
        )

        let bytes = TestFixtures.makeImageData(width: 300, height: 200, color: .blue)
        let wrongSHA = String(repeating: "a", count: 64)
        let badItem = SyncPhotoItem(
            photoID: UUID(),
            variant: .original,
            sha256: wrongSHA,
            filename: "tampered.jpg",
            byteCount: bytes.count
        )
        let shaOutcome = coordinator.importReceivedPhoto(SyncReceivedPhoto(
            payload: SyncPayload(senderDeviceName: "iPhone", items: [badItem]),
            item: badItem,
            data: bytes,
            source: .nearby
        ))
        if case .rejected = shaOutcome {
            XCTAssertEqual(libraryStore.photos.count, 0)
            XCTAssertEqual(slideshowController.photoCount, 0)
        } else {
            XCTFail("Expected SHA mismatch rejection")
        }

        let garbage = Data("not-an-image".utf8)
        let garbageItem = SyncPhotoItem(
            photoID: UUID(),
            variant: .original,
            sha256: SyncPayload.sha256Hex(for: garbage),
            filename: "bad.jpg",
            byteCount: garbage.count
        )
        let invalidImgOutcome = coordinator.importReceivedPhoto(SyncReceivedPhoto(
            payload: SyncPayload(senderDeviceName: "iPhone", items: [garbageItem]),
            item: garbageItem,
            data: garbage,
            source: .nearby
        ))
        if case .rejected = invalidImgOutcome {
            XCTAssertEqual(libraryStore.photos.count, 0)
        } else {
            XCTFail("Expected invalid image rejection")
        }
    }

    func testOnPhotoConfirmedForwardsTransportEventWithKindAndMetadata() async throws {
        let fakeICloud = FakeSyncTransport(kind: .iCloudDrive)
        let fakeNearby = FakeSyncTransport(kind: .nearby)

        let coordinator = SyncCoordinator(
            libraryStore: libraryStore,
            slideshowController: slideshowController,
            iCloudTransport: fakeICloud,
            nearbyTransport: fakeNearby
        )

        var received: [(kind: SyncTransportKind, transferID: UUID, photoID: UUID, sha256: String)] = []
        coordinator.onPhotoConfirmed = { kind, transferID, photoID, sha256 in
            received.append((kind, transferID, photoID, sha256))
        }

        let transfer1 = UUID()
        let photo1 = UUID()
        let sha1 = String(repeating: "a", count: 64)
        fakeNearby.emitEvent(.progress(SyncProgress(completedItems: 0, totalItems: 1, currentPhotoID: photo1)))
        XCTAssertTrue(received.isEmpty)

        fakeNearby.emitEvent(.photoConfirmed(transferID: transfer1, photoID: photo1, sha256: sha1))

        let transfer2 = UUID()
        let photo2 = UUID()
        let sha2 = String(repeating: "b", count: 64)
        fakeICloud.emitEvent(.photoConfirmed(transferID: transfer2, photoID: photo2, sha256: sha2))

        XCTAssertEqual(received.count, 2)
        XCTAssertEqual(received[0].kind, .nearby)
        XCTAssertEqual(received[0].transferID, transfer1)
        XCTAssertEqual(received[0].photoID, photo1)
        XCTAssertEqual(received[0].sha256, sha1)
        XCTAssertEqual(received[1].kind, .iCloudDrive)
        XCTAssertEqual(received[1].transferID, transfer2)
        XCTAssertEqual(received[1].photoID, photo2)
        XCTAssertEqual(received[1].sha256, sha2)
    }

    func testCoordinatorForwardsRealNearbyPhotoConfirmedInOrder() async throws {
        let img1 = TestFixtures.makeImageData(width: 400, height: 300, color: .systemPink)
        let img2 = TestFixtures.makeImageData(width: 400, height: 300, color: .systemTeal)
        let added = try libraryStore.add(imageDataList: [img1, img2])

        let receiverDir = try TestFixtures.makeTemporaryDirectory(prefix: "CoordReceiver")
        defer { try? FileManager.default.removeItem(at: receiverDir) }
        let receiverLibrary = LibraryStore(storage: PhotoStorage(baseDirectory: receiverDir))

        let network = LoopbackNearbyNetwork()
        let senderNearby = NearbySync(linkAdapter: network.senderEndpoint, invitationTimeout: 2.0, ackTimeout: 2.0)
        let receiverNearby = NearbySync(linkAdapter: network.receiverEndpoint, invitationTimeout: 2.0, ackTimeout: 2.0)

        let senderCoordinator = SyncCoordinator(
            libraryStore: libraryStore,
            transport: senderNearby,
            deviceNameProvider: { "我的 iPhone" }
        )
        let receiverCoordinator = SyncCoordinator(
            libraryStore: receiverLibrary,
            transport: receiverNearby
        )

        var forwarded: [(kind: SyncTransportKind, transferID: UUID, photoID: UUID, sha256: String)] = []
        senderCoordinator.onPhotoConfirmed = { kind, transferID, photoID, sha256 in
            forwarded.append((kind, transferID, photoID, sha256))
        }

        receiverNearby.startAdvertising()
        senderNearby.startBrowsing()
        try await Task.sleep(nanoseconds: 30_000_000)

        let targetPeer = try XCTUnwrap(senderCoordinator.discoveredPeers.first)
        let sendTask = Task {
            await senderCoordinator.send(via: .nearby, to: .nearbyPeer(targetPeer))
        }

        let deadline = Date().addingTimeInterval(2.0)
        while receiverCoordinator.pendingInvitation == nil && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let invitation = try XCTUnwrap(receiverCoordinator.pendingInvitation)
        receiverCoordinator.acceptInvitation(id: invitation.id)

        let outcome = await sendTask.value
        guard case .confirmedByPeer(_, let count, _) = outcome else {
            return XCTFail("Expected .confirmedByPeer, got \(outcome)")
        }
        XCTAssertEqual(count, 2)
        XCTAssertEqual(forwarded.count, 2)
        XCTAssertTrue(forwarded.allSatisfy { $0.kind == .nearby })
        XCTAssertEqual(forwarded.map(\.photoID), added.map(\.id))
        XCTAssertEqual(forwarded[0].transferID, forwarded[1].transferID)
        XCTAssertEqual(forwarded[0].sha256, SyncPayload.sha256Hex(for: img1))
        XCTAssertEqual(forwarded[1].sha256, SyncPayload.sha256Hex(for: img2))
    }

    func testReceivedProcessedPhotoMarksOriginReceivedAndBecomesDefaultPlaybackAndSendVariant() async throws {
        let fakeNearby = FakeSyncTransport(kind: .nearby)
        let coordinator = SyncCoordinator(
            libraryStore: libraryStore,
            slideshowController: slideshowController,
            transport: fakeNearby,
            deviceNameProvider: { "客廳的 iPad" }
        )

        // 1. 收到全新 processed 相片（importAsNew，尺寸 <= 320 以便同時驗證 FrameCanvas 與 320px 縮圖）
        let directID = UUID()
        let directBytes = TestFixtures.makeImageData(width: 240, height: 180, color: .systemTeal, format: .png)
        let directSHA = SyncPayload.sha256Hex(for: directBytes)
        let directItem = SyncPhotoItem(
            photoID: directID,
            version: 2,
            variant: .processed,
            sha256: directSHA,
            filename: "\(directID.uuidString)-proc.png",
            byteCount: directBytes.count
        )
        let directOutcome = fakeNearby.simulateReceive(SyncReceivedPhoto(
            payload: SyncPayload(senderDeviceName: "iPhone", items: [directItem]),
            item: directItem,
            data: directBytes,
            source: .nearby
        ))
        guard case .importedNew(let localDirectID) = directOutcome else {
            return XCTFail("Expected importedNew, got \(directOutcome)")
        }

        // 2. 先收到原相、再收到 processed 更新（updateExisting）
        let pairedID = UUID()
        let origBytes = TestFixtures.makeImageData(width: 160, height: 120, color: .systemRed, format: .png)
        let origItem = SyncPhotoItem(
            photoID: pairedID,
            version: 1,
            variant: .original,
            sha256: SyncPayload.sha256Hex(for: origBytes),
            filename: "\(pairedID.uuidString).png",
            byteCount: origBytes.count
        )
        _ = fakeNearby.simulateReceive(SyncReceivedPhoto(
            payload: SyncPayload(senderDeviceName: "iPhone", items: [origItem]),
            item: origItem,
            data: origBytes,
            source: .nearby
        ))

        let updatedBytes = TestFixtures.makeImageData(width: 280, height: 210, color: .systemYellow, format: .png)
        let updatedSHA = SyncPayload.sha256Hex(for: updatedBytes)
        let updatedItem = SyncPhotoItem(
            photoID: pairedID,
            version: 2,
            variant: .processed,
            sha256: updatedSHA,
            filename: "\(pairedID.uuidString)-proc.png",
            byteCount: updatedBytes.count
        )
        let updateOutcome = fakeNearby.simulateReceive(SyncReceivedPhoto(
            payload: SyncPayload(senderDeviceName: "iPhone", items: [updatedItem]),
            item: updatedItem,
            data: updatedBytes,
            source: .nearby
        ))
        guard case .updatedExisting(let localPairedID) = updateOutcome else {
            return XCTFail("Expected updatedExisting, got \(updateOutcome)")
        }

        XCTAssertEqual(libraryStore.photos.count, 2)
        XCTAssertEqual(slideshowController.photoCount, 2)

        // 即使本機關閉修姿項目，.received 仍作為預設播放與預設傳送版本
        libraryStore.setOption(photo: localDirectID, option: .pose, value: false)
        libraryStore.setOption(photo: localPairedID, option: .pose, value: false)

        for (photo, expectedWidth, expectedSHA) in [
            (libraryStore.photos[0], 240, directSHA),
            (libraryStore.photos[1], 280, updatedSHA)
        ] {
            XCTAssertEqual(photo.processedOrigin, .received)
            XCTAssertEqual(photo.defaultProcessedFilename(masterEnabled: true), photo.processedFilename)
            XCTAssertEqual(FrameCanvas.processedFilename(for: photo, masterEnabled: true), photo.processedFilename)

            let frameImage = await FrameCanvas.makeRequest(for: photo, masterEnabled: true, pixels: 512).load(from: storage)
            XCTAssertEqual(frameImage?.width, expectedWidth)

            let thumbImage = await EditorPreview.thumbnail(photo, showCurrentEdit: true, storage: storage)
            XCTAssertEqual(thumbImage?.width, expectedWidth)

            let preview = await EditorPreview.load(photo, masterEnabled: true, storage: storage)
            XCTAssertTrue(preview.matchesSettings)
            XCTAssertEqual(preview.result, .reusedCached)

            let batch = try SyncPayloadBuilder.prepareBatch(from: libraryStore, photoIDs: [photo.id])
            XCTAssertEqual(batch.payload.items.first?.variant, .processed)
            XCTAssertEqual(batch.payload.items.first?.sha256, expectedSHA)
        }

        // 重載相庫後 .received 來源仍持久化；關閉 masterEnabled 才回落原相
        let reloaded = LibraryStore(storage: PhotoStorage(baseDirectory: tempDir))
        XCTAssertEqual(reloaded.photos.map(\.processedOrigin), [.received, .received])
        reloaded.setMaster(false)
        let pausedBatch = try SyncPayloadBuilder.prepareBatch(from: reloaded)
        XCTAssertEqual(pausedBatch.payload.items.map(\.variant), [.original, .original])
        XCTAssertNil(FrameCanvas.processedFilename(for: reloaded.photos[1], masterEnabled: false))
        _ = coordinator
    }
}
