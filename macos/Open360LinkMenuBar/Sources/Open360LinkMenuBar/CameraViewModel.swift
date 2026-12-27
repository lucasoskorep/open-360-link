import AppKit
import Foundation
import Open360LinkKit
import SwiftUI

/// Power-line anti-flicker mode matching Rust `PowerLineFrequency` serde strings.
public enum AntiFlickerMode: String, CaseIterable, Identifiable, Sendable {
    case auto = "Auto"
    case hz50 = "Hz50"
    case hz60 = "Hz60"
    case disabled = "Disabled"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "Auto"
        case .hz50: return "50Hz"
        case .hz60: return "60Hz"
        case .disabled: return "Off"
        }
    }
}

/// Pure formatting and step-table helpers for hardware camera controls.
public enum CameraControlHelpers {
    /// Discrete ISO values matching `crates/open-360-link-gui/src/state.rs` (`ISO_LIST`).
    public static let isoValues: [Int] = [
        100, 125, 160, 200, 250, 320, 400, 500, 640, 800,
        1000, 1250, 1600, 2000, 2500, 3200, 4000, 5000, 6400,
    ]

    /// Discrete shutter denominators (`1/N` s) matching `SHUTTER_DENOM_LIST`.
    public static let shutterDenoms: [Int] = [
        24, 25, 30, 40, 50, 60, 80, 100, 120, 160, 200,
        240, 320, 400, 500, 640, 800, 1000, 1600, 2000, 4000, 8000,
    ]

    public static func nearestIndex(in values: [Int], for target: Int) -> Int {
        guard !values.isEmpty else { return 0 }
        var bestIndex = 0
        var bestDelta = abs(values[0] - target)
        for idx in 1..<values.count {
            let delta = abs(values[idx] - target)
            if delta < bestDelta {
                bestDelta = delta
                bestIndex = idx
            }
        }
        return bestIndex
    }

    public static func clampedSliderIndex(_ index: Double, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return max(0, min(count - 1, Int(index.rounded())))
    }

    public static func formatISO(_ iso: Int) -> String {
        "ISO \(max(100, iso))"
    }

    public static func formatShutter(denominator: Int) -> String {
        "1/\(max(1, denominator))s"
    }

    public static func antiFlickerMode(from raw: String) -> AntiFlickerMode {
        AntiFlickerMode(rawValue: raw) ?? .auto
    }
}

@MainActor
public final class CameraViewModel: ObservableObject {
    @Published public var snapshot: CameraStateSnapshot?
    @Published public var isConnecting = true
    @Published public var errorMessage: String?
    @Published public var statusToast: String?
    @Published public var isSimulated = false

    // Local slider state for smooth dragging without jitter
    @Published public var zoomValue: Double = 1.0
    @Published public var brightnessValue: Double = 50.0
    @Published public var contrastValue: Double = 50.0
    @Published public var saturationValue: Double = 50.0
    @Published public var sharpnessValue: Double = 50.0
    @Published public var evValue: Double = 0.0
    @Published public var wbKelvinValue: Double = 5000.0
    @Published public var isoIndexValue: Double = 0.0
    @Published public var shutterIndexValue: Double = 5.0
    @Published public var focusValue: Double = 50.0

    public let serverManager: ServerProcessManager
    public let client: CameraAPIClient
    private var pollTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?

