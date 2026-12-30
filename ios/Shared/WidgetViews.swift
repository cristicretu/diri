import SwiftUI
import WidgetKit

// In `Shared` so the app's tests can draw them; the app shows none of them.

extension SessionsSnapshot.State {
    var color: Color {
        switch self {
        case .needsYou: Tokens.Ink.attention
        case .failed: Tokens.Ink.danger
        case .finished: Tokens.Ink.fresh
        case .working: Tokens.Ink.tertiary
        }
    }
}

// MARK: - Sessions

struct SessionsWidgetView: View {
    let content: SessionsContent
    @Environment(\.widgetFamily) private var environmentFamily
    /// Set by tests, which have no widget around the view.
    var family: WidgetFamily?

    private var size: WidgetFamily { family ?? environmentFamily }

    var body: some View {
        Group {
            switch size {
            case .accessoryInline: Text(content.oneLine)
            case .accessoryCircular: circular
            case .accessoryRectangular: rectangular
            case .systemSmall: small
            default: list(size == .systemLarge ? 8 : 3)
            }
        }
        .containerBackground(for: .widget) { Tokens.Ink.background }
        .widgetURL(tap)
    }

    /// The small ones open what is on top; the others have a link per row.
    private var tap: URL? { content.rows.first.flatMap { OutsideLink.session($0.id) } }

    private func note(_ words: String) -> some View {
        Text(words).font(.footnote).foregroundStyle(Tokens.Ink.secondary)
    }

    @ViewBuilder private var footer: some View {
        if let footer = content.footer {
            Text(footer).font(.caption2).foregroundStyle(Tokens.Ink.tertiary).lineLimit(1).minimumScaleFactor(0.8)
        }
    }

