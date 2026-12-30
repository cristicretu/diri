import UIKit

/// Where a composer's commands and skills come from. Another `key` is another
/// list: a chat's agent changed, or a new chat's folder.
struct CompletionSource {
    var key: String
    var load: @MainActor () async throws -> DiriClient.SkillList
    var expand: @MainActor (String) async throws -> DiriClient.ExpandedSkill
    /// What "@" finds. `nil` on a Mac that can't look.
    var mentions: (@MainActor (String) async throws -> DiriClient.MentionList)?
}

/// Offers the agent's commands on "/", the skills on ":" and the project's
/// files on "@" while they are typed, in a list over the message field.
@MainActor
final class CompletionPicker {
    enum Key { case up, down, choose, dismiss }

    let view = CompletionList()
    var onEdit: (CompletionTrigger.Edit) -> Void = { _ in }
    /// The list opened, closed or changed its height.
    var onLayout: () -> Void = {}
    /// Started or stopped waiting for a skill's instructions.
    var onExpanding: () -> Void = {}
    var onError: (Error) -> Void = { _ in }

    /// `nil` where the Mac can't list any.
    var source: CompletionSource? {
        didSet {
            guard source?.key != oldValue?.key else { return }
            loading?.cancel()
            loading = nil
            list = nil
            finder.ask = source?.mentions
            stopExpanding()
            if trigger != nil { refresh() }
            show()
        }
    }

    let finder = MentionFinder()

    private(set) var isOpen = false
    /// Whether a whole row fits over the field: on its side, a phone's keyboard
    /// can leave less than that.
    private var hasRoom = true
    var isExpanding: Bool { expanding != nil }

    private var text = ""
    private var trigger: CompletionTrigger?
    /// Where the word is whose list was sent away: it stays away for that word.
    private var dismissed: Int?
    private var list: DiriClient.SkillList?
    private var loadedAt = Date.distantPast
    private var loading: Task<Void, Never>?
    private var expanding: Task<Void, Never>?

    init() {
        view.onChoose = { [weak self] in self?.choose($0) }
        finder.onFound = { [weak self] in self?.show() }
    }

    /// Asks for the list before it is needed.
    func prepare() { refresh() }

    /// The text or its cursor changed; no cursor when nothing is being typed.
    func sync(_ text: String, cursor: Int?) {
        let found = source == nil ? nil : cursor.flatMap { CompletionTrigger.at($0, in: text) }
        guard found != trigger || text != self.text else { return }
        let opens = trigger == nil && found != nil
        if found?.kind != .mention || found?.range.location != trigger?.range.location { finder.forget() }
        self.text = text
        trigger = found
        if found?.range.location != dismissed { dismissed = nil }
        stopExpanding()
        if found != nil, dismissed == nil, opens || list == nil || found?.kind == .mention { refresh() }
        show()
    }

    /// Puts the list over `field`, no higher than `top`. Without room for a
    /// row it closes, so no key chooses from a list nobody can see.
    func place(over field: CGRect, top: CGFloat) {
        view.place(over: field, top: top)
        let fits = CompletionList.fits(over: field, top: top)
        guard fits != hasRoom else { return }
        hasRoom = fits
        show()
    }

    /// Sends the list away until another word is started.
    func dismiss() {
        dismissed = trigger?.range.location
        stopExpanding()
        show()
    }

    func press(_ key: Key) {
        guard isOpen else { return }
        switch key {
        case .up: view.move(-1)
        case .down: view.move(1)
        case .choose: if let item = view.selectedItem { choose(item) }
        case .dismiss: dismiss()
        }
    }

    // MARK: - Contents

    /// The Mac reads its folders again every few seconds; so does this, while
    /// what it had stays on screen.
    private func refresh() {
        if let trigger, trigger.kind == .mention { return finder.want(trigger.query) }
        guard let source, loading == nil, list == nil || Date.now.timeIntervalSince(loadedAt) > 3 else { return }
        loading = Task { [weak self] in
            // Without an answer there is nothing to offer; the next letter asks again.
            let found = try? await source.load()
            guard let self, !Task.isCancelled else { return }
            loading = nil
            guard let found else { return }
            loadedAt = .now
            guard found != list else { return }
            list = found
            show()
        }
    }

    private func show() {
        var items: [CompletionItem] = []
        if hasRoom, let trigger, dismissed == nil {
            items = trigger.kind == .mention ? finder.items(trigger.query) : list.map { CompletionItem.matching(trigger, in: $0) } ?? []
        }
        let wasOpen = isOpen
        isOpen = !items.isEmpty
        // On the way out it keeps its rows while it fades.
        if isOpen { view.set(items, for: trigger, busy: isExpanding) }
        if isOpen || wasOpen { onLayout() }
        if isOpen != wasOpen { view.appear(isOpen) }
    }

