import SwiftUI
import UIKit

/// A chat as Odin shows it, with the composer and anything the agent asks
/// docked at the bottom.
@MainActor
final class ChatController: UIViewController, UIScrollViewDelegate {
    var onTerminalOnly: () -> Void = {}
    /// A waiting comment on the changes was tapped.
    var onComment: (DiffComment) -> Void = { _ in }

    private let sessionID: String
    private let model: AppModel
    private let store: ChatStore
    private let follower = Follower(), words = Follower()
    private let scroll = UIScrollView(), column = UIView()
    private let dock = UIView(), fade = FadeView(), topFade = FadeView(), jump = OdinButton(.arrowDown, 16, label: "Latest")
    private let findBar = ChatFindBar()
    private let findHighlight = UIView()
    private(set) var isFinding = false
    private var findQuery = ""
    private var findMatches: [Int] = []
    private var findIndex = 0
    private let composer: ComposerView
    private let todoBar = TodoBar()
    private var showTodos = false
    private var card: (key: String, view: CardView)?
    /// The card of the agent's questions, which takes answers typed in the composer.
    private var asking: QuestionCard? {
        card?.key.hasPrefix("ask:") == true && session?.ask?.isTerminalMenu == false ? card?.view as? QuestionCard : nil
    }
    /// Every turn, measured; views exist only for those near the screen.
    private var rows: [Row] = []
    private var shown: [String: (view: TurnView, version: Int)] = [:]
    private var spare: [TurnView] = []
    private var versions = 0
    /// Steps someone opened or closed, which stay that way.
    private var opened: [String: Bool] = [:]
    private var lastSession: SessionRecord?
    private var columnFrame = CGRect.zero
    private var earlier: Task<Void, Never>?
    private let status = UILabel(Odin.font(Odin.body), Odin.Ink.muted, lines: 0)
    private var reading: Task<Void, Never>?
    private var keyboard: CGFloat = 0
    private var atEnd = true
    private var laidOut = false
    /// What was last known of the agent and of messages the Mac refused, to
    /// tell a change from what was there already.
    private var lastAttention: AttentionLevel?
    private var refused: Set<String> = []
    private var stopping = false
    /// The failed reply whose agent was signed in to since, here.
    private var signedInFor: String?
    /// The Mac's models to switch to, `nil` until asked for; `picked` waits for the list to show it.
    private var models: [DiriClient.Model]?
    private var picked: String?
    private var pickedEffort: String?
    private var pickedSpeed: String?
    /// A permission chosen here, until the Mac's list has it.
    private var pickedPermission: PermissionMode?
    private var quietUntil = Date.distantPast
    private lazy var voice = VoiceDriver(sessionID: sessionID, model: model, store: store)

