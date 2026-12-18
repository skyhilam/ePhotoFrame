import Vision
import XCTest
@testable import ePhotoFrame

@MainActor
final class EnhanceSessionTests: XCTestCase {
    private var library: LibraryStore!
    private var keys: InMemoryAPIKeyStore!
    private var routes: InMemoryGeminiEndpointStore!
    private var client: RecordingImageEnhancingClient!
    private var structured: RecordingStructuredVisionClient!
    private var analyzer: ControllablePoseBodyAnalyzer!
    private var enhancer: EnhancementCoordinator!
    private var original: Data!
    private var corrected: Data!

    override func setUp() async throws {
        library = try makeTestLibrary()
        keys = InMemoryAPIKeyStore(initialKey: UUID().uuidString)
        routes = InMemoryGeminiEndpointStore()
        let before = try PosePipelineFixtures.renderSyntheticPortrait(.init(
            faceCenter: CGPoint(x: 0.43, y: 0.82),
            joints: PoseAnalysisFixtures.makeStandingJoints(overrides: [
                .leftShoulder: CGPoint(x: 0.61, y: 0.74), .rightShoulder: CGPoint(x: 0.39, y: 0.68),
                .neck: CGPoint(x: 0.45, y: 0.74), .nose: CGPoint(x: 0.43, y: 0.82)
            ])
        ))
        let after = try PosePipelineFixtures.renderSyntheticPortrait(.init(
            faceCenter: CGPoint(x: 0.50, y: 0.85), faceRollDegrees: 3,
            joints: PoseAnalysisFixtures.makeStandingJoints(overrides: [
                .neck: CGPoint(x: 0.50, y: 0.75), .nose: CGPoint(x: 0.50, y: 0.85)
            ])
        ))
        original = before.pngData
        corrected = after.pngData
        analyzer = PosePipelineFixtures.makeMatchingAnalyzer([
            (before.analyzed.image.cgImage, before.analyzed.analysis),
            (after.analyzed.image.cgImage, after.analyzed.analysis)
        ], fallback: before.analyzed.analysis)
        client = RecordingImageEnhancingClient(responses: [.init(imageData: corrected, mimeType: "image/png")])
        structured = try visionClient(plan: PosePipelineFixtures.makePlanDictionary())
        configureEnhancer()
    }

    private func visionClient(plan: [String: Any]) throws -> RecordingStructuredVisionClient {
        let proposal = try JSONDecoder().decode(PosePlan.self, from: JSONSerialization.data(withJSONObject: plan))
        return RecordingStructuredVisionClient { _, call in
            if call.responseTypeName == "PosePlan" { return proposal }
            return PosePipelineFixtures.makePassingJudge()
        }
    }

