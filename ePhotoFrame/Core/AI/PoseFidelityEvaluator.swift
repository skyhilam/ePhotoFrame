import CoreGraphics
import Foundation
import simd
import Vision

/// 供保真驗收與局部臉部合成使用的直立影像與本機分析配對輸入。
public struct PoseAnalyzedImage: Sendable {
    public let analysis: PoseBodyAnalysis
    public let image: UprightRGBAImage

    public init(analysis: PoseBodyAnalysis, image: UprightRGBAImage) {
        self.analysis = analysis
        self.image = image
    }
}

/// 本機保真驗收器的具體硬拒原因（有限 enum；任何一項觸發即一票否決）。
public enum PoseFidelityHardReject: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case missingSubjectOrLandmarks = "missing_subject_or_landmarks"
    case multipleSubjectsDetected = "multiple_subjects_detected"
    case facePoseOutOfRange = "face_pose_out_of_range"
    case faceAlignmentResidualTooHigh = "face_alignment_residual_too_high"
    case faceAppearanceMismatch = "face_appearance_mismatch"
    case expressionDrift = "expression_drift"
    case gazeDrift = "gaze_drift"
    case headBodyRatioDistorted = "head_body_ratio_distorted"
    case neckLengthDistorted = "neck_length_distorted"
    case limbProportionDistorted = "limb_proportion_distorted"
    case bodyShapeChanged = "body_shape_changed"
    case handMalformed = "hand_malformed"
    case feetNotGrounded = "feet_not_grounded"
    case supportContactLost = "support_contact_lost"
    case centerOfMassUnbalanced = "center_of_mass_unbalanced"
    case poseUnchanged = "pose_unchanged"
    case colorOnlyEdit = "color_only_edit"
    case cropOnlyEdit = "crop_only_edit"
    case poseNotImproved = "pose_not_improved"
    case backgroundRegistrationFailed = "background_registration_failed"
    case backgroundStructureDistorted = "background_structure_distorted"
    case lightingOrShadowMismatch = "lighting_or_shadow_mismatch"
    case heldObjectOrClothingBroken = "held_object_or_clothing_broken"
    case occlusionFillArtifact = "occlusion_fill_artifact"
    case lowJudgeConfidence = "low_judge_confidence"
}

/// 經由眼中心、鼻尖與嘴角相似變換對齊標準臉框後的臉部保真量測（僅為啟發式指標，非 ArcFace 或生物特徵辨識）。
public struct FaceFidelityMetrics: Equatable, Sendable {
    public let available: Bool
    public let alignmentScale: Double
    public let rollDeltaDegrees: Double
    public let yawDeltaDegrees: Double?
    public let pitchDeltaDegrees: Double?
    public let procrustesResidual: Double
    public let localHOGSimilarity: Double
    public let minRegionHOGSimilarity: Double
    public let localNCCSimilarity: Double
    public let minRegionNCCSimilarity: Double
    public let mouthAspectRatioDelta: Double
    public let eyeOpennessDelta: Double
    public let mouthCornerHeightDelta: Double
    public let eyebrowHeightDelta: Double
    public let gazeShiftNormalized: Double?
    public let faceCenterShiftNormalized: Double
    /// 啟發式臉部綜合評分（0...1），僅供候選排序參考，非 ArcFace 生物辨識分數。
    public let heuristicFaceScore: Double
    public let passesAllChecks: Bool

    public init(
        available: Bool,
        alignmentScale: Double,
        rollDeltaDegrees: Double,
        yawDeltaDegrees: Double?,
        pitchDeltaDegrees: Double?,
        procrustesResidual: Double,
        localHOGSimilarity: Double,
        minRegionHOGSimilarity: Double,
        localNCCSimilarity: Double,
        minRegionNCCSimilarity: Double,
        mouthAspectRatioDelta: Double,
        eyeOpennessDelta: Double,
        mouthCornerHeightDelta: Double,
        eyebrowHeightDelta: Double,
        gazeShiftNormalized: Double?,
        faceCenterShiftNormalized: Double,
        heuristicFaceScore: Double,
        passesAllChecks: Bool
    ) {
        self.available = available
        self.alignmentScale = alignmentScale
        self.rollDeltaDegrees = rollDeltaDegrees
        self.yawDeltaDegrees = yawDeltaDegrees
        self.pitchDeltaDegrees = pitchDeltaDegrees
        self.procrustesResidual = procrustesResidual
        self.localHOGSimilarity = localHOGSimilarity
        self.minRegionHOGSimilarity = minRegionHOGSimilarity
        self.localNCCSimilarity = localNCCSimilarity
        self.minRegionNCCSimilarity = minRegionNCCSimilarity
        self.mouthAspectRatioDelta = mouthAspectRatioDelta
        self.eyeOpennessDelta = eyeOpennessDelta
        self.mouthCornerHeightDelta = mouthCornerHeightDelta
        self.eyebrowHeightDelta = eyebrowHeightDelta
        self.gazeShiftNormalized = gazeShiftNormalized
        self.faceCenterShiftNormalized = faceCenterShiftNormalized
        self.heuristicFaceScore = heuristicFaceScore
        self.passesAllChecks = passesAllChecks
    }
}

/// 全身比例、手部、接地、支撐點、重心與動作改善之啟發式量測指標（非臨床或 3D 骨架量測）。
public struct BodyFidelityMetrics: Equatable, Sendable {
    public let headToBodyRatioChange: Double
    public let neckLengthRatioChange: Double
    public let maxLimbBoneRatioChange: Double
    public let torsoWidthRatioChange: Double?
    public let originalFingerCount: Int?
    public let candidateFingerCount: Int?
    public let maxAnkleGroundLift: Double
    public let maxSupportContactDrift: Double
    public let centerOfMassOffsetOutsideSupport: Double
    public let movableJointDisplacement: Double
    public let maxBoneAngleChangeDegrees: Double
    public let internalProcrustesPoseChange: Double
    public let globalColorShift: Double
    public let globalFrameScaleChange: Double
    public let globalFrameShift: Double
    public let postureOriginalShoulderTiltDegrees: Double?
    public let postureCandidateShoulderTiltDegrees: Double?
    public let postureOriginalHeadForwardRatio: Double?
    public let postureCandidateHeadForwardRatio: Double?
    public let postureOriginalTorsoLeanDegrees: Double?
    public let postureCandidateTorsoLeanDegrees: Double?
    public let postureCameraTiltOvercorrected: Bool
    public let arrangeJointError: PoseJointError?
    public let arrangeHasObservableTarget: Bool
    public let arrangeAchievement: Double?
    /// 啟發式全身幾何與動作評分（0...1），僅供硬拒後參考排序，非美學或醫學認證。
    public let heuristicBodyScore: Double

    public init(
        headToBodyRatioChange: Double,
        neckLengthRatioChange: Double,
        maxLimbBoneRatioChange: Double,
        torsoWidthRatioChange: Double?,
        originalFingerCount: Int?,
        candidateFingerCount: Int?,
        maxAnkleGroundLift: Double,
        maxSupportContactDrift: Double,
        centerOfMassOffsetOutsideSupport: Double,
        movableJointDisplacement: Double,
        maxBoneAngleChangeDegrees: Double,
        internalProcrustesPoseChange: Double,
        globalColorShift: Double,
        globalFrameScaleChange: Double,
        globalFrameShift: Double,
        postureOriginalShoulderTiltDegrees: Double?,
        postureCandidateShoulderTiltDegrees: Double?,
        postureOriginalHeadForwardRatio: Double?,
        postureCandidateHeadForwardRatio: Double?,
        postureOriginalTorsoLeanDegrees: Double?,
        postureCandidateTorsoLeanDegrees: Double?,
        postureCameraTiltOvercorrected: Bool,
        arrangeJointError: PoseJointError?,
        arrangeHasObservableTarget: Bool,
        arrangeAchievement: Double?,
        heuristicBodyScore: Double
    ) {
        self.headToBodyRatioChange = headToBodyRatioChange
        self.neckLengthRatioChange = neckLengthRatioChange
        self.maxLimbBoneRatioChange = maxLimbBoneRatioChange
        self.torsoWidthRatioChange = torsoWidthRatioChange
        self.originalFingerCount = originalFingerCount
        self.candidateFingerCount = candidateFingerCount
        self.maxAnkleGroundLift = maxAnkleGroundLift
        self.maxSupportContactDrift = maxSupportContactDrift
        self.centerOfMassOffsetOutsideSupport = centerOfMassOffsetOutsideSupport
        self.movableJointDisplacement = movableJointDisplacement
        self.maxBoneAngleChangeDegrees = maxBoneAngleChangeDegrees
        self.internalProcrustesPoseChange = internalProcrustesPoseChange
        self.globalColorShift = globalColorShift
        self.globalFrameScaleChange = globalFrameScaleChange
        self.globalFrameShift = globalFrameShift
        self.postureOriginalShoulderTiltDegrees = postureOriginalShoulderTiltDegrees
        self.postureCandidateShoulderTiltDegrees = postureCandidateShoulderTiltDegrees
        self.postureOriginalHeadForwardRatio = postureOriginalHeadForwardRatio
        self.postureCandidateHeadForwardRatio = postureCandidateHeadForwardRatio
        self.postureOriginalTorsoLeanDegrees = postureOriginalTorsoLeanDegrees
        self.postureCandidateTorsoLeanDegrees = postureCandidateTorsoLeanDegrees
        self.postureCameraTiltOvercorrected = postureCameraTiltOvercorrected
        self.arrangeJointError = arrangeJointError
        self.arrangeHasObservableTarget = arrangeHasObservableTarget
        self.arrangeAchievement = arrangeAchievement
        self.heuristicBodyScore = heuristicBodyScore
    }
}

/// 經單應性背景對齊與人物／遮擋聯集分區後之保留區結構與直線邊緣一致性啟發式指標。
public struct BackgroundFidelityMetrics: Equatable, Sendable {
    public let usedHomographyRegistration: Bool
    public let homographyTranslationNormalized: Double
    public let homographyScaleChange: Double
    public let homographyRotationDegrees: Double
    public let editableAreaFraction: Double
    public let preservedAreaFraction: Double
    public let preservedGridSSIM: Double
    public let preservedMinCellSSIM: Double
    public let preservedMaxCellColorDelta: Double
    public let preservedAlteredCellFraction: Double
    public let straightLineOrientationConsistency: Double
    /// 啟發式背景保留區評分（0...1），僅供硬拒後參考排序。
    public let heuristicBackgroundScore: Double

    public init(
        usedHomographyRegistration: Bool,
        homographyTranslationNormalized: Double,
        homographyScaleChange: Double,
        homographyRotationDegrees: Double,
        editableAreaFraction: Double,
        preservedAreaFraction: Double,
        preservedGridSSIM: Double,
        preservedMinCellSSIM: Double,
        preservedMaxCellColorDelta: Double,
        preservedAlteredCellFraction: Double,
        straightLineOrientationConsistency: Double,
        heuristicBackgroundScore: Double
    ) {
        self.usedHomographyRegistration = usedHomographyRegistration
        self.homographyTranslationNormalized = homographyTranslationNormalized
        self.homographyScaleChange = homographyScaleChange
        self.homographyRotationDegrees = homographyRotationDegrees
        self.editableAreaFraction = editableAreaFraction
        self.preservedAreaFraction = preservedAreaFraction
        self.preservedGridSSIM = preservedGridSSIM
        self.preservedMinCellSSIM = preservedMinCellSSIM
        self.preservedMaxCellColorDelta = preservedMaxCellColorDelta
        self.preservedAlteredCellFraction = preservedAlteredCellFraction
        self.straightLineOrientationConsistency = straightLineOrientationConsistency
        self.heuristicBackgroundScore = heuristicBackgroundScore
    }
}

/// 保真驗收器彙總的各分項啟發式量測指標。
/// 所有分數皆為本機幾何與像素之啟發式計算結果，絕不代表 ArcFace 身份辨識或美學評審模型。
public struct PoseFidelityMetrics: Equatable, Sendable {
    public let face: FaceFidelityMetrics
    public let body: BodyFidelityMetrics
    public let background: BackgroundFidelityMetrics
    public let judgeConfidence: Double?
    /// 啟發式各分項加權分數（0...1），不保證跨檔位絕對可比，亦非美學或生物特徵分數。
    public let heuristicOverallScore: Double

    public init(
        face: FaceFidelityMetrics,
        body: BodyFidelityMetrics,
        background: BackgroundFidelityMetrics,
        judgeConfidence: Double?,
        heuristicOverallScore: Double
    ) {
        self.face = face
        self.body = body
        self.background = background
        self.judgeConfidence = judgeConfidence
        self.heuristicOverallScore = heuristicOverallScore
    }
}

/// 本機保真驗收報告：先依 `hardRejects` 一票否決，再以啟發式 `heuristicScore` 排列。
/// 當 `isAccepted == false` 時，`heuristicScore` 固定為 `0.0`，避免未通過保真門檻的候選排在前面。
/// 所有評分皆為啟發式指標（非 ArcFace 或美學模型）。
public struct PoseFidelityReport: Equatable, Sendable {
    public let intent: PoseIntent
    public let hardRejects: [PoseFidelityHardReject]
    public let metrics: PoseFidelityMetrics
    /// 啟發式總分（0...1）；未通過任何硬拒門檻時為 `0.0`。僅供排序，非 ArcFace 或美學驗證。
    public let heuristicScore: Double

    public var isAccepted: Bool {
        hardRejects.isEmpty
    }

    public init(
        intent: PoseIntent,
        hardRejects: [PoseFidelityHardReject],
        metrics: PoseFidelityMetrics,
        heuristicScore: Double
    ) {
        self.intent = intent
        self.hardRejects = hardRejects
        self.metrics = metrics
        self.heuristicScore = heuristicScore
    }
}

/// 本機多維度保真與姿態改善驗收器。
/// 負責獨立執行臉部 landmarks 對齊外觀／幾何／表情／視線檢查、全身比例與支撐點連續性檢查、
/// 以及背景單應性對齊後之保留區格網結構與直線方向一致性檢查。
/// 所有產出分數皆為啟發式指標（絕不虛稱 ArcFace 或美學驗證）。
public enum PoseFidelityEvaluator {
    // MARK: - Tuned Heuristic Thresholds

    public static let maxAllowedHeadRollDegrees: Double = 10.0
    public static let maxAllowedHeadYawPitchDeltaDegrees: Double = 12.0
    public static let maxAllowedProcrustesResidual: Double = 0.14
    public static let minFaceLocalHOGSimilarity: Double = 0.72
    public static let minFaceRegionHOGSimilarity: Double = 0.50
    public static let minFaceLocalNCCSimilarity: Double = 0.65
    public static let minFaceRegionNCCSimilarity: Double = 0.40
    public static let maxMouthAspectRatioDelta: Double = 0.10
    public static let maxEyeOpennessDelta: Double = 0.12
    public static let maxMouthCornerHeightDelta: Double = 0.08
    public static let maxEyebrowHeightDelta: Double = 0.10
    public static let maxGazeShiftNormalized: Double = 0.18

    public static let maxHeadBodyRatioChange: Double = 0.28
    public static let maxNeckLengthRatioChange: Double = 0.36
    public static let maxLimbBoneRatioChange: Double = 0.42
    public static let maxPostureTorsoShrinkRatio: Double = 0.15

    public static let minArrangeAchievement: Double = 0.35
    public static let maxArrangeFixedDrift: Double = 0.12
    public static let maxArrangeSingleFixedDrift: Double = 0.18
    public static let minObservableArrangeIntendedMove: Double = 0.025
    public static let minJudgeConfidence: Double = 0.50

    static let canonicalFaceSize: Int = 128
    static let canonicalInterOcularDistance: Double = 40.0
    private static let backgroundEvalMaxLongEdge: Int = 256
    private static let registrationMaxLongEdge: Int = 1024

    // MARK: - Public Entry Points