    init(sessionID: String, model: AppModel) {
        self.sessionID = sessionID
        self.model = model
        store = ChatRegistry.shared.store(for: sessionID, model: model)
        composer = ComposerView(kind: .chat)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private var session: SessionRecord? { model.session(sessionID) }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = Odin.Ink.surface1
        scroll.delegate = self
        composer.modelButton.opens { [weak self] in self.map { $0.composer.modelMenu($0.modelMenu(), permissions: $0.permissionMenu()) } ?? UIMenu() }
        composer.permissionButton.opens { [weak self] in self?.permissionMenu() ?? UIMenu() }
        composer.permissionButton.accessibilityIdentifier = "chat-permission"
        scroll.alwaysBounceVertical = true
        scroll.keyboardDismissMode = .interactive
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.accessibilityIdentifier = "chat"
        scroll.addSubview(column)
        findHighlight.backgroundColor = Odin.Ink.hover
        findHighlight.layer.cornerRadius = Odin.pt(10)
        findHighlight.layer.cornerCurve = .continuous
        findHighlight.isHidden = true
        findHighlight.isUserInteractionEnabled = false
        column.addSubview(findHighlight)
        status.textAlignment = .center
        jump.fill = Odin.Ink.surface3
        jump.layer.shadowOpacity = 0.18
        jump.layer.shadowRadius = 8
        jump.layer.shadowOffset = CGSize(width: 0, height: 2)
        jump.alpha = 0
        jump.onTap = { [weak self] in Haptics.play(.light); self?.toEnd(animated: true) }
        findBar.isHidden = true
        findBar.onChange = { [weak self] query in self?.updateFind(query: query, jump: true) }
        findBar.onStep = { [weak self] delta in self?.stepFind(delta) }
        findBar.onClose = { [weak self] in self?.closeFind() }
        topFade.transform = CGAffineTransform(scaleX: 1, y: -1)
        for part in [scroll, status, fade, topFade, jump, dock, findBar] as [UIView] { view.addSubview(part) }
        dock.backgroundColor = Odin.Ink.surface1
        todoBar.isHidden = true
        todoBar.onResize = { [weak self] in self?.animateDock() }
        dock.addSubview(todoBar)
        dock.addSubview(composer)

        composer.text = store.draft
        composer.quotes = store.quotes
        composer.carry(store.carried) { [weak self] in await self?.picture($0) }
        store.carried = []
        composer.onQuotes = { [weak self] in self?.store.quotes = $0 }
        composer.comments = store.comments
        composer.onComments = { [weak self] in self?.store.comments = $0 }
        composer.onComment = { [weak self] in self?.onComment($0) }
        composer.onEdit = { [weak self] text in
            guard let self else { return }
            // The card's text is never the chat's draft.
            if asking?.progress.holds != true { store.draft = text }
            asking?.edit(text)
        }
        composer.onResize = { [weak self] in self?.animateDock() }
        composer.onSend = { [weak self] in self?.send(mode: $0) }
        composer.onStop = { [weak self] in
            Haptics.play(.stop)
            self?.stopping = true
            self?.attempt { try await $0.stop($1) }
        }
        composer.presenter = self
        view.addSubview(composer.picker.view)
        composer.picker.onLayout = { [weak self] in self?.placePicker() }
        composer.upload = { [model, sessionID] in try await model.upload($0, for: sessionID) }
        composer.uploadShared = { [model, sessionID] in try await model.upload($0, for: sessionID) }
        composer.onVoice = { [weak self] in
            guard let self else { return }
            Haptics.play(.light)
            voice.toggle(session: session, entries: store.entries)
        }
        composer.onVoiceTap = { [weak self] in self?.voice.tap() }
        voice.onChange = { [weak self] in self?.showVoice() }
        voice.onDraft = { [weak self] in
            guard let self else { return }
            asking?.letGo()
            composer.text = store.draft
        }
        voice.onError = { [weak self] in self?.say(VoiceProblem(errorDescription: $0)) }

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(keyboardMoved), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        center.addObserver(self, selector: #selector(wentAway), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(cameBack), name: UIApplication.willEnterForegroundNotification, object: nil)
        follower.follow { [weak self] in self?.sync() }
        // Apart from the rest: a letter changes the draft, and nothing else here.
        words.follow { [weak self] in
            _ = self?.store.draft
            self?.showWords()
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        Perf.moving = { [weak scroll] in scroll.map { $0.isDragging || $0.isDecelerating } ?? false }
        Perf.watchFrames(true)
        cameBack()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        Perf.watchFrames(false)
        // Voice mode belongs to this chat: another chat on screen ends it.
        voice.leave()
        wentAway()
    }

    /// Another chat is opened in place of this one, and has parts of the same kinds.
    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        guard parent == nil else { return }
        for turn in shown.values.map(\.view) + spare {
            turn.removeFromSuperview()
            turn.giveParts()
        }
        shown = [:]
        spare = []
        viewIfLoaded?.setNeedsLayout()
    }

    @objc private func cameBack() {
        guard reading == nil else { return }
        // Catching up on what happened meanwhile is not news to the hand.
        quietUntil = .now + 1.5
        reading = Task { [store] in await store.run() }
    }

    @objc private func wentAway() {
        // With the screen locked, voice mode still follows the chat.
        guard !voice.isOn else { return }
        reading?.cancel()
        reading = nil
    }

    // MARK: - Contents

    private func sync() { Perf.measure("sync") { syncNow() } }

    private func syncNow() {
        let session = session
        // Read here so the follower hears about every one of them.
        let entries = store.entries, outbox = store.outbox, phase = store.phase, features = store.features
        let todos = store.todos, plan = store.plan, quotes = store.quotes, comments = store.comments
        if phase == .terminalOnly { onTerminalOnly(); return }

        switch phase {
        case .loading: status.text = entries.isEmpty ? " " : nil
        case let .failed(reason): status.text = entries.isEmpty ? "Can’t load this chat. \(reason)" : nil
        default: status.text = entries.isEmpty && outbox.isEmpty ? "No messages yet" : nil
        }

        let firstRow = rows.first?.id, hadRows = !rows.isEmpty
        // Turns are nearly always where they were, and stay there. From the
        // first that is not, they are found by their ids.
        var next = rows, count = 0
        var moved: [String: Row]?
        rows = []
        func add(_ id: String, _ kind: Row.Kind, spacing: CGFloat) {
            defer { count += 1 }
            if moved == nil, count >= next.count || next[count].id != id {
                moved = Dictionary(next[count...].map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                next.removeSubrange(count...)
            }
            if moved != nil {
                guard let row = moved?.removeValue(forKey: id) else {
                    versions += 1
                    next.append(Row(id: id, kind: kind, spacing: spacing, version: versions))
                    return
                }
                next.append(row)
            }
            next[count].spacing = spacing
            guard next[count].kind != kind else { return }
            versions += 1
            next[count].kind = kind
            next[count].version = versions
            next[count].before = next[count].shape ?? next[count].before
            next[count].shape = nil
            next[count].measured = nil
        }
        let lastAgent = entries.lastIndex { !$0.message.isUser }
        let mark = session.map { $0.effectiveKind.displayName } ?? ""
        let working = session?.attention == .working
        let queueHeld = session?.queueHeld == true
        let canQueueCtrl = features.contains("queuedControl")
        for (index, entry) in entries.enumerated() {
            if entry.message.isUser {
                let queued = entry.message.isQueued
                let steeringNext = entry.message.isSteeringNext
                let attachments = entry.message.attachments ?? []
                var content = UserTurn.Content(
                    text: entry.message.shownText,
                    pictures: attachments.filter(\.isImage).compactMap(\.url),
                    attachments: attachments,
                    dim: queued && !steeringNext,
                    dashed: queued && !steeringNext,
                    opened: opened[entry.id] ?? false
                )
                var run = Row.Tap.none, remove = Row.Tap.none
                if queued {
                    content.note = steeringNext ? "Steering next" : queueHeld ? "Held" : "Queued"
                    if canQueueCtrl {
                        if !steeringNext {
                            content.action = queueHeld ? "Send" : "Steer"
                            run = .steerQueued(entry.message)
                        }
                        content.removable = true
                        remove = .unqueue(entry.message)
                    } else {
                        content.action = "Remove"
                        run = .unqueue(entry.message)
                    }
                }
                let edit: Row.Tap = queued && canQueueCtrl ? .editQueued(entry.message) : .none
                add(entry.id, .user(content, message: entry.message, run: run, remove: remove, edit: edit), spacing: index == 0 ? 0 : 24)
            } else {
                let live = index == lastAgent && working
                add(entry.id, .agent(entry, live: live, waits: AgentTurn.waits(entry.message, session), activity: live ? session?.activity : nil, mark: mark), spacing: index == 0 ? 0 : 16)
            }
        }
        for item in outbox {
            var content = UserTurn.Content(text: item.text, dim: true, opened: opened[item.id] ?? false)
            var run = Row.Tap.none, remove = Row.Tap.none
            switch item.state {
            case .sending, .sent: break
            case .waiting:
                content.note = "Waiting for \(session.map(model.computerName) ?? "your Mac")"
                content.action = "Remove"
                run = .takeBack(item.id)
            case let .refused(sentence):
                content.note = sentence
                content.action = "Send again"
                content.removable = true
                (run, remove) = (.resend(item.id), .takeBack(item.id))
            case .uncertain:
                content.note = "May not have arrived"
                content.action = "Send again"
                content.removable = true
                (run, remove) = (.resend(item.id), .takeBack(item.id))
            }
            add(item.id, .user(content, message: nil, run: run, remove: remove, edit: .none), spacing: 24)
        }
        next.removeSubrange(count...)
        let grewAbove = hadRows && next.first?.id != firstRow && !atEnd
        let before = scroll.contentSize.height - scroll.contentOffset.y
        rows = next
        lastSession = session
        if isFinding { updateFind(query: findQuery, jump: false) }

        feel(session, outbox)
        showCard(session, plan: features.contains("plan") ? plan : nil, planLive: store.planLive)
        let allTodosDone = !todos.isEmpty && todos.allSatisfy(\.isCompleted)
        let nextShowTodos = features.contains("todos") && !todos.isEmpty && (working || !allTodosDone || todoBar.expanded)
        todoBar.set(todos)
        if nextShowTodos != showTodos {
            showTodos = nextShowTodos
            todoBar.isHidden = !nextShowTodos
            if !nextShowTodos { todoBar.collapse() }
        }
        if picked != nil, picked == session?.model?.id {
            let effortOk = pickedEffort == nil || pickedEffort == session?.model?.effort || (pickedEffort == "default" && session?.model?.effort == nil)
            let speedOk = pickedSpeed == nil || pickedSpeed == session?.model?.speed || (pickedSpeed == "default" && session?.model?.speed == nil)
            if effortOk && speedOk {
                picked = nil
                pickedEffort = nil
                pickedSpeed = nil
            }
        }
        composer.models = models ?? []
        composer.setModel(session)
        showPermission(session, features)
        tell(\.working, working)
        tell(\.canStop, features.contains("stop"))
        tell(\.canSteer, features.contains("messages"))
        tell(\.canAttach, features.contains("upload"))
        if composer.canAttach { composer.addShared(ShareInbox.shared.files(.chat(sessionID))) }
        tell(\.canPickModel, features.contains("chatModel"))
        tell(\.canVoice, features.contains("messages"))
        composer.picker.source = completions(session, features)
        voice.observe(session, entries, outbox)
        if features.contains("chatModel"), models == nil { loadModels() }
        composer.placeholder = session?.approval != nil ? "Reply to deny with a note"
            : session?.ask?.isTerminalMenu == false ? "Type your own answer..." : working ? "Follow up..." : "Message..."
        showWords()
        composer.quotes = quotes
        composer.comments = comments
        asking?.quotes = quotes
        view.setNeedsLayout()
        if grewAbove {
            view.layoutIfNeeded()
            scroll.contentOffset.y = scroll.contentSize.height - before
        }
    }

    /// The composer goes over all of its buttons for each of these.
    private func tell(_ what: ReferenceWritableKeyPath<ComposerView, Bool>, _ now: Bool) {
        if composer[keyPath: what] != now { composer[keyPath: what] = now }
    }

    /// The field shows the draft, or the answer being written to the card.
    private func showWords() {
        let text = asking?.progress.holds == true ? asking?.progress.box : nil
        if composer.text != text ?? store.written { composer.text = text ?? store.written }
    }

    private var watching: Bool {
        view.window != nil && UIApplication.shared.applicationState == .active && Date.now > quietUntil
    }

    private func feel(_ session: SessionRecord?, _ outbox: [ChatStore.Outgoing]) {
        let now = session?.attention
        if lastAttention == .working, let now, now != .working {
            if now != .needsInput, !stopping, watching { Haptics.play(.done) }
            stopping = false
        }
        lastAttention = now
        let said = Set(outbox.compactMap { if case .refused = $0.state { $0.id } else { nil } })
        if !said.isSubset(of: refused), watching { Haptics.play(.refused) }
        refused = said
    }

    private func showCard(_ session: SessionRecord?, plan: String?, planLive: Bool = false) {
        var wanted: (key: String, make: () -> CardView)?
        if let session, session.attention == .needsInput {
            if let approval = session.approval {
                wanted = ("approval:" + approval.id, { [weak self] in
                    ApprovalCard(approval, waiting: session.approvalCount ?? 1) { decision in
                        self?.attempt { try await $0.decide(decision, approval: approval.id, sessionID: $1) }
                    }
                })
            } else if let ask = session.ask, !ask.questions.isEmpty {
                wanted = ("ask:" + ask.id, { [weak self, store] in
                    var progress = store.question?.ask == ask.id ? store.question!.progress : .init()
                    // Text already in the composer is the person's. A Diri 1.0 menu takes only its options.
                    progress.holds = store.draft.isEmpty && !ask.isTerminalMenu
                    weak var card: QuestionCard?
                    let made = QuestionCard(ask, progress: progress, onAnswer: { [weak self] answers in
                        let unsent = card?.progress.unsent ?? ""
                        self?.attempt {
                            try await $0.answer(ask, answers, sessionID: $1)
                            // Words typed for a question answered with a pick were not sent: they are not lost.
                            if !unsent.isEmpty { store.draft = store.draft.isEmpty ? unsent : store.draft + "\n" + unsent }
                        }
                    }, onClose: ask.isTerminalMenu ? nil : { [weak self] in
                        self?.attempt { try await $0.dismiss(ask: ask.id, sessionID: $1) }
                    })
                    card = made
                    made.onQuotesTaken = { store.quotes = [] }
                    made.onChange = { [weak self] progress in
                        store.question = (ask.id, progress)
                        guard let self, progress.holds, self.composer.text != progress.box else { return }
                        self.composer.text = progress.box
                    }
                    store.question = (ask.id, made.progress)
                    return made
                })
            }
        }
        if wanted == nil { wanted = signInCard() }
        if wanted == nil, let plan, !plan.isEmpty {
            wanted = ("plan:\(planLive ? "live" : "ready"):\(plan.count):\(plan.prefix(64))", { [weak self] in
                PlanCard(
                    plan,
                    live: planLive,
                    onExpand: { self?.presentPlanDetail(plan) },
                    onApprove: { self?.decidePlan("approve") },
                    onDismiss: { self?.decidePlan("dismiss") }
                )
            })
        }
        // Another question, or none: what someone did with the last one goes.
        if let session, session.ask?.id != store.question?.ask { store.question = nil }
        guard wanted?.key != card?.key else { return }
        let old = card?.view
        if let wanted {
            let view = wanted.make()
            view.onResize = { [weak self] in self?.animateDock() }
            dock.insertSubview(view, belowSubview: composer)
            card = (wanted.key, view)
            if laidOut, watching { Haptics.play(.asks) }
        } else {
            card = nil
        }
        guard laidOut else { old?.removeFromSuperview(); return }
        view.setNeedsLayout()
        card?.view.alpha = 0
        Odin.animate(0.28, { self.card?.view.alpha = 1; old?.alpha = 0; self.view.layoutIfNeeded() }, done: { old?.removeFromSuperview() })
    }

    /// The last turn failed because its agent is signed out.
    private func signInCard() -> (key: String, make: () -> CardView)? {
        guard store.features.contains("accounts"), store.outbox.isEmpty, let last = store.entries.last?.message else { return nil }
        guard let need = last.signIn else {
            signedInFor = nil // running again: a second refusal asks to sign in again
            return nil
        }
        let done = signedInFor == last.id
        return ("sign-in:\(last.id):\(done)", { [weak self] in
            SignInCard(need.name, signedIn: done, onSignIn: { self?.signIn(need, for: last.id) }, onRetry: {
                self?.attempt { try await $0.accountsClient(for: $1).retry(sessionID: $1) }
            })
        })
    }

    private func signIn(_ need: SignInNeed, for message: String) {
        let flow = AgentSignIn(.again(agent: need.agent), name: need.name, model: model, near: sessionID)
        let sheet = SheetHost(rootView: AgentSignInView(flow: flow).environment(model))
        sheet.modalPresentationStyle = .pageSheet
        sheet.isModalInPresentation = true // Cancel ends the login on the Mac
        sheet.onClosed = { [weak self] in
            flow.settle()
            guard let self, flow.worked else { return }
            signedInFor = message
            sync()
        }
        present(sheet, animated: true)
    }

    private func presentStepDetail(_ step: ChatMessage.Step) {
        guard step.isInspectable else { return }
        Haptics.play(.light)
        let sheet = SheetHost(rootView: ToolDetailView(step: step, sessionID: sessionID, client: model.client(for: sessionID), onOpenFile: { [weak self] path, line in
            self?.dismiss(animated: true) {
                self?.openFile(path: path, line: line)
            }
        }))
        sheet.modalPresentationStyle = .pageSheet
        if let presentation = sheet.sheetPresentationController {
            presentation.detents = [.medium(), .large()]
            presentation.prefersGrabberVisible = true
        }
        present(sheet, animated: true)
    }

    // MARK: - Files, Media & Links

    private func openLink(_ url: URL, in messageID: String? = nil) {
        if let fileRef = FileLinkParser.parseFileURL(url) {
            openFile(path: fileRef.path, line: fileRef.line, in: messageID)
            return
        }
        if FileLinkParser.parseLocalhostURL(url) != nil { Haptics.play(.light) }
        LinkOpener.open(url, sessionID: sessionID, model: model, from: view)
    }

    private func openFile(path: String, line: Int? = nil, in messageID: String? = nil) {
        Haptics.play(.light)
        let preview = FilePreviewController(client: model.client(for: sessionID), sessionID: sessionID, source: .sessionFile(path: path, line: line, messageID: messageID))
        front.present(preview, animated: true)
    }

    private func openMedia(url: String, isVideo: Bool) {
        Haptics.play(.light)
        let source: FilePreviewController.Source = if let web = URL(string: url), url.hasPrefix("http://") || url.hasPrefix("https://") {
            .remoteURL(web, name: web.lastPathComponent, isVideo: isVideo)
        } else {
            .sessionFile(path: url)
        }
        front.present(FilePreviewController(client: model.client(for: sessionID), sessionID: sessionID, source: source), animated: true)
    }

    private func openAttachment(_ attachment: ChatMessage.Attachment) {
        guard let route = attachment.url else { return }
        Haptics.play(.light)
        let source: FilePreviewController.Source = .gatewayRoute(route: route, name: attachment.name, kind: attachment.kind)
        present(FilePreviewController(client: model.client(for: sessionID), sessionID: sessionID, source: source), animated: true)
    }

    // MARK: - Find in chat

    func openFind() {
        guard !isFinding else {
            findBar.focus()
            return
        }
        isFinding = true
        findBar.isHidden = false
        view.setNeedsLayout()
        Odin.animate(0.2) { self.view.layoutIfNeeded() }
        findBar.focus()
        if !findQuery.isEmpty { updateFind(query: findQuery, jump: true) }
    }

    func closeFind() {
        guard isFinding else { return }
        isFinding = false
        findQuery = ""
        findMatches = []
        findIndex = 0
        findHighlight.isHidden = true
        findBar.clear()
        findBar.isHidden = true
        view.endEditing(true)
        view.setNeedsLayout()
        Odin.animate(0.2) { self.view.layoutIfNeeded() }
    }

    private func updateFind(query: String, jump: Bool) {
        findQuery = query
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else {
            findMatches = []
            findIndex = 0
            findBar.setStatus(current: 0, total: 0, hasQuery: false)
            updateFindHighlight()
            return
        }
        var matches: [Int] = []
        for (index, row) in rows.enumerated() where rowMatches(row, needle: needle) {
            matches.append(index)
        }
        findMatches = matches
        if matches.isEmpty {
            findIndex = 0
        } else if jump {
            findIndex = matches.count - 1
        } else {
            findIndex = min(findIndex, matches.count - 1)
        }
        findBar.setStatus(current: matches.isEmpty ? 0 : findIndex + 1, total: matches.count, hasQuery: true)
        updateFindHighlight()
        if jump, !matches.isEmpty { scrollToFindMatch(animated: true) }
    }

    private func stepFind(_ delta: Int) {
        guard !findMatches.isEmpty else { return }
        Haptics.play(.pick)
        findIndex = (findIndex + delta + findMatches.count) % findMatches.count
        findBar.setStatus(current: findIndex + 1, total: findMatches.count, hasQuery: true)
        updateFindHighlight()
        scrollToFindMatch(animated: true)
    }

    private func rowMatches(_ row: Row, needle: String) -> Bool {
        switch row.kind {
        case let .user(content, _, _, _, _):
            return content.text.localizedCaseInsensitiveContains(needle)
        case let .agent(entry, _, _, _, _):
            if entry.message.text.localizedCaseInsensitiveContains(needle) { return true }
            if let steps = entry.message.steps, steps.contains(where: { $0.label.localizedCaseInsensitiveContains(needle) }) {
                return true
            }
            if let error = entry.message.error, error.localizedCaseInsensitiveContains(needle) { return true }
            return false
        }
    }

    private func updateFindHighlight() {
        guard isFinding, !findMatches.isEmpty, findIndex < findMatches.count else {
            findHighlight.isHidden = true
            return
        }
        let row = rows[findMatches[findIndex]]
        let padX = Odin.pt(8), padY = Odin.pt(6)
        findHighlight.frame = CGRect(
            x: columnFrame.minX - padX,
            y: row.y - padY,
            width: columnFrame.width + padX * 2,
            height: row.height + padY * 2
        )
        findHighlight.isHidden = false
        column.sendSubviewToBack(findHighlight)
    }

    private func scrollToFindMatch(animated: Bool) {
        guard !findMatches.isEmpty, findIndex < findMatches.count else { return }
        view.layoutIfNeeded()
        let row = rows[findMatches[findIndex]]
        atEnd = false
        let topInset = scroll.contentInset.top
        let desired = row.y - topInset - Odin.pt(18)
        let minOffset = -topInset
        let maxOffset = max(minOffset, scroll.contentSize.height + scroll.contentInset.bottom - scroll.bounds.height)
        let clamped = min(max(minOffset, desired), maxOffset)
        if animated {
            Odin.animate(0.24) { self.scroll.contentOffset = CGPoint(x: 0, y: clamped) }
        } else {
            scroll.contentOffset = CGPoint(x: 0, y: clamped)
        }
        tile()
    }

    private func presentPlanDetail(_ plan: String) {
        Haptics.play(.light)
        let sheet = SheetHost(rootView: PlanDetailView(
            plan: plan,
            onApprove: { [weak self] in self?.decidePlan("approve") },
            onDismissPlan: { [weak self] in self?.decidePlan("dismiss") }
        ))
        sheet.modalPresentationStyle = .pageSheet
        if let presentation = sheet.sheetPresentationController {
            presentation.detents = [.large()]
            presentation.prefersGrabberVisible = true
        }
        present(sheet, animated: true)
    }

    private func decidePlan(_ action: String) {
        Haptics.play(action == "approve" ? .yes : .light)
        store.clearPlan()
        attempt { try await $0.plan(action, sessionID: $1) }
    }

    private func picture(_ path: String) async -> UIImage? {
        guard let data = try? await model.client(for: sessionID)?.picture(path) else { return nil }
        return await UIImage(data: data)?.byPreparingThumbnail(ofSize: CGSize(width: 240, height: 240))
    }

    // MARK: - Sending

    private func send(mode: SendMode) {
        if sentToSide(composer.text) { return }
        // Quotes and comments go with whatever is sent, a note or an answer too.
        let comments = store.comments
        let words = DiffComments.compose(Quotes.compose(store.quotes, composer.text), comments)
        if let approval = session?.approval, !words.isEmpty {
            Haptics.play(.stop)
            let note = Quotes.note(store.quotes, composer.text)
            // The Mac cuts a long note at its end: comments that don't fit wait for the next message.
            var fit = DiffComments.fitting(comments, beside: note, in: Quotes.longestNote)
            if note.isEmpty, fit.isEmpty { fit = Array(comments.prefix(1)) }
            let said = DiffComments.compose(Quotes.compose(store.quotes, composer.text), fit)
            composer.text = ""
            attempt(with: said, comments: fit) { try await $0.decide(.deny, approval: approval.id, note: DiffComments.compose(note, fit), sessionID: $1) }
            return
        }
        if let asking, session?.ask != nil, !words.isEmpty {
            // Still waiting for the Mac to take the answers.
            guard asking.isUserInteractionEnabled else { return }
            if !asking.progress.holds { store.draft = "" }
            store.quotes = []
            store.comments = []
            asking.quotes = []
            asking.send(words)
            return
        }
        if let ask = session?.ask, !ask.isTerminalMenu, !words.isEmpty {
            Haptics.play(.yes)
            composer.text = ""
            let answers = ask.questions.map { (question: $0.question, labels: [String](), text: Optional(words)) }
            attempt(with: words, comments: comments) { try await $0.answer(ask, answers, sessionID: $1) }
            return
        }
        store.draft = composer.text
        let pictures = composer.takeAttachments()
        store.send(attachments: pictures, mode: mode)
        composer.text = ""
        Haptics.play(.send)
        sync()
        view.layoutIfNeeded()
        toEnd(animated: true)
    }

    private func showVoice() {
        composer.showVoice(on: voice.isOn, line: voice.line(agent: session?.modelTitle?.text ?? session?.effectiveKind.displayName ?? "the agent"),
                           reading: voice.reading)
    }

    // MARK: - Commands, skills and mentions

    /// A chat on another machine has no commands or skills here, as on the
    /// Mac, but its agents can be tagged.
    private func completions(_ session: SessionRecord?, _ features: Set<String>) -> CompletionSource? {
        guard features.contains("skills"), let session else { return nil }
        var mentions: (@MainActor (String) async throws -> DiriClient.MentionList)?
        if features.contains("mentions") {
            mentions = { [model, sessionID] in try await model.mentions($0, for: sessionID) }
        }
        if let host = session.host, !host.isEmpty {
            guard mentions != nil else { return nil }
            return CompletionSource(key: host, load: { DiriClient.SkillList(commands: [], skills: []) },
                                    expand: { DiriClient.ExpandedSkill(name: $0, body: "") }, mentions: mentions)
        }
        // A model chosen here can be of another agent, before the Mac's list says so.
        let picked = picked
        let side = features.contains("sideChat") && session.sideChat == true
        return CompletionSource(key: [picked ?? session.model?.id ?? "", session.effectiveKind.id, session.cwd, side ? SideChat.command : ""].joined(separator: "\n"), load: { [model, sessionID] in
            var list = try await model.skills(for: sessionID, modelID: picked)
            if side, !list.commands.contains(where: { $0.name == SideChat.command }) {
                list.commands.insert(.init(name: SideChat.command, description: "Ask a question without adding to this session"), at: 0)
            }
            return list
        }, expand: { [model, sessionID] in
            try await model.expandSkill($0, for: sessionID)
        }, mentions: mentions)
    }

    private func placePicker() {
        composer.picker.place(over: view.convert(composer.frame, from: dock), top: view.safeAreaInsets.top + Odin.pt(8))
    }

    // MARK: - Model

    private func loadModels() {
        models = []
        Task { [weak self, model] in
            let list = (try? await model.models())?.models.filter { $0.available != false }
            guard let self else { return }
            if let list { models = list } else { models = nil }
            composer.models = list ?? []
        }
    }

    /// The chat's permission, beside its model. A chat in a terminal has the
    /// agent's own, which only the agent changes.
    private func showPermission(_ session: SessionRecord?, _ features: Set<String>) {
        let now = session?.permMode.flatMap(PermissionMode.init)
        if pickedPermission == now { pickedPermission = nil }
        let shown = pickedPermission ?? now
        composer.permissionButton.isHidden = shown == nil || !features.contains("chatPermission") || session?.isOdinChat != true
        if let shown { composer.permissionButton.set(shown) }
        composer.setNeedsLayout()
    }

    private func permissionMenu() -> UIMenu {
        PermissionMode.menu(composer.permissionButton.mode) { [weak self, model, sessionID] choice in
            guard let self else { return }
            Haptics.play(.pick)
            pickedPermission = choice
            showPermission(session, store.features)
            Task { [weak self] in
                do { try await model.setPermission(choice.rawValue, for: sessionID) } catch {
                    guard let self, pickedPermission == choice else { return }
                    pickedPermission = nil
                    showPermission(session, store.features)
                    say(error)
                }
            }
        }
    }

    private func modelMenu() -> UIMenu {
        if models == nil, store.features.contains("chatModel") { loadModels() }
        return ModelMenu.make(
            models ?? [], current: picked ?? session?.model?.id, effort: pickedEffort ?? session?.model?.effort,
            speed: pickedSpeed ?? session?.model?.speed, speeds: store.features.contains("chatSpeed")
        ) { [weak self] in self?.pick($0, effort: $1, speed: $2) }
    }

    private func pick(_ item: DiriClient.Model, effort: String?, speed: String?) {
        let sameModel = item.id == (picked ?? session?.model?.id)
        let sameEffort = effort == nil || effort == (pickedEffort ?? session?.model?.effort)
        let sameSpeed = speed == nil || speed == (pickedSpeed ?? session?.model?.speed)
        guard !(sameModel && sameEffort && sameSpeed) else { return }
        Haptics.play(.pick)
        picked = item.id
        if let effort { pickedEffort = effort }
        if let speed { pickedSpeed = speed }
        let shownEffort = (effort ?? pickedEffort).flatMap { $0 == item.defaultEffort ? "default" : $0 }
        composer.show(picked: item, effort: shownEffort, speed: speed ?? pickedSpeed)
        composer.picker.source = completions(session, store.features)
        Task { [weak self, model, sessionID] in
            do {
                try await model.setModel(item.id, effort: effort, speed: speed, for: sessionID)
            } catch {
                guard let self, picked == item.id else { return }
                picked = nil
                pickedEffort = nil
                pickedSpeed = nil
                composer.show(picked: nil, effort: nil, speed: nil)
                composer.picker.source = completions(session, store.features)
                say(error)
            }
        }
    }

    private func takeBack(_ id: String) {
        Haptics.play(.light)
        store.discard(id)
        asking?.letGo()
        composer.text = store.draft
        composer.quotes = store.quotes
        composer.comments = store.comments
    }

    // MARK: - Quoting

    /// Takes words from the chat into the message being written.
    private func quote(_ words: String) {
        let quotes = Quotes.adding(words, to: store.quotes)
        guard quotes != store.quotes else { return }
        Haptics.play(.light)
        store.quotes = quotes
        composer.quotes = quotes
        composer.focus()
    }

    /// Puts words from another page under what is already being written.
    func write(_ words: String) {
        asking?.letGo()
        store.draft = store.draft.isEmpty ? words : store.draft + "\n\n" + words
        composer.text = store.draft
        composer.focus()
    }

    /// Goes on with the message.
    func write() { composer.focus() }

    /// For the whole of a reply.
    private func replyMenu(_ message: ChatMessage) -> UIMenu? {
        let text = message.text
        guard !text.allSatisfy(\.isWhitespace) else { return nil }
        return UIMenu(children: [
            UIAction(title: "Quote", image: OdinIcon.quote.image(14)) { [weak self] _ in self?.quote(text) },
        ] + sideAction(text) + [
            copyAction(text),
        ] + branchActions(message))
    }

    private func copyAction(_ text: String) -> UIAction {
        UIAction(title: "Copy", image: OdinIcon.copy.image(14)) { _ in
            UIPasteboard.general.string = text
            Haptics.play(.light)
        }
    }

    /// For one paragraph or block of a reply, held.
    private func passageMenu(_ source: String, copy: String, of message: ChatMessage) -> UIMenu {
        let reply = message.text
        return UIMenu(children: [
            UIAction(title: "Quote", image: OdinIcon.quote.image(14)) { [weak self] _ in self?.quote(source) },
            UIAction(title: "Quote reply", image: OdinIcon.chat.image(14)) { [weak self] _ in self?.quote(reply) },
        ] + sideAction(reply) + [
            copyAction(copy),
        ] + branchActions(message))
    }

    // MARK: - Beside the chat, and from an earlier message

    private var asksOnSide: Bool { store.features.contains("sideChat") && session?.sideChat == true }

    private func sideAction(_ reply: String) -> [UIAction] {
        guard asksOnSide else { return [] }
        return [UIAction(title: "Ask in side chat", image: OdinIcon.chat.image(14)) { [weak self] _ in
            self?.store.side.quoting(reply)
            self?.openSide()
        }]
    }

    private func openSide() {
        guard presentedViewController == nil else { return }
        Haptics.play(.light)
        view.endEditing(true)
        let side = SideChatController(sessionID: sessionID, model: model, store: store.side)
        side.onOpenLink = { [weak self] in self?.openLink($0) }
        side.onOpenMedia = { [weak self] in self?.openMedia(url: $0, isVideo: $1) }
        present(side, animated: true)
    }

    /// Where a file opens: over the side chat, when that is what is open.
    private var front: UIViewController { presentedViewController as? SideChatController ?? self }

    /// "/btw" and a question: asked on the side at once, and not a message.
    private func sentToSide(_ words: String) -> Bool {
        guard asksOnSide, composer.attachments.isEmpty, let question = SideChat.question(in: words) else { return false }
        if !store.quotes.isEmpty { store.side.quoting(store.quotes.map(\.text).joined(separator: "\n\n")) }
        if !question.isEmpty { store.side.ask(question) }
        composer.text = ""
        if asking?.progress.holds == true { asking?.edit("") } else { store.draft = "" }
        store.quotes = []
        openSide()
        return true
    }

    /// Not while the agent works, as on the Mac. One on another machine can't be forked: the copy would run on the Mac.
    private var canBranch: Bool {
        store.features.contains("branch") && session?.surface == .chat && session?.attention != .working && session?.attention != .needsInput
    }

    private func branchActions(_ message: ChatMessage) -> [UIMenuElement] {
        guard canBranch else { return [] }
        let turns = store.entries, at = turns.firstIndex { $0.id == message.id } ?? 0
        let asked = message.isUser ? at : turns[..<at].lastIndex { $0.message.isUser }
        // Sending it again starts from there.
        let later = asked.map { turns[($0 + 1)...].contains { $0.message.isUser } } == true ? "Removes the messages after it" : nil
        var actions: [UIAction] = []
        if message.isUser {
            actions.append(UIAction(title: "Edit", subtitle: later, image: OdinIcon.edit.image(14)) { [weak self] _ in self?.edit(message) })
        }
        if asked != nil {
            actions.append(UIAction(title: "Retry", subtitle: later, image: OdinIcon.refresh.image(14)) { [weak self] _ in
                Haptics.play(.send)
                self?.attempt { try await $0.retry(message.id, in: $1) }
            })
        }
        if session?.host?.isEmpty != false {
            actions.append(UIAction(title: "Fork from here", image: OdinIcon.branch.image(14)) { [weak self] _ in self?.fork(from: message) })
        }
        return [UIMenu(options: .displayInline, children: actions)]
    }

    private func sentMenu(_ message: ChatMessage) -> UIMenu {
        UIMenu(children: (message.text.isEmpty ? [] : [copyAction(message.text)]) + branchActions(message))
    }

    /// The fork opens with the message in its field, when it starts before one.
    private func fork(from message: ChatMessage) {
        Haptics.play(.light)
        attempt { model, id in
            let made = try await model.fork(id, at: message.id)
            if message.isUser {
                let store = ChatRegistry.shared.store(for: made.id, model: model), (quotes, _, typed) = Quotes.split(message.text)
                (store.quotes, store.draft, store.carried) = (quotes, typed, message.attachments ?? [])
            }
            model.selectedSessionID = made.id
        }
    }

    private func edit(_ message: ChatMessage) {
        guard presentedViewController == nil else { return }
        Haptics.play(.light)
        let sheet = EditMessageController(message, canAttach: store.features.contains("upload")) { [weak self] in
            await self?.picture($0)
        } upload: { [model, sessionID] in
            try await model.upload($0, for: sessionID)
        } save: { [model, sessionID] in
            try await model.edit(message.id, text: $0, attachments: $1, in: sessionID)
        }
        present(sheet, animated: true)
    }

    private func unqueue(_ message: ChatMessage) {
        Haptics.play(.light)
        attempt { try await $0.client(for: $1)?.unqueue(message.id, sessionID: $1) }
    }

    private func steerQueued(_ message: ChatMessage) {
        Haptics.play(.send)
        attempt { try await $0.steerQueued(message.id, sessionID: $1) }
    }

    private func editQueued(_ message: ChatMessage) {
        Haptics.play(.light)
        // One line to type in, so the quotes stay out of it, and as they were.
        // Comments on the changes, which end it, too.
        let (words, comments) = DiffComments.split(message.text)
        let (_, lead, typed) = Quotes.split(words)
        let alert = UIAlertController(title: "Edit queued message", message: nil, preferredStyle: .alert)
        alert.addTextField { field in
            field.text = typed
            field.placeholder = "Message"
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Save", style: .default) { [weak self, weak alert] _ in
            let words = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let updated = [lead, words, comments].filter { !$0.isEmpty }.joined(separator: "\n\n")
            guard !updated.isEmpty, updated != message.text else { return }
            self?.attempt { try await $0.editQueued(message.id, text: updated, sessionID: $1) }
        })
        present(alert, animated: true)
    }

    private func queuedMenu(for message: ChatMessage) -> UIMenu {
        var actions: [UIAction] = []
        if !message.isSteeringNext {
            actions.append(UIAction(
                title: session?.queueHeld == true ? "Send" : "Steer",
                subtitle: session?.queueHeld == true ? nil : "Send now, while the agent works",
                image: OdinIcon.arrowUp.image(14)
            ) { [weak self] _ in self?.steerQueued(message) })
        }
        actions.append(UIAction(title: "Edit", image: OdinIcon.edit.image(14)) { [weak self] _ in
            self?.editQueued(message)
        })
        actions.append(UIAction(title: "Remove", image: OdinIcon.close.image(14), attributes: .destructive) { [weak self] _ in
            self?.unqueue(message)
        })
        return UIMenu(children: actions)
    }

    /// `words` typed for it come back into the field if they don't arrive.
    private func attempt(with words: String = "", comments: [DiffComment] = [], _ work: @escaping @MainActor (AppModel, String) async throws -> Void) {
        let held = words.isEmpty ? nil : store.hold(words, comments: comments)
        Task {
            var arrived = false
            defer { if let held { store.release(held, arrived: arrived) } }
            do {
                try await work(model, sessionID)
                arrived = true
            } catch let failure as DiriClient.Failure where failure.isAlreadyAnswered {
                // The list that follows shows the answer given on the Mac.
            } catch {
                say(error)
                card?.view.isUserInteractionEnabled = true
                card?.view.alpha = 1
                asking?.reopen()
            }
        }
    }

    // MARK: - Layout

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        Perf.measure("layout") { place() }
    }

