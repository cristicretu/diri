import SwiftUI
import UIKit

/// diri in another app's share sheet.
final class ShareController: UIViewController {
    private let model = ShareModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(Tokens.Ink.background)
        // Swiping the sheet away would lose what was typed without a word.
        isModalInPresentation = true
        let host = UIHostingController(rootView: ShareSheet(model: model) { [weak self] in self?.close(discarding: $0) })
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.view.backgroundColor = .clear
        view.addSubview(host.view)
        host.didMove(toParent: self)
        let items = (extensionContext?.inputItems ?? []).compactMap { $0 as? NSExtensionItem }
        Task { [model] in await model.open { box, key in await SharedReader.read(items, box: box, key: key) } }
    }

    private func close(discarding: Bool) {
        guard discarding else {
            extensionContext?.completeRequest(returningItems: nil)
            return
        }
        model.discard()
        extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
    }
}
