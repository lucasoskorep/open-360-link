import Foundation
import Open360LinkVideoEngine

public struct StudioCustomPreset: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var config: VideoPipelineConfig
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        config: VideoPipelineConfig,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.config = config
        self.createdAt = createdAt
    }
}

/// Manages persistent Studio config, user-named tuning presets, and starter LUT / backdrop discovery.
public final class StudioPresetStore {
    public let configURL: URL
    public let presetsURL: URL
    public let lutsDir: URL
    public let backgroundsDir: URL

    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    public init(
        configDirectory: URL? = nil,
        assetsDirectory: URL? = nil
    ) {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let baseConfig = configDirectory ?? home.appendingPathComponent(".config/open-360-link", isDirectory: true)
        let baseAssets = assetsDirectory ?? home.appendingPathComponent("Pictures/Open360Link-Assets", isDirectory: true)

        self.configURL = baseConfig.appendingPathComponent("studio-config.json")
        self.presetsURL = baseConfig.appendingPathComponent("studio-presets.json")
        self.lutsDir = baseAssets.appendingPathComponent("LUTs", isDirectory: true)
        self.backgroundsDir = baseAssets.appendingPathComponent("Backgrounds", isDirectory: true)
    }

    public func loadConfig() -> VideoPipelineConfig? {
        guard let data = try? Data(contentsOf: configURL) else { return nil }
        return try? decoder.decode(VideoPipelineConfig.self, from: data)
    }

    public func saveConfig(_ config: VideoPipelineConfig) {
        do {
            try FileManager.default.createDirectory(
                at: configURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try encoder.encode(config)
            try data.write(to: configURL, options: .atomic)
        } catch {
            // Best-effort persistence
        }
    }

    public func loadPresets() -> [StudioCustomPreset] {
        guard let data = try? Data(contentsOf: presetsURL),
              let items = try? decoder.decode([StudioCustomPreset].self, from: data) else {
            return []
        }
        return items
    }

    @discardableResult
    public func savePreset(name: String, config: VideoPipelineConfig) -> [StudioCustomPreset] {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return loadPresets() }

        var presets = loadPresets()
        if let idx = presets.firstIndex(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            presets[idx].config = config
            presets[idx].createdAt = Date()
        } else {
            presets.append(StudioCustomPreset(name: trimmed, config: config))
        }
        persistPresets(presets)
        return presets
    }

    @discardableResult
    public func deletePreset(id: UUID) -> [StudioCustomPreset] {
        var presets = loadPresets()
        presets.removeAll { $0.id == id }
        persistPresets(presets)
        return presets
    }

    public func discoverLUTs() -> [URL] {
        discoverFiles(in: lutsDir, extensions: ["cube"])
    }

    public func discoverBackgrounds() -> [URL] {
        discoverFiles(in: backgroundsDir, extensions: ["png", "jpg", "jpeg", "heic", "mp4", "mov"])
    }

    public static func isVideoURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "mp4" || ext == "mov" || ext == "m4v"
    }

    private func persistPresets(_ presets: [StudioCustomPreset]) {
        do {
            try FileManager.default.createDirectory(
                at: presetsURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try encoder.encode(presets)
            try data.write(to: presetsURL, options: .atomic)
        } catch {
            // Best-effort persistence
        }
    }

    private func discoverFiles(in directory: URL, extensions: Set<String>) -> [URL] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls
            .filter { extensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}
