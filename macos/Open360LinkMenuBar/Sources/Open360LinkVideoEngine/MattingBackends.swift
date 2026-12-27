import Accelerate
import CoreGraphics
import CoreML
import CoreVideo
import Foundation
import Metal
import Vision

/// Pluggable foreground/person matting backend producing an alpha `MTLTexture` (`r16Float` or `r8Unorm`).
public protocol MattingBackend: AnyObject {
    var name: String { get }
    var isAvailable: Bool { get }
    func reset()
    func computeAlpha(
        sourcePixelBuffer: CVPixelBuffer,
        commandQueue: MTLCommandQueue,
        device: MTLDevice
    ) throws -> (texture: MTLTexture, elapsedMs: Double)
}

// MARK: - CoreML RVM Backend

/// Dynamic CoreML Robust Video Matting (RVM) backend supporting `r1i..r4i` -> `r1o..r4o` recurrent state.
public final class CoreMLRVMBackend: MattingBackend {
    public let variant: MattingEngineChoice
    public let name: String
    public let modelURL: URL?
    public let preferredComputeUnits: MLComputeUnits

    private var model: MLModel?
    private var inputNames: Set<String> = []
    private var outputNames: Set<String> = []
    private var srcInputName: String = "src"
    private var alphaOutputName: String = "pha"
    private var recurrentPairs: [(input: String, output: String)] = []
    private var downsampleRatioName: String?

    private var recurrentState: [String: MLMultiArray] = [:]
    private var lastFrameSize: (Int, Int) = (0, 0)
    private var outputTextureRing: [MTLTexture?] = [nil, nil]
    private var nextOutputSlot: Int = 0

    private var inputWidth: Int
    private var inputHeight: Int
    private var srcIsImage: Bool = false
    private var srcDataType: MLMultiArrayDataType = .float32
    private var srcIsNHWC: Bool = false
    private var reusableSrcArray: MLMultiArray?
    private var reusableRGBBytes: [UInt8] = []
    private var reusablePlanarBytes: [UInt8] = []
    private var gpuSrcMetalBuffer: MTLBuffer?
    private var gpuSrcArray: MLMultiArray?
    private var reusableAlphaF16: [UInt16] = []

    public init(
        variant: MattingEngineChoice,
        customModelURL: URL? = nil,
        computeUnits: MLComputeUnits = .cpuAndGPU
    ) {
        self.variant = variant
        self.name = variant.shortName
        self.modelURL = customModelURL ?? ModelLocator.findRVMModel(variant: variant)
        self.preferredComputeUnits = computeUnits
        if variant == .rvm960x540 {
            self.inputWidth = 960
            self.inputHeight = 540
        } else {
            self.inputWidth = 512
            self.inputHeight = 288
        }
    }

    public var isAvailable: Bool {
        modelURL != nil
    }

    public func reset() {
        recurrentState.removeAll(keepingCapacity: false)
        lastFrameSize = (0, 0)
    }

    private func ensureLoaded() throws -> MLModel {
        if let existing = model { return existing }
        guard let url = modelURL else {
            throw VideoEngineError.modelNotFound(name)
        }
        let config = MLModelConfiguration()
        config.computeUnits = preferredComputeUnits
        let loaded = try MLModel(contentsOf: url, configuration: config)
        inspectModelDescription(loaded.modelDescription)
        self.model = loaded
        return loaded
    }

    private func inspectModelDescription(_ desc: MLModelDescription) {
        let inputs = desc.inputDescriptionsByName
        let outputs = desc.outputDescriptionsByName
        inputNames = Set(inputs.keys)
        outputNames = Set(outputs.keys)

        // Locate primary frame input ("src" preferred, else first image or 4D array not matching r\di)
        if inputs["src"] != nil {
            srcInputName = "src"
        } else if let imgKey = inputs.first(where: { $0.value.type == .image })?.key {
            srcInputName = imgKey
        } else if let arrKey = inputs.keys.sorted().first(where: { key in
            let lower = key.lowercased()
            return !isRecurrentInputName(lower) && lower != "downsample_ratio"
                && inputs[key]?.type == .multiArray
        }) {
            srcInputName = arrKey
        }

        if let srcDesc = inputs[srcInputName] {
            if srcDesc.type == .image, let imgC = srcDesc.imageConstraint {
                srcIsImage = true
                if imgC.pixelsWide > 0 && imgC.pixelsHigh > 0 {
                    inputWidth = imgC.pixelsWide
                    inputHeight = imgC.pixelsHigh
                }
            } else if srcDesc.type == .multiArray, let arrC = srcDesc.multiArrayConstraint {
                srcIsImage = false
                srcDataType = arrC.dataType == .float16 ? .float16 : .float32
                let shape = arrC.shape.map(\.intValue)
                if shape.count == 4 {
                    if shape[1] == 3 {
                        srcIsNHWC = false
                        if shape[2] > 0 && shape[3] > 0 {
                            inputHeight = shape[2]
                            inputWidth = shape[3]
                        }
                    } else if shape[3] == 3 {
                        srcIsNHWC = true
                        if shape[1] > 0 && shape[2] > 0 {
                            inputHeight = shape[1]
                            inputWidth = shape[2]
                        }
                    }
                }
            }
        }

        // Locate alpha output ("pha" preferred, else containing pha/alpha/matte)
        if outputs["pha"] != nil {
            alphaOutputName = "pha"
        } else if let match = outputs.keys.sorted().first(where: { key in
            let lower = key.lowercased()
            return lower.contains("pha") || lower.contains("alpha") || lower.contains("matte")
        }) {
            alphaOutputName = match
        } else if let fallback = outputs.keys.sorted().first(where: { !isRecurrentOutputName($0.lowercased()) }) {
            alphaOutputName = fallback
        }

        // Pair recurrent inputs r1i..r4i with r1o..r4o dynamically
        var pairs: [(String, String)] = []
        for idx in 1...8 {
            let inName = "r\(idx)i"
            let outName = "r\(idx)o"
            if inputs[inName] != nil && outputs[outName] != nil {
                pairs.append((inName, outName))
            }
        }
        recurrentPairs = pairs

        downsampleRatioName = inputs.keys.first { $0.lowercased().contains("downsample") }
    }

    private func isRecurrentInputName(_ lower: String) -> Bool {
        lower.count == 3 && lower.hasPrefix("r") && lower.hasSuffix("i") && lower.dropFirst().first?.isNumber == true
    }

    private func isRecurrentOutputName(_ lower: String) -> Bool {
        lower.count == 3 && lower.hasPrefix("r") && lower.hasSuffix("o") && lower.dropFirst().first?.isNumber == true
    }

    /// Allocates/reuses a shared `MTLBuffer` backed by an `MLMultiArray` for zero-copy GPU tensor packing.
    /// Supports both Float16 and Float32 contiguous NCHW model inputs.
    public func prepareGPUBuffer(device: MTLDevice) throws -> (buffer: MTLBuffer, width: Int, height: Int, dataType: MLMultiArrayDataType)? {
        _ = try ensureLoaded()
        guard !srcIsImage && !srcIsNHWC && (srcDataType == .float16 || srcDataType == .float32) else { return nil }
        let w = inputWidth
        let h = inputHeight
        let plane = w * h
        let elemSize = (srcDataType == .float16) ? MemoryLayout<UInt16>.stride : MemoryLayout<Float>.stride
        let byteCount = 3 * plane * elemSize
        let buf: MTLBuffer
        if let existing = gpuSrcMetalBuffer, existing.length == byteCount, gpuSrcArray?.dataType == srcDataType {
            buf = existing
        } else {
            guard let created = device.makeBuffer(length: byteCount, options: .storageModeShared) else {
                throw VideoEngineError.textureCreationFailed("RVM GPU src buffer \(w)x\(h)")
            }
            gpuSrcMetalBuffer = created
            gpuSrcArray = try MLMultiArray(
                dataPointer: created.contents(),
                shape: [1, 3, NSNumber(value: h), NSNumber(value: w)],
                dataType: srcDataType,
                strides: [NSNumber(value: 3 * plane), NSNumber(value: plane), NSNumber(value: w), 1],
                deallocator: { _ in _ = created }
            )
            buf = created
        }
        return (buf, w, h, srcDataType)
    }

    public func computeAlphaFromPreparedGPUInput(device: MTLDevice) throws -> (texture: MTLTexture, elapsedMs: Double) {
        let start = CFAbsoluteTimeGetCurrent()
        let loaded = try ensureLoaded()

        if lastFrameSize != (inputWidth, inputHeight) {
            recurrentState.removeAll(keepingCapacity: false)
            lastFrameSize = (inputWidth, inputHeight)
        }

        guard let arr = gpuSrcArray else {
            throw VideoEngineError.modelInferenceFailed("\(name) GPU input buffer not prepared")
        }
        return try runPrediction(loaded: loaded, srcFeature: MLFeatureValue(multiArray: arr), device: device, start: start)
    }

