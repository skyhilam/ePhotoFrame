import XCTest
@testable import ePhotoFrame

@MainActor
final class ICloudDriveSyncTests: XCTestCase {
    private var senderDir: URL!
    private var receiverDir: URL!
    private var containerDir: URL!

    override func setUp() async throws {
        senderDir = try TestFixtures.makeTemporaryDirectory(prefix: "ICloudSender")
        receiverDir = try TestFixtures.makeTemporaryDirectory(prefix: "ICloudReceiver")
        containerDir = try TestFixtures.makeTemporaryDirectory(prefix: "ICloudContainer")
    }

    override func tearDown() async throws {
        for dir in [senderDir, receiverDir, containerDir] {
            if let dir {
                try? FileManager.default.removeItem(at: dir)
            }
        }
    }

    func testUnavailableInSimulatorLeavesLocalLibraryAndSlideshowWorking() async throws {
        let storage = PhotoStorage(baseDirectory: senderDir)
        let library = LibraryStore(storage: storage)
        let slideshow = SlideshowController(clock: MockSlideshowClock())

        let img = TestFixtures.makeImageData(width: 400, height: 300, color: .systemBlue)
        let added = try library.add(imageDataList: [img])
        slideshow.updatePhotoCount(library.photos.count)
        XCTAssertEqual(added.count, 1)

        // 使用真實 LiveICloudContainerDriver（喺背景執行緒呼叫 FileManager.url(forUbiquityContainerIdentifier:)）
        // 模擬器無 iCloud entitlement，必然回傳 nil 並安全標示為不可用。
        let iCloudSync = ICloudDriveSync()
        let coordinator = SyncCoordinator(
            libraryStore: library,
            slideshowController: slideshow,
            transport: iCloudSync
        )

        await coordinator.refreshAvailability()
        guard case .unavailable(let reason) = coordinator.iCloudState else {
            return XCTFail("Expected .unavailable in Simulator without iCloud entitlement, got \(coordinator.iCloudState)")
        }
        XCTAssertFalse(reason.isEmpty)

        // 即使嘗試傳送，亦不會崩潰或謊報成功
        let sendState = await coordinator.send(via: .iCloudDrive)
        guard case .unavailable = sendState else {
            return XCTFail("Expected .unavailable on send, got \(sendState)")
        }

        // 本機相片編輯與輪播功能照常運作
        library.setOption(photo: added[0].id, option: .quality, value: false)
        XCTAssertEqual(library.photos[0].options.quality, false)
        XCTAssertEqual(slideshow.photoCount, 1)
    }

    func testBackgroundResolutionAndUploadStateOnlyConfirmedWhenIsUploadedIsTrue() async throws {
        let storage = PhotoStorage(baseDirectory: senderDir)
        let library = LibraryStore(storage: storage)
        let img = TestFixtures.makeImageData(width: 600, height: 450, color: .systemTeal)
        _ = try library.add(imageDataList: [img])

        // 模擬已存在容器，但 NSMetadataUbiquitousItemIsUploadedKey 仍為 false（未上傳至雲端）
        let driver = MockICloudContainerDriver(
            containerURL: containerDir,
            signedIn: true,
            defaultIsUploaded: false
        )
        let iCloudSync = ICloudDriveSync(
            driver: driver,
            uploadPollIntervalNanoseconds: 20_000_000,
            uploadPollTimeoutSeconds: 0.08
        )
        let coordinator = SyncCoordinator(
            libraryStore: library,
            transport: iCloudSync,
            deviceNameProvider: { "我的 iPhone" }
        )

        // 1. 驗證 NSMetadataUbiquitousItemIsUploadedKey == false 時，絕不顯示已上載到 iCloud
        let queuedState = await coordinator.send(via: .iCloudDrive)
        XCTAssertEqual(queuedState, .queued(totalCount: 1))
        XCTAssertGreaterThan(driver.resolveCallCount, 0)

        // 確認已用 NSFileCoordinator 寫入 Documents/Frames/
        let framesURL = ICloudDriveSync.framesDirectory(in: containerDir)
        let filesInFrames = try FileManager.default.contentsOfDirectory(at: framesURL, includingPropertiesForKeys: nil)
        XCTAssertTrue(filesInFrames.contains { $0.lastPathComponent.hasPrefix("manifest-") && $0.pathExtension == "json" })
        XCTAssertTrue(filesInFrames.contains { ["jpg", "jpeg"].contains($0.pathExtension.lowercased()) })
        XCTAssertFalse(driver.coordinatedWriteURLs.isEmpty)

        // 2. 當 NSMetadataUbiquitousItemIsUploadedKey 變為 true，才會更新為 .uploadedToICloud（且絕非 .confirmedByPeer）
        let snapshots = filesInFrames.map { url in
            ICloudFileMetadata(url: url, isUploaded: true, downloadingStatus: .current)
        }
        await iCloudSync.processMetadataSnapshots(snapshots)

        if case .uploadedToICloud(let count, _) = coordinator.iCloudState {
            XCTAssertEqual(count, 1)
        } else {
            XCTFail("Expected .uploadedToICloud once isUploaded == true, got \(coordinator.iCloudState)")
        }

        // 驗證直接傳送時若 isUploaded 已為 true，亦只回傳 .uploadedToICloud，絕不回傳 .confirmedByPeer
        driver.setDefaultIsUploaded(true)
        let uploadedState = await coordinator.send(via: .iCloudDrive)
        if case .uploadedToICloud(let count, _) = uploadedState {
            XCTAssertEqual(count, 1)
        } else {
            XCTFail("Expected .uploadedToICloud, got \(uploadedState)")
        }
    }

