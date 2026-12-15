import MultipeerConnectivity
import XCTest
@testable import ePhotoFrame

@MainActor
final class NearbySyncTests: XCTestCase {
    private var senderDir: URL!
    private var receiverDir: URL!
    private var senderLibrary: LibraryStore!
    private var receiverLibrary: LibraryStore!
    private var receiverSlideshow: SlideshowController!

    override func setUp() async throws {
        senderDir = try TestFixtures.makeTemporaryDirectory(prefix: "NearbySender")
        receiverDir = try TestFixtures.makeTemporaryDirectory(prefix: "NearbyReceiver")
        senderLibrary = LibraryStore(storage: PhotoStorage(baseDirectory: senderDir))
        receiverLibrary = LibraryStore(storage: PhotoStorage(baseDirectory: receiverDir))
        receiverSlideshow = SlideshowController(clock: MockSlideshowClock())
    }

    override func tearDown() async throws {
        for dir in [senderDir, receiverDir] {
            if let dir {
                try? FileManager.default.removeItem(at: dir)
            }
        }
    }

    func testEncryptionPreferenceIsRequiredAndServiceTypeMatchesInfoPlist() throws {
        XCTAssertEqual(NearbySync.serviceType, "epf-sync")
        XCTAssertEqual(NearbySync.requiredEncryptionPreference, .required)
        XCTAssertEqual(NearbySync.defaultInvitationTimeout, 60.0)

        let adapter = MultipeerNearbyLinkAdapter(displayName: "測試相框")
        XCTAssertEqual(adapter.encryptionPreference, .required)
        XCTAssertEqual(adapter.mcSession.encryptionPreference, .required)
        XCTAssertEqual(adapter.serviceType, "epf-sync")

        let nearbySync = NearbySync(linkAdapter: adapter)
        XCTAssertEqual(nearbySync.encryptionPreference, .required)
        nearbySync.disconnect()

        let appBundle = Bundle(for: NearbySync.self)
        let bonjourServices = appBundle.infoDictionary?["NSBonjourServices"] as? [String] ?? []
        XCTAssertTrue(bonjourServices.contains("_epf-sync._tcp"))
        XCTAssertTrue(bonjourServices.contains("_epf-sync._udp"))

        let localNetworkDesc = appBundle.infoDictionary?["NSLocalNetworkUsageDescription"] as? String ?? ""
        XCTAssertFalse(localNetworkDesc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    func testRejectInvitationCausesZeroTransfer() async throws {
        let img = TestFixtures.makeImageData(width: 400, height: 300, color: .systemBlue)
        _ = try senderLibrary.add(imageDataList: [img])

        let network = LoopbackNearbyNetwork()
        let senderNearby = NearbySync(linkAdapter: network.senderEndpoint, invitationTimeout: 2.0, ackTimeout: 1.0)
        let receiverNearby = NearbySync(linkAdapter: network.receiverEndpoint, invitationTimeout: 2.0, ackTimeout: 1.0)

        let senderCoordinator = SyncCoordinator(
            libraryStore: senderLibrary,
            transport: senderNearby,
            deviceNameProvider: { "我的 iPhone" }
        )
        let receiverCoordinator = SyncCoordinator(
            libraryStore: receiverLibrary,
            slideshowController: receiverSlideshow,
            transport: receiverNearby
        )

        receiverNearby.startAdvertising()
        senderNearby.startBrowsing()
        try await Task.sleep(nanoseconds: 30_000_000)

        let targetPeer = try XCTUnwrap(senderCoordinator.discoveredPeers.first)
        let sendTask = Task {
            await senderCoordinator.send(via: .nearby, to: .nearbyPeer(targetPeer))
        }

        // 等待接收端收到 pendingInvitation
        try await waitUntil { receiverCoordinator.pendingInvitation != nil }
        let invitation = try XCTUnwrap(receiverCoordinator.pendingInvitation)
        XCTAssertEqual(invitation.peerDisplayName, "我的 iPhone")

        // 接收端拒絕邀請
        receiverCoordinator.rejectInvitation(id: invitation.id)
        XCTAssertNil(receiverCoordinator.pendingInvitation)

        let result = await sendTask.value
        guard case .failed(_, let retryable, let succeeded) = result else {
            return XCTFail("Expected .failed after invitation rejection, got \(result)")
        }
        XCTAssertTrue(succeeded.isEmpty)
        XCTAssertEqual(retryable.count, 1)
        XCTAssertTrue(network.sentControlEvents.isEmpty)
        XCTAssertTrue(network.sentResourceNames.isEmpty)
        XCTAssertEqual(receiverLibrary.photos.count, 0)
        XCTAssertEqual(receiverSlideshow.photoCount, 0)
    }

    func testUnansweredInvitationTimesOutAndTransfersNothing() async throws {
        let img = TestFixtures.makeImageData(width: 400, height: 300, color: .systemMint)
        _ = try senderLibrary.add(imageDataList: [img])

        let network = LoopbackNearbyNetwork()
        let senderNearby = NearbySync(linkAdapter: network.senderEndpoint, invitationTimeout: 0.15, ackTimeout: 1.0)
        let receiverNearby = NearbySync(linkAdapter: network.receiverEndpoint, invitationTimeout: 0.15, ackTimeout: 1.0)

        let senderCoordinator = SyncCoordinator(libraryStore: senderLibrary, transport: senderNearby)
        let receiverCoordinator = SyncCoordinator(
            libraryStore: receiverLibrary,
            slideshowController: receiverSlideshow,
            transport: receiverNearby
        )

        receiverNearby.startAdvertising()
        senderNearby.startBrowsing()
        try await Task.sleep(nanoseconds: 30_000_000)

        let targetPeer = try XCTUnwrap(senderCoordinator.discoveredPeers.first)
        let result = await senderCoordinator.send(via: .nearby, to: .nearbyPeer(targetPeer))

        guard case .failed = result else {
            return XCTFail("Expected .failed on invitation timeout, got \(result)")
        }
        try await waitUntil { receiverCoordinator.pendingInvitation == nil }
        XCTAssertTrue(network.sentResourceNames.isEmpty)
        XCTAssertEqual(receiverLibrary.photos.count, 0)
    }

    func testManifestFirstThenSendResourceUpdatesProgressVerifiesSHAAndAcks() async throws {
        let img1 = TestFixtures.makeImageData(width: 400, height: 300, color: .red)
        let img2 = TestFixtures.makeImageData(width: 500, height: 375, color: .green)
        _ = try senderLibrary.add(imageDataList: [img1, img2])

        let network = LoopbackNearbyNetwork()
        let senderNearby = NearbySync(linkAdapter: network.senderEndpoint, invitationTimeout: 2.0, ackTimeout: 2.0)
        let receiverNearby = NearbySync(linkAdapter: network.receiverEndpoint, invitationTimeout: 2.0, ackTimeout: 2.0)

        let senderCoordinator = SyncCoordinator(
            libraryStore: senderLibrary,
            transport: senderNearby,
            deviceNameProvider: { "我的 iPhone" }
        )
        let receiverCoordinator = SyncCoordinator(
            libraryStore: receiverLibrary,
            slideshowController: receiverSlideshow,
            transport: receiverNearby
        )

        receiverNearby.startAdvertising()
        senderNearby.startBrowsing()
        try await Task.sleep(nanoseconds: 30_000_000)

        let targetPeer = try XCTUnwrap(senderCoordinator.discoveredPeers.first)
        let sendTask = Task {
            await senderCoordinator.send(via: .nearby, to: .nearbyPeer(targetPeer))
        }

        try await waitUntil { receiverCoordinator.pendingInvitation != nil }
        let invitation = try XCTUnwrap(receiverCoordinator.pendingInvitation)
        receiverCoordinator.acceptInvitation(id: invitation.id)

        let result = await sendTask.value
        guard case .confirmedByPeer(let peerName, let count, _) = result else {
            return XCTFail("Expected .confirmedByPeer, got \(result)")
        }
        XCTAssertEqual(peerName, "客廳的 iPad")
        XCTAssertEqual(count, 2)
        XCTAssertEqual(receiverLibrary.photos.count, 2)
        XCTAssertEqual(receiverSlideshow.photoCount, 2)

        // 確認順序：先 manifest，再逐張 resource + ack
        XCTAssertEqual(network.sentControlEvents.first, "manifest")
        let ackEvents = network.sentControlEvents.filter { $0.hasPrefix("ack:") }
        XCTAssertEqual(ackEvents.count, 2)
        XCTAssertTrue(ackEvents.allSatisfy { $0.hasSuffix(":true") })
    }

    func testSHAMismatchIsRejectedByReceiverAndReportedAsFailed() async throws {
        let img = TestFixtures.makeImageData(width: 400, height: 300, color: .yellow)
        _ = try senderLibrary.add(imageDataList: [img])

        let network = LoopbackNearbyNetwork()
        network.corruptNextResourceCount = 1

        let senderNearby = NearbySync(linkAdapter: network.senderEndpoint, invitationTimeout: 2.0, ackTimeout: 2.0)
        let receiverNearby = NearbySync(linkAdapter: network.receiverEndpoint, invitationTimeout: 2.0, ackTimeout: 2.0)

        let senderCoordinator = SyncCoordinator(libraryStore: senderLibrary, transport: senderNearby)
        let receiverCoordinator = SyncCoordinator(
            libraryStore: receiverLibrary,
            slideshowController: receiverSlideshow,
            transport: receiverNearby
        )

        receiverNearby.startAdvertising()
        senderNearby.startBrowsing()
        try await Task.sleep(nanoseconds: 30_000_000)

        let targetPeer = try XCTUnwrap(senderCoordinator.discoveredPeers.first)
        let sendTask = Task {
            await senderCoordinator.send(via: .nearby, to: .nearbyPeer(targetPeer))
        }

        try await waitUntil { receiverCoordinator.pendingInvitation != nil }
        receiverCoordinator.acceptInvitation(id: receiverCoordinator.pendingInvitation!.id)

        let result = await sendTask.value
        guard case .failed(_, let retryable, let succeeded) = result else {
            return XCTFail("Expected .failed on SHA mismatch, got \(result)")
        }
        XCTAssertTrue(succeeded.isEmpty)
        XCTAssertEqual(retryable.count, 1)
        XCTAssertEqual(receiverLibrary.photos.count, 0)
        XCTAssertEqual(receiverSlideshow.photoCount, 0)
        XCTAssertNotNil(receiverCoordinator.lastReceiveError)
    }

    func testMissingAckDoesNotCountAsSuccess() async throws {
        let img = TestFixtures.makeImageData(width: 400, height: 300, color: .cyan)
        _ = try senderLibrary.add(imageDataList: [img])

        let network = LoopbackNearbyNetwork()
        network.suppressAcks = true

        let senderNearby = NearbySync(linkAdapter: network.senderEndpoint, invitationTimeout: 2.0, ackTimeout: 0.15)
        let receiverNearby = NearbySync(linkAdapter: network.receiverEndpoint, invitationTimeout: 2.0, ackTimeout: 0.15)

        let senderCoordinator = SyncCoordinator(libraryStore: senderLibrary, transport: senderNearby)
        let receiverCoordinator = SyncCoordinator(
            libraryStore: receiverLibrary,
            slideshowController: receiverSlideshow,
            transport: receiverNearby
        )

        receiverNearby.startAdvertising()
        senderNearby.startBrowsing()
        try await Task.sleep(nanoseconds: 30_000_000)

        let targetPeer = try XCTUnwrap(senderCoordinator.discoveredPeers.first)
        let sendTask = Task {
            await senderCoordinator.send(via: .nearby, to: .nearbyPeer(targetPeer))
        }

        try await waitUntil { receiverCoordinator.pendingInvitation != nil }
        receiverCoordinator.acceptInvitation(id: receiverCoordinator.pendingInvitation!.id)

        let result = await sendTask.value
        guard case .failed(_, let retryable, let succeeded) = result else {
            return XCTFail("Expected .failed when ACK is missing, got \(result)")
        }
        XCTAssertTrue(succeeded.isEmpty)
        XCTAssertEqual(retryable.count, 1)
    }

    func testMidTransferDisconnectReportsPartialFailureAndRetriesOnlyFailedItems() async throws {
        let img1 = TestFixtures.makeImageData(width: 300, height: 200, color: .red)
        let img2 = TestFixtures.makeImageData(width: 300, height: 200, color: .green)
        let img3 = TestFixtures.makeImageData(width: 300, height: 200, color: .blue)
        let added = try senderLibrary.add(imageDataList: [img1, img2, img3])

        let network = LoopbackNearbyNetwork()
        // 第 1 張送出並 ACK 成功後，第 2 張傳送時斷線
        network.disconnectAfterResourceSendCount = 2

        let senderNearby = NearbySync(linkAdapter: network.senderEndpoint, invitationTimeout: 2.0, ackTimeout: 1.0)
        let receiverNearby = NearbySync(linkAdapter: network.receiverEndpoint, invitationTimeout: 2.0, ackTimeout: 1.0)

        let senderCoordinator = SyncCoordinator(libraryStore: senderLibrary, transport: senderNearby)
        let receiverCoordinator = SyncCoordinator(
            libraryStore: receiverLibrary,
            slideshowController: receiverSlideshow,
            transport: receiverNearby
        )

        receiverNearby.startAdvertising()
        senderNearby.startBrowsing()
        try await Task.sleep(nanoseconds: 30_000_000)

        let targetPeer = try XCTUnwrap(senderCoordinator.discoveredPeers.first)
        let sendTask = Task {
            await senderCoordinator.send(via: .nearby, to: .nearbyPeer(targetPeer))
        }

        try await waitUntil { receiverCoordinator.pendingInvitation != nil }
        receiverCoordinator.acceptInvitation(id: receiverCoordinator.pendingInvitation!.id)

        let partialResult = await sendTask.value
        guard case .failed(_, let retryable, let succeeded) = partialResult else {
            return XCTFail("Expected partial .failed on mid-transfer disconnect, got \(partialResult)")
        }
        XCTAssertEqual(succeeded, [added[0].id])
        XCTAssertEqual(retryable.map(\.photoID), [added[1].id, added[2].id])
        XCTAssertEqual(receiverLibrary.photos.count, 1)
        XCTAssertEqual(receiverSlideshow.photoCount, 1)
        XCTAssertTrue(senderCoordinator.canRetry(via: .nearby))

        // 恢復連線並只重試失敗嗰 2 張
        network.disconnectAfterResourceSendCount = nil
        network.sentResourceNames.removeAll()

        let retryTask = Task {
            await senderCoordinator.retryFailed(via: .nearby, to: .nearbyPeer(targetPeer))
        }
        try await waitUntil { receiverCoordinator.pendingInvitation != nil }
        receiverCoordinator.acceptInvitation(id: receiverCoordinator.pendingInvitation!.id)

        let retryResult = await retryTask.value
        guard case .confirmedByPeer(_, let retriedCount, _) = retryResult else {
            return XCTFail("Expected retry to succeed with 2 photos, got \(retryResult)")
        }
        XCTAssertEqual(retriedCount, 2)
        XCTAssertEqual(network.sentResourceNames.count, 2)
        XCTAssertEqual(receiverLibrary.photos.count, 3)
        XCTAssertEqual(receiverSlideshow.photoCount, 3)
        XCTAssertFalse(senderCoordinator.canRetry(via: .nearby))
    }

    func testSlowResourceTransferLongerThanAckTimeoutStillConfirmed() async throws {
        let (result, network) = try await runSinglePhotoSend(
            color: .systemOrange,
            ackTimeout: 0.2
        ) { network in
            network.resourceTransferDelay = 0.6
        }

        guard case .confirmedByPeer(let peerName, let count, _) = result else {
            return XCTFail("Expected .confirmedByPeer, got \(result)")
        }
        XCTAssertEqual(peerName, "客廳的 iPad")
        XCTAssertEqual(count, 1)
        XCTAssertEqual(receiverLibrary.photos.count, 1)
        XCTAssertEqual(receiverSlideshow.photoCount, 1)

        let ackEvents = network.sentControlEvents.filter { $0.hasPrefix("ack:") }
        XCTAssertEqual(ackEvents.count, 1)
        XCTAssertTrue(ackEvents.allSatisfy { $0.hasSuffix(":true") })
    }

    func testAckArrivingBeforeSendResourceReturnsIsNotLost() async throws {
        let (result, network) = try await runSinglePhotoSend(
            color: .systemTeal,
            ackTimeout: 0.2
        ) { network in
            network.senderCompletionDelayAfterDelivery = 0.6
        }

        guard case .confirmedByPeer(let peerName, let count, _) = result else {
            return XCTFail("Expected .confirmedByPeer, got \(result)")
        }
        XCTAssertEqual(peerName, "客廳的 iPad")
        XCTAssertEqual(count, 1)
        XCTAssertEqual(receiverLibrary.photos.count, 1)
        XCTAssertEqual(receiverSlideshow.photoCount, 1)

        let ackEvents = network.sentControlEvents.filter { $0.hasPrefix("ack:") }
        XCTAssertEqual(ackEvents.count, 1)
        XCTAssertTrue(ackEvents.allSatisfy { $0.hasSuffix(":true") })
    }

    private func runSinglePhotoSend(
        color: UIColor,
        ackTimeout: TimeInterval,
        configureNetwork: (LoopbackNearbyNetwork) -> Void
    ) async throws -> (SyncState, LoopbackNearbyNetwork) {
        let img = TestFixtures.makeImageData(width: 400, height: 300, color: color)
        _ = try senderLibrary.add(imageDataList: [img])

        let network = LoopbackNearbyNetwork()
        configureNetwork(network)

        let senderNearby = NearbySync(linkAdapter: network.senderEndpoint, invitationTimeout: 2.0, ackTimeout: ackTimeout)
        let receiverNearby = NearbySync(linkAdapter: network.receiverEndpoint, invitationTimeout: 2.0, ackTimeout: ackTimeout)

        let senderCoordinator = SyncCoordinator(
            libraryStore: senderLibrary,
            transport: senderNearby,
            deviceNameProvider: { "我的 iPhone" }
        )
        let receiverCoordinator = SyncCoordinator(
            libraryStore: receiverLibrary,
            slideshowController: receiverSlideshow,
            transport: receiverNearby
        )

        receiverNearby.startAdvertising()
        senderNearby.startBrowsing()
        try await Task.sleep(nanoseconds: 30_000_000)

        let targetPeer = try XCTUnwrap(senderCoordinator.discoveredPeers.first)
        let sendTask = Task {
            await senderCoordinator.send(via: .nearby, to: .nearbyPeer(targetPeer))
        }

        try await waitUntil { receiverCoordinator.pendingInvitation != nil }
        let invitation = try XCTUnwrap(receiverCoordinator.pendingInvitation)
        receiverCoordinator.acceptInvitation(id: invitation.id)

        let result = await sendTask.value
        return (result, network)
    }

    private func waitUntil(
        timeoutSeconds: TimeInterval = 2.0,
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}
