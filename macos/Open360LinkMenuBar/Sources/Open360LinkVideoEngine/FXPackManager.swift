import Foundation

/// Metadata manifest stored inside every portable `.fxpack` ZIP bundle.
public struct FXPackManifest: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var name: String
    public var author: String
    public var createdAt: Date
    public var fxMode: CreativeFXMode
    public var fxPalette: CreativeFXPalette
    public var bundledLUTRelativePath: String?
    public var bundledBackdropRelativePath: String?
    public var bundledBackdropIsVideo: Bool

    public init(
        schemaVersion: Int = 1,
        name: String,
        author: String = "Open 360 Link Studio",
        createdAt: Date = Date(),
        fxMode: CreativeFXMode,
        fxPalette: CreativeFXPalette,
        bundledLUTRelativePath: String? = nil,
        bundledBackdropRelativePath: String? = nil,
        bundledBackdropIsVideo: Bool = false
    ) {
        self.schemaVersion = schemaVersion
        self.name = name
        self.author = author
        self.createdAt = createdAt
        self.fxMode = fxMode
        self.fxPalette = fxPalette
        self.bundledLUTRelativePath = bundledLUTRelativePath
        self.bundledBackdropRelativePath = bundledBackdropRelativePath
        self.bundledBackdropIsVideo = bundledBackdropIsVideo
    }
}

/// Result returned after importing a `.fxpack` bundle.
public struct ImportedFXPack: Sendable {
    public let manifest: FXPackManifest
    public let config: VideoPipelineConfig
    public let extractedAssetsDirectory: URL?
}

/// Exports and imports portable, sellable `.fxpack` ZIP bundles containing a Studio preset
/// (`preset.json`), `manifest.json`, and any referenced custom `.cube` LUT or backdrop media.
public enum FXPackManager {
    public static func exportPack(
        name: String,
        author: String = "Open 360 Link Studio",
        config: VideoPipelineConfig,
        to destinationURL: URL
    ) throws -> FXPackManifest {
        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("fxpack-export-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        var portableConfig = config
        var bundledLUTRel: String?
        var bundledBackdropRel: String?
        var backdropIsVideo = false

        if case .custom(let lutURL) = config.lutChoice, fm.fileExists(atPath: lutURL.path) {
            let lutDir = stagingDir.appendingPathComponent("lut", isDirectory: true)
            try fm.createDirectory(at: lutDir, withIntermediateDirectories: true)
            let dest = lutDir.appendingPathComponent(lutURL.lastPathComponent)
            try fm.copyItem(at: lutURL, to: dest)
            bundledLUTRel = "lut/\(lutURL.lastPathComponent)"
            portableConfig.lutChoice = .none // rewritten on import from manifest
        }

        switch config.backgroundStyle {
        case .customImage(let imgURL) where fm.fileExists(atPath: imgURL.path):
            let bgDir = stagingDir.appendingPathComponent("backdrop", isDirectory: true)
            try fm.createDirectory(at: bgDir, withIntermediateDirectories: true)
            let dest = bgDir.appendingPathComponent(imgURL.lastPathComponent)
            try fm.copyItem(at: imgURL, to: dest)
            bundledBackdropRel = "backdrop/\(imgURL.lastPathComponent)"
            backdropIsVideo = false
            portableConfig.backgroundStyle = .none
        case .customVideo(let vidURL) where fm.fileExists(atPath: vidURL.path):
            let bgDir = stagingDir.appendingPathComponent("backdrop", isDirectory: true)
            try fm.createDirectory(at: bgDir, withIntermediateDirectories: true)
            let dest = bgDir.appendingPathComponent(vidURL.lastPathComponent)
            try fm.copyItem(at: vidURL, to: dest)
            bundledBackdropRel = "backdrop/\(vidURL.lastPathComponent)"
            backdropIsVideo = true
            portableConfig.backgroundStyle = .none
        default:
            break
        }

        let manifest = FXPackManifest(
            name: name,
            author: author,
            fxMode: config.creativeFXMode,
            fxPalette: config.creativeFXPalette,
            bundledLUTRelativePath: bundledLUTRel,
            bundledBackdropRelativePath: bundledBackdropRel,
            bundledBackdropIsVideo: backdropIsVideo
        )

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601

        try enc.encode(manifest).write(to: stagingDir.appendingPathComponent("manifest.json"), options: .atomic)
        try enc.encode(portableConfig).write(to: stagingDir.appendingPathComponent("preset.json"), options: .atomic)

        let outDir = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }

        try runTool("/usr/bin/zip", arguments: ["-r", "-q", destinationURL.path, "."], cwd: stagingDir)
        return manifest
    }

    public static func importPack(
        from packURL: URL,
        assetsRootDirectory: URL? = nil
    ) throws -> ImportedFXPack {
        let fm = FileManager.default
        let unpackDir = fm.temporaryDirectory.appendingPathComponent("fxpack-import-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: unpackDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: unpackDir) }

        try runTool("/usr/bin/unzip", arguments: ["-q", "-o", packURL.path, "-d", unpackDir.path], cwd: nil)

        let manifestURL = unpackDir.appendingPathComponent("manifest.json")
        let presetURL = unpackDir.appendingPathComponent("preset.json")
        guard fm.fileExists(atPath: manifestURL.path), fm.fileExists(atPath: presetURL.path) else {
            throw VideoEngineError.snapshotError("Invalid .fxpack archive: missing manifest.json or preset.json")
        }

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let manifest = try dec.decode(FXPackManifest.self, from: Data(contentsOf: manifestURL))
        var config = try dec.decode(VideoPipelineConfig.self, from: Data(contentsOf: presetURL))

        let slug = sanitizeSlug(manifest.name)
        let rootDir = assetsRootDirectory ?? fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Pictures/Open360Link-Assets/FXPacks", isDirectory: true)
        var installedDir: URL?

        if let lutRel = manifest.bundledLUTRelativePath {
            let src = unpackDir.appendingPathComponent(lutRel)
            if fm.fileExists(atPath: src.path) {
                let packDir = rootDir.appendingPathComponent(slug, isDirectory: true)
                let dstDir = packDir.appendingPathComponent("LUTs", isDirectory: true)
                try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
                let dst = dstDir.appendingPathComponent(src.lastPathComponent)
                if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
                try fm.copyItem(at: src, to: dst)
                config.lutChoice = .custom(dst)
                installedDir = packDir
            }
        }

        if let bgRel = manifest.bundledBackdropRelativePath {
            let src = unpackDir.appendingPathComponent(bgRel)
            if fm.fileExists(atPath: src.path) {
                let packDir = rootDir.appendingPathComponent(slug, isDirectory: true)
                let dstDir = packDir.appendingPathComponent("Backgrounds", isDirectory: true)
                try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
                let dst = dstDir.appendingPathComponent(src.lastPathComponent)
                if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
                try fm.copyItem(at: src, to: dst)
                config.backgroundStyle = manifest.bundledBackdropIsVideo ? .customVideo(dst) : .customImage(dst)
                installedDir = packDir
            }
        }

        return ImportedFXPack(manifest: manifest, config: config, extractedAssetsDirectory: installedDir)
    }

    private static func sanitizeSlug(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let mapped = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let collapsed = String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return collapsed.isEmpty ? "ImportedPack" : collapsed
    }

    private static func runTool(_ path: String, arguments: [String], cwd: URL?) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        if let cwd { proc.currentDirectoryURL = cwd }
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw VideoEngineError.snapshotError("\(URL(fileURLWithPath: path).lastPathComponent) failed (\(proc.terminationStatus)): \(errText)")
        }
    }
}