    public func computeAlpha(
        sourcePixelBuffer: CVPixelBuffer,
        commandQueue: MTLCommandQueue,
        device: MTLDevice
    ) throws -> (texture: MTLTexture, elapsedMs: Double) {
        let start = CFAbsoluteTimeGetCurrent()
        let loaded = try ensureLoaded()

        if lastFrameSize != (inputWidth, inputHeight) {
            recurrentState.removeAll(keepingCapacity: false)
            lastFrameSize = (inputWidth, inputHeight)
        }

        let srcFeature: MLFeatureValue
        if srcIsImage {
            let resized = try PixelBufferConvert.resizeToBGRA(
                sourcePixelBuffer,
                width: inputWidth,
                height: inputHeight
            )
            srcFeature = MLFeatureValue(pixelBuffer: resized)
        } else {
            let srcArr = try fillSrcMultiArray(from: sourcePixelBuffer)
            srcFeature = MLFeatureValue(multiArray: srcArr)
        }

        return try runPrediction(loaded: loaded, srcFeature: srcFeature, device: device, start: start)
    }

    private func runPrediction(
        loaded: MLModel,
        srcFeature: MLFeatureValue,
        device: MTLDevice,
        start: CFAbsoluteTime
    ) throws -> (texture: MTLTexture, elapsedMs: Double) {
        var featureDict: [String: Any] = [srcInputName: srcFeature]

        // Populate recurrent states
        for (inName, _) in recurrentPairs {
            if let prev = recurrentState[inName] {
                featureDict[inName] = MLFeatureValue(multiArray: prev)
            } else if let desc = loaded.modelDescription.inputDescriptionsByName[inName],
                      let constraint = desc.multiArrayConstraint {
                let zeroArr = try makeZeroRecurrentArray(for: inName, constraint: constraint)
                featureDict[inName] = MLFeatureValue(multiArray: zeroArr)
            }
        }

        // Populate optional downsample_ratio
        if let dsName = downsampleRatioName,
           let dsDesc = loaded.modelDescription.inputDescriptionsByName[dsName],
           let dsConstraint = dsDesc.multiArrayConstraint {
            let dtype: MLMultiArrayDataType = dsConstraint.dataType == .float16 ? .float16 : .float32
            let shape = dsConstraint.shape.isEmpty ? [1] : dsConstraint.shape.map { $0.intValue > 0 ? $0 : 1 }
            let dsArr = try MLMultiArray(shape: shape, dataType: dtype)
            let ratio: Float = variant == .rvm960x540 ? 0.4 : 0.5
            if dtype == .float16 {
                dsArr.dataPointer.assumingMemoryBound(to: UInt16.self).pointee = Float16(ratio).bitPattern
            } else {
                dsArr.dataPointer.assumingMemoryBound(to: Float.self).pointee = ratio
            }
            featureDict[dsName] = MLFeatureValue(multiArray: dsArr)
        }

        let provider = try MLDictionaryFeatureProvider(dictionary: featureDict)
        let prediction = try loaded.prediction(from: provider)

        // Feed recurrent outputs back into next frame's inputs
        for (inName, outName) in recurrentPairs {
            if let outArr = prediction.featureValue(for: outName)?.multiArrayValue {
                recurrentState[inName] = outArr
            }
        }

        guard let alphaFeature = prediction.featureValue(for: alphaOutputName) else {
            throw VideoEngineError.modelInferenceFailed("Missing alpha output '\(alphaOutputName)' from \(name)")
        }

        let outTex: MTLTexture
        if let pb = alphaFeature.imageBufferValue {
            outTex = try uploadAlphaPixelBuffer(pb, device: device)
        } else if let arr = alphaFeature.multiArrayValue {
            outTex = try uploadAlphaMultiArray(arr, device: device)
        } else {
            throw VideoEngineError.modelInferenceFailed("Unsupported alpha feature type from \(name)")
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        return (outTex, elapsedMs)
    }

    private func makeZeroRecurrentArray(for name: String, constraint: MLMultiArrayConstraint) throws -> MLMultiArray {
        let dtype: MLMultiArrayDataType = constraint.dataType == .float16 ? .float16 : .float32
        let rawShape = constraint.shape.map(\.intValue)
        let resolvedShape: [NSNumber]
        if !rawShape.isEmpty && rawShape.allSatisfy({ $0 > 0 }) {
            resolvedShape = rawShape.map { NSNumber(value: $0) }
        } else {
            // Flexible RVM recurrent inputs accept [1, 1, 1, 1] on frame 0
            resolvedShape = [1, 1, 1, 1]
        }
        let arr = try MLMultiArray(shape: resolvedShape, dataType: dtype)
        let byteCount = arr.count * (dtype == .float16 ? 2 : 4)
        memset(arr.dataPointer, 0, byteCount)
        return arr
    }

    private func fillSrcMultiArray(from pixelBuffer: CVPixelBuffer) throws -> MLMultiArray {
        let w = inputWidth
        let h = inputHeight
        let shape: [NSNumber] = srcIsNHWC ? [1, NSNumber(value: h), NSNumber(value: w), 3] : [1, 3, NSNumber(value: h), NSNumber(value: w)]

        let arr: MLMultiArray
        if let existing = reusableSrcArray, existing.shape == shape, existing.dataType == srcDataType {
            arr = existing
        } else {
            arr = try MLMultiArray(shape: shape, dataType: srcDataType)
            reusableSrcArray = arr
        }

        let byteCount = w * h * 4
        if reusableRGBBytes.count != byteCount {
            reusableRGBBytes = [UInt8](repeating: 0, count: byteCount)
        }
        try PixelBufferConvert.fillScaledRGBA(
            from: pixelBuffer,
            dstWidth: w,
            dstHeight: h,
            dstRGBA: &reusableRGBBytes
        )

        let planeCount = w * h
        let s0 = arr.strides[0].intValue
        let s1 = arr.strides[1].intValue
        let s2 = arr.strides[2].intValue
        let s3 = arr.strides[3].intValue
        let inv255: Float = 1.0 / 255.0

        _ = s0 // batch index 0

        if srcDataType == .float16 {
            let dst = arr.dataPointer.assumingMemoryBound(to: UInt16.self)
            reusableRGBBytes.withUnsafeBufferPointer { srcBuf in
                guard let src = srcBuf.baseAddress else { return }
                if !srcIsNHWC && s3 == 1 && s2 == w && s1 == planeCount {
                    // Fast contiguous NCHW path
                    for i in 0..<planeCount {
                        let p = i * 4
                        dst[i] = Float16(Float(src[p]) * inv255).bitPattern
                        dst[planeCount + i] = Float16(Float(src[p + 1]) * inv255).bitPattern
                        dst[planeCount * 2 + i] = Float16(Float(src[p + 2]) * inv255).bitPattern
                    }
                } else {
                    for y in 0..<h {
                        for x in 0..<w {
                            let p = (y * w + x) * 4
                            for c in 0..<3 {
                                let idx = srcIsNHWC ? (y * s1 + x * s2 + c * s3) : (c * s1 + y * s2 + x * s3)
                                dst[idx] = Float16(Float(src[p + c]) * inv255).bitPattern
                            }
                        }
                    }
                }
            }
        } else {
            let dst = arr.dataPointer.assumingMemoryBound(to: Float.self)
            reusableRGBBytes.withUnsafeBufferPointer { srcBuf in
                guard let src = srcBuf.baseAddress else { return }
                if !srcIsNHWC && s3 == 1 && s2 == w && s1 == planeCount {
                    // Fast Accelerate vDSP conversion into NCHW planar Float32
                    if reusablePlanarBytes.count != planeCount * 3 {
                        reusablePlanarBytes = [UInt8](repeating: 0, count: planeCount * 3)
                    }
                    for i in 0..<planeCount {
                        let p = i * 4
                        reusablePlanarBytes[i] = src[p]
                        reusablePlanarBytes[planeCount + i] = src[p + 1]
                        reusablePlanarBytes[planeCount * 2 + i] = src[p + 2]
                    }
                    reusablePlanarBytes.withUnsafeBufferPointer { planar in
                        vDSP_vfltu8(planar.baseAddress!, 1, dst, 1, vDSP_Length(planeCount * 3))
                    }
                    var scale = inv255
                    vDSP_vsmul(dst, 1, &scale, dst, 1, vDSP_Length(planeCount * 3))
                } else {
                    for y in 0..<h {
                        for x in 0..<w {
                            let p = (y * w + x) * 4
                            for c in 0..<3 {
                                let idx = srcIsNHWC ? (y * s1 + x * s2 + c * s3) : (c * s1 + y * s2 + x * s3)
                                dst[idx] = Float(src[p + c]) * inv255
                            }
                        }
                    }
                }
            }
        }

        return arr
    }

    private func ensureOutputTexture(width: Int, height: Int, pixelFormat: MTLPixelFormat, device: MTLDevice) throws -> MTLTexture {
        let slot = nextOutputSlot
        nextOutputSlot ^= 1
        if let tex = outputTextureRing[slot], tex.width == width, tex.height == height, tex.pixelFormat == pixelFormat {
            return tex
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw VideoEngineError.textureCreationFailed("RVM alpha texture \(width)x\(height)")
        }
        outputTextureRing[slot] = tex
        return tex
    }

    private func uploadAlphaPixelBuffer(_ pb: CVPixelBuffer, device: MTLDevice) throws -> MTLTexture {
        let slot = nextOutputSlot
        nextOutputSlot ^= 1
        return try PixelBufferConvert.copySingleChannelToTexture(
            pb,
            cachedTexture: &outputTextureRing[slot],
            device: device
        )
    }

    private func uploadAlphaMultiArray(_ arr: MLMultiArray, device: MTLDevice) throws -> MTLTexture {
        let shape = arr.shape.map(\.intValue)
        let strides = arr.strides.map(\.intValue)
        let h: Int
        let w: Int
        let strideY: Int
        let strideX: Int

        switch shape.count {
        case 4:
            if shape[1] == 1 {
                // [1, 1, H, W]
                h = shape[2]; w = shape[3]
                strideY = strides[2]; strideX = strides[3]
            } else {
                // [1, H, W, 1]
                h = shape[1]; w = shape[2]
                strideY = strides[1]; strideX = strides[2]
            }
        case 3:
            if shape[0] == 1 {
                h = shape[1]; w = shape[2]
                strideY = strides[1]; strideX = strides[2]
            } else {
                h = shape[0]; w = shape[1]
                strideY = strides[0]; strideX = strides[1]
            }
        case 2:
            h = shape[0]; w = shape[1]
            strideY = strides[0]; strideX = strides[1]
        default:
            throw VideoEngineError.modelInferenceFailed("Unexpected alpha tensor shape \(shape)")
        }

        let tex = try ensureOutputTexture(width: w, height: h, pixelFormat: .r16Float, device: device)

        // Zero-conversion fast path for contiguous Float16 alpha tensors.
        if arr.dataType == .float16 && strideX == 1 {
            tex.replace(
                region: MTLRegionMake2D(0, 0, w, h),
                mipmapLevel: 0,
                withBytes: arr.dataPointer,
                bytesPerRow: strideY * 2
            )
            return tex
        }

        if reusableAlphaF16.count != w * h {
            reusableAlphaF16 = [UInt16](repeating: 0, count: w * h)
        }

        switch arr.dataType {
        case .float16:
            let src = arr.dataPointer.assumingMemoryBound(to: UInt16.self)
            for y in 0..<h {
                let dstRow = y * w
                let srcRow = y * strideY
                for x in 0..<w {
                    reusableAlphaF16[dstRow + x] = src[srcRow + x * strideX]
                }
            }
        case .float32:
            if strideX == 1 {
                let srcRaw = arr.dataPointer
                reusableAlphaF16.withUnsafeMutableBufferPointer { dstBuf in
                    var srcImg = vImage_Buffer(
                        data: srcRaw,
                        height: vImagePixelCount(h),
                        width: vImagePixelCount(w),
                        rowBytes: strideY * MemoryLayout<Float>.stride
                    )
                    var dstImg = vImage_Buffer(
                        data: dstBuf.baseAddress!,
                        height: vImagePixelCount(h),
                        width: vImagePixelCount(w),
                        rowBytes: w * MemoryLayout<UInt16>.stride
                    )
                    vImageConvert_PlanarFtoPlanar16F(&srcImg, &dstImg, vImage_Flags(kvImageNoFlags))
                }
            } else {
                let src = arr.dataPointer.assumingMemoryBound(to: Float.self)
                for y in 0..<h {
                    let dstRow = y * w
                    let srcRow = y * strideY
                    for x in 0..<w {
                        let v = max(0, min(1, src[srcRow + x * strideX]))
                        reusableAlphaF16[dstRow + x] = Float16(v).bitPattern
                    }
                }
            }
        case .double:
            let src = arr.dataPointer.assumingMemoryBound(to: Double.self)
            for y in 0..<h {
                let dstRow = y * w
                let srcRow = y * strideY
                for x in 0..<w {
                    let v = Float(max(0, min(1, src[srcRow + x * strideX])))
                    reusableAlphaF16[dstRow + x] = Float16(v).bitPattern
                }
            }
        default:
            throw VideoEngineError.modelInferenceFailed("Unsupported alpha tensor dtype \(arr.dataType.rawValue)")
        }

        reusableAlphaF16.withUnsafeBytes { buf in
            tex.replace(
                region: MTLRegionMake2D(0, 0, w, h),
                mipmapLevel: 0,
                withBytes: buf.baseAddress!,
                bytesPerRow: w * 2
            )
        }
        return tex
    }
}

// MARK: - Hybrid RVM x Vision Backend

private struct UncheckedSendable<T>: @unchecked Sendable {
    let value: T
}

/// Intersects `CoreMLRVMBackend` (`960x540` or `512x288`) fine hair/glasses edges with a dilated
/// Vision gate (`VisionPersonMattingBackend` `.balanced` or `VisionForegroundInstanceBackend`)
/// so disconnected background objects are suppressed while keeping fine subject fringes
/// (and held objects/headphones in `.foregroundInstance` mode).
/// Frame 0 runs Vision synchronously alongside RVM; subsequent frames dispatch Vision on a
/// non-blocking background worker fed with a GPU-downscaled `640x360` BGRA staging buffer.
public final class HybridRVMVisionBackend: MattingBackend {
    public enum GateMode: Sendable {
        case personBalanced
        case foregroundInstance
    }

