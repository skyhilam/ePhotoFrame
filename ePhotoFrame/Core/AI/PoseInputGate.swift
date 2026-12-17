import CoreGraphics
import Foundation
import Vision

/// 單純可觀察的 2D 幾何體態分析結果（不含任何臨床或 3D 推論，亦不含醫學用語）。
public struct PostureFindings: Equatable, Sendable {
    /// 原始肩線相對影像水平的傾角（度，逆時針為正）；缺少雙肩座標時為 nil。
    public let rawShoulderTiltDegrees: Double?
    /// 扣除正常相機／地平斜角或肩髖同向傾基準後的有效肩線傾角（度，非負）。
    public let shoulderTiltDegrees: Double?
    /// 採用的水平基準傾角（度，逆時針為正）。
    public let baselineTiltDegrees: Double
    /// 頭部位置相對雙肩中點沿修正後水平軸的偏移比例（以軀幹長度或肩寬為基準）；缺少必要座標時為 nil。
    public let headForwardOffsetRatio: Double?
    /// 軀幹中軸相對修正後垂線的前傾／傾側角度（度，非負）；缺少雙肩或雙髖時為 nil。
    public let torsoLeanDegrees: Double?
    /// 是否偵測並抵銷了正常相機／場景斜角（地平傾斜或肩髖同向傾）。
    public let hasCameraTiltCompensation: Bool
    /// 是否發現可透過微調體態改善的明確 2D 幾何偏差；為 false 時應優先保留原相。
    public let needsImprovement: Bool
    /// 以香港繁體中文描述的可觀察 2D 幾何觀察（無醫學用語）。
    public let observations: [String]

    public init(
        rawShoulderTiltDegrees: Double?,
        shoulderTiltDegrees: Double?,
        baselineTiltDegrees: Double,
        headForwardOffsetRatio: Double?,
        torsoLeanDegrees: Double?,
        hasCameraTiltCompensation: Bool,
        needsImprovement: Bool,
        observations: [String]
    ) {
        self.rawShoulderTiltDegrees = rawShoulderTiltDegrees
        self.shoulderTiltDegrees = shoulderTiltDegrees
        self.baselineTiltDegrees = baselineTiltDegrees
        self.headForwardOffsetRatio = headForwardOffsetRatio
        self.torsoLeanDegrees = torsoLeanDegrees
        self.hasCameraTiltCompensation = hasCameraTiltCompensation
        self.needsImprovement = needsImprovement
        self.observations = observations
    }
}

/// 僅依本機分析結果計算可觀察的 2D 體態幾何（肩線傾角、頭部前移比例、軀幹前傾），並排除正常相機斜角誤判。
public func postureFindings(_ analysis: PoseBodyAnalysis) -> PostureFindings {
    PoseInputGate.computePostureFindings(analysis)
}

/// 上傳前閘門通過後提供的幾何與環境事實摘要。
public struct PoseGateFacts: Equatable, Sendable {
    public let intent: PoseIntent
    public let primaryFace: AnalyzedFace
    public let primaryBody: AnalyzedBodyPose
    public let availableBodyJoints: Set<VNHumanBodyPoseObservation.JointName>
    public let sittingSupportLikely: Bool
    public let postureFindings: PostureFindings
    public let maskSource: MaskSource
    public let isSubjectRegionHeuristic: Bool
    public let subjectBoundingBox: CGRect

    public init(
        intent: PoseIntent,
        primaryFace: AnalyzedFace,
        primaryBody: AnalyzedBodyPose,
        availableBodyJoints: Set<VNHumanBodyPoseObservation.JointName>,
        sittingSupportLikely: Bool,
        postureFindings: PostureFindings,
        maskSource: MaskSource,
        isSubjectRegionHeuristic: Bool,
        subjectBoundingBox: CGRect
    ) {
        self.intent = intent
        self.primaryFace = primaryFace
        self.primaryBody = primaryBody
        self.availableBodyJoints = availableBodyJoints
        self.sittingSupportLikely = sittingSupportLikely
        self.postureFindings = postureFindings
        self.maskSource = maskSource
        self.isSubjectRegionHeuristic = isSubjectRegionHeuristic
        self.subjectBoundingBox = subjectBoundingBox
    }
}

