import XCTest
import Open360LinkVideoEngine
@testable import Open360LinkMenuBar

final class StudioUIHelpersTests: XCTestCase {
    func testCameraControlHelpersNearestIndexAndFormatting() {
        XCTAssertEqual(CameraControlHelpers.isoValues.first, 100)
        XCTAssertEqual(CameraControlHelpers.isoValues.last, 6400)
        XCTAssertEqual(CameraControlHelpers.nearestIndex(in: CameraControlHelpers.isoValues, for: 400), 6)
        XCTAssertEqual(CameraControlHelpers.nearestIndex(in: CameraControlHelpers.isoValues, for: 420), 6)
        XCTAssertEqual(CameraControlHelpers.nearestIndex(in: CameraControlHelpers.shutterDenoms, for: 60), 5)
        XCTAssertEqual(CameraControlHelpers.nearestIndex(in: CameraControlHelpers.shutterDenoms, for: 120), 8)
        XCTAssertEqual(CameraControlHelpers.clampedSliderIndex(-3.0, count: 10), 0)
        XCTAssertEqual(CameraControlHelpers.clampedSliderIndex(99.0, count: 10), 9)
        XCTAssertEqual(CameraControlHelpers.formatISO(800), "ISO 800")
        XCTAssertEqual(CameraControlHelpers.formatShutter(denominator: 120), "1/120s")
        XCTAssertEqual(CameraControlHelpers.antiFlickerMode(from: "Hz60"), .hz60)
        XCTAssertEqual(CameraControlHelpers.antiFlickerMode(from: "Hz50"), .hz50)
        XCTAssertEqual(CameraControlHelpers.antiFlickerMode(from: "Disabled"), .disabled)
        XCTAssertEqual(CameraControlHelpers.antiFlickerMode(from: "Unknown"), .auto)
    }

    @MainActor
    func testStudioHostBridgeDefaults() {
        let bridge = StudioHostBridge()
        XCTAssertNil(bridge.videoFrameSink)
        XCTAssertFalse(bridge.virtualCameraAvailable)
        XCTAssertFalse(bridge.virtualCameraEnabled)
        XCTAssertEqual(bridge.virtualCameraStatusText, "Not Installed")
        XCTAssertFalse(bridge.virtualCameraNeedsApproval)
        XCTAssertNil(bridge.virtualCameraErrorMessage)
        XCTAssertNil(bridge.onInstallVirtualCamera)
        XCTAssertNil(bridge.onSetVirtualCameraEnabled)
        XCTAssertNil(bridge.onRefreshVirtualCameraStatus)
        XCTAssertNil(bridge.onOpenVirtualCameraSettings)
    }

    func testHybridMattingEngineChoiceCodableRoundtrip() throws {
        let encoded = try JSONEncoder().encode(MattingEngineChoice.hybridRVMVision)
        let decoded = try JSONDecoder().decode(MattingEngineChoice.self, from: encoded)
        XCTAssertEqual(decoded, .hybridRVMVision)
        XCTAssertEqual(decoded.displayName, "Hybrid RVM × Vision")
        XCTAssertEqual(decoded.shortName, "Hybrid R×V")

        let encodedFG = try JSONEncoder().encode(MattingEngineChoice.hybridRVMVisionFG)
        let decodedFG = try JSONDecoder().decode(MattingEngineChoice.self, from: encodedFG)
        XCTAssertEqual(decodedFG, .hybridRVMVisionFG)
        XCTAssertEqual(decodedFG.displayName, "Hybrid RVM × Vision-FG")
        XCTAssertEqual(decodedFG.shortName, "Hybrid R×FG")

        let encoded512FG = try JSONEncoder().encode(MattingEngineChoice.hybridRVM512VisionFG)
        let decoded512FG = try JSONDecoder().decode(MattingEngineChoice.self, from: encoded512FG)
        XCTAssertEqual(decoded512FG, .hybridRVM512VisionFG)
        XCTAssertEqual(decoded512FG.displayName, "Hybrid RVM-512 × Vision-FG (60fps)")
        XCTAssertEqual(decoded512FG.shortName, "Hybrid 512×FG")
    }

    func testStudioPresetStoreRoundtrip() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("open360-preset-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = StudioPresetStore(
            configDirectory: tmp.appendingPathComponent("cfg"),
            assetsDirectory: tmp.appendingPathComponent("assets")
        )

        var cfg = VideoPipelineConfig.default
        cfg.blurIntensity = 0.88
        cfg.sharpenAmount = 0.42
        store.saveConfig(cfg)
        let loaded = try XCTUnwrap(store.loadConfig())
        XCTAssertEqual(loaded.blurIntensity, 0.88, accuracy: 0.001)
        XCTAssertEqual(loaded.sharpenAmount, 0.42, accuracy: 0.001)

        let saved = store.savePreset(name: "Podcast Warm", config: cfg)
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved[0].name, "Podcast Warm")
        let reloaded = store.loadPresets()
        XCTAssertEqual(reloaded.count, 1)

        let afterDelete = store.deletePreset(id: saved[0].id)
        XCTAssertTrue(afterDelete.isEmpty)
    }

    func testGeneratedStarterCubeLUTsParseCleanly() throws {
        let store = StudioPresetStore()
        let luts = store.discoverLUTs()
        guard !luts.isEmpty else {
            throw XCTSkip("Starter LUTs not generated in ~/Pictures/Open360Link-Assets/LUTs/")
        }
        for url in luts {
            let parsed = try CubeLUTLoader.loadFile(at: url)
            XCTAssertGreaterThanOrEqual(parsed.size, 8, "Unexpected LUT size for \(url.lastPathComponent)")
        }
    }
}
