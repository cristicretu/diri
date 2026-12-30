import SwiftUI
import UIKit

/// New, as in Odin a page rather than a pop-up: pick the project, say what
/// you want, or open a terminal or a note instead.
@MainActor
final class NewController: UIViewController {
    var onStarted: (SessionRecord) -> Void = { _ in }

    private let model: AppModel
    private let follower = Follower()
    private let project = MenuButton(), worktreeButton = MenuButton(), heading = UILabel(Odin.font(21, .medium), Odin.Ink.text)
    private let composer = ComposerView(kind: .new)
    private let terminal = NewController.side(.terminal, "Terminal"), note = NewController.side(.file, "Notes")
    private var folder: String?
    private var hosts: [DiriClient.Host] = []
    private var selectedHost: DiriClient.Host?
    private var remoteAgents: [DiriClient.AgentReadiness.Item]?
    private var useWorktree = false
    private var worktreeBranch: String?
    private var worktreeBase: String?
    private var models: [DiriClient.Model] = []
    private var chosen: DiriClient.Model?
    private var chosenEffort: String?
    private var permission = Permission.full
    private var features: Set<String> = []
    private var keyboard: CGFloat = 0
    /// One id per message, so trying again can't start two chats.
    private var startID = UUID().uuidString

    private enum Keys {
        static let folder = "newTask.folder", model = "newTask.model", effort = "newTask.effort", permission = "newTask.permission", draft = "newTask.draft"
    }

    enum Permission: String, CaseIterable {
        case full, auto, ask, plan
        var title: String {
            switch self {
            case .full: "Full access"
            case .auto: "Auto"
            case .ask: "Ask first"
            case .plan: "Plan"
            }
        }
        var detail: String {
            switch self {
            case .full: "Runs everything without asking"
            case .auto: "Asks only before risky actions"
            case .ask: "Asks before edits and commands"
            case .plan: "Reads and plans, changes nothing"
            }
        }
    }

    init(model: AppModel, project id: String?, folder path: String? = nil) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
        folder = path ?? id.flatMap { model.projects[$0]?.root }
        if let path { UserDefaults.standard.set(path, forKey: Keys.folder) }
        permission = UserDefaults.standard.string(forKey: Keys.permission).flatMap(Permission.init) ?? .full
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private static func side(_ icon: OdinIcon, _ title: String) -> MenuButton {
        let button = MenuButton()
        button.showsMenuAsPrimaryAction = false
        button.set(title, image: icon.image(14), tint: Odin.Ink.secondary, chevron: false)
        button.layer.borderWidth = 1
        return button
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        composer.modelButton.opens { [weak self] in self?.modelMenu() ?? UIMenu() }
        composer.permissionButton.opens { [weak self] in self?.permissionMenu() ?? UIMenu() }
        project.opens { [weak self] in self?.projectMenu() ?? UIMenu() }
        worktreeButton.opens { [weak self] in self?.worktreeMenu() ?? UIMenu() }
        view.backgroundColor = Odin.Ink.surface1
        heading.text = "What can I help with?"
        heading.textAlignment = .center
        heading.accessibilityTraits = .header
        project.accessibilityIdentifier = "new-project"
        project.layer.borderWidth = 1
        worktreeButton.accessibilityIdentifier = "new-worktree"
        worktreeButton.layer.borderWidth = 1
        terminal.accessibilityIdentifier = "new-terminal"
        note.accessibilityIdentifier = "new-note"
        terminal.showsMenuAsPrimaryAction = true
        terminal.opens { [weak self] in self?.terminalMenu() ?? UIMenu() }
        note.onTap = { [weak self] in self?.startNote() }
        composer.placeholder = "Ask anything..."
        composer.text = UserDefaults.standard.string(forKey: Keys.draft) ?? ""
        composer.onEdit = { UserDefaults.standard.set($0, forKey: Keys.draft) }
        composer.onResize = { [weak self] in
            self?.view.setNeedsLayout()
            Odin.animate(0.2) { self?.view.layoutIfNeeded() }
        }
        composer.onSend = { [weak self] _ in self?.start() }
        composer.presenter = self
        composer.upload = { [model] in try await model.upload($0, for: nil) }
        composer.uploadShared = { [model] in try await model.upload($0, for: nil) }
        for part in [project, worktreeButton, heading, composer, terminal, note, composer.picker.view] as [UIView] { view.addSubview(part) }
        composer.picker.onLayout = { [weak self] in self?.placePicker() }
        let away = UITapGestureRecognizer(target: self, action: #selector(endTyping))
        away.cancelsTouchesInView = false
        away.delegate = self
        view.addGestureRecognizer(away)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardMoved), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        follower.follow { [weak self] in self?.sync() }
        paintBorders()
    }

