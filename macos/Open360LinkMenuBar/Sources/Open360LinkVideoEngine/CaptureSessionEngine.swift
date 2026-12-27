import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// Live macOS `AVCaptureSession` controller tuned for Insta360 Link 2 Pro (`2vuy` default, verbatim frame durations).
public final class CaptureSessionEngine: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession()
    private let sampleQueue = DispatchQueue(label: "com.open360link.capture.sampleQueue", qos: .userInteractive)
    private let videoOutput = AVCaptureVideoDataOutput()

    public private(set) var activeDevice: AVCaptureDevice?
    public private(set) var activeWireCodec: OSType = kCVPixelFormatType_422YpCbCr8
    public private(set) var activeWireCodecName: String = "2vuy"
    public private(set) var isRunning: Bool = false

    public var onFrame: ((CVPixelBuffer, CMTime, String) -> Void)?

    public override init() {
        super.init()
    }

    /// Discover all connected video capture devices on macOS.
    public static func discoverVideoDevices() -> [AVCaptureDevice] {
        let deviceTypes: [AVCaptureDevice.DeviceType]
        if #available(macOS 14.0, *) {
            deviceTypes = [.external, .builtInWideAngleCamera]
        } else {
            deviceTypes = [.externalUnknown, .builtInWideAngleCamera]
        }
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: deviceTypes,
            mediaType: .video,
            position: .unspecified
        )
        return discovery.devices
    }

    /// Auto-select Insta360 Link 2 Pro if present, otherwise any Insta360 Link, else the first available camera.
    public static func pickPreferredDevice(from devices: [AVCaptureDevice] = discoverVideoDevices()) -> AVCaptureDevice? {
        if let pro = devices.first(where: { $0.localizedName.localizedCaseInsensitiveContains("link 2 pro") }) {
            return pro
        }
        if let link2 = devices.first(where: { $0.localizedName.localizedCaseInsensitiveContains("link 2") }) {
            return link2
        }
        if let insta = devices.first(where: { $0.localizedName.localizedCaseInsensitiveContains("insta360") }) {
            return insta
        }
        return devices.first
    }

    /// Resolve preferred wire codec (`2vuy` default; `420v` for vertical 60fps / 4K vertical or forced).
    public static func resolveWireCodec(
        preference: WireFormatPreference,
        width: Int,
        height: Int,
        fps: Double
    ) -> OSType {
        switch preference {
        case .force2vuy:
            return kCVPixelFormatType_422YpCbCr8
        case .force420v:
            return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        case .auto2vuy:
            let isVertical = height > width
            if isVertical && (fps >= 59.0 || max(width, height) >= 3840) {
                return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            }
            return kCVPixelFormatType_422YpCbCr8
        }
    }

    /// Configure and start capturing frames for the requested profile and wire format preference.
    public func start(
        device: AVCaptureDevice? = nil,
        profile: CaptureProfile,
        wirePreference: WireFormatPreference = .auto2vuy
    ) throws {
        stop()

        guard let targetDevice = device ?? Self.pickPreferredDevice() else {
            throw VideoEngineError.captureError("No video capture devices found.")
        }

        let targetW = profile.captureWidth
        let targetH = profile.captureHeight
        let targetFPS = profile.targetFPS
        var desiredCodec = Self.resolveWireCodec(
            preference: wirePreference,
            width: targetW,
            height: targetH,
            fps: targetFPS
        )

        var match = matchFormat(on: targetDevice, codec: desiredCodec, width: targetW, height: targetH, fps: targetFPS)
        if match == nil && wirePreference == .auto2vuy && desiredCodec == kCVPixelFormatType_422YpCbCr8 {
            // Fall back to 420v if device lacks matching 2vuy format
            desiredCodec = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            match = matchFormat(on: targetDevice, codec: desiredCodec, width: targetW, height: targetH, fps: targetFPS)
        }
        if match == nil {
            // Final fallback: pick any format matching resolution/fps regardless of codec
            match = matchFormat(on: targetDevice, codec: nil, width: targetW, height: targetH, fps: targetFPS)
        }

        guard let (matchedFormat, matchedRange) = match else {
            throw VideoEngineError.captureError(
                "No compatible format found on \(targetDevice.localizedName) for \(targetW)x\(targetH)@\(targetFPS)fps"
            )
        }

        let actualCodec = CMFormatDescriptionGetMediaSubType(matchedFormat.formatDescription)
        let dims = CMVideoFormatDescriptionGetDimensions(matchedFormat.formatDescription)

        session.beginConfiguration()

        // Remove stale inputs/outputs
        for inp in session.inputs { session.removeInput(inp) }
        for out in session.outputs { session.removeOutput(out) }

        // Explicitly set sessionPreset alongside activeFormat so VerticalMode cannot hijack landscape presets
        let desiredPreset: AVCaptureSession.Preset?
        if dims.width == 3840 && dims.height == 2160 {
            desiredPreset = .hd4K3840x2160
        } else if dims.width == 1920 && dims.height == 1080 {
            desiredPreset = .hd1920x1080
        } else {
            desiredPreset = .high
        }
        if let preset = desiredPreset, session.canSetSessionPreset(preset) {
            session.sessionPreset = preset
        }

        let input = try AVCaptureDeviceInput(device: targetDevice)
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw VideoEngineError.captureError("Cannot add input for \(targetDevice.localizedName)")
        }
        session.addInput(input)

        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: actualCodec,
            kCVPixelBufferWidthKey as String: Int(dims.width),
            kCVPixelBufferHeightKey as String: Int(dims.height),
        ]
        videoOutput.setSampleBufferDelegate(self, queue: sampleQueue)

        guard session.canAddOutput(videoOutput) else {
            session.commitConfiguration()
            throw VideoEngineError.captureError("Cannot add AVCaptureVideoDataOutput")
        }
        session.addOutput(videoOutput)

        // Critical Link 2 Pro rule: assign frame durations VERBATIM from matched.videoSupportedFrameRateRanges
        try targetDevice.lockForConfiguration()
        targetDevice.activeFormat = matchedFormat
        targetDevice.activeVideoMinFrameDuration = matchedRange.minFrameDuration
        targetDevice.activeVideoMaxFrameDuration = matchedRange.maxFrameDuration
        targetDevice.unlockForConfiguration()

        session.commitConfiguration()

        // Re-assert video output dimensions & codec after commit
        activeDevice = targetDevice
        activeWireCodec = actualCodec
        activeWireCodecName = fourCCString(actualCodec)
        isRunning = true

        session.startRunning()
    }

    public func stop() {
        if session.isRunning {
            session.stopRunning()
        }
        isRunning = false
    }

    private func matchFormat(
        on device: AVCaptureDevice,
        codec: OSType?,
        width: Int,
        height: Int,
        fps: Double
    ) -> (AVCaptureDevice.Format, AVFrameRateRange)? {
        var best: (format: AVCaptureDevice.Format, range: AVFrameRateRange, score: Double)?

        for format in device.formats {
            let desc = format.formatDescription
            let subType = CMFormatDescriptionGetMediaSubType(desc)
            if let requiredCodec = codec, subType != requiredCodec { continue }

            let dims = CMVideoFormatDescriptionGetDimensions(desc)
            let dimDelta = abs(Int(dims.width) - width) + abs(Int(dims.height) - height)
            let orientationPenalty = ((Int(dims.width) >= Int(dims.height)) == (width >= height)) ? 0.0 : 50_000.0

            for range in format.videoSupportedFrameRateRanges {
                let coversFPS = fps >= (range.minFrameRate - 0.5) && fps <= (range.maxFrameRate + 0.5)
                let fpsPenalty = coversFPS ? 0.0 : (abs(range.maxFrameRate - fps) * 100.0 + 5_000.0)
                let exactRangeBonus = abs(range.minFrameRate - fps) < 0.5 && abs(range.maxFrameRate - fps) < 0.5 ? -50.0 : 0.0
                let score = Double(dimDelta) + orientationPenalty + fpsPenalty + exactRangeBonus

                if best == nil || score < best!.score {
                    best = (format, range, score)
                }
            }
        }

        if let b = best {
            return (b.format, b.range)
        }
        return nil
    }

    public func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let codecName = fourCCString(CVPixelBufferGetPixelFormatType(pb))
        onFrame?(pb, pts, codecName)
    }
}

