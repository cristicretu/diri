import UIKit

/// The desktop's spring: critically damped, so it is as quick as it can be
/// without overshooting. It has a mass, a stiffness and a damping, and takes
/// as long as those make it take from wherever it starts.
struct Spring: Equatable {
    static let mass: CGFloat = 1
    /// In radians a second.
    let frequency: CGFloat

    /// From rest, within a thousandth of the way there after `settling`
    /// seconds: the root of (1 + x)e⁻ˣ = 0.001 is 9.2334. It is how UIKit
    /// reads a duration with a damping ratio of 1, so nothing at rest moved
    /// differently when this replaced that.
    init(settling: TimeInterval) { frequency = 9.2334 / CGFloat(settling) }

    var stiffness: CGFloat { frequency * frequency * Self.mass }
    var damping: CGFloat { 2 * frequency * Self.mass }

    /// The speed something `distance` from its target starts with, in
    /// distances a second, as UIKit wants it. Negative is moving away. Any
    /// more than `frequency` and it would fly past the target.
    func start(_ velocity: CGFloat, distance: CGFloat) -> CGFloat {
        abs(distance) > 1 ? min(velocity / distance, frequency) : 0
    }

    @MainActor func animator(start: CGFloat = 0) -> UIViewPropertyAnimator {
        // The duration is ignored: these parameters have their own.
        UIViewPropertyAnimator(duration: 0, timingParameters: UISpringTimingParameters(
            mass: Self.mass, stiffness: stiffness, damping: damping, initialVelocity: CGVector(dx: start, dy: 0)
        ))
    }
}

/// How the sheet follows a finger: with it until the sidebar is fully shown,
/// then less and less, as a scroll view gives past its end.
struct SheetTravel: Equatable {
    /// `UIScrollView`'s.
    static let give: CGFloat = 0.55

    /// Where the sheet rests with the sidebar out.
    var reveal: CGFloat
    /// What is still in sight of it there. It gives less than this however
    /// far it is pulled, so it never leaves the screen.
    var room: CGFloat

    /// Where the sheet is for a finger that has taken it to `finger`.
    func position(finger: CGFloat) -> CGFloat {
        guard finger > reveal else { return max(0, finger) }
        guard room > 0 else { return reveal }
        return reveal + (1 - 1 / ((finger - reveal) * Self.give / room + 1)) * room
    }

    /// The other way round, so a sheet caught past its rest stays put.
    func finger(position: CGFloat) -> CGFloat {
        let over = position - reveal
        guard over > 0, room > over else { return min(max(0, position), reveal) }
        return reveal + over / (room - over) * room / Self.give
    }

    /// How fast the sheet moves under a finger moving at `velocity`: slower
    /// past its rest, and never enough to carry it off the screen from there.
    func velocity(finger velocity: CGFloat, at position: CGFloat, spring: Spring) -> CGFloat {
        let over = position - reveal
        guard over > 0 else { return velocity }
        guard room > over else { return 0 }
        let left = 1 - over / room
        return min(velocity * Self.give * left * left, spring.frequency * (room - over))
    }
}

/// Runs `step` once a frame for as long as it says there is more to do, and
/// costs nothing in between.
@MainActor
final class FrameStepper {
    /// The display link keeps its target, so it gets this instead.
    private final class Target: NSObject {
        weak var stepper: FrameStepper?
        @MainActor @objc func tick() { stepper?.tick() }
    }

    private let step: () -> Bool
    nonisolated(unsafe) private var link: CADisplayLink?

    init(step: @escaping () -> Bool) { self.step = step }

    deinit { link?.invalidate() }

    var isIdle: Bool { link?.isPaused ?? true }

    /// There is something to do from the next frame on.
    func wake() {
        if link == nil {
            let target = Target()
            target.stepper = self
            link = CADisplayLink(target: target, selector: #selector(Target.tick))
            link?.add(to: .main, forMode: .common)
        }
        link?.isPaused = false
    }

    func tick() {
        if !step() { link?.isPaused = true }
    }
}