/// 上傳前本機閘門拒絕原因（提供給用戶的香港繁體中文原因完全不含技術名詞）。
public enum PoseRejectionReason: Equatable, Sendable {
    case noPerson
    case closeMultiplePeople
    case smallFace
    case blurry
    case extremeWideAngle
    case severeOcclusion
    case insufficientJoints

    /// 供介面顯示的香港繁體中文原因說明（不含技術名詞）。
    public var localizedReason: String {
        switch self {
        case .noPerson:
            return "未能在相片中找到清晰的人物。"
        case .closeMultiplePeople:
            return "畫面中有多於一人距離太近或重疊，較難單獨調整姿勢。"
        case .smallFace:
            return "人物臉部在畫面中太細，較難準確保留神態與五官。"
        case .blurry:
            return "人物臉部與身體畫面較模糊，較難自然保留原有細節。"
        case .extremeWideAngle:
            return "相片屬超廣角拍攝或透視變形過強，較難自然調整姿勢。"
        case .severeOcclusion:
            return "人物臉部或身體被明顯遮擋，較難準確判斷原有動作。"
        case .insufficientJoints:
            return "畫面未完整拍到目前檔位所需的身體位置，較難按目標安全調整。"
        }
    }
}

/// 上傳前本機輸入閘門判定結果。
public enum PoseGateOutcome: Equatable, Sendable {
    case eligible(PoseGateFacts)
    case rejected(PoseRejectionReason, suggestion: PoseIntent?)

    /// 組合拒絕原因與可選降級建議的香港繁體中文提示（只會建議更低檔位，絕不自動變更或升檔）。
    public var localizedSummary: String? {
        switch self {
        case .eligible:
            return nil
        case .rejected(let reason, let suggestion):
            guard let suggestion else {
                return reason.localizedReason
            }
            return "\(reason.localizedReason)建議可改試較保守的「\(suggestion.title)」。"
        }
    }
}

/// 在任何相片上傳遠端模型前執行的純本機輸入品質與骨架完整度檢查閘門。
public enum PoseInputGate {
    public static let minimumFaceConfidence: Float = 0.30
    public static let minimumJointConfidence: Float = 0.25
    public static let minimumFaceHeightFraction: CGFloat = 0.04
    public static let maximumClosePersonGap: CGFloat = 0.10
    public static let minimumLaplacianVariance: Double = 20.0
    public static let minimumFaceLaplacianVariance: Double = 12.0
    public static let minimumFocalLength35mm: Double = 20.0
    public static let minimumMaskCoverageFraction: Double = 0.25

    public static let maxAcceptableShoulderTiltDegrees: Double = 6.0
    public static let maxAcceptableHeadForwardRatio: Double = 0.16
    public static let maxAcceptableFrontalHeadOffsetRatio: Double = 0.22
    public static let maxAcceptableTorsoLeanDegrees: Double = 9.0
    public static let cameraTiltAlignmentToleranceDegrees: Double = 5.5

