import CoreGraphics
import Foundation
import Vision

/// 目標骨架計算與對齊誤差評估的錯誤類型。
public enum PoseTargetSkeletonError: Error, Equatable, Sendable {
    case invalidGuideSize
    case insufficientJoints
    case renderFailed
}

/// 回圖關節與目標骨架在「髖及肩相似變換對齊」後的誤差與達成度報告。
public struct PoseJointError: Equatable, Sendable {
    /// 經髖肩相似變換對齊後，可動關節與目標關節的標準化平均距離誤差。
    public let movableMeanError: Double
    /// 經髖肩相似變換對齊後，固定關節（含支撐接觸關節）相對於目標座標的標準化平均漂移。
    public let fixedDrift: Double
    /// 固定關節的最大單點標準化漂移。
    public let maxFixedDrift: Double
    /// 可動關節相對於原姿勢向目標姿勢推進的達成度（0...1，1 為完全達成，0 為原地未動或背離目標）。
    public let achievement: Double
    /// 對齊所使用的相似變換縮放倍數。
    public let alignmentScale: Double
    /// 對齊所使用的相似變換旋轉角度（度）。
    public let alignmentRotationDegrees: Double
    /// 實際參與比較的可動關節數與固定關節數。
    public let comparedMovableCount: Int
    public let comparedFixedCount: Int
    /// 經相似變換對齊至目標座標系後的回圖關節座標（標準化左下角原點）。
    public let alignedReturnedJoints: [VNHumanBodyPoseObservation.JointName: CGPoint]

    public init(
        movableMeanError: Double,
        fixedDrift: Double,
        maxFixedDrift: Double,
        achievement: Double,
        alignmentScale: Double,
        alignmentRotationDegrees: Double,
        comparedMovableCount: Int,
        comparedFixedCount: Int,
        alignedReturnedJoints: [VNHumanBodyPoseObservation.JointName: CGPoint]
    ) {
        self.movableMeanError = movableMeanError
        self.fixedDrift = fixedDrift
        self.maxFixedDrift = maxFixedDrift
        self.achievement = achievement
        self.alignmentScale = alignmentScale
        self.alignmentRotationDegrees = alignmentRotationDegrees
        self.comparedMovableCount = comparedMovableCount
        self.comparedFixedCount = comparedFixedCount
        self.alignedReturnedJoints = alignedReturnedJoints
    }
}

/// 依本機人體關節與已驗證 `PosePlan.Proposal` 計算的比例化目標骨架；
/// 嚴格保持骨段長度比例、約束骨段旋轉角度、釘住固定與支撐接觸關節、容許頭頸隨軀幹平移及 ≤10° 傾仰，並對超出畫幅座標進行 clamp。
/// 繪出的引導圖只用作編輯模型輸入，不得作為輸出成片。
public struct PoseTargetSkeleton: Equatable, Sendable {
    public static let maxHeadTiltDegrees: Double = 10.0

    public static func maxBoneRotationDegrees(for intent: PoseIntent) -> Double {
        switch intent {
        case .posture: return 15.0
        case .arrange: return 35.0
        case .redesign: return 60.0
        }
    }

    public static let boneSegments: [(VNHumanBodyPoseObservation.JointName, VNHumanBodyPoseObservation.JointName)] = [
        (.root, .neck),
        (.root, .leftHip),
        (.root, .rightHip),
        (.leftHip, .rightHip),
        (.neck, .leftShoulder),
        (.neck, .rightShoulder),
        (.leftShoulder, .leftElbow),
        (.leftElbow, .leftWrist),
        (.rightShoulder, .rightElbow),
        (.rightElbow, .rightWrist),
        (.leftHip, .leftKnee),
        (.leftKnee, .leftAnkle),
        (.rightHip, .rightKnee),
        (.rightKnee, .rightAnkle),
        (.neck, .nose),
        (.nose, .leftEye),
        (.nose, .rightEye),
        (.leftEye, .leftEar),
        (.rightEye, .rightEar)
    ]

    /// 骨段長守恆檢查的主要樹狀骨架邊（供內部與測試驗證）。
    public static let kinematicTreeSegments: [(VNHumanBodyPoseObservation.JointName, VNHumanBodyPoseObservation.JointName)] = [
        (.root, .neck),
        (.root, .leftHip),
        (.root, .rightHip),
        (.neck, .leftShoulder),
        (.neck, .rightShoulder),
        (.leftShoulder, .leftElbow),
        (.leftElbow, .leftWrist),
        (.rightShoulder, .rightElbow),
        (.rightElbow, .rightWrist),
        (.leftHip, .leftKnee),
        (.leftKnee, .leftAnkle),
        (.rightHip, .rightKnee),
        (.rightKnee, .rightAnkle),
        (.neck, .nose),
        (.neck, .leftEye),
        (.neck, .rightEye),
        (.neck, .leftEar),
        (.neck, .rightEar)
    ]

    public let joints: [VNHumanBodyPoseObservation.JointName: CGPoint]
    public let originalJoints: [VNHumanBodyPoseObservation.JointName: CGPoint]
    public let fixedJoints: Set<VNHumanBodyPoseObservation.JointName>
    public let movableJoints: Set<VNHumanBodyPoseObservation.JointName>
    public let aspectRatio: Double

