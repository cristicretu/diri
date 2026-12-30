import AVFoundation
import MediaPlayer
import Network
import UIKit

/// Runs `VoiceMode` for one chat: turns what happens (words heard, the agent's
/// turns, calls, the network) into its events, and carries out the effects it
/// returns, in order. All decisions are the reducer's; this only does as told.
@MainActor
final class VoiceDriver {
    private(set) var mode = VoiceMode()
    /// The words being read aloud, while they are.
    private(set) var reading: String?
    /// The state changed; show it.
    var onChange: () -> Void = {}
    /// The chat's draft changed; show it.
    var onDraft: () -> Void = {}
    var onError: (String) -> Void = { _ in }

    var isOn: Bool { mode.phase != .off }

    /// Seconds a stubbed reading lasts when dictation is scripted (UI tests).
    static let testSpeech: Double = {
        #if DEBUG
        if let value = ProcessInfo.processInfo.environment["DIRI_VOICE_TEST_SPEECH_SECONDS"], let seconds = Double(value) {
            return seconds
        }
        #endif
        return 2
    }()

    /// Silence after speech that ends an utterance; people pause mid-thought.
    nonisolated static let silenceToSend: Duration = .milliseconds(2500)
    /// Mic level that counts as still talking while the recogniser catches up.
    nonisolated static let speakingLevel: Float = 0.35
    /// Loud audio may hold the send only this long past the last new words.
    nonisolated static let loudHold: Duration = .seconds(3)

    private let sessionID: String
    private unowned let model: AppModel
    private let store: ChatStore
    private let dictation = Dictation()
    private let synthesizer = AVSpeechSynthesizer()
    private let speech = SpeechDelegate()
    /// Message ids voice mode gave the outbox, by the reducer's id.
    private var outboxIDs: [Int: String] = [:]
    private let idPrefix = "voice-" + UUID().uuidString.prefix(8)
    private var queue: [VoiceMode.Event] = []
    private var running = false
    private var silenceTask: Task<Void, Never>?
    private var speechTask: Task<Void, Never>?
    private var utteranceEpochs: [ObjectIdentifier: Int] = [:]
    private var lastHeardChange = ContinuousClock.now
    private var lastLoud = ContinuousClock.now
    private var watchers: [NSObjectProtocol] = []
    private var path: NWPathMonitor?
    private var seen = Facts()
    private var starting = false
    private let lockScreen = VoiceOnLockScreen()
    /// Paused with the Lock Screen's button. It stays paused when a call ends
    /// or the app opens, until someone says to go on.
    private(set) var pausedByHand = false

    init(sessionID: String, model: AppModel, store: ChatStore) {
        self.sessionID = sessionID
        self.model = model
        self.store = store
        synthesizer.delegate = speech
        speech.onFinish = { [weak self] id in
            guard let self, let epoch = self.utteranceEpochs.removeValue(forKey: id) else { return }
            self.post(.spoken(epoch: epoch))
        }
        speech.onCancel = { [weak self] id in self?.utteranceEpochs[id] = nil }
        dictation.onLevel = { [weak self] value in
            Task { @MainActor in
                guard let self, value >= Self.speakingLevel else { return }
                self.lastLoud = .now
            }
        }
    }

    // MARK: - On and off

    func toggle(session: SessionRecord?, entries: [ChatStore.Entry]) {
        if isOn { post(.turnOff) } else { turnOn(session: session, entries: entries) }
    }

    private func turnOn(session: SessionRecord?, entries: [ChatStore.Entry]) {
        guard !starting else { return }
        starting = true
        Task {
            defer { starting = false }
            // A scripted transcript uses neither the microphone nor the recogniser.
            let allowed = Dictation.testTranscript != nil ? true : await Dictation.requestPermissions(needsMicrophone: !Dictation.isScripted)
            guard allowed else {
                onError(Dictation.Failure.notAuthorized.localizedDescription)
                return
            }
            seen = Facts(session, entries, agent: agentName(session))
            texts = seen.texts
            watch()
            post(.turnOn(chat: sessionID, working: seen.working, prompt: seen.prompt, lastTurn: seen.turn ?? ""))
        }
    }

