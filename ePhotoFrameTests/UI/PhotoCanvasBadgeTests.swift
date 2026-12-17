import XCTest
@testable import ePhotoFrame

final class PhotoCanvasBadgeTests: XCTestCase {
    func testUneditedOriginalShowsOriginalOnlyOnce() {
        let text = PhotoCanvas.badgeText(
            result: .usedOriginal([]), matchesSettings: false, changeNotice: nil, holding: false
        )
        XCTAssertEqual(text, "原相 · 未修姿")
        XCTAssertFalse(text.contains("用原相"))
    }

    func testSkippedOriginalKeepsReason() {
        let result = PhotoResult.usedOriginal([.masterDisabled])
        let text = PhotoCanvas.badgeText(
            result: result, matchesSettings: false, changeNotice: nil, holding: false
        )
        XCTAssertEqual(text, "用原相 · \(result.title)")
    }

    func testPoseSkipBadgesIdentifyOriginalAndGiveSpecificReason() {
        let reasons: [(EnhancementSkipReason, String)] = [
            (.masterDisabled, "自然修姿已關閉"),
            (.allOptionsDisabled, "這張相片未開啟修姿"),
            (.noPersonDetected, "未偵測到人物"),
            (.multiplePeople, "偵測到多人"),
            (.faceUnclear, "無法確認頭面位置"),
            (.noEditableBody, "看不清人物姿勢，請選身體和關節較清晰的相片"),
            (.detectionUnavailable, "本機無法辨識")
        ]
        for (reason, message) in reasons {
            let text = PhotoCanvas.badgeText(
                result: .usedOriginal([reason]), matchesSettings: false, changeNotice: nil, holding: false
            )
            XCTAssertTrue(text.hasPrefix("用原相 · \(message)"))
        }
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