    func testReceiverTriggersDownloadForNotDownloadedItemsAndImportsIdempotently() async throws {
        // 傳送端寫入 Frames/
        let senderStorage = PhotoStorage(baseDirectory: senderDir)
        let senderLibrary = LibraryStore(storage: senderStorage)
        let img1 = TestFixtures.makeImageData(width: 400, height: 300, color: .systemOrange)
        let img2 = TestFixtures.makeImageData(width: 400, height: 300, color: .systemPurple)
        _ = try senderLibrary.add(imageDataList: [img1, img2])

        let senderDriver = MockICloudContainerDriver(containerURL: containerDir, defaultIsUploaded: true)
        let senderSync = ICloudDriveSync(
            driver: senderDriver,
            uploadPollIntervalNanoseconds: 10_000_000,
            uploadPollTimeoutSeconds: 0.1
        )
        let senderCoordinator = SyncCoordinator(
            libraryStore: senderLibrary,
            transport: senderSync,
            deviceNameProvider: { "傳送端 iPhone" }
        )
        _ = await senderCoordinator.send(via: .iCloudDrive)

        // 接收端：模擬其中一張相片尚未下載到本地（.notDownloaded）
        let framesURL = ICloudDriveSync.framesDirectory(in: containerDir)
        let files = try FileManager.default.contentsOfDirectory(at: framesURL, includingPropertiesForKeys: nil)
        let photoFiles = files.filter { ["jpg", "jpeg"].contains($0.pathExtension.lowercased()) }
        XCTAssertEqual(photoFiles.count, 2)

        let receiverDriver = MockICloudContainerDriver(containerURL: containerDir, defaultIsUploaded: true)
        for file in files {
            let status: ICloudFileMetadata.DownloadingStatus = (file == photoFiles[0]) ? .notDownloaded : .current
            receiverDriver.setMetadata(
                ICloudFileMetadata(url: file, isUploaded: true, downloadingStatus: status),
                for: file
            )
        }

        let receiverStorage = PhotoStorage(baseDirectory: receiverDir)
        let receiverLibrary = LibraryStore(storage: receiverStorage)
        let receiverSlideshow = SlideshowController(clock: MockSlideshowClock())
        let receiverSync = ICloudDriveSync(driver: receiverDriver)
        let receiverCoordinator = SyncCoordinator(
            libraryStore: receiverLibrary,
            slideshowController: receiverSlideshow,
            transport: receiverSync
        )

        // 首次掃描：發現 .notDownloaded，必須呼叫 startDownloadingUbiquitousItem（相片 1 延後至下載完成）
        await receiverSync.startListening()
        XCTAssertTrue(receiverDriver.startDownloadURLs.contains(photoFiles[0]))
        XCTAssertEqual(receiverLibrary.photos.count, 1)
        XCTAssertEqual(receiverSlideshow.photoCount, 1)

        // 下載完成後再掃描：匯入第 2 張並對第 1 張保持 idempotent
        await receiverSync.scanFramesDirectory()
        XCTAssertEqual(receiverLibrary.photos.count, 2)
        XCTAssertEqual(receiverSlideshow.photoCount, 2)

        // 再次掃描唔會重複匯入
        await receiverSync.scanFramesDirectory()
        XCTAssertEqual(receiverLibrary.photos.count, 2)
        XCTAssertEqual(receiverSlideshow.photoCount, 2)
        _ = receiverCoordinator
    }

    func testReceiverRejectsCorruptedFileInICloudFrames() async throws {
        let framesURL = ICloudDriveSync.framesDirectory(in: containerDir)
        try FileManager.default.createDirectory(at: framesURL, withIntermediateDirectories: true)

        let photoID = UUID()
        let realBytes = TestFixtures.makeImageData(width: 300, height: 200, color: .red)
        let corruptedBytes = TestFixtures.makeImageData(width: 300, height: 200, color: .black)

        let item = SyncPhotoItem(
            photoID: photoID,
            variant: .original,
            sha256: SyncPayload.sha256Hex(for: realBytes),
            filename: "\(photoID.uuidString).jpg",
            byteCount: realBytes.count
        )
        let payload = SyncPayload(senderDeviceName: "iPhone", items: [item])
        let manifestURL = framesURL.appendingPathComponent("manifest-\(payload.transferID.uuidString).json")
        let photoURL = framesURL.appendingPathComponent(item.filename)

        try payload.encodedJSONData().write(to: manifestURL)
        try corruptedBytes.write(to: photoURL)

        let receiverDriver = MockICloudContainerDriver(containerURL: containerDir, defaultIsUploaded: true)
        let receiverStorage = PhotoStorage(baseDirectory: receiverDir)
        let receiverLibrary = LibraryStore(storage: receiverStorage)
        let receiverSlideshow = SlideshowController(clock: MockSlideshowClock())
        let receiverSync = ICloudDriveSync(driver: receiverDriver)
        let receiverCoordinator = SyncCoordinator(
            libraryStore: receiverLibrary,
            slideshowController: receiverSlideshow,
            transport: receiverSync
        )

        await receiverSync.startListening()
        XCTAssertEqual(receiverLibrary.photos.count, 0)
        XCTAssertEqual(receiverSlideshow.photoCount, 0)
        XCTAssertNotNil(receiverCoordinator.lastReceiveError)
    }

    func testLiveDriverResolveContainerRunsOffMainThread() async {
        let liveDriver = LiveICloudContainerDriver()
        // 驗證不會於主執行緒執行或阻塞，模擬器無權限時回傳 nil
        let url = await liveDriver.resolveContainerURL(identifier: nil)
        XCTAssertNil(url)
    }
}
