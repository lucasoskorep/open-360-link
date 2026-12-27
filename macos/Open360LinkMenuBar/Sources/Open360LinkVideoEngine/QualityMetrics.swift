import CoreVideo
import Foundation
import Metal

/// Objective image-quality and matting stability metrics for automated A/B evaluation.
public struct QualityMetricsReport: Codable, Equatable, Sendable {
    public let dct8x8Blockiness: Double
    public let laplacianSharpness: Double
    public let temporalNoise: Double
    public let alphaTemporalFlicker: Double
    public let foregroundHaloBleed: Double

    public init(
        dct8x8Blockiness: Double,
        laplacianSharpness: Double,
        temporalNoise: Double,
        alphaTemporalFlicker: Double,
        foregroundHaloBleed: Double
    ) {
        self.dct8x8Blockiness = dct8x8Blockiness
        self.laplacianSharpness = laplacianSharpness
        self.temporalNoise = temporalNoise
        self.alphaTemporalFlicker = alphaTemporalFlicker
        self.foregroundHaloBleed = foregroundHaloBleed
    }
}

/// Objective quality metric evaluators for comparing video frames and alpha mattes.
public enum QualityMetrics {
    /// Ratio of inter-8x8-block boundary gradient magnitude to intra-block gradient magnitude.
    /// Smooth natural images score near `1.0`; macroblock-quantized images score significantly higher.
    public static func dct8x8Blockiness(luma: [Float], width: Int, height: Int) -> Double {
        guard width >= 16, height >= 16, luma.count >= width * height else { return 0 }
        var boundarySum = 0.0
        var boundaryCount = 0
        var intraSum = 0.0
        var intraCount = 0

        for y in 0..<height {
            let row = y * width
            for x in 0..<(width - 1) {
                let d = abs(Double(luma[row + x + 1] - luma[row + x]))
                if (x + 1) % 8 == 0 {
                    boundarySum += d
                    boundaryCount += 1
                } else {
                    intraSum += d
                    intraCount += 1
                }
            }
        }

        for y in 0..<(height - 1) {
            let row = y * width
            let nextRow = (y + 1) * width
            for x in 0..<width {
                let d = abs(Double(luma[nextRow + x] - luma[row + x]))
                if (y + 1) % 8 == 0 {
                    boundarySum += d
                    boundaryCount += 1
                } else {
                    intraSum += d
                    intraCount += 1
                }
            }
        }

        let boundaryMean = boundaryCount > 0 ? boundarySum / Double(boundaryCount) : 0
        let intraMean = intraCount > 0 ? intraSum / Double(intraCount) : 0
        if intraMean < 1e-6 {
            return boundaryMean > 1e-6 ? 10.0 : 1.0
        }
        return boundaryMean / intraMean
    }

    /// Variance of the discrete 3x3 Laplacian operator on luminance (higher = sharper).
    public static func laplacianSharpness(luma: [Float], width: Int, height: Int) -> Double {
        guard width >= 3, height >= 3, luma.count >= width * height else { return 0 }
        var sum = 0.0
        var sumSq = 0.0
        var count = 0

        for y in 1..<(height - 1) {
            let row = y * width
            let up = row - width
            let down = row + width
            for x in 1..<(width - 1) {
                let lap = Double(
                    luma[up + x] + luma[down + x] + luma[row + x - 1] + luma[row + x + 1] - 4.0 * luma[row + x]
                )
                sum += lap
                sumSq += lap * lap
                count += 1
            }
        }

        guard count > 0 else { return 0 }
        let mean = sum / Double(count)
        return max(0, (sumSq / Double(count)) - mean * mean)
    }

    /// RMS frame-to-frame luma difference (optionally restricted by a mask where value > 0.5).
    public static func temporalNoise(
        previousLuma: [Float],
        currentLuma: [Float],
        mask: [Float]? = nil
    ) -> Double {
        let count = min(previousLuma.count, currentLuma.count)
        guard count > 0 else { return 0 }
        var sqSum = 0.0
        var n = 0
        for i in 0..<count {
            if let m = mask, i < m.count, m[i] <= 0.5 {
                continue
            }
            let d = Double(currentLuma[i] - previousLuma[i])
            sqSum += d * d
            n += 1
        }
        guard n > 0 else { return 0 }
        return sqrt(sqSum / Double(n))
    }

