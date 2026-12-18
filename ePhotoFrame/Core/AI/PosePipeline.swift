import CoreGraphics
import Foundation
import Vision

public enum PosePipelineError: LocalizedError, Equatable, Sendable {
    case candidateUnavailable

    public var errorDescription: String? {
        switch self {
        case .candidateUnavailable:
            return "這組修姿候選已過期或不再有效，請重新產生後再試。"
        }
    }
}

/// 修姿管線執行階段（供即時進度追蹤使用）。
public enum PosePipelineStage: String, Equatable, Sendable {
    case planning
    case editing
    case evaluating
    case judging

    /// 對應管線步驟編號（規劃 = 1，編輯 = 2，檢查／驗收 = 3）。
    public var stepIndex: Int {
        switch self {
        case .planning:
            return 1
        case .editing:
            return 2
        case .evaluating, .judging:
            return 3
        }
    }

    /// 供錯誤訊息與狀態顯示使用的受控香港繁體中文階段名稱。
    public var localizedTitle: String {
        switch self {
        case .planning:
            return "分析原相"
        case .editing:
            return "生成候選"
        case .evaluating, .judging:
            return "檢查結果"
        }
    }
}

/// 於 `PosePipeline` 三個遠端請求邊界（planning / editing / judging）捕捉錯誤後附帶實際失敗階段與安全細分原因。
public struct PosePipelineStageError: LocalizedError, Equatable, Sendable {
    public let stage: PosePipelineStage
    public let aiError: AIError?
    public let rejectionDetail: GeminiRequestRejectionDetail?
    internal let underlyingError: any Error

    public init(
        stage: PosePipelineStage,
        aiError: AIError?,
        rejectionDetail: GeminiRequestRejectionDetail? = nil,
        underlyingError: (any Error)? = nil
    ) {
        self.stage = stage
        self.aiError = aiError
        if case .rejected(_, .invalidRequest) = aiError {
            self.rejectionDetail = rejectionDetail ?? .unlocated
        } else {
            self.rejectionDetail = rejectionDetail
        }
        self.underlyingError = underlyingError ?? aiError ?? PosePipelineError.candidateUnavailable
    }

    public static func == (lhs: PosePipelineStageError, rhs: PosePipelineStageError) -> Bool {
        lhs.stage == rhs.stage &&
            lhs.aiError == rhs.aiError &&
            lhs.rejectionDetail == rhs.rejectionDetail
    }

    public var allowsOriginalFallback: Bool {
        true
    }

    public var errorDescription: String? {
        if let aiError {
            if case .rejected(let status, let category) = aiError,
               category == .invalidRequest {
                let detail = rejectionDetail ?? .unlocated
                return "於「\(stage.localizedTitle)」階段失敗：\(detail.localizedReason)（HTTP \(status) · \(category.code)）"
            }
            return "於「\(stage.localizedTitle)」階段失敗：\(aiError.localizedDescription)"
        }
        return "於「\(stage.localizedTitle)」階段未能完成請求。"
    }

    public var recoverySuggestion: String? {
        if let aiError {
            if case .rejected(_, let category) = aiError,
               category == .invalidRequest {
                return (rejectionDetail ?? .unlocated).recoverySuggestion
            }
            return aiError.recoverySuggestion
        }
        return "請檢查裝置可用空間或相片設定。"
    }
}

/// 單一被硬性淘汰之候選方案原因（全部採用香港繁體中文說明，無技術名詞）。
public struct PoseCandidateRejection: Equatable, Sendable {
    public let proposalIndex: Int
    public let hardRejects: [PoseFidelityHardReject]
    public let judgeRejectReasons: [PoseJudgeRejectReason]
    public let localizedReasons: [String]
    public let failureMessage: String?

    public init(
        proposalIndex: Int,
        hardRejects: [PoseFidelityHardReject],
        judgeRejectReasons: [PoseJudgeRejectReason] = [],
        localizedReasons: [String]? = nil,
        failureMessage: String? = nil
    ) {
        self.proposalIndex = proposalIndex
        self.hardRejects = hardRejects
        self.judgeRejectReasons = judgeRejectReasons
        self.localizedReasons = localizedReasons ?? Self.describe(
            hardRejects: hardRejects,
            judgeRejectReasons: judgeRejectReasons,
            failureMessage: failureMessage
        )
        self.failureMessage = failureMessage
    }

