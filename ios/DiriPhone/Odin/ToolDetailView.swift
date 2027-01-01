import SwiftUI
import UIKit

/// Structured detail of one agent step: command, file diff, and output.
struct ToolDetailView: View {
    let step: ChatMessage.Step
    var sessionID = ""
    var client: DiriClient?
    var onOpenFile: ((String, Int?) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    private var detail: ChatMessage.Step.Detail { step.detail ?? .init() }
    private var diffLines: [DiffLine] { detail.diff.map(DiffLine.parse) ?? [] }
    private var outputFiles: [String] {
        let combined = [detail.output, step.subagent?.report].compactMap(\.self).joined(separator: "\n")
        let files = FileLinkParser.extractOutputFiles(from: combined)
        // What is shown above needs no link as well.
        return media.isEmpty ? files : files.filter { ![.image, .video, .audio].contains(FilePreviewKind.classify(path: $0)) }
    }

    private var media: [String] { detail.media ?? [] }

    private var copyPayload: String? {
        var parts: [String] = []
        if let command = detail.command, !command.isEmpty { parts.append(command) }
        if let diff = detail.diff, !diff.isEmpty { parts.append(diff) }
        if let output = detail.output, !output.isEmpty { parts.append(output) }
        if let report = step.subagent?.report, !report.isEmpty { parts.append(report) }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let subagent = step.subagent {
                        subagentSection(subagent)
                    }
                    if hasMeta { metaBar }
                    if !media.isEmpty { mediaSection }
                    if let command = detail.command, !command.isEmpty {
                        codeSection(title: "Command", text: command, surface: true)
                    }
                    if !diffLines.isEmpty {
                        diffSection
                    }
                    if let output = detail.output, !output.isEmpty {
                        codeSection(title: "Output", text: output, surface: false)
                    }
                    if !outputFiles.isEmpty, let onOpenFile {
                        outputFilesSection(outputFiles, onOpenFile: onOpenFile)
                    }
                }
            }
        }
        .background(Color(uiColor: Odin.Ink.surface1).ignoresSafeArea())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tool-detail-sheet")
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(step.label)
                .foregroundStyle(Tokens.Ink.primary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            if let copyPayload {
                Button {
                    UIPasteboard.general.string = copyPayload
                    Haptics.play(.light)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.4))
                        copied = false
                    }
                } label: {
                    Image(uiImage: (copied ? OdinIcon.check : OdinIcon.copy).image(15))
                        .foregroundStyle(copied ? Tokens.Ink.added : Tokens.Ink.secondary)
                        .frame(width: 40, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy")
            }
            Button { dismiss() } label: {
                Image(uiImage: OdinIcon.close.image(15))
                    .foregroundStyle(Tokens.Ink.secondary)
                    .frame(width: 40, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
        }
        .font(Font(Odin.font(13.5, .medium)))
        .padding(.leading, 20)
        .padding(.trailing, 8)
        .frame(height: 54)
        .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
    }

    private var hasMeta: Bool {
        !(detail.filePath ?? "").isEmpty || !(detail.pattern ?? "").isEmpty || !(detail.url ?? "").isEmpty
            || (detail.add ?? 0) > 0 || (detail.del ?? 0) > 0
            || (detail.exitCode.map { $0 != 0 } ?? false)
    }

    private var metaBar: some View {
        HStack(spacing: 10) {
            if let filePath = detail.filePath, !filePath.isEmpty, let onOpenFile {
                Button {
                    onOpenFile(filePath, nil)
                } label: {
                    HStack(spacing: 5) {
                        Text(filePath)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(Color(uiColor: Odin.Ink.link))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(uiImage: OdinIcon.chevronRight.image(10))
                            .foregroundStyle(Tokens.Ink.tertiary)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Preview \(filePath)")
            } else if let subject = [detail.filePath, detail.url, detail.pattern].compactMap({ $0 }).first(where: { !$0.isEmpty }) {
                Text(subject)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(Tokens.Ink.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            if (detail.add ?? 0) > 0 || (detail.del ?? 0) > 0 {
                HStack(spacing: 6) {
                    if let add = detail.add, add > 0 { Text("+\(add)").foregroundStyle(Tokens.Ink.added) }
                    if let del = detail.del, del > 0 { Text("−\(del)").foregroundStyle(Tokens.Ink.removed) }
                }
                .font(.caption.monospacedDigit())
            }
            if let code = detail.exitCode, code != 0 {
                Text("Exit \(code)")
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(Tokens.Ink.removed)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
    }

    private var mediaSection: some View {
        VStack(spacing: 10) {
            ForEach(media, id: \.self) { path in
                let view = StepMedia(path: path, sessionID: sessionID, client: client) { onOpenFile?(path, nil) }
                if MediaBlockView.isAudio(path) {
                    view.frame(height: MediaBlockView.audioHeight)
                } else {
                    view.aspectRatio(16 / 9, contentMode: .fit)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
    }

    private func outputFilesSection(_ paths: [String], onOpenFile: @escaping (String, Int?) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Files")
                .font(.caption.weight(.medium))
                .foregroundStyle(Tokens.Ink.tertiary)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(paths, id: \.self) { path in
                    Button {
                        onOpenFile(path, nil)
                    } label: {
                        HStack(spacing: 8) {
                            Image(uiImage: OdinIcon.file.image(13))
                                .foregroundStyle(Tokens.Ink.secondary)
                            Text(path)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(Color(uiColor: Odin.Ink.link))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Image(uiImage: OdinIcon.chevronRight.image(10))
                                .foregroundStyle(Tokens.Ink.tertiary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(Color(uiColor: Odin.Ink.surface2), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
    }

    private func codeSection(title: String, text: String, surface: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(Tokens.Ink.tertiary)
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(Tokens.Ink.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(surface ? 12 : 0)
                .background(surface ? Color(uiColor: Odin.Ink.surface2) : .clear, in: RoundedRectangle(cornerRadius: 8))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
    }

    private var diffSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Changes")
                .font(.caption.weight(.medium))
                .foregroundStyle(Tokens.Ink.tertiary)
                .padding(.horizontal, 20)
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(diffLines.enumerated()), id: \.offset) { _, line in
                    DiffLineView(line: line)
                }
            }
        }
        .padding(.vertical, 14)
        .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
    }

    @ViewBuilder
    private func subagentSection(_ sub: ChatMessage.Step.Subagent) -> some View {
        HStack(spacing: 10) {
            Text(sub.type.flatMap { $0.isEmpty ? nil : $0 } ?? "Subagent")
                .font(Font(Odin.font(12.5, .medium)))
                .foregroundStyle(Tokens.Ink.secondary)
            if let duration = Self.formatDuration(sub.durationMs) {
                Text(duration)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Tokens.Ink.tertiary)
            }
            Spacer(minLength: 8)
            Text(Self.statusLabel(sub.status))
                .font(.caption.weight(.medium))
                .foregroundStyle(Self.statusColor(sub.status))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }

        if let steps = sub.steps, !steps.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Steps")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Tokens.Ink.tertiary)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(steps.enumerated()), id: \.offset) { _, line in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Circle()
                                .fill(Tokens.Ink.tertiary.opacity(0.65))
                                .frame(width: 5, height: 5)
                            Text(line)
                                .font(Font(Odin.font(12.5)))
                                .foregroundStyle(Tokens.Ink.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
        }

        if let report = sub.report, !report.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Report")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Tokens.Ink.tertiary)
                Text(report)
                    .font(Font(Odin.font(13.5)))
                    .foregroundStyle(Tokens.Ink.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
        }
    }

    private static func statusLabel(_ status: String) -> String {
        switch status {
        case "running": "Running"
        case "failed": "Failed"
        default: "Completed"
        }
    }

    private static func statusColor(_ status: String) -> Color {
        switch status {
        case "running": Color(uiColor: Odin.Ink.running)
        case "failed": Tokens.Ink.removed
        default: Tokens.Ink.tertiary
        }
    }

    private static func formatDuration(_ raw: String?) -> String? {
        guard let raw, let ms = Double(raw), ms > 0 else { return nil }
        if ms < 1000 { return "\(Int(ms))ms" }
        let sec = ms / 1000
        if sec < 60 { return String(format: "%.1fs", sec) }
        return SidebarOutline.worked(sec)
    }
}

/// A step's picture, video or audio, drawn as in a reply.
private struct StepMedia: UIViewRepresentable {
    let path: String
    let sessionID: String
    let client: DiriClient?
    let onOpen: () -> Void

    func makeUIView(context _: Context) -> MediaBlockView { MediaBlockView() }

    func updateUIView(_ view: MediaBlockView, context _: Context) {
        view.onOpen = { _, _ in onOpen() }
        view.configure(alt: "", url: path, isVideo: FilePreviewKind.classify(path: path) == .video, sessionID: sessionID, client: client)
    }
}

/// Full-screen sheet for reading and acting on a proposed plan.
struct PlanDetailView: View {
    let plan: String
    let onApprove: () -> Void
    let onDismissPlan: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    private var blocks: [MarkdownBlock] { MarkdownBlock.parse(plan) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Plan")
                    .foregroundStyle(Tokens.Ink.primary)
                Spacer()
                Button {
                    UIPasteboard.general.string = plan
                    Haptics.play(.light)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.4))
                        copied = false
                    }
                } label: {
                    Image(uiImage: (copied ? OdinIcon.check : OdinIcon.copy).image(15))
                        .foregroundStyle(copied ? Tokens.Ink.added : Tokens.Ink.secondary)
                        .frame(width: 40, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy plan")
                Button { dismiss() } label: {
                    Image(uiImage: OdinIcon.close.image(15))
                        .foregroundStyle(Tokens.Ink.secondary)
                        .frame(width: 40, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }
            .font(Font(Odin.font(13.5, .medium)))
            .padding(.leading, 20)
            .padding(.trailing, 8)
            .frame(height: 54)
            .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }

            ScrollView {
                MarkdownPage(blocks: blocks)
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: 8) {
                Spacer()
                Button {
                    dismiss()
                    onDismissPlan()
                } label: {
                    Text("Dismiss")
                        .font(Font(Odin.font(13, .medium)))
                        .foregroundStyle(Tokens.Ink.secondary)
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("plan-sheet-dismiss")

                Button {
                    dismiss()
                    onApprove()
                } label: {
                    Text("Approve plan")
                        .font(Font(Odin.font(13, .medium)))
                        .foregroundStyle(Tokens.Ink.onPrimary)
                        .padding(.horizontal, 16)
                        .frame(height: 36)
                        .background(Tokens.Ink.primary, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("plan-sheet-approve")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .overlay(alignment: .top) { Tokens.Ink.hairline.frame(height: 1) }
        }
        .background(Color(uiColor: Odin.Ink.surface1).ignoresSafeArea())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("plan-detail-sheet")
    }
}

/// Markdown on a page of its own: a plan, a pull request, a review comment.
struct MarkdownPage: View {
    let blocks: [MarkdownBlock]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in view(block) }
        }
    }

    @ViewBuilder
    private func view(_ block: MarkdownBlock) -> some View {
        switch block {
        case let .heading(level, text):
            Text(text)
                .font(Font(Odin.font(level == 1 ? 17.5 : level == 2 ? 15.5 : 14, .semibold)))
                .foregroundStyle(Tokens.Ink.primary)
                .padding(.top, 4)
                .textSelection(.enabled)
        case let .paragraph(text):
            Text(text)
                .font(Font(Odin.font(14)))
                .foregroundStyle(Tokens.Ink.primary)
                .textSelection(.enabled)
        case let .item(marker, depth, text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(marker)
                    .font(Font(Odin.font(14)))
                    .foregroundStyle(Tokens.Ink.tertiary)
                Text(text)
                    .font(Font(Odin.font(14)))
                    .foregroundStyle(Tokens.Ink.primary)
                    .textSelection(.enabled)
            }
            .padding(.leading, CGFloat(min(depth, 3)) * 16)
        case let .code(_, code):
            Text(code)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(Tokens.Ink.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Color(uiColor: Odin.Ink.surface2), in: RoundedRectangle(cornerRadius: 8))
        case let .quote(text):
            Text(text)
                .font(Font(Odin.font(14)))
                .foregroundStyle(Tokens.Ink.secondary)
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    Tokens.Ink.hairline.frame(width: 2)
                }
        case let .media(alt, url, _):
            Text(alt.isEmpty ? (url as NSString).lastPathComponent : alt)
                .font(Font(Odin.font(13)))
                .foregroundStyle(Tokens.Ink.secondary)
        case .rule:
            Tokens.Ink.hairline.frame(height: 1).padding(.vertical, 4)
        case let .table(header, rows):
            VStack(alignment: .leading, spacing: 4) {
                Text(header.map { String($0.characters) }.joined(separator: "  ·  "))
                    .font(Font(Odin.font(12.5, .medium)))
                    .foregroundStyle(Tokens.Ink.secondary)
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    Text(row.map { String($0.characters) }.joined(separator: "  ·  "))
                        .font(Font(Odin.font(12.5)))
                        .foregroundStyle(Tokens.Ink.primary)
                }
            }
        }
    }
}