    struct HybridPrePassPlan {
        let rvmBuffer: MTLBuffer
        let rvmWidth: Int
        let rvmHeight: Int
        let rvmDataType: MLMultiArrayDataType
        let visionStagingPB: CVPixelBuffer?
        let visionIsInitialSync: Bool
    }

    public let gateMode: GateMode
    public let rvmVariant: MattingEngineChoice
    public let name: String
    public let visionUpdateInterval: Int

    private let rvm: CoreMLRVMBackend
    private let gateBackend: any MattingBackend
    private let fuseParams: HybridFuseParams
    private let fusionPipeline: MTLComputePipelineState
    private let visionQueue = DispatchQueue(label: "com.open360link.hybrid.vision", qos: .userInteractive)
    private let stateLock = NSLock()
    private var outputTexture: MTLTexture?
    private var latestVisionTexture: MTLTexture?
    private var visionBusy: Bool = false
    private var visionStagingPB: CVPixelBuffer?
    private let visionStagingWidth = 512
    private let visionStagingHeight = 288
    private var frameCounter: Int = 0
    private var lastSourceDims: (Int, Int) = (0, 0)

    public init(
        fusionPipeline: MTLComputePipelineState,
        mode: GateMode = .personBalanced,
        rvmVariant: MattingEngineChoice = .rvm960x540,
        customRVMModelURL: URL? = nil,
        visionUpdateInterval: Int = 2
    ) {
        self.gateMode = mode
        self.rvmVariant = rvmVariant
        self.rvm = CoreMLRVMBackend(variant: rvmVariant, customModelURL: customRVMModelURL)
        switch mode {
        case .personBalanced:
            self.name = "Hybrid R×V"
            self.gateBackend = VisionPersonMattingBackend(qualityLevel: .balanced)
            self.fuseParams = .personBalanced
        case .foregroundInstance:
            if rvmVariant == .rvm512x288 {
                self.name = "Hybrid 512×FG"
                self.fuseParams = .foregroundInstance512
            } else {
                self.name = "Hybrid R×FG"
                self.fuseParams = .foregroundInstance
            }
            self.gateBackend = VisionForegroundInstanceBackend()
        }
        self.fusionPipeline = fusionPipeline
        self.visionUpdateInterval = max(1, visionUpdateInterval)
    }

    public var isAvailable: Bool {
        rvm.isAvailable && gateBackend.isAvailable
    }

    public func reset() {
        visionQueue.sync {}
        stateLock.lock()
        latestVisionTexture = nil
        visionBusy = false
        frameCounter = 0
        lastSourceDims = (0, 0)
        stateLock.unlock()
        rvm.reset()
        gateBackend.reset()
    }

    private func ensureVisionStagingPB() throws -> CVPixelBuffer {
        if let existing = visionStagingPB { return existing }
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            visionStagingWidth,
            visionStagingHeight,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pb
        )
        guard status == kCVReturnSuccess, let created = pb else {
            throw VideoEngineError.textureCreationFailed("Vision staging CVPixelBuffer \(visionStagingWidth)x\(visionStagingHeight)")
        }
        visionStagingPB = created
        return created
    }

