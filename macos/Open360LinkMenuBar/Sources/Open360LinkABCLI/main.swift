import AVFoundation
import CoreGraphics
import CoreMedia
import CoreText
import CoreVideo
import Foundation
import ImageIO
import Metal
import Open360LinkVideoEngine
import UniformTypeIdentifiers

// MARK: - CLI Options

struct CLIOptions {
    enum InputMode {
        case synthetic
        case live
        case videoFile(URL)
    }

    var mode: InputMode = .synthetic
    var seconds: Double = 3.0
    var compareDeviceName: String?
    var width: Int = 1280
    var height: Int = 720
    var frameCount: Int = 30
    var includeInstance: Bool = true
    var explicitIncludeInstance: Bool = false
    var recordStrip: Bool = true
    var outDir: URL

    static func defaultOutDir() -> URL {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        return URL(fileURLWithPath: "/tmp/open360-ab-\(fmt.string(from: Date()))", isDirectory: true)
    }

    static func parse(_ args: [String]) throws -> CLIOptions? {
        var opts = CLIOptions(outDir: defaultOutDir())
        var stripOverride: Bool?
        var i = 1
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "-h", "--help":
                printUsage()
                return nil
            case "--synthetic":
                opts.mode = .synthetic
            case "--live":
                opts.mode = .live
            case "--seconds":
                i += 1
                guard i < args.count, let v = Double(args[i]), v > 0 else {
                    throw CLIError.invalidArgument("--seconds requires a positive number")
                }
                opts.seconds = v
            case "--input":
                i += 1
                guard i < args.count else {
                    throw CLIError.invalidArgument("--input requires a video path")
                }
                opts.mode = .videoFile(URL(fileURLWithPath: args[i]))
            case "--compare-device":
                i += 1
                guard i < args.count else {
                    throw CLIError.invalidArgument("--compare-device requires a device name")
                }
                opts.compareDeviceName = args[i]
            case "--width":
                i += 1
                guard i < args.count, let v = Int(args[i]), v >= 160 else {
                    throw CLIError.invalidArgument("--width requires an integer >= 160")
                }
                opts.width = v
            case "--height":
                i += 1
                guard i < args.count, let v = Int(args[i]), v >= 120 else {
                    throw CLIError.invalidArgument("--height requires an integer >= 120")
                }
                opts.height = v
            case "--frames":
                i += 1
                guard i < args.count, let v = Int(args[i]), v >= 2 else {
                    throw CLIError.invalidArgument("--frames requires an integer >= 2")
                }
                opts.frameCount = v
            case "--include-instance":
                opts.includeInstance = true
                opts.explicitIncludeInstance = true
            case "--skip-instance":
                opts.includeInstance = false
            case "--record-strip":
                stripOverride = true
            case "--no-strip":
                stripOverride = false
            case "--out":
                i += 1
                guard i < args.count else {
                    throw CLIError.invalidArgument("--out requires a directory path")
                }
                opts.outDir = URL(fileURLWithPath: args[i], isDirectory: true)
            default:
                throw CLIError.invalidArgument("Unknown argument: \(arg)")
            }
            i += 1
        }

        if let stripOverride {
            opts.recordStrip = stripOverride
        } else {
            switch opts.mode {
            case .synthetic, .live:
                opts.recordStrip = true
            case .videoFile:
                opts.recordStrip = false
            }
        }
        return opts
    }

    static func printUsage() {
        print("""
        open-360-link-ab — Open 360 Link Metal/CoreML A/B Benchmark CLI

        Usage:
          open-360-link-ab [options]

        Options:
          --synthetic                 Generate deterministic hair/glasses/moving-bg frames (default)
          --live                      Capture real frames from Insta360 Link 2 Pro (+ 2vuy vs 420v burst)
          --seconds <N>               Duration in seconds for --live capture (default: 3.0)
          --input <video.mp4>         Read frames from a local video file
          --compare-device "<Name>"   Capture & benchmark an external virtual camera device
          --width <W>                 Synthetic frame width (default: 1280)
          --height <H>                Synthetic frame height (default: 720)
          --frames <N>                Number of synthetic/input frames (default: 30)
          --include-instance          Include Vision ForegroundInstance (macOS 14+)
          --skip-instance             Skip Vision ForegroundInstance even if available
          --record-strip              Write comparison.mp4 side-by-side VideoToolbox strip
          --no-strip                  Skip comparison.mp4 generation
          --out <dir>                 Output directory (default: /tmp/open360-ab-<timestamp>)
          -h, --help                  Show this help
        """)
    }
}

enum CLIError: LocalizedError {
    case invalidArgument(String)
    case captureFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidArgument(let msg): return msg
        case .captureFailed(let msg): return msg
        }
    }
}

// MARK: - Report Models

struct BenchmarkRow: Codable {
    let configName: String
    let engine: String
    let guided: Bool
    let ema: Bool
    let spill: Bool
    let frames: Int
    let p50Ms: Double
    let p95Ms: Double
    let fps: Double
    let mattingMs: Double
    let guidedMs: Double
    let dct8x8Blockiness: Double
    let laplacianSharpness: Double
    let temporalNoise: Double
    let alphaFlicker: Double
    let haloBleed: Double
    let bgColorBleed: Double