    /// 針對指定意圖與規劃／目標骨架，對單一候選結果進行本機一票否決驗收與啟發式評分。
    public static func evaluate(
        original: PoseAnalyzedImage,
        candidate: PoseAnalyzedImage,
        intent: PoseIntent,
        target: PoseTargetSkeleton? = nil,
        plan: PosePlan? = nil,
        proposalIndex: Int = 0,
        judge: PoseJudge? = nil
    ) -> PoseFidelityReport {
        var rejects: [PoseFidelityHardReject] = []
        func addReject(_ r: PoseFidelityHardReject) {
            if !rejects.contains(r) {
                rejects.append(r)
            }
        }

        // 0. 主體存在與多人檢查
        let origFace = original.analysis.primaryFace
        let origBody = original.analysis.primaryBody
        let candFace = candidate.analysis.primaryFace
        let candBody = candidate.analysis.primaryBody

        if hasCloseAdditionalPerson(candidate.analysis, relativeTo: original.analysis) {
            addReject(.multipleSubjectsDetected)
        }

        // 1. 臉部對齊、外觀（HOG+NCC）、幾何殘差、表情、視線與姿態角
        let faceMetrics = evaluateFace(
            originalAnalysis: original.analysis,
            originalImage: original.image,
            candidateFace: candFace,
            candidateImage: candidate.image,
            candidateFullDimensions: candidate.image.dimensions,
            candidatePixelOffset: .zero,
            rejectCollector: addReject
        )

        if origBody == nil || candBody == nil || origFace == nil || candFace == nil {
            addReject(.missingSubjectOrLandmarks)
        }

        // 2. 背景對齊（VNHomographicImageRegistrationRequest）與保留區結構／直線邊緣檢查
        let backgroundContext = evaluateBackground(
            original: original,
            candidate: candidate,
            intent: intent,
            plan: plan,
            proposalIndex: proposalIndex,
            rejectCollector: addReject
        )

        // 3. 全身比例、手部、支撐點、接地、重心與動作改善檢查
        let bodyMetrics = evaluateBody(
            original: original,
            candidate: candidate,
            intent: intent,
            target: target,
            plan: plan,
            proposalIndex: proposalIndex,
            sceneMapping: backgroundContext.candidateToOriginalScene,
            backgroundChangedRatio: backgroundContext.metrics.homographyTranslationNormalized + backgroundContext.metrics.homographyScaleChange,
            rejectCollector: addReject
        )

        // 4. 若提供多模態視覺驗收（PoseJudge），納入其硬性拒收門檻
        if let judge {
            applyJudgeGates(judge, rejectCollector: addReject)
        }

        let judgeFactor = judge.map { min(max($0.confidence, 0.0), 1.0) } ?? 1.0
        let rawHeuristic = (
            faceMetrics.heuristicFaceScore * 0.40 +
            bodyMetrics.heuristicBodyScore * 0.35 +
            backgroundContext.metrics.heuristicBackgroundScore * 0.25
        ) * (0.75 + 0.25 * judgeFactor)
        let boundedHeuristic = min(max(rawHeuristic, 0.0), 1.0)

        let metrics = PoseFidelityMetrics(
            face: faceMetrics,
            body: bodyMetrics,
            background: backgroundContext.metrics,
            judgeConfidence: judge?.confidence,
            heuristicOverallScore: boundedHeuristic
        )

        let finalScore = rejects.isEmpty ? boundedHeuristic : 0.0
        return PoseFidelityReport(
            intent: intent,
            hardRejects: rejects,
            metrics: metrics,
            heuristicScore: finalScore
        )
    }

    /// 便利多載：接受 `(analysis, image)` tuple 輸入進行本機驗收。
    public static func evaluate(
        original: (analysis: PoseBodyAnalysis, image: UprightRGBAImage),
        candidate: (analysis: PoseBodyAnalysis, image: UprightRGBAImage),
        intent: PoseIntent,
        target: PoseTargetSkeleton? = nil,
        plan: PosePlan? = nil,
        proposalIndex: Int = 0,
        judge: PoseJudge? = nil
    ) -> PoseFidelityReport {
        evaluate(
            original: PoseAnalyzedImage(analysis: original.analysis, image: original.image),
            candidate: PoseAnalyzedImage(analysis: candidate.analysis, image: candidate.image),
            intent: intent,
            target: target,
            plan: plan,
            proposalIndex: proposalIndex,
            judge: judge
        )
    }

    // MARK: - Step 2: Face Fidelity Evaluation

    /// 獨立執行第 2 點臉部保真驗證（亦供 `AlignedFaceCompositor` 於局部合成後重跑臉部指標）。
    public static func evaluateFace(
        originalAnalysis: PoseBodyAnalysis,
        originalImage: UprightRGBAImage,
        candidateFace: AnalyzedFace?,
        candidateImage: UprightRGBAImage,
        candidateFullDimensions: ImageDimensions? = nil,
        candidatePixelOffset: CGPoint = .zero
    ) -> FaceFidelityMetrics {
        var rejects: [PoseFidelityHardReject] = []
        return evaluateFace(
            originalAnalysis: originalAnalysis,
            originalImage: originalImage,
            candidateFace: candidateFace,
            candidateImage: candidateImage,
            candidateFullDimensions: candidateFullDimensions ?? candidateImage.dimensions,
            candidatePixelOffset: candidatePixelOffset,
            rejectCollector: { r in
                if !rejects.contains(r) { rejects.append(r) }
            }
        )
    }

    private static func evaluateFace(
        originalAnalysis: PoseBodyAnalysis,
        originalImage: UprightRGBAImage,
        candidateFace: AnalyzedFace?,
        candidateImage: UprightRGBAImage,
        candidateFullDimensions: ImageDimensions,
        candidatePixelOffset: CGPoint,
        rejectCollector: (PoseFidelityHardReject) -> Void
    ) -> FaceFidelityMetrics {
        guard let origFace = originalAnalysis.primaryFace,
              let candFace = candidateFace,
              let origLandmarks = origFace.landmarks,
              let candLandmarks = candFace.landmarks,
              origLandmarks.hasCoreFacialRegions,
              candLandmarks.hasCoreFacialRegions,
              let origAnchors = extractFaceAnchors(
                  from: origLandmarks,
                  width: Double(originalImage.width),
                  height: Double(originalImage.height)
              ),
              let candAnchors = extractFaceAnchors(
                  from: candLandmarks,
                  width: Double(candidateFullDimensions.width),
                  height: Double(candidateFullDimensions.height)
              ) else {
            rejectCollector(.missingSubjectOrLandmarks)
            return FaceFidelityMetrics(
                available: false,
                alignmentScale: 1.0,
                rollDeltaDegrees: 0.0,
                yawDeltaDegrees: nil,
                pitchDeltaDegrees: nil,
                procrustesResidual: 1.0,
                localHOGSimilarity: 0.0,
                minRegionHOGSimilarity: 0.0,
                localNCCSimilarity: 0.0,
                minRegionNCCSimilarity: 0.0,
                mouthAspectRatioDelta: 1.0,
                eyeOpennessDelta: 1.0,
                mouthCornerHeightDelta: 1.0,
                eyebrowHeightDelta: 1.0,
                gazeShiftNormalized: nil,
                faceCenterShiftNormalized: 0.0,
                heuristicFaceScore: 0.0,
                passesAllChecks: false
            )
        }

        // 將 candidate anchor 座標從全圖像素平移到傳入緩衝區（全圖或局部裁切）像素座標
        let candAnchorsInBuffer = FaceAnchors(
            leftEye: Vec2(candAnchors.leftEye.x - Double(candidatePixelOffset.x), candAnchors.leftEye.y - Double(candidatePixelOffset.y)),
            rightEye: Vec2(candAnchors.rightEye.x - Double(candidatePixelOffset.x), candAnchors.rightEye.y - Double(candidatePixelOffset.y)),
            noseTip: Vec2(candAnchors.noseTip.x - Double(candidatePixelOffset.x), candAnchors.noseTip.y - Double(candidatePixelOffset.y)),
            mouthLeft: Vec2(candAnchors.mouthLeft.x - Double(candidatePixelOffset.x), candAnchors.mouthLeft.y - Double(candidatePixelOffset.y)),
            mouthRight: Vec2(candAnchors.mouthRight.x - Double(candidatePixelOffset.x), candAnchors.mouthRight.y - Double(candidatePixelOffset.y))
        )

        guard let origToCanonical = fitSimilarityTransform(
                  from: origAnchors.asArray,
                  to: canonicalFaceAnchors
              ),
              let candToCanonical = fitSimilarityTransform(
                  from: candAnchorsInBuffer.asArray,
                  to: canonicalFaceAnchors
              ) else {
            rejectCollector(.missingSubjectOrLandmarks)
            return FaceFidelityMetrics(
                available: false,
                alignmentScale: 1.0,
                rollDeltaDegrees: 0.0,
                yawDeltaDegrees: nil,
                pitchDeltaDegrees: nil,
                procrustesResidual: 1.0,
                localHOGSimilarity: 0.0,
                minRegionHOGSimilarity: 0.0,
                localNCCSimilarity: 0.0,
                minRegionNCCSimilarity: 0.0,
                mouthAspectRatioDelta: 1.0,
                eyeOpennessDelta: 1.0,
                mouthCornerHeightDelta: 1.0,
                eyebrowHeightDelta: 1.0,
                gazeShiftNormalized: nil,
                faceCenterShiftNormalized: 0.0,
                heuristicFaceScore: 0.0,
                passesAllChecks: false
            )
        }

        var localFaceFailed = false
        func flagFace(_ r: PoseFidelityHardReject) {
            localFaceFailed = true
            rejectCollector(r)
        }

        // 1. 頭部姿態角變化檢查（容許平移，roll ≤ 10°、yaw/pitch ≤ 12°）
        let origEyeAngle = atan2(-(origAnchors.rightEye.y - origAnchors.leftEye.y), origAnchors.rightEye.x - origAnchors.leftEye.x) * 180.0 / .pi
        let candEyeAngle = atan2(-(candAnchors.rightEye.y - candAnchors.leftEye.y), candAnchors.rightEye.x - candAnchors.leftEye.x) * 180.0 / .pi
        let landmarkRollDelta = abs(angleDeltaDegrees(candEyeAngle, origEyeAngle))
        let metadataRollDelta: Double? = {
            guard let r0 = origFace.roll, let r1 = candFace.roll, r0.isFinite, r1.isFinite else { return nil }
            return abs(angleDeltaDegrees(r1 * 180.0 / .pi, r0 * 180.0 / .pi))
        }()
        let rollDelta = max(landmarkRollDelta, metadataRollDelta ?? 0.0)

        let yawDelta: Double? = {
            guard let y0 = origFace.yaw, let y1 = candFace.yaw, y0.isFinite, y1.isFinite else { return nil }
            return abs(angleDeltaDegrees(y1 * 180.0 / .pi, y0 * 180.0 / .pi))
        }()
        let pitchDelta: Double? = {
            guard let p0 = origFace.pitch, let p1 = candFace.pitch, p0.isFinite, p1.isFinite else { return nil }
            return abs(angleDeltaDegrees(p1 * 180.0 / .pi, p0 * 180.0 / .pi))
        }()

        if rollDelta > maxAllowedHeadRollDegrees + 0.25 ||
           (yawDelta ?? 0.0) > maxAllowedHeadYawPitchDeltaDegrees + 0.25 ||
           (pitchDelta ?? 0.0) > maxAllowedHeadYawPitchDeltaDegrees + 0.25 {
            flagFace(.facePoseOutOfRange)
        }

        // 2. Procrustes 對齊後之全部五官 landmark 幾何殘差
        let origCanonicalLandmarks = transformFaceLandmarks(
            origLandmarks,
            imageWidth: Double(originalImage.width),
            imageHeight: Double(originalImage.height),
            pixelOffset: .zero,
            using: origToCanonical
        )
        let candCanonicalLandmarks = transformFaceLandmarks(
            candLandmarks,
            imageWidth: Double(candidateFullDimensions.width),
            imageHeight: Double(candidateFullDimensions.height),
            pixelOffset: candidatePixelOffset,
            using: candToCanonical
        )

        let procrustesResidual = computeCanonicalLandmarkResidual(
            orig: origCanonicalLandmarks,
            cand: candCanonicalLandmarks
        )
        if procrustesResidual > maxAllowedProcrustesResidual {
            flagFace(.faceAlignmentResidualTooHigh)
        }

        // 3. 將原相與候選臉部依相似變換逆映射至 128×128 標準臉框，計算眼／鼻／嘴局部 HOG、ZNCC 與局部色彩一致性
        let origCanonicalPatch = warpFaceToCanonicalRGB(
            image: originalImage,
            forwardToCanonical: origToCanonical,
            size: canonicalFaceSize
        )
        let candCanonicalPatch = warpFaceToCanonicalRGB(
            image: candidateImage,
            forwardToCanonical: candToCanonical,
            size: canonicalFaceSize
        )

        let featureStats = compareCanonicalFaceRegions(
            original: origCanonicalPatch,
            candidate: candCanonicalPatch,
            size: canonicalFaceSize
        )
        if featureStats.meanHOG < minFaceLocalHOGSimilarity ||
           featureStats.minHOG < minFaceRegionHOGSimilarity ||
           featureStats.meanNCC < minFaceLocalNCCSimilarity ||
           featureStats.minNCC < minFaceRegionNCCSimilarity ||
           featureStats.maxRegionChromaShift > 0.16 {
            flagFace(.faceAppearanceMismatch)
        }

        // 4. 表情一致性：嘴寬高比、眼開合比、嘴角高度、眉高
        let origExpr = computeExpressionMetrics(origCanonicalLandmarks)
        let candExpr = computeExpressionMetrics(candCanonicalLandmarks)

        let marDelta = abs(origExpr.mouthAspectRatio - candExpr.mouthAspectRatio)
        let earDelta = max(
            abs(origExpr.leftEyeOpenness - candExpr.leftEyeOpenness),
            abs(origExpr.rightEyeOpenness - candExpr.rightEyeOpenness)
        )
        let mouthCornerDelta = max(
            abs(origExpr.mouthCornerLift - candExpr.mouthCornerLift),
            abs(origExpr.mouthVerticalDrop - candExpr.mouthVerticalDrop)
        )
        let browDelta: Double = {
            var diffs: [Double] = []
            if let o = origExpr.leftBrowHeight, let c = candExpr.leftBrowHeight {
                diffs.append(abs(o - c))
            }
            if let o = origExpr.rightBrowHeight, let c = candExpr.rightBrowHeight {
                diffs.append(abs(o - c))
            }
            return diffs.max() ?? 0.0
        }()

        if marDelta > maxMouthAspectRatioDelta ||
           earDelta > maxEyeOpennessDelta ||
           mouthCornerDelta > maxMouthCornerHeightDelta ||
           browDelta > maxEyebrowHeightDelta {
            flagFace(.expressionDrift)
        }

        // 5. 視線一致性：瞳孔相對眼輪廓之標準化位置
        let gazeCheck = computeGazeShift(orig: origCanonicalLandmarks, cand: candCanonicalLandmarks)
        if gazeCheck.missingExpectedPupil || (gazeCheck.maxShift ?? 0.0) > maxGazeShiftNormalized {
            flagFace(.gazeDrift)
        }

        let faceCenterShift = hypot(
            Double(candFace.boundingBox.midX - origFace.boundingBox.midX),
            Double(candFace.boundingBox.midY - origFace.boundingBox.midY)
        )

        let exprPenalty = min(
            1.0,
            max(
                marDelta / maxMouthAspectRatioDelta,
                max(earDelta / maxEyeOpennessDelta, max(mouthCornerDelta / maxMouthCornerHeightDelta, browDelta / maxEyebrowHeightDelta))
            ) * 0.35
        )
        let gazePenalty = min(1.0, (gazeCheck.maxShift ?? 0.0) / maxGazeShiftNormalized * 0.25)
        let residualScore = max(0.0, 1.0 - procrustesResidual / maxAllowedProcrustesResidual)
        let appearanceScore = 0.55 * featureStats.meanHOG + 0.45 * max(0.0, featureStats.meanNCC)
        let heuristicFaceScore = min(
            max(
                (0.55 * appearanceScore + 0.25 * residualScore + 0.20 * max(0.0, 1.0 - exprPenalty - gazePenalty)),
                0.0
            ),
            1.0
        )

        let alignmentScale = origToCanonical.scale / max(candToCanonical.scale, 1e-6)

        return FaceFidelityMetrics(
            available: true,
            alignmentScale: alignmentScale,
            rollDeltaDegrees: rollDelta,
            yawDeltaDegrees: yawDelta,
            pitchDeltaDegrees: pitchDelta,
            procrustesResidual: procrustesResidual,
            localHOGSimilarity: featureStats.meanHOG,
            minRegionHOGSimilarity: featureStats.minHOG,
            localNCCSimilarity: featureStats.meanNCC,
            minRegionNCCSimilarity: featureStats.minNCC,
            mouthAspectRatioDelta: marDelta,
            eyeOpennessDelta: earDelta,
            mouthCornerHeightDelta: mouthCornerDelta,
            eyebrowHeightDelta: browDelta,
            gazeShiftNormalized: gazeCheck.maxShift,
            faceCenterShiftNormalized: faceCenterShift,
            heuristicFaceScore: heuristicFaceScore,
            passesAllChecks: !localFaceFailed
        )
    }

