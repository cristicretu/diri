import SwiftUI

@main
struct DiriPhoneApp: App {
    /// Owns the model, so a notification answered before any screen is up still has it.
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    private var model: AppModel { delegate.model }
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
            .task { ChatRegistry.shared.resume(model: model) }
            .onChange(of: scenePhase) { _, phase in model.setActive(phase != .background) }
            .onOpenURL { url in
                if let id = SessionLink.id(from: url) {
                    deepLinkedStream = nil
                    model.selectedSessionID = id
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
