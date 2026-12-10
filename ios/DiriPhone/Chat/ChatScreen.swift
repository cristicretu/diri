import SwiftUI

/// One session. Agents open as a conversation; a shell, or an agent whose
/// conversation cannot be read, opens as its terminal.
struct ChatScreen: View {
    let sessionID: String
    let onCommand: (TerminalView.Command) -> Void

    @Environment(AppModel.self) private var model
    @State private var showsTerminal = false

    private var session: SessionRecord? { model.session(sessionID) }

    var body: some View {
        let store = ChatRegistry.shared.store(for: sessionID, model: model)
        if showsTerminal || store.phase == .terminalOnly || session?.isNote == true
            || session?.surface == "terminal" || session?.kind.id == AgentKind.shell.id {
            SessionScreen(sessionID: sessionID, showsSidebarButton: false, onCommand: onCommand,
                          onShowChat: showsTerminal ? { showsTerminal = false } : nil)
        } else {
            Conversation(store: store, session: session, onShowTerminal: session?.surface == "chat" ? nil : { showsTerminal = true })
        }
    }
}

private struct Conversation: View {
    @Bindable var store: ChatStore
    let session: SessionRecord?
    /// Present when the agent runs in a terminal on the Mac.
    let onShowTerminal: (() -> Void)?

    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var showsChanges = false
    @State private var placed = false
    @State private var atEnd = true
    @State private var problem: String?
    @FocusState private var writing: Bool

