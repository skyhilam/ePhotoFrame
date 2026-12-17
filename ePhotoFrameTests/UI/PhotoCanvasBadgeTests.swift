import Foundation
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

    @MainActor
    func testPhotoCanvasBadgeAndPreviewIgnoreUnselectedAndDiscardedCandidates() async throws {
        let tempDir = try TestFixtures.makeTemporaryDirectory(prefix: "PhotoCanvasBadgeCandidates")
        addTeardownBlock { try? FileManager.default.removeItem(at: tempDir) }

        let storage = PhotoStorage(baseDirectory: tempDir)
        let library = LibraryStore(storage: storage)
        let candidateStore = PoseCandidateStore(baseDirectory: tempDir)

        let origData = TestFixtures.makeImageData(width: 64, height: 48, color: .systemBlue, format: .png)
        let adoptedData = TestFixtures.makeImageData(width: 96, height: 72, color: .systemYellow, format: .png)
        let legacyData = TestFixtures.makeImageData(width: 80, height: 60, color: .systemPurple, format: .png)
        let candidateData = TestFixtures.makeImageData(width: 120, height: 90, color: .systemRed, format: .png)
        let origDigest = EnhancementCoordinator.sha256Hex(for: origData)

        let added = try library.add(imageDataList: [origData, origData, origData, origData])

        // 1. 未選用暫存候選 -> 原相 · 未修姿，顯示原相 64px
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
        let preview0 = await EditorPreview.load(library.photos[0], masterEnabled: true, storage: storage)
        XCTAssertNil(preview0.processed)
        XCTAssertEqual(preview0.display?.width, 64)
        XCTAssertEqual(
            PhotoCanvas.badgeText(
                result: preview0.result,
                matchesSettings: preview0.matchesSettings,
                changeNotice: preview0.changeNotice,
                holding: false
            ),
            "原相 · 未修姿"
        )

        // 2. 已正式採用 .posture v4 (96px) + 較新未選候選 (120px) -> 徽章顯示用修圖 · 符合目前設定，顯示 96px
        let fp1 = EnhancementCoordinator.makePoseFingerprint(originalData: origData, intent: .posture)
        let proc1Name = try storage.saveProcessed(data: adoptedData, photoID: added[1].id, fingerprint: fp1, fileExtension: "png")
        library.attachProtectedPoseResult(
            photoID: added[1].id,
            processedFilename: proc1Name,
            fingerprint: fp1,
            signature: ProtectedPoseSignature.make(intent: .posture)
        )
        _ = try candidateStore.saveCandidate(
            runID: UUID(),
            candidateID: UUID(),
            proposalIndex: 0,
            photoID: added[1].id,
            intent: .posture,
            originalFilename: added[1].originalFilename,
            originalDigest: origDigest,
            masterEnabled: true,
            options: .default,
            route: .direct,
            pngData: candidateData
        )
        let preview1 = await EditorPreview.load(library.photos[1], masterEnabled: true, storage: storage)
        XCTAssertTrue(preview1.matchesSettings)
        XCTAssertEqual(preview1.display?.width, 96)
        XCTAssertEqual(
            PhotoCanvas.badgeText(
                result: preview1.result,
                matchesSettings: preview1.matchesSettings,
                changeNotice: preview1.changeNotice,
                holding: false
            ),
            "用修圖 · 符合目前設定"
        )

        // 3. 已放棄暫存候選 -> 原相 · 未修姿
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
        let preview2 = await EditorPreview.load(library.photos[2], masterEnabled: true, storage: storage)
        XCTAssertNil(preview2.processed)
        XCTAssertEqual(preview2.display?.width, 64)
        XCTAssertEqual(
            PhotoCanvas.badgeText(
                result: preview2.result,
                matchesSettings: preview2.matchesSettings,
                changeNotice: preview2.changeNotice,
                holding: false
            ),
            "原相 · 未修姿"
        )

        // 4. 舊 v3 簽名 (80px) + 未選暫存候選 (120px) -> 用原相 · 舊修圖，未套用，顯示原相 64px
        let proc3Name = try storage.saveProcessed(data: legacyData, photoID: added[3].id, fingerprint: "fp-v3", fileExtension: "png")
        library.attachProtectedPoseResult(
            photoID: added[3].id,
            processedFilename: proc3Name,
            fingerprint: "fp-v3",
            signature: ProtectedPoseSignature.make(styles: [.posture])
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
        let preview3 = await EditorPreview.load(library.photos[3], masterEnabled: true, storage: storage)
        XCTAssertFalse(preview3.matchesSettings)
        XCTAssertEqual(preview3.result, .stale)
        XCTAssertEqual(preview3.display?.width, 64)
        XCTAssertEqual(preview3.processed?.width, 80)
        XCTAssertEqual(
            PhotoCanvas.badgeText(
                result: preview3.result,
                matchesSettings: preview3.matchesSettings,
                changeNotice: preview3.changeNotice,
                holding: false
            ),
            "用原相 · 舊修圖，未套用"
        )
    }
}