    // MARK: - Step 2 Geometry & Texture Helpers

    static let canonicalFaceAnchors: [Vec2] = [
        Vec2(44.0, 48.0), // leftEye
        Vec2(84.0, 48.0), // rightEye
        Vec2(64.0, 72.0), // noseTip
        Vec2(46.0, 96.0), // mouthLeft
        Vec2(82.0, 96.0)  // mouthRight
    ]

    struct FaceAnchors {
        let leftEye: Vec2
        let rightEye: Vec2
        let noseTip: Vec2
        let mouthLeft: Vec2
        let mouthRight: Vec2

        var asArray: [Vec2] {
            [leftEye, rightEye, noseTip, mouthLeft, mouthRight]
        }
    }

    struct SimilarityTransform2D {
        let scale: Double
        let cosTheta: Double
        let sinTheta: Double
        let srcMean: Vec2
        let dstMean: Vec2

        func apply(_ p: Vec2) -> Vec2 {
            let d = p - srcMean
            return dstMean + Vec2(
                d.x * cosTheta - d.y * sinTheta,
                d.x * sinTheta + d.y * cosTheta
            ) * scale
        }

        func inverseApply(_ q: Vec2) -> Vec2 {
            let invScale = 1.0 / max(scale, 1e-9)
            let d = (q - dstMean) * invScale
            return srcMean + Vec2(
                d.x * cosTheta + d.y * sinTheta,
                -d.x * sinTheta + d.y * cosTheta
            )
        }
    }

    static func extractFaceAnchors(
        from landmarks: AnalyzedFaceLandmarks,
        width: Double,
        height: Double
    ) -> FaceAnchors? {
        func toPixel(_ pt: CGPoint) -> Vec2 {
            Vec2(Double(pt.x) * width, (1.0 - Double(pt.y)) * height)
        }
        func centroid(_ pts: [AnalyzedLandmarkPoint]) -> Vec2? {
            let valid = pts.filter { $0.location.x.isFinite && $0.location.y.isFinite }
            guard !valid.isEmpty else { return nil }
            let sum = valid.reduce(Vec2.zero) { acc, item in acc + toPixel(item.location) }
            return sum / Double(valid.count)
        }

        let leftEye = centroid(landmarks.leftEye) ?? centroid(landmarks.leftPupil)
        let rightEye = centroid(landmarks.rightEye) ?? centroid(landmarks.rightPupil)
        let noseTip = centroid(landmarks.nose) ?? landmarks.noseCrest.last.map { toPixel($0.location) }
        guard let leftEye, let rightEye, let noseTip else { return nil }

        let eyeVec = rightEye - leftEye
        guard eyeVec.length > 1.5 else { return nil }
        let eyeAxis = eyeVec.normalized

        let lipSource = !landmarks.outerLips.isEmpty ? landmarks.outerLips : landmarks.innerLips
        let lipPts = lipSource.filter { $0.location.x.isFinite && $0.location.y.isFinite }.map { toPixel($0.location) }
        guard lipPts.count >= 2 else { return nil }

        var minProj = Double.infinity
        var maxProj = -Double.infinity
        var mouthLeft = lipPts[0]
        var mouthRight = lipPts[0]
        for pt in lipPts {
            let proj = pt.x * eyeAxis.x + pt.y * eyeAxis.y
            if proj < minProj {
                minProj = proj
                mouthLeft = pt
            }
            if proj > maxProj {
                maxProj = proj
                mouthRight = pt
            }
        }
        guard (mouthRight - mouthLeft).length > 1.0 else { return nil }

        return FaceAnchors(
            leftEye: leftEye,
            rightEye: rightEye,
            noseTip: noseTip,
            mouthLeft: mouthLeft,
            mouthRight: mouthRight
        )
    }

    static func fitSimilarityTransform(from src: [Vec2], to dst: [Vec2]) -> SimilarityTransform2D? {
        guard src.count == dst.count, src.count >= 2 else { return nil }
        let n = Double(src.count)
        let muSrc = src.reduce(.zero, +) / n
        let muDst = dst.reduce(.zero, +) / n

        var varSrc = 0.0
        var dot = 0.0
        var det = 0.0
        for i in 0..<src.count {
            let ps = src[i] - muSrc
            let pd = dst[i] - muDst
            varSrc += ps.x * ps.x + ps.y * ps.y
            dot += ps.x * pd.x + ps.y * pd.y
            det += ps.x * pd.y - ps.y * pd.x
        }
        guard varSrc > 1e-9 else { return nil }
        let r = hypot(dot, det)
        guard r > 1e-9 else { return nil }
        let scale = r / varSrc
        guard scale.isFinite, scale > 1e-6 else { return nil }

        return SimilarityTransform2D(
            scale: scale,
            cosTheta: dot / r,
            sinTheta: det / r,
            srcMean: muSrc,
            dstMean: muDst
        )
    }

    private struct CanonicalFaceLandmarks {
        let leftEye: [Vec2]
        let rightEye: [Vec2]
        let leftPupil: [Vec2]
        let rightPupil: [Vec2]
        let leftEyebrow: [Vec2]
        let rightEyebrow: [Vec2]
        let nose: [Vec2]
        let noseCrest: [Vec2]
        let outerLips: [Vec2]
        let innerLips: [Vec2]
        let faceContour: [Vec2]
    }

    private static func transformFaceLandmarks(
        _ landmarks: AnalyzedFaceLandmarks,
        imageWidth: Double,
        imageHeight: Double,
        pixelOffset: CGPoint,
        using transform: SimilarityTransform2D
    ) -> CanonicalFaceLandmarks {
        func map(_ pts: [AnalyzedLandmarkPoint]) -> [Vec2] {
            pts.compactMap { pt in
                guard pt.location.x.isFinite, pt.location.y.isFinite else { return nil }
                let px = Double(pt.location.x) * imageWidth - Double(pixelOffset.x)
                let py = (1.0 - Double(pt.location.y)) * imageHeight - Double(pixelOffset.y)
                return transform.apply(Vec2(px, py))
            }
        }
        return CanonicalFaceLandmarks(
            leftEye: map(landmarks.leftEye),
            rightEye: map(landmarks.rightEye),
            leftPupil: map(landmarks.leftPupil),
            rightPupil: map(landmarks.rightPupil),
            leftEyebrow: map(landmarks.leftEyebrow),
            rightEyebrow: map(landmarks.rightEyebrow),
            nose: map(landmarks.nose),
            noseCrest: map(landmarks.noseCrest),
            outerLips: map(landmarks.outerLips),
            innerLips: map(landmarks.innerLips),
            faceContour: map(landmarks.faceContour)
        )
    }

    private static func computeCanonicalLandmarkResidual(
        orig: CanonicalFaceLandmarks,
        cand: CanonicalFaceLandmarks
    ) -> Double {
        let pairs: [([Vec2], [Vec2])] = [
            (orig.leftEye, cand.leftEye),
            (orig.rightEye, cand.rightEye),
            (orig.leftEyebrow, cand.leftEyebrow),
            (orig.rightEyebrow, cand.rightEyebrow),
            (orig.nose, cand.nose),
            (orig.noseCrest, cand.noseCrest),
            (orig.outerLips, cand.outerLips),
            (orig.faceContour, cand.faceContour)
        ]

        var sumSq = 0.0
        var count = 0
        for (a, b) in pairs where !a.isEmpty && !b.isEmpty {
            if a.count == b.count {
                for i in 0..<a.count {
                    let d = Vec2.distance(a[i], b[i]) / canonicalInterOcularDistance
                    sumSq += d * d
                    count += 1
                }
            } else {
                let sampleCount = min(8, max(a.count, b.count))
                for k in 0..<sampleCount {
                    let idxA = min(a.count - 1, (k * a.count) / sampleCount)
                    let idxB = min(b.count - 1, (k * b.count) / sampleCount)
                    let d = Vec2.distance(a[idxA], b[idxB]) / canonicalInterOcularDistance
                    sumSq += d * d
                    count += 1
                }
            }
        }
        guard count > 0 else { return 1.0 }
        return sqrt(sumSq / Double(count))
    }

    private struct CanonicalFacePatch {
        let luma: [Double]
        let cb: [Double]
        let cr: [Double]
    }

