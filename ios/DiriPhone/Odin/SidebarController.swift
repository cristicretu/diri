import UIKit

/// Odin's sidebar: Search, New, projects with their threads, the Settled
/// shelf at the bottom, and the footer.
@MainActor
final class SidebarController: UIViewController, UICollectionViewDelegate {
    enum Destination: Equatable {
        case session(String)
        case new(project: String?)
        case newFolder(path: String, project: String?)
        case search
        case folders
        case history
        case usage
        case schedules
        case liveView
        case connect
    }

    var onOpen: (Destination) -> Void = { _ in }
    var onPullRequest: (SessionRecord, PullRequestMark) -> Void = { _, _ in }

    private let model: AppModel
    private let follower = Follower()
    private var state = SidebarOutline.State()
    private var items: [String: SidebarOutline.Item] = [:]
    /// What each row was last asked to show.
    private var faces: [String: Face] = [:]
    private var order: [String] = []
    private var clock: Timer?
    private var flatHeight: CGFloat = 0

    private lazy var list = UICollectionView(frame: .zero, collectionViewLayout: layout())
    private var source: UICollectionViewDiffableDataSource<Int, String>!
    private let footer = UIView()
    private let computer = UILabel(Odin.font(13), Odin.Ink.secondary)
    private let gear = OdinButton(.settings, 15, label: "Settings")

    private static let closedKey = "sidebar.closedProjects"
    /// Everything a row draws, so a change elsewhere leaves it alone. `configure`
    /// reads nothing else of the model.
    private struct Face: Equatable {
        var item: SidebarOutline.Item
        var height: CGFloat
        var title = ""
        var mark: UIImage?
        var tint: UIColor?
        var project = ""
        var look = ProjectLook.letter
        var chosen = false
        /// The New row's filter is on.
        var filtered = false
        /// The Mac can answer the button at the end of the row.
        var button = false
    }

    /// Between the chats with no project and the pinned ones, as on the Mac.
    private static let groupGap: CGFloat = 6

