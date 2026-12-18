import CoreGraphics
import Foundation
import Vision

/// 規劃者角色輸出（`PosePlan`）的嚴格結構、驗證規則與 JSON Schema 定義。
/// 僅描述場景觀察、身體支撐、可動／固定關節與姿勢調整方案，絕不包含路線、模型、預算或執行操作欄位。
public enum PosePlanSchema {
    public static let planSchemaVersion: Int = 1
    public static let maxAmplitude: Double = 0.15
    public static let maxSummaryLength: Int = 120
    public static let maxListItemLength: Int = 80
    public static let maxListItemCount: Int = 16
    public static let minimumRedesignProposalDistance: Double = 0.04

    /// 對應 `PosePlan` 的通用 JSON Schema 常數（各層物件均設 `additionalProperties: false`）。
    public static let jsonSchema: JSONValue = makeJSONSchema(
        includeCompositionChange: true,
        requireCompositionChange: false,
        proposalMinItems: 1,
        proposalMaxItems: PoseIntent.redesignCandidateCount
    )

    /// 依指定互斥檔位建立精簡、相容的 JSON Schema；僅 `redesign` 允許並包含 `composition_change`，
    /// 且僅 `proposals` 依 `intent.candidateCount` 設定 `minItems = maxItems`。
    public static func jsonSchema(for intent: PoseIntent) -> JSONValue {
        switch intent {
        case .posture, .arrange:
            return makeJSONSchema(
                includeCompositionChange: false,
                requireCompositionChange: false,
                proposalMinItems: intent.candidateCount,
                proposalMaxItems: intent.candidateCount
            )
        case .redesign:
            return makeJSONSchema(
                includeCompositionChange: true,
                requireCompositionChange: false,
                proposalMinItems: intent.candidateCount,
                proposalMaxItems: intent.candidateCount
            )
        }
    }

    /// 由現有 Swift 常數與枚舉單一來源產生簡明繁中欄位值與上限指引，補回自傳輸 schema 精簡的約束（不輸出內部型別名稱或完整 JSON schema）。
    public static func promptGuidance(for intent: PoseIntent) -> String {
        let jointNames = PlanJoint.allCases.map(\.rawValue).joined(separator: ", ")
        let directionNames = JointMoveDirection.allCases.map(\.rawValue).joined(separator: ", ")
        let maxAmplitudeText = String(format: "%.2f", maxAmplitude)
        let minRedesignDistanceText = String(format: "%.2f", minimumRedesignProposalDistance)

        var lines: [String] = []
        lines.append("可用關節名稱（共 \(PlanJoint.allCases.count) 個，適用於 movable_joints、fixed_joints、supports[].contact_joints 及 joint_targets[].joint）：\(jointNames)。")
        lines.append("可用移動方向（適用於 joint_targets[].direction）：\(directionNames)。")
        lines.append("數值與上限：joint_targets[].amplitude 須為 0.0 至 \(maxAmplitudeText) 的數字；supports[].position.x 與 y 須為 0.0 至 1.0 的數字；supports、held_objects、occlusions 及每個方案的 joint_targets 最多各 \(maxListItemCount) 項；held_objects 與 occlusions 每項不可為空且不超過 \(maxListItemLength) 字；每個方案 summary 不可為空、不超過 \(maxSummaryLength) 字，且所有字串不可含控制字元。")
        lines.append("關節與支撐規則：fixed_joints 與 movable_joints 不可重疊；supports[].contact_joints 不可為空且須全部列於 fixed_joints；joint_targets 不可重複關節，且須全部屬於 movable_joints 而不可包含 fixed_joints；posture_issues 不可為空，且 none 不可與其他問題並存。")

        switch intent {
        case .posture, .arrange:
            lines.append("方案數量與構圖（\(intent.rawValue)）：proposals 必須剛好包含 \(intent.candidateCount) 個方案，且不可包含 composition_change 欄位。")
        case .redesign:
            lines.append("方案數量與構圖（\(intent.rawValue)）：proposals 必須剛好包含 \(intent.candidateCount) 個方案，可選擇填寫 composition_change；兩套方案的 joint_targets 總位移差距必須大於 \(minRedesignDistanceText)。")
        }

        return lines.joined(separator: "\n")
    }