    public static func evaluate(
        _ analysis: PoseBodyAnalysis,
        intent: PoseIntent
    ) -> PoseGateOutcome {
        let validFaces = analysis.faces.filter {
            isFinitePositive($0.boundingBox) && $0.confidence >= minimumFaceConfidence
        }
        let validBodies = analysis.bodies.filter {
            !$0.confidentJoints(minimumConfidence: minimumJointConfidence).isEmpty ||
            isFinitePositive($0.boundingBox)
        }

        // 1. 無人
        if validFaces.isEmpty && validBodies.isEmpty {
            return .rejected(.noPerson, suggestion: nil)
        }

        let primaryBody = selectPrimaryBody(from: validBodies)
        let primaryFace = selectPrimaryFace(from: validFaces, matching: primaryBody)

        // 2. 緊貼多人（第二人框與主體重疊或距離過近）
        if hasCloseMultiplePeople(
            primaryFace: primaryFace,
            primaryBody: primaryBody,
            allFaces: validFaces,
            allBodies: validBodies
        ) {
            return .rejected(.closeMultiplePeople, suggestion: nil)
        }

        // 若有人體骨架但完全找不到有效人臉，視為臉部嚴重遮擋或背對鏡頭
        guard let primaryFace else {
            return .rejected(.severeOcclusion, suggestion: nil)
        }

        // 3. 小臉（臉高比例過低）
        let unitRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        let clippedFaceBox = primaryFace.boundingBox.intersection(unitRect)
        guard !clippedFaceBox.isNull,
              clippedFaceBox.height >= minimumFaceHeightFraction,
              clippedFaceBox.width > 0 else {
            return .rejected(.smallFace, suggestion: nil)
        }

        // 4. 模糊（臉部及軀幹區 Laplacian 方差低於閾值）
        if isBlurry(analysis.sharpness) {
            return .rejected(.blurry, suggestion: nil)
        }

        // 5. 極端廣角（35mm 等效焦距 < 20mm，或無 EXIF 時頭身投影比例極端）
        if isExtremeWideAngle(analysis: analysis, face: primaryFace, body: primaryBody) {
            return .rejected(.extremeWideAngle, suggestion: nil)
        }

        // 6. 嚴重遮擋（臉部五官缺失、遮罩前景覆蓋率過低，或主體在尚有足夠空間的畫面內嚴重缺損）
        if hasSevereOcclusion(analysis: analysis, face: primaryFace, body: primaryBody) {
            return .rejected(.severeOcclusion, suggestion: nil)
        }

        guard let primaryBody else {
            // 僅有大頭照／特寫臉部而沒有可用身體關節，屬可用關節不足，即使最低檔矯正體態亦無法處理
            return .rejected(.insufficientJoints, suggestion: nil)
        }

        let joints = primaryBody.confidentJoints(minimumConfidence: minimumJointConfidence)
        let availableJointSet = Set(joints.keys)
        let sittingSupported = isSittingSupported(analysis: analysis, body: primaryBody)

        // 7. 依各檔位要求檢查可用關節；不符時僅可建議較低檔位（不可自動更改設定、升檔或加費）
        if !meetsJointRequirements(intent: intent, joints: joints, sittingSupported: sittingSupported) {
            let suggestion = lowerTierSuggestion(
                for: intent,
                joints: joints,
                sittingSupported: sittingSupported
            )
            return .rejected(.insufficientJoints, suggestion: suggestion)
        }

        let findings = computePostureFindings(analysis)
        let subjectBox = analysis.subjectRegionBox
            ?? primaryBody.boundingBox.union(clippedFaceBox)

        return .eligible(
            PoseGateFacts(
                intent: intent,
                primaryFace: primaryFace,
                primaryBody: primaryBody,
                availableBodyJoints: availableJointSet,
                sittingSupportLikely: sittingSupported,
                postureFindings: findings,
                maskSource: analysis.maskSource,
                isSubjectRegionHeuristic: analysis.isSubjectRegionHeuristic,
                subjectBoundingBox: subjectBox
            )
        )
    }

    // MARK: - Gate Checks

    private static func selectPrimaryBody(from bodies: [AnalyzedBodyPose]) -> AnalyzedBodyPose? {
        bodies.max { lhs, rhs in
            let lhsArea = Double(max(0.01, lhs.boundingBox.width * lhs.boundingBox.height))
            let rhsArea = Double(max(0.01, rhs.boundingBox.width * rhs.boundingBox.height))
            let lhsCount = Double(max(1, lhs.confidentJoints(minimumConfidence: minimumJointConfidence).count))
            let rhsCount = Double(max(1, rhs.confidentJoints(minimumConfidence: minimumJointConfidence).count))
            let lhsScore = lhsArea * Double(max(lhs.confidence, 0.1)) * (1.0 + lhsCount * 0.1)
            let rhsScore = rhsArea * Double(max(rhs.confidence, 0.1)) * (1.0 + rhsCount * 0.1)
            return lhsScore < rhsScore
        }
    }

    private static func selectPrimaryFace(
        from faces: [AnalyzedFace],
        matching body: AnalyzedBodyPose?
    ) -> AnalyzedFace? {
        guard !faces.isEmpty else { return nil }
        if let body, isFinitePositive(body.boundingBox) {
            let expanded = body.boundingBox.insetBy(
                dx: -body.boundingBox.width * 0.12,
                dy: -body.boundingBox.height * 0.12
            )
            let candidates = faces.filter { face in
                expanded.contains(CGPoint(x: face.boundingBox.midX, y: face.boundingBox.midY)) ||
                !face.boundingBox.intersection(expanded).isNull
            }
            if let matched = candidates.max(by: { facePriority($0) < facePriority($1) }) {
                return matched
            }
        }
        return faces.max { facePriority($0) < facePriority($1) }
    }

