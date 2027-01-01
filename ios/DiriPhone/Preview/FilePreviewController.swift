import AVFoundation
import AVKit
import ImageIO
import PDFKit
import QuickLook
import UIKit
import WebKit

/// What kind of preview a file opens with, matching desktop's `file_open.odin`.
enum FilePreviewKind: Equatable, Sendable {
    case video
    case audio
    case html
    case image
    case svg
    case pdf
    case markdown
    case code(language: String?)
    case other

    /// Ogg files play on newer systems only. On the others they open as any file does, to share.
    static let systemPlaysOgg = AVURLAsset.audiovisualTypes().contains(AVFileType("org.xiph.ogg-audio"))
    static let oggExtensions: Set<String> = ["ogg", "oga", "opus"]

    static func classify(path: String, mime: String? = nil, hintKind: String? = nil, playsOgg: Bool = systemPlaysOgg) -> FilePreviewKind {
        let clean = path.split(separator: "?").first.map(String.init) ?? path
        let ext = (clean as NSString).pathExtension.lowercased()
        if oggExtensions.contains(ext) { return playsOgg ? .audio : .other }
        switch ext {
        case "mp4", "mov", "m4v", "webm", "mkv": return .video
        case "mp3", "m4a", "wav", "aac", "flac", "aif", "aiff", "caf": return .audio
        case "html", "htm": return .html
        case "svg": return .svg
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "bmp", "avif", "ico": return .image
        case "pdf": return .pdf
        case "md", "markdown", "mdx": return .markdown
        case "txt", "log", "out", "err", "csv", "diff", "patch", "json", "yaml", "yml", "toml",
             "xml", "css", "js", "mjs", "cjs", "ts", "tsx", "jsx", "swift", "odin", "rs", "go",
             "py", "rb", "c", "h", "cc", "cpp", "cxx", "hpp", "m", "mm", "metal", "shader",
             "glsl", "wgsl", "sh", "bash", "zsh", "fish", "ps1", "java", "kt", "cs", "php",
             "lua", "zig", "sql", "graphql", "proto", "lean", "ini", "cfg", "conf", "env", "plist":
            return .code(language: ext)
        default: break
        }
        let base = (clean as NSString).lastPathComponent
        if ["Makefile", "Dockerfile", "Gemfile", "Rakefile", "Procfile", "Justfile", "Podfile", "Brewfile", "CMakeLists.txt"].contains(base) {
            return .code(language: nil)
        }
        if let hintKind {
            switch hintKind {
            case "video": return .video
            case "audio": return .audio
            case "html": return .html
            case "image": return .image
            case "pdf": return .pdf
            case "markdown": return .markdown
            case "code", "text": return .code(language: ext.isEmpty ? nil : ext)
            default: break
            }
        }
        if let mime = mime?.lowercased() {
            if mime.hasPrefix("video/") { return .video }
            if mime.hasPrefix("audio/") { return .audio }
            if mime.hasPrefix("text/html") { return .html }
            if mime.contains("svg") { return .svg }
            if mime.hasPrefix("image/") { return .image }
            if mime.hasPrefix("application/pdf") { return .pdf }
            if mime.hasPrefix("text/markdown") { return .markdown }
            if mime.hasPrefix("text/") || mime.contains("json") || mime.contains("javascript") || mime.contains("xml") {
                return .code(language: ext.isEmpty ? nil : ext)
            }
        }
        return .other
    }
}

/// Shared on-device cache for inline images, video thumbnails, and downloaded local media files, so
/// scrolling a chat never re-fetches an MP4 or PNG that is still the same on the Mac. An agent often
/// writes a new video to the path of the old one, so each use asks the Mac whether it changed.
@MainActor
final class SessionMediaCache {
    static let shared = SessionMediaCache()

    /// Posted with a thumb's key when a newer one took its place.
    static let thumbChanged = Notification.Name("SessionMediaCache.thumbChanged")

    struct MediaThumb {
        let image: UIImage
        let duration: Double?
        let aspect: CGFloat
        var version: String?
    }

    private struct LocalFile {
        let url: URL
        let version: String?
        /// The file this one replaced, kept because a player may still have it open.
        let replaced: URL?
    }

    private var thumbs: [String: MediaThumb] = [:]
    private var localFiles: [String: LocalFile] = [:]
    private var inflightThumbs: [String: Task<MediaThumb?, Never>] = [:]
    private var inflightFiles: [String: Task<LocalFile, Error>] = [:]

    func cachedThumb(for key: String) -> MediaThumb? { thumbs[key] }

    /// The file as the Mac has it now. Without an answer from the Mac, the copy already here.
    func localFile(client: DiriClient, route: String, ext: String) async throws -> URL {
        try await currentFile(client: client, route: route, ext: ext).url
    }

    private func currentFile(client: DiriClient, route: String, ext: String) async throws -> LocalFile {
        let key = "\(client.endpoint.baseURL.absoluteString)|\(route)"
        if let task = inflightFiles[key] { return try await task.value }
        let task = Task<LocalFile, Error> {
            let known = localFiles[key].flatMap { FileManager.default.fileExists(atPath: $0.url.path) ? $0 : nil }
            if let known, await !client.fileChanged(route: route, since: known.version) { return known }
            do {
                let (url, version) = try await client.downloadFileToDisk(route: route, suggestedExtension: ext)
                if let old = known?.replaced { try? FileManager.default.removeItem(at: old) }
                let file = LocalFile(url: url, version: version, replaced: known?.url)
                localFiles[key] = file
                return file
            } catch {
                if let known { return known }
                throw error
            }
        }
        inflightFiles[key] = task
        defer { inflightFiles[key] = nil }
        return try await task.value
    }

