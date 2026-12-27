import CoreMedia
import CoreVideo
import Foundation
import Metal

/// Capture & scaling profile for the studio video pipeline.
public enum CaptureProfile: String, CaseIterable, Codable, Sendable, Identifiable {
    case studio4KTo1080p30
    case smooth1080p60
    case metalfx1080p60To4K
    case native4K30

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .studio4KTo1080p30: return "Studio 4K → 1080p30"
        case .smooth1080p60: return "Smooth 1080p60"
        case .metalfx1080p60To4K: return "MetalFX 1080p60 → 4K"
        case .native4K30: return "Native 4K30"
        }
    }

    public var captureWidth: Int {
        switch self {
        case .studio4KTo1080p30, .native4K30: return 3840
        case .smooth1080p60, .metalfx1080p60To4K: return 1920
        }
    }

    public var captureHeight: Int {
        switch self {
        case .studio4KTo1080p30, .native4K30: return 2160
        case .smooth1080p60, .metalfx1080p60To4K: return 1080
        }
    }

    public var outputWidth: Int {
        switch self {
        case .studio4KTo1080p30, .smooth1080p60: return 1920
        case .metalfx1080p60To4K, .native4K30: return 3840
        }
    }

    public var outputHeight: Int {
        switch self {
        case .studio4KTo1080p30, .smooth1080p60: return 1080
        case .metalfx1080p60To4K, .native4K30: return 2160
        }
    }

    public var targetFPS: Double {
        switch self {
        case .studio4KTo1080p30, .native4K30: return 30.0
        case .smooth1080p60, .metalfx1080p60To4K: return 60.0
        }
    }

    public var usesLanczosDownsample: Bool {
        self == .studio4KTo1080p30
    }

    public var usesMetalFXUpscale: Bool {
        self == .metalfx1080p60To4K
    }
}

/// Wire pixel format preference for live UVC capture.
public enum WireFormatPreference: String, CaseIterable, Codable, Sendable, Identifiable {
    case auto2vuy
    case force2vuy
    case force420v

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto2vuy: return "Auto (2vuy preferred)"
        case .force2vuy: return "Force 2vuy (4:2:2)"
        case .force420v: return "Force 420v (4:2:0)"
        }
    }
}

/// Selectable foreground/person matting backend.
public enum MattingEngineChoice: String, CaseIterable, Codable, Sendable, Identifiable {
    case rvm960x540
    case hybridRVMVision
    case hybridRVMVisionFG
    case hybridRVM512VisionFG
    case rvm512x288
    case visionBalanced
    case visionFast
    case visionForegroundInstance
    case off

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .rvm960x540: return "RVM 960×540 (CoreML)"
        case .hybridRVMVision: return "Hybrid RVM × Vision"
        case .hybridRVMVisionFG: return "Hybrid RVM × Vision-FG"
        case .hybridRVM512VisionFG: return "Hybrid RVM-512 × Vision-FG (60fps)"
        case .rvm512x288: return "RVM 512×288 (CoreML)"
        case .visionBalanced: return "Vision Balanced"
        case .visionFast: return "Vision Fast"
        case .visionForegroundInstance: return "Vision Foreground Instance"
        case .off: return "Off"
        }
    }

    public var shortName: String {
        switch self {
        case .rvm960x540: return "RVM-960"
        case .hybridRVMVision: return "Hybrid R×V"
        case .hybridRVMVisionFG: return "Hybrid R×FG"
        case .hybridRVM512VisionFG: return "Hybrid 512×FG"
        case .rvm512x288: return "RVM-512"
        case .visionBalanced: return "Vision-Bal"
        case .visionFast: return "Vision-Fast"
        case .visionForegroundInstance: return "Vision-FG"
        case .off: return "Off"
        }
    }

    /// True if the required runtime API and model bundle are available on this system.
    public var isAvailable: Bool {
        switch self {
        case .rvm960x540, .hybridRVMVision:
            return ModelLocator.findRVMModel(variant: .rvm960x540) != nil
        case .hybridRVMVisionFG:
            if #available(macOS 14.0, *) {
                return ModelLocator.findRVMModel(variant: .rvm960x540) != nil
            }
            return false
        case .hybridRVM512VisionFG:
            if #available(macOS 14.0, *) {
                return ModelLocator.findRVMModel(variant: .rvm512x288) != nil
            }
            return false
        case .rvm512x288:
            return ModelLocator.findRVMModel(variant: .rvm512x288) != nil
        case .visionBalanced, .visionFast, .off:
            return true
        case .visionForegroundInstance:
            if #available(macOS 14.0, *) {
                return true
            }
            return false
        }
    }
}