    private static func makeJSONSchema(
        includeCompositionChange: Bool,
        requireCompositionChange: Bool,
        proposalMinItems: Int,
        proposalMaxItems: Int
    ) -> JSONValue {
        var proposalProperties: [String: JSONValue] = [
            "joint_targets": [
                "type": "array",
                "items": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "joint": ["type": "string"],
                        "direction": ["type": "string"],
                        "amplitude": ["type": "number", "minimum": 0.0, "maximum": .double(maxAmplitude)]
                    ],
                    "required": ["joint", "direction", "amplitude"]
                ]
            ],
            "summary": ["type": "string"]
        ]
        var proposalRequired: [JSONValue] = ["joint_targets", "summary"]

        if includeCompositionChange {
            proposalProperties["composition_change"] = [
                "type": "string",
                "enum": .array(CompositionChange.allCases.map { .string($0.rawValue) })
            ]
            if requireCompositionChange {
                proposalRequired.append("composition_change")
            }
        }

        return [
            "type": "object",
            "additionalProperties": false,
            "properties": [
                "scene": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "environment": [
                            "type": "string",
                            "enum": .array(SceneEnvironment.allCases.map { .string($0.rawValue) })
                        ],
                        "scene_type": [
                            "type": "string",
                            "enum": .array(SceneType.allCases.map { .string($0.rawValue) })
                        ]
                    ],
                    "required": ["environment", "scene_type"]
                ],
                "posture_issues": [
                    "type": "array",
                    "items": [
                        "type": "string",
                        "enum": .array(PostureIssue.allCases.map { .string($0.rawValue) })
                    ]
                ],
                "body_support": [
                    "type": "string",
                    "enum": .array(BodySupport.allCases.map { .string($0.rawValue) })
                ],
                "supports": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "additionalProperties": false,
                        "properties": [
                            "type": [
                                "type": "string",
                                "enum": .array(SupportType.allCases.map { .string($0.rawValue) })
                            ],
                            "position": [
                                "type": "object",
                                "additionalProperties": false,
                                "properties": [
                                    "x": ["type": "number"],
                                    "y": ["type": "number"]
                                ],
                                "required": ["x", "y"]
                            ],
                            "contact_joints": [
                                "type": "array",
                                "items": ["type": "string"]
                            ]
                        ],
                        "required": ["type", "position", "contact_joints"]
                    ]
                ],
                "held_objects": [
                    "type": "array",
                    "items": ["type": "string"]
                ],
                "occlusions": [
                    "type": "array",
                    "items": ["type": "string"]
                ],
                "lighting": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "direction": [
                            "type": "string",
                            "enum": .array(LightingDirection.allCases.map { .string($0.rawValue) })
                        ],
                        "quality": [
                            "type": "string",
                            "enum": .array(LightingQuality.allCases.map { .string($0.rawValue) })
                        ]
                    ],
                    "required": ["direction", "quality"]
                ],
                "movable_joints": [
                    "type": "array",
                    "items": ["type": "string"]
                ],
                "fixed_joints": [
                    "type": "array",
                    "items": ["type": "string"]
                ],
                "no_clear_improvement": ["type": "boolean"],
                "proposals": [
                    "type": "array",
                    "minItems": .int(proposalMinItems),
                    "maxItems": .int(proposalMaxItems),
                    "items": [
                        "type": "object",
                        "additionalProperties": false,
                        "properties": .object(proposalProperties),
                        "required": .array(proposalRequired)
                    ]
                ]
            ],
            "required": [
                "scene",
                "posture_issues",
                "body_support",
                "supports",
                "held_objects",
                "occlusions",
                "lighting",
                "movable_joints",
                "fixed_joints",
                "no_clear_improvement",
                "proposals"
            ]
        ]
    }

    /// 嚴格解碼（拒絕未知鍵、缺漏鍵與型別不符）並針對指定 `intent` 執行語意驗證與字串清理。
    public static func decode(from data: Data, intent: PoseIntent) throws -> PosePlan {
        let parsed: JSONValue
        do {
            parsed = try JSONValue.parseStrict(data: data)
        } catch {
            throw PosePlanValidationError.invalidEncoding
        }

        let plan: PosePlan
        do {
            plan = try PoseSchemaStrictDecoder.decode(PosePlan.self, from: parsed)
        } catch {
            throw PosePlanValidationError.invalidEncoding
        }

        return try validate(plan, intent: intent)
    }

    /// 驗證並回傳已完成字串控制字元清理的 `PosePlan`。
    public static func validate(_ plan: PosePlan, intent: PoseIntent) throws -> PosePlan {
        // 1. posture_issues 不可為空，且「無明確問題」不可與具體問題同時存在
        guard !plan.postureIssues.isEmpty else {
            throw PosePlanValidationError.emptyPostureIssues
        }
        if plan.postureIssues.contains(.none) && plan.postureIssues.count > 1 {
            throw PosePlanValidationError.contradictoryPostureIssues
        }

        // 2. fixed_joints 與 movable_joints 不可重疊
        let movableSet = Set(plan.movableJoints)
        let fixedSet = Set(plan.fixedJoints)
        let overlapping = movableSet.intersection(fixedSet)
        if !overlapping.isEmpty {
            let ordered = PlanJoint.allCases.filter { overlapping.contains($0) }
            throw PosePlanValidationError.overlappingFixedAndMovableJoints(ordered)
        }

        // 3. supports 數量、標準化座標 0...1，以及接觸關節必須非空且屬於 fixed_joints
        if plan.supports.count > maxListItemCount {
            throw PosePlanValidationError.tooManyItems(
                field: "supports",
                maxCount: maxListItemCount,
                actualCount: plan.supports.count
            )
        }
        for (index, support) in plan.supports.enumerated() {
            let px = support.position.x
            let py = support.position.y
            guard px.isFinite && (0.0...1.0).contains(px) else {
                throw PosePlanValidationError.coordinateOutOfRange(field: "supports[\(index)].position.x")
            }
            guard py.isFinite && (0.0...1.0).contains(py) else {
                throw PosePlanValidationError.coordinateOutOfRange(field: "supports[\(index)].position.y")
            }
            guard !support.contactJoints.isEmpty else {
                throw PosePlanValidationError.emptySupportContactJoints
            }
            let unfixed = support.contactJoints.filter { !fixedSet.contains($0) }
            if !unfixed.isEmpty {
                throw PosePlanValidationError.supportContactJointNotFixed(unfixed)
            }
        }

        // 4. held_objects 與 occlusions 剝除控制字元、不可為空且不可超過長度／數量上限
        let cleanHeldObjects = try sanitizeStringList(
            plan.heldObjects,
            field: "held_objects",
            maxCount: maxListItemCount,
            maxLength: maxListItemLength
        )
        let cleanOcclusions = try sanitizeStringList(
            plan.occlusions,
            field: "occlusions",
            maxCount: maxListItemCount,
            maxLength: maxListItemLength
        )

        // 5. proposals 數量必須符合 intent（1 / 1 / 2）
        let expectedProposalCount = intent.candidateCount
        guard plan.proposals.count == expectedProposalCount else {
            throw PosePlanValidationError.invalidProposalCount(
                expected: expectedProposalCount,
                actual: plan.proposals.count
            )
        }

        var validatedProposals: [PosePlan.Proposal] = []
        validatedProposals.reserveCapacity(plan.proposals.count)

        for (index, proposal) in plan.proposals.enumerated() {
            if intent != .redesign && proposal.compositionChange != nil {
                throw PosePlanValidationError.compositionChangeNotAllowed(intent: intent)
            }

            if proposal.jointTargets.count > maxListItemCount {
                throw PosePlanValidationError.tooManyItems(
                    field: "proposals[\(index)].joint_targets",
                    maxCount: maxListItemCount,
                    actualCount: proposal.jointTargets.count
                )
            }

            var seenJoints: Set<PlanJoint> = []
            for target in proposal.jointTargets {
                guard seenJoints.insert(target.joint).inserted else {
                    throw PosePlanValidationError.duplicateJointTarget(joint: target.joint)
                }
                if fixedSet.contains(target.joint) {
                    throw PosePlanValidationError.jointTargetInFixedJoints(joint: target.joint)
                }
                if !movableSet.contains(target.joint) {
                    throw PosePlanValidationError.jointTargetNotMovable(joint: target.joint)
                }
                guard target.amplitude.isFinite && (0.0...maxAmplitude).contains(target.amplitude) else {
                    throw PosePlanValidationError.amplitudeOutOfRange(
                        joint: target.joint,
                        value: target.amplitude
                    )
                }
            }

            let cleanSummary = try sanitizeBoundedString(
                proposal.summary,
                field: "proposals[\(index)].summary",
                maxLength: maxSummaryLength
            )

            validatedProposals.append(
                PosePlan.Proposal(
                    jointTargets: proposal.jointTargets,
                    compositionChange: proposal.compositionChange,
                    summary: cleanSummary
                )
            )
        }

        // 6. redesign 兩方案的目標關節差異必須超過閾值
        if intent == .redesign && validatedProposals.count == 2 {
            let distance = proposalJointTargetDistance(validatedProposals[0], validatedProposals[1])
            guard distance > minimumRedesignProposalDistance else {
                throw PosePlanValidationError.redesignProposalsTooSimilar(
                    distance: distance,
                    minimumRequired: minimumRedesignProposalDistance
                )
            }
        }

        return PosePlan(
            scene: plan.scene,
            postureIssues: plan.postureIssues,
            bodySupport: plan.bodySupport,
            supports: plan.supports,
            heldObjects: cleanHeldObjects,
            occlusions: cleanOcclusions,
            lighting: plan.lighting,
            movableJoints: plan.movableJoints,
            fixedJoints: plan.fixedJoints,
            noClearImprovement: plan.noClearImprovement,
            proposals: validatedProposals
        )
    }

    /// 計算兩個方案在各關節目標位移向量上的總歐氏差異（供 redesign 方案差異驗證）。
    public static func proposalJointTargetDistance(
        _ lhs: PosePlan.Proposal,
        _ rhs: PosePlan.Proposal
    ) -> Double {
        var lhsMap: [PlanJoint: (dx: Double, dy: Double)] = [:]
        lhsMap.reserveCapacity(lhs.jointTargets.count)
        for target in lhs.jointTargets {
            lhsMap[target.joint] = target.canonicalDisplacementVector
        }

        var rhsMap: [PlanJoint: (dx: Double, dy: Double)] = [:]
        rhsMap.reserveCapacity(rhs.jointTargets.count)
        for target in rhs.jointTargets {
            rhsMap[target.joint] = target.canonicalDisplacementVector
        }

        let allJoints = Set(lhsMap.keys).union(rhsMap.keys)
        var totalDistance = 0.0
        for joint in allJoints {
            let a = lhsMap[joint] ?? (0.0, 0.0)
            let b = rhsMap[joint] ?? (0.0, 0.0)
            totalDistance += hypot(a.dx - b.dx, a.dy - b.dy)
        }
        return totalDistance
    }

    /// 剝除所有控制字元、格式隱形字元及行／段分隔符並修剪前後空白。
    public static func stripControlCharacters(from raw: String) -> String {
        var filtered = String.UnicodeScalarView()
        filtered.reserveCapacity(raw.unicodeScalars.count)
        for scalar in raw.unicodeScalars {
            if isDisallowedControlScalar(scalar) {
                continue
            }
            filtered.append(scalar)
        }
        return String(filtered).trimmingCharacters(in: .whitespaces)
    }

    /// 清理並強制截斷至指定最大字數（供指令建構層防禦未經 validator 的字串）。
    public static func sanitizeForPrompt(_ raw: String, maxLength: Int = maxSummaryLength) -> String {
        let stripped = stripControlCharacters(from: raw)
        guard maxLength > 0, stripped.count > maxLength else {
            return maxLength <= 0 ? "" : stripped
        }
        let end = stripped.index(stripped.startIndex, offsetBy: maxLength)
        return String(stripped[..<end]).trimmingCharacters(in: .whitespaces)
    }

    private static func isDisallowedControlScalar(_ scalar: Unicode.Scalar) -> Bool {
        if CharacterSet.controlCharacters.contains(scalar) {
            return true
        }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate:
            return true
        default:
            return false
        }
    }

    private static func sanitizeBoundedString(
        _ raw: String,
        field: String,
        maxLength: Int
    ) throws -> String {
        let clean = stripControlCharacters(from: raw)
        guard !clean.isEmpty else {
            throw PosePlanValidationError.emptyStringAfterSanitization(field: field)
        }
        guard clean.count <= maxLength else {
            throw PosePlanValidationError.stringTooLong(
                field: field,
                maxLength: maxLength,
                actualLength: clean.count
            )
        }
        return clean
    }

    private static func sanitizeStringList(
        _ items: [String],
        field: String,
        maxCount: Int,
        maxLength: Int
    ) throws -> [String] {
        guard items.count <= maxCount else {
            throw PosePlanValidationError.tooManyItems(
                field: field,
                maxCount: maxCount,
                actualCount: items.count
            )
        }
        return try items.enumerated().map { index, item in
            try sanitizeBoundedString(item, field: "\(field)[\(index)]", maxLength: maxLength)
        }
    }
}

