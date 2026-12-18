import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UIKit
import Vision
import XCTest
@testable import ePhotoFrame

@MainActor
final class PosePipelineTests: XCTestCase {
    private var tempDir: URL!
    private var storage: PhotoStorage!
    private var libraryStore: LibraryStore!
    private var keyStore: InMemoryAPIKeyStore!
    private var routeStore: InMemoryGeminiEndpointStore!
    private var urlSession: URLSession!
    private var imageClient: GeminiImageClient!
    private var structuredClient: GeminiStructuredClient!

    override func setUp() async throws {
        MockURLProtocol.reset()
        tempDir = try TestFixtures.makeTemporaryDirectory(prefix: "PosePipelineTests")
        storage = PhotoStorage(baseDirectory: tempDir)
        libraryStore = LibraryStore(storage: storage)
        keyStore = InMemoryAPIKeyStore(initialKey: "AIza-TEST-POSE-PIPELINE")
        routeStore = InMemoryGeminiEndpointStore()
        urlSession = MockURLProtocol.makeSession()
        imageClient = GeminiImageClient(session: urlSession)
        structuredClient = GeminiStructuredClient(session: urlSession)
    }

    override func tearDown() async throws {
        MockURLProtocol.reset()
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    // MARK: - Helpers

    private func decodeJSONBody(from request: PosePipelineRecordedBody) throws -> [String: Any] {
        let data = try XCTUnwrap(request.bodyData)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private struct PosePipelineRecordedBody {
        let request: URLRequest
        let bodyData: Data?
    }

    private func recordedHTTPRequests() -> [PosePipelineRecordedBody] {
        MockURLProtocol.requests().map { PosePipelineRecordedBody(request: $0.request, bodyData: $0.bodyData) }
    }

    private func makeCoordinator(
        bodyAnalyzer: any PoseBodyAnalyzing,
        imageClient: (any ImageEnhancingClient)? = nil,
        structuredClient: (any StructuredVisionClient)? = nil
    ) -> EnhancementCoordinator {
        EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(bodyAnalyzer: bodyAnalyzer),
            client: imageClient ?? self.imageClient,
            structuredClient: structuredClient ?? self.structuredClient
        )
    }

    private func makeTiltedShoulderOriginalSpec() -> PosePipelineFixtures.SyntheticPortraitSpec {
        let origJoints = PoseAnalysisFixtures.makeStandingJoints(
            overrides: [
                .leftShoulder: CGPoint(x: 0.61, y: 0.74),
                .rightShoulder: CGPoint(x: 0.39, y: 0.68),
                .neck: CGPoint(x: 0.45, y: 0.74),
                .nose: CGPoint(x: 0.43, y: 0.82)
            ]
        )
        return PosePipelineFixtures.SyntheticPortraitSpec(
            faceCenter: CGPoint(x: 0.43, y: 0.82),
            joints: origJoints
        )
    }

    private func makePostureCorrectedCandidateSpec(naturalHeadShift: Bool = true) -> PosePipelineFixtures.SyntheticPortraitSpec {
        let neckY: CGFloat = naturalHeadShift ? 0.75 : 0.74
        let noseY: CGFloat = naturalHeadShift ? 0.85 : 0.83
        let faceX: CGFloat = naturalHeadShift ? 0.50 : 0.43
        let candJoints = PoseAnalysisFixtures.makeStandingJoints(
            overrides: [
                .leftShoulder: CGPoint(x: 0.61, y: 0.71),
                .rightShoulder: CGPoint(x: 0.39, y: 0.71),
                .neck: CGPoint(x: faceX, y: neckY),
                .nose: CGPoint(x: faceX, y: noseY)
            ]
        )
        return PosePipelineFixtures.SyntheticPortraitSpec(
            faceCenter: CGPoint(x: faceX, y: noseY),
            faceRollDegrees: 3.0,
            joints: candJoints
        )
    }

    private func makeArrangeCandidateSpec(
        for plan: PosePlan,
        originalBody: AnalyzedBodyPose,
        aspectRatio: Double = 0.75
    ) -> PosePipelineFixtures.SyntheticPortraitSpec {
        var joints = PoseAnalysisFixtures.makeStandingJoints()
        let target = PoseTargetSkeleton.compute(
            from: originalBody,
            plan: plan,
            proposalIndex: 0,
            intent: .arrange,
            aspectRatio: aspectRatio
        )
        for (jointName, point) in target.joints {
            if let origJoint = joints[jointName] {
                joints[jointName] = AnalyzedJoint(location: point, confidence: origJoint.confidence)
            }
        }
        return PosePipelineFixtures.SyntheticPortraitSpec(joints: joints)
    }

    private func makeRedesignCandidateSpec(armRaise: CGFloat = 0.08) -> PosePipelineFixtures.SyntheticPortraitSpec {
        let aspect: CGFloat = 0.75
        var joints = PoseAnalysisFixtures.makeStandingJoints()
        if let ls = joints[.leftShoulder]?.location,
           let leOrig = joints[.leftElbow]?.location,
           let lwOrig = joints[.leftWrist]?.location {
            func rotateIso(_ pt: CGPoint, around center: CGPoint, degrees: CGFloat) -> CGPoint {
                let rad = degrees * .pi / 180.0
                let dx = (pt.x - center.x) * aspect
                let dy = pt.y - center.y
                let rx = dx * cos(rad) - dy * sin(rad)
                let ry = dx * sin(rad) + dy * cos(rad)
                return CGPoint(x: center.x + rx / aspect, y: center.y + ry)
            }
            let upperDeg = min(35.0, max(10.0, armRaise * 180.0))
            let foreDeg = min(65.0, max(18.0, armRaise * 380.0))
            let leNew = rotateIso(leOrig, around: ls, degrees: upperDeg)
            let forearmShift = CGPoint(x: lwOrig.x - leOrig.x, y: lwOrig.y - leOrig.y)
            let lwMoved = CGPoint(x: leNew.x + forearmShift.x, y: leNew.y + forearmShift.y)
            let lwNew = rotateIso(lwMoved, around: leNew, degrees: foreDeg)
            joints[.leftElbow] = AnalyzedJoint(location: leNew, confidence: 0.94)
            joints[.leftWrist] = AnalyzedJoint(location: lwNew, confidence: 0.94)
        }
        return PosePipelineFixtures.SyntheticPortraitSpec(joints: joints)
    }

    // MARK: - 1. Consent, Cache, Gate & Zero-Request Tests

    func testNoConsentCachedAndGateSkippedMakeZeroNetworkRequests() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait(makeTiltedShoulderOriginalSpec())
        let photos = try libraryStore.add(imageDataList: [orig.pngData, orig.pngData, orig.pngData])
        let cachedPhoto = photos[0]
        let skippedPhoto = photos[1]
        let eligiblePhoto = photos[2]

        // 為 cachedPhoto 寫入完整新版 v4 簽名與指紋
        let intent = PoseIntent.posture
        let fp = EnhancementCoordinator.makePoseFingerprint(originalData: orig.pngData, intent: intent)
        let sig = ProtectedPoseSignature.make(intent: intent)
        let procName = try storage.saveProcessed(data: orig.pngData, photoID: cachedPhoto.id, fingerprint: fp, fileExtension: "png")
        try libraryStore.commitProtectedPoseResult(
            photoID: cachedPhoto.id,
            processedFilename: procName,
            fingerprint: fp,
            signature: sig
        )

        // 為 skippedPhoto 關閉自然修姿（即使有遺留選項亦不得啟動）
        libraryStore.setPoseIntent(photo: skippedPhoto.id, enabled: false, intent: .redesign)

        MockURLProtocol.setHandler { _, _ in
            XCTFail("Network must not be called during preflight or unconsented/cached/skipped checks")
            throw URLError(.notConnectedToInternet)
        }

        let analyzer = ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis)
        let coordinator = makeCoordinator(bodyAnalyzer: analyzer)

        let pfCached = try await coordinator.preflightPose(photoID: cachedPhoto.id)
        XCTAssertEqual(pfCached, .cached(processedFilename: procName, fingerprint: fp))
        XCTAssertEqual(pfCached.maxRequests, 0)

        let pfSkippedOff = try await coordinator.preflightPose(photoID: skippedPhoto.id)
        XCTAssertEqual(pfSkippedOff, .skipped(reasons: [.poseDisabled], suggestion: nil))
        XCTAssertEqual(pfSkippedOff.maxRequests, 0)

        // 無法從 .cached 或 .skipped 建立 PoseRunConsent
        XCTAssertThrowsError(try PoseRunConsent(photoID: cachedPhoto.id, preflight: pfCached, route: .direct)) { error in
            XCTAssertEqual(error as? AIError, .consentRequired)
        }
        XCTAssertThrowsError(try PoseRunConsent(photoID: skippedPhoto.id, preflight: pfSkippedOff, route: .direct)) { error in
            XCTAssertEqual(error as? AIError, .consentRequired)
        }

        // 未同意或錯誤 photoID 傳入 runPose 必拒絕且零請求
        let pfEligible = try await coordinator.preflightPose(photoID: eligiblePhoto.id)
        guard case .needsRequests(let resolvedIntent, let candCount, let maxReq, let uploads) = pfEligible else {
            return XCTFail("Expected .needsRequests, got \(pfEligible)")
        }
        XCTAssertEqual(resolvedIntent, .posture)
        XCTAssertEqual(candCount, 1)
        XCTAssertEqual(maxReq, 3)
        XCTAssertEqual(uploads.map(\.stage), [.planning, .editing, .judging])
        XCTAssertFalse(uploads[1].includesGuideSkeleton)

        let eligibleConsent = try PoseRunConsent(photoID: eligiblePhoto.id, preflight: pfEligible, route: .direct)
        do {
            _ = try await coordinator.runPose(photoID: cachedPhoto.id, consent: eligibleConsent)
            XCTFail("Expected AIError.consentRequired for unconsented photoID")
        } catch let error as AIError {
            XCTAssertEqual(error, .consentRequired)
        }
        XCTAssertTrue(recordedHTTPRequests().isEmpty)

        // 檢查各類本機輸入閘門拒絕原因與不自動升檔之降級建議
        let noPersonAnalyzer = ControllablePoseBodyAnalyzer(analysis: PoseAnalysisFixtures.makeAnalysis(faces: [], bodies: []))
        let noPersonCoord = makeCoordinator(bodyAnalyzer: noPersonAnalyzer)
        let pfNoPerson = try await noPersonCoord.preflightPose(photoID: eligiblePhoto.id)
        XCTAssertEqual(pfNoPerson, .skipped(reasons: [.noPerson], suggestion: nil))