    enum CodingKeys: String, CodingKey {
        case configName = "config_name"
        case engine
        case guided
        case ema
        case spill
        case frames
        case p50Ms = "p50_ms"
        case p95Ms = "p95_ms"
        case fps
        case mattingMs = "matting_ms"
        case guidedMs = "guided_ms"
        case dct8x8Blockiness = "dct8x8_blockiness"
        case laplacianSharpness = "laplacian_sharpness"
        case temporalNoise = "temporal_noise"
        case alphaFlicker = "alpha_flicker"
        case haloBleed = "halo_bleed"
        case bgColorBleed = "bg_color_bleed"
    }
}

struct CodecComparisonRow: Codable {
    let codec: String
    let frames: Int
    let width: Int
    let height: Int
    let dct8x8Blockiness: Double
    let laplacianSharpness: Double
    let temporalNoise: Double

    enum CodingKeys: String, CodingKey {
        case codec
        case frames
        case width
        case height
        case dct8x8Blockiness = "dct8x8_blockiness"
        case laplacianSharpness = "laplacian_sharpness"
        case temporalNoise = "temporal_noise"
    }
}

struct FullReport: Codable {
    let timestamp: String
    let mode: String
    let width: Int
    let height: Int
    let frameCount: Int
    let codecComparison: [CodecComparisonRow]
    let configs: [BenchmarkRow]
    let notes: [String]

    enum CodingKeys: String, CodingKey {
        case timestamp
        case mode
        case width
        case height
        case frameCount = "frame_count"
        case codecComparison = "codec_comparison"
        case configs
        case notes
    }
}

// MARK: - Benchmark Config List

struct EvalConfig {
    let name: String
    let engine: MattingEngineChoice
    let guided: Bool
    let ema: Bool
    let spill: Bool
    let backgroundStyle: BackgroundStyle

    func makePipelineConfig() -> VideoPipelineConfig {
        VideoPipelineConfig(
            captureProfile: .smooth1080p60,
            wireFormatPreference: .auto2vuy,
            primaryMattingEngine: engine,
            secondaryMattingEngine: .off,
            backgroundStyle: backgroundStyle,
            blurIntensity: 0.72,
            guidedFilterEnabled: guided,
            guidedKernelDiameter: 9,
            guidedEpsilon: 0.002,
            temporalEMAEnabled: ema,
            spillRemovalEnabled: spill,
            spillStrength: 0.75,
            rimLightStrength: 0.12,
            lowLightDenoiseEnabled: false,
            skinRetouchEnabled: false,
            sharpenAmount: 0.20,
            lutChoice: .none,
            comparisonMode: .processed,
            splitPosition: 0.5
        )
    }
}

func buildEvalConfigs(includeInstance: Bool) -> [EvalConfig] {
    var list: [EvalConfig] = [
        EvalConfig(
            name: "Off (Baseline)",
            engine: .off,
            guided: false,
            ema: false,
            spill: false,
            backgroundStyle: .none
        ),
    ]

    if MattingEngineChoice.hybridRVMVision.isAvailable {
        list.append(EvalConfig(
            name: "Hybrid RVM x Vision + Depth Bokeh",
            engine: .hybridRVMVision,
            guided: true,
            ema: true,
            spill: true,
            backgroundStyle: .depthBokeh
        ))
    }

    if MattingEngineChoice.rvm960x540.isAvailable {
        list.append(EvalConfig(
            name: "RVM 960x540 + Depth Bokeh",
            engine: .rvm960x540,
            guided: true,
            ema: true,
            spill: true,
            backgroundStyle: .depthBokeh
        ))
        list.append(EvalConfig(
            name: "RVM 960x540 + Guided + EMA + Spill",
            engine: .rvm960x540,
            guided: true,
            ema: true,
            spill: true,
            backgroundStyle: .gaussianBlur
        ))
        list.append(EvalConfig(
            name: "RVM 960x540 (Raw)",
            engine: .rvm960x540,
            guided: false,
            ema: false,
            spill: false,
            backgroundStyle: .gaussianBlur
        ))
    }

    if MattingEngineChoice.rvm512x288.isAvailable {
        list.append(EvalConfig(
            name: "RVM 512x288 + Guided + EMA + Spill",
            engine: .rvm512x288,
            guided: true,
            ema: true,
            spill: true,
            backgroundStyle: .gaussianBlur
        ))
    }

    list.append(EvalConfig(
        name: "Vision Balanced + Guided + EMA + Spill",
        engine: .visionBalanced,
        guided: true,
        ema: true,
        spill: true,
        backgroundStyle: .gaussianBlur
    ))
    list.append(EvalConfig(
        name: "Vision Fast",
        engine: .visionFast,
        guided: false,
        ema: false,
        spill: false,
        backgroundStyle: .gaussianBlur
    ))

    if includeInstance && MattingEngineChoice.hybridRVMVisionFG.isAvailable {
        list.append(EvalConfig(
            name: "Hybrid RVM x Vision-FG + Depth Bokeh",
            engine: .hybridRVMVisionFG,
            guided: true,
            ema: true,
            spill: true,
            backgroundStyle: .depthBokeh
        ))
    }

    if includeInstance && MattingEngineChoice.hybridRVM512VisionFG.isAvailable {
        list.append(EvalConfig(
            name: "Hybrid RVM-512 x Vision-FG + Depth Bokeh",
            engine: .hybridRVM512VisionFG,
            guided: true,
            ema: true,
            spill: true,
            backgroundStyle: .depthBokeh
        ))
    }

    if includeInstance && MattingEngineChoice.visionForegroundInstance.isAvailable {
        list.append(EvalConfig(
            name: "Vision ForegroundInstance",
            engine: .visionForegroundInstance,
            guided: true,
            ema: true,
            spill: true,
            backgroundStyle: .gaussianBlur
        ))
    }

    return list
}