    private func place() {
        // A readable column, centred in what the window's safe area leaves.
        let safe = view.safeAreaInsets, room = view.bounds.width - safe.left - safe.right
        let margin = Odin.pt(room >= 700 ? 32 : 15)
        let column = max(0, min(Odin.pt(640), room - margin * 2))
        let left = safe.left + (room - column) / 2

        // The composer keeps clear of the home bar, or sits on the keyboard.
        let bottom = keyboard > 0 ? keyboard + Odin.pt(8) : max(view.safeAreaInsets.bottom - 6, Odin.pt(12))
        var top: CGFloat = 0
        if showTodos {
            let inset = Odin.pt(6)
            let todoHeight = todoBar.height(column - inset * 2)
            todoBar.frame = CGRect(x: left + inset, y: top, width: column - inset * 2, height: todoHeight)
            top += todoHeight + Odin.pt(6)
        }
        let height = composer.height(column)
        if let card = card?.view {
            let gap = Odin.pt(8)
            card.room = view.bounds.height - top - gap - height - bottom
            let tall = card.height(column)
            card.frame = CGRect(x: left, y: top, width: column, height: tall)
            top += tall + gap
        }
        composer.frame = CGRect(x: left, y: top, width: column, height: height)
        let dockHeight = top + height + bottom
        dock.frame = CGRect(x: 0, y: view.bounds.height - dockHeight, width: view.bounds.width, height: dockHeight)
        placePicker()
        fade.frame = CGRect(x: 0, y: dock.frame.minY - Odin.pt(32), width: view.bounds.width, height: Odin.pt(32))
        let side: CGFloat = 40
        jump.frame = CGRect(x: left + column / 2 - side / 2, y: dock.frame.minY - side - 10, width: side, height: side)
        status.frame = CGRect(x: left, y: 0, width: column, height: dock.frame.minY)

        let findHeight: CGFloat = isFinding ? Odin.pt(40) : 0
        findBar.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: findHeight)
        // The chat fades out under the bar, as on the Mac, so the bar needs no line.
        topFade.frame = CGRect(x: 0, y: findHeight, width: view.bounds.width, height: Odin.pt(16))

