import XCTest
@testable import ePhotoFrame

@MainActor
final class EnhanceSessionTests: XCTestCase {
    private var library: LibraryStore!
    private var keys: InMemoryAPIKeyStore!
    private var routes: InMemoryGeminiEndpointStore!
    private var client: RecordingImageEnhancingClient!
    private var detector: ControllablePoseSubjectDetector!
    private var enhancer: EnhancementCoordinator!

    override func setUp() async throws {
        library = try makeTestLibrary()
        keys = InMemoryAPIKeyStore(initialKey: UUID().uuidString)
        routes = InMemoryGeminiEndpointStore()
        detector = ControllablePoseSubjectDetector.singlePerson
        client = RecordingImageEnhancingClient { _, call in
            try PosePaintingImageClient.paintResponse(for: call.imageData)
        }
        configureEnhancer()
    }

    private func configureEnhancer() {
        enhancer = EnhancementCoordinator(
            libraryStore: library, apiKeyStore: keys, routeStore: routes,
            planner: EnhancementPlanner(subjectDetector: detector), client: client
        )
    }

    private func makeSession(_ scope: EnhanceSession.Scope = .all) -> EnhanceSession {
        EnhanceSession(library: library, enhancer: enhancer, keys: keys, routes: routes, scope: scope)
    }

    private func start(_ session: EnhanceSession) async throws {
        await session.run()
        XCTAssertEqual(session.phase, .consent)
        session.consent(to: try XCTUnwrap(session.route))
        await session.run()
    }

    func testSingleOnlyChecksSelectedOriginalAndFinishesLocallyWithoutCreatingSend() async throws {
        let other = TestFixtures.makePortraitSceneData(width: 48, height: 48, backgroundColor: .systemBlue)
        let selected = TestFixtures.makePortraitSceneData(width: 64, height: 36, backgroundColor: .systemOrange)
        let photos = try library.add(imageDataList: [other, selected])
        let session = makeSession(.single(photos[1].id))
        try await start(session)

        XCTAssertEqual(session.phase, .completed)
        XCTAssertEqual(session.photos, [photos[1]])
        XCTAssertEqual(detector.recordedImages.map(\.width), [64, 64])
        XCTAssertEqual(detector.recordedImages.map(\.height), [36, 36])
        XCTAssertEqual(library.photos[0], photos[0])
        let edit = try XCTUnwrap(session.results[photos[1].id]?.edit)
        XCTAssertEqual(edit.id, library.photos[1].id)
        XCTAssertEqual(edit.processedFilename, library.photos[1].processedFilename)
        XCTAssertEqual(edit.processedFingerprint, library.photos[1].processedFingerprint)
        XCTAssertEqual(try library.storage.loadOriginalData(filename: photos[1].originalFilename), selected)
        let calls = await client.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(ImageMetadata.dimensions(of: try XCTUnwrap(calls.first?.imageData)), ImageDimensions(width: 64, height: 36))
        XCTAssertTrue(calls.last?.prompt.contains("自然修姿") == true)
        XCTAssertEqual(PendingSendStore(storage: library.storage).load(), .none)
        let reopened = LibraryStore(storage: library.storage)
        XCTAssertEqual(reopened.photos[1].processedFilename, library.photos[1].processedFilename)
        XCTAssertNotNil(reopened.photos[1].processedFilename)
        XCTAssertEqual(
            reopened.photos[1].processedOrigin,
            .protectedPose(signature: ProtectedPoseSignature.make(styles: [.posture]))
        )
    }

