import XCTest
@testable import ePhotoFrame

@MainActor
final class EditorEditsTests: XCTestCase {
    private var library: LibraryStore!
    private var edits: EditorEdits!

    override func setUp() async throws {
        library = try makeTestLibrary()
        edits = EditorEdits()
        try library.add(imageDataList: [
            TestFixtures.makeImageData(width: 64, height: 48, color: .blue),
            TestFixtures.makeImageData(width: 64, height: 48, color: .red)
        ])
        edits.record()
    }

    func testPhotoPoseCombinationIsOneUndoAndRedo() {
        edits.changePhoto(library.photos[0], option: .quality, enabled: false, in: library)
        let before = library.photos
        let count = library.undoCount
        let styles = Set(PoseStyle.allCases)
        edits.changePhotoPose(before[1], styles: styles, in: library)
        let after = library.photos
        XCTAssertEqual(library.undoCount, count + 1)
        XCTAssertEqual(after[0], before[0])
        XCTAssertTrue(after[1].isCustomized)
        XCTAssertEqual(after[1].options, EnhancementOptions(poseStyles: styles))
        XCTAssertEqual(library.aiSettings.batchOptions, .default)

        edits.undo(library)
        XCTAssertEqual(library.photos, before)
        edits.redo(library)
        XCTAssertEqual(library.photos, after)
    }

    func testBatchPoseSkipsOrOverridesCustomPhotoAndNewPhotosInheritSelection() throws {
        edits.changePhoto(library.photos[0], option: .expand, enabled: false, in: library)
        edits.changePhotoPose(library.photos[0], styles: [.arrange], in: library)
        let custom = library.photos[0]
        let styles: Set<PoseStyle> = [.slim, .posture, .sculpt]
        edits.changeBatchPose(styles: styles, override: false, in: library)
        XCTAssertEqual(library.photos[0], custom)
        XCTAssertEqual(library.photos[1].options, EnhancementOptions(poseStyles: styles))
        XCTAssertEqual(library.aiSettings.batchOptions, library.photos[1].options)
        let added = try library.add(imageDataList: [TestFixtures.makeImageData(width: 64, height: 48)])
        XCTAssertEqual(added.first?.options.activePoseStyles, styles)

        let before = library.photos
        let count = library.undoCount
        // The batch already matches. Only the customized photo needs changing.
        edits.changeBatchPose(styles: styles, override: true, in: library)
        let after = library.photos
        XCTAssertEqual(library.undoCount, count + 1)
        XCTAssertEqual(after[0].options, EnhancementOptions(expand: false, poseStyles: styles))
        XCTAssertTrue(after[0].isCustomized)
        edits.undo(library)
        XCTAssertEqual(library.photos, before)
        edits.redo(library)
        XCTAssertEqual(library.photos, after)
    }

    func testClearingPoseAndTogglingBackOnKeepsLastCombination() {
        let styles: Set<PoseStyle> = [.slim, .arrange]
        edits.changeBatchPose(styles: styles, override: false, in: library)
        edits.changePhotoPose(library.photos[0], styles: [], in: library)
        XCTAssertEqual(library.photos[0].options, EnhancementOptions(pose: false, poseStyles: styles))
        edits.changePhoto(library.photos[0], option: .pose, enabled: true, in: library)
        XCTAssertEqual(library.photos[0].options.activePoseStyles, styles)

        edits.changeBatchPose(styles: [], override: true, in: library)
        XCTAssertTrue(library.photos.allSatisfy { !$0.options.pose && $0.options.poseStyles == styles })
        edits.changeBatch(option: .pose, enabled: true, override: true, in: library)
        XCTAssertEqual(library.aiSettings.batchOptions.activePoseStyles, styles)
        XCTAssertTrue(library.photos.allSatisfy { $0.options.activePoseStyles == styles })
    }

    func testPhotoAndBatchMastersRestorePoseCombinations() {
        let styles: Set<PoseStyle> = [.posture, .arrange]
        edits.changeBatchPose(styles: styles, override: false, in: library)
        edits.changeBatch(option: nil, enabled: false, override: false, in: library)
        edits.changeBatch(option: nil, enabled: true, override: false, in: library)
        XCTAssertTrue(library.aiSettings.masterEnabled)
        XCTAssertEqual(library.aiSettings.batchOptions.activePoseStyles, styles)

        edits.changePhotoPose(library.photos[0], styles: [.sculpt], in: library)
        let before = library.photos
        edits.changePhoto(before[0], option: nil, enabled: false, in: library)
        XCTAssertEqual(library.photos[0].options.poseStyles, [.sculpt])
        edits.changePhoto(library.photos[0], option: nil, enabled: true, in: library)
        XCTAssertEqual(library.photos, before)

        edits.changeBatch(option: nil, enabled: false, override: false, in: library)
        let paused = library.photos
        XCTAssertEqual(paused[0], before[0])
        XCTAssertFalse(paused[1].options.hasAnyEnabled)
        XCTAssertEqual(paused[1].options.poseStyles, styles)
        edits.changeBatch(option: nil, enabled: true, override: true, in: library)
        XCTAssertTrue(library.photos.allSatisfy { $0.options.activePoseStyles == styles })
        edits.undo(library)
        XCTAssertEqual(library.photos, paused)
        edits.redo(library)
        XCTAssertTrue(library.photos.allSatisfy { $0.options.activePoseStyles == styles })
    }

