import AVFoundation
import CoreMedia
import SwiftUI
import UIKit

/// Unified low-latency video rendering surface hosting both a hardware-accelerated
/// `AVSampleBufferDisplayLayer` (for `diri-reflex` H.264 AVCC streams) and a
/// pre-decoded `UIImageView` (for `cua_stream` headless CDP JPEG tabs and JPEG fallback).
@MainActor
final class LiveStreamSurfaceView: UIView {
    let displayLayer = AVSampleBufferDisplayLayer()
    private let imageView = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(red: 10 / 255, green: 10 / 255, blue: 11 / 255, alpha: 1)
        isOpaque = true

        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = backgroundColor?.cgColor
        layer.addSublayer(displayLayer)

        imageView.contentMode = .scaleAspectFit
        imageView.backgroundColor = .clear
        imageView.isHidden = true
        addSubview(imageView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        CATransaction.commit()
        imageView.frame = bounds
    }

    func showH264Layer() {
        if !imageView.isHidden {
            imageView.isHidden = true
            imageView.image = nil
        }
        if displayLayer.isHidden {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            displayLayer.isHidden = false
            CATransaction.commit()
        }
    }

    func showJPEG(_ image: UIImage) {
        if !displayLayer.isHidden {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            displayLayer.isHidden = true
            CATransaction.commit()
        }
        imageView.image = image
        if imageView.isHidden {
            imageView.isHidden = false
        }
    }

    func clear() {
        imageView.image = nil
        imageView.isHidden = true
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }
}

/// Hardware H.264 (`VideoToolbox` via `AVSampleBufferDisplayLayer`) and JPEG frame decoder.
///
/// All `CMFormatDescription` / `CMBlockBuffer` / `CMSampleBuffer` assembly and `UIImage`
/// rasterization runs off the main thread on a dedicated serial `.userInteractive` queue.
final class LiveStreamDecoder: @unchecked Sendable {
    enum ActiveCodec: Equatable, Sendable {
        case none
        case h264
        case jpeg
    }

    struct Callbacks: Sendable {
        var onNeedKeyframe: @Sendable () -> Void
        var onFramePresented: @Sendable (_ size: CGSize, _ codec: ActiveCodec) -> Void
    }

    private let queue = DispatchQueue(label: "dev.dirijor.livestream.decode", qos: .userInteractive)
    private let callbacks: Callbacks

    // Queue-isolated mutable state (touched exclusively on `queue`).
    private var renderer: AVSampleBufferVideoRenderer?
    private weak var surface: LiveStreamSurfaceView?
    private var formatDescription: CMVideoFormatDescription?
    private var lastConfigRaw: Data?
    private var lastConfigSize: CGSize = .zero
    private var awaitingKeyframe = true
    private var lastKeyframeRequestAt: ContinuousClock.Instant?

    init(callbacks: Callbacks) {
        self.callbacks = callbacks
    }

    private struct RendererBox: @unchecked Sendable {
        let renderer: AVSampleBufferVideoRenderer
    }

    @MainActor
    func attach(to surfaceView: LiveStreamSurfaceView) {
        let box = RendererBox(renderer: surfaceView.displayLayer.sampleBufferRenderer)
        queue.async { [weak self, weak surfaceView] in
            guard let self else { return }
            self.surface = surfaceView
            self.renderer = box.renderer
            self.awaitingKeyframe = true
        }
    }

    func detach() {
        queue.async { [weak self] in
            guard let self else { return }
            self.renderer?.flush(removingDisplayedImage: true, completionHandler: nil)
            self.renderer = nil
            self.surface = nil
            self.formatDescription = nil
            self.lastConfigRaw = nil
            self.lastConfigSize = .zero
            self.awaitingKeyframe = true
        }
    }

    /// Flushes decoder state after reconnect, background return, or resolution change.
    func resetForKeyframe(removingDisplayedImage: Bool = false) {
        queue.async { [weak self] in
            guard let self else { return }
            if removingDisplayedImage {
                self.renderer?.flush(removingDisplayedImage: true, completionHandler: nil)
            } else {
                self.renderer?.flush()
            }
            self.awaitingKeyframe = true
            self.lastKeyframeRequestAt = nil
        }
    }

    /// Decodes and enqueues a parsed binary frame (`0x02` config, `0x01` H.264 AU, `0x04` JPEG).
    func ingest(_ frame: LiveStreamFrame) {
        queue.async { [weak self] in
            guard let self else { return }
            switch frame {
            case let .h264Config(width, height, config):
                self.handleConfig(width: width, height: height, config: config)
            case let .h264Frame(isKeyframe, width, height, ptsMicros, payload):
                self.handleH264Frame(
                    isKeyframe: isKeyframe,
                    width: width,
                    height: height,
                    ptsMicros: ptsMicros,
                    payload: payload
                )
            case let .jpegFrame(width, height, payload):
                self.handleJPEG(width: width, height: height, payload: payload)
            }
        }
    }

    // MARK: - H.264 AVCC Hardware Decode

    private func handleConfig(width: Int, height: Int, config: AVCCConfig) {
        let newSize = CGSize(width: width, height: height)
        if lastConfigRaw == config.raw && formatDescription != nil {
            return
        }

        guard let description = Self.makeFormatDescription(from: config) else { return }

        let dims = CMVideoFormatDescriptionGetDimensions(description)
        let resolvedSize = (width > 0 && height > 0)
            ? newSize
            : CGSize(width: Int(dims.width), height: Int(dims.height))

        let resolutionChanged = lastConfigSize != .zero && lastConfigSize != resolvedSize
        if resolutionChanged || formatDescription != nil {
            renderer?.flush()
        }

        formatDescription = description
        lastConfigRaw = config.raw
        lastConfigSize = resolvedSize
        awaitingKeyframe = true
    }