    /// The chat is no longer on screen.
    func leave() {
        if isOn { post(.switchedChat("")) }
    }

    func tap() { post(.tap) }

    // MARK: - From the Lock Screen

    /// The buttons there are events voice mode already has: a pause is what a
    /// call does to it, and going on is what follows one.
    func control(_ command: VoiceControl.Command) {
        switch command {
        case .pause:
            guard isOn, mode.phase != .paused else { return }
            post(.interrupted)
            pausedByHand = mode.phase == .paused
        case .resume:
            guard mode.phase == .paused else { return }
            pausedByHand = false
            post(.interruptionEnded)
        case .end: post(.turnOff)
        }
    }

    private func controls(_ on: Bool) {
        guard on else { VoiceControl.handle = nil; return }
        VoiceControl.handle = { [weak self, sessionID] command, id in
            guard let self, id == sessionID, self.isOn else { return await VoiceControl.clear() }
            self.control(command)
            // Pausing puts the app to sleep; the Lock Screen has to hear of it first.
            await self.lockScreen.settled()
        }
    }

    // MARK: - Events

    func post(_ event: VoiceMode.Event) {
        queue.append(event)
        guard !running else { return }
        running = true
        while !queue.isEmpty {
            let effects = mode.handle(queue.removeFirst())
            for effect in effects { run(effect) }
        }
        running = false
        if mode.phase == .off { unwatch() }
        if mode.phase != .paused { pausedByHand = false }
        nowPlaying()
        let session = model.session(sessionID), agent = agentName(session)
        lockScreen.show(.init(mode, line: line(agent: agent), agent: agent, title: session?.displayTitle ?? "Voice mode"), sessionID: sessionID)
        onChange()
    }

    /// Facts about the chat that voice mode follows, compared from one look to the next.
    private struct Facts {
        var working = false
        var prompt: VoiceMode.Prompt?
        /// The last finished reply: its key and what to read of it.
        var turn: String?
        var reply = ""
        /// Each agent message's text when it was last looked at.
        var texts: [String: String] = [:]

        init() {}

        @MainActor
        init(_ session: SessionRecord?, _ entries: [ChatStore.Entry], agent: String) {
            working = session?.attention == .working
            prompt = session.flatMap { VoiceText.prompt(of: $0, agent: agent) }
            for entry in entries where !entry.message.isUser { texts[entry.id] = entry.message.text }
            if let last = entries.last, !last.message.isUser, !last.message.isStreaming {
                turn = "\(last.id):\(last.message.text.count)"
                reply = last.message.text
            }
        }
    }

    /// What each agent message said when it was last read or skipped.
    private var texts: [String: String] = [:]

    /// Called whenever the chat or its session changes.
    func observe(_ session: SessionRecord?, _ entries: [ChatStore.Entry], _ outbox: [ChatStore.Outgoing]) {
        guard isOn else { return }
        let now = Facts(session, entries, agent: agentName(session))
        let chat = sessionID
        if let pending = mode.pending, let id = outboxIDs[pending] {
            if let item = outbox.first(where: { $0.id == id }) {
                switch item.state {
                case .refused, .uncertain: post(.notDelivered(pending))
                case .sending, .sent, .waiting: break
                }
            } else {
                post(.delivered(pending))
            }
        }
        if now.working, !seen.working { post(.turnStarted(chat: chat)) }
        if now.prompt != seen.prompt {
            if let prompt = now.prompt { post(.asked(chat: chat, prompt)) } else { post(.askClosed(chat: chat)) }
        }
        // Compared with the last turn voice mode took, not the last look: a reply can finish
        // while the session still says working, and is read once it stops. Waits for its
        // own message to be delivered first, so the reply is never taken for an earlier one.
        if let turn = now.turn, turn != mode.lastTurn, !now.working, now.prompt == nil, mode.pending == nil,
           let last = entries.last {
            // A reply that carried on after an approval: read only what is new.
            let before = texts[last.id] ?? ""
            let fresh = last.message.text.hasPrefix(before) ? String(last.message.text.dropFirst(before.count)) : last.message.text
            texts[last.id] = last.message.text
            post(.turnFinished(chat: chat, turn: turn, reply: VoiceText.summary(fresh)))
        }
        seen = now
    }

