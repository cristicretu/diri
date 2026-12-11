import OSLog
import UIKit

/// What the phone says to the hand. Each kind of moment has one feel, so it
/// can be told apart without looking, and one action never taps twice. The
/// phone's own haptics setting turns all of it off.
@MainActor
enum Haptics {
    enum Moment: String {
        /// The sidebar comes out, and goes back under the chat.
        case open, close
        /// A folder folds, a step opens, one choice of several is picked.
        case pick
        /// A small thing landed: copied, attached, settled, put back.
        case light
        /// A message leaves: a touch, then a lift.
        case send
        /// An agent was stopped, or a request denied.
        case stop
        /// A request was allowed or a question answered.
        case yes
        /// The agent in the open chat wants something.
        case asks
        /// The agent in the open chat finished.
        case done
        /// Something asked for did not happen.
        case refused
        /// A key above the keyboard.
        case key
    }

    private static let soft = UIImpactFeedbackGenerator(style: .soft)
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let rigid = UIImpactFeedbackGenerator(style: .rigid)
    private static let picked = UISelectionFeedbackGenerator()
    private static let notice = UINotificationFeedbackGenerator()

    /// Wakes the motor, so the first tap of a drag is not late.
    static func prepare() {
        soft.prepare()
        light.prepare()
    }

    static func play(_ moment: Moment) {
        #if DEBUG
        // The simulator has no motor; this is how a test run is checked.
        Logger(subsystem: "dev.dirijor.ios", category: "haptics").notice("haptic \(moment.rawValue, privacy: .public)")
        #endif
        switch moment {
        case .open: light.impactOccurred(intensity: 0.7)
        case .close: soft.impactOccurred(intensity: 0.8)
        case .pick: picked.selectionChanged()
        case .light: light.impactOccurred(intensity: 0.6)
        case .send:
            soft.impactOccurred(intensity: 0.5)
            light.prepare()
            Task {
                try? await Task.sleep(for: .milliseconds(70))
                light.impactOccurred(intensity: 0.9)
            }
        case .stop: rigid.impactOccurred(intensity: 0.8)
        case .yes: notice.notificationOccurred(.success)
        case .asks: notice.notificationOccurred(.warning)
        case .done: soft.impactOccurred(intensity: 0.7)
        case .refused: notice.notificationOccurred(.error)
        case .key: soft.impactOccurred(intensity: 0.6)
        }
    }
}