    /// The picture as the Mac has it now. `cachedThumb` has the last one, to show meanwhile.
    func thumb(client: DiriClient?, sessionID: String, url rawURL: String, isVideo: Bool) async -> MediaThumb? {
        let key = "\(sessionID)|\(rawURL)|\(isVideo ? "v" : "i")"
        if let task = inflightThumbs[key] { return await task.value }
        let known = thumbs[key]
        let task = Task<MediaThumb?, Never> {
            guard let result = await loadThumb(client: client, sessionID: sessionID, rawURL: rawURL, isVideo: isVideo, known: known) else { return known }
            if result.image === known?.image { return known }
            if thumbs.count > 120 { thumbs.removeAll() }
            thumbs[key] = result
            if known != nil { NotificationCenter.default.post(name: Self.thumbChanged, object: key) }
            return result
        }
        inflightThumbs[key] = task
        defer { inflightThumbs[key] = nil }
        return await task.value
    }

    private func loadThumb(client: DiriClient?, sessionID: String, rawURL: String, isVideo: Bool, known: MediaThumb?) async -> MediaThumb? {
        let isWeb = rawURL.hasPrefix("https://") || rawURL.hasPrefix("http://")
        if isWeb, let known { return known }
        if isVideo {
            if isWeb {
                guard let webURL = URL(string: rawURL) else { return nil }
                return await Self.videoThumb(url: webURL)
            }
            guard let client else { return nil }
            let route = rawURL.hasPrefix("/api/") ? rawURL : client.sessionFileRoute(sessionID: sessionID, path: rawURL)
            let ext = (rawURL as NSString).pathExtension
            guard let file = try? await currentFile(client: client, route: route, ext: ext.isEmpty ? "mp4" : ext) else { return nil }
            if let known, known.version == file.version { return known }
            var thumb = await Self.videoThumb(url: file.url)
            thumb?.version = file.version
            return thumb
        } else {
            let data: Data?
            var version: String?
            if isWeb, let webURL = URL(string: rawURL) {
                data = try? await URLSession.shared.data(from: webURL).0
            } else if let client {
                let route = rawURL.hasPrefix("/api/") ? rawURL : client.sessionFileRoute(sessionID: sessionID, path: rawURL)
                if let known, await !client.fileChanged(route: route, since: known.version) { return known }
                let answer = try? await client.fetchRawFile(route: route)
                data = answer?.data
                version = answer?.version
            } else {
                data = nil
            }
            guard let data, let image = Self.decodeImage(data: data, maxDimension: 1200) else { return nil }
            let aspect = image.size.height > 0 ? image.size.width / image.size.height : 16.0 / 9.0
            return MediaThumb(image: image, duration: nil, aspect: aspect, version: version)
        }
    }

