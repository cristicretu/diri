import PhotosUI
import UIKit

/// Odin's message field, in the Mac's shape (`composer_split.odin`): a box for
/// writing with one button in it, and under the box a quiet row with the model
/// and permission on the left, voice, pictures and the microphone on the right.
@MainActor
final class ComposerView: UIView, UITextViewDelegate, UIGestureRecognizerDelegate, PHPickerViewControllerDelegate, Sized {
    enum Kind { case chat, new }

    struct Picture {
        let id = UUID()
        /// Nil until the Mac has it. Nothing is sent before then.
        var upload: String?
        /// The file the share sheet left it in, kept until it is sent.
        var shared: URL?
    }

    var onEdit: (String) -> Void = { _ in }
    /// How the words should be sent: queue behind the current turn or steer into it.
    var onSend: (SendMode) -> Void = { _ in }
    var onStop: () -> Void = {}
    var onResize: () -> Void = {}
    /// Voice mode's control and its state line, on a Mac with chats.
    var onVoice: () -> Void = {}
    var onVoiceTap: () -> Void = {}
    var canVoice = false { didSet { refresh() } }
    var upload: (Data) async throws -> String = { _ in "" }
    var uploadShared: (ShareInbox.SharedFile) async throws -> String = { _ in "" }
    weak var presenter: UIViewController?

    var working = false { didSet { refresh() } }
    var canStop = false { didSet { refresh() } }
    var canSteer = false { didSet { refresh() } }
    var canAttach = false { didSet { field.takesPictures = canAttach; refresh() } }
    /// A chat's model can be changed only on a Mac that offers it.
    var canPickModel = false { didSet { setModel(lastSession) } }
    var busy = false { didSet { refresh() } }
    /// A quote alone is nothing to send.
    var needsWords = false { didSet { refresh() } }
    var placeholder = "" { didSet { hint.text = placeholder; field.accessibilityLabel = placeholder } }
    var text: String {
        get { field.text }
        set {
            guard field.text != newValue else { return }
            field.text = newValue
            dictating.edited(newValue)
            refresh()
            grow()
            // Words put here for someone are not being typed.
            complete()
            picker.dismiss()
        }
    }
    /// The agent's commands and the skills, offered while one is typed. The
    /// page adds its list to its own view, over everything, and places it.
    let picker = CompletionPicker()

    var onQuotes: ([ChatQuote]) -> Void = { _ in }
    /// Shown above the text, the newest in view.
    var quotes: [ChatQuote] = [] {
        didSet {
            guard quotes != oldValue else { return }
            showQuotes()
        }
    }
    var onComments: ([DiffComment]) -> Void = { _ in }
    /// One was tapped, to read or change it.
    var onComment: (DiffComment) -> Void = { _ in }
    /// Comments on the changes that go with the message, under its quotes.
    var comments: [DiffComment] = [] {
        didSet {
            guard comments != oldValue else { return }
            showQuotes()
        }
    }

    let modelButton = ModelButton(), permissionButton = PermissionButton()
    private let kind: Kind
    private let box = BorderedView(), field = ComposerField(), hint = UILabel(Odin.font(Odin.body), Odin.Ink.muted)
    private let plus = OdinButton(.plus, 15, label: "Add a picture"), mic = OdinButton(.microphone, 15, label: "Dictate")
    private let send = OdinButton(.arrowUp, 16, label: "Send"), stop = OdinButton(), square = UIView()
    private let voice = OdinButton(frame: .zero), voiceLine = UILabel(Odin.font(13), Odin.Ink.secondary)
    private var voiceOn = false
    private let dictating = Dictating()
    private lazy var pill = DictationPill(dictating)
    private var pictures: [Picture] = []
    private var thumbs: [UUID: ThumbView] = [:]
    /// Offered once: one that failed waits for the page to open again.
    private var sharedSeen: Set<URL> = []
    private let quoteScroll = UIScrollView()
    private var quoteBlocks: [UUID: QuoteBlock] = [:]
    /// Read from their Markdown once: the box is measured on every key.
    private var quotePreviews: [UUID: String] = [:]
    private var lastHeight: CGFloat = 0
    /// How tall the words are at one width, until they change.
    private var measured: (width: CGFloat, height: CGFloat)?