        let wasAtEnd = atEnd
        scroll.frame = view.bounds
        let insets = UIEdgeInsets(top: findHeight, left: 0, bottom: dockHeight, right: 0)
        if scroll.contentInset != insets {
            scroll.contentInset = insets
            scroll.verticalScrollIndicatorInsets = insets
        }
        // A new width rewraps every turn; the one at the top of the screen
        // stays there, as far through as it was.
        let anchor = wasAtEnd || columnFrame.width == column ? nil : ChatAnchor.find(rows.map { ($0.y, $0.height) }, top: scroll.contentOffset.y)
        var y = Odin.pt(20)
        for index in rows.indices {
            y += Odin.pt(rows[index].spacing)
            measure(&rows[index], column)
            rows[index].y = y
            y += rows[index].height
        }
        y += Odin.pt(24)
        self.column.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: y)
        columnFrame = CGRect(x: left, y: 0, width: column, height: y)
        scroll.contentSize = self.column.bounds.size
        updateFindHighlight()
        if wasAtEnd, !scroll.isDragging, !scroll.isDecelerating {
            toEnd(animated: false)
        } else if let anchor, anchor.index < rows.count {
            let row = rows[anchor.index], highest = max(0, y + insets.bottom - scroll.bounds.height)
            scroll.contentOffset.y = min(max(0, row.y + anchor.fraction * row.height), highest)
        }
        tile()
        if !rows.isEmpty { laidOut = true }
    }

    private func isOpen(_ row: Row) -> Bool {
        guard case let .agent(entry, live, _, _, _) = row.kind else { return false }
        return opened[row.id] ?? AgentTurn.opensByItself(entry.message, live: live)
    }

    /// Heights are kept until the turn, its width, the text size or its open
    /// steps change.
    private func measure(_ row: inout Row, _ width: CGFloat) {
        let open = isOpen(row)
        if let measured = row.measured, measured.width == width, measured.open == open, measured.scale == Odin.scale { return }
        if let measured = row.measured, measured.scale != Odin.scale {
            // Set again in the new size, and shown again.
            row.shape = nil
            versions += 1
            row.version = versions
        }
        switch row.kind {
        case let .agent(entry, _, _, _, _):
            let shape = row.shape ?? AgentTurn.Shape(entry.message, blocks: entry.blocks, after: row.before)
            row.shape = shape
            row.before = nil
            row.height = AgentTurn.height(shape, open: open, width)
        case let .user(content, _, _, _, _):
            row.height = UserTurn.height(content, width)
        }
        row.measured = (width, open, Odin.scale)
    }

    /// How many turns have views, and whether more are on their way, for tests.
    var turnsMade: Int { shown.count }
    var isMakingTurns: Bool { !ahead.isIdle }

    /// Makes the turns near the screen before they are scrolled to.
    private lazy var ahead = FrameStepper { [weak self] in self?.tile(ahead: 1) ?? false }

    /// What is on screen shows now. Turns that are only near it are made one
    /// a frame, so a fling never pays for several at once.
    private func tile() {
        if tile(ahead: 0) { ahead.wake() }
    }

    /// Shows the turns within a screen of what is visible, reusing the views
    /// of those that scrolled away. Makes no more than `ahead` of those that
    /// are not on screen yet, and says whether any are left.
    private func tile(ahead: Int) -> Bool {
        guard columnFrame.width > 0 else { return false }
        let reach = scroll.bounds.insetBy(dx: 0, dy: -max(scroll.bounds.height, 400))
        var low = 0, high = rows.count
        while low < high {
            let middle = (low + high) / 2
            if rows[middle].y + rows[middle].height < reach.minY { low = middle + 1 } else { high = middle }
        }
        var wanted: [Int] = []
        var index = low
        while index < rows.count, rows[index].y <= reach.maxY {
            wanted.append(index)
            index += 1
        }
        let keep = Set(wanted.map { rows[$0].id })
        for (id, item) in shown where !keep.contains(id) {
            shown[id] = nil
            if spare.count < 12 {
                item.view.rest()
                spare.append(item.view)
            } else { item.view.removeFromSuperview() }
        }
        let start = Perf.on ? CACurrentMediaTime() : 0
        let before = shown.count
        var ahead = ahead, more = false
        for index in wanted {
            let row = rows[index]
            if shown[row.id] == nil, row.y > scroll.bounds.maxY || row.y + row.height < scroll.bounds.minY {
                guard ahead > 0 else { more = true; continue }
                ahead -= 1
            }
            show(row)
        }
        if Perf.on, shown.count != before || CACurrentMediaTime() - start > 0.002 { Perf.note("tile", (CACurrentMediaTime() - start) * 1000) }
        return more
    }

    private func reuse<View: TurnView>(_ make: () -> View) -> View {
        if let index = spare.firstIndex(where: { $0 is View }), let view = spare.remove(at: index) as? View { return view }
        return make()
    }

    private func show(_ row: Row) {
        let current = shown[row.id]
        var view = current?.view
        if current?.version != row.version {
            switch row.kind {
            case let .agent(entry, live, _, _, _):
                let turn = view as? AgentTurn ?? reuse { AgentTurn() }
                let id = row.id
                let messageID = entry.message.id
                turn.onQuote = { [weak self] in self?.quote($0) }
                turn.contextMenu = { [weak self] in self?.replyMenu(entry.message) }
                turn.passageMenu = { [weak self] in self?.passageMenu($0, copy: $1, of: entry.message) }
                turn.mediaContext = (sessionID, model.client(for: sessionID))
                turn.onOpenLink = { [weak self] url in self?.openLink(url, in: messageID) }
                turn.onOpenMedia = { [weak self] url, isVideo in self?.openMedia(url: url, isVideo: isVideo) }
                turn.set(entry, shape: row.shape ?? AgentTurn.Shape(entry.message, blocks: entry.blocks), session: lastSession, live: live, open: isOpen(row))
                turn.onToggle = { [weak self] open in
                    self?.opened[id] = open
                    self?.settle()
                }
                turn.onWrap = { [weak self] in
                    guard let self, let index = rows.firstIndex(where: { $0.id == id }) else { return }
                    rows[index].measured = nil
                    settle()
                }
                turn.onSelectStep = { [weak self] step in
                    self?.presentStepDetail(step)
                }
                view = turn
            case let .user(content, message, run, remove, edit):
                let turn = view as? UserTurn ?? reuse { UserTurn() }
                turn.load = { [weak self] in await self?.picture($0) }
                turn.onOpenLink = { [weak self, id = message?.id] url in self?.openLink(url, in: id) }
                turn.onTapAttachment = { [weak self] att in self?.openAttachment(att) }
                turn.onTapBubble = edit == .none ? nil : { [weak self] in self?.tap(edit) }
                let id = row.id
                turn.onToggleQuotes = { [weak self] in
                    self?.opened[id] = !content.opened
                    self?.sync()
                    self?.settle()
                }
                turn.contextMenu = if let message, message.isQueued, store.features.contains("queuedControl") {
                    { [weak self] in self?.queuedMenu(for: message) }
                } else if let message, !message.isQueued, store.features.contains("branch") {
                    { [weak self] in self?.sentMenu(message) }
                } else { nil }
                turn.set(
                    content,
                    remove: remove == .none ? nil : { [weak self] in self?.tap(remove) },
                    run == .none ? nil : { [weak self] in self?.tap(run) }
                )
                view = turn
            }
            if let current, current.view !== view { current.view.removeFromSuperview() }
            view?.isHidden = false
        }
        guard let view else { return }
        shown[row.id] = (view, row.version)
        let frame = CGRect(x: columnFrame.minX, y: row.y, width: columnFrame.width, height: row.height)
        if view !== current?.view {
            if view.superview === column { column.bringSubviewToFront(view) } else { column.addSubview(view) }
            UIView.performWithoutAnimation {
                view.frame = frame
                view.layoutIfNeeded()
            }
        } else if view.frame != frame {
            view.frame = frame
        }
    }

    private func tap(_ what: Row.Tap) {
        switch what {
        case .none: break
        case let .unqueue(message): unqueue(message)
        case let .steerQueued(message): steerQueued(message)
        case let .editQueued(message): editQueued(message)
        case let .takeBack(id): takeBack(id)
        case let .resend(id): Task { await store.deliver(id) }
        }
    }

    /// A step list opened or closed: the rest of the chat moves with it.
    private func settle() {
        // What was tapped stays under the finger.
        atEnd = false
        view.setNeedsLayout()
        Odin.animate { self.view.layoutIfNeeded(); self.shown.values.forEach { $0.view.layoutIfNeeded() } }
        scrollViewDidScroll(scroll)
    }

    private func animateDock() {
        guard laidOut else { view.setNeedsLayout(); return }
        view.setNeedsLayout()
        Odin.animate(0.2) { self.view.layoutIfNeeded() }
    }

    private var endOffset: CGFloat { max(0, scroll.contentSize.height + scroll.contentInset.bottom - scroll.bounds.height) }

    private func toEnd(animated: Bool) {
        atEnd = true
        let target = CGPoint(x: 0, y: endOffset)
        if animated { Odin.animate { self.scroll.contentOffset = target } } else { scroll.contentOffset = target }
    }

    func scrollViewDidScroll(_ scroll: UIScrollView) {
        let away = endOffset - scroll.contentOffset.y
        if scroll.isDragging || scroll.isDecelerating { atEnd = away < 24 }
        let show = away > 240
        if (jump.alpha > 0) != show { Odin.animate(0.18) { self.jump.alpha = show ? 1 : 0 } }
        tile()
        // One page at a time, asked for a few screens before the top so it
        // is usually there before the reader is.
        if scroll.isDragging || scroll.isDecelerating, scroll.contentOffset.y < max(400, scroll.bounds.height * 3), store.hasEarlier, earlier == nil {
            Perf.note("earlier", 0)
            earlier = Task { [weak self, store] in
                await store.loadEarlier()
                self?.earlier = nil
            }
        }
    }

    @objc private func keyboardMoved(_ note: Notification) {
        guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect, view.window != nil else { return }
        let local = view.convert(frame, from: nil)
        let covered = max(0, view.bounds.maxY - local.minY)
        keyboard = covered > view.safeAreaInsets.bottom ? covered : 0
        let duration = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
        let curve = note.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt ?? 7
        view.setNeedsLayout()
        UIView.animate(withDuration: duration, delay: 0, options: [UIView.AnimationOptions(rawValue: curve << 16), .beginFromCurrentState]) {
            self.view.layoutIfNeeded()
        }
    }
}