// MARK: - Plan Enums & DTOs

public enum SceneEnvironment: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case indoor
    case outdoor
}

public enum SceneType: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case studioBackdrop = "studio_backdrop"
    case homeInterior = "home_interior"
    case cafeRestaurant = "cafe_restaurant"
    case officeWorkspace = "office_workspace"
    case streetUrban = "street_urban"
    case parkGarden = "park_garden"
    case natureLandscape = "nature_landscape"
    case beachWaterfront = "beach_waterfront"
    case architecturePlaza = "architecture_plaza"
    case indoorVenue = "indoor_venue"
    case sportsFitness = "sports_fitness"
    case other
}

public enum PostureIssue: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case shoulderTilt = "shoulder_tilt"
    case slouching
    case forwardHead = "forward_head"
    case none
}

public enum BodySupport: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case standing
    case sitting
    case leaning
    case crouching
}

public enum SupportType: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case ground
    case chair
    case sofa
    case wall
    case railing
    case table
    case bed
    case steps
    case other
}

public enum LightingDirection: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case front
    case back
    case left
    case right
    case top
    case bottom
    case frontLeft = "front_left"
    case frontRight = "front_right"
    case ambient
}

public enum LightingQuality: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case hard
    case soft
}

public enum PlanJoint: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case nose
    case leftEye = "left_eye"
    case rightEye = "right_eye"
    case leftEar = "left_ear"
    case rightEar = "right_ear"
    case neck
    case leftShoulder = "left_shoulder"
    case rightShoulder = "right_shoulder"
    case leftElbow = "left_elbow"
    case rightElbow = "right_elbow"
    case leftWrist = "left_wrist"
    case rightWrist = "right_wrist"
    case leftHip = "left_hip"
    case rightHip = "right_hip"
    case root
    case leftKnee = "left_knee"
    case rightKnee = "right_knee"
    case leftAnkle = "left_ankle"
    case rightAnkle = "right_ankle"

    public var visionJointName: VNHumanBodyPoseObservation.JointName {
        switch self {
        case .nose: return .nose
        case .leftEye: return .leftEye
        case .rightEye: return .rightEye
        case .leftEar: return .leftEar
        case .rightEar: return .rightEar
        case .neck: return .neck
        case .leftShoulder: return .leftShoulder
        case .rightShoulder: return .rightShoulder
        case .leftElbow: return .leftElbow
        case .rightElbow: return .rightElbow
        case .leftWrist: return .leftWrist
        case .rightWrist: return .rightWrist
        case .leftHip: return .leftHip
        case .rightHip: return .rightHip
        case .root: return .root
        case .leftKnee: return .leftKnee
        case .rightKnee: return .rightKnee
        case .leftAnkle: return .leftAnkle
        case .rightAnkle: return .rightAnkle
        }
    }

    public init?(visionJointName: VNHumanBodyPoseObservation.JointName) {
        switch visionJointName {
        case .nose: self = .nose
        case .leftEye: self = .leftEye
        case .rightEye: self = .rightEye
        case .leftEar: self = .leftEar
        case .rightEar: self = .rightEar
        case .neck: self = .neck
        case .leftShoulder: self = .leftShoulder
        case .rightShoulder: self = .rightShoulder
        case .leftElbow: self = .leftElbow
        case .rightElbow: self = .rightElbow
        case .leftWrist: self = .leftWrist
        case .rightWrist: self = .rightWrist
        case .leftHip: self = .leftHip
        case .rightHip: self = .rightHip
        case .root: self = .root
        case .leftKnee: self = .leftKnee
        case .rightKnee: self = .rightKnee
        case .leftAnkle: self = .leftAnkle
        case .rightAnkle: self = .rightAnkle
        default: return nil
        }
    }

    var isHeadJoint: Bool {
        switch self {
        case .nose, .leftEye, .rightEye, .leftEar, .rightEar:
            return true
        default:
            return false
        }
    }

    var isLeftAnatomical: Bool {
        switch self {
        case .leftEye, .leftEar, .leftShoulder, .leftElbow, .leftWrist, .leftHip, .leftKnee, .leftAnkle:
            return true
        default:
            return false
        }
    }

    var isRightAnatomical: Bool {
        switch self {
        case .rightEye, .rightEar, .rightShoulder, .rightElbow, .rightWrist, .rightHip, .rightKnee, .rightAnkle:
            return true
        default:
            return false
        }
    }
}

