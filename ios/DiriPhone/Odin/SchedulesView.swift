import SwiftUI

/// Scheduled, as in Diri on the Mac: what runs on its own, when it runs next
/// and how the last run went.
struct SchedulesView: View {
    /// A run's session was chosen.
    let onOpen: (String) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var store: ScheduleStore?
    @State private var making = false

    var body: some View {
        NavigationStack {
            Group {
                if let store { page(store) } else { Color.clear }
            }
            .background(Tokens.Ink.background.ignoresSafeArea())
            .navigationTitle("Scheduled")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(uiImage: OdinIcon.close.image(14)) }
                        .accessibilityLabel("Close")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { making = true } label: { Image(uiImage: OdinIcon.plus.image(15)) }
                        .accessibilityLabel("New schedule")
                        .accessibilityIdentifier("schedule-new")
                        .disabled(store?.list == nil)
                }
            }
            .navigationDestination(for: String.self) { id in
                if let store { ScheduleDetail(id: id, store: store, onOpen: onOpen) }
            }
        }
        .tint(Tokens.Ink.primary)
        .sheet(isPresented: $making) {
            if let store, let list = store.list { ScheduleEditor(store: store, list: list, schedule: nil).environment(model) }
        }
        .modifier(ScheduleQuestions(store: store))
        .task {
            let store = store ?? ScheduleStore { [model] in try model.requireLiveClient() }
            self.store = store
            while !Task.isCancelled {
                await store.load()
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("schedules-sheet")
    }

    @ViewBuilder
    private func page(_ store: ScheduleStore) -> some View {
        ScrollView {
            if let list = store.list {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !list.schedules.isEmpty, let zone = list.otherZone() {
                        ZoneNote(zone: zone).padding(.horizontal, 20).padding(.top, 12)
                    }
                    section("Active", list.active, store)
                    section("Paused", list.paused, store)
                }
                .padding(.bottom, 24)
                .animation(.easeOut(duration: 0.2), value: list.schedules.map(\.paused))
            }
        }
        .overlay {
            if let problem = store.problem {
                Text("Can’t load schedules. \(problem)")
                    .multilineTextAlignment(.center).foregroundStyle(Tokens.Ink.tertiary).padding(32)
            } else if store.list == nil {
                ProgressView()
            } else if store.list?.schedules.isEmpty == true {
                VStack(spacing: 16) {
                    Text("Nothing is scheduled.").foregroundStyle(Tokens.Ink.tertiary)
                    Button("New schedule") { making = true }.buttonStyle(CapsuleStyle())
                }
            }
        }
        .font(Font(Odin.font(Odin.body)))
    }

    @ViewBuilder
    private func section(_ title: String, _ schedules: [Schedule], _ store: ScheduleStore) -> some View {
        if !schedules.isEmpty {
            SectionTitle(title)
            ForEach(schedules) { schedule in
                HStack(spacing: 12) {
                    NavigationLink(value: schedule.id) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(schedule.name).font(Font(Odin.font(Odin.body))).foregroundStyle(Tokens.Ink.primary).lineLimit(2)
                            Text(schedule.rule).font(Font(Odin.font(Odin.caption))).foregroundStyle(Tokens.Ink.secondary)
                            state(of: schedule).font(Font(Odin.font(Odin.caption)))
                        }
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 12)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("schedule-\(schedule.id)")
                    Toggle(schedule.name, isOn: Binding { !schedule.paused } set: { on in
                        Haptics.play(.pick)
                        Task { await store.set(schedule, on: on) }
                    })
                    .labelsHidden()
                    .tint(Color(uiColor: Odin.Ink.running))
                    .accessibilityIdentifier("schedule-switch-\(schedule.id)")
                }
                .padding(.horizontal, 20)
                .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1).padding(.leading, 20) }
            }
        }
    }

    private func state(of schedule: Schedule) -> Text {
        var parts: [Text] = []
        if schedule.paused {
            if let note = schedule.note { parts.append(Text(note)) }
        } else if let next = schedule.next {
            parts.append(Text("Next run \(next)"))
        }
        if schedule.working == true {
            parts.append(Text("Working").foregroundStyle(Tokens.Ink.secondary))
        } else if let last = schedule.last {
            parts.append(Text(last).foregroundStyle(schedule.failed == true ? Color(uiColor: Odin.Ink.failed) : Tokens.Ink.tertiary))
        }
        guard let first = parts.first else { return Text(schedule.paused ? "Paused" : "It hasn’t run yet.").foregroundStyle(Tokens.Ink.tertiary) }
        return parts.dropFirst().reduce(first) { $0 + Text(" · ") + $1 }.foregroundStyle(Tokens.Ink.tertiary)
    }
}

