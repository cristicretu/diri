import SwiftUI

/// An agent's own login, run in a terminal on the Mac that is shown here, so
/// the page it opens comes to this iPhone (`Net/SignIn.swift`). The terminal
/// closes itself once the login worked.
@MainActor
@Observable
final class AgentSignIn: Identifiable {
    enum Phase: Equatable {
        case starting
        case open(String)
        case failed(String)
    }

    let name: String
    private(set) var phase = Phase.starting
    private(set) var worked = false
    /// The Mac's list once the login is over.
    @ObservationIgnored var onList: (DiriClient.AccountList) -> Void = { _ in }

    @ObservationIgnored private let login: AgentLogin
    @ObservationIgnored private let model: AppModel
    /// A session of the Mac to sign in on; nil for the live one.
    @ObservationIgnored private let near: String?
    @ObservationIgnored private var asked = false
    @ObservationIgnored private var over = false

    init(_ login: AgentLogin, name: String, model: AppModel, near: String? = nil) {
        (self.login, self.name, self.model, self.near) = (login, name, model, near)
    }

    func start() async {
        guard phase == .starting, !asked else { return }
        asked = true
        do {
            let session = try await model.startSignIn(login, for: near).id
            // Closed while the Mac was still opening the terminal.
            if over { await end(session) } else { phase = .open(session) }
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// Called once the terminal is on screen: from then on the Mac sends the
    /// login's page here instead of opening it there.
    func run() async {
        guard case let .open(session) = phase, let client = model.client(for: session) else { return }
        for wait in [0, 1, 3] {
            try? await Task.sleep(for: .seconds(wait))
            do {
                try await client.runSignIn(session)
                return
            } catch let failure as DiriClient.Failure where failure.sentence != nil {
                if !over { phase = .failed(failure.localizedDescription) }
                await end(session)
                return
            } catch {} // no answer: the Mac types it only once
        }
    }

    func exited() { worked = true }

    /// The sheet is gone, however it went.
    func settle() {
        guard !over else { return }
        over = true
        guard case let .open(session) = phase else { return }
        Task { await end(session) }
    }

    private func end(_ session: String) async {
        if let list = try? await model.client(for: session)?.endSignIn(session) { onList(list) }
        try? await model.kill(session)
        // The terminal under the sheet stopped while this one was shown.
        if let selected = model.selectedSessionID { TerminalRegistry.shared.activate(selected) }
    }
}

struct AgentSignInView: View {
    let flow: AgentSignIn

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Sign in to \(flow.name)")
                    .foregroundStyle(Tokens.Ink.primary)
                    .lineLimit(1)
                Spacer()
                Button { dismiss() } label: {
                    Text("Cancel")
                        .foregroundStyle(Tokens.Ink.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("sign-in-cancel")
            }
            .font(Font(Odin.font(13.5, .medium)))
            .padding(.leading, 20)
            .padding(.trailing, 16)
            .frame(minHeight: 54)
            .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }

            switch flow.phase {
            case .starting:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case let .open(session):
                SessionScreen(sessionID: session)
                    .overlay { if let client = model.client(for: session) { watch(session, client) } }
            case let .failed(why):
                Text(why)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(Tokens.Ink.tertiary)
                    .padding(32)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(uiColor: Odin.Ink.surface1).ignoresSafeArea())
        .interactiveDismissDisabled()
        .task { await flow.start() }
    }

    /// Follows the terminal without drawing anything.
    private func watch(_ session: String, _ client: DiriClient) -> some View {
        let terminal = TerminalRegistry.shared.session(for: session, client: client)
        return Color.clear
            .allowsHitTesting(false)
            .task(id: terminal.link == .live) {
                if terminal.link == .live { await flow.run() }
            }
            .onChange(of: terminal.exited, initial: true) { _, exited in
                guard exited else { return }
                flow.exited()
                Haptics.play(.done)
                dismiss()
            }
    }
}
