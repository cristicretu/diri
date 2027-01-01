import AVFoundation
import SwiftUI
import UIKit
import VisionKit

/// Connecting a Mac: the first screen of the app, and a sheet when another
/// Mac is added. One page, laid out like New.
@MainActor
final class ConnectController: UIViewController {
    var onConnected: () -> Void = {}

    private let model: AppModel
    private let scroll = UIScrollView()
    private let close = OdinButton(.close, 16, label: "Close")
    private let heading = UILabel(Odin.font(21, .medium), Odin.Ink.text, lines: 0)
    private let numbers = ["1", "2"].map { number in
        let label = UILabel(Odin.font(Odin.body), Odin.Ink.muted)
        label.text = number
        label.isAccessibilityElement = false
        return label
    }
    private let steps = [
        "On your Mac, open Diri’s settings and turn on Phone access.",
        "Your \(Device.name) reaches your Mac through Tailscale. Install it on both and sign in with the same account.",
    ].map { text in
        let label = UILabel(Odin.font(Odin.body), Odin.Ink.text, lines: 0)
        label.text = text
        return label
    }
    private let tailscale = ConnectController.words("Get Tailscale", Odin.Ink.link, "pairing-tailscale")
    private let scan = OdinButton(), paste = ConnectController.words("Paste link", Odin.Ink.secondary, "pairing-paste")
    private let typed = ConnectController.words("Enter address", Odin.Ink.secondary, "pairing-address")
    private let address = LabelledField("Address of your Mac", placeholder: "100.64.0.1:7380", returns: .next, id: "pairing-address-field")
    private let pairing = LabelledField("Pairing link", placeholder: "http://…", returns: .go, id: "pairing-link-field")
    private let hint = UILabel(Odin.font(Odin.caption), Odin.Ink.muted, lines: 0)
    private var typing = false
    private var keyboard: CGFloat = 0
    private let loader = LoaderView(), connecting = UILabel(Odin.font(Odin.body), Odin.Ink.secondary)
    private let problem = UILabel(Odin.font(Odin.caption), Odin.Ink.failed, lines: 0)
    private let settings = ConnectController.words("Open Settings", Odin.Ink.link, "pairing-settings")
    private var task: Task<Void, Never>? { didSet { view.setNeedsLayout() } }