    func prepareGPUPrePass(device: MTLDevice, sourceDims: (Int, Int)) throws -> HybridPrePassPlan? {
        guard let rvmPrep = try rvm.prepareGPUBuffer(device: device) else { return nil }

        if lastSourceDims != sourceDims {
            visionQueue.sync {}
            stateLock.lock()
            latestVisionTexture = nil
            visionBusy = false
            frameCounter = 0
            lastSourceDims = sourceDims
            stateLock.unlock()
        }

        stateLock.lock()
        let hasVision = (latestVisionTexture != nil)
        let busy = visionBusy
        let count = frameCounter
        var stagingPB: CVPixelBuffer?
        var isInitialSync = false
        if !hasVision {
            stagingPB = try ensureVisionStagingPB()
            isInitialSync = true
        } else if !busy && (count % visionUpdateInterval == 0) {
            stagingPB = try ensureVisionStagingPB()
            visionBusy = true
        }
        stateLock.unlock()

        return HybridPrePassPlan(
            rvmBuffer: rvmPrep.buffer,
            rvmWidth: rvmPrep.width,
            rvmHeight: rvmPrep.height,
            rvmDataType: rvmPrep.dataType,
            visionStagingPB: stagingPB,
            visionIsInitialSync: isInitialSync
        )
    }

    func cancelPrePassVision() {
        stateLock.lock()
        visionBusy = false
        stateLock.unlock()
    }

    func computeFusedInputs(
        sourcePixelBuffer: CVPixelBuffer,
        commandQueue: MTLCommandQueue,
        device: MTLDevice,
        plan: HybridPrePassPlan?
    ) throws -> (rvmTex: MTLTexture, visionTex: MTLTexture, fuseParams: HybridFuseParams, elapsedMs: Double) {
        let start = CFAbsoluteTimeGetCurrent()
        let dims = (CVPixelBufferGetWidth(sourcePixelBuffer), CVPixelBufferGetHeight(sourcePixelBuffer))
        if lastSourceDims != dims {
            visionQueue.sync {}
            stateLock.lock()
            latestVisionTexture = nil
            visionBusy = false
            frameCounter = 0
            lastSourceDims = dims
            stateLock.unlock()
        }

        stateLock.lock()
        let hasVision = (latestVisionTexture != nil)
        let needsSyncVision = (plan?.visionIsInitialSync == true) || !hasVision
        frameCounter += 1
        stateLock.unlock()

        let rvmTex: MTLTexture
        let visionTex: MTLTexture

        if needsSyncVision {
            let group = DispatchGroup()
            let visionInput = plan?.visionStagingPB ?? sourcePixelBuffer
            let boxPB = UncheckedSendable(value: visionInput)
            let boxQueue = UncheckedSendable(value: commandQueue)
            let boxDevice = UncheckedSendable(value: device)
            let boxGate = UncheckedSendable(value: gateBackend)
            let resultLock = NSLock()
            var visionResult: Result<MTLTexture, Error>?

            group.enter()
            visionQueue.async {
                let res: Result<MTLTexture, Error>
                do {
                    let vRes = try boxGate.value.computeAlpha(
                        sourcePixelBuffer: boxPB.value,
                        commandQueue: boxQueue.value,
                        device: boxDevice.value
                    )
                    res = .success(vRes.texture)
                } catch {
                    res = .failure(error)
                }
                resultLock.lock()
                visionResult = res
                resultLock.unlock()
                group.leave()
            }

            var rvmError: Error?
            var localRvmTex: MTLTexture?
            do {
                if plan != nil {
                    localRvmTex = try rvm.computeAlphaFromPreparedGPUInput(device: device).texture
                } else {
                    localRvmTex = try rvm.computeAlpha(
                        sourcePixelBuffer: sourcePixelBuffer,
                        commandQueue: commandQueue,
                        device: device
                    ).texture
                }
            } catch {
                rvmError = error
            }

            group.wait()

            if let rvmError {
                throw rvmError
            }
            guard let resolvedRvmTex = localRvmTex else {
                throw VideoEngineError.modelInferenceFailed("\(name) RVM branch produced no texture")
            }

            resultLock.lock()
            let resolvedVisionResult = visionResult
            resultLock.unlock()

            switch resolvedVisionResult {
            case .success(let tex):
                stateLock.lock()
                latestVisionTexture = tex
                visionBusy = false
                stateLock.unlock()
                visionTex = tex
            case .failure(let err):
                throw err
            case .none:
                throw VideoEngineError.modelInferenceFailed("\(name) Vision branch produced no result")
            }
            rvmTex = resolvedRvmTex
        } else {
            if let stagedPB = plan?.visionStagingPB {
                let boxPB = UncheckedSendable(value: stagedPB)
                let boxQueue = UncheckedSendable(value: commandQueue)
                let boxDevice = UncheckedSendable(value: device)
                let boxGate = UncheckedSendable(value: gateBackend)
                visionQueue.async { [weak self] in
                    defer {
                        self?.stateLock.lock()
                        self?.visionBusy = false
                        self?.stateLock.unlock()
                    }
                    guard let self else { return }
                    if let vRes = try? boxGate.value.computeAlpha(
                        sourcePixelBuffer: boxPB.value,
                        commandQueue: boxQueue.value,
                        device: boxDevice.value
                    ) {
                        self.stateLock.lock()
                        self.latestVisionTexture = vRes.texture
                        self.stateLock.unlock()
                    }
                }
            }

            if plan != nil {
                rvmTex = try rvm.computeAlphaFromPreparedGPUInput(device: device).texture
            } else {
                rvmTex = try rvm.computeAlpha(
                    sourcePixelBuffer: sourcePixelBuffer,
                    commandQueue: commandQueue,
                    device: device
                ).texture
            }

            stateLock.lock()
            let cached = latestVisionTexture
            stateLock.unlock()
            guard let resolvedVis = cached else {
                throw VideoEngineError.modelInferenceFailed("\(name) cached Vision texture missing")
            }
            visionTex = resolvedVis
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        return (rvmTex, visionTex, fuseParams, elapsedMs)
    }

    public func computeAlpha(
        sourcePixelBuffer: CVPixelBuffer,
        commandQueue: MTLCommandQueue,
        device: MTLDevice
    ) throws -> (texture: MTLTexture, elapsedMs: Double) {
        let inputs = try computeFusedInputs(
            sourcePixelBuffer: sourcePixelBuffer,
            commandQueue: commandQueue,
            device: device,
            plan: nil
        )
        let w = inputs.rvmTex.width
        let h = inputs.rvmTex.height
        let outTex: MTLTexture
        if let existing = outputTexture, existing.width == w, existing.height == h, existing.pixelFormat == .r16Float {
            outTex = existing
        } else {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .r16Float,
                width: w,
                height: h,
                mipmapped: false
            )
            desc.usage = [.shaderRead, .shaderWrite]
            desc.storageMode = .shared
            guard let created = device.makeTexture(descriptor: desc) else {
                throw VideoEngineError.textureCreationFailed("\(name) alpha texture \(w)x\(h)")
            }
            outputTexture = created
            outTex = created
        }

        guard let cmd = commandQueue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else {
            throw VideoEngineError.metalCommandQueueUnavailable
        }

        var params = inputs.fuseParams
        enc.setComputePipelineState(fusionPipeline)
        enc.setTexture(inputs.rvmTex, index: 0)
        enc.setTexture(inputs.visionTex, index: 1)
        enc.setTexture(outTex, index: 2)
        enc.setBytes(&params, length: MemoryLayout<HybridFuseParams>.stride, index: 0)
        let tw = min(16, max(1, fusionPipeline.threadExecutionWidth))
        let th = min(16, max(1, fusionPipeline.maxTotalThreadsPerThreadgroup / tw))
        enc.dispatchThreads(
            MTLSize(width: w, height: h, depth: 1),
            threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1)
        )
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()

        return (outTex, inputs.elapsedMs)
    }
}

// MARK: - Vision Person Matting Backend

/// Apple Vision person segmentation backend (`.fast` or `.balanced`).
public final class VisionPersonMattingBackend: MattingBackend {
    public let qualityLevel: VNGeneratePersonSegmentationRequest.QualityLevel
    public let name: String
    public var isAvailable: Bool { true }

    private let request: VNGeneratePersonSegmentationRequest
    private var outputTextureRing: [MTLTexture?] = [nil, nil]
    private var nextSlot: Int = 0

    public init(qualityLevel: VNGeneratePersonSegmentationRequest.QualityLevel) {
        self.qualityLevel = qualityLevel
        self.name = qualityLevel == .fast ? "Vision-Fast" : "Vision-Bal"
        let req = VNGeneratePersonSegmentationRequest()
        req.qualityLevel = qualityLevel
        req.outputPixelFormat = kCVPixelFormatType_OneComponent8
        self.request = req
    }

    public func reset() {}