    private var working: Bool { session?.attention == .working }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 28) {
                    ForEach(store.entries) { entry in
                        MessageView(entry: entry).id(entry.id)
                    }
                    ForEach(store.outbox) { item in
                        OutgoingView(item: item, onRetry: { Task { await store.deliver(item.id) } }, onEdit: { store.discard(item.id) })
                    }
                    if !store.entries.isEmpty { footer }
                    Color.clear.frame(height: 1).id("end")
                        .onAppear { atEnd = true }
                        .onDisappear { atEnd = false }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 16)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Tokens.Ink.background)
            .overlay { placeholder }
            .floatingBottomBar {
                VStack(alignment: .trailing, spacing: 10) {
                    if !atEnd, placed {
                        GlassIconButton(symbol: "arrow.down", label: "Go to the end", size: 44) {
                            withAnimation(.smooth(duration: 0.3)) { proxy.scrollTo("end", anchor: .bottom) }
                        }
                    }
                    bottom
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            }
            .onChange(of: store.entries.isEmpty, initial: true) { _, empty in
                if !empty, !placed { place(proxy) }
            }
            .onChange(of: store.outbox.count) { old, new in
                if new > old { withAnimation(.smooth(duration: 0.3)) { proxy.scrollTo("end", anchor: .bottom) } }
            }
            .onChange(of: store.entries.last) {
                if placed, atEnd { proxy.scrollTo("end", anchor: .bottom) }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .sheet(isPresented: $showsChanges) { ChangesView(sessionID: store.sessionID) }
        .alert("That didn’t go through", isPresented: .init(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(problem ?? "") }
        .task(id: scenePhase == .background) {
            guard scenePhase != .background else { return }
            await store.run()
        }
        .task(id: session?.updatedAt) { if scenePhase == .active { await model.markSeen(store.sessionID) } }
    }

    /// A finished reply opens at its beginning, where reading starts. A
    /// running or waiting one opens at the end, where things are happening.
    private func place(_ proxy: ScrollViewProxy) {
        Task {
            await Task.yield()
            if !working, session?.attention != .needsInput, let asked = store.entries.last(where: { $0.message.isUser }) {
                proxy.scrollTo(asked.id, anchor: .top)
            } else {
                proxy.scrollTo("end", anchor: .bottom)
            }
            placed = true
        }
    }

    // MARK: - After the last message

    @ViewBuilder
    private var footer: some View {
        if working {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                HStack(spacing: 8) {
                    ActivityMarkView(state: .working)
                    Text(session?.activity ?? "Working").lineLimit(1)
                    if let started = session?.turnStartedAt {
                        Text(ShortAge.duration(context.date.timeIntervalSince1970 - started / 1000)).monospacedDigit()
                    }
                }
                .font(.subheadline)
                .foregroundStyle(Tokens.Ink.tertiary)
            }
        }
        if let changes = session?.changes, changes.files > 0 {
            Button { showsChanges = true } label: {
                HStack(spacing: 8) {
                    Text("\(changes.files) files changed").foregroundStyle(Tokens.Ink.primary)
                    Text("+\(changes.added)").foregroundStyle(Tokens.Ink.added)
                    Text("−\(changes.removed)").foregroundStyle(Tokens.Ink.removed)
                    Spacer()
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Tokens.Ink.tertiary)
                }
                .font(.subheadline.weight(.medium))
                .monospacedDigit()
                .padding(.vertical, 14)
                .overlay(alignment: .top) { Tokens.Ink.hairline.frame(height: 1) }
                .contentShape(.rect)
            }
            .buttonStyle(PressStyle())
            .accessibilityIdentifier("open-changes")
        }
    }

    @ViewBuilder
    private var placeholder: some View {
        if store.entries.isEmpty, store.outbox.isEmpty {
            switch store.phase {
            case .loading: ProgressView()
            case let .failed(detail):
                ContentUnavailableView("Can’t load this chat", systemImage: "wifi.slash", description: Text(detail))
            default: EmptyView()
            }
        }
    }

    // MARK: - Bottom

    @ViewBuilder
    private var bottom: some View {
        if let session, DecisionPanel.applies(to: session) {
            DecisionPanel(session: session) { decision in
                guard let id = session.approval?.id else { return }
                attempt { try await model.decide(decision, approval: id, sessionID: session.id) }
            } onAnswer: { answers in
                guard let id = session.ask?.id else { return }
                attempt { try await model.answer(ask: id, answers: answers, sessionID: session.id) }
            } onTerminalOption: { index in
                attempt { try await model.pickTerminalOption(index, sessionID: session.id) }
            }
            .id(session.approval?.id ?? session.ask?.id ?? session.needsInput?.promptExcerpt)
        }
        composer
    }

    private var composer: some View {
        let empty = store.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(alignment: .bottom, spacing: 4) {
            TextField("Reply", text: $store.draft, axis: .vertical)
                .lineLimit(1 ... 8)
                .font(.body)
                .focused($writing)
                .padding(.leading, 18)
                .padding(.vertical, 14)
                .accessibilityIdentifier("composer-field")
            if !empty {
                round("arrow.up", label: "Send") { store.send() }.accessibilityIdentifier("composer-send")
            } else if working, store.features.contains("stop") {
                round("stop.fill", label: "Stop") { attempt { try await model.stop(store.sessionID) } }
            }
        }
        .glass(in: RoundedRectangle(cornerRadius: 26, style: .continuous), interactive: true)
    }

    private func round(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: symbol == "stop.fill" ? 13 : 16, weight: .bold))
                .foregroundStyle(Tokens.Ink.onPrimary)
                .frame(width: 36, height: 36)
                .background(Tokens.Ink.primary, in: Circle())
                .padding(8)
                .contentShape(.rect)
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(label)
    }

    private func attempt(_ work: @escaping () async throws -> Void) {
        Task { do { try await work() } catch { problem = error.localizedDescription } }
    }

    // MARK: - Top

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            VStack(spacing: 1) {
                Text(session?.title ?? "").font(.subheadline.weight(.semibold)).lineLimit(1)
                if let session {
                    Text([model.project(of: session), session.gitBranch].compactMap(\.self).joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(Tokens.Ink.tertiary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: 230)
            .accessibilityElement(children: .combine)
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button("Changes", systemImage: "plus.forwardslash.minus") { showsChanges = true }
                if let onShowTerminal { Button("Terminal", systemImage: "terminal", action: onShowTerminal) }
                if store.features.contains("settle") {
                    Button("Settle", systemImage: "archivebox") { attempt { try await model.settle(store.sessionID, true) } }
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .accessibilityLabel("More")
            .accessibilityIdentifier("session-menu")
        }
    }
}

// MARK: - Messages

private struct MessageView: View {
    let entry: ChatStore.Entry
    @State private var showsSteps = false

    private var message: ChatMessage { entry.message }

    var body: some View {
        if message.isUser {
            UserBubble(text: message.text)
        } else {
            VStack(alignment: .leading, spacing: 14) {
                if let summary { steps(summary) }
                ForEach(message.asked ?? [], id: \.self) { asked in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(asked.question).font(.system(.footnote, design: .monospaced)).foregroundStyle(Tokens.Ink.tertiary).lineLimit(2)
                        Text(asked.answer).font(.subheadline.weight(.medium)).foregroundStyle(Tokens.Ink.secondary)
                    }
                }
                if !entry.blocks.isEmpty { MarkdownView(blocks: entry.blocks) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var summary: String? {
        let steps = message.steps ?? []
        guard !steps.isEmpty else { return nil }
        let count = steps.count == 1 ? "1 step" : "\(steps.count) steps"
        if message.isStreaming { return count }
        return message.workedSeconds.map { "Worked for \(ShortAge.duration($0)), \(count)" } ?? count
    }

    private func steps(_ summary: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { withAnimation(.smooth(duration: 0.25)) { showsSteps.toggle() } } label: {
                HStack(spacing: 6) {
                    Text(summary)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(showsSteps ? 90 : 0))
                }
                .font(.subheadline)
                .foregroundStyle(Tokens.Ink.tertiary)
                .frame(minHeight: 28)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if showsSteps {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array((message.steps ?? []).enumerated()), id: \.offset) { _, step in
                        Text(step.label)
                            .font(.subheadline)
                            .foregroundStyle(step.failed == true ? Tokens.Ink.removed : Tokens.Ink.secondary)
                    }
                }
                .padding(.leading, 14)
                .overlay(alignment: .leading) { Tokens.Ink.hairline.frame(width: 1) }
            }
        }
    }
}

private struct UserBubble: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.body)
            .foregroundStyle(Tokens.Ink.primary)
            .textSelection(.enabled)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Tokens.Ink.surface, in: .rect(cornerRadius: 20, style: .continuous))
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 48)
    }
}

private struct OutgoingView: View {
    let item: ChatStore.Outgoing
    let onRetry: () -> Void
    let onEdit: () -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            UserBubble(text: item.text).opacity(item.state == .sending ? 1 : 0.6)
            switch item.state {
            case .sending: EmptyView()
            case .waiting:
                Text("Sends when you’re back online").font(.footnote).foregroundStyle(Tokens.Ink.tertiary)
            case .uncertain:
                HStack(spacing: 14) {
                    Text("May not have arrived").foregroundStyle(Tokens.Ink.tertiary)
                    Button("Edit", action: onEdit)
                    Button("Send again", action: onRetry)
                }
                .font(.footnote.weight(.medium))
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}
