import SwiftUI

struct HomeView: View {
    let selection: String?
    let onSelect: (String) -> Void
    let onNewTask: () -> Void
    let onNewNote: () -> Void
    let onPair: () -> Void

    @Environment(AppModel.self) private var model
    @State private var project: String?
    @State private var query = ""
    @State private var problem: String?
    @State private var closing: SessionRecord?

    var body: some View {
        let content = HomeSection.build(matching, project: project)
        List {
            if case let .offline(detail) = model.connection, !model.sessions.isEmpty {
                Text("Can’t reach \(model.gateways.first?.name ?? "your Mac"). \(detail).")
                    .font(.subheadline)
                    .foregroundStyle(Tokens.Ink.secondary)
                    .plainRow()
            }
            ForEach(content, id: \.section) { part in
                Section {
                    ForEach(part.sessions) { session in row(session, in: part.section) }
                } header: {
                    Text(part.section.rawValue)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(part.section == .needsYou ? Tokens.Ink.attention : Tokens.Ink.tertiary)
                        .textCase(nil)
                        .padding(.horizontal, 20)
                        .padding(.top, 18)
                        .padding(.bottom, 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .listRowInsets(EdgeInsets())
                }
            }
        }
        .listStyle(.plain)
        .listSectionSpacing(0)
        .environment(\.defaultMinListHeaderHeight, 0)
        .scrollContentBackground(.hidden)
        .background(Tokens.Ink.background)
        .refreshable { await model.refresh() }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search")
        .overlay { if content.isEmpty { empty } }
        .floatingBottomBar { newTaskBar }
        .navigationTitle(projectName ?? "All projects")
        .navigationBarTitleDisplayMode(.large)
        .toolbarTitleMenu { projectPicker }
        .toolbar { toolbar }
        .alert("That didn’t go through", isPresented: .init(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(problem ?? "") }
        .confirmationDialog("Close this chat?", isPresented: .init(get: { closing != nil }, set: { if !$0 { closing = nil } }),
                            titleVisibility: .visible, presenting: closing) { session in
            Button("Close", role: .destructive) { attempt { try await model.kill(session.id) } }
        } message: { Text("This stops “\($0.title)” on your Mac.") }
    }

    private var matching: [SessionRecord] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return model.sessions }
        return model.sessions.filter { session in
            [session.title, model.project(of: session), session.gitBranch ?? "", session.preview ?? ""]
                .contains { $0.localizedCaseInsensitiveContains(needle) }
        }
    }

    // MARK: - Rows

