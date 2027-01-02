import SwiftUI
import UIKit

/// The frame: Odin's sidebar with the open chat on a sheet. In a narrow window
/// the sheet covers the sidebar and slides aside to show it; in a wide one the
/// two sit next to each other, as on the Mac (`ShellLayout` decides which).
/// The chat, its draft and anything presented over it stay put when the
/// window changes between the two.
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
    /// Where the finger would have to be for the sheet to be where it was
    /// caught, and what is still bringing it to rest.
    private var panStart: CGFloat = 0
    private var settling: [UIViewPropertyAnimator] = []
    private var opened = false
    /// The side last felt, so a change of side taps once: while dragging, at
    /// the point where letting go would go the other way; else on the tap.
    private var feltOpen = true
    /// 0 is the sheet alone, 1 the sidebar fully shown.
    private var progress: CGFloat = 1
    private var sidebarHidden = false
    /// The arrangement last laid out, to notice a change of window size that
    /// crosses from one to the other.
    private(set) var placedMode: ShellLayout.Mode?
    private var newProject: String?
    private var newSpace: String?
    private var newFolder: String?
    private var newCount = 0
    /// Diri 1.0 agents the person asked to see as their terminal.
    private var asTerminal: Set<String> = []
    private let previews = PreviewFinder()
    /// The links last followed, so one chosen from outside brings the chat in
    /// front of a phone's sidebar, and not again on the next change.
    private var syncedOpenNonce = 0
    private var syncedUsageNonce = 0

    private enum Shown: Equatable { case new(Int), session(String, terminal: Bool) }

    init(model: AppModel) {
        self.model = model
        sidebar = SidebarController(model: model)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    var layout: ShellLayout { ShellLayout(width: view.bounds.width, insets: view.safeAreaInsets, scale: Odin.scale) }
    private var wide: Bool { layout.mode == .split }
    private var sidebarWidth: CGFloat { layout.sidebarWidth }
    /// How far the sheet slides to show the whole sidebar.
    private var reveal: CGFloat { view.safeAreaInsets.left + sidebarWidth }
    private var travel: SheetTravel { SheetTravel(reveal: reveal, room: view.bounds.width - reveal) }
    private static let spring = Spring(settling: 0.36)
    /// What the sheet shows, for tests.
    var shownController: UIViewController? { content }
    /// Where the sheet is on screen, for tests.
    var sheetPosition: CGFloat { (sheet.layer.presentation() ?? sheet.layer).frame.minX }
    /// Whether the sidebar is in sight: beside the chat, or drawn over it.
    var isSidebarOut: Bool { wide ? !sidebarHidden : progress > 0.5 }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = Odin.Ink.surface0
        addChild(sidebar)
        view.addSubview(sidebar.view)
        sidebar.didMove(toParent: self)
        sidebar.onOpen = { [weak self] in self?.open($0) }
        sidebar.onPullRequest = { [weak self] in self?.showPullRequest($1, of: $0.id) }
        sidebar.onSpace = { [weak self] in self?.enter(space: $0) }
        sidebar.onEditSpace = { [weak self] in self?.showSpace($0) }
        sidebar.onGround = { [weak self] in self?.view.backgroundColor = $0 ?? Odin.Ink.surface0 }
        sidebar.isInSight = { [weak self] in self?.isSidebarOut ?? false }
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

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // A hardware keyboard's shortcuts work before anything is tapped.
        takeKeys()
        wear()
    }

    override func willMove(toParent parent: UIViewController?) {
        super.willMove(toParent: parent)
        // The first screen has the phone's own colours.
        if parent == nil { undress() }
    }

    /// Takes the keyboard's shortcuts back after a page over the chat closes.
    private func takeKeys() {
        guard presentedViewController == nil else { return }
        becomeFirstResponder()
    }

    // MARK: - Layout

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        place()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        // Rotating, folding or resizing moves everything in one motion, from
        // where it was to where it goes; nothing is shown in between.
        coordinator.animate(alongsideTransition: { _ in
            self.view.setNeedsLayout()
            self.view.layoutIfNeeded()
        })
    }

    /// Where an iPad window's own buttons (close, resize) leave room: `x` to
    /// their right, `y` below them. Elsewhere, the safe area's edges.
    private var windowControls: CGPoint {
        let safe = view.safeAreaInsets
        guard #available(iOS 26.0, *) else { return CGPoint(x: safe.left, y: safe.top) }
        let across = view.layoutGuide(for: .safeArea(cornerAdaptation: .horizontal)).layoutFrame
        let down = view.layoutGuide(for: .safeArea(cornerAdaptation: .vertical)).layoutFrame
        return CGPoint(x: max(safe.left, across.minX), y: max(safe.top, down.minY))
    }

    /// A window that turns narrow keeps the chat in front; one that turns
    /// wide keeps the sidebar that was out.
    private func arrange(_ mode: ShellLayout.Mode) {
        defer { placedMode = mode }
        guard let before = placedMode, before != mode else { return }
        stopSettling()
        sheet.layer.removeAllAnimations()
        if mode == .drawer {
            progress = 0
            feltOpen = false
        } else if progress > 0.5 {
            sidebarHidden = false
        }
    }

    private func place() {
        let bounds = view.bounds, safe = view.safeAreaInsets, layout = layout, width = layout.sidebarWidth
        arrange(layout.mode)
        let controls = windowControls
        sidebar.view.frame = CGRect(x: safe.left, y: 0, width: width, height: bounds.height)
        // The sidebar's first row goes below an iPad window's close and
        // resize buttons.
        let below = UIEdgeInsets(top: max(0, controls.y - safe.top), left: 0, bottom: 0, right: 0)
        if sidebar.additionalSafeAreaInsets != below { sidebar.additionalSafeAreaInsets = below }
        let frame: CGRect
        let radius: CGFloat
        if wide {
            let inset = Odin.pt(7)
            let x = safe.left + (sidebarHidden ? inset : width)
            frame = CGRect(x: x, y: inset, width: bounds.width - x - inset, height: bounds.height - inset * 2)
            radius = Odin.pt(14)
            sidebar.view.alpha = sidebarHidden ? 0 : 1
            cover.isHidden = true
        } else {
            frame = CGRect(x: reveal * progress, y: 0, width: bounds.width, height: bounds.height)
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
        // Clear of a notch, a sensor bar or the status bar at the side.
        // Beside them, for a header at the window's top left.
        let beside = frame.minY < controls.y ? controls.x : safe.left
        // What is off the screen while the sidebar is out takes nothing from it.
        header.safeSides = (max(0, beside - frame.minX), min(safe.right, max(0, frame.maxX - (bounds.width - safe.right))))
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
        cover.isHidden = false
        defer { if !open { markSeen() } }
        guard !UIAccessibility.isReduceMotionEnabled else { progress = target; place(); return }
        let spring = Self.spring, position = progress * reveal
        let speed = travel.velocity(finger: velocity, at: position, spring: spring)
        let animator = spring.animator(start: spring.start(speed, distance: target * reveal - position))
        animator.addAnimations {
            self.progress = target
            // The hairline and the rounding stay until the sheet has landed.
            self.place()
            if !open { self.sheet.layer.cornerRadius = 0 }
        }
        animator.addCompletion { [weak self, weak animator] _ in self?.settling.removeAll { $0 === animator } }
        settling.append(animator)
        animator.startAnimation()
    }

    /// Leaves the sheet where it is on screen.
    private func stopSettling() {
        settling.forEach { $0.stopAnimation(true) }
        settling = []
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
            Haptics.prepare()
            catchSheet()
            view.endEditing(true)
        case .changed: pull(by: gesture.translation(in: view).x)
        case .ended, .cancelled: letGo(velocity: gesture.velocity(in: view).x)
        default: break
        }
    }

    /// Catches a sheet that may still be moving, where it is on screen.
    func catchSheet() {
        let position = sheetPosition
        stopSettling()
        panStart = travel.finger(position: position)
        pull(by: 0)
    }

    func pull(by distance: CGFloat) {
        progress = travel.position(finger: panStart + distance) / reveal
        feel(progress > 0.5)
        place()
    }

    func letGo(velocity: CGFloat) {
        setOpen(progress + velocity * 0.15 / reveal > 0.5, velocity: velocity)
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
            newSpace = nil
            // In the open space, unless a project was named.
            newProject = project ?? model.spaces.open.flatMap { model.startProject(in: $0.id) }
            newFolder = nil
            newCount += 1
            model.selectedSessionID = nil
            sync()
        case .spaceChat:
            newSpace = model.spaces.open?.id ?? "implicit"
            newProject = nil
            newFolder = nil
            newCount += 1
            model.selectedSessionID = nil
            sync()
        case let .newFolder(path, project):
            newSpace = nil
            newProject = project
            newFolder = path
            newCount += 1
            model.selectedSessionID = nil
            sync()
        case .search: showSearch(mode: .root); return
        case .folders: showSearch(mode: .folders); return
        case .history: showHistory(); return
        case .usage: showUsage(); return
        case .schedules: showSchedules(); return
        case .liveView: showLiveStreams(); return
        case .connect: showConnect(); return
        }
        if !wide { setOpen(false) }
    }

    // MARK: - Spaces

    /// The space whose chat is on the sheet, and the look the window has on.
    private var syncedSpace: String?
    private var worn: SpaceColors?
    private weak var dressed: UIWindow?

    /// Opens another space, with the session it was left with. The sidebar
    /// stays as it is.
    func enter(space id: String) {
        guard let destination = model.enter(space: id) else { return }
        switch destination {
        case let .session(session): model.selectedSessionID = session
        case let .new(project):
            newSpace = nil
            newProject = project
            newFolder = nil
            newCount += 1
            model.selectedSessionID = nil
        default: break
        }
        sync()
    }

    /// The window takes the open space's look, and all that is drawn over it.
    private func wear() {
        guard let window = view.window, dressed !== window || worn != model.spaces.colors else { return }
        worn = model.spaces.colors
        dressed = window
        window.traitOverrides[SpaceColorsTrait.self] = worn
        window.overrideUserInterfaceStyle = worn?.style ?? .unspecified
    }

    private func undress() {
        dressed?.traitOverrides.remove(SpaceColorsTrait.self)
        dressed?.overrideUserInterfaceStyle = .unspecified
        dressed = nil
    }

    /// All that is on the sheet goes, header, chat and message box as one, and
    /// what the other space has comes in from its side. The sheet stays.
    private func turnSheet(_ change: () -> Void, forward: Bool) {
        let old = [header, body].compactMap { part -> UIView? in
            let picture = part.snapshotView(afterScreenUpdates: false)
            picture?.frame = part.frame
            return picture
        }
        guard view.window != nil, !UIAccessibility.isReduceMotionEnabled, old.count == 2 else { change(); return }
        let side: CGFloat = forward ? 1 : -1
        leaving?.removeFromSuperview()
        let ghost = UIView(frame: sheet.bounds)
        leaving = ghost
        ghost.isUserInteractionEnabled = false
        ghost.accessibilityElementsHidden = true
        // Its own ground, so that no edge shows beside what moves.
        ghost.backgroundColor = Odin.Ink.surface1.resolvedColor(with: sheet.traitCollection)
        old.forEach(ghost.addSubview)
        change()
        sheet.insertSubview(ghost, belowSubview: cover)
        UIView.animate(withDuration: 0.14, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            ghost.alpha = 0
            old.forEach { $0.transform = CGAffineTransform(translationX: -side * Odin.pt(24), y: 0) }
        } completion: { [weak self] _ in
            ghost.removeFromSuperview()
            if self?.leaving === ghost { self?.leaving = nil }
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.duration = 0.18
        let come = CASpringAnimation(keyPath: "transform.translation.x")
        come.mass = Spring.mass
        come.stiffness = Self.spring.stiffness
        come.damping = Self.spring.damping
        come.fromValue = side * Odin.pt(48)
        come.toValue = 0
        come.duration = come.settlingDuration
        for part in [header, body] {
            for (key, move) in ["space.fade": fade, "space.come": come] as [String: CAAnimation] {
                move.beginTime = part.layer.convertTime(CACurrentMediaTime(), from: nil) + 0.08
                move.fillMode = .backwards
                part.layer.add(move, forKey: key)
            }
        }
    }

    private weak var leaving: UIView?

    private func sync() {
        let space = model.spaces.open?.id, before = syncedSpace
        syncedSpace = space
        if let space, let before, space != before {
            let places = model.spaces.list.map(\.id)
            // The sidebar takes a picture of its old page before the colours change.
            sidebar.turn(to: space)
            turnSheet({ wear(); draw() }, forward: (places.firstIndex(of: space) ?? 0) > (places.firstIndex(of: before) ?? 0))
        } else {
            if worn != model.spaces.colors, let window = view.window, dressed === window, !UIAccessibility.isReduceMotionEnabled {
                // The open space was given another look.
                UIView.transition(with: window, duration: 0.2, options: [.transitionCrossDissolve, .allowUserInteraction, .allowAnimatedContent]) { self.wear() }
            } else {
                wear()
            }
            draw()
        }
    }

    private func draw() {
        let id = model.selectedSessionID
        let nonce = model.sessionOpenNonce
        if nonce != syncedOpenNonce {
            if presentedViewController != nil { dismiss(animated: view.window != nil) }
            if !wide, progress > 0 {
                if view.window == nil { progress = 0; feltOpen = false } else { setOpen(false) }
            }
        }
        syncedOpenNonce = nonce
        if model.usageOpenNonce != syncedUsageNonce {
            syncedUsageNonce = model.usageOpenNonce
            // Not in the middle of drawing, and over nothing else.
            Task { [weak self] in
                guard let self else { return }
                if presentedViewController != nil { await withCheckedContinuation { done in self.dismiss(animated: false) { done.resume() } } }
                showUsage()
            }
        }
        let session = id.flatMap(model.session)
        let next: Shown = if let id {
            .session(id, terminal: asTerminal.contains(id) || session.map { $0.surface != .chat } ?? false)
        } else { .new(newCount) }
        if next != shown { show(next) }

        header.crumbs = session.map { session in
            [SheetHeader.Crumb(name: model.project(of: session), opens: .new(project: session.projectID))]
                + model.ancestors(of: session).map { .init(name: $0.displayTitle, opens: .session($0.id)) }
        } ?? []
        header.title.text = session?.displayTitle
        var agent: Space?
        if let sid = session?.spaceID {
            header.crumbs = []
            agent = model.spaces.list.first { $0.id == sid } ?? model.spaces.implicit
            header.title.text = agent?.name
        }
        header.hasSession = session != nil
        header.lead(session, agent: agent)
        header.ruled = !(content is ChatController)
        header.hasChanges = session.map { !$0.isNote } ?? false
        header.previews = session.map { previews.known($0.id) } ?? []
        if let session, !session.isNote { previews.look(session, model: model) }
        header.setNeedsLayout()
        markSeen()
    }

    /// The chat being marked read now.
    private var marking: String?

    /// A chat that finished is read once it is in sight.
    private func markSeen() {
        guard let id = model.selectedSessionID, model.session(id)?.attention == .doneUnseen, view.window != nil, wide || progress < 0.5, marking != id else { return }
        marking = id
        Task {
            await model.markSeen(id)
            if marking == id { marking = nil }
        }
    }

    private func show(_ next: Shown) {
        shown = next
        let controller: UIViewController
        switch next {
        case .new:
            let page = NewController(model: model, project: newProject, folder: newFolder, space: newSpace)
            page.onStarted = { [weak self] in self?.model.selectedSessionID = $0.id }
            controller = page
        case let .session(id, terminal):
            if terminal {
                controller = terminalScreen(id)
            } else {
                let chat = ChatController(sessionID: id, model: model)
                // A 1.0 session with no readable conversation is its terminal.
                chat.onComment = { [weak self] in self?.showChanges(at: $0) }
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
        let host = UIHostingController(rootView: SessionScreen(sessionID: id, onCommand: { [weak self] in self?.command($0) },
                                                                onComment: { [weak self] in self?.showChanges(at: $0) })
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
        if case .session(_, terminal: false) = shown {
            var chatActions: [UIMenuElement] = [
                UIAction(title: "Find in chat", image: OdinIcon.search.image(14)) { [weak self] _ in
                    (self?.content as? ChatController)?.openFind()
                },
            ]
            if model.liveFeatures.contains("branch"), session.isOdinChat, session.host?.isEmpty != false, ![.working, .needsInput].contains(session.attention) {
                chatActions.append(UIAction(title: "Fork", image: OdinIcon.branch.image(14)) { [weak self, model] _ in
                    Haptics.play(.light)
                    Task { do { model.selectedSessionID = try await model.fork(session.id).id } catch { self?.say(error) } }
                })
            }
            parts.append(UIMenu(options: .displayInline, children: chatActions))
        }
        if session.hasAgentTerminal {
            let terminal = asTerminal.contains(session.id)
            parts.append(UIAction(title: terminal ? "Show as chat" : "Show terminal") { [weak self] _ in
                guard let self else { return }
                if asTerminal.remove(session.id) == nil { asTerminal.insert(session.id) }
                sync()
            })
        }
        if case .session(_, terminal: true) = shown, !session.isNote { parts.append(TerminalActions.menu(session.id, presenter: self)) }
        parts.append(UIMenu(options: .displayInline, children: [
            UIAction(title: "Live screen…", image: UIImage(systemName: "macwindow")) { [weak self] _ in
                self?.showLiveStreams()
            },
        ]))
        parts.append(UIMenu(options: .displayInline, children: sidebar.rowMenu(session, presenter: self).children))
        return UIMenu(children: parts)
    }

    // MARK: - Panels

    private func showUsage() {
        let usage = SheetHost(rootView: UsageView().environment(model))
        usage.modalPresentationStyle = .pageSheet
        if let presentation = usage.sheetPresentationController {
            presentation.detents = [.large()]
            presentation.prefersGrabberVisible = true
        }
        usage.onClosed = { [weak self] in self?.takeKeys() }
        present(usage, animated: true)
    }

    private func showSpace(_ id: String) {
        guard model.takesSpaces, model.spaces[id] != nil else { return }
        let page = SheetHost(rootView: SpaceEditor(id: id).environment(model))
        page.modalPresentationStyle = .pageSheet
        if let presentation = page.sheetPresentationController {
            presentation.detents = [.medium(), .large()]
            presentation.prefersGrabberVisible = true
        }
        page.onClosed = { [weak self] in self?.takeKeys() }
        present(page, animated: true)
    }

    private func showSchedules() {
        let page = SheetHost(rootView: SchedulesView { [weak self] id in
            self?.dismiss(animated: true)
            self?.open(.session(id))
        }.environment(model))
        page.onClosed = { [weak self] in self?.takeKeys() }
        present(page, animated: true)
    }

    private func showLiveStreams() {
        let sheet = SheetHost(rootView: LiveStreamsSheet { [weak self] endpoints in
            self?.dismiss(animated: true) {
                self?.showLiveComputer(endpoints)
            }
        }.environment(model))
        sheet.modalPresentationStyle = .pageSheet
        if let presentation = sheet.sheetPresentationController {
            presentation.detents = [.medium(), .large()]
            presentation.prefersGrabberVisible = true
        }
        sheet.onClosed = { [weak self] in self?.takeKeys() }
        present(sheet, animated: true)
    }

    func showLiveComputer(_ endpoint: LiveStreamEndpoint) {
        showLiveComputer([endpoint])
    }

    func showLiveComputer(_ endpoints: [LiveStreamEndpoint]) {
        guard !endpoints.isEmpty else { return }
        let viewer = LiveComputerHostController(endpoints: endpoints)
        viewer.onClosed = { [weak self] in self?.takeKeys() }
        present(viewer, animated: true)
    }

    /// The changes, at a comment to go on with when one was tapped.
    private func showChanges(at comment: DiffComment? = nil) {
        guard let id = model.selectedSessionID else { return }
        let changes = SheetHost(rootView: ChangesView(sessionID: id, comment: comment?.id, onWrite: { [weak self] in
            self?.dismiss(animated: true) { (self?.content as? ChatController)?.write() }
        }).environment(model).environment(\.askAgent) { [weak self] in self?.askAgent($0, in: id) })
        changes.onClosed = { [weak self] in self?.takeKeys() }
        present(changes, animated: true)
    }

    private func showPullRequest(_ pull: PullRequestMark, of id: String) {
        guard PullRequestView.shows(pull.url) else {
            if let url = URL(string: pull.url), url.scheme == "https" { UIApplication.shared.open(url) }
            return
        }
        let page = SheetHost(rootView: PullRequestView(sessionID: id, url: pull.url).environment(model).environment(\.askAgent) { [weak self] in self?.askAgent($0, in: id) })
        page.onClosed = { [weak self] in self?.takeKeys() }
        present(page, animated: true)
    }

    /// "Fix with agent", as on the Mac: the words go into the session's message box, not to the agent yet.
    private func askAgent(_ words: String, in id: String) {
        dismiss(animated: true) { [weak self] in
            guard let self else { return }
            open(.session(id))
            sync()
            if let chat = content as? ChatController {
                chat.write(words)
            } else if let client = model.client(for: id) {
                Task { do { try await client.send(text: words, to: id, submit: false) } catch { self.say(error) } }
            }
        }
    }

    private func showPreview(_ server: PreviewServer) {
        guard let id = model.selectedSessionID, let client = model.client(for: id) else { return }
        // Full screen, so this controller appears again (and takes the keys) when it closes.
        present(PreviewController(client: client, sessionID: id, servers: header.previews, open: server), animated: true)
    }

    private func showConnect() {
        let connect = ConnectController(model: model)
        connect.onConnected = { [weak self] in self?.dismiss(animated: true) }
        connect.onClosed = { [weak self] in self?.takeKeys() }
        present(connect, animated: true)
    }

    private func showSearch(mode: SearchController.Mode = .root) {
        let search = SearchController(model: model, mode: mode)
        search.onOpen = { [weak self] destination in
            let needsModal: Bool = switch destination {
            case .search, .folders, .history, .usage, .schedules, .liveView, .connect: true
            case .session, .new, .spaceChat, .newFolder: false
            }
            if needsModal {
                self?.dismiss(animated: false) { self?.open(destination) }
            } else {
                self?.dismiss(animated: true)
                self?.open(destination)
            }
        }
        search.onClosed = { [weak self] in self?.takeKeys() }
        search.modalPresentationStyle = .overFullScreen
        search.modalTransitionStyle = .crossDissolve
        present(search, animated: true)
    }

    private func showHistory() {
        let history = HistoryController(model: model)
        history.onOpen = { [weak self] destination in
            self?.dismiss(animated: true)
            self?.open(destination)
        }
        history.onClosed = { [weak self] in self?.takeKeys() }
        history.modalPresentationStyle = .overFullScreen
        history.modalTransitionStyle = .crossDissolve
        present(history, animated: true)
    }

    // MARK: - Keyboard

    override var canBecomeFirstResponder: Bool { true }

    /// A hardware keyboard's shortcuts, the Mac's where it has them. Each has a
    /// title so it is listed while ⌘ is held; a second key for the same thing
    /// works without being listed again.
    override var keyCommands: [UIKeyCommand]? {
        func key(_ title: String, _ action: Selector, _ input: String, _ flags: UIKeyModifierFlags = .command, listed: Bool = true) -> UIKeyCommand {
            let command = UIKeyCommand(title: title, action: action, input: input, modifierFlags: flags)
            // Before the text field's own use of the key (⌘↑ is "to the top" there).
            command.wantsPriorityOverSystemBehavior = true
            if !listed { command.attributes = .hidden }
            return command
        }
        var keys = [
            key("New session", #selector(keyNew), "n"),
            key("New session", #selector(keyNew), "t", listed: false),
            key("Search", #selector(keySearch), "k"),
            key("Search", #selector(keyFind), "f", listed: false),
            key("Previous session", #selector(keyPrevious), UIKeyCommand.inputUpArrow),
            key("Next session", #selector(keyNext), UIKeyCommand.inputDownArrow),
            key("Previous session", #selector(keyPrevious), "[", listed: false),
            key("Next session", #selector(keyNext), "]", listed: false),
            key(isSidebarOut ? "Hide sidebar" : "Show sidebar", #selector(keySidebar), "b"),
        ]
        if model.spaces.isOn {
            keys.append(key("Previous space", #selector(keySpaceBefore), UIKeyCommand.inputLeftArrow, [.control, .command]))
            keys.append(key("Next space", #selector(keySpaceAfter), UIKeyCommand.inputRightArrow, [.control, .command]))
            for place in model.spaces.list.indices { keys.append(key("Space \(place + 1)", #selector(keySpace), "\(place + 1)", .control, listed: false)) }
        }
        if model.liveFeatures.contains("history") { keys.append(key("Session history", #selector(keyHistory), "y")) }
        if model.liveFeatures.contains("folders") { keys.append(key("Open folder", #selector(keyFolders), "p")) }
        if canClose { keys.append(key("Close", #selector(keyClose), UIKeyCommand.inputEscape, [])) }
        return keys
    }

    @objc func keySearch() { command(.switcher) }
    @objc func keyFind() {
        if case .session(_, terminal: false) = shown, let chat = content as? ChatController {
            chat.openFind()
        } else {
            command(.switcher)
        }
    }
    @objc func keyHistory() { command(.history) }
    @objc func keyFolders() { command(.folders) }
    @objc func keyNew() { open(.new(project: nil)) }
    @objc func keyPrevious() { command(.previous) }
    @objc func keyNext() { command(.next) }
    @objc func keySidebar() { toggleSidebar() }
    @objc private func keySpaceBefore() { keyGo(model.spaces.place - 1) }
    @objc private func keySpaceAfter() { keyGo(model.spaces.place + 1) }
    @objc private func keySpace(_ command: UIKeyCommand) { keyGo((command.input.flatMap(Int.init) ?? 0) - 1) }
    private func keyGo(_ place: Int) {
        if model.spaces.list.indices.contains(place) { enter(space: model.spaces.list[place].id) }
    }

    /// Esc closes what is over the chat: a page shown on top of it, or the
    /// sidebar drawn across it. Menus and alerts close themselves; with
    /// neither, Esc is left to the terminal and the fields.
    private var canClose: Bool {
        if let presented = presentedViewController { return !(presented is UIAlertController) && !presented.isBeingDismissed }
        if (content as? ChatController)?.isFinding == true { return true }
        return !wide && progress > 0.5 && content != nil
    }

    @objc private func keyClose() {
        if let presented = presentedViewController {
            presented.dismiss(animated: true)
        } else if let chat = content as? ChatController, chat.isFinding {
            chat.closeFind()
        } else {
            setOpen(false)
        }
    }

    private func command(_ command: TerminalView.Command) {
        switch command {
        case .switcher: showSearch(mode: .root)
        case .history:
            if model.liveFeatures.contains("history") { showHistory() }
        case .folders:
            if model.liveFeatures.contains("folders") { showSearch(mode: .folders) }
        case .previous: step(-1)
        case .next: step(1)
        case .dismissKeyboard: view.endEditing(true)
        }
    }

    private func step(_ by: Int) {
        if let id = sidebar.neighbour(of: model.selectedSessionID, step: by) { model.selectedSessionID = id }
    }
}

/// Where this session is, as on the Mac: its agent, its project, the sessions
/// it was started from, its title, with slashes between. Each step but the last
/// opens. The sidebar button is on the left, the changed files on the right.
@MainActor
final class SheetHeader: UIView {
    struct Crumb: Equatable {
        var name: String
        var opens: SidebarController.Destination
    }

    let title = UILabel(Odin.font(13.5, .medium), Odin.Ink.text)
    let more = OdinButton(.dots, 16, label: "Session options")
    var onSidebar: () -> Void = {}
    var onChanges: () -> Void = {}
    var onCrumb: (SidebarController.Destination) -> Void = { _ in }
    /// Outermost first.
    var crumbs: [Crumb] = [] { didSet { if crumbs != oldValue { build() } } }
    var safeTop: CGFloat = 0
    /// What the window's safe area takes from either side of the bar.
    var safeSides: (left: CGFloat, right: CGFloat) = (0, 0) { didSet { if safeSides != oldValue { setNeedsLayout() } } }
    var hasSession = false
    var hasChanges = false
    /// A terminal's text runs right up to the bar, so a line ends it. A chat fades out under it.
    var ruled = false
    /// The agent's logo, or the nine dots while it works.
    func lead(_ session: SessionRecord?, agent: Space?) {
        if let agent {
            mark.image = SpaceMark.image(agent, side: Odin.pt(15), traits: traitCollection)
            working = false
            return
        }
        let look = session?.mark(15)
        mark.image = look?.image
        mark.tintColor = look?.tint
        working = session.map { SidebarOutline.signal($0) == .working } ?? false
    }

    private var working = false
    private let mark = UIImageView(), loader = LoaderView()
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
    private var slashes: [UILabel] = []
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
        title.accessibilityIdentifier = "session-title"
        for view in [toggle, mark, loader, title, changes, preview, folded, more, line] as [UIView] { addSubview(view) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private func build() {
        (steps as [UIView] + slashes).forEach { $0.removeFromSuperview() }
        steps = crumbs.enumerated().map { index, crumb in
            let button = CrumbButton(crumb.name)
            button.accessibilityIdentifier = index == 0 ? "crumb-project" : "crumb-parent"
            button.accessibilityHint = index == 0 ? "Starts a session here" : "Opens this session"
            button.onTap = { [weak self] in self?.onCrumb(crumb.opens) }
            return button
        }
        slashes = crumbs.map { _ in
            let slash = UILabel(Odin.font(13.5), Odin.Ink.muted.withAlphaComponent(0.65))
            slash.text = "/"
            slash.textAlignment = .center
            slash.isAccessibilityElement = false
            return slash
        }
        (steps as [UIView] + slashes).forEach { insertSubview($0, at: 0) }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let height = bounds.height - safeTop, middle = safeTop + height / 2, side: CGFloat = 44
        toggle.frame = CGRect(x: safeSides.left + 8, y: middle - side / 2, width: side, height: side)
        for view in [title, more] as [UIView] { view.isHidden = !hasSession }
        line.isHidden = !hasSession || !ruled
        mark.isHidden = !hasSession || working
        loader.isHidden = !hasSession || !working
        let logo = Odin.pt(15)
        mark.frame = CGRect(x: toggle.frame.maxX, y: middle - logo / 2, width: logo, height: logo)
        loader.frame = mark.frame
        changes.isHidden = !hasSession || !hasChanges
        more.frame = CGRect(x: bounds.width - safeSides.right - 8 - side, y: middle - side / 2, width: side, height: side)
        changes.frame = more.frame.offsetBy(dx: -side + 4, dy: 0)
        preview.isHidden = !hasSession || previews.isEmpty
        preview.frame = (changes.isHidden ? more.frame : changes.frame).offsetBy(dx: -side + 4, dy: 0)
        line.frame = CGRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1)

        // The title matters more than the way to it: it keeps its room, and
        // the steps in between fold into a menu when they would take it.
        let end = (!preview.isHidden ? preview.frame.minX : changes.isHidden ? more.frame.minX : changes.frame.minX) - 4, start = mark.frame.maxX + Odin.pt(8), room = end - start
        let slash = Odin.pt(6), gap = Odin.pt(5), between = slash + gap * 2
        let widths = steps.enumerated().map { min($0.element.fit, room * ($0.offset == 0 ? 0.34 : 0.28)) }
        let folds = steps.count > 1 && widths.reduce(0, +) + between * CGFloat(steps.count) > room * 0.62
        folded.isHidden = !folds || !hasSession
        var x = start
        func divide(_ index: Int) {
            slashes[index].frame = CGRect(x: x + gap, y: middle - side / 2, width: slash, height: side)
            x += between
        }
        for (index, step) in steps.enumerated() {
            step.isHidden = folds && index > 0
            slashes[index].isHidden = folds && index > 1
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
            divide(index)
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
    override func paint() {
        super.paint()
        words.textColor = isHighlighted || pointerOver ? Odin.Ink.text : Odin.Ink.muted
    }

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
            : UIAction(title: "Resize to this \(Device.name)") { _ in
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
