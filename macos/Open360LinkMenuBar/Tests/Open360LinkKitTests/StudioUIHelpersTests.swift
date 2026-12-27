import XCTest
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
        XCTAssertNil(bridge.onInstallVirtualCamera)
        XCTAssertNil(bridge.onSetVirtualCameraEnabled)
        XCTAssertNil(bridge.onRefreshVirtualCameraStatus)
    }
}
