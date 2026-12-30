import UIKit

/// A sent message, written again. Sending it puts it in the old one's place.
@MainActor
final class EditMessageController: UIViewController {
    var onClosed: () -> Void = {}
    private let header = SheetHeader("Edit message", close: "Cancel")
    private let composer = ComposerView(kind: .new)
    private let message: ChatMessage
    private let save: (String, [String]) async throws -> Void

    /// `load` reads the pictures the message already has.
    init(_ message: ChatMessage, canAttach: Bool, load: @escaping (String) async -> UIImage?, upload: @escaping (Data) async throws -> String,
         save: @escaping (String, [String]) async throws -> Void) {
        (self.message, self.save) = (message, save)
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .pageSheet
        composer.canAttach = canAttach
        composer.upload = upload
        composer.carry(message.attachments ?? [], load: load)
        sheetPresentationController?.detents = [.custom { [weak self] in min($0.maximumDetentValue, self?.fitting ?? 0) }]
        sheetPresentationController?.prefersGrabberVisible = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = Odin.Ink.surface1
        view.accessibilityIdentifier = "edit-message"
        header.onClose = { [weak self] in self?.dismiss(animated: true) }
        composer.permissionButton.isHidden = true
        composer.modelButton.isHidden = true
        composer.placeholder = "Message..."
        composer.presenter = self
        let (quotes, _, typed) = Quotes.split(message.text)
        composer.quotes = quotes
        composer.text = typed
        // Changes are not lost to a swipe.
        composer.onEdit = { [weak self] in self?.isModalInPresentation = $0 != typed }
        composer.onResize = { [weak self] in self?.grow() }
        composer.onSend = { [weak self] _ in self?.send() }
        view.addSubview(header)
        view.addSubview(composer)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        composer.focus()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil { onClosed() }
    }

    override var keyCommands: [UIKeyCommand]? { [EscapeKey.command(#selector(closeKey))] }
    @objc private func closeKey() { dismiss(animated: true) }

    private func send() {
        let files = composer.attachments
        let words = Quotes.compose(composer.quotes, composer.text, attachments: !files.isEmpty)
        composer.busy = true
        Task {
            do {
                try await save(words, files)
                Haptics.play(.send)
                dismiss(animated: true)
            } catch {
                composer.busy = false
                say(error)
            }
        }
    }

    private var column: CGFloat { max(0, min(Odin.pt(640), (view.window?.bounds.width ?? view.bounds.width) - Odin.pt(15) * 2)) }
    private var fitting: CGFloat { SheetHeader.height + Odin.pt(15) + composer.height(column) + Odin.pt(12) }

    private func grow() {
        sheetPresentationController?.animateChanges { sheetPresentationController?.invalidateDetents() }
        view.setNeedsLayout()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        header.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: SheetHeader.height)
        let width = min(column, view.bounds.width - Odin.pt(15) * 2)
        composer.frame = CGRect(x: (view.bounds.width - width) / 2, y: header.frame.maxY + Odin.pt(15), width: width, height: composer.height(width))
    }
}
