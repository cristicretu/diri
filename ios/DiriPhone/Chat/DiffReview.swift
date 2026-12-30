import Foundation
import Observation

struct DiffRowID: Hashable {
    var path: String
    var row: Int
}

/// Comments being written on a session's changes: which lines are picked, and
/// where the waiting comments show. A comment is with the message from its
/// first letter, so closing the changes or the app loses nothing.
@MainActor
@Observable
final class DiffReview {
    /// The comment on the picked lines. Without words it is only a choice of lines.
    private(set) var current: DiffComment?
    /// The picked rows of `current`'s file. None when its lines are gone.
    private(set) var rows: ClosedRange<Int>?
    /// The last end of `rows` that was moved, which goes on moving.
    private var movesFirst = false
    /// `current` as it was before it was opened again.
    private var before: DiffComment?
    private var lines: [String: [DiffLine]] = [:]
    /// Where each comment shows. One that is not here has lost its lines.
    private var places: [UUID: Int] = [:]
    private var files: Set<String>?
    private let store: ChatStore

    init(_ store: ChatStore) { self.store = store }

    /// A chat, or an agent in a terminal. A shell has nobody to read it.
    static func isFor(_ session: SessionRecord) -> Bool {
        !session.isNote && (session.surface == .chat || session.effectiveKind != .shell)
    }

    var comments: [DiffComment] { store.comments.filter(\.isWritten) }

    // MARK: - The changes

    /// The Mac's list of changed files arrived. The ones with comments on them are to be opened.
    func listed(_ changed: [FileChange]) -> Set<String> {
        let binary = Set(changed.filter { $0.binary == true }.map(\.path))
        files = Set(changed.map(\.path))
        for path in binary { lines[path] = [] }
        return files!.intersection(store.comments.map(\.path))
    }

    /// A file's lines arrived. It can have changed since a comment was written:
    /// the comment goes along with its lines.
    func show(_ shown: [DiffLine], of path: String) {
        lines[path] = shown
        for index in store.comments.indices where store.comments[index].path == path {
            let comment = store.comments[index]
            guard let found = DiffComments.find(comment, in: shown) else { places[comment.id] = nil; continue }
            places[comment.id] = found.row
            if found.comment != comment { store.comments[index] = found.comment }
        }
    }

    /// The comments that show under a row.
    func comments(under row: Int, of path: String) -> [DiffComment] {
        comments.filter { $0.path == path && places[$0.id] == row && $0.id != current?.id }
    }

    /// The comments whose lines are not in the file's changes now.
    func lost(in path: String) -> [DiffComment] {
        guard lines[path] != nil else { return [] }
        return comments.filter { $0.path == path && places[$0.id] == nil && $0.id != current?.id }
    }

    /// The comments on files that have no changes now.
    var unlisted: [DiffComment] {
        guard let files else { return [] }
        return comments.filter { !files.contains($0.path) && $0.id != current?.id }
    }

    // MARK: - Picking lines

    /// Whether a file with lines to pick is on screen.
    var canPick: Bool { lines.values.contains { $0.contains { $0.number != nil } } }

    func isPicked(_ row: Int, of path: String) -> Bool { current?.path == path && rows?.contains(row) == true }

    /// The first tap picks a line and the next ones stretch the choice to where
    /// they land. A tap on an end leaves only that line, and one on the only
    /// line lets go of it.
    func tap(_ row: Int, of path: String) {
        guard let shown = lines[path], shown.indices.contains(row), shown[row].number != nil else { return }
        // A comment that lost its lines gets new ones.
        if let current, current.path == path, rows == nil { return pick(row ... row, of: path) }
        guard let rows, current?.path == path, isWhole(min(row, rows.lowerBound) ... max(row, rows.upperBound), shown) else {
            finish()
            return pick(row ... row, of: path)
        }
        if rows == row ... row {
            if current?.isWritten != true { cancel() }
        } else if row == rows.lowerBound || row == rows.upperBound {
            pick(row ... row, of: path)
        } else {
            movesFirst = row < rows.lowerBound || (row < rows.upperBound && row - rows.lowerBound < rows.upperBound - row)
            pick(movesFirst ? row ... rows.upperBound : rows.lowerBound ... row, of: path)
        }
    }

    /// One line up or down, for a tap that landed beside it.
    func nudge(_ by: Int) {
        guard let path = current?.path, let next = nudged(by) else { return }
        pick(next, of: path)
    }

    /// The picked line to keep in view.
    var anchor: DiffRowID? {
        guard let current, let rows else { return nil }
        return DiffRowID(path: current.path, row: movesFirst ? rows.lowerBound : rows.upperBound)
    }

    func canNudge(_ by: Int) -> Bool { nudged(by) != nil }

    private func nudged(_ by: Int) -> ClosedRange<Int>? {
        guard let path = current?.path, let shown = lines[path], let rows else { return nil }
        let next = rows.count == 1 ? rows.lowerBound + by ... rows.lowerBound + by
            : movesFirst ? min(rows.lowerBound + by, rows.upperBound) ... rows.upperBound
            : rows.lowerBound ... max(rows.upperBound + by, rows.lowerBound)
        guard shown.indices.contains(next.lowerBound), shown.indices.contains(next.upperBound), isWhole(next, shown) else { return nil }
        return next
    }

    /// Lines the diff leaves out can't be commented on, and so nothing across them.
    private func isWhole(_ rows: ClosedRange<Int>, _ shown: [DiffLine]) -> Bool { !shown[rows].contains { $0.number == nil } }

    private func pick(_ picked: ClosedRange<Int>, of path: String) {
        guard let shown = lines[path], var made = DiffComments.make(on: picked, of: shown, in: path) else { return }
        if let current { (made.id, made.text) = (current.id, current.text) }
        rows = picked
        current = made
        places[made.id] = picked.upperBound
        keep()
    }

    // MARK: - Writing

    var text: String {
        get { current?.text ?? "" }
        set {
            guard current != nil, current?.text != newValue else { return }
            current?.text = newValue
            keep()
        }
    }

    var isNew: Bool { before == nil }

    private func keep() {
        guard let current else { return }
        let index = store.comments.firstIndex { $0.id == current.id }
        if !current.isWritten {
            if let index { store.comments.remove(at: index) }
        } else if let index { store.comments[index] = current } else { store.comments.append(current) }
    }

    /// A waiting comment, opened to change.
    func edit(_ id: UUID) {
        finish()
        guard let comment = store.comments.first(where: { $0.id == id }) else { return }
        (current, before) = (comment, comment)
        movesFirst = false
        guard let row = places[id], let shown = lines[comment.path] else { return }
        let first = shown[...row].lastIndex { $0.number(on: comment.side) == comment.first } ?? row
        rows = first ... row
    }

    /// The comment is written. One left without words is gone.
    func finish() {
        (current, before, rows, movesFirst) = (nil, nil, nil, false)
    }

    /// Lets go of the lines. What was there before comes back.
    func cancel() {
        if let current {
            store.comments.removeAll { $0.id == current.id && before == nil }
            if let before {
                self.current = before
                keep()
                if let shown = lines[before.path] { places[before.id] = DiffComments.find(before, in: shown)?.row }
            }
        }
        finish()
    }

    func remove(_ comment: DiffComment) {
        store.drop([comment])
        if current?.id == comment.id { finish() }
    }
}