    // MARK: - Effects

    private var scripted: Bool { Dictation.isScripted }

    private func run(_ effect: VoiceMode.Effect) {
        switch effect {
        case .sessionOn:
            guard !scripted else { return }
            do {
                let audio = AVAudioSession.sharedInstance()
                if audio.category != .playAndRecord {
                    try audio.setCategory(.playAndRecord, mode: .default,
                                          options: [.allowBluetoothHFP, .allowBluetoothA2DP, .defaultToSpeaker, .duckOthers])
                }
                try audio.setActive(true)
            } catch {
                queue.append(.interrupted)
            }
        case .sessionOff:
            guard !scripted else { return }
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        case .micOn:
            guard !scripted else { return }
            do { try dictation.startEngine() } catch { queue.append(.interrupted) }
        case .micOff:
            silenceTask?.cancel()
            dictation.stopEngine()
        case .listenOn:
            listen(epoch: mode.epoch)
        case .listenOff:
            silenceTask?.cancel()
            dictation.cancel()
        case let .say(text):
            say(text, epoch: mode.epoch)
        case .hush:
            speechTask?.cancel()
            if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
            reading = nil
        case let .send(_, id, words):
            let outID = "\(idPrefix)-\(id)"
            outboxIDs[id] = outID
            store.sendSpoken(words, id: outID)
        case let .decide(_, approval, decision, words):
            let prompt = seen.prompt
            let note = decision == .deny && VoiceMode.words(words).contains { !VoiceMode.denyWords.contains($0) } ? words : nil
            Task { [model, sessionID] in
                do {
                    try await model.decide(decision == .allow ? .allow : .deny, approval: approval, note: note, sessionID: sessionID)
                } catch let failure as DiriClient.Failure where failure.isAlreadyAnswered {
                } catch {
                    // Not decided: ask again rather than wait on an answer that never went.
                    if let prompt { post(.asked(chat: sessionID, prompt)) }
                }
            }
        case let .answer(_, ask, choice, words):
            let prompt = seen.prompt
            let questions = model.session(sessionID)?.ask?.questions ?? []
            let answers = questions.map { question in
                (question: question.question, labels: choice.map { [$0] } ?? [String](), text: choice == nil ? Optional(words) : nil)
            }
            Task { [model, sessionID] in
                do {
                    try await model.answer(ask: ask, answers: answers, sessionID: sessionID)
                } catch let failure as DiriClient.Failure where failure.isAlreadyAnswered {
                } catch {
                    if let prompt { post(.asked(chat: sessionID, prompt)) }
                }
            }
        case let .draft(_, words):
            store.draft = store.draft.isEmpty ? words : store.draft + " " + words
            onDraft()
        }
    }

