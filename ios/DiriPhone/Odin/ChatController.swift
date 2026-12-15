import SwiftUI
import UIKit

/// A chat as Odin shows it, with the composer and anything the agent asks
/// docked at the bottom.
@MainActor
final class ChatController: UIViewController, UIScrollViewDelegate {
    var onTerminalOnly: () -> Void = {}

    private let sessionID: String
    private let model: AppModel
    private let store: ChatStore
    private let follower = Follower()
    private let scroll = UIScrollView(), column = UIView()
    private let dock = UIView(), fade = FadeView(), jump = OdinButton(.arrowDown, 16, label: "Latest")
    private let composer: ComposerView
    private let todoBar = TodoBar()
    private var showTodos = false
    private var card: (key: String, view: CardView)?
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
    /// The Mac's models to switch to, `nil` until asked for; `picked` waits for the list to show it.
    private var models: [DiriClient.Model]?
    private var picked: String?
    private var pickedEffort: String?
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
        composer.modelButton.opens { [weak self] in self?.modelMenu() ?? UIMenu() }
        scroll.alwaysBounceVertical = true
        scroll.keyboardDismissMode = .interactive
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.accessibilityIdentifier = "chat"
        scroll.addSubview(column)
        status.textAlignment = .center
        jump.fill = Odin.Ink.surface3
        jump.layer.shadowOpacity = 0.18
        jump.layer.shadowRadius = 8
        jump.layer.shadowOffset = CGSize(width: 0, height: 2)
        jump.alpha = 0
        jump.onTap = { [weak self] in Haptics.play(.light); self?.toEnd(animated: true) }
        for part in [scroll, status, fade, jump, dock] as [UIView] { view.addSubview(part) }
        dock.backgroundColor = Odin.Ink.surface1
        todoBar.isHidden = true
        todoBar.onResize = { [weak self] in self?.animateDock() }
        dock.addSubview(todoBar)
        dock.addSubview(composer)