    public init(
        joints: [VNHumanBodyPoseObservation.JointName: CGPoint],
        originalJoints: [VNHumanBodyPoseObservation.JointName: CGPoint],
        fixedJoints: Set<VNHumanBodyPoseObservation.JointName>,
        movableJoints: Set<VNHumanBodyPoseObservation.JointName>,
        aspectRatio: Double = 1.0
    ) {
        self.joints = joints
        self.originalJoints = originalJoints
        self.fixedJoints = fixedJoints
        self.movableJoints = movableJoints
        self.aspectRatio = max(0.1, aspectRatio)
    }

    // MARK: - Target Computation

    /// 由原關節（`AnalyzedBodyPose`）與已驗證的 `PosePlan` 指定方案計算目標骨架。
    public static func compute(
        from bodyPose: AnalyzedBodyPose,
        plan: PosePlan,
        proposalIndex: Int = 0,
        intent: PoseIntent,
        aspectRatio: Double = 1.0,
        minimumConfidence: Float = AnalyzedBodyPose.defaultMinimumJointConfidence
    ) -> PoseTargetSkeleton {
        let filtered = bodyPose.confidentJoints(minimumConfidence: minimumConfidence)
        let originalPoints = filtered.mapValues(\.location)
        let proposal = (proposalIndex >= 0 && proposalIndex < plan.proposals.count)
            ? plan.proposals[proposalIndex]
            : PosePlan.Proposal(jointTargets: [], summary: "")

        let supportContactJoints = Set(plan.supports.flatMap(\.contactJoints))
        return compute(
            originalJoints: originalPoints,
            proposal: proposal,
            fixedJoints: Set(plan.fixedJoints),
            supportContactJoints: supportContactJoints,
            movableJoints: Set(plan.movableJoints),
            intent: intent,
            aspectRatio: aspectRatio
        )
    }