    private static func facePriority(_ face: AnalyzedFace) -> Double {
        Double(face.boundingBox.width * face.boundingBox.height) * Double(max(face.confidence, 0.1))
    }

    private static func hasCloseMultiplePeople(
        primaryFace: AnalyzedFace?,
        primaryBody: AnalyzedBodyPose?,
        allFaces: [AnalyzedFace],
        allBodies: [AnalyzedBodyPose]
    ) -> Bool {
        var primaryBox: CGRect?
        if let body = primaryBody, isFinitePositive(body.boundingBox) {
            primaryBox = body.boundingBox
        }
        if let face = primaryFace, isFinitePositive(face.boundingBox) {
            primaryBox = primaryBox.map { $0.union(face.boundingBox) } ?? face.boundingBox
        }
        guard let subjectBox = primaryBox else { return false }

        let otherBodies = allBodies.filter { candidate in
            guard let primaryBody else { return true }
            return candidate != primaryBody
        }
        for otherBody in otherBodies where isFinitePositive(otherBody.boundingBox) {
            let gap = edgeGap(between: subjectBox, and: otherBody.boundingBox)
            let threshold = max(maximumClosePersonGap, min(subjectBox.width, otherBody.boundingBox.width) * 0.20)
            if gap <= threshold {
                return true
            }
        }

        let otherFaces = allFaces.filter { candidate in
            guard let primaryFace else { return true }
            return candidate != primaryFace
        }
        for otherFace in otherFaces where isFinitePositive(otherFace.boundingBox) {
            // 若第二張臉已落在前面檢查過的其他人物框內則不重複限制，否則與主體框比對距離
            let coveredBySeparatedBody = otherBodies.contains { body in
                isFinitePositive(body.boundingBox) &&
                body.boundingBox.contains(CGPoint(x: otherFace.boundingBox.midX, y: otherFace.boundingBox.midY)) &&
                edgeGap(between: subjectBox, and: body.boundingBox) > max(maximumClosePersonGap, min(subjectBox.width, body.boundingBox.width) * 0.20)
            }
            if coveredBySeparatedBody { continue }

            let gap = edgeGap(between: subjectBox, and: otherFace.boundingBox)
            if gap <= maximumClosePersonGap {
                return true
            }
        }

        return false
    }

    private static func edgeGap(between lhs: CGRect, and rhs: CGRect) -> CGFloat {
        let dx = max(0, max(lhs.minX - rhs.maxX, rhs.minX - lhs.maxX))
        let dy = max(0, max(lhs.minY - rhs.maxY, rhs.minY - lhs.maxY))
        return hypot(dx, dy)
    }

    private static func isBlurry(_ sharpness: RegionSharpnessMetrics?) -> Bool {
        guard let sharpness else { return false }
        switch (sharpness.faceLaplacianVariance, sharpness.torsoLaplacianVariance) {
        case (.some(let face), .some(let torso)):
            if face < minimumFaceLaplacianVariance { return true }
            if face < minimumLaplacianVariance && torso < minimumLaplacianVariance { return true }
            let weighted = 0.6 * face + 0.4 * torso
            return weighted < minimumLaplacianVariance
        case (.some(let face), .none):
            return face < minimumLaplacianVariance
        case (.none, .some(let torso)):
            return torso < minimumLaplacianVariance
        case (.none, .none):
            return false
        }
    }

