import UIKit

/// Odin's command palette: type to find a session or run an action.
@MainActor
final class SearchController: UIViewController, UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate {
    var onOpen: (SidebarController.Destination) -> Void = { _ in }

    private enum Entry { case action(OdinIcon, String, SidebarController.Destination), session(SessionRecord) }
    private struct Group { var title: String; var entries: [Entry] }

    private let model: AppModel
    private let panel = BorderedView(), field = UITextField(), glass = UIImageView(image: OdinIcon.search.image(15)), line = UIView()
    private let cancel = OdinButton(.close, 14, label: "Close"), list = UITableView(frame: .zero, style: .plain)
    private let none = UILabel(Odin.font(13), Odin.Ink.muted)
    private var groups: [Group] = []
    private var keyboard: CGFloat = 0

    init(model: AppModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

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
        field.attributedPlaceholder = NSAttributedString(string: "Type a command or search…", attributes: [.foregroundColor: Odin.Ink.muted])
        field.font = Odin.font(Odin.body)
        field.textColor = Odin.Ink.text
        field.tintColor = Odin.Ink.text
        field.returnKeyType = .go
        field.autocorrectionType = .no
        field.delegate = self
        field.accessibilityIdentifier = "search-field"
        field.addAction(UIAction { [weak self] _ in self?.search() }, for: .editingChanged)
        glass.tintColor = Odin.Ink.muted
        glass.contentMode = .center
        line.backgroundColor = Odin.Ink.border
        cancel.reach = 6
        cancel.accessibilityIdentifier = "search-close"
        cancel.onTap = { [weak self] in self?.dismiss(animated: true) }
        none.text = "No matches"
        none.textAlignment = .center
        list.backgroundColor = .clear
        list.separatorStyle = .none
        list.dataSource = self
        list.delegate = self
        list.rowHeight = Odin.pt(37)
        list.sectionHeaderTopPadding = 0
        list.keyboardDismissMode = .onDrag
        list.register(SearchCell.self, forCellReuseIdentifier: "entry")
        for part in [glass, field, cancel, line, list, none] as [UIView] { panel.addSubview(part) }
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardMoved), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        search()
        field.becomeFirstResponder()
    }

    override var keyCommands: [UIKeyCommand]? { [EscapeKey.command(#selector(closeKey))] }
    @objc private func closeKey() { dismiss(animated: true) }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed { onClosed() }
    }

    /// Runs once the search has gone.
    var onClosed: () -> Void = {}

    private func search() {
        let words = (field.text ?? "").lowercased().split(separator: " ").map(String.init)
        func fits(_ text: String) -> Bool { words.allSatisfy { text.lowercased().contains($0) } }
        let all: [(OdinIcon, String, SidebarController.Destination)] = [(.plus, "New session", .new(project: nil)), (.settings, "Connect a Mac…", .connect)]
        let actions = all.filter { fits($0.1) }.map { Entry.action($0.0, $0.1, $0.2) }
        let sessions = model.sessions
            .filter { !$0.isAuxiliaryTerminal && fits("\($0.displayTitle) \(model.project(of: $0)) \($0.gitBranch ?? "")") }
            .sorted { ($0.settled == true ? 1 : 0, -$0.updatedAt) < ($1.settled == true ? 1 : 0, -$1.updatedAt) }
            .prefix(60).map(Entry.session)
        groups = [Group(title: "Actions", entries: actions), Group(title: "Sessions", entries: Array(sessions))].filter { !$0.entries.isEmpty }
        // Once there are words, the sessions they find come first.
        if !words.isEmpty { groups.reverse() }
        none.isHidden = !groups.isEmpty
        list.reloadData()
        list.setContentOffset(.zero, animated: false)
        view.setNeedsLayout()
    }

    private func open(_ entry: Entry) {
        switch entry {
        case let .action(_, _, destination): onOpen(destination)
        case let .session(session): onOpen(.session(session.id))
        }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        if let first = groups.first?.entries.first { open(first) }
        return false
    }

    func numberOfSections(in tableView: UITableView) -> Int { groups.count }
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { groups[section].entries.count }

    func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "entry", for: path) as! SearchCell
        switch groups[path.section].entries[path.row] {
        case let .action(icon, title, _): cell.set(icon.image(14), Odin.Ink.muted, title, nil)
        case let .session(session):
            let mark = session.mark(14)
            cell.set(mark.image, mark.tint, session.displayTitle, model.project(of: session))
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

    func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) { open(groups[path.section].entries[path.row]) }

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
        field.frame = CGRect(x: Odin.pt(38), y: 0, width: cancel.frame.minX - Odin.pt(42), height: head)
        line.frame = CGRect(x: 0, y: head, width: width, height: 1)
        list.frame = CGRect(x: 0, y: head + 1, width: width, height: height - head - 1)
        none.frame = list.frame
    }

    @objc private func keyboardMoved(_ note: Notification) {
        guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        keyboard = max(0, view.bounds.maxY - view.convert(frame, from: nil).minY)
        view.setNeedsLayout()
    }
}

private final class SearchCell: UITableViewCell {
    private let back = UIView(), mark = UIImageView(), title = UILabel(Odin.font(13.5), Odin.Ink.text), detail = UILabel(Odin.font(12), Odin.Ink.muted)

    override init(style: CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
        mark.contentMode = .center
        for view in [back, mark, title, detail] as [UIView] { contentView.addSubview(view) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func set(_ image: UIImage, _ tint: UIColor, _ text: String, _ side: String?) {
        mark.image = image
        mark.tintColor = tint
        title.text = text
        detail.text = side
        setNeedsLayout()
    }

    override func setHighlighted(_ highlighted: Bool, animated: Bool) { back.backgroundColor = highlighted ? Odin.Ink.active : .clear }

    override func layoutSubviews() {
        super.layoutSubviews()
        back.frame = contentView.bounds.insetBy(dx: Odin.pt(6), dy: 1)
        back.layer.cornerRadius = back.bounds.height / 2
        mark.frame = CGRect(x: Odin.pt(14), y: 0, width: Odin.pt(16), height: bounds.height)
        detail.sizeToFit()
        let width = min(detail.bounds.width, bounds.width * 0.35)
        detail.frame = CGRect(x: bounds.width - Odin.pt(18) - width, y: 0, width: width, height: bounds.height)
        title.frame = CGRect(x: Odin.pt(40), y: 0, width: detail.frame.minX - Odin.pt(48), height: bounds.height)
    }
}
