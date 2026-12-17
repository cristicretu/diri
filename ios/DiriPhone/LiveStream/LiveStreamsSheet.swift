import SwiftUI
import UIKit

/// Remembers recently opened live stream URLs on this device.
@MainActor
enum RecentLiveStreams {
    private static let key = "liveStream.recentEndpoints"
    private static let maxCount = 5

    static func load() -> [LiveStreamEndpoint] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([LiveStreamEndpoint].self, from: data)
        else { return [] }
        return list
    }

    static func record(_ endpoint: LiveStreamEndpoint) {
        var list = load().filter { $0.wsURL != endpoint.wsURL }
        list.insert(endpoint, at: 0)
        if list.count > maxCount {
            list = Array(list.prefix(maxCount))
        }
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func remove(_ endpoint: LiveStreamEndpoint) {
        let list = load().filter { $0.wsURL != endpoint.wsURL }
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

/// Sheet for picking a live Mac window discovered from the paired gateway
/// (`GET /api/cua/streams`) or opening any `lan_url` / `tailscale_url` / `diri://stream` link.
struct LiveStreamsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let onOpenStream: ([LiveStreamEndpoint]) -> Void

    @State private var streams: [DiscoveredLiveStream] = []
    @State private var loading = false
    @State private var loadNote: String?
    @State private var urlInput = ""
    @State private var urlError: String?
    @State private var recent: [LiveStreamEndpoint] = []

    var body: some View {
        VStack(spacing: 0) {
            header

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    discoveredSection
                    manualConnectSection
                    if !recent.isEmpty {
                        recentSection
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(Color(uiColor: Odin.Ink.surface1).ignoresSafeArea())
        .accessibilityIdentifier("live-streams-sheet")
        .task {
            recent = RecentLiveStreams.load()
            await refresh()
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            Text("Live screen")
                .foregroundStyle(Tokens.Ink.primary)

            Spacer()

            Button {
                Task { await refresh() }
            } label: {
                Image(uiImage: OdinIcon.refresh.image(15))
                    .foregroundStyle(Tokens.Ink.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(loading)
            .accessibilityLabel("Refresh streams")

            Button { dismiss() } label: {
                Image(uiImage: OdinIcon.close.image(15))
                    .foregroundStyle(Tokens.Ink.secondary)
                    .frame(width: 44, height: 44)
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

    // MARK: - Auto-Discovered Mac Streams

    private var discoveredSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader(model.host.isEmpty ? "Active on Mac" : "Active on \(model.host)")

            if loading && streams.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Checking active streams…")
                        .font(.subheadline)
                        .foregroundStyle(Tokens.Ink.tertiary)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
            } else if streams.isEmpty {
                Text(loadNote ?? "No active window streams on your Mac.")
                    .font(.subheadline)
                    .foregroundStyle(Tokens.Ink.tertiary)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
            } else {
                ForEach(streams) { stream in
                    Button {
                        openDiscovered(stream)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "macwindow")
                                .font(.system(size: 16, weight: .regular))
                                .foregroundStyle(Tokens.Ink.secondary)
                                .frame(width: 24)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(stream.displayTitle)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(Tokens.Ink.primary)
                                    .lineLimit(1)

                                Text(streamSummary(stream))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(Tokens.Ink.tertiary)
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 8)

                            Image(uiImage: OdinIcon.chevronRight.image(13))
                                .foregroundStyle(Tokens.Ink.tertiary)
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 13)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
                }
            }
        }
    }

    private func streamSummary(_ stream: DiscoveredLiveStream) -> String {
        var parts: [String] = []
        if stream.width > 0 && stream.height > 0 {
            parts.append("\(stream.width)×\(stream.height)")
        }
        if stream.idle == true {
            parts.append("Idle")
        } else if let fps = stream.fps, fps > 0 {
            parts.append("\(Int(fps.rounded())) fps")
        }
        if stream.interactive == false {
            parts.append("View only")
        }
        return parts.isEmpty ? "Port \(stream.port)" : parts.joined(separator: " · ")
    }

    // MARK: - Manual URL Connect

    private var manualConnectSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader("Open stream URL")

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    TextField("http://100.x.x.x:port/?token=…", text: $urlInput)
                        .font(.system(size: 14, design: .monospaced))
                        .foregroundStyle(Tokens.Ink.primary)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .submitLabel(.go)
                        .onSubmit(openManualURL)
                        .padding(.horizontal, 12)
                        .frame(height: 42)
                        .background(Tokens.Ink.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .stroke(Tokens.Ink.hairline, lineWidth: 1)
                        }
                        .accessibilityIdentifier("live-url-input")

                    Button("Paste") {
                        if let pasted = UIPasteboard.general.string {
                            urlInput = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                            urlError = nil
                        }
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Tokens.Ink.secondary)
                    .padding(.horizontal, 12)
                    .frame(height: 42)
                    .background(Tokens.Ink.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .stroke(Tokens.Ink.hairline, lineWidth: 1)
                    }
                    .buttonStyle(.plain)
                }

                if let urlError {
                    Text(urlError)
                        .font(.caption)
                        .foregroundStyle(Tokens.Ink.danger)
                }

                Button(action: openManualURL) {
                    Text("Connect")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Tokens.Ink.onPrimary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 42)
                        .background(Tokens.Ink.primary, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .opacity(urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.4 : 1)
                .accessibilityIdentifier("live-connect-button")
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 18)
            .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
        }
    }

    // MARK: - Recent Streams

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader("Recent")
            ForEach(recent) { endpoint in
                HStack(spacing: 12) {
                    Button {
                        launch(endpoint)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(endpoint.title ?? endpoint.hostDisplay)
                                .font(.subheadline)
                                .foregroundStyle(Tokens.Ink.primary)
                                .lineLimit(1)
                            Text(endpoint.hostDisplay)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(Tokens.Ink.tertiary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)

                    Button {
                        RecentLiveStreams.remove(endpoint)
                        recent = RecentLiveStreams.load()
                    } label: {
                        Image(uiImage: OdinIcon.close.image(12))
                            .foregroundStyle(Tokens.Ink.tertiary)
                            .frame(width: 34, height: 34)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove recent stream")
                }
                .padding(.leading, 20)
                .padding(.trailing, 12)
                .padding(.vertical, 10)
                .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
            }
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.medium))
            .foregroundStyle(Tokens.Ink.tertiary)
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 6)
    }

    // MARK: - Actions

    private func refresh() async {
        guard model.liveGateway != nil else {
            streams = []
            loadNote = "Connect to your Mac to list active streams, or paste a stream URL below."
            return
        }
        loading = true
        loadNote = nil
        defer { loading = false }

        do {
            streams = try await model.liveStreams()
        } catch {
            streams = []
            loadNote = "No active streams found on your Mac. You can still paste a stream URL below."
        }
    }

    private func openDiscovered(_ stream: DiscoveredLiveStream) {
        let gateway = model.liveGateway?.endpoint
        let candidates = stream.candidateEndpoints(
            gatewayBaseURL: gateway?.baseURL,
            gatewayToken: gateway?.token
        )
        guard !candidates.isEmpty else {
            urlError = "Could not build a reachable address for this stream."
            return
        }
        launch(candidates)
    }

    private func openManualURL() {
        guard let endpoint = LiveStreamEndpoint.parse(urlInput) else {
            urlError = "Enter an http://, ws://, or diri://stream URL."
            return
        }
        urlError = nil
        launch([endpoint])
    }

    private func launch(_ endpoint: LiveStreamEndpoint) {
        launch([endpoint])
    }

    private func launch(_ endpoints: [LiveStreamEndpoint]) {
        guard let primary = endpoints.first else { return }
        Haptics.play(.pick)
        RecentLiveStreams.record(primary)
        onOpenStream(endpoints)
    }
}