    private static func isExtremeWideAngle(
        analysis: PoseBodyAnalysis,
        face: AnalyzedFace,
        body: AnalyzedBodyPose?
    ) -> Bool {
        if let focal = analysis.focalLength35mm, focal.isFinite, focal > 0 {
            return focal < minimumFocalLength35mm
        }

        // 無 EXIF 焦距時，依直立影像實比例檢查頭身投影比例是否出現極端廣角變形
        guard let body else { return false }
        let aspect = max(0.1, analysis.imageDimensions.aspectRatio)
        let joints = body.confidentJoints(minimumConfidence: minimumJointConfidence)

        let faceH = Double(face.boundingBox.height)
        let faceW = Double(face.boundingBox.width) * aspect

        let shoulderMid = midpoint(joints[.leftShoulder]?.location, joints[.rightShoulder]?.location) ?? joints[.neck]?.location
        let hipMid = midpoint(joints[.leftHip]?.location, joints[.rightHip]?.location) ?? joints[.root]?.location

        if let shoulderMid, let hipMid {
            let torsoLen = hypot((shoulderMid.x - hipMid.x) * aspect, shoulderMid.y - hipMid.y)
            if torsoLen > 0.04 {
                let faceToTorso = faceH / torsoLen
                if faceToTorso > 1.15 || faceToTorso < 0.12 {
                    return true
                }
            }
        }

        if let ls = joints[.leftShoulder]?.location,
           let rs = joints[.rightShoulder]?.location {
            let shoulderSpan = hypot((ls.x - rs.x) * aspect, ls.y - rs.y)
            let yawAbs = abs(face.yaw ?? 0.0)
            if shoulderSpan > 0.05 && yawAbs < 0.45 {
                if (faceW / shoulderSpan) > 0.92 {
                    return true
                }
            }
        }

        if joints[.leftAnkle] != nil || joints[.rightAnkle] != nil,
           let bodyBounds = PoseBodyAnalysis.boundingBox(of: joints.values.map(\.location)) {
            let fullHeight = Double(max(bodyBounds.maxY, face.boundingBox.maxY) - bodyBounds.minY)
            if fullHeight > 0.15 && (faceH / fullHeight) > 0.55 {
                return true
            }
        }

        return false
    }

    private static func hasSevereOcclusion(
        analysis: PoseBodyAnalysis,
        face: AnalyzedFace,
        body: AnalyzedBodyPose?
    ) -> Bool {
        // 1. 有提供臉部 landmarks 時，眼／鼻／唇核心區域過少代表臉部被明顯遮擋
        if let landmarks = face.landmarks, !landmarks.hasCoreFacialRegions {
            return true
        }

        // 2. 若有人物分割遮罩，檢驗臉框及軀幹區前景覆蓋率是否過低（大片前景遮擋物擋住主體）
        if analysis.maskSource == .personSegmentation, let mask = analysis.personMask {
            if mask.foregroundFraction(in: face.boundingBox) < minimumMaskCoverageFraction {
                return true
            }
            if let body {
                let torsoKeys: [VNHumanBodyPoseObservation.JointName] = [
                    .leftShoulder, .rightShoulder, .leftHip, .rightHip
                ]
                let torsoPoints = torsoKeys.compactMap { body.joint($0, minimumConfidence: minimumJointConfidence)?.location }
                if torsoPoints.count >= 3, let torsoRect = PoseBodyAnalysis.boundingBox(of: torsoPoints),
                   torsoRect.width > 0.05, torsoRect.height > 0.05 {
                    if mask.foregroundFraction(in: torsoRect) < minimumMaskCoverageFraction {
                        return true
                    }
                }
            }
        }

        // 3. 畫面下方仍有足夠身體空間（非緊貼特寫大頭照），卻幾乎完全缺乏軀幹與關節，或中段完全斷裂（見下肢卻缺雙肩或髖）
        let joints = body?.confidentJoints(minimumConfidence: minimumJointConfidence) ?? [:]
        let hasAnyLowerLimb = joints[.leftKnee] != nil || joints[.rightKnee] != nil ||
            joints[.leftAnkle] != nil || joints[.rightAnkle] != nil
        let hasShoulder = joints[.leftShoulder] != nil || joints[.rightShoulder] != nil
        let hasHip = joints[.leftHip] != nil || joints[.rightHip] != nil || joints[.root] != nil

        if hasAnyLowerLimb && (!hasShoulder || !hasHip) {
            return true
        }

        let hasSpaceBelowFace = face.boundingBox.minY > 0.30 && face.boundingBox.height < 0.35
        if hasSpaceBelowFace && !hasShoulder && !hasHip && joints.count < 3 {
            return true
        }

        return false
    }

