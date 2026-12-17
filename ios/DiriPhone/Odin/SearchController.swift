import UIKit

/// Odin's ⌘K command palette, with ⌘P Folders as a nested page inside it.
@MainActor
final class SearchController: UIViewController, UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate {
    enum Mode { case root, folders }

    var onOpen: (SidebarController.Destination) -> Void = { _ in }
    /// Overrides the default "open New session here" when launched from NewController.
    var onOpenFolder: ((DiriClient.OpenedFolder) -> Void)?
    /// Runs once the search has gone.
    var onClosed: () -> Void = {}

    private enum Entry {
        case action(OdinIcon, String, Action)
        case session(SessionRecord)
        case folder(DiriClient.FolderItem)
    }

    private enum Action {
        case destination(SidebarController.Destination)
        case enterFolders
    }

    private struct Group { var title: String; var entries: [Entry] }

    private let model: AppModel
    private let initialMode: Mode
    private var mode: Mode
    private let panel = BorderedView()
    private let field = PaletteTextField()
    private let glass = UIImageView(image: OdinIcon.search.image(15))
    private let chip = BorderedView()
    private let chipLabel = UILabel(Odin.font(11.5, .medium), Odin.Ink.secondary)
    private let line = UIView()
    private let cancel = OdinButton(.close, 14, label: "Close")
    private let list = UITableView(frame: .zero, style: .plain)
    private let none = UILabel(Odin.font(13), Odin.Ink.muted)

    private var groups: [Group] = []
    private var selected: IndexPath?
    private var keyboard: CGFloat = 0
    private var folderTask: Task<Void, Never>?
    private var folderLoading = false
    private var folderIndexing = false
    private var folderProblem: String?
    private var openingFolderPath: String?

    init(model: AppModel, mode: Mode = .root) {
        self.model = model
        initialMode = mode
        self.mode = mode
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    deinit {
        folderTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        let back = UIControl(frame: view.bounds)
        back.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        back.addAction(UIAction { [weak self] _ in self?.dismiss(animated: true) }, for: .touchUpInside)
        view.addSubview(back)

        panel.backgroundColor = Odin.Ink.surface3
        panel.border = Odin.Ink.borderStrong
        panel.layer.cornerRadius = Odin.pt(14)
        panel.clipsToBounds = true
        view.addSubview(panel)

        field.font = Odin.font(Odin.body)
        field.textColor = Odin.Ink.text
        field.tintColor = Odin.Ink.text
        field.returnKeyType = .go
        field.autocorrectionType = .no
        field.delegate = self
        field.accessibilityIdentifier = "search-field"
        field.addAction(UIAction { [weak self] _ in self?.queryChanged() }, for: .editingChanged)
        field.onEmptyBackspace = { [weak self] in
            guard let self, mode == .folders, initialMode == .root else { return }
            switchMode(.root)
        }

        glass.tintColor = Odin.Ink.muted
        glass.contentMode = .center

        chip.backgroundColor = Odin.Ink.hover
        chip.border = Odin.Ink.border
        chip.layer.cornerRadius = Odin.pt(11)
        chipLabel.text = "Folders"
        chipLabel.textAlignment = .center
        chip.addSubview(chipLabel)
        chip.isUserInteractionEnabled = true
        chip.accessibilityIdentifier = "folders-chip"
        chip.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(chipTapped)))

        line.backgroundColor = Odin.Ink.border
        cancel.reach = 6
        cancel.accessibilityIdentifier = "search-close"
        cancel.onTap = { [weak self] in self?.dismiss(animated: true) }

        none.text = "No matches"
        none.textAlignment = .center
        none.numberOfLines = 2

        list.backgroundColor = .clear
        list.separatorStyle = .none
        list.dataSource = self
        list.delegate = self
        list.rowHeight = Odin.pt(37)
        list.sectionHeaderTopPadding = 0
        list.keyboardDismissMode = .onDrag
        list.register(SearchCell.self, forCellReuseIdentifier: "entry")