    private func handleH264Frame(
        isKeyframe: Bool,
        width: Int,
        height: Int,
        ptsMicros: UInt64,
        payload: Data
    ) {
        guard let renderer, let formatDescription else {
            requestKeyframeThrottled()
            return
        }

        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
            awaitingKeyframe = true
        }

        if awaitingKeyframe && !isKeyframe {
            requestKeyframeThrottled()
            return
        }

        guard let sampleBuffer = Self.makeSampleBuffer(
            payload: payload,
            formatDescription: formatDescription,
            ptsMicros: ptsMicros,
            isKeyframe: isKeyframe
        ) else {
            return
        }

        if isKeyframe {
            awaitingKeyframe = false
        }

        if let surfaceView = surface {
            Task { @MainActor in
                surfaceView.showH264Layer()
            }
        }

        renderer.enqueue(sampleBuffer)

        let frameSize: CGSize
        if width > 0 && height > 0 {
            frameSize = CGSize(width: width, height: height)
        } else if lastConfigSize != .zero {
            frameSize = lastConfigSize
        } else {
            let dims = CMVideoFormatDescriptionGetDimensions(formatDescription)
            frameSize = CGSize(width: Int(dims.width), height: Int(dims.height))
        }
        callbacks.onFramePresented(frameSize, .h264)
    }

    // MARK: - JPEG Decode (CDP Headless Tabs & Fallback)

    private func handleJPEG(width: Int?, height: Int?, payload: Data) {
        guard let decoded = UIImage(data: payload) else { return }
        let ready = decoded.preparingForDisplay() ?? decoded
        let resolvedSize: CGSize
        if let width, let height, width > 0, height > 0 {
            resolvedSize = CGSize(width: width, height: height)
        } else if let cg = ready.cgImage {
            resolvedSize = CGSize(width: cg.width, height: cg.height)
        } else {
            resolvedSize = ready.size
        }

        if let surfaceView = surface {
            Task { @MainActor in
                surfaceView.showJPEG(ready)
            }
        }
        callbacks.onFramePresented(resolvedSize, .jpeg)
    }

    private func requestKeyframeThrottled() {
        let now = ContinuousClock.now
        if let last = lastKeyframeRequestAt, now - last < .milliseconds(450) {
            return
        }
        lastKeyframeRequestAt = now
        callbacks.onNeedKeyframe()
    }

    // MARK: - CoreMedia Helpers (Unit-Testable)

    /// Creates a `CMVideoFormatDescription` from parsed `avcC` SPS + PPS parameter sets.
    static func makeFormatDescription(from config: AVCCConfig) -> CMVideoFormatDescription? {
        let allSets = config.sps + config.pps
        guard !allSets.isEmpty else { return nil }

        // Allocate contiguous copies so pointers stay valid across the C call.
        var buffers: [UnsafeMutablePointer<UInt8>] = []
        buffers.reserveCapacity(allSets.count)
        defer { buffers.forEach { $0.deallocate() } }

        var pointers: [UnsafePointer<UInt8>] = []
        var sizes: [Int] = []
        pointers.reserveCapacity(allSets.count)
        sizes.reserveCapacity(allSets.count)

        for set in allSets {
            let count = set.count
            guard count > 0 else { return nil }
            let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: count)
            set.copyBytes(to: buf, count: count)
            buffers.append(buf)
            pointers.append(UnsafePointer(buf))
            sizes.append(count)
        }

        var desc: CMVideoFormatDescription?
        let status = pointers.withUnsafeBufferPointer { ptrBuf in
            sizes.withUnsafeBufferPointer { sizeBuf in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: allSets.count,
                    parameterSetPointers: ptrBuf.baseAddress!,
                    parameterSetSizes: sizeBuf.baseAddress!,
                    nalUnitHeaderLength: Int32(config.nalLengthSize),
                    formatDescriptionOut: &desc
                )
            }
        }
        guard status == noErr else { return nil }
        return desc
    }

    /// Constructs a `CMSampleBuffer` wrapping length-prefixed AVCC H.264 NALU bytes for
    /// immediate low-latency display in `AVSampleBufferDisplayLayer`.
    static func makeSampleBuffer(
        payload: Data,
        formatDescription: CMVideoFormatDescription,
        ptsMicros: UInt64,
        isKeyframe: Bool
    ) -> CMSampleBuffer? {
        let length = payload.count
        guard length > 0 else { return nil }

        var blockBuffer: CMBlockBuffer?
        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: length,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: length,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard allocStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        let copyStatus = payload.withUnsafeBytes { rawBytes -> OSStatus in
            guard let base = rawBytes.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: length
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(bitPattern: ptsMicros), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = length
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) as? [NSMutableDictionary],
           let dict = attachments.first
        {
            dict[kCMSampleAttachmentKey_DisplayImmediately as NSString] = kCFBooleanTrue
            if !isKeyframe {
                dict[kCMSampleAttachmentKey_NotSync as NSString] = kCFBooleanTrue
            }
        }
        return sampleBuffer
    }
}

// MARK: - SwiftUI Representable Surface

struct LiveStreamCanvasView: UIViewRepresentable {
    let decoder: LiveStreamDecoder

    func makeUIView(context: Context) -> LiveStreamSurfaceView {
        let view = LiveStreamSurfaceView()
        decoder.attach(to: view)
        return view
    }

    func updateUIView(_ uiView: LiveStreamSurfaceView, context: Context) {}

    static func dismantleUIView(_ uiView: LiveStreamSurfaceView, coordinator: ()) {
        uiView.clear()
    }
}
