import XCTest
@testable import ePhotoFrame

@MainActor
final class DeliveryTests: XCTestCase {
    private var library: LibraryStore!
    private var cloud: FakeSyncTransport!
    private var session: FrameSync!
    private var delivery: Delivery!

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
    }

    private func originalPlan() -> SendPlan {
        let plan = TestFixtures.localPlan(for: library)
        plan.useOriginals()
        delivery.select(.iCloudDrive, photos: plan.photos)
        return plan
    }

    private func reviewedPlan() async throws -> SendPlan {
        let edited = TestFixtures.makeImageData(width: 64, height: 48, color: .yellow)
        for photo in library.photos {
            let data = try library.storage.loadOriginalData(filename: photo.originalFilename)
            let fingerprint = EnhancementCoordinator.makeFingerprint(
                originalData: data, effectiveOptions: EnhancementOptions(quality: true, expand: false, pose: false)
            )
            let name = try library.storage.saveProcessed(
                data: edited, photoID: photo.id, fingerprint: fingerprint, fileExtension: "jpg"
            )
            library.attachProcessedResult(photoID: photo.id, processedFilename: name, fingerprint: fingerprint)
        }
        let plan = TestFixtures.localPlan(for: library)
        await plan.check()
        XCTAssertEqual(plan.step, .review)
        XCTAssertEqual(plan.reviewPhotos, library.photos)
        delivery.select(.iCloudDrive, photos: plan.photos)
        return plan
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
        plan.originals.insert(plan.photos[1].id)
        plan.chooseDestination()
        await delivery.send(plan: plan, session: session)
        let items = cloud.sentBatches.flatMap(\.payload.items)
        XCTAssertEqual(items.map(\.photoID), plan.photos.map(\.id))
        XCTAssertEqual(items.map(\.variant), [.processed, .original, .processed])
        XCTAssertEqual(items.map(\.version), [2, 1, 2])
        XCTAssertEqual(library.photos, plan.photos)
        XCTAssertTrue(delivery.fullyConfirmed)
    }

    func testMasterOffOrReplacedEditAfterReviewStopsDelivery() async throws {
        let plan = try await reviewedPlan()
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
}