    private func configureEnhancer() {
        enhancer = EnhancementCoordinator(
            libraryStore: library, apiKeyStore: keys, routeStore: routes,
            planner: EnhancementPlanner(bodyAnalyzer: analyzer), client: client, structuredClient: structured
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

    private func adopt(_ session: EnhanceSession) async throws {
        XCTAssertEqual(session.phase, .review)
        session.select(try XCTUnwrap(session.review?.candidates.first?.id))
        session.adoptSelected()
        XCTAssertEqual(session.phase, .saving)
        await session.run()
    }

    private func assertRequestCount(_ expected: Int, line: UInt = #line) async {
        let images = await client.calls
        let analyses = await structured.calls
        XCTAssertEqual(images.count + analyses.count, expected, line: line)
    }

    func testChangedLaterPhotoInvalidatesWholeBatchBeforeFirstUpload() async throws {
        let photos = try library.add(imageDataList: [original, original])
        let session = makeSession()
        await session.run()
        XCTAssertEqual(session.phase, .consent)
        XCTAssertEqual(session.requestCount, 6)
        library.setPoseIntent(photo: photos[1].id, enabled: true, intent: .redesign)
        session.consent(to: .direct)
        await session.run()
        XCTAssertEqual(session.issue?.error, .settingsChanged)
        XCTAssertEqual(session.issue?.photo.id, photos[1].id)
        XCTAssertEqual(session.issue?.photoPosition, "第 2／2 張")
        await assertRequestCount(0)
        XCTAssertTrue(enhancer.candidateStore.storedRunIDs().isEmpty)
    }

    func testPostureRequiresThreeRequestConsentBeforeAnyUpload() async throws {
        try library.add(imageDataList: [TestFixtures.makePortraitSceneData(width: 64, height: 48)])
        let session = makeSession()
        await session.run()
        await session.run()
        XCTAssertEqual(session.phase, .consent)
        XCTAssertEqual(session.requestCount, 3)
        await assertRequestCount(0)
        session.discardAll()
        await session.run()
        await assertRequestCount(0)
    }

    func testSingleCandidateRequiresSelectionAndSavedPhotoIsImmediatelyComparable() async throws {
        let photos = try library.add(imageDataList: [original, original])
        let session = makeSession(.single(photos[1].id))
        try await start(session)
        XCTAssertEqual(session.photos, [photos[1]])
        await assertRequestCount(3)
        let calls = await structured.calls
        XCTAssertEqual(calls.map(\.images.count), [1, 2])
        XCTAssertNil(session.selectedID)
        session.select(UUID())
        session.adoptSelected()
        await session.run()
        XCTAssertEqual(session.phase, .review)
        XCTAssertNil(session.results[photos[1].id])
        XCTAssertEqual(library.photos, photos)
        XCTAssertNil(try XCTUnwrap(session.review).singleRemainingMessage)
        XCTAssertEqual(enhancer.candidateStore.storedRunIDs().count, 1)
        try await adopt(session)
        XCTAssertEqual(session.phase, .completed)
        let edit = try XCTUnwrap(session.results[photos[1].id]?.edit)
        XCTAssertEqual(edit, library.photos[1])
        XCTAssertEqual(library.photos[0], photos[0])
        XCTAssertEqual(edit.processedOrigin, .protectedPose(signature: ProtectedPoseSignature.make(intent: .posture)))
        XCTAssertEqual(edit.processedFingerprint, EnhancementCoordinator.makePoseFingerprint(originalData: original, intent: .posture))
        let name = try XCTUnwrap(edit.defaultProcessedFilename(masterEnabled: true))
        XCTAssertNotNil(library.storage.thumbnail(for: name, isProcessed: true, maxPixelSize: 2048))
        XCTAssertEqual(try library.storage.loadOriginalData(filename: edit.originalFilename), original)
        XCTAssertEqual(LibraryStore(storage: library.storage).photos[1].processedFilename, name)
        XCTAssertEqual(PendingSendStore(storage: library.storage).load(), .none)
        XCTAssertTrue(enhancer.candidateStore.storedRunIDs().isEmpty)
    }

    func testAdoptedPoseMatchesPreviewAndSendPlanImmediatelyAndAfterReopening() async throws {
        let photos = try library.add(imageDataList: [original, original, original])
        let id = photos[1].id
        let session = makeSession(.single(id))
        try await start(session)
        try await adopt(session)
        let saved = try XCTUnwrap(session.results[id]?.edit)

        for store in [try XCTUnwrap(library), LibraryStore(storage: library.storage)] {
            let photo = try XCTUnwrap(store.photos.first { $0.id == id })
            XCTAssertEqual(photo.processedFilename, saved.processedFilename)
            let preview = await EditorPreview.load(
                photo, masterEnabled: store.aiSettings.masterEnabled, storage: store.storage
            )
            XCTAssertTrue(preview.matchesSettings)
            XCTAssertEqual(preview.result, .reusedCached)
            XCTAssertTrue(preview.display === preview.processed)
            let plan = SendPlan(library: store)
            await plan.loadVersions()
            XCTAssertTrue(plan.versionsReady)
            XCTAssertEqual(plan.matchingCount, 1)
            XCTAssertEqual(plan.oldCount, 0)
            plan.useExistingEdits()
            XCTAssertEqual(plan.selectedEdits, [id: photo])
            XCTAssertEqual(plan.destinationSummary, "原相 2 張 · 修圖 1 張")
        }
        await assertRequestCount(3)
    }

    func testSendPlanRecognizesAllPoseIntentsAlongsideLegacyAndReceivedEditsAfterReopening() async throws {
        let intents = PoseIntent.allCases
        let photos = try library.add(imageDataList: Array(repeating: try XCTUnwrap(original), count: intents.count + 2))
        let storage = library.storage
        for (photo, intent) in zip(photos, intents) {
            library.setPoseIntent(photo: photo.id, enabled: true, intent: intent)
            let fingerprint = EnhancementCoordinator.makePoseFingerprint(originalData: original, intent: intent)
            let filename = try storage.saveProcessed(
                data: corrected, photoID: photo.id, fingerprint: fingerprint, fileExtension: "png"
            )
            library.attachProtectedPoseResult(
                photoID: photo.id, processedFilename: filename, fingerprint: fingerprint,
                signature: ProtectedPoseSignature.make(intent: intent)
            )
        }
        let legacy = photos[intents.count]
        let legacyDigest = EnhancementCoordinator.sha256Hex(for: original)
        let oldFingerprint = EnhancementCoordinator.sha256Hex(
            for: Data("\(legacyDigest)|pipeline=v3|pose:posture|pv=3|\(GeminiImageClient.modelName)|\(GeminiImageClient.apiRevision)".utf8)
        )
        let oldName = try storage.saveProcessed(
            data: corrected, photoID: legacy.id, fingerprint: oldFingerprint, fileExtension: "png"
        )
        library.attachProtectedPoseResult(
            photoID: legacy.id, processedFilename: oldName, fingerprint: oldFingerprint,
            signature: ProtectedPoseSignature.make(styles: [.posture])
        )
        let received = photos[intents.count + 1]
        let receivedName = try storage.saveProcessed(
            data: corrected, photoID: received.id, fingerprint: "remote", fileExtension: "png"
        )
        library.attachProcessedResult(photoID: received.id, processedFilename: receivedName, fingerprint: "remote")

        let reopened = LibraryStore(storage: storage)
        let plan = SendPlan(library: reopened)
        await plan.loadVersions()
        XCTAssertEqual(plan.matchingCount, intents.count + 1)
        XCTAssertEqual(plan.oldCount, 1)
        XCTAssertEqual(plan.results[legacy.id], .stale)
        plan.useExistingEdits()
        let expectedAutoAdopted = Set(intents.indices.map { photos[$0].id } + [received.id])
        XCTAssertEqual(Set(plan.selectedEdits.keys), expectedAutoAdopted)

        plan.returnToVersions()
        await plan.loadVersions()
        plan.review()
        XCTAssertFalse(plan.usesEdit(legacy.id))
        XCTAssertEqual(plan.resultTitle(for: legacy.id), "原相")
        plan.selectEdit(true, for: legacy.id)
        XCTAssertTrue(plan.usesEdit(legacy.id))
        XCTAssertEqual(plan.resultTitle(for: legacy.id), "舊修圖（已明確選用）")

        reopened.setPoseIntent(photo: photos[0].id, enabled: true, intent: .redesign)
        let changed = SendPlan(library: reopened)
        await changed.loadVersions()
        XCTAssertEqual(changed.results[photos[0].id], .stale)
        changed.review()
        XCTAssertFalse(changed.usesEdit(photos[0].id))
        changed.selectEdit(true, for: photos[0].id)
        XCTAssertTrue(changed.usesEdit(photos[0].id))
        await assertRequestCount(0)
    }

    func testPreviewRequiresMatchingPoseSignatureAndOriginalFingerprintForEveryIntent() async throws {
        let storage = library.storage
        var photo = try library.add(imageDataList: [original])[0]
        for intent in PoseIntent.allCases {
            photo.options.poseIntent = intent
            let fingerprint = EnhancementCoordinator.makePoseFingerprint(originalData: original, intent: intent)
            photo.processedFilename = try storage.saveProcessed(
                data: corrected, photoID: photo.id, fingerprint: fingerprint, fileExtension: "png"
            )
            photo.processedOrigin = .protectedPose(signature: ProtectedPoseSignature.make(intent: intent))
            photo.processedFingerprint = fingerprint
            let current = await EditorPreview.load(photo, masterEnabled: true, storage: storage)
            XCTAssertEqual(current.result, .reusedCached, intent.title)
            XCTAssertEqual(PhotoCanvas.badgeText(
                result: current.result, matchesSettings: current.matchesSettings,
                changeNotice: current.changeNotice, holding: false
            ), "用修圖 · 符合目前設定")

            let otherIntent: PoseIntent = intent == .posture ? .arrange : .posture
            photo.processedFingerprint = EnhancementCoordinator.makePoseFingerprint(
                originalData: original, intent: otherIntent
            )
            let wrongIntentFingerprint = await EditorPreview.load(photo, masterEnabled: true, storage: storage)
            XCTAssertEqual(wrongIntentFingerprint.result, .stale)

            let legacyDigest = EnhancementCoordinator.sha256Hex(for: original)
            photo.processedFingerprint = EnhancementCoordinator.sha256Hex(
                for: Data("\(legacyDigest)|pipeline=v3|pose:posture|pv=3|\(GeminiImageClient.modelName)|\(GeminiImageClient.apiRevision)".utf8)
            )
            photo.processedOrigin = .protectedPose(signature: ProtectedPoseSignature.make(styles: [.posture]))
            let legacyV3 = await EditorPreview.load(photo, masterEnabled: true, storage: storage)
            XCTAssertEqual(legacyV3.result, .stale)
            XCTAssertFalse(legacyV3.matchesSettings)
            XCTAssertTrue(legacyV3.display === legacyV3.original)
            XCTAssertNotNil(legacyV3.processed)

            photo.processedFingerprint = EnhancementCoordinator.makePoseFingerprint(originalData: corrected, intent: intent)
            let replaced = await EditorPreview.load(photo, masterEnabled: true, storage: storage)
            XCTAssertEqual(replaced.result, .stale)
            XCTAssertTrue(replaced.display === replaced.original)

            photo.processedFingerprint = fingerprint
            let other: PoseIntent = intent == .posture ? .arrange : .posture
            photo.processedOrigin = .protectedPose(signature: ProtectedPoseSignature.make(intent: other))
            let mismatched = await EditorPreview.load(photo, masterEnabled: true, storage: storage)
            XCTAssertEqual(mismatched.result, .stale)
            XCTAssertNotNil(mismatched.processed)
        }
        await assertRequestCount(0)
    }

    func testBatchAddsMixedLimitsAndExcludesDisabledCachedAndNewPhotos() async throws {
        let photos = try library.add(imageDataList: Array(repeating: try XCTUnwrap(original), count: 5))
        let first = makeSession(.single(photos[0].id))
        try await start(first)
        try await adopt(first)
        library.setPoseIntent(photo: photos[2].id, enabled: true, intent: .arrange)
        library.setPoseIntent(photo: photos[3].id, enabled: true, intent: .redesign)
        library.setPoseIntent(photo: photos[4].id, enabled: false, intent: .posture)
        let session = makeSession()
        try library.add(imageDataList: [original])
        await session.run()
        XCTAssertEqual(session.phase, .consent)
        XCTAssertEqual(session.uploads.map(\.id), photos[1...3].map(\.id))
        XCTAssertEqual(session.uploads.map(\.plan.maxRequests), [3, 3, 5])
        XCTAssertEqual(session.uploads.map(\.plan.candidateCount), [1, 1, 2])
        XCTAssertEqual(session.uploads.flatMap(\.plan.uploads).filter(\.includesGuideSkeleton).count, 1)
        XCTAssertEqual(session.requestCount, 11)
        XCTAssertEqual(session.results[photos[0].id], .cached(library.photos[0]))
        XCTAssertEqual(session.results[photos[4].id], .skipped([.poseDisabled], suggestion: nil))
        await assertRequestCount(3)
    }

    func testCacheHitNeedsNeitherKeyNorConsent() async throws {
        let photo = try library.add(imageDataList: [original])[0]
        let first = makeSession()
        try await start(first)
        try await adopt(first)
        try keys.deleteAPIKey()
        routes.setSimulatedReadError(.readFailed)
        let cached = makeSession()
        await cached.run()
        XCTAssertEqual(cached.phase, .completed)
        XCTAssertEqual(cached.requestCount, 0)
        XCTAssertEqual(cached.results[photo.id], .cached(library.photos[0]))
        await assertRequestCount(3)
    }

    func testNoPersonAndMasterOffSkipWithoutKeyOrRoute() async throws {
        analyzer = ControllablePoseBodyAnalyzer(analysis: PoseAnalysisFixtures.makeAnalysis(faces: [], bodies: []))
        configureEnhancer()
        let photo = try library.add(imageDataList: [original])[0]
        try keys.deleteAPIKey()
        routes.setSimulatedReadError(.readFailed)
        let session = makeSession()
        await session.run()
        XCTAssertEqual(session.phase, .completed)
        XCTAssertEqual(session.results[photo.id], .skipped([.noPerson], suggestion: nil))
        XCTAssertEqual(session.requestCount, 0)
        library.setMaster(false)
        let disabled = makeSession()
        await disabled.run()
        XCTAssertEqual(disabled.results[photo.id], .skipped([.masterDisabled], suggestion: nil))
        await assertRequestCount(0)
    }

    func testDowngradeNeedsExplicitActionRechecksAndCanBeUndone() async throws {
        analyzer = ControllablePoseBodyAnalyzer(analysis: PoseAnalysisFixtures.makeAnalysis(
            bodies: [AnalyzedBodyPose(joints: PoseAnalysisFixtures.makeHalfBodyJoints())]
        ))
        configureEnhancer()
        let photo = try library.add(imageDataList: [original])[0]
        library.setPoseIntent(photo: photo.id, enabled: true, intent: .redesign)
        let session = makeSession()
        await session.run()
        XCTAssertEqual(session.results[photo.id], .skipped([.insufficientJoints], suggestion: .posture))
        XCTAssertEqual(session.phase, .completed)
        XCTAssertEqual(library.photos[0].options.activePoseIntent, .redesign)
        let edits = EditorEdits()
        session.downgrade(session.photos[0], edits: edits)
        XCTAssertEqual(session.phase, .checking)
        await session.run()
        XCTAssertEqual(session.phase, .consent)
        XCTAssertEqual(session.requestCount, 3)
        XCTAssertEqual(library.photos[0].options.activePoseIntent, .posture)
        edits.undo(library)
        XCTAssertEqual(library.photos[0].options.activePoseIntent, .redesign)
        session.consent(to: .direct)
        await session.run()
        XCTAssertEqual(session.issue?.error, .settingsChanged)
        await assertRequestCount(0)
    }

    func testKeepOriginalAndDiscardAllClearPrivateFilesAndNeverCreateEdits() async throws {
        let photos = try library.add(imageDataList: [original, original, original])
        let session = makeSession()
        try await start(session)
        session.select(try XCTUnwrap(session.review?.recommendedCandidateID))
        session.pauseReview()
        XCTAssertEqual(session.phase, .paused)
        await session.run()
        await assertRequestCount(3)
        session.returnToReview()
        XCTAssertNil(session.selectedID)
        session.keepOriginal()
        XCTAssertTrue(enhancer.candidateStore.storedRunIDs().isEmpty)
        await session.run()
        XCTAssertEqual(session.review?.photoID, photos[1].id)
        session.discardAll()
        await session.run()
        XCTAssertEqual(session.phase, .completed)
        XCTAssertNil(session.review)
        XCTAssertTrue(enhancer.candidateStore.storedRunIDs().isEmpty)
        XCTAssertTrue(session.results.values.allSatisfy { $0.edit == nil })
        XCTAssertEqual(library.photos, photos)
        await assertRequestCount(6)
    }

    private func redesignFixture() throws -> (source: Data, candidate: Data, plan: [String: Any]) {
        let source = try PosePipelineFixtures.renderSyntheticPortrait()
        // Standing fixture with the elbow and wrist rotated 25.2° and 53.2° in image space.
        let candidate = try PosePipelineFixtures.renderSyntheticPortrait(.init(
            joints: PoseAnalysisFixtures.makeStandingJoints(overrides: [
                .leftElbow: CGPoint(x: 0.719995, y: 0.605146), .leftWrist: CGPoint(x: 0.860092, y: 0.545274)
            ])
        ))
        analyzer = PosePipelineFixtures.makeMatchingAnalyzer([
            (source.analyzed.image.cgImage, source.analyzed.analysis),
            (candidate.analyzed.image.cgImage, candidate.analyzed.analysis)
        ], fallback: source.analyzed.analysis)
        let plan = PosePipelineFixtures.makePlanDictionary(postureIssues: ["none"], proposals: [
            ["joint_targets": [["joint": "left_wrist", "direction": "up_right", "amplitude": 0.1]], "summary": "微抬手腕"],
            ["joint_targets": [["joint": "left_wrist", "direction": "up_right", "amplitude": 0.15],
                               ["joint": "right_wrist", "direction": "outward", "amplitude": 0.08]],
             "composition_change": "rule_of_thirds", "summary": "抬高手臂並調整構圖"]
        ])
        return (source.pngData, candidate.pngData, plan)
    }

    private func rejectedSession(
        at stage: PosePipelineStage, parallel: Bool = false, photoCount: Int = 1
    ) async throws -> EnhanceSession {
        let redesign = stage == .planning || parallel
        let fixture = redesign ? try redesignFixture() : nil
        let photos = try library.add(imageDataList: Array(repeating: fixture?.source ?? original!, count: photoCount))
        if redesign { library.setPoseIntent(photo: photos[0].id, enabled: true, intent: .redesign) }
        try routes.saveCustom(GeminiEndpoint.normalizeCustomBase("https://mock.example.invalid"))
        let network = MockURLProtocol.makeSession()
        addTeardownBlock {
            network.invalidateAndCancel()
            MockURLProtocol.reset()
        }
        enhancer = EnhancementCoordinator(
            libraryStore: library, apiKeyStore: keys, routeStore: routes,
            planner: EnhancementPlanner(bodyAnalyzer: analyzer), client: GeminiImageClient(session: network),
            structuredClient: GeminiStructuredClient(session: network)
        )
        let plan = try PosePipelineFixtures.makeStructuredEnvelopeData(
            payloadObject: fixture?.plan ?? PosePipelineFixtures.makePlanDictionary()
        )
        let edit = try PosePipelineFixtures.makeImageEnvelopeData(
            imageData: fixture?.candidate ?? corrected!, mimeType: "image/png"
        )
        let judge = try PosePipelineFixtures.makeStructuredEnvelopeData(payloadObject: PosePipelineFixtures.makeJudgeDictionary())
        let enteredJudge = DispatchSemaphore(value: 0)
        // Deliver off the URLProtocol queue so the second edit can reach its judge.
        MockURLProtocol.setHandler(delayNanoseconds: 1) { request, data in
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(data)) as? [String: Any])
            let format = try XCTUnwrap(body["response_format"] as? [String: Any])
            let required = (format["schema"] as? [String: Any])?["required"] as? [String] ?? []
            let url = try XCTUnwrap(request.url)
            func reply(_ status: Int, _ payload: Data) -> (HTTPURLResponse, Data) {
                (HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, payload)
            }
            if required.contains("proposals") {
                guard stage == .planning else { return reply(200, plan) }
                return reply(400, Data(#"{"error":{"status":"INVALID_ARGUMENT","message":"image private-marker","details":[{"@type":"BadRequest","fieldViolations":[{"field":"response_format.schema"}]}]}}"#.utf8))
            }
            if format["type"] as? String == "image" {
                if parallel {
                    let prompt = (body["input"] as? [[String: Any]])?.first?["text"] as? String
                    guard prompt?.contains("微抬手腕") == true else { return reply(200, edit) }
                    XCTAssertEqual(enteredJudge.wait(timeout: .now() + 5), .success)
                }
                guard stage == .editing else { return reply(200, edit) }
                return reply(400, Data(#"{"error":{"code":"PARAMETER_UNKNOWN","message":"private-marker","details":[{"@type":"BadRequest","fieldViolations":[{"field":"store"}]}]}}"#.utf8))
            }
            enteredJudge.signal()
            if parallel { return reply(200, judge) }
            return reply(400, Data(#"{"error":{"status":"INVALID_ARGUMENT","message":"private-marker"}}"#.utf8))
        }
        let session = makeSession()
        try await start(session)
        XCTAssertEqual(MockURLProtocol.requests().count, parallel ? 4 : (stage == .planning ? 1 : stage == .editing ? 2 : 3))
        XCTAssertEqual(session.phase, .issue)
        let issue = try XCTUnwrap(session.issue)
        XCTAssertEqual(issue.error, .rejected(status: 400, category: .invalidRequest))
        XCTAssertFalse(issue.allowsRetry)
        XCTAssertFalse(issue.needsKey)
        XCTAssertNil(session.review)
        XCTAssertNil(session.selectedID)
        XCTAssertTrue(enhancer.candidateStore.storedRunIDs().isEmpty)
        return session
    }

    private func checkFailure(_ session: EnhanceSession, stage: String, detail: String) throws {
        let issue = try XCTUnwrap(session.issue)
        XCTAssertEqual(issue.reason, detail)
        XCTAssertTrue(issue.suggestion.contains("略過"))
        let text = issue.position + issue.reason + issue.suggestion
        for marker in ["private-marker", "mock.example.invalid", "API Key", "重試", try XCTUnwrap(keys.loadAPIKey())] {
            XCTAssertFalse(text.contains(marker))
        }
        session.resume(skipping: false)
        XCTAssertEqual(session.phase, .issue)
        session.resume(skipping: true)
        XCTAssertEqual(session.results[issue.photo.id], .failed("\(stage)時，\(detail)（HTTP 400 · GEM-REQUEST）"))
    }

    func testPlannerHTTP400ShowsAnalysisStageAndSchemaDetail() async throws {
        let session = try await rejectedSession(at: .planning)
        XCTAssertEqual(session.issue?.position, "第 1／1 張 · 智能美姿")
        try checkFailure(session, stage: "分析原相", detail: "結構化輸出格式（Schema）過於複雜或不受支援。")
    }

    func testEditHTTP400ShowsCandidateStage() async throws {
        let session = try await rejectedSession(at: .editing)
        try checkFailure(session, stage: "生成候選", detail: "請求中有已知欄位或參數不被接受。")
    }

    func testJudgeHTTP400ShowsCheckStageAndClearsCandidates() async throws {
        let session = try await rejectedSession(at: .judging)
        try checkFailure(session, stage: "檢查結果", detail: "伺服器拒絕此請求參數，但未能定位具體欄位。")
    }

    func testParallelOutOfOrderFailureShowsActualRequestStage() async throws {
        let session = try await rejectedSession(at: .editing, parallel: true)
        try checkFailure(session, stage: "生成候選", detail: "請求中有已知欄位或參數不被接受。")
    }

    func testStageDetailDoesNotLeakAcrossSkipStopOrNewPhoto() async throws {
        let session = try await rejectedSession(at: .planning, photoCount: 2)
        let first = try XCTUnwrap(session.issue?.photo.id)
        session.stop()
        XCTAssertNil(session.issue)
        XCTAssertNil(session.stage)
        await session.run()
        XCTAssertEqual(session.phase, .consent)
        XCTAssertFalse(session.notice?.contains("分析原相") == true)
        session.consent(to: try XCTUnwrap(session.route))
        await session.run()
        XCTAssertEqual(session.phase, .issue)
        session.resume(skipping: true)
        guard case .failed(let reason) = session.results[first] else { return XCTFail("Missing failure") }
        XCTAssertTrue(reason.contains("分析原相"))
        await session.run()
        XCTAssertEqual(session.phase, .consent)
        XCTAssertEqual(session.current?.id, library.photos[1].id)
        XCTAssertEqual(MockURLProtocol.requests().count, 2)
        XCTAssertNil(session.issue)
        XCTAssertNil(session.stage)
        XCTAssertNil(session.notice)
    }

    func testRedesignShowsOnlySurvivorAndRejectionWithoutSelectingIt() async throws {
        let (source, candidate, plan) = try redesignFixture()
        structured = try visionClient(plan: plan)
        client = RecordingImageEnhancingClient(responses: [
            .init(imageData: source, mimeType: "image/png"),
            .init(imageData: candidate, mimeType: "image/png")
        ])
        configureEnhancer()
        let photo = try library.add(imageDataList: [source])[0]
        library.setPoseIntent(photo: photo.id, enabled: true, intent: .redesign)
        let session = makeSession()
        try await start(session)
        XCTAssertEqual(session.requestCount, 5)
        await assertRequestCount(4)
        let set = try XCTUnwrap(session.review)
        XCTAssertNotNil(set.singleRemainingMessage)
        XCTAssertEqual(set.rejectedCandidates.count, 1)
        XCTAssertFalse(set.localizedRejectionReasons.isEmpty)
        XCTAssertEqual(set.recommendedCandidateID, set.candidates.first?.id)
        XCTAssertNil(session.selectedID)
        session.discardAll()
        XCTAssertNil(library.photos[0].processedFilename)
    }

    func testAllRejectedPreservesLegacyVersionAndRetryNeedsFreshConsent() async throws {
        let photo = try library.add(imageDataList: [original])[0]
        let previous = try library.storage.saveProcessed(
            data: original, photoID: photo.id, fingerprint: "previous", fileExtension: "png"
        )
        library.attachProcessedResult(photoID: photo.id, processedFilename: previous, fingerprint: "previous")
        let before = library.photos
        let data = try XCTUnwrap(original)
        let image = try XCTUnwrap(corrected)
        await client.setHandler { index, _ in
            EnhancedImageResult(imageData: index == 0 ? data : image, mimeType: "image/png")
        }
        let session = makeSession()
        try await start(session)
        XCTAssertEqual(session.phase, .issue)
        XCTAssertEqual(session.issue?.error, .noUsableCandidate)
        XCTAssertTrue(try XCTUnwrap(session.issue).reason.contains("淘汰了 1 張"))
        XCTAssertEqual(library.photos, before)
        XCTAssertEqual(try library.storage.loadProcessedData(filename: previous), original)
        session.resume(skipping: false)
        await session.run()
        XCTAssertEqual(session.phase, .consent)
        await assertRequestCount(2)
        session.consent(to: .direct)
        await session.run()
        XCTAssertEqual(library.photos, before)
        try await adopt(session)
        XCTAssertNotEqual(session.results[photo.id]?.edit?.processedFilename, previous)
        XCTAssertEqual(session.results[photo.id]?.edit, library.photos.first)
        await assertRequestCount(5)
    }

    func testSavingKeyStillRequiresConsentAndChangedOptionsCannotUpload() async throws {
        let photo = try library.add(imageDataList: [original])[0]
        try keys.deleteAPIKey()
        let session = makeSession()
        await session.run()
        XCTAssertEqual(session.phase, .missingKey)
        try keys.saveAPIKey(UUID().uuidString)
        session.keySaved()
        await session.run()
        XCTAssertEqual(session.phase, .consent)
        library.setPoseIntent(photo: photo.id, enabled: true, intent: .redesign)
        session.consent(to: .direct)
        await session.run()
        XCTAssertEqual(session.issue?.error, .settingsChanged)
        XCTAssertFalse(try XCTUnwrap(session.issue).allowsRetry)
        await assertRequestCount(0)
    }

    func testUnreadableRouteCannotFallBackToDirect() async throws {
        try library.add(imageDataList: [original])
        let session = makeSession()
        routes.setSimulatedReadError(.readFailed)
        await session.run()
        XCTAssertEqual(session.issue?.error, .routeUnavailable)
        XCTAssertNil(session.route)
        routes.setSimulatedReadError(nil)
        session.resume(skipping: false)
        await session.run()
        XCTAssertEqual(session.phase, .consent)
        await assertRequestCount(0)
    }

    func testRouteChangeDuringReviewDiscardsAndRecountsOnlyOutstandingPhotos() async throws {
        let photos = try library.add(imageDataList: [original, original])
        let session = makeSession()
        try await start(session)
        try await adopt(session)
        await session.run()
        XCTAssertEqual(session.review?.photoID, photos[1].id)
        let other = try GeminiEndpoint.normalizeCustomBase("https://other.example.invalid")
        try routes.saveCustom(other)
        session.checkReview()
        XCTAssertEqual(session.phase, .checking)
        XCTAssertTrue(enhancer.candidateStore.storedRunIDs().isEmpty)
        await session.run()
        XCTAssertEqual(session.phase, .consent)
        XCTAssertEqual(session.route, .custom(other))
        XCTAssertEqual(session.uploads.map(\.id), [photos[1].id])
        XCTAssertEqual(session.requestCount, 3)
        session.consent(to: .direct)
        XCTAssertEqual(session.phase, .consent)
        await assertRequestCount(6)
        session.consent(to: .custom(other))
        await session.run()
        let calls = await client.calls
        XCTAssertEqual(calls.map(\.route), [.direct, .direct, .custom(other)])
        session.discardAll()
        XCTAssertEqual(session.results[photos[0].id]?.edit, library.photos[0])
        XCTAssertNil(library.photos[1].processedFilename)
    }

    func testStopDuringSecondPhotoKeepsFirstAndRechecksBeforeAnyRetry() async throws {
        let photos = try library.add(imageDataList: [original, original])
        let session = makeSession()
        let image = try XCTUnwrap(corrected)
        await client.setHandler { [weak session] index, _ in
            if index == 1, let session {
                await MainActor.run {
                    XCTAssertEqual(session.current?.id, photos[1].id)
                    XCTAssertEqual(session.stage, .editing)
                    session.stop()
                    // The next check must not begin until this request unwinds.
                    XCTAssertEqual(session.phase, .processing)
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            return EnhancedImageResult(imageData: image, mimeType: "image/png")
        }
        try await start(session)
        try await adopt(session)
        await session.run()
        XCTAssertEqual(session.phase, .checking)
        await session.run()
        XCTAssertEqual(session.phase, .consent)
        XCTAssertEqual(session.requestCount, 3)
        XCTAssertNotNil(library.photos[0].processedFilename)
        XCTAssertNil(library.photos[1].processedFilename)
        XCTAssertTrue(enhancer.candidateStore.storedRunIDs().isEmpty)
        await assertRequestCount(5)
    }

    func testDeletedPhotoCannotBeAdopted() async throws {
        let photo = try library.add(imageDataList: [original])[0]
        let session = makeSession()
        try await start(session)
        session.select(try XCTUnwrap(session.review?.candidates.first?.id))
        library.remove(id: photo.id)
        session.adoptSelected()
        await session.run()
        XCTAssertEqual(session.issue?.error, .settingsChanged)
        XCTAssertTrue(library.photos.isEmpty)
        XCTAssertTrue(enhancer.candidateStore.storedRunIDs().isEmpty)
    }

    func testStorageAndAnalysisFailuresRequireNewConsentOrExplicitSkip() async throws {
        let photo = try library.add(imageDataList: [original])[0]
        structured = RecordingStructuredVisionClient { index, _ in
            switch index {
            case 0: throw CocoaError(.fileWriteOutOfSpace)
            case 1: throw AIError.structuredResponseInvalid
            default: throw AIError.modelRefused
            }
        }
        configureEnhancer()
        let session = makeSession()
        for (index, reason) in ["可用空間", "未能讀取", "拒絕"].enumerated() {
            await session.run()
            XCTAssertEqual(session.phase, .consent)
            await assertRequestCount(index)
            session.consent(to: .direct)
            await session.run()
            await session.run()
            let issue = try XCTUnwrap(session.issue)
            XCTAssertTrue((issue.reason + issue.suggestion).contains(reason))
            XCTAssertTrue(issue.allowsRetry)
            XCTAssertFalse(issue.needsKey)
            session.resume(skipping: index == 2)
        }
        await session.run()
        XCTAssertEqual(session.phase, .completed)
        guard case .failed = session.results[photo.id] else { return XCTFail("Missing failure") }
        XCTAssertNil(library.photos[0].processedFilename)
        await assertRequestCount(3)
    }

    func testEnhancingPreservesPendingBytesAndPreviouslySelectedEdit() async throws {
        let data = try XCTUnwrap(original)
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
        try await adopt(session)
        await session.run()
        try await adopt(session)
        XCTAssertEqual(session.phase, .completed)
        XCTAssertNotEqual(library.photos[1].processedFilename, oldName)
        XCTAssertEqual(try Data(contentsOf: pending.fileURL), before)
        XCTAssertEqual(try library.storage.loadProcessedData(filename: oldName), old)
    }
}
