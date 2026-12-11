import SwiftUI
import UIKit

/// Odin's dictation control, in the microphone's place: cancel, how long and
/// how loud, done.
@MainActor
final class DictationPill: UIView {
    private let dictating: Dictating
    private let box = BorderedView(), bars = WaveView(), dot = UIView(), loader = LoaderView()
    private let cancel = OdinButton(.close, 12.5, label: "Cancel dictation"), done = OdinButton(.check, 14, label: "Insert dictation")
    private let time = UILabel(.monospacedDigitSystemFont(ofSize: 11.5 * Odin.scale, weight: .regular), Odin.Ink.muted)
    private let words = UILabel(Odin.font(12.5), Odin.Ink.secondary)
    private var clock: Timer?
    private static let red = UIColor(red: 0.93, green: 0.27, blue: 0.27, alpha: 1)

    init(_ dictating: Dictating) {
        self.dictating = dictating
        super.init(frame: .zero)
        addSubview(box)
        cancel.reach = 6
        done.reach = 6
        done.tintColor = Odin.Ink.onPrimary
        cancel.accessibilityIdentifier = "dictation-cancel"
        done.accessibilityIdentifier = "dictation-done"
        words.adjustsFontSizeToFitWidth = true
        words.minimumScaleFactor = 0.8
        time.accessibilityIdentifier = "dictation-time"
        for view in [dot, time, bars, words, cancel, done, loader] as [UIView] { box.addSubview(view) }
        cancel.onTap = { [weak self] in Haptics.play(.light); self?.dictating.cancel() }
        done.onTap = { [weak self] in self?.dictating.finish() }
        words.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(openSettings)))
        show()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// Call when the state changed.
    func show() {
        let state = dictating.state
        var failure: String?
        if case let .failed(reason, inSettings) = state {
            failure = reason
            words.isUserInteractionEnabled = inSettings
            words.accessibilityTraits = inSettings ? .button : .staticText
        }
        let listening = state == .listening, waiting = state == .starting || state == .finishing
        box.backgroundColor = failure == nil ? Odin.Ink.hover : Self.red.withAlphaComponent(0.12)
        box.border = failure == nil ? Odin.Ink.border : Self.red.withAlphaComponent(0.35)
        for view in [dot, time, bars] as [UIView] { view.isHidden = !listening && state != .starting }
        dot.backgroundColor = listening ? Self.red : Odin.Ink.muted
        words.isHidden = failure == nil && state != .finishing
        words.text = failure ?? "Transcribing…"
        words.textColor = failure == nil ? Odin.Ink.muted : Odin.Ink.text
        done.isHidden = failure != nil
        done.fill = waiting ? Odin.Ink.active : Odin.Ink.primary
        done.imageView?.alpha = waiting ? 0 : 1
        done.isUserInteractionEnabled = !waiting
        loader.isHidden = !waiting
        if state == .starting { bars.clear() }
        clock?.invalidate()
        clock = listening ? .scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        } : nil
        tick()
        setNeedsLayout()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { clock?.invalidate() } else if dictating.state == .listening { show() }
    }

    private func tick() {
        let seconds = dictating.since.map { max(0, Int(Date.now.timeIntervalSince($0))) } ?? 0
        let text = "\(seconds / 60):" + String(format: "%02d", seconds % 60)
        if time.text != text { time.text = text; setNeedsLayout() }
        if dictating.state == .listening { bars.add(CGFloat(dictating.level())) }
    }

    @objc private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }

    /// The width it wants; it makes do with less by drawing fewer bars.
    var fit: CGFloat {
        if case .failed = dictating.state { return Odin.pt(2 + 28 + 6 + 14) + ceil(words.intrinsicContentSize.width) }
        return Odin.pt(2 + 28 + 8 + 8 + 6 + 8 + 96 + 8 + 28 + 2) + ceil(time.intrinsicContentSize.width)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        box.frame = bounds
        box.layer.cornerRadius = bounds.height / 2
        let pad = Odin.pt(2), side = bounds.height - pad * 2, middle = bounds.midY
        cancel.frame = CGRect(x: pad, y: pad, width: side, height: side)
        done.frame = CGRect(x: bounds.width - pad - side, y: pad, width: side, height: side)
        loader.bounds.size = loader.intrinsicContentSize
        loader.center = done.center
        var x = cancel.frame.maxX + Odin.pt(8)
        let end = (done.isHidden ? bounds.width - Odin.pt(14) : done.frame.minX - Odin.pt(8))
        words.frame = CGRect(x: x - Odin.pt(2), y: 0, width: max(0, end - x + Odin.pt(2)), height: bounds.height)
        let round = Odin.pt(8)
        dot.frame = CGRect(x: x, y: middle - round / 2, width: round, height: round)
        dot.layer.cornerRadius = round / 2
        x = dot.frame.maxX + Odin.pt(6)
        time.sizeToFit()
        time.frame.origin = CGPoint(x: x, y: middle - time.bounds.height / 2)
        x = time.frame.maxX + Odin.pt(8)
        bars.frame = CGRect(x: x, y: middle - Odin.pt(8), width: max(0, end - x), height: Odin.pt(16))
    }
}

/// How loud it has been, newest on the right.
private final class WaveView: UIView {
    private var levels: [CGFloat] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentMode = .redraw
        isUserInteractionEnabled = false
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func clear() { levels = []; setNeedsDisplay() }

    func add(_ level: CGFloat) {
        levels.append(min(max(level, 0), 1))
        if levels.count > 48 { levels.removeFirst(levels.count - 48) }
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        let width = Odin.pt(2), step = Odin.pt(4), least = Odin.pt(3)
        for index in 0 ..< Int((bounds.width + step - width) / step) {
            let level = index < levels.count ? levels[levels.count - 1 - index] : 0
            let height = least + (bounds.height - least) * level
            let bar = CGRect(x: bounds.width - width - CGFloat(index) * step, y: (bounds.height - height) / 2, width: width, height: height)
            Odin.Ink.text.withAlphaComponent(0.3 + level * 0.55).setFill()
            UIBezierPath(roundedRect: bar, cornerRadius: width / 2).fill()
        }
    }
}

/// The same pill under a terminal's message field.
struct DictationBar: UIViewRepresentable {
    let dictating: Dictating

    func makeUIView(context: Context) -> DictationPill {
        let pill = DictationPill(dictating)
        // Terminals are dark whatever the phone is.
        pill.overrideUserInterfaceStyle = .dark
        return pill
    }

    func updateUIView(_ pill: DictationPill, context: Context) {
        _ = dictating.state
        pill.show()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: DictationPill, context: Context) -> CGSize? {
        CGSize(width: min(uiView.fit, proposal.width ?? .infinity), height: Odin.pt(32))
    }
}
