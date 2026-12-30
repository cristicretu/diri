import SwiftUI

/// Makes or edits a schedule. Arguments and the pre-run check are only set on
/// the Mac; only what changed here is sent, so they stay as they are.
struct ScheduleEditor: View {
    let store: ScheduleStore
    let list: ScheduleList
    /// Nil: a new one.
    let schedule: Schedule?
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ScheduleDraft
    /// The draft as it was opened.
    @State private var opened: ScheduleDraft
    @State private var projects: [Project] = []
    @State private var models: [DiriClient.Model] = []
    @State private var saving = false
    @State private var asking = false
    @State private var problem: String?
    @FocusState private var writing: Bool

    init(store: ScheduleStore, list: ScheduleList, schedule: Schedule?) {
        (self.store, self.list, self.schedule) = (store, list, schedule)
        let draft = schedule.map(ScheduleDraft.init) ?? ScheduleDraft(tomorrow: WallClock.tomorrow(after: list.today))
        _draft = State(initialValue: draft)
        _opened = State(initialValue: draft)
    }

    private var edited: Bool { draft != opened }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let problem {
                        Text(problem)
                            .foregroundStyle(Color(uiColor: Odin.Ink.failed))
                            .padding(.vertical, 12)
                            .accessibilityIdentifier("schedule-problem")
                    }
                    TextField("What should the agent do?", text: $draft.prompt, axis: .vertical)
                        .lineLimit(4 ... 12)
                        .focused($writing)
                        .padding(.vertical, 14)
                        .accessibilityLabel("Prompt")
                        .accessibilityIdentifier("schedule-prompt")
                        .modifier(Line())
                    row("Name") {
                        TextField("Taken from the prompt", text: $draft.name)
                            .multilineTextAlignment(.trailing)
                            .accessibilityLabel("Name")
                            .accessibilityIdentifier("schedule-name")
                    }
                    row("Project") { projectMenu }
                    row("Agent") { modelMenu }
                    row("Repeat") { repeatMenu }
                    timing
                    if draft.when.repeats != .interval, let zone = list.otherZone() {
                        ZoneNote(zone: zone).padding(.top, 10)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .font(Font(Odin.font(Odin.body)))
            .foregroundStyle(Tokens.Ink.primary)
            .background(Tokens.Ink.background.ignoresSafeArea())
            .navigationTitle(schedule == nil ? "New schedule" : "Edit schedule")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { if edited { asking = true } else { dismiss() } }
                        // Esc asks too, instead of closing the page under it.
                        .keyboardShortcut(.cancelAction)
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView()
                    } else {
                        Button("Save", action: save)
                            .disabled(draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (schedule != nil && !edited))
                            .accessibilityIdentifier("schedule-save")
                    }
                }
            }
        }
        .tint(Tokens.Ink.primary)
        .interactiveDismissDisabled(edited || saving)
        .alert("Discard your changes?", isPresented: $asking) {
            Button("Discard", role: .destructive) { dismiss() }
            Button("Keep editing", role: .cancel) {}
        }
        .task {
            if schedule == nil { writing = true }
            projects = ((try? await model.requireLiveClient().projects()) ?? []).filter { ($0.host ?? "").isEmpty }
            guard let answer = try? await model.models() else { return }
            models = answer.models.filter { $0.available != false || $0.id == draft.model }
            if draft.model.isEmpty, let first = models.first(where: { $0.id == answer.default }) ?? models.first {
                // Not a change: closing an untouched form asks nothing.
                draft.model = first.id
                opened.model = first.id
            }
        }
    }

    // MARK: - Fields

    private var projectMenu: some View {
        Menu {
            Picker("Project", selection: $draft.projectID) {
                Text("No project").tag(String?.none)
                ForEach(projects, id: \.id) { Text(Self.name($0)).tag(String?.some($0.id)) }
            }
        } label: {
            MenuLabel(projects.first { $0.id == draft.projectID }.map(Self.name)
                ?? (draft.projectID == opened.projectID ? schedule?.project : nil) ?? "No project")
        }
        .accessibilityIdentifier("schedule-project")
    }

    private static func name(_ project: Project) -> String {
        project.name ?? project.root.map { ($0 as NSString).lastPathComponent } ?? project.id
    }

    private var modelMenu: some View {
        let chosen = models.first { $0.id == draft.model }
        return Menu {
            if let efforts = chosen?.efforts, efforts.count > 1 {
                Picker("Reasoning effort", selection: Binding { draft.effort ?? "default" } set: { draft.effort = $0 }) {
                    ForEach(efforts.contains("default") ? efforts : ["default"] + efforts, id: \.self) { Text(DiriClient.Model.effortLabel($0)).tag($0) }
                }
                .pickerStyle(.inline)
            }
            Picker("Agent", selection: Binding { draft.model } set: { choose($0) }) {
                ForEach(models) { Text($0.label).tag($0.id) }
            }
            .pickerStyle(.inline)
        } label: {
            let effort = draft.effort.flatMap { $0 == "default" ? nil : DiriClient.Model.effortLabel($0) }
            MenuLabel(chosen.map { [$0.label, effort].compactMap { $0 }.joined(separator: " · ") } ?? schedule?.agent ?? "Default")
        }
        .disabled(models.isEmpty)
        .accessibilityIdentifier("schedule-agent")
    }

    /// An effort the new model doesn't have goes back to its default.
    private func choose(_ id: String) {
        draft.model = id
        let efforts = models.first { $0.id == id }?.efforts ?? []
        if let effort = draft.effort, effort != "default", !efforts.contains(effort) { draft.effort = "default" }
    }

    private var repeatMenu: some View {
        Menu {
            Picker("Repeat", selection: $draft.when.repeats) {
                if opened.when.repeats == .keep, let rule = schedule?.rule { Text(rule).tag(Schedule.When.Repeat.keep) }
                Text("Once").tag(Schedule.When.Repeat.once)
                Text("Every few minutes or hours").tag(Schedule.When.Repeat.interval)
                Text("Every day").tag(Schedule.When.Repeat.daily)
                Text("Weekdays").tag(Schedule.When.Repeat.weekdays)
                Text("Chosen days").tag(Schedule.When.Repeat.chosen)
            }
        } label: {
            MenuLabel(repeatWords)
        }
        .accessibilityIdentifier("schedule-repeat")
    }

    private var repeatWords: String {
        switch draft.when.repeats {
        case .once: "Once"
        case .interval: "Every few minutes or hours"
        case .daily: "Every day"
        case .weekdays: "Weekdays"
        case .chosen: "Chosen days"
        case .keep: schedule?.rule ?? ""
        }
    }

    @ViewBuilder
    private var timing: some View {
        switch draft.when.repeats {
        case .keep:
            EmptyView()
        case .interval:
            row("Every") {
                HStack(spacing: 10) {
                    // Every digit counts at once: a number field waits until it is left.
                    TextField("", text: Binding { draft.when.every == 0 ? "" : String(draft.when.every) } set: {
                        draft.when.every = Int($0.filter(\.isNumber).prefix(5)) ?? 0
                    })
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .frame(minWidth: 44)
                        .accessibilityLabel("Every")
                        .accessibilityIdentifier("schedule-every")
                    Picker("Unit", selection: $draft.when.unit) {
                        Text("minutes").tag(Schedule.When.Unit.minutes)
                        Text("hours").tag(Schedule.When.Unit.hours)
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
            }
        case .once:
            clock("Date", .date)
            clock("Time", .hourAndMinute)
        case .chosen:
            days
            clock("Time", .hourAndMinute)
        case .daily, .weekdays:
            clock("Time", .hourAndMinute)
        }
    }

    /// The system's picker, on the Mac's clock.
    private func clock(_ title: String, _ part: DatePickerComponents) -> some View {
        DatePicker(title, selection: Binding {
            WallClock.date(day: draft.when.day, minute: draft.when.minute) ?? .now
        } set: { date in
            if part == .date { draft.when.day = WallClock.day(date) } else { draft.when.minute = WallClock.minute(date) }
        }, displayedComponents: part)
            .environment(\.timeZone, WallClock.zone)
            .environment(\.calendar, WallClock.calendar)
            .accessibilityIdentifier(part == .date ? "schedule-date" : "schedule-time")
            .frame(minHeight: 52)
            .modifier(Line())
    }

    private var days: some View {
        let first = Calendar.current.firstWeekday - 1
        let short = Calendar.current.veryShortStandaloneWeekdaySymbols, long = Calendar.current.standaloneWeekdaySymbols
        return HStack(spacing: 6) {
            ForEach(0 ..< 7, id: \.self) { offset in
                let day = (first + offset) % 7, on = draft.when.days & 1 << day != 0
                Button {
                    Haptics.play(.pick)
                    draft.when.days ^= 1 << day
                } label: {
                    Text(short[day])
                        .font(Font(Odin.font(Odin.caption, .medium)))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .foregroundStyle(on ? Tokens.Ink.onPrimary : Tokens.Ink.secondary)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .background(on ? Color(uiColor: Odin.Ink.primary) : Color(uiColor: Odin.Ink.tile), in: .circle)
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(long[day])
                .accessibilityAddTraits(on ? .isSelected : [])
                .accessibilityIdentifier("schedule-day-\(day)")
            }
        }
        .padding(.vertical, 8)
        .modifier(Line())
    }

    private func row(_ title: String, @ViewBuilder _ value: () -> some View) -> some View {
        HStack(spacing: 16) {
            Text(title).layoutPriority(1)
            Spacer(minLength: 0)
            value().foregroundStyle(Tokens.Ink.secondary)
        }
        .frame(minHeight: 52)
        .modifier(Line())
    }

    private func save() {
        writing = false
        saving = true
        problem = nil
        Task {
            defer { saving = false }
            do {
                var sent = draft
                sent.prompt = draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                try await store.save(sent, from: schedule == nil ? nil : opened)
                Haptics.play(.light)
                dismiss()
            } catch {
                Haptics.play(.refused)
                problem = ScheduleStore.words(error)
            }
        }
    }
}

private struct Line: ViewModifier {
    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
    }
}

private struct MenuLabel: View {
    private let words: String
    init(_ words: String) { self.words = words }

    var body: some View {
        HStack(spacing: 6) {
            Text(words).lineLimit(2).multilineTextAlignment(.trailing)
            Image(uiImage: OdinIcon.chevronDown.image(11)).foregroundStyle(Tokens.Ink.tertiary)
        }
        .frame(minHeight: 44)
        .contentShape(.rect)
    }
}
