import SwiftUI

/// The lines of a changed file. Where the Mac takes comments, a tap picks one.
struct DiffRows: View {
    let path: String
    let lines: [DiffLine]
    let review: DiffReview?

    var body: some View {
        ForEach(Array(lines.enumerated()), id: \.offset) { row, line in
            if let review, line.number != nil {
                DiffRow(id: DiffRowID(path: path, row: row), line: line, review: review).id(DiffRowID(path: path, row: row))
            } else {
                DiffLineView(line: line)
            }
        }
    }
}

/// One line, picked or not, with the comments on it underneath.
private struct DiffRow: View {
    let id: DiffRowID
    let line: DiffLine
    let review: DiffReview

    var body: some View {
        let picked = review.isPicked(id.row, of: id.path)
        VStack(spacing: 0) {
            Button {
                Haptics.play(.pick)
                review.tap(id.row, of: id.path)
            } label: {
                DiffLineView(line: line)
                    .background(picked ? Color(uiColor: Odin.Ink.active) : .clear)
                    .overlay(alignment: .leading) { if picked { Tokens.Ink.primary.frame(width: 3) } }
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(line.kind == .added ? "Added" : line.kind == .removed ? "Removed" : "")
            .accessibilityAddTraits(picked ? .isSelected : [])
            .accessibilityIdentifier("diff-line-\(line.kind == .removed ? "old-" : "")\(line.number ?? 0)")
            ForEach(review.comments(under: id.row, of: id.path)) { comment in
                CommentRow(comment: comment, place: nil, onOpen: { review.edit(comment.id) }, onRemove: { review.remove(comment) })
                    .padding(.leading, 38)
                    .padding(.vertical, 2)
                    .background(Tokens.Ink.surface)
            }
        }
    }
}

/// Comments whose lines were changed or put back since. They are still sent,
/// with the lines they were written on.
struct LostComments: View {
    let review: DiffReview
    let comments: [DiffComment]

    var body: some View {
        ForEach(comments) { comment in
            CommentRow(comment: comment, place: "\(comment.place) · not in the changes now",
                       onOpen: { review.edit(comment.id) }, onRemove: { review.remove(comment) })
                .padding(.leading, 16)
                .padding(.vertical, 2)
                .background(Tokens.Ink.surface)
        }
    }
}

/// A waiting comment: a tap opens it to change, ✕ removes it.
struct CommentRow: View {
    let comment: DiffComment
    /// Said over the words where the lines are not right above them.
    let place: String?
    let onOpen: () -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 1) {
                    if let place {
                        Text(place).font(Font(Odin.font(11, .medium))).foregroundStyle(Tokens.Ink.tertiary).lineLimit(2)
                    }
                    Text(comment.text)
                        .font(Font(Odin.font(13)))
                        .foregroundStyle(Tokens.Ink.primary)
                        .lineLimit(place == nil ? 8 : 2)
                        .multilineTextAlignment(.leading)
                }
                .padding(.leading, 10)
                .overlay(alignment: .leading) { Color(uiColor: Odin.Ink.borderStrong).frame(width: 2) }
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Comment on \(comment.place): \(comment.text)")
            .accessibilityHint("Edits it")
            .accessibilityIdentifier("comment")
            Button(action: { Haptics.play(.light); onRemove() }) {
                Image(uiImage: OdinIcon.close.image(10))
                    .foregroundStyle(Tokens.Ink.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove comment")
            .accessibilityIdentifier("comment-remove")
        }
    }
}

/// The comments that go with what is typed for an agent in a terminal.
struct WaitingComments: View {
    let comments: [DiffComment]
    let onOpen: (DiffComment) -> Void
    let onRemove: (DiffComment) -> Void

    var body: some View {
        if comments.count > 2 {
            ScrollView { rows }.scrollBounceBehavior(.basedOnSize).frame(height: 148)
        } else {
            rows
        }
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(comments) { comment in
                CommentRow(comment: comment, place: comment.place, onOpen: { onOpen(comment) }, onRemove: { onRemove(comment) })
            }
        }
        .padding(.leading, 10)
    }
}

extension View {
    /// Puts the comment field, or what waits, under the changes.
    func commenting(_ review: DiffReview?, onWrite: @escaping () -> Void) -> some View {
        modifier(Commenting(review: review, onWrite: onWrite))
    }
}

