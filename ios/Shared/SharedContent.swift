import Foundation
import ImageIO
import UniformTypeIdentifiers

/// What another app gave the share sheet, with its files already copied into
/// the item's folder.
struct SharedContent: Equatable, Sendable {
    var texts: [String] = []
    var links: [URL] = []
    /// A web page's title, which comes beside its link.
    var caption: String?
    var files: [ShareItem.File] = []
    /// What could not be taken, in words for the person.
    var problems: [String] = []

    var isEmpty: Bool { texts.isEmpty && links.isEmpty && files.isEmpty }

    /// The shared words as they go into the message.
    var words: String {
        let text = texts.joined(separator: "\n\n")
        // Many apps share a sentence that already ends in its link.
        let left = links.map(\.absoluteString).filter { !text.contains($0) }
        guard !left.isEmpty else { return text }
        let title = text.isEmpty ? caption.flatMap { left.contains($0) || $0.isEmpty ? nil : $0 } : nil
        return [text, ([title].compactMap { $0 } + left).joined(separator: "\n")].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// The message: what was typed, then what was shared.
    func message(_ line: String) -> String {
        [line.trimmingCharacters(in: .whitespacesAndNewlines), words].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

/// Reads what was shared, one thing after another: an extension has about
/// 120 MB, which two large photos opened at once would use up.
enum SharedReader {
    static let mostFiles = 10

    @MainActor
    static func read(_ items: [NSExtensionItem], box: ShareBox, key: String) async -> SharedContent {
        var content = SharedContent()
        for item in items {
            for provider in item.attachments ?? [] { await take(provider, into: &content, folder: box.folder(key)) }
            let caption = item.attributedContentText?.string.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if caption.isEmpty || content.texts.contains(caption) { continue }
            // Words of their own when nothing else was shared, else a title.
            if content.isEmpty, content.problems.isEmpty { content.texts.append(caption) } else { content.caption = caption }
        }
        return content
    }

    @MainActor
    private static func take(_ provider: NSItemProvider, into content: inout SharedContent, folder: URL) async {
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        // A link is also "data" to iOS, so it never counts as a file's type.
        let data = types.filter { $0.conforms(to: .data) && !$0.conforms(to: .url) }
        let isFile = types.contains { $0.conforms(to: .fileURL) }
        var name = provider.suggestedName
        // Without one, the copy iOS hands over is only called "PDF document".
        if name == nil, isFile { name = try? await url(provider)?.lastPathComponent }
        do {
            if let type = data.first(where: { $0.conforms(to: .image) }) {
                try await file(provider, type, name, into: &content, folder)
            } else if isFile, let type = data.first {
                try await file(provider, type, name, into: &content, folder)
            } else if isFile {
                guard let url = try await url(provider) else { throw CocoaError(.fileReadUnknown) }
                let index = content.files.count
                try add(try store(url, name: name, type: nil, index: index, folder: folder), to: &content)
            } else if types.contains(where: { $0.conforms(to: .url) }) {
                if let url = try await url(provider), !content.links.contains(url) { content.links.append(url) }
            } else if types.contains(where: { $0.conforms(to: .text) }), let text = try await text(provider) {
                let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                // A message to the Mac holds 1 MB, and an agent far less.
                guard text.utf8.count <= 400_000 else { throw Problem(words: "This text is too long for a message. Share it as a file.") }
                if !text.isEmpty, !content.texts.contains(text) { content.texts.append(text) }
            } else if let type = data.first {
                try await file(provider, type, name, into: &content, folder)
            } else {
                content.problems.append("\(name ?? "Something") can’t be shared with diri.")
            }
        } catch let problem as Problem {
            content.problems.append(problem.words)
        } catch {
            content.problems.append("\(name ?? "Something shared") could not be read.")
        }
    }

    struct Problem: Error, Equatable { var words: String }

    @MainActor
    private static func file(_ provider: NSItemProvider, _ type: UTType, _ name: String?, into content: inout SharedContent, _ folder: URL) async throws {
        let index = content.files.count
        let taken: ShareItem.File = try await withCheckedThrowingContinuation { done in
            // The file is gone once this returns, so it is copied inside.
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                done.resume(with: Result {
                    guard let url else { throw error ?? CocoaError(.fileReadUnknown) }
                    return try store(url, name: name, type: type, index: index, folder: folder)
                })
            }
        }
        try add(taken, to: &content)
    }

    private static func add(_ file: ShareItem.File, to content: inout SharedContent) throws {
        guard content.files.count < mostFiles else { throw Problem(words: "Only the first \(mostFiles) files were added.") }
        content.files.append(file)
    }

    @MainActor
    private static func url(_ provider: NSItemProvider) async throws -> URL? {
        try await withCheckedThrowingContinuation { done in
            _ = provider.loadObject(ofClass: URL.self) { url, error in
                if let error { done.resume(throwing: error) } else { done.resume(returning: url) }
            }
        }
    }

    @MainActor
    private static func text(_ provider: NSItemProvider) async throws -> String? {
        try await withCheckedThrowingContinuation { done in
            _ = provider.loadObject(ofClass: String.self) { text, error in
                if let error { done.resume(throwing: error) } else { done.resume(returning: text) }
            }
        }
    }

    // MARK: - Files

    /// Copies one file into the item: a picture made small enough for an
    /// agent, anything else as it is.
    static func store(_ url: URL, name: String?, type: UTType?, index: Int, folder: URL) throws -> ShareItem.File {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let given = shown(name, url)
        let type = type ?? UTType(filenameExtension: url.pathExtension)
        if type?.conforms(to: .image) == true, let ext = picture(url, to: folder.appendingPathComponent("\(index)")) {
            return ShareItem.File(stored: "\(index).\(ext)", name: given, isPicture: true)
        }
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
        guard values.isDirectory != true else { throw Problem(words: "\(given) is a folder. Share the files in it.") }
        guard (values.fileSize ?? 0) > 0 else { throw Problem(words: "\(given) is empty.") }
        guard (values.fileSize ?? 0) <= ShareBox.largestFile else { throw Problem(words: "\(given) is over 12 MB, too large to share.") }
        let stored = "\(index).file"
        try FileManager.default.copyItem(at: url, to: folder.appendingPathComponent(stored))
        return ShareItem.File(stored: stored, name: given, isPicture: false)
    }

    /// The name the other app gave, with the extension it may have left out.
    private static func shown(_ name: String?, _ url: URL) -> String {
        guard let name, !name.isEmpty else { return url.lastPathComponent }
        let ext = url.pathExtension
        return ext.isEmpty || !(name as NSString).pathExtension.isEmpty ? name : "\(name).\(ext)"
    }

    /// Writes a copy at most 2000 px on its long side, which is what agents
    /// read, and says which kind it is. ImageIO reads it down to that size
    /// without opening all of it first.
    static func picture(_ url: URL, to base: URL) -> String? {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let small = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: 2000,
                      kCGImageSourceShouldCacheImmediately: false,
                  ] as CFDictionary) else { return nil }
            // A JPEG turns what is see-through black.
            let clear = ![.none, .noneSkipFirst, .noneSkipLast].contains(small.alphaInfo)
            for (ext, type) in clear ? [("png", UTType.png), ("jpg", .jpeg)] : [("jpg", .jpeg)] {
                let to = base.appendingPathExtension(ext)
                guard let destination = CGImageDestinationCreateWithURL(to as CFURL, type.identifier as CFString, 1, nil) else { continue }
                CGImageDestinationAddImage(destination, small, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
                guard CGImageDestinationFinalize(destination) else { continue }
                if ((try? to.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) <= ShareBox.largestFile { return ext }
                try? FileManager.default.removeItem(at: to)
            }
            return nil
        }
    }
}
