import CryptoKit
import XCTest
@testable import ePhotoFrame

@MainActor
final class EnhancementCoordinatorTests: XCTestCase {
    private var tempDir: URL!
    private var storage: PhotoStorage!
    private var libraryStore: LibraryStore!
    private var keyStore: InMemoryAPIKeyStore!
    private var routeStore: InMemoryGeminiEndpointStore!
    private var session: URLSession!
    private var client: GeminiImageClient!
    private var structuredClient: GeminiStructuredClient!

    override func setUp() async throws {
        MockURLProtocol.reset()
        tempDir = try TestFixtures.makeTemporaryDirectory(prefix: "EnhancementCoordinatorTests")
        storage = PhotoStorage(baseDirectory: tempDir)
        libraryStore = LibraryStore(storage: storage)
        keyStore = InMemoryAPIKeyStore(initialKey: "AIza-TEST-KEY")
        routeStore = InMemoryGeminiEndpointStore()
        session = MockURLProtocol.makeSession()
        client = GeminiImageClient(session: session)
        structuredClient = GeminiStructuredClient(session: session)
    }

    override func tearDown() async throws {
        MockURLProtocol.reset()
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func makeCoordinator(
        analyzer: any PoseBodyAnalyzing,
        client: (any ImageEnhancingClient)? = nil,
        structuredClient: (any StructuredVisionClient)? = nil
    ) -> EnhancementCoordinator {
        EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(bodyAnalyzer: analyzer),
            client: client ?? self.client,
            structuredClient: structuredClient ?? self.structuredClient
        )
    }