    init(model: AppModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
        state.closed = Set(UserDefaults.standard.stringArray(forKey: Self.closedKey) ?? [])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = Odin.Ink.surface0
        list.backgroundColor = .clear
        list.delegate = self
        list.showsVerticalScrollIndicator = false
        list.delaysContentTouches = false
        list.keyboardDismissMode = .onDrag
        list.accessibilityIdentifier = "sidebar"
        let refresh = UIRefreshControl()
        refresh.addAction(UIAction { [weak self, weak refresh] _ in
            Task { await self?.model.refresh(); refresh?.endRefreshing() }
        }, for: .valueChanged)
        list.refreshControl = refresh

        let registration = UICollectionView.CellRegistration<SidebarCell, String> { [weak self] cell, _, key in
            guard let self, let face = faces[key] else { return }
            configure(cell, face)
        }
        source = .init(collectionView: list) { list, path, key in
            list.dequeueConfiguredReusableCell(using: registration, for: path, item: key)
        }

        gear.showsMenuAsPrimaryAction = true
        gear.opens { [weak self] in self?.settingsMenu() ?? UIMenu() }
        gear.preferredMenuElementOrder = .fixed
        gear.reach = 6
        gear.accessibilityIdentifier = "settings"
        computer.accessibilityIdentifier = "computer"
        for sub in [list, footer] as [UIView] { view.addSubview(sub) }
        for sub in [computer, gear] as [UIView] { footer.addSubview(sub) }
        follower.follow { [weak self] in self?.reload() }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        clock = .scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        clock?.invalidate()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let safe = view.safeAreaInsets
        let footerHeight = Odin.pt(46)
        footer.frame = CGRect(x: 0, y: view.bounds.height - max(safe.bottom - 10, 0) - footerHeight, width: view.bounds.width, height: footerHeight)
        let side = Odin.pt(34)
        gear.frame = CGRect(x: footer.bounds.width - Odin.pt(12) - side, y: (footerHeight - side) / 2, width: side, height: side)
        computer.frame = CGRect(x: Odin.pt(22), y: 0, width: gear.frame.minX - Odin.pt(30), height: footerHeight)
        list.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: footer.frame.minY)
        list.contentInsetAdjustmentBehavior = .never
        let inset = UIEdgeInsets(top: safe.top + Odin.pt(8), left: 0, bottom: Odin.pt(6), right: 0)
        if list.contentInset != inset {
            list.contentInset = inset
            list.contentOffset.y = -inset.top
        }
        if flatHeight != list.bounds.height {
            flatHeight = list.bounds.height
            list.collectionViewLayout.invalidateLayout()
        }
    }

    // MARK: - Contents

    private func reload() {
        state.selected = model.selectedSessionID
        state.projectOrder = model.projectOrder
        let built = SidebarOutline.build(model.sessions, projects: model.projects, state: state)
        let before = faces, drawn = order
        items = Dictionary(built.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var seen: Set<String> = []
        order = built.map(\.key).filter { seen.insert($0).inserted }

        faces = items.reduce(into: [:]) { $0[$1.key] = face($1.key, $1.value) }
        // Titles and selection live on the session, so a kept row can change
        // without moving; most changes touch one row, or none that is listed.
        let changed = order.filter { key in before[key].map { $0 != faces[key] } ?? false }
        if order != drawn || !changed.isEmpty {
            var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
            snapshot.appendSections([0])
            snapshot.appendItems(order)
            snapshot.reconfigureItems(changed)
            source.apply(snapshot, animatingDifferences: !before.isEmpty && view.window != nil)
        }

        switch model.connection {
        case let .online(host): computer.text = host; computer.textColor = Odin.Ink.secondary
        case .connecting: computer.text = "Connecting"; computer.textColor = Odin.Ink.muted
        case .offline, .unconfigured:
            computer.text = "Can’t reach \(model.gateways.first?.name ?? "your Mac")"
            computer.textColor = Odin.Ink.failed
        }
    }

    /// The session above or below, in the order drawn here.
    func neighbour(of id: String?, step: Int) -> String? {
        let ids = order.compactMap { key -> String? in
            if case let .session(row) = items[key] { row.id } else { nil }
        }
        guard !ids.isEmpty else { return nil }
        guard let index = ids.firstIndex(where: { $0 == id }) else { return ids.first }
        return ids[(index + step + ids.count) % ids.count]
    }

    private func height(_ key: String) -> CGFloat {
        let gap = Odin.pt(2)
        switch items[key] {
        case let .folder(folder):
            let first = order.first { $0.hasPrefix("folder:") } == "folder:" + folder.id
            return Odin.pt(32) + Odin.pt(first ? 10 : 14) + gap
        case .more, .moreSettled: return Odin.pt(30)
        case .snoozed, .settled: return Odin.pt(32)
        case let .session(row) where row.startsGroup: return Odin.pt(35) + Odin.pt(Self.groupGap) + gap
        case .gap:
            // Settled sits at the bottom of a short list.
            let rest = order.filter { $0 != "gap" }.reduce(0) { $0 + height($1) }
            let room = flatHeight - list.contentInset.top - list.contentInset.bottom
            return max(Odin.pt(16), room - rest)
        default: return Odin.pt(35) + gap
        }
    }

    private func layout() -> UICollectionViewLayout {
        var config = UICollectionLayoutListConfiguration(appearance: .plain)
        config.showsSeparators = false
        config.backgroundColor = .clear
        config.trailingSwipeActionsConfigurationProvider = { [weak self] path in self?.swipe(path) }
        return UICollectionViewCompositionalLayout.list(using: config)
    }

    private func face(_ key: String, _ item: SidebarOutline.Item) -> Face {
        var face = Face(item: item, height: height(key))
        switch item {
        case .search: face.button = model.liveFeatures.contains("history")
        case .new:
            face.button = model.liveFeatures.contains("schedules")
            face.filtered = state.scope != nil
        case let .folder(folder): face.look = model.look(of: folder.id)
        case let .session(entry):
            guard let session = model.row(entry.id) else { break }
            face.title = session.displayTitle
            face.chosen = entry.id == model.selectedSessionID
            if entry.settled {
                face.project = model.project(of: session)
                face.look = model.look(of: session.projectID)
            } else {
                (face.mark, face.tint) = session.mark(15)
            }
        default: break
        }
        return face
    }

    private func configure(_ cell: SidebarCell, _ face: Face) {
        let item = face.item
        // Asked now: the list may have turned or grown since the face was made.
        cell.fixedHeight = height(item.key)
        let row = cell.row
        row.reset(keepsFilter: item == .new, keepsHistory: item == .search)
        switch item {
        case .search:
            row.lead(OdinIcon.search.image(15), Odin.Ink.muted)
            row.title.text = "Search…"
            if face.button {
                row.history { [weak self] in self?.onOpen(.history) }
            } else {
                row.clearHistory()
                row.accessibilityIdentifier = "sidebar-search"
            }
        case .new:
            row.lead(OdinIcon.plus.image(15), Odin.Ink.muted)
            row.title.text = "New"
            row.filter(active: face.filtered) { [weak self] in self?.scopeMenu() ?? UIMenu() }
            row.schedules(face.button ? { [weak self] in self?.onOpen(.schedules) } : nil)
        case let .folder(folder):
            row.top = cell.fixedHeight - Odin.pt(34)
            row.tile(folder.name, face.look)
            row.title.text = folder.name
            row.title.font = Odin.font(Odin.row, .medium)
            row.title.alpha = 0.92
            row.title.textColor = Odin.Ink.text
            row.chevron(open: folder.open)
            if !folder.open { row.closedSummary(count: folder.count, signal: folder.signal) }
            row.accessibilityIdentifier = "project-" + folder.id
            row.accessibilityValue = folder.open ? "Open" : "Closed"
        case let .session(entry):
            row.depth = entry.depth
            if entry.startsGroup { row.top = Odin.pt(Self.groupGap) }
            if entry.settled {
                row.tile(face.project, face.look)
                row.icon.alpha = 0.45
                row.tileView.alpha = 0.45
            } else {
                if let mark = face.mark, let tint = face.tint { row.lead(mark, tint) }
                // Bright while its agent works or has something to say.
                if !face.chosen, !entry.news, entry.trailing != .working { row.icon.alpha = 0.5 }
            }
            row.title.text = face.title
            row.title.textColor = face.chosen || entry.news ? Odin.Ink.text : (entry.settled || entry.snoozed) ? Odin.Ink.muted : Odin.Ink.secondary
            row.trailing(entry.trailing, dated: entry.settled || entry.snoozed)
            row.selected = face.chosen
            row.accessibilityIdentifier = "session-row-" + entry.id
        case let .more(_, hidden):
            row.title.text = hidden > 0 ? "Show \(hidden) more" : "Show less"
            row.title.font = Odin.font(Odin.caption)
            row.title.textColor = Odin.Ink.muted
            row.lead((hidden > 0 ? OdinIcon.chevronDown : .chevronUp).image(11), Odin.Ink.muted)
        case .moreSettled:
            row.title.text = "Show more"
            row.title.font = Odin.font(Odin.caption)
            row.title.textColor = Odin.Ink.muted
            row.lead(OdinIcon.chevronDown.image(11), Odin.Ink.muted)
        case let .snoozed(count, open):
            row.title.text = "Snoozed"
            row.title.font = Odin.font(13)
            row.title.textColor = Odin.Ink.muted
            row.shelf = true
            row.count(count)
            row.chevron(open: open)
            row.accessibilityIdentifier = "snoozed"
            row.accessibilityValue = open ? "Open" : "Closed"
        case let .settled(count, open):
            row.title.text = "Settled"
            row.title.font = Odin.font(13)
            row.title.textColor = Odin.Ink.muted
            row.shelf = true
            row.count(count)
            row.chevron(open: open)
            row.accessibilityIdentifier = "settled"
            row.accessibilityValue = open ? "Open" : "Closed"
        case .gap:
            row.isAccessibilityElement = false
        }
        row.setNeedsLayout()
    }

    // MARK: - Touch

    func collectionView(_ list: UICollectionView, shouldHighlightItemAt path: IndexPath) -> Bool {
        source.itemIdentifier(for: path) != "gap"
    }

    func collectionView(_ list: UICollectionView, didSelectItemAt path: IndexPath) {
        list.deselectItem(at: path, animated: false)
        guard let key = source.itemIdentifier(for: path), let item = items[key] else { return }
        switch item {
        case .search: onOpen(.search)
        case .new: onOpen(.new(project: state.scope))
        case let .folder(folder):
            Haptics.play(.pick)
            toggle(&state.closed, folder.id)
            UserDefaults.standard.set(Array(state.closed), forKey: Self.closedKey)
            reload()
        case let .session(row): onOpen(.session(row.id))
        case let .more(project, _):
            Haptics.play(.pick)
            toggle(&state.expanded, project)
            reload()
        case .snoozed:
            Haptics.play(.pick)
            state.snoozedOpen.toggle()
            reload()
        case .settled:
            Haptics.play(.pick)
            state.settledOpen.toggle()
            state.settledShown = 10
            reload()
            if state.settledOpen, let last = order.last, let path = source.indexPath(for: last) {
                list.scrollToItem(at: path, at: .bottom, animated: true)
            }
        case .moreSettled:
            Haptics.play(.pick)
            state.settledShown += 25
            reload()
        case .gap: break
        }
    }

    private func toggle(_ set: inout Set<String>, _ id: String) {
        if set.remove(id) == nil { set.insert(id) }
    }

    private func session(at path: IndexPath) -> SessionRecord? {
        guard let key = source.itemIdentifier(for: path), case let .session(row)? = items[key] else { return nil }
        return model.row(row.id)
    }

    private func swipe(_ path: IndexPath) -> UISwipeActionsConfiguration? {
        guard let session = session(at: path), session.origin == .odin else { return nil }
        let settled = session.settled == true
        let action = UIContextualAction(style: .normal, title: nil) { [weak self] _, _, done in
            done(true)
            self?.settle(session, !settled)
        }
        action.image = (settled ? OdinIcon.undo : .check).image(18).withTintColor(Odin.Ink.text, renderingMode: .alwaysOriginal)
        action.accessibilityLabel = settled ? "Move back to list" : "Settle"
        action.backgroundColor = Odin.Ink.surface0
        return UISwipeActionsConfiguration(actions: [action])
    }

    func collectionView(_ list: UICollectionView, contextMenuConfigurationForItemsAt paths: [IndexPath], point: CGPoint) -> UIContextMenuConfiguration? {
        guard let path = paths.first, let key = source.itemIdentifier(for: path) else { return nil }
        if case let .folder(folder)? = items[key] {
            return UIContextMenuConfiguration(identifier: key as NSString, previewProvider: nil) { [weak self] _ in
                UIMenu(children: [UIAction(title: "New session") { _ in self?.onOpen(.new(project: folder.id)) }])
            }
        }
        guard let session = session(at: path) else { return nil }
        return UIContextMenuConfiguration(identifier: key as NSString, previewProvider: nil) { [weak self] _ in
            self?.rowMenu(session)
        }
    }

    func collectionView(_ list: UICollectionView, contextMenuConfiguration: UIContextMenuConfiguration, highlightPreviewForItemAt path: IndexPath) -> UITargetedPreview? {
        guard let cell = list.cellForItem(at: path) as? SidebarCell else { return nil }
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = Odin.Ink.surface2
        parameters.visiblePath = UIBezierPath(roundedRect: cell.row.capsule.frame, cornerRadius: cell.row.capsule.bounds.height / 2)
        return UITargetedPreview(view: cell.row, parameters: parameters)
    }

    /// The desktop's row menu, in its order and words.
    func rowMenu(_ session: SessionRecord, presenter: UIViewController? = nil) -> UIMenu {
        var elements: [UIMenuElement] = []
        let target = presenter ?? self
        if session.isOdinChat, session.attention == .working || session.attention == .needsInput {
            elements.append(UIAction(title: "Stop") { [weak self] _ in Haptics.play(.stop); self?.run { try await $0.stop(session.id) } })
        }
        if model.liveFeatures.contains("triage") {
            if session.isOdinChat {
                elements.append(UIAction(title: session.pinned ? "Unpin" : "Pin", image: OdinIcon.pin.image(14)) { [weak self] _ in
                    Haptics.play(.pick)
                    self?.run { try await $0.pin(session.id, !session.pinned) }
                })
                elements.append(UIAction(title: "Rename…", image: OdinIcon.edit.image(14)) { [weak self, weak target] _ in
                    guard let self else { return }
                    promptRename(session, on: target ?? self)
                })
            }
            if session.origin == .odin {
                if session.isSnoozed {
                    elements.append(UIAction(title: "Wake up", image: OdinIcon.alarm.image(14)) { [weak self] _ in
                        Haptics.play(.light)
                        self?.run { try await $0.snooze(session.id, until: 0) }
                    })
                } else if session.settled != true {
                    let snoozeMenu = UIMenu(title: "Snooze", image: OdinIcon.alarm.image(14), children: [
                        UIAction(title: "1 hour") { [weak self] _ in self?.snooze(session, secondsFromNow: 3600) },
                        UIAction(title: "3 hours") { [weak self] _ in self?.snooze(session, secondsFromNow: 3 * 3600) },
                        UIAction(title: "Tomorrow morning") { [weak self] _ in self?.snoozeUntilTomorrowMorning(session) },
                    ])
                    elements.append(snoozeMenu)
                }
                if session.attention != .doneUnseen, session.settled != true, !session.isSnoozed {
                    elements.append(UIAction(title: "Mark unread") { [weak self] _ in
                        Haptics.play(.light)
                        self?.run { try await $0.markUnread(session.id) }
                    })
                }
            }
        }
        if let pull = session.pr, model.liveFeatures.contains("pullRequest") {
            elements.append(UIAction(title: "Pull request #\(pull.number)", image: OdinIcon.branch.image(14)) { [weak self] _ in self?.onPullRequest(session, pull) })
        }
        if session.origin == .odin {
            let settled = session.settled == true
            elements.append(UIAction(title: settled ? "Move back to list" : "Settle") { [weak self] _ in self?.settle(session, !settled) })
        }
        elements.append(UIAction(title: "Close session", attributes: .destructive) { [weak self, weak target] _ in
            self?.close(session, on: target ?? self)
        })
        return UIMenu(children: elements)
    }

    private func snooze(_ session: SessionRecord, secondsFromNow: Int64) {
        Haptics.play(.light)
        let until = Int64(Date().timeIntervalSince1970) + secondsFromNow
        run { try await $0.snooze(session.id, until: until) }
    }

    private func snoozeUntilTomorrowMorning(_ session: SessionRecord) {
        Haptics.play(.light)
        let calendar = Calendar.current
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: Date()) ?? Date().addingTimeInterval(86400)
        let morning = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) ?? tomorrow
        let until = Int64(morning.timeIntervalSince1970)
        run { try await $0.snooze(session.id, until: until) }
    }

    private func promptRename(_ session: SessionRecord, on presenter: UIViewController) {
        let alert = UIAlertController(title: "Rename session", message: nil, preferredStyle: .alert)
        alert.addTextField { field in
            field.text = session.displayTitle
            field.placeholder = "Session title"
            field.clearButtonMode = .whileEditing
            field.autocapitalizationType = .sentences
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Save", style: .default) { [weak self, weak alert] _ in
            let title = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !title.isEmpty, title != session.displayTitle else { return }
            Haptics.play(.light)
            self?.run { try await $0.rename(session.id, title: title) }
        })
        presenter.present(alert, animated: true)
    }

    private func settle(_ session: SessionRecord, _ settled: Bool) {
        Haptics.play(.light)
        run { try await $0.settle(session.id, settled) }
    }

    private func close(_ session: SessionRecord, on presenter: UIViewController? = nil) {
        let busy = session.attention == .working || session.attention == .needsInput
        // Closing a note keeps it on the Mac; one only this phone has is gone.
        let only = model.notes.notes[session.id].map { $0.version == nil && !$0.isBlank } ?? false
        let close = { [weak self] in
            guard let self else { return }
            Haptics.play(.stop)
            run { model in
                try await model.kill(session.id)
                if model.selectedSessionID == session.id { model.selectedSessionID = nil }
            }
        }
        guard busy || only else { close(); return }
        let alert = only
            ? UIAlertController(title: "Delete this note?", message: "It is only on this \(Device.name).", preferredStyle: .alert)
            : UIAlertController(title: "Close this session?", message: "It is still working and will be stopped.", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: only ? "Delete note" : "Close session", style: .destructive) { _ in close() })
        (presenter ?? self).present(alert, animated: true)
    }

    private func run(_ work: @escaping @MainActor (AppModel) async throws -> Void) {
        Task {
            do { try await work(model) } catch { say(error) }
        }
    }

    // MARK: - Menus

    private func scopeMenu() -> UIMenu {
        var choices = [UIAction(title: "All projects", image: OdinIcon.filter.image(14), state: state.scope == nil ? .on : .off) { [weak self] _ in self?.scope(nil) }]
        var seen: Set<String> = []
        let used = state.projectOrder + model.sessions.map(\.projectID)
        for id in used where seen.insert(id).inserted {
            guard let project = model.projects[id], model.sessions.contains(where: { $0.projectID == id }) else { continue }
            choices.append(UIAction(title: project.displayName, image: TileView.image(project.displayName, model.look(of: id), traits: traitCollection), state: state.scope == id ? .on : .off) { [weak self] _ in self?.scope(id) })
        }
        return UIMenu(children: choices)
    }

    private func scope(_ id: String?) {
        state.scope = id
        reload()
    }

    private func settingsMenu() -> UIMenu {
        var parts: [UIMenuElement] = model.gateways.map { gateway in
            let reachable = model.outcomes[gateway.id]?.isReachable == true
            var actions: [UIAction] = []
            if gateway.id != model.gateways.first?.id {
                actions.append(UIAction(title: "Use first") { [weak self] _ in self?.model.preferGateway(gateway.id) })
            }
            actions.append(UIAction(title: "Forget", attributes: .destructive) { [weak self] _ in self?.forget(gateway) })
            let menu = UIMenu(title: gateway.name, children: actions)
            menu.subtitle = reachable ? "Connected" : "Can’t be reached"
            return menu
        }
        if model.liveFeatures.contains("usage") {
            parts.append(UIAction(title: UsageView.title(model), image: OdinIcon.clock.image(14)) { [weak self] _ in self?.onOpen(.usage) })
        }
        parts.append(UIAction(title: "Live screen…", image: UIImage(systemName: "macwindow")) { [weak self] _ in self?.onOpen(.liveView) })
        parts.append(UIAction(title: "Connect a Mac…", image: OdinIcon.plus.image(14)) { [weak self] _ in self?.onOpen(.connect) })
        return UIMenu(children: parts)
    }

    private func forget(_ gateway: Gateway) {
        let alert = UIAlertController(title: "Forget \(gateway.name)?", message: "You will need its pairing code to connect again.", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Forget", style: .destructive) { [weak self] _ in self?.model.removeGateway(gateway.id) })
        present(alert, animated: true)
    }
}

