import SwiftUI
import UIKit

/// The frame: Odin's sidebar with the open chat on a sheet. On a phone the
/// sheet covers the sidebar and slides aside to show it; from 700 pt the two
/// sit next to each other, as on the Mac.
@MainActor
final class ShellController: UIViewController, UIGestureRecognizerDelegate {
    private let model: AppModel
    private let follower = Follower()
    private let sidebar: SidebarController
    private let sheet = UIView()
    private let border = BorderedView()
    private let header = SheetHeader()
    private let body = UIView()
    private let cover = UIView()
    private var content: UIViewController?
    private var shown: Shown?
    private let pan = UIPanGestureRecognizer()
    private var panStart: CGFloat = 0
    private var opened = false
    /// The side last felt, so a change of side taps once: while dragging, at
    /// the point where letting go would go the other way; else on the tap.
    private var feltOpen = true
    /// 0 is the sheet alone, 1 the sidebar fully shown.
    private var progress: CGFloat = 1
    private var sidebarHidden = false
    private var newProject: String?
    private var newCount = 0
    /// Diri 1.0 agents the person asked to see as their terminal.
    private var asTerminal: Set<String> = []
    private let previews = PreviewFinder()

    private enum Shown: Equatable { case new(Int), session(String, terminal: Bool) }

