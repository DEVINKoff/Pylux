// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// Post-decode video enhancement: upscaling and frame generation.
//
// Pipeline (runs off the main thread, newest-frame-wins so latency never piles up):
//
//   VideoToolbox decoder ──► [frame generation] ──► [upscaler] ──► AVSampleBufferDisplayLayer
//
// Upscaler
//   • ML (iPadOS 26+): VTLowLatencySuperResolutionScaler — Apple's real-time ML super resolution.
//   • MetalFX: MTLFXSpatialScaler — cheap edge-aware spatial upscale, works on any Apple GPU.
//   • Auto picks ML when the system supports it, otherwise MetalFX.
//
// Frame generation (iPadOS 26+): VTLowLatencyFrameInterpolation inserts one ML-interpolated
// frame between each pair of real frames. It only kicks in when the stream runs slower than
// the display (e.g. a 30 fps game on a 60 Hz iPad → 60 fps); a 60 fps stream on a 60 Hz
// panel can't show extra frames, so it's skipped there. It costs about half a source frame
// of latency (~16 ms at 30 fps), which is why it is off by default.

import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Metal
import MetalFX
import UIKit
import VideoToolbox
import os.log

private let enhanceLog = OSLog(subsystem: "com.pylux.stream", category: "StreamEnhancer")

// MARK: - Settings

enum UpscaleMode: String, CaseIterable, Identifiable {
    case off, auto, ml, metalFX
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: return "Off"
        case .auto: return "Auto (best available)"
        case .ml: return "ML Super Resolution"
        case .metalFX: return "MetalFX"
        }
    }
}

enum EnhancementSettings {
    static let upscaleKey = "enhance.upscaleMode"
    static let frameGenKey = "enhance.frameGeneration"
    static let statsKey = "enhance.showStatus"

    static var upscaleMode: UpscaleMode {
        UpscaleMode(rawValue: UserDefaults.standard.string(forKey: upscaleKey) ?? "") ?? .auto
    }
    static var frameGeneration: Bool { UserDefaults.standard.bool(forKey: frameGenKey) }

    static var mlUpscaleSupported: Bool {
        if #available(iOS 26.0, *) { return VTLowLatencySuperResolutionScalerConfiguration.isSupported }
        return false
    }
    static var frameGenSupported: Bool {
        if #available(iOS 26.0, *) { return VTLowLatencyFrameInterpolationConfiguration.isSupported }
        return false
    }
    static var metalFXSupported: Bool {
        guard let dev = MTLCreateSystemDefaultDevice() else { return false }
        return MTLFXSpatialScalerDescriptor.supportsDevice(dev)
    }
}

// MARK: - Public entry point

/// Owns the enhancement pipeline for one StreamSession. Thread-safe entry points.
final class StreamEnhancer: @unchecked Sendable {
    private let lock = NSLock()
    private weak var _layer: AVSampleBufferDisplayLayer?
    private var _targetSize: CGSize = .zero
    private var _enabled = false
    private var _frameGen = false
    private var _mode: UpscaleMode = .off
    private var _displayFPS: Int = 60
    private var _panelSize: CGSize = CGSize(width: 2360, height: 1640)
    private let pipeline = EnhancerPipeline()
    private var continuation: AsyncStream<DecodedFrame>.Continuation?
    private var worker: Task<Void, Never>?
    private var settingsObserver: NSObjectProtocol?

    /// Short human-readable state for the stats overlay ("ML 2.0× · FG on"), main-thread read.
    private(set) var statusText: String = ""

