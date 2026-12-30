import Foundation

/// How spend and tokens are written, in the app and its widgets.
enum UsageFormat {
    static func cost(_ value: Double, unpricedTokens: Int64?) -> String {
        let unpriced = (unpricedTokens ?? 0) > 0
        if unpriced && value <= 0 { return "—" }
        let base = usd(value)
        return unpriced ? "\(base)+" : base
    }

    static func usd(_ value: Double) -> String {
        if value < 0.01 && value > 0 { return "<$0.01" }
        return String(format: "$%.2f", value)
    }

    static func tokens(_ count: Int64) -> String {
        if count >= 1_000_000 { return String(format: "%.1fM", Double(count) / 1_000_000) }
        if count >= 1_000 { return String(format: "%.1fk", Double(count) / 1_000) }
        return "\(count)"
    }

    static func turns(_ count: Int) -> String { count == 1 ? "1 turn" : "\(count) turns" }

    static func barFraction(cost: Double, tokens: Int64, peakCost: Double, peakTokens: Int64, useTokens: Bool) -> Double {
        if useTokens {
            let ratio = peakTokens > 0 ? Double(tokens) / Double(peakTokens) : 0
            return max(tokens > 0 ? 0.08 : 0.03, ratio)
        }
        let ratio = peakCost > 0 ? cost / peakCost : 0
        return max(cost > 0 ? 0.08 : 0.03, ratio)
    }
}