    public func computeAlpha(
        sourcePixelBuffer: CVPixelBuffer,
        commandQueue: MTLCommandQueue,
        device: MTLDevice
    ) throws -> (texture: MTLTexture, elapsedMs: Double) {
        let start = CFAbsoluteTimeGetCurrent()
        let handler = VNImageRequestHandler(cvPixelBuffer: sourcePixelBuffer, options: [:])
        try handler.perform([request])
        guard let observation = request.results?.first else {
            throw VideoEngineError.modelInferenceFailed("\(name) produced no observation")
        }
        let slot = nextSlot
        nextSlot ^= 1
        let tex = try PixelBufferConvert.copySingleChannelToTexture(
            observation.pixelBuffer,
            cachedTexture: &outputTextureRing[slot],
            device: device
        )
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        return (tex, elapsedMs)
    }
}

// MARK: - Vision Foreground Instance Backend (macOS 14+)

/// Apple Vision subject foreground instance mask backend (macOS 14+).
public final class VisionForegroundInstanceBackend: MattingBackend {
    public let name = "Vision-FG"
    private var outputTextureRing: [MTLTexture?] = [nil, nil]
    private var nextSlot: Int = 0

    public init() {}

    public var isAvailable: Bool {
        if #available(macOS 14.0, *) {
            return true
        }
        return false
    }

    public func reset() {}

    public func computeAlpha(
        sourcePixelBuffer: CVPixelBuffer,
        commandQueue: MTLCommandQueue,
        device: MTLDevice
    ) throws -> (texture: MTLTexture, elapsedMs: Double) {
        guard #available(macOS 14.0, *) else {
            throw VideoEngineError.unavailableOnOS("VNGenerateForegroundInstanceMaskRequest requires macOS 14+")
        }
        let start = CFAbsoluteTimeGetCurrent()
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: sourcePixelBuffer, options: [:])
        try handler.perform([request])

        let slot = nextSlot
        nextSlot ^= 1

        guard let result = request.results?.first else {
            let w = CVPixelBufferGetWidth(sourcePixelBuffer)
            let h = CVPixelBufferGetHeight(sourcePixelBuffer)
            let fallback = try makeEmptyAlphaTexture(width: min(w, 512), height: min(h, 288), slot: slot, device: device)
            return (fallback, (CFAbsoluteTimeGetCurrent() - start) * 1000.0)
        }

        let maskPB = try result.generateScaledMaskForImage(forInstances: result.allInstances, from: handler)
        let tex = try PixelBufferConvert.copySingleChannelToTexture(
            maskPB,
            cachedTexture: &outputTextureRing[slot],
            device: device
        )
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        return (tex, elapsedMs)
    }

    private func makeEmptyAlphaTexture(width: Int, height: Int, slot: Int, device: MTLDevice) throws -> MTLTexture {
        if let tex = outputTextureRing[slot], tex.width == width, tex.height == height, tex.pixelFormat == .r8Unorm {
            let zeros = [UInt8](repeating: 0, count: width * height)
            zeros.withUnsafeBytes { buf in
                tex.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: buf.baseAddress!, bytesPerRow: width)
            }
            return tex
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw VideoEngineError.textureCreationFailed("Vision-FG empty mask")
        }
        let zeros = [UInt8](repeating: 0, count: width * height)
        zeros.withUnsafeBytes { buf in
            tex.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: buf.baseAddress!, bytesPerRow: width)
        }
        outputTextureRing[slot] = tex
        return tex
    }
}

// MARK: - CoreML DepthAnythingV2 Backend

/// CoreML monocular depth estimation backend (`DepthAnythingV2_Small_392x224.mlmodelc`).
/// Dynamically inspects input/output descriptions, normalizes depth to `0...1`, and caches across `N` frames.
public final class CoreMLDepthBackend {
    public let modelURL: URL?
    public var isAvailable: Bool { modelURL != nil }

    private var model: MLModel?
    private var inputName: String = "image"
    private var outputName: String = "depth"
    private var inputIsImage: Bool = true
    private var inputWidth: Int = 392
    private var inputHeight: Int = 224
    private var inputDataType: MLMultiArrayDataType = .float32
    private var inputIsNHWC: Bool = false

    public struct DepthPrePassPlan {
        public let buffer: MTLBuffer
        public let width: Int
        public let height: Int
        public let dataType: MLMultiArrayDataType
        public let runSync: Bool
    }

    private let depthQueue = DispatchQueue(label: "com.open360link.depth.async", qos: .userInitiated)
    private let stateLock = NSLock()
    private var outputTextureRing: [MTLTexture?] = [nil, nil]
    private var nextSlot: Int = 0
    private var latestTexture: MTLTexture?
    private var depthBusy: Bool = false

    private var cachedTexture: MTLTexture?
    private var cachedRGBBytes: [UInt8] = []
    private var reusableArray: MLMultiArray?
    private var gpuInputMetalBuffer: MTLBuffer?
    private var gpuInputArray: MLMultiArray?
    private var reusableRawDepth: [Float] = []
    private var reusableDepthF16: [UInt16] = []
    private var frameCounter: Int = 0
    private var runningMin: Float = 0
    private var runningMax: Float = 1
    private var hasStats: Bool = false

    public init(customModelURL: URL? = nil) {
        self.modelURL = customModelURL ?? ModelLocator.findDepthModel()
    }

    public func reset() {
        depthQueue.sync {}
        stateLock.lock()
        latestTexture = nil
        depthBusy = false
        frameCounter = 0
        hasStats = false
        cachedTexture = nil
        stateLock.unlock()
    }

    private func ensureLoaded() throws -> MLModel {
        if let m = model { return m }
        guard let url = modelURL else {
            throw VideoEngineError.modelNotFound("DepthAnythingV2_Small_392x224.mlmodelc")
        }
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .cpuAndNeuralEngine
        let loaded = try MLModel(contentsOf: url, configuration: cfg)
        let inputs = loaded.modelDescription.inputDescriptionsByName
        let outputs = loaded.modelDescription.outputDescriptionsByName

        if let key = inputs.first(where: { $0.value.type == .image })?.key {
            inputName = key
            inputIsImage = true
            if let imgC = inputs[key]?.imageConstraint, imgC.pixelsWide > 0, imgC.pixelsHigh > 0 {
                inputWidth = imgC.pixelsWide
                inputHeight = imgC.pixelsHigh
            }
        } else if let key = inputs.keys.sorted().first {
            inputName = key
            inputIsImage = false
            if let arrC = inputs[key]?.multiArrayConstraint {
                inputDataType = arrC.dataType == .float16 ? .float16 : .float32
                let shape = arrC.shape.map(\.intValue)
                if shape.count == 4 {
                    if shape[1] == 3 {
                        inputIsNHWC = false
                        if shape[2] > 0 && shape[3] > 0 {
                            inputHeight = shape[2]; inputWidth = shape[3]
                        }
                    } else if shape[3] == 3 {
                        inputIsNHWC = true
                        if shape[1] > 0 && shape[2] > 0 {
                            inputHeight = shape[1]; inputWidth = shape[2]
                        }
                    }
                }
            }
        }

        if let outKey = outputs.keys.sorted().first(where: { $0.lowercased().contains("depth") }) ?? outputs.keys.sorted().first {
            outputName = outKey
        }
        self.model = loaded
        return loaded
    }

    public func prepareGPUPrePassIfNeeded(device: MTLDevice, updateInterval: Int = 3) throws -> DepthPrePassPlan? {
        guard isAvailable else { return nil }
        _ = try ensureLoaded()
        guard !inputIsImage && !inputIsNHWC && (inputDataType == .float16 || inputDataType == .float32) else { return nil }

        let interval = max(1, updateInterval)
        stateLock.lock()
        let hasDepth = (latestTexture != nil)
        let busy = depthBusy
        let count = frameCounter
        let runSync: Bool
        if !hasDepth {
            runSync = true
        } else if !busy && (count % interval == 0) {
            runSync = false
            depthBusy = true
        } else {
            stateLock.unlock()
            return nil
        }
        stateLock.unlock()

        let w = inputWidth
        let h = inputHeight
        let plane = w * h
        let elemSize = (inputDataType == .float16) ? MemoryLayout<UInt16>.stride : MemoryLayout<Float>.stride
        let byteCount = 3 * plane * elemSize
        let buf: MTLBuffer
        if let existing = gpuInputMetalBuffer, existing.length == byteCount, gpuInputArray?.dataType == inputDataType {
            buf = existing
        } else {
            guard let created = device.makeBuffer(length: byteCount, options: .storageModeShared) else {
                stateLock.lock()
                depthBusy = false
                stateLock.unlock()
                throw VideoEngineError.textureCreationFailed("Depth GPU src buffer \(w)x\(h)")
            }
            gpuInputMetalBuffer = created
            gpuInputArray = try MLMultiArray(
                dataPointer: created.contents(),
                shape: [1, 3, NSNumber(value: h), NSNumber(value: w)],
                dataType: inputDataType,
                strides: [NSNumber(value: 3 * plane), NSNumber(value: plane), NSNumber(value: w), 1],
                deallocator: { _ in _ = created }
            )
            buf = created
        }

        return DepthPrePassPlan(buffer: buf, width: w, height: h, dataType: inputDataType, runSync: runSync)
    }