/// A turn as the chat holds it: what it shows, and where it goes once measured.
private struct Row {
    enum Tap: Equatable {
        case none
        case unqueue(ChatMessage)
        case steerQueued(ChatMessage)
        case editQueued(ChatMessage)
        case takeBack(String)
        case resend(String)
    }

    enum Kind: Equatable {
        case agent(ChatStore.Entry, live: Bool, waits: Bool, activity: String?, mark: String)
        case user(UserTurn.Content, message: ChatMessage?, run: Tap, remove: Tap, edit: Tap)
    }

    let id: String
    var kind: Kind
    var spacing: CGFloat
    /// Changes whenever `kind` does, so a view knows to show it again.
    var version: Int
    var shape: AgentTurn.Shape?
    /// The shape it had until `kind` changed.
    var before: AgentTurn.Shape?
    var height: CGFloat = 0
    var measured: (width: CGFloat, open: Bool, scale: CGFloat)?
    var y: CGFloat = 0
}

/// Text dissolves into the page above the composer.
final class FadeView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        paint()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        paint()
    }

    private func paint() {
        let color = Odin.Ink.surface1.resolvedColor(with: traitCollection)
        (layer as? CAGradientLayer)?.colors = [color.withAlphaComponent(0).cgColor, color.cgColor]
    }
}

