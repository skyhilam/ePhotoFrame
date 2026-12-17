import Foundation

/// 驗收者角色輸出（`PoseJudge`）的嚴格結構、驗證規則與 JSON Schema 定義。
/// 與規劃者角色（`PosePlanSchema`）完全分離，不可共用 schema、prompt 或 DTO。
public enum PoseJudgeSchema {
    public static let judgeSchemaVersion: Int = 1

    /// 對應 `PoseJudge` 的 JSON Schema 常數：只允許 15 項布林檢查、`confidence`（0...1）及 `reject_reasons[]` enum，不允許未知鍵或自由文字。
    public static let jsonSchema: JSONValue = [
        "type": "object",
        "additionalProperties": false,
        "properties": [
            "identity_same": ["type": "boolean"],
            "expression_same": ["type": "boolean"],
            "gaze_same": ["type": "boolean"],
            "body_shape_same": ["type": "boolean"],
            "head_body_ratio_ok": ["type": "boolean"],
            "hands_ok": ["type": "boolean"],
            "feet_grounded": ["type": "boolean"],
            "supports_continuous": ["type": "boolean"],
            "held_objects_intact": ["type": "boolean"],
            "clothing_logo_intact": ["type": "boolean"],
            "background_lines_ok": ["type": "boolean"],
            "occlusion_fill_ok": ["type": "boolean"],
            "lighting_shadow_ok": ["type": "boolean"],
            "pose_changed": ["type": "boolean"],
            "pose_improved": ["type": "boolean"],
            "confidence": ["type": "number", "minimum": 0.0, "maximum": 1.0],
            "reject_reasons": [
                "type": "array",
                "items": [
                    "type": "string",
                    "enum": .array(PoseJudgeRejectReason.allCases.map { .string($0.rawValue) })
                ]
            ]
        ],
        "required": [
            "identity_same",
            "expression_same",
            "gaze_same",
            "body_shape_same",
            "head_body_ratio_ok",
            "hands_ok",
            "feet_grounded",
            "supports_continuous",
            "held_objects_intact",
            "clothing_logo_intact",
            "background_lines_ok",
            "occlusion_fill_ok",
            "lighting_shadow_ok",
            "pose_changed",
            "pose_improved",
            "confidence",
            "reject_reasons"
        ]
    ]

    /// 嚴格解碼（拒絕未知鍵、缺漏鍵與型別不符）並驗證數值範圍。
    public static func decode(from data: Data) throws -> PoseJudge {
        let parsed: JSONValue
        do {
            parsed = try JSONValue.parseStrict(data: data)
        } catch {
            throw PoseJudgeValidationError.invalidEncoding
        }

        let judge: PoseJudge
        do {
            judge = try PoseSchemaStrictDecoder.decode(PoseJudge.self, from: parsed)
        } catch {
            throw PoseJudgeValidationError.invalidEncoding
        }

        return try validate(judge)
    }

    /// 驗證 `PoseJudge` 數值範圍及去重整理拒絕原因清單。
    public static func validate(_ judge: PoseJudge) throws -> PoseJudge {
        guard judge.confidence.isFinite && (0.0...1.0).contains(judge.confidence) else {
            throw PoseJudgeValidationError.confidenceOutOfRange(judge.confidence)
        }

        var seen: Set<PoseJudgeRejectReason> = []
        var uniqueReasons: [PoseJudgeRejectReason] = []
        uniqueReasons.reserveCapacity(judge.rejectReasons.count)
        for reason in judge.rejectReasons where seen.insert(reason).inserted {
            uniqueReasons.append(reason)
        }

        return PoseJudge(
            identitySame: judge.identitySame,
            expressionSame: judge.expressionSame,
            gazeSame: judge.gazeSame,
            bodyShapeSame: judge.bodyShapeSame,
            headBodyRatioOK: judge.headBodyRatioOK,
            handsOK: judge.handsOK,
            feetGrounded: judge.feetGrounded,
            supportsContinuous: judge.supportsContinuous,
            heldObjectsIntact: judge.heldObjectsIntact,
            clothingLogoIntact: judge.clothingLogoIntact,
            backgroundLinesOK: judge.backgroundLinesOK,
            occlusionFillOK: judge.occlusionFillOK,
            lightingShadowOK: judge.lightingShadowOK,
            poseChanged: judge.poseChanged,
            poseImproved: judge.poseImproved,
            confidence: judge.confidence,
            rejectReasons: uniqueReasons
        )
    }
}

/// 驗收者可用的具體硬拒原因（有限 enum 詞表）。
public enum PoseJudgeRejectReason: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case identityChanged = "identity_changed"
    case expressionDrift = "expression_drift"
    case gazeDrift = "gaze_drift"
    case bodyShapeChanged = "body_shape_changed"
    case proportionDistortion = "proportion_distortion"
    case handsMalformed = "hands_malformed"
    case feetFloating = "feet_floating"
    case supportBroken = "support_broken"
    case heldObjectDistorted = "held_object_distorted"
    case clothingLogoDistorted = "clothing_logo_distorted"
    case backgroundWarped = "background_warped"
    case occlusionFillArtifact = "occlusion_fill_artifact"
    case lightingShadowMismatch = "lighting_shadow_mismatch"
    case poseUnchanged = "pose_unchanged"
    case poseNotImproved = "pose_not_improved"
    case lowConfidence = "low_confidence"
}