    public func cancelPrePassDepth() {
        stateLock.lock()
        depthBusy = false
        stateLock.unlock()
    }

    public func estimateDepthAsync(
        device: MTLDevice,
        plan: DepthPrePassPlan?,
        fallbackSourcePB: CVPixelBuffer,
        updateInterval: Int = 3
    ) throws -> (texture: MTLTexture?, elapsedMs: Double) {
        guard isAvailable else { return (nil, 0) }
        guard let plan else {
            stateLock.lock()
            frameCounter += 1
            let tex = latestTexture
            stateLock.unlock()
            return (tex, 0)
        }

        let loaded = try ensureLoaded()
        guard let inputArr = gpuInputArray else {
            cancelPrePassDepth()
            return try estimateDepth(sourcePixelBuffer: fallbackSourcePB, device: device, updateInterval: updateInterval)
        }

        stateLock.lock()
        frameCounter += 1
        stateLock.unlock()

        if plan.runSync {
            let start = CFAbsoluteTimeGetCurrent()
            let provider = try MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(multiArray: inputArr)])
            let pred = try loaded.prediction(from: provider)
            guard let outFeature = pred.featureValue(for: outputName) else {
                throw VideoEngineError.modelInferenceFailed("Missing depth output '\(outputName)'")
            }
            let slot = nextSlot
            let tex: MTLTexture
            if let arr = outFeature.multiArrayValue {
                tex = try uploadNormalizedDepth(arr, destination: &outputTextureRing[slot], device: device)
            } else if let pb = outFeature.imageBufferValue {
                tex = try PixelBufferConvert.copySingleChannelToTexture(pb, cachedTexture: &outputTextureRing[slot], device: device)
            } else {
                throw VideoEngineError.modelInferenceFailed("Unsupported depth output feature type")
            }
            nextSlot ^= 1
            stateLock.lock()
            latestTexture = tex
            depthBusy = false
            stateLock.unlock()
            return (tex, (CFAbsoluteTimeGetCurrent() - start) * 1000.0)
        } else {
            let boxLoaded = UncheckedSendable(value: loaded)
            let boxInput = UncheckedSendable(value: inputArr)
            let boxDevice = UncheckedSendable(value: device)
            let keyIn = inputName
            let keyOut = outputName
            depthQueue.async { [weak self] in
                defer {
                    self?.stateLock.lock()
                    self?.depthBusy = false
                    self?.stateLock.unlock()
                }
                guard let self else { return }
                guard let provider = try? MLDictionaryFeatureProvider(dictionary: [keyIn: MLFeatureValue(multiArray: boxInput.value)]),
                      let pred = try? boxLoaded.value.prediction(from: provider),
                      let outFeature = pred.featureValue(for: keyOut) else {
                    return
                }
                let slot = self.nextSlot
                let tex: MTLTexture?
                if let arr = outFeature.multiArrayValue {
                    tex = try? self.uploadNormalizedDepth(arr, destination: &self.outputTextureRing[slot], device: boxDevice.value)
                } else if let pb = outFeature.imageBufferValue {
                    tex = try? PixelBufferConvert.copySingleChannelToTexture(pb, cachedTexture: &self.outputTextureRing[slot], device: boxDevice.value)
                } else {
                    tex = nil
                }
                if let tex {
                    self.nextSlot ^= 1
                    self.stateLock.lock()
                    self.latestTexture = tex
                    self.stateLock.unlock()
                }
            }
            stateLock.lock()
            let current = latestTexture
            stateLock.unlock()
            return (current, 0)
        }
    }

    public func estimateDepth(
        sourcePixelBuffer: CVPixelBuffer,
        device: MTLDevice,
        updateInterval: Int = 3
    ) throws -> (texture: MTLTexture?, elapsedMs: Double) {
        guard isAvailable else { return (nil, 0) }
        let interval = max(1, updateInterval)
        if let existing = cachedTexture, frameCounter % interval != 0 {
            frameCounter += 1
            return (existing, 0)
        }
        frameCounter += 1

        let start = CFAbsoluteTimeGetCurrent()
        let loaded = try ensureLoaded()

        let featureValue: MLFeatureValue
        if inputIsImage {
            let resized = try PixelBufferConvert.resizeToBGRA(
                sourcePixelBuffer,
                width: inputWidth,
                height: inputHeight
            )
            featureValue = MLFeatureValue(pixelBuffer: resized)
        } else {
            let arr = try fillInputArray(from: sourcePixelBuffer)
            featureValue = MLFeatureValue(multiArray: arr)
        }

        let provider = try MLDictionaryFeatureProvider(dictionary: [inputName: featureValue])
        let pred = try loaded.prediction(from: provider)
        guard let outFeature = pred.featureValue(for: outputName) else {
            throw VideoEngineError.modelInferenceFailed("Missing depth output '\(outputName)'")
        }

        let tex: MTLTexture
        if let arr = outFeature.multiArrayValue {
            tex = try uploadNormalizedDepth(arr, destination: &cachedTexture, device: device)
        } else if let pb = outFeature.imageBufferValue {
            tex = try PixelBufferConvert.copySingleChannelToTexture(pb, cachedTexture: &cachedTexture, device: device)
        } else {
            throw VideoEngineError.modelInferenceFailed("Unsupported depth output feature type")
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        return (tex, elapsedMs)
    }

    private func fillInputArray(from pb: CVPixelBuffer) throws -> MLMultiArray {
        let w = inputWidth
        let h = inputHeight
        let shape: [NSNumber] = inputIsNHWC ? [1, NSNumber(value: h), NSNumber(value: w), 3] : [1, 3, NSNumber(value: h), NSNumber(value: w)]
        let arr: MLMultiArray
        if let ex = reusableArray, ex.shape == shape, ex.dataType == inputDataType {
            arr = ex
        } else {
            arr = try MLMultiArray(shape: shape, dataType: inputDataType)
            reusableArray = arr
        }

        if cachedRGBBytes.count != w * h * 4 {
            cachedRGBBytes = [UInt8](repeating: 0, count: w * h * 4)
        }
        try PixelBufferConvert.fillScaledRGBA(from: pb, dstWidth: w, dstHeight: h, dstRGBA: &cachedRGBBytes)

        // DepthAnythingV2_Small_392x224.mlmodelc bakes ImageNet normalization inside the model;
        // feed RGB [0...1] directly.
        let planeCount = w * h
        let s1 = arr.strides[1].intValue
        let s2 = arr.strides[2].intValue
        let s3 = arr.strides[3].intValue
        let inv255: Float = 1.0 / 255.0

        if inputDataType == .float16 {
            let dst = arr.dataPointer.assumingMemoryBound(to: UInt16.self)
            for y in 0..<h {
                for x in 0..<w {
                    let p = (y * w + x) * 4
                    for c in 0..<3 {
                        let v = Float(cachedRGBBytes[p + c]) * inv255
                        let idx = inputIsNHWC ? (y * s1 + x * s2 + c * s3) : (c * s1 + y * s2 + x * s3)
                        dst[idx] = Float16(v).bitPattern
                    }
                }
            }
        } else {
            let dst = arr.dataPointer.assumingMemoryBound(to: Float.self)
            if !inputIsNHWC && s3 == 1 && s2 == w && s1 == planeCount {
                var planar = [UInt8](repeating: 0, count: planeCount * 3)
                for i in 0..<planeCount {
                    let p = i * 4
                    planar[i] = cachedRGBBytes[p]
                    planar[planeCount + i] = cachedRGBBytes[p + 1]
                    planar[planeCount * 2 + i] = cachedRGBBytes[p + 2]
                }
                planar.withUnsafeBufferPointer { buf in
                    vDSP_vfltu8(buf.baseAddress!, 1, dst, 1, vDSP_Length(planeCount * 3))
                }
                var scale = inv255
                vDSP_vsmul(dst, 1, &scale, dst, 1, vDSP_Length(planeCount * 3))
            } else {
                for y in 0..<h {
                    for x in 0..<w {
                        let p = (y * w + x) * 4
                        for c in 0..<3 {
                            let v = Float(cachedRGBBytes[p + c]) * inv255
                            let idx = inputIsNHWC ? (y * s1 + x * s2 + c * s3) : (c * s1 + y * s2 + x * s3)
                            dst[idx] = v
                        }
                    }
                }
            }
        }
        return arr
    }

    private func uploadNormalizedDepth(_ arr: MLMultiArray, destination: inout MTLTexture?, device: MTLDevice) throws -> MTLTexture {
        let shape = arr.shape.map(\.intValue)
        let strides = arr.strides.map(\.intValue)
        let h: Int
        let w: Int
        let sy: Int
        let sx: Int
        if shape.count == 4 {
            if shape[1] == 1 {
                h = shape[2]; w = shape[3]; sy = strides[2]; sx = strides[3]
            } else {
                h = shape[1]; w = shape[2]; sy = strides[1]; sx = strides[2]
            }
        } else if shape.count == 3 {
            if shape[0] == 1 {
                h = shape[1]; w = shape[2]; sy = strides[1]; sx = strides[2]
            } else {
                h = shape[0]; w = shape[1]; sy = strides[0]; sx = strides[1]
            }
        } else if shape.count == 2 {
            h = shape[0]; w = shape[1]; sy = strides[0]; sx = strides[1]
        } else {
            throw VideoEngineError.modelInferenceFailed("Unexpected depth shape \(shape)")
        }

        if reusableRawDepth.count != w * h {
            reusableRawDepth = [Float](repeating: 0, count: w * h)
        }
        var minV: Float = .greatestFiniteMagnitude
        var maxV: Float = -.greatestFiniteMagnitude

        switch arr.dataType {
        case .float16:
            let p = arr.dataPointer.assumingMemoryBound(to: UInt16.self)
            for y in 0..<h {
                for x in 0..<w {
                    let v = Float(Float16(bitPattern: p[y * sy + x * sx]))
                    reusableRawDepth[y * w + x] = v
                    if v.isFinite { minV = min(minV, v); maxV = max(maxV, v) }
                }
            }
        case .float32:
            let p = arr.dataPointer.assumingMemoryBound(to: Float.self)
            for y in 0..<h {
                for x in 0..<w {
                    let v = p[y * sy + x * sx]
                    reusableRawDepth[y * w + x] = v
                    if v.isFinite { minV = min(minV, v); maxV = max(maxV, v) }
                }
            }
        default:
            throw VideoEngineError.modelInferenceFailed("Unsupported depth dtype \(arr.dataType.rawValue)")
        }

        // Percentile range (2nd..98th) with EMA smoothing avoids bokeh pumping on outlier pixels
        var finiteVals: [Float] = []
        finiteVals.reserveCapacity(reusableRawDepth.count / 4)
        for i in stride(from: 0, to: reusableRawDepth.count, by: 4) where reusableRawDepth[i].isFinite {
            finiteVals.append(reusableRawDepth[i])
        }
        if !finiteVals.isEmpty {
            finiteVals.sort()
            let loIdx = max(0, min(finiteVals.count - 1, Int(Float(finiteVals.count - 1) * 0.02)))
            let hiIdx = max(loIdx, min(finiteVals.count - 1, Int(Float(finiteVals.count - 1) * 0.98)))
            minV = finiteVals[loIdx]
            maxV = finiteVals[hiIdx]
        }

        if !hasStats {
            runningMin = minV
            runningMax = maxV
            hasStats = true
        } else {
            runningMin = runningMin * 0.8 + minV * 0.2
            runningMax = runningMax * 0.8 + maxV * 0.2
        }
        let span = max(1e-5, runningMax - runningMin)
        if reusableDepthF16.count != w * h {
            reusableDepthF16 = [UInt16](repeating: 0, count: w * h)
        }
        for i in 0..<reusableRawDepth.count {
            let n = max(0, min(1, (reusableRawDepth[i] - runningMin) / span))
            reusableDepthF16[i] = Float16(n).bitPattern
        }

        let tex: MTLTexture
        if let existing = destination, existing.width == w, existing.height == h, existing.pixelFormat == .r16Float {
            tex = existing
        } else {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: w, height: h, mipmapped: false)
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            guard let created = device.makeTexture(descriptor: desc) else {
                throw VideoEngineError.textureCreationFailed("Depth texture \(w)x\(h)")
            }
            destination = created
            tex = created
        }

        reusableDepthF16.withUnsafeBytes { buf in
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: buf.baseAddress!, bytesPerRow: w * 2)
        }
        return tex
    }
}