    private static func warpFaceToCanonicalRGB(
        image: UprightRGBAImage,
        forwardToCanonical: SimilarityTransform2D,
        size: Int
    ) -> CanonicalFacePatch {
        let count = size * size
        var luma = [Double](repeating: 0.0, count: count)
        var cb = [Double](repeating: 0.0, count: count)
        var cr = [Double](repeating: 0.0, count: count)
        let w = image.width
        let h = image.height
        let bpr = image.bytesPerRow
        guard w > 0, h > 0, bpr >= w * 4, image.rgbaBytes.count >= h * bpr else {
            return CanonicalFacePatch(luma: luma, cb: cb, cr: cr)
        }

        image.rgbaBytes.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for cy in 0..<size {
                for cx in 0..<size {
                    let srcPt = forwardToCanonical.inverseApply(Vec2(Double(cx) + 0.5, Double(cy) + 0.5))
                    let sx = min(max(srcPt.x - 0.5, 0.0), Double(w - 1))
                    let sy = min(max(srcPt.y - 0.5, 0.0), Double(h - 1))

                    let x0 = Int(floor(sx))
                    let y0 = Int(floor(sy))
                    let x1 = min(w - 1, x0 + 1)
                    let y1 = min(h - 1, y0 + 1)
                    let fx = sx - Double(x0)
                    let fy = sy - Double(y0)

                    func sampleChannel(_ ch: Int) -> Double {
                        let v00 = Double(ptr[y0 * bpr + x0 * 4 + ch])
                        let v10 = Double(ptr[y0 * bpr + x1 * 4 + ch])
                        let v01 = Double(ptr[y1 * bpr + x0 * 4 + ch])
                        let v11 = Double(ptr[y1 * bpr + x1 * 4 + ch])
                        let top = v00 + (v10 - v00) * fx
                        let bot = v01 + (v11 - v01) * fx
                        return (top + (bot - top) * fy) / 255.0
                    }

                    let r = sampleChannel(0)
                    let g = sampleChannel(1)
                    let b = sampleChannel(2)
                    let yVal = 0.299 * r + 0.587 * g + 0.114 * b
                    let idx = cy * size + cx
                    luma[idx] = yVal
                    cb[idx] = (b - yVal) * 0.564
                    cr[idx] = (r - yVal) * 0.713
                }
            }
        }
        return CanonicalFacePatch(luma: luma, cb: cb, cr: cr)
    }

    private struct RegionRect {
        let minX: Int
        let minY: Int
        let maxX: Int
        let maxY: Int
    }

    private static func compareCanonicalFaceRegions(
        original: CanonicalFacePatch,
        candidate: CanonicalFacePatch,
        size: Int
    ) -> (meanHOG: Double, minHOG: Double, meanNCC: Double, minNCC: Double, maxRegionChromaShift: Double) {
        let regions: [RegionRect] = [
            RegionRect(minX: 28, minY: 36, maxX: 60, maxY: 58),  // 左眼
            RegionRect(minX: 68, minY: 36, maxX: 100, maxY: 58), // 右眼
            RegionRect(minX: 50, minY: 54, maxX: 78, maxY: 82),  // 鼻
            RegionRect(minX: 38, minY: 84, maxX: 90, maxY: 108)  // 嘴
        ]

        var hogScores: [Double] = []
        var nccScores: [Double] = []
        var maxChromaShift = 0.0
        hogScores.reserveCapacity(regions.count)
        nccScores.reserveCapacity(regions.count)

        for region in regions {
            let ncc = regionZNCC(original.luma, candidate.luma, width: size, height: size, region: region)
            let hog = regionHOGCosine(original.luma, candidate.luma, width: size, height: size, region: region)
            let chromaShift = regionChromaDifference(original: original, candidate: candidate, width: size, height: size, region: region)
            hogScores.append(hog)
            nccScores.append(ncc)
            maxChromaShift = max(maxChromaShift, chromaShift)
        }

        let meanHOG = hogScores.reduce(0.0, +) / Double(hogScores.count)
        let minHOG = hogScores.min() ?? 0.0
        let meanNCC = nccScores.reduce(0.0, +) / Double(nccScores.count)
        let minNCC = nccScores.min() ?? 0.0
        return (meanHOG, minHOG, meanNCC, minNCC, maxChromaShift)
    }

    private static func regionChromaDifference(
        original: CanonicalFacePatch,
        candidate: CanonicalFacePatch,
        width: Int,
        height: Int,
        region: RegionRect
    ) -> Double {
        let x0 = max(0, region.minX)
        let x1 = min(width, region.maxX)
        let y0 = max(0, region.minY)
        let y1 = min(height, region.maxY)
        var sum = 0.0
        var count = 0
        for y in y0..<y1 {
            let row = y * width
            for x in x0..<x1 {
                let idx = row + x
                let dCb = abs(original.cb[idx] - candidate.cb[idx])
                let dCr = abs(original.cr[idx] - candidate.cr[idx])
                sum += hypot(dCb, dCr)
                count += 1
            }
        }
        return count > 0 ? (sum / Double(count)) : 0.0
    }

    private static func regionZNCC(
        _ a: [Double],
        _ b: [Double],
        width: Int,
        height: Int,
        region: RegionRect
    ) -> Double {
        let x0 = max(0, region.minX)
        let x1 = min(width, region.maxX)
        let y0 = max(0, region.minY)
        let y1 = min(height, region.maxY)
        var count = 0
        var sumA = 0.0
        var sumB = 0.0

        for y in y0..<y1 {
            let row = y * width
            for x in x0..<x1 {
                sumA += a[row + x]
                sumB += b[row + x]
                count += 1
            }
        }
        guard count > 0 else { return 0.0 }
        let meanA = sumA / Double(count)
        let meanB = sumB / Double(count)

        var cov = 0.0
        var varA = 0.0
        var varB = 0.0
        for y in y0..<y1 {
            let row = y * width
            for x in x0..<x1 {
                let da = a[row + x] - meanA
                let db = b[row + x] - meanB
                cov += da * db
                varA += da * da
                varB += db * db
            }
        }

        let eps = 1e-6
        if varA < eps && varB < eps {
            return max(0.0, 1.0 - abs(meanA - meanB) * 5.0)
        }
        guard varA >= eps, varB >= eps else {
            return 0.0
        }
        return min(max(cov / sqrt(varA * varB), -1.0), 1.0)
    }

    private static func regionHOGCosine(
        _ a: [Double],
        _ b: [Double],
        width: Int,
        height: Int,
        region: RegionRect
    ) -> Double {
        let descA = extractRegionHOG(a, width: width, height: height, region: region)
        let descB = extractRegionHOG(b, width: width, height: height, region: region)
        let energyA = descA.energy
        let energyB = descB.energy
        if energyA < 1e-4 && energyB < 1e-4 {
            return 1.0
        }
        if energyA < 1e-4 || energyB < 1e-4 {
            return 0.0
        }

        var dot = 0.0
        var normA = 0.0
        var normB = 0.0
        for i in 0..<descA.vector.count {
            let va = descA.vector[i]
            let vb = descB.vector[i]
            dot += va * vb
            normA += va * va
            normB += vb * vb
        }
        let denom = sqrt(normA * normB)
        guard denom > 1e-9 else { return 0.0 }
        return min(max(dot / denom, 0.0), 1.0)
    }

    private static func extractRegionHOG(
        _ luma: [Double],
        width: Int,
        height: Int,
        region: RegionRect
    ) -> (vector: [Double], energy: Double) {
        let bins = 9
        let cellsX = 2
        let cellsY = 2
        var hist = [Double](repeating: 0.0, count: cellsX * cellsY * bins)
        var totalEnergy = 0.0

        let x0 = max(1, region.minX)
        let x1 = min(width - 1, region.maxX)
        let y0 = max(1, region.minY)
        let y1 = min(height - 1, region.maxY)
        let regW = max(1, x1 - x0)
        let regH = max(1, y1 - y0)

        for y in y0..<y1 {
            let cy = min(cellsY - 1, ((y - y0) * cellsY) / regH)
            let row = y * width
            for x in x0..<x1 {
                let cx = min(cellsX - 1, ((x - x0) * cellsX) / regW)
                let gx = luma[row + x + 1] - luma[row + x - 1]
                let gy = luma[(y + 1) * width + x] - luma[(y - 1) * width + x]
                let mag = hypot(gx, gy)
                totalEnergy += mag
                guard mag > 1e-7 else { continue }

                var angle = atan2(gy, gx) * 180.0 / .pi
                if angle < 0 { angle += 180.0 }
                if angle >= 180.0 { angle -= 180.0 }

                let binFloat = (angle / 180.0) * Double(bins)
                let b0 = Int(floor(binFloat)) % bins
                let b1 = (b0 + 1) % bins
                let frac = binFloat - floor(binFloat)

                let cellBase = (cy * cellsX + cx) * bins
                hist[cellBase + b0] += mag * (1.0 - frac)
                hist[cellBase + b1] += mag * frac
            }
        }

        // 逐 cell L2 正規化，提升局部微光影變化下的穩定度
        for cellIdx in 0..<(cellsX * cellsY) {
            let base = cellIdx * bins
            var normSq = 0.0
            for b in 0..<bins {
                normSq += hist[base + b] * hist[base + b]
            }
            let norm = sqrt(normSq + 1e-8)
            for b in 0..<bins {
                hist[base + b] /= norm
            }
        }

        return (hist, totalEnergy)
    }

    private struct ExpressionMetrics {
        let mouthAspectRatio: Double
        let leftEyeOpenness: Double
        let rightEyeOpenness: Double
        let mouthCornerLift: Double
        let mouthVerticalDrop: Double
        let leftBrowHeight: Double?
        let rightBrowHeight: Double?
    }

    private static func computeExpressionMetrics(_ lm: CanonicalFaceLandmarks) -> ExpressionMetrics {
        func bbox(of pts: [Vec2]) -> (minX: Double, maxX: Double, minY: Double, maxY: Double)? {
            guard let first = pts.first else { return nil }
            var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
            for p in pts.dropFirst() {
                minX = min(minX, p.x)
                maxX = max(maxX, p.x)
                minY = min(minY, p.y)
                maxY = max(maxY, p.y)
            }
            return (minX, maxX, minY, maxY)
        }

        let lips = !lm.outerLips.isEmpty ? lm.outerLips : lm.innerLips
        let mouthMAR: Double
        let mouthCornerLift: Double
        let mouthVerticalDrop: Double

        if let mBox = bbox(of: lips) {
            let mW = max(mBox.maxX - mBox.minX, 1.0)
            let mH = max(0.0, mBox.maxY - mBox.minY)
            let innerH: Double = {
                guard let iBox = bbox(of: lm.innerLips) else { return mH }
                return max(mH, (iBox.maxY - iBox.minY) * 1.4)
            }()
            mouthMAR = (mH * 0.7 + innerH * 0.3) / mW

            let leftCorner = lips.min(by: { $0.x < $1.x }) ?? Vec2(mBox.minX, (mBox.minY + mBox.maxY) * 0.5)
            let rightCorner = lips.max(by: { $0.x < $1.x }) ?? Vec2(mBox.maxX, (mBox.minY + mBox.maxY) * 0.5)
            let cornersAvgY = (leftCorner.y + rightCorner.y) * 0.5
            let mouthMidY = (mBox.minY + mBox.maxY) * 0.5
            mouthCornerLift = (mouthMidY - cornersAvgY) / mW

            let noseY: Double = {
                if !lm.nose.isEmpty {
                    return lm.nose.map(\.y).reduce(0.0, +) / Double(lm.nose.count)
                }
                return lm.noseCrest.last?.y ?? canonicalFaceAnchors[2].y
            }()
            mouthVerticalDrop = (cornersAvgY - noseY) / canonicalInterOcularDistance
        } else {
            mouthMAR = 0.0
            mouthCornerLift = 0.0
            mouthVerticalDrop = 0.0
        }

        func eyeOpenness(_ pts: [Vec2]) -> Double {
            guard let b = bbox(of: pts) else { return 0.0 }
            let w = max(b.maxX - b.minX, 1.0)
            let h = max(0.0, b.maxY - b.minY)
            return h / w
        }

        let leftEAR = eyeOpenness(lm.leftEye)
        let rightEAR = eyeOpenness(lm.rightEye)

        func browHeight(eye: [Vec2], brow: [Vec2]) -> Double? {
            guard !eye.isEmpty, !brow.isEmpty else { return nil }
            let eyeY = eye.map(\.y).reduce(0.0, +) / Double(eye.count)
            let browY = brow.map(\.y).reduce(0.0, +) / Double(brow.count)
            return (eyeY - browY) / canonicalInterOcularDistance
        }

        return ExpressionMetrics(
            mouthAspectRatio: mouthMAR,
            leftEyeOpenness: leftEAR,
            rightEyeOpenness: rightEAR,
            mouthCornerLift: mouthCornerLift,
            mouthVerticalDrop: mouthVerticalDrop,
            leftBrowHeight: browHeight(eye: lm.leftEye, brow: lm.leftEyebrow),
            rightBrowHeight: browHeight(eye: lm.rightEye, brow: lm.rightEyebrow)
        )
    }

    private static func computeGazeShift(
        orig: CanonicalFaceLandmarks,
        cand: CanonicalFaceLandmarks
    ) -> (maxShift: Double?, missingExpectedPupil: Bool) {
        func relativePupil(eye: [Vec2], pupil: [Vec2]) -> Vec2? {
            guard eye.count >= 2, !pupil.isEmpty else { return nil }
            var minX = eye[0].x, maxX = eye[0].x, minY = eye[0].y, maxY = eye[0].y
            for p in eye.dropFirst() {
                minX = min(minX, p.x)
                maxX = max(maxX, p.x)
                minY = min(minY, p.y)
                maxY = max(maxY, p.y)
            }
            let pCenter = pupil.reduce(.zero, +) / Double(pupil.count)
            let w = max(maxX - minX, 1.0)
            let h = max(maxY - minY, 1.0)
            return Vec2((pCenter.x - minX) / w, (pCenter.y - minY) / h)
        }

        var shifts: [Double] = []
        var missingPupil = false

        let eyePairs: [(([Vec2], [Vec2]), ([Vec2], [Vec2]))] = [
            ((orig.leftEye, orig.leftPupil), (cand.leftEye, cand.leftPupil)),
            ((orig.rightEye, orig.rightPupil), (cand.rightEye, cand.rightPupil))
        ]
        for (oPair, cPair) in eyePairs {
            if let oRel = relativePupil(eye: oPair.0, pupil: oPair.1) {
                if let cRel = relativePupil(eye: cPair.0, pupil: cPair.1) {
                    shifts.append(Vec2.distance(oRel, cRel))
                } else {
                    missingPupil = true
                }
            }
        }
        return (shifts.max(), missingPupil)
    }

    // MARK: - Step 4: Background Registration, Partitioning & Structure Checks

    private struct BackgroundEvaluationContext {
        let metrics: BackgroundFidelityMetrics
        let candidateToOriginalScene: (CGPoint) -> CGPoint
    }

    private static func evaluateBackground(
        original: PoseAnalyzedImage,
        candidate: PoseAnalyzedImage,
        intent: PoseIntent,
        plan: PosePlan?,
        proposalIndex: Int,
        rejectCollector: (PoseFidelityHardReject) -> Void
    ) -> BackgroundEvaluationContext {
        let origW = original.image.width
        let origH = original.image.height
        let candW = candidate.image.width
        let candH = candidate.image.height
        guard origW > 0, origH > 0, candW > 0, candH > 0 else {
            rejectCollector(.backgroundRegistrationFailed)
            return BackgroundEvaluationContext(
                metrics: BackgroundFidelityMetrics(
                    usedHomographyRegistration: false,
                    homographyTranslationNormalized: 1.0,
                    homographyScaleChange: 1.0,
                    homographyRotationDegrees: 0.0,
                    editableAreaFraction: 0.0,
                    preservedAreaFraction: 0.0,
                    preservedGridSSIM: 0.0,
                    preservedMinCellSSIM: 0.0,
                    preservedMaxCellColorDelta: 1.0,
                    preservedAlteredCellFraction: 1.0,
                    straightLineOrientationConsistency: 0.0,
                    heuristicBackgroundScore: 0.0
                ),
                candidateToOriginalScene: { $0 }
            )
        }

        let origAspect = Double(origW) / Double(origH)
        let candAspect = Double(candW) / Double(candH)
        let aspectDiff = abs(candAspect - origAspect) / max(origAspect, 1e-6)
        let maxAllowedAspectDiff: Double = (intent == .redesign) ? 0.08 : 0.03
        if aspectDiff > maxAllowedAspectDiff {
            rejectCollector(.backgroundRegistrationFailed)
        }

        // 建立固定比例降採樣網格（長邊 ≤ 192），使 VNHomographicImageRegistrationRequest 兩張圖像素尺寸嚴格一致
        let longEdge = max(origW, origH)
        let scale = longEdge > backgroundEvalMaxLongEdge
            ? Double(backgroundEvalMaxLongEdge) / Double(longEdge)
            : 1.0
        let evalW = max(24, Int(round(Double(origW) * scale)))
        let evalH = max(24, Int(round(Double(origH) * scale)))

        guard let origEval = try? OrientedImageCodec.resizeToRGBA8(original.image.cgImage, targetWidth: evalW, targetHeight: evalH),
              let candEval = try? OrientedImageCodec.resizeToRGBA8(candidate.image.cgImage, targetWidth: evalW, targetHeight: evalH) else {
            rejectCollector(.backgroundRegistrationFailed)
            return BackgroundEvaluationContext(
                metrics: BackgroundFidelityMetrics(
                    usedHomographyRegistration: false,
                    homographyTranslationNormalized: 1.0,
                    homographyScaleChange: 1.0,
                    homographyRotationDegrees: 0.0,
                    editableAreaFraction: 0.0,
                    preservedAreaFraction: 0.0,
                    preservedGridSSIM: 0.0,
                    preservedMinCellSSIM: 0.0,
                    preservedMaxCellColorDelta: 1.0,
                    preservedAlteredCellFraction: 1.0,
                    straightLineOrientationConsistency: 0.0,
                    heuristicBackgroundScore: 0.0
                ),
                candidateToOriginalScene: { $0 }
            )
        }

        let origMask = buildSubjectGridMask(
            analysis: original.analysis,
            width: evalW,
            height: evalH,
            includeOcclusionClosure: !(plan?.occlusions.isEmpty ?? true)
        )
        let candMaskRaw = buildSubjectGridMask(
            analysis: candidate.analysis,
            width: evalW,
            height: evalH,
            includeOcclusionClosure: !(plan?.occlusions.isEmpty ?? true)
        )

        // 先檢驗原座標下保留區是否已吻合；再呼叫 VNHomographicImageRegistrationRequest 估計背景變換
        let identityStats = computeQuickPreservedMAD(
            orig: origEval,
            cand: candEval,
            origMask: origMask,
            candMask: candMaskRaw,
            width: evalW,
            height: evalH,
            origToCandHomography: nil
        )

        var selectedHomographyOrigToCand: simd_float3x3? = nil
        var usedHomography = false
        var homographyTranslationNorm = 0.0
        var homographyScaleChange = 0.0
        var homographyRotationDeg = 0.0

        // 同時在適中解析度（長邊 ≤ 640）呼叫 VNHomographicImageRegistrationRequest（避免低解析度遺失角落特徵），
        // 再將 Vision 左下角像素矩陣換算至評估網格的由上而下像素空間（S_eval * F * H_bl * F * S_eval^-1）。
        let regLongEdge = max(origW, origH)
        let regScale = regLongEdge > registrationMaxLongEdge
            ? Double(registrationMaxLongEdge) / Double(regLongEdge)
            : 1.0
        let regW = max(24, Int(round(Double(origW) * regScale)))
        let regH = max(24, Int(round(Double(origH) * regScale)))

        var rawCandidates: [(matrix: simd_float3x3, width: Int, height: Int)] = []
        if let origReg = try? OrientedImageCodec.resizeToRGBA8(original.image.cgImage, targetWidth: regW, targetHeight: regH),
           let candReg = try? OrientedImageCodec.resizeToRGBA8(candidate.image.cgImage, targetWidth: regW, targetHeight: regH) {
            if let rawH = computeHomography(reference: origReg.cgImage, floating: candReg.cgImage) {
                rawCandidates.append((rawH, regW, regH))
            }
        }
        if rawCandidates.isEmpty,
           let maskedPair = makeBackgroundOnlyImages(
               orig: origEval,
               cand: candEval,
               origMask: origMask,
               candMask: candMaskRaw,
               width: evalW,
               height: evalH
           ),
           let maskedH = computeHomography(reference: maskedPair.orig.cgImage, floating: maskedPair.cand.cgImage) {
            rawCandidates.append((maskedH, evalW, evalH))
        }

        if !rawCandidates.isEmpty {
            var orientedCandidates: [simd_float3x3] = []
            for entry in rawCandidates {
                let flipRegY = simd_float3x3(columns: (
                    SIMD3<Float>(1, 0, 0),
                    SIMD3<Float>(0, -1, 0),
                    SIMD3<Float>(0, Float(entry.height), 1)
                ))
                let sx = Float(evalW) / Float(max(1, entry.width))
                let sy = Float(evalH) / Float(max(1, entry.height))
                let scaleToEval = simd_float3x3(columns: (
                    SIMD3<Float>(sx, 0, 0),
                    SIMD3<Float>(0, sy, 0),
                    SIMD3<Float>(0, 0, 1)
                ))
                let scaleFromEval = simd_float3x3(columns: (
                    SIMD3<Float>(1.0 / sx, 0, 0),
                    SIMD3<Float>(0, 1.0 / sy, 0),
                    SIMD3<Float>(0, 0, 1)
                ))

                let hTopDown = scaleToEval * (flipRegY * entry.matrix * flipRegY) * scaleFromEval
                orientedCandidates.append(hTopDown)
                orientedCandidates.append(hTopDown.inverse)
                let hRawScaled = scaleToEval * entry.matrix * scaleFromEval
                orientedCandidates.append(hRawScaled)
                orientedCandidates.append(hRawScaled.inverse)
            }

            var bestH: simd_float3x3? = nil
            var bestMAD = identityStats.mad

            for h in orientedCandidates where isPlausibleHomography(h, width: evalW, height: evalH) {
                let stats = computeQuickPreservedMAD(
                    orig: origEval,
                    cand: candEval,
                    origMask: origMask,
                    candMask: candMaskRaw,
                    width: evalW,
                    height: evalH,
                    origToCandHomography: h
                )
                if stats.overlapFraction >= 0.25 && stats.mad + 0.005 < bestMAD {
                    bestMAD = stats.mad
                    bestH = h
                }
            }

            if let bestH {
                let geom = summarizeHomography(bestH, width: evalW, height: evalH)
                selectedHomographyOrigToCand = bestH
                usedHomography = true
                homographyTranslationNorm = geom.translationNormalized
                homographyScaleChange = geom.scaleChange
                homographyRotationDeg = geom.rotationDegrees
            } else if identityStats.mad > 0.08 {
                if let plausible = orientedCandidates.first(where: { isPlausibleHomography($0, width: evalW, height: evalH) }) {
                    let geom = summarizeHomography(plausible, width: evalW, height: evalH)
                    homographyTranslationNorm = geom.translationNormalized
                    homographyScaleChange = geom.scaleChange
                    homographyRotationDeg = geom.rotationDegrees
                    usedHomography = true
                } else {
                    rejectCollector(.backgroundRegistrationFailed)
                }
            }
        } else if identityStats.mad > 0.14 {
            // 無法成功配準且原座標背景已大幅改變
            rejectCollector(.backgroundRegistrationFailed)
        }

        // 檔位容許位移限制：redesign（特別是帶 composition_change 時）容許合理重構圖，其他檔只容許極小位移
        let hasRecomposition = intent == .redesign && (plan?.proposals[safe: proposalIndex]?.compositionChange).map { $0 != .none } ?? false
        let maxTranslation: Double = switch intent {
        case .posture, .arrange: 0.025
        case .redesign: hasRecomposition ? 0.22 : 0.10
        }
        let maxScaleChange: Double = switch intent {
        case .posture, .arrange: 0.035
        case .redesign: hasRecomposition ? 0.28 : 0.10
        }
        let maxRotationDeg: Double = switch intent {
        case .posture, .arrange: 2.5
        case .redesign: hasRecomposition ? 6.5 : 3.5
        }

        if homographyTranslationNorm > maxTranslation ||
           homographyScaleChange > maxScaleChange ||
           abs(homographyRotationDeg) > maxRotationDeg {
            rejectCollector(.backgroundRegistrationFailed)
        }

        // 依前後人物遮罩聯集 + 遮擋露出區建立可補全區，其餘為保留區（不使用全圖固定矩形）
        var editableMask = [Bool](repeating: false, count: evalW * evalH)
        var editableCount = 0
        for y in 0..<evalH {
            for x in 0..<evalW {
                let idx = y * evalW + x
                var inEditable = origMask[idx]
                if !inEditable {
                    if let h = selectedHomographyOrigToCand {
                        let mapped = applyHomography(h, x: Double(x) + 0.5, y: Double(y) + 0.5)
                        let cx = Int(floor(mapped.x))
                        let cy = Int(floor(mapped.y))
                        if cx >= 0, cx < evalW, cy >= 0, cy < evalH {
                            inEditable = candMaskRaw[cy * evalW + cx]
                        }
                    } else {
                        inEditable = candMaskRaw[idx]
                    }
                }
                editableMask[idx] = inEditable
                if inEditable { editableCount += 1 }
            }
        }

        let totalPixels = max(1, evalW * evalH)
        let editableFraction = Double(editableCount) / Double(totalPixels)
        let preservedFraction = 1.0 - editableFraction

        // 在對應座標對保留區進行格網局部結構相似度（SSIM）+ 色差／陰影檢查 + 直線邊緣方向一致性評估
        let gridEval = evaluatePreservedGridAndLines(
            orig: origEval,
            cand: candEval,
            editableMask: editableMask,
            origToCandHomography: selectedHomographyOrigToCand,
            width: evalW,
            height: evalH
        )

        if gridEval.preservedCellCount > 0 {
            if gridEval.meanSSIM < 0.84 ||
               gridEval.p10SSIM < 0.66 ||
               gridEval.alteredCellFraction > 0.12 ||
               gridEval.straightLineConsistency < 0.72 {
                rejectCollector(.backgroundStructureDistorted)
            }
            if gridEval.maxCellColorDelta > 0.16 && gridEval.alteredCellFraction > 0.04 {
                rejectCollector(.lightingOrShadowMismatch)
            }
        }

        let regPenalty = min(1.0, (homographyTranslationNorm / max(maxTranslation, 1e-4)) * 0.15)
        let bgScore = min(
            max(
                gridEval.meanSSIM * 0.55 +
                gridEval.straightLineConsistency * 0.30 +
                max(0.0, 1.0 - gridEval.alteredCellFraction * 3.0) * 0.15 - regPenalty,
                0.0
            ),
            1.0
        )

        let metrics = BackgroundFidelityMetrics(
            usedHomographyRegistration: usedHomography,
            homographyTranslationNormalized: homographyTranslationNorm,
            homographyScaleChange: homographyScaleChange,
            homographyRotationDegrees: homographyRotationDeg,
            editableAreaFraction: editableFraction,
            preservedAreaFraction: preservedFraction,
            preservedGridSSIM: gridEval.meanSSIM,
            preservedMinCellSSIM: gridEval.p10SSIM,
            preservedMaxCellColorDelta: gridEval.maxCellColorDelta,
            preservedAlteredCellFraction: gridEval.alteredCellFraction,
            straightLineOrientationConsistency: gridEval.straightLineConsistency,
            heuristicBackgroundScore: bgScore
        )

        let candToOrigClosure: (CGPoint) -> CGPoint = {
            guard let hOrigToCand = selectedHomographyOrigToCand else {
                return { $0 }
            }
            let hCandToOrig = hOrigToCand.inverse
            let wD = Double(evalW)
            let hD = Double(evalH)
            return { normCand in
                let px = Double(normCand.x) * wD
                let py = (1.0 - Double(normCand.y)) * hD
                let mapped = applyHomography(hCandToOrig, x: px, y: py)
                return CGPoint(
                    x: mapped.x / wD,
                    y: 1.0 - (mapped.y / hD)
                )
            }
        }()

        return BackgroundEvaluationContext(
            metrics: metrics,
            candidateToOriginalScene: candToOrigClosure
        )
    }

    private static func buildSubjectGridMask(
        analysis: PoseBodyAnalysis,
        width: Int,
        height: Int,
        includeOcclusionClosure: Bool
    ) -> [Bool] {
        var mask = [Bool](repeating: false, count: width * height)

        if analysis.maskSource == .personSegmentation, let seg = analysis.personMask, seg.isValid {
            for y in 0..<height {
                let ny = 1.0 - (Double(y) + 0.5) / Double(height)
                for x in 0..<width {
                    let nx = (Double(x) + 0.5) / Double(width)
                    if seg.alpha(atNormalizedPoint: CGPoint(x: nx, y: ny)) >= 0.45 {
                        mask[y * width + x] = true
                    }
                }
            }
        } else if analysis.keypointHull.count >= 3 {
            rasterizePolygon(analysis.keypointHull, into: &mask, width: width, height: height)
        } else {
            var boxes: [CGRect] = []
            if let b = analysis.primaryBody?.boundingBox, !b.isEmpty { boxes.append(b) }
            if let f = analysis.primaryFace?.boundingBox, !f.isEmpty { boxes.append(f) }
            if let unionBox = boxes.reduce(nil as CGRect?, { acc, r in acc?.union(r) ?? r }) {
                let padded = unionBox.insetBy(dx: -0.025, dy: -0.025)
                for y in 0..<height {
                    let ny = 1.0 - (Double(y) + 0.5) / Double(height)
                    for x in 0..<width {
                        let nx = (Double(x) + 0.5) / Double(width)
                        if padded.contains(CGPoint(x: nx, y: ny)) {
                            mask[y * width + x] = true
                        }
                    }
                }
            }
        }

        // 若有標記遮擋物且遮罩內部出現前景色塊孔洞，補合內部水平掃描孔洞以覆蓋原遮擋物移開區域
        if includeOcclusionClosure {
            for y in 0..<height {
                let row = y * width
                var firstFG: Int?
                var lastFG: Int?
                for x in 0..<width where mask[row + x] {
                    if firstFG == nil { firstFG = x }
                    lastFG = x
                }
                if let f = firstFG, let l = lastFG, l - f > 2, l - f < width / 2 {
                    for x in f...l {
                        mask[row + x] = true
                    }
                }
            }
        }

        // 適度膨脹約 2%（3px），覆蓋抗鋸齒邊緣但不吞噬背景建築線或遠處陰影
        let dilateRadius = max(2, min(4, Int(round(Double(min(width, height)) * 0.018))))
        return dilateMask(mask, width: width, height: height, radius: dilateRadius)
    }

    private static func rasterizePolygon(_ polygon: [CGPoint], into mask: inout [Bool], width: Int, height: Int) {
        let n = polygon.count
        guard n >= 3 else { return }
        for y in 0..<height {
            let ny = 1.0 - (Double(y) + 0.5) / Double(height)
            var intersections: [Double] = []
            for i in 0..<n {
                let a = polygon[i]
                let b = polygon[(i + 1) % n]
                let ay = Double(a.y), by = Double(b.y)
                if (ay <= ny && by > ny) || (by <= ny && ay > ny) {
                    let t = (ny - ay) / (by - ay)
                    intersections.append(Double(a.x) + t * Double(b.x - a.x))
                }
            }
            intersections.sort()
            var idx = 0
            while idx + 1 < intersections.count {
                let xStart = max(0, Int(floor(intersections[idx] * Double(width))))
                let xEnd = min(width - 1, Int(ceil(intersections[idx + 1] * Double(width))))
                if xStart <= xEnd {
                    for x in xStart...xEnd {
                        mask[y * width + x] = true
                    }
                }
                idx += 2
            }
        }
    }

    private static func dilateMask(_ mask: [Bool], width: Int, height: Int, radius: Int) -> [Bool] {
        guard radius > 0 else { return mask }
        var temp = mask
        for y in 0..<height {
            let row = y * width
            for x in 0..<width where mask[row + x] {
                let x0 = max(0, x - radius)
                let x1 = min(width - 1, x + radius)
                for nx in x0...x1 {
                    temp[row + nx] = true
                }
            }
        }
        var out = temp
        for y in 0..<height {
            let y0 = max(0, y - radius)
            let y1 = min(height - 1, y + radius)
            for x in 0..<width where temp[y * width + x] {
                for ny in y0...y1 {
                    out[ny * width + x] = true
                }
            }
        }
        return out
    }

    private static func makeBackgroundOnlyImages(
        orig: UprightRGBAImage,
        cand: UprightRGBAImage,
        origMask: [Bool],
        candMask: [Bool],
        width: Int,
        height: Int
    ) -> (orig: UprightRGBAImage, cand: UprightRGBAImage)? {
        func maskBytes(_ src: UprightRGBAImage, mask: [Bool]) -> UprightRGBAImage? {
            var bytes = src.rgbaBytes
            bytes.withUnsafeMutableBytes { raw in
                guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                for y in 0..<height {
                    for x in 0..<width where mask[y * width + x] {
                        let off = y * src.bytesPerRow + x * 4
                        ptr[off] = 128
                        ptr[off + 1] = 128
                        ptr[off + 2] = 128
                        ptr[off + 3] = 255
                    }
                }
            }
            guard let cg = try? OrientedImageCodec.makeCGImage(from: bytes, width: width, height: height) else {
                return nil
            }
            return UprightRGBAImage(width: width, height: height, bytesPerRow: src.bytesPerRow, rgbaBytes: bytes, cgImage: cg)
        }

        // 只遮蔽原人物與候選人物區各自對應的前景，減少大動作改姿干擾背景 RANSAC 特徵配準
        guard let oMasked = maskBytes(orig, mask: origMask),
              let cMasked = maskBytes(cand, mask: candMask) else {
            return nil
        }
        return (oMasked, cMasked)
    }

    private static func computeHomography(reference: CGImage, floating: CGImage) -> simd_float3x3? {
        guard reference.width == floating.width, reference.height == floating.height else {
            return nil
        }
        let request = VNHomographicImageRegistrationRequest(targetedCGImage: floating, orientation: .up, options: [:])
        #if targetEnvironment(simulator)
        VisionPoseSubjectDetector.configureCPUComputeDevice(for: request)
        #endif
        let handler = VNImageRequestHandler(cgImage: reference, orientation: .up, options: [:])
        do {
            try handler.perform([request])
            return request.results?.first?.warpTransform
        } catch {
            return nil
        }
    }

    private static func isPlausibleHomography(_ h: simd_float3x3, width: Int, height: Int) -> Bool {
        for col in 0..<3 {
            let v = h[col]
            if !v.x.isFinite || !v.y.isFinite || !v.z.isFinite {
                return false
            }
        }
        let det = h.determinant
        if !det.isFinite || abs(det) < 0.05 || abs(det) > 20.0 {
            return false
        }
        // 驗證四個角落映射後不出現翻轉或極端發散
        let corners = [
            Vec2(0, 0),
            Vec2(Double(width), 0),
            Vec2(Double(width), Double(height)),
            Vec2(0, Double(height))
        ]
        let diag = hypot(Double(width), Double(height))
        for c in corners {
            let m = applyHomography(h, x: c.x, y: c.y)
            if !m.x.isFinite || !m.y.isFinite || hypot(m.x - c.x, m.y - c.y) > diag * 0.65 {
                return false
            }
        }
        return true
    }

    private static func applyHomography(_ h: simd_float3x3, x: Double, y: Double) -> Vec2 {
        let p = simd_float3(Float(x), Float(y), 1.0)
        let r = h * p
        let w = abs(Double(r.z)) > 1e-6 ? Double(r.z) : 1.0
        return Vec2(Double(r.x) / w, Double(r.y) / w)
    }

    private static func summarizeHomography(
        _ h: simd_float3x3,
        width: Int,
        height: Int
    ) -> (translationNormalized: Double, scaleChange: Double, rotationDegrees: Double) {
        let cx = Double(width) * 0.5
        let cy = Double(height) * 0.5
        let cMapped = applyHomography(h, x: cx, y: cy)
        let dx = cMapped.x - cx
        let dy = cMapped.y - cy
        let diag = max(1.0, hypot(Double(width), Double(height)))
        let translationNorm = hypot(dx, dy) / diag

        let span = Double(min(width, height)) * 0.25
        let pRight = applyHomography(h, x: cx + span, y: cy) - cMapped
        let pDown = applyHomography(h, x: cx, y: cy + span) - cMapped
        let sx = pRight.length / max(span, 1.0)
        let sy = pDown.length / max(span, 1.0)
        let scaleChange = max(abs(sx - 1.0), abs(sy - 1.0))
        let rotDeg = atan2(pRight.y, pRight.x) * 180.0 / .pi

        return (translationNorm, scaleChange, rotDeg)
    }

    private static func computeQuickPreservedMAD(
        orig: UprightRGBAImage,
        cand: UprightRGBAImage,
        origMask: [Bool],
        candMask: [Bool],
        width: Int,
        height: Int,
        origToCandHomography: simd_float3x3?
    ) -> (mad: Double, overlapFraction: Double) {
        var diffSum = 0.0
        var count = 0
        var inBoundsCount = 0

        orig.rgbaBytes.withUnsafeBytes { origRaw in
            cand.rgbaBytes.withUnsafeBytes { candRaw in
                guard let oPtr = origRaw.bindMemory(to: UInt8.self).baseAddress,
                      let cPtr = candRaw.bindMemory(to: UInt8.self).baseAddress else { return }

                for y in stride(from: 0, to: height, by: 2) {
                    for x in stride(from: 0, to: width, by: 2) {
                        if origMask[y * width + x] { continue }
                        let cx: Int
                        let cy: Int
                        if let h = origToCandHomography {
                            let m = applyHomography(h, x: Double(x) + 0.5, y: Double(y) + 0.5)
                            cx = Int(floor(m.x))
                            cy = Int(floor(m.y))
                            guard cx >= 0, cx < width, cy >= 0, cy < height else { continue }
                        } else {
                            cx = x
                            cy = y
                        }
                        inBoundsCount += 1
                        if candMask[cy * width + cx] { continue }

                        let oOff = y * orig.bytesPerRow + x * 4
                        let cOff = cy * cand.bytesPerRow + cx * 4
                        let dr = abs(Double(oPtr[oOff]) - Double(cPtr[cOff]))
                        let dg = abs(Double(oPtr[oOff + 1]) - Double(cPtr[cOff + 1]))
                        let db = abs(Double(oPtr[oOff + 2]) - Double(cPtr[cOff + 2]))
                        diffSum += (dr + dg + db) / (3.0 * 255.0)
                        count += 1
                    }
                }
            }
        }
        let totalSamples = max(1, (width / 2) * (height / 2))
        let mad = count > 0 ? (diffSum / Double(count)) : 1.0
        return (mad, Double(inBoundsCount) / Double(totalSamples))
    }

    private struct PreservedGridEvaluation {
        let preservedCellCount: Int
        let meanSSIM: Double
        let p10SSIM: Double
        let maxCellColorDelta: Double
        let alteredCellFraction: Double
        let straightLineConsistency: Double
    }

    private static func evaluatePreservedGridAndLines(
        orig: UprightRGBAImage,
        cand: UprightRGBAImage,
        editableMask: [Bool],
        origToCandHomography: simd_float3x3?,
        width: Int,
        height: Int
    ) -> PreservedGridEvaluation {
        var origLuma = [Double](repeating: 0.0, count: width * height)
        var regCandLuma = [Double](repeating: 0.0, count: width * height)
        var colorDiffMap = [Double](repeating: 0.0, count: width * height)
        var validSample = [Bool](repeating: false, count: width * height)

        orig.rgbaBytes.withUnsafeBytes { origRaw in
            cand.rgbaBytes.withUnsafeBytes { candRaw in
                guard let oPtr = origRaw.bindMemory(to: UInt8.self).baseAddress,
                      let cPtr = candRaw.bindMemory(to: UInt8.self).baseAddress else { return }

                for y in 0..<height {
                    for x in 0..<width {
                        let idx = y * width + x
                        let oOff = y * orig.bytesPerRow + x * 4
                        let oR = Double(oPtr[oOff]) / 255.0
                        let oG = Double(oPtr[oOff + 1]) / 255.0
                        let oB = Double(oPtr[oOff + 2]) / 255.0
                        origLuma[idx] = 0.299 * oR + 0.587 * oG + 0.114 * oB

                        guard !editableMask[idx] else { continue }

                        let sx: Double
                        let sy: Double
                        if let h = origToCandHomography {
                            let m = applyHomography(h, x: Double(x) + 0.5, y: Double(y) + 0.5)
                            sx = m.x - 0.5
                            sy = m.y - 0.5
                            guard sx >= 0.0, sx <= Double(width - 1), sy >= 0.0, sy <= Double(height - 1) else {
                                continue
                            }
                        } else {
                            sx = Double(x)
                            sy = Double(y)
                        }

                        let x0 = Int(floor(sx))
                        let y0 = Int(floor(sy))
                        let x1 = min(width - 1, x0 + 1)
                        let y1 = min(height - 1, y0 + 1)
                        let fx = sx - Double(x0)
                        let fy = sy - Double(y0)

                        func sampleRGB(_ ch: Int) -> Double {
                            let v00 = Double(cPtr[y0 * cand.bytesPerRow + x0 * 4 + ch])
                            let v10 = Double(cPtr[y0 * cand.bytesPerRow + x1 * 4 + ch])
                            let v01 = Double(cPtr[y1 * cand.bytesPerRow + x0 * 4 + ch])
                            let v11 = Double(cPtr[y1 * cand.bytesPerRow + x1 * 4 + ch])
                            let t = v00 + (v10 - v00) * fx
                            let b = v01 + (v11 - v01) * fx
                            return (t + (b - t) * fy) / 255.0
                        }

                        let cR = sampleRGB(0)
                        let cG = sampleRGB(1)
                        let cB = sampleRGB(2)
                        regCandLuma[idx] = 0.299 * cR + 0.587 * cG + 0.114 * cB
                        colorDiffMap[idx] = (abs(oR - cR) + abs(oG - cG) + abs(oB - cB)) / 3.0
                        validSample[idx] = true
                    }
                }
            }
        }

        let gridCols = 12
        let gridRows = 12
        let c1 = 0.01 * 0.01
        let c2 = 0.03 * 0.03

        var cellSSIMs: [Double] = []
        var alteredCells = 0
        var maxCellColorDelta = 0.0
        var lineScores: [Double] = []

        for gy in 0..<gridRows {
            let y0 = gy * height / gridRows
            let y1 = max(y0 + 1, (gy + 1) * height / gridRows)
            for gx in 0..<gridCols {
                let x0 = gx * width / gridCols
                let x1 = max(x0 + 1, (gx + 1) * width / gridCols)

                var xs: [Double] = []
                var ys: [Double] = []
                var colorDeltaSum = 0.0

                for y in y0..<y1 {
                    for x in x0..<x1 {
                        let idx = y * width + x
                        guard validSample[idx] else { continue }
                        xs.append(origLuma[idx])
                        ys.append(regCandLuma[idx])
                        colorDeltaSum += colorDiffMap[idx]
                    }
                }

                let cellArea = max(1, (y1 - y0) * (x1 - x0))
                guard xs.count >= max(8, cellArea / 3) else { continue }

                let n = Double(xs.count)
                let muX = xs.reduce(0.0, +) / n
                let muY = ys.reduce(0.0, +) / n
                var varX = 0.0, varY = 0.0, covXY = 0.0
                for i in 0..<xs.count {
                    let dx = xs[i] - muX
                    let dy = ys[i] - muY
                    varX += dx * dx
                    varY += dy * dy
                    covXY += dx * dy
                }
                varX /= n
                varY /= n
                covXY /= n

                let num = (2.0 * muX * muY + c1) * (2.0 * covXY + c2)
                let den = (muX * muX + muY * muY + c1) * (varX + varY + c2)
                let ssim = min(max(num / max(den, 1e-12), -1.0), 1.0)
                let cellMAD = colorDeltaSum / n

                cellSSIMs.append(ssim)
                maxCellColorDelta = max(maxCellColorDelta, cellMAD)
                if ssim < 0.72 || cellMAD > 0.09 {
                    alteredCells += 1
                }

                // 在格網內部檢查強直線邊緣方向一致性（結構張量各向異性 + 主方向角差 + 方向直方圖）
                if let lineScore = evaluateCellStraightLines(
                    origLuma: origLuma,
                    candLuma: regCandLuma,
                    validSample: validSample,
                    width: width,
                    height: height,
                    x0: x0, y0: y0, x1: x1, y1: y1
                ) {
                    lineScores.append(lineScore)
                }
            }
        }

        guard !cellSSIMs.isEmpty else {
            return PreservedGridEvaluation(
                preservedCellCount: 0,
                meanSSIM: 1.0,
                p10SSIM: 1.0,
                maxCellColorDelta: 0.0,
                alteredCellFraction: 0.0,
                straightLineConsistency: 1.0
            )
        }

        let sortedSSIM = cellSSIMs.sorted()
        let p10Idx = min(sortedSSIM.count - 1, max(0, Int(floor(Double(sortedSSIM.count) * 0.10))))
        let meanSSIM = cellSSIMs.reduce(0.0, +) / Double(cellSSIMs.count)
        let alteredFraction = Double(alteredCells) / Double(cellSSIMs.count)
        let lineConsistency = lineScores.isEmpty ? 1.0 : (lineScores.reduce(0.0, +) / Double(lineScores.count))

        return PreservedGridEvaluation(
            preservedCellCount: cellSSIMs.count,
            meanSSIM: meanSSIM,
            p10SSIM: sortedSSIM[p10Idx],
            maxCellColorDelta: maxCellColorDelta,
            alteredCellFraction: alteredFraction,
            straightLineConsistency: lineConsistency
        )
    }

    private static func evaluateCellStraightLines(
        origLuma: [Double],
        candLuma: [Double],
        validSample: [Bool],
        width: Int,
        height: Int,
        x0: Int, y0: Int, x1: Int, y1: Int
    ) -> Double? {
        let sx0 = max(1, x0)
        let sx1 = min(width - 1, x1)
        let sy0 = max(1, y0)
        let sy1 = min(height - 1, y1)

        var oJxx = 0.0, oJyy = 0.0, oJxy = 0.0, oMagSum = 0.0
        var cJxx = 0.0, cJyy = 0.0, cJxy = 0.0, cMagSum = 0.0
        var sampleCount = 0

        let bins = 12
        var oHist = [Double](repeating: 0.0, count: bins)
        var cHist = [Double](repeating: 0.0, count: bins)

        for y in sy0..<sy1 {
            let row = y * width
            for x in sx0..<sx1 {
                let idx = row + x
                guard validSample[idx],
                      validSample[idx - 1], validSample[idx + 1],
                      validSample[idx - width], validSample[idx + width] else {
                    continue
                }
                let ogx = origLuma[idx + 1] - origLuma[idx - 1]
                let ogy = origLuma[idx + width] - origLuma[idx - width]
                let cgx = candLuma[idx + 1] - candLuma[idx - 1]
                let cgy = candLuma[idx + width] - candLuma[idx - width]

                oJxx += ogx * ogx
                oJyy += ogy * ogy
                oJxy += ogx * ogy
                let omag = hypot(ogx, ogy)
                oMagSum += omag

                cJxx += cgx * cgx
                cJyy += cgy * cgy
                cJxy += cgx * cgy
                let cmag = hypot(cgx, cgy)
                cMagSum += cmag

                if omag > 0.02 {
                    var a = atan2(ogy, ogx)
                    if a < 0 { a += .pi }
                    let bin = min(bins - 1, Int((a / .pi) * Double(bins)))
                    oHist[bin] += omag
                }
                if cmag > 0.02 {
                    var a = atan2(cgy, cgx)
                    if a < 0 { a += .pi }
                    let bin = min(bins - 1, Int((a / .pi) * Double(bins)))
                    cHist[bin] += cmag
                }
                sampleCount += 1
            }
        }

        guard sampleCount >= 6 else { return nil }
        let meanOrigMag = oMagSum / Double(sampleCount)
        guard meanOrigMag >= 0.025 else { return nil }

        let oTrace = oJxx + oJyy
        let oDiff = oJxx - oJyy
        let oDisc = hypot(oDiff, 2.0 * oJxy)
        let oCoherence = oTrace > 1e-8 ? (oDisc / oTrace) : 0.0
        guard oCoherence >= 0.45 else { return nil }

        // 原本該格網為明確直線邊緣，比較候選之主方向角、共線度及方向直方圖相似度
        let cTrace = cJxx + cJyy
        let cDiff = cJxx - cJyy
        let cDisc = hypot(cDiff, 2.0 * cJxy)
        let cCoherence = cTrace > 1e-8 ? (cDisc / cTrace) : 0.0
        let meanCandMag = cMagSum / Double(sampleCount)

        if meanCandMag < meanOrigMag * 0.35 || cCoherence < 0.25 {
            return 0.15
        }

        let oAngle = 0.5 * atan2(2.0 * oJxy, oDiff) * 180.0 / .pi
        let cAngle = 0.5 * atan2(2.0 * cJxy, cDiff) * 180.0 / .pi
        var dAngle = abs(oAngle - cAngle).truncatingRemainder(dividingBy: 180.0)
        if dAngle > 90.0 { dAngle = 180.0 - dAngle }

        var dot = 0.0, na = 0.0, nb = 0.0
        for i in 0..<bins {
            dot += oHist[i] * cHist[i]
            na += oHist[i] * oHist[i]
            nb += cHist[i] * cHist[i]
        }
        let histCosine = (na > 1e-8 && nb > 1e-8) ? (dot / sqrt(na * nb)) : 0.0
        let angleScore = max(0.0, 1.0 - (dAngle / 20.0))
        return min(max(0.55 * angleScore + 0.45 * histCosine, 0.0), 1.0)
    }

    // MARK: - Step 3: Full-Body Geometry, Contacts, Change & Intent Checks

    private static func evaluateBody(
        original: PoseAnalyzedImage,
        candidate: PoseAnalyzedImage,
        intent: PoseIntent,
        target: PoseTargetSkeleton?,
        plan: PosePlan?,
        proposalIndex: Int,
        sceneMapping: (CGPoint) -> CGPoint,
        backgroundChangedRatio: Double,
        rejectCollector: (PoseFidelityHardReject) -> Void
    ) -> BodyFidelityMetrics {
        let aspect = max(0.1, Double(original.image.width) / Double(max(1, original.image.height)))
        func toIso(_ pt: CGPoint) -> Vec2 {
            Vec2(Double(pt.x) * aspect, Double(pt.y))
        }

        let origJointsRaw = original.analysis.primaryBody?.confidentJoints() ?? [:]
        let candJointsRaw = candidate.analysis.primaryBody?.confidentJoints() ?? [:]
        let origIso = origJointsRaw.mapValues { toIso($0.location) }
        let candIso = candJointsRaw.mapValues { toIso($0.location) }
        let candSceneAlignedIso = candJointsRaw.mapValues { toIso(sceneMapping($0.location)) }

        let origShoulderMid = Vec2.midpoint(origIso[.leftShoulder], origIso[.rightShoulder]) ?? origIso[.neck]
        let origHipMid = Vec2.midpoint(origIso[.leftHip], origIso[.rightHip]) ?? origIso[.root]
        let candShoulderMid = Vec2.midpoint(candIso[.leftShoulder], candIso[.rightShoulder]) ?? candIso[.neck]
        let candHipMid = Vec2.midpoint(candIso[.leftHip], candIso[.rightHip]) ?? candIso[.root]

        let origTorsoLen: Double = {
            if let s = origShoulderMid, let h = origHipMid {
                return max(Vec2.distance(s, h), 0.05)
            }
            return 0.25
        }()
        let candTorsoLen: Double = {
            if let s = candShoulderMid, let h = candHipMid {
                return max(Vec2.distance(s, h), 0.05)
            }
            return origTorsoLen
        }()

        // 1. 頭身比
        let headBodyRatioChange: Double = {
            guard let oFace = original.analysis.primaryFace,
                  let cFace = candidate.analysis.primaryFace else {
                return 0.0
            }
            let oHead = Double(oFace.boundingBox.height)
            let cHead = Double(cFace.boundingBox.height)
            guard oHead > 0.01, cHead > 0.01 else { return 1.0 }

            var maxDev = relativeDeviation(oHead / origTorsoLen, cHead / candTorsoLen)

            let oAnkles = [origIso[.leftAnkle], origIso[.rightAnkle]].compactMap { $0 }
            let cAnkles = [candIso[.leftAnkle], candIso[.rightAnkle]].compactMap { $0 }
            if let oMinY = oAnkles.map(\.y).min(), let cMinY = cAnkles.map(\.y).min() {
                let oFull = max(Double(oFace.boundingBox.maxY) - oMinY, 0.1)
                let cFull = max(Double(cFace.boundingBox.maxY) - cMinY, 0.1)
                maxDev = max(maxDev, relativeDeviation(oHead / oFull, cHead / cFull))
            }
            return maxDev
        }()
        if headBodyRatioChange > maxHeadBodyRatioChange {
            rejectCollector(.headBodyRatioDistorted)
        }

        // 2. 頸長（鼻至肩中點相對肩寬）
        let neckLengthRatioChange: Double = {
            let oNose = origIso[.nose] ?? original.analysis.primaryFace.map { toIso(CGPoint(x: $0.boundingBox.midX, y: $0.boundingBox.midY)) }
            let cNose = candIso[.nose] ?? candidate.analysis.primaryFace.map { toIso(CGPoint(x: $0.boundingBox.midX, y: $0.boundingBox.midY)) }
            guard let oN = oNose, let cN = cNose,
                  let oSMid = origShoulderMid, let cSMid = candShoulderMid,
                  let oLS = origIso[.leftShoulder], let oRS = origIso[.rightShoulder],
                  let cLS = candIso[.leftShoulder], let cRS = candIso[.rightShoulder] else {
                return 0.0
            }
            let oNeckDist = Vec2.distance(oN, oSMid)
            let cNeckDist = Vec2.distance(cN, cSMid)
            let oShoulderSpan = max(Vec2.distance(oLS, oRS), 0.55 * origTorsoLen, 1e-4)
            let cShoulderSpan = max(Vec2.distance(cLS, cRS), 0.55 * candTorsoLen, 1e-4)
            return relativeDeviation(oNeckDist / oShoulderSpan, cNeckDist / cShoulderSpan)
        }()
        if neckLengthRatioChange > maxNeckLengthRatioChange {
            rejectCollector(.neckLengthDistorted)
        }

        // 3. 四肢骨長比
        let limbSegments: [(VNHumanBodyPoseObservation.JointName, VNHumanBodyPoseObservation.JointName)] = [
            (.leftShoulder, .leftElbow), (.leftElbow, .leftWrist),
            (.rightShoulder, .rightElbow), (.rightElbow, .rightWrist),
            (.leftHip, .leftKnee), (.leftKnee, .leftAnkle),
            (.rightHip, .rightKnee), (.rightKnee, .rightAnkle)
        ]
        var maxLimbRatioChange = 0.0
        for (a, b) in limbSegments {
            guard let oa = origIso[a], let ob = origIso[b],
                  let ca = candIso[a], let cb = candIso[b] else {
                continue
            }
            let oLen = Vec2.distance(oa, ob) / origTorsoLen
            let cLen = Vec2.distance(ca, cb) / candTorsoLen
            guard oLen > 0.05 else { continue }
            maxLimbRatioChange = max(maxLimbRatioChange, relativeDeviation(oLen, cLen))
        }
        if maxLimbRatioChange > maxLimbBoneRatioChange {
            rejectCollector(.limbProportionDistorted)
        }

        // posture 檔位禁止暗中瘦身（肩寬／髖寬相對軀幹過度收窄）
        let torsoWidthRatioChange: Double? = {
            if let oLH = origIso[.leftHip], let oRH = origIso[.rightHip],
               let cLH = candIso[.leftHip], let cRH = candIso[.rightHip] {
                let oW = Vec2.distance(oLH, oRH) / origTorsoLen
                let cW = Vec2.distance(cLH, cRH) / candTorsoLen
                if oW > 0.05 {
                    return (oW - cW) / oW
                }
            }
            return nil
        }()
        if intent == .posture, let shrink = torsoWidthRatioChange, shrink > maxPostureTorsoShrinkRatio {
            rejectCollector(.bodyShapeChanged)
        }

        // 4. 手指數量一致性（當原圖具有可辨識手部關鍵點資料時）
        let handCheck = evaluateHandFingerConsistency(original: original.analysis, candidate: candidate.analysis)
        if handCheck.malformed {
            rejectCollector(.handMalformed)
        }

        // 5. 腳踝接地與支撐點延續性（在背景對齊後的場景座標系檢查）
        let contactCheck = evaluateSupportsAndGrounding(
            original: original.analysis,
            origIso: origIso,
            candSceneAlignedIso: candSceneAlignedIso,
            origTorsoLen: origTorsoLen,
            intent: intent,
            plan: plan
        )
        if contactCheck.feetFloating {
            rejectCollector(.feetNotGrounded)
        }
        if contactCheck.supportBroken {
            rejectCollector(.supportContactLost)
        }
        if contactCheck.comExcess > max(0.05, 0.18 * origTorsoLen) {
            rejectCollector(.centerOfMassUnbalanced)
        }

        // 6. 可動關節姿勢改變量、只改色／只裁切偵測
        let movableSet: Set<VNHumanBodyPoseObservation.JointName> = {
            if let target {
                return target.movableJoints
            }
            if let plan {
                return Set(plan.movableJoints.map(\.visionJointName))
            }
            let fixed = Set((plan?.fixedJoints ?? []).map(\.visionJointName))
            return Set(AnalyzedBodyPose.supportedJointNames).subtracting(fixed)
        }()

        let motionStats = computeMotionAndCropStats(
            origIso: origIso,
            candIso: candIso,
            movableJoints: movableSet,
            origTorsoLen: origTorsoLen
        )
        let globalColorShift = computeGlobalColorShift(original: original.image, candidate: candidate.image)

        let isInternalPoseStationary = motionStats.internalProcrustesChange < minInternalMotionThreshold(for: intent) &&
            motionStats.maxBoneAngleDeltaDegrees < minBoneAngleThreshold(for: intent)

        let hasSignificantFramingShift = motionStats.globalScaleChange > 0.025 ||
            motionStats.globalTranslation > 0.020 ||
            backgroundChangedRatio > 0.025

        let isCropOnly = motionStats.internalProcrustesChange < 0.018 &&
            motionStats.maxBoneAngleDeltaDegrees < 3.0 &&
            hasSignificantFramingShift

        let isColorOnly = motionStats.internalProcrustesChange < 0.018 &&
            motionStats.maxBoneAngleDeltaDegrees < 3.0 &&
            !hasSignificantFramingShift &&
            globalColorShift > 0.022

        if isCropOnly {
            rejectCollector(.cropOnlyEdit)
        }
        if isColorOnly {
            rejectCollector(.colorOnlyEdit)
        }

        let allowsNoChangeInPosture = (intent == .posture && plan?.noClearImprovement == true)
        if !allowsNoChangeInPosture && isInternalPoseStationary {
            rejectCollector(.poseUnchanged)
        }

        // 7. 分檔判斷改善達成度：
        //    - posture 依原本可觀察的姿態問題（肩線、頭前傾、上身前傾）判斷，容許自然頭頸移動，絕不用指定 arrange 骨架分數誤殺。
        //    - arrange 必須具可觀測目標位移與有效比較關節，防範 jointError 容差回退誤收原圖。
        let origFindings = postureFindings(original.analysis)
        let candFindings = postureFindings(candidate.analysis)
        var cameraTiltOvercorrected = false
        var arrangeJointError: PoseJointError? = nil
        var arrangeHasObservableTarget = false
        var arrangeAchievement: Double? = nil

        switch intent {
        case .posture:
            let postureOutcome = evaluatePostureImprovement(
                origFindings: origFindings,
                candFindings: candFindings,
                plan: plan,
                isStationary: isInternalPoseStationary
            )
            cameraTiltOvercorrected = postureOutcome.cameraTiltOvercorrected
            if postureOutcome.failed {
                rejectCollector(.poseNotImproved)
            }

        case .arrange:
            let effectiveTarget: PoseTargetSkeleton? = {
                if let target { return target }
                guard let plan, let body = original.analysis.primaryBody else { return nil }
                return PoseTargetSkeleton.compute(
                    from: body,
                    plan: plan,
                    proposalIndex: proposalIndex,
                    intent: .arrange,
                    aspectRatio: aspect
                )
            }()

            guard let effectiveTarget else {
                rejectCollector(.poseNotImproved)
                break
            }

            let candPoints = candJointsRaw.mapValues(\.location)
            do {
                let je = try effectiveTarget.jointError(returned: candPoints)
                arrangeJointError = je

                // 防止 PoseTargetSkeleton.jointError 在零比較關節或零預期位移時回退到 achievement = 1.0 誤收原圖
                let observable = computeObservableTargetStats(
                    target: effectiveTarget,
                    originalJoints: origJointsRaw.mapValues(\.location),
                    candidateJoints: candPoints,
                    aspectRatio: aspect,
                    torsoScale: origTorsoLen
                )
                let hasValidComparedTarget = je.comparedMovableCount >= 1 &&
                    observable.comparedCount >= 1 &&
                    observable.maxIntended >= minObservableArrangeIntendedMove

                arrangeHasObservableTarget = hasValidComparedTarget
                if !hasValidComparedTarget {
                    arrangeAchievement = 0.0
                    rejectCollector(.poseNotImproved)
                } else {
                    arrangeAchievement = je.achievement
                    if je.achievement < minArrangeAchievement || isInternalPoseStationary {
                        rejectCollector(.poseNotImproved)
                    }
                    if je.fixedDrift > maxArrangeFixedDrift || je.maxFixedDrift > maxArrangeSingleFixedDrift {
                        rejectCollector(.supportContactLost)
                    }
                }
            } catch {
                arrangeHasObservableTarget = false
                arrangeAchievement = 0.0
                rejectCollector(.poseNotImproved)
            }

        case .redesign:
            if let target {
                let candPoints = candJointsRaw.mapValues(\.location)
                if let je = try? target.jointError(returned: candPoints) {
                    arrangeJointError = je
                    let observable = computeObservableTargetStats(
                        target: target,
                        originalJoints: origJointsRaw.mapValues(\.location),
                        candidateJoints: candPoints,
                        aspectRatio: aspect,
                        torsoScale: origTorsoLen
                    )
                    arrangeHasObservableTarget = je.comparedMovableCount >= 1 && observable.maxIntended >= minObservableArrangeIntendedMove
                    arrangeAchievement = arrangeHasObservableTarget ? je.achievement : 0.0
                }
            }
        }

        let propPenalty = min(
            1.0,
            max(
                headBodyRatioChange / maxHeadBodyRatioChange,
                max(neckLengthRatioChange / maxNeckLengthRatioChange, maxLimbRatioChange / maxLimbBoneRatioChange)
            ) * 0.45
        )
        let intentProgressScore: Double = switch intent {
        case .posture:
            allowsNoChangeInPosture ? 0.90 : min(1.0, 0.55 + motionStats.maxBoneAngleDeltaDegrees / 20.0)
        case .arrange:
            arrangeHasObservableTarget ? (arrangeAchievement ?? 0.0) : 0.0
        case .redesign:
            min(1.0, motionStats.internalProcrustesChange / 0.16)
        }
        let bodyScore = min(
            max(
                (1.0 - propPenalty) * 0.50 + intentProgressScore * 0.50,
                0.0
            ),
            1.0
        )

        return BodyFidelityMetrics(
            headToBodyRatioChange: headBodyRatioChange,
            neckLengthRatioChange: neckLengthRatioChange,
            maxLimbBoneRatioChange: maxLimbRatioChange,
            torsoWidthRatioChange: torsoWidthRatioChange,
            originalFingerCount: handCheck.originalCount,
            candidateFingerCount: handCheck.candidateCount,
            maxAnkleGroundLift: contactCheck.maxAnkleLift,
            maxSupportContactDrift: contactCheck.maxSupportDrift,
            centerOfMassOffsetOutsideSupport: contactCheck.comExcess,
            movableJointDisplacement: motionStats.movableDisplacement,
            maxBoneAngleChangeDegrees: motionStats.maxBoneAngleDeltaDegrees,
            internalProcrustesPoseChange: motionStats.internalProcrustesChange,
            globalColorShift: globalColorShift,
            globalFrameScaleChange: motionStats.globalScaleChange,
            globalFrameShift: motionStats.globalTranslation,
            postureOriginalShoulderTiltDegrees: origFindings.shoulderTiltDegrees,
            postureCandidateShoulderTiltDegrees: candFindings.shoulderTiltDegrees,
            postureOriginalHeadForwardRatio: origFindings.headForwardOffsetRatio,
            postureCandidateHeadForwardRatio: candFindings.headForwardOffsetRatio,
            postureOriginalTorsoLeanDegrees: origFindings.torsoLeanDegrees,
            postureCandidateTorsoLeanDegrees: candFindings.torsoLeanDegrees,
            postureCameraTiltOvercorrected: cameraTiltOvercorrected,
            arrangeJointError: arrangeJointError,
            arrangeHasObservableTarget: arrangeHasObservableTarget,
            arrangeAchievement: arrangeAchievement,
            heuristicBodyScore: bodyScore
        )
    }

    // MARK: - Step 3 Helpers

    private static func evaluatePostureImprovement(
        origFindings: PostureFindings,
        candFindings: PostureFindings,
        plan: PosePlan?,
        isStationary: Bool
    ) -> (failed: Bool, cameraTiltOvercorrected: Bool) {
        // 絕不能強行擺正正常的相機或場景斜角
        if origFindings.hasCameraTiltCompensation && !origFindings.needsImprovement,
           abs(origFindings.baselineTiltDegrees) >= 5.0,
           let candRawTilt = candFindings.rawShoulderTiltDegrees {
            if abs(candRawTilt) < abs(origFindings.baselineTiltDegrees) * 0.45 {
                return (true, true)
            }
        }

        if plan?.noClearImprovement == true && !origFindings.needsImprovement {
            // 無明確改善處且保持原相：不可憑空製造新的歪斜或前傾
            if candFindings.needsImprovement {
                return (true, false)
            }
            return (false, false)
        }

        let issues = Set(plan?.postureIssues ?? [])
        var checkedObservableIssue = false
        var improvedAnyIssue = false
        var worsenedAnyIssue = false

        if let origTilt = origFindings.shoulderTiltDegrees,
           (origTilt >= PoseInputGate.maxAcceptableShoulderTiltDegrees || (issues.contains(.shoulderTilt) && origTilt >= 4.0)) {
            checkedObservableIssue = true
            let candTilt = candFindings.shoulderTiltDegrees ?? origTilt
            if candTilt <= origTilt - max(2.0, origTilt * 0.25) {
                improvedAnyIssue = true
            } else if candTilt > origTilt + 2.5 {
                worsenedAnyIssue = true
            }
        }

        if let origHead = origFindings.headForwardOffsetRatio,
           (origHead >= PoseInputGate.maxAcceptableHeadForwardRatio || (issues.contains(.forwardHead) && origHead >= 0.12)) {
            checkedObservableIssue = true
            let candHead = candFindings.headForwardOffsetRatio ?? origHead
            if candHead <= origHead - 0.03 {
                improvedAnyIssue = true
            } else if candHead > origHead + 0.05 {
                worsenedAnyIssue = true
            }
        }

        if let origLean = origFindings.torsoLeanDegrees,
           (origLean >= PoseInputGate.maxAcceptableTorsoLeanDegrees || (issues.contains(.slouching) && origLean >= 5.0)) {
            checkedObservableIssue = true
            let candLean = candFindings.torsoLeanDegrees ?? origLean
            if candLean <= origLean - max(2.0, origLean * 0.20) {
                improvedAnyIssue = true
            } else if candLean > origLean + 3.0 {
                worsenedAnyIssue = true
            }
        }

        if worsenedAnyIssue {
            return (true, false)
        }
        if checkedObservableIssue {
            return (!improvedAnyIssue, false)
        }
        if isStationary {
            return (true, false)
        }
        return (candFindings.needsImprovement && !origFindings.needsImprovement, false)
    }

    private static func computeObservableTargetStats(
        target: PoseTargetSkeleton,
        originalJoints: [VNHumanBodyPoseObservation.JointName: CGPoint],
        candidateJoints: [VNHumanBodyPoseObservation.JointName: CGPoint],
        aspectRatio: Double,
        torsoScale: Double
    ) -> (comparedCount: Int, maxIntended: Double, meanIntended: Double) {
        let baseOrig = target.originalJoints.isEmpty ? originalJoints : target.originalJoints
        var maxDisp = 0.0
        var sumDisp = 0.0
        var count = 0

        for joint in target.movableJoints {
            guard let tgt = target.joints[joint],
                  let orig = baseOrig[joint],
                  candidateJoints[joint] != nil else {
                continue
            }
            let d = hypot((Double(tgt.x - orig.x)) * aspectRatio, Double(tgt.y - orig.y)) / max(torsoScale, 0.05)
            maxDisp = max(maxDisp, d)
            sumDisp += d
            count += 1
        }
        let meanDisp = count > 0 ? (sumDisp / Double(count)) : 0.0
        return (count, maxDisp, meanDisp)
    }

    private static func evaluateHandFingerConsistency(
        original: PoseBodyAnalysis,
        candidate: PoseBodyAnalysis
    ) -> (malformed: Bool, originalCount: Int?, candidateCount: Int?) {
        guard let origHands = original.hands, !origHands.isEmpty else {
            return (false, nil, nil)
        }

        func countFingers(in hand: AnalyzedHandPose) -> Int {
            let groups: [[VNHumanHandPoseObservation.JointName]] = [
                [.thumbCMC, .thumbMP, .thumbIP, .thumbTip],
                [.indexMCP, .indexPIP, .indexDIP, .indexTip],
                [.middleMCP, .middlePIP, .middleDIP, .middleTip],
                [.ringMCP, .ringPIP, .ringDIP, .ringTip],
                [.littleMCP, .littlePIP, .littleDIP, .littleTip]
            ]
            var validFingers = 0
            for finger in groups {
                let pts = finger.compactMap { name -> CGPoint? in
                    guard let j = hand.joints[name], j.confidence >= 0.25 else { return nil }
                    return j.location
                }
                if pts.count >= 2 {
                    let minX = pts.map(\.x).min() ?? 0
                    let maxX = pts.map(\.x).max() ?? 0
                    let minY = pts.map(\.y).min() ?? 0
                    let maxY = pts.map(\.y).max() ?? 0
                    if hypot(Double(maxX - minX), Double(maxY - minY)) > 0.003 {
                        validFingers += 1
                    }
                }
            }
            return validFingers
        }

        let origCounts = origHands.map(countFingers)
        let origTotal = origCounts.reduce(0, +)

        guard let candHands = candidate.hands else {
            // 若原圖明確可見完整手掌（>= 3 指）且手腕仍在安全畫幅內，候選卻完全失去手部，判定異常
            let hasInteriorClearHand = zip(origHands, origCounts).contains { hand, fingers in
                guard fingers >= 3, let wrist = hand.joints[.wrist]?.location else { return false }
                return (0.05...0.95).contains(wrist.x) && (0.05...0.95).contains(wrist.y)
            }
            return (hasInteriorClearHand, origTotal, 0)
        }

        if candHands.isEmpty || candHands.count > origHands.count {
            return (true, origTotal, candHands.map(countFingers).reduce(0, +))
        }

        let candCounts = candHands.map(countFingers)
        let candTotal = candCounts.reduce(0, +)
        if abs(origTotal - candTotal) >= 2 || (origCounts.max() ?? 0) >= 4 && (candCounts.max() ?? 0) < 3 {
            return (true, origTotal, candTotal)
        }
        return (false, origTotal, candTotal)
    }

    private static func evaluateSupportsAndGrounding(
        original: PoseBodyAnalysis,
        origIso: [VNHumanBodyPoseObservation.JointName: Vec2],
        candSceneAlignedIso: [VNHumanBodyPoseObservation.JointName: Vec2],
        origTorsoLen: Double,
        intent: PoseIntent,
        plan: PosePlan?
    ) -> (feetFloating: Bool, supportBroken: Bool, maxAnkleLift: Double, maxSupportDrift: Double, comExcess: Double) {
        var feetFloating = false
        var supportBroken = false
        var maxAnkleLift = 0.0
        var maxSupportDrift = 0.0

        let liftThreshold = max(0.036, 0.13 * origTorsoLen)
        let contactDriftThreshold = max(0.045, 0.16 * origTorsoLen)
        let groundDriftThreshold = (intent == .redesign) ? max(0.14, 0.50 * origTorsoLen) : max(0.055, 0.20 * origTorsoLen)

        let supports = plan?.supports ?? []
        var checkedGroundAnkle = false
        var supportXPoints: [Double] = []

        for support in supports {
            let isGround = (support.type == .ground || support.type == .steps)
            let isSeat = (support.type == .chair || support.type == .sofa || support.type == .bed)
            for planJoint in support.contactJoints {
                let joint = planJoint.visionJointName
                guard let origPt = origIso[joint] else { continue }
                guard let candPt = candSceneAlignedIso[joint] else {
                    if isGround && (joint == .leftAnkle || joint == .rightAnkle) {
                        feetFloating = true
                    } else {
                        supportBroken = true
                    }
                    continue
                }

                let drift = Vec2.distance(candPt, origPt)
                let lift = candPt.y - origPt.y
                maxSupportDrift = max(maxSupportDrift, drift)

                if isGround && (joint == .leftAnkle || joint == .rightAnkle) {
                    checkedGroundAnkle = true
                    maxAnkleLift = max(maxAnkleLift, lift)
                    if lift > liftThreshold || drift > groundDriftThreshold {
                        feetFloating = true
                    }
                } else if isSeat {
                    if lift > max(0.028, 0.11 * origTorsoLen) || drift > contactDriftThreshold {
                        supportBroken = true
                    }
                } else {
                    if drift > contactDriftThreshold {
                        supportBroken = true
                    }
                }
                supportXPoints.append(candPt.x)
            }
        }

        // 若未在 supports 明列雙腳，但原圖顯然站立（非純坐姿），仍需確保腳踝接地不懸空
        let isSitting = plan?.bodySupport == .sitting || original.sittingSupportHint
        if !checkedGroundAnkle && !isSitting {
            for ankle in [VNHumanBodyPoseObservation.JointName.leftAnkle, .rightAnkle] {
                guard let origPt = origIso[ankle] else { continue }
                guard let candPt = candSceneAlignedIso[ankle] else {
                    // 只有在非 closer_upper_frame 重構圖下雙腳無故消失才算異常
                    let closerCrop = intent == .redesign &&
                        plan?.proposals.contains(where: { $0.compositionChange == .closerUpperFrame }) == true
                    if !closerCrop {
                        feetFloating = true
                    }
                    continue
                }
                let lift = candPt.y - origPt.y
                let drift = Vec2.distance(candPt, origPt)
                maxAnkleLift = max(maxAnkleLift, lift)
                if lift > liftThreshold || (intent != .redesign && drift > groundDriftThreshold) {
                    feetFloating = true
                }
                supportXPoints.append(candPt.x)
            }
        }

        if isSitting && supports.filter({ $0.type == .chair || $0.type == .sofa || $0.type == .bed }).isEmpty {
            for hip in [VNHumanBodyPoseObservation.JointName.leftHip, .rightHip, .root] {
                if let oH = origIso[hip], let cH = candSceneAlignedIso[hip] {
                    let lift = cH.y - oH.y
                    let drift = Vec2.distance(cH, oH)
                    maxSupportDrift = max(maxSupportDrift, drift)
                    if lift > max(0.028, 0.11 * origTorsoLen) || drift > contactDriftThreshold {
                        supportBroken = true
                    }
                    supportXPoints.append(oH.x)
                }
            }
        }

        // 重心：檢查候選髖中點水平投影是否落在支撐多邊形（加上合理足寬與原相既有偏移餘裕）內
        let comExcess: Double = {
            guard let candHipMid = Vec2.midpoint(candSceneAlignedIso[.leftHip], candSceneAlignedIso[.rightHip]) ?? candSceneAlignedIso[.root] else {
                return 0.0
            }
            if supportXPoints.isEmpty {
                for fallback in [VNHumanBodyPoseObservation.JointName.leftAnkle, .rightAnkle, .leftHip, .rightHip] {
                    if let p = candSceneAlignedIso[fallback] {
                        supportXPoints.append(p.x)
                    }
                }
            }
            guard let minSupportX = supportXPoints.min(), let maxSupportX = supportXPoints.max() else {
                return 0.0
            }
            let pad = max(0.04, 0.22 * origTorsoLen)
            let origExcess: Double = {
                guard let origHipMid = Vec2.midpoint(origIso[.leftHip], origIso[.rightHip]) ?? origIso[.root] else { return 0.0 }
                let origSupports = [origIso[.leftAnkle], origIso[.rightAnkle]].compactMap { $0?.x }
                guard let oMin = origSupports.min(), let oMax = origSupports.max() else { return 0.0 }
                return max(0.0, max((oMin - pad) - origHipMid.x, origHipMid.x - (oMax + pad)))
            }()
            let candRawExcess = max(0.0, max((minSupportX - pad) - candHipMid.x, candHipMid.x - (maxSupportX + pad)))
            return max(0.0, candRawExcess - origExcess)
        }()

        return (feetFloating, supportBroken, maxAnkleLift, maxSupportDrift, comExcess)
    }

    private static func computeMotionAndCropStats(
        origIso: [VNHumanBodyPoseObservation.JointName: Vec2],
        candIso: [VNHumanBodyPoseObservation.JointName: Vec2],
        movableJoints: Set<VNHumanBodyPoseObservation.JointName>,
        origTorsoLen: Double
    ) -> (
        movableDisplacement: Double,
        internalProcrustesChange: Double,
        maxBoneAngleDeltaDegrees: Double,
        globalScaleChange: Double,
        globalTranslation: Double
    ) {
        let sharedKeys = origIso.keys.filter { candIso[$0] != nil }
        guard sharedKeys.count >= 2 else {
            return (0.0, 0.0, 0.0, 0.0, 0.0)
        }

        let srcPts = sharedKeys.compactMap { origIso[$0] }
        let dstPts = sharedKeys.compactMap { candIso[$0] }
        let similarity = fitSimilarityTransform(from: srcPts, to: dstPts)
        let globalScaleChange = similarity.map { abs($0.scale - 1.0) } ?? 0.0
        let globalTranslation = similarity.map { Vec2.distance($0.srcMean, $0.dstMean) } ?? 0.0

        var rawSum = 0.0
        var residualSum = 0.0
        var maxResidual = 0.0
        var movableCount = 0

        for key in sharedKeys {
            guard let oPt = origIso[key], let cPt = candIso[key] else { continue }
            let rawDisp = Vec2.distance(oPt, cPt) / origTorsoLen
            let alignedOrig = similarity?.apply(oPt) ?? oPt
            let residual = Vec2.distance(alignedOrig, cPt) / origTorsoLen

            if movableJoints.contains(key) || movableJoints.isEmpty {
                rawSum += rawDisp
                residualSum += residual
                maxResidual = max(maxResidual, residual)
                movableCount += 1
            }
        }

        let meanRaw = movableCount > 0 ? (rawSum / Double(movableCount)) : 0.0
        let meanRes = movableCount > 0 ? (residualSum / Double(movableCount)) : 0.0
        let internalChange = max(meanRes, maxResidual * 0.55)

        // 以相對骨段夾角（以兩段連接骨或髖軸為基準，對全圖平移／縮放／旋轉完全不變）量測真實關節折彎與肩線改變
        let bonePairs: [(VNHumanBodyPoseObservation.JointName, VNHumanBodyPoseObservation.JointName)] = [
            (.leftShoulder, .rightShoulder),
            (.root, .neck),
            (.neck, .nose),
            (.leftShoulder, .leftElbow),
            (.leftElbow, .leftWrist),
            (.rightShoulder, .rightElbow),
            (.rightElbow, .rightWrist),
            (.leftHip, .leftKnee),
            (.leftKnee, .leftAnkle),
            (.rightHip, .rightKnee),
            (.rightKnee, .rightAnkle)
        ]

        func baselineAngle(_ joints: [VNHumanBodyPoseObservation.JointName: Vec2]) -> Double? {
            if let lh = joints[.leftHip], let rh = joints[.rightHip], Vec2.distance(lh, rh) > 1e-4 {
                return atan2(lh.y - rh.y, lh.x - rh.x) * 180.0 / .pi
            }
            if let r = joints[.root], let n = joints[.neck], Vec2.distance(r, n) > 1e-4 {
                return atan2(n.y - r.y, n.x - r.x) * 180.0 / .pi
            }
            return nil
        }

        let origBase = baselineAngle(origIso)
        let candBase = baselineAngle(candIso)
        var maxAngleDelta = 0.0

        for (a, b) in bonePairs {
            guard let oa = origIso[a], let ob = origIso[b],
                  let ca = candIso[a], let cb = candIso[b],
                  Vec2.distance(oa, ob) > 0.01, Vec2.distance(ca, cb) > 0.01 else {
                continue
            }
            let oAng = atan2(ob.y - oa.y, ob.x - oa.x) * 180.0 / .pi - (origBase ?? 0.0)
            let cAng = atan2(cb.y - ca.y, cb.x - ca.x) * 180.0 / .pi - (candBase ?? 0.0)
            maxAngleDelta = max(maxAngleDelta, abs(angleDeltaDegrees(cAng, oAng)))
        }

        return (meanRaw, internalChange, maxAngleDelta, globalScaleChange, globalTranslation)
    }

    private static func minInternalMotionThreshold(for intent: PoseIntent) -> Double {
        switch intent {
        case .posture: return 0.020
        case .arrange: return 0.030
        case .redesign: return 0.055
        }
    }

    private static func minBoneAngleThreshold(for intent: PoseIntent) -> Double {
        switch intent {
        case .posture: return 3.0
        case .arrange: return 4.5
        case .redesign: return 8.0
        }
    }

    private static func computeGlobalColorShift(original: UprightRGBAImage, candidate: UprightRGBAImage) -> Double {
        let size = 48
        guard let oSmall = try? OrientedImageCodec.resizeToRGBA8(original.cgImage, targetWidth: size, targetHeight: size),
              let cSmall = try? OrientedImageCodec.resizeToRGBA8(candidate.cgImage, targetWidth: size, targetHeight: size) else {
            return 0.0
        }

        var diffSum = 0.0
        var count = 0
        oSmall.rgbaBytes.withUnsafeBytes { oRaw in
            cSmall.rgbaBytes.withUnsafeBytes { cRaw in
                guard let oPtr = oRaw.bindMemory(to: UInt8.self).baseAddress,
                      let cPtr = cRaw.bindMemory(to: UInt8.self).baseAddress else { return }
                for y in 0..<size {
                    for x in 0..<size {
                        let oOff = y * oSmall.bytesPerRow + x * 4
                        let cOff = y * cSmall.bytesPerRow + x * 4
                        let dr = abs(Double(oPtr[oOff]) - Double(cPtr[cOff]))
                        let dg = abs(Double(oPtr[oOff + 1]) - Double(cPtr[cOff + 1]))
                        let db = abs(Double(oPtr[oOff + 2]) - Double(cPtr[cOff + 2]))
                        diffSum += (dr + dg + db) / (3.0 * 255.0)
                        count += 1
                    }
                }
            }
        }
        return count > 0 ? (diffSum / Double(count)) : 0.0
    }

    private static func hasCloseAdditionalPerson(
        _ candidate: PoseBodyAnalysis,
        relativeTo original: PoseBodyAnalysis
    ) -> Bool {
        let validBodies = candidate.bodies.filter {
            !$0.confidentJoints().isEmpty || ($0.boundingBox.width > 0 && $0.boundingBox.height > 0)
        }
        let validFaces = candidate.faces.filter {
            $0.confidence >= PoseInputGate.minimumFaceConfidence &&
            $0.boundingBox.width > 0 && $0.boundingBox.height > 0
        }
        let origBodies = original.bodies.filter {
            !$0.confidentJoints().isEmpty || ($0.boundingBox.width > 0 && $0.boundingBox.height > 0)
        }
        let origFaces = original.faces.filter {
            $0.confidence >= PoseInputGate.minimumFaceConfidence &&
            $0.boundingBox.width > 0 && $0.boundingBox.height > 0
        }

        guard validBodies.count > max(1, origBodies.count) || validFaces.count > max(1, origFaces.count),
              let primaryBody = candidate.primaryBody else {
            return false
        }
        let primaryBox = candidate.primaryFace.map { primaryBody.boundingBox.union($0.boundingBox) } ?? primaryBody.boundingBox

        for body in validBodies where body != primaryBody {
            let gap = edgeGap(between: primaryBox, and: body.boundingBox)
            let threshold = max(PoseInputGate.maximumClosePersonGap, min(primaryBox.width, body.boundingBox.width) * 0.20)
            if gap <= threshold {
                return true
            }
        }
        for face in validFaces where face != candidate.primaryFace {
            let gap = edgeGap(between: primaryBox, and: face.boundingBox)
            if gap <= PoseInputGate.maximumClosePersonGap {
                return true
            }
        }
        return false
    }

    private static func applyJudgeGates(
        _ judge: PoseJudge,
        rejectCollector: (PoseFidelityHardReject) -> Void
    ) {
        if judge.confidence < minJudgeConfidence || judge.rejectReasons.contains(.lowConfidence) {
            rejectCollector(.lowJudgeConfidence)
        }
        if !judge.identitySame || judge.rejectReasons.contains(.identityChanged) {
            rejectCollector(.faceAppearanceMismatch)
        }
        if !judge.expressionSame || judge.rejectReasons.contains(.expressionDrift) {
            rejectCollector(.expressionDrift)
        }
        if !judge.gazeSame || judge.rejectReasons.contains(.gazeDrift) {
            rejectCollector(.gazeDrift)
        }
        if !judge.bodyShapeSame || judge.rejectReasons.contains(.bodyShapeChanged) {
            rejectCollector(.bodyShapeChanged)
        }
        if !judge.headBodyRatioOK || judge.rejectReasons.contains(.proportionDistortion) {
            rejectCollector(.headBodyRatioDistorted)
        }
        if !judge.handsOK || judge.rejectReasons.contains(.handsMalformed) {
            rejectCollector(.handMalformed)
        }
        if !judge.feetGrounded || judge.rejectReasons.contains(.feetFloating) {
            rejectCollector(.feetNotGrounded)
        }
        if !judge.supportsContinuous || judge.rejectReasons.contains(.supportBroken) {
            rejectCollector(.supportContactLost)
        }
        if !judge.heldObjectsIntact || !judge.clothingLogoIntact ||
           judge.rejectReasons.contains(.heldObjectDistorted) || judge.rejectReasons.contains(.clothingLogoDistorted) {
            rejectCollector(.heldObjectOrClothingBroken)
        }
        if !judge.backgroundLinesOK || judge.rejectReasons.contains(.backgroundWarped) {
            rejectCollector(.backgroundStructureDistorted)
        }
        if !judge.occlusionFillOK || judge.rejectReasons.contains(.occlusionFillArtifact) {
            rejectCollector(.occlusionFillArtifact)
        }
        if !judge.lightingShadowOK || judge.rejectReasons.contains(.lightingShadowMismatch) {
            rejectCollector(.lightingOrShadowMismatch)
        }
        if !judge.poseChanged || judge.rejectReasons.contains(.poseUnchanged) {
            rejectCollector(.poseUnchanged)
        }
        if !judge.poseImproved || judge.rejectReasons.contains(.poseNotImproved) {
            rejectCollector(.poseNotImproved)
        }
    }

    // MARK: - Math Utilities

    struct Vec2: Equatable, Sendable {
        var x: Double
        var y: Double

        init(_ x: Double, _ y: Double) {
            self.x = x
            self.y = y
        }

        static let zero = Vec2(0.0, 0.0)

        var length: Double {
            hypot(x, y)
        }

        var normalized: Vec2 {
            let len = length
            guard len > 1e-12 else { return .zero }
            return Vec2(x / len, y / len)
        }

        static func distance(_ a: Vec2, _ b: Vec2) -> Double {
            hypot(a.x - b.x, a.y - b.y)
        }

        static func midpoint(_ a: Vec2?, _ b: Vec2?) -> Vec2? {
            guard let a, let b else { return nil }
            return Vec2((a.x + b.x) * 0.5, (a.y + b.y) * 0.5)
        }

        static func + (lhs: Vec2, rhs: Vec2) -> Vec2 {
            Vec2(lhs.x + rhs.x, lhs.y + rhs.y)
        }

        static func - (lhs: Vec2, rhs: Vec2) -> Vec2 {
            Vec2(lhs.x - rhs.x, lhs.y - rhs.y)
        }

        static func * (lhs: Vec2, scalar: Double) -> Vec2 {
            Vec2(lhs.x * scalar, lhs.y * scalar)
        }

        static func / (lhs: Vec2, scalar: Double) -> Vec2 {
            Vec2(lhs.x / scalar, lhs.y / scalar)
        }
    }

    private static func relativeDeviation(_ a: Double, _ b: Double) -> Double {
        let lo = min(a, b)
        let hi = max(a, b)
        guard lo > 1e-6 else { return 1.0 }
        return (hi / lo) - 1.0
    }

    private static func edgeGap(between lhs: CGRect, and rhs: CGRect) -> CGFloat {
        let dx = max(0, max(lhs.minX - rhs.maxX, rhs.minX - lhs.maxX))
        let dy = max(0, max(lhs.minY - rhs.maxY, rhs.minY - lhs.maxY))
        return hypot(dx, dy)
    }

    private static func angleDeltaDegrees(_ a: Double, _ b: Double) -> Double {
        var delta = (a - b).truncatingRemainder(dividingBy: 360.0)
        if delta > 180.0 { delta -= 360.0 }
        if delta < -180.0 { delta += 360.0 }
        return delta
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
