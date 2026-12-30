import SwiftUI

/// How the Mac's sidebar draws a pull request (`row_pr.odin`).
@MainActor
extension PullRequestMark {
    static let merged = UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 0xA7 / 255, green: 0x8B / 255, blue: 0xFA / 255, alpha: 1)
        : UIColor(red: 0x82 / 255, green: 0x50 / 255, blue: 0xDF / 255, alpha: 1)
    }

    var tint: UIColor {
        if state == .merged { return Self.merged }
        if state == .closed { return Odin.Ink.muted }
        if checks == .failing || review == .changesRequested { return Odin.Ink.failed }
        if checks == .pending { return Odin.Ink.waiting }
        if checks == .passing || review == .approved { return Odin.Ink.running }
        return Odin.Ink.muted
    }

    /// The trunk with a commit at each end, and the branch that came in from the right.
    static var mergedImage: UIImage {
        let side = Odin.pt(14)
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { context in
            let cg = context.cgContext, unit = side / 14
            cg.translateBy(x: side / 2, y: side / 2)
            cg.scaleBy(x: unit, y: unit)
            let top = CGPoint(x: -3.6, y: -4.3), bottom = CGPoint(x: -3.6, y: 4.3), tip = CGPoint(x: 3.8, y: 1.2)
            cg.setLineWidth(1.4)
            cg.move(to: top)
            cg.addLine(to: bottom)
            cg.move(to: tip)
            cg.addCurve(to: top, control1: CGPoint(x: 0.2, y: 1.2), control2: CGPoint(x: -3.6, y: 0.2))
            cg.strokePath()
            for dot in [top, bottom, tip] { cg.fillEllipse(in: CGRect(x: dot.x - 2.2, y: dot.y - 2.2, width: 4.4, height: 4.4)) }
        }.withRenderingMode(.alwaysTemplate)
    }
}

private struct AskAgentKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable (String) -> Void)? = nil
}

extension EnvironmentValues {
    /// Closes the pages over the chat and puts these words in its message box.
    var askAgent: (@MainActor @Sendable (String) -> Void)? {
        get { self[AskAgentKey.self] }
        set { self[AskAgentKey.self] = newValue }
    }
}
