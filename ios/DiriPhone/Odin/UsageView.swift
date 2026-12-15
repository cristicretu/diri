import SwiftUI

/// Read-only spend and token summary from the paired Mac (`GET /api/usage`).
struct UsageView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var summary: DiriClient.UsageSummary?
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Usage")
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
                }
            }
            .overlay {
                if let problem {
                    Text("Can’t load usage. \(problem)")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(Tokens.Ink.tertiary)
                        .padding(32)
                } else if summary == nil {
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
                Text(formatUSD(data.today.costUsd))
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
                        Text(formatUSD(provider.costUsd))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(Tokens.Ink.primary)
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
                        Text(formatUSD(row.costUsd))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(Tokens.Ink.primary)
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
        let peak = max(days.map(\.costUsd).max() ?? 0, 0.01)
        let weekTotal = days.reduce(0) { $0 + $1.costUsd }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Last \(days.count) days")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Tokens.Ink.tertiary)
                Spacer()
                Text(formatUSD(weekTotal))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Tokens.Ink.secondary)
            }
            HStack(alignment: .bottom, spacing: 8) {
                ForEach(Array(days.enumerated()), id: \.offset) { index, day in
                    let isToday = index == days.count - 1
                    let fraction = max(day.costUsd > 0 ? 0.08 : 0.03, day.costUsd / peak)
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

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.medium))
            .foregroundStyle(Tokens.Ink.tertiary)
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 6)
    }

    private func load() async {
        do {
            summary = try await model.usage()
        } catch {
            problem = error.localizedDescription
        }
    }

    private func formatUSD(_ value: Double) -> String {
        if value < 0.01 && value > 0 { return "<$0.01" }
        return String(format: "$%.2f", value)
    }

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