    private func setMockV4HTTPHandler(candidatePNG: Data, delayNanoseconds: UInt64 = 0) throws {
        let planEnvelope = try PosePipelineFixtures.makeStructuredEnvelopeData(
            payloadObject: PosePipelineFixtures.makePlanDictionary()
        )
        let editEnvelope = try PosePipelineFixtures.makeImageEnvelopeData(imageData: candidatePNG, mimeType: "image/png")
        let judgeEnvelope = try PosePipelineFixtures.makeStructuredEnvelopeData(
            payloadObject: PosePipelineFixtures.makeJudgeDictionary()
        )
        MockURLProtocol.setHandler(delayNanoseconds: delayNanoseconds) { request, bodyData in
            guard let bodyData,
                  let body = try JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
                  let responseFormat = body["response_format"] as? [String: Any] else {
                throw URLError(.cannotDecodeRawData)
            }
            if (responseFormat["type"] as? String) == "image" {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, editEnvelope)
            }
            let required = ((responseFormat["schema"] as? [String: Any])?["required"] as? [String]) ?? []
            let payload = required.contains("proposals") ? planEnvelope : judgeEnvelope
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, payload)
        }
    }

    func testSkipPoseWhenNoPersonAndAllDisabledMakeZeroAPICalls() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait()
        let added = try libraryStore.add(imageDataList: [orig.pngData, orig.pngData])
        let noPersonID = added[0].id
        let disabledID = added[1].id
        libraryStore.setOption(photo: disabledID, option: .pose, value: false)

        let analyzer = ControllablePoseBodyAnalyzer(analysis: PoseAnalysisFixtures.makeAnalysis(faces: [], bodies: []))
        let coordinator = makeCoordinator(analyzer: analyzer)

        MockURLProtocol.setHandler { _, _ in
            XCTFail("All options skipped; API should not be called")
            throw URLError(.badURL)
        }

        let noPersonPF = try await coordinator.preflightPose(photoID: noPersonID)
        guard case .skipped(let reasons, _) = noPersonPF else {
            return XCTFail("Expected .skipped for noPerson, got \(noPersonPF)")
        }
        XCTAssertTrue(reasons.contains(.noPerson))
        XCTAssertEqual(analyzer.callCount, 1)

        let disabledPF = try await coordinator.preflightPose(photoID: disabledID)
        XCTAssertEqual(disabledPF, .skipped(reasons: [.poseDisabled], suggestion: nil))
        XCTAssertEqual(MockURLProtocol.requests().count, 0)
        XCTAssertEqual(analyzer.callCount, 1)
    }

    func testMasterDisabledUsesOriginalDirectly() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait()
        let added = try libraryStore.add(imageDataList: [orig.pngData])
        libraryStore.setMaster(false)

        let coordinator = makeCoordinator(analyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis))
        let pf = try await coordinator.preflightPose(photoID: added[0].id)
        XCTAssertEqual(pf, .skipped(reasons: [.masterDisabled], suggestion: nil))
        XCTAssertEqual(MockURLProtocol.requests().count, 0)
    }

    func testConsentRequiredAndFingerprintDeduplicationPreventsDoubleBilling() async throws {
        let pair = try PosePipelineFixtures.renderPostureImprovementPair(width: 480, height: 640)
        let orig = pair.original
        let cand = pair.candidate
        let candArrange = try PosePipelineFixtures.renderArrangeCandidate(
            from: orig.analyzed.analysis,
            width: 480,
            height: 640
        )
        let added = try libraryStore.add(imageDataList: [orig.pngData, orig.pngData])
        let photoID = added[0].id
        let otherPhotoID = added[1].id

        let analyzer = PosePipelineFixtures.makeMatchingAnalyzer(
            [
                (orig.analyzed.image.cgImage, orig.analyzed.analysis),
                (cand.analyzed.image.cgImage, cand.analyzed.analysis),
                (candArrange.analyzed.image.cgImage, candArrange.analyzed.analysis)
            ],
            fallback: orig.analyzed.analysis
        )
        let coordinator = makeCoordinator(analyzer: analyzer)
        let posturePlanEnv = try PosePipelineFixtures.makeStructuredEnvelopeData(
            payloadObject: PosePipelineFixtures.makePlanDictionary()
        )
        let arrangePlanEnv = try PosePipelineFixtures.makeStructuredEnvelopeData(
            payloadObject: PosePipelineFixtures.makeArrangePlanDictionary()
        )
        let postureEditEnv = try PosePipelineFixtures.makeImageEnvelopeData(imageData: cand.pngData, mimeType: "image/png")
        let arrangeEditEnv = try PosePipelineFixtures.makeImageEnvelopeData(imageData: candArrange.pngData, mimeType: "image/png")
        let judgeEnv = try PosePipelineFixtures.makeStructuredEnvelopeData(
            payloadObject: PosePipelineFixtures.makeJudgeDictionary()
        )
        MockURLProtocol.setHandler { request, bodyData in
            guard let bodyData,
                  let body = try JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
                  let responseFormat = body["response_format"] as? [String: Any] else {
                throw URLError(.cannotDecodeRawData)
            }
            let inputItems = body["input"] as? [[String: Any]] ?? []
            let promptText = inputItems.compactMap { $0["text"] as? String }.joined(separator: "\n")
            let isArrange = promptText.contains("優化擺姿") || promptText.contains("arrange")
            if (responseFormat["type"] as? String) == "image" {
                return (
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    isArrange ? arrangeEditEnv : postureEditEnv
                )
            }
            let required = ((responseFormat["schema"] as? [String: Any])?["required"] as? [String]) ?? []
            let payload = required.contains("proposals") ? (isArrange ? arrangePlanEnv : posturePlanEnv) : judgeEnv
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, payload)
        }

        let pfOther = try await coordinator.preflightPose(photoID: otherPhotoID)
        let wrongConsent = try PoseRunConsent(photoID: otherPhotoID, preflight: pfOther, route: .direct)

        // 未取得本相片有效 consent 不得呼叫 API
        do {
            _ = try await coordinator.runPose(photoID: photoID, consent: wrongConsent)
            XCTFail("Expected consentRequired")
        } catch let error as AIError {
            XCTAssertEqual(error, .consentRequired)
        }
        XCTAssertEqual(MockURLProtocol.requests().count, 0)

        let pf1 = try await coordinator.preflightPose(photoID: photoID)
        let consent1 = try PoseRunConsent(photoID: photoID, preflight: pf1, route: .direct)
        let set1 = try await coordinator.runPose(photoID: photoID, consent: consent1)
        let outcome1 = try await coordinator.adopt(candidateID: try XCTUnwrap(set1.candidates.first?.id), photoID: photoID)
        guard case .enhanced(let filename1, let fp1) = outcome1 else {
            return XCTFail("Expected .enhanced")
        }
        XCTAssertTrue(filename1.hasSuffix(".png"))
        let requestCountAfterFirst = MockURLProtocol.requests().count
        XCTAssertGreaterThanOrEqual(requestCountAfterFirst, 2)

        // 重用同一個 consent 不得重複觸發 API
        do {
            _ = try await coordinator.runPose(photoID: photoID, consent: consent1)
            XCTFail("Reusing spent PoseRunConsent must fail with consentRequired")
        } catch let error as AIError {
            XCTAssertEqual(error, .consentRequired)
        }
        XCTAssertEqual(MockURLProtocol.requests().count, requestCountAfterFirst)

        // 相同設定再次 preflight 應重用快取，無需重新花費請求
        let cachedPF = try await coordinator.preflightPose(photoID: photoID)
        XCTAssertEqual(cachedPF, .cached(processedFilename: filename1, fingerprint: fp1))
        XCTAssertEqual(MockURLProtocol.requests().count, requestCountAfterFirst)

        // 切換意圖檔位後指紋改變，必須重新規劃執行
        libraryStore.setPoseIntent(photo: photoID, enabled: true, intent: .arrange)
        let pf2 = try await coordinator.preflightPose(photoID: photoID)
        let consent2 = try PoseRunConsent(photoID: photoID, preflight: pf2, route: .direct)
        let set2 = try await coordinator.runPose(photoID: photoID, consent: consent2)
        let outcome2 = try await coordinator.adopt(candidateID: try XCTUnwrap(set2.candidates.first?.id), photoID: photoID)
        guard case .enhanced(let filename2, let fp2) = outcome2 else {
            return XCTFail("Expected .enhanced after intent change")
        }
        XCTAssertNotEqual(fp1, fp2)
        XCTAssertNotEqual(filename1, filename2)
        XCTAssertGreaterThan(MockURLProtocol.requests().count, requestCountAfterFirst)
    }

    func testCancelledTaskDuringRunPoseDoesNotAttachResult() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait()
        let cand = try PosePipelineFixtures.renderSyntheticPortrait()
        let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]

        let gate = StepGate()
        let gatedClient = RecordingImageEnhancingClient { _, _ in
            await gate.waitIfArmed()
            return EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")
        }
        let coordinator = makeCoordinator(
            analyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis),
            client: gatedClient,
            structuredClient: PosePipelineFixtures.makeDefaultStructuredClient()
        )

        let pf = try await coordinator.preflightPose(photoID: photo.id)
        let consent = try PoseRunConsent(photoID: photo.id, preflight: pf, route: .direct)
        await gate.arm()
        let task = Task {
            try await coordinator.runPose(photoID: photo.id, consent: consent)
        }
        await gate.waitUntilEntered()
        coordinator.cancel(photoID: photo.id)
        await gate.release()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch let error as AIError {
            XCTAssertEqual(error, .cancelled)
        }

        let updated = try XCTUnwrap(libraryStore.photos.first(where: { $0.id == photo.id }))
        XCTAssertNil(updated.processedFilename)
        XCTAssertNil(updated.processedOrigin)
        XCTAssertFalse(coordinator.isProcessing(photoID: photo.id))
    }

    func testUnprotectedLocalAndLegacyV2V3CachesAreNeverReusedForV4Pose() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait()
        let added = try libraryStore.add(imageDataList: [orig.pngData, orig.pngData, orig.pngData])
        let localPhoto = added[0]
        let v2Photo = added[1]
        let v3Photo = added[2]

        let v4MatchingFP = EnhancementCoordinator.makePoseFingerprint(originalData: orig.pngData, intent: .posture)
        let localFile = try storage.saveProcessed(data: orig.pngData, photoID: localPhoto.id, fingerprint: v4MatchingFP, fileExtension: "png")
        var photos = libraryStore.photos
        photos[0].processedFilename = localFile
        photos[0].processedFingerprint = v4MatchingFP
        photos[0].processedOrigin = .legacyLocal
        try storage.save(LibraryManifest(selectedPhotoID: libraryStore.selectedPhotoID, aiSettings: libraryStore.aiSettings, photos: photos))
        libraryStore = LibraryStore(storage: storage)

        let v2FP = EnhancementCoordinator.sha256Hex(
            for: Data("\(EnhancementCoordinator.sha256Hex(for: orig.pngData))|pipeline=v2|pose:posture|pv=3|\(GeminiImageClient.modelName)|\(GeminiImageClient.apiRevision)".utf8)
        )
        let v2File = try storage.saveProcessed(data: orig.pngData, photoID: v2Photo.id, fingerprint: v2FP, fileExtension: "png")
        libraryStore.attachProtectedPoseResult(
            photoID: v2Photo.id,
            processedFilename: v2File,
            fingerprint: v2FP,
            signature: ProtectedPoseSignature.make(styles: [.posture], pipelineVersion: 2, promptVersion: 3)
        )

        let v3File = try storage.saveProcessed(data: orig.pngData, photoID: v3Photo.id, fingerprint: "v3-fp", fileExtension: "png")
        libraryStore.attachProtectedPoseResult(
            photoID: v3Photo.id,
            processedFilename: v3File,
            fingerprint: "v3-fp",
            signature: ProtectedPoseSignature.make(styles: [.posture], pipelineVersion: 3, promptVersion: 3)
        )

        let coordinator = makeCoordinator(analyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis))
        for photo in [localPhoto, v2Photo, v3Photo] {
            let pf = try await coordinator.preflightPose(photoID: photo.id)
            guard case .needsRequests(let intent, _, _, _) = pf else {
                return XCTFail("Expected .needsRequests for legacy cache, got \(pf)")
            }
            XCTAssertEqual(intent, .posture)
        }
    }

    func testLongLivedCoordinatorSwitchesRouteDynamicallyBetweenRequests() async throws {
        let orig1 = try PosePipelineFixtures.renderSyntheticPortrait()
        let orig2 = try PosePipelineFixtures.renderSyntheticPortrait()
        let orig3 = try PosePipelineFixtures.renderSyntheticPortrait()
        let cand = try PosePipelineFixtures.renderSyntheticPortrait()
        let added = try libraryStore.add(imageDataList: [orig1.pngData, orig2.pngData, orig3.pngData])

        let analyzer = PosePipelineFixtures.makeMatchingAnalyzer(
            [
                (orig1.analyzed.image.cgImage, orig1.analyzed.analysis),
                (cand.analyzed.image.cgImage, cand.analyzed.analysis)
            ],
            fallback: orig1.analyzed.analysis
        )
        let coordinator = makeCoordinator(analyzer: analyzer)
        try setMockV4HTTPHandler(candidatePNG: cand.pngData)

        let pf0 = try await coordinator.preflightPose(photoID: added[0].id)
        let c0 = try PoseRunConsent(photoID: added[0].id, preflight: pf0, route: .direct)
        _ = try await coordinator.runPose(photoID: added[0].id, consent: c0)
        XCTAssertEqual(
            MockURLProtocol.requests().last?.request.url?.absoluteString,
            "https://generativelanguage.googleapis.com/v1beta/interactions"
        )

        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid/gateway")
        let customRoute = GeminiRoute.custom(customBase)
        try routeStore.saveCustom(customBase)

        let pf1 = try await coordinator.preflightPose(photoID: added[1].id)
        let c1 = try PoseRunConsent(photoID: added[1].id, preflight: pf1, route: customRoute)
        _ = try await coordinator.runPose(photoID: added[1].id, consent: c1)
        XCTAssertEqual(
            MockURLProtocol.requests().last?.request.url?.absoluteString,
            "https://proxy.example.invalid/gateway/v1beta/interactions"
        )

        try routeStore.selectDirect()
        let pf2 = try await coordinator.preflightPose(photoID: added[2].id)
        let c2 = try PoseRunConsent(photoID: added[2].id, preflight: pf2, route: .direct)
        _ = try await coordinator.runPose(photoID: added[2].id, consent: c2)
        XCTAssertEqual(
            MockURLProtocol.requests().last?.request.url?.absoluteString,
            "https://generativelanguage.googleapis.com/v1beta/interactions"
        )
    }

    func testChangedProxyRequiresFreshConsentBeforeCallingClient() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait()
        let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]
        let approved = try GeminiEndpoint.normalizeCustomBase("https://first.invalid")
        try routeStore.saveCustom(approved)
        let spy = UnapprovedClient()
        let coordinator = makeCoordinator(
            analyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis),
            client: spy,
            structuredClient: RecordingStructuredVisionClient { _, _ in PosePipelineFixtures.makeValidPlan() }
        )

        let pf = try await coordinator.preflightPose(photoID: photo.id)
        let consent = try PoseRunConsent(photoID: photo.id, preflight: pf, route: .custom(approved))
        try routeStore.saveCustom(try GeminiEndpoint.normalizeCustomBase("https://second.invalid"))

        do {
            _ = try await coordinator.runPose(photoID: photo.id, consent: consent)
            XCTFail("Expected consentRequired")
        } catch let error as AIError {
            XCTAssertEqual(error, .consentRequired)
        }
        let calls = await spy.calls
        XCTAssertEqual(calls, 0)
    }

    func testMismatchedApprovedRouteAndRouteStoreFailureMakeZeroRequests() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait()
        let photoID = try libraryStore.add(imageDataList: [orig.pngData])[0].id
        let coordinator = makeCoordinator(analyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis))

        MockURLProtocol.setHandler { _, _ in
            XCTFail("Mismatched or broken route must not send network requests")
            throw URLError(.badURL)
        }

        let pf = try await coordinator.preflightPose(photoID: photoID)
        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let customConsent = try PoseRunConsent(photoID: photoID, preflight: pf, route: .custom(customBase))
        do {
            _ = try await coordinator.runPose(photoID: photoID, consent: customConsent)
            XCTFail("Expected AIError.consentRequired")
        } catch let error as AIError {
            XCTAssertEqual(error, .consentRequired)
        }

        routeStore.setSimulatedReadError(.corruptedData)
        let directConsent = try PoseRunConsent(photoID: photoID, preflight: pf, route: .direct)
        do {
            _ = try await coordinator.runPose(photoID: photoID, consent: directConsent)
            XCTFail("Expected AIError.routeUnavailable")
        } catch let error as AIError {
            XCTAssertEqual(error, .routeUnavailable)
            XCTAssertTrue(error.allowsOriginalFallback)
        }
        XCTAssertEqual(MockURLProtocol.requests().count, 0)
    }

    func testFailedEnhancementNeverCrossesHosts() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait()
        let photoID = try libraryStore.add(imageDataList: [orig.pngData])[0].id
        let coordinator = makeCoordinator(analyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis))

        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let customRoute = GeminiRoute.custom(customBase)
        try routeStore.saveCustom(customBase)

        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 502, httpVersion: nil, headerFields: nil)!, Data())
        }

        let pf = try await coordinator.preflightPose(photoID: photoID)
        let consent = try PoseRunConsent(photoID: photoID, preflight: pf, route: customRoute)
        do {
            _ = try await coordinator.runPose(photoID: photoID, consent: consent)
            XCTFail("Expected server error")
        } catch let error as AIError {
            XCTAssertEqual(error, .server(status: 502, message: "GEM-UNKNOWN"))
        }

        XCTAssertFalse(MockURLProtocol.requests().isEmpty)
        XCTAssertTrue(MockURLProtocol.requests().allSatisfy { $0.request.url?.host == "proxy.example.invalid" })
    }

    func testLastFailureTrackedAcrossRetryAndClearedAfterAdopt() async throws {
        let pair = try PosePipelineFixtures.renderPostureImprovementPair(width: 480, height: 640)
        let orig = pair.original
        let cand = pair.candidate
        let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]

        let recordingClient = RecordingImageEnhancingClient { index, _ in
            if index == 0 {
                throw AIError.server(status: 503, message: "busy")
            }
            return EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")
        }
        let coordinator = makeCoordinator(
            analyzer: PosePipelineFixtures.makeMatchingAnalyzer(
                [(orig.analyzed.image.cgImage, orig.analyzed.analysis), (cand.analyzed.image.cgImage, cand.analyzed.analysis)],
                fallback: orig.analyzed.analysis
            ),
            client: recordingClient,
            structuredClient: PosePipelineFixtures.makeDefaultStructuredClient()
        )

        XCTAssertNil(coordinator.lastFailure)

        let pf1 = try await coordinator.preflightPose(photoID: photo.id)
        let c1 = try PoseRunConsent(photoID: photo.id, preflight: pf1, route: .direct)
        do {
            _ = try await coordinator.runPose(photoID: photo.id, consent: c1)
            XCTFail("Expected failure")
        } catch let error as AIError {
            XCTAssertEqual(error, .server(status: 503, message: "busy"))
        }

        let failure = try XCTUnwrap(coordinator.lastFailure)
        XCTAssertEqual(failure.photoID, photo.id)
        XCTAssertEqual(failure.intent, .posture)
        XCTAssertEqual(failure.stepIndex, 2)
        XCTAssertEqual(failure.stage, .editing)
        XCTAssertEqual(failure.error, .server(status: 503, message: "busy"))
        XCTAssertEqual(coordinator.lastFailure(for: photo.id), failure)

        let pf2 = try await coordinator.preflightPose(photoID: photo.id)
        let c2 = try PoseRunConsent(photoID: photo.id, preflight: pf2, route: .direct)
        let set2 = try await coordinator.runPose(photoID: photo.id, consent: c2)
        _ = try await coordinator.adopt(candidateID: try XCTUnwrap(set2.candidates.first?.id), photoID: photo.id)

        XCTAssertNil(coordinator.lastFailure)
        XCTAssertNil(coordinator.lastFailure(for: photo.id))
    }

    func testMidFlightSettingsMutationStopsSavingWithSettingsChanged() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait()
        let cand = try PosePipelineFixtures.renderSyntheticPortrait()
        let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]

        let localStore = libraryStore!
        let recordingClient = RecordingImageEnhancingClient { _, _ in
            await MainActor.run {
                localStore.setOption(photo: photo.id, option: .pose, value: false)
            }
            return EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")
        }

        let coordinator = makeCoordinator(
            analyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis),
            client: recordingClient,
            structuredClient: RecordingStructuredVisionClient { _, _ in PosePipelineFixtures.makeValidPlan() }
        )

        let pf = try await coordinator.preflightPose(photoID: photo.id)
        let consent = try PoseRunConsent(photoID: photo.id, preflight: pf, route: .direct)
        do {
            _ = try await coordinator.runPose(photoID: photo.id, consent: consent)
            XCTFail("Expected AIError.settingsChanged")
        } catch let error as AIError {
            XCTAssertEqual(error, .settingsChanged)
            XCTAssertTrue(error.allowsOriginalFallback)
        }

        let calls = await recordingClient.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(coordinator.lastFailure?.error, .settingsChanged)
        let stored = try XCTUnwrap(libraryStore.photos.first(where: { $0.id == photo.id }))
        XCTAssertNil(stored.processedFilename)
        XCTAssertNil(stored.processedOrigin)
    }

    func testEditorPreviewMarksLegacyMergedEditStaleAndCoordinatorReusesV4Pose() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait()
        let cand = try PosePipelineFixtures.renderSyntheticPortrait()
        let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]

        let imageDigest = EnhancementCoordinator.sha256Hex(for: orig.pngData)
        let legacyMergedRaw = "\(imageDigest)|q=1,e=1,p=0|\(GeminiImageClient.modelName)|\(GeminiImageClient.apiRevision)"
        let legacyMergedFP = EnhancementCoordinator.sha256Hex(for: Data(legacyMergedRaw.utf8))
        let legacyData = TestFixtures.makeImageData(width: 240, height: 320, color: .gray)
        let legacyFile = try storage.saveProcessed(
            data: legacyData, photoID: photo.id, fingerprint: legacyMergedFP, fileExtension: "jpg"
        )
        var legacyPhoto = libraryStore.photos[0]
        legacyPhoto.processedFilename = legacyFile
        legacyPhoto.processedFingerprint = legacyMergedFP
        legacyPhoto.processedOrigin = .legacyLocal
        try storage.save(LibraryManifest(
            selectedPhotoID: libraryStore.selectedPhotoID,
            aiSettings: libraryStore.aiSettings,
            photos: [legacyPhoto]
        ))
        libraryStore = LibraryStore(storage: storage)

        let stalePreview = await EditorPreview.load(libraryStore.photos[0], masterEnabled: true, storage: storage)
        XCTAssertFalse(stalePreview.matchesSettings)
        XCTAssertEqual(stalePreview.result, .stale)
        XCTAssertNotNil(stalePreview.processed)

        let poseFP = EnhancementCoordinator.makePoseFingerprint(originalData: orig.pngData, intent: .posture)
        let sig = ProtectedPoseSignature.make(intent: .posture)
        let newFile = try storage.saveProcessed(
            data: cand.pngData, photoID: photo.id, fingerprint: poseFP, fileExtension: "png"
        )
        libraryStore.attachProtectedPoseResult(
            photoID: photo.id,
            processedFilename: newFile,
            fingerprint: poseFP,
            signature: sig
        )
        let freshPreview = await EditorPreview.load(libraryStore.photos[0], masterEnabled: true, storage: storage)
        XCTAssertTrue(freshPreview.matchesSettings)
        XCTAssertEqual(freshPreview.result, .reusedCached)

        let coordinator = makeCoordinator(analyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis))
        let cachedPF = try await coordinator.preflightPose(photoID: photo.id)
        XCTAssertEqual(cachedPF, .cached(processedFilename: newFile, fingerprint: poseFP))
    }

    func testMultiPhotoFailuresTrackEachPhotoAndNeverCrossRoutesOnRetry() async throws {
        let pair = try PosePipelineFixtures.renderPostureImprovementPair(width: 480, height: 640)
        let orig = pair.original
        let cand = pair.candidate
        let photos = try libraryStore.add(imageDataList: [orig.pngData, orig.pngData, orig.pngData])

        actor Mode {
            var shouldFail = true
            func setShouldFail(_ value: Bool) { shouldFail = value }
        }
        let mode = Mode()
        let recordingClient = RecordingImageEnhancingClient { _, _ in
            if await mode.shouldFail {
                throw AIError.offline
            }
            return EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")
        }
        let coordinator = makeCoordinator(
            analyzer: PosePipelineFixtures.makeMatchingAnalyzer(
                [(orig.analyzed.image.cgImage, orig.analyzed.analysis), (cand.analyzed.image.cgImage, cand.analyzed.analysis)],
                fallback: orig.analyzed.analysis
            ),
            client: recordingClient,
            structuredClient: PosePipelineFixtures.makeDefaultStructuredClient()
        )

        for photo in photos {
            let pf = try await coordinator.preflightPose(photoID: photo.id)
            let consent = try PoseRunConsent(photoID: photo.id, preflight: pf, route: .direct)
            do {
                _ = try await coordinator.runPose(photoID: photo.id, consent: consent)
                XCTFail("Expected AIError.offline")
            } catch let error as AIError {
                XCTAssertEqual(error, .offline)
            }
            XCTAssertEqual(coordinator.lastFailure(for: photo.id)?.error, .offline)
        }

        let proxyURL = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let customRoute = GeminiRoute.custom(proxyURL)
        try routeStore.saveCustom(proxyURL)
        await mode.setShouldFail(false)

        let pf0 = try await coordinator.preflightPose(photoID: photos[0].id)
        let staleConsent = try PoseRunConsent(photoID: photos[0].id, preflight: pf0, route: .direct)
        do {
            _ = try await coordinator.runPose(photoID: photos[0].id, consent: staleConsent)
            XCTFail("Expected AIError.consentRequired when route switched")
        } catch let error as AIError {
            XCTAssertEqual(error, .consentRequired)
        }

        let freshConsent = try PoseRunConsent(photoID: photos[0].id, preflight: pf0, route: customRoute)
        let set = try await coordinator.runPose(photoID: photos[0].id, consent: freshConsent)
        let outcome = try await coordinator.adopt(candidateID: try XCTUnwrap(set.candidates.first?.id), photoID: photos[0].id)
        guard case .enhanced = outcome else {
            return XCTFail("Expected .enhanced after fresh route consent")
        }
        XCTAssertNil(coordinator.lastFailure(for: photos[0].id))
        XCTAssertEqual(coordinator.lastFailure(for: photos[photos.count - 1].id)?.error, .offline)
    }

    func testDeletedPhotoThrowsNotFoundOnPreflightAndSettingsChangedMidFlight() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait()
        let cand = try PosePipelineFixtures.renderSyntheticPortrait()
        let photos = try libraryStore.add(imageDataList: [orig.pngData, orig.pngData])
        let photoA = photos[0]
        let photoB = photos[1]

        let gate = StepGate()
        let recordingClient = RecordingImageEnhancingClient { _, _ in
            await gate.waitIfArmed()
            return EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")
        }
        let coordinator = makeCoordinator(
            analyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis),
            client: recordingClient,
            structuredClient: RecordingStructuredVisionClient { _, _ in PosePipelineFixtures.makeValidPlan() }
        )

        libraryStore.remove(id: photoA.id)
        do {
            _ = try await coordinator.preflightPose(photoID: photoA.id)
            XCTFail("Expected photoNotFound")
        } catch let error as LibraryStoreError {
            XCTAssertEqual(error, .photoNotFound(photoA.id))
        }

        let pfB = try await coordinator.preflightPose(photoID: photoB.id)
        let consentB = try PoseRunConsent(photoID: photoB.id, preflight: pfB, route: .direct)
        await gate.arm()
        let taskB = Task {
            try await coordinator.runPose(photoID: photoB.id, consent: consentB)
        }
        await gate.waitUntilEntered()
        libraryStore.remove(id: photoB.id)
        await gate.release()

        do {
            _ = try await taskB.value
            XCTFail("Expected AIError.settingsChanged when deleted mid-flight")
        } catch let error as AIError {
            XCTAssertEqual(error, .settingsChanged)
        }
        XCTAssertFalse(coordinator.isProcessing(photoID: photoB.id))
    }

    private actor UnapprovedClient: ImageEnhancingClient {
        private(set) var calls = 0

        func enhanceImage(
            imageData: Data, mimeType: String, prompt: String, expandToFourByThree: Bool,
            apiKey: String, route: GeminiRoute
        ) async throws -> EnhancedImageResult {
            calls += 1
            throw AIError.invalidResponse
        }
    }
}

private actor StepGate {
    private var armed = false
    private var entered = false
    private var released = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func arm() {
        armed = true
        entered = false
        released = false
    }

    func waitIfArmed() async {
        guard armed else { return }
        entered = true
        let waiters = enteredWaiters
        enteredWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }

        if !released {
            await withCheckedContinuation { continuation in
                releaseWaiters.append(continuation)
            }
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            enteredWaiters.append(continuation)
        }
    }

    func release() {
        armed = false
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}