        // 缺下肢時，選 .redesign / .arrange 應停止並建議降級至 .posture（絕不自動改寫設定）
        libraryStore.setPoseIntent(photo: eligiblePhoto.id, enabled: true, intent: .redesign)
        let halfBodyAnalysis = PoseAnalysisFixtures.makeAnalysis(
            bodies: [AnalyzedBodyPose(joints: PoseAnalysisFixtures.makeHalfBodyJoints(), confidence: 0.95)]
        )
        let halfBodyCoord = makeCoordinator(bodyAnalyzer: ControllablePoseBodyAnalyzer(analysis: halfBodyAnalysis))
        let pfHalf = try await halfBodyCoord.preflightPose(photoID: eligiblePhoto.id)
        XCTAssertEqual(pfHalf, .skipped(reasons: [.insufficientJoints], suggestion: .posture))
        XCTAssertEqual(libraryStore.photos.first(where: { $0.id == eligiblePhoto.id })?.options.poseIntent, .redesign)
        XCTAssertTrue(recordedHTTPRequests().isEmpty)
    }

    // MARK: - 2. Three-Intent Budgets (3/3/5), Fewer Calls on Local Reject & URLProtocol Payloads

    func testPostureAndArrangeURLProtocolPayloadsAndRequestCountsNeverExceed3() async throws {
        // A. Posture（肩斜 13.2° 修正，容許自然頭頸移動 > 舊 0.05 鎖定）
        let origSpec = makeTiltedShoulderOriginalSpec()
        let orig = try PosePipelineFixtures.renderSyntheticPortrait(origSpec)
        let candSpec = makePostureCorrectedCandidateSpec(naturalHeadShift: true)
        let cand = try PosePipelineFixtures.renderSyntheticPortrait(candSpec)

        let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]

        let planObj = PosePipelineFixtures.makePlanDictionary(
            postureIssues: ["shoulder_tilt", "forward_head"],
            proposals: [
                [
                    "joint_targets": [
                        ["joint": "left_shoulder", "direction": "down", "amplitude": 0.03],
                        ["joint": "right_shoulder", "direction": "up", "amplitude": 0.03]
                    ],
                    "summary": "水平調整雙肩並自然舒展頭頸。"
                ]
            ]
        )
        let judgeObj = PosePipelineFixtures.makeJudgeDictionary()
        let planEnvelope = try PosePipelineFixtures.makeStructuredEnvelopeData(payloadObject: planObj)
        let editEnvelope = try PosePipelineFixtures.makeImageEnvelopeData(imageData: cand.pngData, mimeType: "image/png")
        let judgeEnvelope = try PosePipelineFixtures.makeStructuredEnvelopeData(payloadObject: judgeObj)

        MockURLProtocol.setHandler { request, bodyData in
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(bodyData)) as? [String: Any])
            let model = body["model"] as? String
            let responseFormat = body["response_format"] as? [String: Any]
            let formatType = responseFormat?["type"] as? String

            if model == GeminiImageClient.modelName || formatType == "image" {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, editEnvelope)
            }
            let schema = responseFormat?["schema"] as? [String: Any]
            let required = schema?["required"] as? [String] ?? []
            if required.contains("proposals") {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, planEnvelope)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, judgeEnvelope)
        }

        let perCallAnalyzer = PosePipelineFixtures.makeMatchingAnalyzer(
            [
                (orig.analyzed.image.cgImage, orig.analyzed.analysis),
                (cand.analyzed.image.cgImage, cand.analyzed.analysis)
            ],
            fallback: orig.analyzed.analysis
        )
        let coordinator = makeCoordinator(bodyAnalyzer: perCallAnalyzer)

        let pfPosture = try await coordinator.preflightPose(photoID: photo.id)
        let consentPosture = try PoseRunConsent(photoID: photo.id, preflight: pfPosture, route: .direct)
        let setPosture = try await coordinator.runPose(photoID: photo.id, consent: consentPosture)

        XCTAssertEqual(setPosture.remainingCount, 1)
        XCTAssertNil(setPosture.selectedCandidateID, "絕不預設選第一張")
        XCTAssertEqual(setPosture.recommendedCandidateID, setPosture.candidates.first?.id)
        XCTAssertTrue(setPosture.candidates[0].isRecommended)

        let requests = recordedHTTPRequests()
        XCTAssertEqual(requests.count, 3, "posture 應剛好為 規劃1 + 編輯1 + 驗收1 = 3 次")

        // 驗證真實 payload 符合官方 Interactions 格式、store=false、Api-Revision 與角色分離
        let planBody = try decodeJSONBody(from: requests[0])
        XCTAssertEqual(planBody["model"] as? String, GeminiStructuredClient.defaultModelName)
        XCTAssertEqual(planBody["store"] as? Bool, false)
        XCTAssertEqual(requests[0].request.value(forHTTPHeaderField: "Api-Revision"), GeminiImageClient.apiRevision)
        XCTAssertEqual((planBody["response_format"] as? [String: Any])?["type"] as? String, "text")
        XCTAssertEqual((planBody["response_format"] as? [String: Any])?["mime_type"] as? String, "application/json")
        XCTAssertEqual((planBody["input"] as? [[String: Any]])?.filter { ($0["type"] as? String) == "image" }.count, 1)

        let editBody = try decodeJSONBody(from: requests[1])
        XCTAssertEqual(editBody["model"] as? String, GeminiImageClient.modelName)
        XCTAssertEqual(editBody["store"] as? Bool, false)
        XCTAssertEqual((editBody["input"] as? [[String: Any]])?.filter { ($0["type"] as? String) == "image" }.count, 1)

        let judgeBody = try decodeJSONBody(from: requests[2])
        XCTAssertEqual(judgeBody["model"] as? String, GeminiStructuredClient.defaultModelName)
        XCTAssertEqual(judgeBody["store"] as? Bool, false)
        XCTAssertEqual((judgeBody["input"] as? [[String: Any]])?.filter { ($0["type"] as? String) == "image" }.count, 2, "驗收須同時帶原相與最終候選圖")

        // 同一 consent 不可作第二次手動重試
        do {
            _ = try await coordinator.runPose(photoID: photo.id, consent: consentPosture)
            XCTFail("Expected AIError.consentRequired when reusing consumed consent")
        } catch let error as AIError {
            XCTAssertEqual(error, .consentRequired)
        }
        XCTAssertEqual(recordedHTTPRequests().count, 3)

        // B. Arrange（帶實際目標骨架引導圖作為第 2 張編輯輸入，合計仍 <= 3 次）
        MockURLProtocol.reset()
        let arrangeOrig = try PosePipelineFixtures.renderSyntheticPortrait()
        let arrangePlanObj = PosePipelineFixtures.makePlanDictionary(
            postureIssues: ["none"],
            proposals: [
                [
                    "joint_targets": [
                        ["joint": "left_elbow", "direction": "outward", "amplitude": 0.08],
                        ["joint": "left_wrist", "direction": "up_right", "amplitude": 0.14]
                    ],
                    "summary": "自然微抬左手腕並保持原地站立。"
                ]
            ]
        )
        let arrangePlanModel = try JSONDecoder().decode(
            PosePlan.self,
            from: JSONSerialization.data(withJSONObject: arrangePlanObj, options: [])
        )
        let arrangeCand = try PosePipelineFixtures.renderSyntheticPortrait(
            makeArrangeCandidateSpec(
                for: arrangePlanModel,
                originalBody: try XCTUnwrap(arrangeOrig.analyzed.analysis.bodies.first),
                aspectRatio: arrangeOrig.analyzed.image.dimensions.aspectRatio
            )
        )
        let arrangePhoto = try libraryStore.add(imageDataList: [arrangeOrig.pngData])[0]
        libraryStore.setPoseIntent(photo: arrangePhoto.id, enabled: true, intent: .arrange)

        let arrangePlanEnv = try PosePipelineFixtures.makeStructuredEnvelopeData(payloadObject: arrangePlanObj)
        let arrangeEditEnv = try PosePipelineFixtures.makeImageEnvelopeData(imageData: arrangeCand.pngData, mimeType: "image/png")

        MockURLProtocol.setHandler { request, bodyData in
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(bodyData)) as? [String: Any])
            let responseFormat = body["response_format"] as? [String: Any]
            if (responseFormat?["type"] as? String) == "image" {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, arrangeEditEnv)
            }
            let required = ((responseFormat?["schema"] as? [String: Any])?["required"] as? [String]) ?? []
            let env = required.contains("proposals") ? arrangePlanEnv : judgeEnvelope
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, env)
        }

        let arrangeMatcher = PosePipelineFixtures.makeMatchingAnalyzer(
            [
                (arrangeOrig.analyzed.image.cgImage, arrangeOrig.analyzed.analysis),
                (arrangeCand.analyzed.image.cgImage, arrangeCand.analyzed.analysis)
            ],
            fallback: arrangeOrig.analyzed.analysis
        )
        let arrangeCoord = makeCoordinator(bodyAnalyzer: arrangeMatcher)
        let pfArrange = try await arrangeCoord.preflightPose(photoID: arrangePhoto.id)
        XCTAssertTrue(pfArrange.uploads[1].includesGuideSkeleton)
        let arrangeConsent = try PoseRunConsent(photoID: arrangePhoto.id, preflight: pfArrange, route: .direct)
        let arrangeSet = try await arrangeCoord.runPose(photoID: arrangePhoto.id, consent: arrangeConsent)

        XCTAssertEqual(arrangeSet.rejectionReasons, [], "Unexpected arrange rejects: \(arrangeSet.rejectionReasons)")
        XCTAssertEqual(arrangeSet.remainingCount, 1)
        let arrangeReqs = recordedHTTPRequests()
        XCTAssertEqual(arrangeReqs.count, 3)
        let arrangeEditBody = try decodeJSONBody(from: arrangeReqs[1])
        XCTAssertEqual(
            (arrangeEditBody["input"] as? [[String: Any]])?.filter { ($0["type"] as? String) == "image" }.count,
            2,
            "arrange 編輯請求須帶原相＋目標骨架引導圖"
        )
    }

    // MARK: - 3. Redesign Parallel Execution (Max Concurrency 2, Original Only) & Local Reject Saves Judge Budget

    func testRedesignRunsParallelEditsFromOriginalOnlyAndSkipsJudgeOnLocalReject() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait()
        let goodCand1 = try PosePipelineFixtures.renderSyntheticPortrait(makeRedesignCandidateSpec(armRaise: 0.06))
        let goodCand2 = try PosePipelineFixtures.renderSyntheticPortrait(makeRedesignCandidateSpec(armRaise: 0.14))
        let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]
        libraryStore.setPoseIntent(photo: photo.id, enabled: true, intent: .redesign)

        let redesignPlan = PosePlan(
            scene: .init(environment: .indoor, sceneType: .homeInterior),
            postureIssues: [.none],
            bodySupport: .standing,
            supports: [.init(type: .ground, position: .init(x: 0.50, y: 0.09), contactJoints: [.leftAnkle, .rightAnkle])],
            heldObjects: [],
            occlusions: [],
            lighting: .init(direction: .front, quality: .soft),
            movableJoints: [.neck, .leftShoulder, .rightShoulder, .leftElbow, .leftWrist, .rightElbow, .rightWrist, .nose, .leftEye, .rightEye, .leftEar, .rightEar],
            fixedJoints: [.leftHip, .rightHip, .root, .leftKnee, .rightKnee, .leftAnkle, .rightAnkle],
            noClearImprovement: false,
            proposals: [
                .init(jointTargets: [.init(joint: .leftWrist, direction: .upRight, amplitude: 0.10)], compositionChange: .none, summary: "方案一：微抬左手腕。"),
                .init(jointTargets: [.init(joint: .leftWrist, direction: .upRight, amplitude: 0.15), .init(joint: .rightWrist, direction: .outward, amplitude: 0.08)], compositionChange: .ruleOfThirds, summary: "方案二：明顯抬臂與三分法構圖。")
            ]
        )

        actor ConcurrencyTracker {
            var activeEdits = 0
            var maxObservedEdits = 0
            var startTimes: [Date] = []
            var endTimes: [Date] = []
            var editPayloads: [Data] = []
            var editCallCounter = 0

            func enterEdit(payload: Data) -> Int {
                let idx = editCallCounter
                editCallCounter += 1
                activeEdits += 1
                maxObservedEdits = max(maxObservedEdits, activeEdits)
                startTimes.append(Date())
                editPayloads.append(payload)
                return idx
            }

            func exitEdit() {
                activeEdits -= 1
                endTimes.append(Date())
            }
        }

        let tracker = ConcurrencyTracker()
        let fakeImageClient = RecordingImageEnhancingClient { _, call in
            let idx = await tracker.enterEdit(payload: call.imageData)
            // 故意延遲，驗證第二個請求會在第一個完成前已啟動（時間重疊）
            try await Task.sleep(nanoseconds: 140_000_000)
            await tracker.exitEdit()
            return EnhancedImageResult(
                imageData: idx == 0 ? goodCand1.pngData : goodCand2.pngData,
                mimeType: "image/png"
            )
        }

        let fakeStructured = RecordingStructuredVisionClient { _, call in
            if call.responseTypeName == "PosePlan" {
                return redesignPlan
            }
            // 區分兩個候選的驗收分數，驗證排序與推薦標記
            let confidence = call.prompt.contains("方案二") ? 0.96 : 0.80
            return PosePipelineFixtures.makePassingJudge(confidence: confidence)
        }

        // 依圖片內容分辨分析結果（不依賴順序或快取命中次數）
        let coordinator = makeCoordinator(
            bodyAnalyzer: PosePipelineFixtures.makeMatchingAnalyzer(
                [
                    (orig.analyzed.image.cgImage, orig.analyzed.analysis),
                    (goodCand1.analyzed.image.cgImage, goodCand1.analyzed.analysis),
                    (goodCand2.analyzed.image.cgImage, goodCand2.analyzed.analysis)
                ],
                fallback: orig.analyzed.analysis
            ),
            imageClient: fakeImageClient,
            structuredClient: fakeStructured
        )

        let pf = try await coordinator.preflightPose(photoID: photo.id)
        XCTAssertEqual(pf.candidateCount, 2)
        XCTAssertEqual(pf.maxRequests, 5)
        let consent = try PoseRunConsent(photoID: photo.id, preflight: pf, route: .direct)
        let set = try await coordinator.runPose(photoID: photo.id, consent: consent)

        // 驗證併發上限 2、兩個編輯請求時間重疊（非串行），且兩個編輯都帶原相（絕非候選）
        let maxConcurrent = await tracker.maxObservedEdits
        let starts = await tracker.startTimes
        let ends = await tracker.endTimes
        let payloads = await tracker.editPayloads
        XCTAssertEqual(maxConcurrent, 2)
        XCTAssertEqual(starts.count, 2)
        XCTAssertEqual(ends.count, 2)
        XCTAssertLessThan(starts[1], ends[0], "第二個編輯請求必須在第一個結束前開始，確認平行非串行")

        let expectedOrigUpload = try OrientedImageCodec.encodeUprightUploadImage(orig.analyzed.image).data
        XCTAssertEqual(payloads, [expectedOrigUpload, expectedOrigUpload], "兩個平行編輯都必須由同一原相出發，不可串接")
        XCTAssertNotEqual(goodCand1.pngData, expectedOrigUpload)

        // 兩張皆通過：總請求 = 1(plan) + 2(edit) + 2(judge) = 5；排序後標 recommended 但不預設選中
        let structuredCalls = await fakeStructured.calls
        let imageCalls = await fakeImageClient.calls
        XCTAssertEqual(structuredCalls.count + imageCalls.count, 5)
        XCTAssertEqual(set.remainingCount, 2)
        XCTAssertFalse(set.isSingleRemainingNotice)
        XCTAssertNil(set.selectedCandidateID)
        XCTAssertEqual(set.recommendedCandidateID, set.candidates[0].id)
        XCTAssertTrue(set.candidates[0].isRecommended)
        XCTAssertFalse(set.candidates[1].isRecommended)
        XCTAssertGreaterThanOrEqual(set.candidates[0].rankingScore, set.candidates[1].rankingScore)

        // 若其中一張被本機 PoseFidelityEvaluator 硬拒（例如同位置換臉），應只剩 1 張並少扣 1 次遠端驗收（共 4 次）且告知只剩一張
        let swappedFaceCand = try PosePipelineFixtures.renderSyntheticPortrait(
            PosePipelineFixtures.SyntheticPortraitSpec(
                swapFaceAppearance: true,
                joints: makeRedesignCandidateSpec(armRaise: 0.08).joints
            )
        )
        let photo2 = try libraryStore.add(imageDataList: [orig.pngData])[0]
        libraryStore.setPoseIntent(photo: photo2.id, enabled: true, intent: .redesign)

        let partialImageClient = RecordingImageEnhancingClient { index, _ in
            EnhancedImageResult(
                imageData: index == 0 ? swappedFaceCand.pngData : goodCand2.pngData,
                mimeType: "image/png"
            )
        }
        let partialStructured = RecordingStructuredVisionClient { _, call in
            if call.responseTypeName == "PosePlan" { return redesignPlan }
            return PosePipelineFixtures.makePassingJudge(confidence: 0.91)
        }
        let coord2 = makeCoordinator(
            bodyAnalyzer: PosePipelineFixtures.makeMatchingAnalyzer(
                [
                    (orig.analyzed.image.cgImage, orig.analyzed.analysis),
                    (swappedFaceCand.analyzed.image.cgImage, swappedFaceCand.analyzed.analysis),
                    (goodCand2.analyzed.image.cgImage, goodCand2.analyzed.analysis)
                ],
                fallback: orig.analyzed.analysis
            ),
            imageClient: partialImageClient,
            structuredClient: partialStructured
        )

        let pf2 = try await coord2.preflightPose(photoID: photo2.id)
        let consent2 = try PoseRunConsent(photoID: photo2.id, preflight: pf2, route: .direct)
        let set2 = try await coord2.runPose(photoID: photo2.id, consent: consent2)

        let sc2 = await partialStructured.calls
        let ic2 = await partialImageClient.calls
        XCTAssertEqual(sc2.count, 2, "硬拒候選不送驗收，只應有 1 次規劃 + 1 次驗收")
        XCTAssertEqual(ic2.count, 2)
        XCTAssertEqual(sc2.count + ic2.count, 4)
        XCTAssertEqual(set2.remainingCount, 1)
        XCTAssertTrue(set2.isSingleRemainingNotice)
        XCTAssertNotNil(set2.singleRemainingMessage)
        XCTAssertNil(set2.selectedCandidateID)
        XCTAssertTrue(set2.rejectionReasons.contains(.faceAppearanceMismatch))
    }

    // MARK: - 4. Local Fidelity Rejections (Face Swap, Expression Drift, Color-Only, Support Lost, Background Warp)

    func testLocalFidelityGateRejectsBadCandidatesWithoutCallingJudgeAndAcceptsNoClearImprovementStop() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait()
        let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]

        // A. no_clear_improvement == true -> 規劃 1 次即停，零編輯／零驗收
        let noImprovementPlan = PosePlan(
            scene: .init(environment: .indoor, sceneType: .homeInterior),
            postureIssues: [.none],
            bodySupport: .standing,
            supports: [.init(type: .ground, position: .init(x: 0.50, y: 0.09), contactJoints: [.leftAnkle, .rightAnkle])],
            heldObjects: [],
            occlusions: [],
            lighting: .init(direction: .front, quality: .soft),
            movableJoints: [.leftShoulder, .rightShoulder, .neck],
            fixedJoints: [.leftHip, .rightHip, .root, .leftAnkle, .rightAnkle],
            noClearImprovement: true,
            proposals: [.init(jointTargets: [], summary: "姿態自然平衡，優先保留原相。")]
        )
        let stopStructured = RecordingStructuredVisionClient { _, _ in noImprovementPlan }
        let stopImage = RecordingImageEnhancingClient()
        let stopCoord = makeCoordinator(
            bodyAnalyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis),
            imageClient: stopImage,
            structuredClient: stopStructured
        )
        let pfStop = try await stopCoord.preflightPose(photoID: photo.id)
        let consentStop = try PoseRunConsent(photoID: photo.id, preflight: pfStop, route: .direct)
        let setStop = try await stopCoord.runPose(photoID: photo.id, consent: consentStop)

        XCTAssertEqual(setStop.remainingCount, 0)
        XCTAssertEqual(setStop.stopReason, .noClearImprovement)
        let stopStructuredCount = await stopStructured.calls.count
        let stopImageCount = await stopImage.calls.count
        XCTAssertEqual(stopStructuredCount, 1)
        XCTAssertEqual(stopImageCount, 0)

        // B. 各種保真硬門檻失敗情境（同位置換臉／表情漂移／只改色／失去支撐點／背景線條扭曲）皆在本機拒收，不送遠端驗收
        let tiltedSpec = makeTiltedShoulderOriginalSpec()
        let movedPosture = makePostureCorrectedCandidateSpec(naturalHeadShift: true)
        let badCases: [(label: String, spec: PosePipelineFixtures.SyntheticPortraitSpec, expectedReject: PoseFidelityHardReject)] = [
            ("face_swap", PosePipelineFixtures.SyntheticPortraitSpec(faceCenter: movedPosture.faceCenter, faceRollDegrees: movedPosture.faceRollDegrees, swapFaceAppearance: true, joints: movedPosture.joints), .faceAppearanceMismatch),
            ("expression_drift", PosePipelineFixtures.SyntheticPortraitSpec(faceCenter: movedPosture.faceCenter, faceRollDegrees: movedPosture.faceRollDegrees, mouthOpenness: 0.95, joints: movedPosture.joints), .expressionDrift),
            ("color_only", PosePipelineFixtures.SyntheticPortraitSpec(faceCenter: tiltedSpec.faceCenter, joints: tiltedSpec.joints, globalColorTint: (r: 0.98, g: 0.62, b: 0.18), globalColorTintAlpha: 0.09), .colorOnlyEdit),
            ("support_lost", {
                var j = movedPosture.joints
                j[.leftAnkle] = AnalyzedJoint(location: CGPoint(x: 0.58, y: 0.28), confidence: 0.94)
                return PosePipelineFixtures.SyntheticPortraitSpec(faceCenter: movedPosture.faceCenter, faceRollDegrees: movedPosture.faceRollDegrees, joints: j)
            }(), .feetNotGrounded),
            ("background_warped", PosePipelineFixtures.SyntheticPortraitSpec(faceCenter: movedPosture.faceCenter, faceRollDegrees: movedPosture.faceRollDegrees, joints: movedPosture.joints, warpBackgroundLines: true), .backgroundStructureDistorted)
        ]

        let tiltedOrig = try PosePipelineFixtures.renderSyntheticPortrait(tiltedSpec)
        let posturePlan = PosePlan(
            scene: .init(environment: .indoor, sceneType: .homeInterior),
            postureIssues: [.shoulderTilt],
            bodySupport: .standing,
            supports: [.init(type: .ground, position: .init(x: 0.50, y: 0.09), contactJoints: [.leftAnkle, .rightAnkle])],
            heldObjects: [],
            occlusions: [],
            lighting: .init(direction: .front, quality: .soft),
            movableJoints: [.leftShoulder, .rightShoulder, .neck, .nose],
            fixedJoints: [.leftHip, .rightHip, .root, .leftAnkle, .rightAnkle],
            noClearImprovement: false,
            proposals: [.init(jointTargets: [.init(joint: .leftShoulder, direction: .down, amplitude: 0.03)], summary: "水平調整雙肩。")]
        )

        for (label, spec, expectedReject) in badCases {
            let p = try libraryStore.add(imageDataList: [tiltedOrig.pngData])[0]
            let badCand = try PosePipelineFixtures.renderSyntheticPortrait(spec)
            let badImgClient = RecordingImageEnhancingClient { _, _ in
                EnhancedImageResult(imageData: badCand.pngData, mimeType: "image/png")
            }
            let badStructClient = RecordingStructuredVisionClient { _, call in
                if call.responseTypeName == "PosePlan" { return posturePlan }
                XCTFail("Judge must not be called when local evaluator rejects (\(label))")
                return PosePipelineFixtures.makePassingJudge()
            }
            let coord = makeCoordinator(
                bodyAnalyzer: PosePipelineFixtures.makeMatchingAnalyzer(
                    [
                        (tiltedOrig.analyzed.image.cgImage, tiltedOrig.analyzed.analysis),
                        (badCand.analyzed.image.cgImage, badCand.analyzed.analysis)
                    ],
                    fallback: badCand.analyzed.analysis
                ),
                imageClient: badImgClient,
                structuredClient: badStructClient
            )
            let pf = try await coord.preflightPose(photoID: p.id)
            let consent = try PoseRunConsent(photoID: p.id, preflight: pf, route: .direct)
            let resultSet = try await coord.runPose(photoID: p.id, consent: consent)

            XCTAssertEqual(resultSet.remainingCount, 0, label)
            XCTAssertTrue(resultSet.rejectionReasons.contains(expectedReject), "\(label) expected \(expectedReject), got \(resultSet.rejectionReasons)")
            let sc = await badStructClient.calls.count
            XCTAssertEqual(sc, 1, "Only planner call should occur for \(label)")
            XCTAssertTrue(coord.candidateStore.storedRunIDs().isEmpty, "Zero candidates must leave zero temp files (\(label))")
        }
    }

    // MARK: - 5. Planner Schema Failure & Actor Budget Exhaustion

    func testPlannerInvalidSchemaStopsWithoutEditingAndBudgetRejectsOverflow() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait(makeTiltedShoulderOriginalSpec())
        let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]

        // 1. 規劃回傳含未定義欄位（如 route）或固定／可動關節重疊 -> 必於規劃階段停步，零編輯
        var invalidPlanObj = PosePipelineFixtures.makePlanDictionary()
        invalidPlanObj["route"] = "https://evil.example.invalid"
        let invalidPlanEnv = try PosePipelineFixtures.makeStructuredEnvelopeData(payloadObject: invalidPlanObj)

        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, invalidPlanEnv)
        }

        let coordinator = makeCoordinator(bodyAnalyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis))
        let pf = try await coordinator.preflightPose(photoID: photo.id)
        let consent = try PoseRunConsent(photoID: photo.id, preflight: pf, route: .direct)

        do {
            _ = try await coordinator.runPose(photoID: photo.id, consent: consent)
            XCTFail("Expected AIError.structuredResponseInvalid")
        } catch let error as AIError {
            XCTAssertEqual(error, .structuredResponseInvalid)
        }
        XCTAssertEqual(recordedHTTPRequests().count, 1, "Schema 錯誤後不可發出任何編輯請求")
        XCTAssertTrue(coordinator.candidateStore.storedRunIDs().isEmpty)

        // 2. PoseRequestBudget actor 嚴格扣減，超出即拋 budgetExceeded
        let budget = PoseRequestBudget(consent: consent)
        try await budget.consume(for: photo.id)
        try await budget.consume(for: photo.id)
        try await budget.consume(for: photo.id)
        do {
            try await budget.consume(for: photo.id)
            XCTFail("Expected AIError.budgetExceeded on 4th request")
        } catch let error as AIError {
            XCTAssertEqual(error, .budgetExceeded)
        }
        let usedCount = await budget.usedCount(for: photo.id)
        XCTAssertEqual(usedCount, 3)

        // 直接執行 PosePipeline 並以預算為 1 的 PoseRequestBudget 測試編輯前扣減阻擋
        let tightBudget = PoseRequestBudget(totalMax: 1, perPhotoMax: 1)
        let validPlan = PosePlan(
            scene: .init(environment: .indoor, sceneType: .homeInterior),
            postureIssues: [.shoulderTilt],
            bodySupport: .standing,
            supports: [.init(type: .ground, position: .init(x: 0.50, y: 0.09), contactJoints: [.leftAnkle, .rightAnkle])],
            heldObjects: [],
            occlusions: [],
            lighting: .init(direction: .front, quality: .soft),
            movableJoints: [.leftShoulder, .rightShoulder],
            fixedJoints: [.leftHip, .rightHip, .root, .leftAnkle, .rightAnkle],
            noClearImprovement: false,
            proposals: [.init(jointTargets: [.init(joint: .leftShoulder, direction: .down, amplitude: 0.03)], summary: "微調肩線")]
        )
        let countingImage = RecordingImageEnhancingClient()
        let countingStructured = RecordingStructuredVisionClient { _, _ in validPlan }
        let facts: PoseGateFacts = {
            guard case .eligible(let f) = PoseInputGate.evaluate(orig.analyzed.analysis, intent: .posture) else {
                fatalError("Expected eligible facts")
            }
            return f
        }()
        do {
            _ = try await PosePipeline.execute(
                runID: UUID(),
                photoID: photo.id,
                intent: .posture,
                originalFilename: photo.originalFilename,
                originalDigest: EnhancementCoordinator.sha256Hex(for: orig.pngData),
                fingerprint: "fp",
                signature: "sig",
                masterEnabled: true,
                options: photo.options,
                originalUpright: orig.analyzed.image,
                originalAnalysis: orig.analyzed.analysis,
                gateFacts: facts,
                route: .direct,
                apiKey: "key",
                budget: tightBudget,
                structuredClient: countingStructured,
                imageClient: countingImage,
                bodyAnalyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis),
                candidateStore: coordinator.candidateStore,
                validateActive: {}
            )
            XCTFail("Expected AIError.budgetExceeded before edit call")
        } catch let error as AIError {
            XCTAssertEqual(error, .budgetExceeded)
        }
        let imgCalls = await countingImage.calls.count
        let structCalls = await countingStructured.calls.count
        XCTAssertEqual(structCalls, 1)
        XCTAssertEqual(imgCalls, 0, "超出預算時絕不可發送編輯網絡請求")
    }

    // MARK: - 6. Races (Cancel, Route/Settings/Delete, Expired runID), Save Failure, Adoption & Restart Cleanup

    func testCancellationRouteSettingsDeleteExpiredRunAndSaveFailureSafety() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait(makeTiltedShoulderOriginalSpec())
        let cand = try PosePipelineFixtures.renderSyntheticPortrait(makePostureCorrectedCandidateSpec())
        let validPlan = PosePlan(
            scene: .init(environment: .indoor, sceneType: .homeInterior),
            postureIssues: [.shoulderTilt],
            bodySupport: .standing,
            supports: [.init(type: .ground, position: .init(x: 0.50, y: 0.09), contactJoints: [.leftAnkle, .rightAnkle])],
            heldObjects: [],
            occlusions: [],
            lighting: .init(direction: .front, quality: .soft),
            movableJoints: [.leftShoulder, .rightShoulder, .neck, .nose],
            fixedJoints: [.leftHip, .rightHip, .root, .leftAnkle, .rightAnkle],
            noClearImprovement: false,
            proposals: [.init(jointTargets: [.init(joint: .leftShoulder, direction: .down, amplitude: 0.03)], summary: "水平調整雙肩。")]
        )

        let matchingAnalyzer = PosePipelineFixtures.makeMatchingAnalyzer(
            [
                (orig.analyzed.image.cgImage, orig.analyzed.analysis),
                (cand.analyzed.image.cgImage, cand.analyzed.analysis)
            ],
            fallback: orig.analyzed.analysis
        )

        // 1. 取消競態：於編輯中呼叫 cancel(photoID:) -> 拋 cancelled、無寫入、清暫存
        let photoCancel = try libraryStore.add(imageDataList: [orig.pngData])[0]
        let cancelGate = PoseTestStepGate()
        let cancelImageClient = RecordingImageEnhancingClient { _, _ in
            await cancelGate.waitIfArmed()
            return EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")
        }
        let structuredMock = RecordingStructuredVisionClient { _, call in
            if call.responseTypeName == "PosePlan" {
                return validPlan
            }
            return PosePipelineFixtures.makePassingJudge()
        }
        let cancelCoord = makeCoordinator(
            bodyAnalyzer: matchingAnalyzer,
            imageClient: cancelImageClient,
            structuredClient: structuredMock
        )
        let pfCancel = try await cancelCoord.preflightPose(photoID: photoCancel.id)
        let consentCancel = try PoseRunConsent(photoID: photoCancel.id, preflight: pfCancel, route: .direct)
        await cancelGate.arm()
        let cancelTask = Task {
            try await cancelCoord.runPose(photoID: photoCancel.id, consent: consentCancel)
        }
        await cancelGate.waitUntilEntered()
        cancelCoord.cancel(photoID: photoCancel.id)
        await cancelGate.release()
        do {
            _ = try await cancelTask.value
            XCTFail("Expected AIError.cancelled")
        } catch let error as AIError {
            XCTAssertEqual(error, .cancelled)
        }
        XCTAssertTrue(cancelCoord.candidateStore.storedRunIDs().isEmpty)
        XCTAssertNil(libraryStore.photos.first(where: { $0.id == photoCancel.id })?.processedFilename)

        // 2. 路線變更／設定變更／刪相競態（於 runPose 途中變更）
        let photoRoute = try libraryStore.add(imageDataList: [orig.pngData])[0]
        let routeGate = PoseTestStepGate()
        let routeImageClient = RecordingImageEnhancingClient { _, _ in
            await routeGate.waitIfArmed()
            return EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")
        }
        let routeCoord = makeCoordinator(
            bodyAnalyzer: matchingAnalyzer,
            imageClient: routeImageClient,
            structuredClient: structuredMock
        )
        let pfRoute = try await routeCoord.preflightPose(photoID: photoRoute.id)
        let consentRoute = try PoseRunConsent(photoID: photoRoute.id, preflight: pfRoute, route: .direct)
        await routeGate.arm()
        let routeTask = Task {
            try await routeCoord.runPose(photoID: photoRoute.id, consent: consentRoute)
        }
        await routeGate.waitUntilEntered()
        let customProxy = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        try routeStore.saveCustom(customProxy)
        await routeGate.release()
        do {
            _ = try await routeTask.value
            XCTFail("Expected AIError.consentRequired when route changed mid-flight")
        } catch let error as AIError {
            XCTAssertEqual(error, .consentRequired)
        }
        XCTAssertTrue(routeCoord.candidateStore.storedRunIDs().isEmpty)
        try routeStore.selectDirect()

        // 刪相 mid-flight
        let photoDelete = try libraryStore.add(imageDataList: [orig.pngData])[0]
        let deleteGate = PoseTestStepGate()
        let deleteImageClient = RecordingImageEnhancingClient { _, _ in
            await deleteGate.waitIfArmed()
            return EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")
        }
        let deleteCoord = makeCoordinator(
            bodyAnalyzer: matchingAnalyzer,
            imageClient: deleteImageClient,
            structuredClient: structuredMock
        )
        let pfDelete = try await deleteCoord.preflightPose(photoID: photoDelete.id)
        let consentDelete = try PoseRunConsent(photoID: photoDelete.id, preflight: pfDelete, route: .direct)
        await deleteGate.arm()
        let deleteTask = Task {
            try await deleteCoord.runPose(photoID: photoDelete.id, consent: consentDelete)
        }
        await deleteGate.waitUntilEntered()
        libraryStore.remove(id: photoDelete.id)
        await deleteGate.release()
        do {
            _ = try await deleteTask.value
            XCTFail("Expected AIError.settingsChanged when photo deleted mid-flight")
        } catch let error as AIError {
            XCTAssertEqual(error, .settingsChanged)
        }
        XCTAssertTrue(deleteCoord.candidateStore.storedRunIDs().isEmpty)

        // 3. 產生候選後：未選／被棄不進入 referencedFilenames / defaultProcessedFilename / thumbnail；過期 runID / 改設定後 adopt 必拒；保留原相與 adopt 流程
        let photoAdopt = try libraryStore.add(imageDataList: [orig.pngData])[0]
        let passImageClient = RecordingImageEnhancingClient { _, _ in
            EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")
        }
        let mainCoord = makeCoordinator(
            bodyAnalyzer: matchingAnalyzer,
            imageClient: passImageClient,
            structuredClient: structuredMock
        )
        let pfAdopt = try await mainCoord.preflightPose(photoID: photoAdopt.id)
        let consentAdopt = try PoseRunConsent(photoID: photoAdopt.id, preflight: pfAdopt, route: .direct)
        let candSet = try await mainCoord.runPose(photoID: photoAdopt.id, consent: consentAdopt)
        XCTAssertEqual(candSet.remainingCount, 1)
        let firstCandidateID = try XCTUnwrap(candSet.candidates.first?.id)

        // 未選用前：絕不在 processed/、referencedFilenames、defaultProcessedFilename 或 thumbnailCache 出現
        XCTAssertTrue(mainCoord.candidateStore.candidateExists(runID: candSet.runID, candidateID: firstCandidateID))
        XCTAssertTrue(libraryStore.referencedFilenames().processed.isEmpty)
        XCTAssertNil(libraryStore.photos.first(where: { $0.id == photoAdopt.id })?.defaultProcessedFilename(masterEnabled: true))
        XCTAssertNil(libraryStore.photos.first(where: { $0.id == photoAdopt.id })?.processedFilename)
        XCTAssertTrue(((try? FileManager.default.contentsOfDirectory(atPath: storage.processedDirectory.path)) ?? []).isEmpty)

        // 過期 runID（經 discard(runID:) 或 keepOriginal(runID:) 清除後）不可寫入
        mainCoord.keepOriginal(runID: candSet.runID)
        XCTAssertFalse(mainCoord.candidateStore.candidateExists(runID: candSet.runID, candidateID: firstCandidateID))
        do {
            _ = try await mainCoord.adopt(candidateID: firstCandidateID, photoID: photoAdopt.id)
            XCTFail("Expected PosePipelineError.candidateUnavailable for expired runID")
        } catch let error as PosePipelineError {
            XCTAssertEqual(error, .candidateUnavailable)
        }
        XCTAssertNil(libraryStore.photos.first(where: { $0.id == photoAdopt.id })?.processedFilename)

        // 再跑一次並於 runPose 後改意圖 -> adopt 必須拒絕並清除暫存
        let pfAdopt2 = try await mainCoord.preflightPose(photoID: photoAdopt.id)
        let consentAdopt2 = try PoseRunConsent(photoID: photoAdopt.id, preflight: pfAdopt2, route: .direct)
        let candSet2 = try await mainCoord.runPose(photoID: photoAdopt.id, consent: consentAdopt2)
        let candID2 = try XCTUnwrap(candSet2.candidates.first?.id)
        libraryStore.setPoseIntent(photo: photoAdopt.id, enabled: true, intent: .arrange)
        do {
            _ = try await mainCoord.adopt(candidateID: candID2, photoID: photoAdopt.id)
            XCTFail("Expected AIError.settingsChanged when intent changed before adopt")
        } catch let error as AIError {
            XCTAssertEqual(error, .settingsChanged)
        }
        XCTAssertTrue(mainCoord.candidateStore.storedRunIDs().isEmpty)
        libraryStore.setPoseIntent(photo: photoAdopt.id, enabled: true, intent: .posture)

        // 4. 模擬重啟：新建 EnhancementCoordinator 時立即清除磁碟遺留的 candidates/ 暫存
        _ = try mainCoord.candidateStore.saveCandidate(
            runID: UUID(),
            candidateID: UUID(),
            proposalIndex: 0,
            photoID: photoAdopt.id,
            intent: .posture,
            originalFilename: photoAdopt.originalFilename,
            originalDigest: EnhancementCoordinator.sha256Hex(for: orig.pngData),
            masterEnabled: true,
            options: .default,
            route: .direct,
            pngData: cand.pngData
        )
        XCTAssertFalse(mainCoord.candidateStore.storedRunIDs().isEmpty)
        let restartedCoord = makeCoordinator(
            bodyAnalyzer: matchingAnalyzer,
            imageClient: passImageClient,
            structuredClient: structuredMock
        )
        XCTAssertTrue(restartedCoord.candidateStore.storedRunIDs().isEmpty, "Coordinator init 必須清除啟動前遺留暫存")

        // 5. 正式 adopt：原子寫入、清暫存、原相無損且可即時比較
        let pfAdopt3 = try await restartedCoord.preflightPose(photoID: photoAdopt.id)
        let consentAdopt3 = try PoseRunConsent(photoID: photoAdopt.id, preflight: pfAdopt3, route: .direct)
        let candSet3 = try await restartedCoord.runPose(photoID: photoAdopt.id, consent: consentAdopt3)
        let candID3 = try XCTUnwrap(candSet3.candidates.first?.id)

        let adoptOutcome = try await restartedCoord.adopt(candidateID: candID3, photoID: photoAdopt.id)
        guard case .enhanced(let savedFilename, let savedFP) = adoptOutcome else {
            return XCTFail("Expected .enhanced after adopt, got \(adoptOutcome)")
        }

        XCTAssertTrue(restartedCoord.candidateStore.storedRunIDs().isEmpty, "adopt 成功後應清除暫存")
        let committed = try XCTUnwrap(libraryStore.photos.first(where: { $0.id == photoAdopt.id }))
        XCTAssertEqual(committed.processedFilename, savedFilename)
        XCTAssertEqual(committed.processedFingerprint, savedFP)
        XCTAssertEqual(committed.processedOrigin, .protectedPose(signature: ProtectedPoseSignature.make(intent: .posture)))
        XCTAssertEqual(committed.defaultProcessedFilename(masterEnabled: true), savedFilename)
        XCTAssertEqual(FrameCanvas.processedFilename(for: committed, masterEnabled: true), savedFilename)
        XCTAssertEqual(try storage.loadOriginalData(filename: committed.originalFilename), orig.pngData)
        XCTAssertTrue(storage.processedFileExists(filename: savedFilename))
        let thumbAfterAdopt = await EditorPreview.thumbnail(committed, showCurrentEdit: true, storage: storage)
        XCTAssertNotNil(thumbAfterAdopt)

        let syncBatch = try SyncPayloadBuilder.prepareBatch(from: libraryStore, photoIDs: [photoAdopt.id])
        XCTAssertEqual(syncBatch.payload.items.first?.variant, .processed)

        // 已採用後再次 preflightPose 必為 .cached 且零網絡請求
        let pfAfterAdopt = try await restartedCoord.preflightPose(photoID: photoAdopt.id)
        XCTAssertEqual(pfAfterAdopt, .cached(processedFilename: savedFilename, fingerprint: savedFP))
        XCTAssertEqual(pfAfterAdopt.maxRequests, 0)

        // 6. 儲存失敗（manifest 寫入失敗）時回報 librarySaveFailed，原相與既有版本完全無損
        let failDir = try TestFixtures.makeTemporaryDirectory(prefix: "PoseAdoptSaveFail")
        defer { try? FileManager.default.removeItem(at: failDir) }
        let failRealStorage = PhotoStorage(baseDirectory: failDir)
        let failStorage = PoseFailingManifestSaveStorage(wrapping: failRealStorage)
        let failLibrary = LibraryStore(storage: failStorage)
        let failPhoto = try failLibrary.add(imageDataList: [orig.pngData])[0]
        let oldFP = "old-existing-fp"
        let oldFile = try failRealStorage.saveProcessed(data: orig.pngData, photoID: failPhoto.id, fingerprint: oldFP, fileExtension: "png")
        try failLibrary.commitProtectedPoseResult(
            photoID: failPhoto.id,
            processedFilename: oldFile,
            fingerprint: oldFP,
            signature: ProtectedPoseSignature.make(intent: .arrange)
        )
        let failCoord = EnhancementCoordinator(
            libraryStore: failLibrary,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(bodyAnalyzer: matchingAnalyzer),
            client: passImageClient,
            structuredClient: structuredMock
        )
        let pfFail = try await failCoord.preflightPose(photoID: failPhoto.id)
        let consentFail = try PoseRunConsent(photoID: failPhoto.id, preflight: pfFail, route: .direct)
        let failSet = try await failCoord.runPose(photoID: failPhoto.id, consent: consentFail)
        let failCandID = try XCTUnwrap(failSet.candidates.first?.id)

        failStorage.shouldFailSave = true
        do {
            _ = try await failCoord.adopt(candidateID: failCandID, photoID: failPhoto.id)
            XCTFail("Expected AIError.librarySaveFailed")
        } catch let error as AIError {
            XCTAssertEqual(error, .librarySaveFailed)
        }
        let intactPhoto = try XCTUnwrap(failLibrary.photos.first(where: { $0.id == failPhoto.id }))
        XCTAssertEqual(intactPhoto.processedFilename, oldFile)
        XCTAssertEqual(try failRealStorage.loadOriginalData(filename: intactPhoto.originalFilename), orig.pngData)
        XCTAssertEqual(Set((try? FileManager.default.contentsOfDirectory(atPath: failRealStorage.processedDirectory.path)) ?? []), [oldFile])
    }

    // MARK: - 7. V4 Signature, Legacy V3 Non-Auto-Adoption & Sequential Batch

    func testV4SignatureRejectsLegacyV3AutoAdoptionWhilePreservingOldEditAndBatchProcessesSequentially() async throws {
        XCTAssertEqual(EnhancementCoordinator.pipelineVersion, 4)

        let orig = try PosePipelineFixtures.renderSyntheticPortrait(makeTiltedShoulderOriginalSpec())
        let cand = try PosePipelineFixtures.renderSyntheticPortrait(makePostureCorrectedCandidateSpec())
        let added = try libraryStore.add(imageDataList: [orig.pngData, orig.pngData])
        let v3Photo = added[0]
        let batchPhoto = added[1]

        // 舊 v3 簽名不應被新版預設自動採用或視作快取，但仍保留檔案供明確選「舊修圖」
        let v3Sig = ProtectedPoseSignature.make(styles: [.posture], pipelineVersion: 3)
        let v3File = try storage.saveProcessed(data: orig.pngData, photoID: v3Photo.id, fingerprint: "v3-fp", fileExtension: "png")
        try libraryStore.commitProtectedPoseResult(
            photoID: v3Photo.id,
            processedFilename: v3File,
            fingerprint: "v3-fp",
            signature: v3Sig
        )
        let updatedV3 = try XCTUnwrap(libraryStore.photos.first(where: { $0.id == v3Photo.id }))
        XCTAssertNil(updatedV3.defaultProcessedFilename(masterEnabled: true), "舊 v3 簽名不可再自動採用")
        XCTAssertEqual(updatedV3.processedFilename, v3File, "舊修圖檔案仍保留供明確選用")

        // 新簽名依 activePoseIntent 比對且不同意圖不可混用
        let v4PostureSig = ProtectedPoseSignature.make(intent: .posture)
        let v4ArrangeSig = ProtectedPoseSignature.make(intent: .arrange)
        XCTAssertNotEqual(v4PostureSig, v4ArrangeSig)
        XCTAssertTrue(v4PostureSig.contains("pipeline=v4"))
        XCTAssertNotEqual(
            v4PostureSig,
            ProtectedPoseSignature.make(intent: .posture, plannerModel: "other-planner")
        )
        XCTAssertNotEqual(
            v4PostureSig,
            ProtectedPoseSignature.make(intent: .posture, judgeSchemaVersion: 99)
        )

        let validPlan = PosePlan(
            scene: .init(environment: .indoor, sceneType: .homeInterior),
            postureIssues: [.shoulderTilt],
            bodySupport: .standing,
            supports: [.init(type: .ground, position: .init(x: 0.50, y: 0.09), contactJoints: [.leftAnkle, .rightAnkle])],
            heldObjects: [],
            occlusions: [],
            lighting: .init(direction: .front, quality: .soft),
            movableJoints: [.leftShoulder, .rightShoulder, .neck, .nose],
            fixedJoints: [.leftHip, .rightHip, .root, .leftAnkle, .rightAnkle],
            noClearImprovement: false,
            proposals: [.init(jointTargets: [.init(joint: .leftShoulder, direction: .down, amplitude: 0.03)], summary: "微調肩線")]
        )

        let batchAnalyzer = PosePipelineFixtures.makeMatchingAnalyzer(
            [
                (orig.analyzed.image.cgImage, orig.analyzed.analysis),
                (cand.analyzed.image.cgImage, cand.analyzed.analysis)
            ],
            fallback: orig.analyzed.analysis
        )
        let batchStorage = CountingOriginalStorage(wrapping: storage)
        let batchLibrary = LibraryStore(storage: batchStorage)

        let coord = EnhancementCoordinator(
            libraryStore: batchLibrary,
            apiKeyStore: keyStore,
            routeStore: routeStore,
            planner: EnhancementPlanner(bodyAnalyzer: batchAnalyzer),
            client: RecordingImageEnhancingClient { _, _ in
                EnhancedImageResult(imageData: cand.pngData, mimeType: "image/png")
            },
            structuredClient: RecordingStructuredVisionClient { _, call in
                if call.responseTypeName == "PosePlan" {
                    return validPlan
                }
                return PosePipelineFixtures.makePassingJudge()
            }
        )

        let preflights = try await coord.preflightPoseBatch(photoIDs: [v3Photo.id, batchPhoto.id])
        XCTAssertEqual(preflights.count, 2)
        // 兩張都需要請求（v3 不可被當作新版快取），合計 3 + 3 = 6
        let batchConsent = try PoseRunConsent(preflightResults: preflights, route: .direct)
        XCTAssertEqual(batchConsent.totalMax, 6)

        batchStorage.resetCounts()
        let batchResults = try await coord.runPoseBatch(consent: batchConsent)
        XCTAssertEqual(batchResults.count, 2)
        XCTAssertEqual(batchResults[v3Photo.id]?.remainingCount, 1)
        XCTAssertEqual(batchResults[batchPhoto.id]?.remainingCount, 1)
        // 逐張載入（每次只讀當前相片原圖一次，不一次載入整批）
        XCTAssertEqual(batchStorage.loadedOriginalFilenames, [v3Photo.originalFilename, batchPhoto.originalFilename])
    }

    // MARK: - 8. Simplified Schema Redesign Flow & Local Bad-Plan Rejection via URLProtocol

    /// 以 MockURLProtocol（合成人像、假 Key 與 example.invalid 自訂代理）驗證真實 PosePipeline → GeminiStructuredClient / GeminiImageClient 流程（僅 mock 測試，不代表真實服務驗證）。
    func testSimplifiedSchemaRedesignProducesTwoIndependentCandidatesAndRejectsBadPlanLocally() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait()
        let cand1 = try PosePipelineFixtures.renderSyntheticPortrait(makeRedesignCandidateSpec(armRaise: 0.06))
        let cand2 = try PosePipelineFixtures.renderSyntheticPortrait(makeRedesignCandidateSpec(armRaise: 0.14))
        let expectedOrigUpload = try OrientedImageCodec.encodeUprightUploadImage(orig.analyzed.image).data
        let expectedOrigBase64 = expectedOrigUpload.base64EncodedString()

        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let customRoute = GeminiRoute.custom(customBase)
        try routeStore.saveCustom(customBase)
        try keyStore.saveAPIKey("AIza-MOCK-PIPELINE-KEY")

        let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]
        libraryStore.setPoseIntent(photo: photo.id, enabled: true, intent: .redesign)

        let redesignPlanDict = PosePipelineFixtures.makePlanDictionary(
            postureIssues: ["none"],
            proposals: [
                [
                    "joint_targets": [
                        ["joint": "left_wrist", "direction": "up_right", "amplitude": 0.10]
                    ],
                    "composition_change": "none",
                    "summary": "方案甲：微抬左手腕。"
                ],
                [
                    "joint_targets": [
                        ["joint": "left_wrist", "direction": "up_right", "amplitude": 0.15],
                        ["joint": "right_wrist", "direction": "outward", "amplitude": 0.08]
                    ],
                    "composition_change": "rule_of_thirds",
                    "summary": "方案乙：明顯抬臂與三分法構圖。"
                ]
            ]
        )
        let planEnvelope = try PosePipelineFixtures.makeStructuredEnvelopeData(payloadObject: redesignPlanDict)
        let editEnvelope1 = try PosePipelineFixtures.makeImageEnvelopeData(imageData: cand1.pngData, mimeType: "image/png")
        let editEnvelope2 = try PosePipelineFixtures.makeImageEnvelopeData(imageData: cand2.pngData, mimeType: "image/png")
        let judgeEnvelope1 = try PosePipelineFixtures.makeStructuredEnvelopeData(
            payloadObject: PosePipelineFixtures.makeJudgeDictionary(confidence: 0.82)
        )
        let judgeEnvelope2 = try PosePipelineFixtures.makeStructuredEnvelopeData(
            payloadObject: PosePipelineFixtures.makeJudgeDictionary(confidence: 0.95)
        )

        MockURLProtocol.setHandler { request, bodyData in
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(bodyData)) as? [String: Any])
            let responseFormat = try XCTUnwrap(body["response_format"] as? [String: Any])
            let formatType = responseFormat["type"] as? String
            let promptText = ((body["input"] as? [[String: Any]])?.first?["text"] as? String) ?? ""

            if formatType == "image" {
                let env = promptText.contains("方案乙") ? editEnvelope2 : editEnvelope1
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, env)
            }

            let required = (responseFormat["schema"] as? [String: Any])?["required"] as? [String] ?? []
            if required.contains("proposals") {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, planEnvelope)
            }

            let judgeEnv = promptText.contains("方案乙") ? judgeEnvelope2 : judgeEnvelope1
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, judgeEnv)
        }

        let coordinator = makeCoordinator(
            bodyAnalyzer: PosePipelineFixtures.makeMatchingAnalyzer(
                [
                    (orig.analyzed.image.cgImage, orig.analyzed.analysis),
                    (cand1.analyzed.image.cgImage, cand1.analyzed.analysis),
                    (cand2.analyzed.image.cgImage, cand2.analyzed.analysis)
                ],
                fallback: orig.analyzed.analysis
            )
        )

        let pf = try await coordinator.preflightPose(photoID: photo.id)
        let consent = try PoseRunConsent(photoID: photo.id, preflight: pf, route: customRoute)
        let candidateSet = try await coordinator.runPose(photoID: photo.id, consent: consent)

        XCTAssertEqual(candidateSet.remainingCount, 2)
        XCTAssertEqual(candidateSet.candidates.count, 2)
        XCTAssertNil(candidateSet.selectedCandidateID)
        XCTAssertEqual(candidateSet.recommendedCandidateID, candidateSet.candidates.first?.id)
        XCTAssertTrue(candidateSet.candidates[0].isRecommended)
        XCTAssertFalse(candidateSet.candidates[1].isRecommended)
        XCTAssertEqual(Set(candidateSet.candidates.map(\.proposalIndex)), [0, 1])
        XCTAssertGreaterThanOrEqual(candidateSet.candidates[0].rankingScore, candidateSet.candidates[1].rankingScore)

        let requests = recordedHTTPRequests()
        XCTAssertEqual(requests.count, 5, "redesign 必須為 1 規劃 + 2 平行編輯 + 2 驗收 = 5 次請求")

        var editRequestsFromOriginalCount = 0
        var plannerSchemaValidated = false
        for recorded in requests {
            XCTAssertEqual(recorded.request.url?.absoluteString, "https://proxy.example.invalid/v1beta/interactions")
            XCTAssertEqual(recorded.request.value(forHTTPHeaderField: "Api-Revision"), "2026-05-20")
            let body = try decodeJSONBody(from: recorded)
            let responseFormat = try XCTUnwrap(body["response_format"] as? [String: Any])
            let input = try XCTUnwrap(body["input"] as? [[String: Any]])
            let imageItems = input.filter { ($0["type"] as? String) == "image" }

            if (responseFormat["type"] as? String) == "image" {
                XCTAssertEqual(imageItems.count, 1)
                XCTAssertEqual(imageItems.first?["data"] as? String, expectedOrigBase64, "兩個獨立候選編輯請求都必須從原相出發")
                editRequestsFromOriginalCount += 1
            } else if let schema = responseFormat["schema"] as? [String: Any],
                      let required = schema["required"] as? [String],
                      required.contains("proposals") {
                let schemaData = try JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys])
                let schemaString = String(decoding: schemaData, as: UTF8.self)
                XCTAssertFalse(schemaString.contains("maxLength"))
                for joint in PlanJoint.allCases {
                    XCTAssertFalse(schemaString.contains(joint.rawValue))
                }
                plannerSchemaValidated = true
            }
        }
        XCTAssertTrue(plannerSchemaValidated)
        XCTAssertEqual(editRequestsFromOriginalCount, 2)
        coordinator.discard(runID: candidateSet.runID)
        XCTAssertTrue(coordinator.candidateStore.storedRunIDs().isEmpty)

        // 第二階段：喂一份同時含未知關節、超長 summary（>120 字）與 17 個 joint_targets 的規劃回覆 -> 本機拒絕為 structuredResponseInvalid，僅 1 次請求、零編輯
        MockURLProtocol.reset()
        let badPhoto = try libraryStore.add(imageDataList: [orig.pngData])[0]
        libraryStore.setPoseIntent(photo: badPhoto.id, enabled: true, intent: .redesign)

        let overLongSummary = String(repeating: "長", count: 121)
        var seventeenInvalidTargets: [[String: Any]] = [
            ["joint": "unknown_wing", "direction": "up_right", "amplitude": 0.10]
        ]
        for idx in 1..<17 {
            seventeenInvalidTargets.append([
                "joint": idx.isMultiple(of: 2) ? "left_wrist" : "right_wrist",
                "direction": "up",
                "amplitude": 0.05
            ])
        }
        let badPlanDictA = PosePipelineFixtures.makePlanDictionary(
            postureIssues: ["none"],
            proposals: [
                [
                    "joint_targets": seventeenInvalidTargets,
                    "composition_change": "none",
                    "summary": overLongSummary
                ],
                [
                    "joint_targets": [["joint": "right_elbow", "direction": "outward", "amplitude": 0.08]],
                    "composition_change": "shift_left",
                    "summary": "正常第二方案"
                ]
            ]
        )
        let badPlanEnvA = try PosePipelineFixtures.makeStructuredEnvelopeData(payloadObject: badPlanDictA)
        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, badPlanEnvA)
        }

        let pfBadA = try await coordinator.preflightPose(photoID: badPhoto.id)
        let consentBadA = try PoseRunConsent(photoID: badPhoto.id, preflight: pfBadA, route: customRoute)
        do {
            _ = try await coordinator.runPose(photoID: badPhoto.id, consent: consentBadA)
            XCTFail("含未知關節、超長 summary 與 17 個 joint_targets 必須於本機被拒絕")
        } catch let error as AIError {
            XCTAssertEqual(error, .structuredResponseInvalid)
        }

        let badRequestsA = recordedHTTPRequests()
        XCTAssertEqual(badRequestsA.count, 1, "只可發出 1 次規劃請求，絕不可發出任何編輯或驗收請求")
        let badBodyA = try decodeJSONBody(from: badRequestsA[0])
        XCTAssertEqual((badBodyA["response_format"] as? [String: Any])?["type"] as? String, "text")
        XCTAssertTrue(coordinator.candidateStore.storedRunIDs().isEmpty)

        // 另確認：即使關節字串全合法，只要含超長 summary 與 17 個 joint_targets 仍由 PosePlanSchema.validate 在本機轉為 structuredResponseInvalid，請求數仍為 1
        MockURLProtocol.reset()
        let badPhotoB = try libraryStore.add(imageDataList: [orig.pngData])[0]
        libraryStore.setPoseIntent(photo: badPhotoB.id, enabled: true, intent: .redesign)

        let seventeenValidNameTargets: [[String: Any]] = (0..<17).map { idx in
            [
                "joint": idx.isMultiple(of: 2) ? "left_wrist" : "right_wrist",
                "direction": "up",
                "amplitude": 0.05
            ]
        }
        let badPlanDictB = PosePipelineFixtures.makePlanDictionary(
            postureIssues: ["none"],
            proposals: [
                [
                    "joint_targets": seventeenValidNameTargets,
                    "composition_change": "none",
                    "summary": overLongSummary
                ],
                [
                    "joint_targets": [["joint": "right_elbow", "direction": "outward", "amplitude": 0.08]],
                    "composition_change": "shift_left",
                    "summary": "正常第二方案"
                ]
            ]
        )
        let badPlanEnvB = try PosePipelineFixtures.makeStructuredEnvelopeData(payloadObject: badPlanDictB)
        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, badPlanEnvB)
        }

        let pfBadB = try await coordinator.preflightPose(photoID: badPhotoB.id)
        let consentBadB = try PoseRunConsent(photoID: badPhotoB.id, preflight: pfBadB, route: customRoute)
        do {
            _ = try await coordinator.runPose(photoID: badPhotoB.id, consent: consentBadB)
            XCTFail("含 17 個 joint_targets 與超長 summary 必須由 PosePlanSchema.validate 拒絕為 structuredResponseInvalid")
        } catch let error as AIError {
            XCTAssertEqual(error, .structuredResponseInvalid)
        }

        let badRequestsB = recordedHTTPRequests()
        XCTAssertEqual(badRequestsB.count, 1)
        let badBodyB = try decodeJSONBody(from: badRequestsB[0])
        XCTAssertEqual((badBodyB["response_format"] as? [String: Any])?["type"] as? String, "text")
        XCTAssertTrue(coordinator.candidateStore.storedRunIDs().isEmpty)
    }

    // MARK: - 9. HTTP 400 Stage Attribution, Out-of-Order Parallel Failures & Mock Fixtures

    /// 僅使用合成 mock fixture，不代表 Google 或代理真實會如此回覆。
    func testPlannerHTTP400SurfacesPlanningStageOnceWithoutEdit() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait(makeTiltedShoulderOriginalSpec())
        let mockPlanner400 = Data(#"{"error":{"code":400,"status":"INVALID_ARGUMENT","message":"Invalid response_format.schema constraint for image property","details":[{"@type":"type.googleapis.com/google.rpc.BadRequest","fieldViolations":[{"field":"response_format.schema.properties.proposals","description":"too many states"}]}]}}"#.utf8)

        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let routes: [(GeminiRoute, String)] = [
            (.direct, "https://generativelanguage.googleapis.com/v1beta/interactions"),
            (.custom(customBase), "https://proxy.example.invalid/v1beta/interactions")
        ]

        for (route, expectedURL) in routes {
            // 1. 經真實 PosePipeline → GeminiStructuredClient → MockURLProtocol 驗證拋出之 PosePipelineStageError
            MockURLProtocol.reset()
            switch route {
            case .direct: try routeStore.selectDirect()
            case .custom(let base): try routeStore.saveCustom(base)
            }

            let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]
            MockURLProtocol.setHandler { request, _ in
                (HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!, mockPlanner400)
            }

            let gateFacts: PoseGateFacts = {
                guard case .eligible(let facts) = PoseInputGate.evaluate(orig.analyzed.analysis, intent: .posture) else {
                    fatalError("Expected eligible facts")
                }
                return facts
            }()
            let directStore = PoseCandidateStore(baseDirectory: tempDir)
            let directBudget = PoseRequestBudget(totalMax: 3, perPhotoMax: 3)

            do {
                _ = try await PosePipeline.execute(
                    runID: UUID(),
                    photoID: photo.id,
                    intent: .posture,
                    originalFilename: photo.originalFilename,
                    originalDigest: EnhancementCoordinator.sha256Hex(for: orig.pngData),
                    fingerprint: "fp-planner-400",
                    signature: ProtectedPoseSignature.make(intent: .posture),
                    masterEnabled: true,
                    options: photo.options,
                    originalUpright: orig.analyzed.image,
                    originalAnalysis: orig.analyzed.analysis,
                    gateFacts: gateFacts,
                    route: route,
                    apiKey: "AIza-MOCK-PLANNER-400",
                    budget: directBudget,
                    structuredClient: structuredClient,
                    imageClient: imageClient,
                    bodyAnalyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis),
                    candidateStore: directStore,
                    validateActive: {}
                )
                XCTFail("Expected PosePipelineStageError on planner HTTP 400")
            } catch let stageError as PosePipelineStageError {
                XCTAssertEqual(stageError.stage, .planning)
                XCTAssertEqual(stageError.aiError, .rejected(status: 400, category: .invalidRequest))
                XCTAssertEqual(stageError.rejectionDetail, .schemaRejected)
                XCTAssertTrue((stageError.errorDescription ?? "").contains("分析原相"))
                XCTAssertTrue((stageError.errorDescription ?? "").contains("HTTP 400"))
                XCTAssertTrue((stageError.errorDescription ?? "").contains("GEM-REQUEST"))
            }

            let directReqs = recordedHTTPRequests()
            XCTAssertEqual(directReqs.count, 1, "總請求數必須為 1，絕無編輯請求")
            XCTAssertEqual(directReqs[0].request.url?.absoluteString, expectedURL)
            let directBody = try decodeJSONBody(from: directReqs[0])
            XCTAssertEqual((directBody["response_format"] as? [String: Any])?["type"] as? String, "text")
            XCTAssertEqual(directBody["store"] as? Bool, false)
            XCTAssertTrue(directStore.storedRunIDs().isEmpty)

            // 2. 經 EnhancementCoordinator → PosePipeline → GeminiStructuredClient → MockURLProtocol 驗證 lastFailure 與無編輯請求
            MockURLProtocol.reset()
            MockURLProtocol.setHandler { request, _ in
                (HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!, mockPlanner400)
            }

            let coordinator = makeCoordinator(bodyAnalyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis))
            let pf = try await coordinator.preflightPose(photoID: photo.id)
            let consent = try PoseRunConsent(photoID: photo.id, preflight: pf, route: route)

            do {
                _ = try await coordinator.runPose(photoID: photo.id, consent: consent)
                XCTFail("Expected HTTP 400 from coordinator.runPose")
            } catch let error as AIError {
                XCTAssertEqual(error, .rejected(status: 400, category: .invalidRequest))
            }

            let coordReqs = recordedHTTPRequests()
            XCTAssertEqual(coordReqs.count, 1, "總請求數必須為 1，絕無編輯或重試請求")
            XCTAssertEqual(coordReqs[0].request.url?.absoluteString, expectedURL)
            XCTAssertTrue(coordinator.candidateStore.storedRunIDs().isEmpty)

            let failure = try XCTUnwrap(coordinator.lastFailure(for: photo.id))
            XCTAssertEqual(failure.stage, .planning)
            XCTAssertEqual(failure.stepIndex, 1)
            XCTAssertEqual(failure.rejectionDetail, .schemaRejected)
            XCTAssertEqual(failure.error, .rejected(status: 400, category: .invalidRequest))
            XCTAssertTrue(failure.message.contains("分析原相"))
            XCTAssertTrue(failure.message.contains("HTTP 400"))
            XCTAssertTrue(failure.message.contains("GEM-REQUEST"))
            XCTAssertTrue(failure.message.contains(GeminiRequestRejectionDetail.schemaRejected.localizedReason))
        }
    }

    /// 僅使用合成 mock fixture，不代表 Google 或代理真實會如此回覆。
    func testEditHTTP400SurfacesEditingStage() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait(makeTiltedShoulderOriginalSpec())
        let planEnv = try PosePipelineFixtures.makeStructuredEnvelopeData(payloadObject: PosePipelineFixtures.makePlanDictionary())
        let mockField400 = Data(#"{"error":{"code":"invalid_request_error","message":"Unsupported field value","details":[{"@type":"type.googleapis.com/google.rpc.BadRequest","fieldViolations":[{"field":"response_format.mime_type","description":"mock-param-value"}]}]}}"#.utf8)

        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let routes: [(GeminiRoute, String)] = [
            (.direct, "https://generativelanguage.googleapis.com/v1beta/interactions"),
            (.custom(customBase), "https://proxy.example.invalid/v1beta/interactions")
        ]

        for (route, expectedURL) in routes {
            MockURLProtocol.reset()
            switch route {
            case .direct: try routeStore.selectDirect()
            case .custom(let base): try routeStore.saveCustom(base)
            }

            let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]
            MockURLProtocol.setHandler { request, bodyData in
                let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(bodyData)) as? [String: Any])
                let responseFormat = try XCTUnwrap(body["response_format"] as? [String: Any])
                if (responseFormat["type"] as? String) == "image" {
                    return (HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!, mockField400)
                }
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, planEnv)
            }

            let coordinator = makeCoordinator(bodyAnalyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis))
            let pf = try await coordinator.preflightPose(photoID: photo.id)
            let consent = try PoseRunConsent(photoID: photo.id, preflight: pf, route: route)

            do {
                _ = try await coordinator.runPose(photoID: photo.id, consent: consent)
                XCTFail("Expected HTTP 400 editing failure")
            } catch let error as AIError {
                XCTAssertEqual(error, .rejected(status: 400, category: .invalidRequest))
            }

            let recorded = recordedHTTPRequests()
            XCTAssertEqual(recorded.count, 2, "應為 1 規劃 + 1 編輯，不可自動重試或進入驗收")
            XCTAssertTrue(recorded.allSatisfy { $0.request.url?.absoluteString == expectedURL })
            XCTAssertTrue(coordinator.candidateStore.storedRunIDs().isEmpty)

            let failure = try XCTUnwrap(coordinator.lastFailure(for: photo.id))
            XCTAssertEqual(failure.stage, .editing)
            XCTAssertEqual(failure.stepIndex, 2)
            XCTAssertEqual(failure.rejectionDetail, .fieldNotAccepted)
            XCTAssertEqual(failure.error, .rejected(status: 400, category: .invalidRequest))
            XCTAssertTrue(failure.message.contains("生成候選"))
            XCTAssertTrue(failure.message.contains("HTTP 400"))
            XCTAssertTrue(failure.message.contains("GEM-REQUEST"))
            XCTAssertFalse(failure.message.contains("mock-param-value"))
        }
    }

    /// 僅使用合成 mock fixture，不代表 Google 或代理真實會如此回覆。
    func testJudgeHTTP400SurfacesJudgingStage() async throws {
        let pair = try PosePipelineFixtures.renderPostureImprovementPair(width: 480, height: 640)
        let orig = pair.original
        let cand = pair.candidate
        let planEnv = try PosePipelineFixtures.makeStructuredEnvelopeData(payloadObject: PosePipelineFixtures.makePlanDictionary())
        let editEnv = try PosePipelineFixtures.makeImageEnvelopeData(imageData: cand.pngData, mimeType: "image/png")
        let mockJudge400 = Data(#"{"error":{"code":400,"status":"INVALID_ARGUMENT","message":"Mock unlocated parameter error"}}"#.utf8)

        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let routes: [(GeminiRoute, String)] = [
            (.direct, "https://generativelanguage.googleapis.com/v1beta/interactions"),
            (.custom(customBase), "https://proxy.example.invalid/v1beta/interactions")
        ]

        for (route, expectedURL) in routes {
            MockURLProtocol.reset()
            switch route {
            case .direct: try routeStore.selectDirect()
            case .custom(let base): try routeStore.saveCustom(base)
            }

            let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]
            MockURLProtocol.setHandler { request, bodyData in
                let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(bodyData)) as? [String: Any])
                let responseFormat = try XCTUnwrap(body["response_format"] as? [String: Any])
                if (responseFormat["type"] as? String) == "image" {
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, editEnv)
                }
                let required = (responseFormat["schema"] as? [String: Any])?["required"] as? [String] ?? []
                if required.contains("proposals") {
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, planEnv)
                }
                return (HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!, mockJudge400)
            }

            let coordinator = makeCoordinator(
                bodyAnalyzer: PosePipelineFixtures.makeMatchingAnalyzer(
                    [(orig.analyzed.image.cgImage, orig.analyzed.analysis), (cand.analyzed.image.cgImage, cand.analyzed.analysis)],
                    fallback: orig.analyzed.analysis
                )
            )
            let pf = try await coordinator.preflightPose(photoID: photo.id)
            let consent = try PoseRunConsent(photoID: photo.id, preflight: pf, route: route)

            do {
                _ = try await coordinator.runPose(photoID: photo.id, consent: consent)
                XCTFail("Expected HTTP 400 judging failure")
            } catch let error as AIError {
                XCTAssertEqual(error, .rejected(status: 400, category: .invalidRequest))
            }

            let recorded = recordedHTTPRequests()
            XCTAssertEqual(recorded.count, 3, "應為 1 規劃 + 1 編輯 + 1 驗收")
            XCTAssertTrue(recorded.allSatisfy { $0.request.url?.absoluteString == expectedURL })
            XCTAssertTrue(coordinator.candidateStore.storedRunIDs().isEmpty)

            let failure = try XCTUnwrap(coordinator.lastFailure(for: photo.id))
            XCTAssertEqual(failure.stage, .judging)
            XCTAssertEqual(failure.stepIndex, 3)
            XCTAssertEqual(failure.rejectionDetail, .unlocated)
            XCTAssertEqual(failure.error, .rejected(status: 400, category: .invalidRequest))
            XCTAssertTrue(failure.message.contains("檢查結果"))
            XCTAssertTrue(failure.message.contains("HTTP 400"))
            XCTAssertTrue(failure.message.contains("GEM-REQUEST"))
        }
    }

    /// 僅使用合成 mock fixture，不代表 Google 或代理真實會如此回覆。
    func testRedesignOutOfOrderParallelFailureReportsActualFailingStage() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait()
        let cand1 = try PosePipelineFixtures.renderSyntheticPortrait(makeRedesignCandidateSpec(armRaise: 0.10))
        let redesignPlanDict = PosePipelineFixtures.makePlanDictionary(
            postureIssues: ["none"],
            proposals: [
                [
                    "joint_targets": [["joint": "left_wrist", "direction": "up_right", "amplitude": 0.10]],
                    "composition_change": "none",
                    "summary": "候選零延遲編輯"
                ],
                [
                    "joint_targets": [
                        ["joint": "left_wrist", "direction": "up_right", "amplitude": 0.15],
                        ["joint": "right_wrist", "direction": "outward", "amplitude": 0.08]
                    ],
                    "composition_change": "rule_of_thirds",
                    "summary": "候選一先入驗收"
                ]
            ]
        )
        let planEnv = try PosePipelineFixtures.makeStructuredEnvelopeData(payloadObject: redesignPlanDict)
        let editEnv1 = try PosePipelineFixtures.makeImageEnvelopeData(imageData: cand1.pngData, mimeType: "image/png")
        let judgeEnv1 = try PosePipelineFixtures.makeStructuredEnvelopeData(payloadObject: PosePipelineFixtures.makeJudgeDictionary())
        let mockEdit400 = Data(#"{"error":{"code":400,"status":"INVALID_ARGUMENT","message":"Mock field error","details":[{"@type":"type.googleapis.com/google.rpc.BadRequest","fieldViolations":[{"field":"store","description":"mock-store-error"}]}]}}"#.utf8)

        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let routes: [GeminiRoute] = [.direct, .custom(customBase)]

        for route in routes {
            MockURLProtocol.reset()
            switch route {
            case .direct: try routeStore.selectDirect()
            case .custom(let base): try routeStore.saveCustom(base)
            }

            let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]
            libraryStore.setPoseIntent(photo: photo.id, enabled: true, intent: .redesign)

            let tracker = OutOfOrderParallelTracker()
            MockURLProtocol.setHandler(asyncDelivery: true) { request, bodyData in
                let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(bodyData)) as? [String: Any])
                let responseFormat = try XCTUnwrap(body["response_format"] as? [String: Any])
                let promptText = ((body["input"] as? [[String: Any]])?.first?["text"] as? String) ?? ""

                if (responseFormat["type"] as? String) == "image" {
                    if promptText.contains("候選零延遲編輯") {
                        tracker.waitUntilCandidateOneEntersJudge(timeoutSeconds: 3.0)
                        return (HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!, mockEdit400)
                    }
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, editEnv1)
                }

                let required = (responseFormat["schema"] as? [String: Any])?["required"] as? [String] ?? []
                if required.contains("proposals") {
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, planEnv)
                }

                tracker.markCandidateOneEnteredJudge()
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, judgeEnv1)
            }

            let coordinator = makeCoordinator(
                bodyAnalyzer: PosePipelineFixtures.makeMatchingAnalyzer(
                    [(orig.analyzed.image.cgImage, orig.analyzed.analysis), (cand1.analyzed.image.cgImage, cand1.analyzed.analysis)],
                    fallback: orig.analyzed.analysis
                )
            )

            let pf = try await coordinator.preflightPose(photoID: photo.id)
            let consent = try PoseRunConsent(photoID: photo.id, preflight: pf, route: route)

            do {
                _ = try await coordinator.runPose(photoID: photo.id, consent: consent)
                XCTFail("Expected HTTP 400 from candidate 0 delayed edit")
            } catch let error as AIError {
                XCTAssertEqual(error, .rejected(status: 400, category: .invalidRequest))
            }

            XCTAssertTrue(tracker.didEnterJudge, "候選 1 必須已進入驗收才釋放候選 0 嘅 400 回應")
            XCTAssertTrue(coordinator.candidateStore.storedRunIDs().isEmpty)

            let failure = try XCTUnwrap(coordinator.lastFailure(for: photo.id))
            XCTAssertEqual(failure.stage, .editing)
            XCTAssertEqual(failure.stepIndex, 2, "候選 1 已進入驗收，但實際失敗為候選 0 編輯，必須報 stepIndex = 2")
            XCTAssertEqual(failure.rejectionDetail, .fieldNotAccepted)
            XCTAssertTrue(failure.message.contains("生成候選"))
            XCTAssertFalse(failure.message.contains("檢查結果"))
            XCTAssertTrue(failure.message.contains("HTTP 400"))
            XCTAssertTrue(failure.message.contains("GEM-REQUEST"))
        }
    }

    /// 僅使用合成 mock fixture，不代表 Google 或代理真實會如此回覆。
    func testRequestFailureLeaksNoSensitiveContent() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait(makeTiltedShoulderOriginalSpec())
        let sentinelKey = "AIza-SENTINEL-LEAK-KEY-98765"
        let sentinelHost = "secret-proxy.example.invalid"
        let sentinelPrompt = "sentinel-prompt-snippet-xyz"
        let sentinelParamValue = "sentinel_param_val_42"
        let sentinelBase64 = Data("sentinel-photo-bytes-payload".utf8).base64EncodedString()

        let mockErrorPayload = """
        {
          "error": {
            "code": 400,
            "status": "INVALID_ARGUMENT",
            "message": "Schema complexity error at https://\(sentinelHost)/v1beta?key=\(sentinelKey) prompt=\(sentinelPrompt) param=\(sentinelParamValue) img=\(sentinelBase64)",
            "details": [
              {
                "@type": "type.googleapis.com/google.rpc.BadRequest",
                "fieldViolations": [
                  {
                    "field": "response_format.schema.\(sentinelParamValue)",
                    "description": "key=\(sentinelKey) host=\(sentinelHost) prompt=\(sentinelPrompt) base64=\(sentinelBase64)"
                  }
                ]
              }
            ]
          }
        }
        """

        let sentinels = [sentinelKey, sentinelHost, sentinelPrompt, sentinelParamValue, sentinelBase64, "https://"]
        let customBase = try GeminiEndpoint.normalizeCustomBase("https://\(sentinelHost)")
        let routes: [GeminiRoute] = [.direct, .custom(customBase)]

        let gateFacts: PoseGateFacts = {
            guard case .eligible(let facts) = PoseInputGate.evaluate(orig.analyzed.analysis, intent: .posture) else {
                fatalError("Expected eligible facts")
            }
            return facts
        }()

        for route in routes {
            MockURLProtocol.reset()
            switch route {
            case .direct: try routeStore.selectDirect()
            case .custom(let base): try routeStore.saveCustom(base)
            }
            try keyStore.saveAPIKey(sentinelKey)

            let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]
            MockURLProtocol.setHandler { request, _ in
                (HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!, Data(mockErrorPayload.utf8))
            }

            // 1. 直接由 PosePipeline.execute 驗證 stageError.errorDescription / recoverySuggestion 不外泄
            do {
                _ = try await PosePipeline.execute(
                    runID: UUID(),
                    photoID: photo.id,
                    intent: .posture,
                    originalFilename: photo.originalFilename,
                    originalDigest: EnhancementCoordinator.sha256Hex(for: orig.pngData),
                    fingerprint: "fp-leak",
                    signature: ProtectedPoseSignature.make(intent: .posture),
                    masterEnabled: true,
                    options: photo.options,
                    originalUpright: orig.analyzed.image,
                    originalAnalysis: orig.analyzed.analysis,
                    gateFacts: gateFacts,
                    route: route,
                    apiKey: sentinelKey,
                    budget: PoseRequestBudget(totalMax: 3, perPhotoMax: 3),
                    structuredClient: structuredClient,
                    imageClient: imageClient,
                    bodyAnalyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis),
                    candidateStore: PoseCandidateStore(baseDirectory: tempDir),
                    validateActive: {}
                )
                XCTFail("Expected PosePipelineStageError")
            } catch let stageError as PosePipelineStageError {
                for text in [stageError.errorDescription ?? "", stageError.recoverySuggestion ?? ""] {
                    for sentinel in sentinels {
                        XCTAssertFalse(text.contains(sentinel), "StageError leaked \(sentinel): \(text)")
                    }
                }
            }

            // 2. 經 EnhancementCoordinator.runPose 驗證 AIError 及 lastFailure.message 不外泄
            MockURLProtocol.reset()
            MockURLProtocol.setHandler { request, _ in
                (HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!, Data(mockErrorPayload.utf8))
            }
            let coordinator = makeCoordinator(bodyAnalyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis))
            let pf = try await coordinator.preflightPose(photoID: photo.id)
            let consent = try PoseRunConsent(photoID: photo.id, preflight: pf, route: route)

            var caughtAIError: AIError?
            do {
                _ = try await coordinator.runPose(photoID: photo.id, consent: consent)
                XCTFail("Expected AIError.rejected")
            } catch let error as AIError {
                caughtAIError = error
            }

            let aiError = try XCTUnwrap(caughtAIError)
            let failure = try XCTUnwrap(coordinator.lastFailure(for: photo.id))
            var inspectedTexts: [String] = [
                aiError.errorDescription ?? "",
                aiError.recoverySuggestion ?? "",
                failure.message
            ]
            for detail in GeminiRequestRejectionDetail.allCases {
                inspectedTexts.append(detail.code)
                inspectedTexts.append(detail.localizedReason)
                inspectedTexts.append(detail.recoverySuggestion)
            }

            for text in inspectedTexts {
                for sentinel in sentinels {
                    XCTAssertFalse(text.contains(sentinel), "Error copy leaked \(sentinel): \(text)")
                }
            }
        }
    }

    /// 驗證 CancellationError、AIError.cancelled、settingsChanged、consentRequired、budgetExceeded 與 routeUnavailable 保持原樣不被包裝，
    /// 且取消／重新 runPose／開始新相片會清除舊階段與舊失敗紀錄。
    func testUnwrappedControlErrorsAndFailureCleanupAcrossCancelRerunAndNextPhoto() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait(makeTiltedShoulderOriginalSpec())
        let photos = try libraryStore.add(imageDataList: [orig.pngData, orig.pngData])
        let photoA = photos[0]
        let photoB = photos[1]
        let gateFacts: PoseGateFacts = {
            guard case .eligible(let facts) = PoseInputGate.evaluate(orig.analyzed.analysis, intent: .posture) else {
                fatalError("Expected eligible facts")
            }
            return facts
        }()

        let unwrappedErrors: [any Error] = [
            CancellationError(),
            AIError.cancelled,
            AIError.settingsChanged,
            AIError.consentRequired,
            AIError.budgetExceeded,
            AIError.routeUnavailable
        ]

        for expectedError in unwrappedErrors {
            let throwingStructured = RecordingStructuredVisionClient { _, _ in
                throw expectedError
            }
            do {
                _ = try await PosePipeline.execute(
                    runID: UUID(),
                    photoID: photoA.id,
                    intent: .posture,
                    originalFilename: photoA.originalFilename,
                    originalDigest: EnhancementCoordinator.sha256Hex(for: orig.pngData),
                    fingerprint: "fp-unwrap",
                    signature: ProtectedPoseSignature.make(intent: .posture),
                    masterEnabled: true,
                    options: photoA.options,
                    originalUpright: orig.analyzed.image,
                    originalAnalysis: orig.analyzed.analysis,
                    gateFacts: gateFacts,
                    route: .direct,
                    apiKey: "AIza-MOCK",
                    budget: PoseRequestBudget(totalMax: 3, perPhotoMax: 3),
                    structuredClient: throwingStructured,
                    imageClient: imageClient,
                    bodyAnalyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis),
                    candidateStore: PoseCandidateStore(baseDirectory: tempDir),
                    validateActive: {}
                )
                XCTFail("Expected unwrapped error \(expectedError)")
            } catch {
                XCTAssertFalse(error is PosePipelineStageError, "Must not wrap \(expectedError)")
                if expectedError is CancellationError {
                    XCTAssertTrue(error is CancellationError)
                } else {
                    XCTAssertEqual(error as? AIError, expectedError as? AIError)
                }
            }
        }

        // 先讓 photoA 於編輯階段失敗（留下 lastFailure）
        let planEnv = try PosePipelineFixtures.makeStructuredEnvelopeData(payloadObject: PosePipelineFixtures.makePlanDictionary())
        let edit400 = Data(#"{"error":{"code":400,"status":"INVALID_ARGUMENT","message":"Mock failure"}}"#.utf8)
        MockURLProtocol.setHandler { request, bodyData in
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(bodyData)) as? [String: Any])
            let responseFormat = try XCTUnwrap(body["response_format"] as? [String: Any])
            if (responseFormat["type"] as? String) == "image" {
                return (HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!, edit400)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, planEnv)
        }

        let coordinator = makeCoordinator(bodyAnalyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis))
        let pfA1 = try await coordinator.preflightPose(photoID: photoA.id)
        let consentA1 = try PoseRunConsent(photoID: photoA.id, preflight: pfA1, route: .direct)
        do {
            _ = try await coordinator.runPose(photoID: photoA.id, consent: consentA1)
            XCTFail("Expected photoA edit 400")
        } catch let error as AIError {
            XCTAssertEqual(error, .rejected(status: 400, category: .invalidRequest))
        }
        XCTAssertEqual(coordinator.lastFailure?.photoID, photoA.id)
        XCTAssertEqual(coordinator.lastFailure?.stepIndex, 2)

        // 新一張相片 (photoB) 開始並取消時，須清除舊階段與舊失敗紀錄及暫存
        let gate = PoseTestStepGate()
        let gatedImageClient = RecordingImageEnhancingClient { _, _ in
            await gate.waitIfArmed()
            return EnhancedImageResult(imageData: orig.pngData, mimeType: "image/png")
        }
        let gatedStructured = RecordingStructuredVisionClient { _, _ in
            PosePipelineFixtures.makeValidPlan()
        }
        let gatedCoord = makeCoordinator(
            bodyAnalyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis),
            imageClient: gatedImageClient,
            structuredClient: gatedStructured
        )

        // 先令 photoA 在 gatedCoord 失敗
        let failStructured = RecordingStructuredVisionClient { _, _ in
            throw AIError.rejected(status: 400, category: .invalidRequest)
        }
        let cleanupCoord = makeCoordinator(
            bodyAnalyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis),
            imageClient: gatedImageClient,
            structuredClient: failStructured
        )
        let pfFailA = try await cleanupCoord.preflightPose(photoID: photoA.id)
        let consentFailA = try PoseRunConsent(photoID: photoA.id, preflight: pfFailA, route: .direct)
        _ = try? await cleanupCoord.runPose(photoID: photoA.id, consent: consentFailA)
        XCTAssertEqual(cleanupCoord.lastFailure?.photoID, photoA.id)

        // photoA 取消後立即清走舊失敗與階段
        cleanupCoord.cancel(photoID: photoA.id)
        XCTAssertNil(cleanupCoord.lastFailure)
        XCTAssertNil(cleanupCoord.lastFailure(for: photoA.id))
        XCTAssertNil(cleanupCoord.poseStageByPhotoID[photoA.id])
        XCTAssertTrue(cleanupCoord.candidateStore.storedRunIDs().isEmpty)

        // 用 gatedCoord 測 photoB 中途取消：先製造失敗再重跑並取消
        await gate.arm()
        let pfB = try await gatedCoord.preflightPose(photoID: photoB.id)
        let consentB = try PoseRunConsent(photoID: photoB.id, preflight: pfB, route: .direct)
        let taskB = Task {
            try await gatedCoord.runPose(photoID: photoB.id, consent: consentB)
        }
        await gate.waitUntilEntered()
        gatedCoord.cancel(photoID: photoB.id)
        await gate.release()
        do {
            _ = try await taskB.value
            XCTFail("Expected AIError.cancelled")
        } catch let error as AIError {
            XCTAssertEqual(error, .cancelled)
        }
        XCTAssertNil(gatedCoord.lastFailure)
        XCTAssertNil(gatedCoord.lastFailure(for: photoB.id))
        XCTAssertNil(gatedCoord.poseStageByPhotoID[photoB.id])
        XCTAssertTrue(gatedCoord.candidateStore.storedRunIDs().isEmpty)

        // 先令 photoA 於 coordinator 失敗，再讓 photoB 在同一個 coordinator 開始時清除舊 global lastFailure
        let pfB2 = try await coordinator.preflightPose(photoID: photoB.id)
        let consentB2 = try PoseRunConsent(photoID: photoB.id, preflight: pfB2, route: .direct)
        do {
            _ = try await coordinator.runPose(photoID: photoB.id, consent: consentB2)
        } catch {}
        XCTAssertEqual(coordinator.lastFailure?.photoID, photoB.id)
        coordinator.cancel(photoID: photoB.id)
        XCTAssertNil(coordinator.lastFailure)
        XCTAssertNil(coordinator.lastFailure(for: photoB.id))
    }

    /// 僅使用合成 mock fixture，直接驗證 `PosePipeline.execute` 於編輯、驗收及並行錯序時拋出 `PosePipelineStageError`。
    func testDirectPosePipelineStageErrorsForEditJudgeAndOutOfOrderParallel() async throws {
        let pair = try PosePipelineFixtures.renderPostureImprovementPair(width: 480, height: 640)
        let orig = pair.original
        let cand = pair.candidate
        let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]
        let gateFacts: PoseGateFacts = {
            guard case .eligible(let facts) = PoseInputGate.evaluate(orig.analyzed.analysis, intent: .posture) else {
                fatalError("Expected eligible facts")
            }
            return facts
        }()

        let planEnv = try PosePipelineFixtures.makeStructuredEnvelopeData(payloadObject: PosePipelineFixtures.makePlanDictionary())
        let editEnv = try PosePipelineFixtures.makeImageEnvelopeData(imageData: cand.pngData, mimeType: "image/png")
        let editField400 = Data(#"{"error":{"code":"invalid_request_error","message":"Bad field","details":[{"@type":"type.googleapis.com/google.rpc.BadRequest","fieldViolations":[{"field":"response_format.mime_type"}]}]}}"#.utf8)
        let judgeUnlocated400 = Data(#"{"error":{"code":400,"status":"INVALID_ARGUMENT","message":"Opaque error"}}"#.utf8)

        // 1. 直接呼叫 PosePipeline.execute 觸發 editing 400
        let editStore = PoseCandidateStore(baseDirectory: tempDir)
        MockURLProtocol.setHandler { request, bodyData in
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(bodyData)) as? [String: Any])
            let responseFormat = try XCTUnwrap(body["response_format"] as? [String: Any])
            if (responseFormat["type"] as? String) == "image" {
                return (HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!, editField400)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, planEnv)
        }
        do {
            _ = try await PosePipeline.execute(
                runID: UUID(),
                photoID: photo.id,
                intent: .posture,
                originalFilename: photo.originalFilename,
                originalDigest: EnhancementCoordinator.sha256Hex(for: orig.pngData),
                fingerprint: "fp-edit",
                signature: ProtectedPoseSignature.make(intent: .posture),
                masterEnabled: true,
                options: photo.options,
                originalUpright: orig.analyzed.image,
                originalAnalysis: orig.analyzed.analysis,
                gateFacts: gateFacts,
                route: .direct,
                apiKey: "AIza-MOCK",
                budget: PoseRequestBudget(totalMax: 3, perPhotoMax: 3),
                structuredClient: structuredClient,
                imageClient: imageClient,
                bodyAnalyzer: ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis),
                candidateStore: editStore,
                validateActive: {}
            )
            XCTFail("Expected PosePipelineStageError(.editing)")
        } catch let stageError as PosePipelineStageError {
            XCTAssertEqual(stageError.stage, .editing)
            XCTAssertEqual(stageError.aiError, .rejected(status: 400, category: .invalidRequest))
            XCTAssertEqual(stageError.rejectionDetail, .fieldNotAccepted)
            XCTAssertTrue((stageError.errorDescription ?? "").contains("生成候選"))
            XCTAssertTrue((stageError.errorDescription ?? "").contains("HTTP 400"))
            XCTAssertTrue((stageError.errorDescription ?? "").contains("GEM-REQUEST"))
        }
        XCTAssertTrue(editStore.storedRunIDs().isEmpty)

        // 2. 直接呼叫 PosePipeline.execute 觸發 judging 400
        let judgeStore = PoseCandidateStore(baseDirectory: tempDir)
        MockURLProtocol.setHandler { request, bodyData in
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(bodyData)) as? [String: Any])
            let responseFormat = try XCTUnwrap(body["response_format"] as? [String: Any])
            if (responseFormat["type"] as? String) == "image" {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, editEnv)
            }
            let required = (responseFormat["schema"] as? [String: Any])?["required"] as? [String] ?? []
            if required.contains("proposals") {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, planEnv)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!, judgeUnlocated400)
        }
        do {
            _ = try await PosePipeline.execute(
                runID: UUID(),
                photoID: photo.id,
                intent: .posture,
                originalFilename: photo.originalFilename,
                originalDigest: EnhancementCoordinator.sha256Hex(for: orig.pngData),
                fingerprint: "fp-judge",
                signature: ProtectedPoseSignature.make(intent: .posture),
                masterEnabled: true,
                options: photo.options,
                originalUpright: orig.analyzed.image,
                originalAnalysis: orig.analyzed.analysis,
                gateFacts: gateFacts,
                route: .direct,
                apiKey: "AIza-MOCK",
                budget: PoseRequestBudget(totalMax: 3, perPhotoMax: 3),
                structuredClient: structuredClient,
                imageClient: imageClient,
                bodyAnalyzer: PosePipelineFixtures.makeMatchingAnalyzer(
                    [(orig.analyzed.image.cgImage, orig.analyzed.analysis), (cand.analyzed.image.cgImage, cand.analyzed.analysis)],
                    fallback: orig.analyzed.analysis
                ),
                candidateStore: judgeStore,
                validateActive: {}
            )
            XCTFail("Expected PosePipelineStageError(.judging)")
        } catch let stageError as PosePipelineStageError {
            XCTAssertEqual(stageError.stage, .judging)
            XCTAssertEqual(stageError.aiError, .rejected(status: 400, category: .invalidRequest))
            XCTAssertEqual(stageError.rejectionDetail, .unlocated)
            XCTAssertTrue((stageError.errorDescription ?? "").contains("檢查結果"))
            XCTAssertTrue((stageError.errorDescription ?? "").contains("HTTP 400"))
            XCTAssertTrue((stageError.errorDescription ?? "").contains("GEM-REQUEST"))
        }
        XCTAssertTrue(judgeStore.storedRunIDs().isEmpty)
    }

    /// 驗證舊 run 被同相片新 run 取代取消後（不論拋出 CancellationError 或 AIError.cancelled），
    /// 僅清理舊 runID 暫存，絕不清除新 run 的失敗報告、進行中階段或已產生的候選。
    func testSupersededCancelledRunDoesNotClearNewerRunFailureReport() async throws {
        let orig = try PosePipelineFixtures.renderSyntheticPortrait(makeTiltedShoulderOriginalSpec())
        let photo = try libraryStore.add(imageDataList: [orig.pngData])[0]
        let analyzer = ControllablePoseBodyAnalyzer(analysis: orig.analyzed.analysis)

        // 1. 舊 run A 遭取代後於請求邊界拋出 CancellationError，不可清走新 run B 的 400 報告
        let gateCancelError = PoseTestStepGate()
        let structuredCancelError = RecordingStructuredVisionClient { index, _ in
            if index == 0 {
                await gateCancelError.waitIfArmed()
                try Task.checkCancellation()
                return PosePipelineFixtures.makeValidPlan()
            }
            throw AIError.rejected(status: 400, category: .invalidRequest)
        }
        let coordCancelError = makeCoordinator(
            bodyAnalyzer: analyzer,
            structuredClient: structuredCancelError
        )
        let pfA1 = try await coordCancelError.preflightPose(photoID: photo.id)
        let consentA1 = try PoseRunConsent(photoID: photo.id, preflight: pfA1, route: .direct)
        let pfB1 = try await coordCancelError.preflightPose(photoID: photo.id)
        let consentB1 = try PoseRunConsent(photoID: photo.id, preflight: pfB1, route: .direct)

        await gateCancelError.arm()
        let taskA1 = Task {
            try await coordCancelError.runPose(photoID: photo.id, consent: consentA1)
        }
        await gateCancelError.waitUntilEntered()

        do {
            _ = try await coordCancelError.runPose(photoID: photo.id, consent: consentB1)
            XCTFail("Expected HTTP 400 from run B")
        } catch let error as AIError {
            XCTAssertEqual(error, .rejected(status: 400, category: .invalidRequest))
        }

        let failureB1ByPhoto = try XCTUnwrap(coordCancelError.lastFailure(for: photo.id))
        let failureB1Global = try XCTUnwrap(coordCancelError.lastFailure)
        XCTAssertEqual(failureB1ByPhoto.error, .rejected(status: 400, category: .invalidRequest))
        XCTAssertEqual(failureB1Global.error, .rejected(status: 400, category: .invalidRequest))

        await gateCancelError.release()
        do {
            _ = try await taskA1.value
            XCTFail("Expected AIError.cancelled from superseded run A")
        } catch let error as AIError {
            XCTAssertEqual(error, .cancelled)
        }

        XCTAssertEqual(coordCancelError.lastFailure(for: photo.id), failureB1ByPhoto)
        XCTAssertEqual(coordCancelError.lastFailure, failureB1Global)
        XCTAssertNil(coordCancelError.poseStageByPhotoID[photo.id])
        XCTAssertFalse(coordCancelError.isProcessing(photoID: photo.id))
        XCTAssertTrue(coordCancelError.candidateStore.storedRunIDs().isEmpty)

        // 2. 舊 run A 遭取代後直接拋出 AIError.cancelled，同樣不可清走新 run B 的 400 報告
        let gateAICancelled = PoseTestStepGate()
        let structuredAICancelled = RecordingStructuredVisionClient { index, _ in
            if index == 0 {
                await gateAICancelled.waitIfArmed()
                throw AIError.cancelled
            }
            throw AIError.rejected(status: 400, category: .invalidRequest)
        }
        let coordAICancelled = makeCoordinator(
            bodyAnalyzer: analyzer,
            structuredClient: structuredAICancelled
        )
        let pfA2 = try await coordAICancelled.preflightPose(photoID: photo.id)
        let consentA2 = try PoseRunConsent(photoID: photo.id, preflight: pfA2, route: .direct)
        let pfB2 = try await coordAICancelled.preflightPose(photoID: photo.id)
        let consentB2 = try PoseRunConsent(photoID: photo.id, preflight: pfB2, route: .direct)

        await gateAICancelled.arm()
        let taskA2 = Task {
            try await coordAICancelled.runPose(photoID: photo.id, consent: consentA2)
        }
        await gateAICancelled.waitUntilEntered()

        do {
            _ = try await coordAICancelled.runPose(photoID: photo.id, consent: consentB2)
            XCTFail("Expected HTTP 400 from run B2")
        } catch let error as AIError {
            XCTAssertEqual(error, .rejected(status: 400, category: .invalidRequest))
        }

        let failureB2ByPhoto = try XCTUnwrap(coordAICancelled.lastFailure(for: photo.id))
        let failureB2Global = try XCTUnwrap(coordAICancelled.lastFailure)
        XCTAssertEqual(failureB2ByPhoto.error, .rejected(status: 400, category: .invalidRequest))
        XCTAssertEqual(failureB2Global.error, .rejected(status: 400, category: .invalidRequest))

        await gateAICancelled.release()
        do {
            _ = try await taskA2.value
            XCTFail("Expected AIError.cancelled from superseded run A2")
        } catch let error as AIError {
            XCTAssertEqual(error, .cancelled)
        }

        XCTAssertEqual(coordAICancelled.lastFailure(for: photo.id), failureB2ByPhoto)
        XCTAssertEqual(coordAICancelled.lastFailure, failureB2Global)
        XCTAssertNil(coordAICancelled.poseStageByPhotoID[photo.id])
        XCTAssertFalse(coordAICancelled.isProcessing(photoID: photo.id))
        XCTAssertTrue(coordAICancelled.candidateStore.storedRunIDs().isEmpty)

        // 3. 舊 run A 結束時若新 run B 仍在執行（editing）或已完成並寫入 candidateStore，
        // 舊 run 僅可清理自身 runID，絕不可清走 B 的階段、處理中狀態或候選暫存
        let pair = try PosePipelineFixtures.renderPostureImprovementPair(width: 480, height: 640)
        let orig3 = pair.original
        let cand3 = pair.candidate
        let photo3 = try libraryStore.add(imageDataList: [orig3.pngData])[0]
        let matchingAnalyzer3 = PosePipelineFixtures.makeMatchingAnalyzer(
            [(orig3.analyzed.image.cgImage, orig3.analyzed.analysis), (cand3.analyzed.image.cgImage, cand3.analyzed.analysis)],
            fallback: orig3.analyzed.analysis
        )
        let gateA3 = PoseTestStepGate()
        let gateEditB3 = PoseTestStepGate()
        let structured3 = RecordingStructuredVisionClient { index, call in
            if index == 0 {
                await gateA3.waitIfArmed()
                try Task.checkCancellation()
                return PosePipelineFixtures.makeValidPlan()
            }
            if call.responseTypeName == "PosePlan" {
                return PosePipelineFixtures.makeValidPlan()
            }
            return PosePipelineFixtures.makePassingJudge()
        }
        let image3 = RecordingImageEnhancingClient { _, _ in
            await gateEditB3.waitIfArmed()
            return EnhancedImageResult(imageData: cand3.pngData, mimeType: "image/png")
        }
        let coord3 = makeCoordinator(
            bodyAnalyzer: matchingAnalyzer3,
            imageClient: image3,
            structuredClient: structured3
        )
        let pfA3 = try await coord3.preflightPose(photoID: photo3.id)
        let consentA3 = try PoseRunConsent(photoID: photo3.id, preflight: pfA3, route: .direct)
        let pfB3 = try await coord3.preflightPose(photoID: photo3.id)
        let consentB3 = try PoseRunConsent(photoID: photo3.id, preflight: pfB3, route: .direct)

        await gateA3.arm()
        let taskA3 = Task {
            try await coord3.runPose(photoID: photo3.id, consent: consentA3)
        }
        await gateA3.waitUntilEntered()

        await gateEditB3.arm()
        let taskB3 = Task {
            try await coord3.runPose(photoID: photo3.id, consent: consentB3)
        }
        await gateEditB3.waitUntilEntered()

        await gateA3.release()
        do {
            _ = try await taskA3.value
            XCTFail("Expected AIError.cancelled from superseded run A3")
        } catch let error as AIError {
            XCTAssertEqual(error, .cancelled)
        }

        XCTAssertEqual(coord3.poseStageByPhotoID[photo3.id], .editing)
        XCTAssertTrue(coord3.isProcessing(photoID: photo3.id))

        await gateEditB3.release()
        let setB3 = try await taskB3.value
        let candB3ID = try XCTUnwrap(setB3.candidates.first?.id)
        XCTAssertTrue(coord3.candidateStore.candidateExists(runID: setB3.runID, candidateID: candB3ID))
        XCTAssertNil(coord3.poseStageByPhotoID[photo3.id])
        XCTAssertFalse(coord3.isProcessing(photoID: photo3.id))

        // 4. 舊 run A 結束於新 run B 已完成寫入候選之後，僅清理自身 runID，不影響 B 的待選用候選
        let gateA4 = PoseTestStepGate()
        let structured4 = RecordingStructuredVisionClient { index, call in
            if index == 0 {
                await gateA4.waitIfArmed()
                try Task.checkCancellation()
                return PosePipelineFixtures.makeValidPlan()
            }
            if call.responseTypeName == "PosePlan" {
                return PosePipelineFixtures.makeValidPlan()
            }
            return PosePipelineFixtures.makePassingJudge()
        }
        let image4 = RecordingImageEnhancingClient { _, _ in
            EnhancedImageResult(imageData: cand3.pngData, mimeType: "image/png")
        }
        let coord4 = makeCoordinator(
            bodyAnalyzer: matchingAnalyzer3,
            imageClient: image4,
            structuredClient: structured4
        )
        let pfA4 = try await coord4.preflightPose(photoID: photo3.id)
        let consentA4 = try PoseRunConsent(photoID: photo3.id, preflight: pfA4, route: .direct)
        let pfB4 = try await coord4.preflightPose(photoID: photo3.id)
        let consentB4 = try PoseRunConsent(photoID: photo3.id, preflight: pfB4, route: .direct)

        await gateA4.arm()
        let taskA4 = Task {
            try await coord4.runPose(photoID: photo3.id, consent: consentA4)
        }
        await gateA4.waitUntilEntered()

        let setB4 = try await coord4.runPose(photoID: photo3.id, consent: consentB4)
        let candB4ID = try XCTUnwrap(setB4.candidates.first?.id)
        XCTAssertTrue(coord4.candidateStore.candidateExists(runID: setB4.runID, candidateID: candB4ID))

        await gateA4.release()
        do {
            _ = try await taskA4.value
            XCTFail("Expected AIError.cancelled from superseded run A4")
        } catch let error as AIError {
            XCTAssertEqual(error, .cancelled)
        }
        XCTAssertTrue(coord4.candidateStore.candidateExists(runID: setB4.runID, candidateID: candB4ID))
        _ = try await coord4.adopt(candidateID: candB4ID, photoID: photo3.id)
    }
}