    @objc private func endTyping() { view.endEditing(true) }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        paintBorders()
    }

    private func paintBorders() {
        for button in [project, terminal, note] { button.layer.borderColor = Odin.Ink.border.resolvedColor(with: traitCollection).cgColor }
        worktreeButton.layer.borderColor = (useWorktree ? Odin.Ink.borderStrong : Odin.Ink.border).resolvedColor(with: traitCollection).cgColor
    }

    // MARK: - Choices

    private var loadedFrom: String?

    /// What was shared here and left as a draft, or came back.
    private func takeShared() {
        let inbox = ShareInbox.shared
        for words in inbox.words() {
            if !words.text.isEmpty {
                let text = composer.text.isEmpty ? words.text : composer.text + "\n" + words.text
                UserDefaults.standard.set(text, forKey: Keys.draft)
                composer.text = text
            }
            if let path = words.folder, words.gateway == model.liveGatewayID, selectedHost == nil { folder = path }
            inbox.took(words)
            if let problem = words.problem { say(VoiceProblem(errorDescription: problem)) }
        }
    }

    private func sync() {
        takeShared()
        let folders = model.recentDirectories
        if folder == nil {
            let last = UserDefaults.standard.string(forKey: Keys.folder)
            folder = last.flatMap { saved in folders.contains(saved) ? saved : nil } ?? folders.first ?? model.liveProjects.first?.root
        }
        _ = model.agents
        showChoices()
        guard let live = model.liveGatewayID, loadedFrom != live else { return }
        loadedFrom = live
        Task { @MainActor [weak self] in
            guard let self else { return }
            features = await model.features()
            models = features.contains("models")
                ? ((try? await model.models())?.models ?? []).filter { $0.available != false }
                : []
            hosts = (try? await model.hosts()) ?? []
            let saved = UserDefaults.standard.string(forKey: Keys.model)
            chosen = models.first { $0.id == saved } ?? models.first
            reconcileEffort()
            showChoices()
        }
    }

    private func reconcileEffort() {
        guard let chosen, let efforts = chosen.efforts, efforts.count > 1 else {
            chosenEffort = nil
            return
        }
        if let current = chosenEffort, efforts.contains(current) { return }
        if let saved = UserDefaults.standard.string(forKey: Keys.effort), efforts.contains(saved) {
            chosenEffort = saved
        } else {
            chosenEffort = chosen.effort ?? chosen.defaultEffort ?? efforts.first
        }
    }

    private func showChoices() {
        // A Mac without a model list still starts its agents by name.
        if models.isEmpty {
            models = model.agents.filter { $0.kind.id != AgentKind.shell.id && OdinLogo(kind: $0.kind.id) != nil }
                .map { .init(id: "", label: $0.kind.displayName.capitalized, provider: $0.kind.id) }
            if chosen == nil { chosen = models.first }
        }
        if let chosen {
            let logo = OdinLogo(kind: chosen.provider)
            let showEffort = chosenEffort.flatMap { level in
                let isDefault = level == (chosen.defaultEffort ?? "medium") && (chosen.efforts?.count ?? 0) > 1
                return (level != "default" && !isDefault) ? DiriClient.Model.effortLabel(level) : nil
            }
            let title = showEffort.map { "\(chosen.label) · \($0)" } ?? chosen.label
            composer.modelButton.set(title, image: logo?.image(14), tint: logo?.tint ?? Odin.Ink.muted)
        }
        composer.modelButton.isHidden = chosen == nil
        composer.modelButton.accessibilityIdentifier = "new-model"
        // Only Odin takes a permission with a new chat.
        composer.permissionButton.isHidden = !features.contains("models")
        composer.permissionButton.set(permission.title)
        composer.permissionButton.accessibilityIdentifier = "new-permission"
        composer.canAttach = features.contains("upload")
        if composer.canAttach { composer.addShared(ShareInbox.shared.files(.new)) }
        composer.picker.source = completions
        if let host = selectedHost {
            let folderTail = folder.map { $0 == "~" ? "~" : ($0 as NSString).lastPathComponent } ?? "~"
            project.set("\(host.name) · \(folderTail)", image: OdinIcon.globe.image(13), tint: Odin.Ink.secondary)
        } else {
            let name = folder.map { ($0 as NSString).lastPathComponent }
            if let name, let folder, case let look = look(folder), !look.isLetter {
                project.set(name, image: TileView.image(name, look, side: Odin.pt(15), traits: traitCollection), tint: Odin.Ink.secondary)
            } else {
                project.set(name ?? "Choose a folder", image: OdinIcon.folder.image(13))
            }
        }
        worktreeButton.isHidden = selectedHost != nil || folder == nil
        let wtTitle = if useWorktree {
            worktreeBranch ?? "New worktree"
        } else {
            "Worktree"
        }
        worktreeButton.set(wtTitle, image: OdinIcon.branch.image(13), tint: useWorktree ? Odin.Ink.text : Odin.Ink.muted, chevron: true)
        worktreeButton.fill = useWorktree ? Odin.Ink.hover : .clear
        paintBorders()
        composer.setNeedsLayout()
        view.setNeedsLayout()
    }

    /// What the chosen agent can run in the chosen folder. A chat that starts
    /// on another machine has none here, as on the Mac.
    private var completions: CompletionSource? {
        guard features.contains("skills"), selectedHost == nil, let chosen else { return nil }
        let folder = folder, canMention = features.contains("mentions")
        return CompletionSource(key: [chosen.id, chosen.provider, folder ?? "", canMention ? "@" : ""].joined(separator: "\n")) { [model] in
            try await model.skills(in: folder, modelID: chosen.id, agent: chosen.provider)
        } expand: { [model] in
            try await model.expandSkill($0, in: folder)
        } mentions: { [model] in
            guard let folder, canMention else { return .init(items: []) }
            return try await model.mentions($0, in: folder)
        }
    }

    private func placePicker() {
        composer.picker.place(over: composer.frame, top: view.safeAreaInsets.top + Odin.pt(8))
    }

    private func permissionMenu() -> UIMenu {
        UIMenu(children: Permission.allCases.map { choice in
            UIAction(title: choice.title, subtitle: choice.detail, state: choice == permission ? .on : .off) { [weak self] _ in
                self?.permission = choice
                UserDefaults.standard.set(choice.rawValue, forKey: Keys.permission)
                self?.showChoices()
            }
        })
    }

    private func modelMenu() -> UIMenu {
        var children: [UIMenuElement] = []
        if let chosen, let efforts = chosen.efforts, efforts.count > 1 {
            children.append(UIMenu(title: "Reasoning effort", options: .displayInline, children: efforts.map { level in
                UIAction(title: DiriClient.Model.effortLabel(level), state: level == chosenEffort ? .on : .off) { [weak self] _ in
                    self?.chosenEffort = level
                    UserDefaults.standard.set(level, forKey: Keys.effort)
                    self?.showChoices()
                }
            }))
        }
        var order: [String] = []
        for item in models where !order.contains(item.provider) { order.append(item.provider) }
        children.append(contentsOf: order.map { provider in
            UIMenu(options: .displayInline, children: models.filter { $0.provider == provider }.map { item in
                let logo = OdinLogo(kind: provider)
                let image = logo.map { $0.image(15).withTintColor($0.tint, renderingMode: .alwaysOriginal) }
                return UIAction(title: item.label, image: image, state: item == chosen ? .on : .off) { [weak self] _ in
                    self?.chosen = item
                    UserDefaults.standard.set(item.id, forKey: Keys.model)
                    self?.reconcileEffort()
                    self?.showChoices()
                }
            })
        })
        return UIMenu(children: children)
    }

    private func worktreeMenu() -> UIMenu {
        UIMenu(children: [
            UIAction(title: "Current folder", subtitle: "Work directly in this directory", state: !useWorktree ? .on : .off) { [weak self] _ in
                self?.useWorktree = false
                self?.worktreeBranch = nil
                self?.worktreeBase = nil
                self?.showChoices()
            },
            UIAction(title: "New worktree", subtitle: "Start on an isolated git branch", state: useWorktree && worktreeBranch == nil ? .on : .off) { [weak self] _ in
                self?.useWorktree = true
                self?.worktreeBranch = nil
                self?.worktreeBase = nil
                self?.showChoices()
            },
            UIAction(title: "Custom branch…", subtitle: worktreeBranch, state: useWorktree && worktreeBranch != nil ? .on : .off) { [weak self] _ in
                self?.promptWorktreeBranch()
            },
        ])
    }

    private func promptWorktreeBranch() {
        let alert = UIAlertController(title: "New worktree", message: "Leave blank to generate a branch name from the base branch.", preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = "Branch name (optional)"
            field.text = self.worktreeBranch
            field.autocorrectionType = .no
            field.autocapitalizationType = .none
        }
        alert.addTextField { field in
            field.placeholder = "Base branch (default: main)"
            field.text = self.worktreeBase
            field.autocorrectionType = .no
            field.autocapitalizationType = .none
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Use worktree", style: .default) { [weak self] _ in
            guard let self else { return }
            let branch = alert.textFields?[0].text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let base = alert.textFields?[1].text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            useWorktree = true
            worktreeBranch = branch.isEmpty ? nil : branch
            worktreeBase = base.isEmpty ? nil : base
            showChoices()
        })
        present(alert, animated: true)
    }

    /// A plain terminal, or an agent in its own terminal app. Words already
    /// typed go to the agent as its first message.
    private func terminalMenu() -> UIMenu {
        let available = selectedHost != nil ? (remoteAgents ?? model.agents) : model.agents
        let agents = available.filter { $0.kind.id != AgentKind.shell.id }.map { agent in
            UIAction(title: agent.kind.terminalName, image: OdinLogo(kind: agent.kind.id)?.image(15)) { [weak self] _ in
                guard let self else { return }
                let words = composer.text.trimmingCharacters(in: .whitespacesAndNewlines)
                start(kind: agent.kind.id, prompt: words.isEmpty ? nil : words)
            }
        }
        return UIMenu(children: [
            UIAction(title: "Terminal", image: OdinIcon.terminal.image(15)) { [weak self] _ in self?.start(kind: AgentKind.shell.id) },
            UIMenu(options: .displayInline, children: agents),
        ])
    }

    private func projectMenu() -> UIMenu {
        var items: [UIMenuElement] = []
        if selectedHost == nil {
            var seen: Set<String> = []
            let folders = (model.recentDirectories + model.liveProjects.compactMap(\.root)).filter { seen.insert($0).inserted }
            items.append(contentsOf: folders.prefix(12).map { path in
                let name = (path as NSString).lastPathComponent
                return UIAction(title: name, image: TileView.image(name, look(path), traits: traitCollection), state: path == folder ? .on : .off) { [weak self] _ in self?.use(path) }
            })
        }
        var folderActions: [UIAction] = []
        if selectedHost == nil, features.contains("folders") {
            folderActions.append(UIAction(title: "Search folders…", image: OdinIcon.search.image(15)) { [weak self] _ in self?.searchFolders() })
        }
        folderActions.append(UIAction(title: "Open folder…", image: OdinIcon.folder.image(15)) { [weak self] _ in self?.browse() })
        if selectedHost == nil, features.contains("newProject") {
            folderActions.append(UIAction(title: "New project…", image: OdinIcon.plus.image(15)) { [weak self] _ in self?.makeProject() })
        }
        items.append(UIMenu(options: .displayInline, children: folderActions))
        if !hosts.isEmpty {
            let localTitle = model.host.isEmpty ? "This Mac" : model.host
            var computerActions: [UIAction] = [
                UIAction(title: localTitle, image: OdinIcon.folder.image(15), state: selectedHost == nil ? .on : .off) { [weak self] _ in
                    self?.useHost(nil)
                },
            ]
            computerActions.append(contentsOf: hosts.map { host in
                UIAction(title: host.name, image: OdinIcon.globe.image(15), state: selectedHost?.id == host.id ? .on : .off) { [weak self] _ in
                    self?.useHost(host)
                }
            })
            items.append(UIMenu(title: "Computer", options: .displayInline, children: computerActions))
        }
        return UIMenu(children: items)
    }

    private func useHost(_ host: DiriClient.Host?) {
        guard selectedHost?.id != host?.id else { return }
        selectedHost = host
        remoteAgents = nil
        if let host {
            useWorktree = false
            worktreeBranch = nil
            worktreeBase = nil
            folder = host.defaultCwd ?? "~"
            Task { @MainActor [weak self, model] in
                let loaded = try? await model.agents(host: host.name)
                guard let self, self.selectedHost?.id == host.id else { return }
                self.remoteAgents = loaded
            }
        } else {
            let last = UserDefaults.standard.string(forKey: Keys.folder)
            folder = last ?? model.recentDirectories.first ?? model.liveProjects.first?.root
        }
        showChoices()
    }

    private func look(_ path: String) -> ProjectLook {
        model.liveProjects.first { $0.root == path }.map { model.look(of: $0.id) } ?? .letter
    }

    private func use(_ path: String) {
        folder = path
        if selectedHost == nil { UserDefaults.standard.set(path, forKey: Keys.folder) }
        showChoices()
    }

    private func searchFolders() {
        let search = SearchController(model: model, mode: .folders)
        search.onOpenFolder = { [weak self] opened in
            self?.dismiss(animated: true)
            self?.use(opened.path)
        }
        search.modalPresentationStyle = .overFullScreen
        search.modalTransitionStyle = .crossDissolve
        present(search, animated: true)
    }

    private func browse() {
        let picker = FolderPicker(host: selectedHost?.name, initialPath: folder ?? selectedHost?.defaultCwd ?? "~") { [weak self] in self?.use($0) }
        present(SheetHost(rootView: picker.environment(model)), animated: true)
    }

    private func makeProject() {
        let page = NewProjectView { [weak self] path in
            // A folder without a commit can't have a worktree.
            self?.useWorktree = false
            self?.use(path)
        }
        present(SheetHost(rootView: page.environment(model)), animated: true)
    }

    // MARK: - Starting

    private func start() {
        guard let chosen else { return }
        let kind = chosen.chatKind
        var options = DiriClient.StartOptions()
        if features.contains("models") {
            options.surface = "chat"
            options.model = chosen.id
            options.effort = chosenEffort
            options.permission = permission.rawValue
            options.id = startID
            options.attachments = composer.attachments
        }
        start(kind: kind, prompt: composer.text, options: options)
    }

    private func start(kind: String, prompt: String? = nil, options: DiriClient.StartOptions? = nil) {
        guard let folder, !composer.busy else { return }
        view.endEditing(true)
        let host = selectedHost?.name
        let wt = host == nil && useWorktree
        let branch = wt ? worktreeBranch : nil
        let base = wt ? worktreeBase : nil
        begin {
            try await self.model.spawn(kind: kind, cwd: folder, prompt: prompt, host: host,
                                       worktree: wt, branch: branch, base: base,
                                       start: options ?? .init(surface: self.features.contains("models") ? "terminal" : nil))
        } done: {
            _ = self.composer.takeAttachments()
            if prompt != nil { UserDefaults.standard.removeObject(forKey: Keys.draft) }
        }
    }

    private func startNote() {
        guard !composer.busy else { return }
        // Without the Mac, the folder used last.
        let folder = folder ?? UserDefaults.standard.string(forKey: Keys.folder)
        begin { try await self.model.newNote(folder: folder) } done: {}
    }

    private func begin(_ work: @escaping @MainActor () async throws -> SessionRecord, done: @escaping () -> Void) {
        Haptics.play(.send)
        composer.busy = true
        Task {
            defer { composer.busy = false }
            do {
                let record = try await work()
                startID = UUID().uuidString
                done()
                onStarted(record)
            } catch {
                say(error)
            }
        }
    }

    // MARK: - Layout

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let safe = view.safeAreaInsets, across = view.bounds.width - safe.left - safe.right, middle = safe.left + across / 2
        let margin = Odin.pt(15), width = max(0, min(Odin.pt(600), across - margin * 2)), left = middle - width / 2
        let chip = Odin.pt(28), field = composer.height(width), side = Odin.pt(32)
        let headHeight = ceil(heading.font.lineHeight)
        let total = chip + Odin.pt(14) + headHeight + Odin.pt(22) + field + Odin.pt(14) + side
        let room = view.bounds.height - max(keyboard, view.safeAreaInsets.bottom)
        var y = max(Odin.pt(10), (room - total) * (keyboard > 0 ? 0.5 : 0.42))
        let chipGap = Odin.pt(6)
        if worktreeButton.isHidden {
            let chipWidth = min(project.fit, width)
            project.frame = CGRect(x: middle - chipWidth / 2, y: y, width: chipWidth, height: chip)
        } else {
            let wtWidth = min(worktreeButton.fit, width * 0.45)
            let projWidth = min(project.fit, width - wtWidth - chipGap)
            let rowWidth = projWidth + chipGap + wtWidth
            let startX = middle - rowWidth / 2
            project.frame = CGRect(x: startX, y: y, width: projWidth, height: chip)
            worktreeButton.frame = CGRect(x: project.frame.maxX + chipGap, y: y, width: wtWidth, height: chip)
        }
        y += chip + Odin.pt(14)
        heading.frame = CGRect(x: left, y: y, width: width, height: headHeight)
        y += headHeight + Odin.pt(22)
        composer.frame = CGRect(x: left, y: y, width: width, height: field)
        placePicker()
        y += field + Odin.pt(14)
        let gap = Odin.pt(8), widths = [terminal.fit + Odin.pt(6), note.fit + Odin.pt(6)]
        var x = middle - widths.reduce(gap, +) / 2
        for (button, width) in zip([terminal, note], widths) {
            button.frame = CGRect(x: x, y: y, width: width, height: side)
            x += width + gap
        }
    }

    @objc private func keyboardMoved(_ note: Notification) {
        guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect, view.window != nil else { return }
        let covered = max(0, view.bounds.maxY - view.convert(frame, from: nil).minY)
        keyboard = covered > view.safeAreaInsets.bottom ? covered : 0
        view.setNeedsLayout()
        Odin.animate { self.view.layoutIfNeeded() }
    }
}

extension NewController: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        touch.view.map { !$0.isDescendant(of: composer) && !$0.isDescendant(of: composer.picker.view) } ?? true
    }
}

private extension AgentKind {
    /// The name Odin's own menu uses.
    var terminalName: String {
        switch id {
        case "claude-code": "Claude Code"
        case "codex": "Codex"
        case "gemini": "Gemini"
        case "pi": "Pi"
        case "opencode": "OpenCode"
        case "cursor": "Cursor"
        case "amp": "Amp"
        default: displayName
        }
    }
}