    private static func isSittingSupported(
        analysis: PoseBodyAnalysis,
        body: AnalyzedBodyPose
    ) -> Bool {
        if analysis.sittingSupportHint {
            return true
        }

        let joints = body.confidentJoints(minimumConfidence: minimumJointConfidence)
        let shoulderMid = midpoint(joints[.leftShoulder]?.location, joints[.rightShoulder]?.location) ?? joints[.neck]?.location
        let hipMid = midpoint(joints[.leftHip]?.location, joints[.rightHip]?.location) ?? joints[.root]?.location
        guard let shoulderMid, let hipMid else { return false }

        let aspect = max(0.1, analysis.imageDimensions.aspectRatio)
        let torsoLength = hypot((shoulderMid.x - hipMid.x) * aspect, shoulderMid.y - hipMid.y)
        guard torsoLength > 0.05 else { return false }

        let hipKneePairs: [(VNHumanBodyPoseObservation.JointName, VNHumanBodyPoseObservation.JointName)] = [
            (.leftHip, .leftKnee),
            (.rightHip, .rightKnee)
        ]

        for (hipKey, kneeKey) in hipKneePairs {
            guard let hip = joints[hipKey]?.location,
                  let knee = joints[kneeKey]?.location else {
                continue
            }
            let verticalDrop = Double(hip.y - knee.y)
            let horizontalSpan = Double(abs(knee.x - hip.x)) * aspect
            let thighLength = hypot(horizontalSpan, verticalDrop)

            // 坐姿時大腿近水平或向前屈曲：膝蓋垂直低於髖的比例明顯小於直立狀態
            let dropRatio = verticalDrop / torsoLength
            if dropRatio <= 0.58 && (horizontalSpan >= torsoLength * 0.22 || dropRatio <= 0.40) && thighLength >= torsoLength * 0.18 {
                return true
            }
        }
        return false
    }

    private static func meetsJointRequirements(
        intent: PoseIntent,
        joints: [VNHumanBodyPoseObservation.JointName: AnalyzedJoint],
        sittingSupported: Bool
    ) -> Bool {
        let hasPostureBase =
            joints[.leftShoulder] != nil &&
            joints[.rightShoulder] != nil &&
            (joints[.nose] != nil || joints[.neck] != nil) &&
            (joints[.leftHip] != nil || joints[.rightHip] != nil)

        switch intent {
        case .posture:
            return hasPostureBase
        case .arrange, .redesign:
            guard hasPostureBase else { return false }
            let hasLeftLeg = joints[.leftKnee] != nil && joints[.leftAnkle] != nil
            let hasRightLeg = joints[.rightKnee] != nil && joints[.rightAnkle] != nil
            return hasLeftLeg || hasRightLeg || sittingSupported
        }
    }

    private static func lowerTierSuggestion(
        for intent: PoseIntent,
        joints: [VNHumanBodyPoseObservation.JointName: AnalyzedJoint],
        sittingSupported: Bool
    ) -> PoseIntent? {
        let lowerCandidates = PoseIntent.allCases
            .filter { $0 < intent }
            .sorted(by: >)

        for candidate in lowerCandidates {
            if meetsJointRequirements(intent: candidate, joints: joints, sittingSupported: sittingSupported) {
                return candidate
            }
        }
        return nil
    }

    // MARK: - Observable 2D Posture Geometry