    private func listen(epoch: Int) {
        lastHeardChange = .now
        lastLoud = .now
        Task { [weak self, dictation] in
            do {
                try await dictation.begin { [weak self] text in
                    guard let self, self.mode.epoch == epoch, self.mode.isListening, text != self.mode.heard else { return }
                    self.lastHeardChange = .now
                    self.post(.heard(epoch: epoch, text: text))
                } onError: { [weak self] _ in
                    self?.post(.hearingFailed(epoch: epoch))
                }
                // Stopped while the recogniser was getting ready.
                guard let self else { return dictation.cancel() }
                if self.mode.epoch != epoch || !self.mode.isListening { dictation.cancel() }
            } catch {
                self?.post(.hearingFailed(epoch: epoch))
            }
        }
        silenceTask?.cancel()
        silenceTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard let self, self.mode.epoch == epoch, self.mode.isListening else { return }
                let now = ContinuousClock.now
                if !self.mode.heard.isEmpty,
                   Self.utteranceEnded(sinceWords: now - self.lastHeardChange, sinceLoud: now - self.lastLoud) {
                    // Outside this task: the step cancels it.
                    Task { self.post(.silence(epoch: epoch)) }
                    return
                }
            }
        }
    }

    /// Whether a pause ends the utterance: no new words for `silenceToSend`,
    /// and no loud audio either, unless the words stopped `loudHold` ago.
    nonisolated static func utteranceEnded(sinceWords: Duration, sinceLoud: Duration) -> Bool {
        guard sinceWords >= silenceToSend else { return false }
        return sinceLoud >= silenceToSend || sinceWords >= silenceToSend + loudHold
    }

    private func say(_ text: String, epoch: Int) {
        reading = text
        if scripted {
            speechTask?.cancel()
            speechTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.testSpeech))
                guard !Task.isCancelled else { return }
                self?.post(.spoken(epoch: epoch))
            }
            return
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.prefersAssistiveTechnologySettings = true
        utteranceEpochs[ObjectIdentifier(utterance)] = epoch
        synthesizer.speak(utterance)
    }

    // MARK: - What happens around it

    private func watch() {
        guard watchers.isEmpty else { return }
        controls(true)
        let center = NotificationCenter.default
        func on(_ name: Notification.Name, _ body: @escaping @MainActor @Sendable (UInt?) -> Void) {
            watchers.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
                let raw = (note.userInfo?[AVAudioSessionInterruptionTypeKey] ?? note.userInfo?[AVAudioSessionRouteChangeReasonKey]) as? UInt
                MainActor.assumeIsolated { body(raw) }
            })
        }
        on(AVAudioSession.interruptionNotification) { [weak self] raw in
            guard let self else { return }
            guard raw == AVAudioSession.InterruptionType.ended.rawValue else { return self.post(.interrupted) }
            if !self.pausedByHand { self.post(.interruptionEnded) }
        }
        on(AVAudioSession.routeChangeNotification) { [weak self] raw in
            // Headphones taken out: stop rather than carry on out loud.
            if raw == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue { self?.post(.interrupted) }
        }
        on(.AVAudioEngineConfigurationChange) { [weak self] _ in
            // The engine stopped for a new route (headphones put in): start it again.
            guard let self, self.mode.phase != .paused else { return }
            self.post(.interrupted)
            self.post(.interruptionEnded)
        }
        on(AVAudioSession.mediaServicesWereResetNotification) { [weak self] _ in self?.post(.interrupted) }
        on(UIApplication.didEnterBackgroundNotification) { [weak self] _ in self?.post(.background) }
        on(UIApplication.willEnterForegroundNotification) { [weak self] _ in
            guard let self, !self.pausedByHand else { return }
            self.post(.foreground)
        }

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            Task { @MainActor in self?.post(up ? .networkBack : .networkLost) }
        }
        monitor.start(queue: .main)
        self.path = monitor

        // A press on the headphones, or the lock screen's play button, is the tap.
        let commands = MPRemoteCommandCenter.shared()
        for command in [commands.togglePlayPauseCommand, commands.playCommand, commands.pauseCommand] {
            command.isEnabled = true
            command.addTarget { [weak self] _ in
                Task { @MainActor in self?.tap() }
                return .success
            }
        }
    }

    private func unwatch() {
        if !watchers.isEmpty { controls(false) }
        watchers.forEach(NotificationCenter.default.removeObserver)
        watchers = []
        path?.cancel()
        path = nil
        let commands = MPRemoteCommandCenter.shared()
        for command in [commands.togglePlayPauseCommand, commands.playCommand, commands.pauseCommand] {
            command.removeTarget(nil)
        }
        silenceTask?.cancel()
        speechTask?.cancel()
        outboxIDs = [:]
    }

    private func nowPlaying() {
        guard !scripted else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = isOn
            ? [MPMediaItemPropertyTitle: line(agent: agentName(model.session(sessionID))),
               MPMediaItemPropertyArtist: model.session(sessionID)?.title ?? "diri"]
            : nil
    }

    // MARK: - On screen

    private func agentName(_ session: SessionRecord?) -> String {
        session?.modelTitle?.text ?? session?.effectiveKind.displayName ?? "the agent"
    }

    /// One plain line for what voice mode is doing.
    func line(agent: String) -> String {
        switch mode.phase {
        case .off: return ""
        case let .listening(purpose):
            if !mode.heard.isEmpty { return mode.heard }
            switch purpose {
            case .message: return "Listening"
            case .approval: return "Say allow or deny"
            case .ask: return "Listening for your answer"
            }
        case .sending: return mode.online ? "Sending" : "Waiting for your Mac"
        case .waiting: return mode.online ? "Waiting for \(agent)" : "Waiting for your Mac"
        case .speaking:
            switch reading {
            case VoiceMode.againText: return "Say allow or deny"
            case VoiceMode.missedText, VoiceMode.notSentText: return reading ?? ""
            case seen.prompt?.text:
                if case .approval = seen.prompt?.purpose { return "Reading the request" }
                return "Reading the question"
            default: return "Reading the reply"
            }
        case .paused: return "Paused. Tap to listen."
        }
    }
}