    func testFirstPoseAndLegacyRedoCompareImmediatelyWithSavedPhoto() async throws {
        let data = TestFixtures.makePortraitSceneData(width: 64, height: 48)
        var photos = try library.add(imageDataList: [data, data])
        let oldName = try library.storage.saveProcessed(
            data: data, photoID: photos[1].id, fingerprint: "legacy", fileExtension: "png"
        )
        photos[1].processedFilename = oldName
        photos[1].processedFingerprint = "legacy"
        photos[1].processedOrigin = .legacyLocal
        try library.storage.save(LibraryManifest(photos: photos))
        library = LibraryStore(storage: library.storage)
        configureEnhancer()
        XCTAssertNil(library.photos[0].processedOrigin)
        XCTAssertEqual(library.photos[1].processedOrigin, .legacyLocal)

        for photo in library.photos {
            let session = makeSession(.single(photo.id))
            try await start(session)
            XCTAssertEqual(session.phase, .completed)
            XCTAssertEqual(session.requestCount, 1)
            let edit = try XCTUnwrap(session.results[photo.id]?.edit)
            // This is the equality guard used by ComparisonView.Local.
            XCTAssertTrue(library.photos.contains(edit))
            XCTAssertEqual(edit.id, photo.id)
            XCTAssertNotEqual(edit.processedFilename, photo.processedFilename)
            XCTAssertEqual(edit.processedOrigin, .protectedPose(signature: ProtectedPoseSignature.make(styles: [.posture])))
            let preview = await EditorPreview.load(edit, masterEnabled: true, storage: library.storage)
            XCTAssertNotNil(preview.original)
            XCTAssertNotNil(preview.processed)
            XCTAssertTrue(preview.matchesSettings)
            XCTAssertFalse(preview.identical)
            library.setPose(photo: photo.id, enabled: true, styles: [.slim])
            XCTAssertFalse(library.photos.contains(edit), "A later settings change must invalidate the comparison")
        }
        let calls = await client.calls
        XCTAssertEqual(calls.count, 2)
    }

    func testUnsafeResponsePreservesVersionAndRequiresExplicitRetry() async throws {
        let data = TestFixtures.makePortraitSceneData(width: 64, height: 48)
        let photo = try library.add(imageDataList: [data])[0]
        let previous = try library.storage.saveProcessed(
            data: data, photoID: photo.id, fingerprint: "previous", fileExtension: "png"
        )
        library.attachProcessedResult(photoID: photo.id, processedFilename: previous, fingerprint: "previous")
        let before = library.photos
        await client.setHandler { index, call in
            try PosePaintingImageClient.paintResponse(
                for: call.imageData, overrideSize: index == 0 ? CGSize(width: 32, height: 64) : nil
            )
        }

        let session = makeSession()
        try await start(session)
        XCTAssertEqual(session.phase, .issue)
        let issue = try XCTUnwrap(session.issue)
        guard case .unsafeResult(let detail) = issue.error else { return XCTFail("Expected unsafe result") }
        XCTAssertEqual(issue.position, "第 1／1 張 · 自然修姿")
        XCTAssertTrue(issue.reason.contains(detail))
        XCTAssertTrue(issue.summary.contains("未有儲存，原相及已有版本不變，此請求可能已收費"))
        XCTAssertTrue(issue.allowsRetry)
        XCTAssertFalse(issue.needsKey)
        XCTAssertEqual(library.photos, before)
        XCTAssertEqual(try library.storage.loadProcessedData(filename: previous), data)
        await session.run()
        let initialCalls = await client.calls
        XCTAssertEqual(initialCalls.count, 1)
        session.resume(skipping: false)
        await session.run()
        let retriedCalls = await client.calls
        XCTAssertEqual(retriedCalls.count, 2)
        XCTAssertEqual(session.phase, .completed)
        XCTAssertEqual(session.results[photo.id]?.edit, library.photos.first)
    }