/// Backdrop replacement / optical blur mode.
public enum BackgroundStyle: Equatable, Hashable, Codable, Sendable {
    case none
    case gaussianBlur
    case depthBokeh
    case customImage(URL)
    case customVideo(URL)

    private enum CodingKeys: String, CodingKey {
        case kind
        case url
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "none": self = .none
        case "gaussianBlur": self = .gaussianBlur
        case "depthBokeh": self = .depthBokeh
        case "customImage":
            self = .customImage(try container.decode(URL.self, forKey: .url))
        case "customVideo":
            self = .customVideo(try container.decode(URL.self, forKey: .url))
        default:
            self = .none
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .none:
            try container.encode("none", forKey: .kind)
        case .gaussianBlur:
            try container.encode("gaussianBlur", forKey: .kind)
        case .depthBokeh:
            try container.encode("depthBokeh", forKey: .kind)
        case .customImage(let url):
            try container.encode("customImage", forKey: .kind)
            try container.encode(url, forKey: .url)
        case .customVideo(let url):
            try container.encode("customVideo", forKey: .kind)
            try container.encode(url, forKey: .url)
        }
    }
}

/// Preview visualization and A/B comparison mode.
public enum PreviewComparisonMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case processed
    case splitRawVsProcessed
    case dualModelAB
    case alphaMatte
    case edgeFringeHeatmap

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .processed: return "Processed"
        case .splitRawVsProcessed: return "Split Raw / Processed"
        case .dualModelAB: return "Dual-Model A/B"
        case .alphaMatte: return "Alpha Matte"
        case .edgeFringeHeatmap: return "Edge Fringe Heatmap"
        }
    }

    var shaderModeIndex: Int32 {
        switch self {
        case .processed: return 0
        case .splitRawVsProcessed: return 1
        case .dualModelAB: return 2
        case .alphaMatte: return 3
        case .edgeFringeHeatmap: return 4
        }
    }
}

/// Built-in or user-supplied 3D `.cube` color grading LUT.
public enum CubeLUTChoice: Equatable, Hashable, Codable, Sendable {
    case none
    case naturalClean
    case warmStudio
    case tealCinema
    case custom(URL)

    private enum CodingKeys: String, CodingKey {
        case kind
        case url
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "none": self = .none
        case "naturalClean": self = .naturalClean
        case "warmStudio": self = .warmStudio
        case "tealCinema": self = .tealCinema
        case "custom":
            self = .custom(try container.decode(URL.self, forKey: .url))
        default:
            self = .none
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .none:
            try container.encode("none", forKey: .kind)
        case .naturalClean:
            try container.encode("naturalClean", forKey: .kind)
        case .warmStudio:
            try container.encode("warmStudio", forKey: .kind)
        case .tealCinema:
            try container.encode("tealCinema", forKey: .kind)
        case .custom(let url):
            try container.encode("custom", forKey: .kind)
            try container.encode(url, forKey: .url)
        }
    }

    public var displayName: String {
        switch self {
        case .none: return "None"
        case .naturalClean: return "Natural Clean"
        case .warmStudio: return "Warm Studio"
        case .tealCinema: return "Teal Cinema"
        case .custom(let url): return url.lastPathComponent
        }
    }
}

