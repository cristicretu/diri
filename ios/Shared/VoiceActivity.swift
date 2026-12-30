import ActivityKit
import AppIntents
import Foundation

/// Voice mode on the Lock Screen and in the Dynamic Island. Only the app
/// changes it: nothing is pushed.
struct VoiceActivity: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        enum Phase: String, Codable, Hashable { case listening, sending, working, reading, paused }

        var phase: Phase
        /// What it is doing. Never what was said or answered: the Lock Screen
        /// shows this to anyone.
        var line: String
        var title: String
    }

    var sessionID: String
}

/// The buttons. iOS runs them in the app's process, which sets `handle` while
/// voice mode is on.
@MainActor
enum VoiceControl {
    enum Command: Sendable { case pause, resume, end }

    static var handle: ((Command, String) async -> Void)?

    static func run(_ command: Command, _ sessionID: String) async {
        if let handle { return await handle(command, sessionID) }
        // The app was ended meanwhile, and voice mode with it.
        await clear()
    }

    /// Takes away what an earlier run of the app left behind.
    static func clear() async {
        for activity in Activity<VoiceActivity>.activities { await activity.end(nil, dismissalPolicy: .immediate) }
    }
}

struct PauseVoice: LiveActivityIntent {
    static let title: LocalizedStringResource = "Pause voice mode"
    static let isDiscoverable = false

    @Parameter(title: "Chat") var sessionID: String

    init() {}
    init(_ sessionID: String) { self.sessionID = sessionID }

    func perform() async throws -> some IntentResult {
        await VoiceControl.run(.pause, sessionID)
        return .result()
    }
}

/// Opening the microphone from the Lock Screen takes this kind of intent.
/// Before iOS 18 there is none, and the button opens the app instead.
@available(iOS 18.0, *)
struct ResumeVoice: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Resume voice mode"
    static let isDiscoverable = false

    @Parameter(title: "Chat") var sessionID: String

    init() {}
    init(_ sessionID: String) { self.sessionID = sessionID }

    func perform() async throws -> some IntentResult {
        await VoiceControl.run(.resume, sessionID)
        return .result()
    }
}

struct EndVoice: LiveActivityIntent {
    static let title: LocalizedStringResource = "End voice mode"
    static let isDiscoverable = false

    @Parameter(title: "Chat") var sessionID: String

    init() {}
    init(_ sessionID: String) { self.sessionID = sessionID }

    func perform() async throws -> some IntentResult {
        await VoiceControl.run(.end, sessionID)
        return .result()
    }
}
