import SwiftUI

/// A Diri note: its Markdown, editable in place. It is kept on this phone and
/// matched with the Mac's, so it opens and saves without one.
struct NoteScreen: View {
    let sessionID: String

    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var failed = false

    /// How often an untouched note checks for edits made elsewhere.
    private let followInterval: Duration = .seconds(4)

    private var store: NoteStore { model.notes }

    var body: some View {
        Group {
            if let note = store.notes[sessionID] {
                NoteEditor(markdown: note.markdown, revision: store.revisions[sessionID] ?? 0, writing: note.isBlank) { text in
                    store.edit(sessionID, text)
                }
                .ignoresSafeArea(.container, edges: .bottom)
            } else if failed || model.session(sessionID) == nil {
                VStack(spacing: 10) {
                    Text("Couldn’t open this note")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Tokens.Ink.primary)
                    Button("Try again") { Task { await open() } }
                        .foregroundStyle(Tokens.Ink.clay)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Tokens.Ink.background.ignoresSafeArea())
        // Only when the Mac does not have the latest words.
        .safeAreaInset(edge: .top, spacing: 0) {
            if let notice {
                Text(notice)
                    .font(Font(Odin.font(12)))
                    .foregroundStyle(Color(uiColor: Odin.Ink.muted))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                    .accessibilityIdentifier("note-save-state")
            }
        }
        .task(id: scenePhase == .active) {
            guard scenePhase == .active else {
                store.flush(sessionID)
                return
            }
            if store.notes[sessionID] == nil { await open() }
            if store.notes[sessionID]?.version != nil { await model.markSeen(sessionID) }
            while !Task.isCancelled {
                try? await Task.sleep(for: followInterval)
                guard !Task.isCancelled else { return }
                if store.notes[sessionID]?.unsaved == false { await store.sync(sessionID) }
            }
        }
        .onDisappear { store.flush(sessionID) }
        .alert("This note changed on your Mac", isPresented: .constant(store.conflicts[sessionID] != nil)) {
            Button("Use the Mac's version") { store.takeTheirs(sessionID) }
            Button("Keep mine") { store.keepMine(sessionID) }
        } message: {
            Text("It was edited there and here. Keep yours to replace it, or use the Mac's to drop your edits since the last save.")
        }
    }

    private var notice: String? {
        guard store.notes[sessionID]?.unsaved == true else { return nil }
        switch store.problems[sessionID] {
        case .away: return "Saved on this \(Device.name)"
        case .old: return "Saved on this \(Device.name). Update Diri on your Mac to sync notes."
        case let .refused(sentence): return sentence
        case nil: return nil
        }
    }

    private func open() async {
        failed = false
        await model.fetchNote(sessionID)
        failed = store.notes[sessionID] == nil
    }
}