    init(kind: Kind) {
        self.kind = kind
        super.init(frame: .zero)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.08
        layer.shadowRadius = 14
        layer.shadowOffset = CGSize(width: 0, height: 4)
        box.backgroundColor = Odin.Ink.field
        box.border = Odin.Ink.borderStrong
        box.layer.cornerRadius = Odin.pt(Self.radius)
        addSubview(box)
        field.font = Odin.font(Odin.body)
        field.textColor = Odin.Ink.text
        field.tintColor = Odin.Ink.text
        field.backgroundColor = .clear
        field.textContainerInset = .zero
        field.textContainer.lineFragmentPadding = 0
        field.showsVerticalScrollIndicator = false
        // The grey words iOS guesses are marked text: they would look like a
        // word being composed, close the picker, and could be sent unaccepted.
        field.inlinePredictionType = .no
        field.delegate = self
        // Whoever changes the words: a key, a paste, dictation or this phone's own code.
        NotificationCenter.default.addObserver(self, selector: #selector(wordsChanged), name: NSTextStorage.didProcessEditingNotification, object: field.textStorage)
        field.onReturn = { [weak self] mode in
            self?.submit(mode)
        }
        field.isPicking = { [weak self] in self?.picker.isOpen == true }
        field.onPick = { [weak self] in self?.picker.press($0) }
        picker.onEdit = { [weak self] in self?.apply($0) }
        picker.onExpanding = { [weak self] in self?.refresh() }
        picker.onError = { [weak self] in self?.presenter?.say($0) }
        field.onPictures = { [weak self] in self?.attach($0) }
        field.accessibilityIdentifier = "composer-field"
        hint.isAccessibilityElement = false
        send.accessibilityIdentifier = "composer-send"
        mic.accessibilityIdentifier = "dictate"
        stop.accessibilityLabel = "Stop"
        stop.accessibilityIdentifier = "composer-stop"
        stop.fill = Odin.Ink.primary
        square.backgroundColor = Odin.Ink.onPrimary
        square.layer.cornerRadius = Odin.pt(2)
        square.isUserInteractionEnabled = false
        stop.addSubview(square)
        // While the agent works, Send waits its turn, as Return does on the Mac.
        // Held, it offers what ⌘Return does there.
        send.menu = UIMenu(children: [UIAction(title: "Steer now", subtitle: "Send while the agent works", image: OdinIcon.arrowUp.image(14)) { [weak self] _ in
            self?.submit(.steer)
        }])
        send.showsMenuAsPrimaryAction = false

        voice.setImage(Self.voiceIcon(15), for: .normal)
        voice.tintColor = Odin.Ink.secondary
        voice.accessibilityLabel = "Voice mode"
        voice.accessibilityIdentifier = "voice-mode"
        voice.accessibilityValue = "Off"
        voice.onTap = { [weak self] in
            self?.dictating.stop()
            self?.onVoice()
        }
        voiceLine.lineBreakMode = .byTruncatingHead
        voiceLine.accessibilityIdentifier = "voice-state"
        voiceLine.isUserInteractionEnabled = true
        voiceLine.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(voiceTapped)))
        voiceLine.alpha = 0
        quoteScroll.showsVerticalScrollIndicator = false
        quoteScroll.withoutEdgeEffects()
        for view in [quoteScroll, field, hint, send, stop] as [UIView] { box.addSubview(view) }
        for view in [plus, modelButton, permissionButton, mic, pill, voice, voiceLine] as [UIView] { addSubview(view) }
        for button in [plus, mic, voice] { button.reach = 5 }
        for button in [modelButton, permissionButton] as [OdinButton] { button.reach = 7 }

        plus.onTap = { [weak self] in self?.pick() }
        mic.onTap = { [weak self] in self.map { $0.dictating.start(from: $0.text) } }
        dictating.onText = { [weak self] in self?.heard($0) }
        dictating.onState = { [weak self] _ in self?.showDictation() }
        pill.alpha = 0
        stop.onTap = { [weak self] in self?.onStop() }
        send.onTap = { [weak self] in self?.submit(.queue) }
        let focusTap = UITapGestureRecognizer(target: self, action: #selector(focus))
        focusTap.cancelsTouchesInView = false
        focusTap.delegate = self
        addGestureRecognizer(focusTap)
        permissionButton.isHidden = kind == .chat
        modelButton.isUserInteractionEnabled = kind == .new
        refresh()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    @objc func focus() { field.becomeFirstResponder() }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var view = touch.view
        while let current = view, current !== self {
            if current is UIControl || (current as? QuoteBlock)?.look.place != nil { return false }
            view = current.superview
        }
        return true
    }

    @objc private func voiceTapped() { onVoiceTap() }