// MARK: - Synthetic Frame Generator

/// Deterministic high-detail portrait + fine hair strands + glasses rim + noisy moving background
/// for unit tests and `--synthetic` A/B benchmarks.
public final class SyntheticFrameGenerator {
    public let width: Int
    public let height: Int

    public init(width: Int = 640, height: Int = 360) {
        self.width = width
        self.height = height
    }

    /// Generate a deterministic BGRA `CVPixelBuffer` for `frameIndex`.
    public func makeFrame(frameIndex: Int, backgroundNoise: Float = 0.04) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pb
        )
        guard status == kCVReturnSuccess, let buffer = pb else {
            throw VideoEngineError.textureCreationFailed("Synthetic CVPixelBuffer failed (\(status))")
        }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let bpr = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            throw VideoEngineError.textureCreationFailed("Synthetic CVPixelBuffer base address nil")
        }
        let ptr = base.assumingMemoryBound(to: UInt8.self)

        let w = width
        let h = height
        let t = Float(frameIndex)
        let swayX = sin(t * 0.08) * Float(w) * 0.012
        let swayY = cos(t * 0.06) * Float(h) * 0.008
        let cx = Float(w) * 0.5 + swayX
        let cy = Float(h) * 0.42 + swayY
        let headRX = Float(h) * 0.21
        let headRY = Float(h) * 0.26

        for y in 0..<h {
            let fy = Float(y)
            let rowPtr = ptr.advanced(by: y * bpr)
            for x in 0..<w {
                let fx = Float(x)

                // Moving noisy bookshelf/studio background with bright bokeh dots
                let pan = t * 1.4
                let stripe = sin((fx + pan) * 0.045) * 0.08 + cos((fy - pan * 0.3) * 0.035) * 0.06
                let shelf = (Int(fy) % max(1, h / 5) < 4) ? -0.10 : Float(0)
                let grain = (hash2D(x: x, y: y, seed: frameIndex) - 0.5) * 2.0 * backgroundNoise
                var bgR: Float = 0.14 + stripe + shelf + grain
                var bgG: Float = 0.24 + stripe * 0.7 + shelf + grain
                var bgB: Float = 0.36 + stripe * 0.5 + shelf + grain

                // Bright specular lights in background
                let l1d = hypot(fx - (Float(w) * 0.2 + sin(t * 0.05) * 18.0), fy - Float(h) * 0.24)
                let l2d = hypot(fx - (Float(w) * 0.82 - cos(t * 0.04) * 14.0), fy - Float(h) * 0.30)
                let light1 = max(0, 1.0 - l1d / (Float(h) * 0.06))
                let light2 = max(0, 1.0 - l2d / (Float(h) * 0.05))
                bgR += light1 * 0.85 + light2 * 0.65
                bgG += light1 * 0.72 + light2 * 0.85
                bgB += light1 * 0.45 + light2 * 0.92

                // Subject alpha and color
                let alpha = evaluateAlpha(x: fx, y: fy, cx: cx, cy: cy, headRX: headRX, headRY: headRY, w: Float(w), h: Float(h))
                var fgR: Float = 0
                var fgG: Float = 0
                var fgB: Float = 0

                if alpha > 0.001 {
                    let dx = fx - cx
                    let dy = fy - cy
                    let headDist = hypot(dx / headRX, dy / headRY)

                    if dy > headRY * 0.95 {
                        // Shoulders / dark charcoal sweater with subtle weave
                        let weave = sin(fx * 0.6) * sin(fy * 0.6) * 0.02
                        fgR = 0.20 + weave
                        fgG = 0.19 + weave
                        fgB = 0.22 + weave
                    } else if headDist < 0.98 && dy > -headRY * 0.55 {
                        // Face skin tone gradient
                        let shade = max(0, 1.0 - headDist * 0.55)
                        fgR = 0.76 * shade + 0.18
                        fgG = 0.56 * shade + 0.13
                        fgB = 0.44 * shade + 0.10

                        // Eyes & eyebrows
                        let eyeY = cy - headRY * 0.10
                        let eyeOffsetX = headRX * 0.38
                        let eyeR = headRX * 0.14
                        let dLeftEye = hypot(fx - (cx - eyeOffsetX), fy - eyeY)
                        let dRightEye = hypot(fx - (cx + eyeOffsetX), fy - eyeY)
                        if dLeftEye < eyeR * 0.55 || dRightEye < eyeR * 0.55 {
                            fgR = 0.10; fgG = 0.10; fgB = 0.12
                        }

                        // Thin glasses rim with bright specular glint
                        let glassRX = headRX * 0.26
                        let glassRY = headRY * 0.16
                        let lg = hypot((fx - (cx - eyeOffsetX)) / glassRX, (fy - eyeY) / glassRY)
                        let rg = hypot((fx - (cx + eyeOffsetX)) / glassRX, (fy - eyeY) / glassRY)
                        if (lg > 0.88 && lg < 1.06) || (rg > 0.88 && rg < 1.06) || (abs(fx - cx) < eyeOffsetX - glassRX && abs(fy - eyeY) < 2.2) {
                            let glint: Float = (abs(fx - (cx - eyeOffsetX - glassRX * 0.45)) < 4.0) ? 0.55 : 0.0
                            fgR = 0.14 + glint; fgG = 0.14 + glint; fgB = 0.17 + glint
                        }

                        // Lips
                        let mouthY = cy + headRY * 0.42
                        let md = hypot(dx / (headRX * 0.28), (fy - mouthY) / (headRY * 0.08))
                        if md < 1.0 {
                            fgR = 0.62; fgG = 0.28; fgB = 0.28
                        }
                    } else {
                        // Warm dark brown hair & fine hair strands
                        fgR = 0.22; fgG = 0.15; fgB = 0.11
                    }
                }

                let r = max(0, min(1, bgR * (1.0 - alpha) + fgR * alpha))
                let g = max(0, min(1, bgG * (1.0 - alpha) + fgG * alpha))
                let b = max(0, min(1, bgB * (1.0 - alpha) + fgB * alpha))
                rowPtr[x * 4] = UInt8(b * 255.0 + 0.5)
                rowPtr[x * 4 + 1] = UInt8(g * 255.0 + 0.5)
                rowPtr[x * 4 + 2] = UInt8(r * 255.0 + 0.5)
                rowPtr[x * 4 + 3] = 255
            }
        }
        return buffer
    }

    /// Ground-truth alpha mask (`0...1`) matching `makeFrame(frameIndex:)`.
    public func groundTruthAlpha(frameIndex: Int) -> [Float] {
        let t = Float(frameIndex)
        let swayX = sin(t * 0.08) * Float(width) * 0.012
        let swayY = cos(t * 0.06) * Float(height) * 0.008
        let cx = Float(width) * 0.5 + swayX
        let cy = Float(height) * 0.42 + swayY
        let headRX = Float(height) * 0.21
        let headRY = Float(height) * 0.26
        var out = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                out[y * width + x] = evaluateAlpha(
                    x: Float(x),
                    y: Float(y),
                    cx: cx,
                    cy: cy,
                    headRX: headRX,
                    headRY: headRY,
                    w: Float(width),
                    h: Float(height)
                )
            }
        }
        return out
    }

    private func evaluateAlpha(
        x: Float,
        y: Float,
        cx: Float,
        cy: Float,
        headRX: Float,
        headRY: Float,
        w: Float,
        h: Float
    ) -> Float {
        let dx = x - cx
        let dy = y - cy

        // Head ellipse
        let headD = hypot(dx / headRX, dy / headRY)
        var alpha = clamp01((1.04 - headD) / 0.08)

        // Shoulders ellipse
        let shCenterY = h * 1.02
        let shD = hypot(dx / (headRX * 2.55), (y - shCenterY) / (h * 0.42))
        alpha = max(alpha, clamp01((1.03 - shD) / 0.06))

        // Fine hair strands around upper crown & sides
        if dy < headRY * 0.55 {
            let angle = atan2(dy / headRY, dx / headRX)
            let strandWave = sin(angle * 36.0) * 0.5 + 0.5
            let strandExt = 1.0 + 0.14 * pow(strandWave, 4.0)
            let hairD = hypot(dx / (headRX * strandExt), dy / (headRY * strandExt))
            let strandAlpha = clamp01((1.02 - hairD) / 0.05) * (0.45 + 0.55 * strandWave)
            alpha = max(alpha, strandAlpha)
        }
        return clamp01(alpha)
    }

    private func hash2D(x: Int, y: Int, seed: Int) -> Float {
        var n = UInt64(bitPattern: Int64(x &* 374761393 &+ y &* 668265263 &+ seed &* 1442695041))
        n = (n ^ (n >> 13)) &* 1274126177
        n = n ^ (n >> 16)
        return Float(n & 0xFFFF) / 65535.0
    }

    private func clamp01(_ v: Float) -> Float {
        max(0, min(1, v))
    }
}

