import Foundation
import XCTest
@testable import ePhotoFrame

@MainActor
final class SlideshowControllerTests: XCTestCase {
    func testFiveSecondIntervalWrapAroundPauseResumeAndIndexClamping() {
        let clock = MockSlideshowClock()
        let controller = SlideshowController(clock: clock)

        XCTAssertEqual(controller.interval, 5.0)
        XCTAssertEqual(controller.currentIndex, 0)
        XCTAssertFalse(controller.isPaused)

        controller.updatePhotoCount(3)
        XCTAssertEqual(clock.scheduledIntervals, [5.0])

        // 4.9 秒仍未切換，到達 5.0 秒先切換至下一張
        clock.advance(by: 4.9)
        XCTAssertEqual(controller.currentIndex, 0)
        clock.advance(by: 0.1)
        XCTAssertEqual(controller.currentIndex, 1)

        // 循環切換至第 3 張再返去第 1 張
        clock.advance(by: 5.0)
        XCTAssertEqual(controller.currentIndex, 2)
        clock.advance(by: 5.0)
        XCTAssertEqual(controller.currentIndex, 0)

        // 手動 previous / next 循環
        controller.previous()
        XCTAssertEqual(controller.currentIndex, 2)
        controller.next()
        XCTAssertEqual(controller.currentIndex, 0)

        // 暫停期間唔會推進
        controller.pause()
        XCTAssertTrue(controller.isPaused)
        clock.advance(by: 15.0)
        XCTAssertEqual(controller.currentIndex, 0)

        // 恢復後重新計 5 秒
        controller.resume()
        XCTAssertFalse(controller.isPaused)
        clock.advance(by: 5.0)
        XCTAssertEqual(controller.currentIndex, 1)

        // 相片減少時 clamp index，歸零時重置為 0
        controller.select(index: 2)
        XCTAssertEqual(controller.currentIndex, 2)
        controller.updatePhotoCount(2)
        XCTAssertEqual(controller.currentIndex, 1)
        controller.updatePhotoCount(0)
        XCTAssertEqual(controller.currentIndex, 0)
    }

