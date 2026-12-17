import Foundation

/// 已處理相片的來源標記，區分受保護的新修姿成果、同步接收版，以及舊版未受保護的本機修圖。
public enum ProcessedOrigin: Codable, Equatable, Hashable, Sendable {
    case protectedPose(signature: String)
    case received
    case legacyLocal
}

/// 用作比對受保護修姿版本是否符合目前設定與管線的輕量字串簽名（無需雜湊原圖）。
public enum ProtectedPoseSignature {
    public static func make(
        styles: Set<PoseStyle>,
        pipelineVersion: Int = EnhancementCoordinator.pipelineVersion,
        promptVersion: Int = PromptBuilder.version,
        model: String = GeminiImageClient.modelName,
        revision: String = GeminiImageClient.apiRevision
    ) -> String {
        let sortedStyles = styles.map(\.rawValue).sorted().joined(separator: "+")
        let styleComponent = sortedStyles.isEmpty ? "none" : sortedStyles
        return "pipeline=v\(pipelineVersion)|pose:\(styleComponent)|pv=\(promptVersion)|\(model)|\(revision)"
    }

    public static func make(
        intent: PoseIntent,
        pipelineVersion: Int = EnhancementCoordinator.pipelineVersion,
        plannerModel: String = GeminiStructuredClient.defaultModelName,
        planSchemaVersion: Int = PosePlanSchema.planSchemaVersion,
        editorPromptVersion: Int = PoseEditPromptBuilder.promptVersion,
        editorModel: String = GeminiImageClient.modelName,
        judgeSchemaVersion: Int = PoseJudgeSchema.judgeSchemaVersion,
        revision: String = GeminiImageClient.apiRevision
    ) -> String {
        "pipeline=v\(pipelineVersion)|intent=\(intent.rawValue)|planner=\(plannerModel):s\(planSchemaVersion)|epv=\(editorPromptVersion)|editor=\(editorModel)|judge=s\(judgeSchemaVersion)|\(revision)"
    }
}

/// 相片庫內的單張相片模型，原相與處理後版本分開記錄。
public struct Photo: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let createdAt: Date
    public var originalFilename: String
    public var processedFilename: String?
    public var processedFingerprint: String?
    public var processedOrigin: ProcessedOrigin?
    public var options: EnhancementOptions
    public var isCustomized: Bool

    public init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        originalFilename: String,
        processedFilename: String? = nil,
        processedFingerprint: String? = nil,
        processedOrigin: ProcessedOrigin? = nil,
        options: EnhancementOptions = .default,
        isCustomized: Bool = false
    ) {
        self.id = id
        self.createdAt = createdAt
        self.originalFilename = originalFilename
        self.processedFilename = processedFilename
        self.processedFingerprint = processedFingerprint
        self.processedOrigin = processedOrigin
        self.options = options
        self.isCustomized = isCustomized
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case createdAt
        case originalFilename
        case processedFilename
        case processedFingerprint
        case processedOrigin
        case options
        case isCustomized
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        originalFilename = try container.decode(String.self, forKey: .originalFilename)
        processedFilename = try container.decodeIfPresent(String.self, forKey: .processedFilename)
        processedFingerprint = try container.decodeIfPresent(String.self, forKey: .processedFingerprint)
        processedOrigin = try container.decodeIfPresent(ProcessedOrigin.self, forKey: .processedOrigin)
        options = try container.decode(EnhancementOptions.self, forKey: .options)
        isCustomized = try container.decode(Bool.self, forKey: .isCustomized)
    }

    public func hasMatchingProcessedVersion(for expectedFingerprint: String) -> Bool {
        processedFilename != nil && processedFingerprint == expectedFingerprint
    }

    /// 依據版本來源與目前設定回傳預設可自動採用的處理檔名（純字串比較，不讀磁碟亦不雜湊原圖）。
    public func defaultProcessedFilename(masterEnabled: Bool) -> String? {
        guard masterEnabled, let processedFilename, !processedFilename.isEmpty else {
            return nil
        }
        switch processedOrigin {
        case .received:
            return processedFilename
        case .protectedPose(let signature):
            if let activeIntent = options.activePoseIntent,
               signature == ProtectedPoseSignature.make(intent: activeIntent) {
                return processedFilename
            }
            if options.poseIntent == .posture {
                let activeStyles = options.activePoseStyles
                if !activeStyles.isEmpty,
                   signature == ProtectedPoseSignature.make(styles: activeStyles) {
                    return processedFilename
                }
            }
            return nil
        case .legacyLocal, .none:
            return nil
        }
    }
}