    /// 由原關節座標字典與單一方案計算比例化目標骨架。
    public static func compute(
        originalJoints: [VNHumanBodyPoseObservation.JointName: CGPoint],
        proposal: PosePlan.Proposal,
        fixedJoints: Set<PlanJoint>,
        supportContactJoints: Set<PlanJoint> = [],
        movableJoints: Set<PlanJoint>? = nil,
        intent: PoseIntent = .arrange,
        aspectRatio: Double = 1.0,
        maxBoneRotationDegrees: Double? = nil
    ) -> PoseTargetSkeleton {
        let safeAspect = max(0.1, aspectRatio.isFinite ? aspectRatio : 1.0)
        let maxLimbDeg = maxBoneRotationDegrees ?? Self.maxBoneRotationDegrees(for: intent)

        let pinnedVisionSet = Set(fixedJoints.union(supportContactJoints).map(\.visionJointName))
        let movableVisionSet: Set<VNHumanBodyPoseObservation.JointName> = if let movableJoints {
            Set(movableJoints.map(\.visionJointName)).subtracting(pinnedVisionSet)
        } else {
            Set(originalJoints.keys).subtracting(pinnedVisionSet)
        }

        // 轉換至等向空間 (x * aspect, y) 以確保旋轉與骨長比例在真實影像比例下守恆
        func toIso(_ p: CGPoint) -> Vec2 {
            Vec2(x: Double(p.x) * safeAspect, y: Double(p.y))
        }
        func fromIso(_ v: Vec2) -> CGPoint {
            CGPoint(x: v.x / safeAspect, y: v.y)
        }

        let origIso: [VNHumanBodyPoseObservation.JointName: Vec2] = originalJoints.reduce(into: [:]) { acc, pair in
            guard pair.value.x.isFinite, pair.value.y.isFinite else { return }
            acc[pair.key] = toIso(pair.value)
        }

        guard !origIso.isEmpty else {
            return PoseTargetSkeleton(
                joints: [:],
                originalJoints: originalJoints,
                fixedJoints: pinnedVisionSet,
                movableJoints: movableVisionSet,
                aspectRatio: safeAspect
            )
        }

        // 計算軀幹水平中心（供 outward／inward 方向判斷）
        let centerCandidates: [VNHumanBodyPoseObservation.JointName] = [
            .leftShoulder, .rightShoulder, .leftHip, .rightHip, .neck, .root
        ]
        let centerXs = centerCandidates.compactMap { originalJoints[$0].map { Double($0.x) } }
        let torsoCenterX = centerXs.isEmpty
            ? originalJoints.values.map { Double($0.x) }.reduce(0.0, +) / Double(originalJoints.count)
            : centerXs.reduce(0.0, +) / Double(centerXs.count)

        // 只為非固定關節建構期望位移向量（固定與支撐接觸關節絕不移動）
        var desiredDeltaIso: [VNHumanBodyPoseObservation.JointName: Vec2] = [:]
        for target in proposal.jointTargets {
            let visionJoint = target.joint.visionJointName
            guard !pinnedVisionSet.contains(visionJoint),
                  let origPt = originalJoints[visionJoint],
                  target.amplitude.isFinite else {
                continue
            }
            let amp = min(max(target.amplitude, 0.0), PosePlanSchema.maxAmplitude)
            let unit = target.direction.unitVector(
                forJointLocation: origPt,
                torsoCenterX: torsoCenterX,
                joint: target.joint
            )
            desiredDeltaIso[visionJoint] = Vec2(x: unit.dx * amp * safeAspect, y: unit.dy * amp)
        }

        var resultIso = origIso

        func isPinned(_ joint: VNHumanBodyPoseObservation.JointName) -> Bool {
            pinnedVisionSet.contains(joint)
        }

        func deltaFor(_ joint: VNHumanBodyPoseObservation.JointName) -> Vec2 {
            desiredDeltaIso[joint] ?? .zero
        }

        // 1. 骨盆與髖部（root, leftHip, rightHip）
        let origHipAnchor: Vec2? = origIso[.root]
            ?? Vec2.midpoint(origIso[.leftHip], origIso[.rightHip])
            ?? origIso[.leftHip]
            ?? origIso[.rightHip]

        let hipsOrRootPinned = isPinned(.root) || isPinned(.leftHip) || isPinned(.rightHip)
        if !hipsOrRootPinned {
            if let rootOrig = origIso[.root] {
                let rootTarget = rootOrig + deltaFor(.root)
                resultIso[.root] = rootTarget
                let rootShift = rootTarget - rootOrig

                for hip in [VNHumanBodyPoseObservation.JointName.leftHip, .rightHip] {
                    if let hipOrig = origIso[hip] {
                        let desiredHip = hipOrig + rootShift + deltaFor(hip)
                        resultIso[hip] = rotateBone(
                            origChild: hipOrig,
                            origParent: rootOrig,
                            newParent: rootTarget,
                            desiredChild: desiredHip,
                            maxDegrees: maxLimbDeg
                        )
                    }
                }
            } else if let lhOrig = origIso[.leftHip], let rhOrig = origIso[.rightHip] {
                let shift = (deltaFor(.leftHip) + deltaFor(.rightHip)) * 0.5
                resultIso[.leftHip] = lhOrig + shift
                resultIso[.rightHip] = rhOrig + shift
            } else if let lhOrig = origIso[.leftHip] {
                resultIso[.leftHip] = lhOrig + deltaFor(.leftHip)
            } else if let rhOrig = origIso[.rightHip] {
                resultIso[.rightHip] = rhOrig + deltaFor(.rightHip)
            }
        } else {
            // 若部分髖／根節點未固定且另有單一固定節點作為樞紐，則只繞固定樞紐旋轉以保骨長
            if let rootOrig = origIso[.root], isPinned(.root) {
                for hip in [VNHumanBodyPoseObservation.JointName.leftHip, .rightHip] where !isPinned(hip) {
                    if let hipOrig = origIso[hip] {
                        let desiredHip = hipOrig + deltaFor(hip)
                        resultIso[hip] = rotateBone(
                            origChild: hipOrig,
                            origParent: rootOrig,
                            newParent: rootOrig,
                            desiredChild: desiredHip,
                            maxDegrees: maxLimbDeg
                        )
                    }
                }
            }
        }

        // 若任一腳踝被固定，確保未固定髖部不超出該腿兩段骨長可及範圍
        for (hip, knee, ankle) in [
            (VNHumanBodyPoseObservation.JointName.leftHip, VNHumanBodyPoseObservation.JointName.leftKnee, VNHumanBodyPoseObservation.JointName.leftAnkle),
            (.rightHip, .rightKnee, .rightAnkle)
        ] {
            if !isPinned(hip), isPinned(ankle),
               let hipOrig = origIso[hip], let kneeOrig = origIso[knee], let ankleOrig = origIso[ankle],
               let hipCandidate = resultIso[hip] {
                let l1 = Vec2.distance(hipOrig, kneeOrig)
                let l2 = Vec2.distance(kneeOrig, ankleOrig)
                let maxReach = l1 + l2
                let minReach = abs(l1 - l2)
                let vecFromAnkle = hipCandidate - ankleOrig
                let dist = vecFromAnkle.length
                if dist > maxReach || dist < minReach {
                    resultIso[hip] = hipOrig
                }
            }
        }

        let newHipAnchor: Vec2? = resultIso[.root]
            ?? Vec2.midpoint(resultIso[.leftHip], resultIso[.rightHip])
            ?? resultIso[.leftHip]
            ?? resultIso[.rightHip]

        let hipAnchorDelta: Vec2 = if let origHipAnchor, let newHipAnchor {
            newHipAnchor - origHipAnchor
        } else {
            .zero
        }

        // 2. 脊柱與頸部（hipAnchor -> neck）
        if let neckOrig = origIso[.neck], !isPinned(.neck) {
            let desiredNeck = neckOrig + hipAnchorDelta + deltaFor(.neck)
            if let origHipAnchor, let newHipAnchor, Vec2.distance(origHipAnchor, neckOrig) > 1e-6 {
                resultIso[.neck] = rotateBone(
                    origChild: neckOrig,
                    origParent: origHipAnchor,
                    newParent: newHipAnchor,
                    desiredChild: desiredNeck,
                    maxDegrees: maxLimbDeg
                )
            } else {
                resultIso[.neck] = desiredNeck
            }
        }

        let origNeckAnchor = origIso[.neck] ?? Vec2.midpoint(origIso[.leftShoulder], origIso[.rightShoulder])
        let newNeckAnchorPreliminary = resultIso[.neck] ?? Vec2.midpoint(resultIso[.leftShoulder], resultIso[.rightShoulder])
        let neckDelta: Vec2 = if let origNeck = origIso[.neck], let newNeck = resultIso[.neck] {
            newNeck - origNeck
        } else {
            hipAnchorDelta
        }

        // 3. 雙肩（neck -> leftShoulder / rightShoulder）
        let shoulders: [VNHumanBodyPoseObservation.JointName] = [.leftShoulder, .rightShoulder]
        if let neckOrig = origIso[.neck], let neckNew = resultIso[.neck] {
            for shoulder in shoulders where !isPinned(shoulder) {
                guard let shOrig = origIso[shoulder] else { continue }
                let desiredSh = shOrig + neckDelta + deltaFor(shoulder)
                if Vec2.distance(neckOrig, shOrig) > 1e-6 {
                    resultIso[shoulder] = rotateBone(
                        origChild: shOrig,
                        origParent: neckOrig,
                        newParent: neckNew,
                        desiredChild: desiredSh,
                        maxDegrees: maxLimbDeg
                    )
                } else {
                    resultIso[shoulder] = desiredSh
                }
            }
        } else if let lsOrig = origIso[.leftShoulder], let rsOrig = origIso[.rightShoulder] {
            if isPinned(.leftShoulder) && !isPinned(.rightShoulder) {
                resultIso[.rightShoulder] = rotateBone(
                    origChild: rsOrig,
                    origParent: lsOrig,
                    newParent: lsOrig,
                    desiredChild: rsOrig + deltaFor(.rightShoulder),
                    maxDegrees: maxLimbDeg
                )
            } else if isPinned(.rightShoulder) && !isPinned(.leftShoulder) {
                resultIso[.leftShoulder] = rotateBone(
                    origChild: lsOrig,
                    origParent: rsOrig,
                    newParent: rsOrig,
                    desiredChild: lsOrig + deltaFor(.leftShoulder),
                    maxDegrees: maxLimbDeg
                )
            } else if !isPinned(.leftShoulder) && !isPinned(.rightShoulder) {
                let midOrig = (lsOrig + rsOrig) * 0.5
                let shift = hipAnchorDelta + (deltaFor(.leftShoulder) + deltaFor(.rightShoulder)) * 0.5
                let midNew = midOrig + shift
                resultIso[.leftShoulder] = rotateBone(
                    origChild: lsOrig,
                    origParent: midOrig,
                    newParent: midNew,
                    desiredChild: lsOrig + shift + deltaFor(.leftShoulder),
                    maxDegrees: maxLimbDeg
                )
                resultIso[.rightShoulder] = rotateBone(
                    origChild: rsOrig,
                    origParent: midOrig,
                    newParent: midNew,
                    desiredChild: rsOrig + shift + deltaFor(.rightShoulder),
                    maxDegrees: maxLimbDeg
                )
            }
        }

        // 4. 雙臂與雙腿兩段運動鏈（shoulder->elbow->wrist 與 hip->knee->ankle）
        let limbChains: [(VNHumanBodyPoseObservation.JointName, VNHumanBodyPoseObservation.JointName, VNHumanBodyPoseObservation.JointName)] = [
            (.leftShoulder, .leftElbow, .leftWrist),
            (.rightShoulder, .rightElbow, .rightWrist),
            (.leftHip, .leftKnee, .leftAnkle),
            (.rightHip, .rightKnee, .rightAnkle)
        ]

        for (rootJoint, midJoint, endJoint) in limbChains {
            updateTwoLinkLimb(
                rootJoint: rootJoint,
                midJoint: midJoint,
                endJoint: endJoint,
                origIso: origIso,
                resultIso: &resultIso,
                isPinned: isPinned,
                deltaFor: deltaFor,
                maxDegrees: maxLimbDeg
            )
        }

        // 5. 頭頸組件：隨軀幹（頸／肩中點）平移，且相對原頭頸傾角嚴格限制在 ±10° 內並保留五官剛體比例
        let headJoints: [VNHumanBodyPoseObservation.JointName] = [.nose, .leftEye, .rightEye, .leftEar, .rightEar]
        let pivotOrig = origNeckAnchor ?? origHipAnchor
        let pivotNew = resultIso[.neck]
            ?? Vec2.midpoint(resultIso[.leftShoulder], resultIso[.rightShoulder])
            ?? newNeckAnchorPreliminary
            ?? newHipAnchor

        if let pivotOrig, let pivotNew {
            let unpinnedHeadJoints = headJoints.filter { origIso[$0] != nil && !isPinned($0) }
            if !unpinnedHeadJoints.isEmpty {
                var headTiltDegrees = 0.0
                let targetedHeadJoints = unpinnedHeadJoints.filter { desiredDeltaIso[$0] != nil }
                if !targetedHeadJoints.isEmpty {
                    let headCentroidOrig: Vec2 = if let noseOrig = origIso[.nose], !isPinned(.nose) {
                        noseOrig
                    } else {
                        targetedHeadJoints.compactMap { origIso[$0] }.reduce(.zero, +) / Double(targetedHeadJoints.count)
                    }
                    let avgHeadDelta = targetedHeadJoints.map { deltaFor($0) }.reduce(.zero, +) / Double(targetedHeadJoints.count)
                    let refVec = headCentroidOrig - pivotOrig
                    if refVec.length > 1e-6 {
                        let desiredVec = refVec + avgHeadDelta
                        let rawAngle = signedAngleDegrees(from: refVec, to: desiredVec)
                        headTiltDegrees = min(max(rawAngle, -maxHeadTiltDegrees), maxHeadTiltDegrees)
                    }
                }

                for h in unpinnedHeadJoints {
                    if let hOrig = origIso[h] {
                        let rel = hOrig - pivotOrig
                        resultIso[h] = pivotNew + rel.rotated(byDegrees: headTiltDegrees)
                    }
                }
            }
        }

        // 6. 轉回標準化座標並對超出畫幅座標進行 clamp（固定關節已確保原位）
        var finalJoints: [VNHumanBodyPoseObservation.JointName: CGPoint] = [:]
        finalJoints.reserveCapacity(originalJoints.count)
        for (joint, origPoint) in originalJoints {
            if isPinned(joint) {
                finalJoints[joint] = origPoint
            } else if let iso = resultIso[joint] {
                let norm = fromIso(iso)
                finalJoints[joint] = CGPoint(
                    x: min(max(norm.x, 0.0), 1.0),
                    y: min(max(norm.y, 0.0), 1.0)
                )
            } else {
                finalJoints[joint] = origPoint
            }
        }

        return PoseTargetSkeleton(
            joints: finalJoints,
            originalJoints: originalJoints,
            fixedJoints: pinnedVisionSet,
            movableJoints: movableVisionSet,
            aspectRatio: safeAspect
        )
    }

