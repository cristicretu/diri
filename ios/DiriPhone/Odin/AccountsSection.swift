import SwiftUI

/// The agents' accounts, as Settings › Accounts lists them on the Mac.
struct AccountsSection: View {
    @Binding var list: DiriClient.AccountList

    @Environment(AppModel.self) private var model
    @State private var busy = false
    @State private var problem: String?
    @State private var removing: DiriClient.AccountList.Account?
    @State private var signingIn: AgentSignIn?
    /// `signingIn` is nil again by the time its sheet has gone.
    @State private var flow: AgentSignIn?

    private typealias Account = DiriClient.AccountList.Account

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(list.accounts) { row($0) }
            if list.canRotate {
                Toggle("Switch accounts when one runs out", isOn: Binding(get: { list.rotate }, set: { on in
                    list.rotate = on
                    change { try await $0.rotateAccounts(on) }
                }))
                .font(.subheadline)
                .foregroundStyle(Tokens.Ink.primary)
                .tint(Color(uiColor: Odin.Ink.running))
                .padding(.horizontal, 20)
                .padding(.vertical, 11)
                .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
                .accessibilityIdentifier("accounts-rotate")
            }
            let installed = list.agents.filter(\.installed)
            if !installed.isEmpty {
                Menu("Add account") {
                    ForEach(installed) { agent in
                        Button(agent.name) { signIn(.another(agent: agent.id), agent.name) }
                    }
                }
                .font(.subheadline)
                .foregroundStyle(Tokens.Ink.primary)
                .frame(minHeight: 44)
                .padding(.horizontal, 20)
                .accessibilityIdentifier("accounts-add")
            }
        }
        .disabled(busy)
        .alert(removing.map { "Remove \($0.name)?" } ?? "", isPresented: .init(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { account in
            Button("Remove", role: .destructive) { change { try await $0.removeAccount(account.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { account in
            Text(Self.consequence(of: account, in: list))
        }
        .alert(problem ?? "", isPresented: .init(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        }
        .sheet(item: $signingIn, onDismiss: { flow?.settle(); flow = nil }) { AgentSignInView(flow: $0) }
    }

    private func row(_ account: Account) -> some View {
        HStack(spacing: 10) {
            if let logo = OdinLogo(kind: account.agent) {
                Image(uiImage: logo.image(15))
                    .renderingMode(.template)
                    .foregroundStyle(Color(uiColor: logo.tint))
                    .frame(width: 18)
                    .accessibilityLabel(list.name(of: account.agent))
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(account.name)
                    .font(.subheadline)
                    .foregroundStyle(Tokens.Ink.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let status = Self.status(account) {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(Tokens.Ink.tertiary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("account-\(account.id)")
            Spacer(minLength: 12)
            if !account.signedIn {
                textButton("Sign in", account) { signIn(.account(account.id), list.name(of: account.agent)) }
            } else if !account.active {
                textButton("Use", account) { change { try await $0.useAccount(account.id) } }
            }
            Menu {
                if account.signedIn {
                    Button("Sign in again") { signIn(.account(account.id), list.name(of: account.agent)) }
                }
                if account.removable {
                    Button("Remove…", role: .destructive) { removing = account }
                }
            } label: {
                Image(uiImage: OdinIcon.dots.image(15))
                    .foregroundStyle(Tokens.Ink.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .accessibilityLabel("More for \(account.name)")
            .accessibilityIdentifier("account-more-\(account.id)")
        }
        .padding(.leading, 20)
        .padding(.trailing, 8)
        .padding(.vertical, 4)
        .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
    }

    private func textButton(_ title: String, _ account: Account, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(Tokens.Ink.primary)
                .padding(.horizontal, 8)
                .frame(minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title), \(account.name)")
        .accessibilityIdentifier("account-\(title == "Use" ? "use" : "signin")-\(account.id)")
    }

    private func signIn(_ login: AgentLogin, _ name: String) {
        Haptics.play(.light)
        let next = AgentSignIn(login, name: name, model: model)
        next.onList = { list = $0 }
        flow = next
        signingIn = next
    }

    private func change(_ work: @escaping @Sendable (DiriClient) async throws -> DiriClient.AccountList) {
        guard !busy else { return }
        Haptics.play(.pick)
        busy = true
        Task {
            do {
                list = try await work(model.accountsClient())
            } catch {
                Haptics.play(.refused)
                problem = error.localizedDescription
                if let now = try? await model.accountsClient().accounts() { list = now }
            }
            busy = false
        }
    }

    /// The Mac's words under an account's name.
    static func status(_ account: DiriClient.AccountList.Account, now: Date = .now) -> String? {
        guard account.signedIn else { return "Not signed in" }
        var parts: [String] = []
        if let until = account.limitedUntil.map({ Date(timeIntervalSince1970: $0 / 1000) }), until > now {
            let today = Calendar.current.isDate(until, inSameDayAs: now)
            parts.append("Limited until " + until.formatted(today ? .dateTime.hour().minute() : .dateTime.weekday(.abbreviated).hour().minute()))
        } else if account.active {
            parts.append("In use")
        }
        if let hosts = account.hosts, !hosts.isEmpty { parts.append("On " + hosts.joined(separator: ", ")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func consequence(of account: DiriClient.AccountList.Account, in list: DiriClient.AccountList) -> String {
        let back = "To use it again, you have to sign in."
        guard let next = list.successor(of: account) else { return back }
        return "\(list.name(of: account.agent)) goes on with \(next.name). \(back)"
    }
}