/// Full configuration for `MetalVideoPipeline`.
public struct VideoPipelineConfig: Equatable, Codable, Sendable {
    public var captureProfile: CaptureProfile
    public var wireFormatPreference: WireFormatPreference
    public var primaryMattingEngine: MattingEngineChoice
    public var secondaryMattingEngine: MattingEngineChoice
    public var backgroundStyle: BackgroundStyle
    public var blurIntensity: Float

    // Edge refinement
    public var guidedFilterEnabled: Bool
    public var guidedKernelDiameter: Int
    public var guidedEpsilon: Float
    public var temporalEMAEnabled: Bool
    public var spillRemovalEnabled: Bool
    public var spillStrength: Float
    public var rimLightStrength: Float

    // Image-quality chain
    public var lowLightDenoiseEnabled: Bool
    public var denoiseStrength: Float
    public var skinRetouchEnabled: Bool
    public var skinRetouchStrength: Float
    public var sharpenAmount: Float
    public var lutChoice: CubeLUTChoice

    // Comparison
    public var comparisonMode: PreviewComparisonMode
    public var splitPosition: Float

    // Inference cadence
    public var depthUpdateInterval: Int
    public var faceMaskUpdateInterval: Int

    public static let `default` = VideoPipelineConfig()

    public init(
        captureProfile: CaptureProfile = .smooth1080p60,
        wireFormatPreference: WireFormatPreference = .auto2vuy,
        primaryMattingEngine: MattingEngineChoice = .hybridRVMVisionFG,
        secondaryMattingEngine: MattingEngineChoice = .off,
        backgroundStyle: BackgroundStyle = .depthBokeh,
        blurIntensity: Float = 0.72,
        guidedFilterEnabled: Bool = true,
        guidedKernelDiameter: Int = 9,
        guidedEpsilon: Float = 0.002,
        temporalEMAEnabled: Bool = true,
        spillRemovalEnabled: Bool = true,
        spillStrength: Float = 0.75,
        rimLightStrength: Float = 0.15,
        lowLightDenoiseEnabled: Bool = false,
        denoiseStrength: Float = 0.35,
        skinRetouchEnabled: Bool = false,
        skinRetouchStrength: Float = 0.25,
        sharpenAmount: Float = 0.20,
        lutChoice: CubeLUTChoice = .naturalClean,
        comparisonMode: PreviewComparisonMode = .processed,
        splitPosition: Float = 0.5,
        depthUpdateInterval: Int = 3,
        faceMaskUpdateInterval: Int = 3
    ) {
        self.captureProfile = captureProfile
        self.wireFormatPreference = wireFormatPreference
        self.primaryMattingEngine = primaryMattingEngine
        self.secondaryMattingEngine = secondaryMattingEngine
        self.backgroundStyle = backgroundStyle
        self.blurIntensity = blurIntensity
        self.guidedFilterEnabled = guidedFilterEnabled
        self.guidedKernelDiameter = guidedKernelDiameter
        self.guidedEpsilon = guidedEpsilon
        self.temporalEMAEnabled = temporalEMAEnabled
        self.spillRemovalEnabled = spillRemovalEnabled
        self.spillStrength = spillStrength
        self.rimLightStrength = rimLightStrength
        self.lowLightDenoiseEnabled = lowLightDenoiseEnabled
        self.denoiseStrength = denoiseStrength
        self.skinRetouchEnabled = skinRetouchEnabled
        self.skinRetouchStrength = skinRetouchStrength
        self.sharpenAmount = sharpenAmount
        self.lutChoice = lutChoice
        self.comparisonMode = comparisonMode
        self.splitPosition = splitPosition
        self.depthUpdateInterval = max(1, depthUpdateInterval)
        self.faceMaskUpdateInterval = max(1, faceMaskUpdateInterval)
    }
}

/// Per-frame timing and stream metadata reported by `MetalVideoPipeline`.
public struct FrameTelemetry: Equatable, Codable, Sendable {
    public var fps: Double
    public var totalMs: Double
    public var mattingMs: Double
    public var secondaryMattingMs: Double
    public var guidedMs: Double
    public var depthMs: Double
    public var compositeMs: Double
    public var width: Int
    public var height: Int
    public var wireCodec: String
    public var modelAName: String
    public var modelBName: String

