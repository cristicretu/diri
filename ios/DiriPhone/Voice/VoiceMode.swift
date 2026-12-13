import Foundation

/// Hands-free voice mode as a state machine: a line-by-line copy of
/// `ios/VoiceModel/VoiceModel/Model.lean`, where its properties are proved.
/// Change both together; `VoiceModeTests` replays the same traces and checks
/// the same properties at runtime.
///
/// Nothing here touches audio or the network. `VoiceDriver` feeds it events
/// and carries out the effects it returns, in order.
struct VoiceMode: Equatable {
    enum Purpose: Equatable {
        case message
        case approval(String)
        case ask(String, options: [String])
    }

    struct Prompt: Equatable {
        var purpose: Purpose
        var text: String
    }

    enum Phase: Equatable {
        case off
        case listening(Purpose)
        case sending
        case waiting
        case speaking
        case paused
    }

    enum Event: Equatable {
        case turnOn(chat: String, working: Bool, prompt: Prompt?, lastTurn: String)
        case turnOff
        case tap
        case heard(epoch: Int, text: String)
        case silence(epoch: Int)
        case hearingFailed(epoch: Int)
        case spoken(epoch: Int)
        case delivered(Int)
        case notDelivered(Int)
        case turnStarted(chat: String)
        case turnFinished(chat: String, turn: String, reply: String)
        case asked(chat: String, Prompt)
        case askClosed(chat: String)
        case networkLost
        case networkBack
        case interrupted
        case interruptionEnded
        case background
        case foreground
        case switchedChat(String)
    }

    enum Decision: Equatable { case allow, deny }

    enum Effect: Equatable {
        case sessionOn, sessionOff, micOn, micOff, listenOn, listenOff
        case say(String)
        case hush
        case send(chat: String, id: Int, words: String)
        case decide(chat: String, approval: String, Decision, words: String)
        case answer(chat: String, ask: String, choice: String?, words: String)
        case draft(chat: String, words: String)
    }

    var phase = Phase.off
    var chat = ""
    var heard = ""
    var pending: Int?
    var unread: String?
    var prompt: Prompt?
    var promptRead = false
    var working = false
    var online = true
    var lastTurn = ""
    var epoch = 0
    var fails = 0
    var nextId = 0

    // MARK: - Hardware

    struct Audio: Equatable {
        var session = false, mic = false, listen = false, speaker = false

        /// The microphone and the speaker are never on together, and the
        /// recogniser only runs on an open microphone.
        var safe: Bool { !(mic && speaker) && (!listen || mic) }

        func applying(_ effect: Effect) -> Audio {
            var next = self
            switch effect {
            case .sessionOn: next.session = true
            case .sessionOff: next.session = false
            case .micOn: next.mic = true
            case .micOff: next.mic = false
            case .listenOn: next.listen = true
            case .listenOff: next.listen = false
            case .say: next.speaker = true
            case .hush: next.speaker = false
            case .send, .decide, .answer, .draft: break
            }
            return next
        }
    }

    static func audio(of phase: Phase) -> Audio {
        switch phase {
        case .off, .paused: Audio()
        case .listening: Audio(session: true, mic: true, listen: true)
        case .sending, .waiting: Audio(session: true, mic: true)
        case .speaking: Audio(session: true, speaker: true)
        }
    }

    static let quietFx: [Effect] = [.hush, .listenOff, .micOff, .sessionOff]
    static let hearFx: [Effect] = [.hush, .sessionOn, .micOn, .listenOn]
    static let standbyFx: [Effect] = [.hush, .listenOff, .sessionOn, .micOn]
    static func talkFx(_ text: String) -> [Effect] { [.listenOff, .micOff, .sessionOn, .say(text)] }

    // MARK: - Words

    /// Lower-case ASCII letters and digits; everything else separates words.
    static func words(_ text: String) -> [String] {
        var out: [String] = [], word = ""
        for scalar in text.unicodeScalars {
            if scalar.isASCII, let ascii = Character(scalar).asciiValue,
               (ascii >= 48 && ascii <= 57) || (ascii >= 65 && ascii <= 90) || (ascii >= 97 && ascii <= 122) {
                word.unicodeScalars.append(ascii >= 65 && ascii <= 90 ? Unicode.Scalar(ascii + 32) : scalar)
            } else if !word.isEmpty {
                out.append(word)
                word = ""
            }
        }
        if !word.isEmpty { out.append(word) }
        return out
    }

    /// Any of these words, anywhere, means no.
    static let denyWords: Set<String> = ["no", "not", "nope", "deny", "don", "dont", "stop", "cancel", "reject", "never", "wait", "hold"]

    /// Only these whole answers mean yes.
    static let allowPhrases: [[String]] = [
        ["allow"], ["allow", "it"], ["allow", "once"], ["yes"], ["yes", "allow"], ["yes", "allow", "it"],
        ["yes", "please"], ["approve"], ["approved"], ["go", "ahead"],
    ]

    enum Verdict: Equatable { case allow, deny, unclear }