/// Which turn is at the top of a chat, and how far through it, to keep in
/// place while the turns rewrap at a new width.
struct ChatAnchor: Equatable {
    var index: Int
    var fraction: CGFloat

    static func find(_ rows: [(y: CGFloat, height: CGFloat)], top: CGFloat) -> ChatAnchor? {
        guard let index = rows.firstIndex(where: { $0.y + $0.height > top }) else { return nil }
        let row = rows[index]
        return ChatAnchor(index: index, fraction: row.height > 0 ? min(max((top - row.y) / row.height, 0), 1) : 0)
    }
}

/// Hairline-separated bar at the top of a chat for in-transcript search.
@MainActor
private final class ChatFindBar: UIView, UITextFieldDelegate {
    var onChange: (String) -> Void = { _ in }
    var onStep: (Int) -> Void = { _ in }
    var onClose: () -> Void = {}

    private let icon = UIImageView(image: OdinIcon.search.image(14))
    private let field = UITextField()
    private let counter = UILabel()
    private let prevButton = OdinButton(.chevronUp, 13, label: "Previous match")
    private let nextButton = OdinButton(.chevronDown, 13, label: "Next match")
    private let close = OdinButton(.close, 13, label: "Close find")
    private let line = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = Odin.Ink.surface1
        clipsToBounds = true
        accessibilityIdentifier = "chat-find-bar"