        for part in [glass, chip, field, cancel, line, list, none] as [UIView] { panel.addSubview(part) }
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardMoved), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        applyMode()
        field.becomeFirstResponder()
    }

    override var keyCommands: [UIKeyCommand]? {
        func key(_ action: Selector, _ input: String, _ flags: UIKeyModifierFlags = []) -> UIKeyCommand {
            let command = UIKeyCommand(input: input, modifierFlags: flags, action: action)
            command.wantsPriorityOverSystemBehavior = true
            return command
        }
        var commands = [
            EscapeKey.command(#selector(escapeKey)),
            key(#selector(toggleFoldersKey), "p", .command),
            key(#selector(toggleSearchKey), "k", .command),
            key(#selector(moveUp), UIKeyCommand.inputUpArrow),
            key(#selector(moveDown), UIKeyCommand.inputDownArrow),
            key(#selector(moveUp), "p", .control),
            key(#selector(moveDown), "n", .control),
        ]
        if model.liveFeatures.contains("history") {
            commands.append(key(#selector(openHistoryKey), "y", .command))
        }
        return commands
    }

    @objc private func escapeKey() {
        if mode == .folders, initialMode == .root {
            switchMode(.root)
        } else {
            dismiss(animated: true)
        }
    }

    @objc private func toggleFoldersKey() {
        if mode == .folders {
            dismiss(animated: true)
        } else if model.liveFeatures.contains("folders") {
            switchMode(.folders)
        }
    }

    @objc private func toggleSearchKey() {
        if mode == .folders {
            switchMode(.root)
        } else {
            dismiss(animated: true)
        }
    }

    @objc private func openHistoryKey() {
        onOpen(.history)
    }

    @objc private func chipTapped() {
        if initialMode == .root { switchMode(.root) }
    }

    @objc private func moveUp() { stepSelection(-1) }
    @objc private func moveDown() { stepSelection(1) }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        folderTask?.cancel()
        if isBeingDismissed { onClosed() }
    }

    // MARK: - Modes & Search

    private func switchMode(_ next: Mode) {
        guard next != mode else { return }
        mode = next
        field.text = ""
        folderTask?.cancel()
        folderProblem = nil
        openingFolderPath = nil
        applyMode()
    }

    private func applyMode() {
        let placeholder = mode == .folders ? "Search folders…" : "Type a command or search…"
        field.attributedPlaceholder = NSAttributedString(string: placeholder, attributes: [.foregroundColor: Odin.Ink.muted])
        chip.isHidden = mode != .folders
        queryChanged(debounceFolders: false)
        view.setNeedsLayout()
    }

    private func queryChanged(debounceFolders: Bool = true) {
        switch mode {
        case .root:
            searchRoot()
        case .folders:
            scheduleFolderSearch(debounce: debounceFolders)
        }
    }

    private func searchRoot() {
        let words = (field.text ?? "").lowercased().split(separator: " ").map(String.init)
        func fits(_ text: String) -> Bool { words.allSatisfy { text.lowercased().contains($0) } }
        var all: [(OdinIcon, String, Action)] = [
            (.plus, "New session", .destination(.new(project: nil))),
        ]
        if model.liveFeatures.contains("folders") {
            all.append((.folder, "Open folder…", .enterFolders))
        }
        if model.liveFeatures.contains("history") {
            all.append((.clock, "Session history", .destination(.history)))
        }
        all.append((.globe, "Live screen…", .destination(.liveView)))
        all.append((.settings, "Connect a Mac…", .destination(.connect)))

        let actions = all.filter { fits($0.1) }.map { Entry.action($0.0, $0.1, $0.2) }
        let sessions = model.sessions
            .filter { !$0.isAuxiliaryTerminal && fits("\($0.displayTitle) \(model.project(of: $0)) \($0.gitBranch ?? "")") }
            .sorted { ($0.settled == true ? 1 : 0, -$0.updatedAt) < ($1.settled == true ? 1 : 0, -$1.updatedAt) }
            .prefix(60).map(Entry.session)
        groups = [Group(title: "Actions", entries: actions), Group(title: "Sessions", entries: Array(sessions))].filter { !$0.entries.isEmpty }
        // Once there are words, the sessions they find come first.
        if !words.isEmpty { groups.reverse() }
        selected = groups.isEmpty ? nil : IndexPath(row: 0, section: 0)
        none.text = "No matches"
        none.isHidden = !groups.isEmpty
        list.reloadData()
        list.setContentOffset(.zero, animated: false)
        view.setNeedsLayout()
    }

    private func scheduleFolderSearch(debounce: Bool, retryOnce: Bool = true) {
        folderTask?.cancel()
        let query = field.text ?? ""
        folderTask = Task { [weak self] in
            if debounce {
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled else { return }
            }
            await self?.loadFolders(query: query, retryOnce: retryOnce)
        }
    }

    private func loadFolders(query: String, retryOnce: Bool) async {
        if groups.isEmpty {
            folderLoading = true
            folderProblem = nil
            updateFolderEmptyState()
        }
        do {
            let response = try await model.folders(query: query)
            guard !Task.isCancelled, mode == .folders else { return }
            folderLoading = false
            folderIndexing = response.indexing
            folderProblem = nil
            groups = Self.groupFolders(response.items)
            selected = groups.isEmpty ? nil : IndexPath(row: 0, section: 0)
            updateFolderEmptyState()
            list.reloadData()
            list.setContentOffset(.zero, animated: false)
            view.setNeedsLayout()

            if retryOnce, response.indexing, response.items.isEmpty {
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled, mode == .folders, (field.text ?? "") == query else { return }
                await loadFolders(query: query, retryOnce: false)
            }
        } catch {
            guard !Task.isCancelled, mode == .folders else { return }
            folderLoading = false
            folderIndexing = false
            folderProblem = error.localizedDescription
            groups = []
            selected = nil
            updateFolderEmptyState()
            list.reloadData()
            view.setNeedsLayout()
        }
    }

    private func updateFolderEmptyState() {
        if let folderProblem {
            none.text = folderProblem
            none.isHidden = false
        } else if groups.isEmpty {
            none.text = (folderIndexing || folderLoading) ? "Finding folders…" : "No matches"
            none.isHidden = false
        } else {
            none.isHidden = true
        }
    }

    private static func groupFolders(_ items: [DiriClient.FolderItem]) -> [Group] {
        func title(_ section: String) -> String {
            switch section {
            case "projects": "Projects"
            case "recent": "Recent"
            default: "Folders"
            }
        }
        var result: [Group] = []
        for item in items {
            let label = title(item.section)
            if let last = result.indices.last, result[last].title == label {
                result[last].entries.append(.folder(item))
            } else {
                result.append(Group(title: label, entries: [.folder(item)]))
            }
        }
        return result
    }

    // MARK: - Selection & Activation

    private var selectedEntry: Entry? {
        guard let selected,
              selected.section < groups.count,
              selected.row < groups[selected.section].entries.count
        else { return nil }
        return groups[selected.section].entries[selected.row]
    }

    private func stepSelection(_ delta: Int) {
        let flat = groups.enumerated().flatMap { section, group in
            group.entries.indices.map { IndexPath(row: $0, section: section) }
        }
        guard !flat.isEmpty else { return }
        let next: IndexPath
        if let current = selected, let index = flat.firstIndex(of: current) {
            next = flat[max(0, min(flat.count - 1, index + delta))]
        } else {
            next = flat[0]
        }
        let previous = selected
        selected = next
        let reload = [previous, next].compactMap { $0 }
        list.reloadRows(at: Array(Set(reload)), with: .none)
        list.scrollToRow(at: next, at: .none, animated: false)
    }

    private func open(_ entry: Entry) {
        switch entry {
        case let .action(_, _, action):
            switch action {
            case let .destination(destination): onOpen(destination)
            case .enterFolders: switchMode(.folders)
            }
        case let .session(session):
            onOpen(.session(session.id))
        case let .folder(folder):
            openFolder(folder)
        }
    }

    private func openFolder(_ item: DiriClient.FolderItem) {
        guard openingFolderPath == nil else { return }
        Haptics.play(.pick)
        openingFolderPath = item.path
        Task { [weak self] in
            guard let self else { return }
            do {
                let opened = try await model.openFolder(item.path)
                guard !Task.isCancelled else { return }
                openingFolderPath = nil
                if let onOpenFolder {
                    onOpenFolder(opened)
                } else {
                    onOpen(.newFolder(path: opened.path, project: opened.projectID))
                }
            } catch {
                guard !Task.isCancelled else { return }
                openingFolderPath = nil
                say(error)
            }
        }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        if let entry = selectedEntry ?? groups.first?.entries.first { open(entry) }
        return false
    }

    // MARK: - Table

    func numberOfSections(in tableView: UITableView) -> Int { groups.count }
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { groups[section].entries.count }

    func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "entry", for: path) as! SearchCell
        let isSelected = path == selected
        switch groups[path.section].entries[path.row] {
        case let .action(icon, title, _):
            cell.set(icon.image(14), Odin.Ink.muted, title, nil, selected: isSelected)
        case let .session(session):
            let mark = session.mark(14)
            cell.set(mark.image, mark.tint, session.displayTitle, model.project(of: session), selected: isSelected)
        case let .folder(folder):
            let look = folder.projectID.map(model.look(of:)) ?? .letter
            let image: UIImage
            let tint: UIColor
            if !look.isLetter {
                image = TileView.image(folder.name, look, side: Odin.pt(15), traits: traitCollection)
                tint = Odin.Ink.secondary
            } else {
                image = (folder.git ? OdinIcon.branch : .folder).image(14)
                tint = isSelected ? Odin.Ink.text : Odin.Ink.muted
            }
            if let highlights = folder.highlights, !highlights.isEmpty {
                let attr = PaletteHighlight.attributed(
                    folder.name,
                    font: Odin.font(13.5),
                    base: isSelected ? Odin.Ink.text : Odin.Ink.secondary,
                    accent: Odin.Ink.text,
                    ranges: highlights,
                    accentFont: Odin.font(13.5, .medium)
                )
                cell.setAttributed(image, tint, attr, folder.displayPath, selected: isSelected)
            } else {
                cell.set(image, tint, folder.name, folder.displayPath, selected: isSelected)
            }
        }
        return cell
    }

    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        let label = UILabel(Odin.font(11.5, .medium), Odin.Ink.muted)
        label.text = groups[section].title
        let holder = UIView()
        holder.backgroundColor = Odin.Ink.surface3
        holder.addSubview(label)
        label.frame = CGRect(x: Odin.pt(14), y: Odin.pt(6), width: 240, height: Odin.pt(18))
        return holder
    }

    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat { Odin.pt(28) }

    func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        selected = path
        open(groups[path.section].entries[path.row])
    }

    // MARK: - Layout

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let safe = view.safeAreaInsets, across = view.bounds.width - safe.left - safe.right
        let width = min(across - Odin.pt(20), Odin.pt(480)), head = Odin.pt(46)
        let top = safe.top + Odin.pt(across >= 700 ? 60 : 6)
        let room = view.bounds.height - top - max(keyboard, view.safeAreaInsets.bottom) - Odin.pt(10)
        let rows = groups.reduce(0) { $0 + Odin.pt(28) + CGFloat($1.entries.count) * list.rowHeight } + Odin.pt(8)
        let height = min(room, head + (groups.isEmpty ? Odin.pt(70) : rows))
        panel.frame = CGRect(x: safe.left + (across - width) / 2, y: top, width: width, height: height)
        glass.frame = CGRect(x: Odin.pt(10), y: 0, width: Odin.pt(22), height: head)
        let side = Odin.pt(30)
        cancel.frame = CGRect(x: width - side - Odin.pt(8), y: (head - side) / 2, width: side, height: side)

        var fieldX = Odin.pt(38)
        if mode == .folders {
            chipLabel.sizeToFit()
            let chipW = chipLabel.bounds.width + Odin.pt(16), chipH = Odin.pt(22)
            chip.frame = CGRect(x: fieldX, y: (head - chipH) / 2, width: chipW, height: chipH)
            chipLabel.frame = chip.bounds
            fieldX = chip.frame.maxX + Odin.pt(8)
        }
        field.frame = CGRect(x: fieldX, y: 0, width: max(40, cancel.frame.minX - fieldX - Odin.pt(4)), height: head)
        line.frame = CGRect(x: 0, y: head, width: width, height: 1)
        list.frame = CGRect(x: 0, y: head + 1, width: width, height: height - head - 1)
        none.frame = list.frame.insetBy(dx: Odin.pt(16), dy: 0)
    }

    @objc private func keyboardMoved(_ note: Notification) {
        guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        keyboard = max(0, view.bounds.maxY - view.convert(frame, from: nil).minY)
        view.setNeedsLayout()
    }
}

private final class PaletteTextField: UITextField {
    var onEmptyBackspace: (() -> Void)?

    override func deleteBackward() {
        let wasEmpty = (text ?? "").isEmpty && markedTextRange == nil
        super.deleteBackward()
        if wasEmpty { onEmptyBackspace?() }
    }
}

private final class SearchCell: UITableViewCell {
    private let back = UIView(), mark = UIImageView(), title = UILabel(Odin.font(13.5), Odin.Ink.text), detail = UILabel(Odin.font(12), Odin.Ink.muted)
    private var isChosen = false

    override init(style: CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
        mark.contentMode = .center
        title.lineBreakMode = .byTruncatingTail
        detail.lineBreakMode = .byTruncatingHead
        for view in [back, mark, title, detail] as [UIView] { contentView.addSubview(view) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func set(_ image: UIImage, _ tint: UIColor, _ text: String, _ side: String?, selected: Bool = false) {
        isChosen = selected
        mark.image = image
        mark.tintColor = tint
        title.attributedText = nil
        title.font = Odin.font(13.5)
        title.textColor = Odin.Ink.text
        title.text = text
        detail.text = side
        paint()
        setNeedsLayout()
    }

    func setAttributed(_ image: UIImage, _ tint: UIColor, _ text: NSAttributedString, _ side: String?, selected: Bool = false) {
        isChosen = selected
        mark.image = image
        mark.tintColor = tint
        title.attributedText = text
        detail.text = side
        paint()
        setNeedsLayout()
    }

    private func paint() {
        back.backgroundColor = isHighlighted || isChosen ? Odin.Ink.active : .clear
    }

    override func setHighlighted(_ highlighted: Bool, animated: Bool) {
        super.setHighlighted(highlighted, animated: animated)
        paint()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        back.frame = contentView.bounds.insetBy(dx: Odin.pt(6), dy: 1)
        back.layer.cornerRadius = back.bounds.height / 2
        mark.frame = CGRect(x: Odin.pt(14), y: 0, width: Odin.pt(16), height: bounds.height)
        detail.sizeToFit()
        let width = min(detail.bounds.width, bounds.width * 0.44)
        detail.frame = CGRect(x: bounds.width - Odin.pt(18) - width, y: 0, width: width, height: bounds.height)
        title.frame = CGRect(x: Odin.pt(40), y: 0, width: max(0, detail.frame.minX - Odin.pt(48)), height: bounds.height)
    }
}