// MARK: - Face Mask Generator (Skin Retouch)

/// Generates a soft face-oval `r8Unorm` mask excluding eyes, eyebrows, and lips using Vision landmarks.
public final class FaceMaskGenerator {
    private var cachedTexture: MTLTexture?
    private var frameCounter: Int = 0
    private let maskWidth: Int = 320
    private let maskHeight: Int = 180

    public init() {}

    public func reset() {
        frameCounter = 0
        cachedTexture = nil
    }

    public func generateMask(
        sourcePixelBuffer: CVPixelBuffer,
        device: MTLDevice,
        updateInterval: Int = 3
    ) -> MTLTexture? {
        let interval = max(1, updateInterval)
        if let cached = cachedTexture, frameCounter % interval != 0 {
            frameCounter += 1
            return cached
        }
        frameCounter += 1

        let req = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: sourcePixelBuffer, options: [:])
        guard (try? handler.perform([req])) != nil,
              let observations = req.results,
              !observations.isEmpty else {
            cachedTexture = nil
            return nil
        }

        let w = maskWidth
        let h = maskHeight
        var pixels = [UInt8](repeating: 0, count: w * h)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return cachedTexture
        }

        ctx.setFillColor(gray: 0.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        for face in observations {
            guard let landmarks = face.landmarks else { continue }
            let bbox = face.boundingBox

            func toCanvas(_ region: VNFaceLandmarkRegion2D) -> [CGPoint] {
                let pts = region.normalizedPoints
                return pts.map { p in
                    CGPoint(
                        x: (bbox.origin.x + p.x * bbox.size.width) * CGFloat(w),
                        y: (bbox.origin.y + p.y * bbox.size.height) * CGFloat(h)
                    )
                }
            }

            // Fill face oval from faceContour closed over forehead
            if let contour = landmarks.faceContour, contour.pointCount >= 3 {
                let pts = toCanvas(contour)
                ctx.saveGState()
                ctx.beginPath()
                ctx.move(to: pts[0])
                for pt in pts.dropFirst() {
                    ctx.addLine(to: pt)
                }
                // Lift forehead arc above the eyebrow line
                let topY = min(CGFloat(h), (bbox.origin.y + bbox.size.height * 1.02) * CGFloat(h))
                let midX = (bbox.origin.x + bbox.size.width * 0.5) * CGFloat(w)
                ctx.addQuadCurve(to: pts[0], control: CGPoint(x: midX, y: topY))
                ctx.closePath()
                ctx.setFillColor(gray: 1.0, alpha: 1.0)
                ctx.fillPath()
                ctx.restoreGState()
            } else {
                // Fallback soft oval from boundingBox
                let rect = CGRect(
                    x: bbox.origin.x * CGFloat(w),
                    y: bbox.origin.y * CGFloat(h),
                    width: bbox.size.width * CGFloat(w),
                    height: bbox.size.height * CGFloat(h)
                )
                ctx.setFillColor(gray: 1.0, alpha: 1.0)
                ctx.fillEllipse(in: rect)
            }

            // Exclude eyes, eyebrows, and lips
            let exclusions: [VNFaceLandmarkRegion2D?] = [
                landmarks.leftEye,
                landmarks.rightEye,
                landmarks.leftEyebrow,
                landmarks.rightEyebrow,
                landmarks.outerLips,
                landmarks.innerLips,
            ]
            ctx.setFillColor(gray: 0.0, alpha: 1.0)
            for maybeRegion in exclusions {
                guard let region = maybeRegion, region.pointCount >= 3 else { continue }
                let pts = toCanvas(region)
                let minX = pts.map(\.x).min() ?? 0
                let maxX = pts.map(\.x).max() ?? 0
                let minY = pts.map(\.y).min() ?? 0
                let maxY = pts.map(\.y).max() ?? 0
                let padX = max(2.0, (maxX - minX) * 0.22)
                let padY = max(2.0, (maxY - minY) * 0.35)
                let padRect = CGRect(x: minX - padX, y: minY - padY, width: (maxX - minX) + padX * 2, height: (maxY - minY) + padY * 2)
                ctx.fillEllipse(in: padRect)
            }
        }

        // Fast box-blur feathering on the 8-bit mask
        var feathered = [UInt8](repeating: 0, count: w * h)
        pixels.withUnsafeMutableBufferPointer { srcBuf in
            feathered.withUnsafeMutableBufferPointer { dstBuf in
                var srcImg = vImage_Buffer(data: srcBuf.baseAddress!, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                var dstImg = vImage_Buffer(data: dstBuf.baseAddress!, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                vImageBoxConvolve_Planar8(&srcImg, &dstImg, nil, 0, 0, 7, 7, 0, vImage_Flags(kvImageEdgeExtend))
            }
        }

        let tex: MTLTexture
        if let existing = cachedTexture, existing.width == w, existing.height == h {
            tex = existing
        } else {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: w, height: h, mipmapped: false)
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            guard let created = device.makeTexture(descriptor: desc) else { return nil }
            cachedTexture = created
            tex = created
        }

        feathered.withUnsafeBytes { buf in
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: buf.baseAddress!, bytesPerRow: w)
        }
        return tex
    }
}

// MARK: - PixelBuffer Conversion Helpers

