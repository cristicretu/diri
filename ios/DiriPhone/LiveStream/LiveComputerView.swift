import SwiftUI
import UIKit

/// Full-screen interactive live viewer for a Mac window (`diri-reflex` hardware H.264)
/// or headless browser tab (`cua_stream` CDP JPEG).
struct LiveComputerView: View {
    enum InteractionMode: String, CaseIterable {
        case view = "View"
        case control = "Control"
    }

    enum DragMode: Equatable {
        case scroll
        case drag
    }

    private struct TapPulse: Identifiable, Equatable {
        let id = UUID()
        let point: CGPoint
        let isRightClick: Bool
    }

    private struct DragPreview: Equatable {
        var start: CGPoint
        var current: CGPoint
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var client: LiveStreamClient
    @State private var interactionMode: InteractionMode = .view
    @State private var dragMode: DragMode = .scroll
    @State private var hudVisible = true
    @State private var keyboardOpen = false
    @State private var typedText = ""
    @FocusState private var textFieldFocused: Bool

    @State private var zoomScale: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var stageSize: CGSize = .zero
    @State private var tapPulse: TapPulse?
    @State private var dragPreview: DragPreview?

    private let onClose: (() -> Void)?

    init(endpoint: LiveStreamEndpoint, onClose: (() -> Void)? = nil) {
        _client = State(initialValue: LiveStreamClient(endpoints: [endpoint]))
        self.onClose = onClose
    }

    init(endpoints: [LiveStreamEndpoint], onClose: (() -> Void)? = nil) {
        _client = State(initialValue: LiveStreamClient(endpoints: endpoints))
        self.onClose = onClose
    }

    private var stageBackground: Color {
        Color(red: 10 / 255, green: 10 / 255, blue: 11 / 255)
    }

    private var mapper: LiveStreamViewportMapper {
        LiveStreamViewportMapper(
            containerSize: stageSize,
            videoSize: client.videoSize,
            zoomScale: zoomScale,
            panOffset: panOffset
        )
    }