/// One schedule: what it does, and its runs.
private struct ScheduleDetail: View {
    let id: String
    let store: ScheduleStore
    let onOpen: (String) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @State private var deleting = false
    /// The run whose session is being opened.
    @State private var opening: String?

    var body: some View {
        ScrollView {
            if let schedule = store.schedule(id) { content(schedule) }
        }
        .background(Tokens.Ink.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Edit") { editing = true }
                    .disabled(store.schedule(id) == nil)
                    .accessibilityIdentifier("schedule-edit")
            }
        }
        .sheet(isPresented: $editing) {
            if let list = store.list, let schedule = store.schedule(id) {
                ScheduleEditor(store: store, list: list, schedule: schedule).environment(model)
            }
        }
        .onChange(of: store.schedule(id) == nil) { _, gone in
            if gone { dismiss() } // deleted here, or on the Mac
        }
    }

    @ViewBuilder
    private func content(_ schedule: Schedule) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Text(schedule.name).font(Font(Odin.font(19, .medium))).foregroundStyle(Tokens.Ink.primary)
                    .accessibilityAddTraits(.isHeader)
                Text(schedule.prompt).font(Font(Odin.font(Odin.body))).foregroundStyle(Tokens.Ink.secondary).textSelection(.enabled)
                Button(schedule.working == true ? "Working" : "Run now") {
                    Haptics.play(.send)
                    Task { await store.run(schedule) }
                }
                .buttonStyle(CapsuleStyle())
                .disabled(schedule.working == true || store.starting.contains(schedule.id))
                .accessibilityIdentifier("schedule-run")
                .padding(.top, 6)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)

            Group {
                switchRow("Active", on: !schedule.paused, note: schedule.paused ? schedule.note : nil) { on in Task { await store.set(schedule, on: on) } }
                    .accessibilityIdentifier("schedule-active")
                ValueRow("When", schedule.rule, note: store.list?.otherZone().map(ZoneNote.words))
                if let next = schedule.next, !schedule.paused { ValueRow("Next run", next.prefix(1).uppercased() + next.dropFirst()) }
                ValueRow("Project", schedule.project ?? "None")
                ValueRow("Agent", schedule.agent ?? schedule.model)
                if let arguments = schedule.arguments { ValueRow("Arguments", arguments) }
                if let check = schedule.check { ValueRow("Pre-run check", check + (schedule.checkSeconds.map { " · \($0) s" } ?? "")) }
                if store.list?.canWake == true {
                    switchRow("Wake the Mac for each run", on: schedule.wakeMac,
                              note: schedule.wakeMac && store.list?.wakeReady == false ? "Runs wait until the Mac wakes." : nil) { on in Task { await store.set(schedule, wakes: on) } }
                }
            }
            .padding(.horizontal, 20)

            SectionTitle("Recent runs")
            if schedule.runs.isEmpty {
                Text("It hasn’t run yet.").font(Font(Odin.font(Odin.body))).foregroundStyle(Tokens.Ink.tertiary).padding(.horizontal, 20).padding(.vertical, 6)
            }
            ForEach(schedule.runs) { run in row(run, of: schedule) }

            Button("Delete", role: .destructive) { deleting = true }
                .buttonStyle(.plain)
                .font(Font(Odin.font(Odin.body)))
                .foregroundStyle(Color(uiColor: Odin.Ink.failed))
                .frame(maxWidth: .infinity, minHeight: 48)
                .contentShape(.rect)
                .padding(.vertical, 20)
                .accessibilityIdentifier("schedule-delete")
                .alert("Delete this schedule?", isPresented: $deleting) {
                    Button("Delete", role: .destructive) {
                        Task { if await store.delete(schedule) { Haptics.play(.light) } }
                    }
                    Button("Cancel", role: .cancel) {}
                }
        }
    }

    private func switchRow(_ title: String, on: Bool, note: String?, _ change: @escaping (Bool) -> Void) -> some View {
        Toggle(isOn: Binding { on } set: { Haptics.play(.pick); change($0) }) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Font(Odin.font(Odin.body))).foregroundStyle(Tokens.Ink.primary)
                if let note { Text(note).font(Font(Odin.font(Odin.caption))).foregroundStyle(Tokens.Ink.tertiary) }
            }
        }
        .tint(Color(uiColor: Odin.Ink.running))
        .padding(.vertical, 8)
        .frame(minHeight: 48)
        .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
    }

    @ViewBuilder
    private func row(_ run: Schedule.Run, of schedule: Schedule) -> some View {
        let words = HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(run.at ?? "").foregroundStyle(Tokens.Ink.primary)
                if let words = run.words {
                    Text(words).font(Font(Odin.font(Odin.caption))).lineLimit(4)
                        .foregroundStyle(run.failed ? Color(uiColor: Odin.Ink.failed) : Tokens.Ink.tertiary)
                }
            }
            Spacer(minLength: 0)
            if opening == run.id {
                ProgressView()
            } else if run.session != nil {
                Image(uiImage: OdinIcon.chevronRight.image(12)).foregroundStyle(Tokens.Ink.tertiary)
            }
        }
        .font(Font(Odin.font(Odin.body)))
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .frame(minHeight: 48)
        .contentShape(.rect)
        if let session = run.session {
            Button { open(run, session, of: schedule) } label: { words }
                .buttonStyle(.plain)
                .disabled(opening != nil)
                .accessibilityIdentifier("run-\(run.id)")
        } else {
            words.accessibilityElement(children: .combine)
        }
    }

    private func open(_ run: Schedule.Run, _ session: String, of schedule: Schedule) {
        opening = run.id
        Task {
            defer { opening = nil }
            await store.saw(run, of: schedule)
            do {
                onOpen(try await model.openRun(session))
            } catch {
                store.refusal = ScheduleStore.words(error)
            }
        }
    }
}