        icon.tintColor = Odin.Ink.muted
        icon.contentMode = .center

        field.delegate = self
        field.font = Odin.font(13.5)
        field.textColor = Odin.Ink.text
        field.tintColor = Odin.Ink.text
        field.attributedPlaceholder = NSAttributedString(string: "Find in chat", attributes: [.foregroundColor: Odin.Ink.muted])
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.returnKeyType = .search
        field.accessibilityIdentifier = "chat-find-field"
        field.addTarget(self, action: #selector(edited), for: .editingChanged)

        counter.font = UIFont.monospacedDigitSystemFont(ofSize: 11.5 * Odin.scale, weight: .regular)
        counter.textColor = Odin.Ink.muted
        counter.textAlignment = .right
        counter.accessibilityIdentifier = "chat-find-count"

        prevButton.tintColor = Odin.Ink.secondary
        prevButton.isEnabled = false
        prevButton.accessibilityIdentifier = "chat-find-prev"
        prevButton.onTap = { [weak self] in self?.onStep(-1) }

        nextButton.tintColor = Odin.Ink.secondary
        nextButton.isEnabled = false
        nextButton.accessibilityIdentifier = "chat-find-next"
        nextButton.onTap = { [weak self] in self?.onStep(1) }

        close.tintColor = Odin.Ink.secondary
        close.accessibilityIdentifier = "chat-find-close"
        close.onTap = { [weak self] in self?.onClose() }

        line.backgroundColor = Odin.Ink.border

        for view in [icon, field, counter, prevButton, nextButton, close, line] as [UIView] { addSubview(view) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func focus() { field.becomeFirstResponder() }

    func clear() {
        field.text = ""
        setStatus(current: 0, total: 0, hasQuery: false)
    }

    func setStatus(current: Int, total: Int, hasQuery: Bool) {
        if !hasQuery {
            counter.text = nil
        } else if total == 0 {
            counter.text = "No matches"
        } else {
            counter.text = "\(current) of \(total)"
        }
        prevButton.isEnabled = total > 1
        nextButton.isEnabled = total > 1
        setNeedsLayout()
    }

    @objc private func edited() {
        onChange(field.text ?? "")
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        onStep(1)
        return false
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let h = bounds.height, midY = h / 2
        let side = Odin.pt(14), btn = Odin.pt(30)
        line.frame = CGRect(x: 0, y: h - 1, width: bounds.width, height: 1)

        close.frame = CGRect(x: bounds.width - Odin.pt(8) - btn, y: midY - btn / 2, width: btn, height: btn)
        nextButton.frame = CGRect(x: close.frame.minX - btn, y: midY - btn / 2, width: btn, height: btn)
        prevButton.frame = CGRect(x: nextButton.frame.minX - btn, y: midY - btn / 2, width: btn, height: btn)

        counter.sizeToFit()
        let countW = counter.text?.isEmpty == false ? ceil(counter.bounds.width) : 0
        let countX = prevButton.frame.minX - Odin.pt(6) - countW
        counter.frame = CGRect(x: countX, y: 0, width: countW, height: h)

        let iconSide = Odin.pt(16)
        icon.frame = CGRect(x: side, y: midY - iconSide / 2, width: iconSide, height: iconSide)
        let fieldX = icon.frame.maxX + Odin.pt(8)
        let fieldEnd = countW > 0 ? countX - Odin.pt(8) : prevButton.frame.minX - Odin.pt(6)
        field.frame = CGRect(x: fieldX, y: 0, width: max(0, fieldEnd - fieldX), height: h)
    }
}