    /// Voice mode on or off, and the one line that says what it is doing.
    /// `reading` is what it is reading aloud, for VoiceOver and tests.
    func showVoice(on: Bool, line: String, reading: String?) {
        voiceLine.text = line
        voiceLine.accessibilityLabel = line
        voiceLine.accessibilityValue = reading
        voiceLine.accessibilityTraits = .button
        voice.accessibilityValue = on ? "On" : "Off"
        guard on != voiceOn else { return }
        voiceOn = on
        voice.fill = on ? Odin.Ink.primary : .clear
        voice.tintColor = on ? Odin.Ink.onPrimary : Odin.Ink.secondary
        refresh()
        complete()
        UIView.performWithoutAnimation { layoutIfNeeded() }
        let change = {
            self.voiceLine.alpha = on ? 1 : 0
            for view in [self.mic, self.modelButton, self.permissionButton] as [UIView] { view.alpha = on ? 0 : 1 }
        }
        if UIAccessibility.isReduceMotionEnabled { change() } else {
            UIView.animate(withDuration: 0.14, delay: 0, options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction], animations: change)
        }
    }

    /// Lucide's audio-lines, drawn like Odin's own icons.
    private static func voiceIcon(_ size: CGFloat) -> UIImage {
        let side = Odin.pt(size)
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { context in
            let pad = side * 0.08, box = side - pad * 2
            context.cgContext.translateBy(x: pad, y: pad)
            context.cgContext.setLineWidth(1.9 * box / 24)
            context.cgContext.setLineCap(.round)
            context.cgContext.addPath(SVGPath.cgPath(from: "M2 10v3M6 6v11M10 3v18M14 8v7M18 5v13M22 10v3", size: box))
            context.cgContext.strokePath()
        }.withRenderingMode(.alwaysTemplate)
    }

    private var lastSession: SessionRecord?
    private var picked: DiriClient.Model?
    private var pickedEffort: String?
    private var pickedSpeed: String?

    /// Shows a model chosen here until the Mac's list catches up, or `nil` when the change failed.
    func show(picked model: DiriClient.Model?, effort: String? = nil, speed: String? = nil) {
        picked = model
        pickedEffort = effort
        pickedSpeed = speed
        setModel(lastSession)
    }

    /// The Mac's list, for the level a chat runs at when it says none.
    private(set) var models: [DiriClient.Model] = []
    private var loadingModels: Task<Void, Never>?
    private var modelsFailedAt: ContinuousClock.Instant?

    /// Fetch once for the title, and again on a later update if that failed.
    /// A tap waits for that request, or asks again while the list is empty or
    /// lacks `current`: on its first scan the Mac lists one agent at a time.
    func offerModels(from model: AppModel, for sessionID: String, side: Bool = false, current: @escaping () -> String?,
                     onLoad: @escaping () -> Void = {}, menu: @escaping () -> UIMenu) {
        let fetch = { try await model.models(for: sessionID).models.filter { $0.available != false && (!side || $0.provider != "acp") } }
        guard modelButton.menu == nil else {
            if models.isEmpty, let modelsFailedAt, modelsFailedAt.duration(to: .now) > .seconds(3) { loadModels(fetch, onLoad: onLoad) }
            return
        }
        loadModels(fetch, onLoad: onLoad)
        modelButton.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in
            Task { @MainActor in
                guard let self else { done([]); return }
                let now = current()
                if self.models.isEmpty || (now != nil && !self.models.contains { $0.id == now }) {
                    await self.loadModels(fetch, onLoad: onLoad).value
                }
                var choices = menu().children
                if self.models.isEmpty {
                    let title = self.modelsFailedAt != nil ? "Couldn’t load models" : "No models available"
                    choices.insert(UIAction(title: title, attributes: .disabled) { _ in }, at: 0)
                }
                done(choices)
            }
        }])
    }

    @discardableResult
    private func loadModels(_ fetch: @escaping () async throws -> [DiriClient.Model], onLoad: @escaping () -> Void) -> Task<Void, Never> {
        if let loadingModels { return loadingModels }
        let request = Task { [weak self] in
            let list = try? await fetch()
            guard let self else { return }
            loadingModels = nil
            modelsFailedAt = list == nil ? .now : nil
            // No answer, or an empty one, doesn't take away what is there to choose.
            if let list, !list.isEmpty { models = list }
            setModel(lastSession)
            onLoad()
        }
        loadingModels = request
        return request
    }

    func setModel(_ session: SessionRecord?) {
        guard kind == .chat else { return }
        lastSession = session
        guard let session else { modelButton.isHidden = true; return }
        modelButton.isHidden = false
        modelButton.isUserInteractionEnabled = canPickModel
        if let picked, session.model?.id == picked.id {
            let effortMatches = pickedEffort == nil || pickedEffort == session.model?.effort || (pickedEffort == "default" && session.model?.effort == nil)
            let speedMatches = pickedSpeed == nil || pickedSpeed == session.model?.speed || (pickedSpeed == "default" && session.model?.speed == nil)
            if effortMatches && speedMatches {
                self.picked = nil
                self.pickedEffort = nil
                self.pickedSpeed = nil
            }
        }
        let mark = session.mark(14)
        let model = picked ?? models.first { $0.id == session.model?.id }
        // Another model runs at its own level, not at the last one's.
        let own = picked == nil || picked?.id == session.model?.id
        let effort = pickedEffort ?? (own ? session.model?.effort : picked?.effort)
        let speed = pickedSpeed ?? (own ? session.model?.speed : nil)
        let logo = picked.flatMap { OdinLogo(kind: $0.provider) }
        // A session listed before the Mac's first scan has only the raw ID.
        modelButton.set(
            model?.title ?? session.modelTitle ?? ModelTitle(name: session.effectiveKind.displayName.capitalized),
            level: DiriClient.Model.said(effort, speed, of: model),
            image: logo?.image(14) ?? mark.image, tint: logo?.tint ?? mark.tint
        )
        modelButton.accessibilityIdentifier = "chat-model"
        setNeedsLayout()
    }

    private var empty: Bool { field.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && pictures.isEmpty && quotes.isEmpty && comments.isEmpty }
    private var uploading: Bool { pictures.contains { $0.upload == nil } }

    private var ready: Bool {
        !empty && !uploading && !busy && !picker.isExpanding && !(needsWords && field.text.allSatisfy(\.isWhitespace))
    }

    private func submit(_ mode: SendMode) {
        guard ready else { return }
        dictating.stop()
        onSend(mode)
    }

    private func refresh() {
        hint.isHidden = !field.text.isEmpty
        plus.isHidden = !canAttach || dictating.state != .off
        // One place for the button, so the text never wraps anew when a turn
        // starts or ends: Stop while there is nothing to send, else Send.
        let stops = working && canStop && empty
        stop.isHidden = !stops
        send.isHidden = stops
        send.isContextMenuInteractionEnabled = working && canSteer && !empty
        voice.isHidden = !canVoice || (dictating.state != .off && !voiceOn)
        mic.isUserInteractionEnabled = !voiceOn
        modelButton.isUserInteractionEnabled = (kind == .new || canPickModel) && !voiceOn
        permissionButton.isUserInteractionEnabled = !voiceOn
        let ready = ready
        send.fill = ready ? Odin.Ink.primary : Odin.Ink.active
        send.tintColor = ready ? Odin.Ink.onPrimary : Odin.Ink.muted
        send.accessibilityTraits = ready ? .button : [.button, .notEnabled]
        setNeedsLayout()
    }

    // MARK: - Text

    func textViewDidChange(_ textView: UITextView) {
        dictating.edited(textView.text)
        onEdit(textView.text)
        refresh()
        grow()
        complete()
    }

    func textViewDidChangeSelection(_ textView: UITextView) { complete() }
    func textViewDidBeginEditing(_ textView: UITextView) { picker.prepare(); complete() }
    
    func textViewDidEndEditing(_ textView: UITextView) {
        // It still says it is the first responder here.
        picker.sync(field.text, cursor: nil)
    }

    /// Tells the picker what is being typed, if anything is.
    private func complete() {
        let typing = field.isFirstResponder && field.selectedRange.length == 0 && field.markedTextRange == nil
            && dictating.state == .off && !voiceOn
        picker.sync(field.text, cursor: typing ? field.selectedRange.location : nil)
    }

    private func apply(_ edit: CompletionTrigger.Edit) {
        guard let start = field.position(from: field.beginningOfDocument, offset: edit.range.location),
              let end = field.position(from: start, offset: edit.range.length),
              let range = field.textRange(from: start, to: end) else { return }
        // Goes through the text system, so it can be undone.
        field.replace(range, withText: edit.text)
        field.selectedRange = NSRange(location: edit.cursor, length: 0)
        textViewDidChange(field)
        layoutIfNeeded()
        if field.isScrollEnabled { field.scrollRangeToVisible(field.selectedRange) }
    }

    private func heard(_ words: String) {
        guard field.text != words else { return }
        field.text = words
        onEdit(words)
        refresh()
        grow()
        if field.isScrollEnabled { field.scrollRangeToVisible(NSRange(location: (words as NSString).length, length: 0)) }
    }

    /// The pill takes the microphone's place, and the row's when it needs it.
    private func showDictation() {
        let on = dictating.state != .off
        guard !voiceOn else { return }
        pill.show()
        refresh()
        complete()
        UIView.performWithoutAnimation { layoutIfNeeded() }
        UIView.animate(withDuration: 0.14, delay: 0, options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]) {
            self.pill.alpha = on ? 1 : 0
            for view in [self.mic, self.modelButton, self.permissionButton] as [UIView] { view.alpha = on ? 0 : 1 }
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { dictating.stop() }
    }

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool { true }

    private func grow() {
        let height = height(bounds.width)
        if abs(height - lastHeight) > 0.5, bounds.width > 0 { onResize() }
    }

    // The Mac's measures. Its row is 24 pt, for a pointer.
    private static let radius: CGFloat = 18, pad: CGFloat = 8, button: CGFloat = 32, inset: CGFloat = 16
    private static let rowGap: CGFloat = 6, row: CGFloat = 28

    @objc private func wordsChanged() { measured = nil }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        measured = nil
    }

    /// Asked several times for each letter, and measuring lays the text out
    /// for another height and back.
    private func textHeight(_ width: CGFloat) -> CGFloat {
        if let measured, measured.width == width { return measured.height }
        let height = measureText(width)
        measured = (width, height)
        return height
    }

    private func measureText(_ width: CGFloat) -> CGFloat {
        let room = width - Odin.pt(Self.inset + 6 + Self.button + Self.pad)
        let fit = field.sizeThatFits(CGSize(width: room, height: .greatestFiniteMagnitude)).height
        return min(max(ceil(fit), ceil(field.font!.lineHeight)), Odin.pt(150))
    }

    private var shelf: CGFloat { pictures.isEmpty ? 0 : Odin.pt(64 + 12) }
    /// What is over the text.
    private func over(_ width: CGFloat) -> CGFloat { shelf + quotesHeight(width) }

    private func boxHeight(_ width: CGFloat) -> CGFloat {
        let line = ceil(field.font!.lineHeight)
        return over(width) + textHeight(width) + max(0, Odin.pt(Self.button) - line) + Odin.pt(Self.pad * 2)
    }

    func height(_ width: CGFloat) -> CGFloat { boxHeight(width) + Odin.pt(Self.rowGap + Self.row) }

    override func layoutSubviews() {
        super.layoutSubviews()
        lastHeight = bounds.height
        let row = Odin.pt(Self.row)
        box.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - Odin.pt(Self.rowGap) - row))
        layer.shadowPath = UIBezierPath(roundedRect: box.frame, cornerRadius: Odin.pt(Self.radius)).cgPath
        var x = Odin.pt(14)
        for picture in pictures {
            thumbs[picture.id]?.frame = CGRect(x: x, y: Odin.pt(14), width: Odin.pt(64), height: Odin.pt(64))
            x += Odin.pt(72)
        }
        placeQuotes()

        // One line of text stands level with the button; more grow upwards.
        let side = Odin.pt(Self.button), pad = Odin.pt(Self.pad), line = ceil(field.font!.lineHeight)
        let go = CGRect(x: box.bounds.width - pad - side, y: box.bounds.height - pad - side, width: side, height: side)
        for button in [stop, send] { button.frame = go }
        square.bounds.size = CGSize(width: Odin.pt(9), height: Odin.pt(9))
        square.center = CGPoint(x: side / 2, y: side / 2)
        let height = textHeight(bounds.width), left = Odin.pt(Self.inset)
        let text = CGRect(x: left, y: over(bounds.width) + pad + max(0, side - line) / 2, width: go.minX - Odin.pt(6) - left, height: height)
        field.frame = text
        field.isScrollEnabled = height >= Odin.pt(150)
        hint.frame = CGRect(x: text.minX, y: text.minY, width: text.width, height: line)

        // The microphone is under Send, the logo under the text's first letter.
        let y = bounds.height - row
        mic.frame = CGRect(x: go.midX - row / 2, y: y, width: row, height: row)
        var right = mic.frame.minX - Odin.pt(4)
        for button in [plus, voice] where !button.isHidden {
            button.frame = CGRect(x: right - row, y: y, width: row, height: row)
            right = button.frame.minX - Odin.pt(4)
        }
        if dictating.state != .off {
            let end = go.maxX, wide = min(pill.fit, end - left)
            pill.frame = CGRect(x: end - wide, y: y, width: wide, height: row)
        }
        voiceLine.frame = CGRect(x: left, y: y, width: max(0, right - left - Odin.pt(4)), height: row)
        placeSettings(CGRect(x: left, y: y, width: max(0, right - left - Odin.pt(2)), height: row))
    }

    /// The model and the permission give way in the Mac's order
    /// (`composer_footer.odin`): the permission's short word, the model's
    /// level, then the permission itself. The model's name is the last to be cut.
    private func placeSettings(_ room: CGRect) {
        let hasModel = !modelButton.isHidden, hasPermission = !permissionButton.isHidden
        let model: (full: CGFloat, least: CGFloat) = hasModel ? (modelButton.fit, modelButton.least) : (0, 0)
        let permission: (full: CGFloat, least: CGFloat) = hasPermission ? (permissionButton.fit, permissionButton.least) : (0, 0)
        let gap = hasModel && hasPermission ? Odin.pt(14) : 0
        // A little closer together before the level goes.
        let tries = [(model.full, gap, permission.full), (model.full, gap, permission.least), (model.full, gap * 0.6, permission.least), (model.least, gap, permission.least)]
        let (wide, between, word) = tries.first { $0.0 + $0.1 + $0.2 <= room.width } ?? (min(model.least, room.width), 0, 0)
        modelButton.frame = CGRect(x: room.minX, y: room.minY, width: wide, height: room.height)
        permissionButton.frame = CGRect(x: room.minX + wide + between, y: room.minY, width: word, height: room.height)
        permissionButton.accessibilityElementsHidden = word < 1
    }

    /// The model's menu, with the permissions in it when the row had no room for their word.
    func modelMenu(_ models: UIMenu, permissions: UIMenu) -> UIMenu {
        guard !permissionButton.isHidden, permissionButton.frame.width < 1 else { return models }
        let more = UIMenu(title: "Permissions", subtitle: permissionButton.mode.title, children: permissions.children)
        return UIMenu(children: models.children + [UIMenu(options: .displayInline, children: [more])])
    }

    // MARK: - Quotes

    private static let quoteGap: CGFloat = 8

    private func looks() -> [(id: UUID, look: QuoteBlock.Look)] {
        let numbered = Quotes.areNumbered(quotes.count, attachments: !pictures.isEmpty)
        return quotes.enumerated().map { index, quote in
            (quote.id, QuoteBlock.Look(text: quotePreviews[quote.id] ?? "", number: numbered ? index + 1 : nil, removable: true))
        } + comments.map { ($0.id, QuoteBlock.Look(text: $0.text, place: $0.place, removable: true)) }
    }

    private func quoteStack(_ width: CGFloat) -> [CGFloat] {
        looks().map { QuoteBlock.size($0.look, width: width - Odin.pt(Self.inset * 2)).height }
    }

    /// What the quotes take above the text. More than about three scroll.
    private func quotesHeight(_ width: CGFloat) -> CGFloat {
        guard !quotes.isEmpty || !comments.isEmpty else { return 0 }
        let gap = Odin.pt(Self.quoteGap), stack = quoteStack(width)
        return min(stack.reduce(0, +) + gap * CGFloat(stack.count - 1), Odin.pt(124)) + Odin.pt(10)
    }

    private func showQuotes() {
        let here = Set(quotes.map(\.id) + comments.map(\.id))
        for (id, block) in quoteBlocks where !here.contains(id) {
            block.removeFromSuperview()
            quoteBlocks[id] = nil
            quotePreviews[id] = nil
        }
        var fresh: [QuoteBlock] = []
        for quote in quotes where quoteBlocks[quote.id] == nil {
            let block = QuoteBlock()
            block.onRemove = { [weak self] in self?.removeQuote(quote.id) }
            quoteBlocks[quote.id] = block
            quotePreviews[quote.id] = Quotes.preview(quote.text)
            quoteScroll.addSubview(block)
            fresh.append(block)
        }
        for id in comments.map(\.id) where quoteBlocks[id] == nil {
            let block = QuoteBlock()
            block.onRemove = { [weak self] in self?.removeComment(id) }
            block.onTap = { [weak self] in self.map { me in me.comments.first { $0.id == id }.map(me.onComment) } }
            quoteBlocks[id] = block
            quoteScroll.addSubview(block)
            fresh.append(block)
        }
        refresh()
        // In place before the box grows around them, so they fade in rather than fly.
        UIView.performWithoutAnimation {
            placeQuotes()
            quoteBlocks.values.forEach { $0.layoutIfNeeded() }
            if !fresh.isEmpty { quoteScroll.contentOffset.y = max(0, quoteScroll.contentSize.height - quoteScroll.bounds.height) }
            fresh.forEach { $0.alpha = 0 }
        }
        UIView.animate(withDuration: 0.14, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) { fresh.forEach { $0.alpha = 1 } }
        onResize()
    }

    private func placeQuotes() {
        guard bounds.width > 0 else { return }
        let width = bounds.width - Odin.pt(Self.inset * 2), gap = Odin.pt(Self.quoteGap)
        var y: CGFloat = 0
        for (id, look) in looks() {
            guard let block = quoteBlocks[id] else { continue }
            block.set(look)
            block.frame = CGRect(x: 0, y: y, width: width, height: QuoteBlock.size(look, width: width).height)
            y = block.frame.maxY + gap
        }
        quoteScroll.isHidden = quotes.isEmpty && comments.isEmpty
        quoteScroll.frame = CGRect(x: Odin.pt(Self.inset), y: Odin.pt(14) + shelf, width: width, height: max(0, quotesHeight(bounds.width) - Odin.pt(10)))
        quoteScroll.contentSize = CGSize(width: width, height: max(0, y - gap))
        quoteScroll.isScrollEnabled = quoteScroll.contentSize.height > quoteScroll.bounds.height + 0.5
    }

    private func removeQuote(_ id: UUID) {
        Haptics.play(.light)
        quotes.removeAll { $0.id == id }
        onQuotes(quotes)
    }

    private func removeComment(_ id: UUID) {
        Haptics.play(.light)
        comments.removeAll { $0.id == id }
        onComments(comments)
    }

    // MARK: - Pictures

    /// As many as one trip to the picker, or one paste, adds.
    private static let most = 4

    private func pick() {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = Self.most
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        presenter?.present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        attach(results.map(\.itemProvider))
    }

    private func attach(_ items: [NSItemProvider]) {
        let items = items.filter { $0.canLoadObject(ofClass: UIImage.self) }.prefix(Self.most)
        guard !items.isEmpty else { return }
        Haptics.play(.light)
        // Each takes its place before it is read, which can take seconds for
        // one copied on the Mac: a message sent meanwhile would leave it behind.
        for item in items {
            let id = hold()
            item.loadObject(ofClass: UIImage.self) { [weak self] object, _ in
                let image = object as? UIImage
                Task { @MainActor in await self?.fill(id, with: image) }
            }
        }
        refresh()
        onResize()
    }

    /// Files that are on the Mac already, from a message written again. Their
    /// address there stands for an upload.
    func carry(_ files: [ChatMessage.Attachment], load: @escaping (String) async -> UIImage?) {
        for file in files {
            guard let url = file.url else { continue }
            let id = hold(), thumb = thumbs[id]
            pictures[pictures.count - 1].upload = url
            thumb?.name(file.name)
            thumb?.ready()
            if file.isImage { Task { if let image = await load(url) { thumb?.show(image) } } }
        }
        refresh()
        onResize()
    }

    private func hold() -> UUID {
        let picture = Picture(), thumb = ThumbView()
        thumb.onRemove = { [weak self] in
            Haptics.play(.light)
            self?.letGo(picture.id)
            self?.remove(picture.id)
        }
        pictures.append(picture)
        thumbs[picture.id] = thumb
        box.addSubview(thumb)
        return picture.id
    }

    private func fill(_ id: UUID, with image: UIImage?) async {
        // Removed while it was being read.
        guard let thumb = thumbs[id] else { return }
        do {
            guard let image else { throw Unreadable() }
            thumb.show(image)
            // Agents read at most about 2000 px on the long side.
            let long = max(image.size.width, image.size.height), ratio = min(1, 2000 / max(long, 1))
            let small = await image.byPreparingThumbnail(ofSize: CGSize(width: image.size.width * ratio, height: image.size.height * ratio)) ?? image
            guard let data = small.jpegData(compressionQuality: 0.85) else { throw Unreadable() }
            let upload = try await upload(data)
            guard let index = pictures.firstIndex(where: { $0.id == id }) else { return }
            pictures[index].upload = upload
            thumb.ready()
            refresh()
        } catch {
            remove(id)
            presenter?.say(error)
        }
    }

    /// Files left here by the share sheet.
    func addShared(_ files: [ShareInbox.SharedFile]) {
        let fresh = files.filter { sharedSeen.insert($0.url).inserted }
        guard !fresh.isEmpty else { return }
        for file in fresh {
            let id = hold()
            if let index = pictures.firstIndex(where: { $0.id == id }) { pictures[index].shared = file.url }
            Task { await fill(id, with: file) }
        }
        refresh()
        onResize()
    }

    private func fill(_ id: UUID, with file: ShareInbox.SharedFile) async {
        if file.isPicture, let picture = await UIImage(contentsOfFile: file.url.path)?.byPreparingThumbnail(ofSize: CGSize(width: 400, height: 400)) {
            thumbs[id]?.show(picture)
        } else {
            thumbs[id]?.name(file.name)
        }
        do {
            let upload = try await uploadShared(file)
            guard let index = pictures.firstIndex(where: { $0.id == id }) else { return }
            pictures[index].upload = upload
            thumbs[id]?.ready()
            refresh()
        } catch {
            guard thumbs[id] != nil else { return }
            remove(id)
            presenter?.say(error)
        }
    }

    /// The person took it out, so the share sheet's copy goes too.
    private func letGo(_ id: UUID) {
        if let file = pictures.first(where: { $0.id == id })?.shared { ShareInbox.shared.done(file) }
    }

    private func remove(_ id: UUID) {
        pictures.removeAll { $0.id == id }
        thumbs.removeValue(forKey: id)?.removeFromSuperview()
        refresh()
        onResize()
    }

    var attachments: [String] { pictures.compactMap(\.upload) }

    /// The uploaded ids, leaving the field empty.
    func takeAttachments() -> [String] {
        let ids = attachments
        pictures.forEach { letGo($0.id) }
        pictures = []
        thumbs.values.forEach { $0.removeFromSuperview() }
        thumbs = [:]
        refresh()
        return ids
    }
}

