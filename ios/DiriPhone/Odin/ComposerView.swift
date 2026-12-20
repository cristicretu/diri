import PhotosUI
import UIKit

/// Odin's message field: text on top, one row of controls under it.
@MainActor
final class ComposerView: UIView, UITextViewDelegate, UIGestureRecognizerDelegate, PHPickerViewControllerDelegate, Sized {
    enum Kind { case chat, new }

    struct Picture {
        let id = UUID()
        let image: UIImage
        var upload: String?
    }

    var onEdit: (String) -> Void = { _ in }
    /// True when the words should reach the running turn at once.
    var onSend: (Bool) -> Void = { _ in }
    var onStop: () -> Void = {}
    var onResize: () -> Void = {}
    /// Voice mode's control and its state line, on a Mac with chats.
    var onVoice: () -> Void = {}
    var onVoiceTap: () -> Void = {}
    var canVoice = false { didSet { refresh() } }
    var upload: (Data) async throws -> String = { _ in "" }
    weak var presenter: UIViewController?

    var working = false { didSet { refresh() } }
    var canStop = false { didSet { refresh() } }
    var canSteer = false
    var canAttach = false { didSet { refresh() } }
    /// A chat's model can be changed only on a Mac that offers it.
    var canPickModel = false { didSet { setModel(lastSession) } }
    var busy = false { didSet { refresh() } }
    var placeholder = "" { didSet { hint.text = placeholder; field.accessibilityLabel = placeholder } }
    var text: String {
        get { field.text }
        set {
            guard field.text != newValue else { return }
            field.text = newValue
            dictating.edited(newValue)
            refresh()
            grow()
        }
    }

    let modelButton = MenuButton(), permissionButton = MenuButton()
    private let kind: Kind
    private let box = BorderedView(), field = ComposerField(), hint = UILabel(Odin.font(Odin.body), Odin.Ink.muted)
    private let plus = OdinButton(.plus, 16, label: "Add a picture"), mic = OdinButton(.microphone, 16, label: "Dictate")
    private let send = OdinButton(.arrowUp, 16, label: "Send"), stop = OdinButton(), square = UIView(), queue = OdinButton()
    private let voice = OdinButton(frame: .zero), voiceLine = UILabel(Odin.font(12.5), Odin.Ink.secondary)
    private var voiceOn = false
    private let dictating = Dictating()
    private lazy var pill = DictationPill(dictating)
    private var pictures: [Picture] = []
    private var thumbs: [UUID: ThumbView] = [:]
    private var lastHeight: CGFloat = 0