    public static func describe(
        hardRejects: [PoseFidelityHardReject],
        judgeRejectReasons: [PoseJudgeRejectReason],
        failureMessage: String? = nil
    ) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for reject in hardRejects {
            let text = localizedDescription(for: reject)
            if seen.insert(text).inserted {
                result.append(text)
            }
        }
        for reason in judgeRejectReasons {
            let text = localizedDescription(for: reason)
            if seen.insert(text).inserted {
                result.append(text)
            }
        }
        if result.isEmpty, let failureMessage, !failureMessage.isEmpty {
            result.append(failureMessage)
        }
        return result
    }

    public static func localizedDescription(for reject: PoseFidelityHardReject) -> String {
        switch reject {
        case .missingSubjectOrLandmarks:
            return "無法清晰確認人物臉部或身體關鍵位置"
        case .multipleSubjectsDetected:
            return "畫面出現多於一人或干擾人物"
        case .facePoseOutOfRange:
            return "頭部旋轉或仰俯角度過大，難以維持原貌"
        case .faceAlignmentResidualTooHigh:
            return "五官結構偏差過大"
        case .faceAppearanceMismatch:
            return "臉部神態與樣貌未能與原相保持一致"
        case .expressionDrift:
            return "面部表情與原相有偏差"
        case .gazeDrift:
            return "視線方向與原相不一致"
        case .headBodyRatioDistorted:
            return "頭身比例不自然"
        case .neckLengthDistorted:
            return "頸部比例過長或壓縮不自然"
        case .limbProportionDistorted:
            return "四肢比例變形"
        case .bodyShapeChanged:
            return "體型被不當縮窄或改變"
        case .handMalformed:
            return "手部或手指結構異常"
        case .feetNotGrounded:
            return "雙腳未能穩固貼合地面"
        case .supportContactLost:
            return "與椅面、牆身或支撐物的接觸移位"
        case .centerOfMassUnbalanced:
            return "站姿或身體重心失衡"
        case .poseUnchanged:
            return "姿勢沒有明顯實質變化"
        case .colorOnlyEdit:
            return "僅改變色彩光暗而未有調整姿勢"
        case .cropOnlyEdit:
            return "僅作裁切或縮放而未有調整姿勢"
        case .poseNotImproved:
            return "未能達到預期的姿勢改善目標"
        case .backgroundRegistrationFailed:
            return "背景構圖偏移過大，未能自然對齊"
        case .backgroundStructureDistorted:
            return "背景線條或環境結構出現扭曲"
        case .lightingOrShadowMismatch:
            return "人物光影或接觸陰影與環境不一致"
        case .heldObjectOrClothingBroken:
            return "手持物件或衣物圖案／標誌出現破損"
        case .occlusionFillArtifact:
            return "身體移動後露出的背景補全不自然"
        case .lowJudgeConfidence:
            return "效果檢查未有足夠把握確認自然度"
        }
    }

    public static func localizedDescription(for reason: PoseJudgeRejectReason) -> String {
        switch reason {
        case .identityChanged: return localizedDescription(for: PoseFidelityHardReject.faceAppearanceMismatch)
        case .expressionDrift: return localizedDescription(for: PoseFidelityHardReject.expressionDrift)
        case .gazeDrift: return localizedDescription(for: PoseFidelityHardReject.gazeDrift)
        case .bodyShapeChanged: return localizedDescription(for: PoseFidelityHardReject.bodyShapeChanged)
        case .proportionDistortion: return localizedDescription(for: PoseFidelityHardReject.headBodyRatioDistorted)
        case .handsMalformed: return localizedDescription(for: PoseFidelityHardReject.handMalformed)
        case .feetFloating: return localizedDescription(for: PoseFidelityHardReject.feetNotGrounded)
        case .supportBroken: return localizedDescription(for: PoseFidelityHardReject.supportContactLost)
        case .heldObjectDistorted, .clothingLogoDistorted:
            return localizedDescription(for: PoseFidelityHardReject.heldObjectOrClothingBroken)
        case .backgroundWarped: return localizedDescription(for: PoseFidelityHardReject.backgroundStructureDistorted)
        case .occlusionFillArtifact: return localizedDescription(for: PoseFidelityHardReject.occlusionFillArtifact)
        case .lightingShadowMismatch: return localizedDescription(for: PoseFidelityHardReject.lightingOrShadowMismatch)
        case .poseUnchanged: return localizedDescription(for: PoseFidelityHardReject.poseUnchanged)
        case .poseNotImproved: return localizedDescription(for: PoseFidelityHardReject.poseNotImproved)
        case .lowConfidence: return localizedDescription(for: PoseFidelityHardReject.lowJudgeConfidence)
        }
    }
}