private final class OutOfOrderParallelTracker: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var enteredJudge = false

    var didEnterJudge: Bool {
        lock.withLock { enteredJudge }
    }

    func markCandidateOneEnteredJudge() {
        lock.withLock { enteredJudge = true }
        semaphore.signal()
    }

    func waitUntilCandidateOneEntersJudge(timeoutSeconds: TimeInterval) {
        _ = semaphore.wait(timeout: .now() + timeoutSeconds)
    }
}

private final class CountingOriginalStorage: PhotoStoring, @unchecked Sendable {
    private let wrapped: PhotoStorage
    private let lock = NSLock()
    private(set) var loadedOriginalFilenames: [String] = []

    init(wrapping wrapped: PhotoStorage) {
        self.wrapped = wrapped
    }

    var baseDirectory: URL { wrapped.baseDirectory }
    var originalsDirectory: URL { wrapped.originalsDirectory }
    var processedDirectory: URL { wrapped.processedDirectory }
    var libraryFileURL: URL { wrapped.libraryFileURL }

    func resetCounts() {
        lock.withLock { loadedOriginalFilenames = [] }
    }

    func load() -> LibraryLoadResult { wrapped.load() }
    func save(_ manifest: LibraryManifest) throws { try wrapped.save(manifest) }
    func saveOriginal(data: Data, preferredExtension: String?, id: UUID) throws -> String {
        try wrapped.saveOriginal(data: data, preferredExtension: preferredExtension, id: id)
    }
    func saveProcessed(data: Data, photoID: UUID, fingerprint: String, fileExtension: String) throws -> String {
        try wrapped.saveProcessed(data: data, photoID: photoID, fingerprint: fingerprint, fileExtension: fileExtension)
    }
    func loadOriginalData(filename: String) throws -> Data {
        lock.withLock { loadedOriginalFilenames.append(filename) }
        return try wrapped.loadOriginalData(filename: filename)
    }
    func loadProcessedData(filename: String) throws -> Data {
        try wrapped.loadProcessedData(filename: filename)
    }
    func originalURL(for filename: String) -> URL { wrapped.originalURL(for: filename) }
    func processedURL(for filename: String) -> URL { wrapped.processedURL(for: filename) }
    func processedFileExists(filename: String) -> Bool { wrapped.processedFileExists(filename: filename) }
    func thumbnail(for filename: String, isProcessed: Bool, maxPixelSize: Int) -> CGImage? {
        wrapped.thumbnail(for: filename, isProcessed: isProcessed, maxPixelSize: maxPixelSize)
    }
    func cleanupUnreferencedFiles(referencedOriginals: Set<String>, referencedProcessed: Set<String>) {
        wrapped.cleanupUnreferencedFiles(referencedOriginals: referencedOriginals, referencedProcessed: referencedProcessed)
    }
}