    /// Mean absolute frame-to-frame alpha delta (lower = steadier temporal matte).
    public static func alphaTemporalFlicker(
        previousAlpha: [Float],
        currentAlpha: [Float]
    ) -> Double {
        let count = min(previousAlpha.count, currentAlpha.count)
        guard count > 0 else { return 0 }
        var absSum = 0.0
        for i in 0..<count {
            absSum += abs(Double(currentAlpha[i] - previousAlpha[i]))
        }
        return absSum / Double(count)
    }

    /// Measures foreground color spill / halo error across fringe pixels (`0.05 < alpha < 0.95`)
    /// relative to the ideal linear mix `alpha * expectedFG + (1 - alpha) * expectedBG`.
    /// Each RGB array holds interleaved `[r, g, b, ...]` floats in `0...1`.
    public static func foregroundHaloBleed(
        compositeRGB: [Float],
        expectedFGRGB: [Float],
        expectedBGRGB: [Float],
        alphaMask: [Float],
        lowThreshold: Float = 0.05,
        highThreshold: Float = 0.95
    ) -> Double {
        let pixelCount = alphaMask.count
        guard pixelCount > 0,
              compositeRGB.count >= pixelCount * 3,
              expectedFGRGB.count >= pixelCount * 3,
              expectedBGRGB.count >= pixelCount * 3 else {
            return 0
        }

        var errorSum = 0.0
        var fringeCount = 0

        for i in 0..<pixelCount {
            let a = alphaMask[i]
            guard a > lowThreshold && a < highThreshold else { continue }
            let idx = i * 3
            let expR = a * expectedFGRGB[idx] + (1.0 - a) * expectedBGRGB[idx]
            let expG = a * expectedFGRGB[idx + 1] + (1.0 - a) * expectedBGRGB[idx + 1]
            let expB = a * expectedFGRGB[idx + 2] + (1.0 - a) * expectedBGRGB[idx + 2]
            let dr = Double(compositeRGB[idx] - expR)
            let dg = Double(compositeRGB[idx + 1] - expG)
            let db = Double(compositeRGB[idx + 2] - expB)
            errorSum += sqrt((dr * dr + dg * dg + db * db) / 3.0)
            fringeCount += 1
        }

        return fringeCount > 0 ? errorSum / Double(fringeCount) : 0
    }