    // MARK: - Choosing

    private func choose(_ item: CompletionItem) {
        guard let trigger, !isExpanding else { return }
        Haptics.play(.light)
        switch item.kind {
        case .command, .mention:
            apply(trigger.completing(item.name, in: text))
        case .skill:
            guard let source else { return }
            expanding = Task { [weak self] in
                let result: Result<DiriClient.ExpandedSkill, Error>
                do { result = .success(try await source.expand(item.name)) } catch { result = .failure(error) }
                // Anything typed meanwhile cancels this, so `trigger` still holds.
                guard let self, !Task.isCancelled else { return }
                stopExpanding()
                switch result {
                case let .success(skill) where skill.body.isEmpty: dismiss()
                case let .success(skill): apply(trigger.expanding(skill.body))
                case let .failure(error): onError(error)
                }
            }
            view.busy = true
            onExpanding()
        }
    }

    private func apply(_ edit: CompletionTrigger.Edit) {
        onEdit(edit)
        // Instructions can end in a word that looks like another one.
        dismiss()
    }

    private func stopExpanding() {
        guard let expanding else { return }
        expanding.cancel()
        self.expanding = nil
        view.busy = false
        onExpanding()
    }
}

/// The list itself, sitting on top of the message field.
@MainActor
final class CompletionList: UIView, UITableViewDataSource, UITableViewDelegate {
    var onChoose: (CompletionItem) -> Void = { _ in }
    /// The chosen row waits for its instructions.
    var busy = false { didSet { if busy != oldValue { paint() } } }

    private(set) var items: [CompletionItem] = []
    private var selected = 0
    private var trigger: CompletionTrigger?
    private let box = BorderedView(), table = UITableView(frame: .zero, style: .plain)

    private static var inset: CGFloat { Odin.pt(5) }
    private static var row: CGFloat { max(44, Odin.pt(40)) }

    init() {
        super.init(frame: .zero)
        alpha = 0
        isHidden = true
        accessibilityIdentifier = "completions"
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.14
        layer.shadowRadius = 16
        layer.shadowOffset = CGSize(width: 0, height: 4)
        box.backgroundColor = Odin.Ink.surface3
        box.border = Odin.Ink.borderStrong
        box.clipsToBounds = true
        addSubview(box)
        table.backgroundColor = .clear
        table.separatorStyle = .none
        table.dataSource = self
        table.delegate = self
        table.scrollsToTop = false
        table.alwaysBounceVertical = false
        table.contentInsetAdjustmentBehavior = .never
        table.register(CompletionCell.self, forCellReuseIdentifier: "item")
        box.addSubview(table)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    var selectedItem: CompletionItem? { items.indices.contains(selected) ? items[selected] : nil }

    func set(_ items: [CompletionItem], for trigger: CompletionTrigger?, busy: Bool) {
        let sameWord = trigger == self.trigger, kept = selectedItem
        self.trigger = trigger
        self.busy = busy
        guard items != self.items || !sameWord else { return }
        self.items = items
        // A list that arrives late leaves the choice where it was.
        selected = sameWord ? items.firstIndex { $0.name == kept?.name } ?? 0 : 0
        table.rowHeight = Self.row
        table.reloadData()
        if !sameWord { table.contentOffset = CGPoint(x: 0, y: -table.contentInset.top) }
    }

    func move(_ step: Int) {
        guard !busy, !items.isEmpty else { return }
        selected = (selected + step + items.count) % items.count
        paint()
        table.scrollToRow(at: IndexPath(row: selected, section: 0), at: .none, animated: false)
    }

    private func paint() {
        for case let cell as CompletionCell in table.visibleCells {
            guard let path = table.indexPath(for: cell) else { continue }
            cell.mark(selected: path.row == selected, busy: busy && path.row == selected)
        }
    }

    private static func floor(_ field: CGRect) -> CGFloat { field.minY - Odin.pt(6) }

    static func fits(over field: CGRect, top: CGFloat) -> Bool { floor(field) - top >= row + inset * 2 }

    /// Over `field`, no higher than `top`. Half a row shows there are more.
    func place(over field: CGRect, top: CGFloat) {
        let rows = items.count > 4 ? 4.5 : CGFloat(items.count)
        let floor = Self.floor(field)
        let height = max(0, min(rows * Self.row + Self.inset * 2, floor - top))
        frame = CGRect(x: field.minX, y: floor - height, width: field.width, height: height)
        layoutIfNeeded()
    }

    /// It comes and goes with single letters, so it only fades, and briefly.
    func appear(_ on: Bool) {
        if on {
            isHidden = false
            if UIAccessibility.isVoiceOverRunning {
                UIAccessibility.post(notification: .announcement, argument: items.count == 1 ? "1 suggestion" : "\(items.count) suggestions")
            }
        }
        UIView.animate(withDuration: 0.12, delay: 0, options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]) {
            self.alpha = on ? 1 : 0
        } completion: { [weak self] done in
            if done, !on, self?.alpha == 0 { self?.isHidden = true }
        }
        isUserInteractionEnabled = on
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let radius = Odin.pt(14)
        box.frame = bounds
        box.layer.cornerRadius = radius
        table.frame = box.bounds
        let inset = UIEdgeInsets(top: Self.inset, left: 0, bottom: Self.inset, right: 0)
        if table.contentInset != inset {
            table.contentInset = inset
            table.contentOffset.y = -inset.top
        }
        table.verticalScrollIndicatorInsets = UIEdgeInsets(top: radius / 2, left: 0, bottom: radius / 2, right: 0)
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: radius).cgPath
    }

    // MARK: - Rows

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { items.count }

    func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "item", for: path)
        if let cell = cell as? CompletionCell {
            cell.set(items[path.row], inset: Self.inset)
            cell.mark(selected: path.row == selected, busy: busy && path.row == selected)
        }
        return cell
    }

    func tableView(_ tableView: UITableView, didHighlightRowAt path: IndexPath) {
        guard !busy else { return }
        selected = path.row
        paint()
    }

    func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        guard !busy, items.indices.contains(path.row) else { return }
        selected = path.row
        paint()
        onChoose(items[path.row])
    }
}

