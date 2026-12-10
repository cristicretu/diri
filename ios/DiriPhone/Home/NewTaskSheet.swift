import SwiftUI

/// Say what you want, send. Project and agent start as whatever was used last.
struct NewTaskSheet: View {
    let onStarted: (SessionRecord) -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @AppStorage("newTask.draft") private var prompt = ""
    @AppStorage("newTask.folder") private var lastFolder = ""
    @AppStorage("newTask.agent") private var lastAgent = "claude-code"
    @AppStorage("newTask.model") private var lastModel = ""
    @AppStorage("newTask.copy") private var separateCopy = true
    @State private var folder = ""
    @State private var models: [DiriClient.Model] = []
    @State private var starting = false
    @State private var browsing = false
    @State private var problem: String?
    @FocusState private var writing: Bool

    private var empty: Bool { prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                TextField("What should happen?", text: $prompt, axis: .vertical)
                    .font(.title3)
                    .focused($writing)
                    .padding(20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .contentShape(.rect)
                    .onTapGesture { writing = true }
                    .accessibilityIdentifier("new-session-prompt")
                if let problem {
                    Text(problem).font(.subheadline).foregroundStyle(Tokens.Ink.removed).padding(.horizontal, 20).padding(.bottom, 8)
                }
                HStack(spacing: 20) {
                    projectMenu
                    agentMenu
                    Spacer(minLength: 0)
                    Button(action: start) {
                        Group {
                            if starting { ProgressView().tint(Tokens.Ink.onPrimary) } else { Image(systemName: "arrow.up").font(.system(size: 17, weight: .bold)) }
                        }
                        .foregroundStyle(Tokens.Ink.onPrimary)
                        .frame(width: 44, height: 44)
                        .background(Tokens.Ink.primary.opacity(empty ? 0.3 : 1), in: Circle())
                    }
                    .buttonStyle(PressStyle())
                    .disabled(empty || starting || folder.isEmpty)
                    .accessibilityLabel("Start")
                    .accessibilityIdentifier("new-session-start")
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }
            .background(Tokens.Ink.background)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } } }
        }
        .interactiveDismissDisabled(starting)
        .sheet(isPresented: $browsing) {
            FolderPicker(host: nil, initialPath: folder.isEmpty ? "~" : folder) { folder = $0 }
        }
        .task {
            writing = true
            folder = folders.contains { $0.root == lastFolder } ? lastFolder : model.recentDirectories.first ?? folders.first?.root ?? ""
            #if DEBUG
            if let e2e = ProcessInfo.processInfo.environment["DIRI_E2E_CWD"], !e2e.isEmpty { folder = e2e }
            #endif
            if await model.features().contains("models"), let list = try? await model.models() {
                models = list.models.filter { $0.available != false }
                if !models.contains(where: { $0.id == lastModel }) { lastModel = list.default ?? models.first?.id ?? "" }
            }
        }
    }

    private var folders: [Project] {
        model.liveProjects.filter { $0.host == nil && $0.root != nil }
    }

    private var projectMenu: some View {
        Menu {
            Picker("Project", selection: $folder) {
                ForEach(folders, id: \.id) { Text($0.displayName).tag($0.root ?? "") }
                if !folder.isEmpty, !folders.contains(where: { $0.root == folder }) {
                    Text((folder as NSString).lastPathComponent).tag(folder)
                }
            }
            Button("Another folder", systemImage: "folder") { browsing = true }
            Toggle("Work in a separate copy", isOn: $separateCopy)
        } label: {
            label(folders.first { $0.root == folder }?.displayName ?? (folder.isEmpty ? "Choose a project" : (folder as NSString).lastPathComponent))
        }
        .accessibilityIdentifier("new-session-project")
    }

    private var agentMenu: some View {
        Menu {
            if models.isEmpty {
                Picker("Agent", selection: $lastAgent) {
                    ForEach(model.agents.filter { $0.kind.id != "shell" }, id: \.kind.id) { Text($0.kind.displayName.capitalized).tag($0.kind.id) }
                }
            } else {
                Picker("Model", selection: $lastModel) { ForEach(models) { Text($0.label).tag($0.id) } }
            }
        } label: {
            label(models.first { $0.id == lastModel }?.label ?? AgentKind(id: lastAgent).displayName.capitalized)
        }
        .accessibilityIdentifier("new-session-agent")
    }

    private func label(_ text: String) -> some View {
        HStack(spacing: 4) {
            Text(text).lineLimit(1)
            Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(Tokens.Ink.tertiary)
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(Tokens.Ink.secondary)
        .frame(minHeight: 44)
        .contentShape(.rect)
    }

    private func start() {
        starting = true
        problem = nil
        lastFolder = folder
        let chosen = models.first { $0.id == lastModel }
        let kind = chosen.map { $0.provider == "claude" ? "claude-code" : $0.provider } ?? lastAgent
        Task {
            do {
                let record = try await model.spawn(kind: kind, cwd: folder, prompt: prompt, worktree: separateCopy)
                prompt = ""
                dismiss()
                onStarted(record)
            } catch {
                problem = "\(error.localizedDescription) It may have started anyway, so check the list before trying again."
                await model.refresh()
            }
            starting = false
        }
    }
}