public enum JointMoveDirection: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case up
    case down
    case left
    case right
    case upLeft = "up_left"
    case upRight = "up_right"
    case downLeft = "down_left"
    case downRight = "down_right"
    case outward
    case inward

    /// 在圖像平面標準化座標（左下角原點 `0...1`）中的單位方向向量（對 `outward`／`inward` 依軀幹中線 `torsoCenterX` 判定左右）。
    func unitVector(forJointLocation location: CGPoint, torsoCenterX: Double, joint: PlanJoint) -> (dx: Double, dy: Double) {
        let invSqrt2 = 1.0 / sqrt(2.0)
        switch self {
        case .up: return (0.0, 1.0)
        case .down: return (0.0, -1.0)
        case .left: return (-1.0, 0.0)
        case .right: return (1.0, 0.0)
        case .upLeft: return (-invSqrt2, invSqrt2)
        case .upRight: return (invSqrt2, invSqrt2)
        case .downLeft: return (-invSqrt2, -invSqrt2)
        case .downRight: return (invSqrt2, -invSqrt2)
        case .outward, .inward:
            let dxFromCenter = Double(location.x) - torsoCenterX
            let outwardSign: Double
            if abs(dxFromCenter) > 1e-4 {
                outwardSign = dxFromCenter >= 0 ? 1.0 : -1.0
            } else if joint.isLeftAnatomical {
                outwardSign = 1.0
            } else if joint.isRightAnatomical {
                outwardSign = -1.0
            } else {
                outwardSign = 0.0
            }
            if outwardSign == 0.0 {
                return self == .outward ? (0.0, 1.0) : (0.0, -1.0)
            }
            return self == .outward ? (outwardSign, 0.0) : (-outwardSign, 0.0)
        }
    }

    /// 用於不同方案互相比較差異的規範化單位向量。
    func canonicalUnitVector(for joint: PlanJoint) -> (dx: Double, dy: Double) {
        let invSqrt2 = 1.0 / sqrt(2.0)
        switch self {
        case .up: return (0.0, 1.0)
        case .down: return (0.0, -1.0)
        case .left: return (-1.0, 0.0)
        case .right: return (1.0, 0.0)
        case .upLeft: return (-invSqrt2, invSqrt2)
        case .upRight: return (invSqrt2, invSqrt2)
        case .downLeft: return (-invSqrt2, -invSqrt2)
        case .downRight: return (invSqrt2, -invSqrt2)
        case .outward:
            if joint.isLeftAnatomical { return (1.0, 0.0) }
            if joint.isRightAnatomical { return (-1.0, 0.0) }
            return (0.0, 1.0)
        case .inward:
            if joint.isLeftAnatomical { return (-1.0, 0.0) }
            if joint.isRightAnatomical { return (1.0, 0.0) }
            return (0.0, -1.0)
        }
    }
}