private struct Unreadable: LocalizedError {
    var errorDescription: String? { "That picture could not be read." }
}

/// A picture's place in the composer: empty with a spinner while it is read,
/// dimmed while it uploads.
private final class ThumbView: UIView {
    var onRemove: () -> Void = {}
    private let image = UIImageView(), remove = OdinButton(.close, 11, label: "Remove picture"), spinner = LoaderView()
    private let words = UILabel(Odin.font(11), Odin.Ink.secondary, lines: 3)

    init() {
        super.init(frame: .zero)
        image.backgroundColor = Odin.Ink.surface3
        image.contentMode = .scaleAspectFill
        image.clipsToBounds = true
        image.layer.cornerRadius = Odin.pt(14)
        image.layer.cornerCurve = .continuous
        image.alpha = 0.5
        remove.fill = Odin.Ink.surface3
        remove.tintColor = Odin.Ink.text
        remove.reach = 12
        remove.onTap = { [weak self] in self?.onRemove() }
        words.textAlignment = .center
        words.lineBreakMode = .byTruncatingMiddle
        for view in [image, words, spinner, remove] as [UIView] { addSubview(view) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ picture: UIImage) { image.image = picture; image.backgroundColor = nil; words.isHidden = true }
    /// For a file that has no picture, or none yet.
    func name(_ name: String) { words.text = name; remove.accessibilityLabel = "Remove \(name)" }
    func ready() { spinner.isHidden = true; image.alpha = 1 }

    override func layoutSubviews() {
        super.layoutSubviews()
        image.frame = bounds
        words.frame = bounds.insetBy(dx: Odin.pt(5), dy: Odin.pt(5))
        spinner.bounds.size = spinner.intrinsicContentSize
        spinner.center = CGPoint(x: bounds.midX, y: bounds.midY)
        let side = Odin.pt(18)
        remove.frame = CGRect(x: bounds.width - side - 4, y: 4, width: side, height: side)
    }
}

/// The composer's text. On a hardware keyboard Return sends, as in Messages
/// and on the Mac, and Shift-Return starts a new line. The on-screen
/// keyboard's Return still starts a new line: it has the send button beside it.
/// Key commands only ever come from a hardware keyboard, and come before the
/// text system types the key.
/// A copied picture pastes too, where the Mac takes pictures.
final class ComposerField: UITextView {
    var onReturn: (SendMode) -> Void = { _ in }
    /// While a list is open over the field, these keys are the list's.
    var isPicking: () -> Bool = { false }
    var onPick: (CompletionPicker.Key) -> Void = { _ in }
    var takesPictures = false
    var onPictures: ([NSItemProvider]) -> Void = { _ in }