    func testBatchCountsOneRequestPerEnabledPhotoAndKeepsPerPhotoSettingsAndSelection() async throws {
        let wide = TestFixtures.makePortraitSceneData(width: 64, height: 36)
        let standard = TestFixtures.makePortraitSceneData(width: 64, height: 48)
        let photos = try library.add(imageDataList: [wide, standard, standard])
        library.setPose(photo: photos[0].id, enabled: true, styles: [.posture, .slim])
        library.setPose(photo: photos[1].id, enabled: true, styles: [.slim])
        library.setOption(photo: photos[2].id, option: .pose, value: false)
        let session = makeSession()
        try library.add(imageDataList: [wide])
        await session.run()
        XCTAssertEqual(session.phase, .consent)
        XCTAssertEqual(session.uploads.map(\.id), [photos[0].id, photos[1].id])
        XCTAssertEqual(session.requestCount, 2)
        XCTAssertEqual(session.uploads.map { $0.plan.requestCount }, [1, 1])
        XCTAssertEqual(session.uploads[0].plan.remainingSteps, [.pose([.posture, .slim])])
        XCTAssertEqual(session.uploads[1].plan.remainingSteps, [.pose([.slim])])
        XCTAssertEqual(session.results[photos[2].id], .skipped([.allOptionsDisabled]))
        let before = await client.calls
        XCTAssertTrue(before.isEmpty)
        session.consent(to: .direct)
        await session.run()
        let calls = await client.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls.map(\.expandToFourByThree), [false, false])
        XCTAssertEqual(ImageMetadata.dimensions(of: try XCTUnwrap(calls.last?.imageData)), ImageDimensions(width: 64, height: 48))
        XCTAssertNil(library.photos.last?.processedFilename)
        XCTAssertEqual(session.phase, .completed)
    }

    func testNoApplicableStepsExplainsSkipsWithoutKeyRouteOrConsent() async throws {
        detector.setDetection(PoseSubjectDetection(faces: [], humans: []))
        let photo = try library.add(imageDataList: [TestFixtures.makeImageData(width: 64, height: 48)])[0]
        try keys.deleteAPIKey()
        routes.setSimulatedReadError(.readFailed)
        let session = makeSession()
        await session.run()
        XCTAssertEqual(session.phase, .completed)
        XCTAssertEqual(session.results[photo.id], .skipped([.noPersonDetected]))
        XCTAssertEqual(session.requestCount, 0)
        library.setMaster(false)
        let disabled = makeSession()
        await disabled.run()
        XCTAssertEqual(disabled.results[photo.id], .skipped([.masterDisabled]))
        let calls = await client.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testCacheHitNeedsNeitherKeyNorConsent() async throws {
        let photo = try library.add(imageDataList: [TestFixtures.makePortraitSceneData(width: 64, height: 36)])[0]
        try await start(makeSession())
        try keys.deleteAPIKey()
        routes.setSimulatedReadError(.readFailed)
        let cached = makeSession()
        await cached.run()
        XCTAssertEqual(cached.phase, .completed)
        XCTAssertEqual(cached.results[photo.id], .cached(library.photos[0]))
        let calls = await client.calls
        XCTAssertEqual(calls.count, 1)
    }

    func testSavingKeyStillRequiresConsentAndChangedOptionsCannotUpload() async throws {
        let photo = try library.add(imageDataList: [TestFixtures.makePortraitSceneData(width: 64, height: 36)])[0]
        try keys.deleteAPIKey()
        let session = makeSession()
        await session.run()
        XCTAssertEqual(session.phase, .missingKey)
        try keys.saveAPIKey(UUID().uuidString)
        session.keySaved()
        await session.run()
        XCTAssertEqual(session.phase, .consent)
        library.setPose(photo: photo.id, enabled: true, styles: [.slim])
        session.consent(to: .direct)
        await session.run()
        XCTAssertEqual(session.issue?.error, .settingsChanged)
        XCTAssertFalse(try XCTUnwrap(session.issue).allowsRetry)
        let calls = await client.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testRouteChangeBetweenPhotosRecountsOnlyOutstandingPhotosAndRequiresConsent() async throws {
        let data = TestFixtures.makePortraitSceneData(width: 64, height: 36)
        let photos = try library.add(imageDataList: [data, data])
        let base = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let store = try XCTUnwrap(routes)
        await client.setHandler { index, call in
            if index == 0 { try store.saveCustom(base) }
            return try PosePaintingImageClient.paintResponse(for: call.imageData)
        }
        let session = makeSession()
        try await start(session)
        XCTAssertEqual(session.phase, .checking)
        await session.run()
        XCTAssertEqual(session.phase, .consent)
        XCTAssertEqual(session.route, .custom(base))
        XCTAssertEqual(session.uploads.map(\.id), [photos[1].id])
        XCTAssertEqual(session.requestCount, 1)
        session.consent(to: .direct)
        XCTAssertEqual(session.phase, .consent)
        let before = await client.calls
        XCTAssertEqual(before.map(\.route), [.direct])
        session.consent(to: .custom(base))
        await session.run()
        XCTAssertEqual(session.phase, .completed)
        let calls = await client.calls
        XCTAssertEqual(calls.dropFirst(1).map(\.route), [.custom(base)])
    }

    func testUnreadableRouteCannotFallBackToDirect() async throws {
        try library.add(imageDataList: [TestFixtures.makePortraitSceneData(width: 64, height: 36)])
        let session = makeSession()
        routes.setSimulatedReadError(.readFailed)
        await session.run()
        XCTAssertEqual(session.issue?.error, .routeUnavailable)
        XCTAssertNil(session.route)
        routes.setSimulatedReadError(nil)
        session.resume(skipping: false)
        await session.run()
        XCTAssertEqual(session.phase, .consent)
        let calls = await client.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testStopDuringSecondPhotoKeepsFirstAndCancelsRemaining() async throws {
        let data = TestFixtures.makePortraitSceneData(width: 64, height: 36)
        let photos = try library.add(imageDataList: [data, data])
        let session = makeSession()
        await client.setHandler { [weak session] index, call in
            if index == 1, let session {
                await MainActor.run {
                    XCTAssertEqual(session.progress?.photoID, photos[1].id)
                    XCTAssertEqual(session.progress?.step, .pose([.posture]))
                    session.stop()
                }
                try await Task.sleep(for: .seconds(2))
            }
            return try PosePaintingImageClient.paintResponse(for: call.imageData)
        }
        try await start(session)
        XCTAssertEqual(session.phase, .completed)
        XCTAssertTrue(session.stopped)
        XCTAssertNotNil(library.photos[0].processedFilename)
        XCTAssertNil(library.photos[1].processedFilename)
        XCTAssertEqual(session.results[photos[1].id], .stopped)
        let calls = await client.calls
        XCTAssertEqual(calls.count, 2)
    }

    func testStorageErrorWaitsForManualRetryAndKeepsRetryRestrictions() async throws {
        let data = TestFixtures.makePortraitSceneData(width: 64, height: 48)
        let photo = try library.add(imageDataList: [data])[0]
        await client.setHandler { index, call in
            if index == 0 { throw CocoaError(.fileWriteOutOfSpace) }
            return try PosePaintingImageClient.paintResponse(for: call.imageData)
        }
        let session = makeSession()
        try await start(session)
        let issue = try XCTUnwrap(session.issue)
        XCTAssertNil(issue.error)
        XCTAssertEqual(issue.reason, "未能讀取或儲存相片。")
        XCTAssertTrue(issue.suggestion.contains("可用空間"))
        XCTAssertTrue(issue.allowsRetry)
        XCTAssertFalse(issue.needsKey)
        await session.run()
        XCTAssertEqual(session.phase, .issue)
        let before = await client.calls
        XCTAssertEqual(before.count, 1)
        XCTAssertNil(library.photos[0].processedFilename)

        session.resume(skipping: false)
        await session.run()
        let after = await client.calls
        XCTAssertEqual(after.count, 2)
        XCTAssertEqual(session.phase, .completed)
        XCTAssertNotNil(session.results[photo.id]?.edit)

        for error in [AIError.settingsChanged, .missingKey, .unauthorized, .cancelled, .consentRequired] {
            let blocked = EnhanceSession.Issue(photo: photo, photoPosition: issue.photoPosition,
                                               error: error, duringCheck: false)
            XCTAssertFalse(blocked.allowsRetry, "\(error)")
        }
    }

    func testManualRetryAfterPoseFailureRunsSinglePoseRequestAndCompletes() async throws {
        let data = TestFixtures.makePortraitSceneData(width: 64, height: 36)
        let photo = try library.add(imageDataList: [data])[0]
        await client.setHandler { index, call in
            if index == 0 { throw AIError.offline }
            return try PosePaintingImageClient.paintResponse(for: call.imageData)
        }
        let session = makeSession()
        try await start(session)
        XCTAssertEqual(session.phase, .issue)
        XCTAssertEqual(session.issue?.position, "第 1／1 張 · 自然修姿")
        XCTAssertNil(library.photos[0].processedFilename)
        await session.run()
        let before = await client.calls
        XCTAssertEqual(before.count, 1)
        let reopened = makeSession()
        await reopened.run()
        XCTAssertEqual(reopened.requestCount, 1)
        session.resume(skipping: false)
        await session.run()
        let calls = await client.calls
        XCTAssertEqual(calls.map(\.expandToFourByThree), [false, false])
        guard calls.count == 2 else { return }
        XCTAssertEqual(ImageMetadata.dimensions(of: calls[1].imageData), ImageDimensions(width: 64, height: 36))
        XCTAssertTrue(calls[1].prompt.contains("自然修姿"))
        XCTAssertNotNil(session.results[photo.id]?.edit)
        XCTAssertEqual(session.phase, .completed)
    }

    func testSkippingOnlyFailureCanFinishWithoutEditOrResubmission() async throws {
        let photo = try library.add(imageDataList: [TestFixtures.makePortraitSceneData(width: 64, height: 36)])[0]
        await client.setHandler { _, _ in throw AIError.server(status: 503, message: "private detail") }
        let session = makeSession()
        try await start(session)
        session.resume(skipping: true)
        await session.run()
        XCTAssertEqual(session.phase, .completed)
        guard case .failed(let reason) = session.results[photo.id] else { return XCTFail("Missing failure") }
        XCTAssertFalse(reason.contains("private detail"))
        let calls = await client.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertNil(library.photos[0].processedFilename)
    }

    func testRouteSwitchAfterFailureRequiresFreshConsentWithoutRepeatingCompletedPhotos() async throws {
        let data = TestFixtures.makePortraitSceneData(width: 64, height: 36)
        let photos = try library.add(imageDataList: [data, data])
        await client.setHandler { index, call in
            if index == 1 { throw AIError.offline }
            return try PosePaintingImageClient.paintResponse(for: call.imageData)
        }
        let session = makeSession()
        try await start(session)
        XCTAssertEqual(session.phase, .issue)
        XCTAssertNotNil(library.photos[0].processedFilename)
        XCTAssertNil(library.photos[1].processedFilename)

        let other = try GeminiEndpoint.normalizeCustomBase("https://other.example.invalid")
        try routes.saveCustom(other)
        session.resume(skipping: false)
        await session.run()
        XCTAssertEqual(session.phase, .checking)
        await session.run()
        XCTAssertEqual(session.phase, .consent)
        XCTAssertEqual(session.route, .custom(other))
        XCTAssertEqual(session.uploads.map(\.id), [photos[1].id])
        XCTAssertEqual(session.requestCount, 1)
        let calls = await client.calls
        XCTAssertEqual(calls.count, 2)
    }

    func testEnhancingPreservesPendingBytesAndPreviouslySelectedEdit() async throws {
        let data = TestFixtures.makePortraitSceneData(width: 64, height: 36)
        let photos = try library.add(imageDataList: [data, data])
        let old = TestFixtures.makeImageData(width: 64, height: 48, color: .green)
        let oldName = try library.storage.saveProcessed(data: old, photoID: photos[1].id,
                                                       fingerprint: "previous", fileExtension: "jpg")
        library.attachProcessedResult(photoID: photos[1].id, processedFilename: oldName, fingerprint: "previous")
        let pending = PendingSendStore(storage: library.storage)
        let hash = SyncPayload.sha256Hex(for: data)
        try pending.create(items: [
            PendingSendItem(photoID: photos[0].id, variant: .original, originalFilename: photos[0].originalFilename,
                            originalSHA256: hash, byteCount: data.count, confirmed: true),
            PendingSendItem(photoID: photos[1].id, variant: .processed, originalFilename: photos[1].originalFilename,
                            originalSHA256: hash, processedFilename: oldName, processedSHA256: SyncPayload.sha256Hex(for: old),
                            processedFingerprint: "previous", byteCount: old.count)
        ])
        let before = try Data(contentsOf: pending.fileURL)
        let session = makeSession()
        try await start(session)
        XCTAssertEqual(session.phase, .completed)
        XCTAssertNotEqual(library.photos[1].processedFilename, oldName)
        XCTAssertEqual(try Data(contentsOf: pending.fileURL), before)
        XCTAssertEqual(try library.storage.loadProcessedData(filename: oldName), old)
    }
}