extension UIViewController {
    /// One plain sentence when something the person asked for did not happen.
    func say(_ error: Error) {
        Haptics.play(.refused)
        let alert = UIAlertController(title: nil, message: error.localizedDescription, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .cancel))
        present(alert, animated: true)
    }
}

// MARK: - Cells

final class SidebarCell: UICollectionViewCell {
    let row = SidebarRowView()
    var fixedHeight: CGFloat = 42

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(row)
        backgroundConfiguration = .clear()
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hovered)))
    }

    @objc private func hovered(_ hover: UIHoverGestureRecognizer) {
        row.hovered = hover.state == .began || hover.state == .changed
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        row.frame = contentView.bounds
    }

    override var isHighlighted: Bool { didSet { row.pressed = isHighlighted } }

    override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        attributes.size.height = fixedHeight
        return attributes
    }
}

final class SidebarRowView: UIView {
    let capsule = UIView()
    let icon = UIImageView()
    let tileView = TileView()
    let title = UILabel()
    private let label = UILabel()
    private let dot = UIView()
    private let loader = LoaderView()
    private let arrow = UIImageView(), signal = UIImageView()
    /// Only the New row has these.
    private var filterButton: OdinButton?
    private var schedulesButton: OdinButton?
    /// Only the Search row has one, when the Mac supports session history.
    private var historyButton: OdinButton?
    private let elbow = CAShapeLayer()