/// 通過硬性驗收之單一候選相片；記憶體僅保留縮圖 `CGImage`，全解像 PNG 存於私有暫存目錄。
public struct PoseCandidate: Sendable {
    public let id: UUID
    public let proposalIndex: Int
    public let proposal: PosePlan.Proposal
    public let fidelityReport: PoseFidelityReport
    public let judge: PoseJudge
    /// 啟發式綜合排序分數（本機幾何／像素指標加結構化驗收分數，非生物辨識或美學驗證）。
    public let rankingScore: Double
    public let isRecommended: Bool
    public let didCompositeAlignedFace: Bool
    public let thumbnail: CGImage?
    public let outputDimensions: ImageDimensions

    public init(
        id: UUID,
        proposalIndex: Int,
        proposal: PosePlan.Proposal,
        fidelityReport: PoseFidelityReport,
        judge: PoseJudge,
        rankingScore: Double,
        isRecommended: Bool,
        didCompositeAlignedFace: Bool,
        thumbnail: CGImage?,
        outputDimensions: ImageDimensions
    ) {
        self.id = id
        self.proposalIndex = proposalIndex
        self.proposal = proposal
        self.fidelityReport = fidelityReport
        self.judge = judge
        self.rankingScore = rankingScore
        self.isRecommended = isRecommended
        self.didCompositeAlignedFace = didCompositeAlignedFace
        self.thumbnail = thumbnail
        self.outputDimensions = outputDimensions
    }
}

/// 未產生新候選而停止並保留原相或快取的明確原因。
public enum PoseRunStopReason: Equatable, Sendable {
    case noClearImprovement
    case planNotApplicable(String)
    case allCandidatesRejected
    case reusedCached(processedFilename: String, fingerprint: String)
    case skipped([PoseSkipReason], suggestion: PoseIntent?)
}

/// 單張相片完成修姿管線後回傳的可檢視候選集；永不預設選用第一張。
public struct PoseCandidateSet: Sendable {
    public let runID: UUID
    public let photoID: UUID
    public let intent: PoseIntent
    public let fingerprint: String
    public let signature: String
    public let plan: PosePlan?
    public let expectedCandidateCount: Int
    public let candidates: [PoseCandidate]
    public let rejectedCandidates: [PoseCandidateRejection]
    public let remainingCount: Int
    public let rejectionReasons: [PoseFidelityHardReject]
    public let localizedRejectionReasons: [String]
    public let recommendedCandidateID: UUID?
    /// 預設永遠為 `nil`，必須由使用者明確點選或改採原相，絕不自動選中第一張。
    public let selectedCandidateID: UUID?
    public let stopReason: PoseRunStopReason?

    public var isSingleRemainingNotice: Bool {
        expectedCandidateCount > 1 && remainingCount == 1
    }

    public var singleRemainingMessage: String? {
        guard isSingleRemainingNotice else { return nil }
        return "兩套方案中僅有 1 張通過保真與自然度檢查，請比較原相後決定是否採用或保留原相。"
    }

    public var recommendsKeepingOriginal: Bool {
        candidates.isEmpty
    }

    public init(
        runID: UUID,
        photoID: UUID,
        intent: PoseIntent,
        fingerprint: String,
        signature: String,
        plan: PosePlan?,
        expectedCandidateCount: Int,
        candidates: [PoseCandidate],
        rejectedCandidates: [PoseCandidateRejection],
        stopReason: PoseRunStopReason? = nil
    ) {
        self.runID = runID
        self.photoID = photoID
        self.intent = intent
        self.fingerprint = fingerprint
        self.signature = signature
        self.plan = plan
        self.expectedCandidateCount = expectedCandidateCount
        self.candidates = candidates
        self.rejectedCandidates = rejectedCandidates
        self.remainingCount = candidates.count

        var flatRejects: [PoseFidelityHardReject] = []
        var seenRejects: Set<PoseFidelityHardReject> = []
        var flatMessages: [String] = []
        var seenMessages: Set<String> = []
        for rejected in rejectedCandidates {
            for r in rejected.hardRejects where seenRejects.insert(r).inserted {
                flatRejects.append(r)
            }
            for msg in rejected.localizedReasons where seenMessages.insert(msg).inserted {
                flatMessages.append(msg)
            }
        }
        self.rejectionReasons = flatRejects
        self.localizedRejectionReasons = flatMessages
        self.recommendedCandidateID = candidates.first(where: { $0.isRecommended })?.id ?? candidates.first?.id
        self.selectedCandidateID = nil
        self.stopReason = stopReason
    }
}

