import SwiftUI
import WidgetKit

@main
struct DiriWidgets: WidgetBundle {
    var body: some Widget {
        SessionsWidget()
        UsageWidget()
        VoiceWidget()
    }
}

/// The pairings, or nil while the keychain can't be read: after a restart
/// and before the first unlock. That isn't "no Mac".
private func pairings() -> [Gateway]? {
    let store = SharedKeychain(), found = SharedPairing.gateways(from: store)
    return found.isEmpty && store.holds(GatewayStore.listAccount) == nil ? nil : found
}

// MARK: - Sessions

struct SessionsEntry: TimelineEntry {
    var date: Date
    var content: SessionsContent
}

struct SessionsProvider: TimelineProvider {
    private static let memory = "sessions.json"

    func placeholder(in context: Context) -> SessionsEntry { .init(date: .now, content: .example) }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (SessionsEntry) -> Void) {
        // The gallery shows what a widget looks like, also to someone new.
        if context.isPreview { return completion(.init(date: .now, content: .example)) }
        Task { completion(await plan().entries.first ?? .init(date: .now, content: .init(kind: .unreachable))) }
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<SessionsEntry>) -> Void) {
        Task {
            let (entries, next) = await plan()
            completion(Timeline(entries: entries, policy: .after(next)))
        }
    }

    private func plan() async -> (entries: [SessionsEntry], next: Date) {
        guard let gateways = pairings() else {
            return ([.init(date: .now, content: .init(kind: .unreachable))], .now.addingTimeInterval(15 * 60))
        }
        let answers = await WidgetFetch.sessions(gateways)
        let plan = SessionsTimeline.plan(gateways, answers, last: WidgetMemory.own.read(SessionsSnapshot.self, Self.memory), now: .now)
        WidgetMemory.own.write(plan.keep, Self.memory)
        return (plan.moments.map { .init(date: $0.date, content: $0.content) }, plan.next)
    }
}

struct SessionsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "sessions", provider: SessionsProvider()) { SessionsWidgetView(content: $0.content) }
            .configurationDisplayName("Sessions")
            .description("What needs you, what finished and what is working.")
            .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .accessoryRectangular, .accessoryCircular, .accessoryInline])
    }
}

// MARK: - Usage

struct UsageEntry: TimelineEntry {
    var date: Date
    var content: UsageContent
}

struct UsageProvider: TimelineProvider {
    private static let memory = "usage.json"

    func placeholder(in context: Context) -> UsageEntry { .init(date: .now, content: .example) }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (UsageEntry) -> Void) {
        if context.isPreview { return completion(.init(date: .now, content: .example)) }
        Task { completion(await plan().entries.first ?? .init(date: .now, content: .init(kind: .unreachable))) }
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<UsageEntry>) -> Void) {
        Task {
            let (entries, next) = await plan()
            completion(Timeline(entries: entries, policy: .after(next)))
        }
    }

    private func plan() async -> (entries: [UsageEntry], next: Date) {
        guard let gateways = pairings() else {
            return ([.init(date: .now, content: .init(kind: .unreachable))], .now.addingTimeInterval(15 * 60))
        }
        let answer = await WidgetFetch.usage(gateways)
        let plan = UsageTimeline.plan(gateways, answer, last: WidgetMemory.own.read(UsageSnapshot.self, Self.memory), now: .now)
        WidgetMemory.own.write(plan.keep, Self.memory)
        return (plan.moments.map { .init(date: $0.date, content: $0.content) }, plan.next)
    }
}

struct UsageWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "usage", provider: UsageProvider()) { UsageWidgetView(content: $0.content) }
            .configurationDisplayName("Usage")
            .description("What your agents spent today and in the last days.")
            .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular, .accessoryInline])
    }
}
