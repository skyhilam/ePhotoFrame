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
}
