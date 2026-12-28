import CoreGraphics
import CoreMedia
import CoreML
import CoreVideo
import Foundation
import ImageIO
import Metal
import MetalPerformanceShaders
#if canImport(MetalFX)
import MetalFX
#endif

// Shader uniform structs matching `MetalVideoShaders.metal` layout exactly.
private struct TemporalEMAParams {
    var staticWeight: Float
    var motionWeight: Float
    var lowMotionThreshold: Float
    var highMotionThreshold: Float
    var reset: UInt32
}

private struct SpillParams {
    var strength: Float
    var radius: Int32
    var lowThreshold: Float
    var highThreshold: Float
}

private struct BlurParams {
    var radius: Int32
    var sigma: Float
}

private struct BokehParams {
    var maxRadius: Float
    var focusDepth: Float
    var focalRange: Float
    var specularBoost: Float
    var sampleCount: Int32
    var hasDepth: Float
}

private struct CompositeParams {
    var rimLightStrength: Float
    var hasBackdrop: UInt32
}

private struct DenoiseParams {
    var strength: Float
    var spatialSigma: Float
    var rangeSigma: Float
    var motionThreshold: Float
    var reset: UInt32
}

private struct SkinSmoothParams {
    var strength: Float
    var spatialSigma: Float
    var rangeSigma: Float
    var hasFaceMask: UInt32
}

private struct SharpenParams {
    var amount: Float
    var clampLimit: Float
}

private struct LUTParams {
    var domainMin: SIMD3<Float>
    var domainMax: SIMD3<Float>
    var size: Float
    var intensity: Float
}

private struct ScaleParams {
    var srcWidth: UInt32
    var srcHeight: UInt32
    var dstWidth: UInt32
    var dstHeight: UInt32
}

private struct ABComparisonParams {
    var mode: Int32
    var splitX: Float
    var dividerWidthPx: Float
}

struct TensorPackParams {
    var width: UInt32
    var height: UInt32
}

private struct TrailUpdateParams {
    var decay: Float
    var reset: UInt32
}

private struct CreativeFXParams {
    var mode: Int32
    var palette: Int32
    var backdropMode: Int32
    var outlineWidthPx: Float
    var glowStrength: Float
    var audioPulse: Float
}

private struct BehindOverlayParams {
    var opacity: Float
}

private struct TransparentOutputParams {
    var preserveAlphaFromMask: UInt32
    var premultiply: UInt32
}

struct HybridFuseParams {
    var dilateRadiusPx: Int32
    var gateLow: Float
    var gateHigh: Float
    var interiorRescue: Float
    var interiorLow: Float
    var interiorHigh: Float

    static let personBalanced = HybridFuseParams(
        dilateRadiusPx: 16,
        gateLow: 0.10,
        gateHigh: 0.45,
        interiorRescue: 0.95,
        interiorLow: 0.82,
        interiorHigh: 0.96
    )

    static let foregroundInstance = HybridFuseParams(
        dilateRadiusPx: 16,
        gateLow: 0.08,
        gateHigh: 0.35,
        interiorRescue: 0.98,
        interiorLow: 0.55,
        interiorHigh: 0.85
    )

    static let foregroundInstance512 = HybridFuseParams(
        dilateRadiusPx: 9,
        gateLow: 0.08,
        gateHigh: 0.35,
        interiorRescue: 0.98,
        interiorLow: 0.55,
        interiorHigh: 0.85
    )
}

/// Complete Metal + CoreML + MPS + MetalFX studio video processing pipeline.
public final class MetalVideoPipeline {
    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    private let preCommandQueue: MTLCommandQueue

    private let lock = NSLock()
    private let telemetryLock = NSLock()
    private var textureCache: CVMetalTextureCache?

    // Compute pipelines
    private let pYCbCr420ToRGBA: MTLComputePipelineState
    private let pYCbCr422ToRGBA: MTLComputePipelineState
    private let pBGRAPassthrough: MTLComputePipelineState
    private let pBilinearResize: MTLComputePipelineState
    private let pRGBAToBGRAOutput: MTLComputePipelineState
    private let pTemporalEMA: MTLComputePipelineState
    private let pSpillDecontam: MTLComputePipelineState
    private let pMaskedBlurH: MTLComputePipelineState
    private let pMaskedBlurV: MTLComputePipelineState
    private let pDepthBokeh: MTLComputePipelineState
    private let pComposite: MTLComputePipelineState
    private let pLowLightDenoise: MTLComputePipelineState
    private let pSkinSmooth: MTLComputePipelineState
    private let pSharpen: MTLComputePipelineState
    private let pApplyLUT: MTLComputePipelineState
    private let pLanczosDownsample: MTLComputePipelineState
    private let pABComparison: MTLComputePipelineState
    private let pHybridMaskFusion: MTLComputePipelineState
    private let pRGBAToNCHWFloat32: MTLComputePipelineState
    private let pRGBAToNCHWFloat16: MTLComputePipelineState
    private let pRGBAToBGRADownscale: MTLComputePipelineState
    private let pMaskedDownsample2x: MTLComputePipelineState
    private let pUpdateAlphaTrail: MTLComputePipelineState
    private let pCreativeFXComposite: MTLComputePipelineState
    private let pRGBAToBGRAPreserveAlpha: MTLComputePipelineState
    private let pBehindSubjectOverlay: MTLComputePipelineState

    // Backends
    private var primaryBackend: MattingBackend?
    private var primaryChoice: MattingEngineChoice = .off
    private var secondaryBackend: MattingBackend?
    private var secondaryChoice: MattingEngineChoice = .off
    private let depthBackend = CoreMLDepthBackend()
    private let faceMaskGenerator = FaceMaskGenerator()
    private let behindOverlayRenderer = BehindSubjectOverlayRenderer()

    // Cached LUTs and custom backdrops
    private var cachedLUTChoice: CubeLUTChoice?
    private var cachedLUT: LoadedCubeLUT?
    private var cachedBackdropURL: URL?
    private var cachedBackdropTexture: MTLTexture?
    private var cachedBackdropVideoReader: VideoFileFrameReader?

    // Working textures & history (2-slot rings for overlap-free pipelining)
    private var rawFullTexRing: [MTLTexture?] = [nil, nil]
    private var workRawTexRing: [MTLTexture?] = [nil, nil]
    private var pipelinedOutTexRing: [MTLTexture?] = [nil, nil]
    private var pipelinedSlot: Int = 0
    private let slotSemaphores: [DispatchSemaphore] = [DispatchSemaphore(value: 1), DispatchSemaphore(value: 1)]
    private var denoisedTex: MTLTexture?
    private var prevDenoisedTex: MTLTexture?
    private var skinTex: MTLTexture?
    private var sharpTex: MTLTexture?

    private var alphaUpsampledA: MTLTexture?
    private var alphaGuidedA: MTLTexture?
    private var alphaEMAA: MTLTexture?
    private var prevAlphaA: MTLTexture?
    private var prevLumaRefTex: MTLTexture?

    private var alphaUpsampledB: MTLTexture?
    private var alphaGuidedB: MTLTexture?
    private var alphaEMAB: MTLTexture?
    private var prevAlphaB: MTLTexture?

    private var guidedCoeffsTex: MTLTexture?
    private var guidedRGBHalfTex: MTLTexture?
    private var guidedSrcHalfTex: MTLTexture?
    private var guidedCoeffsHalfTex: MTLTexture?
    private var hybridFusedATex: MTLTexture?
    private var hybridFusedBTex: MTLTexture?
    private var halfBlurSrcTex: MTLTexture?
    private var halfBlurAlphaTex: MTLTexture?
    private var halfBlurHTex: MTLTexture?
    private var halfBackdropTex: MTLTexture?
    private var decontamATex: MTLTexture?
    private var decontamBTex: MTLTexture?
    private var blurHTex: MTLTexture?
    private var backdropWorkTex: MTLTexture?
    private var compATex: MTLTexture?
    private var compBTex: MTLTexture?
    private var lutOutTex: MTLTexture?
    private var fxTrailCurTex: MTLTexture?
    private var fxTrailPrevTex: MTLTexture?
    private var fxAlphaLag1Tex: MTLTexture?
    private var fxAlphaLag2Tex: MTLTexture?
    private var fxOutTex: MTLTexture?
    private var behindOverlayOutTex: MTLTexture?
    private var syphonOutTex: MTLTexture?
    private var finalABTex: MTLTexture?
    private var scaledOutTex: MTLTexture?
    private var hasFXTrailHistory: Bool = false

    private var guidedFilter: MPSImageGuidedFilter?
    private var guidedDiameter: Int = 0
    private var guidedFilterHalf: MPSImageGuidedFilter?
    private var guidedHalfDiameter: Int = 0

    #if canImport(MetalFX)
    private var spatialScaler: MTLFXSpatialScaler?
    private var scalerDims: (Int, Int, Int, Int) = (0, 0, 0, 0)
    #endif

    // Reusable 1x1 fallback textures
    private let dummySingleTex: MTLTexture
    private let dummyRGBATex: MTLTexture

    // IOSurface-backed BGRA output pool
    private var outputPool: CVPixelBufferPool?
    private var outputPoolDims: (Int, Int) = (0, 0)

    // State & telemetry
    private var hasHistory: Bool = false
    private var lastFrameDims: (Int, Int) = (0, 0)
    private var lastProfile: CaptureProfile?
    private var lastFrameTimestamp: CFAbsoluteTime = 0
    private var smoothedFPS: Double = 0

    public init(device: MTLDevice? = nil) throws {
        guard let dev = device ?? MTLCreateSystemDefaultDevice() else {
            throw VideoEngineError.metalDeviceUnavailable
        }
        guard let queue = dev.makeCommandQueue(),
              let preQueue = dev.makeCommandQueue() else {
            throw VideoEngineError.metalCommandQueueUnavailable
        }
        self.device = dev
        self.commandQueue = queue
        self.preCommandQueue = preQueue

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache)
        self.textureCache = cache

        let source = try Self.loadMetalShaderSource()
        let library = try dev.makeLibrary(source: source, options: nil)

