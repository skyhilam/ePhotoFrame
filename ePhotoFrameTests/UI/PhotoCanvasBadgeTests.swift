import XCTest
@testable import ePhotoFrame

final class PhotoCanvasBadgeTests: XCTestCase {
    func testUneditedOriginalShowsOriginalOnlyOnce() {
        let text = PhotoCanvas.badgeText(
            result: .usedOriginal([]), matchesSettings: false, changeNotice: nil, holding: false
        )
        XCTAssertEqual(text, "原相 · 未修圖")
        XCTAssertFalse(text.contains("用原相"))
    }

    func testSkippedOriginalKeepsReason() {
        let result = PhotoResult.usedOriginal([.masterDisabled])
        let text = PhotoCanvas.badgeText(
            result: result, matchesSettings: false, changeNotice: nil, holding: false
        )
        XCTAssertEqual(text, "用原相 · \(result.title)")
    }

    func testFailedEditKeepsOriginalAndFailureTitle() {
        let result = PhotoResult.failed("無法讀取修圖")
        let text = PhotoCanvas.badgeText(
            result: result, matchesSettings: false, changeNotice: nil, holding: false
        )
        XCTAssertEqual(text, "用原相 · \(result.title)")
    }

    func testStaleTitleTakesPriorityOverChangeNotice() {
        let text = PhotoCanvas.badgeText(
            result: .stale, matchesSettings: false, changeNotice: EditorPreview.unchanged, holding: false
        )
        XCTAssertEqual(text, "用原相 · \(PhotoResult.stale.title)")
    }

    func testIdenticalCachedEditShowsChangeNotice() {
        let text = PhotoCanvas.badgeText(
            result: .reusedCached, matchesSettings: true, changeNotice: EditorPreview.unchanged, holding: false
        )
        XCTAssertEqual(text, "用修圖 · \(EditorPreview.unchanged)")
    }

    func testHoldingTakesPriorityOverUneditedOriginal() {
        let text = PhotoCanvas.badgeText(
            result: .usedOriginal([]), matchesSettings: false, changeNotice: nil, holding: true
        )
        XCTAssertEqual(text, "正查看原相")
    }
}