    // MARK: - Two-Link Limb & Geometric Helpers

    private static func updateTwoLinkLimb(
        rootJoint: VNHumanBodyPoseObservation.JointName,
        midJoint: VNHumanBodyPoseObservation.JointName,
        endJoint: VNHumanBodyPoseObservation.JointName,
        origIso: [VNHumanBodyPoseObservation.JointName: Vec2],
        resultIso: inout [VNHumanBodyPoseObservation.JointName: Vec2],
        isPinned: (VNHumanBodyPoseObservation.JointName) -> Bool,
        deltaFor: (VNHumanBodyPoseObservation.JointName) -> Vec2,
        maxDegrees: Double
    ) {
        guard let rootOrig = origIso[rootJoint], let rootNew = resultIso[rootJoint] else {
            return
        }
        guard let midOrig = origIso[midJoint] else {
            return
        }

        let midPinned = isPinned(midJoint)
        let endOrig = origIso[endJoint]
        let endPinned = endOrig != nil && isPinned(endJoint)

        if midPinned {
            // 中段關節固定：僅調整末端關節（若未固定且存在）
            resultIso[midJoint] = midOrig
            if let endOrig, !endPinned {
                let desiredEnd = endOrig + deltaFor(endJoint)
                resultIso[endJoint] = rotateBone(
                    origChild: endOrig,
                    origParent: midOrig,
                    newParent: midOrig,
                    desiredChild: desiredEnd,
                    maxDegrees: maxDegrees
                )
            }
            return
        }

        if endPinned, let endOrig {
            // 末端固定（例如雙腳踩地或手靠欄杆）：若根部未動，中段亦需保持不變以維持雙段骨長；
            // 若根部移動，使用兩段餘弦定理 IK 求解中段位置並保持原彎曲側。
            let rootMoved = Vec2.distance(rootNew, rootOrig) > 1e-6
            if !rootMoved {
                resultIso[midJoint] = midOrig
                resultIso[endJoint] = endOrig
                return
            }

            if let solvedMid = solveTwoBoneIK(
                root: rootNew,
                end: endOrig,
                origRoot: rootOrig,
                origMid: midOrig,
                origEnd: endOrig
            ) {
                resultIso[midJoint] = solvedMid
                resultIso[endJoint] = endOrig
            } else {
                // 不可達時不強行拉伸，退回保持原點以守恆骨長
                resultIso[rootJoint] = rootOrig
                resultIso[midJoint] = midOrig
                resultIso[endJoint] = endOrig
            }
            return
        }

        // 正常由根往末端更新（mid 與 end 皆可活動）
        let rootDelta = rootNew - rootOrig
        let desiredMid = midOrig + rootDelta + deltaFor(midJoint)
        let midNew = rotateBone(
            origChild: midOrig,
            origParent: rootOrig,
            newParent: rootNew,
            desiredChild: desiredMid,
            maxDegrees: maxDegrees
        )
        resultIso[midJoint] = midNew

        if let endOrig {
            let midDelta = midNew - midOrig
            let desiredEnd = endOrig + midDelta + deltaFor(endJoint)
            resultIso[endJoint] = rotateBone(
                origChild: endOrig,
                origParent: midOrig,
                newParent: midNew,
                desiredChild: desiredEnd,
                maxDegrees: maxDegrees
            )
        }
    }

