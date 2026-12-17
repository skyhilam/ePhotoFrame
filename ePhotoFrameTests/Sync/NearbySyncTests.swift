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

    func testForgedPeerAckIsIgnored() async throws {
        let img = TestFixtures.makeImageData(width: 400, height: 300, color: .systemPurple)
        let added = try senderLibrary.add(imageDataList: [img])
        let photoID = added[0].id

        let network = LoopbackNearbyNetwork()
        network.suppressAcks = true

        var capturedPayload: SyncPayload?
        network.onSentManifest = { payload in
            capturedPayload = payload
        }
        network.onResourceBeforeSenderCompletion = { resourceName in
            guard let payload = capturedPayload,
                  let item = payload.items.first(where: { $0.photoID == photoID }) else {
                return
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 50_000_000)
                let forgedAck = NearbyPhotoAck(
                    transferID: payload.transferID,
                    photoID: item.photoID,
                    sha256: item.sha256,
                    accepted: true
                )
                try? network.injectIncomingControlMessage(
                    .ack(forgedAck),
                    fromPeerID: "rogue-peer",
                    toPeerID: network.senderEndpoint.peerID
                )
            }
            _ = resourceName
        }

        let senderNearby = NearbySync(linkAdapter: network.senderEndpoint, invitationTimeout: 2.0, ackTimeout: 0.25)
        let receiverNearby = NearbySync(linkAdapter: network.receiverEndpoint, invitationTimeout: 2.0, ackTimeout: 0.25)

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
        receiverCoordinator.acceptInvitation(id: receiverCoordinator.pendingInvitation!.id)

        let result = await sendTask.value
        guard case .failed(_, let retryable, let succeeded) = result else {
            return XCTFail("Expected .failed when only a forged-peer ACK arrives, got \(result)")
        }
        XCTAssertTrue(succeeded.isEmpty)
        XCTAssertEqual(retryable.map(\.photoID), [photoID])
    }

    func testEarlyForgedPeerAckIsIgnored() async throws {
        let img = TestFixtures.makeImageData(width: 400, height: 300, color: .systemBrown)
        let added = try senderLibrary.add(imageDataList: [img])
        let photoID = added[0].id

        let network = LoopbackNearbyNetwork()
        network.suppressAcks = true
        network.senderCompletionDelayAfterDelivery = 0.25

        var capturedPayload: SyncPayload?
        network.onSentManifest = { payload in
            capturedPayload = payload
        }
        network.onResourceBeforeSenderCompletion = { _ in
            guard let payload = capturedPayload,
                  let item = payload.items.first(where: { $0.photoID == photoID }) else {
                return
            }
            let forgedAck = NearbyPhotoAck(
                transferID: payload.transferID,
                photoID: item.photoID,
                sha256: item.sha256,
                accepted: true
            )
            try? network.injectIncomingControlMessage(
                .ack(forgedAck),
                fromPeerID: "rogue-peer",
                toPeerID: network.senderEndpoint.peerID
            )
        }

        let senderNearby = NearbySync(linkAdapter: network.senderEndpoint, invitationTimeout: 2.0, ackTimeout: 0.2)
        let receiverNearby = NearbySync(linkAdapter: network.receiverEndpoint, invitationTimeout: 2.0, ackTimeout: 0.2)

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
        receiverCoordinator.acceptInvitation(id: receiverCoordinator.pendingInvitation!.id)

        let result = await sendTask.value
        guard case .failed(_, let retryable, let succeeded) = result else {
            return XCTFail("Expected .failed when an early forged-peer ACK arrives, got \(result)")
        }
        XCTAssertTrue(succeeded.isEmpty)
        XCTAssertEqual(retryable.map(\.photoID), [photoID])
    }

    func testForgedPeerAckDoesNotBlockSubsequentValidPeerAck() async throws {
        let img = TestFixtures.makeImageData(width: 400, height: 300, color: .systemCyan)
        let added = try senderLibrary.add(imageDataList: [img])
        let photoID = added[0].id

        let network = LoopbackNearbyNetwork()
        network.senderCompletionDelayAfterDelivery = 0.2

        var capturedPayload: SyncPayload?
        network.onSentManifest = { payload in
            capturedPayload = payload
        }
        network.onResourceBeforeSenderCompletion = { _ in
            guard let payload = capturedPayload,
                  let item = payload.items.first(where: { $0.photoID == photoID }) else {
                return
            }
            let forgedAck = NearbyPhotoAck(
                transferID: payload.transferID,
                photoID: item.photoID,
                sha256: item.sha256,
                accepted: false,
                failureReason: "forged rejection"
            )
            try? network.injectIncomingControlMessage(
                .ack(forgedAck),
                fromPeerID: "rogue-peer",
                toPeerID: network.senderEndpoint.peerID
            )
        }

        let senderNearby = NearbySync(linkAdapter: network.senderEndpoint, invitationTimeout: 2.0, ackTimeout: 0.5)
        let receiverNearby = NearbySync(linkAdapter: network.receiverEndpoint, invitationTimeout: 2.0, ackTimeout: 0.5)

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
        receiverCoordinator.acceptInvitation(id: receiverCoordinator.pendingInvitation!.id)

        let result = await sendTask.value
        guard case .confirmedByPeer(_, let count, _) = result else {
            return XCTFail("Expected .confirmedByPeer after ignoring forged rejection, got \(result)")
        }
        XCTAssertEqual(count, 1)
    }

    func testSendResourceBridgeHandlersExecuteOnBackgroundQueueWithoutTrapAndDeliverProgressOnMainThread() async throws {
        let box = SendResourceStateBox()
        let progress = Progress(totalUnitCount: 100)

        var deliveredFractions: [Double] = []
        var deliveredOnMainThread: [Bool] = []
        let progressDelivered = expectation(description: "progress delivered on main thread")

        let progressHandler = MultipeerNearbyLinkAdapter.makeSendResourceProgressHandler(box: box) { fraction in
            deliveredOnMainThread.append(Thread.isMainThread)
            deliveredFractions.append(fraction)
            progressDelivered.fulfill()
        }
        let completionHandler = MultipeerNearbyLinkAdapter.makeSendResourceCompletionHandler(box: box)

        final class LockedFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false

            func set(_ newValue: Bool) {
                lock.withLock { value = newValue }
            }

            func get() -> Bool {
                lock.withLock { value }
            }
        }

        let observedFromBackground = LockedFlag()
        let transferTask = Task {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                box.setContinuation(continuation)
                XCTAssertTrue(box.beginTracking(progress: progress))
                let observation = MultipeerNearbyLinkAdapter.observeFractionCompleted(
                    of: progress,
                    handler: progressHandler
                )
                box.attach(observation: observation)

                DispatchQueue.global(qos: .userInitiated).async {
                    observedFromBackground.set(!Thread.isMainThread)
                    progress.completedUnitCount = 50
                }
            }
        }

        await fulfillment(of: [progressDelivered], timeout: 10.0)
        XCTAssertTrue(observedFromBackground.get())
        XCTAssertEqual(deliveredOnMainThread, [true])
        XCTAssertEqual(deliveredFractions.count, 1)
        XCTAssertEqual(deliveredFractions[0], 0.5, accuracy: 0.001)

        DispatchQueue.global(qos: .userInitiated).async {
            completionHandler(nil)
        }

        try await transferTask.value
    }

    func testSendResourceNilProgressFailsImmediatelyWithoutHanging() async throws {
        let adapter = MultipeerNearbyLinkAdapter(displayName: "測試傳送端")
        defer { adapter.disconnect() }

        var progressCalled = false
        let startedAt = Date()
        do {
            try await adapter.performSendResource(onProgress: { _ in
                progressCalled = true
            }) { _ in
                nil
            }
            XCTFail("Expected performSendResource to throw when progress is nil")
        } catch {
            let elapsed = Date().timeIntervalSince(startedAt)
            XCTAssertLessThan(elapsed, 0.5)
            XCTAssertFalse(progressCalled)
        }
    }

    func testSendResourceCompletionBeforeKVOAndDuplicateCallbacksFinishOnce() async throws {
        let adapter = MultipeerNearbyLinkAdapter(displayName: "測試傳送端")
        defer { adapter.disconnect() }

        // 1. 先 completion 後 KVO：不會重複 resume 亦不會洩漏 observation
        let firstProgress = Progress(totalUnitCount: 100)
        var progressCallbacksAfterCompletion = 0
        try await adapter.performSendResource(onProgress: { _ in
            progressCallbacksAfterCompletion += 1
        }) { completion in
            DispatchQueue.global(qos: .userInitiated).async {
                completion(nil)
                firstProgress.completedUnitCount = 80
            }
            return firstProgress
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        firstProgress.completedUnitCount = 100
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(progressCallbacksAfterCompletion, 0)

        // 2. 重複回調：多次呼叫 completion 只會結束一次
        let secondProgress = Progress(totalUnitCount: 100)
        try await adapter.performSendResource(onProgress: { _ in }) { completion in
            DispatchQueue.global(qos: .userInitiated).async {
                completion(nil)
                completion(nil)
                completion(NSError(domain: "NearbySyncTests", code: 99))
            }
            return secondProgress
        }
    }

    func testSendResourceCancellationAndDisconnectCancelProgressAndFinishOnce() async throws {
        // 1. Task.cancel() 會透過 withTaskCancellationHandler 取消 progress 並僅結束一次
        let adapter1 = MultipeerNearbyLinkAdapter(displayName: "測試裝置1")
        defer { adapter1.disconnect() }

        let cancelProgress = Progress(totalUnitCount: 100)
        var capturedCompletion1: (@Sendable (Error?) -> Void)?
        let started1 = expectation(description: "transfer 1 started")

        let task1 = Task {
            try await adapter1.performSendResource(onProgress: { _ in }) { completion in
                capturedCompletion1 = completion
                started1.fulfill()
                return cancelProgress
            }
        }

        await fulfillment(of: [started1], timeout: 2.0)
        task1.cancel()

        do {
            try await task1.value
            XCTFail("Expected CancellationError after cancelling sendResource task")
        } catch is CancellationError {
            XCTAssertTrue(cancelProgress.isCancelled)
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        // 取消後模擬背景遲到的 completion，不可重複 resume
        let completion1 = capturedCompletion1
        DispatchQueue.global().async {
            completion1?(nil)
        }
        try await Task.sleep(nanoseconds: 30_000_000)

        // 2. disconnect() 會取消所有進行中的 progress 並結束傳送
        let adapter2 = MultipeerNearbyLinkAdapter(displayName: "測試裝置2")
        let disconnectProgress = Progress(totalUnitCount: 100)
        var capturedCompletion2: (@Sendable (Error?) -> Void)?
        let started2 = expectation(description: "transfer 2 started")

        let task2 = Task {
            try await adapter2.performSendResource(onProgress: { _ in }) { completion in
                capturedCompletion2 = completion
                started2.fulfill()
                return disconnectProgress
            }
        }

        await fulfillment(of: [started2], timeout: 2.0)
        adapter2.disconnect()

        do {
            try await task2.value
            XCTFail("Expected SyncError.disconnected on adapter.disconnect()")
        } catch let error as SyncError {
            XCTAssertEqual(error, .disconnected(succeededCount: 0, failedCount: 0))
            XCTAssertTrue(disconnectProgress.isCancelled)
        } catch {
            XCTFail("Expected SyncError.disconnected, got \(error)")
        }

        let completion2 = capturedCompletion2
        DispatchQueue.global().async {
            completion2?(nil)
        }
        try await Task.sleep(nanoseconds: 30_000_000)
    }

    func testPhotoConfirmedEmittedPerPhotoInOrderAndBeforeNextPhoto() async throws {
        let img1 = TestFixtures.makeImageData(width: 300, height: 200, color: .red)
        let img2 = TestFixtures.makeImageData(width: 300, height: 200, color: .green)
        let img3 = TestFixtures.makeImageData(width: 300, height: 200, color: .blue)
        let added = try senderLibrary.add(imageDataList: [img1, img2, img3])

        let network = LoopbackNearbyNetwork()
        var manifestTransferID: UUID?
        network.onSentManifest = { payload in
            manifestTransferID = payload.transferID
        }

        let senderNearby = NearbySync(linkAdapter: network.senderEndpoint, invitationTimeout: 2.0, ackTimeout: 2.0)
        let receiverNearby = NearbySync(linkAdapter: network.receiverEndpoint, invitationTimeout: 2.0, ackTimeout: 2.0)

        var recordedEvents: [SyncTransportEvent] = []
        senderNearby.onEvent = { event in
            recordedEvents.append(event)
        }

        let receiverCoordinator = SyncCoordinator(
            libraryStore: receiverLibrary,
            slideshowController: receiverSlideshow,
            transport: receiverNearby
        )

        receiverNearby.startAdvertising()
        senderNearby.startBrowsing()
        try await Task.sleep(nanoseconds: 30_000_000)

        let targetPeer = try XCTUnwrap(senderNearby.discoveredPeers.first)
        let batch = try SyncPayloadBuilder.prepareBatch(from: senderLibrary, senderDeviceName: "我的 iPhone")

        let sendTask = Task {
            await senderNearby.send(batch: batch, to: .nearbyPeer(targetPeer))
        }

        try await waitUntil { receiverCoordinator.pendingInvitation != nil }
        receiverNearby.acceptInvitation(id: receiverCoordinator.pendingInvitation!.id)

        let outcome = await sendTask.value
        guard case .confirmedByPeer(_, let count, _) = outcome else {
            return XCTFail("Expected .confirmedByPeer, got \(outcome)")
        }
        XCTAssertEqual(count, 3)

        let confirmedEvents: [(transferID: UUID, photoID: UUID, sha256: String)] = recordedEvents.compactMap {
            if case .photoConfirmed(let transferID, let photoID, let sha256) = $0 {
                return (transferID, photoID, sha256)
            }
            return nil
        }

        XCTAssertEqual(confirmedEvents.count, 3)
        XCTAssertEqual(confirmedEvents.map(\.photoID), added.map(\.id))
        let expectedTransferID = try XCTUnwrap(manifestTransferID)
        XCTAssertTrue(confirmedEvents.allSatisfy { $0.transferID == expectedTransferID })
        XCTAssertEqual(confirmedEvents.map(\.sha256), batch.stagedPhotos.map { $0.item.sha256.lowercased() })

        // 確認每張的 .photoConfirmed 均於該張 completedItems+1 進度更新與下一張開始前發出
        for (index, photo) in added.enumerated() {
            guard let confirmIdx = recordedEvents.firstIndex(where: {
                if case .photoConfirmed(_, let photoID, _) = $0 {
                    return photoID == photo.id
                }
                return false
            }) else {
                return XCTFail("Missing .photoConfirmed for photo index \(index)")
            }

            if let completedProgressIdx = recordedEvents.firstIndex(where: {
                if case .progress(let progress) = $0 {
                    return progress.completedItems == index + 1
                }
                return false
            }) {
                XCTAssertLessThan(confirmIdx, completedProgressIdx)
            } else {
                XCTFail("Missing completed progress event for index \(index)")
            }

            if index + 1 < added.count {
                let nextPhotoID = added[index + 1].id
                if let nextStartIdx = recordedEvents.firstIndex(where: {
                    if case .progress(let progress) = $0 {
                        return progress.currentPhotoID == nextPhotoID
                    }
                    return false
                }) {
                    XCTAssertLessThan(confirmIdx, nextStartIdx)
                } else {
                    XCTFail("Missing start progress event for next photo \(index + 1)")
                }
            }
        }
    }

    func testPhotoConfirmedNotEmittedOnDisconnectOrMissingAck() async throws {
        // 1. 中途斷線：第 1 張確認有發一次，第 2/3 張斷線不可發出
        let img1 = TestFixtures.makeImageData(width: 300, height: 200, color: .red)
        let img2 = TestFixtures.makeImageData(width: 300, height: 200, color: .green)
        let img3 = TestFixtures.makeImageData(width: 300, height: 200, color: .blue)
        let added = try senderLibrary.add(imageDataList: [img1, img2, img3])

        let disconnectNetwork = LoopbackNearbyNetwork()
        disconnectNetwork.disconnectAfterResourceSendCount = 2

        let sender1 = NearbySync(linkAdapter: disconnectNetwork.senderEndpoint, invitationTimeout: 2.0, ackTimeout: 1.0)
        let receiver1 = NearbySync(linkAdapter: disconnectNetwork.receiverEndpoint, invitationTimeout: 2.0, ackTimeout: 1.0)
        let receiverCoordinator1 = SyncCoordinator(
            libraryStore: receiverLibrary,
            slideshowController: receiverSlideshow,
            transport: receiver1
        )

        var disconnectConfirmedIDs: [UUID] = []
        sender1.onEvent = { event in
            if case .photoConfirmed(_, let photoID, _) = event {
                disconnectConfirmedIDs.append(photoID)
            }
        }

        receiver1.startAdvertising()
        sender1.startBrowsing()
        try await Task.sleep(nanoseconds: 30_000_000)

        let peer1 = try XCTUnwrap(sender1.discoveredPeers.first)
        let batch1 = try SyncPayloadBuilder.prepareBatch(from: senderLibrary, senderDeviceName: "我的 iPhone")
        let task1 = Task { await sender1.send(batch: batch1, to: .nearbyPeer(peer1)) }

        try await waitUntil { receiverCoordinator1.pendingInvitation != nil }
        receiver1.acceptInvitation(id: receiverCoordinator1.pendingInvitation!.id)
        _ = await task1.value
        XCTAssertEqual(disconnectConfirmedIDs, [added[0].id])

        // 2. 遺失 ACK：絕不可發出 .photoConfirmed
        let missingAckNetwork = LoopbackNearbyNetwork()
        missingAckNetwork.suppressAcks = true

        let sender2 = NearbySync(linkAdapter: missingAckNetwork.senderEndpoint, invitationTimeout: 2.0, ackTimeout: 0.15)
        let receiver2 = NearbySync(linkAdapter: missingAckNetwork.receiverEndpoint, invitationTimeout: 2.0, ackTimeout: 0.15)
        let receiverCoordinator2 = SyncCoordinator(
            libraryStore: receiverLibrary,
            slideshowController: receiverSlideshow,
            transport: receiver2
        )

        var missingAckConfirmedCount = 0
        sender2.onEvent = { event in
            if case .photoConfirmed = event {
                missingAckConfirmedCount += 1
            }
        }

        receiver2.startAdvertising()
        sender2.startBrowsing()
        try await Task.sleep(nanoseconds: 30_000_000)

        let peer2 = try XCTUnwrap(sender2.discoveredPeers.first)
        let batch2 = try SyncPayloadBuilder.prepareBatch(
            from: senderLibrary,
            photoIDs: [added[0].id],
            senderDeviceName: "我的 iPhone"
        )
        let task2 = Task { await sender2.send(batch: batch2, to: .nearbyPeer(peer2)) }

        try await waitUntil { receiverCoordinator2.pendingInvitation != nil }
        receiver2.acceptInvitation(id: receiverCoordinator2.pendingInvitation!.id)
        _ = await task2.value
        XCTAssertEqual(missingAckConfirmedCount, 0)

        // 3. 接收端拒絕或 SHA 不符：絕不可發出 .photoConfirmed
        let rejectedNetwork = LoopbackNearbyNetwork()
        rejectedNetwork.corruptNextResourceCount = 1

        let sender3 = NearbySync(linkAdapter: rejectedNetwork.senderEndpoint, invitationTimeout: 2.0, ackTimeout: 1.0)
        let receiver3 = NearbySync(linkAdapter: rejectedNetwork.receiverEndpoint, invitationTimeout: 2.0, ackTimeout: 1.0)
        let receiverCoordinator3 = SyncCoordinator(
            libraryStore: receiverLibrary,
            slideshowController: receiverSlideshow,
            transport: receiver3
        )

        var rejectedConfirmedCount = 0
        sender3.onEvent = { event in
            if case .photoConfirmed = event {
                rejectedConfirmedCount += 1
            }
        }

        receiver3.startAdvertising()
        sender3.startBrowsing()
        try await Task.sleep(nanoseconds: 30_000_000)

        let peer3 = try XCTUnwrap(sender3.discoveredPeers.first)
        let batch3 = try SyncPayloadBuilder.prepareBatch(
            from: senderLibrary,
            photoIDs: [added[0].id],
            senderDeviceName: "我的 iPhone"
        )
        let task3 = Task { await sender3.send(batch: batch3, to: .nearbyPeer(peer3)) }

        try await waitUntil { receiverCoordinator3.pendingInvitation != nil }
        receiver3.acceptInvitation(id: receiverCoordinator3.pendingInvitation!.id)
        _ = await task3.value
        XCTAssertEqual(rejectedConfirmedCount, 0)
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