    /// Measures how far background pixels outside the matte drifted toward a known foreground color
    /// (used to verify zero-bleed foreground-masked blur).
    public static func backgroundColorBleed(
        blurredRGB: [Float],
        cleanBackgroundRGB: [Float],
        alphaMask: [Float],
        width: Int,
        height: Int,
        ringRadius: Int = 8
    ) -> Double {
        let pixelCount = width * height
        guard pixelCount > 0,
              blurredRGB.count >= pixelCount * 3,
              cleanBackgroundRGB.count >= pixelCount * 3,
              alphaMask.count >= pixelCount else { return 0 }

        var sumErr = 0.0
        var count = 0
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x
                if alphaMask[i] > 0.01 { continue }
                // Check whether pixel is near the foreground boundary
                var nearFG = false
                let y0 = max(0, y - ringRadius)
                let y1 = min(height - 1, y + ringRadius)
                let x0 = max(0, x - ringRadius)
                let x1 = min(width - 1, x + ringRadius)
                outer: for ny in y0...y1 {
                    let row = ny * width
                    for nx in x0...x1 {
                        if alphaMask[row + nx] > 0.5 {
                            nearFG = true
                            break outer
                        }
                    }
                }
                guard nearFG else { continue }
                let idx = i * 3
                let dr = Double(blurredRGB[idx] - cleanBackgroundRGB[idx])
                let dg = Double(blurredRGB[idx + 1] - cleanBackgroundRGB[idx + 1])
                let db = Double(blurredRGB[idx + 2] - cleanBackgroundRGB[idx + 2])
                sumErr += sqrt((dr * dr + dg * dg + db * db) / 3.0)
                count += 1
            }
        }
        return count > 0 ? sumErr / Double(count) : 0
    }

    // MARK: - Extraction Helpers

    /// Extract normalized BT.709 luminance (`0...1`) from a BGRA `CVPixelBuffer`.
    public static func extractLuma(from pixelBuffer: CVPixelBuffer) -> (luma: [Float], width: Int, height: Int) {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return ([], w, h)
        }
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        var luma = [Float](repeating: 0, count: w * h)
        let inv255: Float = 1.0 / 255.0
        for y in 0..<h {
            let rowPtr = ptr.advanced(by: y * bytesPerRow)
            let outRow = y * w
            for x in 0..<w {
                let b = Float(rowPtr[x * 4]) * inv255
                let g = Float(rowPtr[x * 4 + 1]) * inv255
                let r = Float(rowPtr[x * 4 + 2]) * inv255
                luma[outRow + x] = 0.2126 * r + 0.7152 * g + 0.0722 * b
            }
        }
        return (luma, w, h)
    }

    /// Extract interleaved RGB (`0...1`) from a shared/managed `MTLTexture` (`.rgba16Float`, `.rgba8Unorm`, or `.bgra8Unorm`).
    public static func extractRGB(from texture: MTLTexture) -> [Float] {
        let w = texture.width
        let h = texture.height
        let count = w * h
        var out = [Float](repeating: 0, count: count * 3)
        let region = MTLRegionMake2D(0, 0, w, h)

        switch texture.pixelFormat {
        case .rgba16Float:
            var raw = [UInt16](repeating: 0, count: count * 4)
            raw.withUnsafeMutableBytes { buf in
                texture.getBytes(buf.baseAddress!, bytesPerRow: w * 4 * 2, from: region, mipmapLevel: 0)
            }
            for i in 0..<count {
                out[i * 3] = Float(Float16(bitPattern: raw[i * 4]))
                out[i * 3 + 1] = Float(Float16(bitPattern: raw[i * 4 + 1]))
                out[i * 3 + 2] = Float(Float16(bitPattern: raw[i * 4 + 2]))
            }
        case .rgba32Float:
            var raw = [Float](repeating: 0, count: count * 4)
            raw.withUnsafeMutableBytes { buf in
                texture.getBytes(buf.baseAddress!, bytesPerRow: w * 4 * 4, from: region, mipmapLevel: 0)
            }
            for i in 0..<count {
                out[i * 3] = raw[i * 4]
                out[i * 3 + 1] = raw[i * 4 + 1]
                out[i * 3 + 2] = raw[i * 4 + 2]
            }
        case .rgba8Unorm, .rgba8Unorm_srgb:
            var raw = [UInt8](repeating: 0, count: count * 4)
            raw.withUnsafeMutableBytes { buf in
                texture.getBytes(buf.baseAddress!, bytesPerRow: w * 4, from: region, mipmapLevel: 0)
            }
            let inv: Float = 1.0 / 255.0
            for i in 0..<count {
                out[i * 3] = Float(raw[i * 4]) * inv
                out[i * 3 + 1] = Float(raw[i * 4 + 1]) * inv
                out[i * 3 + 2] = Float(raw[i * 4 + 2]) * inv
            }
        case .bgra8Unorm, .bgra8Unorm_srgb:
            var raw = [UInt8](repeating: 0, count: count * 4)
            raw.withUnsafeMutableBytes { buf in
                texture.getBytes(buf.baseAddress!, bytesPerRow: w * 4, from: region, mipmapLevel: 0)
            }
            let inv: Float = 1.0 / 255.0
            for i in 0..<count {
                out[i * 3] = Float(raw[i * 4 + 2]) * inv
                out[i * 3 + 1] = Float(raw[i * 4 + 1]) * inv
                out[i * 3 + 2] = Float(raw[i * 4]) * inv
            }
        default:
            break
        }
        return out
    }

    /// Extract single-channel float array from `.r16Float`, `.r32Float`, or `.r8Unorm` `MTLTexture`.
    public static func extractSingleChannel(from texture: MTLTexture) -> [Float] {
        let w = texture.width
        let h = texture.height
        let count = w * h
        var out = [Float](repeating: 0, count: count)
        let region = MTLRegionMake2D(0, 0, w, h)

        switch texture.pixelFormat {
        case .r16Float:
            var raw = [UInt16](repeating: 0, count: count)
            raw.withUnsafeMutableBytes { buf in
                texture.getBytes(buf.baseAddress!, bytesPerRow: w * 2, from: region, mipmapLevel: 0)
            }
            for i in 0..<count {
                out[i] = Float(Float16(bitPattern: raw[i]))
            }
        case .r32Float:
            out.withUnsafeMutableBytes { buf in
                texture.getBytes(buf.baseAddress!, bytesPerRow: w * 4, from: region, mipmapLevel: 0)
            }
        case .r8Unorm:
            var raw = [UInt8](repeating: 0, count: count)
            raw.withUnsafeMutableBytes { buf in
                texture.getBytes(buf.baseAddress!, bytesPerRow: w, from: region, mipmapLevel: 0)
            }
            let inv: Float = 1.0 / 255.0
            for i in 0..<count {
                out[i] = Float(raw[i]) * inv
            }
        default:
            break
        }
        return out
    }
}