    private static func rotateBone(
        origChild: Vec2,
        origParent: Vec2,
        newParent: Vec2,
        desiredChild: Vec2,
        maxDegrees: Double
    ) -> Vec2 {
        let vOrig = origChild - origParent
        let boneLength = vOrig.length
        guard boneLength > 1e-7 else {
            return newParent + (origChild - origParent)
        }

        let vDesired = desiredChild - newParent
        guard vDesired.length > 1e-7 else {
            return newParent + vOrig
        }

        var deltaDeg = signedAngleDegrees(from: vOrig, to: vDesired)
        // 若期望向量剛好與原骨段反向 180° 且帶顯著變化，則依對稱微小偏轉向上限角度展開，避免鎖死原地
        if abs(abs(deltaDeg) - 180.0) < 0.05 && maxDegrees > 0 {
            deltaDeg = maxDegrees
        }
        let clampedDeg = min(max(deltaDeg, -maxDegrees), maxDegrees)
        let rotatedUnit = vOrig.normalized.rotated(byDegrees: clampedDeg)
        return newParent + rotatedUnit * boneLength
    }

    private static func solveTwoBoneIK(
        root: Vec2,
        end: Vec2,
        origRoot: Vec2,
        origMid: Vec2,
        origEnd: Vec2
    ) -> Vec2? {
        let l1 = Vec2.distance(origRoot, origMid)
        let l2 = Vec2.distance(origMid, origEnd)
        let baseVec = end - root
        let d = baseVec.length
        guard l1 > 1e-6, l2 > 1e-6, d > 1e-6 else { return nil }
        guard d <= l1 + l2 + 1e-6, d >= abs(l1 - l2) - 1e-6 else { return nil }

        let clampedD = min(max(d, abs(l1 - l2)), l1 + l2)
        let cosAlpha = min(max((l1 * l1 + clampedD * clampedD - l2 * l2) / (2.0 * l1 * clampedD), -1.0), 1.0)
        let sinAlpha = sqrt(max(0.0, 1.0 - cosAlpha * cosAlpha))

        // 保留原本關節彎曲側方向
        let origChord = origEnd - origRoot
        let origSide = origChord.x * (origMid.y - origRoot.y) - origChord.y * (origMid.x - origRoot.x)
        let sideSign: Double = origSide >= 0 ? 1.0 : -1.0

        let dir = baseVec.normalized
        let perp = Vec2(x: -dir.y * sideSign, y: dir.x * sideSign)
        return root + dir * (l1 * cosAlpha) + perp * (l1 * sinAlpha)
    }