/// 執行新版三段式修姿管線（規劃 → 平行獨立編輯與本機驗收 → 結構化視覺驗收 → 硬拒排序與私有暫存）。
enum PosePipeline {
    static let maxRedesignConcurrency = 2
    private static let maxGuideLongEdge = 1024
    private static let maxDirectJudgePNGBytes = 2_000_000

    private enum CandidateOutcome: Sendable {
        case accepted(PoseCandidate)
        case rejected(PoseCandidateRejection)
    }

    static func execute(
        runID: UUID,
        photoID: UUID,
        intent: PoseIntent,
        originalFilename: String,
        originalDigest: String,
        fingerprint: String,
        signature: String,
        masterEnabled: Bool,
        options: EnhancementOptions,
        originalUpright: UprightRGBAImage,
        originalAnalysis: PoseBodyAnalysis,
        gateFacts: PoseGateFacts,
        route: GeminiRoute,
        apiKey: String,
        budget: PoseRequestBudget,
        structuredClient: any StructuredVisionClient,
        imageClient: any ImageEnhancingClient,
        bodyAnalyzer: any PoseBodyAnalyzing,
        candidateStore: PoseCandidateStore,
        validateActive: @escaping @Sendable () async throws -> Void,
        onStageUpdate: (@Sendable (PosePipelineStage, Int, Int) async -> Void)? = nil
    ) async throws -> PoseCandidateSet {
        let originalUpload = try await Task.detached(priority: .userInitiated) {
            try OrientedImageCodec.encodeUprightUploadImage(originalUpright)
        }.value

        try await validateActive()

        // 1. 規劃階段（每張固定最多 1 次，嚴格分離規劃 Schema 與提示詞）
        if let onStageUpdate {
            await onStageUpdate(.planning, 1, intent.maxRequestsPerPhoto)
        }
        try await budget.consume(for: photoID)

        let plannerPrompt = PoseEditPromptBuilder.buildPlannerPrompt(intent: intent, gateFacts: gateFacts)
        let rawPlan: PosePlan = try await performStageRequest(.planning) {
            try await structuredClient.generateStructured(
                images: [ImageInput(data: originalUpload.data, mimeType: originalUpload.mimeType)],
                prompt: plannerPrompt,
                schema: PosePlanSchema.jsonSchema(for: intent),
                responseType: PosePlan.self,
                apiKey: apiKey,
                route: route
            )
        }

        try await validateActive()

        let plan: PosePlan
        do {
            plan = try PosePlanSchema.validate(rawPlan, intent: intent)
        } catch {
            throw AIError.structuredResponseInvalid
        }

        // 若規劃結果表明無明確改善空間或目前方案不適用，立即停止並優先保留原相，絕不發出編輯請求。
        if plan.noClearImprovement {
            return PoseCandidateSet(
                runID: runID,
                photoID: photoID,
                intent: intent,
                fingerprint: fingerprint,
                signature: signature,
                plan: plan,
                expectedCandidateCount: 0,
                candidates: [],
                rejectedCandidates: [],
                stopReason: .noClearImprovement
            )
        }

        if intent == .posture && plan.postureIssues == [.none] && plan.proposals.allSatisfy({ $0.jointTargets.isEmpty }) {
            return PoseCandidateSet(
                runID: runID,
                photoID: photoID,
                intent: intent,
                fingerprint: fingerprint,
                signature: signature,
                plan: plan,
                expectedCandidateCount: 0,
                candidates: [],
                rejectedCandidates: [],
                stopReason: .noClearImprovement
            )
        }

        if intent == .arrange {
            let proposal = plan.proposals[0]
            let target = PoseTargetSkeleton.compute(
                from: gateFacts.primaryBody,
                plan: plan,
                proposalIndex: 0,
                intent: .arrange,
                aspectRatio: originalUpright.dimensions.aspectRatio
            )
            if proposal.jointTargets.isEmpty ||
                !hasObservableArrangeTarget(
                    target: target,
                    originalBody: gateFacts.primaryBody,
                    aspectRatio: originalUpright.dimensions.aspectRatio
                ) {
                return PoseCandidateSet(
                    runID: runID,
                    photoID: photoID,
                    intent: intent,
                    fingerprint: fingerprint,
                    signature: signature,
                    plan: plan,
                    expectedCandidateCount: 0,
                    candidates: [],
                    rejectedCandidates: [],
                    stopReason: .planNotApplicable("目前未見可安全調整且可觀測的擺姿目標。")
                )
            }
        }

        // 2. 編輯（各自從同一原相出發，redesign 以 TaskGroup 限併發 2 平行）＋ 本機保真驗收 ＋ 遠端結構化驗收
        let proposalCount = plan.proposals.count
        let maxConcurrency = min(maxRedesignConcurrency, max(1, proposalCount))
        let originalAnalyzed = PoseAnalyzedImage(analysis: originalAnalysis, image: originalUpright)

        if let onStageUpdate {
            await onStageUpdate(.editing, 2, intent.maxRequestsPerPhoto)
        }

        let outcomes: [CandidateOutcome]
        do {
            outcomes = try await withThrowingTaskGroup(of: CandidateOutcome.self) { group in
                var nextIndex = 0
                var collected: [CandidateOutcome] = []
                collected.reserveCapacity(proposalCount)

                func enqueueNext() {
                    guard nextIndex < proposalCount else { return }
                    let proposalIndex = nextIndex
                    nextIndex += 1
                    group.addTask {
                        try await processSingleCandidate(
                            runID: runID,
                            photoID: photoID,
                            intent: intent,
                            plan: plan,
                            proposalIndex: proposalIndex,
                            originalFilename: originalFilename,
                            originalDigest: originalDigest,
                            masterEnabled: masterEnabled,
                            options: options,
                            originalUpload: originalUpload,
                            originalAnalyzed: originalAnalyzed,
                            gateFacts: gateFacts,
                            route: route,
                            apiKey: apiKey,
                            budget: budget,
                            structuredClient: structuredClient,
                            imageClient: imageClient,
                            bodyAnalyzer: bodyAnalyzer,
                            candidateStore: candidateStore,
                            validateActive: validateActive,
                            onStageUpdate: onStageUpdate
                        )
                    }
                }

                for _ in 0..<min(maxConcurrency, proposalCount) {
                    enqueueNext()
                }

                while let outcome = try await group.next() {
                    collected.append(outcome)
                    enqueueNext()
                }
                return collected
            }
        } catch {
            candidateStore.discard(runID: runID)
            throw error
        }

        try await validateActive()

        var acceptedRaw: [PoseCandidate] = []
        var rejected: [PoseCandidateRejection] = []
        for outcome in outcomes {
            switch outcome {
            case .accepted(let candidate):
                acceptedRaw.append(candidate)
            case .rejected(let rejection):
                rejected.append(rejection)
            }
        }

        acceptedRaw.sort { lhs, rhs in
            if abs(lhs.rankingScore - rhs.rankingScore) > 1e-6 {
                return lhs.rankingScore > rhs.rankingScore
            }
            if abs(lhs.fidelityReport.heuristicScore - rhs.fidelityReport.heuristicScore) > 1e-6 {
                return lhs.fidelityReport.heuristicScore > rhs.fidelityReport.heuristicScore
            }
            if abs(lhs.judge.confidence - rhs.judge.confidence) > 1e-6 {
                return lhs.judge.confidence > rhs.judge.confidence
            }
            return lhs.proposalIndex < rhs.proposalIndex
        }
        rejected.sort { $0.proposalIndex < $1.proposalIndex }

        let rankedCandidates: [PoseCandidate] = acceptedRaw.enumerated().map { idx, item in
            PoseCandidate(
                id: item.id,
                proposalIndex: item.proposalIndex,
                proposal: item.proposal,
                fidelityReport: item.fidelityReport,
                judge: item.judge,
                rankingScore: item.rankingScore,
                isRecommended: idx == 0,
                didCompositeAlignedFace: item.didCompositeAlignedFace,
                thumbnail: item.thumbnail,
                outputDimensions: item.outputDimensions
            )
        }

        if rankedCandidates.isEmpty {
            candidateStore.discard(runID: runID)
            return PoseCandidateSet(
                runID: runID,
                photoID: photoID,
                intent: intent,
                fingerprint: fingerprint,
                signature: signature,
                plan: plan,
                expectedCandidateCount: proposalCount,
                candidates: [],
                rejectedCandidates: rejected,
                stopReason: .allCandidatesRejected
            )
        }

        return PoseCandidateSet(
            runID: runID,
            photoID: photoID,
            intent: intent,
            fingerprint: fingerprint,
            signature: signature,
            plan: plan,
            expectedCandidateCount: proposalCount,
            candidates: rankedCandidates,
            rejectedCandidates: rejected,
            stopReason: nil
        )
    }