    public init(
        fps: Double = 0,
        totalMs: Double = 0,
        mattingMs: Double = 0,
        secondaryMattingMs: Double = 0,
        guidedMs: Double = 0,
        depthMs: Double = 0,
        compositeMs: Double = 0,
        width: Int = 0,
        height: Int = 0,
        wireCodec: String = "BGRA",
        modelAName: String = "Off",
        modelBName: String = "Off"
    ) {
        self.fps = fps
        self.totalMs = totalMs
        self.mattingMs = mattingMs
        self.secondaryMattingMs = secondaryMattingMs
        self.guidedMs = guidedMs
        self.depthMs = depthMs
        self.compositeMs = compositeMs
        self.width = width
        self.height = height
        self.wireCodec = wireCodec
        self.modelAName = modelAName
        self.modelBName = modelBName
    }
}

/// Sink protocol for virtual camera output (Wave 2 `VirtualCameraSinkClient` conforms to this).
public protocol VideoFrameSink: AnyObject, Sendable {
    func submitFrame(_ pixelBuffer: CVPixelBuffer, presentationTime: CMTime)
}

/// Output bundle returned by `MetalVideoPipeline.processPixelBuffer`.
public struct ProcessedFrameOutput {
    public let texture: MTLTexture
    public let pixelBuffer: CVPixelBuffer?
    public let alphaTextureA: MTLTexture?
    public let alphaTextureB: MTLTexture?
    public let rawTexture: MTLTexture
    public let telemetry: FrameTelemetry

    public init(
        texture: MTLTexture,
        pixelBuffer: CVPixelBuffer?,
        alphaTextureA: MTLTexture?,
        alphaTextureB: MTLTexture?,
        rawTexture: MTLTexture,
        telemetry: FrameTelemetry
    ) {
        self.texture = texture
        self.pixelBuffer = pixelBuffer
        self.alphaTextureA = alphaTextureA
        self.alphaTextureB = alphaTextureB
        self.rawTexture = rawTexture
        self.telemetry = telemetry
    }
}

/// Errors thrown by the Metal video pipeline, LUT loader, recorder, and capture engine.
public enum VideoEngineError: LocalizedError, Sendable {
    case metalDeviceUnavailable
    case metalCommandQueueUnavailable
    case shaderSourceNotFound(String)
    case pipelineCreationFailed(String)
    case textureCreationFailed(String)
    case modelNotFound(String)
    case modelInferenceFailed(String)
    case unsupportedPixelFormat(OSType)
    case lutParseError(String)
    case recorderError(String)
    case captureError(String)
    case snapshotError(String)
    case unavailableOnOS(String)

    public var errorDescription: String? {
        switch self {
        case .metalDeviceUnavailable:
            return "No Metal GPU device available."
        case .metalCommandQueueUnavailable:
            return "Failed to create Metal command queue."
        case .shaderSourceNotFound(let detail):
            return "Metal shader source not found: \(detail)"
        case .pipelineCreationFailed(let detail):
            return "Metal compute pipeline creation failed: \(detail)"
        case .textureCreationFailed(let detail):
            return "Metal texture creation failed: \(detail)"
        case .modelNotFound(let name):
            return "CoreML model not found: \(name)"
        case .modelInferenceFailed(let detail):
            return "CoreML model inference failed: \(detail)"
        case .unsupportedPixelFormat(let format):
            return "Unsupported pixel format: \(fourCCString(format))"
        case .lutParseError(let detail):
            return "Invalid .cube LUT: \(detail)"
        case .recorderError(let detail):
            return "Recorder error: \(detail)"
        case .captureError(let detail):
            return "Capture session error: \(detail)"
        case .snapshotError(let detail):
            return "Snapshot export failed: \(detail)"
        case .unavailableOnOS(let detail):
            return "Feature unavailable on this macOS version: \(detail)"
        }
    }
}