    private static func signedAngleDegrees(from a: Vec2, to b: Vec2) -> Double {
        let dot = a.x * b.x + a.y * b.y
        let cross = a.x * b.y - a.y * b.x
        return atan2(cross, dot) * 180.0 / .pi
    }

    // MARK: - Guide PNG Rendering (Edit Input Only)

    /// 使用 `CGContext` 繪製黑底彩色骨段的目標骨架引導圖 PNG（僅作為編輯模型輔助輸入，絕不直接交付使用者）。
    public func render(guideSize: CGSize) throws -> Data {
        guard guideSize.width.isFinite,
              guideSize.height.isFinite,
              guideSize.width >= 1.0,
              guideSize.height >= 1.0 else {
            throw PoseTargetSkeletonError.invalidGuideSize
        }

        let width = Int(round(guideSize.width))
        let height = Int(round(guideSize.height))
        guard width >= 1, height >= 1 else {
            throw PoseTargetSkeletonError.invalidGuideSize
        }

        let bytesPerRow = width * 4
        var rgba = Data(count: bytesPerRow * height)
        let lineWidth = max(2.0, min(CGFloat(width), CGFloat(height)) * 0.012)
        let jointRadius = max(2.5, min(CGFloat(width), CGFloat(height)) * 0.015)

        let rendered: Bool = rgba.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: OrientedImageCodec.srgbColorSpace,
                      bitmapInfo: OrientedImageCodec.rgbaBitmapInfo.rawValue
                  ) else {
                return false
            }

            // 1. 黑底填滿
            ctx.setFillColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.setLineWidth(lineWidth)

            func canvasPoint(_ normalized: CGPoint) -> CGPoint {
                // CGBitmapContext 原點在左下角，直接對應 Vision 左下角原點標準化座標
                CGPoint(
                    x: min(max(normalized.x, 0.0), 1.0) * CGFloat(width),
                    y: min(max(normalized.y, 0.0), 1.0) * CGFloat(height)
                )
            }

            // 2. 依區域繪製彩色骨段
            let coloredSegments: [(VNHumanBodyPoseObservation.JointName, VNHumanBodyPoseObservation.JointName, (CGFloat, CGFloat, CGFloat))] = [
                (.root, .neck, (1.0, 1.0, 1.0)),
                (.root, .leftHip, (1.0, 0.85, 0.15)),
                (.root, .rightHip, (1.0, 0.85, 0.15)),
                (.leftHip, .rightHip, (1.0, 0.85, 0.15)),
                (.neck, .leftShoulder, (0.45, 0.95, 0.45)),
                (.neck, .rightShoulder, (0.45, 0.95, 0.45)),
                (.leftShoulder, .leftElbow, (1.0, 0.50, 0.10)),
                (.leftElbow, .leftWrist, (1.0, 0.65, 0.25)),
                (.rightShoulder, .rightElbow, (0.95, 0.25, 0.85)),
                (.rightElbow, .rightWrist, (1.0, 0.45, 0.90)),
                (.leftHip, .leftKnee, (0.20, 0.55, 1.0)),
                (.leftKnee, .leftAnkle, (0.35, 0.72, 1.0)),
                (.rightHip, .rightKnee, (1.0, 0.25, 0.30)),
                (.rightKnee, .rightAnkle, (1.0, 0.45, 0.45)),
                (.neck, .nose, (0.0, 0.90, 1.0)),
                (.nose, .leftEye, (0.0, 0.90, 1.0)),
                (.nose, .rightEye, (0.0, 0.90, 1.0)),
                (.leftEye, .leftEar, (0.0, 0.90, 1.0)),
                (.rightEye, .rightEar, (0.0, 0.90, 1.0))
            ]

            for (a, b, color) in coloredSegments {
                guard let pa = joints[a], let pb = joints[b] else { continue }
                let ca = canvasPoint(pa)
                let cb = canvasPoint(pb)
                ctx.setStrokeColor(red: color.0, green: color.1, blue: color.2, alpha: 1.0)
                ctx.beginPath()
                ctx.move(to: ca)
                ctx.addLine(to: cb)
                ctx.strokePath()
            }

            // 3. 繪製關節點圓點（固定關節偏黃白標示，活動關節偏亮青白標示）
            for (joint, pt) in joints {
                let c = canvasPoint(pt)
                if fixedJoints.contains(joint) {
                    ctx.setFillColor(red: 1.0, green: 0.95, blue: 0.55, alpha: 1.0)
                } else {
                    ctx.setFillColor(red: 0.70, green: 0.98, blue: 1.0, alpha: 1.0)
                }
                let rect = CGRect(
                    x: c.x - jointRadius,
                    y: c.y - jointRadius,
                    width: jointRadius * 2.0,
                    height: jointRadius * 2.0
                )
                ctx.fillEllipse(in: rect)
            }