        self.pYCbCr420ToRGBA = try Self.makePipeline(device: dev, library: library, name: "ycbcrBiPlanarBT709ToRGBA")
        self.pYCbCr422ToRGBA = try Self.makePipeline(device: dev, library: library, name: "ycbcr422BT709ToRGBA")
        self.pBGRAPassthrough = try Self.makePipeline(device: dev, library: library, name: "bgraPassthroughToRGBA")
        self.pBilinearResize = try Self.makePipeline(device: dev, library: library, name: "bilinearResizeRGBA")
        self.pRGBAToBGRAOutput = try Self.makePipeline(device: dev, library: library, name: "rgbaToBGRAOutput")
        self.pTemporalEMA = try Self.makePipeline(device: dev, library: library, name: "motionAdaptiveTemporalEMA")
        self.pSpillDecontam = try Self.makePipeline(device: dev, library: library, name: "foregroundSpillDecontamination")
        self.pMaskedBlurH = try Self.makePipeline(device: dev, library: library, name: "foregroundMaskedBlurH")
        self.pMaskedBlurV = try Self.makePipeline(device: dev, library: library, name: "foregroundMaskedBlurV")
        self.pDepthBokeh = try Self.makePipeline(device: dev, library: library, name: "depthAwareOpticalBokeh")
        self.pComposite = try Self.makePipeline(device: dev, library: library, name: "compositeBackdrop")
        self.pLowLightDenoise = try Self.makePipeline(device: dev, library: library, name: "lowLightTemporalBilateralDenoise")
        self.pSkinSmooth = try Self.makePipeline(device: dev, library: library, name: "faceMaskedSkinSmooth")
        self.pSharpen = try Self.makePipeline(device: dev, library: library, name: "unsharpMaskLuminance")
        self.pApplyLUT = try Self.makePipeline(device: dev, library: library, name: "apply3DLUT")
        self.pLanczosDownsample = try Self.makePipeline(device: dev, library: library, name: "lanczosDownsample")
        self.pABComparison = try Self.makePipeline(device: dev, library: library, name: "abComparisonComposite")
        self.pHybridMaskFusion = try Self.makePipeline(device: dev, library: library, name: "hybridMaskFusion")
        self.pRGBAToNCHWFloat32 = try Self.makePipeline(device: dev, library: library, name: "rgbaTexToNCHWFloat32")
        self.pRGBAToNCHWFloat16 = try Self.makePipeline(device: dev, library: library, name: "rgbaTexToNCHWFloat16")
        self.pRGBAToBGRADownscale = try Self.makePipeline(device: dev, library: library, name: "rgbaToBGRADownscale")
        self.pMaskedDownsample2x = try Self.makePipeline(device: dev, library: library, name: "maskedDownsample2x")
        self.pUpdateAlphaTrail = try Self.makePipeline(device: dev, library: library, name: "updateAlphaTrail")
        self.pCreativeFXComposite = try Self.makePipeline(device: dev, library: library, name: "creativeFXComposite")
        self.pRGBAToBGRAPreserveAlpha = try Self.makePipeline(device: dev, library: library, name: "rgbaToBGRAPreserveAlpha")
        self.pBehindSubjectOverlay = try Self.makePipeline(device: dev, library: library, name: "compositeBehindSubjectOverlay")