/// 驗收者對單一候選回圖與原相比較後的結構化檢查結果 DTO。
public struct PoseJudge: Codable, Equatable, Sendable {
    public let identitySame: Bool
    public let expressionSame: Bool
    public let gazeSame: Bool
    public let bodyShapeSame: Bool
    public let headBodyRatioOK: Bool
    public let handsOK: Bool
    public let feetGrounded: Bool
    public let supportsContinuous: Bool
    public let heldObjectsIntact: Bool
    public let clothingLogoIntact: Bool
    public let backgroundLinesOK: Bool
    public let occlusionFillOK: Bool
    public let lightingShadowOK: Bool
    public let poseChanged: Bool
    public let poseImproved: Bool
    public let confidence: Double
    public let rejectReasons: [PoseJudgeRejectReason]

    public init(
        identitySame: Bool,
        expressionSame: Bool,
        gazeSame: Bool,
        bodyShapeSame: Bool,
        headBodyRatioOK: Bool,
        handsOK: Bool,
        feetGrounded: Bool,
        supportsContinuous: Bool,
        heldObjectsIntact: Bool,
        clothingLogoIntact: Bool,
        backgroundLinesOK: Bool,
        occlusionFillOK: Bool,
        lightingShadowOK: Bool,
        poseChanged: Bool,
        poseImproved: Bool,
        confidence: Double,
        rejectReasons: [PoseJudgeRejectReason]
    ) {
        self.identitySame = identitySame
        self.expressionSame = expressionSame
        self.gazeSame = gazeSame
        self.bodyShapeSame = bodyShapeSame
        self.headBodyRatioOK = headBodyRatioOK
        self.handsOK = handsOK
        self.feetGrounded = feetGrounded
        self.supportsContinuous = supportsContinuous
        self.heldObjectsIntact = heldObjectsIntact
        self.clothingLogoIntact = clothingLogoIntact
        self.backgroundLinesOK = backgroundLinesOK
        self.occlusionFillOK = occlusionFillOK
        self.lightingShadowOK = lightingShadowOK
        self.poseChanged = poseChanged
        self.poseImproved = poseImproved
        self.confidence = confidence
        self.rejectReasons = rejectReasons
    }

    /// 全部保真、支撐與場景一致性硬性檢查是否全數通過（不含 `pose_changed`／`pose_improved`，便於不同檔位依規則判斷）。
    public var passesFidelityChecks: Bool {
        identitySame &&
        expressionSame &&
        gazeSame &&
        bodyShapeSame &&
        headBodyRatioOK &&
        handsOK &&
        feetGrounded &&
        supportsContinuous &&
        heldObjectsIntact &&
        clothingLogoIntact &&
        backgroundLinesOK &&
        occlusionFillOK &&
        lightingShadowOK
    }

    /// 13 項保真檢查加上 `pose_changed` 與 `pose_improved` 的啟發式通過率（僅作硬拒後參考排序，非臨床或美學認證）。
    public var heuristicPassFraction: Double {
        let flags = [
            identitySame,
            expressionSame,
            gazeSame,
            bodyShapeSame,
            headBodyRatioOK,
            handsOK,
            feetGrounded,
            supportsContinuous,
            heldObjectsIntact,
            clothingLogoIntact,
            backgroundLinesOK,
            occlusionFillOK,
            lightingShadowOK,
            poseChanged,
            poseImproved
        ]
        let passed = flags.filter { $0 }.count
        return Double(passed) / Double(flags.count)
    }

    enum CodingKeys: String, CodingKey {
        case identitySame = "identity_same"
        case expressionSame = "expression_same"
        case gazeSame = "gaze_same"
        case bodyShapeSame = "body_shape_same"
        case headBodyRatioOK = "head_body_ratio_ok"
        case handsOK = "hands_ok"
        case feetGrounded = "feet_grounded"
        case supportsContinuous = "supports_continuous"
        case heldObjectsIntact = "held_objects_intact"
        case clothingLogoIntact = "clothing_logo_intact"
        case backgroundLinesOK = "background_lines_ok"
        case occlusionFillOK = "occlusion_fill_ok"
        case lightingShadowOK = "lighting_shadow_ok"
        case poseChanged = "pose_changed"
        case poseImproved = "pose_improved"
        case confidence
        case rejectReasons = "reject_reasons"
    }
}

public enum PoseJudgeValidationError: Error, Equatable, Sendable {
    case invalidEncoding
    case confidenceOutOfRange(Double)
}