    public init() {
        let manager = ServerProcessManager()
        self.serverManager = manager
        self.client = CameraAPIClient(baseURL: manager.baseURL)
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak manager] _ in
            manager?.stop()
        }
        Task { await bootAndConnect() }
    }

    public var menuBarIconName: String {
        guard let snap = snapshot else {
            return "video.badge.ellipsis"
        }
        return snap.privacyMode ? "video.slash.fill" : "video.fill"
    }

    public var currentISOValue: Int {
        let idx = CameraControlHelpers.clampedSliderIndex(
            isoIndexValue,
            count: CameraControlHelpers.isoValues.count
        )
        return CameraControlHelpers.isoValues[idx]
    }

    public var currentShutterDenom: Int {
        let idx = CameraControlHelpers.clampedSliderIndex(
            shutterIndexValue,
            count: CameraControlHelpers.shutterDenoms.count
        )
        return CameraControlHelpers.shutterDenoms[idx]
    }

    public func bootAndConnect() async {
        isConnecting = true
        errorMessage = nil
        do {
            try serverManager.startIfNeeded()
        } catch {
            errorMessage = error.localizedDescription
            isConnecting = false
            return
        }

        // Wait up to ~3 seconds for localhost server to bind
        for _ in 0..<15 {
            do {
                let snap = try await client.fetchState()
                applySnapshot(snap)
                isConnecting = false
                startPolling()
                return
            } catch {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        errorMessage = "Timed out connecting to open-360-link-server at \(serverManager.baseURL.absoluteString)"
        isConnecting = false
    }

    public func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard let self, !Task.isCancelled else { break }
                if let snap = try? await self.client.fetchState() {
                    self.applySnapshot(snap)
                }
            }
        }
    }

    public func applySnapshot(_ snap: CameraStateSnapshot) {
        snapshot = snap
        isSimulated = snap.isSimulated
        zoomValue = snap.zoomFactor
        brightnessValue = Double(snap.brightness)
        contrastValue = Double(snap.contrast)
        saturationValue = Double(snap.saturation)
        sharpnessValue = Double(snap.sharpness)
        evValue = Double(snap.evCompensation)
        wbKelvinValue = Double(snap.wbKelvin)
        isoIndexValue = Double(CameraControlHelpers.nearestIndex(
            in: CameraControlHelpers.isoValues,
            for: Int(snap.iso)
        ))
        shutterIndexValue = Double(CameraControlHelpers.nearestIndex(
            in: CameraControlHelpers.shutterDenoms,
            for: Int(snap.shutterSpeed)
        ))
        focusValue = Double(max(0, min(100, Int(snap.focus))))
        errorMessage = nil
    }

    public func showToast(_ message: String) {
        statusToast = message
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            if !Task.isCancelled {
                statusToast = nil
            }
        }
    }

    public func refreshOrReconnect() {
        Task {
            do {
                let res = try await client.reconnect()
                applySnapshot(res.snapshot)
                isSimulated = res.isMock
                showToast(res.reconnected ? "Connected to USB camera" : "Refreshed state")
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Privacy & Gimbal

    public func setPrivacySleep(_ enabled: Bool) {
        runAction(toast: enabled ? "Privacy Sleep on" : "Camera awake") {
            try await self.client.postSystem(["privacy_mode": enabled])
        }
    }

    public func setUltimatePrivacy(_ enabled: Bool) {
        runAction(toast: enabled ? "Mute in Privacy on" : "Mute in Privacy off") {
            try await self.client.setExtendFunction("UltimatePrivacyMode", enabled: enabled)
        }
    }

    public func resetGimbal() {
        runAction(toast: "Gimbal centered") {
            try await self.client.postPTZ(["reset_gimbal": true, "zoom": 100])
        }
    }

    public func startRelativeMove(panDir: Int, tiltDir: Int) {
        Task {
            let payload: [String: Any] = [
                "pan_speed": panDir == 0 ? 0 : 6,
                "pan_dir": panDir,
                "tilt_speed": tiltDir == 0 ? 0 : 6,
                "tilt_dir": tiltDir,
            ]
            if let snap = try? await client.postPTZ(payload) {
                applySnapshot(snap)
            }
        }
    }

    public func stopRelativeMove() {
        Task {
            if let snap = try? await client.postPTZ(["stop": true]) {
                applySnapshot(snap)
            }
        }
    }

    public func setZoom(_ factor: Double) {
        let clamped = max(1.0, min(4.0, factor))
        zoomValue = clamped
        let raw = Int((clamped * 100.0).rounded())
        runAction {
            try await self.client.postPTZ(["zoom": raw])
        }
    }

    // MARK: - Video Mode & Presets

    public func setVideoMode(_ mode: VideoMode) {
        runAction(toast: "Mode: \(mode.displayName)") {
            try await self.client.setMode(mode)
        }
    }

    public func recallPreset(_ index: Int) {
        runAction(toast: "Recalled Preset \(index + 1)") {
            try await self.client.preset(action: "recall", index: index)
        }
    }

    public func savePreset(_ index: Int) {
        runAction(toast: "Saved Preset \(index + 1)") {
            try await self.client.preset(action: "save", index: index)
        }
    }

    public func deletePreset(_ index: Int) {
        runAction(toast: "Deleted Preset \(index + 1)") {
            try await self.client.preset(action: "delete", index: index)
        }
    }

    // MARK: - Tracking & Smart Composition

    public func setAiZoom(_ enabled: Bool) {
        runAction {
            try await self.client.postTracking(["ai_zoom": enabled])
        }
    }

    public func setCompositionStyle(_ style: CompositionStyle) {
        runAction(toast: "Framing: \(style.displayName)") {
            try await self.client.postTracking([
                "ai_zoom": true,
                "composition_style": style.rawValue,
            ])
        }
    }

    public func setTrackSpeed(_ speed: TrackSpeed) {
        runAction {
            try await self.client.postTracking(["track_speed": speed.rawValue])
        }
    }

    public func setAllGestures(_ enabled: Bool) {
        runAction {
            try await self.client.postTracking(["all_gestures": enabled])
        }
    }

    public func setGesture(_ name: String, enabled: Bool) {
        runAction {
            try await self.client.postTracking(["gesture": [name, enabled]])
        }
    }

    public func setSmartAdjustment(_ enabled: Bool) {
        runAction {
            try await self.client.setExtendFunction("SmartAdjustment", enabled: enabled)
        }
    }

    // MARK: - Audio & Image

    public func setAudioMode(_ mode: AudioCaptureMode) {
        runAction(toast: "Mic: \(mode.displayName)") {
            try await self.client.postAudio(["audio_mode": mode.rawValue])
        }
    }

    public func setAudioDenoise(_ enabled: Bool) {
        runAction {
            try await self.client.postAudio(["audio_denoise": enabled])
        }
    }

    public func setHDR(_ enabled: Bool) {
        runAction {
            try await self.client.postImage(["hdr": enabled])
        }
    }

    public func setAutoExposure(_ enabled: Bool) {
        runAction {
            try await self.client.postImage(["auto_exposure": enabled])
        }
    }

    public func setEV(_ ev: Double) {
        evValue = ev
        runAction {
            try await self.client.postImage(["ev_compensation": ev])
        }
    }

    public func setISO(_ iso: Int) {
        let clamped = max(100, min(6400, iso))
        isoIndexValue = Double(CameraControlHelpers.nearestIndex(
            in: CameraControlHelpers.isoValues,
            for: clamped
        ))
        runAction(toast: CameraControlHelpers.formatISO(clamped)) {
            try await self.client.postImage(["auto_exposure": false, "iso": clamped])
        }
    }

    public func setISOIndex(_ index: Double) {
        let idx = CameraControlHelpers.clampedSliderIndex(
            index,
            count: CameraControlHelpers.isoValues.count
        )
        setISO(CameraControlHelpers.isoValues[idx])
    }

    public func setShutter(_ denominator: Int) {
        let clamped = max(24, min(8000, denominator))
        shutterIndexValue = Double(CameraControlHelpers.nearestIndex(
            in: CameraControlHelpers.shutterDenoms,
            for: clamped
        ))
        runAction(toast: "Shutter \(CameraControlHelpers.formatShutter(denominator: clamped))") {
            try await self.client.postImage(["auto_exposure": false, "shutter_speed": clamped])
        }
    }

    public func setShutterIndex(_ index: Double) {
        let idx = CameraControlHelpers.clampedSliderIndex(
            index,
            count: CameraControlHelpers.shutterDenoms.count
        )
        setShutter(CameraControlHelpers.shutterDenoms[idx])
    }

    public func setAutoWhiteBalance(_ enabled: Bool) {
        runAction {
            try await self.client.postImage(["wb_auto": enabled])
        }
    }

    public func setWBKelvin(_ kelvin: Double) {
        wbKelvinValue = kelvin
        runAction {
            try await self.client.postImage(["wb_auto": false, "wb_kelvin": Int(kelvin.rounded())])
        }
    }

    public func setBrightness(_ value: Double) {
        let clamped = max(0, min(100, value))
        brightnessValue = clamped
        runAction {
            try await self.client.postImage(["brightness": Int(clamped.rounded())])
        }
    }

    public func setContrast(_ value: Double) {
        let clamped = max(0, min(100, value))
        contrastValue = clamped
        runAction {
            try await self.client.postImage(["contrast": Int(clamped.rounded())])
        }
    }

    public func setSaturation(_ value: Double) {
        let clamped = max(0, min(100, value))
        saturationValue = clamped
        runAction {
            try await self.client.postImage(["saturation": Int(clamped.rounded())])
        }
    }

    public func setSharpness(_ value: Double) {
        let clamped = max(0, min(100, value))
        sharpnessValue = clamped
        runAction {
            try await self.client.postImage(["sharpness": Int(clamped.rounded())])
        }
    }

    public func setFilterMode(_ mode: FilterMode) {
        runAction {
            try await self.client.postImage(["filter_mode": mode.rawValue])
        }
    }

    public func setAntiFlicker(_ mode: AntiFlickerMode) {
        runAction(toast: "Anti-Flicker: \(mode.displayName)") {
            try await self.client.postSystem(["power_line_frequency": mode.rawValue])
        }
    }

    public func setAutoFocus(_ enabled: Bool) {
        runAction {
            try await self.client.postPTZ(["auto_focus": enabled])
        }
    }

    public func setFocus(_ value: Double) {
        let clamped = max(0, min(100, value))
        focusValue = clamped
        runAction {
            try await self.client.postPTZ(["auto_focus": false, "focus": Int(clamped.rounded())])
        }
    }

    public func setHorizontalMirror(_ enabled: Bool) {
        runAction {
            try await self.client.setExtendFunction("HorizontalMirror", enabled: enabled)
        }
    }

    public func setVerticalMirror(_ enabled: Bool) {
        runAction {
            try await self.client.setExtendFunction("VerticalMirror", enabled: enabled)
        }
    }

    public func resetImageDefaults() {
        saturationValue = 50.0
        sharpnessValue = 50.0
        brightnessValue = 50.0
        contrastValue = 50.0
        evValue = 0.0
        wbKelvinValue = 5000.0
        runAction(toast: "Image defaults restored") {
            try await self.client.postImage([
                "auto_exposure": true,
                "ev_compensation": 0.0,
                "wb_auto": true,
                "wb_kelvin": 5000,
                "brightness": 50,
                "contrast": 50,
                "saturation": 50,
                "sharpness": 50,
                "hdr": false,
                "filter_mode": FilterMode.none.rawValue,
            ])
        }
    }

    // MARK: - App Helpers

    public func activateStudioWindow() {
        NSApp.activate(ignoringOtherApps: true)
    }

    public func openFullDesktopApp() {
        let appURL = URL(fileURLWithPath: "/Applications/Open 360 Link.app")
        if FileManager.default.fileExists(atPath: appURL.path) {
            NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
        } else {
            showToast("Open 360 Link.app not found in /Applications")
        }
    }

    public func copyWebRemoteURL() {
        let urlString = serverManager.baseURL.absoluteString
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(urlString, forType: .string)
        showToast("Copied \(urlString)")
    }

    public func quitApp() {
        pollTask?.cancel()
        serverManager.stop()
        NSApplication.shared.terminate(nil)
    }

    private func runAction(
        toast: String? = nil,
        _ operation: @escaping () async throws -> CameraStateSnapshot
    ) {
        Task {
            do {
                let snap = try await operation()
                applySnapshot(snap)
                if let toast {
                    showToast(toast)
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