    var body: some View {
        ZStack {
            stageBackground.ignoresSafeArea()

            videoStage
                .ignoresSafeArea()

            if let preview = dragPreview {
                DragLineOverlay(start: preview.start, end: preview.current)
                    .allowsHitTesting(false)
                    .ignoresSafeArea()
            }

            if let pulse = tapPulse {
                TapIndicatorRing(point: pulse.point, isRightClick: pulse.isRightClick)
                    .id(pulse.id)
                    .allowsHitTesting(false)
                    .ignoresSafeArea()
            }

            if !client.hasReceivedFrame {
                connectionStatusOverlay
            }

            VStack(spacing: 0) {
                if hudVisible {
                    topHUD
                        .padding(.horizontal, 12)
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                Spacer(minLength: 0)

                if zoomScale > 1.02 && !keyboardOpen {
                    HStack {
                        Spacer()
                        Button {
                            withAnimation(.snappy(duration: 0.22)) {
                                zoomScale = 1.0
                                panOffset = .zero
                            }
                        } label: {
                            Text(zoomScale, format: .number.precision(.fractionLength(1)))
                                .font(.caption.weight(.medium).monospacedDigit())
                                .foregroundStyle(.white)
                                + Text("×  Reset")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white.opacity(0.75))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay { Capsule().stroke(.white.opacity(0.14), lineWidth: 1) }
                        .buttonStyle(.plain)
                        .padding(.trailing, 14)
                        .padding(.bottom, 12)
                    }
                    .transition(.opacity)
                }

                if keyboardOpen && interactionMode == .control && client.isInteractive {
                    keyboardDrawer
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(!hudVisible)
        .onAppear {
            client.connect()
        }
        .onDisappear {
            client.disconnect()
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                client.handleForegroundReturn()
            case .background:
                client.handleEnterBackground()
            default:
                break
            }
        }
        .onChange(of: client.isInteractive) { _, interactive in
            if !interactive {
                interactionMode = .view
                keyboardOpen = false
                textFieldFocused = false
            }
        }
        .onChange(of: interactionMode) { _, mode in
            if mode == .view {
                keyboardOpen = false
                textFieldFocused = false
                dragPreview = nil
            }
        }
        .accessibilityIdentifier("live-computer-view")
    }

    // MARK: - Video Stage & Gestures

    private var videoStage: some View {
        ZStack {
            LiveStreamCanvasView(decoder: client.decoder)
                .scaleEffect(zoomScale, anchor: .center)
                .offset(panOffset)

            LiveStreamGestureOverlay(
                isControlMode: interactionMode == .control && client.isInteractive,
                dragMode: dragMode,
                zoomScale: zoomScale,
                onTap: handleTap,
                onDoubleTap: handleDoubleTap,
                onLongPress: handleLongPress,
                onScroll: handleScroll,
                onDragMoved: handleDragMoved,
                onDragEnded: handleDragEnded,
                onZoomChanged: handleZoomChanged,
                onPanChanged: handlePanChanged,
                onSizeChanged: { size in
                    if size != stageSize {
                        stageSize = size
                        panOffset = mapper.clampedPan(panOffset)
                    }
                }
            )
        }
        .clipped()
    }

    // MARK: - Top Floating HUD

    private var topHUD: some View {
        HStack(spacing: 8) {
            Button(action: closeViewer) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 30, height: 30)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            .accessibilityIdentifier("live-close")

            Circle()
                .fill(statusDotColor)
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 1) {
                Text(client.displayTitle)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Text(telemetryLabel)
                    .font(.system(size: 11, weight: .regular).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
            }
            .frame(minWidth: 0, alignment: .leading)

            Spacer(minLength: 4)

            if client.isInteractive {
                modeSwitch
            }

            if interactionMode == .control && client.isInteractive {
                Button {
                    Haptics.play(.pick)
                    dragMode = (dragMode == .scroll) ? .drag : .scroll
                } label: {
                    Image(systemName: dragMode == .scroll ? "arrow.up.and.down" : "hand.draw")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(dragMode == .drag ? .black : .white)
                        .frame(width: 30, height: 30)
                        .background(
                            dragMode == .drag ? Color.white : Color.white.opacity(0.10),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(dragMode == .scroll ? "Scroll gesture active. Switch to pointer drag." : "Pointer drag active. Switch to scroll.")
                .accessibilityIdentifier("live-drag-mode")

                Button {
                    Haptics.play(.light)
                    withAnimation(.snappy(duration: 0.22)) {
                        keyboardOpen.toggle()
                    }
                    textFieldFocused = keyboardOpen
                } label: {
                    Image(systemName: "keyboard")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(keyboardOpen ? .black : .white)
                        .frame(width: 30, height: 30)
                        .background(
                            keyboardOpen ? Color.white : Color.white.opacity(0.10),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(keyboardOpen ? "Hide keyboard" : "Show keyboard")
                .accessibilityIdentifier("live-keyboard")
            }
        }
        .padding(.leading, 6)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay {
            Capsule().stroke(.white.opacity(0.13), lineWidth: 1)
        }
    }

    private var modeSwitch: some View {
        HStack(spacing: 2) {
            ForEach(InteractionMode.allCases, id: \.self) { mode in
                let active = interactionMode == mode
                Button {
                    guard interactionMode != mode else { return }
                    Haptics.play(.pick)
                    withAnimation(.snappy(duration: 0.2)) {
                        interactionMode = mode
                    }
                } label: {
                    Text(mode.rawValue)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(active ? .black : .white.opacity(0.78))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(active ? Color.white : Color.clear, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("live-mode-\(mode.rawValue.lowercased())")
            }
        }
        .padding(2)
        .background(.white.opacity(0.10), in: Capsule())
    }

    private var statusDotColor: Color {
        switch client.state {
        case .connected:
            if client.isIdle {
                return Color.white.opacity(0.42)
            }
            return Color(red: 48 / 255, green: 209 / 255, blue: 88 / 255)
        case .connecting, .reconnecting:
            return Color(red: 255 / 255, green: 159 / 255, blue: 10 / 255)
        case .failed:
            return Color(red: 255 / 255, green: 69 / 255, blue: 58 / 255)
        case .disconnected:
            return Color.white.opacity(0.32)
        }
    }

    private var telemetryLabel: String {
        switch client.state {
        case .connecting:
            return client.activeHostLabel.isEmpty ? "Connecting…" : "Connecting · \(client.activeHostLabel)"
        case let .reconnecting(attempt):
            return "Reconnecting (\(attempt)) · \(client.activeHostLabel)"
        case let .failed(message):
            return message
        case .disconnected:
            return "Disconnected"
        case .connected:
            guard let stats = client.stats else {
                return client.hasReceivedFrame ? "LIVE" : "Waiting for frame…"
            }
            if stats.idle == true {
                return "IDLE · 0 KB/s"
            }
            var parts: [String] = []
            if let fps = stats.fps, fps > 0 {
                parts.append("\(Int(fps.rounded())) fps")
            } else {
                parts.append("LIVE")
            }
            if let enc = stats.encodeP50Ms, enc > 0 {
                parts.append(String(format: "%.1f ms", enc))
            } else if let kbps = stats.kbps, kbps > 0 {
                parts.append("\(Int(kbps.rounded())) kbps")
            }
            return parts.joined(separator: " · ")
        }
    }

    // MARK: - Connection Overlay

    private var connectionStatusOverlay: some View {
        VStack(spacing: 12) {
            switch client.state {
            case let .failed(message):
                Text(message)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .multilineTextAlignment(.center)
                if !client.triedHosts.isEmpty {
                    Text("Tried \(client.triedHosts.joined(separator: ", "))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.55))
                        .multilineTextAlignment(.center)
                }
                Button("Retry") {
                    client.connect()
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.black)
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .background(.white, in: Capsule())
                .buttonStyle(.plain)
                .accessibilityIdentifier("live-retry")
            default:
                ProgressView()
                    .tint(.white)
                Text(client.activeHostLabel.isEmpty ? "Connecting…" : "Connecting to \(client.activeHostLabel)…")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.78))
                    .multilineTextAlignment(.center)
                if let lastErr = client.lastErrorMessage, !lastErr.isEmpty {
                    Text(lastErr)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.52))
                        .multilineTextAlignment(.center)
                }
            }
        }
        .padding(24)
    }

    // MARK: - Compact Keyboard Drawer

    private var keyboardDrawer: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                ForEach(LiveStreamSpecialKey.allCases, id: \.self) { special in
                    Button {
                        Haptics.play(.light)
                        client.sendKey(special)
                    } label: {
                        Text(special.label)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 34)
                            .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("live-key-\(special.rawValue.lowercased())")
                }

                Button {
                    textFieldFocused = false
                    withAnimation(.snappy(duration: 0.2)) {
                        keyboardOpen = false
                    }
                } label: {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 40, height: 34)
                        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss keyboard")
            }

            HStack(spacing: 8) {
                TextField("Type into Mac…", text: $typedText)
                    .font(.system(size: 15))
                    .foregroundStyle(.white)
                    .tint(.white)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .submitLabel(.send)
                    .focused($textFieldFocused)
                    .onSubmit(submitTypedText)
                    .padding(.horizontal, 12)
                    .frame(height: 38)
                    .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityIdentifier("live-text-field")

                Button(action: submitTypedText) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(typedText.isEmpty ? .white.opacity(0.35) : .black)
                        .frame(width: 38, height: 38)
                        .background(
                            typedText.isEmpty ? Color.white.opacity(0.10) : Color.white,
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .disabled(typedText.isEmpty)
                .accessibilityLabel("Send text")
                .accessibilityIdentifier("live-send-text")
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 10)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Rectangle().fill(.white.opacity(0.12)).frame(height: 1)
        }
    }

    private func submitTypedText() {
        guard !typedText.isEmpty else { return }
        Haptics.play(.light)
        client.sendText(typedText)
        typedText = ""
    }

    // MARK: - Gesture Handlers

    private func handleTap(at point: CGPoint) {
        if interactionMode == .view || !client.isInteractive {
            withAnimation(.easeInOut(duration: 0.18)) {
                hudVisible.toggle()
            }
            return
        }
        guard let norm = mapper.normalizedPoint(for: point) else { return }
        Haptics.play(.light)
        showTapPulse(at: point, isRightClick: false)
        client.sendClick(nx: norm.nx, ny: norm.ny, button: .left, count: 1)
    }

    private func handleDoubleTap(at point: CGPoint) {
        if interactionMode == .view || !client.isInteractive {
            withAnimation(.snappy(duration: 0.24)) {
                if zoomScale > 1.05 {
                    zoomScale = 1.0
                    panOffset = .zero
                } else {
                    zoomScale = 2.0
                    panOffset = mapper.clampedPan(.zero)
                }
            }
            return
        }
        guard let norm = mapper.normalizedPoint(for: point) else { return }
        Haptics.play(.pick)
        showTapPulse(at: point, isRightClick: false)
        client.sendClick(nx: norm.nx, ny: norm.ny, button: .left, count: 2)
    }

    private func handleLongPress(at point: CGPoint) {
        guard interactionMode == .control, client.isInteractive,
              let norm = mapper.normalizedPoint(for: point)
        else { return }
        Haptics.play(.pick)
        showTapPulse(at: point, isRightClick: true)
        client.sendClick(nx: norm.nx, ny: norm.ny, button: .right, count: 1)
    }

    private func handleScroll(at point: CGPoint, dx: Int, dy: Int) {
        guard interactionMode == .control, client.isInteractive,
              let norm = mapper.normalizedPoint(for: point, clampingOutside: true)
        else { return }
        client.sendScroll(nx: norm.nx, ny: norm.ny, dx: dx, dy: dy)
    }

    private func handleDragMoved(start: CGPoint, current: CGPoint) {
        guard interactionMode == .control, client.isInteractive else { return }
        dragPreview = DragPreview(start: start, current: current)
    }

    private func handleDragEnded(start: CGPoint, end: CGPoint) {
        dragPreview = nil
        guard interactionMode == .control, client.isInteractive,
              let p1 = mapper.normalizedPoint(for: start, clampingOutside: true),
              let p2 = mapper.normalizedPoint(for: end, clampingOutside: true)
        else { return }
        Haptics.play(.light)
        client.sendDrag(nx1: p1.nx, ny1: p1.ny, nx2: p2.nx, ny2: p2.ny)
    }

    private func handleZoomChanged(_ newScale: CGFloat) {
        let clamped = min(max(newScale, 1.0), 5.0)
        zoomScale = clamped
        let nextMapper = LiveStreamViewportMapper(
            containerSize: stageSize,
            videoSize: client.videoSize,
            zoomScale: clamped,
            panOffset: panOffset
        )
        panOffset = nextMapper.clampedPan(panOffset)
    }

    private func handlePanChanged(_ delta: CGSize) {
        guard zoomScale > 1.01 else { return }
        let proposed = CGSize(width: panOffset.width + delta.width, height: panOffset.height + delta.height)
        panOffset = mapper.clampedPan(proposed)
    }

    private func showTapPulse(at point: CGPoint, isRightClick: Bool) {
        let pulse = TapPulse(point: point, isRightClick: isRightClick)
        tapPulse = pulse
        let id = pulse.id
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            if tapPulse?.id == id {
                tapPulse = nil
            }
        }
    }

    private func closeViewer() {
        client.disconnect()
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }
}

// MARK: - Subtle 180ms Tap Feedback & Drag Line

private struct TapIndicatorRing: View {
    let point: CGPoint
    let isRightClick: Bool
    @State private var expanded = false

    var body: some View {
        Circle()
            .stroke(
                isRightClick ? Color(red: 255 / 255, green: 159 / 255, blue: 10 / 255) : Color.white,
                lineWidth: 2
            )
            .frame(width: expanded ? 34 : 14, height: expanded ? 34 : 14)
            .opacity(expanded ? 0 : 0.85)
            .position(point)
            .onAppear {
                withAnimation(.easeOut(duration: 0.18)) {
                    expanded = true
                }
            }
    }
}

private struct DragLineOverlay: View {
    let start: CGPoint
    let end: CGPoint

    var body: some View {
        Canvas { context, _ in
            var path = Path()
            path.move(to: start)
            path.addLine(to: end)
            context.stroke(path, with: .color(.white.opacity(0.65)), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [4, 4]))
            context.fill(Path(ellipseIn: CGRect(x: start.x - 4, y: start.y - 4, width: 8, height: 8)), with: .color(.white.opacity(0.85)))
            context.fill(Path(ellipseIn: CGRect(x: end.x - 5, y: end.y - 5, width: 10, height: 10)), with: .color(.white))
        }
    }
}

// MARK: - Native UIKit Gesture Overlay (Zero-Conflict Pinch, Tap, Double-Tap, Long-Press, Scroll/Drag)

private struct LiveStreamGestureOverlay: UIViewRepresentable {
    var isControlMode: Bool
    var dragMode: LiveComputerView.DragMode
    var zoomScale: CGFloat