// MARK: - Capture Helpers

final class FrameCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [CVPixelBuffer] = []
    private let maxFrames: Int
    private var warmupRemaining: Int

    init(maxFrames: Int, warmupFrames: Int = 0) {
        self.maxFrames = maxFrames
        self.warmupRemaining = warmupFrames
    }

    func append(_ pb: CVPixelBuffer) {
        lock.lock()
        if warmupRemaining > 0 {
            warmupRemaining -= 1
            lock.unlock()
            return
        }
        guard frames.count < maxFrames else {
            lock.unlock()
            return
        }
        lock.unlock()
        guard let copy = deepCopyPixelBuffer(pb) else { return }
        lock.lock()
        if frames.count < maxFrames {
            frames.append(copy)
        }
        lock.unlock()
    }

    func count() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return frames.count
    }

    func snapshot() -> [CVPixelBuffer] {
        lock.lock()
        defer { lock.unlock() }
        return frames
    }
}

func deepCopyPixelBuffer(_ src: CVPixelBuffer) -> CVPixelBuffer? {
    let w = CVPixelBufferGetWidth(src)
    let h = CVPixelBufferGetHeight(src)
    let fmt = CVPixelBufferGetPixelFormatType(src)
    var dst: CVPixelBuffer?
    let attrs: [String: Any] = [
        kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, fmt, attrs as CFDictionary, &dst) == kCVReturnSuccess,
          let out = dst else {
        return nil
    }

    CVPixelBufferLockBaseAddress(src, .readOnly)
    CVPixelBufferLockBaseAddress(out, [])
    defer {
        CVPixelBufferUnlockBaseAddress(src, .readOnly)
        CVPixelBufferUnlockBaseAddress(out, [])
    }

    let planeCount = CVPixelBufferGetPlaneCount(src)
    if planeCount == 0 {
        let srcBPR = CVPixelBufferGetBytesPerRow(src)
        let dstBPR = CVPixelBufferGetBytesPerRow(out)
        guard let sBase = CVPixelBufferGetBaseAddress(src),
              let dBase = CVPixelBufferGetBaseAddress(out) else {
            return nil
        }
        let copyBPR = min(srcBPR, dstBPR)
        for y in 0..<h {
            memcpy(dBase.advanced(by: y * dstBPR), sBase.advanced(by: y * srcBPR), copyBPR)
        }
    } else {
        for plane in 0..<planeCount {
            let ph = CVPixelBufferGetHeightOfPlane(src, plane)
            let srcBPR = CVPixelBufferGetBytesPerRowOfPlane(src, plane)
            let dstBPR = CVPixelBufferGetBytesPerRowOfPlane(out, plane)
            guard let sBase = CVPixelBufferGetBaseAddressOfPlane(src, plane),
                  let dBase = CVPixelBufferGetBaseAddressOfPlane(out, plane) else {
                return nil
            }
            let copyBPR = min(srcBPR, dstBPR)
            for y in 0..<ph {
                memcpy(dBase.advanced(by: y * dstBPR), sBase.advanced(by: y * srcBPR), copyBPR)
            }
        }
    }
    return out
}

func captureBurst(
    device: AVCaptureDevice,
    profile: CaptureProfile,
    wirePreference: WireFormatPreference,
    durationSeconds: Double,
    maxFrames: Int
) throws -> (frames: [CVPixelBuffer], codecName: String) {
    let engine = CaptureSessionEngine()
    let collector = FrameCollector(maxFrames: maxFrames, warmupFrames: 3)
    engine.onFrame = { pb, _, _ in
        collector.append(pb)
    }
    try engine.start(device: device, profile: profile, wirePreference: wirePreference)
    Thread.sleep(forTimeInterval: 0.5)
    let deadline = Date().addingTimeInterval(durationSeconds)
    while Date() < deadline && collector.count() < maxFrames {
        Thread.sleep(forTimeInterval: 0.05)
    }
    let codecName = engine.activeWireCodecName
    engine.stop()
    return (collector.snapshot(), codecName)
}

func convertToRGBAndLuma(pixelBuffer: CVPixelBuffer, pipeline: MetalVideoPipeline) throws -> (rgb: [Float], luma: [Float], cgImage: CGImage?, width: Int, height: Int) {
    let tex = try pipeline.convertToRGBATexture(pixelBuffer)
    let rgb = QualityMetrics.extractRGB(from: tex)
    let w = tex.width
    let h = tex.height
    var luma = [Float](repeating: 0, count: w * h)
    for i in 0..<(w * h) {
        luma[i] = 0.2126 * rgb[i * 3] + 0.7152 * rgb[i * 3 + 1] + 0.0722 * rgb[i * 3 + 2]
    }
    return (rgb, luma, cgImageFromTexture(tex), w, h)
}

// MARK: - Math & Image Helpers

func percentile(_ values: [Double], _ p: Double) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    let idx = max(0, min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded())))
    return sorted[idx]
}

func mean(_ values: [Double]) -> Double {
    guard !values.isEmpty else { return 0 }
    return values.reduce(0, +) / Double(values.count)
}

