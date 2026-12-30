import SwiftUI

/// A space's name, colour, theme and icon, as on the Mac. Every choice is made
/// at once.
struct SpaceEditor: View {
    let id: String
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var looks: [SpaceLook] = []
    @State private var problem: String?
    @FocusState private var writing: Bool

    private var space: Space? { model.spaces[id] }

    var body: some View {
        VStack(spacing: 0) {
            if let space {
                header(space)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if let problem {
                            Text(problem)
                                .foregroundStyle(Color(uiColor: Odin.Ink.failed))
                                .padding(.bottom, 14)
                        }
                        colors(space)
                        if !looks.isEmpty { themes(space).padding(.top, 22) }
                        icons(space).padding(.top, 22)
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                    .padding(.bottom, 24)
                }
                .scrollDismissesKeyboard(.immediately)
            }
        }
        .font(Font(Odin.font(Odin.body)))
        .foregroundStyle(Tokens.Ink.primary)
        .background(Tokens.Ink.background.ignoresSafeArea())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("space-editor")
        .onAppear { name = space?.name ?? "" }
        .onChange(of: space == nil) { _, gone in if gone { dismiss() } }
        .task { looks = (try? await model.requireLiveClient().spaceLooks()) ?? [] }
        .task(id: name) {
            try? await Task.sleep(for: .milliseconds(400))
            if !Task.isCancelled { keepName() }
        }
        .onDisappear(perform: keepName)
    }

    private func keepName() {
        let words = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let space, !words.isEmpty, words != space.name else { return }
        change { try await model.rename(space: id, words) }
    }

    private func change(_ work: @escaping @MainActor () async throws -> Void) {
        Task {
            do {
                try await work()
                problem = nil
            } catch {
                Haptics.play(.refused)
                problem = error.localizedDescription
            }
        }
    }

    private func pick(_ work: @escaping @MainActor () async throws -> Void) {
        Haptics.play(.pick)
        change(work)
    }

    // MARK: - Parts

    private func header(_ space: Space) -> some View {
        HStack(spacing: 12) {
            SpaceMarkView(space: space).frame(width: 30, height: 30).accessibilityHidden(true)
            TextField("Name", text: $name)
                .font(Font(Odin.font(17, .medium)))
                .focused($writing)
                .submitLabel(.done)
                .onSubmit(keepName)
                .accessibilityIdentifier("space-name")
            Button { dismiss() } label: {
                Image(uiImage: OdinIcon.close.image(15))
                    .foregroundStyle(Tokens.Ink.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
        }
        .padding(.leading, 20)
        .padding(.trailing, 8)
        .padding(.top, 10)
        .frame(minHeight: 64)
        .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
    }

    private func colors(_ space: Space) -> some View {
        HStack(spacing: 0) {
            ForEach(ProjectStyles.colorNames, id: \.self) { color in
                choice(color.capitalized, chosen: space.color == color, round: true) {
                    Circle().fill(Color(uiColor: SpaceMark.color(color))).frame(width: 22, height: 22)
                } action: {
                    try await model.setColor(color, space: id)
                }
                .accessibilityIdentifier("space-color-" + color)
            }
        }
        .padding(.horizontal, -6)
    }

    private func themes(_ space: Space) -> some View {
        let worn = looks.first { $0.id == space.look }
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Theme")
                Spacer()
                Text(worn?.name ?? "Same as the app").foregroundStyle(Tokens.Ink.secondary)
            }
            LazyVGrid(columns: Self.columns, spacing: 0) {
                choice("Same as the app", chosen: worn == nil, round: true) {
                    Circle().strokeBorder(Tokens.Ink.tertiary, lineWidth: 1.5).frame(width: 26, height: 26)
                } action: {
                    try await model.setLook(nil, space: id)
                }
                .accessibilityIdentifier("space-look-app")
                ForEach(looks) { look in
                    choice(look.name, chosen: look.id == space.look, round: !look.skin) {
                        LookSwatch(look: look)
                    } action: {
                        try await model.setLook(look, space: id)
                    }
                    .accessibilityIdentifier("space-look-" + look.id)
                }
            }
            .padding(.horizontal, -8)
        }
    }

    private func icons(_ space: Space) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Icon")
            LazyVGrid(columns: Self.columns, spacing: 0) {
                icon(nil, space)
                ForEach(ProjectStyles.glyphNames, id: \.self) { icon($0, space) }
            }
            .padding(.horizontal, -8)
        }
    }

    private static let columns = [GridItem(.adaptive(minimum: 44), spacing: 0)]

    private func icon(_ glyph: String?, _ space: Space) -> some View {
        let chosen = space.icon == glyph
        return Button { pick { try await model.setIcon(glyph, space: id) } } label: {
            Group {
                if let glyph, let image = ProjectStyles.glyph(glyph, side: 20) {
                    Image(uiImage: image)
                } else {
                    Text(SpaceMark.letter(space.name)).font(.system(size: 17, weight: .semibold))
                }
            }
            .foregroundStyle(chosen ? .white : Tokens.Ink.secondary)
            .frame(width: 36, height: 36)
            .background(chosen ? Color(uiColor: SpaceMark.color(space.color)) : .clear, in: .circle)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(glyph?.capitalized ?? "First letter")
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityIdentifier("space-icon-" + (glyph ?? "letter"))
    }

    private func choice(_ label: String, chosen: Bool, round: Bool, @ViewBuilder _ swatch: () -> some View,
                        action: @escaping @MainActor () async throws -> Void) -> some View {
        Button { pick(action) } label: {
            swatch()
                .padding(4)
                .overlay {
                    if chosen { RoundedRectangle(cornerRadius: round ? 40 : 10, style: .continuous).strokeBorder(Tokens.Ink.primary, lineWidth: 2) }
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// A theme's page with its accent; a skin is square, as on the Mac.
private struct LookSwatch: View {
    let look: SpaceLook
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = scheme == .dark ? look.dark ?? look.light : look.light ?? look.dark
        let page = palette?[.page] ?? (scheme == .dark ? UIColor(white: 0.09, alpha: 1) : .white)
        let accent = palette?[.primary] ?? (scheme == .dark ? .white : UIColor(white: 0.09, alpha: 1))
        let shape = RoundedRectangle(cornerRadius: look.skin ? 7 : 13, style: .continuous)
        shape.fill(Color(uiColor: page))
            .overlay { shape.strokeBorder(Tokens.Ink.primary.opacity(0.22), lineWidth: 1) }
            .overlay { Circle().fill(Color(uiColor: accent)).frame(width: 11, height: 11) }
            .frame(width: 26, height: 26)
    }
}

private struct SpaceMarkView: UIViewRepresentable {
    let space: Space
    func makeUIView(context: Context) -> SpaceMark { SpaceMark() }
    func updateUIView(_ mark: SpaceMark, context: Context) { mark.set(space) }
}