private final class CompletionCell: UITableViewCell {
    private let fill = UIView(), icon = UIImageView(), name = UILabel(), detail = UILabel(), spinner = LoaderView()
    private var inset: CGFloat = 0

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
        fill.backgroundColor = Odin.Ink.active
        fill.layer.cornerCurve = .continuous
        detail.textColor = Odin.Ink.muted
        icon.contentMode = .center
        for view in [fill, icon, name, detail, spinner] as [UIView] { contentView.addSubview(view) }
        isAccessibilityElement = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func set(_ item: CompletionItem, inset: CGFloat) {
        self.inset = inset
        let words = NSMutableAttributedString(string: item.title, attributes: [.font: Odin.font(13.5, .medium), .foregroundColor: Odin.Ink.text])
        if let hint = item.hint {
            words.append(NSAttributedString(string: "  " + hint, attributes: [.font: Odin.font(Odin.caption), .foregroundColor: Odin.Ink.muted]))
        }
        name.attributedText = words
        name.lineBreakMode = item.kind == .mention ? .byTruncatingMiddle : .byTruncatingTail
        detail.font = Odin.font(12)
        detail.text = item.detail
        // The end of a long path says where the file is.
        detail.lineBreakMode = item.icon == .file || item.icon == .folder ? .byTruncatingHead : .byTruncatingTail
        switch item.icon {
        case .file?: (icon.image, icon.tintColor) = (OdinIcon.file.image(14), Odin.Ink.secondary)
        case .folder?: (icon.image, icon.tintColor) = (OdinIcon.folder.image(14), Odin.Ink.secondary)
        case let .agent(provider)?:
            let logo = OdinLogo(kind: provider) ?? OdinLogo(kind: item.name.lowercased())
            (icon.image, icon.tintColor) = (logo?.image(14) ?? OdinIcon.chat.image(14), logo?.tint ?? Odin.Ink.secondary)
        case nil: icon.image = nil
        }
        accessibilityIdentifier = "completion-\(item.name)"
        accessibilityLabel = [item.title, item.hint, item.detail].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: ", ")
        setNeedsLayout()
    }

    func mark(selected: Bool, busy: Bool) {
        fill.isHidden = !selected
        spinner.isHidden = !busy
        accessibilityTraits = selected ? [.button, .selected] : .button
        accessibilityValue = busy ? "Loading" : nil
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        fill.frame = contentView.bounds.insetBy(dx: inset, dy: 0)
        fill.layer.cornerRadius = Odin.pt(14) - inset
        let edge = inset + Odin.pt(9)
        icon.frame = CGRect(x: edge, y: 0, width: Odin.pt(16), height: bounds.height)
        let left = icon.image == nil ? edge : icon.frame.maxX + Odin.pt(9)
        spinner.bounds.size = spinner.intrinsicContentSize
        spinner.center = CGPoint(x: bounds.width - edge - spinner.bounds.width / 2, y: bounds.midY)
        let width = bounds.width - left - edge - (spinner.isHidden ? 0 : spinner.bounds.width + Odin.pt(8))
        let first = ceil(name.intrinsicContentSize.height), second = detail.text?.isEmpty == false ? ceil(detail.font.lineHeight) : 0
        let gap = second > 0 ? Odin.pt(1) : 0
        let y = (bounds.height - first - gap - second) / 2
        name.frame = CGRect(x: left, y: y, width: width, height: first)
        detail.frame = CGRect(x: left, y: y + first + gap, width: width, height: second)
    }
}