    /// Create on the main thread (StreamSession is @MainActor).
    init() {
        let screen = UIScreen.main
        _displayFPS = max(screen.maximumFramesPerSecond, 30)
        let nb = screen.nativeBounds
        _panelSize = CGSize(width: max(nb.width, nb.height), height: min(nb.width, nb.height))
        reloadSettings()
        settingsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.reloadSettings() }
        let (stream, cont) = AsyncStream.makeStream(of: DecodedFrame.self, bufferingPolicy: .bufferingNewest(1))
        continuation = cont
        let pipeline = self.pipeline
        worker = Task.detached(priority: .userInitiated) { [weak self] in
            for await frame in stream {
                guard let self else { break }
                let (layer, target, mode, fg, fps) = self.snapshot()
                await pipeline.process(frame, layer: layer, target: target, mode: mode, frameGen: fg,
                                       displayInterval: 1.0 / Double(fps)) { text in
                    DispatchQueue.main.async { self.statusText = text }
                }
            }
        }
    }

    deinit {
        continuation?.finish()
        worker?.cancel()
        if let o = settingsObserver { NotificationCenter.default.removeObserver(o) }
    }

    func reloadSettings() {
        let mode = EnhancementSettings.upscaleMode
        let fg = EnhancementSettings.frameGeneration && EnhancementSettings.frameGenSupported
        lock.lock()
        _mode = mode
        _frameGen = fg
        _enabled = (mode != .off) || fg
        lock.unlock()
        if mode == .off && !fg { statusText = "" }
    }

    /// Call on main whenever the video view is (re)attached or resized.
    func attach(layer: AVSampleBufferDisplayLayer?) {
        let scale = UIScreen.main.nativeScale
        let size = layer.map { CGSize(width: $0.bounds.width * scale, height: $0.bounds.height * scale) } ?? .zero
        lock.lock()
        _layer = layer
        if size.width > 0 && size.height > 0 { _targetSize = size }
        lock.unlock()
    }

    func install(on decoder: PyluxVideoDecoder) {
        decoder.enhanceHandler = { [weak self] pixelBuffer, pts in
            guard let self, self.isEnabled else { return false }
            self.continuation?.yield(DecodedFrame(buffer: pixelBuffer, pts: pts, arrival: CACurrentMediaTime()))
            return true
        }
    }

    private var isEnabled: Bool {
        lock.lock(); defer { lock.unlock() }
        return _enabled && _layer != nil
    }

    private func snapshot() -> (AVSampleBufferDisplayLayer?, CGSize, UpscaleMode, Bool, Int) {
        lock.lock(); defer { lock.unlock() }
        // Fall back to the panel size if the view hasn't laid out yet.
        let target = _targetSize == .zero ? _panelSize : _targetSize
        return (_layer, target, _mode, _frameGen, _displayFPS)
    }
}

struct DecodedFrame: @unchecked Sendable {
    let buffer: CVPixelBuffer
    let pts: CMTime
    let arrival: CFTimeInterval
}

// MARK: - Pipeline (serialised on an actor)

