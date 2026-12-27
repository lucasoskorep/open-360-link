import AppKit
import Foundation
import Open360LinkKit
import SwiftUI

@MainActor
final class CameraViewModel: ObservableObject {
    @Published var snapshot: CameraStateSnapshot?
    @Published var isConnecting = true
    @Published var errorMessage: String?
    @Published var statusToast: String?
    @Published var isSimulated = false

    // Local slider state for smooth dragging without jitter
    @Published var zoomValue: Double = 1.0
    @Published var brightnessValue: Double = 50.0
    @Published var contrastValue: Double = 50.0
    @Published var evValue: Double = 0.0
    @Published var wbKelvinValue: Double = 5000.0

    let serverManager: ServerProcessManager
    let client: CameraAPIClient
    private var pollTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?

    init() {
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

    var menuBarIconName: String {
        guard let snap = snapshot else {
            return "video.badge.ellipsis"
        }
        return snap.privacyMode ? "video.slash.fill" : "video.fill"
    }

    func bootAndConnect() async {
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

    func startPolling() {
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

    func applySnapshot(_ snap: CameraStateSnapshot) {
        snapshot = snap
        isSimulated = snap.isSimulated
        zoomValue = snap.zoomFactor
        brightnessValue = Double(snap.brightness)
        contrastValue = Double(snap.contrast)
        evValue = Double(snap.evCompensation)
        wbKelvinValue = Double(snap.wbKelvin)
        errorMessage = nil
    }

    func showToast(_ message: String) {
        statusToast = message
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            if !Task.isCancelled {
                statusToast = nil
            }
        }
    }

    func refreshOrReconnect() {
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

    func setPrivacySleep(_ enabled: Bool) {
        runAction(toast: enabled ? "Privacy Sleep on" : "Camera awake") {
            try await self.client.postSystem(["privacy_mode": enabled])
        }
    }

    func setUltimatePrivacy(_ enabled: Bool) {
        runAction(toast: enabled ? "Mute in Privacy on" : "Mute in Privacy off") {
            try await self.client.setExtendFunction("UltimatePrivacyMode", enabled: enabled)
        }
    }

    func resetGimbal() {
        runAction(toast: "Gimbal centered") {
            try await self.client.postPTZ(["reset_gimbal": true, "zoom": 100])
        }
    }

    func startRelativeMove(panDir: Int, tiltDir: Int) {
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

    func stopRelativeMove() {
        Task {
            if let snap = try? await client.postPTZ(["stop": true]) {
                applySnapshot(snap)
            }
        }
    }

    func setZoom(_ factor: Double) {
        let clamped = max(1.0, min(4.0, factor))
        zoomValue = clamped
        let raw = Int((clamped * 100.0).rounded())
        runAction {
            try await self.client.postPTZ(["zoom": raw])
        }
    }

    // MARK: - Video Mode & Presets

    func setVideoMode(_ mode: VideoMode) {
        runAction(toast: "Mode: \(mode.displayName)") {
            try await self.client.setMode(mode)
        }
    }

    func recallPreset(_ index: Int) {
        runAction(toast: "Recalled Preset \(index + 1)") {
            try await self.client.preset(action: "recall", index: index)
        }
    }

    func savePreset(_ index: Int) {
        runAction(toast: "Saved Preset \(index + 1)") {
            try await self.client.preset(action: "save", index: index)
        }
    }

    func deletePreset(_ index: Int) {
        runAction(toast: "Deleted Preset \(index + 1)") {
            try await self.client.preset(action: "delete", index: index)
        }
    }

    // MARK: - Tracking & Smart Composition

    func setAiZoom(_ enabled: Bool) {
        runAction {
            try await self.client.postTracking(["ai_zoom": enabled])
        }
    }

    func setCompositionStyle(_ style: CompositionStyle) {
        runAction(toast: "Framing: \(style.displayName)") {
            try await self.client.postTracking([
                "ai_zoom": true,
                "composition_style": style.rawValue,
            ])
        }
    }

    func setTrackSpeed(_ speed: TrackSpeed) {
        runAction {
            try await self.client.postTracking(["track_speed": speed.rawValue])
        }
    }

    func setAllGestures(_ enabled: Bool) {
        runAction {
            try await self.client.postTracking(["all_gestures": enabled])
        }
    }

    func setGesture(_ name: String, enabled: Bool) {
        runAction {
            try await self.client.postTracking(["gesture": [name, enabled]])
        }
    }

    func setSmartAdjustment(_ enabled: Bool) {
        runAction {
            try await self.client.setExtendFunction("SmartAdjustment", enabled: enabled)
        }
    }

    // MARK: - Audio & Image

    func setAudioMode(_ mode: AudioCaptureMode) {
        runAction(toast: "Mic: \(mode.displayName)") {
            try await self.client.postAudio(["audio_mode": mode.rawValue])
        }
    }

    func setAudioDenoise(_ enabled: Bool) {
        runAction {
            try await self.client.postAudio(["audio_denoise": enabled])
        }
    }

    func setHDR(_ enabled: Bool) {
        runAction {
            try await self.client.postImage(["hdr": enabled])
        }
    }

    func setAutoExposure(_ enabled: Bool) {
        runAction {
            try await self.client.postImage(["auto_exposure": enabled])
        }
    }

    func setEV(_ ev: Double) {
        evValue = ev
        runAction {
            try await self.client.postImage(["ev_compensation": ev])
        }
    }

    func setAutoWhiteBalance(_ enabled: Bool) {
        runAction {
            try await self.client.postImage(["wb_auto": enabled])
        }
    }

    func setWBKelvin(_ kelvin: Double) {
        wbKelvinValue = kelvin
        runAction {
            try await self.client.postImage(["wb_auto": false, "wb_kelvin": Int(kelvin.rounded())])
        }
    }

    func setBrightness(_ value: Double) {
        brightnessValue = value
        runAction {
            try await self.client.postImage(["brightness": Int(value.rounded())])
        }
    }

    func setContrast(_ value: Double) {
        contrastValue = value
        runAction {
            try await self.client.postImage(["contrast": Int(value.rounded())])
        }
    }

    func setFilterMode(_ mode: FilterMode) {
        runAction {
            try await self.client.postImage(["filter_mode": mode.rawValue])
        }
    }

    func setAutoFocus(_ enabled: Bool) {
        runAction {
            try await self.client.postPTZ(["auto_focus": enabled])
        }
    }

    func setHorizontalMirror(_ enabled: Bool) {
        runAction {
            try await self.client.setExtendFunction("HorizontalMirror", enabled: enabled)
        }
    }

    func setVerticalMirror(_ enabled: Bool) {
        runAction {
            try await self.client.setExtendFunction("VerticalMirror", enabled: enabled)
        }
    }

    func resetImageDefaults() {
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

    func openFullDesktopApp() {
        let appURL = URL(fileURLWithPath: "/Applications/Open 360 Link.app")
        if FileManager.default.fileExists(atPath: appURL.path) {
            NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
        } else {
            showToast("Open 360 Link.app not found in /Applications")
        }
    }

    func copyWebRemoteURL() {
        let urlString = serverManager.baseURL.absoluteString
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(urlString, forType: .string)
        showToast("Copied \(urlString)")
    }

    func quitApp() {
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
