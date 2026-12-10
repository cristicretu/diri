import SwiftUI

/// Allow and Deny, the same pair everywhere an agent asks.
struct ApprovalButtons: View {
    let approval: ApprovalRequest
    var compact = false
    let onDecide: (ApprovalDecision) -> Void
    @State private var sent = false

    var body: some View {
        HStack(spacing: 8) {
            button("Deny", filled: false) { decide(.deny) }
            button("Allow", filled: true) { decide(.allow) }
        }
        .disabled(sent)
        .opacity(sent ? 0.5 : 1)
        .onChange(of: approval.id) { sent = false }
        .sensoryFeedback(.success, trigger: sent) { _, now in now }
    }

    private func decide(_ decision: ApprovalDecision) {
        sent = true
        onDecide(decision)
        Task { try? await Task.sleep(for: .seconds(8)); sent = false }
    }

    private func button(_ title: String, filled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(compact ? .subheadline.weight(.semibold) : .body.weight(.semibold))
                .foregroundStyle(filled ? Tokens.Ink.onPrimary : Tokens.Ink.primary)
                .frame(maxWidth: compact ? 88 : .infinity)
                .frame(height: compact ? 36 : 48)
                .background(filled ? Tokens.Ink.primary : Tokens.Ink.primary.opacity(0.10), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(PressStyle())
        .accessibilityIdentifier(title.lowercased())
    }
}

struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// What the agent is waiting for, where the composer otherwise sits: under
/// the thumb, with everything needed to decide.
struct DecisionPanel: View {
    let session: SessionRecord
    let onDecide: (ApprovalDecision) -> Void
    let onAnswer: ([(question: String, labels: [String], text: String?)]) -> Void
    /// A numbered option in a terminal agent's own menu.
    let onTerminalOption: (Int) -> Void

    @State private var step = 0
    @State private var picked: [Int: Set<String>] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let approval = session.approval {
                approvalBody(approval)
            } else if let ask = session.ask, ask.questions.indices.contains(step) {
                question(ask)
            } else if let detail = session.needsInput, let options = detail.options, !options.isEmpty {
                Text(detail.promptExcerpt ?? detail.summary ?? "Waiting for your answer")
                    .font(.body.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                optionList(options.map { .init(label: $0) }, chosen: []) { onTerminalOption($0) }
            }
        }
        .foregroundStyle(Tokens.Ink.primary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .glass(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .accessibilityIdentifier("decision-panel")
    }

    static func applies(to session: SessionRecord) -> Bool {
        guard session.attention == .needsInput else { return false }
        return session.approval != nil || session.ask != nil || !(session.needsInput?.options ?? []).isEmpty
    }

    @ViewBuilder
    private func approvalBody(_ approval: ApprovalRequest) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(approval.title).font(.body.weight(.semibold))
            if let reason = approval.reason {
                Text(reason).font(.subheadline).foregroundStyle(Tokens.Ink.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        if let detail = approval.detail {
            ScrollView {
                Text(detail)
                    .font(.system(.subheadline, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 160)
            .fixedSize(horizontal: false, vertical: true)
        }
        VStack(spacing: 4) {
            ApprovalButtons(approval: approval, onDecide: onDecide)
            if let rule = approval.ruleLabel {
                Button { onDecide(.always) } label: {
                    Text("Always allow \(Text(rule).font(.system(.footnote, design: .monospaced)))")
                        .font(.subheadline)
                        .foregroundStyle(Tokens.Ink.secondary)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .contentShape(.rect)
                }
                .buttonStyle(PressStyle())
            }
        }
        .padding(.bottom, -8)
    }

    @ViewBuilder
    private func question(_ ask: AgentAsk) -> some View {
        let question = ask.questions[step]
        let chosen = picked[step] ?? []
        Text(question.question)
            .font(.body.weight(.semibold))
            .fixedSize(horizontal: false, vertical: true)
        optionList(question.options, chosen: chosen) { index in
            let label = question.options[index].label
            if question.multiSelect == true {
                picked[step, default: []].formSymmetricDifference([label])
            } else {
                picked[step] = [label]
                advance(ask)
            }
        }
        if question.multiSelect == true {
            Button { advance(ask) } label: {
                Text(step + 1 < ask.questions.count ? "Next" : "Send")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Tokens.Ink.onPrimary)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(Tokens.Ink.primary, in: Capsule())
            }
            .buttonStyle(PressStyle())
            .disabled(chosen.isEmpty)
            .opacity(chosen.isEmpty ? 0.4 : 1)
        }
    }

    private func advance(_ ask: AgentAsk) {
        if step + 1 < ask.questions.count { step += 1; return }
        onAnswer(ask.questions.enumerated().map { index, question in
            (question.question, question.options.map(\.label).filter { picked[index]?.contains($0) == true }, nil)
        })
    }

    private func optionList(_ options: [AgentAsk.Option], chosen: Set<String>, onPick: @escaping (Int) -> Void) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                if index > 0 { Tokens.Ink.hairline.frame(height: 1) }
                Button { onPick(index) } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.label).font(.body)
                            if let description = option.description {
                                Text(description).font(.subheadline).foregroundStyle(Tokens.Ink.tertiary)
                            }
                        }
                        .multilineTextAlignment(.leading)
                        Spacer(minLength: 12)
                        if chosen.contains(option.label) { Image(systemName: "checkmark").fontWeight(.semibold) }
                    }
                    .padding(.vertical, 10)
                    .frame(minHeight: 48)
                    .contentShape(.rect)
                }
                .buttonStyle(PressStyle())
            }
        }
        .padding(.bottom, -8)
    }
}
