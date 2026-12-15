import UIKit

/// Converts UTF-8 byte highlight ranges from the Mac into an attributed string,
/// skipping any out-of-bounds or mid-character offsets safely.
@MainActor
enum PaletteHighlight {
    static func attributed(
        _ text: String,
        font: UIFont,
        base: UIColor,
        accent: UIColor,
        ranges: [[Int]]?,
        accentFont: UIFont? = nil
    ) -> NSAttributedString {
        let out = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: base])
        guard let ranges, !ranges.isEmpty else { return out }
        let utf8 = text.utf8
        let count = utf8.count
        for pair in ranges where pair.count == 2 {
            let lo = pair[0], hi = pair[1]
            guard lo >= 0, hi > lo, hi <= count else { continue }
            let startUTF8 = utf8.index(utf8.startIndex, offsetBy: lo)
            let endUTF8 = utf8.index(utf8.startIndex, offsetBy: hi)
            guard let start = startUTF8.samePosition(in: text),
                  let end = endUTF8.samePosition(in: text)
            else { continue }
            let nsRange = NSRange(start ..< end, in: text)
            var attrs: [NSAttributedString.Key: Any] = [.foregroundColor: accent]
            if let accentFont { attrs[.font] = accentFont }
            out.addAttributes(attrs, range: nsRange)
        }
        return out
    }
}

/// Odin's ⌘Y session history: every live, archived, closed and on-disk session
/// on the paired Mac, searchable by title, prompt, project and message text.
@MainActor
final class HistoryController: UIViewController, UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate {
    var onOpen: (SidebarController.Destination) -> Void = { _ in }
    var onClosed: () -> Void = {}

    private struct Section {
        var id: String
        var title: String
        var items: [DiriClient.HistoryItem]
    }

    private let model: AppModel
    private let panel = BorderedView()
    private let field = UITextField()
    private let glass = UIImageView(image: OdinIcon.search.image(15))
    private let line = UIView()
    private let cancel = OdinButton(.close, 14, label: "Close")
    private let list = UITableView(frame: .zero, style: .plain)
    private let status = UILabel(Odin.font(13), Odin.Ink.muted)

    private var sections: [Section] = []
    private var selected: IndexPath?
    private var loading = true
    private var openingKey: String?
    private var problem: String?
    private var fetchTask: Task<Void, Never>?
    private var keyboard: CGFloat = 0

    init(model: AppModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    deinit {
        fetchTask?.cancel()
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

        field.attributedPlaceholder = NSAttributedString(string: "Search sessions…", attributes: [.foregroundColor: Odin.Ink.muted])
        field.font = Odin.font(Odin.body)
        field.textColor = Odin.Ink.text
        field.tintColor = Odin.Ink.text
        field.returnKeyType = .go
        field.autocorrectionType = .no
        field.delegate = self
        field.accessibilityIdentifier = "history-field"
        field.addAction(UIAction { [weak self] _ in self?.scheduleFetch(debounce: true) }, for: .editingChanged)

        glass.tintColor = Odin.Ink.muted
        glass.contentMode = .center
        line.backgroundColor = Odin.Ink.border
        cancel.reach = 6
        cancel.accessibilityIdentifier = "history-close"
        cancel.onTap = { [weak self] in self?.dismiss(animated: true) }

        status.textAlignment = .center
        status.numberOfLines = 2
        status.text = "Loading sessions…"

        list.backgroundColor = .clear
        list.separatorStyle = .none
        list.dataSource = self
        list.delegate = self
        list.rowHeight = Odin.pt(50)
        list.sectionHeaderTopPadding = 0
        list.keyboardDismissMode = .onDrag
        list.accessibilityIdentifier = "history-list"
        list.register(HistoryCell.self, forCellReuseIdentifier: "row")

        for part in [glass, field, cancel, line, list, status] as [UIView] { panel.addSubview(part) }
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardMoved), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        scheduleFetch(debounce: false)
        field.becomeFirstResponder()
    }