    // MARK: - Single Candidate Execution

    private static func processSingleCandidate(
        runID: UUID,
        photoID: UUID,
        intent: PoseIntent,
        plan: PosePlan,
        proposalIndex: Int,
        originalFilename: String,
        originalDigest: String,
        masterEnabled: Bool,
        options: EnhancementOptions,
        originalUpload: (data: Data, mimeType: String),
        originalAnalyzed: PoseAnalyzedImage,
        gateFacts: PoseGateFacts,
        route: GeminiRoute,
        apiKey: String,
        budget: PoseRequestBudget,
        structuredClient: any StructuredVisionClient,
        imageClient: any ImageEnhancingClient,
        bodyAnalyzer: any PoseBodyAnalyzing,
        candidateStore: PoseCandidateStore,
        validateActive: @escaping @Sendable () async throws -> Void,
        onStageUpdate: (@Sendable (PosePipelineStage, Int, Int) async -> Void)?
    ) async throws -> CandidateOutcome {
        try await validateActive()

        let proposal = plan.proposals[proposalIndex]
        let origDimensions = originalAnalyzed.image.dimensions
        let aspectRatio = origDimensions.aspectRatio

        let targetSkeleton: PoseTargetSkeleton? = switch intent {
        case .posture:
            nil
        case .arrange, .redesign:
            PoseTargetSkeleton.compute(
                from: gateFacts.primaryBody,
                plan: plan,
                proposalIndex: proposalIndex,
                intent: intent,
                aspectRatio: aspectRatio
            )
        }

        var guidePNGData: Data?
        if intent == .arrange, let targetSkeleton {
            let guideSize = guideRenderSize(for: origDimensions)
            guidePNGData = try? targetSkeleton.render(guideSize: guideSize)
        }

        let editPrompt = PoseEditPromptBuilder.buildEditPrompt(
            intent: intent,
            plan: plan,
            proposalIndex: proposalIndex,
            hasGuideSkeletonImage: guidePNGData != nil
        )

        try await validateActive()
        try await budget.consume(for: photoID)

        let editResult: EnhancedImageResult = try await performStageRequest(.editing) {
            if let guidePNGData {
                let images: [ImageInput] = [
                    ImageInput(data: originalUpload.data, mimeType: originalUpload.mimeType),
                    ImageInput(data: guidePNGData, mimeType: "image/png")
                ]
                return try await imageClient.enhanceImage(
                    images: images,
                    prompt: editPrompt,
                    apiKey: apiKey,
                    route: route
                )
            } else {
                return try await imageClient.enhanceImage(
                    imageData: originalUpload.data,
                    mimeType: originalUpload.mimeType,
                    prompt: editPrompt,
                    expandToFourByThree: false,
                    apiKey: apiKey,
                    route: route
                )
            }
        }

        try await validateActive()

        // 解碼並驗證候選回圖基本畫幅與本機人物分析
        let candUpright: UprightRGBAImage
        do {
            candUpright = try await Task.detached(priority: .userInitiated) {
                try OrientedImageCodec.decodeUpright(from: editResult.imageData)
            }.value
        } catch {
            return .rejected(
                PoseCandidateRejection(
                    proposalIndex: proposalIndex,
                    hardRejects: [.missingSubjectOrLandmarks],
                    failureMessage: "無法解碼模型回傳的候選圖片。"
                )
            )
        }

        let origAspect = max(0.01, origDimensions.aspectRatio)
        let candAspect = candUpright.dimensions.aspectRatio
        if abs(candAspect - origAspect) / origAspect > 0.04 {
            return .rejected(
                PoseCandidateRejection(
                    proposalIndex: proposalIndex,
                    hardRejects: [.headBodyRatioDistorted]
                )
            )
        }

        let candAnalysis: PoseBodyAnalysis
        do {
            candAnalysis = try await bodyAnalyzer.analyze(in: candUpright.cgImage, focalLength35mm: nil)
        } catch {
            return .rejected(
                PoseCandidateRejection(
                    proposalIndex: proposalIndex,
                    hardRejects: [.missingSubjectOrLandmarks]
                )
            )
        }

        try await validateActive()

        if let onStageUpdate {
            await onStageUpdate(.evaluating, 2 + proposalIndex, intent.maxRequestsPerPhoto)
        }

        let candAnalyzed = PoseAnalyzedImage(analysis: candAnalysis, image: candUpright)

        // 先跑本機 PoseFidelityEvaluator；任何硬拒立即淘汰，絕不送遠端驗收亦不扣驗收次數。
        let localReport = PoseFidelityEvaluator.evaluate(
            original: originalAnalyzed,
            candidate: candAnalyzed,
            intent: intent,
            target: targetSkeleton,
            plan: plan,
            proposalIndex: proposalIndex,
            judge: nil
        )
        guard localReport.isAccepted else {
            return .rejected(
                PoseCandidateRejection(
                    proposalIndex: proposalIndex,
                    hardRejects: localReport.hardRejects
                )
            )
        }

        // 以原相解析度與色彩位深執行可選對齊局部臉部保真合成（不貼回舊座標、不動頸部），產生最終候選 PNG。
        let composited: AlignedFaceCompositorResult
        do {
            composited = try await Task.detached(priority: .userInitiated) {
                try AlignedFaceCompositor.renderAndCompositeIfEligible(
                    original: originalAnalyzed,
                    candidateImageData: editResult.imageData,
                    candidateAnalysis: candAnalysis,
                    precomputedFaceMetrics: localReport.metrics.face
                )
            }.value
        } catch AlignedFaceCompositorError.postCompositeVerificationFailed {
            return .rejected(
                PoseCandidateRejection(
                    proposalIndex: proposalIndex,
                    hardRejects: [.faceAppearanceMismatch]
                )
            )
        } catch {
            return .rejected(
                PoseCandidateRejection(
                    proposalIndex: proposalIndex,
                    hardRejects: [.missingSubjectOrLandmarks],
                    failureMessage: "無法完成候選圖高保真渲染。"
                )
            )
        }

        try await validateActive()

        let judgeCandidateInput: ImageInput
        if composited.pngData.count <= maxDirectJudgePNGBytes {
            judgeCandidateInput = ImageInput(data: composited.pngData, mimeType: "image/png")
        } else {
            judgeCandidateInput = try await Task.detached(priority: .userInitiated) {
                let upright = try OrientedImageCodec.decodeUpright(from: composited.pngData)
                let encoded = try OrientedImageCodec.encodeUprightUploadImage(upright)
                return ImageInput(data: encoded.data, mimeType: encoded.mimeType)
            }.value
        }

        try await validateActive()
        if let onStageUpdate {
            await onStageUpdate(.judging, 3 + proposalIndex, intent.maxRequestsPerPhoto)
        }
        try await budget.consume(for: photoID)

        let judgePrompt = PoseEditPromptBuilder.buildJudgePrompt(
            intent: intent,
            plan: plan,
            proposalIndex: proposalIndex
        )
        let rawJudge: PoseJudge = try await performStageRequest(.judging) {
            try await structuredClient.generateStructured(
                images: [
                    ImageInput(data: originalUpload.data, mimeType: originalUpload.mimeType),
                    judgeCandidateInput
                ],
                prompt: judgePrompt,
                schema: PoseJudgeSchema.jsonSchema,
                responseType: PoseJudge.self,
                apiKey: apiKey,
                route: route
            )
        }

        try await validateActive()

        let validatedJudge: PoseJudge
        do {
            validatedJudge = try PoseJudgeSchema.validate(rawJudge)
        } catch {
            throw AIError.structuredResponseInvalid
        }

        let finalReport = PoseFidelityEvaluator.evaluate(
            original: originalAnalyzed,
            candidate: candAnalyzed,
            intent: intent,
            target: targetSkeleton,
            plan: plan,
            proposalIndex: proposalIndex,
            judge: validatedJudge
        )

        guard finalReport.isAccepted else {
            return .rejected(
                PoseCandidateRejection(
                    proposalIndex: proposalIndex,
                    hardRejects: finalReport.hardRejects,
                    judgeRejectReasons: validatedJudge.rejectReasons
                )
            )
        }

        try await validateActive()

        let candidateID = UUID()
        let stored = try candidateStore.saveCandidate(
            runID: runID,
            candidateID: candidateID,
            proposalIndex: proposalIndex,
            photoID: photoID,
            intent: intent,
            originalFilename: originalFilename,
            originalDigest: originalDigest,
            masterEnabled: masterEnabled,
            options: options,
            route: route,
            pngData: composited.pngData
        )

        let rankingScore = computeRankingScore(
            localReport: localReport,
            finalReport: finalReport,
            judge: validatedJudge
        )

        let candidate = PoseCandidate(
            id: candidateID,
            proposalIndex: proposalIndex,
            proposal: proposal,
            fidelityReport: finalReport,
            judge: validatedJudge,
            rankingScore: rankingScore,
            isRecommended: false,
            didCompositeAlignedFace: composited.didCompositeFace,
            thumbnail: stored.thumbnail,
            outputDimensions: composited.outputDimensions
        )
        return .accepted(candidate)
    }

