import SwiftUI

/// 模型 id 的展示归一：短名 + 配色
enum ModelDisplay {
    /// claude-opus-5 / opus[1m] / claude-fable-5 → Opus / Opus / Fable
    static func simplify(_ modelId: String) -> String {
        let lower = modelId.lowercased()
        if lower.contains("opus") { return "Opus" }
        if lower.contains("fable") { return "Fable" }
        if lower.contains("sonnet") { return "Sonnet" }
        if lower.contains("haiku") { return "Haiku" }
        if lower.contains("glm") { return "GLM" }
        return modelId
    }

    static func color(for shortName: String) -> Color {
        switch shortName {
        case "Opus": return .purple
        case "Fable": return .orange
        case "Sonnet": return .blue
        case "Haiku": return .cyan
        case "GLM": return .green
        default: return .gray
        }
    }
}