            return true
        }

        guard rendered,
              let cgImage = try? OrientedImageCodec.makeCGImage(from: rgba, width: width, height: height) else {
            throw PoseTargetSkeletonError.renderFailed
        }

        do {
            return try OrientedImageCodec.encodeLosslessPNG(cgImage: cgImage)
        } catch {
            throw PoseTargetSkeletonError.renderFailed
        }
    }

    // MARK: - Similarity Alignment & Joint Error Evaluation

    /// 以當前目標骨架對齊回圖關節並計算可動誤差、固定關節漂移及達成度。
    public func jointError(
        returned: [VNHumanBodyPoseObservation.JointName: CGPoint]
    ) throws -> PoseJointError {
        try Self.jointError(returned: returned, target: self)
    }

    /// 便利介面：接受 `AnalyzedBodyPose` 計算與當前目標骨架的對齊誤差。
    public func jointError(
        returned bodyPose: AnalyzedBodyPose,
        minimumConfidence: Float = AnalyzedBodyPose.defaultMinimumJointConfidence
    ) throws -> PoseJointError {
        let returnedPoints = bodyPose.confidentJoints(minimumConfidence: minimumConfidence).mapValues(\.location)
        return try Self.jointError(returned: returnedPoints, target: self)
    }

    /// 先以髖及肩（含必備退回軀幹點）計算 2D 相似變換對齊回圖與目標骨架，再計算可動關節平均誤差、固定關節漂移及達成度。
    public static func jointError(
        returned: [VNHumanBodyPoseObservation.JointName: CGPoint],
        target: PoseTargetSkeleton
    ) throws -> PoseJointError {
        try jointError(
            returned: returned,
            target: target.joints,
            original: target.originalJoints,
            movableJoints: target.movableJoints,
            fixedJoints: target.fixedJoints,
            aspectRatio: target.aspectRatio
        )
    }

    /// 獨立計算方法：以髖及肩相似變換對齊後計算誤差與達成度，對平移及均勻縮放不變。
    public static func jointError(
        returned: [VNHumanBodyPoseObservation.JointName: CGPoint],
        target: [VNHumanBodyPoseObservation.JointName: CGPoint],
        original: [VNHumanBodyPoseObservation.JointName: CGPoint]? = nil,
        movableJoints: Set<VNHumanBodyPoseObservation.JointName>,
        fixedJoints: Set<VNHumanBodyPoseObservation.JointName>,
        aspectRatio: Double = 1.0
    ) throws -> PoseJointError {
        let safeAspect = max(0.1, aspectRatio.isFinite ? aspectRatio : 1.0)
        func toIso(_ p: CGPoint) -> Vec2 {
            Vec2(x: Double(p.x) * safeAspect, y: Double(p.y))
        }
        func fromIso(_ v: Vec2) -> CGPoint {
            CGPoint(x: v.x / safeAspect, y: v.y)
        }

        // 1. 收集髖與肩作為相似變換錨點；不足 2 點時補入 neck／root
        let primaryAnchors: [VNHumanBodyPoseObservation.JointName] = [
            .leftShoulder, .rightShoulder, .leftHip, .rightHip
        ]
        var anchorNames = primaryAnchors.filter { returned[$0] != nil && target[$0] != nil }
        if anchorNames.count < 2 {
            for fallback in [VNHumanBodyPoseObservation.JointName.neck, .root] {
                if returned[fallback] != nil, target[fallback] != nil, !anchorNames.contains(fallback) {
                    anchorNames.append(fallback)
                }
            }
        }
        guard anchorNames.count >= 2 else {
            throw PoseTargetSkeletonError.insufficientJoints
        }

        let srcAnchors = anchorNames.compactMap { returned[$0].map(toIso) }
        let dstAnchors = anchorNames.compactMap { target[$0].map(toIso) }

        let count = Double(srcAnchors.count)
        let muSrc = srcAnchors.reduce(.zero, +) / count
        let muDst = dstAnchors.reduce(.zero, +) / count

        var varSrc = 0.0
        var varDst = 0.0
        var crossDot = 0.0
        var crossDet = 0.0
        for i in 0..<srcAnchors.count {
            let ps = srcAnchors[i] - muSrc
            let pd = dstAnchors[i] - muDst
            varSrc += ps.x * ps.x + ps.y * ps.y
            varDst += pd.x * pd.x + pd.y * pd.y
            crossDot += ps.x * pd.x + ps.y * pd.y
            crossDet += ps.x * pd.y - ps.y * pd.x
        }

        guard varSrc > 1e-12, varDst > 1e-12 else {
            throw PoseTargetSkeletonError.insufficientJoints
        }

        let normCross = hypot(crossDot, crossDet)
        let cosTheta: Double
        let sinTheta: Double
        if normCross > 1e-12 {
            cosTheta = crossDot / normCross
            sinTheta = crossDet / normCross
        } else {
            cosTheta = 1.0
            sinTheta = 0.0
        }

        let scale = normCross > 1e-12 ? (normCross / varSrc) : sqrt(varDst / varSrc)
        guard scale.isFinite, scale > 1e-9 else {
            throw PoseTargetSkeletonError.insufficientJoints
        }

        func transformPoint(_ iso: Vec2) -> Vec2 {
            let centered = iso - muSrc
            let rotated = Vec2(
                x: centered.x * cosTheta - centered.y * sinTheta,
                y: centered.x * sinTheta + centered.y * cosTheta
            )
            return muDst + rotated * scale
        }

        // 2. 計算目標軀幹參考尺度，確保誤差在全體平移與均勻縮放後亦保持不變
        let rmsTargetAnchorScale = sqrt(varDst / count) * 2.0
        let torsoSpanTarget: Double = {
            let sMid = Vec2.midpoint(target[.leftShoulder].map(toIso), target[.rightShoulder].map(toIso))
                ?? target[.neck].map(toIso)
            let hMid = Vec2.midpoint(target[.leftHip].map(toIso), target[.rightHip].map(toIso))
                ?? target[.root].map(toIso)
            if let sMid, let hMid {
                return Vec2.distance(sMid, hMid)
            }
            return 0.0
        }()
        let referenceScale = max(torsoSpanTarget, rmsTargetAnchorScale, 1e-6)

        var alignedReturned: [VNHumanBodyPoseObservation.JointName: CGPoint] = [:]
        var alignedIso: [VNHumanBodyPoseObservation.JointName: Vec2] = [:]
        alignedReturned.reserveCapacity(returned.count)
        for (joint, pt) in returned where pt.x.isFinite && pt.y.isFinite {
            let transformed = transformPoint(toIso(pt))
            alignedIso[joint] = transformed
            alignedReturned[joint] = fromIso(transformed)
        }

        // 3. 可動關節標準化平均誤差
        var movableSum = 0.0
        var movableCount = 0
        for joint in movableJoints {
            guard let ret = alignedIso[joint], let tgt = target[joint].map(toIso) else { continue }
            movableSum += Vec2.distance(ret, tgt) / referenceScale
            movableCount += 1
        }
        let movableMeanError = movableCount > 0 ? (movableSum / Double(movableCount)) : 0.0

        // 4. 固定關節漂移
        var fixedSum = 0.0
        var maxFixed = 0.0
        var fixedCount = 0
        for joint in fixedJoints {
            guard let ret = alignedIso[joint], let tgt = target[joint].map(toIso) else { continue }
            let err = Vec2.distance(ret, tgt) / referenceScale
            fixedSum += err
            maxFixed = max(maxFixed, err)
            fixedCount += 1
        }
        let fixedDrift = fixedCount > 0 ? (fixedSum / Double(fixedCount)) : 0.0

        // 5. 達成度：比較可動關節相對原骨架與目標骨架的改善比例
        let achievement: Double = {
            if let original {
                var intendedSum = 0.0
                var sharedCount = 0
                for joint in movableJoints {
                    guard alignedIso[joint] != nil,
                          let tgt = target[joint].map(toIso),
                          let orig = original[joint].map(toIso) else {
                        continue
                    }
                    intendedSum += Vec2.distance(tgt, orig) / referenceScale
                    sharedCount += 1
                }
                let intendedMean = sharedCount > 0 ? (intendedSum / Double(sharedCount)) : 0.0
                if intendedMean > 1e-4 {
                    return min(max(1.0 - (movableMeanError / intendedMean), 0.0), 1.0)
                }
            }
            // 無預期位移或未提供原座標時，以標準化容差估算達成度
            return min(max(1.0 - (movableMeanError / 0.25), 0.0), 1.0)
        }()

        let rotDegrees = atan2(sinTheta, cosTheta) * 180.0 / .pi

        return PoseJointError(
            movableMeanError: movableMeanError,
            fixedDrift: fixedDrift,
            maxFixedDrift: maxFixed,
            achievement: achievement,
            alignmentScale: scale,
            alignmentRotationDegrees: rotDegrees,
            comparedMovableCount: movableCount,
            comparedFixedCount: fixedCount,
            alignedReturnedJoints: alignedReturned
        )
    }
}