/// What the Mac said no to, and the question it asks about Diri 1.0.
private struct ScheduleQuestions: ViewModifier {
    let store: ScheduleStore?

    func body(content: Content) -> some View {
        content
            .alert("That didn’t work", isPresented: Binding { store?.refusal != nil } set: { if !$0 { store?.refusal = nil } }) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(store?.refusal ?? "")
            }
            .alert("“\(store?.inDiri1?.name ?? "")” is still on in Diri 1.0", isPresented: Binding { store?.inDiri1 != nil } set: { if !$0 { store?.inDiri1 = nil } }, presenting: store?.inDiri1) { schedule in
                Button("Turn on in both") { Task { await store?.set(schedule, on: true, both: true) } }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Turning it on here too runs each task twice.")
            }
    }
}

// MARK: - Small views

/// Whose clock the times are on, when the phone's says something else.
struct ZoneNote: View {
    let zone: String

    static func words(_ zone: String) -> String { "Times are your Mac’s: \(zone)." }

    var body: some View {
        Text(Self.words(zone))
            .font(Font(Odin.font(Odin.caption)))
            .foregroundStyle(Tokens.Ink.tertiary)
            .accessibilityIdentifier("schedule-zone")
    }
}

struct SectionTitle: View {
    private let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(Font(Odin.font(Odin.caption, .medium)))
            .foregroundStyle(Tokens.Ink.tertiary)
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A name and what it is set to; the value goes below when both don't fit.
private struct ValueRow: View {
    private let title: String, value: String, note: String?
    init(_ title: String, _ value: String, note: String? = nil) { (self.title, self.value, self.note) = (title, value, note) }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 16) {
                    name
                    Spacer(minLength: 0)
                    words.lineLimit(1)
                }
                VStack(alignment: .leading, spacing: 2) { name; words }
            }
            if let note { Text(note).font(Font(Odin.font(Odin.caption))).foregroundStyle(Tokens.Ink.tertiary) }
        }
        .font(Font(Odin.font(Odin.body)))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
        .frame(minHeight: 48)
        .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
        .accessibilityElement(children: .combine)
    }

    private var name: some View { Text(title).foregroundStyle(Tokens.Ink.primary) }
    private var words: some View { Text(value).foregroundStyle(Tokens.Ink.secondary) }
}

/// The one main thing to do on a page.
struct CapsuleStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Font(Odin.font(Odin.body, .medium)))
            .foregroundStyle(Tokens.Ink.onPrimary)
            .padding(.horizontal, 20)
            .frame(minHeight: Odin.pt(36))
            .background(Color(uiColor: Odin.Ink.primary), in: .capsule)
            .opacity(!enabled ? 0.4 : configuration.isPressed ? 0.8 : 1)
    }
}