    init(model: AppModel) {
        self.model = model
        sidebar = SidebarController(model: model)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private var wide: Bool { view.bounds.width >= 700 }
    private var sidebarWidth: CGFloat { wide ? Odin.pt(260) : min(view.bounds.width - 56, 340) }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = Odin.Ink.surface0
        addChild(sidebar)
        view.addSubview(sidebar.view)
        sidebar.didMove(toParent: self)
        sidebar.onOpen = { [weak self] in self?.open($0) }
        header.more.opens { [weak self] in
            guard let self, let session = model.selectedSessionID.flatMap(model.session) else { return UIMenu() }
            return menu(session)
        }

        sheet.backgroundColor = Odin.Ink.surface1
        sheet.layer.cornerCurve = .continuous
        sheet.clipsToBounds = true
        view.addSubview(sheet)
        border.isUserInteractionEnabled = false
        border.backgroundColor = .clear
        for part in [body, header, cover, border] as [UIView] { sheet.addSubview(part) }
        cover.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(coverTapped)))
        cover.isAccessibilityElement = true
        cover.accessibilityLabel = "Close sidebar"
        cover.accessibilityTraits = .button
        header.onSidebar = { [weak self] in self?.toggleSidebar() }
        header.onCrumb = { [weak self] in
            Haptics.play(.pick)
            self?.open($0)
        }
        header.onChanges = { [weak self] in self?.showChanges() }
        header.onPreview = { [weak self] in self?.showPreview($0) }
        previews.found = { [weak self] id, servers in
            guard let self, id == model.selectedSessionID else { return }
            header.previews = servers
        }

        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        pan.addTarget(self, action: #selector(panned))
        view.addGestureRecognizer(pan)

        if model.selectedSessionID == nil, let initial = model.initialSessionID { model.selectedSessionID = initial }
        progress = model.selectedSessionID == nil ? 1 : 0
        feltOpen = progress > 0.5
        follower.follow { [weak self] in self?.sync() }
    }

    override var preferredStatusBarStyle: UIStatusBarStyle { .default }

    // MARK: - Layout

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        place()
    }

    private func place() {
        let bounds = view.bounds, width = sidebarWidth
        sidebar.view.frame = CGRect(x: 0, y: 0, width: width, height: bounds.height)
        let frame: CGRect
        let radius: CGFloat
        if wide {
            let inset = Odin.pt(7)
            let x = sidebarHidden ? inset : width
            frame = CGRect(x: x, y: inset, width: bounds.width - x - inset, height: bounds.height - inset * 2)
            radius = Odin.pt(14)
            sidebar.view.alpha = sidebarHidden ? 0 : 1
            cover.isHidden = true
        } else {
            frame = CGRect(x: width * progress, y: 0, width: bounds.width, height: bounds.height)
            // Rounded like the phone itself while it is off the edge.
            radius = min(1, progress * 8) * 44
            sidebar.view.alpha = 1
            sidebar.view.transform = .identity
            cover.isHidden = progress == 0
        }
        sheet.frame = frame
        sheet.layer.cornerRadius = radius
        border.frame = sheet.bounds
        border.layer.cornerRadius = radius
        border.isHidden = !wide && progress == 0
        sidebar.view.accessibilityElementsHidden = !wide && progress == 0
        body.accessibilityElementsHidden = !wide && progress > 0.5
        header.accessibilityElementsHidden = body.accessibilityElementsHidden

        let safeTop = wide ? max(0, view.safeAreaInsets.top - frame.minY) : view.safeAreaInsets.top
        let bar = Odin.pt(38)
        header.frame = CGRect(x: 0, y: 0, width: frame.width, height: safeTop + bar)
        header.safeTop = safeTop
        body.frame = CGRect(x: 0, y: header.frame.maxY, width: frame.width, height: frame.height - header.frame.maxY)
        cover.frame = sheet.bounds
        content?.view.frame = body.bounds
    }

    // MARK: - Sidebar

    private func toggleSidebar() {
        if wide {
            sidebarHidden.toggle()
            Haptics.play(sidebarHidden ? .close : .open)
            Odin.animate { self.place() }
        } else {
            setOpen(progress < 0.5)
        }
    }

    private func setOpen(_ open: Bool, velocity: CGFloat = 0) {
        if open { view.endEditing(true) }
        feel(open)
        let target: CGFloat = open ? 1 : 0
        let distance = abs(target - progress) * sidebarWidth
        let speed = distance > 1 ? min(abs(velocity) / distance, 30) : 0
        cover.isHidden = false
        guard !UIAccessibility.isReduceMotionEnabled else { progress = target; place(); return }
        UIView.animate(withDuration: 0.36, delay: 0, usingSpringWithDamping: 1, initialSpringVelocity: speed,
                       options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.progress = target
            // The hairline and the rounding stay until the sheet has landed.
            self.place()
            if !open { self.sheet.layer.cornerRadius = 0 }
        }
    }

    private func feel(_ open: Bool) {
        guard open != feltOpen else { return }
        feltOpen = open
        Haptics.play(open ? .open : .close)
    }

    @objc private func coverTapped() { setOpen(false) }

    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            // Catch a sheet that is still moving where it is on screen.
            if let layer = sheet.layer.presentation() { progress = min(max(layer.frame.minX / sidebarWidth, 0), 1) }
            sheet.layer.removeAllAnimations()
            panStart = progress
            Haptics.prepare()
            view.endEditing(true)
        case .changed:
            let moved = panStart + gesture.translation(in: view).x / sidebarWidth
            progress = moved > 1 ? 1 + (moved - 1) * 0.15 : max(0, moved)
            feel(progress > 0.5)
            place()
        case .ended, .cancelled:
            let velocity = gesture.velocity(in: view).x
            setOpen(progress + velocity * 0.15 / sidebarWidth > 0.5, velocity: velocity)
        default: break
        }
    }

    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard gesture === pan, !wide else { return false }
        let velocity = pan.velocity(in: view)
        guard abs(velocity.x) > abs(velocity.y) * 1.2 else { return false }
        let point = pan.location(in: view)
        if progress > 0.5 { return sheet.frame.contains(point) }
        guard velocity.x > 0 else { return false }
        // A table or code block scrolled sideways goes back first.
        var hit = view.hitTest(point, with: nil)
        while let current = hit, current !== sheet {
            if let scroll = current as? UIScrollView, scroll.contentOffset.x > 1 { return false }
            if let text = current as? UITextView, text.selectedRange.length > 0 { return false }
            hit = current.superview
        }
        return true
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        gesture === pan && other.view is UIScrollView && !(other.view is UICollectionView)
    }

    // MARK: - Content

    private func open(_ destination: SidebarController.Destination) {
        switch destination {
        case let .session(id):
            if wide, id != model.selectedSessionID { Haptics.play(.pick) }
            model.selectedSessionID = id
        case let .new(project):
            newProject = project
            newCount += 1
            model.selectedSessionID = nil
            sync()
        case .search: showSearch(); return
        case .connect: showConnect(); return
        }
        if !wide { setOpen(false) }
    }

    private func sync() {
        let id = model.selectedSessionID
        let session = id.flatMap(model.session)
        let next: Shown = if let id {
            .session(id, terminal: asTerminal.contains(id) || session.map { $0.surface.map { $0 != "chat" } ?? ($0.kind.id == AgentKind.shell.id || $0.isNote) } ?? false)
        } else { .new(newCount) }
        if next != shown { show(next) }

        header.crumbs = session.map { session in
            [SheetHeader.Crumb(name: model.project(of: session), opens: .new(project: session.projectID))]
                + model.ancestors(of: session).map { .init(name: $0.displayTitle, opens: .session($0.id)) }
        } ?? []
        header.title.text = session?.displayTitle
        header.hasSession = session != nil
        header.hasChanges = session.map { !$0.isNote } ?? false
        header.previews = session.map { previews.known($0.id) } ?? []
        if let session, !session.isNote { previews.look(session, model: model) }
        header.setNeedsLayout()
        if let id, let session, session.attention == .doneUnseen, view.window != nil, wide || progress < 0.5 {
            Task { await model.markSeen(id) }
        }
    }

    private func show(_ next: Shown) {
        shown = next
        let controller: UIViewController
        switch next {
        case .new:
            let page = NewController(model: model, project: newProject)
            page.onStarted = { [weak self] in self?.model.selectedSessionID = $0.id }
            controller = page
        case let .session(id, terminal):
            if terminal {
                controller = terminalScreen(id)
            } else {
                let chat = ChatController(sessionID: id, model: model)
                // A 1.0 session with no readable conversation is its terminal.
                chat.onTerminalOnly = { [weak self] in self?.replaceWithTerminal(id) }
                controller = chat
            }
        }
        embed(controller)
    }

    private func replaceWithTerminal(_ id: String) {
        guard model.selectedSessionID == id else { return }
        embed(terminalScreen(id))
    }

    private func terminalScreen(_ id: String) -> UIViewController {
        let host = UIHostingController(rootView: SessionScreen(sessionID: id, onCommand: { [weak self] in self?.command($0) })
            .environment(model))
        host.view.backgroundColor = Odin.Ink.surface1
        return host
    }

    private func embed(_ controller: UIViewController) {
        if let old = content {
            old.willMove(toParent: nil)
            old.view.removeFromSuperview()
            old.removeFromParent()
        }
        content = controller
        addChild(controller)
        controller.view.frame = body.bounds
        body.addSubview(controller.view)
        controller.didMove(toParent: self)
        view.setNeedsLayout()
    }

    private func menu(_ session: SessionRecord) -> UIMenu {
        var parts: [UIMenuElement] = []
        if session.surface == nil, session.kind.id != AgentKind.shell.id, !session.isNote {
            let terminal = asTerminal.contains(session.id)
            parts.append(UIAction(title: terminal ? "Show as chat" : "Show terminal") { [weak self] _ in
                guard let self else { return }
                if asTerminal.remove(session.id) == nil { asTerminal.insert(session.id) }
                sync()
            })
        }
        if case .session(_, terminal: true) = shown, !session.isNote { parts.append(TerminalActions.menu(session.id, presenter: self)) }
        parts.append(UIMenu(options: .displayInline, children: sidebar.rowMenu(session).children))
        return UIMenu(children: parts)
    }

    // MARK: - Panels

    private func showChanges() {
        guard let id = model.selectedSessionID else { return }
        present(UIHostingController(rootView: ChangesView(sessionID: id).environment(model)), animated: true)
    }

    private func showPreview(_ server: PreviewServer) {
        guard let id = model.selectedSessionID, let client = model.client(for: id) else { return }
        present(PreviewController(client: client, sessionID: id, servers: header.previews, open: server), animated: true)
    }

    private func showConnect() {
        let connect = ConnectController(model: model)
        connect.onConnected = { [weak self] in self?.dismiss(animated: true) }
        present(connect, animated: true)
    }

    private func showSearch() {
        let search = SearchController(model: model)
        search.onOpen = { [weak self] destination in
            self?.dismiss(animated: true)
            self?.open(destination)
        }
        search.modalPresentationStyle = .overFullScreen
        search.modalTransitionStyle = .crossDissolve
        present(search, animated: true)
    }

    // MARK: - Keyboard

    override var canBecomeFirstResponder: Bool { true }

    override var keyCommands: [UIKeyCommand]? {
        [
            UIKeyCommand(title: "Search", action: #selector(keySearch), input: "k", modifierFlags: .command),
            UIKeyCommand(title: "New session", action: #selector(keyNew), input: "t", modifierFlags: .command),
            UIKeyCommand(title: "New session", action: #selector(keyNew), input: "n", modifierFlags: .command),
            UIKeyCommand(title: "Previous session", action: #selector(keyPrevious), input: "[", modifierFlags: .command),
            UIKeyCommand(title: "Next session", action: #selector(keyNext), input: "]", modifierFlags: .command),
        ]
    }

    @objc private func keySearch() { command(.switcher) }
    @objc private func keyNew() { open(.new(project: nil)) }
    @objc private func keyPrevious() { command(.previous) }
    @objc private func keyNext() { command(.next) }

    private func command(_ command: TerminalView.Command) {
        switch command {
        case .switcher: showSearch()
        case .previous: step(-1)
        case .next: step(1)
        case .dismissKeyboard: view.endEditing(true)
        }
    }

    private func step(_ by: Int) {
        if let id = sidebar.neighbour(of: model.selectedSessionID, step: by) { model.selectedSessionID = id }
    }
}

/// Where this session is, as on the Mac: its project, the sessions it was
/// started from, its title. Each step but the last opens. The sidebar button
/// is on the left, the changed files on the right.
@MainActor
final class SheetHeader: UIView {
    struct Crumb: Equatable {
        var name: String
        var opens: SidebarController.Destination
    }

    let title = UILabel(Odin.font(13.5), Odin.Ink.text)
    let more = OdinButton(.dots, 16, label: "Session options")
    var onSidebar: () -> Void = {}
    var onChanges: () -> Void = {}
    var onCrumb: (SidebarController.Destination) -> Void = { _ in }
    /// Outermost first.
    var crumbs: [Crumb] = [] { didSet { if crumbs != oldValue { build() } } }
    var safeTop: CGFloat = 0
    var hasSession = false
    var hasChanges = false
    /// The session's web servers on the Mac; the globe shows when there are any.
    var previews: [PreviewServer] = [] {
        didSet {
            guard previews != oldValue else { return }
            preview.accessibilityLabel = previews.count == 1 ? "Preview \(previews[0].label)" : "Preview"
            preview.showsMenuAsPrimaryAction = previews.count > 1
            preview.menu = previews.count > 1 ? UIMenu(children: previews.map { server in
                UIAction(title: server.label) { [weak self] _ in self?.onPreview(server) }
            }) : nil
            setNeedsLayout()
        }
    }
    var onPreview: (PreviewServer) -> Void = { _ in }
    private let preview = OdinButton(.globe, 16, label: "Preview")
    private let toggle = OdinButton(.layoutLeft, 16, label: "Sessions")
    private let changes = OdinButton(.folder, 16, label: "Changes")
    private let folded = OdinButton(.dots, 14, label: "More steps")
    private var steps: [CrumbButton] = []
    private var chevrons: [UIImageView] = []
    private let line = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = Odin.Ink.surface1
        line.backgroundColor = Odin.Ink.border
        toggle.onTap = { [weak self] in self?.onSidebar() }
        changes.onTap = { [weak self] in self?.onChanges() }
        preview.onTap = { [weak self] in
            guard let self, previews.count == 1 else { return }
            onPreview(previews[0])
        }
        preview.accessibilityIdentifier = "open-preview"
        more.showsMenuAsPrimaryAction = true
        toggle.accessibilityIdentifier = "show-sessions"
        changes.accessibilityIdentifier = "open-changes"
        more.accessibilityIdentifier = "session-menu"
        folded.showsMenuAsPrimaryAction = true
        folded.tintColor = Odin.Ink.muted
        folded.accessibilityIdentifier = "crumbs-hidden"
        folded.opens { [weak self] in
            UIMenu(children: (self?.crumbs.dropFirst() ?? []).map { crumb in
                UIAction(title: crumb.name) { _ in self?.onCrumb(crumb.opens) }
            })
        }
        title.accessibilityTraits = .header
        for view in [toggle, title, changes, preview, folded, more, line] as [UIView] { addSubview(view) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private func build() {
        (steps as [UIView] + chevrons).forEach { $0.removeFromSuperview() }
        steps = crumbs.enumerated().map { index, crumb in
            let button = CrumbButton(crumb.name)
            button.accessibilityIdentifier = index == 0 ? "crumb-project" : "crumb-parent"
            button.accessibilityHint = index == 0 ? "Starts a session here" : "Opens this session"
            button.onTap = { [weak self] in self?.onCrumb(crumb.opens) }
            return button
        }
        chevrons = crumbs.map { _ in
            let view = UIImageView(image: OdinIcon.chevronRight.image(12))
            view.tintColor = Odin.Ink.muted
            view.contentMode = .center
            return view
        }
        (steps as [UIView] + chevrons).forEach { insertSubview($0, at: 0) }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let height = bounds.height - safeTop, middle = safeTop + height / 2, side: CGFloat = 44
        toggle.frame = CGRect(x: 8, y: middle - side / 2, width: side, height: side)
        for view in [title, more, line] as [UIView] { view.isHidden = !hasSession }
        changes.isHidden = !hasSession || !hasChanges
        more.frame = CGRect(x: bounds.width - 8 - side, y: middle - side / 2, width: side, height: side)
        changes.frame = more.frame.offsetBy(dx: -side + 4, dy: 0)
        preview.isHidden = !hasSession || previews.isEmpty
        preview.frame = (changes.isHidden ? more.frame : changes.frame).offsetBy(dx: -side + 4, dy: 0)
        line.frame = CGRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1)

        // The title matters more than the way to it: it keeps its room, and
        // the steps in between fold into a menu when they would take it.
        let end = (!preview.isHidden ? preview.frame.minX : changes.isHidden ? more.frame.minX : changes.frame.minX) - 4, start = toggle.frame.maxX + 4, room = end - start
        let arrow = Odin.pt(12), gap = Odin.pt(4), between = arrow + gap * 2
        let widths = steps.enumerated().map { min($0.element.fit, room * ($0.offset == 0 ? 0.34 : 0.28)) }
        let folds = steps.count > 1 && widths.reduce(0, +) + between * CGFloat(steps.count) > room * 0.62
        folded.isHidden = !folds || !hasSession
        var x = start
        func chevron(_ index: Int) {
            chevrons[index].frame = CGRect(x: x + gap, y: middle - arrow / 2, width: arrow, height: arrow)
            x += between
        }
        for (index, step) in steps.enumerated() {
            step.isHidden = folds && index > 0
            chevrons[index].isHidden = folds && index > 1
            if folds, index > 1 { continue }
            if folds, index == 1 {
                folded.frame = CGRect(x: x - 8, y: middle - side / 2, width: Odin.pt(14) + 16, height: side)
                x += Odin.pt(14)
            } else {
                // The touch area reaches into the space around the words.
                step.reachSide = gap + 2
                step.frame = CGRect(x: x, y: middle - side / 2, width: widths[index], height: side)
                x += widths[index]
            }
            chevron(index)
        }
        let line1 = ceil(title.font.lineHeight)
        title.frame = CGRect(x: x, y: middle - line1 / 2, width: max(0, end - x), height: line1)
    }
}

/// One step of the way: plain words that darken under the finger.
final class CrumbButton: OdinButton {
    private let words = UILabel(Odin.font(13.5), Odin.Ink.muted)
    var reachSide: CGFloat = 0

    init(_ name: String) {
        super.init(frame: .zero)
        words.text = name
        words.isUserInteractionEnabled = false
        pressedFill = .clear
        accessibilityLabel = name
        addSubview(words)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    var fit: CGFloat { ceil(words.intrinsicContentSize.width) }
    override var isHighlighted: Bool { didSet { words.textColor = isHighlighted ? Odin.Ink.text : Odin.Ink.muted } }

    override func layoutSubviews() {
        super.layoutSubviews()
        words.frame = bounds
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { bounds.insetBy(dx: -reachSide, dy: 0).contains(point) }
}

/// What only a terminal on a phone needs.
@MainActor
enum TerminalActions {
    static func menu(_ id: String, presenter: UIViewController) -> UIMenu {
        let attempt: (@escaping @MainActor (TerminalView) async throws -> Void) -> Void = { [weak presenter] work in
            guard let view = TerminalRegistry.shared.existingView(id) else { return }
            Task { do { try await work(view) } catch { presenter?.say(error) } }
        }
        let size = PhoneSizedSessions.contains(id)
            ? UIAction(title: "Resize back to Mac") { _ in
                attempt { try await $0.session.refit(); PhoneSizedSessions.set(id, false) }
            }
            : UIAction(title: "Resize to this phone") { _ in
                attempt { view in
                    let grid = view.fittingGrid
                    try await view.session.resize(cols: grid.cols, rows: grid.rows)
                    PhoneSizedSessions.set(id, true)
                }
            }
        return UIMenu(options: .displayInline, children: [
            UIAction(title: "Fit text to width") { _ in
                guard let view = TerminalRegistry.shared.existingView(id) else { return }
                view.setFontSize(view.fitFontSize)
            },
            size,
        ])
    }
}

struct ShellView: UIViewControllerRepresentable {
    let model: AppModel
    @Environment(\.dynamicTypeSize) private var size

    func makeUIViewController(context: Context) -> ShellController {
        Odin.adopt(UIApplication.shared.preferredContentSizeCategory)
        return ShellController(model: model)
    }

    func updateUIViewController(_ controller: ShellController, context: Context) {}
}