// MARK: - Internal 2D Vector Helper

private struct Vec2: Equatable, Sendable {
    var x: Double
    var y: Double

    static let zero = Vec2(x: 0.0, y: 0.0)

    var length: Double {
        hypot(x, y)
    }

    var normalized: Vec2 {
        let len = length
        guard len > 1e-12 else { return .zero }
        return Vec2(x: x / len, y: y / len)
    }

    func rotated(byDegrees degrees: Double) -> Vec2 {
        let rad = degrees * .pi / 180.0
        let c = cos(rad)
        let s = sin(rad)
        return Vec2(x: x * c - y * s, y: x * s + y * c)
    }

    static func distance(_ a: Vec2, _ b: Vec2) -> Double {
        hypot(a.x - b.x, a.y - b.y)
    }

    static func midpoint(_ a: Vec2?, _ b: Vec2?) -> Vec2? {
        guard let a, let b else { return nil }
        return Vec2(x: (a.x + b.x) * 0.5, y: (a.y + b.y) * 0.5)
    }

    static func + (lhs: Vec2, rhs: Vec2) -> Vec2 {
        Vec2(x: lhs.x + rhs.x, y: lhs.y + rhs.y)
    }

    static func - (lhs: Vec2, rhs: Vec2) -> Vec2 {
        Vec2(x: lhs.x - rhs.x, y: lhs.y - rhs.y)
    }

    static func * (lhs: Vec2, scalar: Double) -> Vec2 {
        Vec2(x: lhs.x * scalar, y: lhs.y * scalar)
    }

    static func / (lhs: Vec2, scalar: Double) -> Vec2 {
        Vec2(x: lhs.x / scalar, y: lhs.y / scalar)
    }
}
