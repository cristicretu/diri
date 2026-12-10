import SwiftUI

/// The app's frame: the home list, and the open chat pushed over it or, on
/// iPad and in a wide window, beside it.
struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var spawning = false
    @State private var noting = false
    @State private var pairing = false
    @State private var switcher = false
    @State private var splitVisibility = NavigationSplitViewVisibility.all

    var body: some View {
        GeometryReader { geometry in
            Group {
                if geometry.size.width >= 700 {
                    split
                } else {
                    stack
                }
            }
        }
        .background(Tokens.Ink.background.ignoresSafeArea())
        .tint(Tokens.Ink.primary)
        .sheet(isPresented: $spawning) {
            NewTaskSheet { record in select(record.id) }
        }
        .sheet(isPresented: $noting) {
            NewNoteSheet { record in select(record.id) }
        }
        .sheet(isPresented: $pairing) {
            ConnectView(onConnected: { pairing = false; model.selectedSessionID = nil })
        }
        .sheet(isPresented: $switcher) {
            SessionSwitcher { id in
                switcher = false
                select(id)
            }
            .presentationDetents([.medium, .large])
            .presentationBackground(.thinMaterial)
        }
        .background(shortcuts)
        .onAppear {
            if let initial = model.initialSessionID, model.selectedSessionID == nil { model.selectedSessionID = initial }
        }
    }

    private func select(_ id: String) {
        model.selectedSessionID = id
    }

    private func command(_ command: TerminalView.Command) {
        switch command {
        case .switcher: switcher = true
        case .previous: if let id = model.neighbour(of: model.selectedSessionID, step: -1) { select(id) }
        case .next: if let id = model.neighbour(of: model.selectedSessionID, step: 1) { select(id) }
        case .dismissKeyboard: break
        }
    }

    /// Hardware-keyboard shortcuts that work whether or not the terminal has
    /// the keyboard.
    private var shortcuts: some View {
        ZStack {
            Button("") { command(.switcher) }.keyboardShortcut("k", modifiers: .command)
            Button("") { command(.previous) }.keyboardShortcut("[", modifiers: .command)
            Button("") { command(.next) }.keyboardShortcut("]", modifiers: .command)
            Button("") { spawning = true }.keyboardShortcut("n", modifiers: .command)
        }
        .opacity(0)
        .accessibilityHidden(true)
    }

    private var home: some View {
        HomeView(
            selection: model.selectedSessionID,
            onSelect: select,
            onNewTask: { spawning = true },
            onNewNote: { noting = true },
            onPair: { pairing = true }
        )
    }

    // MARK: - Wide

    private var split: some View {
        NavigationSplitView(columnVisibility: $splitVisibility) {
            home.navigationSplitViewColumnWidth(min: 300, ideal: 340, max: 400)
        } detail: {
            NavigationStack {
                if let id = model.selectedSessionID {
                    ChatScreen(sessionID: id, onCommand: command).id(id)
                } else {
                    Tokens.Ink.background.ignoresSafeArea()
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
    }

    // MARK: - Narrow

    private var stack: some View {
        NavigationStack(path: .init(
            get: { model.selectedSessionID.map { [$0] } ?? [] },
            set: { model.selectedSessionID = $0.last }
        )) {
            home.navigationDestination(for: String.self) { id in
                ChatScreen(sessionID: id, onCommand: command).id(id)
            }
        }
    }
}

/// ⌘K: type to filter, return to open the first match.
struct SessionSwitcher: View {
    let onPick: (String) -> Void
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @FocusState private var focused: Bool

    private var matches: [SidebarRow] {
        let rows = model.visibleRows
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return rows }
        return rows.filter { row in
            let s = row.session
            return [s.title, s.cwd, s.gitBranch ?? "", model.computerName(of: s)]
                .contains { $0.lowercased().contains(needle) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Tokens.Ink.tertiary)
                TextField("Switch to session", text: $query)
                    .focused($focused)
                    .submitLabel(.go)
                    .onSubmit { if let first = matches.first { onPick(first.session.id) } }
                    .accessibilityIdentifier("switcher-field")
            }
            .padding(.horizontal, 14)
            .frame(height: 44)
            .glass(in: Capsule())
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 8)

            List(matches) { row in
                Button { onPick(row.session.id) } label: {
                    SessionRowView(row: row, selected: row.session.id == model.selectedSessionID) {}
                }
                .buttonStyle(RowButtonStyle())
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10))
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
        .onAppear { focused = true }
    }
}