    func testSlideshowControllerAndFrameCanvasIgnoreUnselectedAndDiscardedCandidates() async throws {
        let tempDir = try TestFixtures.makeTemporaryDirectory(prefix: "SlideshowCandidates")
        addTeardownBlock { try? FileManager.default.removeItem(at: tempDir) }

        let storage = PhotoStorage(baseDirectory: tempDir)
        let library = LibraryStore(storage: storage)
        let candidateStore = PoseCandidateStore(baseDirectory: tempDir)

        let origData = TestFixtures.makeImageData(width: 64, height: 48, color: .systemBlue, format: .png)
        let adoptedArrangeData = TestFixtures.makeImageData(width: 96, height: 72, color: .systemYellow, format: .png)
        let legacyV3Data = TestFixtures.makeImageData(width: 110, height: 82, color: .systemPurple, format: .png)
        let receivedData = TestFixtures.makeImageData(width: 88, height: 66, color: .systemTeal, format: .png)
        let candidateData = TestFixtures.makeImageData(width: 140, height: 105, color: .systemRed, format: .png)
        let origDigest = EnhancementCoordinator.sha256Hex(for: origData)

        let added = try library.add(imageDataList: Array(repeating: origData, count: 5))

        // Slide 0: 未選用之暫存候選 (140px) -> 輪播應顯示原相 (64px)
        _ = try candidateStore.saveCandidate(
            runID: UUID(),
            candidateID: UUID(),
            proposalIndex: 0,
            photoID: added[0].id,
            intent: .posture,
            originalFilename: added[0].originalFilename,
            originalDigest: origDigest,
            masterEnabled: true,
            options: .default,
            route: .direct,
            pngData: candidateData
        )

        // Slide 1: 已正式採用 .arrange v4 (96px) + 另有未選暫存候選 (140px) -> 輪播應顯示 96px
        library.setPoseIntent(photo: added[1].id, enabled: true, intent: .arrange)
        let fp1 = EnhancementCoordinator.makePoseFingerprint(originalData: origData, intent: .arrange)
        let proc1Name = try storage.saveProcessed(data: adoptedArrangeData, photoID: added[1].id, fingerprint: fp1, fileExtension: "png")
        library.attachProtectedPoseResult(
            photoID: added[1].id,
            processedFilename: proc1Name,
            fingerprint: fp1,
            signature: ProtectedPoseSignature.make(intent: .arrange)
        )
        _ = try candidateStore.saveCandidate(
            runID: UUID(),
            candidateID: UUID(),
            proposalIndex: 0,
            photoID: added[1].id,
            intent: .arrange,
            originalFilename: added[1].originalFilename,
            originalDigest: origDigest,
            masterEnabled: true,
            options: library.photos[1].options,
            route: .direct,
            pngData: candidateData
        )

        // Slide 2: 已放棄暫存候選 -> 輪播應顯示原相 (64px)
        let discardedRun = UUID()
        _ = try candidateStore.saveCandidate(
            runID: discardedRun,
            candidateID: UUID(),
            proposalIndex: 0,
            photoID: added[2].id,
            intent: .posture,
            originalFilename: added[2].originalFilename,
            originalDigest: origDigest,
            masterEnabled: true,
            options: .default,
            route: .direct,
            pngData: candidateData
        )
        candidateStore.discard(runID: discardedRun)

        // Slide 3: 舊 v3 簽名 (110px) + 未選暫存候選 (140px) -> 不自動採用，輪播應顯示原相 (64px)
        let proc3Name = try storage.saveProcessed(data: legacyV3Data, photoID: added[3].id, fingerprint: "fp-v3", fileExtension: "png")
        library.attachProtectedPoseResult(
            photoID: added[3].id,
            processedFilename: proc3Name,
            fingerprint: "fp-v3",
            signature: ProtectedPoseSignature.make(styles: [.arrange])
        )
        _ = try candidateStore.saveCandidate(
            runID: UUID(),
            candidateID: UUID(),
            proposalIndex: 0,
            photoID: added[3].id,
            intent: .posture,
            originalFilename: added[3].originalFilename,
            originalDigest: origDigest,
            masterEnabled: true,
            options: .default,
            route: .direct,
            pngData: candidateData
        )

        // Slide 4: .received (88px，即使 pose=false) + 未選暫存候選 (140px) -> 輪播應顯示 88px
        let proc4Name = try storage.saveProcessed(data: receivedData, photoID: added[4].id, fingerprint: "sync-rx", fileExtension: "png")
        library.attachProcessedResult(photoID: added[4].id, processedFilename: proc4Name, fingerprint: "sync-rx")
        library.setOption(photo: added[4].id, option: .pose, value: false)
        _ = try candidateStore.saveCandidate(
            runID: UUID(),
            candidateID: UUID(),
            proposalIndex: 0,
            photoID: added[4].id,
            intent: .posture,
            originalFilename: added[4].originalFilename,
            originalDigest: origDigest,
            masterEnabled: true,
            options: .default,
            route: .direct,
            pngData: candidateData
        )

        let probe = SendIsolationProbe(library: library)
        let clock = MockSlideshowClock()
        let controller = SlideshowController(clock: clock)
        controller.updatePhotoCount(library.photos.count)

        let expectedProcessedNames: [String?] = [nil, proc1Name, nil, nil, proc4Name]
        let expectedWidths = [64, 96, 64, 64, 88]

        for step in 0..<library.photos.count {
            XCTAssertEqual(controller.currentIndex, step)
            let photo = library.photos[controller.currentIndex]
            XCTAssertEqual(FrameCanvas.processedFilename(for: photo, masterEnabled: true), expectedProcessedNames[step])
            let activeImage = await FrameCanvas.makeRequest(for: photo, masterEnabled: true, pixels: 320).load(from: storage)
            XCTAssertEqual(activeImage?.width, expectedWidths[step])
            let pausedImage = await FrameCanvas.makeRequest(for: photo, masterEnabled: false, pixels: 320).load(from: storage)
            XCTAssertEqual(pausedImage?.width, 64)
            clock.advance(by: 5.0)
        }
        XCTAssertEqual(controller.currentIndex, 0)
        await probe.assertIdle()
    }
}
