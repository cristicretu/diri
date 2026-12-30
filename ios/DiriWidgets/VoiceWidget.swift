import ActivityKit
import SwiftUI
import WidgetKit

/// Voice mode while the app is away: what it is doing, and how to stop it.
struct VoiceWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: VoiceActivity.self) { context in
            VoiceCard(state: context.state, sessionID: context.attributes.sessionID, isStale: context.isStale)
                .padding(16)
                .activityBackgroundTint(Tokens.Ink.background)
                .widgetURL(OutsideLink.session(context.attributes.sessionID))
        } dynamicIsland: { context in
            let id = context.attributes.sessionID, state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { VoiceGlyph(phase: context.isStale ? nil : state.phase).font(.title2).padding(.leading, 6) }
                DynamicIslandExpandedRegion(.center) { VoiceWords(state: state, isStale: context.isStale, onBlack: true).frame(maxWidth: .infinity, alignment: .leading) }
                DynamicIslandExpandedRegion(.trailing) {
                    if !context.isStale { VoiceButtons(phase: state.phase, sessionID: id, onBlack: true) }
                }
            } compactLeading: {
                VoiceGlyph(phase: context.isStale ? nil : state.phase)
            } compactTrailing: {
                Text(context.isStale ? "Off" : state.phase.word).font(.caption)
            } minimal: {
                VoiceGlyph(phase: context.isStale ? nil : state.phase)
            }
            .widgetURL(OutsideLink.session(id))
        }
    }
}