        let d1 = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: 1, height: 1, mipmapped: false)
        d1.usage = [.shaderRead]
        d1.storageMode = .shared
        guard let single = dev.makeTexture(descriptor: d1) else {
            throw VideoEngineError.textureCreationFailed("dummy single texture")
        }
        var oneHalf: UInt16 = Float16(1.0).bitPattern
        single.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &oneHalf, bytesPerRow: 2)
        self.dummySingleTex = single

        let d4 = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 1, height: 1, mipmapped: false)
        d4.usage = [.shaderRead]
        d4.storageMode = .shared
        guard let rgba = dev.makeTexture(descriptor: d4) else {
            throw VideoEngineError.textureCreationFailed("dummy rgba texture")
        }
        var blackHalf: [UInt16] = [0, 0, 0, Float16(1.0).bitPattern]
        rgba.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &blackHalf, bytesPerRow: 8)
        self.dummyRGBATex = rgba
    }

    /// True if MetalFX spatial upscaling is supported on this GPU.
    public var supportsMetalFX: Bool {
        #if canImport(MetalFX)
        return MTLFXSpatialScalerDescriptor.supportsDevice(device)
        #else
        return false
        #endif
    }

    /// Reset all recurrent matting states, temporal EMA history, denoiser history, depth, and face caches.
    public func resetState() {
        lock.lock()
        defer { lock.unlock() }
        drainInFlightSlotsLocked()
        resetStateLocked()
    }

    private func drainInFlightSlotsLocked() {
        for sem in slotSemaphores {
            sem.wait()
            sem.signal()
        }
    }

    private func resetStateLocked() {
        primaryBackend?.reset()
        secondaryBackend?.reset()
        depthBackend.reset()
        faceMaskGenerator.reset()
        hasHistory = false
        hasFXTrailHistory = false
        lastFrameDims = (0, 0)
    }

    /// Process a single `CVPixelBuffer` (`420v`, `2vuy`, or `BGRA`) synchronously through the studio Metal pipeline.
    public func processPixelBuffer(
        _ pixelBuffer: CVPixelBuffer,
        config: VideoPipelineConfig = .default,
        presentationTime: CMTime = .zero,
        sink: (any VideoFrameSink)? = nil,
        metalSink: (any MetalTextureSink)? = nil,
        audioPulse: Float = 0.0
    ) throws -> ProcessedFrameOutput {
        lock.lock()
        defer { lock.unlock() }
        drainInFlightSlotsLocked()
        guard let output = try executeFrameLocked(
            pixelBuffer,
            config: config,
            presentationTime: presentationTime,
            sink: sink,
            metalSink: metalSink,
            audioPulse: audioPulse,
            slot: 0,
            pipelinedCompletion: nil
        ) else {
            throw VideoEngineError.metalCommandQueueUnavailable
        }
        return output
    }

    /// Process a frame with 2-slot double-buffered GPU/ANE pipelining.
    /// Returns as soon as the main GPU command buffer is committed so Frame N+1 can overlap;
    /// `onComplete` fires on Metal's completion handler with the pre-blitted `.shared` output texture.
    public func processPixelBufferPipelined(
        _ pixelBuffer: CVPixelBuffer,
        config: VideoPipelineConfig = .default,
        presentationTime: CMTime = .zero,
        sink: (any VideoFrameSink)? = nil,
        metalSink: (any MetalTextureSink)? = nil,
        audioPulse: Float = 0.0,
        onComplete: @escaping (Result<ProcessedFrameOutput, Error>) -> Void
    ) throws {
        lock.lock()
        defer { lock.unlock() }

        let slot = pipelinedSlot
        pipelinedSlot ^= 1
        slotSemaphores[slot].wait()

        var didCommitMain = false
        defer {
            if !didCommitMain {
                slotSemaphores[slot].signal()
            }
        }

        _ = try executeFrameLocked(
            pixelBuffer,
            config: config,
            presentationTime: presentationTime,
            sink: sink,
            metalSink: metalSink,
            audioPulse: audioPulse,
            slot: slot,
            pipelinedCompletion: onComplete
        )
        didCommitMain = true
    }

    private func executeFrameLocked(
        _ pixelBuffer: CVPixelBuffer,
        config: VideoPipelineConfig,
        presentationTime: CMTime,
        sink: (any VideoFrameSink)?,
        metalSink: (any MetalTextureSink)?,
        audioPulse: Float,
        slot: Int,
        pipelinedCompletion: ((Result<ProcessedFrameOutput, Error>) -> Void)?
    ) throws -> ProcessedFrameOutput? {
        let totalStart = CFAbsoluteTimeGetCurrent()
        let srcW = CVPixelBufferGetWidth(pixelBuffer)
        let srcH = CVPixelBufferGetHeight(pixelBuffer)
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let wireCodec = fourCCString(fmt)

        let isPipelined = (pipelinedCompletion != nil)
        let otherSlot = 1 - slot

        if lastProfile != config.captureProfile {
            if isPipelined {
                slotSemaphores[otherSlot].wait()
                slotSemaphores[otherSlot].signal()
            }
            resetStateLocked()
            lastProfile = config.captureProfile
        }

        // Determine working resolution:
        // - For `studio4KTo1080p30`, downsample 4K input cleanly via Lanczos-3 to 1080p before matting/IQ
        // - For `metalfx1080p60To4K`, run matting/IQ at native input res, then upscale to output 4K via MetalFX
        let workW: Int
        let workH: Int
        if config.captureProfile.usesLanczosDownsample && (srcW > config.captureProfile.outputWidth || srcH > config.captureProfile.outputHeight) {
            workW = config.captureProfile.outputWidth
            workH = config.captureProfile.outputHeight
        } else {
            workW = srcW
            workH = srcH
        }

        let outW: Int
        let outH: Int
        if config.captureProfile.usesMetalFXUpscale && (workW < config.captureProfile.outputWidth || workH < config.captureProfile.outputHeight) {
            outW = config.captureProfile.outputWidth
            outH = config.captureProfile.outputHeight
        } else {
            outW = workW
            outH = workH
        }

        if lastFrameDims != (workW, workH) {
            if isPipelined {
                slotSemaphores[otherSlot].wait()
                slotSemaphores[otherSlot].signal()
            }
            hasHistory = false
            hasFXTrailHistory = false
            lastFrameDims = (workW, workH)
        }

        // Allocate/reuse working textures (keep any texture exposed in ProcessedFrameOutput .shared)
        var curRawFullTex: MTLTexture?
        if workW != srcW || workH != srcH {
            let rf = try ensureTex(rawFullTexRing[slot], width: srcW, height: srcH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
            rawFullTexRing[slot] = rf
            curRawFullTex = rf
        }
        let curWorkRawTex = try ensureTex(workRawTexRing[slot], width: workW, height: workH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite])
        workRawTexRing[slot] = curWorkRawTex
        denoisedTex = try ensureTex(denoisedTex, width: workW, height: workH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite])
        prevDenoisedTex = try ensureTex(prevDenoisedTex, width: workW, height: workH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
        skinTex = try ensureTex(skinTex, width: workW, height: workH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite])
        sharpTex = try ensureTex(sharpTex, width: workW, height: workH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite])
        prevLumaRefTex = try ensureTex(prevLumaRefTex, width: workW, height: workH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)

        alphaUpsampledA = try ensureTex(alphaUpsampledA, width: workW, height: workH, format: .r16Float, usage: [.shaderRead, .shaderWrite])
        alphaGuidedA = try ensureTex(alphaGuidedA, width: workW, height: workH, format: .r16Float, usage: [.shaderRead, .shaderWrite])
        alphaEMAA = try ensureTex(alphaEMAA, width: workW, height: workH, format: .r16Float, usage: [.shaderRead, .shaderWrite])
        prevAlphaA = try ensureTex(prevAlphaA, width: workW, height: workH, format: .r16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
        guidedCoeffsTex = try ensureTex(guidedCoeffsTex, width: workW, height: workH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
        decontamATex = try ensureTex(decontamATex, width: workW, height: workH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
        blurHTex = try ensureTex(blurHTex, width: workW, height: workH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
        backdropWorkTex = try ensureTex(backdropWorkTex, width: workW, height: workH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
        compATex = try ensureTex(compATex, width: workW, height: workH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite])
        lutOutTex = try ensureTex(lutOutTex, width: workW, height: workH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite])
        finalABTex = try ensureTex(finalABTex, width: workW, height: workH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite])

        let useHalfRes = (workW >= 1280 && workH >= 720)
        if useHalfRes {
            let hw = max(1, workW / 2)
            let hh = max(1, workH / 2)
            guidedRGBHalfTex = try ensureTex(guidedRGBHalfTex, width: hw, height: hh, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
            guidedSrcHalfTex = try ensureTex(guidedSrcHalfTex, width: hw, height: hh, format: .r16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
            guidedCoeffsHalfTex = try ensureTex(guidedCoeffsHalfTex, width: hw, height: hh, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
            halfBlurSrcTex = try ensureTex(halfBlurSrcTex, width: hw, height: hh, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
            halfBlurAlphaTex = try ensureTex(halfBlurAlphaTex, width: hw, height: hh, format: .r16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
            halfBlurHTex = try ensureTex(halfBlurHTex, width: hw, height: hh, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
            halfBackdropTex = try ensureTex(halfBackdropTex, width: hw, height: hh, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
        }

        let needDual = (config.comparisonMode == .dualModelAB && config.secondaryMattingEngine != .off)
        if needDual {
            alphaUpsampledB = try ensureTex(alphaUpsampledB, width: workW, height: workH, format: .r16Float, usage: [.shaderRead, .shaderWrite])
            alphaGuidedB = try ensureTex(alphaGuidedB, width: workW, height: workH, format: .r16Float, usage: [.shaderRead, .shaderWrite])
            alphaEMAB = try ensureTex(alphaEMAB, width: workW, height: workH, format: .r16Float, usage: [.shaderRead, .shaderWrite])
            prevAlphaB = try ensureTex(prevAlphaB, width: workW, height: workH, format: .r16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
            decontamBTex = try ensureTex(decontamBTex, width: workW, height: workH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
            compBTex = try ensureTex(compBTex, width: workW, height: workH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite])
        }

        // Sync matting backends
        primaryBackend = updateBackend(existing: primaryBackend, currentChoice: &primaryChoice, target: config.primaryMattingEngine)
        if config.secondaryMattingEngine != .off {
            secondaryBackend = updateBackend(existing: secondaryBackend, currentChoice: &secondaryChoice, target: config.secondaryMattingEngine)
        } else {
            secondaryBackend = nil
            secondaryChoice = .off
        }

        // Prepare zero-copy GPU pre-pass buffers for RVM / Hybrid / Depth backends
        let primaryHybridBackend = (primaryBackend?.isAvailable == true) ? (primaryBackend as? HybridRVMVisionBackend) : nil
        let primaryRVMBackend = (primaryBackend?.isAvailable == true) ? (primaryBackend as? CoreMLRVMBackend) : nil
        let secondaryHybridBackend = (needDual && secondaryBackend?.isAvailable == true) ? (secondaryBackend as? HybridRVMVisionBackend) : nil
        let secondaryRVMBackend = (needDual && secondaryBackend?.isAvailable == true) ? (secondaryBackend as? CoreMLRVMBackend) : nil
        let wantsDepth: Bool
        if case .depthBokeh = config.backgroundStyle, primaryBackend?.isAvailable == true {
            wantsDepth = true
        } else {
            wantsDepth = false
        }

        var primaryHybridPlan: HybridRVMVisionBackend.HybridPrePassPlan?
        var primaryRVMPrep: (buffer: MTLBuffer, width: Int, height: Int, dataType: MLMultiArrayDataType)?
        var secondaryHybridPlan: HybridRVMVisionBackend.HybridPrePassPlan?
        var secondaryRVMPrep: (buffer: MTLBuffer, width: Int, height: Int, dataType: MLMultiArrayDataType)?
        var depthPlan: CoreMLDepthBackend.DepthPrePassPlan?

        do {
            primaryHybridPlan = try primaryHybridBackend?.prepareGPUPrePass(device: device, sourceDims: (srcW, srcH))
            primaryRVMPrep = try primaryRVMBackend?.prepareGPUBuffer(device: device)
            secondaryHybridPlan = try secondaryHybridBackend?.prepareGPUPrePass(device: device, sourceDims: (srcW, srcH))
            secondaryRVMPrep = try secondaryRVMBackend?.prepareGPUBuffer(device: device)
            if wantsDepth {
                depthPlan = try depthBackend.prepareGPUPrePassIfNeeded(device: device, updateInterval: config.depthUpdateInterval)
            }
        } catch {
            if primaryHybridPlan?.visionStagingPB != nil && primaryHybridPlan?.visionIsInitialSync == false {
                primaryHybridBackend?.cancelPrePassVision()
            }
            if secondaryHybridPlan?.visionStagingPB != nil && secondaryHybridPlan?.visionIsInitialSync == false {
                secondaryHybridBackend?.cancelPrePassVision()
            }
            if depthPlan?.runSync == false {
                depthBackend.cancelPrePassDepth()
            }
            throw error
        }

        let needsPrePass = (primaryHybridPlan != nil)
            || (primaryRVMPrep != nil)
            || (secondaryHybridPlan != nil)
            || (secondaryRVMPrep != nil)
            || (depthPlan != nil)

        var preRetainedCVTextures: [CVMetalTexture] = []
        if needsPrePass {
            guard let preCmd = preCommandQueue.makeCommandBuffer() else {
                if primaryHybridPlan?.visionStagingPB != nil && primaryHybridPlan?.visionIsInitialSync == false {
                    primaryHybridBackend?.cancelPrePassVision()
                }
                if secondaryHybridPlan?.visionStagingPB != nil && secondaryHybridPlan?.visionIsInitialSync == false {
                    secondaryHybridBackend?.cancelPrePassVision()
                }
                if depthPlan?.runSync == false {
                    depthBackend.cancelPrePassDepth()
                }
                throw VideoEngineError.metalCommandQueueUnavailable
            }

            do {
                if workW != srcW || workH != srcH {
                    try encodeColorConversion(pixelBuffer: pixelBuffer, dst: curRawFullTex!, commandBuffer: preCmd, retained: &preRetainedCVTextures)
                    var sp = ScaleParams(srcWidth: UInt32(srcW), srcHeight: UInt32(srcH), dstWidth: UInt32(workW), dstHeight: UInt32(workH))
                    encode2D(commandBuffer: preCmd, pipeline: pLanczosDownsample, textures: [curRawFullTex!, curWorkRawTex], bytes: &sp, byteLength: MemoryLayout<ScaleParams>.stride, width: workW, height: workH)
                } else {
                    try encodeColorConversion(pixelBuffer: pixelBuffer, dst: curWorkRawTex, commandBuffer: preCmd, retained: &preRetainedCVTextures)
                }

                if let plan = primaryHybridPlan {
                    encodeTensorPack(commandBuffer: preCmd, src: curWorkRawTex, buffer: plan.rvmBuffer, width: plan.rvmWidth, height: plan.rvmHeight, dataType: plan.rvmDataType)
                    if let pb = plan.visionStagingPB {
                        encodeVisionStagingDownscale(commandBuffer: preCmd, src: curWorkRawTex, dstPB: pb, retained: &preRetainedCVTextures)
                    }
                } else if let prep = primaryRVMPrep {
                    encodeTensorPack(commandBuffer: preCmd, src: curWorkRawTex, buffer: prep.buffer, width: prep.width, height: prep.height, dataType: prep.dataType)
                }

                if let plan = secondaryHybridPlan {
                    encodeTensorPack(commandBuffer: preCmd, src: curWorkRawTex, buffer: plan.rvmBuffer, width: plan.rvmWidth, height: plan.rvmHeight, dataType: plan.rvmDataType)
                    if let pb = plan.visionStagingPB {
                        encodeVisionStagingDownscale(commandBuffer: preCmd, src: curWorkRawTex, dstPB: pb, retained: &preRetainedCVTextures)
                    }
                } else if let prep = secondaryRVMPrep {
                    encodeTensorPack(commandBuffer: preCmd, src: curWorkRawTex, buffer: prep.buffer, width: prep.width, height: prep.height, dataType: prep.dataType)
                }

                if let dPlan = depthPlan {
                    encodeTensorPack(commandBuffer: preCmd, src: curWorkRawTex, buffer: dPlan.buffer, width: dPlan.width, height: dPlan.height, dataType: dPlan.dataType)
                }
            } catch {
                if primaryHybridPlan?.visionStagingPB != nil && primaryHybridPlan?.visionIsInitialSync == false {
                    primaryHybridBackend?.cancelPrePassVision()
                }
                if secondaryHybridPlan?.visionStagingPB != nil && secondaryHybridPlan?.visionIsInitialSync == false {
                    secondaryHybridBackend?.cancelPrePassVision()
                }
                if depthPlan?.runSync == false {
                    depthBackend.cancelPrePassDepth()
                }
                throw error
            }

            preCmd.commit()
            preCmd.waitUntilCompleted()
            _ = preRetainedCVTextures.count
        }

        // Run CPU/CoreML/Vision inference (non-blocking async Vision-FG & Depth after frame 0)
        var mattingMs = 0.0
        var secondaryMattingMs = 0.0
        var depthMs = 0.0
        var rawAlphaATex: MTLTexture?
        var rawAlphaBTex: MTLTexture?
        var hybridInputsA: (rvmTex: MTLTexture, visionTex: MTLTexture, fuseParams: HybridFuseParams)?
        var hybridInputsB: (rvmTex: MTLTexture, visionTex: MTLTexture, fuseParams: HybridFuseParams)?
        var depthTex: MTLTexture?
        var faceMaskTex: MTLTexture?
        var modelAName = config.primaryMattingEngine.shortName
        var modelBName = config.secondaryMattingEngine.shortName
        var primaryDispatchedVision = false
        var secondaryDispatchedVision = false
        var depthDispatched = false

        do {
            if let hybridA = primaryHybridBackend {
                primaryDispatchedVision = true
                let res = try hybridA.computeFusedInputs(
                    sourcePixelBuffer: pixelBuffer,
                    commandQueue: commandQueue,
                    device: device,
                    plan: primaryHybridPlan
                )
                hybridInputsA = (res.rvmTex, res.visionTex, res.fuseParams)
                mattingMs = res.elapsedMs
                modelAName = hybridA.name
            } else if let rvmA = primaryRVMBackend, primaryRVMPrep != nil {
                let res = try rvmA.computeAlphaFromPreparedGPUInput(device: device)
                rawAlphaATex = res.texture
                mattingMs = res.elapsedMs
                modelAName = rvmA.name
            } else if let primary = primaryBackend, primary.isAvailable {
                let res = try primary.computeAlpha(sourcePixelBuffer: pixelBuffer, commandQueue: commandQueue, device: device)
                rawAlphaATex = res.texture
                mattingMs = res.elapsedMs
                modelAName = primary.name
            } else if config.primaryMattingEngine != .off {
                modelAName = "\(config.primaryMattingEngine.shortName) (missing)"
            }

            if needDual {
                if let hybridB = secondaryHybridBackend {
                    secondaryDispatchedVision = true
                    let res = try hybridB.computeFusedInputs(
                        sourcePixelBuffer: pixelBuffer,
                        commandQueue: commandQueue,
                        device: device,
                        plan: secondaryHybridPlan
                    )
                    hybridInputsB = (res.rvmTex, res.visionTex, res.fuseParams)
                    secondaryMattingMs = res.elapsedMs
                    modelBName = hybridB.name
                } else if let rvmB = secondaryRVMBackend, secondaryRVMPrep != nil {
                    let res = try rvmB.computeAlphaFromPreparedGPUInput(device: device)
                    rawAlphaBTex = res.texture
                    secondaryMattingMs = res.elapsedMs
                    modelBName = rvmB.name
                } else if let secondary = secondaryBackend, secondary.isAvailable {
                    let res = try secondary.computeAlpha(sourcePixelBuffer: pixelBuffer, commandQueue: commandQueue, device: device)
                    rawAlphaBTex = res.texture
                    secondaryMattingMs = res.elapsedMs
                    modelBName = secondary.name
                } else if config.secondaryMattingEngine != .off && !secondaryBackendReady() {
                    modelBName = "\(config.secondaryMattingEngine.shortName) (missing)"
                }
            }

            if case .depthBokeh = config.backgroundStyle, (rawAlphaATex != nil || hybridInputsA != nil) {
                depthDispatched = true
                if depthPlan != nil {
                    let dRes = try depthBackend.estimateDepthAsync(
                        device: device,
                        plan: depthPlan,
                        fallbackSourcePB: pixelBuffer,
                        updateInterval: config.depthUpdateInterval
                    )
                    depthTex = dRes.texture
                    depthMs = dRes.elapsedMs
                } else if depthBackend.isAvailable {
                    let dRes = try depthBackend.estimateDepthAsync(
                        device: device,
                        plan: nil,
                        fallbackSourcePB: pixelBuffer,
                        updateInterval: config.depthUpdateInterval
                    )
                    depthTex = dRes.texture
                    depthMs = dRes.elapsedMs
                    if depthTex == nil {
                        let syncRes = try depthBackend.estimateDepth(
                            sourcePixelBuffer: pixelBuffer,
                            device: device,
                            updateInterval: config.depthUpdateInterval
                        )
                        depthTex = syncRes.texture
                        depthMs = syncRes.elapsedMs
                    }
                }
            }
        } catch {
            if !primaryDispatchedVision && primaryHybridPlan?.visionStagingPB != nil && primaryHybridPlan?.visionIsInitialSync == false {
                primaryHybridBackend?.cancelPrePassVision()
            }
            if !secondaryDispatchedVision && secondaryHybridPlan?.visionStagingPB != nil && secondaryHybridPlan?.visionIsInitialSync == false {
                secondaryHybridBackend?.cancelPrePassVision()
            }
            if !depthDispatched && depthPlan?.runSync == false {
                depthBackend.cancelPrePassDepth()
            }
            throw error
        }
        if !depthDispatched && depthPlan?.runSync == false {
            depthBackend.cancelPrePassDepth()
        }

        if config.skinRetouchEnabled && config.skinRetouchStrength > 0.001 {
            faceMaskTex = faceMaskGenerator.generateMask(
                sourcePixelBuffer: pixelBuffer,
                device: device,
                updateInterval: config.faceMaskUpdateInterval
            )
        }

        // Load LUT & custom backdrop if configured
        let loadedLUT = try resolveLUT(choice: config.lutChoice)
        let customBackdrop = try resolveCustomBackdrop(style: config.backgroundStyle)

        // Prepare main Metal command buffer
        guard let cmd = commandQueue.makeCommandBuffer() else {
            throw VideoEngineError.metalCommandQueueUnavailable
        }

        // Retain any CVMetalTexture wrappers until command buffer commits & completes
        var retainedCVTextures: [CVMetalTexture] = []

        // Stage 1 & 2: Color conversion (+ Lanczos-3 if 4K -> 1080p) if pre-pass did not already run
        if !needsPrePass {
            if workW != srcW || workH != srcH {
                try encodeColorConversion(pixelBuffer: pixelBuffer, dst: curRawFullTex!, commandBuffer: cmd, retained: &retainedCVTextures)
                var sp = ScaleParams(srcWidth: UInt32(srcW), srcHeight: UInt32(srcH), dstWidth: UInt32(workW), dstHeight: UInt32(workH))
                encode2D(commandBuffer: cmd, pipeline: pLanczosDownsample, textures: [curRawFullTex!, curWorkRawTex], bytes: &sp, byteLength: MemoryLayout<ScaleParams>.stride, width: workW, height: workH)
            } else {
                try encodeColorConversion(pixelBuffer: pixelBuffer, dst: curWorkRawTex, commandBuffer: cmd, retained: &retainedCVTextures)
            }
        }

        // Stage 3: IQ Pre-chain (bypass disabled passes cleanly!)
        var iqTex: MTLTexture = curWorkRawTex
        let runDenoise = config.lowLightDenoiseEnabled && config.denoiseStrength > 0.001
        if runDenoise {
            var dp = DenoiseParams(
                strength: config.denoiseStrength,
                spatialSigma: 1.5,
                rangeSigma: 0.08,
                motionThreshold: 0.08,
                reset: hasHistory ? 0 : 1
            )
            encode2D(
                commandBuffer: cmd,
                pipeline: pLowLightDenoise,
                textures: [iqTex, prevDenoisedTex!, denoisedTex!],
                bytes: &dp,
                byteLength: MemoryLayout<DenoiseParams>.stride,
                width: workW,
                height: workH
            )
            iqTex = denoisedTex!
        }

        let runSkin = config.skinRetouchEnabled && config.skinRetouchStrength > 0.001 && faceMaskTex != nil
        if runSkin, let fMask = faceMaskTex {
            var skp = SkinSmoothParams(
                strength: config.skinRetouchStrength,
                spatialSigma: 2.2,
                rangeSigma: 0.06,
                hasFaceMask: 1
            )
            encode2D(
                commandBuffer: cmd,
                pipeline: pSkinSmooth,
                textures: [iqTex, fMask, skinTex!],
                bytes: &skp,
                byteLength: MemoryLayout<SkinSmoothParams>.stride,
                width: workW,
                height: workH
            )
            iqTex = skinTex!
        }

        if config.sharpenAmount > 0.001 {
            var shp = SharpenParams(
                amount: config.sharpenAmount,
                clampLimit: 0.14
            )
            encode2D(
                commandBuffer: cmd,
                pipeline: pSharpen,
                textures: [iqTex, sharpTex!],
                bytes: &shp,
                byteLength: MemoryLayout<SharpenParams>.stride,
                width: workW,
                height: workH
            )
            iqTex = sharpTex!
        }

        // Stage 4a: Fused Hybrid mask fusion inside main command buffer (zero extra sync!)
        if let hA = hybridInputsA {
            let fw = hA.rvmTex.width
            let fh = hA.rvmTex.height
            let fusedA = try ensureTex(hybridFusedATex, width: fw, height: fh, format: .r16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
            hybridFusedATex = fusedA
            var params = hA.fuseParams
            encode2D(
                commandBuffer: cmd,
                pipeline: pHybridMaskFusion,
                textures: [hA.rvmTex, hA.visionTex, fusedA],
                bytes: &params,
                byteLength: MemoryLayout<HybridFuseParams>.stride,
                width: fw,
                height: fh
            )
            rawAlphaATex = fusedA
        }

        if needDual, let hB = hybridInputsB {
            let fw = hB.rvmTex.width
            let fh = hB.rvmTex.height
            let fusedB = try ensureTex(hybridFusedBTex, width: fw, height: fh, format: .r16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
            hybridFusedBTex = fusedB
            var params = hB.fuseParams
            encode2D(
                commandBuffer: cmd,
                pipeline: pHybridMaskFusion,
                textures: [hB.rvmTex, hB.visionTex, fusedB],
                bytes: &params,
                byteLength: MemoryLayout<HybridFuseParams>.stride,
                width: fw,
                height: fh
            )
            rawAlphaBTex = fusedB
        }

        // Stage 4b: Alpha refinement (Fast Guided Filter + optional Motion-Adaptive Temporal EMA)
        let guidedStart = CFAbsoluteTimeGetCurrent()
        var finalAlphaA: MTLTexture?
        if let rawA = rawAlphaATex {
            finalAlphaA = encodeAlphaRefinement(
                commandBuffer: cmd,
                rawAlpha: rawA,
                guidanceRGB: curWorkRawTex,
                upsampled: alphaUpsampledA!,
                guided: alphaGuidedA!,
                emaOut: alphaEMAA!,
                prevAlpha: prevAlphaA!,
                prevRGB: prevLumaRefTex!,
                config: config
            )
        }

        var finalAlphaB: MTLTexture?
        if needDual, let rawB = rawAlphaBTex {
            finalAlphaB = encodeAlphaRefinement(
                commandBuffer: cmd,
                rawAlpha: rawB,
                guidanceRGB: curWorkRawTex,
                upsampled: alphaUpsampledB!,
                guided: alphaGuidedB!,
                emaOut: alphaEMAB!,
                prevAlpha: prevAlphaB!,
                prevRGB: prevLumaRefTex!,
                config: config
            )
        }
        let guidedMs = (CFAbsoluteTimeGetCurrent() - guidedStart) * 1000.0

        // Stage 5: Spill decontamination, half-res bokeh/blur or custom backdrop & composite
        let compStart = CFAbsoluteTimeGetCurrent()
        let hasBackdropEffect: Bool
        switch config.backgroundStyle {
        case .none:
            hasBackdropEffect = false
        case .gaussianBlur, .depthBokeh:
            hasBackdropEffect = true
        case .customImage, .customVideo:
            hasBackdropEffect = (customBackdrop != nil)
        }

        let compAOut: MTLTexture
        if let alphaA = finalAlphaA, hasBackdropEffect {
            encodeSpillAndComposite(
                commandBuffer: cmd,
                fgSource: iqTex,
                alpha: alphaA,
                decontamOut: decontamATex!,
                backdropOut: backdropWorkTex!,
                compOut: compATex!,
                customBackdrop: customBackdrop,
                depthTex: depthTex,
                config: config,
                width: workW,
                height: workH
            )
            compAOut = compATex!
        } else {
            compAOut = iqTex
        }

        let compBOut: MTLTexture
        if needDual {
            if let alphaB = finalAlphaB, hasBackdropEffect {
                encodeSpillAndComposite(
                    commandBuffer: cmd,
                    fgSource: iqTex,
                    alpha: alphaB,
                    decontamOut: decontamBTex!,
                    backdropOut: backdropWorkTex!,
                    compOut: compBTex!,
                    customBackdrop: customBackdrop,
                    depthTex: depthTex,
                    config: config,
                    width: workW,
                    height: workH
                )
                compBOut = compBTex!
            } else {
                compBOut = iqTex
            }
        } else {
            compBOut = compAOut
        }

        // Stage 6: 3D .cube LUT grading (bypass when no LUT active!)
        let gradedOut: MTLTexture
        if let lut = loadedLUT {
            var lp = LUTParams(
                domainMin: lut.domainMin,
                domainMax: lut.domainMax,
                size: Float(lut.size),
                intensity: 1.0
            )
            encode2D(
                commandBuffer: cmd,
                pipeline: pApplyLUT,
                textures: [compAOut, lut.texture, lutOutTex!],
                bytes: &lp,
                byteLength: MemoryLayout<LUTParams>.stride,
                width: workW,
                height: workH
            )
            gradedOut = lutOutTex!
        } else {
            gradedOut = compAOut
        }

        // Stage 6b: Creative Streaming FX (Neon Fringe Trail, Silhouette Echo, RGB Motion Split)
        let runCreativeFX = (config.creativeFXMode != .off && finalAlphaA != nil)
        let fxOut: MTLTexture
        if runCreativeFX, let alphaA = finalAlphaA {
            fxTrailCurTex = try ensureTex(fxTrailCurTex, width: workW, height: workH, format: .r16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
            fxTrailPrevTex = try ensureTex(fxTrailPrevTex, width: workW, height: workH, format: .r16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
            fxAlphaLag1Tex = try ensureTex(fxAlphaLag1Tex, width: workW, height: workH, format: .r16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
            fxAlphaLag2Tex = try ensureTex(fxAlphaLag2Tex, width: workW, height: workH, format: .r16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
            fxOutTex = try ensureTex(fxOutTex, width: workW, height: workH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite])

            var tp = TrailUpdateParams(
                decay: config.creativeFXTrailDecay,
                reset: hasFXTrailHistory ? 0 : 1
            )
            encode2D(
                commandBuffer: cmd,
                pipeline: pUpdateAlphaTrail,
                textures: [alphaA, fxTrailPrevTex!, fxTrailCurTex!],
                bytes: &tp,
                byteLength: MemoryLayout<TrailUpdateParams>.stride,
                width: workW,
                height: workH
            )

            var fxParams = CreativeFXParams(
                mode: config.creativeFXMode.shaderModeIndex,
                palette: config.creativeFXPalette.shaderIndex,
                backdropMode: config.creativeFXBackdropMode.shaderIndex,
                outlineWidthPx: config.creativeFXOutlineWidth,
                glowStrength: config.creativeFXGlowStrength,
                audioPulse: config.audioReactiveEnabled ? max(0.0, min(1.0, audioPulse)) : 0.0
            )
            let lag1 = hasFXTrailHistory ? fxAlphaLag1Tex! : alphaA
            let lag2 = hasFXTrailHistory ? fxAlphaLag2Tex! : alphaA
            encode2D(
                commandBuffer: cmd,
                pipeline: pCreativeFXComposite,
                textures: [gradedOut, iqTex, alphaA, fxTrailCurTex!, lag1, lag2, fxOutTex!],
                bytes: &fxParams,
                byteLength: MemoryLayout<CreativeFXParams>.stride,
                width: workW,
                height: workH
            )
            fxOut = fxOutTex!
        } else {
            fxOut = gradedOut
            if config.creativeFXMode == .off {
                hasFXTrailHistory = false
            }
        }

        // Stage 6c: Behind-Subject Depth-Occluded Overlay (3D Title Behind Head or StreamElements/Twitch Web URL)
        let overlayStageOut: MTLTexture
        let allowBehindOverlay = (config.behindOverlayMode != .off)
            && !(runCreativeFX && config.creativeFXBackdropMode == .transparentAlpha)
        if allowBehindOverlay,
           let alphaA = finalAlphaA,
           let overlayTex = behindOverlayRenderer.currentTexture(device: device, width: workW, height: workH, config: config) {
            behindOverlayOutTex = try ensureTex(behindOverlayOutTex, width: workW, height: workH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite])
            var ovParams = BehindOverlayParams(opacity: config.behindOverlayOpacity)
            encode2D(
                commandBuffer: cmd,
                pipeline: pBehindSubjectOverlay,
                textures: [fxOut, fxOut, overlayTex, alphaA, behindOverlayOutTex!],
                bytes: &ovParams,
                byteLength: MemoryLayout<BehindOverlayParams>.stride,
                width: workW,
                height: workH
            )
            overlayStageOut = behindOverlayOutTex!
        } else {
            overlayStageOut = fxOut
        }

        // Stage 7: Preview / A/B Comparison compositor (bypass in .processed mode!)
        let abOut: MTLTexture
        if config.comparisonMode != .processed {
            var abp = ABComparisonParams(
                mode: config.comparisonMode.shaderModeIndex,
                splitX: config.splitPosition,
                dividerWidthPx: 2.0
            )
            encode2D(
                commandBuffer: cmd,
                pipeline: pABComparison,
                textures: [
                    curWorkRawTex,
                    overlayStageOut,
                    needDual ? compBOut : overlayStageOut,
                    finalAlphaA ?? dummySingleTex,
                    finalABTex!,
                ],
                bytes: &abp,
                byteLength: MemoryLayout<ABComparisonParams>.stride,
                width: workW,
                height: workH
            )
            abOut = finalABTex!
        } else {
            abOut = overlayStageOut
        }

        // Stage 8: Optional MetalFX 1080p -> 4K upscale
        var finalRenderTex: MTLTexture = abOut
        if outW != workW || outH != workH {
            scaledOutTex = try ensureTex(scaledOutTex, width: outW, height: outH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite, .renderTarget])
            #if canImport(MetalFX)
            if config.captureProfile.usesMetalFXUpscale && MTLFXSpatialScalerDescriptor.supportsDevice(device) {
                let scaler = ensureSpatialScaler(inW: workW, inH: workH, outW: outW, outH: outH)
                if let scaler = scaler {
                    scaler.colorTexture = abOut
                    scaler.outputTexture = scaledOutTex!
                    scaler.encode(commandBuffer: cmd)
                    finalRenderTex = scaledOutTex!
                } else {
                    encode2D(commandBuffer: cmd, pipeline: pBilinearResize, textures: [abOut, scaledOutTex!], bytes: nil, byteLength: 0, width: outW, height: outH)
                    finalRenderTex = scaledOutTex!
                }
            } else {
                encode2D(commandBuffer: cmd, pipeline: pBilinearResize, textures: [abOut, scaledOutTex!], bytes: nil, byteLength: 0, width: outW, height: outH)
                finalRenderTex = scaledOutTex!
            }
            #else
            encode2D(commandBuffer: cmd, pipeline: pBilinearResize, textures: [abOut, scaledOutTex!], bytes: nil, byteLength: 0, width: outW, height: outH)
            finalRenderTex = scaledOutTex!
            #endif
        }

        // Update history textures only when consumed
        let needEMAState = config.temporalEMAEnabled && (finalAlphaA != nil || finalAlphaB != nil)
        if runDenoise || needEMAState || runCreativeFX {
            if let blit = cmd.makeBlitCommandEncoder() {
                if runDenoise {
                    blit.copy(from: denoisedTex!, to: prevDenoisedTex!)
                }
                if needEMAState {
                    blit.copy(from: curWorkRawTex, to: prevLumaRefTex!)
                    if let a = finalAlphaA {
                        blit.copy(from: a, to: prevAlphaA!)
                    }
                    if let b = finalAlphaB {
                        blit.copy(from: b, to: prevAlphaB!)
                    }
                }
                if runCreativeFX, let a = finalAlphaA,
                   let trailCur = fxTrailCurTex, let trailPrev = fxTrailPrevTex,
                   let lag1 = fxAlphaLag1Tex, let lag2 = fxAlphaLag2Tex {
                    blit.copy(from: trailCur, to: trailPrev)
                    if hasFXTrailHistory {
                        blit.copy(from: lag1, to: lag2)
                    } else {
                        blit.copy(from: a, to: lag2)
                    }
                    blit.copy(from: a, to: lag1)
                }
                blit.endEncoding()
            }
        }
        if runCreativeFX {
            hasFXTrailHistory = true
        }

        // Zero-copy Metal texture output (Syphon transparent alpha for OBS / Twitch / Kick)
        if let mSink = metalSink, mSink.isActive {
            let sTex = try ensureTex(
                syphonOutTex,
                width: outW,
                height: outH,
                format: .bgra8Unorm,
                usage: [.shaderRead, .shaderWrite],
                storageMode: .private
            )
            syphonOutTex = sTex
            // If Creative FX is in transparentAlpha mode, finalRenderTex.a already contains subject + neon trails.
            // Otherwise if Syphon wants transparent cutout and we have a matte, attach finalAlphaA directly.
            let fxHasOwnAlpha = runCreativeFX && (config.creativeFXBackdropMode == .transparentAlpha) && (config.comparisonMode == .processed)
            let isUpscaled = (outW != workW || outH != workH)
            let alphaMode: UInt32
            let alphaSourceTex: MTLTexture
            if fxHasOwnAlpha {
                // MetalFX spatial upscaling ignores alpha, so sample fxOut.a bilinearly when upscaled.
                alphaMode = isUpscaled ? 2 : 0
                alphaSourceTex = fxOut
            } else if mSink.wantsTransparentAlpha && finalAlphaA != nil && config.comparisonMode == .processed {
                alphaMode = 1
                alphaSourceTex = finalAlphaA!
            } else {
                alphaMode = 0
                alphaSourceTex = dummySingleTex
            }
            let syphonFinalSrc: MTLTexture = (alphaMode == 1 && !isUpscaled) ? iqTex : finalRenderTex
            var tParams = TransparentOutputParams(
                preserveAlphaFromMask: alphaMode,
                premultiply: 0
            )
            encode2D(
                commandBuffer: cmd,
                pipeline: pRGBAToBGRAPreserveAlpha,
                textures: [syphonFinalSrc, alphaSourceTex, sTex],
                bytes: &tParams,
                byteLength: MemoryLayout<TransparentOutputParams>.stride,
                width: outW,
                height: outH
            )
            mSink.publishTexture(sTex, on: cmd)
        }

        // Export to IOSurface-backed BGRA CVPixelBuffer for sink / recorder
        let outPB = try dequeueOutputPixelBuffer(width: outW, height: outH)
        if let outPB = outPB, let cache = textureCache {
            var cvTex: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault,
                cache,
                outPB,
                nil,
                .bgra8Unorm,
                outW,
                outH,
                0,
                &cvTex
            )
            if status == kCVReturnSuccess, let cvTex = cvTex, let dstMetalTex = CVMetalTextureGetTexture(cvTex) {
                retainedCVTextures.append(cvTex)
                encode2D(
                    commandBuffer: cmd,
                    pipeline: pRGBAToBGRAOutput,
                    textures: [finalRenderTex, dstMetalTex],
                    bytes: nil,
                    byteLength: 0,
                    width: outW,
                    height: outH
                )
            }
        }

        if let onComplete = pipelinedCompletion {
            let pipeOutTex = try ensureTex(
                pipelinedOutTexRing[slot],
                width: outW,
                height: outH,
                format: .rgba16Float,
                usage: [.shaderRead, .shaderWrite]
            )
            pipelinedOutTexRing[slot] = pipeOutTex
            if let blit = cmd.makeBlitCommandEncoder() {
                blit.copy(from: finalRenderTex, to: pipeOutTex)
                blit.endEncoding()
            }

            let capturedCV = retainedCVTextures
            let capturedOutPB = outPB
            let capturedMattingMs = mattingMs
            let capturedSecondaryMattingMs = secondaryMattingMs
            let capturedGuidedMs = guidedMs
            let capturedDepthMs = depthMs
            let capturedModelA = modelAName
            let capturedModelB = modelBName
            let capturedAlphaA = finalAlphaA
            let capturedAlphaB = finalAlphaB
            let capturedSink = sink

            cmd.addCompletedHandler { [weak self] cb in
                _ = capturedCV.count // retain CVMetalTexture wrappers through GPU completion
                guard let self else { return }

                if let err = cb.error {
                    onComplete(.failure(err))
                    self.slotSemaphores[slot].signal()
                    return
                }

                let now = CFAbsoluteTimeGetCurrent()
                let compositeMs = (now - compStart) * 1000.0
                let totalMs = (now - totalStart) * 1000.0
                self.telemetryLock.lock()
                if self.lastFrameTimestamp > 0 {
                    let instFPS = 1.0 / max(1e-4, now - self.lastFrameTimestamp)
                    self.smoothedFPS = self.smoothedFPS == 0 ? instFPS : (self.smoothedFPS * 0.8 + instFPS * 0.2)
                } else if totalMs > 0 {
                    self.smoothedFPS = min(120.0, 1000.0 / totalMs)
                }
                let fpsSnapshot = self.smoothedFPS
                self.lastFrameTimestamp = now
                self.telemetryLock.unlock()

                if let outPB = capturedOutPB, let sink = capturedSink {
                    sink.submitFrame(outPB, presentationTime: presentationTime)
                }

                let telemetry = FrameTelemetry(
                    fps: fpsSnapshot,
                    totalMs: totalMs,
                    mattingMs: capturedMattingMs,
                    secondaryMattingMs: capturedSecondaryMattingMs,
                    guidedMs: capturedGuidedMs,
                    depthMs: capturedDepthMs,
                    compositeMs: compositeMs,
                    width: outW,
                    height: outH,
                    wireCodec: wireCodec,
                    modelAName: capturedModelA,
                    modelBName: capturedModelB
                )
                let output = ProcessedFrameOutput(
                    texture: pipeOutTex,
                    pixelBuffer: capturedOutPB,
                    alphaTextureA: capturedAlphaA,
                    alphaTextureB: capturedAlphaB,
                    rawTexture: curWorkRawTex,
                    telemetry: telemetry
                )
                onComplete(.success(output))
                self.slotSemaphores[slot].signal()
            }

            hasHistory = true
            cmd.commit()
            return nil
        }

        cmd.commit()
        cmd.waitUntilCompleted()
        _ = retainedCVTextures.count // keep alive through GPU completion
        hasHistory = true

        let now = CFAbsoluteTimeGetCurrent()
        let compositeMs = (now - compStart) * 1000.0
        let totalMs = (now - totalStart) * 1000.0
        telemetryLock.lock()
        if lastFrameTimestamp > 0 {
            let instFPS = 1.0 / max(1e-4, now - lastFrameTimestamp)
            smoothedFPS = smoothedFPS == 0 ? instFPS : (smoothedFPS * 0.8 + instFPS * 0.2)
        } else if totalMs > 0 {
            smoothedFPS = min(120.0, 1000.0 / totalMs)
        }
        let fpsSnapshot = smoothedFPS
        lastFrameTimestamp = now
        telemetryLock.unlock()

        if let outPB = outPB, let sink = sink {
            sink.submitFrame(outPB, presentationTime: presentationTime)
        }

        let telemetry = FrameTelemetry(
            fps: fpsSnapshot,
            totalMs: totalMs,
            mattingMs: mattingMs,
            secondaryMattingMs: secondaryMattingMs,
            guidedMs: guidedMs,
            depthMs: depthMs,
            compositeMs: compositeMs,
            width: outW,
            height: outH,
            wireCodec: wireCodec,
            modelAName: modelAName,
            modelBName: modelBName
        )

        return ProcessedFrameOutput(
            texture: finalRenderTex,
            pixelBuffer: outPB,
            alphaTextureA: finalAlphaA,
            alphaTextureB: finalAlphaB,
            rawTexture: curWorkRawTex,
            telemetry: telemetry
        )
    }

    // MARK: - Stage Helpers (also reusable directly by unit tests)

    /// Convert a `CVPixelBuffer` (`420v`, `2vuy`, `BGRA`) into an `.rgba16Float` Metal texture synchronously.
    public func convertToRGBATexture(_ pixelBuffer: CVPixelBuffer) throws -> MTLTexture {
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        let dst = try makeSharedTexture(width: w, height: h, format: .rgba16Float, usage: [.shaderRead, .shaderWrite])
        guard let cmd = commandQueue.makeCommandBuffer() else {
            throw VideoEngineError.metalCommandQueueUnavailable
        }
        var retained: [CVMetalTexture] = []
        try encodeColorConversion(pixelBuffer: pixelBuffer, dst: dst, commandBuffer: cmd, retained: &retained)
        cmd.commit()
        cmd.waitUntilCompleted()
        _ = retained.count
        return dst
    }

    /// Run `MPSImageGuidedFilter` + optional motion-adaptive Temporal EMA + spill decontamination.
    public func refineEdgeAndDecontaminate(
        rgb: MTLTexture,
        rawAlpha: MTLTexture,
        previousAlpha: MTLTexture? = nil,
        previousRGB: MTLTexture? = nil,
        guidedKernelDiameter: Int = 9,
        guidedEpsilon: Float = 0.002,
        enableEMA: Bool = false,
        spillStrength: Float = 0.75
    ) throws -> (alpha: MTLTexture, fg: MTLTexture) {
        let w = rgb.width
        let h = rgb.height
        let up = try makeSharedTexture(width: w, height: h, format: .r16Float, usage: [.shaderRead, .shaderWrite])
        let guided = try makeSharedTexture(width: w, height: h, format: .r16Float, usage: [.shaderRead, .shaderWrite])
        let ema = try makeSharedTexture(width: w, height: h, format: .r16Float, usage: [.shaderRead, .shaderWrite])
        let coeffs = try makeSharedTexture(width: w, height: h, format: .rgba16Float, usage: [.shaderRead, .shaderWrite])
        let fgOut = try makeSharedTexture(width: w, height: h, format: .rgba16Float, usage: [.shaderRead, .shaderWrite])

        guard let cmd = commandQueue.makeCommandBuffer() else {
            throw VideoEngineError.metalCommandQueueUnavailable
        }

        encode2D(commandBuffer: cmd, pipeline: pBilinearResize, textures: [rawAlpha, up], bytes: nil, byteLength: 0, width: w, height: h)

        let filter = makeGuidedFilter(diameter: guidedKernelDiameter, epsilon: guidedEpsilon)
        filter.encodeRegression(to: cmd, sourceTexture: up, guidanceTexture: rgb, weightsTexture: nil, destinationCoefficientsTexture: coeffs)
        filter.encodeReconstruction(to: cmd, guidanceTexture: rgb, coefficientsTexture: coeffs, destinationTexture: guided)

        var tp = TemporalEMAParams(
            staticWeight: 0.25,
            motionWeight: 0.92,
            lowMotionThreshold: 0.015,
            highMotionThreshold: 0.12,
            reset: (enableEMA && previousAlpha != nil && previousRGB != nil) ? 0 : 1
        )
        encode2D(
            commandBuffer: cmd,
            pipeline: pTemporalEMA,
            textures: [guided, previousAlpha ?? guided, rgb, previousRGB ?? rgb, ema],
            bytes: &tp,
            byteLength: MemoryLayout<TemporalEMAParams>.stride,
            width: w,
            height: h
        )

        var sp = SpillParams(strength: spillStrength, radius: 5, lowThreshold: 0.05, highThreshold: 0.95)
        encode2D(
            commandBuffer: cmd,
            pipeline: pSpillDecontam,
            textures: [rgb, ema, fgOut],
            bytes: &sp,
            byteLength: MemoryLayout<SpillParams>.stride,
            width: w,
            height: h
        )

        cmd.commit()
        cmd.waitUntilCompleted()
        return (ema, fgOut)
    }

    /// Run normalized separable foreground-masked Gaussian blur directly.
    public func runForegroundMaskedBlur(
        source: MTLTexture,
        alpha: MTLTexture,
        radius: Int = 14,
        sigma: Float = 6.0
    ) throws -> MTLTexture {
        let w = source.width
        let h = source.height
        let tempH = try makeSharedTexture(width: w, height: h, format: .rgba32Float, usage: [.shaderRead, .shaderWrite])
        let out = try makeSharedTexture(width: w, height: h, format: .rgba16Float, usage: [.shaderRead, .shaderWrite])
        guard let cmd = commandQueue.makeCommandBuffer() else {
            throw VideoEngineError.metalCommandQueueUnavailable
        }
        var bp = BlurParams(radius: Int32(radius), sigma: sigma)
        encode2D(commandBuffer: cmd, pipeline: pMaskedBlurH, textures: [source, alpha, tempH], bytes: &bp, byteLength: MemoryLayout<BlurParams>.stride, width: w, height: h)
        encode2D(commandBuffer: cmd, pipeline: pMaskedBlurV, textures: [tempH, out], bytes: &bp, byteLength: MemoryLayout<BlurParams>.stride, width: w, height: h)
        cmd.commit()
        cmd.waitUntilCompleted()
        return out
    }

    /// Run Hybrid RVM x Vision mask fusion directly (reusable by unit tests).
    public func runHybridMaskFusion(
        rvmAlpha: MTLTexture,
        visionAlpha: MTLTexture,
        dilateRadiusPx: Int32 = 16,
        gateLow: Float = 0.10,
        gateHigh: Float = 0.45,
        interiorRescue: Float = 0.95,
        interiorLow: Float = 0.82,
        interiorHigh: Float = 0.96
    ) throws -> MTLTexture {
        let w = rvmAlpha.width
        let h = rvmAlpha.height
        let out = try makeSharedTexture(width: w, height: h, format: .r16Float, usage: [.shaderRead, .shaderWrite])
        guard let cmd = commandQueue.makeCommandBuffer() else {
            throw VideoEngineError.metalCommandQueueUnavailable
        }
        var params = HybridFuseParams(
            dilateRadiusPx: dilateRadiusPx,
            gateLow: gateLow,
            gateHigh: gateHigh,
            interiorRescue: interiorRescue,
            interiorLow: interiorLow,
            interiorHigh: interiorHigh
        )
        encode2D(
            commandBuffer: cmd,
            pipeline: pHybridMaskFusion,
            textures: [rvmAlpha, visionAlpha, out],
            bytes: &params,
            byteLength: MemoryLayout<HybridFuseParams>.stride,
            width: w,
            height: h
        )
        cmd.commit()
        cmd.waitUntilCompleted()
        return out
    }

    /// Pack an RGBA texture into contiguous planar NCHW Float32 `[0, 1]` via GPU compute (reusable by unit tests).
    func runRGBAToNCHWFloat32(source: MTLTexture, width: Int, height: Int) throws -> [Float] {
        let count = 3 * width * height
        guard let buf = device.makeBuffer(length: count * MemoryLayout<Float>.stride, options: .storageModeShared) else {
            throw VideoEngineError.textureCreationFailed("NCHW buffer \(width)x\(height)")
        }
        guard let cmd = commandQueue.makeCommandBuffer() else {
            throw VideoEngineError.metalCommandQueueUnavailable
        }
        encodeTensorPack(commandBuffer: cmd, src: source, buffer: buf, width: width, height: height, dataType: .float32)
        cmd.commit()
        cmd.waitUntilCompleted()
        let ptr = buf.contents().assumingMemoryBound(to: Float.self)
        return Array(UnsafeBufferPointer(start: ptr, count: count))
    }

    /// Pack an RGBA texture into contiguous planar NCHW Float16 `[0, 1]` via GPU compute (reusable by unit tests).
    func runRGBAToNCHWFloat16(source: MTLTexture, width: Int, height: Int) throws -> [UInt16] {
        let count = 3 * width * height
        guard let buf = device.makeBuffer(length: count * MemoryLayout<UInt16>.stride, options: .storageModeShared) else {
            throw VideoEngineError.textureCreationFailed("NCHW F16 buffer \(width)x\(height)")
        }
        guard let cmd = commandQueue.makeCommandBuffer() else {
            throw VideoEngineError.metalCommandQueueUnavailable
        }
        encodeTensorPack(commandBuffer: cmd, src: source, buffer: buf, width: width, height: height, dataType: .float16)
        cmd.commit()
        cmd.waitUntilCompleted()
        let ptr = buf.contents().assumingMemoryBound(to: UInt16.self)
        return Array(UnsafeBufferPointer(start: ptr, count: count))
    }

    // MARK: - Private Pipeline Encoding

    private func encodeTensorPack(
        commandBuffer: MTLCommandBuffer,
        src: MTLTexture,
        buffer: MTLBuffer,
        width: Int,
        height: Int,
        dataType: MLMultiArrayDataType
    ) {
        guard let enc = commandBuffer.makeComputeCommandEncoder() else { return }
        let pso = (dataType == .float16) ? pRGBAToNCHWFloat16 : pRGBAToNCHWFloat32
        var params = TensorPackParams(width: UInt32(width), height: UInt32(height))
        enc.setComputePipelineState(pso)
        enc.setTexture(src, index: 0)
        enc.setBuffer(buffer, offset: 0, index: 0)
        enc.setBytes(&params, length: MemoryLayout<TensorPackParams>.stride, index: 1)
        let tw = min(16, max(1, pso.threadExecutionWidth))
        let th = min(16, max(1, pso.maxTotalThreadsPerThreadgroup / tw))
        enc.dispatchThreads(
            MTLSize(width: width, height: height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1)
        )
        enc.endEncoding()
    }

    private func encodeVisionStagingDownscale(
        commandBuffer: MTLCommandBuffer,
        src: MTLTexture,
        dstPB: CVPixelBuffer,
        retained: inout [CVMetalTexture]
    ) {
        guard let cache = textureCache else { return }
        let dw = CVPixelBufferGetWidth(dstPB)
        let dh = CVPixelBufferGetHeight(dstPB)
        var cvTex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            dstPB,
            nil,
            .bgra8Unorm,
            dw,
            dh,
            0,
            &cvTex
        )
        guard status == kCVReturnSuccess, let ref = cvTex, let dstTex = CVMetalTextureGetTexture(ref) else {
            return
        }
        retained.append(ref)
        encode2D(
            commandBuffer: commandBuffer,
            pipeline: pRGBAToBGRADownscale,
            textures: [src, dstTex],
            bytes: nil,
            byteLength: 0,
            width: dw,
            height: dh
        )
    }

    private func encodeAlphaRefinement(
        commandBuffer: MTLCommandBuffer,
        rawAlpha: MTLTexture,
        guidanceRGB: MTLTexture,
        upsampled: MTLTexture,
        guided: MTLTexture,
        emaOut: MTLTexture,
        prevAlpha: MTLTexture,
        prevRGB: MTLTexture,
        config: VideoPipelineConfig
    ) -> MTLTexture {
        let w = guidanceRGB.width
        let h = guidanceRGB.height

        let postGuided: MTLTexture
        if config.guidedFilterEnabled, let coeffs = guidedCoeffsTex {
            if w >= 1280 && h >= 720,
               let rgbHalf = guidedRGBHalfTex,
               let srcHalfTex = guidedSrcHalfTex,
               let coeffsHalf = guidedCoeffsHalfTex {
                let gw = rgbHalf.width
                let gh = rgbHalf.height
                encode2D(commandBuffer: commandBuffer, pipeline: pBilinearResize, textures: [guidanceRGB, rgbHalf], bytes: nil, byteLength: 0, width: gw, height: gh)
                let srcHalf: MTLTexture
                if rawAlpha.width == gw && rawAlpha.height == gh {
                    srcHalf = rawAlpha
                } else {
                    encode2D(commandBuffer: commandBuffer, pipeline: pBilinearResize, textures: [rawAlpha, srcHalfTex], bytes: nil, byteLength: 0, width: gw, height: gh)
                    srcHalf = srcHalfTex
                }
                let halfFilter = makeHalfGuidedFilter(diameter: max(3, (config.guidedKernelDiameter / 2) | 1), epsilon: config.guidedEpsilon)
                halfFilter.encodeRegression(
                    to: commandBuffer,
                    sourceTexture: srcHalf,
                    guidanceTexture: rgbHalf,
                    weightsTexture: nil,
                    destinationCoefficientsTexture: coeffsHalf
                )
                encode2D(commandBuffer: commandBuffer, pipeline: pBilinearResize, textures: [coeffsHalf, coeffs], bytes: nil, byteLength: 0, width: w, height: h)
                let fullFilter = makeGuidedFilter(diameter: config.guidedKernelDiameter, epsilon: config.guidedEpsilon)
                fullFilter.encodeReconstruction(
                    to: commandBuffer,
                    guidanceTexture: guidanceRGB,
                    coefficientsTexture: coeffs,
                    destinationTexture: guided
                )
                postGuided = guided
            } else {
                encode2D(commandBuffer: commandBuffer, pipeline: pBilinearResize, textures: [rawAlpha, upsampled], bytes: nil, byteLength: 0, width: w, height: h)
                let filter = makeGuidedFilter(diameter: config.guidedKernelDiameter, epsilon: config.guidedEpsilon)
                filter.encodeRegression(
                    to: commandBuffer,
                    sourceTexture: upsampled,
                    guidanceTexture: guidanceRGB,
                    weightsTexture: nil,
                    destinationCoefficientsTexture: coeffs
                )
                filter.encodeReconstruction(
                    to: commandBuffer,
                    guidanceTexture: guidanceRGB,
                    coefficientsTexture: coeffs,
                    destinationTexture: guided
                )
                postGuided = guided
            }
        } else if rawAlpha.width != w || rawAlpha.height != h || rawAlpha.storageMode == .private {
            encode2D(commandBuffer: commandBuffer, pipeline: pBilinearResize, textures: [rawAlpha, upsampled], bytes: nil, byteLength: 0, width: w, height: h)
            postGuided = upsampled
        } else {
            postGuided = rawAlpha
        }

        if config.temporalEMAEnabled {
            var tp = TemporalEMAParams(
                staticWeight: 0.28,
                motionWeight: 0.96,
                lowMotionThreshold: 0.012,
                highMotionThreshold: 0.08,
                reset: hasHistory ? 0 : 1
            )
            encode2D(
                commandBuffer: commandBuffer,
                pipeline: pTemporalEMA,
                textures: [postGuided, prevAlpha, guidanceRGB, prevRGB, emaOut],
                bytes: &tp,
                byteLength: MemoryLayout<TemporalEMAParams>.stride,
                width: w,
                height: h
            )
            return emaOut
        }
        return postGuided
    }

    private func encodeSpillAndComposite(
        commandBuffer: MTLCommandBuffer,
        fgSource: MTLTexture,
        alpha: MTLTexture,
        decontamOut: MTLTexture,
        backdropOut: MTLTexture,
        compOut: MTLTexture,
        customBackdrop: MTLTexture?,
        depthTex: MTLTexture?,
        config: VideoPipelineConfig,
        width: Int,
        height: Int
    ) {
        let fgForComp: MTLTexture
        if config.spillRemovalEnabled && config.spillStrength > 0.001 {
            var sp = SpillParams(
                strength: config.spillStrength,
                radius: 5,
                lowThreshold: 0.05,
                highThreshold: 0.95
            )
            encode2D(
                commandBuffer: commandBuffer,
                pipeline: pSpillDecontam,
                textures: [fgSource, alpha, decontamOut],
                bytes: &sp,
                byteLength: MemoryLayout<SpillParams>.stride,
                width: width,
                height: height
            )
            fgForComp = decontamOut
        } else {
            fgForComp = fgSource
        }

        let intensity = max(0, min(1, config.blurIntensity))
        let bgForComp: MTLTexture
        switch config.backgroundStyle {
        case .none:
            bgForComp = fgSource
        case .gaussianBlur:
            if width >= 1280 && height >= 720,
               let hbSrc = halfBlurSrcTex,
               let hbAlpha = halfBlurAlphaTex,
               let hbH = halfBlurHTex,
               let hbOut = halfBackdropTex {
                let bw = hbOut.width
                let bh = hbOut.height
                encode2D(commandBuffer: commandBuffer, pipeline: pMaskedDownsample2x, textures: [fgSource, alpha, hbSrc, hbAlpha], bytes: nil, byteLength: 0, width: bw, height: bh)
                let radius = max(1, Int32(round(intensity * 16.0)))
                let sigma = max(1.0, Float(radius) * 0.52)
                var bp = BlurParams(radius: radius, sigma: sigma)
                encode2D(commandBuffer: commandBuffer, pipeline: pMaskedBlurH, textures: [hbSrc, hbAlpha, hbH], bytes: &bp, byteLength: MemoryLayout<BlurParams>.stride, width: bw, height: bh)
                encode2D(commandBuffer: commandBuffer, pipeline: pMaskedBlurV, textures: [hbH, hbOut], bytes: &bp, byteLength: MemoryLayout<BlurParams>.stride, width: bw, height: bh)
                bgForComp = hbOut
            } else {
                let radius = max(1, Int32(round(intensity * 32.0)))
                let sigma = max(1.0, Float(radius) * 0.52)
                var bp = BlurParams(radius: radius, sigma: sigma)
                encode2D(commandBuffer: commandBuffer, pipeline: pMaskedBlurH, textures: [fgSource, alpha, blurHTex!], bytes: &bp, byteLength: MemoryLayout<BlurParams>.stride, width: width, height: height)
                encode2D(commandBuffer: commandBuffer, pipeline: pMaskedBlurV, textures: [blurHTex!, backdropOut], bytes: &bp, byteLength: MemoryLayout<BlurParams>.stride, width: width, height: height)
                bgForComp = backdropOut
            }
        case .depthBokeh:
            if width >= 1280 && height >= 720, let hbOut = halfBackdropTex {
                let bw = hbOut.width
                let bh = hbOut.height
                var kp = BokehParams(
                    maxRadius: max(2.0, intensity * 36.0) * 0.5,
                    focusDepth: 0.72,
                    focalRange: 0.14,
                    specularBoost: 0.65,
                    sampleCount: 28,
                    hasDepth: depthTex != nil ? 1.0 : 0.0
                )
                encode2D(
                    commandBuffer: commandBuffer,
                    pipeline: pDepthBokeh,
                    textures: [fgSource, alpha, depthTex ?? dummySingleTex, hbOut],
                    bytes: &kp,
                    byteLength: MemoryLayout<BokehParams>.stride,
                    width: bw,
                    height: bh
                )
                bgForComp = hbOut
            } else {
                var kp = BokehParams(
                    maxRadius: max(2.0, intensity * 36.0),
                    focusDepth: 0.72,
                    focalRange: 0.14,
                    specularBoost: 0.65,
                    sampleCount: 36,
                    hasDepth: depthTex != nil ? 1.0 : 0.0
                )
                encode2D(
                    commandBuffer: commandBuffer,
                    pipeline: pDepthBokeh,
                    textures: [fgSource, alpha, depthTex ?? dummySingleTex, backdropOut],
                    bytes: &kp,
                    byteLength: MemoryLayout<BokehParams>.stride,
                    width: width,
                    height: height
                )
                bgForComp = backdropOut
            }
        case .customImage, .customVideo:
            bgForComp = customBackdrop ?? dummyRGBATex
        }

        var cp = CompositeParams(rimLightStrength: config.rimLightStrength, hasBackdrop: 1)
        encode2D(
            commandBuffer: commandBuffer,
            pipeline: pComposite,
            textures: [fgForComp, bgForComp, alpha, compOut],
            bytes: &cp,
            byteLength: MemoryLayout<CompositeParams>.stride,
            width: width,
            height: height
        )
    }

    private func encodeColorConversion(
        pixelBuffer: CVPixelBuffer,
        dst: MTLTexture,
        commandBuffer: MTLCommandBuffer,
        retained: inout [CVMetalTexture]
    ) throws {
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)

        switch fmt {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            guard let cache = textureCache else {
                throw VideoEngineError.textureCreationFailed("CVMetalTextureCache unavailable")
            }
            var yCV: CVMetalTexture?
            var uvCV: CVMetalTexture?
            let sY = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, .r8Unorm, w, h, 0, &yCV)
            let sUV = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, .rg8Unorm, w / 2, h / 2, 1, &uvCV)
            guard sY == kCVReturnSuccess, sUV == kCVReturnSuccess,
                  let yRef = yCV, let uvRef = uvCV,
                  let yTex = CVMetalTextureGetTexture(yRef),
                  let uvTex = CVMetalTextureGetTexture(uvRef) else {
                throw VideoEngineError.textureCreationFailed("Failed to wrap 420v planes as Metal textures")
            }
            retained.append(yRef)
            retained.append(uvRef)
            encode2D(commandBuffer: commandBuffer, pipeline: pYCbCr420ToRGBA, textures: [yTex, uvTex, dst], bytes: nil, byteLength: 0, width: w, height: h)

        case kCVPixelFormatType_422YpCbCr8:
            let packedW = max(1, w / 2)
            let packedTex: MTLTexture
            if let cache = textureCache {
                var uyvyCV: CVMetalTexture?
                let s = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, .rgba8Unorm, packedW, h, 0, &uyvyCV)
                if s == kCVReturnSuccess, let ref = uyvyCV, let t = CVMetalTextureGetTexture(ref) {
                    retained.append(ref)
                    packedTex = t
                } else {
                    packedTex = try uploadPacked2vuyFallback(pixelBuffer, width: packedW, height: h)
                }
            } else {
                packedTex = try uploadPacked2vuyFallback(pixelBuffer, width: packedW, height: h)
            }
            encode2D(commandBuffer: commandBuffer, pipeline: pYCbCr422ToRGBA, textures: [packedTex, dst], bytes: nil, byteLength: 0, width: w, height: h)

        case kCVPixelFormatType_32BGRA:
            guard let cache = textureCache else {
                throw VideoEngineError.textureCreationFailed("CVMetalTextureCache unavailable")
            }
            var bgraCV: CVMetalTexture?
            let s = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, .bgra8Unorm, w, h, 0, &bgraCV)
            guard s == kCVReturnSuccess, let ref = bgraCV, let bgraTex = CVMetalTextureGetTexture(ref) else {
                throw VideoEngineError.textureCreationFailed("Failed to wrap BGRA CVPixelBuffer (\(s))")
            }
            retained.append(ref)
            encode2D(commandBuffer: commandBuffer, pipeline: pBGRAPassthrough, textures: [bgraTex, dst], bytes: nil, byteLength: 0, width: w, height: h)

        default:
            throw VideoEngineError.unsupportedPixelFormat(fmt)
        }
    }

    private func uploadPacked2vuyFallback(_ pb: CVPixelBuffer, width packedW: Int, height h: Int) throws -> MTLTexture {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else {
            throw VideoEngineError.textureCreationFailed("2vuy base address nil")
        }
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let tex = try makeSharedTexture(width: packedW, height: h, format: .rgba8Unorm, usage: [.shaderRead])
        tex.replace(region: MTLRegionMake2D(0, 0, packedW, h), mipmapLevel: 0, withBytes: base, bytesPerRow: bpr)
        return tex
    }

    private func encode2D(
        commandBuffer: MTLCommandBuffer,
        pipeline: MTLComputePipelineState,
        textures: [MTLTexture],
        bytes: UnsafeRawPointer?,
        byteLength: Int,
        width: Int,
        height: Int
    ) {
        guard let enc = commandBuffer.makeComputeCommandEncoder() else { return }
        enc.setComputePipelineState(pipeline)
        for (idx, tex) in textures.enumerated() {
            enc.setTexture(tex, index: idx)
        }
        if let bytes = bytes, byteLength > 0 {
            enc.setBytes(bytes, length: byteLength, index: 0)
        }
        let tw = min(16, max(1, pipeline.threadExecutionWidth))
        let th = min(16, max(1, pipeline.maxTotalThreadsPerThreadgroup / tw))
        let groupSize = MTLSize(width: tw, height: th, depth: 1)
        let gridSize = MTLSize(width: width, height: height, depth: 1)
        enc.dispatchThreads(gridSize, threadsPerThreadgroup: groupSize)
        enc.endEncoding()
    }

    // MARK: - Resource Caches

    private func updateBackend(
        existing: MattingBackend?,
        currentChoice: inout MattingEngineChoice,
        target: MattingEngineChoice
    ) -> MattingBackend? {
        if currentChoice == target { return existing }
        currentChoice = target
        hasHistory = false
        switch target {
        case .off:
            return nil
        case .rvm960x540:
            return CoreMLRVMBackend(variant: .rvm960x540)
        case .hybridRVMVision:
            return HybridRVMVisionBackend(fusionPipeline: pHybridMaskFusion, mode: .personBalanced)
        case .hybridRVMVisionFG:
            return HybridRVMVisionBackend(fusionPipeline: pHybridMaskFusion, mode: .foregroundInstance)
        case .hybridRVM512VisionFG:
            return HybridRVMVisionBackend(fusionPipeline: pHybridMaskFusion, mode: .foregroundInstance, rvmVariant: .rvm512x288)
        case .rvm512x288:
            return CoreMLRVMBackend(variant: .rvm512x288)
        case .visionBalanced:
            return VisionPersonMattingBackend(qualityLevel: .balanced)
        case .visionFast:
            return VisionPersonMattingBackend(qualityLevel: .fast)
        case .visionForegroundInstance:
            return VisionForegroundInstanceBackend()
        }
    }

    private func secondaryBackendReady() -> Bool {
        secondaryBackend?.isAvailable ?? false
    }

    private func makeGuidedFilter(diameter: Int, epsilon: Float) -> MPSImageGuidedFilter {
        let oddDiameter = max(3, diameter | 1)
        if let gf = guidedFilter, guidedDiameter == oddDiameter {
            gf.epsilon = epsilon
            return gf
        }
        let gf = MPSImageGuidedFilter(device: device, kernelDiameter: oddDiameter)
        gf.epsilon = epsilon
        gf.reconstructScale = 1.0
        gf.reconstructOffset = 0.0
        guidedFilter = gf
        guidedDiameter = oddDiameter
        return gf
    }

    private func makeHalfGuidedFilter(diameter: Int, epsilon: Float) -> MPSImageGuidedFilter {
        let oddDiameter = max(3, diameter | 1)
        if let gf = guidedFilterHalf, guidedHalfDiameter == oddDiameter {
            gf.epsilon = epsilon
            return gf
        }
        let gf = MPSImageGuidedFilter(device: device, kernelDiameter: oddDiameter)
        gf.epsilon = epsilon
        gf.reconstructScale = 1.0
        gf.reconstructOffset = 0.0
        guidedFilterHalf = gf
        guidedHalfDiameter = oddDiameter
        return gf
    }

    private func resolveLUT(choice: CubeLUTChoice) throws -> LoadedCubeLUT? {
        if cachedLUTChoice == choice { return cachedLUT }
        let loaded = try CubeLUTLoader.load(choice: choice, device: device)
        cachedLUTChoice = choice
        cachedLUT = loaded
        return loaded
    }

    private func makeFallback3DLUT() -> MTLTexture {
        if let lut = cachedLUT { return lut.texture }
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba16Float
        desc.width = 2; desc.height = 2; desc.depth = 2
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        let tex = device.makeTexture(descriptor: desc)!
        var id: [UInt16] = []
        let one = Float16(1.0).bitPattern
        let zero = Float16(0.0).bitPattern
        for b in 0...1 {
            for g in 0...1 {
                for r in 0...1 {
                    id.append(r == 1 ? one : zero)
                    id.append(g == 1 ? one : zero)
                    id.append(b == 1 ? one : zero)
                    id.append(one)
                }
            }
        }
        id.withUnsafeBytes { buf in
            tex.replace(region: MTLRegionMake3D(0, 0, 0, 2, 2, 2), mipmapLevel: 0, slice: 0, withBytes: buf.baseAddress!, bytesPerRow: 16, bytesPerImage: 32)
        }
        return tex
    }

    private func resolveCustomBackdrop(style: BackgroundStyle) throws -> MTLTexture? {
        switch style {
        case .customImage(let url):
            if cachedBackdropURL == url, let existing = cachedBackdropTexture {
                return existing
            }
            cachedBackdropVideoReader = nil
            let tex = try loadImageTexture(url: url)
            cachedBackdropURL = url
            cachedBackdropTexture = tex
            return tex
        case .customVideo(let url):
            if cachedBackdropURL != url || cachedBackdropVideoReader == nil {
                cachedBackdropVideoReader = try VideoFileFrameReader(url: url)
                cachedBackdropURL = url
            }
            guard let reader = cachedBackdropVideoReader else { return nil }
            var frame = reader.nextFrame()
            if frame == nil {
                try reader.reset()
                frame = reader.nextFrame()
            }
            guard let (pb, _) = frame else { return cachedBackdropTexture }
            let tex = try convertToRGBATexture(pb)
            cachedBackdropTexture = tex
            return tex
        case .none, .gaussianBlur, .depthBokeh:
            return nil
        }
    }

    private func loadImageTexture(url: URL) throws -> MTLTexture {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw VideoEngineError.textureCreationFailed("Failed to load backdrop image \(url.path)")
        }
        let w = cgImage.width
        let h = cgImage.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            throw VideoEngineError.textureCreationFailed("CGContext failed for backdrop image")
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        let tex = try makeSharedTexture(width: w, height: h, format: .rgba8Unorm, usage: [.shaderRead])
        tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: rgba, bytesPerRow: w * 4)
        return tex
    }

    #if canImport(MetalFX)
    private func ensureSpatialScaler(inW: Int, inH: Int, outW: Int, outH: Int) -> MTLFXSpatialScaler? {
        if let ex = spatialScaler, scalerDims == (inW, inH, outW, outH) {
            return ex
        }
        let desc = MTLFXSpatialScalerDescriptor()
        desc.inputWidth = inW
        desc.inputHeight = inH
        desc.outputWidth = outW
        desc.outputHeight = outH
        desc.colorTextureFormat = .rgba16Float
        desc.outputTextureFormat = .rgba16Float
        desc.colorProcessingMode = .perceptual
        guard let scaler = desc.makeSpatialScaler(device: device) else {
            return nil
        }
        spatialScaler = scaler
        scalerDims = (inW, inH, outW, outH)
        return scaler
    }
    #endif

    private func ensureTex(
        _ existing: MTLTexture?,
        width: Int,
        height: Int,
        format: MTLPixelFormat,
        usage: MTLTextureUsage,
        storageMode: MTLStorageMode = .shared
    ) throws -> MTLTexture {
        if let ex = existing, ex.width == width, ex.height == height, ex.pixelFormat == format, ex.storageMode == storageMode {
            return ex
        }
        return try makeSharedTexture(width: width, height: height, format: format, usage: usage, storageMode: storageMode)
    }

    private func makeSharedTexture(
        width: Int,
        height: Int,
        format: MTLPixelFormat,
        usage: MTLTextureUsage,
        storageMode: MTLStorageMode = .shared
    ) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        desc.usage = usage
        desc.storageMode = storageMode
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw VideoEngineError.textureCreationFailed("\(width)x\(height) fmt=\(format.rawValue)")
        }
        return tex
    }

    private func dequeueOutputPixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer? {
        if outputPool == nil || outputPoolDims != (width, height) {
            var pool: CVPixelBufferPool?
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
            guard status == kCVReturnSuccess else {
                throw VideoEngineError.textureCreationFailed("CVPixelBufferPoolCreate failed (\(status))")
            }
            outputPool = pool
            outputPoolDims = (width, height)
        }
        guard let pool = outputPool else { return nil }
        var pb: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb)
        guard status == kCVReturnSuccess else { return nil }
        return pb
    }

    private static func makePipeline(device: MTLDevice, library: MTLLibrary, name: String) throws -> MTLComputePipelineState {
        guard let fn = library.makeFunction(name: name) else {
            throw VideoEngineError.pipelineCreationFailed("Missing Metal kernel '\(name)'")
        }
        return try device.makeComputePipelineState(function: fn)
    }

    /// Load `MetalVideoShaders.metal` from `Bundle.module`, `Bundle.main.resourceURL`, or source-relative fallback.
    public static func loadMetalShaderSource() throws -> String {
        var candidates: [URL] = []

        if let u = Bundle.module.url(forResource: "MetalVideoShaders", withExtension: "metal", subdirectory: "Shaders") {
            candidates.append(u)
        }
        if let u = Bundle.module.url(forResource: "MetalVideoShaders", withExtension: "metal") {
            candidates.append(u)
        }
        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent("Shaders/MetalVideoShaders.metal"))
            candidates.append(res.appendingPathComponent("MetalVideoShaders.metal"))
        }
        candidates.append(Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/Shaders/MetalVideoShaders.metal"))

        let srcRelative = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Shaders/MetalVideoShaders.metal")
        candidates.append(srcRelative)

        for url in candidates where FileManager.default.fileExists(atPath: url.path) {
            return try String(contentsOf: url, encoding: .utf8)
        }
        throw VideoEngineError.shaderSourceNotFound("Searched \(candidates.map(\.path))")
    }
}