    private func row(_ session: SessionRecord, in section: HomeSection) -> some View {
        Button { onSelect(session.id) } label: {
            HomeRow(session: session, section: section, project: project == nil ? model.project(of: session) : nil)
        }
        .buttonStyle(HomeRowStyle(selected: selection == session.id))
        .accessibilityIdentifier("session-row-\(session.id)")
        .overlay(alignment: .bottomLeading) {
            if section == .needsYou, let approval = session.approval {
                ApprovalButtons(approval: approval, compact: true) { decision in
                    attempt { try await model.decide(decision, approval: approval.id, sessionID: session.id) }
                }
                .padding(.leading, 52)
                .padding(.bottom, 14)
            }
        }
        .plainRow()
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("Close", role: .destructive) { closing = session }
            if session.surface != nil {
                Button("Settle") { attempt { try await model.settle(session.id, true) } }.tint(.gray)
            }
        }
    }

    private func attempt(_ work: @escaping () async throws -> Void) {
        Task { do { try await work() } catch { problem = error.localizedDescription } }
    }

    // MARK: - Bars

    private var newTaskBar: some View {
        Button(action: onNewTask) {
            HStack {
                Text("Start something new").foregroundStyle(Tokens.Ink.tertiary)
                Spacer()
                Image(systemName: "plus").fontWeight(.medium).foregroundStyle(Tokens.Ink.primary)
            }
            .font(.body)
            .padding(.horizontal, 20)
            .frame(height: 52)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glass(in: Capsule(), interactive: true)
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
        .accessibilityLabel("Start something new")
        .accessibilityIdentifier("new-session")
    }

    private var projects: [Project] {
        let used = Set(model.sessions.map(\.projectID))
        return model.projects.values.filter { used.contains($0.id) }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    private var projectName: String? { project.flatMap { model.projects[$0]?.displayName } }

    private var projectPicker: some View {
        Picker("Project", selection: $project) {
            Text("All projects").tag(String?.none)
            ForEach(projects, id: \.id) { Text($0.displayName).tag(String?.some($0.id)) }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                projectPicker
                Button("New note", systemImage: "square.and.pencil", action: onNewNote).accessibilityIdentifier("new-note")
                Menu("Computers", systemImage: "desktopcomputer") {
                    ForEach(model.gateways) { gateway in
                        Menu(gateway.name) {
                            if gateway.id != model.gateways.first?.id {
                                Button("Use first") { model.preferGateway(gateway.id) }
                            }
                            Button("Forget", role: .destructive) { model.removeGateway(gateway.id) }
                        }
                    }
                    Button("Add a computer", systemImage: "plus", action: onPair).accessibilityIdentifier("add-gateway")
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .accessibilityLabel("More")
            .accessibilityIdentifier("home-menu")
        }
    }

    @ViewBuilder
    private var empty: some View {
        switch model.connection {
        case .connecting:
            ProgressView()
        case .offline:
            ContentUnavailableView {
                Text("Can’t reach \(model.gateways.first?.name ?? "your Mac")")
            } description: {
                Text("Check that the Mac is awake and Tailscale is on, on both devices.")
            } actions: {
                Button("Try again") { Task { await model.refresh() } }
            }
        default:
            if !query.isEmpty { ContentUnavailableView.search(text: query) }
        }
    }
}

private struct HomeRow: View {
    let session: SessionRecord
    let section: HomeSection
    let project: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            AgentMark(kind: session.effectiveKind)
                .frame(width: 20)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(title)
                        .font(.body.weight(section == .earlier ? .regular : .medium))
                        .foregroundStyle(section == .earlier ? Tokens.Ink.secondary : Tokens.Ink.primary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(age).font(.subheadline).foregroundStyle(Tokens.Ink.tertiary).monospacedDigit()
                }
                if let subtitle { subtitle.lineLimit(2) }
                if section == .needsYou, session.approval != nil {
                    // Room for the buttons drawn over the row, which must not
                    // be nested inside its own button.
                    Color.clear.frame(height: 48)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .contentShape(.rect)
    }

    private var title: String {
        let trimmed = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? (session.cwd as NSString).lastPathComponent : trimmed
    }

    private var age: String {
        if section == .working, let started = session.turnStartedAt {
            return ShortAge.duration(Date.now.timeIntervalSince1970 - started / 1000)
        }
        return ShortAge.text(section == .needsYou ? session.needsInput?.occurredAt ?? session.updatedAt : session.updatedAt)
    }

    private var detail: Text? {
        switch section {
        case .needsYou:
            if let approval = session.approval {
                return styled(approval.detail ?? approval.title, mono: approval.detail != nil)
            }
            return (session.ask?.questions.first?.question ?? session.needsInput?.promptExcerpt ?? session.needsInput?.summary).map { styled($0) }
        case .finished: return (session.error ?? session.preview).map { styled($0) }
        case .working: return session.activity.map { styled($0) }
        case .earlier: return nil
        }
    }

    private func styled(_ text: String, mono: Bool = false) -> Text {
        Text(text)
            .font(mono ? .system(.footnote, design: .monospaced) : .subheadline)
            .foregroundStyle(Tokens.Ink.secondary)
    }

    /// "storefront  pnpm db:migrate": where, then what.
    private var subtitle: Text? {
        let place = project.map { Text($0).font(.subheadline).foregroundStyle(Tokens.Ink.tertiary) }
        guard let detail else { return place }
        guard let place else { return detail }
        return Text("\(place)  \(detail)")
    }
}

/// Which agent. What it is doing is said by the section the row is in.
private struct AgentMark: View {
    let kind: AgentKind

    var body: some View {
        if let mark = kind.brandMark {
            BrandMarkView(kind: mark, size: 18, color: Tokens.Ink.tertiary)
        } else {
            Image(systemName: kind.id == "note" ? "doc.text" : "terminal")
                .font(.system(size: 13))
                .foregroundStyle(Tokens.Ink.tertiary)
                .frame(width: 18, height: 18)
        }
    }
}

private struct HomeRowStyle: ButtonStyle {
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Tokens.Ink.primary.opacity(configuration.isPressed ? 0.06 : selected ? 0.08 : 0))
    }
}

extension View {
    func plainRow() -> some View {
        listRowInsets(EdgeInsets()).listRowSeparator(.hidden).listRowBackground(Color.clear)
    }
}
