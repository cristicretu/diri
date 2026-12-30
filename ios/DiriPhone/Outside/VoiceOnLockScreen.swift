import ActivityKit
import Foundation

/// Keeps the Lock Screen's voice mode in step with `VoiceDriver`. The app runs
/// in the background while voice mode listens or speaks, so it does this
/// itself.
@MainActor
final class VoiceOnLockScreen {
    private var activity: Activity<VoiceActivity>?
    private var shown: VoiceActivity.ContentState?
    private var beat: Task<Void, Never>?
    /// One change at a time, in order: a late one must not undo a newer one.
    private var last: Task<Void, Never>?

    /// How long it is believed without word from the app. If iOS ends the
    /// app, the Lock Screen would otherwise go on saying "Listening".
    nonisolated static let believed: TimeInterval = 150
    nonisolated static let beatEvery: Duration = .seconds(60)

    /// Nil ends it.
    func show(_ state: VoiceActivity.ContentState?, sessionID: String) {
        guard state != shown else { return }
        shown = state
        guard let state else { return end() }
        if let activity {
            update(activity, state)
        } else if ActivityAuthorizationInfo().areActivitiesEnabled {
            let left = Activity<VoiceActivity>.activities.map(\.id)
            activity = try? Activity.request(attributes: VoiceActivity(sessionID: sessionID), content: Self.content(state))
            // One left by an earlier run of the app.
            Task { for old in Activity<VoiceActivity>.activities where left.contains(old.id) { await old.end(nil, dismissalPolicy: .immediate) } }
        }
        keepBeating()
    }

    func settled() async { await last?.value }

    static func content(_ state: VoiceActivity.ContentState, now: Date = .now) -> ActivityContent<VoiceActivity.ContentState> {
        // Paused, the app is asleep and can't vouch for anything, but paused
        // it stays.
        ActivityContent(state: state, staleDate: state.phase == .paused ? nil : now.addingTimeInterval(believed))
    }

    private func update(_ activity: Activity<VoiceActivity>, _ state: VoiceActivity.ContentState) {
        nonisolated(unsafe) let activity = activity // ActivityKit's own, safe from any thread
        let content = Self.content(state), before = last
        last = Task {
            await before?.value
            await activity.update(content)
        }
    }

    private func keepBeating() {
        beat?.cancel()
        beat = nil
        guard let shown, shown.phase != .paused, activity != nil else { return }
        beat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.beatEvery)
                guard !Task.isCancelled, let self, let activity = self.activity, let state = self.shown else { return }
                self.update(activity, state)
            }
        }
    }

    private func end() {
        beat?.cancel()
        beat = nil
        guard let activity else { return }
        self.activity = nil
        nonisolated(unsafe) let ending = activity
        let before = last
        last = Task {
            await before?.value
            await ending.end(nil, dismissalPolicy: .immediate)
        }
    }
}

extension VoiceActivity.ContentState {
    /// Nil while voice mode is off.
    init?(_ mode: VoiceMode, line: String, agent: String, title: String) {
        let phase: Phase, words: String
        switch mode.phase {
        case .off: return nil
        // The driver's line is what was heard, once something was.
        case .listening: (phase, words) = (.listening, mode.heard.isEmpty ? line : "Listening")
        case .sending: (phase, words) = (.sending, line)
        case .waiting: (phase, words) = (.working, mode.online ? "\(agent) is working" : line)
        case .speaking: (phase, words) = (.reading, line)
        case .paused: (phase, words) = (.paused, "Paused")
        }
        self.init(phase: phase, line: words, title: title)
    }
}
