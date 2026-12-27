import Foundation
import Metal

/// Parsed 3D `.cube` LUT data ready for GPU upload.
public struct CubeLUTData: Sendable {
    public let title: String
    public let size: Int
    public let domainMin: SIMD3<Float>
    public let domainMax: SIMD3<Float>
    /// Flat RGB triplets of length `size * size * size`, ordered with R fastest, then G, then B.
    public let entries: [SIMD3<Float>]

    public init(
        title: String,
        size: Int,
        domainMin: SIMD3<Float> = SIMD3<Float>(0, 0, 0),
        domainMax: SIMD3<Float> = SIMD3<Float>(1, 1, 1),
        entries: [SIMD3<Float>]
    ) {
        self.title = title
        self.size = size
        self.domainMin = domainMin
        self.domainMax = domainMax
        self.entries = entries
    }
}

/// GPU-ready 3D LUT texture with its domain metadata.
public final class LoadedCubeLUT {
    public let texture: MTLTexture
    public let size: Int
    public let domainMin: SIMD3<Float>
    public let domainMax: SIMD3<Float>

    public init(texture: MTLTexture, size: Int, domainMin: SIMD3<Float>, domainMax: SIMD3<Float>) {
        self.texture = texture
        self.size = size
        self.domainMin = domainMin
        self.domainMax = domainMax
    }
}

/// Parser, procedural generator, and Metal `.type3D` uploader for `.cube` 3D LUTs.
public enum CubeLUTLoader {
    /// Parse `.cube` format text into `CubeLUTData`.
    public static func parse(text: String) throws -> CubeLUTData {
        var title = "Untitled"
        var size: Int?
        var domainMin = SIMD3<Float>(0, 0, 0)
        var domainMax = SIMD3<Float>(1, 1, 1)
        var entries: [SIMD3<Float>] = []

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                continue
            }

            if trimmed.hasPrefix("TITLE") {
                let remainder = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                title = remainder.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                continue
            }

            if trimmed.hasPrefix("LUT_3D_SIZE") {
                let parts = trimmed.split(whereSeparator: \.isWhitespace)
                guard parts.count >= 2, let parsed = Int(parts[1]), (2...128).contains(parsed) else {
                    throw VideoEngineError.lutParseError("Invalid LUT_3D_SIZE line: \(trimmed)")
                }
                size = parsed
                entries.reserveCapacity(parsed * parsed * parsed)
                continue
            }

            if trimmed.hasPrefix("DOMAIN_MIN") {
                let parts = trimmed.split(whereSeparator: \.isWhitespace)
                guard parts.count >= 4,
                      let x = Float(parts[1]),
                      let y = Float(parts[2]),
                      let z = Float(parts[3]) else {
                    throw VideoEngineError.lutParseError("Invalid DOMAIN_MIN line: \(trimmed)")
                }
                domainMin = SIMD3<Float>(x, y, z)
                continue
            }

            if trimmed.hasPrefix("DOMAIN_MAX") {
                let parts = trimmed.split(whereSeparator: \.isWhitespace)
                guard parts.count >= 4,
                      let x = Float(parts[1]),
                      let y = Float(parts[2]),
                      let z = Float(parts[3]) else {
                    throw VideoEngineError.lutParseError("Invalid DOMAIN_MAX line: \(trimmed)")
                }
                domainMax = SIMD3<Float>(x, y, z)
                continue
            }

            if trimmed.hasPrefix("LUT_1D_SIZE") || trimmed.hasPrefix("LUT_1D_INPUT_RANGE") {
                throw VideoEngineError.lutParseError("1D .cube LUTs are not supported; expected LUT_3D_SIZE.")
            }