/// Formats a CoreVideo FourCC pixel format code as a 4-character string.
public func fourCCString(_ code: OSType) -> String {
    let bytes: [UInt8] = [
        UInt8((code >> 24) & 0xff),
        UInt8((code >> 16) & 0xff),
        UInt8((code >> 8) & 0xff),
        UInt8(code & 0xff),
    ]
    let printable = bytes.map { (32...126).contains($0) ? Character(UnicodeScalar($0)) : "?" }
    return String(printable)
}

/// Dynamic CoreML `.mlmodelc` locator checking env override, app bundle resources, and repo Models/.
public enum ModelLocator {
    public static func candidateDirectories() -> [URL] {
        var dirs: [URL] = []
        let fm = FileManager.default

        if let envDir = ProcessInfo.processInfo.environment["OPEN_360_LINK_MODELS_DIR"], !envDir.isEmpty {
            dirs.append(URL(fileURLWithPath: envDir, isDirectory: true))
        }

        if let resURL = Bundle.main.resourceURL {
            dirs.append(resURL.appendingPathComponent("Models", isDirectory: true))
            dirs.append(resURL)
        }

        dirs.append(Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/Models", isDirectory: true))

        // Relative to current working directory
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
        dirs.append(cwd.appendingPathComponent("Models", isDirectory: true))
        dirs.append(cwd.appendingPathComponent("macos/Open360LinkMenuBar/Models", isDirectory: true))

        // Relative to source tree (helps `swift test` from any working directory)
        let sourceFile = URL(fileURLWithPath: #filePath)
        let packageRoot = sourceFile
            .deletingLastPathComponent() // Open360LinkVideoEngine
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // Open360LinkMenuBar
        dirs.append(packageRoot.appendingPathComponent("Models", isDirectory: true))

        // Deduplicate while preserving priority order
        var seen = Set<String>()
        return dirs.filter { url in
            let std = url.standardizedFileURL.path
            guard !seen.contains(std) else { return false }
            seen.insert(std)
            return true
        }
    }

    public static func findRVMModel(variant: MattingEngineChoice) -> URL? {
        let exactNames: [String]
        let tokens: [String]
        switch variant {
        case .rvm960x540:
            exactNames = [
                "rvm_mobilenetv3_960x540.mlmodelc",
                "RVM_MobileNetV3_960x540.mlmodelc",
                "RVM_960x540.mlmodelc",
                "RobustVideoMatting_960x540.mlmodelc",
            ]
            tokens = ["rvm", "960"]
        case .rvm512x288:
            exactNames = [
                "rvm_mobilenetv3_512x288.mlmodelc",
                "RVM_MobileNetV3_512x288.mlmodelc",
                "RVM_512x288.mlmodelc",
                "RobustVideoMatting_512x288.mlmodelc",
            ]
            tokens = ["rvm", "512"]
        default:
            return nil
        }
        return findModel(exactNames: exactNames, fallbackTokens: tokens)
    }

    public static func findDepthModel() -> URL? {
        findModel(
            exactNames: [
                "DepthAnythingV2_Small_392x224.mlmodelc",
                "DepthAnythingV2SmallF16.mlmodelc",
                "depth_anything_v2_small_392x224.mlmodelc",
            ],
            fallbackTokens: ["depth", "anything"]
        )
    }

    private static func findModel(exactNames: [String], fallbackTokens: [String]) -> URL? {
        let fm = FileManager.default
        let dirs = candidateDirectories()
        for dir in dirs {
            for name in exactNames {
                let candidate = dir.appendingPathComponent(name, isDirectory: true)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                    return candidate
                }
            }
        }
        for dir in dirs {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard item.pathExtension == "mlmodelc" else { continue }
                let lower = item.lastPathComponent.lowercased()
                if fallbackTokens.allSatisfy({ lower.contains($0) }) {
                    return item
                }
            }
        }
        return nil
    }
}
