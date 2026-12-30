import SwiftUI

/// Makes a project on the Mac: an empty folder with git set up, or a clone.
/// The Mac does the work, so it goes on when this closes or the phone leaves.
struct NewProjectView: View {
    /// The new folder, ready to start in.
    let onDone: (String) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var cloning = false
    @State private var address = ""
    @State private var name = ""
    @State private var parent: String?
    @State private var job: ProjectJob?
    @State private var problem: String?
    @State private var asking = false
    @State private var choosing = false
    /// Made once per project, so asking again after a lost answer is the same one.
    @State private var id = Self.newID()
    @FocusState private var writing: Bool

    /// The one this phone asked for last, to say how it went when it comes back.
    private static let lastKey = "newProject.last"
    private static func newID() -> String { "p-" + UUID().uuidString.lowercased() }

    private var place: String { parent ?? Self.usualParent(model.liveProjects) }
    private var ready: Bool { cloning ? !trimmed(address).isEmpty : !trimmed(name).isEmpty }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let job, job.running { progress(job) } else { form }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .font(Font(Odin.font(Odin.body)))
            .foregroundStyle(Tokens.Ink.primary)
            .background(Tokens.Ink.background.ignoresSafeArea())
            .navigationTitle("New project")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(uiImage: OdinIcon.close.image(14)) }.accessibilityLabel("Close")
                }
                if job?.running != true {
                    ToolbarItem(placement: .confirmationAction) {
                        if asking {
                            ProgressView()
                        } else {
                            Button(cloning ? "Clone" : "Create", action: make).disabled(!ready).accessibilityIdentifier("project-make")
                        }
                    }
                }
            }
        }
        .tint(Tokens.Ink.primary)
        .sheet(isPresented: $choosing) {
            FolderPicker(host: nil, initialPath: place) { parent = $0 }.environment(model)
        }
        // Changed after a lost answer, it is another project.
        .onChange(of: [address, name, place, cloning ? "clone" : "empty"]) { if !asking { id = Self.newID() } }
        .task { await resume() }
        .task(id: job?.running == true ? job?.id : nil) { await follow() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("new-project-sheet")
    }

    @ViewBuilder
    private var form: some View {
        Picker("Kind", selection: $cloning) {
            Text("Empty folder").tag(false)
            Text("Clone").tag(true)
        }
        .pickerStyle(.segmented)
        .padding(.vertical, 12)
        .disabled(asking)
        if let problem {
            Text(problem)
                .foregroundStyle(Color(uiColor: Odin.Ink.failed))
                .padding(.bottom, 8)
                .accessibilityIdentifier("project-problem")
        }
        if cloning {
            field("Address", "https://, git@ or owner/name", $address)
                .keyboardType(.URL)
                .accessibilityIdentifier("project-address")
        }
        field("Name", cloning ? Self.name(in: address) ?? "Name" : "Name", $name)
            .focused($writing)
            .accessibilityIdentifier("project-name")
        Button { choosing = true } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text("Where").font(Font(Odin.font(Odin.caption))).foregroundStyle(Tokens.Ink.tertiary)
                HStack(spacing: 8) {
                    Text(place).lineLimit(2).truncationMode(.head).multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    Image(uiImage: OdinIcon.chevronRight.image(12)).foregroundStyle(Tokens.Ink.tertiary)
                }
            }
            .padding(.vertical, 10)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(asking)
        .accessibilityIdentifier("project-where")
        .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
    }

    private func field(_ title: String, _ hint: String, _ text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(Font(Odin.font(Odin.caption))).foregroundStyle(Tokens.Ink.tertiary).accessibilityHidden(true)
            TextField(hint, text: text)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityLabel(title)
                .disabled(asking)
        }
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
    }

    private func progress(_ job: ProjectJob) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(job.name).font(Font(Odin.font(17, .medium)))
                Text(job.path).font(Font(Odin.font(Odin.caption))).foregroundStyle(Tokens.Ink.tertiary)
            }
            VStack(alignment: .leading, spacing: 8) {
                if let percent = job.percent {
                    ProgressView(value: Double(min(max(percent, 0), 100)), total: 100)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
                HStack {
                    Text(job.step ?? "Starting")
                    Spacer()
                    if let percent = job.percent { Text("\(percent)%").monospacedDigit() }
                }
                .font(Font(Odin.font(Odin.caption)))
                .foregroundStyle(Tokens.Ink.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("project-progress")
            Button("Cancel", action: cancel)
                .buttonStyle(.plain)
                .foregroundStyle(Tokens.Ink.secondary)
                .frame(minHeight: 44)
                .contentShape(.rect)
                .disabled(asking)
                .accessibilityIdentifier("project-cancel")
        }
        .padding(.top, 20)
    }

    // MARK: - Making it

    private func make() {
        writing = false
        asking = true
        problem = nil
        let (id, name, parent, address) = (id, trimmed(name), place, cloning ? trimmed(address) : nil)
        UserDefaults.standard.set(id, forKey: Self.lastKey)
        Task {
            defer { asking = false }
            do {
                let client = try model.requireLiveClient()
                take(try await untilAnswered { try await client.makeProject(id: id, name: name, parent: parent, cloning: address) })
            } catch {
                // Said no: the next try is another one. Not answered: the same.
                if (error as? DiriClient.Failure)?.isLost != true { self.id = Self.newID() }
                Haptics.play(.refused)
                problem = ScheduleStore.words(error)
            }
        }
    }

    private func cancel() {
        guard let job else { return }
        asking = true
        Task {
            defer { asking = false }
            guard let client = try? model.requireLiveClient(), let answer = try? await untilAnswered({ try await client.cancelProject(job.id) }) else { return }
            take(answer)
        }
    }

    /// Shows one still being made, or why the last one failed while away.
    private func resume() async {
        guard let jobs = try? await model.requireLiveClient().projectJobs(), job == nil, !asking else { return }
        let last = UserDefaults.standard.string(forKey: Self.lastKey)
        if let mine = jobs.first(where: { $0.id == last }), mine.running || mine.state == "failed" {
            take(mine)
        } else if let running = jobs.first(where: \.running) {
            take(running)
        }
        if job == nil, !cloning { writing = true }
    }

    private func follow() async {
        while !Task.isCancelled, let job, job.running {
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, let jobs = try? await model.requireLiveClient().projectJobs() else { continue }
            guard !Task.isCancelled else { return }
            if let new = jobs.first(where: { $0.id == job.id }) {
                take(new)
            } else {
                self.job = nil // the Mac no longer knows it
                id = Self.newID()
            }
        }
    }

    private func take(_ new: ProjectJob) {
        guard !new.running else {
            job = new
            return
        }
        job = nil
        id = Self.newID()
        UserDefaults.standard.removeObject(forKey: Self.lastKey)
        switch new.state {
        case "done":
            Haptics.play(.done)
            Task { await model.refresh() }
            onDone(new.path)
            dismiss()
        case "failed":
            Haptics.play(.refused)
            cloning = new.kind == "clone"
            if name.isEmpty { name = new.name }
            parent = (new.path as NSString).deletingLastPathComponent
            problem = new.error ?? "It didn’t work."
        default:
            break // cancelled
        }
    }

    private func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Beside the project used last.
    static func usualParent(_ projects: [Project]) -> String {
        projects.first { ($0.host ?? "").isEmpty && $0.root?.hasPrefix("/") == true }
            .flatMap(\.root).map { ($0 as NSString).deletingLastPathComponent } ?? "~"
    }

    /// The folder a clone gets when none is named, as git picks it.
    static func name(in address: String) -> String? {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        guard let cut = text.lastIndex(where: { $0 == "/" || $0 == ":" }) else { return nil }
        var name = String(text[text.index(after: cut)...])
        if name.hasSuffix(".git") { name.removeLast(4) }
        return name.isEmpty ? nil : name
    }
}