public enum CompositionChange: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case none
    case slightStepBack = "slight_step_back"
    case shiftLeft = "shift_left"
    case shiftRight = "shift_right"
    case threeQuarterTurn = "three_quarter_turn"
    case ruleOfThirds = "rule_of_thirds"
    case closerUpperFrame = "closer_upper_frame"
    case fullBodyBalance = "full_body_balance"
}

/// 規劃者輸出的結構化分析及候選調整方案 DTO。
public struct PosePlan: Codable, Equatable, Sendable {
    public struct Scene: Codable, Equatable, Sendable {
        public let environment: SceneEnvironment
        public let sceneType: SceneType

        public init(environment: SceneEnvironment, sceneType: SceneType) {
            self.environment = environment
            self.sceneType = sceneType
        }

        enum CodingKeys: String, CodingKey {
            case environment
            case sceneType = "scene_type"
        }
    }

    public struct NormalizedPoint: Codable, Equatable, Sendable {
        public let x: Double
        public let y: Double

        public init(x: Double, y: Double) {
            self.x = x
            self.y = y
        }

        public var cgPoint: CGPoint {
            CGPoint(x: x, y: y)
        }

        enum CodingKeys: String, CodingKey {
            case x
            case y
        }
    }

    public struct Support: Codable, Equatable, Sendable {
        public let type: SupportType
        public let position: NormalizedPoint
        public let contactJoints: [PlanJoint]

        public init(
            type: SupportType,
            position: NormalizedPoint,
            contactJoints: [PlanJoint]
        ) {
            self.type = type
            self.position = position
            self.contactJoints = contactJoints
        }

        enum CodingKeys: String, CodingKey {
            case type
            case position
            case contactJoints = "contact_joints"
        }
    }

    public struct Lighting: Codable, Equatable, Sendable {
        public let direction: LightingDirection
        public let quality: LightingQuality

        public init(direction: LightingDirection, quality: LightingQuality) {
            self.direction = direction
            self.quality = quality
        }

        enum CodingKeys: String, CodingKey {
            case direction
            case quality
        }
    }

    public struct JointTarget: Codable, Equatable, Sendable {
        public let joint: PlanJoint
        public let direction: JointMoveDirection
        public let amplitude: Double

        public init(joint: PlanJoint, direction: JointMoveDirection, amplitude: Double) {
            self.joint = joint
            self.direction = direction
            self.amplitude = amplitude
        }

        var canonicalDisplacementVector: (dx: Double, dy: Double) {
            let unit = direction.canonicalUnitVector(for: joint)
            return (unit.dx * amplitude, unit.dy * amplitude)
        }

        enum CodingKeys: String, CodingKey {
            case joint
            case direction
            case amplitude
        }
    }

    public struct Proposal: Codable, Equatable, Sendable {
        public let jointTargets: [JointTarget]
        public let compositionChange: CompositionChange?
        public let summary: String

        public init(
            jointTargets: [JointTarget],
            compositionChange: CompositionChange? = nil,
            summary: String
        ) {
            self.jointTargets = jointTargets
            self.compositionChange = compositionChange
            self.summary = summary
        }

        enum CodingKeys: String, CodingKey {
            case jointTargets = "joint_targets"
            case compositionChange = "composition_change"
            case summary
        }
    }

    public let scene: Scene
    public let postureIssues: [PostureIssue]
    public let bodySupport: BodySupport
    public let supports: [Support]
    public let heldObjects: [String]
    public let occlusions: [String]
    public let lighting: Lighting
    public let movableJoints: [PlanJoint]
    public let fixedJoints: [PlanJoint]
    public let noClearImprovement: Bool
    public let proposals: [Proposal]

    public init(
        scene: Scene,
        postureIssues: [PostureIssue],
        bodySupport: BodySupport,
        supports: [Support],
        heldObjects: [String],
        occlusions: [String],
        lighting: Lighting,
        movableJoints: [PlanJoint],
        fixedJoints: [PlanJoint],
        noClearImprovement: Bool,
        proposals: [Proposal]
    ) {
        self.scene = scene
        self.postureIssues = postureIssues
        self.bodySupport = bodySupport
        self.supports = supports
        self.heldObjects = heldObjects
        self.occlusions = occlusions
        self.lighting = lighting
        self.movableJoints = movableJoints
        self.fixedJoints = fixedJoints
        self.noClearImprovement = noClearImprovement
        self.proposals = proposals
    }

    enum CodingKeys: String, CodingKey {
        case scene
        case postureIssues = "posture_issues"
        case bodySupport = "body_support"
        case supports
        case heldObjects = "held_objects"
        case occlusions
        case lighting
        case movableJoints = "movable_joints"
        case fixedJoints = "fixed_joints"
        case noClearImprovement = "no_clear_improvement"
        case proposals
    }
}

public enum PosePlanValidationError: Error, Equatable, Sendable {
    case invalidEncoding
    case emptyPostureIssues
    case contradictoryPostureIssues
    case coordinateOutOfRange(field: String)
    case amplitudeOutOfRange(joint: PlanJoint, value: Double)
    case overlappingFixedAndMovableJoints([PlanJoint])
    case emptySupportContactJoints
    case supportContactJointNotFixed([PlanJoint])
    case duplicateJointTarget(joint: PlanJoint)
    case jointTargetInFixedJoints(joint: PlanJoint)
    case jointTargetNotMovable(joint: PlanJoint)
    case invalidProposalCount(expected: Int, actual: Int)
    case compositionChangeNotAllowed(intent: PoseIntent)
    case redesignProposalsTooSimilar(distance: Double, minimumRequired: Double)
    case stringTooLong(field: String, maxLength: Int, actualLength: Int)
    case emptyStringAfterSanitization(field: String)
    case tooManyItems(field: String, maxCount: Int, actualCount: Int)
}