    /// Asks only what kind of thing was copied: reading it here would bring up
    /// iOS's "Allow Paste" alert before anyone chose Paste.
    private var hasPictures: Bool { takesPictures && UIPasteboard.general.hasImages }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), hasPictures { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        guard hasPictures else { return super.paste(sender) }
        let board = UIPasteboard.general
        onPictures(board.itemProviders)
        // Words copied with a picture come along, but not the picture's own
        // address, which Safari copies beside it.
        // The words may be an item of their own, so every item counts.
        let addresses = Set((board.urls ?? []).map(\.absoluteString))
        if (board.strings ?? []).contains(where: { !addresses.contains($0) }) { super.paste(sender) }
    }

    override var keyCommands: [UIKeyCommand]? {
        let send = UIKeyCommand(title: "Send", action: #selector(returnKey), input: "\r", modifierFlags: [])
        let line = UIKeyCommand(title: "New line", action: #selector(newLineKey), input: "\r", modifierFlags: .shift)
        let steer = UIKeyCommand(title: "Steer", action: #selector(steerKey), input: "\r", modifierFlags: .command)
        var all = [send, line, steer]
        if isPicking() {
            all += [UIKeyCommand(action: #selector(upKey), input: UIKeyCommand.inputUpArrow),
                    UIKeyCommand(action: #selector(downKey), input: UIKeyCommand.inputDownArrow),
                    UIKeyCommand(action: #selector(chooseKey), input: "\t"),
                    UIKeyCommand(action: #selector(dismissKey), input: UIKeyCommand.inputEscape)]
        }
        for command in all { command.wantsPriorityOverSystemBehavior = true }
        return all
    }

    @objc private func upKey() { onPick(.up) }
    @objc private func downKey() { onPick(.down) }
    @objc private func chooseKey() { onPick(.choose) }
    @objc private func dismissKey() { onPick(.dismiss) }

    @objc private func returnKey() {
        // Return also finishes a word being composed (Japanese, Chinese).
        if markedTextRange != nil { return unmarkText() }
        if isPicking() { return onPick(.choose) }
        onReturn(.queue)
    }

    @objc private func steerKey() {
        if markedTextRange != nil { return unmarkText() }
        onReturn(.steer)
    }

    @objc private func newLineKey() {
        if markedTextRange != nil { return unmarkText() }
        insertText("\n")
    }
}

/// Mark, words and a small chevron: the New page's menus.
final class MenuButton: OdinButton {
    private let mark = UIImageView(), words = UILabel(Odin.font(12.5), Odin.Ink.secondary), arrow = UIImageView(image: OdinIcon.chevronDown.image(10))

    override init(frame: CGRect) {
        super.init(frame: frame)
        showsMenuAsPrimaryAction = true
        preferredMenuElementOrder = .fixed
        arrow.tintColor = Odin.Ink.muted
        mark.contentMode = .center
        for view in [mark, words, arrow] as [UIView] { view.isUserInteractionEnabled = false; addSubview(view) }
    }

    func set(_ text: String, image: UIImage? = nil, tint: UIColor = Odin.Ink.muted, chevron: Bool = true) {
        words.text = text
        mark.image = image
        mark.tintColor = tint
        arrow.isHidden = !chevron
        accessibilityLabel = text
        setNeedsLayout()
    }

    private var sideInset: CGFloat { Odin.pt(9) }
    private var lead: CGFloat { mark.image.map { $0.size.width + Odin.pt(6) } ?? 0 }
    private var tail: CGFloat { arrow.isHidden ? 0 : Odin.pt(15) }

    var fit: CGFloat { sideInset * 2 + lead + ceil(words.intrinsicContentSize.width) + 2 + tail }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = sideInset, size = mark.image?.size ?? .zero
        let textRoom = max(0, bounds.width - side * 2 - lead - tail)
        mark.frame = CGRect(x: side, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
        words.frame = CGRect(x: side + lead, y: 0, width: textRoom, height: bounds.height)
        let arrowSize = arrow.image?.size ?? .zero
        let arrowX = words.frame.maxX + Odin.pt(4)
        arrow.frame = CGRect(x: arrowX, y: (bounds.height - arrowSize.height) / 2, width: arrowSize.width, height: arrowSize.height)
    }
}
