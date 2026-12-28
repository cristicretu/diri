import UIKit

/// The terminal's text on a page of its own, to select and copy from.
@MainActor
final class TerminalTextController: UIViewController {
    private let text: String
    private let field = UITextView()

    static func page(_ text: String) -> UIViewController {
        let page = UINavigationController(rootViewController: TerminalTextController(text))
        page.overrideUserInterfaceStyle = .dark // as the terminal
        return page
    }

    private init(_ text: String) {
        self.text = text
        super.init(nibName: nil, bundle: nil)
        title = "Select text"
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        field.isEditable = false
        field.alwaysBounceVertical = true
        field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        field.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 24, right: 12)
        field.text = text
        field.accessibilityIdentifier = "terminal-select"
        field.frame = view.bounds
        field.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(field)
    }

    private var placed = false

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard !placed, field.bounds.height > 0 else { return }
        placed = true
        field.scrollRangeToVisible(NSRange(location: (text as NSString).length, length: 0)) // the newest lines, as in the terminal
    }
}