private actor EnhancerPipeline {
    private var upscaler: FrameUpscaler?
    private var upscalerKey: String = ""
    private var upscalerFailed = Set<String>()
    private var interpolator: AnyObject?   // MLFrameInterpolator on iOS 26+
    private var interpolatorKey: String = ""
    private var interpolatorFailed = false
    private var previous: DecodedFrame?
    private var sourceInterval: CFTimeInterval = 1.0 / 60.0
    private var lastStatus = ""

    func process(_ frame: DecodedFrame,
                 layer: AVSampleBufferDisplayLayer?,
                 target: CGSize,
                 mode: UpscaleMode,
                 frameGen: Bool,
                 displayInterval: CFTimeInterval,
                 status: @escaping (String) -> Void) async {
        guard let layer else { return }
        let w = CVPixelBufferGetWidth(frame.buffer)
        let h = CVPixelBufferGetHeight(frame.buffer)

        // Track the real source frame rate (EMA of arrival deltas).
        if let prev = previous {
            let dt = frame.arrival - prev.arrival
            if dt > 0.004 && dt < 0.2 { sourceInterval = sourceInterval * 0.9 + dt * 0.1 }
        }

        // ---- Frame generation ----
        var outputs: [(CVPixelBuffer, CMTime, CFTimeInterval)] = []  // buffer, pts, delay
        var fgActive = false
        if frameGen, !interpolatorFailed, let prev = previous, sourceInterval > displayInterval * 1.5,
           #available(iOS 26.0, *) {
            let key = "\(w)x\(h)"
            if interpolatorKey != key {
                interpolator = MLFrameInterpolator(width: w, height: h)
                interpolatorKey = key
                if interpolator == nil { interpolatorFailed = true }
            }
            if let interp = interpolator as? MLFrameInterpolator,
               let mid = try? await interp.interpolate(previous: prev, current: frame) {
                // Show the generated frame now, the real one half a source interval later.
                outputs.append((mid, frame.pts, 0))
                outputs.append((frame.buffer, frame.pts, sourceInterval / 2))
                fgActive = true
            }
        }
        if outputs.isEmpty { outputs.append((frame.buffer, frame.pts, 0)) }
        previous = frame

        // ---- Upscaling ----
        let fitScale = min(target.width / CGFloat(w), target.height / CGFloat(h))
        var scalerName = ""
        if mode != .off, fitScale > 1.05 {
            if let scaler = await upscalerFor(mode: mode, width: w, height: h, fitScale: fitScale) {
                var scaled: [(CVPixelBuffer, CMTime, CFTimeInterval)] = []
                for o in outputs {
                    if let up = try? await scaler.upscale(o.0, pts: o.1) {
                        scaled.append((up, o.1, o.2))
                    } else {
                        scaled.append(o)
                    }
                }
                outputs = scaled
                scalerName = scaler.name
            }
        }

        let start = CACurrentMediaTime()
        for o in outputs {
            present(o.0, pts: o.1, on: layer, at: start + o.2)
        }

        let text = [scalerName, fgActive ? "Frame gen" : nil].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")
        if text != lastStatus {
            lastStatus = text
            status(text)
            os_log(.default, log: enhanceLog, "[StreamEnhancer] active: %{public}@ src=%dx%d target=%.0fx%.0f", text, w, h, target.width, target.height)
        }
    }

    private func upscalerFor(mode: UpscaleMode, width: Int, height: Int, fitScale: CGFloat) async -> FrameUpscaler? {
        var candidates: [UpscaleMode] = []
        switch mode {
        case .off: return nil
        case .auto: candidates = [.ml, .metalFX]
        case .ml: candidates = [.ml, .metalFX]
        case .metalFX: candidates = [.metalFX]
        }
        for c in candidates {
            let outW = Int((CGFloat(width) * fitScale).rounded())
            let outH = Int((CGFloat(height) * fitScale).rounded())
            let key = "\(c.rawValue)-\(width)x\(height)-\(outW)x\(outH)"
            if upscalerFailed.contains(key) { continue }
            if upscalerKey == key, let u = upscaler { return u }
            var made: FrameUpscaler?
            if c == .ml, #available(iOS 26.0, *) {
                made = MLUpscaler(width: width, height: height, wantedScale: Float(fitScale))
            } else if c == .metalFX {
                made = MetalFXUpscaler(width: width, height: height, outWidth: outW, outHeight: outH)
            }
            if let made {
                upscaler = made
                upscalerKey = key
                return made
            }
            upscalerFailed.insert(key)
            os_log(.default, log: enhanceLog, "[StreamEnhancer] %{public}@ unavailable, falling back", c.rawValue)
        }
        return nil
    }

    private nonisolated func present(_ buffer: CVPixelBuffer, pts: CMTime, on layer: AVSampleBufferDisplayLayer, at time: CFTimeInterval) {
        var fmt: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescriptionOut: &fmt) == noErr,
              let fmt else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sbuf: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                       formatDescription: fmt, sampleTiming: &timing,
                                                       sampleBufferOut: &sbuf) == noErr,
              let sbuf else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sbuf, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        let send = SampleBox(sbuf)
        let delay = time - CACurrentMediaTime()
        let work = { [weak layer] in
            guard let layer else { return }
            if layer.status == .failed { layer.flush() }
            layer.enqueue(send.buffer)
        }
        if delay > 0.001 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }
}

private struct SampleBox: @unchecked Sendable {
    let buffer: CMSampleBuffer
    init(_ b: CMSampleBuffer) { buffer = b }
}

// MARK: - Helpers

