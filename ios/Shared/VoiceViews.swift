import AppIntents
import SwiftUI

// In `Shared` so the app's tests can draw them; the app shows none of them.

extension VoiceActivity.ContentState.Phase {
    var symbol: String {
        switch self {
        case .listening: "mic.fill"
        case .sending: "arrow.up"
        case .working: "ellipsis"
        case .reading: "speaker.wave.2.fill"
        case .paused: "pause.fill"
        }
    }

    /// For the Dynamic Island, which has room for one word.
    var word: String {
        switch self {
        case .listening: "Listening"
        case .sending: "Sending"
        case .working: "Working"
        case .reading: "Reading"
        case .paused: "Paused"
        }
    }
}

struct VoiceGlyph: View {
    /// Nil once voice mode is no longer known to be on.
    let phase: VoiceActivity.ContentState.Phase?

    var body: some View {
        Image(systemName: phase?.symbol ?? "mic.slash.fill")
            .contentTransition(.symbolEffect(.replace))
            .accessibilityHidden(true)
    }
}

struct VoiceWords: View {
    let state: VoiceActivity.ContentState
    let isStale: Bool
    var onBlack = false

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(isStale ? "Voice mode ended" : state.line)
                .font(.headline)
                .foregroundStyle(onBlack ? Color.white : Tokens.Ink.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(state.title)
                .font(.subheadline)
                .foregroundStyle(onBlack ? Color.white.opacity(0.7) : Tokens.Ink.secondary)
                .lineLimit(1)
                .privacySensitive()
        }
        .accessibilityElement(children: .combine)
    }
}

struct VoiceButtons: View {
    let phase: VoiceActivity.ContentState.Phase
    let sessionID: String
    var onBlack = false

    var body: some View {
        HStack(spacing: 8) {
            if phase != .paused {
                Button(intent: PauseVoice(sessionID)) { face("pause.fill") }.accessibilityLabel("Pause")
            } else if #available(iOS 18.0, *) {
                Button(intent: ResumeVoice(sessionID)) { face("mic.fill") }.accessibilityLabel("Resume")
            } else if let url = OutsideLink.voice(sessionID) {
                // Before iOS 18 only an app in front may open the microphone.
                Link(destination: url) { face("mic.fill") }.accessibilityLabel("Resume")
            }
            Button(intent: EndVoice(sessionID)) { face("xmark") }.accessibilityLabel("End voice mode")
        }
        .buttonStyle(.plain)
    }

    private func face(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.body.weight(.semibold))
            .foregroundStyle(onBlack ? Color.white : Tokens.Ink.primary)
            .frame(width: 44, height: 44)
            .background(onBlack ? Color.white.opacity(0.18) : Tokens.Ink.primary.opacity(0.10), in: .circle)
    }
}

struct VoiceCard: View {
    let state: VoiceActivity.ContentState
    let sessionID: String
    let isStale: Bool

    var body: some View {
        HStack(spacing: 14) {
            VoiceGlyph(phase: isStale ? nil : state.phase)
                .font(.title2)
                .foregroundStyle(Tokens.Ink.primary)
                .frame(width: 30)
            VoiceWords(state: state, isStale: isStale)
            Spacer(minLength: 8)
            if !isStale { VoiceButtons(phase: state.phase, sessionID: sessionID) }
        }
    }
}