    // MARK: - Helpers

    private static func performStageRequest<T>(
        _ stage: PosePipelineStage,
        operation: () async throws -> T
    ) async throws -> T {
        let context = GeminiHTTPTransport.RequestRejectionContext()
        do {
            return try await GeminiHTTPTransport.$currentRejectionContext.withValue(context) {
                try await operation()
            }
        } catch {
            throw wrapRequestError(
                error,
                stage: stage,
                rejectionDetail: context.detail
            )
        }
    }

    private static func wrapRequestError(
        _ error: any Error,
        stage: PosePipelineStage,
        rejectionDetail: GeminiRequestRejectionDetail?
    ) -> any Error {
        if error is CancellationError {
            return error
        }
        if let stageError = error as? PosePipelineStageError {
            return stageError
        }
        if let aiError = error as? AIError {
            switch aiError {
            case .cancelled, .settingsChanged, .consentRequired, .budgetExceeded, .routeUnavailable:
                return aiError
            default:
                return PosePipelineStageError(
                    stage: stage,
                    aiError: aiError,
                    rejectionDetail: rejectionDetail,
                    underlyingError: aiError
                )
            }
        }
        return PosePipelineStageError(
            stage: stage,
            aiError: nil,
            rejectionDetail: nil,
            underlyingError: error
        )
    }