// MARK: - Video File Frame Reader

/// Offline `AVAssetReader` helper iterating BGRA `CVPixelBuffer` frames from local `.mp4` / `.mov` clips.
public final class VideoFileFrameReader {
    public let url: URL
    public private(set) var naturalSize: CGSize = .zero
    public private(set) var nominalFrameRate: Float = 30.0

    private var asset: AVURLAsset
    private var track: AVAssetTrack?
    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?

    public init(url: URL) throws {
        self.url = url
        self.asset = AVURLAsset(url: url)
        let loaded = try Self.loadVideoTrackSync(asset: asset)
        self.track = loaded.track
        self.naturalSize = loaded.size
        self.nominalFrameRate = loaded.fps
        try reset()
    }

    public func reset() throws {
        reader?.cancelReading()
        guard let track = track else {
            throw VideoEngineError.captureError("No video track found in \(url.lastPathComponent)")
        }
        let r = try AVAssetReader(asset: asset)
        let outSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ]
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: outSettings)
        out.alwaysCopiesSampleData = false
        guard r.canAdd(out) else {
            throw VideoEngineError.captureError("Cannot add AVAssetReaderTrackOutput for \(url.lastPathComponent)")
        }
        r.add(out)
        guard r.startReading() else {
            throw VideoEngineError.captureError(r.error?.localizedDescription ?? "AVAssetReader startReading failed")
        }
        self.reader = r
        self.output = out
    }

    public func nextFrame() -> (pixelBuffer: CVPixelBuffer, presentationTime: CMTime)? {
        guard let output = output, let sample = output.copyNextSampleBuffer() else {
            return nil
        }
        guard let pb = CMSampleBufferGetImageBuffer(sample) else { return nil }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        return (pb, pts)
    }

    private static func loadVideoTrackSync(asset: AVURLAsset) throws -> (track: AVAssetTrack, size: CGSize, fps: Float) {
        final class Box: @unchecked Sendable {
            var result: Result<(AVAssetTrack, CGSize, Float), Error>?
        }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                let tracks = try await asset.loadTracks(withMediaType: .video)
                guard let first = tracks.first else {
                    throw VideoEngineError.captureError("Clip contains no video track.")
                }
                let size = try await first.load(.naturalSize)
                let fps = try await first.load(.nominalFrameRate)
                box.result = .success((first, size, fps))
            } catch {
                box.result = .failure(error)
            }
            sem.signal()
        }
        sem.wait()
        switch box.result {
        case .success(let value): return value
        case .failure(let error): throw error
        case .none: throw VideoEngineError.captureError("Timed out loading video track.")
        }
    }
}