    var depth = 0
    var top: CGFloat = 0
    var shelf = false
    var selected = false { didSet { paint() } }
    var pressed = false { didSet { paint() } }
    var hovered = false { didSet { if hovered != oldValue { paint() } } }
    private var summary = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        elbow.fillColor = nil
        elbow.lineWidth = 1
        layer.addSublayer(elbow)
        for view in [capsule, icon, tileView, title, label, dot, loader, signal, arrow] as [UIView] { addSubview(view) }
        icon.contentMode = .center
        arrow.contentMode = .center
        title.lineBreakMode = .byTruncatingTail
        isAccessibilityElement = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func reset(keepsFilter: Bool = false, keepsHistory: Bool = false) {
        depth = 0
        top = 0
        shelf = false
        summary = false
        selected = false
        for view in [icon, tileView, label, dot, loader, signal, arrow] as [UIView] { view.isHidden = true; view.alpha = 1 }
        if !keepsFilter {
            filterButton?.removeFromSuperview()
            filterButton = nil
            schedules(nil)
        }
        if !keepsHistory {
            historyButton?.removeFromSuperview()
            historyButton = nil
        }
        title.isAccessibilityElement = false
        title.text = nil
        title.font = Odin.font(Odin.row)
        title.textColor = Odin.Ink.secondary
        title.alpha = 1
        label.font = Odin.font(11.5)
        isAccessibilityElement = true
        accessibilityValue = nil
        accessibilityIdentifier = nil
        accessibilityTraits = .button
    }

