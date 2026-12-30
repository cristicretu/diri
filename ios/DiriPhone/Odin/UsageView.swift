import SwiftUI

/// Spend and tokens from the paired Mac (`GET /api/usage`), and the accounts
/// they are spent with.
struct UsageView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var summary: DiriClient.UsageSummary?
    @State private var problem: String?
    @State private var accounts: DiriClient.AccountList?

    static func title(_ model: AppModel) -> String {
        model.liveFeatures.contains("accounts") ? "Usage and accounts" : "Usage"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(Self.title(model))
                    .foregroundStyle(Tokens.Ink.primary)
                Spacer()
                Button { dismiss() } label: {
                    Image(uiImage: OdinIcon.close.image(15))
                        .foregroundStyle(Tokens.Ink.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }
            .font(Font(Odin.font(13.5, .medium)))
            .padding(.leading, 20)
            .padding(.trailing, 8)
            .frame(height: 54)
            .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }

            ScrollView {
                if let summary {
                    content(summary)
                } else if let problem {
                    Text("Can’t load usage. \(problem)")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(Tokens.Ink.tertiary)
                        .frame(maxWidth: .infinity)
                        .padding(32)
                    accountsSection
                }
            }
            .overlay {
                if summary == nil, problem == nil {
                    ProgressView()
                }
            }
        }
        .background(Color(uiColor: Odin.Ink.surface1).ignoresSafeArea())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("usage-sheet")
        .task { await load() }
    }

    @ViewBuilder
    private func content(_ data: DiriClient.UsageSummary) -> some View {
        let todayTokens = data.today.totalTokens
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Today")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Tokens.Ink.tertiary)
                Text(Self.formatBucketCost(data.today.costUsd, unpricedTokens: data.today.unpricedTokens))
                    .font(.system(size: 32, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Tokens.Ink.primary)
                HStack(spacing: 6) {
                    Text(data.today.turns == 1 ? "1 turn" : "\(data.today.turns) turns")
                    Text("·")
                    Text("\(formatTokens(todayTokens)) tokens")
                    if data.today.cacheSavingsUsd >= 0.01 {
                        Text("·")
                        Text("\(formatUSD(data.today.cacheSavingsUsd)) cached")
                    }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(Tokens.Ink.tertiary)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }

            if !data.days.isEmpty {
                weekStrip(data.days)
            }

            accountsSection

            if !data.providers.isEmpty {
                sectionHeader("By agent")
                ForEach(data.providers) { provider in
                    HStack(spacing: 10) {
                        if let logo = OdinLogo(kind: provider.id) {
                            Image(uiImage: logo.image(15))
                                .renderingMode(.template)
                                .foregroundStyle(Color(uiColor: logo.tint))
                                .frame(width: 18)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(provider.name)
                                .font(.subheadline)
                                .foregroundStyle(Tokens.Ink.primary)
                            Text("\(provider.turns == 1 ? "1 turn" : "\(provider.turns) turns") · \(formatTokens(provider.tokens)) tokens")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(Tokens.Ink.tertiary)
                        }
                        Spacer(minLength: 12)
                        Text(Self.formatBucketCost(provider.costUsd, unpricedTokens: provider.unpricedTokens))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle((provider.unpricedTokens ?? 0) > 0 && provider.costUsd <= 0 ? Tokens.Ink.tertiary : Tokens.Ink.primary)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 11)
                    .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
                }
            }

            if !data.models.isEmpty {
                sectionHeader("By model")
                ForEach(data.models) { row in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.name)
                                .font(.subheadline)
                                .foregroundStyle(Tokens.Ink.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text("\(row.turns == 1 ? "1 turn" : "\(row.turns) turns") · \(formatTokens(row.tokens)) tokens")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(Tokens.Ink.tertiary)
                        }
                        Spacer(minLength: 12)
                        Text(Self.formatBucketCost(row.costUsd, unpricedTokens: row.unpricedTokens))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle((row.unpricedTokens ?? 0) > 0 && row.costUsd <= 0 ? Tokens.Ink.tertiary : Tokens.Ink.primary)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 11)
                    .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
                }
            }

            if data.providers.isEmpty && data.models.isEmpty {
                Text("No usage recorded today")
                    .font(.subheadline)
                    .foregroundStyle(Tokens.Ink.tertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
            }
        }
    }

    private func weekStrip(_ days: [DiriClient.UsageSummary.Day]) -> some View {
        let peakCost = days.map(\.costUsd).max() ?? 0
        let peakTokens = days.map(\.tokens).max() ?? 0
        let useTokens = peakCost <= 0 && peakTokens > 0
        let weekTotal = days.reduce(0) { $0 + $1.costUsd }
        let weekUnpriced = days.reduce(Int64(0)) { $0 + ($1.unpricedTokens ?? 0) }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Last \(days.count) days")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Tokens.Ink.tertiary)
                Spacer()
                Text(Self.formatBucketCost(weekTotal, unpricedTokens: weekUnpriced))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Tokens.Ink.secondary)
            }
            HStack(alignment: .bottom, spacing: 8) {
                ForEach(Array(days.enumerated()), id: \.offset) { index, day in
                    let isToday = index == days.count - 1
                    let fraction = Self.barFraction(day: day, peakCost: peakCost, peakTokens: peakTokens, useTokens: useTokens)
                    VStack(spacing: 6) {
                        ZStack(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color(uiColor: Odin.Ink.surface2))
                                .frame(height: 54)
                            RoundedRectangle(cornerRadius: 4)
                                .fill(isToday ? Tokens.Ink.primary : Tokens.Ink.secondary.opacity(0.45))
                                .frame(height: 54 * fraction)
                        }
                        Text(weekdayLabel(day.dayUnix))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(isToday ? Tokens.Ink.primary : Tokens.Ink.tertiary)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
    }

    @ViewBuilder
    private var accountsSection: some View {
        if let list = Binding($accounts) {
            sectionHeader("Accounts")
            AccountsSection(list: list)
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.medium))
            .foregroundStyle(Tokens.Ink.tertiary)
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 6)
    }

    private func load() async {
        // Both before either shows, so nothing moves under a finger.
        async let known = model.liveFeatures.contains("accounts") ? try? model.accountsClient().accounts() : nil
        do {
            let usage = try await model.usage()
            accounts = await known
            summary = usage
        } catch {
            accounts = await known
            problem = error.localizedDescription
        }
    }

    static func formatBucketCost(_ value: Double, unpricedTokens: Int64?) -> String {
        let unpriced = (unpricedTokens ?? 0) > 0
        if unpriced && value <= 0 { return "—" }
        let base = formatUSD(value)
        return unpriced ? "\(base)+" : base
    }

    static func barFraction(day: DiriClient.UsageSummary.Day, peakCost: Double, peakTokens: Int64, useTokens: Bool) -> Double {
        if useTokens {
            let ratio = peakTokens > 0 ? Double(day.tokens) / Double(peakTokens) : 0
            return max(day.tokens > 0 ? 0.08 : 0.03, ratio)
        }
        let ratio = peakCost > 0 ? day.costUsd / peakCost : 0
        return max(day.costUsd > 0 ? 0.08 : 0.03, ratio)
    }

    private static func formatUSD(_ value: Double) -> String {
        if value < 0.01 && value > 0 { return "<$0.01" }
        return String(format: "$%.2f", value)
    }

    private func formatUSD(_ value: Double) -> String { Self.formatUSD(value) }

    private func formatTokens(_ count: Int64) -> String {
        if count >= 1_000_000 { return String(format: "%.1fM", Double(count) / 1_000_000) }
        if count >= 1_000 { return String(format: "%.1fk", Double(count) / 1_000) }
        return "\(count)"
    }

    private func weekdayLabel(_ unix: Double) -> String {
        let date = Date(timeIntervalSince1970: unix)
        let formatter = DateFormatter()
        formatter.dateFormat = "E"
        return String(formatter.string(from: date).prefix(1))
    }
}