func rgbToLuma(_ rgb: [Float], count: Int) -> [Float] {
    var luma = [Float](repeating: 0, count: count)
    for i in 0..<count {
        luma[i] = 0.2126 * rgb[i * 3] + 0.7152 * rgb[i * 3 + 1] + 0.0722 * rgb[i * 3 + 2]
    }
    return luma
}

func cgImageFromTexture(_ texture: MTLTexture) -> CGImage? {
    let w = texture.width
    let h = texture.height
    let region = MTLRegionMake2D(0, 0, w, h)
    var rgba = [UInt8](repeating: 255, count: w * h * 4)

    switch texture.pixelFormat {
    case .rgba16Float:
        var raw = [UInt16](repeating: 0, count: w * h * 4)
        raw.withUnsafeMutableBytes { buf in
            texture.getBytes(buf.baseAddress!, bytesPerRow: w * 8, from: region, mipmapLevel: 0)
        }
        for i in 0..<(w * h) {
            let p = i * 4
            rgba[p] = UInt8(max(0, min(1, Float(Float16(bitPattern: raw[p])))) * 255.0 + 0.5)
            rgba[p + 1] = UInt8(max(0, min(1, Float(Float16(bitPattern: raw[p + 1])))) * 255.0 + 0.5)
            rgba[p + 2] = UInt8(max(0, min(1, Float(Float16(bitPattern: raw[p + 2])))) * 255.0 + 0.5)
        }
    case .r16Float:
        var raw = [UInt16](repeating: 0, count: w * h)
        raw.withUnsafeMutableBytes { buf in
            texture.getBytes(buf.baseAddress!, bytesPerRow: w * 2, from: region, mipmapLevel: 0)
        }
        for i in 0..<(w * h) {
            let v = UInt8(max(0, min(1, Float(Float16(bitPattern: raw[i])))) * 255.0 + 0.5)
            let p = i * 4
            rgba[p] = v; rgba[p + 1] = v; rgba[p + 2] = v
        }
    case .rgba8Unorm, .rgba8Unorm_srgb:
        texture.getBytes(&rgba, bytesPerRow: w * 4, from: region, mipmapLevel: 0)
    default:
        return nil
    }

    let data = Data(rgba)
    guard let provider = CGDataProvider(data: data as CFData) else { return nil }
    return CGImage(
        width: w,
        height: h,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: w * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
        provider: provider,
        decode: nil,
        shouldInterpolate: true,
        intent: .defaultIntent
    )
}

func renderContactSheetPNG(
    tiles: [(label: String, image: CGImage?)],
    columns: Int,
    tileWidth: Int = 640,
    tileHeight: Int = 360,
    to url: URL
) throws {
    guard !tiles.isEmpty else { return }
    let cols = max(1, min(columns, tiles.count))
    let rows = (tiles.count + cols - 1) / cols
    let labelH = 30
    let pad = 10
    let canvasW = cols * tileWidth + (cols + 1) * pad
    let canvasH = rows * (tileHeight + labelH) + (rows + 1) * pad

    guard let ctx = CGContext(
        data: nil,
        width: canvasW,
        height: canvasH,
        bitsPerComponent: 8,
        bytesPerRow: canvasW * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    ) else {
        throw VideoEngineError.snapshotError("Failed to create contact sheet CGContext")
    }

    ctx.setFillColor(CGColor(red: 0.07, green: 0.08, blue: 0.10, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: canvasW, height: canvasH))

    let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, 14, nil)
    let textAttrs: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0.94, green: 0.96, blue: 0.98, alpha: 1.0),
    ]

    for (idx, tile) in tiles.enumerated() {
        let col = idx % cols
        let row = idx / cols
        let x = pad + col * (tileWidth + pad)
        let yTop = canvasH - pad - row * (tileHeight + labelH + pad)
        let barRect = CGRect(x: x, y: yTop - labelH, width: tileWidth, height: labelH)
        let imgRect = CGRect(x: x, y: yTop - labelH - tileHeight, width: tileWidth, height: tileHeight)

        ctx.setFillColor(CGColor(red: 0.13, green: 0.15, blue: 0.19, alpha: 1.0))
        ctx.fill(barRect)
        ctx.setFillColor(CGColor(red: 0.02, green: 0.02, blue: 0.03, alpha: 1.0))
        ctx.fill(imgRect)

        if let img = tile.image {
            ctx.draw(img, in: imgRect)
        }

        let attrStr = NSAttributedString(string: tile.label, attributes: textAttrs)
        let line = CTLineCreateWithAttributedString(attrStr)
        ctx.textPosition = CGPoint(x: CGFloat(x + 10), y: barRect.minY + 9)
        CTLineDraw(line, ctx)
    }

    guard let outImg = ctx.makeImage(),
          let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw VideoEngineError.snapshotError("Failed to create PNG destination for \(url.path)")
    }
    CGImageDestinationAddImage(dest, outImg, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw VideoEngineError.snapshotError("Failed to finalize PNG at \(url.path)")
    }
}

