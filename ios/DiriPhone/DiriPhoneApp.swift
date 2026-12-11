import SwiftUI

@main
struct DiriPhoneApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if !model.hasGateways {
                    ConnectView(model: model).ignoresSafeArea()
                } else {
                    ShellView(model: model).ignoresSafeArea()
                }
            }
            .environment(model)
            .tint(Tokens.Ink.primary)
            .onChange(of: scenePhase) { _, phase in model.setActive(phase != .background) }
        }
    }
}
