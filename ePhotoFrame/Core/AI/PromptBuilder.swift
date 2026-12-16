import Foundation

/// 根據單一步驟建立 Gemini prompt；自然修姿明確限制只調整肩膊以下並完整保留頭面、構圖與視角。
public enum PromptBuilder {
    public static let version = 4

    public static func buildPrompt(for step: EnhancementStep) -> String {
        let header: String
        switch step {
        case .quality, .expand:
            header = "請以自然真實的攝影風格處理這張相片，保持原有光線與人物／景物真實感。"
        case .pose:
            header = "請以自然真實的攝影風格處理這張相片，保持原有構圖、視角、光線與人物／景物真實感，並完整保留現有畫幅比例。"
        }

        guard let bullet = stepInstructionLine(for: step) else {
            return header
        }
        return [header, bullet].joined(separator: "\n")
    }

    private static func stepInstructionLine(for step: EnhancementStep) -> String? {
        switch step {
        case .quality:
            return "• 畫質修復：降噪提升清晰，保持自然，避免過度平滑或失真，並維持原有構圖與畫幅比例。"
        case .expand:
            return "• 智能擴圖：自然延伸背景至 4:3，保留完整主體並無縫補齊邊緣，同時保持原有清晰細節與主體原貌。"
        case .pose(let styles):
            guard let poseInstruction = buildPoseInstruction(for: styles) else {
                return nil
            }
            return "• 自然修姿：\(poseInstruction)"
        }
    }

    private static func buildPoseInstruction(for styles: Set<PoseStyle>) -> String? {
        guard !styles.isEmpty else { return nil }

        let hasSlim = styles.contains(.slim)
        let hasPosture = styles.contains(.posture)
        let hasSculpt = styles.contains(.sculpt)
        let hasArrange = styles.contains(.arrange)

        var clauses: [String] = []

        if hasPosture {
            if hasSlim || hasSculpt {
                clauses.append("矯正肩膊以下體姿，改善寒背、圓肩及站姿")
            } else {
                clauses.append("矯正肩膊以下體姿，改善寒背、圓肩及站姿，並保持原有身形體型")
            }
        }

        if hasSlim && hasSculpt {
            clauses.append("只調整肩膊以下，以明顯修身強度修飾身形（勿疊加過度），自然挺身並收緊腰腹，同時修飾手臂及腿部線條，令腰線更俐落、腿部更修長，呈現自然可信的時尚人像比例")
        } else if hasSculpt {
            clauses.append("只調整肩膊以下，明顯修身，令腰線更俐落、腿部更修長，呈現時尚人像比例，效果仍要自然可信")
        } else if hasSlim {
            clauses.append("只調整肩膊以下，自然顯瘦，自然挺身、適度收緊腰腹，修飾手臂及腿部線條")
        }

        if hasArrange {
            clauses.append("只調整肩膊以下，優化擺姿，改善手腳位置及重心，同時保留場景構圖、原有視角和動作意圖")
        }

        clauses.append("只調整肩膊以下的畫面可見部位；完整保留原有構圖、視角、畫幅、頭、臉、頸、五官、髮型、表情、人物身份、背景及衣著不變，確保手指與肢體結構合理自然，背景不得扭曲")

        return clauses.joined(separator: "；") + "。"
    }
}
