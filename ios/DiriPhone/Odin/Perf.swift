import os
import QuartzCore
import UIKit

/// Timings for measuring the chat. Off, and free, unless the app is launched
/// with `-perfLog YES`; then each measured call and each frame is written to
/// the unified log under `dev.dirijor.perf`, for `scripts/chat-perf.py`.
@MainActor
enum Perf {
    static let on = UserDefaults.standard.bool(forKey: "perfLog")
    private static let log = Logger(subsystem: "dev.dirijor.perf", category: "app")
    private static var frames: FrameClock?
    /// Whether the chat is being dragged or is gliding, to tell scrolling
    /// frames from the rest.
    static var moving: () -> Bool = { false }

    static func measure<T>(_ name: String, _ body: () -> T) -> T {
        guard on else { return body() }
        let start = CACurrentMediaTime()
        let value = body()
        note(name, (CACurrentMediaTime() - start) * 1000)
        return value
    }

    static func note(_ name: String, _ ms: Double) {
        guard on else { return }
        log.notice("\(name, privacy: .public) \(ms, format: .fixed(precision: 3), privacy: .public)")
    }

    /// Frame to frame times while a chat is on screen: a late frame is one
    /// the main thread held up.
    static func watchFrames(_ watching: Bool) {
        guard on else { return }
        if watching, frames == nil { frames = FrameClock() } else if !watching { frames?.stop(); frames = nil }
    }
}

@MainActor
private final class FrameClock: NSObject {
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0

    override init() {
        super.init()
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() { link?.invalidate() }

    @objc private func tick(_ link: CADisplayLink) {
        if last > 0 { Perf.note(Perf.moving() ? "scroll-frame" : "frame", (link.timestamp - last) * 1000) }
        last = link.timestamp
    }
}
