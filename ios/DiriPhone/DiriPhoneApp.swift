import SwiftUI

@main
struct DiriPhoneApp: App {
    @State private var model = AppModel()
    @State private var deepLinkedStream: LiveStreamEndpoint?
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if !model.hasGateways {
                    ConnectView(model: model).ignoresSafeArea()
                } else {
                    sized(ShellView(model: model).ignoresSafeArea())
                }
            }
            .environment(model)
            .tint(Tokens.Ink.primary)
            .task {
                ChatRegistry.shared.resume(model: model)
                ShareInbox.shared.look(model)
                // Voice mode doesn't outlive the app, so neither may its Live Activity.
                if VoiceControl.handle == nil { await VoiceControl.clear() }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { Outside.leaving(model) }
                model.setActive(phase != .background)
                if phase == .active { ShareInbox.shared.look(model) }
            }
            .onOpenURL { url in
                if let id = SessionLink.id(from: url) {
                    deepLinkedStream = nil
                    model.openSession(id)
                } else if let link = OutsideLink(url) {
                    deepLinkedStream = nil
                    open(link)
                } else if let endpoint = LiveStreamEndpoint.parse(url.absoluteString) {
                    RecentLiveStreams.record(endpoint)
                    deepLinkedStream = endpoint
                }
            }
            .fullScreenCover(item: $deepLinkedStream) { endpoint in
                LiveComputerView(endpoint: endpoint) {
                    deepLinkedStream = nil
                }
            }
        }
        .commands { SessionCommands() }
    }

    private func open(_ link: OutsideLink) {
        switch link {
        case .usage: model.openUsage()
        case let .voice(id):
            model.openSession(id)
            Task {
                // The microphone opens only for an app in front.
                for _ in 0 ..< 20 where UIApplication.shared.applicationState != .active { try? await Task.sleep(for: .milliseconds(100)) }
                await VoiceControl.run(.resume, id)
            }
        }
    }

    /// Debug builds take `-frameSize 669x951` to lay the app out at a size
    /// no simulator can be put in (an unfolded iPhone Duo), for screenshots.
    @ViewBuilder private func sized(_ content: some View) -> some View {
        #if DEBUG
        let parts = (UserDefaults.standard.string(forKey: "frameSize") ?? "").split(separator: "x").compactMap { Double($0) }
        if parts.count == 2 {
            ZStack {
                Color.black.ignoresSafeArea()
                content.frame(width: parts[0], height: parts[1])
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// The shortcuts in an iPad's menu bar, which is what holding ⌘ shows. Each
/// is sent down the responder chain to the frame (`ShellController`), which
/// also answers them on an iPhone with a keyboard. ⌘F searches the sessions,
/// in place of the text Find nothing here offers.
struct SessionCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .textEditing) {}
        CommandMenu("Session") {
            item("New session", #selector(ShellController.keyNew), "n")
            item("Search", #selector(ShellController.keySearch), "k")
            item("Find session", #selector(ShellController.keySearch), "f")
            item("Session history", #selector(ShellController.keyHistory), "y")
            item("Open folder", #selector(ShellController.keyFolders), "p")
            Divider()
            item("Previous session", #selector(ShellController.keyPrevious), .upArrow)
            item("Next session", #selector(ShellController.keyNext), .downArrow)
            Divider()
            item("Show or hide sidebar", #selector(ShellController.keySidebar), "b")
        }
    }

    private func item(_ title: String, _ action: Selector, _ key: KeyEquivalent) -> some View {
        Button(title) { UIApplication.shared.sendAction(action, to: nil, from: nil, for: nil) }
            .keyboardShortcut(key, modifiers: .command)
    }
}