    static func decodeImage(data: Data, maxDimension: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return UIImage(data: data)
        }
        let count = CGImageSourceGetCount(source)
        if count > 1 {
            // Animated GIF / WebP
            var frames: [UIImage] = []
            var duration: Double = 0
            let limit = min(count, 60)
            for i in 0 ..< limit {
                if let cg = CGImageSourceCreateImageAtIndex(source, i, nil) {
                    frames.append(UIImage(cgImage: cg))
                    let props = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any]
                    let gif = props?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
                    let delay = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
                        ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double)
                        ?? 0.1
                    duration += max(delay, 0.02)
                }
            }
            if !frames.isEmpty {
                return UIImage.animatedImage(with: frames, duration: max(duration, 0.2))
            }
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
        ]
        if let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            return UIImage(cgImage: cg)
        }
        return UIImage(data: data)
    }

    private static func videoThumb(url: URL) async -> MediaThumb? {
        let asset = AVURLAsset(url: url)
        let duration: Double? = await {
            guard let cm = try? await asset.load(.duration) else { return nil }
            let s = CMTimeGetSeconds(cm)
            return s.isFinite && s > 0 ? s : nil
        }()
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 960)
        return await withCheckedContinuation { cont in
            let time = CMTime(seconds: min(0.2, (duration ?? 1) * 0.1), preferredTimescale: 600)
            generator.generateCGImageAsynchronously(for: time) { cgImage, _, _ in
                if let cgImage {
                    let image = UIImage(cgImage: cgImage)
                    let aspect = image.size.height > 0 ? image.size.width / image.size.height : 16.0 / 9.0
                    cont.resume(returning: MediaThumb(image: image, duration: duration, aspect: aspect))
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
    }
}

/// Serves a local HTML file and its relative CSS/JS/images/media from the Mac gateway inside
/// `WKWebView` under `diri-file://mac/<path>`, injecting the gateway's auth token cleanly.
final class SessionFileSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "diri-file"

    private let client: DiriClient
    private let sessionID: String
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var cancelled: Set<ObjectIdentifier> = []
    private let lock = NSLock()

    init(client: DiriClient, sessionID: String) {
        self.client = client
        self.sessionID = sessionID
    }

    static func pageURL(for path: String) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "mac"
        let normalized = path.hasPrefix("/") ? path : "/" + path
        components.path = normalized
        return components.url
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        // `diri-file://mac/foo/bar.html` -> `foo/bar.html` (or `/abs/path` when root-relative).
        var rawPath = url.path
        if rawPath.hasPrefix("/") {
            let stripped = String(rawPath.dropFirst())
            let looksAbs = rawPath.hasPrefix("/Users/") || rawPath.hasPrefix("/tmp/") || rawPath.hasPrefix("/var/")
                || rawPath.hasPrefix("/private/") || rawPath.hasPrefix("/home/") || rawPath.hasPrefix("/opt/")
                || rawPath.hasPrefix("/Volumes/")
            rawPath = looksAbs ? rawPath : stripped
        }
        let rangeHeader = urlSchemeTask.request.value(forHTTPHeaderField: "Range")
        let key = ObjectIdentifier(urlSchemeTask as AnyObject)
        let client = self.client
        let sessionID = self.sessionID

        let task = Task { [weak self] in
            defer { self?.finishTask(key) }
            do {
                let route = client.sessionFileRoute(sessionID: sessionID, path: rawPath)
                let res = try await client.fetchRawFile(route: route, range: rangeHeader)
                guard !Task.isCancelled else { return }
                var headers: [String: String] = [
                    "Content-Type": res.mime,
                    "Content-Length": "\(res.data.count)",
                    "Accept-Ranges": "bytes",
                    "Access-Control-Allow-Origin": "*",
                ]
                if let contentRange = res.contentRange { headers["Content-Range"] = contentRange }
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: res.statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: headers
                ) ?? URLResponse(url: url, mimeType: res.mime, expectedContentLength: res.data.count, textEncodingName: nil)
                await MainActor.run {
                    guard self?.isCancelled(key) == false else { return }
                    urlSchemeTask.didReceive(response)
                    urlSchemeTask.didReceive(res.data)
                    urlSchemeTask.didFinish()
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard self?.isCancelled(key) == false else { return }
                    urlSchemeTask.didFailWithError(error)
                }
            }
        }
        lock.withLock { tasks[key] = task }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask as AnyObject)
        let task = lock.withLock { () -> Task<Void, Never>? in
            cancelled.insert(key)
            return tasks.removeValue(forKey: key)
        }
        task?.cancel()
    }

    private func isCancelled(_ key: ObjectIdentifier) -> Bool {
        lock.withLock { cancelled.contains(key) }
    }

    private func finishTask(_ key: ObjectIdentifier) {
        lock.withLock {
            tasks.removeValue(forKey: key)
            cancelled.remove(key)
        }
    }
}

/// Native preview for any file or output from a session: MP4/MOV video (AVPlayer), interactive
/// HTML (WKWebView with relative assets + Source toggle), zoomable images/GIFs, SVG, PDF (PDFKit),
/// formatted Markdown (+ Source toggle), syntax-highlighted code/logs with line jump, and Quick Look.
@MainActor
final class FilePreviewController: UIViewController, UIScrollViewDelegate, WKNavigationDelegate, QLPreviewControllerDataSource {
    enum Source: Sendable {
        case sessionFile(path: String, line: Int? = nil, messageID: String? = nil)
        case gatewayRoute(route: String, name: String, kind: String? = nil)
        case remoteURL(URL, name: String, isVideo: Bool = false)

        var displayName: String {
            switch self {
            case let .sessionFile(path, _, _): return (path as NSString).lastPathComponent
            case let .gatewayRoute(_, name, _): return name
            case let .remoteURL(url, name, _): return name.isEmpty ? url.lastPathComponent : name
            }
        }

        var subtitle: String? {
            switch self {
            case let .sessionFile(path, line, _):
                let dir = (path as NSString).deletingLastPathComponent
                let lineSuffix = line.map { $0 > 0 ? "Line \($0)" : nil } ?? nil
                let parts = [dir.isEmpty || dir == "." ? nil : dir, lineSuffix].compactMap(\.self)
                return parts.isEmpty ? nil : parts.joined(separator: " · ")
            case .gatewayRoute:
                return nil
            case let .remoteURL(url, _, _):
                return url.host
            }
        }
    }

    private let client: DiriClient?
    private let sessionID: String
    private let source: Source
    private let initialKind: FilePreviewKind

    private let bar = UIView()
    private let barLine = UIView()
    private let titleLabel = UILabel(Odin.font(14, .medium), Odin.Ink.text)
    private let subtitleLabel = UILabel(Odin.font(11.5), Odin.Ink.muted)
    private let modeControl = UISegmentedControl(items: ["Preview", "Source"])
    private let copyButton = OdinButton(.copy, 15, label: "Copy")
    private let shareButton = OdinButton(frame: .zero)
    private let closeButton = OdinButton(.close, 16, label: "Close")
    private let contentHost = UIView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let noticeLabel = UILabel(Odin.font(14), Odin.Ink.secondary, lines: 0)

    private var kind: FilePreviewKind
    private var loadedData: Data?
    private var loadedText: String?
    private var localFileURL: URL?
    private var resolvedPath: String?
    private var showingSource = false
    private var wrapLines = true

