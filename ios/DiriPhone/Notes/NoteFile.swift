import Foundation

/// A note's file. `schemaVersion` sits beside the note's own fields instead of
/// around them, so a build from before versions still reads the file: going
/// back to an older Diri does not hide anyone's notes.
enum NoteFile {
    static let schemaVersion = 1

    static func encode(_ note: LocalNote) throws -> Data {
        try JSONEncoder().encode(V1(note: note))
    }

    /// The note, and what to replace the file with when it was an older one.
    static func read(_ data: Data) throws -> (note: LocalNote, upgraded: Data?) {
        switch try Stored.version(of: data) {
        case 0:
            let note = migrate0To1(try Stored.decode(V0.self, from: data))
            return (note, try Stored.checked(note, encode: encode) { try Stored.decode(V1.self, from: $0).note })
        case 1: return (try Stored.decode(V1.self, from: data).note, nil)
        case let version where version > schemaVersion: throw Stored.Problem.newer(version)
        case let version: throw Stored.Problem.unreadable("version \(version)")
        }
    }

    private struct V1: Codable {
        var note: LocalNote

        private enum Stamp: String, CodingKey { case schemaVersion }

        init(note: LocalNote) { self.note = note }
        init(from decoder: Decoder) throws { note = try LocalNote(from: decoder) }

        func encode(to encoder: Encoder) throws {
            try note.encode(to: encoder)
            var stamp = encoder.container(keyedBy: Stamp.self)
            try stamp.encode(NoteFile.schemaVersion, forKey: .schemaVersion)
        }
    }

    // MARK: - Version 0, frozen

    /// Notes as written before files had a version. Never changes.
    struct V0: Codable {
        var id: String
        var gateway: String?
        var folder: String?
        var projectID: String
        var project: String?
        var markdown: String
        var version: String?
        var unsaved: Bool
        var createdAt: Double
        var updatedAt: Double
        var readAt: Double?
    }

    static func migrate0To1(_ old: V0) -> LocalNote {
        LocalNote(id: old.id, gateway: old.gateway, folder: old.folder, projectID: old.projectID, project: old.project, markdown: old.markdown,
                  version: old.version, unsaved: old.unsaved, createdAt: old.createdAt, updatedAt: old.updatedAt, readAt: old.readAt)
    }
}