private protocol FrameUpscaler: AnyObject {
    var name: String { get }
    func upscale(_ src: CVPixelBuffer, pts: CMTime) async throws -> CVPixelBuffer
}

enum EnhanceError: Error { case noBuffer, transfer, metal, processing }

/// Converts pixel buffers between formats (e.g. NV12 → BGRA) on the hardware transfer path.
private final class PixelConverter {
    private var session: VTPixelTransferSession?
    init() { VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &session) }
    deinit { if let s = session { VTPixelTransferSessionInvalidate(s) } }
    func convert(_ src: CVPixelBuffer, to dst: CVPixelBuffer) throws {
        guard let session, VTPixelTransferSessionTransferImage(session, from: src, to: dst) == noErr else { throw EnhanceError.transfer }
    }
}

private func makePool(_ attrs: [String: Any], width: Int, height: Int, format: OSType? = nil) -> CVPixelBufferPool? {
    var a = attrs
    a[kCVPixelBufferWidthKey as String] = width
    a[kCVPixelBufferHeightKey as String] = height
    if let format { a[kCVPixelBufferPixelFormatTypeKey as String] = format }
    if a[kCVPixelBufferIOSurfacePropertiesKey as String] == nil { a[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]() }
    var pool: CVPixelBufferPool?
    let poolAttrs: [String: Any] = [kCVPixelBufferPoolMinimumBufferCountKey as String: 4]
    CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, a as CFDictionary, &pool)
    return pool
}

private func take(_ pool: CVPixelBufferPool) throws -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb)
    guard let pb else { throw EnhanceError.noBuffer }
    return pb
}

/// Formats a processor accepts, read from its attribute dictionary.
private func acceptedFormats(_ attrs: [String: Any]) -> [OSType] {
    let v = attrs[kCVPixelBufferPixelFormatTypeKey as String]
    if let n = v as? NSNumber { return [n.uint32Value] }
    if let arr = v as? [NSNumber] { return arr.map { $0.uint32Value } }
    return []
}

@available(iOS 26.0, *)
private func runProcessor(_ processor: VTFrameProcessor, _ params: any VTFrameProcessorParameters) async throws {
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
        processor.process(parameters: params) { _, error in
            if let error { cont.resume(throwing: error) } else { cont.resume() }
        }
    }
}

// MARK: - ML super resolution (iPadOS 26+)

@available(iOS 26.0, *)
private final class MLUpscaler: FrameUpscaler {
    let name: String
    private let processor: VTFrameProcessor
    private let srcPool: CVPixelBufferPool
    private let dstPool: CVPixelBufferPool
    private let srcFormats: [OSType]
    private let converter = PixelConverter()

    init?(width: Int, height: Int, wantedScale: Float) {
        guard VTLowLatencySuperResolutionScalerConfiguration.isSupported else { return nil }
        let factors = VTLowLatencySuperResolutionScalerConfiguration
            .supportedScaleFactors(frameWidth: width, frameHeight: height).sorted()
        guard !factors.isEmpty else { return nil }
        // Smallest supported factor that reaches the panel; else the largest available.
        let scale = factors.first(where: { $0 >= wantedScale - 0.05 }) ?? factors.last!
        let config = VTLowLatencySuperResolutionScalerConfiguration(frameWidth: width, frameHeight: height, scaleFactor: scale)
        let proc = VTFrameProcessor()
        do { try proc.startSession(configuration: config) } catch {
            os_log(.error, log: enhanceLog, "[MLUpscaler] startSession failed: %{public}@", "\(error)")
            return nil
        }
        let srcAttrs = config.sourcePixelBufferAttributes as [String: Any]
        let dstAttrs = config.destinationPixelBufferAttributes as [String: Any]
        let outW = Int((Float(width) * scale).rounded())
        let outH = Int((Float(height) * scale).rounded())
        guard let sp = makePool(srcAttrs, width: width, height: height),
              let dp = makePool(dstAttrs, width: outW, height: outH) else { return nil }
        processor = proc
        srcPool = sp
        dstPool = dp
        srcFormats = acceptedFormats(srcAttrs) + config.supportedPixelFormats
        name = String(format: "ML %.1f×", scale)
        os_log(.default, log: enhanceLog, "[MLUpscaler] %dx%d → %dx%d (factors %{public}@)", width, height, outW, outH, "\(factors)")
    }