    func lead(_ image: UIImage, _ tint: UIColor) {
        icon.isHidden = false
        icon.image = image
        icon.tintColor = tint
    }

    func tile(_ name: String, _ look: ProjectLook) {
        tileView.isHidden = false
        tileView.set(name, look)
    }

    func chevron(open: Bool) {
        arrow.isHidden = false
        arrow.image = (open ? OdinIcon.chevronDown : .chevronRight).image(11)
        arrow.tintColor = Odin.Ink.muted
    }

    func count(_ value: Int) {
        label.isHidden = false
        label.text = "\(value)"
        label.font = .monospacedDigitSystemFont(ofSize: 12.5 * Odin.scale, weight: .regular)
        label.textColor = Odin.Ink.muted
    }

    func closedSummary(count value: Int, signal: SidebarOutline.Folder.Signal?) {
        summary = true
        count(value)
        dot.isHidden = signal == nil
        dot.backgroundColor = switch signal {
        case .attention: Odin.Ink.waiting
        case .failed: Odin.Ink.failed
        case .unread: Odin.Ink.running
        default: Odin.Ink.muted
        }
    }

    func history(onTap: @escaping () -> Void) {
        let button = historyButton ?? OdinButton(.clock, 14, label: "Session history")
        if historyButton == nil {
            addSubview(button)
            historyButton = button
        }
        button.onTap = onTap
        button.accessibilityIdentifier = "sidebar-history"
        button.tintColor = Odin.Ink.muted
        isAccessibilityElement = false
        title.isAccessibilityElement = true
        title.accessibilityTraits = .button
        title.accessibilityIdentifier = "sidebar-search"
        accessibilityIdentifier = nil
    }

