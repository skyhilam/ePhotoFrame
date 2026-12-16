import SwiftUI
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

    func testStartButtonPrecedesEffectsOnlyOnNarrowScreensThroughLargeType() {
        XCTAssertTrue(EnhancementCard.leadsWithStart(wide: false, typeSize: .large))
        XCTAssertTrue(EnhancementCard.leadsWithStart(wide: false, typeSize: .medium))
        XCTAssertFalse(EnhancementCard.leadsWithStart(wide: true, typeSize: .large))
        XCTAssertFalse(EnhancementCard.leadsWithStart(wide: false, typeSize: .xLarge))
        XCTAssertFalse(EnhancementCard.leadsWithStart(wide: false, typeSize: .accessibility1))
    }

    func testImportSwitchAndEditStayLocalUntilStartAndConsent() async throws {
        let library = try XCTUnwrap(library)
        let edits = try XCTUnwrap(edits)
        let keys = InMemoryAPIKeyStore(initialKey: UUID().uuidString)
        let routes = InMemoryGeminiEndpointStore()
        let detector = RecordingPersonDetector(containsPerson: true)
        let client = RecordingImageEnhancingClient(responses: [
            EnhancedImageResult(imageData: TestFixtures.makeImageData(width: 80, height: 60), mimeType: "image/jpeg")
        ])
        let coordinator = EnhancementCoordinator(
            libraryStore: library, apiKeyStore: keys, routeStore: routes,
            planner: EnhancementPlanner(personDetector: detector), client: client
        )
        var opened: EnhanceSession?
        let editor = EditorView(
            preview: nil, enhancing: false, addPhotos: {}, showPhoto: {}, showRoom: {},
            enhance: { scope in
                opened = EnhanceSession(library: library, enhancer: coordinator, keys: keys, routes: routes, scope: scope)
            },
            send: { XCTFail("傳送不應自動開始") }, resumeTitle: nil, resume: {}
        )
        let host = UIHostingController(rootView: editor.environment(library).environment(edits).environment(coordinator))
        for size in [CGSize(width: 390, height: 844), CGSize(width: 375, height: 812), CGSize(width: 320, height: 568)] {
            host.view.frame = CGRect(origin: .zero, size: size)
            host.view.layoutIfNeeded()
            XCTAssertNil(opened)
        }
        let added = try library.add(imageDataList: [TestFixtures.makeImageData(width: 64, height: 48)])[0]
        library.select(id: added.id)
        host.view.layoutIfNeeded()
        edits.changePhoto(added, option: .quality, enabled: false, in: library)
        edits.changePhotoPose(added, styles: [.posture, .arrange], in: library)
        edits.changeBatch(option: .expand, enabled: false, override: false, in: library)
        library.selectPrevious()
        host.view.layoutIfNeeded()
        library.selectNext()
        host.view.layoutIfNeeded()
        let selected = try XCTUnwrap(library.selectedPhoto)
        let preview = await EditorPreview.load(selected, masterEnabled: true, storage: library.storage)
        XCTAssertNotNil(preview.original)
        XCTAssertNil(preview.processed)
        XCTAssertNil(opened)
        XCTAssertTrue(detector.recordedInputs.isEmpty)
        XCTAssertTrue(coordinator.inFlightPhotoIDs.isEmpty)
        let browsingCalls = await client.calls
        XCTAssertTrue(browsingCalls.isEmpty)

        let selection = EditorEnhancementSelection(library: library, allPhotos: false)
        editor.enhance(try XCTUnwrap(selection.scope))
        let session = try XCTUnwrap(opened)
        library.selectPrevious()
        XCTAssertEqual(session.photos, [selected])
        XCTAssertEqual(selected.id, added.id)
        await session.run()
        XCTAssertEqual(session.phase, .consent)
        XCTAssertEqual(session.requestCount, 1)
        let checkingCalls = await client.calls
        XCTAssertTrue(checkingCalls.isEmpty)
        session.consent(to: .direct)
        await session.run()
        let confirmedCalls = await client.calls
        XCTAssertEqual(confirmedCalls.count, 1)
        XCTAssertEqual(session.phase, .completed)
        XCTAssertNotNil(library.photos.last?.processedFilename)
        XCTAssertTrue(library.photos.dropLast().allSatisfy { $0.processedFilename == nil })
    }

    func testStartButtonCountsPerPhotoSettingsAndExplainsDisabledScopes() {
        func selection(all: Bool) -> EditorEnhancementSelection {
            EditorEnhancementSelection(library: library, allPhotos: all)
        }
        XCTAssertEqual(selection(all: true).title, "開始修姿 · 全部 2 張")
        edits.changePhoto(library.photos[0], option: nil, enabled: false, in: library)
        XCTAssertNil(selection(all: false).scope)
        XCTAssertNotNil(selection(all: false).disabledReason)
        XCTAssertEqual(selection(all: true).title, "開始修姿 · 其中 1 張")
        guard case .all = selection(all: true).scope else { return XCTFail("應保留批次範圍") }

        edits.changeBatch(option: nil, enabled: false, override: true, in: library)
        XCTAssertNil(selection(all: true).scope)
        XCTAssertNotNil(selection(all: true).disabledReason)
        edits.undo(library)
        edits.undo(library)
        edits.changePhotoPose(library.photos[0], styles: [.slim], in: library)
        edits.changeBatch(option: nil, enabled: false, override: false, in: library)
        XCTAssertFalse(library.aiSettings.batchOptions.hasAnyEnabled)
        XCTAssertEqual(selection(all: true).title, "開始修姿 · 其中 1 張")
        XCTAssertNotNil(selection(all: true).scope)
        library.setMaster(false)
        XCTAssertNil(selection(all: false).scope)
        XCTAssertNil(selection(all: true).scope)
        XCTAssertTrue(selection(all: true).disabledReason?.contains("已關閉") == true)
    }

    func testPhotoPoseCombinationIsOneUndoAndRedo() {
        edits.changePhoto(library.photos[0], option: .pose, enabled: false, in: library)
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
        edits.changePhoto(library.photos[0], option: .pose, enabled: false, in: library)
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
        XCTAssertEqual(after[0].options, EnhancementOptions(poseStyles: styles))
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
        edits.changePhoto(library.photos[0], option: .pose, enabled: false, in: library)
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
        let photo = library.photos[0]
        let storage = library.storage
        let fingerprint = EnhancementCoordinator.makeFingerprint(
            originalData: try storage.loadOriginalData(filename: photo.originalFilename),
            effectiveOptions: EnhancementOptions(pose: true, poseStyles: [.posture])
        )
        let filename = try storage.saveProcessed(
            data: TestFixtures.makeImageData(width: 80, height: 60),
            photoID: photo.id, fingerprint: fingerprint, fileExtension: "jpg"
        )
        library.attachProtectedPoseResult(
            photoID: photo.id,
            processedFilename: filename,
            fingerprint: fingerprint,
            signature: ProtectedPoseSignature.make(styles: [.posture])
        )
        let current = await EditorPreview.load(library.photos[0], masterEnabled: true, storage: storage)
        XCTAssertTrue(current.matchesSettings)
        XCTAssertEqual(current.result, .reusedCached)
        XCTAssertTrue(try XCTUnwrap(current.display) === current.processed)
        let edited = await EditorPreview.thumbnail(library.photos[0], showCurrentEdit: true, storage: storage)
        XCTAssertEqual(edited?.width, 80)
        let paused = await EditorPreview.thumbnail(library.photos[0], showCurrentEdit: false, storage: storage)
        XCTAssertEqual(paused?.width, 64)
        edits.changePhoto(library.photos[0], option: .pose, enabled: false, in: library)
        let stale = await EditorPreview.load(library.photos[0], masterEnabled: true, storage: storage)
        XCTAssertFalse(stale.matchesSettings)
        XCTAssertEqual(stale.result.title, "舊修圖，未套用")
        XCTAssertTrue(try XCTUnwrap(stale.display) === stale.original)
        XCTAssertNotNil(stale.processed)
        XCTAssertEqual(stale.redo, "請在「相片」為這張相片開啟「自然修姿」，再按「開始修姿」。")
        XCTAssertFalse(stale.redo.contains("傳送"))
        let thumbnail = await EditorPreview.thumbnail(library.photos[0], showCurrentEdit: true, storage: storage)
        XCTAssertEqual(thumbnail?.width, 64)

        // A decoded thumbnail may still be in memory after the file disappears.
        edits.undo(library)
        try FileManager.default.removeItem(at: storage.processedURL(for: filename))
        let missing = await EditorPreview.load(library.photos[0], masterEnabled: true, storage: storage)
        XCTAssertFalse(missing.matchesSettings)
        XCTAssertNil(missing.processed)
        XCTAssertTrue(try XCTUnwrap(missing.display) === missing.original)
        let fallback = await EditorPreview.thumbnail(library.photos[0], showCurrentEdit: true, storage: storage)
        XCTAssertEqual(fallback?.width, 64)
    }

    func testHistoryLimitNeverUndoesPartOfTruncatedMasterGesture() {
        edits.changeBatch(option: nil, enabled: false, override: false, in: library)
        // Enabling photo 0 after global pause creates a 2-snapshot gesture (batch/other off + setMaster true).
        edits.changePhoto(library.photos[0], option: nil, enabled: true, in: library)
        let afterMaster = library.photos
        // One of the master's two snapshots survives at the bottom of Core's stack.
        let singles = LibraryStore.maxUndoHistory - 1
        togglePose(on: 1, times: singles)
        XCTAssertEqual(library.undoCount, LibraryStore.maxUndoHistory)
        for _ in 0..<singles { edits.undo(library) }
        XCTAssertEqual(library.undoCount, 1)
        XCTAssertFalse(edits.canUndo(library))
        edits.undo(library)
        XCTAssertEqual(library.photos, afterMaster)
        edits.redo(library)
        XCTAssertTrue(library.photos[1].options.pose)
        XCTAssertEqual(library.photos[0].options, .default)
    }

    func testSyncImportAtHistoryLimitDoesNotSplitPreviousMasterChange() {
        let cloud = FakeSyncTransport(kind: .iCloudDrive)
        let session = FrameSync(
            library: library, player: SlideshowController(clock: MockSlideshowClock()),
            adapter: LoopbackNearbyNetwork().receiverEndpoint, cloud: cloud
        ) { [edits] in edits?.record() }
        togglePose(on: 1, times: LibraryStore.maxUndoHistory - 4)
        library.setMaster(false)
        edits.record()
        let before = library.photos
        edits.changePhoto(before[0], option: nil, enabled: true, in: library)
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

    private func togglePose(on index: Int, times: Int) {
        for _ in 0..<times {
            let photo = library.photos[index]
            edits.changePhoto(photo, option: .pose, enabled: !photo.options.pose, in: library)
        }
    }

    func testReopeningMasterAndBatchKeepLegacyQualityExpandOnlyPoseDisabled() throws {
        let dir = try TestFixtures.makeTemporaryDirectory(prefix: "LegacyEditorEdits")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let storage = PhotoStorage(baseDirectory: dir)
        let photoID = UUID()
        let img = TestFixtures.makeImageData(width: 64, height: 48, color: .cyan)
        let origName = try storage.saveOriginal(data: img, preferredExtension: "jpg", id: photoID)

        let legacyJSON = """
        {
          "schemaVersion": 1,
          "aiSettings": {
            "masterEnabled": false,
            "batchOptions": {
              "quality": true,
              "expand": true,
              "pose": false,
              "poseStyles": ["posture"]
            }
          },
          "photos": [
            {
              "id": "\(photoID.uuidString)",
              "createdAt": "2026-01-01T00:00:00Z",
              "originalFilename": "\(origName)",
              "options": {
                "quality": true,
                "expand": true,
                "pose": false,
                "poseStyles": ["posture"]
              },
              "isCustomized": false
            }
          ]
        }
        """
        try Data(legacyJSON.utf8).write(to: storage.libraryFileURL, options: [.atomic])
        let legacyLibrary = LibraryStore(storage: storage)
        let legacyEdits = EditorEdits()

        let initialUndo = legacyLibrary.undoCount
        legacyEdits.changePhoto(legacyLibrary.photos[0], option: .quality, enabled: false, in: legacyLibrary)
        legacyEdits.changePhoto(legacyLibrary.photos[0], option: .expand, enabled: false, in: legacyLibrary)
        legacyEdits.changeBatch(option: .quality, enabled: false, override: true, in: legacyLibrary)
        legacyEdits.changeBatch(option: .expand, enabled: false, override: true, in: legacyLibrary)
        XCTAssertEqual(legacyLibrary.undoCount, initialUndo)
        XCTAssertTrue(legacyLibrary.photos[0].options.quality)
        XCTAssertTrue(legacyLibrary.photos[0].options.expand)

        // 重新打開總開關：不可將舊 q/e-only 的相靜默改為修姿開啟
        legacyEdits.changeBatch(option: nil, enabled: true, override: false, in: legacyLibrary)
        XCTAssertTrue(legacyLibrary.aiSettings.masterEnabled)
        XCTAssertFalse(legacyLibrary.photos[0].options.pose)
        XCTAssertTrue(legacyLibrary.photos[0].options.quality)
        XCTAssertTrue(legacyLibrary.photos[0].options.expand)

        // 總開關關後再開亦維持 pose=false，且可單步復原/重做
        legacyEdits.changeBatch(option: nil, enabled: false, override: false, in: legacyLibrary)
        XCTAssertFalse(legacyLibrary.aiSettings.masterEnabled)
        legacyEdits.changeBatch(option: nil, enabled: true, override: false, in: legacyLibrary)
        XCTAssertTrue(legacyLibrary.aiSettings.masterEnabled)
        XCTAssertFalse(legacyLibrary.photos[0].options.pose)

        legacyEdits.undo(legacyLibrary)
        XCTAssertFalse(legacyLibrary.aiSettings.masterEnabled)
        XCTAssertFalse(legacyLibrary.photos[0].options.pose)
        legacyEdits.redo(legacyLibrary)
        XCTAssertTrue(legacyLibrary.aiSettings.masterEnabled)
        XCTAssertFalse(legacyLibrary.photos[0].options.pose)
    }

    func testEditorPreviewRespectsProcessedOriginWithoutPersonDetection() async throws {
        let dir = try TestFixtures.makeTemporaryDirectory(prefix: "PreviewOrigins")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let storage = PhotoStorage(baseDirectory: dir)

        let origData = TestFixtures.makeImageData(width: 64, height: 48, color: .blue)
        let editedData = TestFixtures.makeImageData(width: 80, height: 60, color: .yellow)

        let idLegacy = UUID()
        let idNilOrigin = UUID()
        let idReceived = UUID()
        let orig0 = try storage.saveOriginal(data: origData, preferredExtension: "jpg", id: idLegacy)
        let orig1 = try storage.saveOriginal(data: origData, preferredExtension: "jpg", id: idNilOrigin)
        let orig2 = try storage.saveOriginal(data: origData, preferredExtension: "jpg", id: idReceived)

        let currentPoseFP = EnhancementCoordinator.makeFingerprint(
            originalData: origData,
            steps: [.pose([.posture])]
        )
        let proc0 = try storage.saveProcessed(data: editedData, photoID: idLegacy, fingerprint: currentPoseFP, fileExtension: "jpg")
        let proc1 = try storage.saveProcessed(data: editedData, photoID: idNilOrigin, fingerprint: currentPoseFP, fileExtension: "jpg")
        let proc2 = try storage.saveProcessed(data: editedData, photoID: idReceived, fingerprint: "sync-sha", fileExtension: "jpg")

        let photoLegacy = Photo(
            id: idLegacy,
            originalFilename: orig0,
            processedFilename: proc0,
            processedFingerprint: currentPoseFP,
            processedOrigin: .legacyLocal,
            options: .default,
            isCustomized: false
        )
        let photoNilOrigin = Photo(
            id: idNilOrigin,
            originalFilename: orig1,
            processedFilename: proc1,
            processedFingerprint: currentPoseFP,
            processedOrigin: nil,
            options: .default,
            isCustomized: false
        )
        let photoReceived = Photo(
            id: idReceived,
            originalFilename: orig2,
            processedFilename: proc2,
            processedFingerprint: "sync-sha",
            processedOrigin: .received,
            options: EnhancementOptions(pose: false, poseStyles: [.posture]),
            isCustomized: false
        )

        // 1. 即使指紋欄位相同，.legacyLocal 與 nil 來源絕不可自動採用
        for stalePhoto in [photoLegacy, photoNilOrigin] {
            let preview = await EditorPreview.load(stalePhoto, masterEnabled: true, storage: storage)
            XCTAssertFalse(preview.matchesSettings)
            XCTAssertEqual(preview.result, .stale)
            XCTAssertTrue(try XCTUnwrap(preview.display) === preview.original)
            XCTAssertNotNil(preview.processed)
            XCTAssertEqual(preview.redo, "要用目前設定重修，請在「相片」按「開始修姿」。")
            let thumb = await EditorPreview.thumbnail(stalePhoto, showCurrentEdit: true, storage: storage)
            XCTAssertEqual(thumb?.width, 64)
        }

        // 2. .received 來源在 masterEnabled 時沿用（即使本機 pose 關閉）；關閉 masterEnabled 則顯示原相
        let receivedActive = await EditorPreview.load(photoReceived, masterEnabled: true, storage: storage)
        XCTAssertTrue(receivedActive.matchesSettings)
        XCTAssertEqual(receivedActive.result, .reusedCached)
        XCTAssertTrue(try XCTUnwrap(receivedActive.display) === receivedActive.processed)
        let receivedThumb = await EditorPreview.thumbnail(photoReceived, showCurrentEdit: true, storage: storage)
        XCTAssertEqual(receivedThumb?.width, 80)

        let receivedPaused = await EditorPreview.load(photoReceived, masterEnabled: false, storage: storage)
        XCTAssertFalse(receivedPaused.matchesSettings)
        XCTAssertEqual(receivedPaused.result, .stale)
        XCTAssertTrue(try XCTUnwrap(receivedPaused.display) === receivedPaused.original)
        let pausedThumb = await EditorPreview.thumbnail(photoReceived, showCurrentEdit: false, storage: storage)
        XCTAssertEqual(pausedThumb?.width, 64)
    }
}