private final class SpeechDelegate: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    var onFinish: (@MainActor (ObjectIdentifier) -> Void)?
    var onCancel: (@MainActor (ObjectIdentifier) -> Void)?

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let onFinish = onFinish, id = ObjectIdentifier(utterance)
        Task { @MainActor in onFinish?(id) }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let onCancel = onCancel, id = ObjectIdentifier(utterance)
        Task { @MainActor in onCancel?(id) }
    }
}

struct VoiceProblem: LocalizedError {
    var errorDescription: String?
}

/// What voice mode reads aloud.
enum VoiceText {
    /// The first paragraph of a reply, without code, at most a few sentences.
    static func summary(_ markdown: String) -> String {
        let blocks = MarkdownBlock.parse(markdown)
        var text = ""
        for block in blocks {
            switch block {
            case let .paragraph(words), let .quote(words), let .item(_, _, words):
                text = String(words.characters)
            default: continue
            }
            if !text.isEmpty { break }
        }
        text = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return clip(text, to: 320)
    }

    /// Cuts at the last sentence end before `limit`, or the last space.
    static func clip(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        let head = String(text.prefix(limit))
        if let end = head.lastIndex(where: { ".!?".contains($0) }), head.distance(from: head.startIndex, to: end) > limit / 3 {
            return String(head[...end])
        }
        if let space = head.lastIndex(of: " ") { return String(head[..<space]) + "…" }
        return head + "…"
    }

    /// The agent's approval request or question, as it is read aloud.
    static func prompt(of session: SessionRecord, agent: String) -> VoiceMode.Prompt? {
        if let approval = session.approval {
            var text = approval.title
            if let detail = approval.detail, !detail.isEmpty { text += ": " + clip(detail, to: 160) }
            return VoiceMode.Prompt(purpose: .approval(approval.id), text: "\(agent) asks to \(lowerFirst(text)). Say allow or deny.")
        }
        if let ask = session.ask, !ask.isTerminalMenu, !ask.questions.isEmpty {
            let spoken = ask.questions.map { question in
                let labels = question.options.map(\.label)
                return labels.isEmpty ? question.question : question.question + " " + list(labels) + "."
            }
            let options = ask.questions.count == 1 ? ask.questions[0].options.map(\.label) : []
            return VoiceMode.Prompt(purpose: .ask(ask.id, options: options), text: spoken.joined(separator: " "))
        }
        return nil
    }

    static func list(_ items: [String]) -> String {
        switch items.count {
        case 0: return ""
        case 1: return items[0]
        default: return items.dropLast().joined(separator: ", ") + ", or " + items.last!
        }
    }

    private static func lowerFirst(_ text: String) -> String {
        guard let first = text.first else { return text }
        return first.lowercased() + text.dropFirst()
    }
}
