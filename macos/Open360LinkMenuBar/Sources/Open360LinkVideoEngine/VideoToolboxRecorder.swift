import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers
import VideoToolbox

/// Hardware video codec choice for `VideoToolboxRecorder`.
public enum VideoCodecChoice: String, CaseIterable, Codable, Sendable, Identifiable {
    case hevc
    case h264

    public var id: String { rawValue }

    var avCodecType: AVVideoCodecType {
        switch self {
        case .hevc: return .hevc
        case .h264: return .h264
        }
    }

    var profileLevel: CFString {
        switch self {
        case .hevc: return kVTProfileLevel_HEVC_Main_AutoLevel
        case .h264: return kVTProfileLevel_H264_High_AutoLevel
        }
    }
}

/// Hardware VideoToolbox `AVAssetWriter` recording processed BGRA `CVPixelBuffer`s to `.mp4` or `.mov`.
public final class VideoToolboxRecorder {
    private let outputURL: URL
    private let width: Int
    private let height: Int
    private let codec: VideoCodecChoice
    private let bitrate: Int
    private let fps: Double

    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var sessionStarted: Bool = false
    private let lock = NSLock()

    public private(set) var isRecording: Bool = false
    public private(set) var frameCount: Int = 0

    public init(
        outputURL: URL,
        width: Int,
        height: Int,
        codec: VideoCodecChoice = .hevc,
        bitrate: Int = 16_000_000,
        fps: Double = 30.0
    ) {
        self.outputURL = outputURL
        self.width = width
        self.height = height
        self.codec = codec
        self.bitrate = bitrate
        self.fps = fps
    }

    public func start(realTime: Bool = true) throws {
        lock.lock()
        defer { lock.unlock() }

        guard !isRecording else { return }
        let fm = FileManager.default
        if fm.fileExists(atPath: outputURL.path) {
            try fm.removeItem(at: outputURL)
        }

        let fileType: AVFileType = outputURL.pathExtension.lowercased() == "mov" ? .mov : .mp4
        let assetWriter = try AVAssetWriter(outputURL: outputURL, fileType: fileType)

        let compressionProps: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoAllowFrameReorderingKey: false,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoProfileLevelKey: codec.profileLevel,
        ]
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: codec.avCodecType,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compressionProps,
        ]

        let writerInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        writerInput.expectsMediaDataInRealTime = realTime

        let sourceAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ]
        let pixelAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: writerInput,
            sourcePixelBufferAttributes: sourceAttrs
        )

        guard assetWriter.canAdd(writerInput) else {
            throw VideoEngineError.recorderError("AVAssetWriter cannot add video input for \(width)x\(height) \(codec.rawValue)")
        }
        assetWriter.add(writerInput)
        guard assetWriter.startWriting() else {
            throw VideoEngineError.recorderError(assetWriter.error?.localizedDescription ?? "startWriting failed")
        }

        self.writer = assetWriter
        self.input = writerInput
        self.adaptor = pixelAdaptor
        self.sessionStarted = false
        self.frameCount = 0
        self.isRecording = true
    }

    public func append(_ pixelBuffer: CVPixelBuffer, presentationTime: CMTime) throws {
        lock.lock()
        defer { lock.unlock() }

        guard isRecording, let writer = writer, let input = input, let adaptor = adaptor else {
            throw VideoEngineError.recorderError("Recorder is not started.")
        }
        if writer.status == .failed {
            throw VideoEngineError.recorderError(writer.error?.localizedDescription ?? "Writer failed")
        }
        if !sessionStarted {
            writer.startSession(atSourceTime: presentationTime)
            sessionStarted = true
        }
        // Wait briefly if non-realtime encoding queue is momentarily saturated
        var waitCycles = 0
        while !input.isReadyForMoreMediaData && waitCycles < 200 {
            usleep(1_000)
            waitCycles += 1
        }
        guard input.isReadyForMoreMediaData else {
            throw VideoEngineError.recorderError("Video input remained busy; dropped frame.")
        }
        guard adaptor.append(pixelBuffer, withPresentationTime: presentationTime) else {
            throw VideoEngineError.recorderError(writer.error?.localizedDescription ?? "Failed to append pixel buffer")
        }
        frameCount += 1
    }

    public func finish() async throws {
        guard let (w, inp) = takeActiveWriter() else { return }
        inp.markAsFinished()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            w.finishWriting {
                continuation.resume()
            }
        }
        if w.status == .failed {
            throw VideoEngineError.recorderError(w.error?.localizedDescription ?? "finishWriting failed")
        }
    }

    private func takeActiveWriter() -> (AVAssetWriter, AVAssetWriterInput)? {
        lock.lock()
        defer { lock.unlock() }
        guard isRecording, let activeWriter = writer, let activeInput = input else {
            return nil
        }
        isRecording = false
        writer = nil
        input = nil
        adaptor = nil
        sessionStarted = false
        return (activeWriter, activeInput)
    }
}

/// Lossless PNG snapshot utilities for `CVPixelBuffer` and `MTLTexture`.
public enum SnapshotExporter {
    public static func savePNG(pixelBuffer: CVPixelBuffer, to url: URL) throws {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            throw VideoEngineError.snapshotError("CVPixelBuffer base address is nil")
        }

        let bitmapInfo: CGBitmapInfo
        let colorSpace: CGColorSpace
        let bpc = 8
        let bpp: Int