    static func computePostureFindings(_ analysis: PoseBodyAnalysis) -> PostureFindings {
        guard let body = analysis.primaryBody else {
            return PostureFindings(
                rawShoulderTiltDegrees: nil,
                shoulderTiltDegrees: nil,
                baselineTiltDegrees: analysis.sceneTiltDegrees ?? 0.0,
                headForwardOffsetRatio: nil,
                torsoLeanDegrees: nil,
                hasCameraTiltCompensation: false,
                needsImprovement: false,
                observations: ["目前未見完整上身座標，暫未判定體態傾側或前傾。"]
            )
        }

        let joints = body.confidentJoints(minimumConfidence: minimumJointConfidence)
        let aspect = max(0.1, Double(analysis.imageDimensions.aspectRatio))

        func pixelPoint(_ pt: CGPoint) -> CGPoint {
            CGPoint(x: pt.x * aspect, y: Double(pt.y))
        }

        let leftShoulder = joints[.leftShoulder]?.location.map(pixelPoint)
        let rightShoulder = joints[.rightShoulder]?.location.map(pixelPoint)
        let leftHip = joints[.leftHip]?.location.map(pixelPoint)
        let rightHip = joints[.rightHip]?.location.map(pixelPoint)
        let neck = joints[.neck]?.location.map(pixelPoint)
        let noseJoint = joints[.nose]?.location.map(pixelPoint)

        let rawShoulderTilt: Double? = {
            guard let ls = leftShoulder, let rs = rightShoulder else { return nil }
            return horizontalTiltDegrees(between: ls, and: rs)
        }()

        let rawHipTilt: Double? = {
            guard let lh = leftHip, let rh = rightHip else { return nil }
            return horizontalTiltDegrees(between: lh, and: rh)
        }()

        let shoulderMid = midpoint(leftShoulder, rightShoulder) ?? neck
        let hipMid = midpoint(leftHip, rightHip)

        let rawTorsoCCWTilt: Double? = {
            guard let sMid = shoulderMid, let hMid = hipMid else { return nil }
            let dx = Double(sMid.x - hMid.x)
            let dy = Double(sMid.y - hMid.y)
            guard hypot(dx, dy) > 0.04 else { return nil }
            return atan2(-dx, dy) * 180.0 / .pi
        }()

        let faceRollDegrees = analysis.primaryFace?.roll.map { $0 * 180.0 / .pi }

        // 判斷相機／地平本身是否有正常斜角（顯式場景傾角，或肩線與髖線同向同步傾斜）
        var baselineTilt = 0.0
        var hasCameraTilt = false

        if let sceneTilt = analysis.sceneTiltDegrees, sceneTilt.isFinite {
            baselineTilt = sceneTilt
            hasCameraTilt = abs(sceneTilt) >= 3.0
        } else if let sTilt = rawShoulderTilt, let hTilt = rawHipTilt {
            let sameDirection = (sTilt > 0 && hTilt > 0) || (sTilt < 0 && hTilt < 0)
            let alignedWithinTolerance = abs(sTilt - hTilt) <= cameraTiltAlignmentToleranceDegrees
            if sameDirection && alignedWithinTolerance && abs(hTilt) >= 3.0 {
                // 若臉部滾轉或軀幹傾角明顯反方向，則不視作整張相片旋轉
                let faceAligned = faceRollDegrees.map { abs(angleDeltaDegrees($0, hTilt)) <= 12.0 } ?? true
                let torsoAligned = rawTorsoCCWTilt.map { abs(angleDeltaDegrees($0, hTilt)) <= 12.0 } ?? true
                if faceAligned || torsoAligned {
                    baselineTilt = (sTilt + hTilt) * 0.5
                    hasCameraTilt = true
                }
            }
        }

        let effectiveShoulderTilt = rawShoulderTilt.map { abs(angleDeltaDegrees($0, baselineTilt)) }
        let effectiveTorsoLean = rawTorsoCCWTilt.map { abs(angleDeltaDegrees($0, baselineTilt)) }

        let headAnchor: CGPoint? = {
            if let noseJoint { return noseJoint }
            if let face = analysis.primaryFace {
                return pixelPoint(CGPoint(x: face.boundingBox.midX, y: face.boundingBox.midY))
            }
            return nil
        }()

        let headForwardRatio: Double? = {
            guard let head = headAnchor, let sMid = shoulderMid else { return nil }
            let dx = Double(head.x - sMid.x)
            let dy = Double(head.y - sMid.y)
            let rad = -baselineTilt * .pi / 180.0
            let rotatedHorizontalOffset = abs(dx * cos(rad) - dy * sin(rad))

            let referenceScale: Double
            if let hMid = hipMid {
                let torsoLen = hypot(Double(sMid.x - hMid.x), Double(sMid.y - hMid.y))
                let shoulderWidth = (leftShoulder != nil && rightShoulder != nil)
                    ? hypot(Double(leftShoulder!.x - rightShoulder!.x), Double(leftShoulder!.y - rightShoulder!.y))
                    : 0.0
                referenceScale = max(torsoLen, shoulderWidth, 0.05)
            } else if let ls = leftShoulder, let rs = rightShoulder {
                referenceScale = max(hypot(Double(ls.x - rs.x), Double(ls.y - rs.y)), 0.05)
            } else {
                return nil
            }
            return rotatedHorizontalOffset / referenceScale
        }()

        // 只有在較側身或三分面（或頭部橫向偏移明顯）時才將水平前移視作頭部前傾，避免正面自然偏頭誤判
        let yawAbs = abs(analysis.primaryFace?.yaw ?? 0.0)
        let shoulderWidthRatioToTorso: Double? = {
            guard let ls = leftShoulder, let rs = rightShoulder,
                  let sMid = shoulderMid, let hMid = hipMid else {
                return nil
            }
            let sw = hypot(Double(ls.x - rs.x), Double(ls.y - rs.y))
            let tl = hypot(Double(sMid.x - hMid.x), Double(sMid.y - hMid.y))
            guard tl > 0.04 else { return nil }
            return sw / tl
        }()
        let isSideOrThreeQuarter = yawAbs >= 0.35 || (shoulderWidthRatioToTorso.map { $0 < 0.72 } ?? false)
        let headThreshold = isSideOrThreeQuarter ? maxAcceptableHeadForwardRatio : maxAcceptableFrontalHeadOffsetRatio

        let shoulderNeedsImprovement = (effectiveShoulderTilt ?? 0.0) >= maxAcceptableShoulderTiltDegrees
        let torsoNeedsImprovement = (effectiveTorsoLean ?? 0.0) >= maxAcceptableTorsoLeanDegrees
        let headNeedsImprovement = (headForwardRatio ?? 0.0) >= headThreshold

        let needsImprovement = shoulderNeedsImprovement || torsoNeedsImprovement || headNeedsImprovement

        var observations: [String] = []
        if let effectiveShoulderTilt, shoulderNeedsImprovement {
            observations.append(String(format: "雙肩連線相對水平基準傾側約 %.1f 度。", effectiveShoulderTilt))
        }
        if let headForwardRatio, headNeedsImprovement {
            observations.append(String(format: "頭部相對雙肩中點前移比例約 %.0f%%。", headForwardRatio * 100.0))
        }
        if let effectiveTorsoLean, torsoNeedsImprovement {
            observations.append(String(format: "上身中軸相對垂線前傾約 %.1f 度。", effectiveTorsoLean))
        }

        if observations.isEmpty {
            if hasCameraTilt {
                observations.append("肩線、髖線與場景傾斜方向一致，未見明確體態問題，屬正常拍攝角度。")
            } else {
                observations.append("未見明顯雙肩傾側、頭部前移或上身前傾，整體姿態自然平衡。")
            }
        }

        return PostureFindings(
            rawShoulderTiltDegrees: rawShoulderTilt,
            shoulderTiltDegrees: effectiveShoulderTilt,
            baselineTiltDegrees: baselineTilt,
            headForwardOffsetRatio: headForwardRatio,
            torsoLeanDegrees: effectiveTorsoLean,
            hasCameraTiltCompensation: hasCameraTilt,
            needsImprovement: needsImprovement,
            observations: observations
        )
    }