func makeStripFrame(
    panels: [(label: String, image: CGImage?)],
    width: Int = 1280,
    height: Int = 720
) -> CVPixelBuffer? {
    guard !panels.isEmpty else { return nil }
    var pb: CVPixelBuffer?
    let attrs: [String: Any] = [
        kCVPixelBufferIOSurfacePropertiesKey as String: [:],
    ]
    guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess,
          let buffer = pb else {
        return nil
    }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
    let bpr = CVPixelBufferGetBytesPerRow(buffer)

    guard let ctx = CGContext(
        data: base,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: bpr,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    ) else {
        return nil
    }

    ctx.setFillColor(CGColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

    let count = min(4, panels.count)
    let cols = count <= 2 ? count : 2
    let rows = count <= 2 ? 1 : 2
    let cellW = width / cols
    let cellH = height / rows
    let labelH = 26

    let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, 13, nil)
    let attrsText: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0.96, green: 0.98, blue: 1.0, alpha: 1.0),
    ]

    for i in 0..<count {
        let col = i % cols
        let row = i / cols
        let x = col * cellW
        let yTop = height - row * cellH
        let imgRect = CGRect(x: x + 2, y: yTop - cellH + 2, width: cellW - 4, height: cellH - labelH - 4)
        let barRect = CGRect(x: x + 2, y: yTop - labelH, width: cellW - 4, height: labelH - 2)

        if let img = panels[i].image {
            ctx.draw(img, in: imgRect)
        }
        ctx.setFillColor(CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.68))
        ctx.fill(barRect)

        let line = CTLineCreateWithAttributedString(NSAttributedString(string: panels[i].label, attributes: attrsText))
        ctx.textPosition = CGPoint(x: CGFloat(x + 10), y: barRect.minY + 6)
        CTLineDraw(line, ctx)
    }

    return buffer
}

// MARK: - Markdown Formatting

