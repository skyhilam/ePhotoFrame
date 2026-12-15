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
        XCTAssertTrue(try XCTUnwrap(current.display) === current.processed)
        edits.changePhoto(library.photos[0], option: .quality, enabled: false, in: library)
        let stale = await EditorPreview.load(library.photos[0], masterEnabled: true, storage: storage)
        XCTAssertFalse(stale.matchesSettings)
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