    private static func hasObservableArrangeTarget(
        target: PoseTargetSkeleton,
        originalBody: AnalyzedBodyPose,
        aspectRatio: Double
    ) -> Bool {
        let origJoints = originalBody.confidentJoints()
        let sMid = midpoint(origJoints[.leftShoulder]?.location, origJoints[.rightShoulder]?.location)
            ?? origJoints[.neck]?.location
        let hMid = midpoint(origJoints[.leftHip]?.location, origJoints[.rightHip]?.location)
            ?? origJoints[.root]?.location
        let torsoScale: Double = {
            if let sMid, let hMid {
                return max(hypot(Double(sMid.x - hMid.x) * aspectRatio, Double(sMid.y - hMid.y)), 0.05)
            }
            return 0.25
        }()

        var maxIntended = 0.0
        var compared = 0
        for joint in target.movableJoints {
            guard let tgt = target.joints[joint],
                  let orig = target.originalJoints[joint] ?? origJoints[joint]?.location else {
                continue
            }
            let d = hypot(Double(tgt.x - orig.x) * aspectRatio, Double(tgt.y - orig.y)) / torsoScale
            maxIntended = max(maxIntended, d)
            compared += 1
        }
        return compared >= 1 && maxIntended >= PoseFidelityEvaluator.minObservableArrangeIntendedMove
    }