    override var keyCommands: [UIKeyCommand]? {
        func key(_ action: Selector, _ input: String, _ flags: UIKeyModifierFlags = []) -> UIKeyCommand {
            let command = UIKeyCommand(input: input, modifierFlags: flags, action: action)
            command.wantsPriorityOverSystemBehavior = true
            return command
        }
        return [
            EscapeKey.command(#selector(closeKey)),
            key(#selector(closeKey), "y", .command),
            key(#selector(moveUp), UIKeyCommand.inputUpArrow),
            key(#selector(moveDown), UIKeyCommand.inputDownArrow),
            key(#selector(moveUp), "p", .control),
            key(#selector(moveDown), "n", .control),
            key(#selector(openAlternate), "\r", .alternate),
        ]
    }

    @objc private func closeKey() { dismiss(animated: true) }
    @objc private func moveUp() { stepSelection(-1) }
    @objc private func moveDown() { stepSelection(1) }

    @objc private func openAlternate() {
        guard let item = selectedItem else { return }
        let mode: String = switch item.altAction {
        case "resumeTerminal": "terminal"
        case "resumeChat": "chat"
        default: "default"
        }
        activate(item, mode: mode)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        fetchTask?.cancel()
        if isBeingDismissed { onClosed() }
    }

    // MARK: - Loading

    private func scheduleFetch(debounce: Bool) {
        fetchTask?.cancel()
        let query = field.text ?? ""
        fetchTask = Task { [weak self] in
            if debounce {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
            }
            await self?.load(query: query)
        }
    }

    private func load(query: String) async {
        if sections.isEmpty {
            loading = true
            problem = nil
            updateStatus()
        }
        do {
            let response = try await model.history(query: query)
            guard !Task.isCancelled else { return }
            loading = false
            problem = nil
            sections = Self.group(response.items)
            selected = sections.isEmpty ? nil : IndexPath(row: 0, section: 0)
            updateStatus()
            list.reloadData()
            list.setContentOffset(.zero, animated: false)
            view.setNeedsLayout()
        } catch {
            guard !Task.isCancelled else { return }
            loading = false
            problem = error.localizedDescription
            sections = []
            selected = nil
            updateStatus()
            list.reloadData()
            view.setNeedsLayout()
        }
    }

    private func updateStatus() {
        if let problem {
            status.text = problem
            status.isHidden = false
        } else if loading && sections.isEmpty {
            status.text = "Loading sessions…"
            status.isHidden = false
        } else if sections.isEmpty {
            let trimmed = (field.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            status.text = trimmed.isEmpty ? "No sessions yet" : "No matches"
            status.isHidden = false
        } else {
            status.isHidden = true
        }
    }

    static func sectionTitle(for id: String) -> String {
        switch id {
        case "today": "Today"
        case "yesterday": "Yesterday"
        case "thisWeek": "This week"
        case "older": "Older"
        case "matches": "Sessions"
        case "inMessages": "Found in messages"
        default: id
        }
    }

    private static func group(_ items: [DiriClient.HistoryItem]) -> [Section] {
        var result: [Section] = []
        for item in items {
            if let last = result.indices.last, result[last].id == item.section {
                result[last].items.append(item)
            } else {
                result.append(Section(id: item.section, title: sectionTitle(for: item.section), items: [item]))
            }
        }
        return result
    }

    // MARK: - Selection & Activation

    private var selectedItem: DiriClient.HistoryItem? {
        guard let selected,
              selected.section < sections.count,
              selected.row < sections[selected.section].items.count
        else { return nil }
        return sections[selected.section].items[selected.row]
    }

    private func stepSelection(_ delta: Int) {
        let flat = sections.enumerated().flatMap { section, group in
            group.items.indices.map { IndexPath(row: $0, section: section) }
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

    private func activate(_ item: DiriClient.HistoryItem, mode: String = "default") {
        guard openingKey == nil else { return }
        // Fast path: live, unarchived session already in memory.
        if mode == "default", item.action == "select", let existing = model.session(item.key), existing.settled != true, !existing.isArchived {
            Haptics.play(.pick)
            onOpen(.session(existing.id))
            return
        }
        Haptics.play(.pick)
        openingKey = item.key
        list.reloadData()
        Task { [weak self] in
            guard let self else { return }
            do {
                let record = try await model.openHistory(item, mode: mode)
                guard !Task.isCancelled else { return }
                openingKey = nil
                onOpen(.session(record.id))
            } catch {
                guard !Task.isCancelled else { return }
                openingKey = nil
                list.reloadData()
                say(error)
            }
        }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        if let item = selectedItem ?? sections.first?.items.first { activate(item) }
        return false
    }

    // MARK: - Table

    func numberOfSections(in tableView: UITableView) -> Int { sections.count }
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { sections[section].items.count }

    func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "row", for: path) as! HistoryCell
        let item = sections[path.section].items[path.row]
        cell.configure(item, selected: path == selected, opening: openingKey == item.key)
        return cell
    }

    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        let label = UILabel(Odin.font(11.5, .medium), Odin.Ink.muted)
        label.text = sections[section].title
        let holder = UIView()
        holder.backgroundColor = Odin.Ink.surface3
        holder.addSubview(label)
        label.frame = CGRect(x: Odin.pt(14), y: Odin.pt(6), width: 240, height: Odin.pt(18))
        return holder
    }

    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat { Odin.pt(28) }

    func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        selected = path
        activate(sections[path.section].items[path.row])
    }

    func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt path: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        let item = sections[path.section].items[path.row]
        guard item.altAction != nil else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            UIMenu(children: [
                UIAction(title: "Resume as chat", image: OdinIcon.chat.image(15)) { _ in
                    self?.activate(item, mode: "chat")
                },
                UIAction(title: "Resume in terminal", image: OdinIcon.terminal.image(15)) { _ in
                    self?.activate(item, mode: "terminal")
                },
            ])
        }
    }

    // MARK: - Layout

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let safe = view.safeAreaInsets, across = view.bounds.width - safe.left - safe.right
        let width = min(across - Odin.pt(20), Odin.pt(560)), head = Odin.pt(46)
        let top = safe.top + Odin.pt(across >= 700 ? 60 : 6)
        let room = view.bounds.height - top - max(keyboard, view.safeAreaInsets.bottom) - Odin.pt(10)
        let rows = sections.reduce(0) { $0 + Odin.pt(28) + CGFloat($1.items.count) * list.rowHeight } + Odin.pt(8)
        let height = min(room, head + (sections.isEmpty ? Odin.pt(76) : rows))
        panel.frame = CGRect(x: safe.left + (across - width) / 2, y: top, width: width, height: height)
        glass.frame = CGRect(x: Odin.pt(10), y: 0, width: Odin.pt(22), height: head)
        let side = Odin.pt(30)
        cancel.frame = CGRect(x: width - side - Odin.pt(8), y: (head - side) / 2, width: side, height: side)
        field.frame = CGRect(x: Odin.pt(38), y: 0, width: cancel.frame.minX - Odin.pt(42), height: head)
        line.frame = CGRect(x: 0, y: head, width: width, height: 1)
        list.frame = CGRect(x: 0, y: head + 1, width: width, height: height - head - 1)
        status.frame = list.frame.insetBy(dx: Odin.pt(16), dy: 0)
    }

    @objc private func keyboardMoved(_ note: Notification) {
        guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        keyboard = max(0, view.bounds.maxY - view.convert(frame, from: nil).minY)
        view.setNeedsLayout()
    }
}

private final class HistoryCell: UITableViewCell {
    private let back = UIView()
    private let mark = UIImageView()
    private let title = UILabel()
    private let subtitle = UILabel(Odin.font(11.5), Odin.Ink.muted)
    private let age = UILabel(Odin.font(11.5), Odin.Ink.muted)
    private let spinner = UIActivityIndicatorView(style: .medium)
    private var isChosen = false

    override init(style: CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
        mark.contentMode = .center
        title.lineBreakMode = .byTruncatingTail
        subtitle.lineBreakMode = .byTruncatingTail
        age.textAlignment = .right
        spinner.transform = CGAffineTransform(scaleX: 0.75, y: 0.75)
        spinner.hidesWhenStopped = true
        for view in [back, mark, title, subtitle, age, spinner] as [UIView] { contentView.addSubview(view) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func configure(_ item: DiriClient.HistoryItem, selected: Bool, opening: Bool) {
        isChosen = selected
        if let logo = OdinLogo(kind: item.agent) {
            mark.image = logo.image(14)
            mark.tintColor = logo.tint
        } else {
            let icon: OdinIcon = item.origin == "gui" ? .chat : .terminal
            mark.image = icon.image(14)
            mark.tintColor = selected ? Odin.Ink.text : Odin.Ink.muted
        }

        let displayTitle = item.title.isEmpty ? "Untitled session" : item.title
        let baseColor = selected ? Odin.Ink.text : Odin.Ink.secondary
        let font = Odin.font(13.5)
        if let highlights = item.highlights, !highlights.isEmpty, !item.title.isEmpty {
            title.attributedText = PaletteHighlight.attributed(
                displayTitle, font: font, base: baseColor, accent: Odin.Ink.text,
                ranges: highlights, accentFont: Odin.font(13.5, .medium)
            )
        } else {
            title.attributedText = nil
            title.font = font
            title.textColor = Odin.Ink.text
            title.text = displayTitle
        }

        var parts: [String] = []
        if let project = item.project, !project.isEmpty { parts.append(project) }
        parts.append(item.origin == "gui" ? "Chat" : "Terminal")
        if item.archived {
            parts.append("archived")
        } else if item.kind == "transcript" {
            parts.append("not in Diri")
        } else if item.working {
            parts.append("closed, still working")
        } else if item.closed {
            parts.append("closed")
        }
        subtitle.text = parts.joined(separator: "  ·  ")

        if opening {
            age.isHidden = true
            spinner.startAnimating()
        } else {
            spinner.stopAnimating()
            age.isHidden = false
            age.text = item.ts > 0 ? SidebarOutline.age(item.ts, now: .now) : ""
        }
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
        back.layer.cornerRadius = Odin.pt(10)
        back.layer.cornerCurve = .continuous
        mark.frame = CGRect(x: Odin.pt(14), y: 0, width: Odin.pt(18), height: bounds.height)

        age.sizeToFit()
        let rightWidth = spinner.isAnimating ? Odin.pt(22) : min(age.bounds.width, Odin.pt(54))
        let rightEdge = bounds.width - Odin.pt(16)
        let titleHeight = ceil(Odin.font(13.5).lineHeight)
        let subHeight = ceil(subtitle.font.lineHeight)
        let total = titleHeight + subHeight + 2
        let top = (bounds.height - total) / 2

        age.frame = CGRect(x: rightEdge - rightWidth, y: top + 1, width: rightWidth, height: titleHeight)
        spinner.center = CGPoint(x: rightEdge - Odin.pt(10), y: bounds.height / 2)

        let textX = Odin.pt(40)
        let titleMaxX = (rightWidth > 0 ? rightEdge - rightWidth - Odin.pt(8) : rightEdge)
        title.frame = CGRect(x: textX, y: top, width: max(0, titleMaxX - textX), height: titleHeight)
        subtitle.frame = CGRect(x: textX, y: top + titleHeight + 2, width: max(0, rightEdge - textX), height: subHeight)
    }
}
