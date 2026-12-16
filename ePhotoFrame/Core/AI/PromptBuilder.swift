import Foundation

/// 根據實際啟用的修圖項目組合 Gemini prompt，只包含未略過的項目。
public enum PromptBuilder {
    public static let version = 2

    public static func buildPrompt(for options: EnhancementOptions) -> String {
        var lines: [String] = [
            "請以自然真實的攝影風格處理這張相片，保持原有光線與人物／景物真實感。"
        ]

        if options.quality {
            lines.append("• 畫質修復：降噪提升清晰，保持自然，避免過度平滑或失真。")
        }

        if options.expand {
            lines.append("• 智能擴圖：自然延伸背景至 4:3，保留完整主體並無縫補齊邊緣。")
        }

        if let poseInstruction = buildPoseInstruction(for: options.activePoseStyles) {
            lines.append("• 自然修姿：\(poseInstruction)")
        }

        return lines.joined(separator: "\n")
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
                clauses.append("矯正體姿，改善寒背、圓肩、頭前傾及站姿")
            } else {
                clauses.append("矯正體姿，改善寒背、圓肩、頭前傾及站姿，並保持原有身形體型")
            }
        }

        if hasSlim && hasSculpt {
            clauses.append("以明顯修身強度修飾身形（勿疊加過度），自然挺身並收緊腰腹，同時修飾手臂及腿部線條，令腰線更俐落、腿部更修長，呈現自然可信的時尚人像比例")
        } else if hasSculpt {
            clauses.append("明顯修身，令腰線更俐落、腿部更修長，呈現時尚人像比例，效果仍要自然可信")
        } else if hasSlim {
            clauses.append("自然顯瘦，自然挺身、適度收緊腰腹，修飾手臂及腿部線條")
        }

        if hasArrange {
            clauses.append("優化擺姿，改善手腳位置、重心及拍照角度，同時保留場景構圖和動作意圖")
        }

        clauses.append("只處理畫面可見部位；保持人物身份、五官及衣物不變，確保手指與肢體結構合理自然，背景不得扭曲")

        return clauses.joined(separator: "；") + "。"
    }
}