    init(model: AppModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private static func words(_ title: String, _ color: UIColor, _ id: String) -> OdinButton {
        let button = OdinButton()
        button.setTitle(title, for: .normal)
        button.setTitleColor(color, for: .normal)
        button.titleLabel?.font = Odin.font(Odin.body)
        button.accessibilityIdentifier = id
        button.reach = 6
        return button
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = Odin.Ink.surface1
        scroll.alwaysBounceVertical = false
        heading.textAlignment = .center
        heading.accessibilityTraits = .header
        tailscale.contentHorizontalAlignment = .leading
        tailscale.pressedFill = .clear
        tailscale.onTap = { UIApplication.shared.open(URL(string: "https://apps.apple.com/app/tailscale/id1470499037")!) }
        scan.setTitleColor(Odin.Ink.onPrimary, for: .normal)
        scan.titleLabel?.font = Odin.font(Odin.body, .medium)
        scan.fill = Odin.Ink.primary
        scan.onTap = { [weak self] in
            guard let self else { return }
            typing ? connectTyped() : startScanning()
        }
        paste.onTap = { [weak self] in self?.pasteOrCancel() }
        typed.onTap = { [weak self] in
            guard let self else { return }
            show(typing: !typing)
        }
        address.onReturn = { [weak self] in self?.pairing.field.becomeFirstResponder() }
        pairing.onReturn = { [weak self] in self?.connectTyped() }
        hint.text = "Use Copy link in Phone access on your Mac."
        settings.onTap = { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
        settings.isHidden = true
        problem.accessibilityIdentifier = "pairing-error"
        connecting.text = "Connecting"
        close.reach = 8
        close.accessibilityIdentifier = "pairing-close"
        close.onTap = { [weak self] in self?.dismiss(animated: true) }
        view.addSubview(scroll)
        view.addSubview(close)
        for part in [heading, tailscale, scan, paste, typed, loader, connecting, problem, settings, address, pairing, hint] as [UIView] + numbers + steps { scroll.addSubview(part) }
        arrange()
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardMoved), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // As the app's first page there is nothing to go back to.
        close.isHidden = presentingViewController == nil
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Not when the camera covers it.
        if presentedViewController == nil { task?.cancel() }
        if isBeingDismissed { onClosed() }
    }

    /// Runs once this page, shown over the chat, has gone.
    var onClosed: () -> Void = {}
    override var canBecomeFirstResponder: Bool { presentingViewController != nil }
    override var keyCommands: [UIKeyCommand]? { presentingViewController == nil ? [] : [EscapeKey.command(#selector(closeKey))] }
    @objc private func closeKey() { dismiss(animated: true) }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let safe = view.safeAreaInsets
        scroll.frame = view.bounds
        let side = Odin.pt(36)
        close.frame = CGRect(x: safe.left + Odin.pt(14), y: safe.top + Odin.pt(10), width: side, height: side)

        let width = min(view.bounds.width - safe.left - safe.right - Odin.pt(24) * 2, Odin.pt(330))
        let x = (view.bounds.width - width) / 2, indent = Odin.pt(22)
        func height(_ label: UILabel, _ width: CGFloat) -> CGFloat {
            ceil(label.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        }
        var y: CGFloat = 0
        heading.frame = CGRect(x: x, y: y, width: width, height: height(heading, width))
        y = heading.frame.maxY + Odin.pt(26)
        if typing {
            for part in [address, pairing] {
                part.frame = CGRect(x: x, y: y, width: width, height: LabelledField.height)
                y = part.frame.maxY + Odin.pt(16)
            }
            // A problem takes the hint's place: further down the keyboard covers it.
            let note = problem.text == nil ? hint : problem
            hint.isHidden = note != hint
            note.frame = CGRect(x: x, y: y - Odin.pt(10), width: width, height: height(note, width))
            y = note.frame.maxY + Odin.pt(24)
        } else {
            for (number, step) in zip(numbers, steps) {
                number.sizeToFit()
                number.frame.origin = CGPoint(x: x, y: y)
                step.frame = CGRect(x: x + indent, y: y, width: width - indent, height: height(step, width - indent))
                y = step.frame.maxY + Odin.pt(14)
            }
            tailscale.sizeToFit()
            tailscale.frame = CGRect(x: x + indent, y: y - Odin.pt(10), width: tailscale.bounds.width, height: Odin.pt(26))
            y = tailscale.frame.maxY + Odin.pt(26)
        }

        let busy = task != nil, tall = Odin.pt(38)
        scan.isHidden = busy
        loader.isHidden = !busy
        connecting.isHidden = !busy
        scan.frame = CGRect(x: x, y: y, width: width, height: tall)
        connecting.sizeToFit()
        let dots = loader.intrinsicContentSize, gap = Odin.pt(9)
        let left = view.bounds.midX - (dots.width + gap + connecting.bounds.width) / 2
        loader.frame = CGRect(x: left, y: y + (tall - dots.height) / 2, width: dots.width, height: dots.height)
        connecting.frame.origin = CGPoint(x: left + dots.width + gap, y: y + (tall - connecting.bounds.height) / 2)
        y += tall + Odin.pt(6)
        paste.setTitle(busy ? "Cancel" : "Paste link", for: .normal)
        paste.isHidden = typing && !busy
        paste.frame = CGRect(x: x, y: y, width: width, height: tall)
        typed.isHidden = busy
        typed.frame = CGRect(x: x, y: typing ? y : paste.frame.maxY, width: width, height: tall)
        y = typed.frame.maxY + Odin.pt(10)

        // Centred without the problem, so saying it moves nothing.
        let below = max(safe.bottom, keyboard)
        let room = view.bounds.height - safe.top - below
        let offset = safe.top + max(Odin.pt(typing ? 16 : 56), (room - y) / 2 - Odin.pt(12))
        if problem.text != nil {
            if !typing {
                problem.frame = CGRect(x: x, y: y, width: width, height: height(problem, width))
                y = problem.frame.maxY
            }
            if !settings.isHidden {
                settings.frame = CGRect(x: x, y: y, width: width, height: tall)
                y = settings.frame.maxY
            }
        }
        for part in [heading, tailscale, scan, paste, typed, loader, connecting, problem, settings, address, pairing, hint] as [UIView] + numbers + steps {
            part.frame.origin.y += offset
        }
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.contentSize = CGSize(width: view.bounds.width, height: y + offset + below + Odin.pt(16))
    }

    // MARK: - Connecting

    private func say(_ words: String?, settings showsSettings: Bool = false) {
        problem.text = words
        problem.isHidden = words == nil
        settings.isHidden = !showsSettings
        view.setNeedsLayout()
        guard let words else { return }
        view.layoutIfNeeded()
        scroll.scrollRectToVisible((showsSettings ? settings : problem).frame, animated: true)
        UIAccessibility.post(notification: .announcement, argument: words)
    }

    private func startScanning() {
        say(nil)
        guard DataScannerViewController.isSupported else {
            return say("This device can’t scan codes. On your Mac choose Copy link, then Paste link here.")
        }
        Task {
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                return say("Diri can’t use the camera. Allow it in Settings, or paste the link from your Mac.", settings: true)
            }
            guard DataScannerViewController.isAvailable else {
                return say("The camera isn’t available right now. Paste the link from your Mac instead.")
            }
            let scanner = ScannerController()
            scanner.onScan = { [weak self] link in
                self?.dismiss(animated: true)
                self?.connect(link)
            }
            scanner.onFailure = { [weak self] in
                self?.dismiss(animated: true)
                self?.say("The camera stopped. Try again, or paste the link from your Mac.")
            }
            scanner.modalPresentationStyle = .fullScreen
            present(scanner, animated: true)
        }
    }

    private static let nothingToPaste = "There’s no pairing link to paste. On your Mac, choose Copy link under Phone access."

    private func pasteOrCancel() {
        if let task {
            task.cancel()
            self.task = nil
            return
        }
        // Copied on the Mac, it is on the phone's clipboard already.
        let given = CommandLine.arguments.firstIndex(of: "-clipboard").map { CommandLine.arguments[$0 + 1] } // the simulator can't ask to paste
        let has = UIPasteboard.general.hasStrings
        let words = (given ?? UIPasteboard.general.string)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let words else {
            // There is something, and the person told iOS not to share it.
            return say(has ? "iOS didn’t let Diri paste. Try again and choose Allow Paste." : Self.nothingToPaste)
        }
        guard DiriClient.Endpoint(enrolmentURL: words) != nil else {
            return say(Self.nothingToPaste)
        }
        connect(words)
    }

    /// The page for typing an address, in place of the steps. For a Mac whose
    /// link names another address than the one this device reaches it at.
    private func show(typing: Bool) {
        say(nil)
        self.typing = typing
        if !typing { view.endEditing(true) }
        let change = {
            self.arrange()
            self.view.layoutIfNeeded()
        }
        if UIAccessibility.isReduceMotionEnabled { change() }
        else { UIView.transition(with: scroll, duration: 0.2, options: [.transitionCrossDissolve, .allowUserInteraction], animations: change) }
        if typing { address.field.becomeFirstResponder() }
        UIAccessibility.post(notification: .screenChanged, argument: heading)
    }

    /// Which words the page has. Where they are is `viewDidLayoutSubviews`.
    private func arrange() {
        heading.text = typing ? "Enter address" : model.hasGateways ? "Connect another Mac" : "Connect your Mac"
        for part in [tailscale] as [UIView] + numbers + steps { part.isHidden = typing }
        for part in [address, pairing, hint] { part.isHidden = !typing }
        scan.setTitle(typing ? "Connect" : "Scan pairing code", for: .normal)
        scan.accessibilityIdentifier = typing ? "pairing-connect" : "pairing-scan"
        problem.textAlignment = typing ? .natural : .center
        typed.setTitle(typing ? "Back" : "Enter address", for: .normal)
        typed.accessibilityIdentifier = typing ? "pairing-back" : "pairing-address"
        view.setNeedsLayout()
    }

    private func connectTyped() {
        guard let link = DiriClient.Endpoint.enrolmentLink(address: address.text, code: pairing.text) else {
            return say(DiriClient.Endpoint.base(typed: address.text) == nil
                ? "An address looks like 100.64.0.1:7380."
                : "That isn’t a pairing link.")
        }
        view.endEditing(true)
        connect(link)
    }

    @objc private func keyboardMoved(_ note: Notification) {
        guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect, view.window != nil else { return }
        let covered = max(0, view.bounds.maxY - view.convert(frame, from: nil).minY)
        keyboard = covered > view.safeAreaInsets.bottom ? covered : 0
        view.setNeedsLayout()
        Odin.animate { self.view.layoutIfNeeded() }
    }

    private func connect(_ link: String) {
        guard task == nil else { return }
        say(nil)
        task = Task { [weak self, model] in
            do {
                try await model.connect(link: link)
                Haptics.play(.yes)
                self?.task = nil
                self?.onConnected()
            } catch {
                guard !Task.isCancelled else { return }
                self?.task = nil
                self?.say(PairingHelp.message(for: error))
            }
        }
    }
}

/// A line to type in, with what goes there above it.
private final class LabelledField: UIView, UITextFieldDelegate {
    let field = UITextField()
    var onReturn: () -> Void = {}
    var text: String { field.text ?? "" }

    private let label = UILabel(Odin.font(Odin.caption), Odin.Ink.muted)
    private let box = BorderedView()

    init(_ title: String, placeholder: String, returns: UIReturnKeyType, id: String) {
        super.init(frame: .zero)
        label.text = title
        label.isAccessibilityElement = false
        box.backgroundColor = Odin.Ink.field
        box.layer.cornerRadius = Odin.pt(10)
        field.attributedPlaceholder = NSAttributedString(string: placeholder, attributes: [.foregroundColor: Odin.Ink.muted])
        field.font = Odin.font(Odin.body)
        field.textColor = Odin.Ink.text
        field.tintColor = Odin.Ink.text
        field.keyboardType = .URL
        field.returnKeyType = returns
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.clearButtonMode = .whileEditing
        field.accessibilityLabel = title
        field.accessibilityIdentifier = id
        field.delegate = self
        addSubview(label)
        addSubview(box)
        addSubview(field)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    static var height: CGFloat { Odin.pt(22) + Odin.pt(40) }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = CGRect(x: 0, y: 0, width: bounds.width, height: Odin.pt(18))
        box.frame = CGRect(x: 0, y: Odin.pt(22), width: bounds.width, height: Odin.pt(40))
        field.frame = box.frame.insetBy(dx: Odin.pt(12), dy: 0)
    }

    func textFieldDidBeginEditing(_ textField: UITextField) { box.border = Odin.Ink.borderStrong }
    func textFieldDidEndEditing(_ textField: UITextField) { box.border = Odin.Ink.border }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        onReturn()
        return false
    }
}

/// Why connecting failed and what to do about it. Never the server's own
/// words: they can hold the link.
enum PairingHelp {
    static func message(for error: Error) -> String {
        switch error {
        case DiriClient.Failure.unauthorized:
            "That code no longer works. Scan the current code in Phone access on your Mac."
        case DiriClient.Failure.http(403, _):
            "This \(Device.name) uses another Tailscale account. Sign in with the same one as your Mac."
        case DiriClient.Failure.http(400, _):
            "That isn’t a pairing code from Diri. Use the one in Phone access on your Mac."
        case DiriClient.Failure.malformed:
            "Diri on your Mac and on this \(Device.name) don’t match. Update both, then scan again."
        default:
            "Couldn’t reach your Mac. Check that it’s awake with Diri open, and that Tailscale, or the VPN you use instead, is connected on both."
        }
    }
}

/// The camera, looking for the code on the Mac.
private final class ScannerController: UIViewController, DataScannerViewControllerDelegate {
    var onScan: (String) -> Void = { _ in }
    var onFailure: () -> Void = {}

    private let scanner = DataScannerViewController(
        recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced,
        recognizesMultipleItems: false, isGuidanceEnabled: false, isHighlightingEnabled: true
    )
    private let close = OdinButton(.close, 16, label: "Close")
    private let hint = UILabel(Odin.font(Odin.body, .medium), .white, lines: 0)
    private var done = false

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = .black
        scanner.delegate = self
        addChild(scanner)
        view.addSubview(scanner.view)
        scanner.didMove(toParent: self)
        hint.text = "Point at the code on your Mac"
        hint.textAlignment = .center
        // Over whatever the camera sees.
        hint.layer.shadowOpacity = 0.6
        hint.layer.shadowRadius = 6
        hint.layer.shadowOffset = .zero
        close.tintColor = .white
        close.fill = UIColor(white: 0, alpha: 0.45)
        close.reach = 8
        close.onTap = { [weak self] in self?.dismiss(animated: true) }
        view.addSubview(hint)
        view.addSubview(close)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        do { try scanner.startScanning() } catch { fail() }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        scanner.stopScanning()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let safe = view.safeAreaInsets, side = Odin.pt(36)
        scanner.view.frame = view.bounds
        close.frame = CGRect(x: safe.left + Odin.pt(14), y: safe.top + Odin.pt(10), width: side, height: side)
        let width = view.bounds.width - Odin.pt(24) * 2
        let height = ceil(hint.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        hint.frame = CGRect(x: Odin.pt(24), y: view.bounds.height - safe.bottom - Odin.pt(40) - height, width: width, height: height)
    }

    private func fail() {
        guard !done else { return }
        done = true
        onFailure()
    }

    func dataScanner(_ scanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) { fail() }

    func dataScanner(_ scanner: DataScannerViewController, didAdd added: [RecognizedItem], allItems: [RecognizedItem]) {
        guard !done else { return }
        for case let .barcode(code) in added {
            // Any other code in view is not ours.
            guard let link = code.payloadStringValue, DiriClient.Endpoint(enrolmentURL: link) != nil else { continue }
            done = true
            scanner.stopScanning()
            onScan(link)
            return
        }
    }
}

struct ConnectView: UIViewControllerRepresentable {
    let model: AppModel

    func makeUIViewController(context: Context) -> ConnectController {
        Odin.adopt(UIApplication.shared.preferredContentSizeCategory)
        return ConnectController(model: model)
    }

    func updateUIViewController(_ controller: ConnectController, context: Context) {}
}