    private static func midpoint(_ a: CGPoint?, _ b: CGPoint?) -> CGPoint? {
        guard let a, let b else { return nil }
        return CGPoint(x: (a.x + b.x) * 0.5, y: (a.y + b.y) * 0.5)
    }

    private static func guideRenderSize(for dimensions: ImageDimensions) -> CGSize {
        let w = max(1, dimensions.width)
        let h = max(1, dimensions.height)
        let longEdge = max(w, h)
        if longEdge <= maxGuideLongEdge {
            return CGSize(width: w, height: h)
        }
        let scale = Double(maxGuideLongEdge) / Double(longEdge)
        return CGSize(
            width: max(1.0, round(Double(w) * scale)),
            height: max(1.0, round(Double(h) * scale))
        )
    }

    private static func computeRankingScore(
        localReport: PoseFidelityReport,
        finalReport: PoseFidelityReport,
        judge: PoseJudge
    ) -> Double {
        let achievementFactor = finalReport.metrics.body.arrangeHasObservableTarget
            ? (finalReport.metrics.body.arrangeAchievement ?? localReport.heuristicScore)
            : localReport.heuristicScore
        let localComponent = localReport.heuristicScore * 0.75 + achievementFactor * 0.25
        let judgeComponent = judge.heuristicPassFraction * 0.60 + judge.confidence * 0.40
        return min(max(localComponent * 0.65 + judgeComponent * 0.35, 0.0), 1.0)
    }
}