    static func verdict(_ text: String) -> Verdict {
        let ws = words(text)
        if ws.contains(where: denyWords.contains) { return .deny }
        if allowPhrases.contains(ws) { return .allow }
        return .unclear
    }

    /// The option whose words the person said, if any.
    static func choose(_ text: String, _ options: [String]) -> String? {
        options.first { words($0) == words(text) }
    }

    static let againText = "Say allow or deny."
    static let missedText = "I missed the end. Your words are in the message field."
    static let notSentText = "That message didn't reach your Mac. It's in the chat to send again."

    // MARK: - Moves

    /// What an answer would be for, right now.
    var target: Purpose { prompt?.purpose ?? .message }

    static func speak(_ s: VoiceMode, _ text: String) -> (VoiceMode, [Effect]) {
        var s = s
        s.phase = .speaking
        s.heard = ""
        s.epoch += 1
        return (s, talkFx(text))
    }

    static func listen(_ s: VoiceMode, _ purpose: Purpose) -> (VoiceMode, [Effect]) {
        var s = s
        s.phase = .listening(purpose)
        s.heard = ""
        s.epoch += 1
        s.fails = 0
        return (s, hearFx)
    }

    static func standby(_ s: VoiceMode, _ phase: Phase) -> (VoiceMode, [Effect]) {
        var s = s
        s.phase = phase
        s.heard = ""
        return (s, standbyFx)
    }

    /// The words heard so far, kept in the message field.
    static func keepHeard(_ s: VoiceMode) -> [Effect] {
        s.heard.isEmpty ? [] : [.draft(chat: s.chat, words: s.heard)]
    }

    /// What comes next once nothing is in progress: an unread question first,
    /// then an unread reply, then waiting on the Mac or the agent, then listening.
    static func settle(_ s: VoiceMode) -> (VoiceMode, [Effect]) {
        if let prompt = s.prompt, !s.promptRead {
            var next = s
            next.promptRead = true
            return speak(next, prompt.text)
        }
        if let reply = s.unread {
            var next = s
            next.unread = nil
            return speak(next, reply)
        }
        if s.pending != nil { return standby(s, .sending) }
        if s.working { return standby(s, .waiting) }
        return listen(s, s.target)
    }

    static func prefix(_ fx: [Effect], _ r: (VoiceMode, [Effect])) -> (VoiceMode, [Effect]) { (r.0, fx + r.1) }

    static func turnOffState(_ s: VoiceMode) -> (VoiceMode, [Effect]) {
        var off = VoiceMode()
        off.chat = s.chat
        off.nextId = s.nextId
        off.epoch = s.epoch + 1
        return (off, keepHeard(s) + quietFx)
    }

    /// Stops all audio. A question being answered is read again on resuming:
    /// after a call, nobody remembers it.
    static func pause(_ s: VoiceMode) -> (VoiceMode, [Effect]) {
        var next = s
        next.phase = .paused
        next.heard = ""
        next.promptRead = false
        next.epoch += 1
        return (next, keepHeard(s) + quietFx)
    }

    /// Words meant for something that is no longer there, or said before an
    /// approval or question was read, are kept, not used.
    static func stale(_ s: VoiceMode, _ p: Purpose) -> Bool {
        (s.prompt != nil && !s.promptRead) || (p != .message && s.prompt?.purpose != p)
    }

    /// An answer to approval `id`: only a clear yes allows.
    static func judge(_ s: VoiceMode, _ id: String, _ w: String) -> (VoiceMode, [Effect]) {
        var done = s
        done.prompt = nil
        done.promptRead = false
        done.working = true
        switch verdict(w) {
        case .allow: return prefix([.decide(chat: s.chat, approval: id, .allow, words: w)], settle(done))
        case .deny: return prefix([.decide(chat: s.chat, approval: id, .deny, words: w)], settle(done))
        case .unclear: return prefix([.draft(chat: s.chat, words: w)], speak(s, againText))
        }
    }

    /// Uses words `w` for purpose `p`.
    static func use(_ s: VoiceMode, _ w: String, _ p: Purpose) -> (VoiceMode, [Effect]) {
        switch p {
        case .message:
            var next = s
            next.pending = s.nextId
            next.nextId = s.nextId + 1
            return prefix([.send(chat: s.chat, id: s.nextId, words: w)], settle(next))
        case let .approval(id):
            return judge(s, id, w)
        case let .ask(id, options):
            var done = s
            done.prompt = nil
            done.promptRead = false
            done.working = true
            return prefix([.answer(chat: s.chat, ask: id, choice: choose(w, options), words: w)], settle(done))
        }
    }

    /// The person finished an utterance while listening for `p`.
    static func finish(_ s: VoiceMode, _ p: Purpose) -> (VoiceMode, [Effect]) {
        var cleared = s
        cleared.heard = ""
        if stale(s, p) { return prefix([.draft(chat: s.chat, words: s.heard)], settle(cleared)) }
        return use(cleared, s.heard, p)
    }

    var isListening: Bool { if case .listening = phase { true } else { false } }