    private var webView: WKWebView?
    private var playerController: AVPlayerViewController?
    private var imageScroll: UIScrollView?
    private var imageView: UIImageView?
    private var pdfView: PDFView?
    private var textScroll: UIScrollView?
    private var markdownScroll: UIScrollView?
    private var loadTask: Task<Void, Never>?

    init(client: DiriClient?, sessionID: String, source: Source) {
        self.client = client
        self.sessionID = sessionID
        self.source = source
        switch source {
        case let .sessionFile(path, line, _):
            let baseKind = FilePreviewKind.classify(path: path)
            // When a link specifies a line number in HTML/Markdown, open straight to source at that line.
            if let line, line > 0, case .html = baseKind {
                initialKind = baseKind
                showingSource = true
            } else if let line, line > 0, case .markdown = baseKind {
                initialKind = baseKind
                showingSource = true
            } else {
                initialKind = baseKind
            }
        case let .gatewayRoute(_, name, hint):
            initialKind = FilePreviewKind.classify(path: name, hintKind: hint)
        case let .remoteURL(url, name, isVideo):
            initialKind = isVideo ? .video : FilePreviewKind.classify(path: name.isEmpty ? url.lastPathComponent : name)
        }
        kind = initialKind
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = Odin.Ink.surface1
        view.accessibilityIdentifier = "file-preview-screen"

        bar.backgroundColor = Odin.Ink.surface1
        barLine.backgroundColor = Odin.Ink.border
        titleLabel.text = source.displayName
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.accessibilityIdentifier = "file-preview-title"
        subtitleLabel.text = source.subtitle
        subtitleLabel.lineBreakMode = .byTruncatingHead
        subtitleLabel.isHidden = source.subtitle == nil

        modeControl.selectedSegmentIndex = showingSource ? 1 : 0
        modeControl.addTarget(self, action: #selector(modeChanged), for: .valueChanged)
        modeControl.isHidden = !supportsSourceToggle
        modeControl.accessibilityIdentifier = "file-preview-mode"

        copyButton.tintColor = Odin.Ink.secondary
        copyButton.isHidden = true
        copyButton.onTap = { [weak self] in self?.copyText() }
        copyButton.accessibilityIdentifier = "file-preview-copy"

        shareButton.setImage(UIImage(systemName: "square.and.arrow.up", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .regular)), for: .normal)
        shareButton.tintColor = Odin.Ink.secondary
        shareButton.accessibilityLabel = "Share"
        shareButton.accessibilityIdentifier = "file-preview-share"
        shareButton.isEnabled = false
        shareButton.onTap = { [weak self] in self?.shareFile() }

        closeButton.tintColor = Odin.Ink.text
        closeButton.onTap = { [weak self] in self?.dismiss(animated: true) }
        closeButton.accessibilityIdentifier = "file-preview-close"

        noticeLabel.textAlignment = .center
        noticeLabel.isHidden = true
        noticeLabel.accessibilityIdentifier = "file-preview-notice"
        spinner.color = Odin.Ink.muted
        spinner.hidesWhenStopped = true

        for v in [contentHost, bar, barLine] as [UIView] { view.addSubview(v) }
        for v in [titleLabel, subtitleLabel, modeControl, copyButton, shareButton, closeButton] as [UIView] { bar.addSubview(v) }
        for v in [spinner, noticeLabel] as [UIView] { contentHost.addSubview(v) }

        loadTask = Task { await load() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil {
            loadTask?.cancel()
            playerController?.player?.pause()
        }
    }

    override var canBecomeFirstResponder: Bool { true }
    override var keyCommands: [UIKeyCommand]? { [EscapeKey.command(#selector(closeKey))] }
    @objc private func closeKey() { dismiss(animated: true) }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
    }

    private var supportsSourceToggle: Bool {
        switch kind {
        case .html, .markdown, .svg: return true
        default: return false
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let safe = view.safeAreaInsets
        let top = safe.top
        let barHeight: CGFloat = supportsSourceToggle ? 92 : 54
        let rowH: CGFloat = 50
        let btn: CGFloat = 44
        bar.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: top + barHeight)
        let midY = top + rowH / 2
        closeButton.frame = CGRect(x: bar.bounds.width - safe.right - 6 - btn, y: midY - btn / 2, width: btn, height: btn)
        shareButton.frame = closeButton.frame.offsetBy(dx: -btn + 2, dy: 0)
        copyButton.frame = shareButton.frame.offsetBy(dx: -btn + 2, dy: 0)
        let rightEdge = (copyButton.isHidden ? shareButton.frame.minX : copyButton.frame.minX) - 6
        let leftEdge = safe.left + 16
        let titleW = max(0, rightEdge - leftEdge)
        if subtitleLabel.isHidden {
            let h = ceil(titleLabel.font.lineHeight)
            titleLabel.frame = CGRect(x: leftEdge, y: midY - h / 2, width: titleW, height: h)
        } else {
            let h1 = ceil(titleLabel.font.lineHeight), h2 = ceil(subtitleLabel.font.lineHeight)
            let y0 = midY - (h1 + h2 + 2) / 2
            titleLabel.frame = CGRect(x: leftEdge, y: y0, width: titleW, height: h1)
            subtitleLabel.frame = CGRect(x: leftEdge, y: y0 + h1 + 2, width: titleW, height: h2)
        }
        if !modeControl.isHidden {
            let segW = min(bar.bounds.width - safe.left - safe.right - 32, 220)
            modeControl.frame = CGRect(x: (bar.bounds.width - segW) / 2, y: top + rowH + 4, width: segW, height: 30)
        }
        barLine.frame = CGRect(x: 0, y: bar.frame.maxY, width: view.bounds.width, height: 1 / max(traitCollection.displayScale, 1))
        contentHost.frame = CGRect(x: 0, y: barLine.frame.maxY, width: view.bounds.width, height: max(0, view.bounds.height - barLine.frame.maxY))
        spinner.center = CGPoint(x: contentHost.bounds.midX, y: contentHost.bounds.midY)
        noticeLabel.frame = contentHost.bounds.insetBy(dx: 28, dy: 24)
        for sub in contentHost.subviews where sub !== spinner && sub !== noticeLabel {
            sub.frame = contentHost.bounds
        }
        layoutImageZoom()
    }

    // MARK: - Loading

    private func load() async {
        spinner.startAnimating()
        defer { spinner.stopAnimating() }

        do {
            switch source {
            case let .sessionFile(path, _, messageID):
                guard let client else { showNotice("No Mac connected."); return }
                let route = client.sessionFileRoute(sessionID: sessionID, path: path, messageID: messageID)
                let info = try? await client.sessionFileInfo(sessionID: sessionID, path: path, messageID: messageID)
                if let info {
                    resolvedPath = info.path
                    kind = FilePreviewKind.classify(path: info.name, mime: info.mime, hintKind: info.kind)
                    if let sub = subtitleWithSize(size: info.size) {
                        subtitleLabel.text = sub
                        subtitleLabel.isHidden = false
                    }
                }
                modeControl.isHidden = !supportsSourceToggle
                view.setNeedsLayout()

                switch kind {
                case .video, .audio:
                    let ext = (path as NSString).pathExtension
                    let local = try await SessionMediaCache.shared.localFile(client: client, route: route, ext: ext.isEmpty ? "mp4" : ext)
                    localFileURL = local
                    shareButton.isEnabled = true
                    showVideo(url: local)
                case .html:
                    let res = try await client.fetchRawFile(route: route)
                    loadedData = res.data
                    loadedText = String(data: res.data, encoding: .utf8) ?? String(decoding: res.data, as: UTF8.self)
                    localFileURL = writeTempShareFile(data: res.data, name: source.displayName)
                    shareButton.isEnabled = true
                    renderCurrentMode(htmlPath: resolvedPath ?? path)
                case .svg:
                    let res = try await client.fetchRawFile(route: route)
                    loadedData = res.data
                    loadedText = String(data: res.data, encoding: .utf8) ?? String(decoding: res.data, as: UTF8.self)
                    localFileURL = writeTempShareFile(data: res.data, name: source.displayName)
                    shareButton.isEnabled = true
                    renderCurrentMode(htmlPath: resolvedPath ?? path)
                case .image:
                    let res = try await client.fetchRawFile(route: route)
                    loadedData = res.data
                    localFileURL = writeTempShareFile(data: res.data, name: source.displayName)
                    shareButton.isEnabled = true
                    showImage(data: res.data)
                case .pdf:
                    let ext = "pdf"
                    let local = try await SessionMediaCache.shared.localFile(client: client, route: route, ext: ext)
                    localFileURL = local
                    shareButton.isEnabled = true
                    showPDF(url: local)
                case .markdown:
                    let res = try await client.fetchRawFile(route: route)
                    loadedData = res.data
                    loadedText = String(data: res.data, encoding: .utf8) ?? String(decoding: res.data, as: UTF8.self)
                    localFileURL = writeTempShareFile(data: res.data, name: source.displayName)
                    shareButton.isEnabled = true
                    renderCurrentMode(htmlPath: nil)
                case .code:
                    let res = try await client.fetchRawFile(route: route)
                    loadedData = res.data
                    loadedText = String(data: res.data, encoding: .utf8) ?? String(decoding: res.data, as: UTF8.self)
                    localFileURL = writeTempShareFile(data: res.data, name: source.displayName)
                    shareButton.isEnabled = true
                    showCode()
                case .other:
                    let ext = (path as NSString).pathExtension
                    let local = try await SessionMediaCache.shared.localFile(client: client, route: route, ext: ext)
                    localFileURL = local
                    shareButton.isEnabled = true
                    showQuickLookFallback(name: source.displayName, size: info?.size)
                }

            case let .gatewayRoute(route, name, _):
                guard let client else { showNotice("No Mac connected."); return }
                switch kind {
                case .video, .audio:
                    let ext = (name as NSString).pathExtension
                    let local = try await SessionMediaCache.shared.localFile(client: client, route: route, ext: ext.isEmpty ? "mp4" : ext)
                    localFileURL = local
                    shareButton.isEnabled = true
                    showVideo(url: local)
                default:
                    let res = try await client.fetchRawFile(route: route)
                    loadedData = res.data
                    kind = FilePreviewKind.classify(path: name, mime: res.mime)
                    modeControl.isHidden = !supportsSourceToggle
                    localFileURL = writeTempShareFile(data: res.data, name: name)
                    shareButton.isEnabled = true
                    switch kind {
                    case .image: showImage(data: res.data)
                    case .pdf: if let local = localFileURL { showPDF(url: local) }
                    case .html, .svg, .markdown:
                        loadedText = String(data: res.data, encoding: .utf8) ?? String(decoding: res.data, as: UTF8.self)
                        renderCurrentMode(htmlPath: nil)
                    case .code:
                        loadedText = String(data: res.data, encoding: .utf8) ?? String(decoding: res.data, as: UTF8.self)
                        showCode()
                    default:
                        showQuickLookFallback(name: name, size: Int64(res.data.count))
                    }
                }

            case let .remoteURL(url, name, _):
                switch kind {
                case .video, .audio:
                    showVideo(url: url)
                case .image:
                    let (data, _) = try await URLSession.shared.data(from: url)
                    loadedData = data
                    localFileURL = writeTempShareFile(data: data, name: name)
                    shareButton.isEnabled = true
                    showImage(data: data)
                default:
                    showWebURL(url)
                }
            }
        } catch {
            if Task.isCancelled { return }
            showNotice("Can’t open \(source.displayName). \(error.localizedDescription)")
        }
    }

    private func subtitleWithSize(size: Int64) -> String? {
        let sizeStr = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        if let base = source.subtitle { return "\(base) · \(sizeStr)" }
        return sizeStr
    }

    private func writeTempShareFile(data: Data, name: String) -> URL? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("diri-share-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safeName = name.replacingOccurrences(of: "/", with: "_")
        let url = dir.appendingPathComponent(safeName.isEmpty ? "file" : safeName)
        try? data.write(to: url)
        return url
    }

    // MARK: - View builders

    private func clearContent() {
        if let playerController {
            playerController.player?.pause()
            playerController.willMove(toParent: nil)
            playerController.view.removeFromSuperview()
            playerController.removeFromParent()
            self.playerController = nil
        }
        for sub in contentHost.subviews where sub !== spinner && sub !== noticeLabel {
            sub.removeFromSuperview()
        }
        webView = nil
        imageScroll = nil
        imageView = nil
        pdfView = nil
        textScroll = nil
        markdownScroll = nil
        copyButton.isHidden = true
    }

    private func renderCurrentMode(htmlPath: String?) {
        modeControl.selectedSegmentIndex = showingSource ? 1 : 0
        if showingSource {
            showCode()
            return
        }
        switch kind {
        case .html:
            if let client, let html = loadedText, let htmlPath, let pageURL = SessionFileSchemeHandler.pageURL(for: htmlPath) {
                showHTML(html: html, baseURL: pageURL, client: client)
            } else if let html = loadedText {
                showHTMLString(html)
            }
        case .svg:
            if let svg = loadedText {
                let wrapped = """
                <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=6">
                <style>html,body{margin:0;height:100%;display:flex;align-items:center;justify-content:center;background:transparent;}svg{max-width:100%;max-height:100%;height:auto;}</style>
                \(svg)
                """
                showHTMLString(wrapped)
            }
        case .markdown:
            showMarkdown()
        default:
            showCode()
        }
    }

    @objc private func modeChanged() {
        showingSource = modeControl.selectedSegmentIndex == 1
        Haptics.play(.pick)
        let htmlPath: String? = if case let .sessionFile(path, _, _) = source { resolvedPath ?? path } else { nil }
        renderCurrentMode(htmlPath: htmlPath)
    }

    private func showVideo(url: URL) {
        clearContent()
        let vc = AVPlayerViewController()
        let player = AVPlayer(url: url)
        vc.player = player
        vc.allowsPictureInPicturePlayback = true
        vc.view.backgroundColor = .black
        vc.view.accessibilityIdentifier = "file-preview-video"
        addChild(vc)
        vc.view.frame = contentHost.bounds
        contentHost.addSubview(vc.view)
        vc.didMove(toParent: self)
        playerController = vc
        player.play()
    }

    private func showHTML(html: String, baseURL: URL, client: DiriClient) {
        clearContent()
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.setURLSchemeHandler(SessionFileSchemeHandler(client: client, sessionID: sessionID), forURLScheme: SessionFileSchemeHandler.scheme)
        let web = WKWebView(frame: contentHost.bounds, configuration: config)
        web.navigationDelegate = self
        web.allowsBackForwardNavigationGestures = true
        web.isOpaque = false
        web.backgroundColor = Odin.Ink.surface1
        web.accessibilityIdentifier = "file-preview-html"
        contentHost.addSubview(web)
        webView = web
        web.loadHTMLString(html, baseURL: baseURL)
    }

    private func showHTMLString(_ html: String) {
        clearContent()
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        let web = WKWebView(frame: contentHost.bounds, configuration: config)
        web.navigationDelegate = self
        web.isOpaque = false
        web.backgroundColor = Odin.Ink.surface1
        web.accessibilityIdentifier = "file-preview-html"
        contentHost.addSubview(web)
        webView = web
        web.loadHTMLString(html, baseURL: nil)
    }

    private func showWebURL(_ url: URL) {
        clearContent()
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        let web = WKWebView(frame: contentHost.bounds, configuration: config)
        web.navigationDelegate = self
        web.accessibilityIdentifier = "file-preview-html"
        contentHost.addSubview(web)
        webView = web
        web.load(URLRequest(url: url))
    }

    private func showImage(data: Data) {
        clearContent()
        guard let img = SessionMediaCache.decodeImage(data: data, maxDimension: 4096) ?? UIImage(data: data) else {
            showNotice("Couldn’t decode this image.")
            return
        }
        let scroll = UIScrollView(frame: contentHost.bounds)
        scroll.delegate = self
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 6
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.backgroundColor = Odin.Ink.surface1
        scroll.accessibilityIdentifier = "file-preview-image"

        let iv = UIImageView(image: img)
        iv.contentMode = .scaleAspectFit
        scroll.addSubview(iv)
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(toggleImageZoom(_:)))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)

        contentHost.addSubview(scroll)
        imageScroll = scroll
        imageView = iv
        layoutImageZoom()
    }

    private func layoutImageZoom() {
        guard let scroll = imageScroll, let iv = imageView else { return }
        if scroll.zoomScale <= 1.01 {
            iv.frame = scroll.bounds
            scroll.contentSize = scroll.bounds.size
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        scrollView === imageScroll ? imageView : nil
    }

    @objc private func toggleImageZoom(_ tap: UITapGestureRecognizer) {
        guard let scroll = imageScroll else { return }
        if scroll.zoomScale > 1.05 {
            scroll.setZoomScale(1, animated: true)
        } else {
            let point = tap.location(in: imageView)
            let w = scroll.bounds.width / 2.5, h = scroll.bounds.height / 2.5
            scroll.zoom(to: CGRect(x: point.x - w / 2, y: point.y - h / 2, width: w, height: h), animated: true)
        }
    }

    private func showPDF(url: URL) {
        clearContent()
        let pdf = PDFView(frame: contentHost.bounds)
        pdf.autoScales = true
        pdf.displayMode = .singlePageContinuous
        pdf.backgroundColor = Odin.Ink.surface1
        pdf.document = PDFDocument(url: url)
        pdf.accessibilityIdentifier = "file-preview-pdf"
        contentHost.addSubview(pdf)
        pdfView = pdf
    }

    private func showMarkdown() {
        clearContent()
        guard let text = loadedText else { return }
        copyButton.isHidden = false
        let scroll = UIScrollView(frame: contentHost.bounds)
        scroll.alwaysBounceVertical = true
        scroll.backgroundColor = Odin.Ink.surface1
        scroll.accessibilityIdentifier = "file-preview-markdown"

        let blocks = MarkdownBlock.parse(text)
        let parts = ProsePart.split(blocks).map(SetPart.of)
        let pad: CGFloat = 18
        let colW = min(Odin.pt(640), max(200, contentHost.bounds.width - pad * 2))
        let left = (contentHost.bounds.width - colW) / 2
        var y: CGFloat = 16
        for (i, part) in parts.enumerated() {
            if i > 0 { y += Odin.pt(12) }
            let view: UIView
            let h: CGFloat
            switch part.part {
            case .text:
                let tv = ProseText()
                tv.attributedText = part.text
                view = tv
                h = part.height(colW)
            case .quote:
                let qv = QuoteView()
                qv.set(part)
                view = qv
                h = part.height(colW)
            case .code:
                let cv = CodeView()
                cv.set(part)
                view = cv
                h = part.height(colW)
            case .table:
                let tv = TableView()
                tv.set(part)
                view = tv
                h = part.height(colW)
            case .rule:
                let rv = RuleView()
                view = rv
                h = part.height(colW)
            case let .media(alt, url, isVideo):
                let mv = MediaBlockView()
                mv.configure(alt: alt, url: url, isVideo: isVideo, sessionID: sessionID, client: client)
                mv.onOpen = { [weak self] mediaURL, vid in
                    self?.openNestedMedia(url: mediaURL, isVideo: vid)
                }
                view = mv
                h = part.height(colW)
            }
            view.frame = CGRect(x: left, y: y, width: colW, height: h)
            scroll.addSubview(view)
            y += h
        }
        scroll.contentSize = CGSize(width: contentHost.bounds.width, height: y + 36)
        contentHost.addSubview(scroll)
        markdownScroll = scroll
    }

    private func openNestedMedia(url: String, isVideo: Bool) {
        let nextSource: Source = if let web = URL(string: url), url.hasPrefix("http://") || url.hasPrefix("https://") {
            .remoteURL(web, name: web.lastPathComponent, isVideo: isVideo)
        } else {
            .sessionFile(path: url)
        }
        present(FilePreviewController(client: client, sessionID: sessionID, source: nextSource), animated: true)
    }

    private func showCode() {
        clearContent()
        guard let text = loadedText else { return }
        copyButton.isHidden = false
        let lang: String? = switch kind {
        case let .code(l): l
        case .html: "html"
        case .svg: "xml"
        case .markdown: "md"
        default: nil
        }
        let targetLine: Int? = if case let .sessionFile(_, line, _) = source { line } else { nil }
        let scroll = UIScrollView(frame: contentHost.bounds)
        scroll.alwaysBounceVertical = true
        scroll.backgroundColor = Odin.Ink.surface1
        scroll.accessibilityIdentifier = "file-preview-code"

        let lines = text.components(separatedBy: "\n")
        let digits = max(2, String(lines.count).count)
        let font = Odin.mono(12)
        let lineH = Odin.pt(18.5)
        let gutterW = ceil(("0" as NSString).size(withAttributes: [.font: font]).width * CGFloat(digits)) + 18
        let codeW = max(contentHost.bounds.width - gutterW - 24, 240)
        let styled = NSMutableAttributedString(attributedString: Prose.code(text, language: lang))
        let pStyle = NSMutableParagraphStyle()
        pStyle.minimumLineHeight = lineH
        pStyle.maximumLineHeight = lineH
        styled.addAttribute(.paragraphStyle, value: pStyle, range: NSRange(location: 0, length: styled.length))

        let numbers = NSMutableAttributedString()
        let numStyle = NSMutableParagraphStyle()
        numStyle.minimumLineHeight = lineH
        numStyle.maximumLineHeight = lineH
        numStyle.alignment = .right
        let (codeHeight, starts) = Measure.lines(styled, width: codeW)
        for (idx, start) in starts.enumerated() {
            let lineNum = idx + 1
            let s = numStyle.mutableCopy() as! NSMutableParagraphStyle
            if idx + 1 < starts.count { s.paragraphSpacing = max(0, starts[idx + 1] - start - lineH) }
            let isTarget = targetLine == lineNum
            numbers.append(NSAttributedString(string: "\(lineNum)" + (idx + 1 < starts.count ? "\n" : ""), attributes: [
                .font: font,
                .foregroundColor: isTarget ? Odin.Ink.text : Odin.Ink.muted,
                .paragraphStyle: s,
            ]))
        }

        let topPad: CGFloat = 14
        if let targetLine, targetLine >= 1, targetLine <= starts.count {
            let y0 = topPad + starts[targetLine - 1]
            let y1 = targetLine < starts.count ? topPad + starts[targetLine] : topPad + codeHeight
            let band = UIView(frame: CGRect(x: 0, y: y0 - 2, width: contentHost.bounds.width, height: max(lineH, y1 - y0) + 4))
            band.backgroundColor = Odin.Ink.link.withAlphaComponent(0.12)
            scroll.addSubview(band)
        }

        let gutter = ProseText()
        gutter.isSelectable = false
        gutter.isUserInteractionEnabled = false
        gutter.attributedText = numbers
        gutter.frame = CGRect(x: 6, y: topPad, width: gutterW - 10, height: codeHeight)

        let body = ProseText()
        body.attributedText = styled
        body.frame = CGRect(x: gutterW + 6, y: topPad, width: codeW, height: codeHeight)

        scroll.addSubview(gutter)
        scroll.addSubview(body)
        scroll.contentSize = CGSize(width: contentHost.bounds.width, height: topPad + codeHeight + 36)
        contentHost.addSubview(scroll)
        textScroll = scroll

        if let targetLine, targetLine >= 1, targetLine <= starts.count {
            let y = max(0, topPad + starts[targetLine - 1] - contentHost.bounds.height * 0.3)
            let maxY = max(0, scroll.contentSize.height - contentHost.bounds.height)
            scroll.contentOffset = CGPoint(x: 0, y: min(y, maxY))
        }
    }

    private func showQuickLookFallback(name: String, size: Int64?) {
        clearContent()
        let stack = UIStackView()
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 12
        let title = UILabel(Odin.font(15, .medium), Odin.Ink.text)
        title.text = name
        let meta = UILabel(Odin.font(13), Odin.Ink.muted)
        meta.text = size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "Binary file"
        let openQL = OdinButton()
        openQL.setTitle("Quick Look", for: .normal)
        openQL.titleLabel?.font = Odin.font(13.5, .medium)
        openQL.setTitleColor(Odin.Ink.onPrimary, for: .normal)
        openQL.fill = Odin.Ink.primary
        openQL.contentEdgeInsets = UIEdgeInsets(top: 10, left: 20, bottom: 10, right: 20)
        openQL.onTap = { [weak self] in self?.openQuickLook() }
        for v in [title, meta, openQL] as [UIView] { stack.addArrangedSubview(v) }
        let container = UIView(frame: contentHost.bounds)
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        contentHost.addSubview(container)
    }

    private func openQuickLook() {
        guard localFileURL != nil else { return }
        let ql = QLPreviewController()
        ql.dataSource = self
        present(ql, animated: true)
    }

    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { localFileURL == nil ? 0 : 1 }
    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
        (localFileURL ?? URL(fileURLWithPath: "/")) as NSURL
    }

    // MARK: - Actions

    private func copyText() {
        guard let loadedText else { return }
        UIPasteboard.general.string = loadedText
        Haptics.play(.light)
        copyButton.setImage(OdinIcon.check.image(15), for: .normal)
        copyButton.tintColor = UIColor(Tokens.Ink.added)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.4))
            self?.copyButton.setImage(OdinIcon.copy.image(15), for: .normal)
            self?.copyButton.tintColor = Odin.Ink.secondary
        }
    }

    private func shareFile() {
        let items: [Any] = if let localFileURL { [localFileURL] } else if let loadedText { [loadedText] } else { [] }
        guard !items.isEmpty else { return }
        Haptics.play(.light)
        let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = shareButton
        sheet.popoverPresentationController?.sourceRect = shareButton.bounds
        present(sheet, animated: true)
    }

    private func showNotice(_ text: String) {
        noticeLabel.text = text
        noticeLabel.isHidden = false
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code == NSURLErrorCancelled { return }
        showNotice("Can’t display \(source.displayName). \(error.localizedDescription)")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code == NSURLErrorCancelled { return }
        showNotice("Can’t display \(source.displayName). \(error.localizedDescription)")
    }
}