// MARK: - Strict Schema Decoder Shared by PosePlanSchema & PoseJudgeSchema

enum PoseSchemaStrictDecoder {
    static func decode<T: Decodable>(_ type: T.Type, from value: JSONValue) throws -> T {
        let rootAuditBox = AuditBox(objectKeys: [], wasQueried: true)
        let decoder = SchemaDecoderImpl(
            value: value,
            codingPath: [],
            parentBox: rootAuditBox
        )
        let result = try T(from: decoder)
        try rootAuditBox.validateAll()
        return result
    }

    private final class AuditBox {
        let objectKeys: Set<String>
        var children: [AuditBox] = []
        private var keyCheckers: [(String) -> Bool] = []
        private var wasQueried: Bool

        init(objectKeys: Set<String>, wasQueried: Bool = false) {
            self.objectKeys = objectKeys
            self.wasQueried = wasQueried
        }

        func recordKeyedContainer<Key: CodingKey>(_ type: Key.Type) {
            wasQueried = true
            keyCheckers.append { Key(stringValue: $0) != nil }
        }

        func validateAll() throws {
            if wasQueried {
                for key in objectKeys {
                    if !keyCheckers.contains(where: { $0(key) }) {
                        throw DecodingError.dataCorrupted(
                            DecodingError.Context(
                                codingPath: [],
                                debugDescription: "Unknown key '\(key)'"
                            )
                        )
                    }
                }
            } else if !objectKeys.isEmpty {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(
                        codingPath: [],
                        debugDescription: "Unqueried keys in JSON object"
                    )
                )
            }
            for child in children {
                try child.validateAll()
            }
        }
    }

    private struct IndexCodingKey: CodingKey {
        let stringValue: String
        let intValue: Int?

        init?(stringValue: String) {
            self.stringValue = stringValue
            self.intValue = nil
        }

        init?(intValue: Int) {
            self.stringValue = "\(intValue)"
            self.intValue = intValue
        }

        init(index: Int) {
            self.stringValue = "Index \(index)"
            self.intValue = index
        }
    }

    private final class SchemaDecoderImpl: Decoder {
        let value: JSONValue
        let codingPath: [any CodingKey]
        var userInfo: [CodingUserInfoKey: Any] { [:] }
        let objectBox: AuditBox?
        let parentBox: AuditBox?

        init(
            value: JSONValue,
            codingPath: [any CodingKey],
            parentBox: AuditBox?,
            existingObjectBox: AuditBox? = nil
        ) {
            self.value = value
            self.codingPath = codingPath
            self.parentBox = parentBox
            if let existingObjectBox {
                self.objectBox = existingObjectBox
            } else if case .object(let dict) = value {
                let box = AuditBox(objectKeys: Set(dict.keys))
                parentBox?.children.append(box)
                self.objectBox = box
            } else {
                self.objectBox = nil
            }
        }

        func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
            guard case .object(let dict) = value, let objectBox else {
                throw DecodingError.typeMismatch(
                    [String: Any].self,
                    DecodingError.Context(codingPath: codingPath, debugDescription: "Expected JSON object")
                )
            }
            objectBox.recordKeyedContainer(type)
            return KeyedDecodingContainer(
                KeyedContainer<Key>(dictionary: dict, codingPath: codingPath, objectBox: objectBox)
            )
        }

        func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
            guard case .array(let array) = value else {
                throw DecodingError.typeMismatch(
                    [Any].self,
                    DecodingError.Context(codingPath: codingPath, debugDescription: "Expected JSON array")
                )
            }
            return UnkeyedContainer(array: array, codingPath: codingPath, parentBox: objectBox ?? parentBox)
        }

        func singleValueContainer() throws -> any SingleValueDecodingContainer {
            SingleContainer(
                value: value,
                codingPath: codingPath,
                parentBox: parentBox,
                existingObjectBox: objectBox
            )
        }
    }

    private struct KeyedContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
        let dictionary: [String: JSONValue]
        let codingPath: [any CodingKey]
        let objectBox: AuditBox

        var allKeys: [Key] {
            dictionary.keys.compactMap { Key(stringValue: $0) }
        }

        func contains(_ key: Key) -> Bool {
            dictionary[key.stringValue] != nil
        }

        private func value(for key: Key) throws -> JSONValue {
            guard let val = dictionary[key.stringValue] else {
                throw DecodingError.keyNotFound(
                    key,
                    DecodingError.Context(codingPath: codingPath, debugDescription: "Missing key '\(key.stringValue)'")
                )
            }
            return val
        }

        func decodeNil(forKey key: Key) throws -> Bool {
            guard let val = dictionary[key.stringValue] else { return true }
            if case .null = val { return true }
            return false
        }

        func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool {
            try unboxBool(try value(for: key), codingPath: codingPath + [key])
        }

        func decode(_ type: String.Type, forKey key: Key) throws -> String {
            try unboxString(try value(for: key), codingPath: codingPath + [key])
        }

        func decode(_ type: Double.Type, forKey key: Key) throws -> Double {
            try unboxDouble(try value(for: key), codingPath: codingPath + [key])
        }

        func decode(_ type: Float.Type, forKey key: Key) throws -> Float {
            Float(try decode(Double.self, forKey: key))
        }

        func decode(_ type: Int.Type, forKey key: Key) throws -> Int {
            try unboxInteger(Int.self, from: try value(for: key), codingPath: codingPath + [key])
        }

        func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 {
            try unboxInteger(Int8.self, from: try value(for: key), codingPath: codingPath + [key])
        }

        func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 {
            try unboxInteger(Int16.self, from: try value(for: key), codingPath: codingPath + [key])
        }

        func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 {
            try unboxInteger(Int32.self, from: try value(for: key), codingPath: codingPath + [key])
        }

        func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 {
            try unboxInteger(Int64.self, from: try value(for: key), codingPath: codingPath + [key])
        }

        func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt {
            try unboxInteger(UInt.self, from: try value(for: key), codingPath: codingPath + [key])
        }

        func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 {
            try unboxInteger(UInt8.self, from: try value(for: key), codingPath: codingPath + [key])
        }

        func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 {
            try unboxInteger(UInt16.self, from: try value(for: key), codingPath: codingPath + [key])
        }

        func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 {
            try unboxInteger(UInt32.self, from: try value(for: key), codingPath: codingPath + [key])
        }

        func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 {
            try unboxInteger(UInt64.self, from: try value(for: key), codingPath: codingPath + [key])
        }

        func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T {
            let val = try value(for: key)
            if case .null = val {
                throw DecodingError.valueNotFound(
                    type,
                    DecodingError.Context(codingPath: codingPath + [key], debugDescription: "Unexpected null")
                )
            }
            return try decodeValue(type, from: val, codingPath: codingPath + [key], parentBox: objectBox)
        }

        func nestedContainer<NestedKey: CodingKey>(
            keyedBy type: NestedKey.Type,
            forKey key: Key
        ) throws -> KeyedDecodingContainer<NestedKey> {
            let val = try value(for: key)
            guard case .object(let dict) = val else {
                throw DecodingError.typeMismatch(
                    [String: Any].self,
                    DecodingError.Context(codingPath: codingPath + [key], debugDescription: "Expected JSON object")
                )
            }
            let nestedBox = AuditBox(objectKeys: Set(dict.keys))
            objectBox.children.append(nestedBox)
            nestedBox.recordKeyedContainer(type)
            return KeyedDecodingContainer(
                KeyedContainer<NestedKey>(dictionary: dict, codingPath: codingPath + [key], objectBox: nestedBox)
            )
        }

        func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer {
            let val = try value(for: key)
            guard case .array(let array) = val else {
                throw DecodingError.typeMismatch(
                    [Any].self,
                    DecodingError.Context(codingPath: codingPath + [key], debugDescription: "Expected JSON array")
                )
            }
            return UnkeyedContainer(array: array, codingPath: codingPath + [key], parentBox: objectBox)
        }

        func superDecoder() throws -> any Decoder {
            SchemaDecoderImpl(value: .object(dictionary), codingPath: codingPath, parentBox: nil, existingObjectBox: objectBox)
        }

        func superDecoder(forKey key: Key) throws -> any Decoder {
            SchemaDecoderImpl(value: dictionary[key.stringValue] ?? .null, codingPath: codingPath + [key], parentBox: objectBox)
        }
    }

    private final class UnkeyedContainer: UnkeyedDecodingContainer {
        let array: [JSONValue]
        let codingPath: [any CodingKey]
        let parentBox: AuditBox?
        var currentIndex: Int = 0

        init(array: [JSONValue], codingPath: [any CodingKey], parentBox: AuditBox?) {
            self.array = array
            self.codingPath = codingPath
            self.parentBox = parentBox
        }

        var count: Int? { array.count }
        var isAtEnd: Bool { currentIndex >= array.count }

        private func next<T>(_ type: T.Type) throws -> (JSONValue, [any CodingKey]) {
            guard !isAtEnd else {
                throw DecodingError.valueNotFound(
                    type,
                    DecodingError.Context(codingPath: codingPath + [IndexCodingKey(index: currentIndex)], debugDescription: "At end")
                )
            }
            return (array[currentIndex], codingPath + [IndexCodingKey(index: currentIndex)])
        }

        func decodeNil() throws -> Bool {
            let (val, _) = try next((Any?).self)
            if case .null = val { currentIndex += 1; return true }
            return false
        }

        func decode(_ type: Bool.Type) throws -> Bool {
            let (val, path) = try next(type)
            let res = try unboxBool(val, codingPath: path)
            currentIndex += 1
            return res
        }

        func decode(_ type: String.Type) throws -> String {
            let (val, path) = try next(type)
            let res = try unboxString(val, codingPath: path)
            currentIndex += 1
            return res
        }

        func decode(_ type: Double.Type) throws -> Double {
            let (val, path) = try next(type)
            let res = try unboxDouble(val, codingPath: path)
            currentIndex += 1
            return res
        }

        func decode(_ type: Float.Type) throws -> Float {
            Float(try decode(Double.self))
        }

        func decode(_ type: Int.Type) throws -> Int {
            let (val, path) = try next(type)
            let res = try unboxInteger(Int.self, from: val, codingPath: path)
            currentIndex += 1
            return res
        }

        func decode(_ type: Int8.Type) throws -> Int8 { try decodeInt(Int8.self) }
        func decode(_ type: Int16.Type) throws -> Int16 { try decodeInt(Int16.self) }
        func decode(_ type: Int32.Type) throws -> Int32 { try decodeInt(Int32.self) }
        func decode(_ type: Int64.Type) throws -> Int64 { try decodeInt(Int64.self) }
        func decode(_ type: UInt.Type) throws -> UInt { try decodeInt(UInt.self) }
        func decode(_ type: UInt8.Type) throws -> UInt8 { try decodeInt(UInt8.self) }
        func decode(_ type: UInt16.Type) throws -> UInt16 { try decodeInt(UInt16.self) }
        func decode(_ type: UInt32.Type) throws -> UInt32 { try decodeInt(UInt32.self) }
        func decode(_ type: UInt64.Type) throws -> UInt64 { try decodeInt(UInt64.self) }

        private func decodeInt<I: FixedWidthInteger>(_ type: I.Type) throws -> I {
            let (val, path) = try next(type)
            let res = try unboxInteger(type, from: val, codingPath: path)
            currentIndex += 1
            return res
        }

        func decode<T: Decodable>(_ type: T.Type) throws -> T {
            let (val, path) = try next(type)
            if case .null = val {
                throw DecodingError.valueNotFound(
                    type,
                    DecodingError.Context(codingPath: path, debugDescription: "Unexpected null")
                )
            }
            let res = try decodeValue(type, from: val, codingPath: path, parentBox: parentBox)
            currentIndex += 1
            return res
        }

        func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type) throws -> KeyedDecodingContainer<NestedKey> {
            let (val, path) = try next([String: Any].self)
            guard case .object(let dict) = val else {
                throw DecodingError.typeMismatch([String: Any].self, DecodingError.Context(codingPath: path, debugDescription: "Expected object"))
            }
            currentIndex += 1
            let box = AuditBox(objectKeys: Set(dict.keys))
            parentBox?.children.append(box)
            box.recordKeyedContainer(type)
            return KeyedDecodingContainer(KeyedContainer<NestedKey>(dictionary: dict, codingPath: path, objectBox: box))
        }

        func nestedUnkeyedContainer() throws -> any UnkeyedDecodingContainer {
            let (val, path) = try next([Any].self)
            guard case .array(let array) = val else {
                throw DecodingError.typeMismatch([Any].self, DecodingError.Context(codingPath: path, debugDescription: "Expected array"))
            }
            currentIndex += 1
            return UnkeyedContainer(array: array, codingPath: path, parentBox: parentBox)
        }

        func superDecoder() throws -> any Decoder {
            let (val, path) = try next(Any.self)
            currentIndex += 1
            return SchemaDecoderImpl(value: val, codingPath: path, parentBox: parentBox)
        }
    }

    private struct SingleContainer: SingleValueDecodingContainer {
        let value: JSONValue
        let codingPath: [any CodingKey]
        let parentBox: AuditBox?
        let existingObjectBox: AuditBox?

        func decodeNil() -> Bool {
            if case .null = value { return true }
            return false
        }

        func decode(_ type: Bool.Type) throws -> Bool { try unboxBool(value, codingPath: codingPath) }
        func decode(_ type: String.Type) throws -> String { try unboxString(value, codingPath: codingPath) }
        func decode(_ type: Double.Type) throws -> Double { try unboxDouble(value, codingPath: codingPath) }
        func decode(_ type: Float.Type) throws -> Float { Float(try decode(Double.self)) }
        func decode(_ type: Int.Type) throws -> Int { try unboxInteger(Int.self, from: value, codingPath: codingPath) }
        func decode(_ type: Int8.Type) throws -> Int8 { try unboxInteger(Int8.self, from: value, codingPath: codingPath) }
        func decode(_ type: Int16.Type) throws -> Int16 { try unboxInteger(Int16.self, from: value, codingPath: codingPath) }
        func decode(_ type: Int32.Type) throws -> Int32 { try unboxInteger(Int32.self, from: value, codingPath: codingPath) }
        func decode(_ type: Int64.Type) throws -> Int64 { try unboxInteger(Int64.self, from: value, codingPath: codingPath) }
        func decode(_ type: UInt.Type) throws -> UInt { try unboxInteger(UInt.self, from: value, codingPath: codingPath) }
        func decode(_ type: UInt8.Type) throws -> UInt8 { try unboxInteger(UInt8.self, from: value, codingPath: codingPath) }
        func decode(_ type: UInt16.Type) throws -> UInt16 { try unboxInteger(UInt16.self, from: value, codingPath: codingPath) }
        func decode(_ type: UInt32.Type) throws -> UInt32 { try unboxInteger(UInt32.self, from: value, codingPath: codingPath) }
        func decode(_ type: UInt64.Type) throws -> UInt64 { try unboxInteger(UInt64.self, from: value, codingPath: codingPath) }

        func decode<T: Decodable>(_ type: T.Type) throws -> T {
            if case .null = value {
                throw DecodingError.valueNotFound(type, DecodingError.Context(codingPath: codingPath, debugDescription: "Unexpected null"))
            }
            return try decodeValue(type, from: value, codingPath: codingPath, parentBox: parentBox, existingObjectBox: existingObjectBox)
        }
    }

    private static func unboxBool(_ value: JSONValue, codingPath: [any CodingKey]) throws -> Bool {
        guard case .bool(let b) = value else {
            throw DecodingError.typeMismatch(Bool.self, DecodingError.Context(codingPath: codingPath, debugDescription: "Expected Bool"))
        }
        return b
    }

    private static func unboxString(_ value: JSONValue, codingPath: [any CodingKey]) throws -> String {
        guard case .string(let s) = value else {
            throw DecodingError.typeMismatch(String.self, DecodingError.Context(codingPath: codingPath, debugDescription: "Expected String"))
        }
        return s
    }

    private static func unboxDouble(_ value: JSONValue, codingPath: [any CodingKey]) throws -> Double {
        switch value {
        case .double(let d) where d.isFinite: return d
        case .int(let i): return Double(i)
        default:
            throw DecodingError.typeMismatch(Double.self, DecodingError.Context(codingPath: codingPath, debugDescription: "Expected finite Double"))
        }
    }

    private static func unboxInteger<I: FixedWidthInteger>(
        _ type: I.Type,
        from value: JSONValue,
        codingPath: [any CodingKey]
    ) throws -> I {
        switch value {
        case .int(let i):
            guard let exact = I(exactly: i) else {
                throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: codingPath, debugDescription: "Integer overflow"))
            }
            return exact
        case .double(let d):
            guard d.isFinite, let exact = I(exactly: d) else {
                throw DecodingError.typeMismatch(type, DecodingError.Context(codingPath: codingPath, debugDescription: "Expected integer"))
            }
            return exact
        default:
            throw DecodingError.typeMismatch(type, DecodingError.Context(codingPath: codingPath, debugDescription: "Expected integer"))
        }
    }

    private static func decodeValue<T: Decodable>(
        _ type: T.Type,
        from value: JSONValue,
        codingPath: [any CodingKey],
        parentBox: AuditBox?,
        existingObjectBox: AuditBox? = nil
    ) throws -> T {
        let decoder = SchemaDecoderImpl(
            value: value,
            codingPath: codingPath,
            parentBox: parentBox,
            existingObjectBox: existingObjectBox
        )
        return try T(from: decoder)
    }
}