    /// Quiet now, or listening with nothing said yet: something new can be read at once.
    var free: Bool { phase == .waiting || (isListening && heard.isEmpty) }

    static func onTap(_ s: VoiceMode) -> (VoiceMode, [Effect]) {
        switch s.phase {
        case let .listening(p): return s.heard.isEmpty ? (s, []) : finish(s, p)
        case .speaking, .waiting: return listen(s, s.target)
        case .paused: return settle(s)
        default: return (s, [])
        }
    }

    static func onHearingFailed(_ s: VoiceMode) -> (VoiceMode, [Effect]) {
        if !s.heard.isEmpty {
            var cleared = s
            cleared.heard = ""
            return prefix([.draft(chat: s.chat, words: s.heard)], speak(cleared, missedText))
        }
        if s.fails < 2 {
            var next = s
            next.epoch += 1
            next.fails += 1
            return (next, hearFx)
        }
        return pause(s)
    }

    static func onDelivered(_ s: VoiceMode) -> (VoiceMode, [Effect]) {
        var next = s
        next.pending = nil
        next.working = true
        return s.phase == .sending ? settle(next) : (next, [])
    }

    static func onNotDelivered(_ s: VoiceMode) -> (VoiceMode, [Effect]) {
        var next = s
        next.pending = nil
        next.unread = notSentText
        return s.phase == .sending ? settle(next) : (next, [])
    }

    static func onTurnStarted(_ s: VoiceMode) -> (VoiceMode, [Effect]) {
        var next = s
        next.working = true
        return s.isListening && s.heard.isEmpty ? standby(next, .waiting) : (next, [])
    }

    static func onTurnFinished(_ s: VoiceMode, _ turn: String, _ reply: String) -> (VoiceMode, [Effect]) {
        var next = s
        next.working = false
        next.lastTurn = turn
        if !reply.isEmpty { next.unread = reply }
        return s.free ? settle(next) : (next, [])
    }

    static func onAsked(_ s: VoiceMode, _ prompt: Prompt) -> (VoiceMode, [Effect]) {
        var next = s
        next.prompt = prompt
        next.promptRead = false
        next.working = false
        return s.free ? settle(next) : (next, [])
    }

    static func onAskClosed(_ s: VoiceMode) -> (VoiceMode, [Effect]) {
        var next = s
        next.prompt = nil
        next.promptRead = false
        switch s.phase {
        case .listening(.message): return (next, [])
        case .listening:
            next.heard = ""
            return prefix(keepHeard(s), settle(next))
        default: return (next, [])
        }
    }

    static func step(_ s: VoiceMode, _ e: Event) -> (VoiceMode, [Effect]) {
        if s.phase == .off {
            guard case let .turnOn(chat, working, prompt, last) = e else { return (s, []) }
            var on = VoiceMode()
            on.chat = chat
            on.working = working
            on.prompt = prompt
            on.lastTurn = last
            on.epoch = s.epoch + 1
            on.nextId = s.nextId
            return settle(on)
        }
        switch e {
        case .turnOn: return (s, [])
        case .turnOff: return turnOffState(s)
        case let .switchedChat(c): return c == s.chat ? (s, []) : turnOffState(s)
        case let .heard(ep, text):
            guard s.isListening, ep == s.epoch else { return (s, []) }
            var next = s
            next.heard = text
            next.fails = 0
            return (next, [])
        case let .silence(ep):
            guard case let .listening(p) = s.phase, ep == s.epoch, !s.heard.isEmpty else { return (s, []) }
            return finish(s, p)
        case .tap: return onTap(s)
        case let .hearingFailed(ep):
            guard s.isListening, ep == s.epoch else { return (s, []) }
            return onHearingFailed(s)
        case let .spoken(ep):
            guard s.phase == .speaking, ep == s.epoch else { return (s, []) }
            return settle(s)
        case let .delivered(id): return s.pending == id ? onDelivered(s) : (s, [])
        case let .notDelivered(id): return s.pending == id ? onNotDelivered(s) : (s, [])
        case let .turnStarted(c): return c == s.chat ? onTurnStarted(s) : (s, [])
        case let .turnFinished(c, turn, reply):
            return c == s.chat && turn != s.lastTurn ? onTurnFinished(s, turn, reply) : (s, [])
        case let .asked(c, prompt): return c == s.chat && s.prompt != prompt ? onAsked(s, prompt) : (s, [])
        case let .askClosed(c): return c == s.chat && s.prompt != nil ? onAskClosed(s) : (s, [])
        case .networkLost:
            var next = s
            next.online = false
            return (next, [])
        case .networkBack:
            var next = s
            next.online = true
            return (next, [])
        case .interrupted: return pause(s)
        case .interruptionEnded, .foreground: return s.phase == .paused ? settle(s) : (s, [])
        case .background: return (s, [])
        }
    }

    /// Applies one event and returns what the phone must do, in order.
    mutating func handle(_ event: Event) -> [Effect] {
        let (next, effects) = Self.step(self, event)
        self = next
        return effects
    }
}