    init(kind: Kind) {
        self.kind = kind
        super.init(frame: .zero)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.08
        layer.shadowRadius = 14
        layer.shadowOffset = CGSize(width: 0, height: 4)
        box.backgroundColor = Odin.Ink.field
        box.border = Odin.Ink.borderStrong
        box.layer.cornerRadius = Odin.pt(22)
        addSubview(box)
        field.font = Odin.font(Odin.body)
        field.textColor = Odin.Ink.text
        field.tintColor = Odin.Ink.text
        field.backgroundColor = .clear
        field.textContainerInset = .zero
        field.textContainer.lineFragmentPadding = 0
        field.showsVerticalScrollIndicator = false
        field.delegate = self
        field.onReturn = { [weak self] in self?.submit(steer: false) }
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
        queue.setTitle("Queue", for: .normal)
        queue.titleLabel?.font = Odin.font(12.5, .medium)
        queue.setTitleColor(Odin.Ink.text, for: .normal)
        queue.fill = Odin.Ink.active
        queue.accessibilityIdentifier = "composer-queue"
        voice.setImage(Self.voiceIcon(16), for: .normal)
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
        for view in [field, hint, plus, modelButton, permissionButton, mic, pill, voice, voiceLine, send, stop, queue] as [UIView] { box.addSubview(view) }
        for button in [plus, mic, voice] { button.reach = 4 }

        plus.onTap = { [weak self] in self?.pick() }
        mic.onTap = { [weak self] in self.map { $0.dictating.start(from: $0.text) } }
        dictating.onText = { [weak self] in self?.heard($0) }
        dictating.onState = { [weak self] _ in self?.showDictation() }
        pill.alpha = 0
        stop.onTap = { [weak self] in self?.onStop() }
        send.onTap = { [weak self] in self?.submit(steer: false) }
        queue.onTap = { [weak self] in self?.submit(steer: false) }
        let focusTap = UITapGestureRecognizer(target: self, action: #selector(focus))
        focusTap.cancelsTouchesInView = false
        focusTap.delegate = self
        addGestureRecognizer(focusTap)
        permissionButton.isHidden = kind == .chat
        modelButton.compact = true
        permissionButton.compact = true
        modelButton.isUserInteractionEnabled = kind == .new
        refresh()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    @objc func focus() { field.becomeFirstResponder() }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var view = touch.view
        while let current = view, current !== self {
            if current is UIControl { return false }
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

    /// Shows a model chosen here until the Mac's list catches up, or `nil` when the change failed.
    func show(picked model: DiriClient.Model?, effort: String? = nil) {
        picked = model
        pickedEffort = effort
        setModel(lastSession)
    }

    func setModel(_ session: SessionRecord?) {
        guard kind == .chat else { return }
        lastSession = session
        guard let session else { modelButton.isHidden = true; return }
        modelButton.isHidden = false
        modelButton.isUserInteractionEnabled = canPickModel
        if let picked, session.model?.id == picked.id {
            if pickedEffort == nil || pickedEffort == session.model?.effort || (pickedEffort == "default" && session.model?.effort == nil) {
                self.picked = nil
                self.pickedEffort = nil
            }
        }
        let mark = session.mark(14)
        let base = picked?.label ?? session.model?.label ?? session.effectiveKind.displayName.capitalized
        let effort = pickedEffort ?? session.model?.effort
        let label = if let effort, !effort.isEmpty, effort != "default" {
            "\(base) · \(DiriClient.Model.effortLabel(effort))"
        } else {
            base
        }
        modelButton.set(label, image: mark.image, tint: mark.tint, chevron: canPickModel)
        modelButton.accessibilityIdentifier = "chat-model"
        setNeedsLayout()
    }

    private var empty: Bool { field.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && pictures.isEmpty }
    private var uploading: Bool { pictures.contains { $0.upload == nil } }

    private func submit(steer: Bool) {
        guard !empty, !uploading, !busy else { return }
        dictating.stop()
        onSend(steer)
    }

    private func refresh() {
        hint.isHidden = !field.text.isEmpty
        plus.isHidden = !canAttach
        let stops = working && canStop
        stop.isHidden = !stops
        send.isHidden = stops
        queue.isHidden = !stops || empty || dictating.state != .off
        voice.isHidden = !canVoice || (dictating.state != .off && !voiceOn)
        mic.isUserInteractionEnabled = !voiceOn
        modelButton.isUserInteractionEnabled = kind == .new || (canPickModel && !voiceOn)
        let ready = !empty && !uploading && !busy
        send.fill = ready ? Odin.Ink.primary : Odin.Ink.active
        send.tintColor = ready ? Odin.Ink.onPrimary : Odin.Ink.muted
        send.accessibilityTraits = ready ? .button : [.button, .notEnabled]
        // Steering is the rarer wish, so it waits behind a long press.
        if !canSteer { queue.menu = nil } else if queue.menu == nil { queue.menu = UIMenu(children: [
            UIAction(title: "Queue", subtitle: "Send when this turn ends") { [weak self] _ in self?.submit(steer: false) },
            UIAction(title: "Steer", subtitle: "Send now, into this turn") { [weak self] _ in self?.submit(steer: true) },
        ]) }
        setNeedsLayout()
    }

    // MARK: - Text

    func textViewDidChange(_ textView: UITextView) {
        dictating.edited(textView.text)
        onEdit(textView.text)
        refresh()
        grow()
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

    private func textHeight(_ width: CGFloat) -> CGFloat {
        let fit = field.sizeThatFits(CGSize(width: width - Odin.pt(36), height: .greatestFiniteMagnitude)).height
        return min(max(ceil(fit), ceil(field.font!.lineHeight)), Odin.pt(150))
    }

    private var shelf: CGFloat { pictures.isEmpty ? 0 : Odin.pt(64 + 12) }

    func height(_ width: CGFloat) -> CGFloat {
        max(Odin.pt(94), Odin.pt(15) + shelf + textHeight(width) + Odin.pt(12 + 32 + 10))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        lastHeight = bounds.height
        box.frame = bounds
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: Odin.pt(22)).cgPath
        var x = Odin.pt(14)
        for picture in pictures {
            thumbs[picture.id]?.frame = CGRect(x: x, y: Odin.pt(14), width: Odin.pt(64), height: Odin.pt(64))
            x += Odin.pt(72)
        }
        let textTop = Odin.pt(15) + shelf, height = textHeight(bounds.width)
        field.frame = CGRect(x: Odin.pt(18), y: textTop, width: bounds.width - Odin.pt(36), height: height)
        field.isScrollEnabled = height >= Odin.pt(150)
        hint.frame = CGRect(x: Odin.pt(18), y: textTop, width: bounds.width - Odin.pt(36), height: ceil(field.font!.lineHeight))

        let side = Odin.pt(32), y = bounds.height - Odin.pt(10) - side
        var left = Odin.pt(8)
        if !plus.isHidden {
            plus.frame = CGRect(x: left, y: y, width: side, height: side)
            left = plus.frame.maxX
        }
        var right = bounds.width - Odin.pt(8)
        for button in [stop, send] where !button.isHidden {
            button.frame = CGRect(x: right - side, y: y, width: side, height: side)
            right = button.frame.minX - Odin.pt(2)
        }
        square.bounds.size = CGSize(width: Odin.pt(9), height: Odin.pt(9))
        square.center = CGPoint(x: side / 2, y: side / 2)
        if !queue.isHidden {
            let width = queue.titleLabel!.intrinsicContentSize.width + Odin.pt(22)
            queue.frame = CGRect(x: right - width, y: y + Odin.pt(2), width: width, height: Odin.pt(28))
            right = queue.frame.minX - Odin.pt(2)
        }
        let spoken = min(pill.fit, right - left - Odin.pt(4))
        if dictating.state != .off { pill.frame = CGRect(x: right - spoken, y: y, width: spoken, height: side) }
        mic.frame = CGRect(x: right - side, y: y, width: side, height: side)
        if !voiceOn { right = mic.frame.minX - Odin.pt(2) }
        if !voice.isHidden {
            voice.frame = CGRect(x: right - side, y: y, width: side, height: side)
            right = voice.frame.minX - Odin.pt(2)
        }
        voiceLine.frame = CGRect(x: left + Odin.pt(8), y: y, width: max(0, right - left - Odin.pt(8)), height: side)
        let room = right - left
        var modelWidth = modelButton.isHidden ? 0 : modelButton.fit
        let permissionWidth = permissionButton.isHidden ? 0 : permissionButton.fit
        modelWidth = min(modelWidth, room - permissionWidth)
        modelButton.frame = CGRect(x: left, y: y, width: modelWidth, height: side)
        permissionButton.frame = CGRect(x: modelButton.frame.maxX, y: y, width: permissionWidth, height: side)
    }

    // MARK: - Pictures

    private func pick() {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 4
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        presenter?.present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        if !results.isEmpty { Haptics.play(.light) }
        for result in results where result.itemProvider.canLoadObject(ofClass: UIImage.self) {
            result.itemProvider.loadObject(ofClass: UIImage.self) { [weak self] object, _ in
                guard let image = object as? UIImage else { return }
                Task { @MainActor in await self?.add(image) }
            }
        }
    }

    private func add(_ image: UIImage) async {
        let picture = Picture(image: image)
        pictures.append(picture)
        let thumb = ThumbView(image)
        thumb.onRemove = { [weak self] in Haptics.play(.light); self?.remove(picture.id) }
        thumbs[picture.id] = thumb
        box.addSubview(thumb)
        refresh()
        onResize()
        do {
            // Agents read at most about 2000 px on the long side.
            let long = max(image.size.width, image.size.height), ratio = min(1, 2000 / max(long, 1))
            let small = await image.byPreparingThumbnail(ofSize: CGSize(width: image.size.width * ratio, height: image.size.height * ratio)) ?? image
            guard let data = small.jpegData(compressionQuality: 0.85) else { throw DiriClient.Failure.malformed }
            let id = try await upload(data)
            guard let index = pictures.firstIndex(where: { $0.id == picture.id }) else { return }
            pictures[index].upload = id
            thumb.ready()
            refresh()
        } catch {
            remove(picture.id)
            presenter?.say(error)
        }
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
        pictures = []
        thumbs.values.forEach { $0.removeFromSuperview() }
        thumbs = [:]
        refresh()
        return ids
    }
}

private final class ThumbView: UIView {
    var onRemove: () -> Void = {}
    private let image = UIImageView(), remove = OdinButton(.close, 11, label: "Remove picture"), spinner = LoaderView()

    init(_ picture: UIImage) {
        super.init(frame: .zero)
        image.image = picture
        image.contentMode = .scaleAspectFill
        image.clipsToBounds = true
        image.layer.cornerRadius = Odin.pt(14)
        image.layer.cornerCurve = .continuous
        image.alpha = 0.5
        remove.fill = Odin.Ink.surface3
        remove.tintColor = Odin.Ink.text
        remove.reach = 12
        remove.onTap = { [weak self] in self?.onRemove() }
        for view in [image, spinner, remove] as [UIView] { addSubview(view) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func ready() { spinner.isHidden = true; image.alpha = 1 }

    override func layoutSubviews() {
        super.layoutSubviews()
        image.frame = bounds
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
final class ComposerField: UITextView {
    var onReturn: () -> Void = {}

    override var keyCommands: [UIKeyCommand]? {
        let send = UIKeyCommand(title: "Send", action: #selector(returnKey), input: "\r", modifierFlags: [])
        let line = UIKeyCommand(title: "New line", action: #selector(newLineKey), input: "\r", modifierFlags: .shift)
        // ⌘Return sent before Return did; it still does.
        let also = UIKeyCommand(title: "Send", action: #selector(returnKey), input: "\r", modifierFlags: .command)
        also.attributes = .hidden
        for command in [send, line, also] { command.wantsPriorityOverSystemBehavior = true }
        return [send, line, also]
    }

    @objc private func returnKey() {
        // Return also finishes a word being composed (Japanese, Chinese).
        if markedTextRange != nil { return unmarkText() }
        onReturn()
    }

    @objc private func newLineKey() {
        if markedTextRange != nil { return unmarkText() }
        insertText("\n")
    }
}

/// Mark, words and a small chevron: the composer's and the New page's menus.
final class MenuButton: OdinButton {
    var compact = false { didSet { setNeedsLayout() } }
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

    private var sideInset: CGFloat { Odin.pt(compact ? 5 : 9) }
    private var lead: CGFloat { mark.image.map { $0.size.width + Odin.pt(compact ? 4 : 6) } ?? 0 }
    private var tail: CGFloat { arrow.isHidden ? 0 : Odin.pt(compact ? 12 : 15) }

    var fit: CGFloat { sideInset * 2 + lead + ceil(words.intrinsicContentSize.width) + 2 + tail }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = sideInset, size = mark.image?.size ?? .zero
        mark.frame = CGRect(x: side, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
        words.frame = CGRect(x: side + lead, y: 0, width: max(0, bounds.width - side * 2 - lead - tail), height: bounds.height)
        let arrowSize = arrow.image?.size ?? .zero
        arrow.frame = CGRect(x: words.frame.maxX + Odin.pt(compact ? 2 : 4), y: (bounds.height - arrowSize.height) / 2, width: arrowSize.width, height: arrowSize.height)
    }
}
