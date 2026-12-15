import Foundation

/// 根據實際啟用的修圖項目組合 Gemini prompt，只包含未略過的項目。
public enum PromptBuilder {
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

        if options.pose {
            lines.append("• 自然修姿：只微調肩頸姿勢，保持身份、臉孔同體型。")
        }

        return lines.joined(separator: "\n")
    }
}