    func clearHistory() {
        historyButton?.removeFromSuperview()
        historyButton = nil
    }

    /// The Mac's place for it: beside the filter. Nil takes it away.
    func schedules(_ onTap: (() -> Void)?) {
        guard let onTap else {
            schedulesButton?.removeFromSuperview()
            schedulesButton = nil
            return
        }
        let button = schedulesButton ?? OdinButton(.alarm, 14, label: "Scheduled")
        if schedulesButton == nil {
            addSubview(button)
            schedulesButton = button
        }
        button.onTap = onTap
        button.accessibilityIdentifier = "sidebar-schedules"
        button.tintColor = Odin.Ink.muted
        setNeedsLayout()
    }

    func filter(active: Bool, menu: @escaping () -> UIMenu) {
        let button = filterButton ?? OdinButton(.filter, 14, label: "Filter by project")
        if filterButton == nil {
            button.opens(menu)
            addSubview(button)
            filterButton = button
        }
        button.showsMenuAsPrimaryAction = true
        button.preferredMenuElementOrder = .fixed
        button.accessibilityIdentifier = "project-filter"
        button.tintColor = active ? Odin.Ink.text : Odin.Ink.muted
        // The filter is its own control inside the row.
        isAccessibilityElement = false
        title.isAccessibilityElement = true
        title.accessibilityTraits = .button
        title.accessibilityIdentifier = "new-session"
        accessibilityIdentifier = nil
    }