            let parts = trimmed.split(whereSeparator: \.isWhitespace)
            if parts.count == 3,
               let r = Float(parts[0]),
               let g = Float(parts[1]),
               let b = Float(parts[2]) {
                entries.append(SIMD3<Float>(r, g, b))
            } else {
                throw VideoEngineError.lutParseError("Unexpected line in .cube LUT: \(trimmed)")
            }
        }

        guard let lutSize = size else {
            throw VideoEngineError.lutParseError("Missing LUT_3D_SIZE header.")
        }

        let expectedCount = lutSize * lutSize * lutSize
        guard entries.count == expectedCount else {
            throw VideoEngineError.lutParseError("Expected \(expectedCount) RGB entries for size \(lutSize), found \(entries.count).")
        }

        guard domainMax.x > domainMin.x, domainMax.y > domainMin.y, domainMax.z > domainMin.z else {
            throw VideoEngineError.lutParseError("DOMAIN_MAX must be strictly greater than DOMAIN_MIN.")
        }

        return CubeLUTData(
            title: title,
            size: lutSize,
            domainMin: domainMin,
            domainMax: domainMax,
            entries: entries
        )
    }

    /// Parse a `.cube` file from disk.
    public static func loadFile(at url: URL) throws -> CubeLUTData {
        let text = try String(contentsOf: url, encoding: .utf8)
        return try parse(text: text)
    }

    /// Generate built-in procedural 3D LUT data.
    public static func builtInData(for choice: CubeLUTChoice, size: Int = 33) -> CubeLUTData? {
        switch choice {
        case .none, .custom:
            return nil
        case .naturalClean:
            return makeProceduralLUT(title: "Natural Clean", size: size) { rgb in
                // Gentle micro-contrast S-curve with smooth highlight shoulder
                let s = smoothSCurve(rgb, amount: 0.14)
                let sat = adjustSaturation(s, factor: 1.04)
                return clamp01(sat)
            }
        case .warmStudio:
            return makeProceduralLUT(title: "Warm Studio", size: size) { rgb in
                var c = smoothSCurve(rgb, amount: 0.18)
                let luma = dot(c, SIMD3<Float>(0.2126, 0.7152, 0.0722))
                // Subtle cool lift in deep shadows, gentle warm studio key in mids/highs
                let shadowW = (1.0 - smoothstep(0.0, 0.35, luma))
                let midHighW = smoothstep(0.18, 0.85, luma)
                c += SIMD3<Float>(-0.012, -0.002, 0.016) * shadowW
                c += SIMD3<Float>(0.028, 0.010, -0.022) * midHighW
                c = adjustSaturation(c, factor: 1.06)
                return clamp01(c)
            }
        case .tealCinema:
            return makeProceduralLUT(title: "Teal Cinema", size: size) { rgb in
                var c = smoothSCurve(rgb, amount: 0.28)
                let luma = dot(c, SIMD3<Float>(0.2126, 0.7152, 0.0722))
                let shadowW = 1.0 - smoothstep(0.0, 0.55, luma)
                let highlightW = smoothstep(0.35, 1.0, luma)
                c += SIMD3<Float>(-0.032, 0.012, 0.042) * shadowW
                c += SIMD3<Float>(0.036, 0.010, -0.028) * highlightW
                c = adjustSaturation(c, factor: 1.08)
                return clamp01(c)
            }
        }
    }

    /// Upload `CubeLUTData` to a Metal `.type3D` texture (`rgba16Float` for universal trilinear filtering).
    public static func makeTexture(from data: CubeLUTData, device: MTLDevice) throws -> LoadedCubeLUT {
        let size = data.size
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba16Float
        desc.width = size
        desc.height = size
        desc.depth = size
        desc.usage = [.shaderRead]
        desc.storageMode = .shared

        guard let texture = device.makeTexture(descriptor: desc) else {
            throw VideoEngineError.textureCreationFailed("Failed to allocate 3D LUT texture (\(size)^3)")
        }

        // Convert to RGBA16F (Float16 bit patterns via IEEE conversion)
        var packed = [UInt16](repeating: 0, count: data.entries.count * 4)
        let oneF16 = Float16(1.0).bitPattern
        for (i, rgb) in data.entries.enumerated() {
            let base = i * 4
            packed[base] = Float16(rgb.x).bitPattern
            packed[base + 1] = Float16(rgb.y).bitPattern
            packed[base + 2] = Float16(rgb.z).bitPattern
            packed[base + 3] = oneF16
        }

        let bytesPerRow = size * 4 * MemoryLayout<UInt16>.stride
        let bytesPerImage = bytesPerRow * size
        packed.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake3D(0, 0, 0, size, size, size),
                mipmapLevel: 0,
                slice: 0,
                withBytes: ptr,
                bytesPerRow: bytesPerRow,
                bytesPerImage: bytesPerImage
            )
        }

        return LoadedCubeLUT(
            texture: texture,
            size: size,
            domainMin: data.domainMin,
            domainMax: data.domainMax
        )
    }

    /// Resolve a `CubeLUTChoice` into a `LoadedCubeLUT` (returns `nil` for `.none`).
    public static func load(choice: CubeLUTChoice, device: MTLDevice) throws -> LoadedCubeLUT? {
        switch choice {
        case .none:
            return nil
        case .naturalClean, .warmStudio, .tealCinema:
            guard let data = builtInData(for: choice) else { return nil }
            return try makeTexture(from: data, device: device)
        case .custom(let url):
            let data = try loadFile(at: url)
            return try makeTexture(from: data, device: device)
        }
    }

    // MARK: - Helpers

    private static func makeProceduralLUT(
        title: String,
        size: Int,
        transform: (SIMD3<Float>) -> SIMD3<Float>
    ) -> CubeLUTData {
        var entries: [SIMD3<Float>] = []
        entries.reserveCapacity(size * size * size)
        let denom = Float(max(1, size - 1))
        for b in 0..<size {
            let bf = Float(b) / denom
            for g in 0..<size {
                let gf = Float(g) / denom
                for r in 0..<size {
                    let rf = Float(r) / denom
                    entries.append(transform(SIMD3<Float>(rf, gf, bf)))
                }
            }
        }
        return CubeLUTData(title: title, size: size, entries: entries)
    }

    private static func smoothSCurve(_ c: SIMD3<Float>, amount: Float) -> SIMD3<Float> {
        let s = c * c * (SIMD3<Float>(repeating: 3.0) - 2.0 * c)
        return c + (s - c) * amount
    }

    private static func adjustSaturation(_ c: SIMD3<Float>, factor: Float) -> SIMD3<Float> {
        let luma = dot(c, SIMD3<Float>(0.2126, 0.7152, 0.0722))
        let gray = SIMD3<Float>(repeating: luma)
        return gray + (c - gray) * factor
    }

    private static func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        let t = max(0, min(1, (x - edge0) / max(1e-5, edge1 - edge0)))
        return t * t * (3.0 - 2.0 * t)
    }

    private static func clamp01(_ c: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3<Float>(
            max(0, min(1, c.x)),
            max(0, min(1, c.y)),
            max(0, min(1, c.z))
        )
    }

    private static func dot(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        a.x * b.x + a.y * b.y + a.z * b.z
    }
}