func formatReportMarkdown(_ report: FullReport) -> String {
    var lines: [String] = []
    lines.append("# Open 360 Link — A/B Benchmark Report")
    lines.append("")
    lines.append("- **Timestamp:** `\(report.timestamp)`")
    lines.append("- **Mode:** `\(report.mode)`")
    lines.append("- **Resolution:** `\(report.width)×\(report.height)`")
    lines.append("- **Frames per config:** `\(report.frameCount)`")
    lines.append("")

    if !report.codecComparison.isEmpty {
        lines.append("## Wire Codec Comparison (`2vuy` vs `420v`)")
        lines.append("")
        lines.append("| Codec | Frames | Resolution | DCT 8×8 Blockiness | Laplacian Sharpness | Temporal Noise |")
        lines.append("| :--- | ---: | :---: | ---: | ---: | ---: |")
        for row in report.codecComparison {
            lines.append(String(
                format: "| %@ | %d | %d×%d | %.4f | %.5f | %.5f |",
                row.codec, row.frames, row.width, row.height,
                row.dct8x8Blockiness, row.laplacianSharpness, row.temporalNoise
            ))
        }
        lines.append("")
    }

    lines.append("## Matting & Video Pipeline Comparison")
    lines.append("")
    lines.append("| Config | p50 ms | p95 ms | FPS | Matting ms | Guided ms | Blockiness | Sharpness | Temp Noise | Alpha Flicker | Halo Bleed | BG Bleed |")
    lines.append("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
    for r in report.configs {
        lines.append(String(
            format: "| %@ | %.2f | %.2f | %.1f | %.2f | %.2f | %.4f | %.5f | %.5f | %.5f | %.5f | %.5f |",
            r.configName, r.p50Ms, r.p95Ms, r.fps,
            r.mattingMs, r.guidedMs,
            r.dct8x8Blockiness, r.laplacianSharpness, r.temporalNoise,
            r.alphaFlicker, r.haloBleed, r.bgColorBleed
        ))
    }

    if !report.notes.isEmpty {
        lines.append("")
        lines.append("## Notes")
        lines.append("")
        for note in report.notes {
            lines.append("- \(note)")
        }
    }
    lines.append("")
    return lines.joined(separator: "\n")
}

// MARK: - Runner

func runCLI() async throws {
    guard let opts = try CLIOptions.parse(CommandLine.arguments) else {
        return
    }

    let fm = FileManager.default
    try fm.createDirectory(at: opts.outDir, withIntermediateDirectories: true)

    let pipeline = try MetalVideoPipeline()
    var frames: [CVPixelBuffer] = []
    var gtAlphas: [[Float]]?
    var codecRows: [CodecComparisonRow] = []
    var notes: [String] = []
    let modeLabel: String

    switch opts.mode {
    case .synthetic:
        modeLabel = "synthetic"
        print("Generating \(opts.frameCount) synthetic frames (\(opts.width)×\(opts.height))...")
        let gen = SyntheticFrameGenerator(width: opts.width, height: opts.height)
        var alphas: [[Float]] = []
        for idx in 0..<opts.frameCount {
            frames.append(try gen.makeFrame(frameIndex: idx))
            alphas.append(gen.groundTruthAlpha(frameIndex: idx))
        }
        gtAlphas = alphas
        notes.append("Synthetic frames include fine hair strands, thin glasses rim with specular glint, and moving noisy studio background.")
        notes.append("Halo bleed evaluates fringe error against raw RGB / baseline foreground-background linear mix across 0.05 < alpha < 0.95.")

    case .live:
        modeLabel = "live"
        guard let device = CaptureSessionEngine.pickPreferredDevice() else {
            throw CLIError.captureFailed("No video capture devices detected for --live mode.")
        }
        print("Connected to \(device.localizedName). Running 2vuy vs 420v wire-codec A/B burst...")

        var codecTiles: [(label: String, image: CGImage?)] = []
        for (pref, label) in [(WireFormatPreference.force2vuy, "2vuy (4:2:2)"), (WireFormatPreference.force420v, "420v (4:2:0)")] {
            let burst = try captureBurst(
                device: device,
                profile: .smooth1080p60,
                wirePreference: pref,
                durationSeconds: 1.5,
                maxFrames: 12
            )
            if !burst.frames.isEmpty {
                var blockVals: [Double] = []
                var sharpVals: [Double] = []
                var noiseVals: [Double] = []
                var prevLuma: [Float]?
                var repImage: CGImage?
                var w = 0
                var h = 0
                for (i, pb) in burst.frames.enumerated() {
                    let conv = try convertToRGBAndLuma(pixelBuffer: pb, pipeline: pipeline)
                    w = conv.width; h = conv.height
                    blockVals.append(QualityMetrics.dct8x8Blockiness(luma: conv.luma, width: w, height: h))
                    sharpVals.append(QualityMetrics.laplacianSharpness(luma: conv.luma, width: w, height: h))
                    if let prev = prevLuma {
                        noiseVals.append(QualityMetrics.temporalNoise(previousLuma: prev, currentLuma: conv.luma))
                    }
                    prevLuma = conv.luma
                    if i == burst.frames.count / 2 {
                        repImage = conv.cgImage
                    }
                }
                codecRows.append(CodecComparisonRow(
                    codec: burst.codecName,
                    frames: burst.frames.count,
                    width: w,
                    height: h,
                    dct8x8Blockiness: mean(blockVals),
                    laplacianSharpness: mean(sharpVals),
                    temporalNoise: mean(noiseVals)
                ))
                codecTiles.append((label: "\(label) [\(burst.codecName)] \(w)×\(h)", image: repImage))
            } else {
                notes.append("No frames captured for codec preference \(label).")
            }
        }
        if !codecTiles.isEmpty {
            let codecSheetURL = opts.outDir.appendingPathComponent("contact_sheet_codecs.png")
            try renderContactSheetPNG(tiles: codecTiles, columns: 2, to: codecSheetURL)
        }

        let targetFrames = min(60, max(15, Int((opts.seconds * 15.0).rounded())))
        print("Capturing up to \(targetFrames) shared live frames for matting A/B (\(opts.seconds)s)...")
        let liveBurst = try captureBurst(
            device: device,
            profile: .smooth1080p60,
            wirePreference: .auto2vuy,
            durationSeconds: opts.seconds,
            maxFrames: targetFrames
        )
        guard !liveBurst.frames.isEmpty else {
            throw CLIError.captureFailed("Live capture returned 0 frames.")
        }
        frames = liveBurst.frames
        notes.append("Live frames captured from \(device.localizedName) using wire codec \(liveBurst.codecName).")

    case .videoFile(let url):
        modeLabel = "input:\(url.lastPathComponent)"
        print("Reading up to \(opts.frameCount) frames from \(url.path)...")
        let reader = try VideoFileFrameReader(url: url)
        while frames.count < opts.frameCount, let (pb, _) = reader.nextFrame() {
            if let copy = deepCopyPixelBuffer(pb) {
                frames.append(copy)
            }
        }
        guard !frames.isEmpty else {
            throw CLIError.captureFailed("No video frames read from \(url.path).")
        }
        notes.append("Input clip: \(url.path) (\(Int(reader.naturalSize.width))×\(Int(reader.naturalSize.height)) @ \(reader.nominalFrameRate)fps)")
    }

    let frameW = CVPixelBufferGetWidth(frames[0])
    let frameH = CVPixelBufferGetHeight(frames[0])
    let configs = buildEvalConfigs(includeInstance: opts.includeInstance)
    let repIndex = frames.count / 2

    var rows: [BenchmarkRow] = []
    var modelTiles: [(label: String, image: CGImage?)] = []
    var alphaTiles: [(label: String, image: CGImage?)] = []

    // Store per-frame rendered CGImages for up to 4 configs to encode comparison.mp4
    let stripConfigs = Array(configs.prefix(4))
    let stripConfigNames = Set(stripConfigs.map(\.name))
    var stripFramesByConfig: [String: [CGImage?]] = [:]

    // Cache baseline raw RGB frames for halo / bleed evaluation
    var baselineRGBs: [[Float]] = []

    for cfg in configs {
        print("Evaluating: \(cfg.name)...")
        pipeline.resetState()
        let pCfg = cfg.makePipelineConfig()

        // Pass 1: Tight uninterrupted timing burst (no CPU QualityMetrics interleaved)
        // to measure true real-time GPU/ANE throughput without inter-frame power gating.
        var totalTimes: [Double] = []
        var mattingTimes: [Double] = []
        var guidedTimes: [Double] = []
        totalTimes.reserveCapacity(frames.count)
        mattingTimes.reserveCapacity(frames.count)
        guidedTimes.reserveCapacity(frames.count)
        for (i, pb) in frames.enumerated() {
            let pts = CMTime(value: Int64(i), timescale: 60)
            let out = try pipeline.processPixelBuffer(pb, config: pCfg, presentationTime: pts)
            if i >= 2 || frames.count <= 4 {
                totalTimes.append(out.telemetry.totalMs)
                mattingTimes.append(out.telemetry.mattingMs)
                guidedTimes.append(out.telemetry.guidedMs)
            }
        }

        // Optional pipelined double-buffered wall-clock throughput check for Hybrid FG engines
        if cfg.engine == .hybridRVMVisionFG || cfg.engine == .hybridRVM512VisionFG {
            pipeline.resetState()
            let group = DispatchGroup()
            let tPipe0 = CFAbsoluteTimeGetCurrent()
            for (i, pb) in frames.enumerated() {
                group.enter()
                let pts = CMTime(value: Int64(i), timescale: 60)
                do {
                    try pipeline.processPixelBufferPipelined(pb, config: pCfg, presentationTime: pts) { _ in
                        group.leave()
                    }
                } catch {
                    group.leave()
                    throw error
                }
            }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                group.notify(queue: .global(qos: .userInteractive)) {
                    continuation.resume()
                }
            }
            let pipeWallMs = (CFAbsoluteTimeGetCurrent() - tPipe0) * 1000.0
            let pipeFPS = pipeWallMs > 0 ? (Double(frames.count) * 1000.0 / pipeWallMs) : 0
            notes.append(String(format: "Pipelined 2-slot throughput for `%@`: %.1f FPS (%.2f ms/frame wall-clock over %d frames).", cfg.name, pipeFPS, pipeWallMs / Double(max(1, frames.count)), frames.count))
        }

        // Pass 2: Quality metrics & contact sheet capture
        pipeline.resetState()
        var blockinessVals: [Double] = []
        var sharpnessVals: [Double] = []
        var noiseVals: [Double] = []
        var flickerVals: [Double] = []
        var haloVals: [Double] = []
        var bgBleedVals: [Double] = []

        var prevLuma: [Float]?
        var prevAlpha: [Float]?
        var repModelImage: CGImage?
        var repAlphaImage: CGImage?
        var capturedStrip: [CGImage?] = []

        for (i, pb) in frames.enumerated() {
            let pts = CMTime(value: Int64(i), timescale: 60)
            let out = try pipeline.processPixelBuffer(pb, config: pCfg, presentationTime: pts)

            let compRGB = QualityMetrics.extractRGB(from: out.texture)
            let luma = rgbToLuma(compRGB, count: out.texture.width * out.texture.height)
            blockinessVals.append(QualityMetrics.dct8x8Blockiness(luma: luma, width: out.texture.width, height: out.texture.height))
            sharpnessVals.append(QualityMetrics.laplacianSharpness(luma: luma, width: out.texture.width, height: out.texture.height))

            if let prev = prevLuma {
                noiseVals.append(QualityMetrics.temporalNoise(previousLuma: prev, currentLuma: luma))
            }
            prevLuma = luma

            if cfg.engine == .off {
                baselineRGBs.append(compRGB)
            }

            if let alphaTex = out.alphaTextureA {
                let alpha = QualityMetrics.extractSingleChannel(from: alphaTex)
                if let prevA = prevAlpha {
                    flickerVals.append(QualityMetrics.alphaTemporalFlicker(previousAlpha: prevA, currentAlpha: alpha))
                }
                prevAlpha = alpha

                if i < baselineRGBs.count {
                    let rawRGB = baselineRGBs[i]
                    if let gt = gtAlphas, i < gt.count {
                        let refMask = gt[i]
                        haloVals.append(QualityMetrics.foregroundHaloBleed(
                            compositeRGB: compRGB,
                            expectedFGRGB: rawRGB,
                            expectedBGRGB: rawRGB,
                            alphaMask: refMask
                        ))
                        bgBleedVals.append(QualityMetrics.backgroundColorBleed(
                            blurredRGB: compRGB,
                            cleanBackgroundRGB: rawRGB,
                            alphaMask: refMask,
                            width: out.texture.width,
                            height: out.texture.height
                        ))
                    } else {
                        haloVals.append(QualityMetrics.foregroundHaloBleed(
                            compositeRGB: compRGB,
                            expectedFGRGB: rawRGB,
                            expectedBGRGB: rawRGB,
                            alphaMask: alpha
                        ))
                        bgBleedVals.append(QualityMetrics.backgroundColorBleed(
                            blurredRGB: compRGB,
                            cleanBackgroundRGB: rawRGB,
                            alphaMask: alpha,
                            width: out.texture.width,
                            height: out.texture.height
                        ))
                    }
                }

                if i == repIndex {
                    repAlphaImage = cgImageFromTexture(alphaTex)
                }
            }

            let cgOut: CGImage?
            if i == repIndex || (opts.recordStrip && stripConfigNames.contains(cfg.name)) {
                cgOut = cgImageFromTexture(out.texture)
            } else {
                cgOut = nil
            }
            if i == repIndex {
                repModelImage = cgOut
            }
            if opts.recordStrip && stripConfigNames.contains(cfg.name) {
                capturedStrip.append(cgOut)
            }
        }

        let p50 = percentile(totalTimes, 0.50)
        let p95 = percentile(totalTimes, 0.95)
        let fps = p50 > 0 ? (1000.0 / p50) : 0

        let row = BenchmarkRow(
            configName: cfg.name,
            engine: cfg.engine.shortName,
            guided: cfg.guided,
            ema: cfg.ema,
            spill: cfg.spill,
            frames: frames.count,
            p50Ms: p50,
            p95Ms: p95,
            fps: fps,
            mattingMs: percentile(mattingTimes, 0.50),
            guidedMs: percentile(guidedTimes, 0.50),
            dct8x8Blockiness: mean(blockinessVals),
            laplacianSharpness: mean(sharpnessVals),
            temporalNoise: mean(noiseVals),
            alphaFlicker: mean(flickerVals),
            haloBleed: mean(haloVals),
            bgColorBleed: mean(bgBleedVals)
        )
        rows.append(row)

        modelTiles.append((
            label: "\(cfg.name) | p50 \(String(format: "%.1f", p50))ms (\(String(format: "%.1f", fps))fps)",
            image: repModelImage
        ))
        if cfg.engine != .off {
            alphaTiles.append((
                label: "\(cfg.name) | flicker \(String(format: "%.4f", row.alphaFlicker))",
                image: repAlphaImage
            ))
        }
        if opts.recordStrip && stripConfigNames.contains(cfg.name) {
            stripFramesByConfig[cfg.name] = capturedStrip
        }
    }

    // Optional external virtual camera comparison
    if let compareName = opts.compareDeviceName {
        let devices = CaptureSessionEngine.discoverVideoDevices()
        if let extDev = devices.first(where: { $0.localizedName.localizedCaseInsensitiveContains(compareName) }) {
            print("Capturing external comparison device: \(extDev.localizedName)...")
            let extBurst = try captureBurst(
                device: extDev,
                profile: .smooth1080p60,
                wirePreference: .auto2vuy,
                durationSeconds: 2.0,
                maxFrames: 20
            )
            if !extBurst.frames.isEmpty {
                var blockVals: [Double] = []
                var sharpVals: [Double] = []
                var noiseVals: [Double] = []
                var prevLuma: [Float]?
                var repCG: CGImage?
                for (i, pb) in extBurst.frames.enumerated() {
                    let conv = try convertToRGBAndLuma(pixelBuffer: pb, pipeline: pipeline)
                    blockVals.append(QualityMetrics.dct8x8Blockiness(luma: conv.luma, width: conv.width, height: conv.height))
                    sharpVals.append(QualityMetrics.laplacianSharpness(luma: conv.luma, width: conv.width, height: conv.height))
                    if let prev = prevLuma {
                        noiseVals.append(QualityMetrics.temporalNoise(previousLuma: prev, currentLuma: conv.luma))
                    }
                    prevLuma = conv.luma
                    if i == extBurst.frames.count / 2 { repCG = conv.cgImage }
                }
                let extRow = BenchmarkRow(
                    configName: "External: \(extDev.localizedName)",
                    engine: "ExtCam",
                    guided: false,
                    ema: false,
                    spill: false,
                    frames: extBurst.frames.count,
                    p50Ms: 0,
                    p95Ms: 0,
                    fps: Double(extBurst.frames.count) / 2.0,
                    mattingMs: 0,
                    guidedMs: 0,
                    dct8x8Blockiness: mean(blockVals),
                    laplacianSharpness: mean(sharpVals),
                    temporalNoise: mean(noiseVals),
                    alphaFlicker: 0,
                    haloBleed: 0,
                    bgColorBleed: 0
                )
                rows.append(extRow)
                modelTiles.append((label: "External: \(extDev.localizedName)", image: repCG))
            } else {
                notes.append("External device '\(extDev.localizedName)' produced 0 frames.")
            }
        } else {
            notes.append("External device matching '\(compareName)' not found. Available: \(devices.map(\.localizedName).joined(separator: ", "))")
        }
    }

    // Write contact sheets
    let modelsSheetURL = opts.outDir.appendingPathComponent("contact_sheet_models.png")
    try renderContactSheetPNG(tiles: modelTiles, columns: min(3, max(2, modelTiles.count)), to: modelsSheetURL)

    if !alphaTiles.isEmpty {
        let alphasSheetURL = opts.outDir.appendingPathComponent("contact_sheet_alphas.png")
        try renderContactSheetPNG(tiles: alphaTiles, columns: min(3, max(2, alphaTiles.count)), to: alphasSheetURL)
    }

    // Write comparison.mp4 strip via VideoToolbox
    if opts.recordStrip && !stripConfigs.isEmpty {
        let stripURL = opts.outDir.appendingPathComponent("comparison.mp4")
        let recorder = VideoToolboxRecorder(
            outputURL: stripURL,
            width: 1280,
            height: 720,
            codec: .h264,
            bitrate: 10_000_000,
            fps: 30.0
        )
        try recorder.start(realTime: false)
        for i in 0..<frames.count {
            let panels: [(label: String, image: CGImage?)] = stripConfigs.map { cfg in
                let imgs = stripFramesByConfig[cfg.name] ?? []
                let img = i < imgs.count ? imgs[i] : nil
                return (label: cfg.name, image: img)
            }
            if let stripPB = makeStripFrame(panels: panels, width: 1280, height: 720) {
                try recorder.append(stripPB, presentationTime: CMTime(value: Int64(i), timescale: 30))
            }
        }
        try await recorder.finish()
    }

    // Write report.json & report.md
    let isoFmt = ISO8601DateFormatter()
    let report = FullReport(
        timestamp: isoFmt.string(from: Date()),
        mode: modeLabel,
        width: frameW,
        height: frameH,
        frameCount: frames.count,
        codecComparison: codecRows,
        configs: rows,
        notes: notes
    )

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let jsonData = try encoder.encode(report)
    try jsonData.write(to: opts.outDir.appendingPathComponent("report.json"))

    let md = formatReportMarkdown(report)
    try md.write(to: opts.outDir.appendingPathComponent("report.md"), atomically: true, encoding: .utf8)

    print("\n\(md)")
    print("Artifacts written to: \(opts.outDir.path)")
}

do {
    try await runCLI()
} catch {
    fputs("error: \(error.localizedDescription)\n", stderr)
    exit(1)
}
