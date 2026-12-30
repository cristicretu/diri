import SwiftUI

/// One session: its terminal, edge to edge, with glass chrome floating over
/// it — the title bar on top, the message field at the bottom.
struct SessionScreen: View {
    let sessionID: String
    var onCommand: (TerminalView.Command) -> Void = { _ in }
    /// A waiting comment on the changes was tapped.
    var onComment: (DiffComment) -> Void = { _ in }

    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var draft = ""
    @State private var busy = false
    @State private var error: String?
    @State private var dictating = Dictating()
    @State private var typing = false
    @State private var composerHeight: CGFloat = 64
    @FocusState private var composerFocused: Bool

    private var session: SessionRecord? { model.session(sessionID) }
    /// Holds the comments on the changes, for a terminal too.
    private var store: ChatStore { ChatRegistry.shared.store(for: sessionID, model: model) }

    var body: some View {
        if session?.isNote == true {
            // A note has no process and no terminal: it opens as a document.
            NoteScreen(sessionID: sessionID)
        } else if let client = model.client(for: sessionID) {
            // Terminals keep their own dark colours in either appearance.
            content(TerminalRegistry.shared.session(for: sessionID, client: client), client: client)
                .environment(\.colorScheme, .dark)
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).background(Tokens.Ink.background)
        }
    }

    private func content(_ terminal: TerminalSession, client: DiriClient) -> some View {
        GeometryReader { geometry in
            // The chrome lays out inside the safe area (and so above the
            // keyboard); the terminal and its fades sit behind it as a
            // background, edge to edge, and take no part in that layout.
            VStack(spacing: 8) {
                Spacer(minLength: 0)
                linkBanner(terminal)
                if let detail = session?.needsInput, session?.attention == .needsInput {
                    NeedsInputBanner(detail: detail) { index in
                        terminal.send(Array(String(index + 1).utf8))
                    }
                }
                if let page = terminal.signIn { signInButton(page, terminal) }
                if !typing {
                    composer(terminal)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerHeight = $0 }
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, typing ? 0 : 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                ZStack {
                    TerminalHost(
                        session: terminal,
                        insets: EdgeInsets(
                            top: geometry.safeAreaInsets.top,
                            leading: 0,
                            bottom: geometry.safeAreaInsets.bottom + bottomChrome,
                            trailing: 0
                        ),
                        onCommand: onCommand,
                        onFocus: { focused in typing = focused },
                        onLink: { url, view in
                            terminal.noteOpened(url)
                            LinkOpener.open(url, sessionID: sessionID, model: model, from: view)
                        }
                    )
                    .accessibilityIdentifier("terminal-host")

                    // Fades the terminal out under the bars so text never
                    // collides with the title or the composer.
                    VStack(spacing: 0) {
                        Spacer()
                        edgeFade(top: false).frame(height: geometry.safeAreaInsets.bottom + bottomChrome + 8)
                    }
                    .allowsHitTesting(false)
                }
                .ignoresSafeArea()
            }
        }
        .background(Tokens.Ink.background.ignoresSafeArea())
        .task(id: "\(sessionID)-\(scenePhase != .background)") {
            guard scenePhase != .background else {
                TerminalRegistry.shared.deactivateAll()
                return
            }
            TerminalRegistry.shared.activate(sessionID)
            await model.markSeen(sessionID)
            if CommandLine.arguments.contains("-flingBenchmark") {
                await runBenchmark()
            }
        }
        .alert("Couldn't send", isPresented: .init(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
        .alert(terminal.inputProblem == .lost ? "Keys may not have arrived" : "Couldn’t type", isPresented: .init(
            get: { terminal.inputProblem != nil }, set: { if !$0 { terminal.inputProblem = nil } }
        )) {
            Button("OK", role: .cancel) { terminal.inputProblem = nil }
        } message: {
            if case let .refused(sentence) = terminal.inputProblem { Text(sentence) } else { Text("Check the screen before typing again.") }
        }
    }

    private var bottomChrome: CGFloat {
        if typing { return 0 }
        return composerHeight + 6
    }

    private func edgeFade(top: Bool) -> some View {
        LinearGradient(
            colors: [Tokens.Ink.background.opacity(0.92), Tokens.Ink.background.opacity(0)],
            startPoint: top ? .top : .bottom, endPoint: top ? .bottom : .top
        )
    }

    /// The link itself is small and often broken over several lines.
    private func signInButton(_ page: SignInPage, _ terminal: TerminalSession) -> some View {
        Button {
            Haptics.play(.light)
            terminal.noteOpened(page.url)
            LinkOpener.open(page.url, sessionID: sessionID, model: model, from: TerminalRegistry.shared.existingView(sessionID))
        } label: {
            Text("Sign in to \(page.site)")
                .font(Font(Odin.font(14, .medium)))
                .foregroundStyle(Color(uiColor: Odin.Ink.onPrimary))
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 16)
                .frame(height: 40)
                .background(Color(uiColor: Odin.Ink.primary), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .padding(.bottom, typing ? 8 : 0)
        .accessibilityIdentifier("terminal-sign-in")
    }

    // MARK: - Composer

    /// Odin's field, with the keyboard for typing straight into the program.
    private func composer(_ terminal: TerminalSession) -> some View {
        let comments = store.comments
        let empty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && comments.isEmpty
        let speaking = dictating.state != .off
        return VStack(alignment: .trailing, spacing: 4) {
            if !comments.isEmpty {
                WaitingComments(comments: comments, onOpen: onComment) { comment in
                    Haptics.play(.light)
                    store.drop([comment])
                }
            }
            HStack(alignment: .bottom, spacing: 2) {
                round(.terminal, "Type in the terminal") { TerminalRegistry.shared.existingView(sessionID)?.becomeFirstResponder() }
                    .accessibilityIdentifier("terminal-keyboard")
                TextField("Message...", text: $draft, axis: .vertical)
                    .lineLimit(1 ... 5)
                    .font(Font(Odin.font(Odin.body)))
                    .foregroundStyle(Color(uiColor: Odin.Ink.text))
                    .padding(.vertical, 9)
                    .focused($composerFocused)
                    .submitLabel(.send)
                    .accessibilityIdentifier("composer-field")
                if !speaking {
                    round(.microphone, "Dictate") { dictating.start(from: draft) }
                        .accessibilityIdentifier("dictate")
                }
                if !empty {
                    round(.arrowUp, "Send", filled: true, action: submit)
                        .disabled(busy)
                        .accessibilityIdentifier("composer-send")
                }
            }
            if speaking { DictationBar(dictating: dictating).padding(.trailing, 2) }
        }
        .onAppear { dictating.onText = { draft = $0 } }
        .onDisappear { dictating.stop() }
        .onChange(of: draft) { _, text in dictating.edited(text) }
        .padding(6)
        .background(Color(uiColor: Odin.Ink.field), in: .rect(cornerRadius: 26, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 26, style: .continuous).strokeBorder(Color(uiColor: Odin.Ink.borderStrong)) }
        .padding(.horizontal, 8)
    }

    private func round(_ icon: OdinIcon, _ label: String, filled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(uiImage: icon.image(16))
                .foregroundStyle(Color(uiColor: filled ? Odin.Ink.onPrimary : Odin.Ink.secondary))
                .frame(width: 40, height: 40)
                .background(filled ? Color(uiColor: Odin.Ink.primary) : .clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func submit() {
        let typed = draft, comments = store.comments
        // Of several lines, so it is pasted whole or not at all.
        let text = comments.isEmpty ? typed : DiffComments.compose(typed.trimmingCharacters(in: .whitespacesAndNewlines), comments)
        guard !busy, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        dictating.stop()
        busy = true
        Haptics.play(.send)
        Task {
            do {
                try await model.send(text, to: sessionID, paste: !comments.isEmpty)
                if draft == typed { draft = "" }
                store.drop(comments)
            } catch {
                Haptics.play(.refused)
                self.error = (error as? DiriClient.Failure)?.sentence
                    ?? "\(error.localizedDescription) Your draft is saved. Check the session before resending; delivery may have succeeded."
            }
            busy = false
        }
    }

    @ViewBuilder
    private func linkBanner(_ terminal: TerminalSession) -> some View {
        switch terminal.link {
        case let .reconnecting(detail):
            Text(detail)
                .font(Font(Odin.font(12)))
                .foregroundStyle(Color(Odin.Ink.secondary))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
                .accessibilityIdentifier("terminal-reconnecting")
        default:
            EmptyView()
        }
    }

    // MARK: - Benchmark

    /// `-flingBenchmark`: once the scrollback is cached, fling through it and
    /// log the frame probe's report.
    private func runBenchmark() async {
        guard let terminal = model.client(for: sessionID).map({ TerminalRegistry.shared.session(for: sessionID, client: $0) }) else { return }
        // Wait for the snapshot, then give the warm-up a head start only if
        // asked; the default measures a cold cache, the worst case.
        while terminal.buffer.historySize == 0, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
        if CommandLine.arguments.contains("-warmFirst") {
            while !Task.isCancelled {
                let missing = terminal.buffer.cache.missingPages(
                    in: 0 ..< terminal.buffer.historySize, historySize: terminal.buffer.historySize, focus: 0
                )
                if missing.isEmpty { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        try? await Task.sleep(for: .seconds(1))
        guard let view = TerminalRegistry.shared.existingView(sessionID) else { return }
        await withCheckedContinuation { continuation in
            view.runFlingBenchmark { continuation.resume() }
        }
    }
}

/// What the session is asking, when it is asking something specific. Options
/// answer with a tap.
struct NeedsInputBanner: View {
    let detail: NeedsInputDetail
    var onOption: (Int) -> Void = { _ in }

    var body: some View {
        if let text = detail.promptExcerpt ?? summaryIfSpecific {
            VStack(alignment: .leading, spacing: 6) {
                Text(text)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Tokens.Ink.primary)
                    .lineLimit(3)
                if let options = detail.options, !options.isEmpty {
                    ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                        Button { onOption(index) } label: {
                            Text("\(index + 1)  \(option)")
                                .font(.system(size: 14))
                                .foregroundStyle(Tokens.Ink.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .glass(in: RoundedRectangle(cornerRadius: 22, style: .continuous), tint: risk.opacity(0.18))
        }
    }

    private var risk: Color {
        detail.riskHint == .destructive ? Tokens.Ink.danger : Tokens.Ink.attention
    }

    private var summaryIfSpecific: String? {
        guard let summary = detail.summary else { return nil }
        let generic = summary.lowercased().contains("waiting for your input")
        return generic && (detail.options?.isEmpty ?? true) ? nil : summary
    }
}

/// Sessions this phone resized to itself, so the menu offers to hand them
/// back to the Mac. Kept across launches: the PTY stays phone-sized after the
/// app quits, and the way back must still be there.
enum PhoneSizedSessions {
    private static let key = "terminal.phoneSizedSessions"

    static func contains(_ id: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: key) ?? []).contains(id)
    }

    static func set(_ id: String, _ sized: Bool) {
        var ids = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        if sized { ids.insert(id) } else { ids.remove(id) }
        // Bounded: ids of long-gone sessions must not pile up forever.
        UserDefaults.standard.set(Array(ids.suffix(200)), forKey: key)
    }
}