    private static func horizontalTiltDegrees(between a: CGPoint, and b: CGPoint) -> Double {
        let left = a.x <= b.x ? a : b
        let right = a.x <= b.x ? b : a
        let dx = Double(right.x - left.x)
        let dy = Double(right.y - left.y)
        guard hypot(dx, dy) > 1e-5 else { return 0.0 }
        return atan2(dy, max(dx, 1e-6)) * 180.0 / .pi
    }

    private static func angleDeltaDegrees(_ a: Double, _ b: Double) -> Double {
        var delta = (a - b).truncatingRemainder(dividingBy: 360.0)
        if delta > 180.0 { delta -= 360.0 }
        if delta < -180.0 { delta += 360.0 }
        return delta
    }

    private static func midpoint(_ a: CGPoint?, _ b: CGPoint?) -> CGPoint? {
        guard let a, let b else { return nil }
        return CGPoint(x: (a.x + b.x) * 0.5, y: (a.y + b.y) * 0.5)
    }

    private static func isFinitePositive(_ rect: CGRect) -> Bool {
        rect.origin.x.isFinite &&
        rect.origin.y.isFinite &&
        rect.size.width.isFinite &&
        rect.size.height.isFinite &&
        rect.size.width > 0 &&
        rect.size.height > 0
    }
}

private extension CGPoint {
    func map(_ transform: (CGPoint) -> CGPoint) -> CGPoint {
        transform(self)
    }
}