    deinit { processor.endSession() }

    func upscale(_ src: CVPixelBuffer, pts: CMTime) async throws -> CVPixelBuffer {
        var input = src
        if !srcFormats.contains(CVPixelBufferGetPixelFormatType(src)) {
            input = try take(srcPool)
            try converter.convert(src, to: input)
        }
        let dst = try take(dstPool)
        guard let s = VTFrameProcessorFrame(buffer: input, presentationTimeStamp: pts),
              let d = VTFrameProcessorFrame(buffer: dst, presentationTimeStamp: pts) else { throw EnhanceError.processing }
        try await runProcessor(processor, VTLowLatencySuperResolutionScalerParameters(sourceFrame: s, destinationFrame: d))
        return dst
    }
}

// MARK: - ML frame interpolation (iPadOS 26+)

@available(iOS 26.0, *)
private final class MLFrameInterpolator {
    private let processor: VTFrameProcessor
    private let srcPool: CVPixelBufferPool
    private let dstPool: CVPixelBufferPool
    private let srcFormats: [OSType]
    private let converter = PixelConverter()
    private var lastConverted: (pts: CMTime, buffer: CVPixelBuffer)?

    init?(width: Int, height: Int) {
        guard VTLowLatencyFrameInterpolationConfiguration.isSupported,
              let config = VTLowLatencyFrameInterpolationConfiguration(frameWidth: width, frameHeight: height, numberOfInterpolatedFrames: 1)
        else { return nil }
        let proc = VTFrameProcessor()
        do { try proc.startSession(configuration: config) } catch {
            os_log(.error, log: enhanceLog, "[MLFrameInterpolator] startSession failed: %{public}@", "\(error)")
            return nil
        }
        let srcAttrs = config.sourcePixelBufferAttributes as [String: Any]
        let dstAttrs = config.destinationPixelBufferAttributes as [String: Any]
        guard let sp = makePool(srcAttrs, width: width, height: height),
              let dp = makePool(dstAttrs, width: width, height: height) else { return nil }
        processor = proc
        srcPool = sp
        dstPool = dp
        srcFormats = acceptedFormats(srcAttrs) + config.supportedPixelFormats
        os_log(.default, log: enhanceLog, "[MLFrameInterpolator] ready %dx%d", width, height)
    }

    deinit { processor.endSession() }

    private func prepare(_ f: DecodedFrame) throws -> CVPixelBuffer {
        if srcFormats.contains(CVPixelBufferGetPixelFormatType(f.buffer)) { return f.buffer }
        if let c = lastConverted, CMTimeCompare(c.pts, f.pts) == 0 { return c.buffer }
        let out = try take(srcPool)
        try converter.convert(f.buffer, to: out)
        return out
    }

    func interpolate(previous: DecodedFrame, current: DecodedFrame) async throws -> CVPixelBuffer {
        let p = try prepare(previous)
        let c = try prepare(current)
        lastConverted = (current.pts, c)
        let dst = try take(dstPool)
        // Previous/current need increasing timestamps; synthesise if the decoder's are flat.
        var prevPts = previous.pts
        if !(CMTIME_IS_NUMERIC(prevPts) && CMTimeCompare(prevPts, current.pts) < 0) {
            prevPts = CMTimeSubtract(current.pts, CMTime(value: 1, timescale: 60))
        }
        let midPts = CMTimeMultiplyByRatio(CMTimeAdd(prevPts, current.pts), multiplier: 1, divisor: 2)
        guard let pf = VTFrameProcessorFrame(buffer: p, presentationTimeStamp: prevPts),
              let cf = VTFrameProcessorFrame(buffer: c, presentationTimeStamp: current.pts),
              let df = VTFrameProcessorFrame(buffer: dst, presentationTimeStamp: midPts),
              let params = VTLowLatencyFrameInterpolationParameters(sourceFrame: cf, previousFrame: pf,
                                                                    interpolationPhase: [0.5], destinationFrames: [df])
        else { throw EnhanceError.processing }
        try await runProcessor(processor, params)
        return dst
    }
}