    func testUnchangedPoseSelectionDoesNotSplitMasterUndo() {
        let before = library.photos
        edits.changePhoto(before[0], option: nil, enabled: false, in: library)
        edits.changePhotoPose(library.photos[0], styles: [], in: library)
        edits.changeBatchPose(styles: [.posture], override: false, in: library)
        edits.undo(library)
        XCTAssertEqual(library.photos, before)
    }

    func testPhotoMasterUndoesAndRedoesAsOneGestureAndRestoresIndividualOptions() {
        let before = library.photos
        edits.changePhoto(before[0], option: nil, enabled: false, in: library)
        let disabled = library.photos
        XCTAssertEqual(disabled[0].options, .allOff)
        XCTAssertEqual(disabled[1], before[1])
        edits.undo(library)
        XCTAssertEqual(library.photos, before)
        edits.redo(library)
        XCTAssertEqual(library.photos, disabled)

        edits.changePhoto(library.photos[0], option: nil, enabled: true, in: library)
        edits.changePhoto(library.photos[0], option: .pose, enabled: false, in: library)
        edits.changePhoto(library.photos[0], option: nil, enabled: false, in: library)
        edits.changePhoto(library.photos[0], option: nil, enabled: true, in: library)
        XCTAssertEqual(library.photos[0].options, EnhancementOptions(pose: false))
    }

    func testBatchMasterPreservesCustomizedPhotoUnlessOverrideConfirmed() {
        edits.changePhoto(library.photos[0], option: .expand, enabled: false, in: library)
        let before = library.photos
        edits.changeBatch(option: nil, enabled: false, override: false, in: library)
        XCTAssertEqual(library.photos[0], before[0])
        XCTAssertEqual(library.photos[1].options, .allOff)
        XCTAssertEqual(library.aiSettings.batchOptions, .allOff)
        edits.undo(library)
        XCTAssertEqual(library.photos, before)
        XCTAssertEqual(library.aiSettings.batchOptions, .default)
        edits.redo(library)
        XCTAssertEqual(library.photos[0], before[0])
        XCTAssertEqual(library.photos[1].options, .allOff)
        edits.undo(library)
        edits.changeBatch(option: nil, enabled: false, override: true, in: library)
        XCTAssertEqual(library.photos.map(\.options), [.allOff, .allOff])
        XCTAssertFalse(library.canRedo)
        edits.undo(library)
        XCTAssertEqual(library.photos, before)
    }

    func testEnablingOnePhotoAfterGlobalPauseKeepsOthersOffAndIsUndoable() {
        edits.changeBatch(option: nil, enabled: false, override: false, in: library)
        XCTAssertFalse(library.aiSettings.masterEnabled)
        let before = library.photos
        edits.changePhoto(before[0], option: nil, enabled: true, in: library)
        XCTAssertTrue(library.aiSettings.masterEnabled)
        XCTAssertEqual(library.photos.map(\.options), [.default, .allOff])
        edits.undo(library)
        XCTAssertFalse(library.aiSettings.masterEnabled)
        XCTAssertEqual(library.photos, before)
        edits.redo(library)
        XCTAssertEqual(library.photos.map(\.options), [.default, .allOff])
    }

    func testIdenticalReturnChecksOriginalBytesAndDecodedPixels() async throws {
        let image = TestFixtures.makeImageData(width: 60, height: 144, color: .blue, format: .png)
        let different = TestFixtures.makeImageData(width: 60, height: 144, color: .red, format: .png)
        XCTAssertTrue(EditorPreview.sameImage(image, image))
        XCTAssertTrue(EditorPreview.sameImage(image, image + Data([0])))
        XCTAssertFalse(EditorPreview.sameImage(image, different))
        let photo = library.photos[0]
        let data = try library.storage.loadOriginalData(filename: photo.originalFilename)
        let filename = try library.storage.saveProcessed(
            data: data, photoID: photo.id, fingerprint: "older", fileExtension: "jpg"
        )
        library.attachProcessedResult(photoID: photo.id, processedFilename: filename, fingerprint: "older")
        let preview = await EditorPreview.load(library.photos[0], masterEnabled: false, storage: library.storage)
        XCTAssertTrue(preview.identical)
        XCTAssertEqual(preview.changeNotice, "AI 回圖與原相相同，沒有可見變化")
    }