    var onTap: (CGPoint) -> Void
    var onDoubleTap: (CGPoint) -> Void
    var onLongPress: (CGPoint) -> Void
    var onScroll: (CGPoint, Int, Int) -> Void
    var onDragMoved: (CGPoint, CGPoint) -> Void
    var onDragEnded: (CGPoint, CGPoint) -> Void
    var onZoomChanged: (CGFloat) -> Void
    var onPanChanged: (CGSize) -> Void
    var onSizeChanged: (CGSize) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> GestureHostView {
        let view = GestureHostView()
        view.backgroundColor = .clear
        view.isMultipleTouchEnabled = true
        view.onLayout = { size in
            context.coordinator.parent.onSizeChanged(size)
        }
        context.coordinator.install(on: view)
        return view
    }

    func updateUIView(_ uiView: GestureHostView, context: Context) {
        context.coordinator.parent = self
        uiView.onLayout = { size in
            context.coordinator.parent.onSizeChanged(size)
        }
    }

    final class GestureHostView: UIView {
        var onLayout: ((CGSize) -> Void)?
        private var lastSize: CGSize = .zero

        override func layoutSubviews() {
            super.layoutSubviews()
            if bounds.size != lastSize {
                lastSize = bounds.size
                onLayout?(bounds.size)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: LiveStreamGestureOverlay

        private var pinchStartScale: CGFloat = 1.0
        private var lastTwoFingerLocation: CGPoint = .zero
        private var singlePanStart: CGPoint = .zero
        private var singlePanLast: CGPoint = .zero
        private var scrollAccumX: CGFloat = 0
        private var scrollAccumY: CGFloat = 0
        private var lastScrollSentAt: ContinuousClock.Instant?

        init(parent: LiveStreamGestureOverlay) {
            self.parent = parent
        }

        func install(on view: UIView) {
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
            doubleTap.numberOfTapsRequired = 2
            doubleTap.delegate = self

            let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
            singleTap.numberOfTapsRequired = 1
            singleTap.require(toFail: doubleTap)
            singleTap.delegate = self

            let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            longPress.minimumPressDuration = 0.42
            longPress.delegate = self

            let singlePan = UIPanGestureRecognizer(target: self, action: #selector(handleSinglePan(_:)))
            singlePan.minimumNumberOfTouches = 1
            singlePan.maximumNumberOfTouches = 1
            singlePan.delegate = self

            let twoFingerPan = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerPan(_:)))
            twoFingerPan.minimumNumberOfTouches = 2
            twoFingerPan.maximumNumberOfTouches = 2
            twoFingerPan.delegate = self

            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
            pinch.delegate = self

            for gesture in [doubleTap, singleTap, longPress, singlePan, twoFingerPan, pinch] {
                view.addGestureRecognizer(gesture)
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // Allow pinch + two-finger pan simultaneously for fluid native zooming.
            let isPinchA = gestureRecognizer is UIPinchGestureRecognizer
            let isPinchB = otherGestureRecognizer is UIPinchGestureRecognizer
            if isPinchA || isPinchB {
                let other = isPinchA ? otherGestureRecognizer : gestureRecognizer
                if let pan = other as? UIPanGestureRecognizer, pan.minimumNumberOfTouches == 2 {
                    return true
                }
            }
            return false
        }

        @objc private func handleSingleTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, let view = gesture.view else { return }
            parent.onTap(gesture.location(in: view))
        }

        @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, let view = gesture.view else { return }
            parent.onDoubleTap(gesture.location(in: view))
        }