private actor PoseTestStepGate {
    private var armed = false
    private var entered = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func arm() {
        armed = true
        entered = false
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            enteredWaiters.append(continuation)
        }
    }

    func waitIfArmed() async {
        guard armed else { return }
        entered = true
        let waiters = enteredWaiters
        enteredWaiters.removeAll()
        waiters.forEach { $0.resume() }

        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func release() {
        armed = false
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private final class PoseFailingManifestSaveStorage: PhotoStoring, @unchecked Sendable {
    private struct SimulatedSaveError: LocalizedError {
        var errorDescription: String? { "Simulated manifest save failure" }
    }

    private let wrapped: PhotoStorage
    private let lock = NSLock()
    private var failSave = false

    var shouldFailSave: Bool {
        get { lock.withLock { failSave } }
        set { lock.withLock { failSave = newValue } }
    }

    init(wrapping wrapped: PhotoStorage) {
        self.wrapped = wrapped
    }

    var baseDirectory: URL { wrapped.baseDirectory }
    var originalsDirectory: URL { wrapped.originalsDirectory }
    var processedDirectory: URL { wrapped.processedDirectory }
    var libraryFileURL: URL { wrapped.libraryFileURL }

    func load() -> LibraryLoadResult { wrapped.load() }
    func save(_ manifest: LibraryManifest) throws {
        if shouldFailSave {
            throw SimulatedSaveError()
        }
        try wrapped.save(manifest)
    }
    func saveOriginal(data: Data, preferredExtension: String?, id: UUID) throws -> String {
        try wrapped.saveOriginal(data: data, preferredExtension: preferredExtension, id: id)
    }
    func saveProcessed(data: Data, photoID: UUID, fingerprint: String, fileExtension: String) throws -> String {
        try wrapped.saveProcessed(data: data, photoID: photoID, fingerprint: fingerprint, fileExtension: fileExtension)
    }
    func loadOriginalData(filename: String) throws -> Data { try wrapped.loadOriginalData(filename: filename) }
    func loadProcessedData(filename: String) throws -> Data { try wrapped.loadProcessedData(filename: filename) }
    func originalURL(for filename: String) -> URL { wrapped.originalURL(for: filename) }
    func processedURL(for filename: String) -> URL { wrapped.processedURL(for: filename) }
    func processedFileExists(filename: String) -> Bool { wrapped.processedFileExists(filename: filename) }
    func thumbnail(for filename: String, isProcessed: Bool, maxPixelSize: Int) -> CGImage? {
        wrapped.thumbnail(for: filename, isProcessed: isProcessed, maxPixelSize: maxPixelSize)
    }
    func cleanupUnreferencedFiles(referencedOriginals: Set<String>, referencedProcessed: Set<String>) {
        wrapped.cleanupUnreferencedFiles(referencedOriginals: referencedOriginals, referencedProcessed: referencedProcessed)
    }
}
