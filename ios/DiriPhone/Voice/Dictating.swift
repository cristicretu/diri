import AVFoundation
import Observation
import UIKit

/// The message while someone speaks into it. What was there stays in front,
/// and an edit made by hand is kept: only words heard after it are added.
struct DictatedDraft: Equatable {
    /// The message before the microphone opened.
    let before: String
    private var base: String
    private var heard = ""
    /// How much of what was heard is already part of `base`.
    private var taken = 0
    private(set) var text: String

    init(_ text: String) {
        before = text
        base = text
        self.text = text
    }

    mutating func hear(_ transcript: String) {
        heard = transcript
        let new = transcript.dropFirst(taken).drop { $0.isWhitespace }
        let apart = base.isEmpty || new.isEmpty || base.last?.isWhitespace == true
        text = base + (apart ? "" : " ") + new
    }

    mutating func edited(_ words: String) {
        guard words != text else { return }
        text = words
        base = words
        taken = heard.count
    }
}

/// Speech to text for a message field. Nothing is sent and nothing is read
/// back: the words land in the field, to be changed or sent by hand.
@MainActor
@Observable
final class Dictating {
    enum State: Equatable { case off, starting, listening, finishing, failed(String, inSettings: Bool) }

    private(set) var state = State.off { didSet { if state != oldValue { onState(state) } } }
    private(set) var since: Date?
    @ObservationIgnored var onText: (String) -> Void = { _ in }
    @ObservationIgnored var onState: (State) -> Void = { _ in }
    /// The loudest moment since it was last asked for, 0…1.
    @ObservationIgnored private var loudest: Float = 0
    @ObservationIgnored private var draft = DictatedDraft("")
    @ObservationIgnored private let dictation = Dictation()
    /// Moves with every start and stop, so a late answer finds it is late.
    @ObservationIgnored private var turn = 0
    @ObservationIgnored private var watchers: [NSObjectProtocol] = []

    /// There is one microphone.
    private static weak var current: Dictating?

    var isOn: Bool { state == .starting || state == .listening || state == .finishing }

    func start(from text: String) {
        guard !isOn else { return }
        Self.current?.stop()
        Self.current = self
        turn += 1
        let turn = turn
        draft = DictatedDraft(text)
        loudest = 0
        state = .starting
        Haptics.play(.light)
        dictation.onLevel = { [weak self] level in
            Task { @MainActor in self?.loudest = max(self?.loudest ?? 0, level) }
        }
        Task {
            do {
                guard await Dictation.requestPermissions(needsMicrophone: !Dictation.isScripted) else { throw Dictation.Failure.notAuthorized }
                guard turn == self.turn else { return }
                if !Dictation.isScripted {
                    let audio = AVAudioSession.sharedInstance()
                    try audio.setCategory(.record, options: .allowBluetoothHFP)
                    try audio.setActive(true)
                    try dictation.startEngine()
                }
                try await dictation.begin { [weak self] in self?.hear($0, turn) } onError: { [weak self] in self?.fail($0, turn) }
                guard turn == self.turn else { return dictation.cancel() }
                since = .now
                state = .listening
                watch()
            } catch Dictation.Failure.notAuthorized {
                fail("Microphone is off in Settings", turn, inSettings: true)
            } catch {
                fail(error.localizedDescription, turn)
            }
        }
    }

    /// The person typed while speaking.
    func edited(_ text: String) {
        if isOn { draft.edited(text) }
    }

    /// Keeps the words, waiting a moment for the last of them.
    func finish() {
        guard state == .listening else { return cancel() }
        turn += 1
        let turn = turn
        state = .finishing
        Haptics.play(.light)
        Task {
            let text = await dictation.end()
            guard turn == self.turn, state == .finishing else { return }
            if !text.isEmpty { draft.hear(text); onText(draft.text) }
            close()
        }
        Task {
            try? await Task.sleep(for: .seconds(2))
            if turn == self.turn, state == .finishing { close() }
        }
    }

    /// Keeps the words as they are now: the message is being sent, the screen
    /// closes, or a call comes in.
    func stop() {
        if state != .off { close() }
    }

    /// Puts the message back as it was. A failure is only dismissed.
    func cancel() {
        guard state != .off else { return }
        if isOn { onText(draft.before) }
        close()
    }

    func level() -> Float {
        defer { loudest = 0 }
        if Dictation.isScripted, let since {
            let time = Date.now.timeIntervalSince(since)
            return Float(abs(sin(time * 5.3) * sin(time * 1.7)))
        }
        return loudest
    }

    private func hear(_ text: String, _ turn: Int) {
        guard turn == self.turn, state == .listening || state == .starting else { return }
        draft.hear(text)
        onText(draft.text)
    }

    private func fail(_ reason: String, _ turn: Int, inSettings: Bool = false) {
        guard turn == self.turn, isOn else { return }
        close()
        Haptics.play(.refused)
        state = .failed(reason, inSettings: inSettings)
    }

    private func close() {
        turn += 1
        dictation.stopEngine()
        since = nil
        watchers.forEach(NotificationCenter.default.removeObserver)
        watchers = []
        if !Dictation.isScripted, Self.current === self {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        if Self.current === self { Self.current = nil }
        state = .off
    }

    private func watch() {
        watchers = [AVAudioSession.interruptionNotification, UIApplication.didEnterBackgroundNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stop() }
            }
        }
    }
}
