import UIKit

/// Questions about a chat, beside it: neither they nor the answers are added
/// to it, and the agent goes on working.
@MainActor
final class SideChatController: UIViewController {
    /// Opens a link in an answer, over this sheet.
    var onOpenLink: (URL) -> Void = { _ in }
    var onOpenMedia: (String, Bool) -> Void = { _, _ in }
    var onClosed: () -> Void = {}

    private enum Turn: Equatable {
        case question(UserTurn.Content, again: Bool, back: Bool)
        case answer(ChatMessage, agent: String?)
    }

    private let sessionID: String
    private let model: AppModel
    private let store: SideChatStore
    private let follower = Follower()
    private let header = SheetHeader("Side chat"), scroll = UIScrollView(), dock = UIView()
    private let composer = ComposerView(kind: .new)
    private var turns: [(id: String, turn: Turn, view: TurnView)] = []
    private var opened: Set<String> = []
    private var models: [DiriClient.Model] = []
    private var speeds = false
    private var keyboard: CGFloat = 0
    /// The question to bring to the top once it has a place.
    private var reveal: String?

    init(sessionID: String, model: AppModel, store: SideChatStore) {
        (self.sessionID, self.model, self.store) = (sessionID, model, store)
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .pageSheet
        sheetPresentationController?.prefersGrabberVisible = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = Odin.Ink.surface1
        view.accessibilityIdentifier = "side-chat"
        header.onClose = { [weak self] in self?.dismiss(animated: true) }
        scroll.alwaysBounceVertical = true
        scroll.keyboardDismissMode = .interactive
        scroll.contentInsetAdjustmentBehavior = .never
        dock.backgroundColor = Odin.Ink.surface1
        composer.permissionButton.isHidden = true
        composer.needsWords = true
        composer.placeholder = "Ask about this session"
        composer.presenter = self
        composer.text = store.draft
        composer.onEdit = { [weak self] in self?.store.draft = $0 }
        composer.onQuotes = { [weak self] in self?.store.quote = $0.first?.text }
        composer.onResize = { [weak self] in self?.settle() }
        composer.onSend = { [weak self] _ in self?.ask() }
        composer.modelButton.accessibilityIdentifier = "side-model"
        composer.modelButton.opens { [weak self] in self?.modelMenu() ?? UIMenu() }
        for part in [scroll, dock, header] as [UIView] { view.addSubview(part) }
        dock.addSubview(composer)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardMoved), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        reveal = store.ask?.id ?? store.chat?.items.last?.id
        follower.follow { [weak self] in self?.sync() }
        Task { [weak self, model, sessionID] in
            let list = (try? await model.models())?.models ?? []
            let features = await model.features(for: sessionID)
            guard let self else { return }
            // The Mac asks no agent that it runs over ACP on the side.
            models = list.filter { $0.available != false && $0.provider != "acp" }
            speeds = features.contains("chatSpeed")
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Opened to ask, unless an answer is there to read or on its way.
        if store.quote != nil || !store.draft.isEmpty || turns.isEmpty { composer.focus() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil { onClosed() }
    }

    override var keyCommands: [UIKeyCommand]? { [EscapeKey.command(#selector(closeKey))] }
    @objc private func closeKey() { dismiss(animated: true) }

    // MARK: - Contents

    private func sync() {
        let chat = store.chat, asked = store.ask
        var next: [(id: String, turn: Turn)] = []
        func question(_ id: String, _ words: String, _ quote: String?, _ change: (inout UserTurn.Content) -> Void = { _ in }, again: Bool = false, back: Bool = false) {
            var content = UserTurn.Content(text: Quotes.compose(quote.map { [ChatQuote(text: $0)] } ?? [], words), opened: opened.contains(id))
            change(&content)
            next.append((id, .question(content, again: again, back: back)))
        }
        func answer(_ id: String, _ words: String?, _ agent: String?) {
            let message = ChatMessage(id: id + ".a", role: "agent", text: words ?? "", state: words == nil ? "streaming" : "done")
            next.append((message.id, .answer(message, agent: agent)))
        }
        let items = chat?.items ?? []
        for item in items where item.id != asked?.id && item.id != asked?.again {
            let last = item.id == items.last?.id && asked == nil
            question(item.id, item.question, item.quote, {
                $0.note = item.error
                $0.action = item.error != nil && last ? "Ask again" : nil
            }, again: last)
            if item.error == nil { answer(item.id, item.answer, item.agent) }
        }
        if let asked {
            question(asked.id, asked.question, asked.quote, {
                switch asked.state {
                case .sending: $0.dim = true
                case .waiting:
                    $0.dim = true
                    $0.note = "Waiting for \(model.session(sessionID).map(model.computerName) ?? "your Mac")"
                    $0.removable = true
                case let .refused(sentence):
                    $0.note = sentence
                    $0.action = "Ask again"
                    $0.removable = true
                }
            }, again: true, back: true)
        }
        show(next)

        composer.busy = store.isWaiting
        if composer.text != store.draft { composer.text = store.draft }
        if composer.quotes.first?.text != store.quote { composer.quotes = store.quote.map { [ChatQuote(text: $0)] } ?? [] }
        showModel(chat?.model)
        view.setNeedsLayout()
    }

    private func show(_ next: [(id: String, turn: Turn)]) {
        var old = Dictionary(turns.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        turns = next.map { id, turn in
            let had = old.removeValue(forKey: id)
            if let had, had.turn == turn { return had }
            let view = fill(turn, id, had?.view)
            if view.superview == nil { scroll.addSubview(view) }
            return (id, turn, view)
        }
        for gone in old.values { gone.view.removeFromSuperview() }
    }

    private func fill(_ turn: Turn, _ id: String, _ had: TurnView?) -> TurnView {
        switch turn {
        case let .question(content, again, back):
            let view = had as? UserTurn ?? UserTurn()
            view.onOpenLink = { [weak self] in self?.onOpenLink($0) }
            view.onToggleQuotes = { [weak self] in
                guard let self else { return }
                if opened.remove(id) == nil { opened.insert(id) }
                sync()
                settle()
            }
            view.set(content, remove: back ? { [weak self] in self?.takeBack() } : nil, again ? { [weak self] in self?.askAgain() } : nil)
            return view
        case let .answer(message, agent):
            let view = had as? AgentTurn ?? AgentTurn()
            let entry = ChatStore.Entry(message: message, blocks: MarkdownBlock.parse(message.text))
            view.mediaContext = (sessionID, model.client(for: sessionID))
            view.onOpenLink = { [weak self] in self?.onOpenLink($0) }
            view.onOpenMedia = { [weak self] in self?.onOpenMedia($0, $1) }
            view.onWrap = { [weak self] in self?.settle() }
            view.contextMenu = message.isStreaming ? nil : { Self.copyMenu(message.text) }
            view.passageMenu = { Self.copyMenu($1) }
            view.set(entry, shape: AgentTurn.Shape(message, blocks: entry.blocks), session: nil, live: message.isStreaming, open: false)
            view.sign(agent ?? "", thinking: message.isStreaming)
            return view
        }
    }

    private static func copyMenu(_ words: String) -> UIMenu {
        UIMenu(children: [UIAction(title: "Copy", image: OdinIcon.copy.image(14)) { _ in
            UIPasteboard.general.string = words
            Haptics.play(.light)
        }])
    }

    private func ask() {
        guard store.ask(composer.text) else { return }
        Haptics.play(.send)
        reveal = store.ask?.id
        sync()
        settle()
    }

    private func askAgain() {
        Haptics.play(.send)
        store.askAgain()
        reveal = store.ask?.id
    }

    private func takeBack() {
        Haptics.play(.light)
        store.takeBack()
    }

    // MARK: - Model

    private func showModel(_ now: SideChat.Model?) {
        composer.modelButton.isHidden = now == nil
        guard let now else { return }
        var parts = [now.label]
        if let effort = now.effort, effort != "default" { parts.append(DiriClient.Model.effortLabel(effort)) }
        if let speed = now.speed, speed != "default" {
            parts.append(models.first { $0.id == now.id }?.tiers?.first { $0.id == speed }?.name ?? speed.capitalized)
        }
        let logo = OdinLogo(kind: now.provider ?? "")
        composer.modelButton.set(parts.joined(separator: " · "), image: logo?.image(14), tint: logo?.tint ?? Odin.Ink.muted)
        composer.setNeedsLayout()
    }

    private func modelMenu() -> UIMenu {
        let now = store.chat?.model
        return ModelMenu.make(models, current: now?.id, effort: now?.effort, speed: now?.speed, speeds: speeds) { [weak self, store] item, effort, speed in
            Haptics.play(.pick)
            Task {
                do { try await store.pick(item, effort: effort == item.defaultEffort && effort != nil ? "default" : effort, speed: speed) } catch { self?.say(error) }
            }
        }
    }

    // MARK: - Layout

    private func settle() {
        guard view.window != nil else { return view.setNeedsLayout() }
        view.setNeedsLayout()
        Odin.animate(0.2) { self.view.layoutIfNeeded() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let safe = view.safeAreaInsets, room = view.bounds.width - safe.left - safe.right
        let column = max(0, min(Odin.pt(640), room - Odin.pt(room >= 700 ? 32 : 15) * 2)), left = safe.left + (room - column) / 2
        header.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: SheetHeader.height)
        let bottom = keyboard > 0 ? keyboard + Odin.pt(8) : max(safe.bottom - 6, Odin.pt(12)), height = composer.height(column)
        dock.frame = CGRect(x: 0, y: view.bounds.height - bottom - height, width: view.bounds.width, height: height + bottom)
        composer.frame = CGRect(x: left, y: 0, width: column, height: height)
        scroll.frame = CGRect(x: 0, y: header.frame.maxY, width: view.bounds.width, height: max(0, dock.frame.minY - header.frame.maxY))
        var y = Odin.pt(20), top: CGFloat?
        for (index, item) in turns.enumerated() {
            let height: CGFloat
            switch item.turn {
            case let .question(content, _, _):
                if index > 0 { y += Odin.pt(24) }
                height = UserTurn.height(content, column)
                if item.id == reveal { top = y - Odin.pt(20) }
            case let .answer(message, _):
                y += Odin.pt(16)
                height = AgentTurn.height(AgentTurn.Shape(message, blocks: MarkdownBlock.parse(message.text)), open: false, column)
            }
            let frame = CGRect(x: left, y: y, width: column, height: height)
            if item.view.frame.isEmpty { UIView.performWithoutAnimation { item.view.frame = frame; item.view.layoutIfNeeded() } } else { item.view.frame = frame }
            y += height
        }
        y += Odin.pt(20)
        scroll.contentSize = CGSize(width: view.bounds.width, height: y)
        if let top {
            scroll.contentOffset.y = min(top, max(0, y - scroll.bounds.height))
            if !store.isWaiting { reveal = nil }
        }
    }

    @objc private func keyboardMoved(_ note: Notification) {
        guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect, view.window != nil else { return }
        let covered = max(0, view.bounds.maxY - view.convert(frame, from: nil).minY)
        keyboard = covered > view.safeAreaInsets.bottom ? covered : 0
        let duration = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
        let curve = note.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt ?? 7
        view.setNeedsLayout()
        UIView.animate(withDuration: duration, delay: 0, options: [UIView.AnimationOptions(rawValue: curve << 16), .beginFromCurrentState]) {
            self.view.layoutIfNeeded()
        }
    }
}