    func testDividerUsesOnlySharedAspectFitPhotoArea() {
        let size = CGSize(width: 400, height: 300)
        let portrait = CGSize(width: 100, height: 200)
        let wide = CGSize(width: 400, height: 200)
        let rect = PhotoSplit.bounds(original: portrait, processed: wide, in: size)
        XCTAssertEqual(rect, CGRect(x: 125, y: 50, width: 150, height: 200))
        XCTAssertEqual(PhotoSplit.fraction(at: 0, in: rect), 0)
        XCTAssertEqual(PhotoSplit.fraction(at: 275, in: rect), 1)
        XCTAssertEqual(PhotoSplit.fraction(at: 162.5, in: rect), 0.25)
        XCTAssertEqual(PhotoSplit.bounds(original: wide, processed: wide, in: .zero), .zero)
    }

    func testEditorPreviewKeepsOldEditForComparisonButDisplaysOriginalWhenSettingsChange() async throws {
        edits.changePhoto(library.photos[0], option: .pose, enabled: false, in: library)
        let photo = library.photos[0]
        let storage = library.storage
        let fingerprint = EnhancementCoordinator.makeFingerprint(
            originalData: try storage.loadOriginalData(filename: photo.originalFilename),
            effectiveOptions: EnhancementOptions(expand: false, pose: false)
        )
        let filename = try storage.saveProcessed(
            data: TestFixtures.makeImageData(width: 80, height: 60),
            photoID: photo.id, fingerprint: fingerprint, fileExtension: "jpg"
        )
        library.attachProcessedResult(photoID: photo.id, processedFilename: filename, fingerprint: fingerprint)
        let current = await EditorPreview.load(library.photos[0], masterEnabled: true, storage: storage)
        XCTAssertTrue(current.matchesSettings)
        XCTAssertEqual(current.result, .reusedCached)
        XCTAssertTrue(try XCTUnwrap(current.display) === current.processed)
        edits.changePhoto(library.photos[0], option: .quality, enabled: false, in: library)
        let stale = await EditorPreview.load(library.photos[0], masterEnabled: true, storage: storage)
        XCTAssertFalse(stale.matchesSettings)
        XCTAssertEqual(stale.result.title, "舊修圖，未套用")
        XCTAssertTrue(try XCTUnwrap(stale.display) === stale.original)
        XCTAssertNotNil(stale.processed)
    }

    func testHistoryLimitNeverUndoesPartOfTruncatedMasterGesture() {
        edits.changePhoto(library.photos[0], option: nil, enabled: false, in: library)
        let afterMaster = library.photos
        // Two of the master's three snapshots survive at the bottom of Core's stack.
        let singles = LibraryStore.maxUndoHistory - 2
        toggleQuality(on: 1, times: singles)
        XCTAssertEqual(library.undoCount, LibraryStore.maxUndoHistory)
        for _ in 0..<singles { edits.undo(library) }
        XCTAssertEqual(library.undoCount, 2)
        XCTAssertFalse(edits.canUndo(library))
        edits.undo(library)
        XCTAssertEqual(library.photos, afterMaster)
        edits.redo(library)
        XCTAssertFalse(library.photos[1].options.quality)
        XCTAssertEqual(library.photos[0].options, .allOff)
    }

    func testSyncImportAtHistoryLimitDoesNotSplitPreviousMasterChange() {
        let cloud = FakeSyncTransport(kind: .iCloudDrive)
        let session = FrameSync(
            library: library, player: SlideshowController(clock: MockSlideshowClock()),
            adapter: LoopbackNearbyNetwork().receiverEndpoint, cloud: cloud
        ) { [edits] in edits?.record() }
        toggleQuality(on: 1, times: LibraryStore.maxUndoHistory - 4)
        let before = library.photos
        edits.changePhoto(before[0], option: nil, enabled: false, in: library)
        let afterMaster = library.photos
        XCTAssertEqual(library.undoCount, LibraryStore.maxUndoHistory)
        let incoming = TestFixtures.receivedPhoto(source: .iCloudDrive)
        XCTAssertTrue(cloud.simulateReceive(incoming).isAccepted)
        XCTAssertEqual(cloud.simulateReceive(incoming), .duplicateSkipped)
        XCTAssertEqual(session.sync.lastImportedPhotoCount, 1)
        XCTAssertEqual(library.photos.count, 3)
        edits.undo(library)
        XCTAssertEqual(library.photos, afterMaster)
        edits.undo(library)
        XCTAssertEqual(library.photos, before)
        edits.redo(library)
        XCTAssertEqual(library.photos, afterMaster)
        edits.redo(library)
        XCTAssertEqual(library.photos.count, 3)
    }

    private func toggleQuality(on index: Int, times: Int) {
        for _ in 0..<times {
            let photo = library.photos[index]
            edits.changePhoto(photo, option: .quality, enabled: !photo.options.quality, in: library)
        }
    }
}