        @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began, let view = gesture.view else { return }
            parent.onLongPress(gesture.location(in: view))
        }

        @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            switch gesture.state {
            case .began:
                pinchStartScale = parent.zoomScale
            case .changed:
                parent.onZoomChanged(pinchStartScale * gesture.scale)
            default:
                break
            }
        }

        @objc private func handleTwoFingerPan(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view else { return }
            let loc = gesture.location(in: view)
            switch gesture.state {
            case .began:
                lastTwoFingerLocation = loc
            case .changed:
                let delta = CGSize(width: loc.x - lastTwoFingerLocation.x, height: loc.y - lastTwoFingerLocation.y)
                lastTwoFingerLocation = loc
                parent.onPanChanged(delta)
            default:
                break
            }
        }

        @objc private func handleSinglePan(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view else { return }
            let loc = gesture.location(in: view)

            // In View mode, single-finger pan moves around when zoomed in.
            if !parent.isControlMode {
                switch gesture.state {
                case .began:
                    singlePanLast = loc
                case .changed:
                    let delta = CGSize(width: loc.x - singlePanLast.x, height: loc.y - singlePanLast.y)
                    singlePanLast = loc
                    parent.onPanChanged(delta)
                default:
                    break
                }
                return
            }

            switch parent.dragMode {
            case .scroll:
                switch gesture.state {
                case .began:
                    singlePanStart = loc
                    singlePanLast = loc
                    scrollAccumX = 0
                    scrollAccumY = 0
                    lastScrollSentAt = nil
                case .changed:
                    scrollAccumX += loc.x - singlePanLast.x
                    scrollAccumY += loc.y - singlePanLast.y
                    singlePanLast = loc

                    let now = ContinuousClock.now
                    let canSend = lastScrollSentAt.map { now - $0 >= .milliseconds(32) } ?? true
                    guard canSend else { return }

                    let stepX = Int((scrollAccumX / 12.0).rounded())
                    let stepY = Int((scrollAccumY / 12.0).rounded())
                    if stepX != 0 || stepY != 0 {
                        scrollAccumX -= CGFloat(stepX) * 12.0
                        scrollAccumY -= CGFloat(stepY) * 12.0
                        lastScrollSentAt = now
                        parent.onScroll(singlePanStart, stepX, stepY)
                    }
                case .ended, .cancelled:
                    let stepX = Int((scrollAccumX / 12.0).rounded())
                    let stepY = Int((scrollAccumY / 12.0).rounded())
                    if stepX != 0 || stepY != 0 {
                        parent.onScroll(singlePanStart, stepX, stepY)
                    }
                    scrollAccumX = 0
                    scrollAccumY = 0
                default:
                    break
                }

            case .drag:
                switch gesture.state {
                case .began:
                    singlePanStart = loc
                    parent.onDragMoved(singlePanStart, loc)
                case .changed:
                    parent.onDragMoved(singlePanStart, loc)
                case .ended:
                    parent.onDragEnded(singlePanStart, loc)
                case .cancelled, .failed:
                    parent.onDragEnded(singlePanStart, singlePanStart)
                default:
                    break
                }
            }
        }
    }
}

// MARK: - Full-Screen Host Controller (Dark Status Bar + Hardware Esc Dismiss)

@MainActor
final class LiveComputerHostController: UIHostingController<LiveComputerView> {
    var onClosed: () -> Void = {}

    init(endpoint: LiveStreamEndpoint) {
        super.init(rootView: LiveComputerView(endpoints: [endpoint]))
        modalPresentationStyle = .fullScreen
        overrideUserInterfaceStyle = .dark
    }

    init(endpoints: [LiveStreamEndpoint]) {
        super.init(rootView: LiveComputerView(endpoints: endpoints))
        modalPresentationStyle = .fullScreen
        overrideUserInterfaceStyle = .dark
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) { fatalError() }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
    override var canBecomeFirstResponder: Bool { true }
    override var keyCommands: [UIKeyCommand]? { [EscapeKey.command(#selector(closeKey))] }
    @objc private func closeKey() { dismiss(animated: true) }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil {
            onClosed()
        }
    }
}