    private var small: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let plain = content.plain {
                note(plain).minimumScaleFactor(0.8)
            } else {
                Text(content.headline)
                    .font(.headline)
                    .foregroundStyle(content.loudest == .needsYou ? Tokens.Ink.attention : Tokens.Ink.primary)
                    .widgetAccentable()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                ForEach(content.headlined.prefix(content.rest == nil || content.footer == nil ? 3 : 2)) { row in
                    Text(row.title).font(.footnote).foregroundStyle(Tokens.Ink.secondary).lineLimit(1).privacySensitive()
                }
                if let rest = content.rest {
                    Text(rest).font(.caption).foregroundStyle(Tokens.Ink.tertiary).lineLimit(1).minimumScaleFactor(0.7)
                }
            }
            Spacer(minLength: 0)
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .combine)
    }

    /// As many rows as fit at the text size chosen on this iPhone.
    private func list(_ most: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let plain = content.plain {
                note(plain)
            } else {
                ViewThatFits(in: .vertical) {
                    ForEach((1 ... most).reversed(), id: \.self) { rows($0) }
                }
            }
            Spacer(minLength: 0)
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func rows(_ count: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(content.rows.prefix(count)) { row in
                if let url = OutsideLink.session(row.id) { Link(destination: url) { line(row) } } else { line(row) }
            }
        }
    }

    private func line(_ row: SessionsSnapshot.Row) -> some View {
        HStack(spacing: 9) {
            AgentMark(kind: row.kind, size: 16)
            VStack(alignment: .leading, spacing: 0) {
                Text(row.title).font(.subheadline).foregroundStyle(Tokens.Ink.primary).lineLimit(1)
                Text(row.project).font(.caption2).foregroundStyle(Tokens.Ink.tertiary).lineLimit(1)
            }
            .privacySensitive()
            Spacer(minLength: 6)
            Text(row.state.words)
                .font(.caption)
                .foregroundStyle(row.state == .finished ? Tokens.Ink.secondary : row.state.color)
                .widgetAccentable(row.state == .needsYou)
                .fixedSize()
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    // MARK: Lock Screen

    private var rectangular: some View {
        VStack(alignment: .leading, spacing: 1) {
            if let plain = content.plain {
                Text(plain).font(.caption).lineLimit(3)
            } else {
                Text(content.headline).font(.headline).widgetAccentable().lineLimit(1)
                ForEach(content.headlined.prefix(content.footer == nil && content.rest == nil ? 2 : 1)) { row in
                    Text(row.title).font(.caption).foregroundStyle(.secondary).lineLimit(1).privacySensitive()
                }
                if content.footer == nil, let rest = content.rest { Text(rest).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            if let footer = content.footer { Text(footer).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var circular: some View {
        let loud = content.loudest
        return ZStack {
            AccessoryWidgetBackground()
            if content.kind == .sessions {
                VStack(spacing: -1) {
                    Text("\(loud.flatMap { content.counts[$0] } ?? 0)").font(.title2.weight(.semibold)).widgetAccentable()
                    Text(Self.short(loud)).font(.system(size: 9)).lineLimit(1).minimumScaleFactor(0.7)
                }
                .padding(4)
                // An old number without its age would be taken for now's.
                .opacity(content.age == nil ? 1 : 0.4)
            } else {
                Image(systemName: "desktopcomputer.trianglebadge.exclamationmark").font(.title3)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([content.kind == .sessions ? content.headline : content.plain, content.footer].compactMap { $0 }.joined(separator: ", "))
    }

    private static func short(_ state: SessionsSnapshot.State?) -> String {
        switch state {
        case .needsYou: "waiting"
        case .failed: "failed"
        case .finished: "done"
        default: "working"
        }
    }
}

// MARK: - Usage

struct UsageWidgetView: View {
    let content: UsageContent
    @Environment(\.widgetFamily) private var environmentFamily
    var family: WidgetFamily?

    private var size: WidgetFamily { family ?? environmentFamily }

    var body: some View {
        Group {
            if case let .usage(usage) = content.kind { spent(usage) } else { plain }
        }
        .containerBackground(for: .widget) { Tokens.Ink.background }
        .widgetURL(OutsideLink.usageURL)
    }

    private var onLockScreen: Bool { size == .accessoryRectangular || size == .accessoryInline }

    private var plain: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(content.plain ?? "").font(onLockScreen ? .caption : .footnote).foregroundStyle(onLockScreen ? .primary : Tokens.Ink.secondary)
            if size != .accessoryInline {
                if !onLockScreen { Spacer(minLength: 0) }
                footer
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: onLockScreen ? .leading : .topLeading)
    }

    @ViewBuilder private var footer: some View {
        if let footer = content.footer {
            Text(footer).font(.caption2).foregroundStyle(onLockScreen ? .secondary : Tokens.Ink.tertiary).lineLimit(1).minimumScaleFactor(0.8)
        }
    }

    @ViewBuilder private func spent(_ usage: UsageSnapshot) -> some View {
        let cost = UsageFormat.cost(usage.cost, unpricedTokens: usage.unpriced), turns = UsageFormat.turns(usage.turns)
        switch size {
        case .accessoryInline: Text("\(cost) \(content.day.lowercased())")
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 1) {
                Text(content.day).font(.caption).foregroundStyle(.secondary)
                Text(cost).font(.headline).widgetAccentable()
                if content.footer == nil { Text(turns).font(.caption).foregroundStyle(.secondary) } else { footer }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        case .systemMedium:
            HStack(alignment: .top, spacing: 20) {
                today(usage, cost, turns)
                if usage.days.count > 1 { UsageBars(days: usage.days).frame(maxWidth: .infinity) }
            }
        default: today(usage, cost, turns)
        }
    }

    private func today(_ usage: UsageSnapshot, _ cost: String, _ turns: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(content.day).font(.caption.weight(.medium)).foregroundStyle(Tokens.Ink.tertiary)
            Text(cost)
                .font(.system(.title, weight: .semibold).monospacedDigit())
                .foregroundStyle(Tokens.Ink.primary)
                .widgetAccentable()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(turns).font(.caption).foregroundStyle(Tokens.Ink.tertiary)
            Text("\(UsageFormat.tokens(usage.tokens)) tokens").font(.caption).foregroundStyle(Tokens.Ink.tertiary)
            Spacer(minLength: 0)
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .combine)
    }
}

/// The days of the Usage page's strip, each as tall as what it cost.
private struct UsageBars: View {
    let days: [UsageSnapshot.Day]

    var body: some View {
        let peakCost = days.map(\.cost).max() ?? 0, peakTokens = days.map(\.tokens).max() ?? 0
        let total = UsageFormat.cost(days.reduce(0) { $0 + $1.cost }, unpricedTokens: days.reduce(0) { $0 + $1.unpriced })
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Last \(days.count) days").foregroundStyle(Tokens.Ink.tertiary)
                Spacer(minLength: 4)
                Text(total).monospacedDigit().foregroundStyle(Tokens.Ink.secondary)
            }
            .font(.caption)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            HStack(alignment: .bottom, spacing: 6) {
                ForEach(Array(days.enumerated()), id: \.offset) { index, day in
                    let last = index == days.count - 1
                    let part = UsageFormat.barFraction(cost: day.cost, tokens: day.tokens, peakCost: peakCost, peakTokens: peakTokens, useTokens: peakCost <= 0 && peakTokens > 0)
                    VStack(spacing: 4) {
                        GeometryReader { room in
                            RoundedRectangle(cornerRadius: 3)
                                .fill(last ? Tokens.Ink.primary : Tokens.Ink.secondary.opacity(0.45))
                                .frame(height: room.size.height * part)
                                .frame(maxHeight: .infinity, alignment: .bottom)
                        }
                        Text(Date(timeIntervalSince1970: day.at).formatted(.dateTime.weekday(.narrow)))
                            .font(.caption2)
                            .foregroundStyle(last ? Tokens.Ink.primary : Tokens.Ink.tertiary)
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Last \(days.count) days, \(total)")
    }
}

// MARK: - In the gallery

extension SessionsContent {
    static let example = SessionsContent(kind: .sessions, rows: [
        .init(id: "example-1", title: "Send each receipt once", project: "storefront", kind: "claude-code", state: .needsYou, at: 3),
        .init(id: "example-2", title: "Dim bright photos", project: "reader", kind: "codex", state: .finished, at: 2),
        .init(id: "example-3", title: "Update the billing tests", project: "storefront", kind: "claude-code", state: .working, at: 1),
    ], counts: [.needsYou: 1, .finished: 1, .working: 1])
}

extension UsageContent {
    static let example = UsageContent(kind: .usage(UsageSnapshot(gateway: "example", cost: 6.4, tokens: 8_200_000, turns: 31,
                                                                 costs: [3.1, 7.8, 5.2, 0.9, 0, 4.6, 6.4])))
}

extension UsageSnapshot {
    init(gateway: String, cost: Double, tokens: Int64, turns: Int, costs: [Double], unpriced: Int64 = 0, now: Date = .now) {
        (self.gateway, at, self.cost, self.unpriced, self.tokens, self.turns) = (gateway, now, cost, unpriced, tokens, turns)
        days = costs.enumerated().map { index, cost in
            Day(at: now.timeIntervalSince1970 - Double(costs.count - 1 - index) * 86400, cost: cost, tokens: Int64(cost * 1_000_000), unpriced: 0)
        }
    }
}
