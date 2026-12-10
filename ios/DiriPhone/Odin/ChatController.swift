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
    private var card: (key: String, view: CardView)?
    private var turns: [(id: String, view: TurnView, spacing: CGFloat)] = []
    private let status = UILabel(Odin.font(Odin.body), Odin.Ink.muted, lines: 0)
    private var voice: UIViewController?
    private var reading: Task<Void, Never>?
    private var keyboard: CGFloat = 0
    private var atEnd = true
    private var laidOut = false
    /// What was last known of the agent and of messages the Mac refused, to
    /// tell a change from what was there already.
    private var lastAttention: AttentionLevel?
    private var refused: Set<String> = []
    private var stopping = false
    private var quietUntil = Date.distantPast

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
        composer.onVoice = { [weak self] in self?.startVoice() }
        composer.presenter = self
        composer.upload = { [model, sessionID] in try await model.upload($0, for: sessionID) }

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(keyboardMoved), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        center.addObserver(self, selector: #selector(wentAway), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(cameBack), name: UIApplication.willEnterForegroundNotification, object: nil)
        follower.follow { [weak self] in self?.sync() }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        cameBack()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        wentAway()
    }

    @objc private func cameBack() {
        guard reading == nil else { return }
        // Catching up on what happened meanwhile is not news to the hand.
        quietUntil = .now + 1.5
        reading = Task { [store] in await store.run() }
    }

    @objc private func wentAway() {
        reading?.cancel()
        reading = nil
    }

    // MARK: - Contents

    private func sync() {
        let session = session
        // Read here so the follower hears about every one of them.
        let entries = store.entries, outbox = store.outbox, phase = store.phase, features = store.features
        if phase == .terminalOnly { onTerminalOnly(); return }

        switch phase {
        case .loading: status.text = entries.isEmpty ? " " : nil
        case let .failed(reason): status.text = entries.isEmpty ? "Can’t load this chat. \(reason)" : nil
        default: status.text = entries.isEmpty && outbox.isEmpty ? "No messages yet" : nil
        }

        let known = Dictionary(turns.map { ($0.id, $0.view) }, uniquingKeysWith: { first, _ in first })
        var next: [(id: String, view: TurnView, spacing: CGFloat)] = []
        for (index, entry) in entries.enumerated() {
            if entry.message.isUser {
                let view = known[entry.id] as? UserTurn ?? UserTurn()
                view.load = { [weak self] in await self?.picture($0) }
                let queued = entry.message.isQueued
                view.set(entry.message.text, pictures: (entry.message.attachments ?? []).compactMap(\.url),
                         note: queued ? "Queued" : nil, dim: queued, action: queued ? "Remove" : nil) { [weak self] in
                    self?.unqueue(entry.message)
                }
                next.append((entry.id, view, index == 0 ? 0 : 24))
            } else {
                let view = known[entry.id] as? AgentTurn ?? AgentTurn()
                view.set(entry, session: session, live: index == entries.lastIndex { !$0.message.isUser } && session?.attention == .working)
                view.onResize = { [weak self] in self?.settle() }
                next.append((entry.id, view, index == 0 ? 0 : 16))
            }
        }
        for item in outbox {
            let view = known[item.id] as? UserTurn ?? UserTurn()
            switch item.state {
            case .sending: view.set(item.text, dim: true)
            case .waiting:
                view.set(item.text, note: "Waiting for \(session.map(model.computerName) ?? "your Mac")", dim: true, action: "Remove") { [weak self] in
                    self?.takeBack(item.id)
                }
            case let .refused(sentence):
                view.set(item.text, note: sentence, dim: true, action: "Send again", remove: { [weak self] in self?.takeBack(item.id) }) { [weak self] in
                    guard let self else { return }
                    Task { await self.store.deliver(item.id) }
                }
            case .uncertain:
                view.set(item.text, note: "May not have arrived", dim: true, action: "Send again", remove: { [weak self] in self?.takeBack(item.id) }) { [weak self] in
                    guard let self else { return }
                    Task { await self.store.deliver(item.id) }
                }
            }
            next.append((item.id, view, 24))
        }
        let keep = Set(next.map(\.id))
        for turn in turns where !keep.contains(turn.id) { turn.view.removeFromSuperview() }
        for turn in next where turn.view.superview !== column { column.addSubview(turn.view) }
        let grewAbove = !turns.isEmpty && next.first?.id != turns.first?.id && !atEnd
        let before = scroll.contentSize.height - scroll.contentOffset.y
        turns = next

        feel(session, outbox)
        showCard(session)
        let working = session?.attention == .working
        composer.setModel(session)
        composer.working = working
        composer.canStop = features.contains("stop")
        composer.canSteer = features.contains("messages")
        composer.canAttach = features.contains("upload")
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

    private func showCard(_ session: SessionRecord?) {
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

    private func clearDraft() {
        store.draft = ""
        composer.text = ""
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

    private func startVoice() {
        guard voice == nil, let client = model.client(for: sessionID) else { return }
        Haptics.play(.light)
        view.endEditing(true)
        let host = UIHostingController(rootView: VoicePanel(sessionID: sessionID, client: client) { [weak self] in self?.endVoice() }.environment(model))
        host.view.backgroundColor = .clear
        host.sizingOptions = .intrinsicContentSize
        addChild(host)
        dock.addSubview(host.view)
        host.didMove(toParent: self)
        voice = host
        composer.isHidden = true
        animateDock()
    }

    private func endVoice() {
        voice?.willMove(toParent: nil)
        voice?.view.removeFromSuperview()
        voice?.removeFromParent()
        voice = nil
        composer.isHidden = false
        animateDock()
    }

    // MARK: - Layout

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let margin = Odin.pt(view.bounds.width >= 700 ? 32 : 15)
        let column = min(Odin.pt(640), view.bounds.width - margin * 2)
        let left = (view.bounds.width - column) / 2

        // The composer keeps clear of the home bar, or sits on the keyboard.
        let bottom = keyboard > 0 ? keyboard + Odin.pt(8) : max(view.safeAreaInsets.bottom - 6, Odin.pt(12))
        var top: CGFloat = 0
        if let card = card?.view {
            let inset = Odin.pt(6)
            let height = card.height(column - inset * 2)
            card.frame = CGRect(x: left + inset, y: 0, width: column - inset * 2, height: height)
            top = height + Odin.pt(6)
        }
        let lower: UIView
        let height: CGFloat
        if let voice {
            lower = voice.view
            height = voice.view.sizeThatFits(CGSize(width: column, height: view.bounds.height * 0.5)).height
        } else {
            lower = composer
            height = composer.height(column)
        }
        lower.frame = CGRect(x: left, y: top, width: column, height: height)
        let dockHeight = top + height + bottom
        dock.frame = CGRect(x: 0, y: view.bounds.height - dockHeight, width: view.bounds.width, height: dockHeight)
        fade.frame = CGRect(x: 0, y: dock.frame.minY - Odin.pt(32), width: view.bounds.width, height: Odin.pt(32))
        let side: CGFloat = 40
        jump.frame = CGRect(x: view.bounds.midX - side / 2, y: dock.frame.minY - side - 10, width: side, height: side)
        status.frame = CGRect(x: left, y: 0, width: column, height: dock.frame.minY)

        let wasAtEnd = atEnd
        scroll.frame = view.bounds
        let insets = UIEdgeInsets(top: 0, left: 0, bottom: dockHeight, right: 0)
        if scroll.contentInset != insets {
            scroll.contentInset = insets
            scroll.verticalScrollIndicatorInsets = insets
        }
        var y = Odin.pt(20)
        for turn in turns {
            y += Odin.pt(turn.spacing)
            let height = turn.view.height(column)
            let frame = CGRect(x: left, y: y, width: column, height: height)
            if turn.view.frame != frame {
                if turn.view.frame == .zero { UIView.performWithoutAnimation { turn.view.frame = frame; turn.view.layoutIfNeeded() } } else { turn.view.frame = frame }
            }
            y += height
        }
        y += Odin.pt(24)
        self.column.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: y)
        scroll.contentSize = self.column.bounds.size
        if wasAtEnd, !scroll.isDragging, !scroll.isDecelerating { toEnd(animated: false) }
        if !turns.isEmpty { laidOut = true }
    }

    /// A step list opened or closed: the rest of the chat moves with it.
    private func settle() {
        // What was tapped stays under the finger.
        atEnd = false
        view.setNeedsLayout()
        Odin.animate { self.view.layoutIfNeeded(); self.turns.forEach { $0.view.layoutIfNeeded() } }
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
        if scroll.isDragging || scroll.isDecelerating, scroll.contentOffset.y < 400 { Task { await store.loadEarlier() } }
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
