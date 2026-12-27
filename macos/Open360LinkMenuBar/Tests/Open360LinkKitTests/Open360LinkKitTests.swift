import XCTest
@testable import Open360LinkKit

final class Open360LinkKitTests: XCTestCase {
    func testDecodeLink2ProSnapshotWithPuc3GimbalModel() throws {
        let json = """
        {
          "model": {"Puc3Gimbal": 19462},
          "capabilities": {
            "has_physical_gimbal": true,
            "support_ptz_drag": true,
            "support_auto_framing": true,
            "support_highlighting": true,
            "support_mirror_vertically": true,
            "support_track_speed": true,
            "support_image_template": true,
            "support_privacy_mode": true,
            "support_area_track": true,
            "support_roll_adjustment": false,
            "support_ai_denoise": true,
            "support_sound_wall": true,
            "support_speak_tracking": true,
            "support_auto_track": true,
            "support_smart_adjustment": true,
            "support_audio_capture_mode": true,
            "support_horizontal_correction": false
          },
          "device_info": {
            "device_name": "Insta360 Link 2 Pro (Gimbal)",
            "firmware_version": "v3.1.2.4_build1",
            "serial_number": "INK2PRO000123"
          },
          "ptz_info": {
            "version": "v1.3.1.0_build0",
            "pan": 0,
            "tilt": 0,
            "zoom": 150,
            "status": 0
          },
          "device_status": 0,
          "pan_arcsec": 36000,
          "tilt_arcsec": -18000,
          "zoom": 150,
          "real_zoom": 150,
          "roll": 0,
          "focus": 50,
          "auto_focus": true,
          "brightness": 55,
          "contrast": 50,
          "saturation": 52,
          "sharpness": 50,
          "wb_kelvin": 5200,
          "wb_auto": true,
          "power_line_frequency": "Hz60",
          "shutter_speed": 120,
          "auto_exposure": true,
          "iso": 100,
          "ev_compensation": 0.3,
          "video_mode": "AutoTracking",
          "composition_style": "Head",
          "track_speed": "Fast",
          "gestures": [["Ok", false], ["Palm", true], ["LShape", true], ["VShape", true], ["Rock", false]],
          "extend_functions": [
            ["AiZoom", true],
            ["Hdr", true],
            ["HorizontalMirror", false],
            ["AllGestures", true],
            ["UltimatePrivacyMode", true]
          ],
          "audio_mode": "SoundWall",
          "audio_denoise": true,
          "filter_mode": "Warm",
          "privacy_mode": true,
          "horizontal_correction": false,
          "preset_flags": {
            "slot_mask": 11,
            "current_slot": 3,
            "max_slots": 6,
            "raw": [11, 3, 6, 0, 0, 0, 0, 0]
          }
        }
        """

        let snapshot = try JSONDecoder().decode(CameraStateSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(snapshot.model, .puc3Gimbal(0x4c06))
        XCTAssertEqual(snapshot.model.displayName, "Insta360 Link 2 Pro")
        XCTAssertTrue(snapshot.capabilities.supportSoundWall)
        XCTAssertTrue(snapshot.capabilities.supportPrivacyMode)
        XCTAssertTrue(snapshot.privacyMode)
        XCTAssertTrue(snapshot.ultimatePrivacyEnabled)
        XCTAssertTrue(snapshot.aiZoomEnabled)
        XCTAssertTrue(snapshot.hdrEnabled)
        XCTAssertEqual(snapshot.videoMode, .autoTracking)
        XCTAssertEqual(snapshot.compositionStyle, .head)
        XCTAssertEqual(snapshot.trackSpeed, .fast)
        XCTAssertEqual(snapshot.audioMode, .soundWall)
        XCTAssertEqual(snapshot.filterMode, .warm)
        XCTAssertEqual(snapshot.zoomFactor, 1.5, accuracy: 0.001)
        XCTAssertTrue(snapshot.presetFlags.isSaved(slot: 0))
        XCTAssertTrue(snapshot.presetFlags.isSaved(slot: 1))
        XCTAssertFalse(snapshot.presetFlags.isSaved(slot: 2))
        XCTAssertTrue(snapshot.presetFlags.isSaved(slot: 3))
        XCTAssertEqual(snapshot.availableAudioModes.last, .soundWall)
        XCTAssertFalse(snapshot.isSimulated)
    }

    func testDecodeStringVariantModelsAndReconnectResponse() throws {
        let modelLink2 = try JSONDecoder().decode(CameraModel.self, from: Data("\"Link2\"".utf8))
        XCTAssertEqual(modelLink2, .link2)
        let modelLink2C = try JSONDecoder().decode(CameraModel.self, from: Data("\"Link2C\"".utf8))
        XCTAssertEqual(modelLink2C, .link2C)
        let modelLink1 = try JSONDecoder().decode(CameraModel.self, from: Data("\"Link\"".utf8))
        XCTAssertEqual(modelLink1, .link)
    }

    func testLiveRoundtripAgainstMockLink2ProServer() async throws {
        guard let serverBin = ServerProcessManager.locateServerBinary() else {
            throw XCTSkip("open-360-link-server binary not built yet")
        }

        let port: UInt16 = 19876
        let proc = Process()
        proc.executableURL = serverBin
        proc.arguments = ["--bind", "127.0.0.1:\(port)", "--mock", "link2pro"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer {
            if proc.isRunning { proc.terminate() }
        }

        let client = CameraAPIClient(baseURL: URL(string: "http://127.0.0.1:\(port)")!)

        // Wait for server startup
        var initial: CameraStateSnapshot?
        for _ in 0..<20 {
            if let snap = try? await client.fetchState() {
                initial = snap
                break
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let snap0 = try XCTUnwrap(initial, "Failed to reach open-360-link-server --mock link2pro")
        XCTAssertEqual(snap0.model, .puc3Gimbal(0x4c06))
        XCTAssertTrue(snap0.capabilities.supportSoundWall)

        // Toggle privacy sleep + Sound Wall + Smart Composition + save Preset 4
        let snap1 = try await client.postSystem(["privacy_mode": true])
        XCTAssertTrue(snap1.privacyMode)

        let snap2 = try await client.postAudio(["audio_mode": AudioCaptureMode.soundWall.rawValue])
        XCTAssertEqual(snap2.audioMode, .soundWall)

        let snap3 = try await client.postTracking([
            "ai_zoom": true,
            "composition_style": CompositionStyle.head.rawValue,
        ])
        XCTAssertTrue(snap3.aiZoomEnabled)
        XCTAssertEqual(snap3.compositionStyle, .head)

        let snap4 = try await client.preset(action: "save", index: 4)
        XCTAssertTrue(snap4.presetFlags.isSaved(slot: 4))
    }
}