    private func mark(_ image: UIImage, _ tint: UIColor) {
        signal.isHidden = false
        signal.image = image
        signal.tintColor = tint
    }

    /// The marks of `row_marks.odin`: they differ in shape, not only in colour.
    private static var bubble: UIImage {
        drawn("row-bubble") { cg in
            cg.addPath(CGPath(roundedRect: CGRect(x: -7, y: -6, width: 14, height: 10), cornerWidth: 3.4, cornerHeight: 3.4, transform: nil))
            cg.fillPath()
            cg.addLines(between: [CGPoint(x: -4, y: 3), CGPoint(x: -0.4, y: 3), CGPoint(x: -4, y: 6.6)])
            cg.fillPath()
        }
    }

    private static var alert: UIImage {
        drawn("row-alert") { cg in
            cg.fillEllipse(in: CGRect(x: -6.5, y: -6.5, width: 13, height: 13))
            cg.setBlendMode(.clear)
            cg.addPath(CGPath(roundedRect: CGRect(x: -0.8, y: -3.6, width: 1.6, height: 4.6), cornerWidth: 0.8, cornerHeight: 0.8, transform: nil))
            cg.addEllipse(in: CGRect(x: -0.9, y: 2, width: 1.8, height: 1.8))
            cg.fillPath()
        }
    }

    private static func drawn(_ key: String, _ draw: @escaping (CGContext) -> Void) -> UIImage {
        let side = Odin.pt(16)
        return IconCache.image("\(key)-\(side)") {
            UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { context in
                context.cgContext.translateBy(x: side / 2, y: side / 2)
                context.cgContext.scaleBy(x: side / 16, y: side / 16)
                draw(context.cgContext)
            }.withRenderingMode(.alwaysTemplate)
        }
    }