enum PixelBufferConvert {
    static func copySingleChannelToTexture(
        _ pixelBuffer: CVPixelBuffer,
        cachedTexture: inout MTLTexture?,
        device: MTLDevice
    ) throws -> MTLTexture {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            throw VideoEngineError.modelInferenceFailed("Alpha CVPixelBuffer has nil base address")
        }

        switch fmt {
        case kCVPixelFormatType_OneComponent8:
            let tex = try ensureTexture(cached: &cachedTexture, width: w, height: h, format: .r8Unorm, device: device)
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: bpr)
            return tex
        case kCVPixelFormatType_OneComponent32Float:
            let tex = try ensureTexture(cached: &cachedTexture, width: w, height: h, format: .r16Float, device: device)
            var outF16 = [UInt16](repeating: 0, count: w * h)
            outF16.withUnsafeMutableBufferPointer { dstBuf in
                var srcImg = vImage_Buffer(
                    data: base,
                    height: vImagePixelCount(h),
                    width: vImagePixelCount(w),
                    rowBytes: bpr
                )
                var dstImg = vImage_Buffer(
                    data: dstBuf.baseAddress!,
                    height: vImagePixelCount(h),
                    width: vImagePixelCount(w),
                    rowBytes: w * MemoryLayout<UInt16>.stride
                )
                vImageConvert_PlanarFtoPlanar16F(&srcImg, &dstImg, vImage_Flags(kvImageNoFlags))
            }
            outF16.withUnsafeBytes { buf in
                tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: buf.baseAddress!, bytesPerRow: w * 2)
            }
            return tex
        case kCVPixelFormatType_OneComponent16Half:
            let tex = try ensureTexture(cached: &cachedTexture, width: w, height: h, format: .r16Float, device: device)
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: bpr)
            return tex
        default:
            throw VideoEngineError.unsupportedPixelFormat(fmt)
        }
    }

    private static func ensureTexture(
        cached: inout MTLTexture?,
        width: Int,
        height: Int,
        format: MTLPixelFormat,
        device: MTLDevice
    ) throws -> MTLTexture {
        if let ex = cached, ex.width == width, ex.height == height, ex.pixelFormat == format {
            return ex
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let created = device.makeTexture(descriptor: desc) else {
            throw VideoEngineError.textureCreationFailed("Single-channel alpha texture \(width)x\(height)")
        }
        cached = created
        return created
    }

    static func resizeToBGRA(_ source: CVPixelBuffer, width: Int, height: Int) throws -> CVPixelBuffer {
        var outPB: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &outPB
        )
        guard status == kCVReturnSuccess, let dst = outPB else {
            throw VideoEngineError.modelInferenceFailed("Failed to allocate resize CVPixelBuffer (\(status))")
        }

        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        try fillScaledRGBA(from: source, dstWidth: width, dstHeight: height, dstRGBA: &rgba)

        CVPixelBufferLockBaseAddress(dst, [])
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }
        let bpr = CVPixelBufferGetBytesPerRow(dst)
        guard let base = CVPixelBufferGetBaseAddress(dst) else {
            throw VideoEngineError.modelInferenceFailed("Nil base address on resize buffer")
        }
        let dstPtr = base.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            let srcRow = y * width * 4
            let dstRow = dstPtr.advanced(by: y * bpr)
            for x in 0..<width {
                let p = srcRow + x * 4
                dstRow[x * 4] = rgba[p + 2]
                dstRow[x * 4 + 1] = rgba[p + 1]
                dstRow[x * 4 + 2] = rgba[p]
                dstRow[x * 4 + 3] = 255
            }
        }
        return dst
    }

    static func fillScaledRGBA(
        from source: CVPixelBuffer,
        dstWidth: Int,
        dstHeight: Int,
        dstRGBA: inout [UInt8]
    ) throws {
        CVPixelBufferLockBaseAddress(source, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }

        let srcW = CVPixelBufferGetWidth(source)
        let srcH = CVPixelBufferGetHeight(source)
        let fmt = CVPixelBufferGetPixelFormatType(source)

        if fmt == kCVPixelFormatType_32BGRA {
            guard let base = CVPixelBufferGetBaseAddress(source) else {
                throw VideoEngineError.modelInferenceFailed("Source BGRA base address is nil")
            }
            let srcBPR = CVPixelBufferGetBytesPerRow(source)
            var srcBuf = vImage_Buffer(
                data: base,
                height: vImagePixelCount(srcH),
                width: vImagePixelCount(srcW),
                rowBytes: srcBPR
            )
            dstRGBA.withUnsafeMutableBufferPointer { dstPtr in
                var dstBuf = vImage_Buffer(
                    data: dstPtr.baseAddress!,
                    height: vImagePixelCount(dstHeight),
                    width: vImagePixelCount(dstWidth),
                    rowBytes: dstWidth * 4
                )
                vImageScale_ARGB8888(&srcBuf, &dstBuf, nil, vImage_Flags(kvImageNoFlags))
                // Permute BGRA -> RGBA in place
                let map: [UInt8] = [2, 1, 0, 3]
                vImagePermuteChannels_ARGB8888(&dstBuf, &dstBuf, map, vImage_Flags(kvImageNoFlags))
            }
            return
        }

        // Convert YCbCr (420v / 2vuy) on CPU via bilinear/nearest sampling for model input
        if fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
            guard let yBase = CVPixelBufferGetBaseAddressOfPlane(source, 0),
                  let uvBase = CVPixelBufferGetBaseAddressOfPlane(source, 1) else {
                throw VideoEngineError.modelInferenceFailed("420v plane base address nil")
            }
            let yBPR = CVPixelBufferGetBytesPerRowOfPlane(source, 0)
            let uvBPR = CVPixelBufferGetBytesPerRowOfPlane(source, 1)
            let yPtr = yBase.assumingMemoryBound(to: UInt8.self)
            let uvPtr = uvBase.assumingMemoryBound(to: UInt8.self)
            let fullRange = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
            for y in 0..<dstHeight {
                let sy = min(srcH - 1, (y * srcH) / dstHeight)
                let uvy = sy >> 1
                for x in 0..<dstWidth {
                    let sx = min(srcW - 1, (x * srcW) / dstWidth)
                    let uvx = sx >> 1
                    let yRaw = Float(yPtr[sy * yBPR + sx])
                    let cbRaw = Float(uvPtr[uvy * uvBPR + uvx * 2])
                    let crRaw = Float(uvPtr[uvy * uvBPR + uvx * 2 + 1])
                    let (r, g, b) = ycbcrBT709ToU8(yRaw: yRaw, cbRaw: cbRaw, crRaw: crRaw, fullRange: fullRange)
                    let p = (y * dstWidth + x) * 4
                    dstRGBA[p] = r; dstRGBA[p + 1] = g; dstRGBA[p + 2] = b; dstRGBA[p + 3] = 255
                }
            }
            return
        }

        if fmt == kCVPixelFormatType_422YpCbCr8 {
            guard let base = CVPixelBufferGetBaseAddress(source) else {
                throw VideoEngineError.modelInferenceFailed("2vuy base address nil")
            }
            let bpr = CVPixelBufferGetBytesPerRow(source)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            for y in 0..<dstHeight {
                let sy = min(srcH - 1, (y * srcH) / dstHeight)
                let row = ptr.advanced(by: sy * bpr)
                for x in 0..<dstWidth {
                    let sx = min(srcW - 1, (x * srcW) / dstWidth)
                    let pair = (sx >> 1) * 4
                    let cbRaw = Float(row[pair])
                    let yRaw = Float(row[pair + ((sx & 1) == 0 ? 1 : 3)])
                    let crRaw = Float(row[pair + 2])
                    let (r, g, b) = ycbcrBT709ToU8(yRaw: yRaw, cbRaw: cbRaw, crRaw: crRaw, fullRange: false)
                    let p = (y * dstWidth + x) * 4
                    dstRGBA[p] = r; dstRGBA[p + 1] = g; dstRGBA[p + 2] = b; dstRGBA[p + 3] = 255
                }
            }
            return
        }

        throw VideoEngineError.unsupportedPixelFormat(fmt)
    }

    private static func ycbcrBT709ToU8(yRaw: Float, cbRaw: Float, crRaw: Float, fullRange: Bool) -> (UInt8, UInt8, UInt8) {
        let y: Float
        let cb: Float
        let cr: Float
        if fullRange {
            y = yRaw / 255.0
            cb = (cbRaw - 128.0) / 255.0
            cr = (crRaw - 128.0) / 255.0
        } else {
            y = (yRaw - 16.0) / 219.0
            cb = (cbRaw - 128.0) / 224.0
            cr = (crRaw - 128.0) / 224.0
        }
        let r = max(0, min(1, y + 1.5748 * cr))
        let g = max(0, min(1, y - 0.187324 * cb - 0.468124 * cr))
        let b = max(0, min(1, y + 1.8556 * cb))
        return (UInt8(r * 255.0 + 0.5), UInt8(g * 255.0 + 0.5), UInt8(b * 255.0 + 0.5))
    }
}