        switch fmt {
        case kCVPixelFormatType_32BGRA:
            colorSpace = CGColorSpaceCreateDeviceRGB()
            bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            bpp = 32
        case kCVPixelFormatType_32RGBA:
            colorSpace = CGColorSpaceCreateDeviceRGB()
            bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            bpp = 32
        case kCVPixelFormatType_OneComponent8:
            colorSpace = CGColorSpaceCreateDeviceGray()
            bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue)
            bpp = 8
        default:
            throw VideoEngineError.unsupportedPixelFormat(fmt)
        }

        let data = Data(bytes: base, count: bpr * h)
        guard let provider = CGDataProvider(data: data as CFData),
              let cgImage = CGImage(
                  width: w,
                  height: h,
                  bitsPerComponent: bpc,
                  bitsPerPixel: bpp,
                  bytesPerRow: bpr,
                  space: colorSpace,
                  bitmapInfo: bitmapInfo,
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else {
            throw VideoEngineError.snapshotError("Failed to create CGImage from CVPixelBuffer")
        }
        try writeCGImagePNG(cgImage, to: url)
    }

    public static func saveTexturePNG(texture: MTLTexture, to url: URL) throws {
        let w = texture.width
        let h = texture.height
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        let region = MTLRegionMake2D(0, 0, w, h)

        switch texture.pixelFormat {
        case .rgba8Unorm, .rgba8Unorm_srgb:
            texture.getBytes(&rgba, bytesPerRow: w * 4, from: region, mipmapLevel: 0)
        case .bgra8Unorm, .bgra8Unorm_srgb:
            var bgra = [UInt8](repeating: 0, count: w * h * 4)
            texture.getBytes(&bgra, bytesPerRow: w * 4, from: region, mipmapLevel: 0)
            for i in 0..<(w * h) {
                let p = i * 4
                rgba[p] = bgra[p + 2]
                rgba[p + 1] = bgra[p + 1]
                rgba[p + 2] = bgra[p]
                rgba[p + 3] = bgra[p + 3]
            }
        case .rgba16Float:
            var raw = [UInt16](repeating: 0, count: w * h * 4)
            raw.withUnsafeMutableBytes { buf in
                texture.getBytes(buf.baseAddress!, bytesPerRow: w * 8, from: region, mipmapLevel: 0)
            }
            for i in 0..<(w * h) {
                let p = i * 4
                rgba[p] = floatToU8(Float(Float16(bitPattern: raw[p])))
                rgba[p + 1] = floatToU8(Float(Float16(bitPattern: raw[p + 1])))
                rgba[p + 2] = floatToU8(Float(Float16(bitPattern: raw[p + 2])))
                rgba[p + 3] = 255
            }
        case .rgba32Float:
            var raw = [Float](repeating: 0, count: w * h * 4)
            raw.withUnsafeMutableBytes { buf in
                texture.getBytes(buf.baseAddress!, bytesPerRow: w * 16, from: region, mipmapLevel: 0)
            }
            for i in 0..<(w * h) {
                let p = i * 4
                rgba[p] = floatToU8(raw[p])
                rgba[p + 1] = floatToU8(raw[p + 1])
                rgba[p + 2] = floatToU8(raw[p + 2])
                rgba[p + 3] = 255
            }
        case .r8Unorm:
            var gray = [UInt8](repeating: 0, count: w * h)
            texture.getBytes(&gray, bytesPerRow: w, from: region, mipmapLevel: 0)
            for i in 0..<(w * h) {
                let v = gray[i]
                let p = i * 4
                rgba[p] = v; rgba[p + 1] = v; rgba[p + 2] = v; rgba[p + 3] = 255
            }
        case .r16Float:
            var gray = [UInt16](repeating: 0, count: w * h)
            gray.withUnsafeMutableBytes { buf in
                texture.getBytes(buf.baseAddress!, bytesPerRow: w * 2, from: region, mipmapLevel: 0)
            }
            for i in 0..<(w * h) {
                let v = floatToU8(Float(Float16(bitPattern: gray[i])))
                let p = i * 4
                rgba[p] = v; rgba[p + 1] = v; rgba[p + 2] = v; rgba[p + 3] = 255
            }
        case .r32Float:
            var gray = [Float](repeating: 0, count: w * h)
            gray.withUnsafeMutableBytes { buf in
                texture.getBytes(buf.baseAddress!, bytesPerRow: w * 4, from: region, mipmapLevel: 0)
            }
            for i in 0..<(w * h) {
                let v = floatToU8(gray[i])
                let p = i * 4
                rgba[p] = v; rgba[p + 1] = v; rgba[p + 2] = v; rgba[p + 3] = 255
            }
        default:
            throw VideoEngineError.snapshotError("Unsupported MTLPixelFormat rawValue \(texture.pixelFormat.rawValue)")
        }

        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData),
              let cgImage = CGImage(
                  width: w,
                  height: h,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: w * 4,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else {
            throw VideoEngineError.snapshotError("Failed to create CGImage from MTLTexture")
        }
        try writeCGImagePNG(cgImage, to: url)
    }

    private static func floatToU8(_ v: Float) -> UInt8 {
        UInt8(max(0, min(1, v)) * 255.0 + 0.5)
    }

    private static func writeCGImagePNG(_ image: CGImage, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw VideoEngineError.snapshotError("CGImageDestinationCreateWithURL failed for \(url.path)")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw VideoEngineError.snapshotError("CGImageDestinationFinalize failed for \(url.path)")
        }
    }
}