        composer.text = store.draft
        composer.onEdit = { [weak self] in self?.store.draft = $0 }
        composer.onResize = { [weak self] in self?.animateDock() }
        composer.onSend = { [weak self] in self?.send(steer: $0) }
        composer.onStop = { [weak self] in
            Haptics.play(.stop)
            self?.stopping = true
            self?.attempt { try await $0.stop($1) }
        }
        composer.presenter = self
        composer.upload = { [model, sessionID] in try await model.upload($0, for: sessionID) }
        composer.onVoice = { [weak self] in
            guard let self else { return }
            Haptics.play(.light)
            voice.toggle(session: session, entries: store.entries)
        }
        composer.onVoiceTap = { [weak self] in self?.voice.tap() }
        voice.onChange = { [weak self] in self?.showVoice() }
        voice.onDraft = { [weak self] in
            guard let self else { return }
            composer.text = store.draft
        }
        voice.onError = { [weak self] in self?.say(VoiceProblem(errorDescription: $0)) }

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(keyboardMoved), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        center.addObserver(self, selector: #selector(wentAway), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(cameBack), name: UIApplication.willEnterForegroundNotification, object: nil)
        follower.follow { [weak self] in self?.sync() }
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
        let todos = store.todos, plan = store.plan
        if phase == .terminalOnly { onTerminalOnly(); return }

        switch phase {
        case .loading: status.text = entries.isEmpty ? " " : nil
        case let .failed(reason): status.text = entries.isEmpty ? "Can’t load this chat. \(reason)" : nil
        default: status.text = entries.isEmpty && outbox.isEmpty ? "No messages yet" : nil
        }

        var old = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var next: [Row] = []
        func add(_ id: String, _ kind: Row.Kind, spacing: CGFloat) {
            if var row = old.removeValue(forKey: id) {
                if row.kind != kind {
                    versions += 1
                    row.kind = kind
                    row.version = versions
                    row.shape = nil
                    row.measured = nil
                }
                row.spacing = spacing
                next.append(row)
            } else {
                versions += 1
                next.append(Row(id: id, kind: kind, spacing: spacing, version: versions))
            }
        }
        let lastAgent = entries.lastIndex { !$0.message.isUser }
        let mark = session.map { $0.effectiveKind.displayName } ?? ""
        for (index, entry) in entries.enumerated() {
            if entry.message.isUser {
                let queued = entry.message.isQueued
                let content = UserTurn.Content(text: entry.message.text, pictures: (entry.message.attachments ?? []).compactMap(\.url),
                                               note: queued ? "Queued" : nil, dim: queued, action: queued ? "Remove" : nil)
                add(entry.id, .user(content, run: queued ? .unqueue(entry.message) : .none, remove: .none), spacing: index == 0 ? 0 : 24)
            } else {
                let live = index == lastAgent && session?.attention == .working
                add(entry.id, .agent(entry, live: live, activity: live ? session?.activity : nil, mark: mark), spacing: index == 0 ? 0 : 16)
            }
        }
        for item in outbox {
            var content = UserTurn.Content(text: item.text, dim: true)
            var run = Row.Tap.none, remove = Row.Tap.none
            switch item.state {
            case .sending: break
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
            add(item.id, .user(content, run: run, remove: remove), spacing: 24)
        }
        let grewAbove = !rows.isEmpty && next.first?.id != rows.first?.id && !atEnd
        let before = scroll.contentSize.height - scroll.contentOffset.y
        rows = next
        lastSession = session

        feel(session, outbox)
        showCard(session, plan: features.contains("plan") ? plan : nil)
        let working = session?.attention == .working
        let allTodosDone = !todos.isEmpty && todos.allSatisfy(\.isCompleted)
        let nextShowTodos = features.contains("todos") && !todos.isEmpty && (working || !allTodosDone || todoBar.expanded)
        todoBar.set(todos)
        if nextShowTodos != showTodos {
            showTodos = nextShowTodos
            todoBar.isHidden = !nextShowTodos
            if !nextShowTodos { todoBar.collapse() }
        }
        if picked != nil, picked == session?.model?.id {
            if pickedEffort == nil || pickedEffort == session?.model?.effort || (pickedEffort == "default" && session?.model?.effort == nil) {
                picked = nil
                pickedEffort = nil
            }
        }
        composer.setModel(session)
        composer.working = working
        composer.canStop = features.contains("stop")
        composer.canSteer = features.contains("messages")
        composer.canAttach = features.contains("upload")
        composer.canPickModel = features.contains("chatModel")
        composer.canVoice = features.contains("messages")
        voice.observe(session, entries, outbox)
        if features.contains("chatModel"), models == nil { loadModels() }
        composer.placeholder = session?.approval != nil ? "Reply to deny with a note"
            : session?.ask != nil ? "Type your own answer..." : working ? "Queue follow-up..." : "Message..."
        if composer.text != store.draft { composer.text = store.draft }
        view.setNeedsLayout()
        if grewAbove {
            view.layoutIfNeeded()
            scroll.contentOffset.y = scroll.contentSize.height - before
        }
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

    private func showCard(_ session: SessionRecord?, plan: String?) {
        var wanted: (key: String, make: () -> CardView)?
        if let session, session.attention == .needsInput {
            if let approval = session.approval {
                wanted = ("approval:" + approval.id, { [weak self] in
                    ApprovalCard(approval, waiting: session.approvalCount ?? 1) { decision in
                        self?.attempt { try await $0.decide(decision, approval: approval.id, sessionID: $1) }
                    }
                })
            } else if let ask = session.ask {
                wanted = ("ask:" + ask.id, { [weak self] in
                    QuestionCard(ask, onAnswer: { answers in
                        self?.attempt { try await $0.answer(ask: ask.id, answers: answers, sessionID: $1) }
                    }, onClose: {
                        self?.attempt { try await $0.dismiss(ask: ask.id, sessionID: $1) }
                    })
                })
            } else if let detail = session.needsInput, let options = detail.options, !options.isEmpty {
                // A Diri 1.0 Mac: the numbered menu in the agent's terminal.
                let question = AgentAsk.Question(header: nil, question: detail.promptExcerpt ?? detail.summary ?? "Waiting for you",
                                                 multiSelect: false, options: options.map { .init(label: $0) })
                wanted = ("menu:" + question.question, { [weak self] in
                    QuestionCard(AgentAsk(id: "menu", questions: [question]), onAnswer: { answers in
                        guard let label = answers.first?.labels.first, let index = options.firstIndex(of: label) else { return }
                        self?.attempt { try await $0.pickTerminalOption(index, sessionID: $1) }
                    }, onClose: nil)
                })
            }
        }
        if wanted == nil, let plan, !plan.isEmpty {
            wanted = ("plan:\(plan.count):\(plan.prefix(64))", { [weak self] in
                PlanCard(
                    plan,
                    onExpand: { self?.presentPlanDetail(plan) },
                    onApprove: { self?.decidePlan("approve") },
                    onDismiss: { self?.decidePlan("dismiss") }
                )
            })
        }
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

    private func presentStepDetail(_ step: ChatMessage.Step) {
        guard step.detail?.hasBody == true else { return }
        Haptics.play(.light)
        let sheet = SheetHost(rootView: ToolDetailView(step: step))
        sheet.modalPresentationStyle = .pageSheet
        if let presentation = sheet.sheetPresentationController {
            presentation.detents = [.medium(), .large()]
            presentation.prefersGrabberVisible = true
        }
        present(sheet, animated: true)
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

    private func send(steer: Bool) {
        let words = composer.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let approval = session?.approval, !words.isEmpty {
            Haptics.play(.stop)
            clearDraft()
            attempt { try await $0.decide(.deny, approval: approval.id, note: words, sessionID: $1) }
            return
        }
        if let ask = session?.ask, !words.isEmpty {
            Haptics.play(.yes)
            clearDraft()
            let answers = (card?.view as? QuestionCard)?.answers(own: words) ?? ask.questions.map { (question: $0.question, labels: [String](), text: Optional(words)) }
            attempt { try await $0.answer(ask: ask.id, answers: answers, sessionID: $1) }
            return
        }
        store.draft = composer.text
        let pictures = composer.takeAttachments()
        store.send(attachments: pictures, steer: steer)
        composer.text = ""
        Haptics.play(.send)
        sync()
        view.layoutIfNeeded()
        toEnd(animated: true)
    }

    private func showVoice() {
        composer.showVoice(on: voice.isOn, line: voice.line(agent: session?.model?.label ?? session?.effectiveKind.displayName ?? "the agent"),
                           reading: voice.reading)
    }

    private func clearDraft() {
        store.draft = ""
        composer.text = ""
    }

    // MARK: - Model

    private func loadModels() {
        models = []
        Task { [weak self, model] in
            let list = (try? await model.models())?.models.filter { $0.available != false }
            guard let self else { return }
            if let list { models = list } else { models = nil }
        }
    }

    private func modelMenu() -> UIMenu {
        let current = picked ?? session?.model?.id
        let activeModel = (models ?? []).first { $0.id == current }
        let currentEffort = pickedEffort ?? session?.model?.effort ?? activeModel?.effort ?? activeModel?.defaultEffort
        var children: [UIMenuElement] = []
        if let activeModel, let efforts = activeModel.efforts, efforts.count > 1 {
            children.append(UIMenu(title: "Reasoning effort", options: .displayInline, children: efforts.map { level in
                let isSelected = (currentEffort ?? activeModel.defaultEffort ?? "medium") == level
                return UIAction(title: DiriClient.Model.effortLabel(level), state: isSelected ? .on : .off) { [weak self] _ in
                    self?.pick(activeModel, effort: level)
                }
            }))
        }
        var order: [String] = []
        for item in models ?? [] where !order.contains(item.provider) { order.append(item.provider) }
        children.append(contentsOf: order.map { provider in
            UIMenu(options: .displayInline, children: (models ?? []).filter { $0.provider == provider }.map { item in
                let logo = OdinLogo(kind: provider)
                let image = logo.map { $0.image(15).withTintColor($0.tint, renderingMode: .alwaysOriginal) }
                return UIAction(title: item.label, image: image, state: item.id == current ? .on : .off) { [weak self] _ in
                    self?.pick(item, effort: nil)
                }
            })
        })
        return UIMenu(children: children)
    }

    private func pick(_ item: DiriClient.Model, effort: String?) {
        let sameModel = item.id == (picked ?? session?.model?.id)
        let sameEffort = effort == nil || effort == (pickedEffort ?? session?.model?.effort)
        guard !(sameModel && sameEffort) else { return }
        Haptics.play(.pick)
        picked = item.id
        pickedEffort = effort
        let shownEffort = effort.flatMap { $0 == item.defaultEffort ? "default" : $0 }
        composer.show(picked: item, effort: shownEffort)
        Task { [weak self, model, sessionID] in
            do {
                try await model.setModel(item.id, effort: effort, for: sessionID)
            } catch {
                guard let self, picked == item.id else { return }
                picked = nil
                pickedEffort = nil
                composer.show(picked: nil, effort: nil)
                say(error)
            }
        }
    }

    private func takeBack(_ id: String) {
        Haptics.play(.light)
        store.discard(id)
        composer.text = store.draft
    }

    private func unqueue(_ message: ChatMessage) {
        Haptics.play(.light)
        attempt { try await $0.client(for: $1)?.unqueue(message.id, sessionID: $1) }
    }

    private func attempt(_ work: @escaping @MainActor (AppModel, String) async throws -> Void) {
        Task {
            do {
                try await work(model, sessionID)
            } catch let failure as DiriClient.Failure where failure.isAlreadyAnswered {
                // The list that follows shows the answer given on the Mac.
            } catch {
                say(error)
                card?.view.isUserInteractionEnabled = true
                card?.view.alpha = 1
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
        if let card = card?.view {
            let inset = Odin.pt(6)
            let height = card.height(column - inset * 2)
            card.frame = CGRect(x: left + inset, y: top, width: column - inset * 2, height: height)
            top += height + Odin.pt(6)
        }
        let height = composer.height(column)
        composer.frame = CGRect(x: left, y: top, width: column, height: height)
        let dockHeight = top + height + bottom
        dock.frame = CGRect(x: 0, y: view.bounds.height - dockHeight, width: view.bounds.width, height: dockHeight)
        fade.frame = CGRect(x: 0, y: dock.frame.minY - Odin.pt(32), width: view.bounds.width, height: Odin.pt(32))
        let side: CGFloat = 40
        jump.frame = CGRect(x: left + column / 2 - side / 2, y: dock.frame.minY - side - 10, width: side, height: side)
        status.frame = CGRect(x: left, y: 0, width: column, height: dock.frame.minY)

        let wasAtEnd = atEnd
        scroll.frame = view.bounds
        let insets = UIEdgeInsets(top: 0, left: 0, bottom: dockHeight, right: 0)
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
        guard case let .agent(entry, live, _, _) = row.kind else { return false }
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
        case let .agent(entry, _, _, _):
            let shape = row.shape ?? AgentTurn.Shape(entry.message, blocks: entry.blocks)
            row.shape = shape
            row.height = AgentTurn.height(shape, open: open, width)
        case let .user(content, _, _):
            row.height = UserTurn.height(content, width)
        }
        row.measured = (width, open, Odin.scale)
    }

    /// Shows the turns within a screen of what is visible, reusing the views
    /// of those that scrolled away.
    private func tile() {
        guard columnFrame.width > 0 else { return }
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
            item.view.removeFromSuperview()
            shown[id] = nil
            if spare.count < 12 { spare.append(item.view) }
        }
        let start = Perf.on ? CACurrentMediaTime() : 0
        let before = shown.count
        // What is on screen shows now. Turns that are only near it are made
        // one per frame, so a fling never pays for several at once.
        var ahead = 1
        for index in wanted {
            let row = rows[index]
            if shown[row.id] == nil, row.y > scroll.bounds.maxY || row.y + row.height < scroll.bounds.minY {
                guard ahead > 0 else { continueTiling(); continue }
                ahead -= 1
            }
            show(row)
        }
        if Perf.on, shown.count != before || CACurrentMediaTime() - start > 0.002 { Perf.note("tile", (CACurrentMediaTime() - start) * 1000) }
    }

    private var tiling = false

    /// Comes back next frame for the turns near the screen still to be made.
    private func continueTiling() {
        guard !tiling else { return }
        tiling = true
        DispatchQueue.main.async { [weak self] in
            self?.tiling = false
            self?.tile()
        }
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
            case let .agent(entry, live, _, _):
                let turn = view as? AgentTurn ?? reuse { AgentTurn() }
                let id = row.id
                turn.set(entry, shape: row.shape ?? AgentTurn.Shape(entry.message, blocks: entry.blocks), session: lastSession, live: live, open: isOpen(row))
                turn.onToggle = { [weak self] open in
                    self?.opened[id] = open
                    self?.settle()
                }
                turn.onSelectStep = { [weak self] step in
                    self?.presentStepDetail(step)
                }
                view = turn
            case let .user(content, run, remove):
                let turn = view as? UserTurn ?? reuse { UserTurn() }
                turn.load = { [weak self] in await self?.picture($0) }
                turn.set(content, remove: remove == .none ? nil : { [weak self] in self?.tap(remove) }, run == .none ? nil : { [weak self] in self?.tap(run) })
                view = turn
            }
            if let current, current.view !== view { current.view.removeFromSuperview() }
        }
        guard let view else { return }
        shown[row.id] = (view, row.version)
        let frame = CGRect(x: columnFrame.minX, y: row.y, width: columnFrame.width, height: row.height)
        if view.superview !== column {
            column.addSubview(view)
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
        case takeBack(String)
        case resend(String)
    }

    enum Kind: Equatable {
        case agent(ChatStore.Entry, live: Bool, activity: String?, mark: String)
        case user(UserTurn.Content, run: Tap, remove: Tap)
    }

    let id: String
    var kind: Kind
    var spacing: CGFloat
    /// Changes whenever `kind` does, so a view knows to show it again.
    var version: Int
    var shape: AgentTurn.Shape?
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