private struct Commenting: ViewModifier {
    let review: DiffReview?
    let onWrite: () -> Void
    @FocusState private var writing: Bool
    @AppStorage("changes.commented") private var knows = false

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if let review { dock(review) }
                }
                .onChange(of: review?.anchor) { old, next in
                    guard let next else { return }
                    keepInView(next, proxy, center: old?.path != next.path)
                }
                .onChange(of: writing) { _, on in
                    // The keyboard takes half the screen: the lines stay above it.
                    if on, let anchor = review?.anchor { keepInView(anchor, proxy) }
                }
        }
    }

    /// Once the field or the keyboard has taken its room.
    private func keepInView(_ row: DiffRowID, _ proxy: ScrollViewProxy, center: Bool = false) {
        // Picked by hand it is on screen; opened from the message box it can be anywhere.
        let far = center && review?.isNew == false
        Task {
            try? await Task.sleep(for: .milliseconds(writing ? 350 : 50))
            withAnimation(.smooth(duration: 0.2)) { proxy.scrollTo(row, anchor: far ? .center : nil) }
        }
    }

    @ViewBuilder
    private func dock(_ review: DiffReview) -> some View {
        let count = review.comments.count
        if review.current != nil {
            bar { field(review) }
        } else if count > 0 {
            bar {
                HStack {
                    Text(count == 1 ? "1 comment" : "\(count) comments")
                        .foregroundStyle(Tokens.Ink.secondary)
                        .accessibilityIdentifier("comment-count")
                    Spacer(minLength: 12)
                    pill("Write message", enabled: true, action: onWrite)
                        .accessibilityIdentifier("comments-write")
                }
                .padding(.leading, 16)
                .padding(.trailing, 12)
                .padding(.vertical, 4)
            }
        } else if !knows, review.canPick {
            bar {
                Text("Tap a line to comment on it")
                    .foregroundStyle(Tokens.Ink.tertiary)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
        }
    }

    private func bar(@ViewBuilder _ content: () -> some View) -> some View {
        content()
            .font(Font(Odin.font(13.5)))
            .background(Color(uiColor: Odin.Ink.surface1).ignoresSafeArea())
            .overlay(alignment: .top) { Tokens.Ink.hairline.frame(height: 1) }
    }

    private func field(_ review: DiffReview) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(review.current?.place ?? "")
                        .foregroundStyle(Tokens.Ink.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityIdentifier("comment-place")
                    if review.rows == nil {
                        Text("Not in the changes now").font(Font(Odin.font(11.5))).foregroundStyle(Tokens.Ink.tertiary)
                    }
                }
                Spacer(minLength: 8)
                if review.rows != nil {
                    icon(.chevronUp, "One line up", enabled: review.canNudge(-1)) { Haptics.play(.pick); review.nudge(-1) }
                    icon(.chevronDown, "One line down", enabled: review.canNudge(1)) { Haptics.play(.pick); review.nudge(1) }
                }
                icon(.close, "Cancel", enabled: true) {
                    Haptics.play(.light)
                    writing = false
                    review.cancel()
                }
                .accessibilityIdentifier("comment-cancel")
            }
            .padding(.leading, 16)
            .padding(.trailing, 4)
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Leave a comment", text: Binding(get: { review.text }, set: { review.text = $0 }), axis: .vertical)
                    .lineLimit(1 ... 4)
                    .focused($writing)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(minHeight: 44)
                    .background(Color(uiColor: Odin.Ink.field), in: .rect(cornerRadius: 14, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color(uiColor: Odin.Ink.borderStrong))
                            .allowsHitTesting(false)
                    }
                    .accessibilityIdentifier("comment-field")
                pill(review.isNew ? "Comment" : "Save", enabled: !review.isNew || review.current?.isWritten == true) {
                    Haptics.play(.light)
                    knows = true
                    writing = false
                    review.finish()
                }
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityIdentifier("comment-save")
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
    }

    private func icon(_ icon: OdinIcon, _ label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(uiImage: icon.image(14))
                .foregroundStyle(Tokens.Ink.secondary)
                .opacity(enabled ? 1 : 0.35)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }

    private func pill(_ title: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(Font(Odin.font(13, .medium)))
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(Color(uiColor: enabled ? Odin.Ink.onPrimary : Odin.Ink.muted))
                .padding(.horizontal, 14)
                .frame(minHeight: 36)
                .background(Color(uiColor: enabled ? Odin.Ink.primary : Odin.Ink.active), in: Capsule())
                .frame(minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}