    /// `dated` shows an age: when a snoozed chat comes back, or how long ago one was closed.
    func trailing(_ value: SidebarOutline.Row.Trailing, dated: Bool = false) {
        switch value {
        case .needsYou:
            mark(Self.bubble, Odin.Ink.asks)
            accessibilityValue = "Needs you"
        case .working:
            loader.isHidden = false
            accessibilityValue = "Working"
        case .unread:
            dot.isHidden = false
            dot.backgroundColor = Odin.Ink.running
            accessibilityValue = "Finished"
        case .failed:
            mark(Self.alert, Odin.Ink.failed)
            accessibilityValue = "Failed"
        case let .age(text):
            // An open chat's age is only spoken: the Mac's rows leave it out.
            label.isHidden = !dated
            label.text = text
            label.textColor = Odin.Ink.muted.withAlphaComponent(0.8)
            accessibilityValue = text
        case .draft:
            label.isHidden = false
            label.text = "Draft"
            label.textColor = Odin.Ink.muted
        case let .pull(mark):
            accessibilityValue = mark.spoken
            if mark.state == .merged {
                arrow.isHidden = false
                arrow.image = PullRequestMark.mergedImage
                arrow.tintColor = mark.tint
            } else {
                summary = true
                label.isHidden = false
                label.text = "#\(mark.number)"
                label.font = Odin.mono(11.5)
                label.textColor = mark.checks == .failing ? Odin.Ink.failed : Odin.Ink.muted
                dot.isHidden = false
                dot.backgroundColor = mark.tint
            }
        }
    }

    override var accessibilityLabel: String? {
        get { title.text }
        set { super.accessibilityLabel = newValue }
    }

    /// The line's colour is worked out in layout.
    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        setNeedsLayout()
    }

    private func paint() {
        capsule.backgroundColor = selected ? Odin.Ink.active : pressed || hovered ? Odin.Ink.hover : .clear
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = Odin.pt(12), gap = Odin.pt(2)
        let height = bounds.height - top - gap
        capsule.frame = CGRect(x: side, y: top, width: bounds.width - side * 2, height: height)
        capsule.layer.cornerRadius = height / 2
        capsule.layer.cornerCurve = .continuous
        let middle = top + height / 2
        let left = side + CGFloat(depth) * Odin.pt(14)

        icon.bounds.size = icon.image?.size ?? .zero
        icon.center = CGPoint(x: left + Odin.pt(16), y: middle)
        tileView.bounds.size = CGSize(width: Odin.pt(14), height: Odin.pt(14))
        tileView.center = icon.center

        let right = bounds.width - side
        arrow.bounds.size = arrow.image?.size ?? .zero
        arrow.center = CGPoint(x: right - Odin.pt(15), y: middle)
        loader.bounds.size = loader.intrinsicContentSize
        loader.center = CGPoint(x: right - Odin.pt(18), y: middle)
        signal.bounds.size = signal.image?.size ?? .zero
        signal.center = loader.center
        let reach = Odin.pt(35)
        filterButton?.frame = CGRect(x: right - reach + Odin.pt(3), y: middle - reach / 2, width: reach, height: reach)
        historyButton?.frame = CGRect(x: right - reach + Odin.pt(3), y: middle - reach / 2, width: reach, height: reach)
        schedulesButton?.frame = CGRect(x: right - reach * 2 + Odin.pt(3), y: middle - reach / 2, width: reach, height: reach)

        var limit = right - Odin.pt(14)
        label.sizeToFit()
        if !label.isHidden {
            let end = arrow.isHidden ? right - Odin.pt(13) : arrow.frame.minX - Odin.pt(9)
            label.frame.origin = CGPoint(x: end - label.bounds.width, y: middle - label.bounds.height / 2)
            limit = label.frame.minX - Odin.pt(8)
        } else if !loader.isHidden || !dot.isHidden || !signal.isHidden {
            limit = right - Odin.pt(34)
        } else if !arrow.isHidden || filterButton != nil || historyButton != nil {
            limit = right - Odin.pt(32) - (schedulesButton == nil ? 0 : reach)
        }
        let start = shelf ? side + Odin.pt(12) : left + Odin.pt(32)
        let dotSide = Odin.pt(summary ? 6 : 7)
        dot.bounds.size = CGSize(width: dotSide, height: dotSide)
        dot.layer.cornerRadius = dotSide / 2
        dot.center = CGPoint(x: summary ? label.frame.minX - Odin.pt(9) : right - Odin.pt(18), y: middle)
        if summary, !dot.isHidden { limit = dot.frame.minX - Odin.pt(8) }
        let lineHeight = ceil(title.font.lineHeight)
        title.frame = CGRect(x: start, y: middle - lineHeight / 2, width: max(0, limit - start), height: lineHeight)

        elbow.isHidden = depth == 0
        if depth > 0 {
            let x = left + Odin.pt(2), path = UIBezierPath(), turn = Odin.pt(5)
            path.move(to: CGPoint(x: x, y: 0))
            path.addLine(to: CGPoint(x: x, y: middle - turn))
            path.addQuadCurve(to: CGPoint(x: x + turn, y: middle), controlPoint: CGPoint(x: x, y: middle))
            elbow.path = path.cgPath
            elbow.strokeColor = Odin.Ink.borderStrong.resolvedColor(with: traitCollection).cgColor
        }
    }
}