// MARK: - MetalFX spatial upscaler (any Apple GPU)

private final class MetalFXUpscaler: FrameUpscaler {
    let name = "MetalFX"
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let scaler: MTLFXSpatialScaler
    private var cache: CVMetalTextureCache?
    private let inPool: CVPixelBufferPool
    private let outPool: CVPixelBufferPool
    private let scratch: MTLTexture      // private-storage output MetalFX writes to
    private let converter = PixelConverter()
    private let inW: Int, inH: Int, outW: Int, outH: Int

    init?(width: Int, height: Int, outWidth: Int, outHeight: Int) {
        guard let dev = MTLCreateSystemDefaultDevice(), MTLFXSpatialScalerDescriptor.supportsDevice(dev),
              let q = dev.makeCommandQueue() else { return nil }
        let d = MTLFXSpatialScalerDescriptor()
        d.inputWidth = width
        d.inputHeight = height
        d.outputWidth = outWidth
        d.outputHeight = outHeight
        d.colorTextureFormat = .bgra8Unorm
        d.outputTextureFormat = .bgra8Unorm
        d.colorProcessingMode = .perceptual
        guard let s = d.makeSpatialScaler(device: dev) else { return nil }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: outWidth, height: outHeight, mipmapped: false)
        td.storageMode = .private
        td.usage = s.outputTextureUsage
        guard let tex = dev.makeTexture(descriptor: td) else { return nil }
        let metalAttrs: [String: Any] = [kCVPixelBufferMetalCompatibilityKey as String: true]
        guard let ip = makePool(metalAttrs, width: width, height: height, format: kCVPixelFormatType_32BGRA),
              let op = makePool(metalAttrs, width: outWidth, height: outHeight, format: kCVPixelFormatType_32BGRA) else { return nil }
        var newCache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &newCache)
        guard let newCache else { return nil }
        cache = newCache
        device = dev; queue = q; scaler = s; scratch = tex; inPool = ip; outPool = op
        inW = width; inH = height; outW = outWidth; outH = outHeight
        os_log(.default, log: enhanceLog, "[MetalFX] %dx%d → %dx%d", width, height, outWidth, outHeight)
    }

    private func texture(_ pb: CVPixelBuffer, usage: MTLTextureUsage) throws -> (MTLTexture, CVMetalTexture) {
        guard let cache else { throw EnhanceError.metal }
        var cvTex: CVMetalTexture?
        let attrs = [kCVMetalTextureUsage as String: NSNumber(value: usage.rawValue)] as CFDictionary
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, attrs, .bgra8Unorm,
                                                  CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb), 0, &cvTex)
        guard let cvTex, let tex = CVMetalTextureGetTexture(cvTex) else { throw EnhanceError.metal }
        return (tex, cvTex)
    }

    func upscale(_ src: CVPixelBuffer, pts: CMTime) async throws -> CVPixelBuffer {
        let input = try take(inPool)
        try converter.convert(src, to: input)  // NV12/P010 → BGRA
        let output = try take(outPool)
        let (inTex, inRef) = try texture(input, usage: scaler.colorTextureUsage)
        let (outTex, outRef) = try texture(output, usage: [.shaderRead, .shaderWrite])
        guard let cb = queue.makeCommandBuffer() else { throw EnhanceError.metal }
        scaler.colorTexture = inTex
        scaler.outputTexture = scratch
        scaler.inputContentWidth = inW
        scaler.inputContentHeight = inH
        scaler.encode(commandBuffer: cb)
        if let blit = cb.makeBlitCommandEncoder() {
            blit.copy(from: scratch, to: outTex)
            blit.endEncoding()
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            cb.addCompletedHandler { _ in
                _ = inRef; _ = outRef  // keep CVMetalTextures alive until the GPU is done
                cont.resume()
            }
            cb.commit()
        }
        if cb.status == .error { throw EnhanceError.metal }
        return output
    }
}
