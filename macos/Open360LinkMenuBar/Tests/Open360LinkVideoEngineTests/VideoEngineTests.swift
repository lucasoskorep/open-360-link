import CoreMedia
import CoreVideo
import Foundation
import Metal
import XCTest
@testable import Open360LinkVideoEngine

final class VideoEngineTests: XCTestCase {
    private func makePipeline() throws -> MetalVideoPipeline {
        try MetalVideoPipeline()
    }

    // MARK: - 1. Shader compilation & BT.709 color conversion

    func testMetalShadersCompileAndBT709ConversionsMatchReference() throws {
        let pipeline = try makePipeline()
        let width = 64
        let height = 64

        // Reference RGB patches (left: neutral gray, top-right: red, bottom-right: blue)
        // Video-range BT.709 YCbCr for pure white (1,1,1): Y=235, Cb=128, Cr=128
        // For pure black (0,0,0): Y=16, Cb=128, Cr=128
        // For saturated red (1,0,0): Y=63, Cb=102, Cr=240
        // For saturated blue (0,0,1): Y=32, Cb=240, Cr=118
        let samples: [(y: UInt8, cb: UInt8, cr: UInt8, expected: SIMD3<Float>)] = [
            (235, 128, 128, SIMD3<Float>(1, 1, 1)),
            (16, 128, 128, SIMD3<Float>(0, 0, 0)),
            (63, 102, 240, SIMD3<Float>(1, 0, 0)),
            (32, 240, 118, SIMD3<Float>(0, 0, 1)),
        ]

        // Test 420v bi-planar BT.709
        var pb420: CVPixelBuffer?
        let status420 = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey as String: [:], kCVPixelBufferMetalCompatibilityKey as String: true] as CFDictionary,
            &pb420
        )
        XCTAssertEqual(status420, kCVReturnSuccess)
        let buf420 = try XCTUnwrap(pb420)
        CVPixelBufferLockBaseAddress(buf420, [])
        let yPtr = CVPixelBufferGetBaseAddressOfPlane(buf420, 0)!.assumingMemoryBound(to: UInt8.self)
        let yBPR = CVPixelBufferGetBytesPerRowOfPlane(buf420, 0)
        let uvPtr = CVPixelBufferGetBaseAddressOfPlane(buf420, 1)!.assumingMemoryBound(to: UInt8.self)
        let uvBPR = CVPixelBufferGetBytesPerRowOfPlane(buf420, 1)
        for y in 0..<height {
            for x in 0..<width {
                let q = (y < height / 2 ? 0 : 2) + (x < width / 2 ? 0 : 1)
                yPtr[y * yBPR + x] = samples[q].y
                if y % 2 == 0 && x % 2 == 0 {
                    uvPtr[(y / 2) * uvBPR + x] = samples[q].cb
                    uvPtr[(y / 2) * uvBPR + x + 1] = samples[q].cr
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buf420, [])

        let tex420 = try pipeline.convertToRGBATexture(buf420)
        let rgb420 = QualityMetrics.extractRGB(from: tex420)
        let samplePoints = [(16, 16), (48, 16), (16, 48), (48, 48)]
        for (idx, pt) in samplePoints.enumerated() {
            let p = (pt.1 * width + pt.0) * 3
            let exp = samples[idx].expected
            XCTAssertEqual(rgb420[p], exp.x, accuracy: 0.03, "420v R mismatch quad \(idx)")
            XCTAssertEqual(rgb420[p + 1], exp.y, accuracy: 0.03, "420v G mismatch quad \(idx)")
            XCTAssertEqual(rgb420[p + 2], exp.z, accuracy: 0.03, "420v B mismatch quad \(idx)")
        }

        // Test 2vuy packed UYVY BT.709
        var pb2vuy: CVPixelBuffer?
        let status2vuy = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_422YpCbCr8,
            [kCVPixelBufferIOSurfacePropertiesKey as String: [:], kCVPixelBufferMetalCompatibilityKey as String: true] as CFDictionary,
            &pb2vuy
        )
        XCTAssertEqual(status2vuy, kCVReturnSuccess)
        let buf2vuy = try XCTUnwrap(pb2vuy)
        CVPixelBufferLockBaseAddress(buf2vuy, [])
        let uyvyPtr = CVPixelBufferGetBaseAddress(buf2vuy)!.assumingMemoryBound(to: UInt8.self)
        let uyvyBPR = CVPixelBufferGetBytesPerRow(buf2vuy)
        for y in 0..<height {
            let row = uyvyPtr.advanced(by: y * uyvyBPR)
            for pair in 0..<(width / 2) {
                let x = pair * 2
                let q = (y < height / 2 ? 0 : 2) + (x < width / 2 ? 0 : 1)
                row[pair * 4] = samples[q].cb
                row[pair * 4 + 1] = samples[q].y
                row[pair * 4 + 2] = samples[q].cr
                row[pair * 4 + 3] = samples[q].y
            }
        }
        CVPixelBufferUnlockBaseAddress(buf2vuy, [])

        let tex2vuy = try pipeline.convertToRGBATexture(buf2vuy)
        let rgb2vuy = QualityMetrics.extractRGB(from: tex2vuy)
        for (idx, pt) in samplePoints.enumerated() {
            let p = (pt.1 * width + pt.0) * 3
            let exp = samples[idx].expected
            XCTAssertEqual(rgb2vuy[p], exp.x, accuracy: 0.03, "2vuy R mismatch quad \(idx)")
            XCTAssertEqual(rgb2vuy[p + 1], exp.y, accuracy: 0.03, "2vuy G mismatch quad \(idx)")
            XCTAssertEqual(rgb2vuy[p + 2], exp.z, accuracy: 0.03, "2vuy B mismatch quad \(idx)")
        }
    }

    // MARK: - 2. Guided filter + Temporal EMA + Spill decontamination

    func testEdgeRefinementAndSpillDecontaminationReduceHaloAndFlicker() throws {
        let pipeline = try makePipeline()
        let w = 96
        let h = 96
        let trueFG = SIMD3<Float>(0.22, 0.14, 0.10) // dark warm brown hair
        let roomSpill = SIMD3<Float>(0.10, 0.90, 0.20) // bright green spill background
        let newBG = SIMD3<Float>(0.15, 0.20, 0.30)

        var rgbBytes = [UInt16](repeating: 0, count: w * h * 4)
        var alpha1 = [UInt16](repeating: 0, count: w * h)
        var alpha2 = [UInt16](repeating: 0, count: w * h)
        var alphaMask = [Float](repeating: 0, count: w * h)
        var expFG = [Float](repeating: 0, count: w * h * 3)
        var expBG = [Float](repeating: 0, count: w * h * 3)
        var naiveComp = [Float](repeating: 0, count: w * h * 3)
        let oneF16 = Float16(1.0).bitPattern

        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                let dist = hypot(Float(x - w / 2), Float(y - h / 2))
                // Soft transition zone radius 22..30
                let a = max(0, min(1, (30.0 - dist) / 8.0))
                alphaMask[i] = a

                // Simulate spilled foreground fringe (observed = alpha * fg + (1 - alpha) * roomSpill)
                let obs = trueFG * a + roomSpill * (1.0 - a)
                rgbBytes[i * 4] = Float16(obs.x).bitPattern
                rgbBytes[i * 4 + 1] = Float16(obs.y).bitPattern
                rgbBytes[i * 4 + 2] = Float16(obs.z).bitPattern
                rgbBytes[i * 4 + 3] = oneF16

                // Inject slight alpha flicker in frame 2 to validate EMA damping
                let jitter: Float = ((x + y) % 2 == 0) ? 0.08 : -0.08
                let a1 = (a > 0.05 && a < 0.95) ? max(0, min(1, a + jitter)) : a
                let a2 = (a > 0.05 && a < 0.95) ? max(0, min(1, a - jitter)) : a
                alpha1[i] = Float16(a1).bitPattern
                alpha2[i] = Float16(a2).bitPattern

                expFG[i * 3] = trueFG.x
                expFG[i * 3 + 1] = trueFG.y
                expFG[i * 3 + 2] = trueFG.z
                expBG[i * 3] = newBG.x
                expBG[i * 3 + 1] = newBG.y
                expBG[i * 3 + 2] = newBG.z

                // Naive composite uses un-decontaminated observed pixel
                let nc = obs * a + newBG * (1.0 - a)
                naiveComp[i * 3] = nc.x
                naiveComp[i * 3 + 1] = nc.y
                naiveComp[i * 3 + 2] = nc.z
            }
        }

        let rgbDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        rgbDesc.usage = [.shaderRead, .shaderWrite]
        rgbDesc.storageMode = .shared
        let rgbTex = pipeline.device.makeTexture(descriptor: rgbDesc)!
        rgbBytes.withUnsafeBytes { rgbTex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 8) }

        let aDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: w, height: h, mipmapped: false)
        aDesc.usage = [.shaderRead, .shaderWrite]
        aDesc.storageMode = .shared
        let aTex1 = pipeline.device.makeTexture(descriptor: aDesc)!
        let aTex2 = pipeline.device.makeTexture(descriptor: aDesc)!
        alpha1.withUnsafeBytes { aTex1.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 2) }
        alpha2.withUnsafeBytes { aTex2.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 2) }

        let frame1 = try pipeline.refineEdgeAndDecontaminate(
            rgb: rgbTex,
            rawAlpha: aTex1,
            guidedKernelDiameter: 7,
            guidedEpsilon: 0.002,
            enableEMA: false,
            spillStrength: 1.0
        )
        let frame2 = try pipeline.refineEdgeAndDecontaminate(
            rgb: rgbTex,
            rawAlpha: aTex2,
            previousAlpha: frame1.alpha,
            previousRGB: rgbTex,
            guidedKernelDiameter: 7,
            guidedEpsilon: 0.002,
            enableEMA: true,
            spillStrength: 1.0
        )

        let decontamRGB = QualityMetrics.extractRGB(from: frame2.fg)
        var refinedComp = [Float](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            let a = alphaMask[i]
            refinedComp[i * 3] = decontamRGB[i * 3] * a + newBG.x * (1.0 - a)
            refinedComp[i * 3 + 1] = decontamRGB[i * 3 + 1] * a + newBG.y * (1.0 - a)
            refinedComp[i * 3 + 2] = decontamRGB[i * 3 + 2] * a + newBG.z * (1.0 - a)
        }

        let naiveHalo = QualityMetrics.foregroundHaloBleed(compositeRGB: naiveComp, expectedFGRGB: expFG, expectedBGRGB: expBG, alphaMask: alphaMask)
        let refinedHalo = QualityMetrics.foregroundHaloBleed(compositeRGB: refinedComp, expectedFGRGB: expFG, expectedBGRGB: expBG, alphaMask: alphaMask)
        XCTAssertLessThan(refinedHalo, naiveHalo * 0.5, "Spill decontamination + guided filter must cut fringe halo dramatically (naive=\(naiveHalo), refined=\(refinedHalo))")

        // Verify EMA reduces flicker between alternating raw frames
        let rawFlicker = QualityMetrics.alphaTemporalFlicker(
            previousAlpha: QualityMetrics.extractSingleChannel(from: aTex1),
            currentAlpha: QualityMetrics.extractSingleChannel(from: aTex2)
        )
        let emaFlicker = QualityMetrics.alphaTemporalFlicker(
            previousAlpha: QualityMetrics.extractSingleChannel(from: frame1.alpha),
            currentAlpha: QualityMetrics.extractSingleChannel(from: frame2.alpha)
        )
        XCTAssertLessThan(emaFlicker, rawFlicker * 0.5, "EMA must suppress static-frame flicker (raw=\(rawFlicker), ema=\(emaFlicker))")
    }

    // MARK: - 3. Foreground-masked blur produces zero subject color bleed

    func testForegroundMaskedBlurHasZeroSubjectColorBleed() throws {
        let pipeline = try makePipeline()
        let w = 96
        let h = 96
        let fgColor = SIMD3<Float>(1.0, 0.0, 0.0) // vivid red subject
        let bgColor = SIMD3<Float>(0.15, 0.35, 0.70) // uniform blue background

        var rgba = [UInt16](repeating: 0, count: w * h * 4)
        var alpha = [UInt16](repeating: 0, count: w * h)
        var alphaMask = [Float](repeating: 0, count: w * h)
        var cleanBG = [Float](repeating: 0, count: w * h * 3)
        let oneF16 = Float16(1.0).bitPattern
        let zeroF16 = Float16(0.0).bitPattern

        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                let inside = hypot(Float(x - w / 2), Float(y - h / 2)) < 22.0
                let c = inside ? fgColor : bgColor
                rgba[i * 4] = Float16(c.x).bitPattern
                rgba[i * 4 + 1] = Float16(c.y).bitPattern
                rgba[i * 4 + 2] = Float16(c.z).bitPattern
                rgba[i * 4 + 3] = oneF16
                alpha[i] = inside ? oneF16 : zeroF16
                alphaMask[i] = inside ? 1.0 : 0.0
                cleanBG[i * 3] = bgColor.x
                cleanBG[i * 3 + 1] = bgColor.y
                cleanBG[i * 3 + 2] = bgColor.z
            }
        }

        let srcDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        srcDesc.usage = [.shaderRead]
        srcDesc.storageMode = .shared
        let srcTex = pipeline.device.makeTexture(descriptor: srcDesc)!
        rgba.withUnsafeBytes { srcTex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 8) }

        let aDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: w, height: h, mipmapped: false)
        aDesc.usage = [.shaderRead]
        aDesc.storageMode = .shared
        let aTex = pipeline.device.makeTexture(descriptor: aDesc)!
        alpha.withUnsafeBytes { aTex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 2) }

        let blurred = try pipeline.runForegroundMaskedBlur(source: srcTex, alpha: aTex, radius: 14, sigma: 6.0)
        let blurredRGB = QualityMetrics.extractRGB(from: blurred)
        let bleed = QualityMetrics.backgroundColorBleed(
            blurredRGB: blurredRGB,
            cleanBackgroundRGB: cleanBG,
            alphaMask: alphaMask,
            width: w,
            height: h,
            ringRadius: 10
        )
        XCTAssertLessThan(bleed, 0.002, "Foreground-masked blur must produce zero subject color bleed (got \(bleed))")
    }

    // MARK: - 4. Cube LUT parser & built-in LUT textures

    func testCubeLUTParserAndBuiltInTextures() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let cubeText = """
        # Test identity 2x2x2 LUT
        TITLE "Tiny Identity"
        LUT_3D_SIZE 2
        DOMAIN_MIN 0.0 0.0 0.0
        DOMAIN_MAX 1.0 1.0 1.0
        0.0 0.0 0.0
        1.0 0.0 0.0
        0.0 1.0 0.0
        1.0 1.0 0.0
        0.0 0.0 1.0
        1.0 0.0 1.0
        0.0 1.0 1.0
        1.0 1.0 1.0
        """
        let parsed = try CubeLUTLoader.parse(text: cubeText)
        XCTAssertEqual(parsed.title, "Tiny Identity")
        XCTAssertEqual(parsed.size, 2)
        XCTAssertEqual(parsed.entries.count, 8)
        let tex = try CubeLUTLoader.makeTexture(from: parsed, device: device)
        XCTAssertEqual(tex.texture.textureType, .type3D)
        XCTAssertEqual(tex.texture.width, 2)

        for choice in [CubeLUTChoice.naturalClean, .warmStudio, .tealCinema] {
            let loaded = try CubeLUTLoader.load(choice: choice, device: device)
            XCTAssertNotNil(loaded)
            XCTAssertEqual(loaded?.size, 33)
            XCTAssertEqual(loaded?.texture.textureType, .type3D)
        }
        XCTAssertThrowsError(try CubeLUTLoader.parse(text: "LUT_3D_SIZE 2\n0 0 0\n"))
    }

    // MARK: - 5. VideoToolboxRecorder writes a valid non-empty MP4

    func testVideoToolboxRecorderWritesValidMP4() async throws {
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open360link_test_\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let gen = SyntheticFrameGenerator(width: 320, height: 180)
        let recorder = VideoToolboxRecorder(outputURL: tmpURL, width: 320, height: 180, codec: .hevc, bitrate: 2_000_000, fps: 30.0)
        try recorder.start(realTime: false)
        for i in 0..<10 {
            let pb = try gen.makeFrame(frameIndex: i)
            let pts = CMTime(value: Int64(i), timescale: 30)
            try recorder.append(pb, presentationTime: pts)
        }
        try await recorder.finish()

        let attrs = try FileManager.default.attributesOfItem(atPath: tmpURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
        XCTAssertGreaterThan(fileSize, 1_000, "Encoded MP4 should be non-empty")

        let reader = try VideoFileFrameReader(url: tmpURL)
        XCTAssertEqual(Int(reader.naturalSize.width), 320)
        XCTAssertEqual(Int(reader.naturalSize.height), 180)
        var readCount = 0
        while reader.nextFrame() != nil {
            readCount += 1
        }
        XCTAssertGreaterThanOrEqual(readCount, 10)
    }

    // MARK: - 6. QualityMetrics sanity checks

    func testQualityMetricsDistinguishCleanVsBlockyAndSharpVsBlur() {
        let w = 64
        let h = 64
        var smooth = [Float](repeating: 0, count: w * h)
        var blocky = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                smooth[y * w + x] = Float(x + y) / Float(w + h)
                let bx = (x / 8) % 2
                let by = (y / 8) % 2
                blocky[y * w + x] = ((bx + by) % 2 == 0) ? 0.2 : 0.8
            }
        }
        let cleanBlockiness = QualityMetrics.dct8x8Blockiness(luma: smooth, width: w, height: h)
        let heavyBlockiness = QualityMetrics.dct8x8Blockiness(luma: blocky, width: w, height: h)
        XCTAssertLessThan(cleanBlockiness, 1.3)
        XCTAssertGreaterThan(heavyBlockiness, 5.0)

        let sharp = QualityMetrics.laplacianSharpness(luma: blocky, width: w, height: h)
        let flat = QualityMetrics.laplacianSharpness(luma: smooth, width: w, height: h)
        XCTAssertGreaterThan(sharp, flat)

        let noise = QualityMetrics.temporalNoise(previousLuma: smooth, currentLuma: blocky)
        XCTAssertGreaterThan(noise, 0.2)
    }

    // MARK: - 7. End-to-end MetalVideoPipeline (Vision Fast + CoreML RVM & DepthAnythingV2)

    func testEndToEndPipelineVisionFastAndSink() throws {
        let pipeline = try makePipeline()
        let gen = SyntheticFrameGenerator(width: 640, height: 360)

        final class RecordingSink: VideoFrameSink, @unchecked Sendable {
            var count = 0
            func submitFrame(_ pixelBuffer: CVPixelBuffer, presentationTime: CMTime) {
                count += 1
            }
        }
        let sink = RecordingSink()
        let config = VideoPipelineConfig(
            captureProfile: .smooth1080p60,
            primaryMattingEngine: .visionFast,
            secondaryMattingEngine: .off,
            backgroundStyle: .gaussianBlur,
            blurIntensity: 0.6,
            guidedFilterEnabled: true,
            temporalEMAEnabled: true,
            spillRemovalEnabled: true,
            lowLightDenoiseEnabled: true,
            skinRetouchEnabled: true,
            sharpenAmount: 0.25,
            lutChoice: .naturalClean,
            comparisonMode: .processed
        )

        var lastOut: ProcessedFrameOutput?
        for i in 0..<3 {
            let pb = try gen.makeFrame(frameIndex: i)
            let out = try pipeline.processPixelBuffer(pb, config: config, presentationTime: CMTime(value: Int64(i), timescale: 30), sink: sink)
            XCTAssertNotNil(out.pixelBuffer)
            XCTAssertNotNil(out.alphaTextureA)
            XCTAssertEqual(out.telemetry.width, 640)
            XCTAssertEqual(out.telemetry.height, 360)
            lastOut = out
        }
        XCTAssertEqual(sink.count, 3)

        // Verify PNG snapshot helper works
        if let outPB = lastOut?.pixelBuffer {
            let pngURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("open360link_snap_\(UUID().uuidString).png")
            defer { try? FileManager.default.removeItem(at: pngURL) }
            try SnapshotExporter.savePNG(pixelBuffer: outPB, to: pngURL)
            let data = try Data(contentsOf: pngURL)
            XCTAssertGreaterThan(data.count, 500)
        }
    }

    func testCompiledCoreMLModelsLoadAndRunEndToEnd() throws {
        XCTAssertEqual(VideoPipelineConfig.default.primaryMattingEngine, .hybridRVMVisionFG)
        XCTAssertEqual(VideoPipelineConfig.default.backgroundStyle, .depthBokeh)
        XCTAssertEqual(VideoPipelineConfig.default.blurIntensity, 0.72, accuracy: 0.001)

        let pipeline = try makePipeline()
        let gen = SyntheticFrameGenerator(width: 640, height: 360)
        let frame0 = try gen.makeFrame(frameIndex: 0)
        let frame1 = try gen.makeFrame(frameIndex: 1)

        guard let dev = MTLCreateSystemDefaultDevice(), let queue = dev.makeCommandQueue() else {
            XCTFail("Metal unavailable")
            return
        }

        // Verify both RVM models if present on disk
        for variant in [MattingEngineChoice.rvm960x540, .rvm512x288] {
            let backend = CoreMLRVMBackend(variant: variant)
            guard backend.isAvailable else {
                throw XCTSkip("\(variant.shortName) model not found in ModelLocator paths")
            }
            let r0 = try backend.computeAlpha(sourcePixelBuffer: frame0, commandQueue: queue, device: dev)
            let r1 = try backend.computeAlpha(sourcePixelBuffer: frame1, commandQueue: queue, device: dev)
            XCTAssertGreaterThan(r0.texture.width, 0)
            XCTAssertGreaterThan(r1.texture.height, 0)
            let expectedW = variant == .rvm960x540 ? 960 : 512
            let expectedH = variant == .rvm960x540 ? 540 : 288
            XCTAssertEqual(r0.texture.width, expectedW)
            XCTAssertEqual(r0.texture.height, expectedH)
        }

        // Verify DepthAnythingV2 model if present on disk
        let depthBackend = CoreMLDepthBackend()
        if depthBackend.isAvailable {
            let d = try depthBackend.estimateDepth(sourcePixelBuffer: frame0, device: dev, updateInterval: 1)
            let dTex = try XCTUnwrap(d.texture)
            XCTAssertEqual(dTex.width, 392)
            XCTAssertEqual(dTex.height, 224)
            let vals = QualityMetrics.extractSingleChannel(from: dTex)
            XCTAssertTrue(vals.allSatisfy { $0.isFinite && $0 >= -0.01 && $0 <= 1.01 })
        }

        // Verify full pipeline dual-model A/B with depthBokeh when models are present
        if MattingEngineChoice.rvm512x288.isAvailable {
            let cfg = VideoPipelineConfig(
                captureProfile: .smooth1080p60,
                primaryMattingEngine: .rvm512x288,
                secondaryMattingEngine: .visionFast,
                backgroundStyle: .depthBokeh,
                blurIntensity: 0.7,
                comparisonMode: .dualModelAB,
                splitPosition: 0.5
            )
            let out = try pipeline.processPixelBuffer(frame0, config: cfg, presentationTime: .zero)
            XCTAssertNotNil(out.alphaTextureA)
            XCTAssertNotNil(out.alphaTextureB)
            XCTAssertNotNil(out.pixelBuffer)
        }
    }

    // MARK: - Hybrid RVM x Vision fusion

    func testHybridMaskFusionSuppressesBackgroundObjectWhilePreservingHairFringe() throws {
        let pipeline = try makePipeline()
        let w = 128
        let h = 128

        var rvmVals = [UInt16](repeating: 0, count: w * h)
        var visVals = [UInt16](repeating: 0, count: w * h)

        let coreCenter = (x: 40, y: 64)
        let coreRadius: Float = 16.0
        let hairPt = (x: 62, y: 64) // 6px outside Vision core edge (within 14px dilation)
        let bgObjCenter = (x: 100, y: 64) // 44px away from Vision edge (must be suppressed)

        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                let dCore = hypot(Float(x - coreCenter.x), Float(y - coreCenter.y))
                let dBg = hypot(Float(x - bgObjCenter.x), Float(y - bgObjCenter.y))

                let vis: Float = dCore <= coreRadius ? 1.0 : 0.0
                var rvm: Float = 0.0
                if dCore <= coreRadius {
                    rvm = 0.95
                } else if x == hairPt.x && y == hairPt.y {
                    rvm = 0.65
                } else if dBg <= 6.0 {
                    rvm = 1.0
                }

                visVals[i] = Float16(vis).bitPattern
                rvmVals[i] = Float16(rvm).bitPattern
            }
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r16Float,
            width: w,
            height: h,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        let rvmTex = try XCTUnwrap(pipeline.device.makeTexture(descriptor: desc))
        let visTex = try XCTUnwrap(pipeline.device.makeTexture(descriptor: desc))
        rvmVals.withUnsafeBytes {
            rvmTex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 2)
        }
        visVals.withUnsafeBytes {
            visTex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 2)
        }

        let fusedTex = try pipeline.runHybridMaskFusion(rvmAlpha: rvmTex, visionAlpha: visTex, dilateRadiusPx: 14)
        let fused = QualityMetrics.extractSingleChannel(from: fusedTex)

        let coreAlpha = fused[coreCenter.y * w + coreCenter.x]
        let hairAlpha = fused[hairPt.y * w + hairPt.x]
        let bgObjAlpha = fused[bgObjCenter.y * w + bgObjCenter.x]

        XCTAssertGreaterThan(coreAlpha, 0.90, "Person core should stay solid (got \(coreAlpha))")
        XCTAssertGreaterThan(hairAlpha, 0.55, "Hair wisp within 14px of Vision edge should be preserved (got \(hairAlpha))")
        XCTAssertLessThan(bgObjAlpha, 0.05, "Disconnected background object 44px away should be suppressed (got \(bgObjAlpha))")
    }

    func testHybridBackendConcurrentAndCachedCadenceEndToEnd() throws {
        guard MattingEngineChoice.rvm960x540.isAvailable else {
            throw XCTSkip("RVM 960x540 model not found in ModelLocator paths")
        }

        let pipeline = try makePipeline()
        let gen = SyntheticFrameGenerator(width: 640, height: 360)
        let cfg = VideoPipelineConfig(
            captureProfile: .smooth1080p60,
            primaryMattingEngine: .hybridRVMVision,
            backgroundStyle: .gaussianBlur,
            blurIntensity: 0.72,
            comparisonMode: .processed
        )

        for idx in 0..<4 {
            let pb = try gen.makeFrame(frameIndex: idx)
            let out = try pipeline.processPixelBuffer(pb, config: cfg, presentationTime: CMTime(value: Int64(idx), timescale: 30))
            let alphaTex = try XCTUnwrap(out.alphaTextureA, "Frame \(idx) missing alphaTextureA")
            XCTAssertNotNil(out.pixelBuffer, "Frame \(idx) missing output pixelBuffer")
            let vals = QualityMetrics.extractSingleChannel(from: alphaTex)
            XCTAssertTrue(vals.allSatisfy { $0.isFinite && $0 >= 0.0 && $0 <= 1.0 }, "Frame \(idx) alpha out of [0,1]")
        }

        pipeline.resetState()
        let pb5 = try gen.makeFrame(frameIndex: 4)
        let out5 = try pipeline.processPixelBuffer(pb5, config: cfg, presentationTime: CMTime(value: 4, timescale: 30))
        let alphaTex5 = try XCTUnwrap(out5.alphaTextureA, "Post-reset frame missing alphaTextureA")
        XCTAssertNotNil(out5.pixelBuffer, "Post-reset frame missing output pixelBuffer")
        let vals5 = QualityMetrics.extractSingleChannel(from: alphaTex5)
        XCTAssertTrue(vals5.allSatisfy { $0.isFinite && $0 >= 0.0 && $0 <= 1.0 }, "Post-reset frame alpha out of [0,1]")
    }

    func testHybridFGMaskFusionKeepsHeldObjectHairAndPartialHeadWhileSuppressingClutter() throws {
        let pipeline = try makePipeline()
        let w = 128
        let h = 128

        var rvmVals = [UInt16](repeating: 0, count: w * h)
        var visVals = [UInt16](repeating: 0, count: w * h)

        let coreCenter = (x: 40, y: 64)
        let coreRadius: Float = 16.0
        let hairPt = (x: 62, y: 64)      // 6px outside Vision-FG core edge (within 16px dilation)
        let heldObjPt = (x: 40, y: 64)   // held object rescued by Vision-FG (RVM=0, VisFG=0.95)
        let partialHeadPt = (x: 40, y: 56) // partial head confidence (RVM=0.95, VisFG=0.40)
        let bgClutterPt = (x: 100, y: 64)  // 44px away from Vision-FG edge (must be suppressed)

        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                let dCore = hypot(Float(x - coreCenter.x), Float(y - coreCenter.y))
                let dBg = hypot(Float(x - bgClutterPt.x), Float(y - bgClutterPt.y))

                var vis: Float = dCore <= coreRadius ? 1.0 : 0.0
                var rvm: Float = dCore <= coreRadius ? 0.95 : 0.0

                if x == heldObjPt.x && y == heldObjPt.y {
                    rvm = 0.0
                    vis = 0.95
                } else if x == partialHeadPt.x && y == partialHeadPt.y {
                    rvm = 0.95
                    vis = 0.40
                } else if x == hairPt.x && y == hairPt.y {
                    rvm = 0.65
                    vis = 0.0
                } else if dBg <= 6.0 {
                    rvm = 1.0
                    vis = 0.0
                }

                visVals[i] = Float16(vis).bitPattern
                rvmVals[i] = Float16(rvm).bitPattern
            }
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r16Float,
            width: w,
            height: h,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        let rvmTex = try XCTUnwrap(pipeline.device.makeTexture(descriptor: desc))
        let visTex = try XCTUnwrap(pipeline.device.makeTexture(descriptor: desc))
        rvmVals.withUnsafeBytes {
            rvmTex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 2)
        }
        visVals.withUnsafeBytes {
            visTex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 2)
        }

        let fusedTex = try pipeline.runHybridMaskFusion(
            rvmAlpha: rvmTex,
            visionAlpha: visTex,
            dilateRadiusPx: 16,
            gateLow: 0.08,
            gateHigh: 0.35,
            interiorRescue: 0.98,
            interiorLow: 0.55,
            interiorHigh: 0.85
        )
        let fused = QualityMetrics.extractSingleChannel(from: fusedTex)

        let heldObjAlpha = fused[heldObjPt.y * w + heldObjPt.x]
        let hairAlpha = fused[hairPt.y * w + hairPt.x]
        let partialHeadAlpha = fused[partialHeadPt.y * w + partialHeadPt.x]
        let clutterAlpha = fused[bgClutterPt.y * w + bgClutterPt.x]

        XCTAssertGreaterThan(heldObjAlpha, 0.85, "Held object rescued by Vision-FG should stay solid (got \(heldObjAlpha))")
        XCTAssertGreaterThan(hairAlpha, 0.55, "Hair wisp within 16px of Vision-FG edge should be preserved (got \(hairAlpha))")
        XCTAssertGreaterThan(partialHeadAlpha, 0.90, "Partial head with VisFG=0.40 should stay solid (got \(partialHeadAlpha))")
        XCTAssertLessThan(clutterAlpha, 0.05, "Disconnected clutter 44px away should be suppressed (got \(clutterAlpha))")
    }

    func testHybridFGBackendConcurrentEndToEnd() throws {
        guard MattingEngineChoice.hybridRVMVisionFG.isAvailable else {
            throw XCTSkip("Hybrid R×FG unavailable on this macOS / missing RVM 960x540 model")
        }

        let pipeline = try makePipeline()
        let gen = SyntheticFrameGenerator(width: 640, height: 360)
        let cfg = VideoPipelineConfig(
            captureProfile: .smooth1080p60,
            primaryMattingEngine: .hybridRVMVisionFG,
            backgroundStyle: .gaussianBlur,
            blurIntensity: 0.78,
            comparisonMode: .processed
        )

        for idx in 0..<4 {
            let pb = try gen.makeFrame(frameIndex: idx)
            let out = try pipeline.processPixelBuffer(pb, config: cfg, presentationTime: CMTime(value: Int64(idx), timescale: 30))
            let alphaTex = try XCTUnwrap(out.alphaTextureA, "Frame \(idx) missing alphaTextureA")
            XCTAssertNotNil(out.pixelBuffer, "Frame \(idx) missing output pixelBuffer")
            let vals = QualityMetrics.extractSingleChannel(from: alphaTex)
            XCTAssertTrue(vals.allSatisfy { $0.isFinite && $0 >= 0.0 && $0 <= 1.0 }, "Frame \(idx) alpha out of [0,1]")
        }

        pipeline.resetState()
        let pb5 = try gen.makeFrame(frameIndex: 4)
        let out5 = try pipeline.processPixelBuffer(pb5, config: cfg, presentationTime: CMTime(value: 4, timescale: 30))
        let alphaTex5 = try XCTUnwrap(out5.alphaTextureA, "Post-reset frame missing alphaTextureA")
        XCTAssertNotNil(out5.pixelBuffer, "Post-reset frame missing output pixelBuffer")
        let vals5 = QualityMetrics.extractSingleChannel(from: alphaTex5)
        XCTAssertTrue(vals5.allSatisfy { $0.isFinite && $0 >= 0.0 && $0 <= 1.0 }, "Post-reset frame alpha out of [0,1]")
    }

    // MARK: - 60 FPS GPU tensor prep, half-res bokeh/blur & async Hybrid 512xFG

    func testGPUTensorPackMatchesExpectedNCHWFloat32() throws {
        let pipeline = try makePipeline()
        let w = 4
        let h = 2
        var rgba = [UInt16](repeating: 0, count: w * h * 4)
        var expectedR = [Float]()
        var expectedG = [Float]()
        var expectedB = [Float]()
        let oneF16 = Float16(1.0).bitPattern

        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                let r = Float(x) / Float(w - 1)
                let g = Float(y) / Float(h - 1)
                let b = Float(i) / Float(w * h - 1)
                rgba[i * 4] = Float16(r).bitPattern
                rgba[i * 4 + 1] = Float16(g).bitPattern
                rgba[i * 4 + 2] = Float16(b).bitPattern
                rgba[i * 4 + 3] = oneF16
                expectedR.append(r)
                expectedG.append(g)
                expectedB.append(b)
            }
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        let tex = try XCTUnwrap(pipeline.device.makeTexture(descriptor: desc))
        rgba.withUnsafeBytes {
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 8)
        }

        let packed = try pipeline.runRGBAToNCHWFloat32(source: tex, width: w, height: h)
        let plane = w * h
        XCTAssertEqual(packed.count, plane * 3)
        for i in 0..<plane {
            XCTAssertEqual(packed[i], expectedR[i], accuracy: 0.002, "R mismatch at \(i)")
            XCTAssertEqual(packed[plane + i], expectedG[i], accuracy: 0.002, "G mismatch at \(i)")
            XCTAssertEqual(packed[plane * 2 + i], expectedB[i], accuracy: 0.002, "B mismatch at \(i)")
        }
    }

    func testHalfResBokehAndBypassedPassesHaveNoForegroundBleedAndValidOutput() throws {
        let pipeline = try makePipeline()
        let gen = SyntheticFrameGenerator(width: 1280, height: 720)
        let pb = try gen.makeFrame(frameIndex: 0)

        // Disabled-pass bypass (.off + no denoise/skin/sharpen/LUT + .processed)
        let bypassCfg = VideoPipelineConfig(
            captureProfile: .smooth1080p60,
            primaryMattingEngine: .off,
            backgroundStyle: .none,
            lowLightDenoiseEnabled: false,
            skinRetouchEnabled: false,
            sharpenAmount: 0,
            lutChoice: .none,
            comparisonMode: .processed
        )
        let bypassOut = try pipeline.processPixelBuffer(pb, config: bypassCfg, presentationTime: .zero)
        XCTAssertNotNil(bypassOut.pixelBuffer)
        let rawRGB = QualityMetrics.extractRGB(from: bypassOut.rawTexture)
        let bypassRGB = QualityMetrics.extractRGB(from: bypassOut.texture)
        XCTAssertEqual(rawRGB.count, bypassRGB.count)
        XCTAssertEqual(bypassRGB[0], rawRGB[0], accuracy: 0.001)
        XCTAssertEqual(bypassRGB[bypassRGB.count / 2], rawRGB[rawRGB.count / 2], accuracy: 0.001)

        // Half-res Depth Bokeh + Fast Guided Filter + bypassed IQ/LUT/AB
        let bokehCfg = VideoPipelineConfig(
            captureProfile: .smooth1080p60,
            primaryMattingEngine: .visionFast,
            backgroundStyle: .depthBokeh,
            blurIntensity: 0.78,
            guidedFilterEnabled: true,
            temporalEMAEnabled: true,
            spillRemovalEnabled: true,
            lowLightDenoiseEnabled: false,
            skinRetouchEnabled: false,
            sharpenAmount: 0,
            lutChoice: .none,
            comparisonMode: .processed
        )
        let bokehOut = try pipeline.processPixelBuffer(pb, config: bokehCfg, presentationTime: CMTime(value: 1, timescale: 60))
        XCTAssertNotNil(bokehOut.pixelBuffer)
        let bokehAlpha = try XCTUnwrap(bokehOut.alphaTextureA)
        XCTAssertEqual(bokehAlpha.storageMode, .shared)
        let bokehRGB = QualityMetrics.extractRGB(from: bokehOut.texture)
        XCTAssertTrue(bokehRGB.prefix(4096).allSatisfy { $0.isFinite && $0 >= 0.0 && $0 <= 1.0 })

        // Half-res Gaussian Blur (maskedDownsample2x) + Fast Guided Filter
        let blurCfg = VideoPipelineConfig(
            captureProfile: .smooth1080p60,
            primaryMattingEngine: .visionFast,
            backgroundStyle: .gaussianBlur,
            blurIntensity: 0.78,
            guidedFilterEnabled: true,
            temporalEMAEnabled: false,
            spillRemovalEnabled: false,
            lowLightDenoiseEnabled: false,
            skinRetouchEnabled: false,
            sharpenAmount: 0,
            lutChoice: .none,
            comparisonMode: .processed
        )
        let blurOut = try pipeline.processPixelBuffer(pb, config: blurCfg, presentationTime: CMTime(value: 2, timescale: 60))
        XCTAssertNotNil(blurOut.pixelBuffer)
        let blurRGB = QualityMetrics.extractRGB(from: blurOut.texture)
        XCTAssertTrue(blurRGB.prefix(4096).allSatisfy { $0.isFinite && $0 >= 0.0 && $0 <= 1.0 })
        let blurAlpha = try XCTUnwrap(blurOut.alphaTextureA)
        XCTAssertEqual(blurAlpha.storageMode, .shared)
        let alphaVals = QualityMetrics.extractSingleChannel(from: blurAlpha)
        let bleed = QualityMetrics.backgroundColorBleed(
            blurredRGB: blurRGB,
            cleanBackgroundRGB: rawRGB,
            alphaMask: alphaVals,
            width: 1280,
            height: 720,
            ringRadius: 8
        )
        XCTAssertLessThan(bleed, 0.20, "Half-res masked blur should keep background bleed bounded (got \(bleed))")
    }

    func testHybrid512FGAsyncPipelineEndToEnd() throws {
        guard MattingEngineChoice.hybridRVM512VisionFG.isAvailable else {
            throw XCTSkip("Hybrid 512×FG unavailable on this macOS / missing RVM 512x288 model")
        }

        let pipeline = try makePipeline()
        let gen = SyntheticFrameGenerator(width: 1280, height: 720)
        let cfg = VideoPipelineConfig(
            captureProfile: .smooth1080p60,
            primaryMattingEngine: .hybridRVM512VisionFG,
            backgroundStyle: .depthBokeh,
            blurIntensity: 0.78,
            guidedFilterEnabled: true,
            temporalEMAEnabled: true,
            spillRemovalEnabled: true,
            comparisonMode: .processed
        )

        for idx in 0..<6 {
            let pb = try gen.makeFrame(frameIndex: idx)
            let out = try pipeline.processPixelBuffer(pb, config: cfg, presentationTime: CMTime(value: Int64(idx), timescale: 60))
            let alphaTex = try XCTUnwrap(out.alphaTextureA, "Frame \(idx) missing alphaTextureA")
            XCTAssertNotNil(out.pixelBuffer, "Frame \(idx) missing output pixelBuffer")
            XCTAssertEqual(alphaTex.storageMode, .shared)
            let vals = QualityMetrics.extractSingleChannel(from: alphaTex)
            XCTAssertTrue(vals.allSatisfy { $0.isFinite && $0 >= 0.0 && $0 <= 1.0 }, "Frame \(idx) alpha out of [0,1]")
        }

        pipeline.resetState()
        for idx in 6..<8 {
            let pb = try gen.makeFrame(frameIndex: idx)
            let out = try pipeline.processPixelBuffer(pb, config: cfg, presentationTime: CMTime(value: Int64(idx), timescale: 60))
            let alphaTex = try XCTUnwrap(out.alphaTextureA, "Post-reset frame \(idx) missing alphaTextureA")
            XCTAssertNotNil(out.pixelBuffer, "Post-reset frame \(idx) missing output pixelBuffer")
            let vals = QualityMetrics.extractSingleChannel(from: alphaTex)
            XCTAssertTrue(vals.allSatisfy { $0.isFinite && $0 >= 0.0 && $0 <= 1.0 }, "Post-reset frame \(idx) alpha out of [0,1]")
        }
    }

    func testGPUTensorPackMatchesExpectedNCHWFloat16() throws {
        let pipeline = try makePipeline()
        let w = 4
        let h = 2
        var rgba = [UInt16](repeating: 0, count: w * h * 4)
        var expectedR = [Float]()
        var expectedG = [Float]()
        var expectedB = [Float]()
        let oneF16 = Float16(1.0).bitPattern

        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                let r = Float(x) / Float(w - 1)
                let g = Float(y) / Float(h - 1)
                let b = Float(i) / Float(w * h - 1)
                rgba[i * 4] = Float16(r).bitPattern
                rgba[i * 4 + 1] = Float16(g).bitPattern
                rgba[i * 4 + 2] = Float16(b).bitPattern
                rgba[i * 4 + 3] = oneF16
                expectedR.append(r)
                expectedG.append(g)
                expectedB.append(b)
            }
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        let tex = try XCTUnwrap(pipeline.device.makeTexture(descriptor: desc))
        rgba.withUnsafeBytes {
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 8)
        }

        let packed = try pipeline.runRGBAToNCHWFloat16(source: tex, width: w, height: h)
        let plane = w * h
        XCTAssertEqual(packed.count, plane * 3)
        for i in 0..<plane {
            XCTAssertEqual(Float(Float16(bitPattern: packed[i])), expectedR[i], accuracy: 0.004, "R F16 mismatch at \(i)")
            XCTAssertEqual(Float(Float16(bitPattern: packed[plane + i])), expectedG[i], accuracy: 0.004, "G F16 mismatch at \(i)")
            XCTAssertEqual(Float(Float16(bitPattern: packed[plane * 2 + i])), expectedB[i], accuracy: 0.004, "B F16 mismatch at \(i)")
        }
    }

    func testPipelinedDoubleBufferedProcessingCompletesAllFramesInOrder() throws {
        guard MattingEngineChoice.hybridRVMVisionFG.isAvailable else {
            throw XCTSkip("Hybrid R×FG unavailable on this macOS / missing RVM 960x540 model")
        }

        let pipeline = try makePipeline()
        let gen = SyntheticFrameGenerator(width: 1280, height: 720)
        let cfg = VideoPipelineConfig(
            captureProfile: .smooth1080p60,
            primaryMattingEngine: .hybridRVMVisionFG,
            backgroundStyle: .depthBokeh,
            blurIntensity: 0.78,
            guidedFilterEnabled: true,
            temporalEMAEnabled: true,
            spillRemovalEnabled: true,
            comparisonMode: .processed
        )

        final class Collector: @unchecked Sendable {
            let lock = NSLock()
            var errors: [Error] = []
            var count = 0
            var storageModes: [MTLStorageMode] = []
            var hadPixelBuffers: [Bool] = []
        }

        let collector = Collector()
        let group = DispatchGroup()
        for idx in 0..<8 {
            let pb = try gen.makeFrame(frameIndex: idx)
            group.enter()
            try pipeline.processPixelBufferPipelined(
                pb,
                config: cfg,
                presentationTime: CMTime(value: Int64(idx), timescale: 60)
            ) { result in
                collector.lock.lock()
                switch result {
                case .success(let out):
                    collector.count += 1
                    collector.storageModes.append(out.texture.storageMode)
                    collector.hadPixelBuffers.append(out.pixelBuffer != nil)
                case .failure(let err):
                    collector.errors.append(err)
                }
                collector.lock.unlock()
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 30.0), .success, "Timed out waiting for pipelined frames")
        XCTAssertTrue(collector.errors.isEmpty, "Unexpected pipelined errors: \(collector.errors)")
        XCTAssertEqual(collector.count, 8)
        XCTAssertTrue(collector.storageModes.allSatisfy { $0 == .shared })
        XCTAssertTrue(collector.hadPixelBuffers.allSatisfy { $0 })

        // Verify reset drains cleanly and post-reset pipelined frames succeed
        pipeline.resetState()
        let group2 = DispatchGroup()
        let postCollector = Collector()
        for idx in 8..<10 {
            let pb = try gen.makeFrame(frameIndex: idx)
            group2.enter()
            try pipeline.processPixelBufferPipelined(
                pb,
                config: cfg,
                presentationTime: CMTime(value: Int64(idx), timescale: 60)
            ) { result in
                postCollector.lock.lock()
                switch result {
                case .success(let out):
                    postCollector.count += 1
                    postCollector.storageModes.append(out.texture.storageMode)
                    postCollector.hadPixelBuffers.append(out.pixelBuffer != nil)
                case .failure(let err):
                    postCollector.errors.append(err)
                }
                postCollector.lock.unlock()
                group2.leave()
            }
        }
        XCTAssertEqual(group2.wait(timeout: .now() + 30.0), .success, "Timed out waiting for post-reset pipelined frames")
        XCTAssertTrue(postCollector.errors.isEmpty)
        XCTAssertEqual(postCollector.count, 2)
        XCTAssertTrue(postCollector.storageModes.allSatisfy { $0 == .shared })
        XCTAssertTrue(postCollector.hadPixelBuffers.allSatisfy { $0 })
    }

    func testLegacyConfigJSONDecodesWithCreativeFXDefaults() throws {
        let legacyJSON = """
        {
          "captureProfile": "metalfx1080p60To4K",
          "wireFormatPreference": "auto2vuy",
          "primaryMattingEngine": "hybridRVMVisionFG",
          "secondaryMattingEngine": "off",
          "backgroundStyle": { "kind": "depthBokeh" },
          "blurIntensity": 0.78,
          "guidedFilterEnabled": true,
          "guidedKernelDiameter": 9,
          "guidedEpsilon": 0.002,
          "temporalEMAEnabled": true,
          "spillRemovalEnabled": true,
          "spillStrength": 0.75,
          "rimLightStrength": 0.15,
          "lowLightDenoiseEnabled": false,
          "denoiseStrength": 0.35,
          "skinRetouchEnabled": false,
          "skinRetouchStrength": 0.25,
          "sharpenAmount": 0.22,
          "lutChoice": { "kind": "naturalClean" },
          "comparisonMode": "processed",
          "splitPosition": 0.5,
          "depthUpdateInterval": 3,
          "faceMaskUpdateInterval": 3
        }
        """
        let decoded = try JSONDecoder().decode(VideoPipelineConfig.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.captureProfile, .metalfx1080p60To4K)
        XCTAssertEqual(decoded.creativeFXMode, .off)
        XCTAssertEqual(decoded.creativeFXPalette, .cyberpunkSpectrum)
        XCTAssertEqual(decoded.creativeFXBackdropMode, .darkVoid)
        XCTAssertEqual(decoded.creativeFXTrailDecay, 0.84, accuracy: 0.001)
    }

    func testCreativeFXModesAndTransparentAlphaOutput() throws {
        let pipeline = try makePipeline()
        let gen = SyntheticFrameGenerator(width: 640, height: 360)
        let engine: MattingEngineChoice = MattingEngineChoice.visionForegroundInstance.isAvailable
            ? .visionForegroundInstance
            : (MattingEngineChoice.rvm512x288.isAvailable ? .rvm512x288 : .visionFast)

        for mode in [CreativeFXMode.neonFringeTrail, .silhouetteEcho, .rgbMotionSplit] {
            pipeline.resetState()
            let cfg = VideoPipelineConfig(
                captureProfile: .smooth1080p60,
                primaryMattingEngine: engine,
                backgroundStyle: .none,
                guidedFilterEnabled: false,
                temporalEMAEnabled: false,
                spillRemovalEnabled: false,
                sharpenAmount: 0,
                lutChoice: .none,
                comparisonMode: .processed,
                creativeFXMode: mode,
                creativeFXPalette: .cyberpunkSpectrum,
                creativeFXBackdropMode: .transparentAlpha,
                creativeFXTrailDecay: 0.86,
                creativeFXOutlineWidth: 4.0,
                creativeFXGlowStrength: 0.8
            )

            var lastOut: ProcessedFrameOutput?
            for idx in 0..<4 {
                let pb = try gen.makeFrame(frameIndex: idx * 3)
                lastOut = try pipeline.processPixelBuffer(pb, config: cfg, presentationTime: CMTime(value: Int64(idx), timescale: 60))
            }
            let out = try XCTUnwrap(lastOut)
            XCTAssertNotNil(out.pixelBuffer)
            let w = out.texture.width
            let h = out.texture.height
            var raw = [UInt16](repeating: 0, count: w * h * 4)
            out.texture.getBytes(&raw, bytesPerRow: w * 8, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)

            var minA: Float = 1.0
            var maxA: Float = 0.0
            var anyFiniteError = false
            for i in stride(from: 0, to: raw.count, by: 4) {
                let r = Float(Float16(bitPattern: raw[i]))
                let g = Float(Float16(bitPattern: raw[i + 1]))
                let b = Float(Float16(bitPattern: raw[i + 2]))
                let a = Float(Float16(bitPattern: raw[i + 3]))
                if !r.isFinite || !g.isFinite || !b.isFinite || !a.isFinite {
                    anyFiniteError = true
                    break
                }
                if a < minA { minA = a }
                if a > maxA { maxA = a }
            }
            XCTAssertFalse(anyFiniteError, "Mode \(mode) produced non-finite pixel")
            XCTAssertLessThan(minA, 0.2, "Mode \(mode) transparent background alpha should approach 0 (got \(minA))")
            XCTAssertGreaterThan(maxA, 0.5, "Mode \(mode) subject/FX alpha should be > 0.5 (got \(maxA))")
        }
    }

    func testSyphonMetalPublisherZeroCopyFramePublish() throws {
        guard SyphonMetalPublisher.isFrameworkAvailable else {
            throw XCTSkip("Syphon.framework not available on this host")
        }
        let pipeline = try makePipeline()
        let publisher = SyphonMetalPublisher(serverName: "Open 360 Link UnitTest (Alpha)")
        defer { publisher.stop() }

        XCTAssertTrue(publisher.setEnabled(true, device: pipeline.device), "Syphon server failed to start: \(publisher.lastError ?? "nil")")
        XCTAssertTrue(publisher.isActive)

        let gen = SyntheticFrameGenerator(width: 640, height: 360)
        let cfg = VideoPipelineConfig(
            captureProfile: .smooth1080p60,
            primaryMattingEngine: .visionFast,
            backgroundStyle: .none,
            guidedFilterEnabled: false,
            temporalEMAEnabled: false,
            spillRemovalEnabled: false,
            sharpenAmount: 0,
            lutChoice: .none,
            comparisonMode: .processed,
            creativeFXMode: .neonFringeTrail,
            creativeFXPalette: .electricCyanPink,
            creativeFXBackdropMode: .transparentAlpha
        )

        for idx in 0..<3 {
            let pb = try gen.makeFrame(frameIndex: idx)
            let out = try pipeline.processPixelBuffer(
                pb,
                config: cfg,
                presentationTime: CMTime(value: Int64(idx), timescale: 60),
                metalSink: publisher
            )
            XCTAssertNotNil(out.pixelBuffer)
        }
        XCTAssertEqual(publisher.framesPublished, 3)
        XCTAssertNil(publisher.lastError)
    }

    func testBehindSubjectOverlayOccludesForegroundAndShowsInBackground() throws {
        let pipeline = try makePipeline()
        let gen = SyntheticFrameGenerator(width: 640, height: 360)
        let pb = try gen.makeFrame(frameIndex: 2)
        let engine: MattingEngineChoice = MattingEngineChoice.visionForegroundInstance.isAvailable
            ? .visionForegroundInstance
            : (MattingEngineChoice.rvm512x288.isAvailable ? .rvm512x288 : .visionFast)

        let baseCfg = VideoPipelineConfig(
            captureProfile: .smooth1080p60,
            primaryMattingEngine: engine,
            backgroundStyle: .none,
            guidedFilterEnabled: false,
            temporalEMAEnabled: false,
            spillRemovalEnabled: false,
            sharpenAmount: 0,
            lutChoice: .none,
            comparisonMode: .processed,
            behindOverlayMode: .off
        )
        let baseOut = try pipeline.processPixelBuffer(pb, config: baseCfg, presentationTime: .zero)
        let baseRGB = QualityMetrics.extractRGB(from: baseOut.texture)

        var ovCfg = baseCfg
        ovCfg.behindOverlayMode = .broadcastTitle
        ovCfg.behindOverlayTitle = "LIVE ON KICK"
        ovCfg.behindOverlaySubtitle = "BEHIND HEAD TEST"
        ovCfg.behindOverlayVerticalPos = 0.25
        ovCfg.behindOverlayScale = 1.2
        ovCfg.behindOverlayOpacity = 1.0

        let ovOut = try pipeline.processPixelBuffer(pb, config: ovCfg, presentationTime: CMTime(value: 1, timescale: 60))
        let ovRGB = QualityMetrics.extractRGB(from: ovOut.texture)
        XCTAssertEqual(ovRGB.count, baseRGB.count)
        XCTAssertTrue(ovRGB.allSatisfy { $0.isFinite && $0 >= 0.0 && $0 <= 1.0 })

        // Verify background region changed visibly where title rendered, while foreground pixels stay occluded
        let alphaVals = QualityMetrics.extractSingleChannel(from: try XCTUnwrap(ovOut.alphaTextureA))
        var bgDiffSum: Float = 0
        var bgCount = 0
        var fgDiffSum: Float = 0
        var fgCount = 0
        for px in 0..<alphaVals.count {
            let diff = abs(ovRGB[px * 3] - baseRGB[px * 3])
                + abs(ovRGB[px * 3 + 1] - baseRGB[px * 3 + 1])
                + abs(ovRGB[px * 3 + 2] - baseRGB[px * 3 + 2])
            if alphaVals[px] < 0.05 {
                bgDiffSum += diff
                bgCount += 1
            } else if alphaVals[px] > 0.95 {
                fgDiffSum += diff
                fgCount += 1
            }
        }
        XCTAssertGreaterThan(bgCount, 100)
        XCTAssertGreaterThan(bgDiffSum / Float(max(1, bgCount)), 0.005, "Behind-subject title should visibly draw into background")
        if fgCount > 100 {
            XCTAssertLessThan(fgDiffSum / Float(fgCount), 0.02, "Foreground silhouette should occlude the behind-subject overlay")
        }
    }

    func testAudioBeatReactiveEngineEnvelopeRespondsToPeaksAndDecays() {
        let engine = AudioBeatReactiveEngine()
        engine.sensitivity = 1.0

        let silence = [Float](repeating: 0.001, count: 1024)
        _ = silence.withUnsafeBufferPointer { engine.processSamples($0) }
        XCTAssertLessThan(engine.currentPulse, 0.05)

        // Feed loud beat burst (0.65 amplitude sine)
        let beat = (0..<1024).map { i -> Float in
            0.65 * sin(Float(i) * 0.15)
        }
        let peakPulse = beat.withUnsafeBufferPointer { engine.processSamples($0) }
        XCTAssertGreaterThan(peakPulse, 0.45, "Loud beat burst should drive pulse high (got \(peakPulse))")

        // Feed consecutive silence frames and confirm smooth decay
        var decayed = peakPulse
        for _ in 0..<15 {
            decayed = silence.withUnsafeBufferPointer { engine.processSamples($0) }
        }
        XCTAssertLessThan(decayed, peakPulse * 0.25, "Pulse should decay cleanly on silence (got \(decayed))")
    }

    func testFXTriggerServerHTTPHealthAndBurstRoundtrip() throws {
        let server = FXTriggerServer(port: 0)
        let burstExp = expectation(description: "burst callback fired")
        let textExp = expectation(description: "overlay text callback fired")

        final class CaptureBox: @unchecked Sendable {
            var burst: FXBurstRequest?
            var overlay: OverlayTextRequest?
        }
        let box = CaptureBox()

        server.onTriggerBurst = { req in
            box.burst = req
            burstExp.fulfill()
        }
        server.onSetOverlayText = { req in
            box.overlay = req
            textExp.fulfill()
        }
        try server.start()
        defer { server.stop() }
        XCTAssertTrue(server.isRunning)
        XCTAssertGreaterThan(server.port, 0)

        let base = "http://127.0.0.1:\(server.port)"

        // 1. GET /health
        let healthExp = expectation(description: "GET /health")
        URLSession.shared.dataTask(with: URL(string: "\(base)/health")!) { data, resp, err in
            XCTAssertNil(err)
            XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
            if let data, let snap = try? JSONDecoder().decode(FXTriggerHealthSnapshot.self, from: data) {
                XCTAssertTrue(snap.ok)
            } else {
                XCTFail("Failed to decode health JSON")
            }
            healthExp.fulfill()
        }.resume()

        // 2. POST /fx/burst
        var burstReq = URLRequest(url: URL(string: "\(base)/fx/burst")!)
        burstReq.httpMethod = "POST"
        burstReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        burstReq.httpBody = Data(#"{"mode":"rgbMotionSplit","palette":"goldFire","duration":4.5,"bannerText":"SUB HYPE!"}"#.utf8)
        let burstHTTPExp = expectation(description: "POST /fx/burst HTTP 200")
        URLSession.shared.dataTask(with: burstReq) { _, resp, err in
            XCTAssertNil(err)
            XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
            burstHTTPExp.fulfill()
        }.resume()

        // 3. POST /overlay/text
        var textReq = URLRequest(url: URL(string: "\(base)/overlay/text")!)
        textReq.httpMethod = "POST"
        textReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        textReq.httpBody = Data(#"{"title":"RAID INCOMING","subtitle":"100 VIEWERS","duration":6}"#.utf8)
        let textHTTPExp = expectation(description: "POST /overlay/text HTTP 200")
        URLSession.shared.dataTask(with: textReq) { _, resp, err in
            XCTAssertNil(err)
            XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
            textHTTPExp.fulfill()
        }.resume()

        wait(for: [healthExp, burstHTTPExp, textHTTPExp, burstExp, textExp], timeout: 5.0)
        XCTAssertEqual(box.burst?.mode, .rgbMotionSplit)
        XCTAssertEqual(box.burst?.palette, .goldFire)
        XCTAssertEqual(box.burst?.bannerText, "SUB HYPE!")
        XCTAssertEqual(box.overlay?.title, "RAID INCOMING")
        XCTAssertEqual(box.overlay?.subtitle, "100 VIEWERS")
    }

    func testFXPackExportImportRoundtripWithBundledLUTAndBackdrop() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("fxpack-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let sampleLUT = tmp.appendingPathComponent("NeonTest.cube")
        try """
        TITLE "NeonTest"
        LUT_3D_SIZE 2
        0 0 0
        1 0 0
        0 1 0
        1 1 0
        0 0 1
        1 0 1
        0 1 1
        1 1 1
        """.write(to: sampleLUT, atomically: true, encoding: .utf8)

        let sampleBG = tmp.appendingPathComponent("CyberStudio.png")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).write(to: sampleBG)

        let cfg = VideoPipelineConfig(
            captureProfile: .metalfx1080p60To4K,
            primaryMattingEngine: .hybridRVMVisionFG,
            backgroundStyle: .customImage(sampleBG),
            lutChoice: .custom(sampleLUT),
            creativeFXMode: .neonFringeTrail,
            creativeFXPalette: .electricCyanPink,
            creativeFXBackdropMode: .darkVoid,
            creativeFXTrailDecay: 0.91,
            audioReactiveEnabled: true,
            audioBeatSource: .systemAudio,
            behindOverlayMode: .broadcastTitle,
            behindOverlayTitle: "LIVE ON KICK"
        )

        let packURL = tmp.appendingPathComponent("Cyberpunk_Drop.fxpack")
        let manifest = try FXPackManager.exportPack(name: "Cyberpunk Drop", author: "Anthony", config: cfg, to: packURL)
        XCTAssertTrue(fm.fileExists(atPath: packURL.path))
        XCTAssertEqual(manifest.bundledLUTRelativePath, "lut/NeonTest.cube")
        XCTAssertEqual(manifest.bundledBackdropRelativePath, "backdrop/CyberStudio.png")

        let assetsDst = tmp.appendingPathComponent("InstalledAssets", isDirectory: true)
        let imported = try FXPackManager.importPack(from: packURL, assetsRootDirectory: assetsDst)
        XCTAssertEqual(imported.manifest.name, "Cyberpunk Drop")
        XCTAssertEqual(imported.config.creativeFXMode, .neonFringeTrail)
        XCTAssertEqual(imported.config.creativeFXPalette, .electricCyanPink)
        XCTAssertEqual(imported.config.audioBeatSource, .systemAudio)
        XCTAssertEqual(imported.config.behindOverlayTitle, "LIVE ON KICK")

        if case .custom(let importedLUT) = imported.config.lutChoice {
            XCTAssertTrue(fm.fileExists(atPath: importedLUT.path))
            XCTAssertTrue(importedLUT.path.hasPrefix(assetsDst.path))
        } else {
            XCTFail("Expected custom imported LUT URL")
        }
        if case .customImage(let importedBG) = imported.config.backgroundStyle {
            XCTAssertTrue(fm.fileExists(atPath: importedBG.path))
            XCTAssertTrue(importedBG.path.hasPrefix(assetsDst.path))
        } else {
            XCTFail("Expected custom imported backdrop URL")
        }
    }
}
