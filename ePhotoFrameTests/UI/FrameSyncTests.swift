import XCTest
@testable import ePhotoFrame

@MainActor
final class FrameSyncTests: XCTestCase {
    private var network: LoopbackNearbyNetwork!
    private var sender: FrameSync!
    private var receiver: FrameSync!
    private var player: SlideshowController!
    private var library: LibraryStore!

    override func setUp() async throws {
        network = LoopbackNearbyNetwork()
        player = SlideshowController(clock: MockSlideshowClock())
        library = try makeTestLibrary()
        sender = FrameSync(
            library: try makeTestLibrary(), player: SlideshowController(clock: MockSlideshowClock()),
            adapter: network.senderEndpoint, cloud: FakeSyncTransport(kind: .iCloudDrive)
        )
        receiver = FrameSync(
            library: library, player: player,
            adapter: network.receiverEndpoint, cloud: FakeSyncTransport(kind: .iCloudDrive)
        )
        receiver.setVisibility(true)
    }

    override func tearDown() async throws {
        sender?.nearby.disconnect()
        receiver?.nearby.disconnect()
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func invite(context: Data?) {
        network.senderEndpoint.invitePeer(id: network.receiverEndpoint.peerID, context: context, timeout: 3)
    }

    func testInvitationsWithoutValidCountAreRejectedBeforePresentation() async throws {
        let invalid: [Data?] = [nil, Data(), Data("0".utf8), Data("-1".utf8), Data("\"2\"".utf8)]
        for context in invalid { invite(context: context) }
        invite(context: Data("2".utf8))
        try await waitFor { receiver.invitation != nil }
        XCTAssertEqual(network.invitationResponses, Array(repeating: false, count: invalid.count))
        XCTAssertEqual(receiver.sync.pendingInvitations.count, 1)
        let valid = try XCTUnwrap(receiver.invitation)
        XCTAssertEqual(receiver.count(for: valid), 2)
        receiver.setVisibility(false)
        XCTAssertFalse(receiver.nearby.isAdvertising)
        XCTAssertEqual(network.invitationResponses.last, false)
        XCTAssertNil(receiver.count(for: valid))
        receiver.accept(valid)
        XCTAssertNil(receiver.receipt)
    }

    func testImportRequiresAcceptanceAndStopsAtInvitedCount() async throws {
        let receive = try XCTUnwrap(receiver.nearby.onReceivePhoto)
        let first = TestFixtures.receivedPhoto()
        invite(context: Data("1".utf8))
        try await waitFor { receiver.invitation != nil }
        XCTAssertFalse(receive(first).isAccepted)
        XCTAssertTrue(library.photos.isEmpty)
        XCTAssertEqual(player.photoCount, 0)

        receiver.accept(try XCTUnwrap(receiver.invitation))
        XCTAssertEqual(network.invitationResponses, [true])
        XCTAssertFalse(receiver.nearby.isAdvertising)
        XCTAssertTrue(receive(first).isAccepted)
        XCTAssertEqual(receiver.receipt?.accepted, 1)
        XCTAssertEqual(receiver.receipt?.finished, true)
        XCTAssertFalse(receive(TestFixtures.receivedPhoto()).isAccepted)
        XCTAssertEqual(library.photos.count, 1)
        XCTAssertEqual(player.photoCount, 1)
        receiver.closeReceipt()
        XCTAssertTrue(receiver.nearby.isAdvertising)
        XCTAssertNil(receiver.receipt)
        XCTAssertFalse(receive(TestFixtures.receivedPhoto()).isAccepted)
    }

    func testPartialNearbyACKAndDisconnectRetryOnlyUnconfirmedPhotosWithFreshInvitation() async throws {
        let source = sender.sync.libraryStore
        let photos = try source.add(imageDataList: [
            TestFixtures.makeImageData(width: 64, height: 48, color: .red),
            TestFixtures.makeImageData(width: 64, height: 48, color: .green),
            TestFixtures.makeImageData(width: 64, height: 48, color: .blue)
        ])
        let plan = TestFixtures.localPlan(for: source)
        plan.useOriginals()
        let delivery = Delivery()
        network.disconnectAfterResourceSendCount = 2
        sender.sync.startNearbyBrowsing()
        try await waitFor { !sender.peers.isEmpty }
        delivery.select(.nearbyPeer(try XCTUnwrap(sender.peers.first)), photos: photos)
        try await sendAndAccept(delivery, plan: plan, count: 3)
        try await waitFor { receiver.receipt?.error != nil }
        XCTAssertEqual(receiver.receipt?.accepted, 1)
        XCTAssertEqual(receiver.receipt?.finished, true)
        XCTAssertEqual(delivery.confirmed, 1)
        XCTAssertEqual(delivery.remaining, photos.dropFirst().map(\.id))
        XCTAssertNotNil(delivery.error)
        XCTAssertFalse(delivery.fullyConfirmed)
        XCTAssertFalse(sender.sendingNearby)
        XCTAssertEqual(player.photoCount, 1)

        receiver.closeReceipt()
        network.disconnectAfterResourceSendCount = nil
        sender.sync.startNearbyBrowsing()
        try await waitFor { !sender.peers.isEmpty }
        try await sendAndAccept(delivery, plan: plan, count: 2)
        XCTAssertEqual(network.invitationResponses, [true, true])
        XCTAssertEqual(delivery.confirmed, 3)
        XCTAssertTrue(delivery.fullyConfirmed)
        XCTAssertTrue(delivery.remaining.isEmpty)
        XCTAssertEqual(receiver.receipt?.accepted, 2)
        XCTAssertNil(receiver.receipt?.error)
        XCTAssertEqual(player.photoCount, 3)
        XCTAssertEqual(network.sentResourceNames.filter { $0.contains(photos[0].id.uuidString) }.count, 1)
    }

    private func sendAndAccept(_ delivery: Delivery, plan: SendPlan, count: Int) async throws {
        let session = try XCTUnwrap(sender)
        let sentBefore = network.sentControlEvents
        async let sending: Void = delivery.send(plan: plan, session: session)
        do {
            try await waitFor { receiver.invitation != nil }
            let invitation = try XCTUnwrap(receiver.invitation)
            XCTAssertEqual(receiver.count(for: invitation), count)
            XCTAssertEqual(network.sentControlEvents, sentBefore)
            XCTAssertNil(receiver.receipt)
            receiver.accept(invitation)
        } catch {
            session.nearby.disconnect()
            throw error
        }
        await sending
    }
}
