import AppKit
import AVFoundation
import Combine
import CoreGraphics
import CoreMedia
import CoreText
import CoreVideo
import Foundation
import ImageIO
import Metal
import Open360LinkVideoEngine
import UniformTypeIdentifiers

/// Transfers a single non-Sendable CoreVideo/Metal reference across a serialized queue boundary.
private struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
}

/// Thread-safe snapshot of runtime settings read on the serial video processing queue.
private final class StudioRuntimeState: @unchecked Sendable {
    private let lock = NSLock()
    var config: VideoPipelineConfig = .default
    var sink: (any VideoFrameSink)?
    var sinkEnabled: Bool = false
    var syphonSink: SyphonMetalPublisher?
    var syphonEnabled: Bool = false
    var audioBeatEngine: AudioBeatReactiveEngine?
    var recorder: VideoToolboxRecorder?
    var recordingStartPTS: CMTime?
    var inFlightFrames: Int = 0
    var lastTelemetryPublish: CFAbsoluteTime = 0
    var lastInputPixelBuffer: CVPixelBuffer?
    var lastOutputPixelBuffer: CVPixelBuffer?
    var lastOutputTexture: MTLTexture?
    var lastTelemetry: FrameTelemetry = .init()

    func withLock<T>(_ body: (StudioRuntimeState) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(self)
    }
}

@MainActor
public final class StudioViewModel: ObservableObject {
    public static let syntheticSourceID = "__synthetic_stress_test__"

    @Published public var config: VideoPipelineConfig = .default {
        didSet {
            runtime.withLock { $0.config = config }
            scheduleConfigSave()
        }
    }
    @Published public var customPresets: [StudioCustomPreset] = []
    @Published public var discoveredLUTs: [URL] = []
    @Published public var discoveredBackgrounds: [URL] = []
    @Published public var newPresetName: String = ""
    @Published public var telemetry: FrameTelemetry = .init()
    @Published public var isRunning: Bool = false
    @Published public var isRecording: Bool = false
    @Published public var isExportingABPack: Bool = false
    @Published public var recordingCodec: VideoCodecChoice = .hevc
    @Published public var recordingURL: URL?
    @Published public var statusMessage: String?
    @Published public var errorMessage: String?
    @Published public var availableDevices: [AVCaptureDevice] = []
    @Published public var selectedSourceID: String = StudioViewModel.syntheticSourceID
    @Published public var lastSnapshotURL: URL?
    @Published public var lastABPackURL: URL?
    @Published public var syphonAvailable: Bool = SyphonMetalPublisher.isFrameworkAvailable
    @Published public var syphonEnabled: Bool = false
    @Published public var syphonTransparentCutout: Bool = true {
        didSet {
            syphonPublisher.wantsTransparentAlpha = syphonTransparentCutout
        }
    }
    @Published public var audioBeatPulse: Float = 0.0
    @Published public var fxServerRunning: Bool = false
    @Published public var fxServerPort: UInt16 = FXTriggerServer.defaultPort
    @Published public var activeBurstLabel: String?

    public let frameBuffer = PreviewFrameBuffer()
    private let syphonPublisher = SyphonMetalPublisher()
    private let audioBeatEngine = AudioBeatReactiveEngine()
    private let fxTriggerServer = FXTriggerServer()
    private var preBurstConfig: VideoPipelineConfig?
    private var burstRestoreTask: Task<Void, Never>?
    private var overlayRestoreTask: Task<Void, Never>?
    private var preOverlayState: (mode: BehindSubjectOverlayMode, title: String, subtitle: String)?

    private let captureEngine = CaptureSessionEngine()
    private let presetStore = StudioPresetStore()
    private let processingQueue = DispatchQueue(label: "com.open360link.studio.processing", qos: .userInteractive)
    private let runtime = StudioRuntimeState()
    private var pipeline: MetalVideoPipeline?
    private var syntheticTimer: DispatchSourceTimer?
    private var syntheticFrameIndex: Int = 0
    private var cancellables: Set<AnyCancellable> = []
    private var statusTask: Task<Void, Never>?
    private var configSaveTask: Task<Void, Never>?

    public init() {
        if let saved = presetStore.loadConfig() {
            self.config = saved
        }
        self.customPresets = presetStore.loadPresets()
        self.discoveredLUTs = presetStore.discoverLUTs()
        self.discoveredBackgrounds = presetStore.discoverBackgrounds()
        runtime.withLock { $0.config = config }
        refreshDevices()

        let preferred = CaptureSessionEngine.pickPreferredDevice(from: availableDevices)
        selectedSourceID = preferred?.uniqueID ?? Self.syntheticSourceID

        // Mirror StudioHostBridge virtual camera sink into thread-safe runtime state
        let bridge = StudioHostBridge.shared
        audioBeatEngine.sensitivity = config.audioReactiveSensitivity
        runtime.withLock {
            $0.sink = bridge.videoFrameSink
            $0.sinkEnabled = bridge.virtualCameraEnabled
            $0.syphonSink = syphonPublisher
            $0.syphonEnabled = false
            $0.audioBeatEngine = audioBeatEngine
        }
        wireFXTriggerServerCallbacks()
        if config.audioReactiveEnabled {
            setAudioReactiveEnabled(true)
        }
        bridge.$virtualCameraEnabled
            .receive(on: RunLoop.main)
            .sink { [weak self] enabled in
                guard let self else { return }
                let sink = StudioHostBridge.shared.videoFrameSink
                self.runtime.withLock {
                    $0.sinkEnabled = enabled
                    $0.sink = sink
                }
            }
            .store(in: &cancellables)
    }

    public func refreshAssets() {
        discoveredLUTs = presetStore.discoverLUTs()
        discoveredBackgrounds = presetStore.discoverBackgrounds()
        showStatus("Refreshed \(discoveredLUTs.count) LUTs & \(discoveredBackgrounds.count) backdrops")
    }

    public func saveCurrentPreset(name: String? = nil) {
        let targetName = (name ?? newPresetName).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetName.isEmpty else {
            showStatus("Enter a preset name first")
            return
        }
        customPresets = presetStore.savePreset(name: targetName, config: config)
        newPresetName = ""
        showStatus("Saved preset: \(targetName)")
    }

    public func applyCustomPreset(_ preset: StudioCustomPreset) {
        let profileChanged = config.captureProfile != preset.config.captureProfile
            || config.wireFormatPreference != preset.config.wireFormatPreference
        config = preset.config
        if profileChanged {
            restartCaptureIfRunning()
        }
        showStatus("Applied preset: \(preset.name)")
    }

    public func deleteCustomPreset(_ preset: StudioCustomPreset) {
        customPresets = presetStore.deletePreset(id: preset.id)
        showStatus("Deleted preset: \(preset.name)")
    }

    private func scheduleConfigSave() {
        let snapshot = config
        configSaveTask?.cancel()
        configSaveTask = Task { [presetStore] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            presetStore.saveConfig(snapshot)
        }
    }

    public func refreshDevices() {
        let devices = CaptureSessionEngine.discoverVideoDevices()
        availableDevices = devices
        if selectedSourceID != Self.syntheticSourceID && !devices.contains(where: { $0.uniqueID == selectedSourceID }) {
            selectedSourceID = CaptureSessionEngine.pickPreferredDevice(from: devices)?.uniqueID ?? Self.syntheticSourceID
        }
    }

    public var activeSourceDisplayName: String {
        if selectedSourceID == Self.syntheticSourceID {
            return "Synthetic Stress Test"
        }
        return availableDevices.first(where: { $0.uniqueID == selectedSourceID })?.localizedName ?? "Camera"
    }

    // MARK: - Capture Lifecycle

    public func toggleCapture() {
        if isRunning {
            stopCapture()
        } else {
            startCapture()
        }
    }

    public func startCapture() {
        stopCapture()
        errorMessage = nil

        do {
            if pipeline == nil {
                pipeline = try MetalVideoPipeline()
            }
        } catch {
            errorMessage = "Metal pipeline init failed: \(error.localizedDescription)"
            return
        }

        guard let activePipeline = pipeline else { return }
        activePipeline.resetState()

        if selectedSourceID == Self.syntheticSourceID {
            startSyntheticFeed(pipeline: activePipeline)
            return
        }

        guard let device = availableDevices.first(where: { $0.uniqueID == selectedSourceID }) else {
            errorMessage = "Selected camera not found. Switching to Synthetic Stress Test."
            selectedSourceID = Self.syntheticSourceID
            startSyntheticFeed(pipeline: activePipeline)
            return
        }

        let authStatus = AVCaptureDevice.authorizationStatus(for: .video)
        switch authStatus {
        case .authorized:
            beginLiveCapture(device: device, pipeline: activePipeline)
        case .notDetermined:
            Task {
                let granted = await AVCaptureDevice.requestAccess(for: .video)
                if granted {
                    self.beginLiveCapture(device: device, pipeline: activePipeline)
                } else {
                    self.errorMessage = "Camera permission denied. Grant access in System Settings or pick Synthetic Stress Test."
                }
            }
        case .denied, .restricted:
            errorMessage = "Camera permission denied. Grant access in System Settings or pick Synthetic Stress Test."
        @unknown default:
            errorMessage = "Unknown camera authorization status."
        }
    }

    public func toggleSyphon() {
        setSyphonEnabled(!syphonEnabled)
    }

    public func setSyphonEnabled(_ enabled: Bool) {
        if enabled {
            syphonPublisher.wantsTransparentAlpha = syphonTransparentCutout
            let dev = pipeline?.device ?? MTLCreateSystemDefaultDevice()
            let ok = syphonPublisher.setEnabled(true, device: dev)
            syphonAvailable = SyphonMetalPublisher.isFrameworkAvailable
            if ok {
                syphonEnabled = true
                runtime.withLock { $0.syphonEnabled = true }
                showStatus("Syphon live: \"\(SyphonMetalPublisher.defaultServerName)\" (select in OBS Syphon Client)")
            } else {
                syphonEnabled = false
                runtime.withLock { $0.syphonEnabled = false }
                errorMessage = "Syphon unavailable: \(syphonPublisher.lastError ?? "Syphon.framework not found")"
            }
        } else {
            syphonPublisher.setEnabled(false)
            syphonEnabled = false
            runtime.withLock { $0.syphonEnabled = false }
            showStatus("Syphon output stopped")
        }
    }

    // MARK: - Audio Beat-Reactive Modulation

    public func setAudioReactiveEnabled(_ enabled: Bool) {
        config.audioReactiveEnabled = enabled
        audioBeatEngine.sensitivity = config.audioReactiveSensitivity
        if enabled {
            let source = config.audioBeatSource
            audioBeatEngine.start(source: source) { [weak self] ok, err in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if ok {
                        let label = source == .systemAudio ? "System Audio / Spotify" : "Microphone"
                        self.showStatus("Audio Beat Reactivity active (\(label))")
                    } else {
                        self.config.audioReactiveEnabled = false
                        self.errorMessage = err ?? "Audio beat reactivity failed to start."
                    }
                }
            }
        } else {
            audioBeatEngine.stop()
            audioBeatPulse = 0.0
        }
    }

    public func setAudioBeatSource(_ source: AudioBeatSource) {
        config.audioBeatSource = source
        if config.audioReactiveEnabled {
            setAudioReactiveEnabled(true)
        }
    }

    // MARK: - Portable .fxpack Export / Import

    public func exportFXPack() {
        let panel = NSSavePanel()
        panel.title = "Export Portable .fxpack Bundle"
        panel.nameFieldStringValue = "\(config.creativeFXMode == .off ? "StudioLook" : config.creativeFXMode.displayName.replacingOccurrences(of: " ", with: "_")).fxpack"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, var url = panel.url else { return }
        if url.pathExtension.lowercased() != "fxpack" {
            url.appendPathExtension("fxpack")
        }
        let packName = url.deletingPathExtension().lastPathComponent
        do {
            _ = try FXPackManager.exportPack(name: packName, config: config, to: url)
            showStatus("Exported .fxpack: \(url.lastPathComponent)")
        } catch {
            errorMessage = "Export .fxpack failed: \(error.localizedDescription)"
        }
    }

    public func importFXPack() {
        let panel = NSOpenPanel()
        panel.title = "Import .fxpack Bundle"
        panel.allowedContentTypes = [
            UTType(filenameExtension: "fxpack") ?? .zip,
            .zip,
        ]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let imported = try FXPackManager.importPack(from: url)
            let profileChanged = config.captureProfile != imported.config.captureProfile
                || config.wireFormatPreference != imported.config.wireFormatPreference
            config = imported.config
            customPresets = presetStore.savePreset(name: imported.manifest.name, config: imported.config)
            discoveredLUTs = presetStore.discoverLUTs()
            discoveredBackgrounds = presetStore.discoverBackgrounds()
            if profileChanged {
                restartCaptureIfRunning()
            }
            showStatus("Imported .fxpack: \(imported.manifest.name)")
        } catch {
            errorMessage = "Import .fxpack failed: \(error.localizedDescription)"
        }
    }

    public func updateAudioSensitivity(_ value: Float) {
        config.audioReactiveSensitivity = value
        audioBeatEngine.sensitivity = value
    }

    // MARK: - Twitch / Kick / Stream Deck Local HTTP FX Trigger Server

    public func setFXServerEnabled(_ enabled: Bool) {
        if enabled {
            do {
                try fxTriggerServer.start()
                fxServerRunning = fxTriggerServer.isRunning
                fxServerPort = fxTriggerServer.port
                showStatus("FX Webhook Server listening on http://127.0.0.1:\(fxServerPort)")
            } catch {
                fxServerRunning = false
                errorMessage = "FX Webhook Server failed: \(error.localizedDescription)"
            }
        } else {
            fxTriggerServer.stop()
            fxServerRunning = false
            showStatus("FX Webhook Server stopped")
        }
    }

    public func triggerDemoSubBurst() {
        triggerFXBurst(FXBurstRequest(
            mode: .neonFringeTrail,
            palette: .cyberpunkSpectrum,
            backdropMode: syphonEnabled ? .transparentAlpha : nil,
            duration: 5.0,
            trailDecay: 0.91,
            outlineWidth: 6.0,
            glowStrength: 0.96,
            bannerText: "NEW SUBSCRIBER!",
            bannerSubtitle: "LIVE STREAM ALERT BURST"
        ))
    }

    public func triggerFXBurst(_ request: FXBurstRequest) {
        if preBurstConfig == nil {
            preBurstConfig = config
        }
        burstRestoreTask?.cancel()

        let mode = request.mode ?? .neonFringeTrail
        config.comparisonMode = .processed
        config.creativeFXMode = mode
        if let palette = request.palette { config.creativeFXPalette = palette }
        if let backdrop = request.backdropMode { config.creativeFXBackdropMode = backdrop }
        if let decay = request.trailDecay { config.creativeFXTrailDecay = max(0, min(0.95, decay)) }
        if let width = request.outlineWidth { config.creativeFXOutlineWidth = max(1, min(12, width)) }
        if let glow = request.glowStrength { config.creativeFXGlowStrength = max(0, min(1, glow)) }

        if let banner = request.bannerText, !banner.isEmpty {
            config.behindOverlayMode = .broadcastTitle
            config.behindOverlayTitle = banner
            if let sub = request.bannerSubtitle {
                config.behindOverlaySubtitle = sub
            }
        }

        let dur = max(0.5, min(60.0, request.duration ?? 5.0))
        activeBurstLabel = "\(mode.displayName) (\(String(format: "%.0fs", dur)))"
        showStatus("FX Burst: \(mode.displayName) for \(String(format: "%.1fs", dur))")

        burstRestoreTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(dur * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.restoreFromBurst()
        }
    }

    public func applyTriggerPreset(_ request: FXBurstRequest) {
        burstRestoreTask?.cancel()
        preBurstConfig = nil
        activeBurstLabel = nil

        if let mode = request.mode { config.creativeFXMode = mode }
        if let palette = request.palette { config.creativeFXPalette = palette }
        if let backdrop = request.backdropMode { config.creativeFXBackdropMode = backdrop }
        if let decay = request.trailDecay { config.creativeFXTrailDecay = max(0, min(0.95, decay)) }
        if let width = request.outlineWidth { config.creativeFXOutlineWidth = max(1, min(12, width)) }
        if let glow = request.glowStrength { config.creativeFXGlowStrength = max(0, min(1, glow)) }
        if let banner = request.bannerText {
            config.behindOverlayMode = banner.isEmpty ? .off : .broadcastTitle
            config.behindOverlayTitle = banner
        }
        if let sub = request.bannerSubtitle {
            config.behindOverlaySubtitle = sub
        }
        showStatus("Webhook applied FX preset: \(config.creativeFXMode.displayName)")
    }

    public func restoreFromBurst() {
        burstRestoreTask?.cancel()
        burstRestoreTask = nil
        if let saved = preBurstConfig {
            config = saved
            preBurstConfig = nil
        } else {
            config.creativeFXMode = .off
        }
        activeBurstLabel = nil
    }

    public func applyOverlayTextRequest(_ request: OverlayTextRequest) {
        if preOverlayState == nil && request.duration != nil {
            preOverlayState = (config.behindOverlayMode, config.behindOverlayTitle, config.behindOverlaySubtitle)
        }
        overlayRestoreTask?.cancel()

        if request.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            config.behindOverlayMode = .off
            preOverlayState = nil
            return
        }

        config.behindOverlayMode = .broadcastTitle
        config.behindOverlayTitle = request.title
        if let sub = request.subtitle {
            config.behindOverlaySubtitle = sub
        }
        showStatus("Behind-Subject Title: \(request.title)")

        if let dur = request.duration, dur > 0 {
            overlayRestoreTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(min(120.0, dur) * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                if let prev = self.preOverlayState {
                    self.config.behindOverlayMode = prev.mode
                    self.config.behindOverlayTitle = prev.title
                    self.config.behindOverlaySubtitle = prev.subtitle
                    self.preOverlayState = nil
                } else {
                    self.config.behindOverlayMode = .off
                }
            }
        }
    }

    public func copyWebhookCurlCommand() {
        let cmd = """
        curl -X POST http://127.0.0.1:\(fxServerPort)/fx/burst -H 'Content-Type: application/json' -d '{"mode":"neonFringeTrail","palette":"cyberpunkSpectrum","duration":5,"bannerText":"NEW SUB!"}'
        """
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        showStatus("Copied Twitch / Stream Deck webhook curl to clipboard")
    }

    private func wireFXTriggerServerCallbacks() {
        fxTriggerServer.onGetHealth = { [weak self] in
            guard let self else {
                return FXTriggerHealthSnapshot(
                    port: FXTriggerServer.defaultPort,
                    creativeFXMode: "off",
                    creativeFXPalette: "cyberpunkSpectrum",
                    behindOverlayMode: "off",
                    burstActive: false,
                    audioReactiveEnabled: false,
                    audioPulse: 0
                )
            }
            let snap = self.runtime.withLock { state -> (VideoPipelineConfig, Float) in
                (state.config, state.audioBeatEngine?.currentPulse ?? 0)
            }
            return FXTriggerHealthSnapshot(
                port: self.fxTriggerServer.port,
                creativeFXMode: snap.0.creativeFXMode.rawValue,
                creativeFXPalette: snap.0.creativeFXPalette.rawValue,
                behindOverlayMode: snap.0.behindOverlayMode.rawValue,
                burstActive: false,
                audioReactiveEnabled: snap.0.audioReactiveEnabled,
                audioPulse: snap.1
            )
        }
        fxTriggerServer.onTriggerBurst = { [weak self] req in
            Task { @MainActor [weak self] in
                self?.triggerFXBurst(req)
            }
        }
        fxTriggerServer.onSetPreset = { [weak self] req in
            Task { @MainActor [weak self] in
                self?.applyTriggerPreset(req)
            }
        }
        fxTriggerServer.onResetFX = { [weak self] in
            Task { @MainActor [weak self] in
                self?.restoreFromBurst()
            }
        }
        fxTriggerServer.onSetOverlayText = { [weak self] req in
            Task { @MainActor [weak self] in
                self?.applyOverlayTextRequest(req)
            }
        }
    }

    public func stopCapture() {
        syntheticTimer?.cancel()
        syntheticTimer = nil
        captureEngine.onFrame = nil
        captureEngine.stop()
        if isRecording {
            stopRecording()
        }
        isRunning = false
    }

    public func restartCaptureIfRunning() {
        guard isRunning else { return }
        startCapture()
    }

    public func useSyntheticFeedAndStart() {
        selectedSourceID = Self.syntheticSourceID
        startCapture()
    }

    private func beginLiveCapture(device: AVCaptureDevice, pipeline: MetalVideoPipeline) {
        let profile = config.captureProfile
        let wirePref = config.wireFormatPreference

        captureEngine.onFrame = { [weak self] pb, pts, _ in
            self?.enqueueFrame(pixelBuffer: pb, presentationTime: pts, pipeline: pipeline)
        }

        do {
            try captureEngine.start(device: device, profile: profile, wirePreference: wirePref)
            isRunning = true
            showStatus("Capturing \(device.localizedName) (\(captureEngine.activeWireCodecName))")
        } catch {
            errorMessage = "\(error.localizedDescription) — you can also run Synthetic Stress Test."
            isRunning = false
        }
    }

    private func startSyntheticFeed(pipeline: MetalVideoPipeline) {
        let generator = SyntheticFrameGenerator(width: 1280, height: 720)
        syntheticFrameIndex = 0

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.open360link.studio.synthetic", qos: .userInteractive))
        let interval = DispatchTimeInterval.milliseconds(33) // ~30 fps
        timer.schedule(deadline: .now(), repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let idx = self.syntheticFrameIndex
            self.syntheticFrameIndex &+= 1
            guard let pb = try? generator.makeFrame(frameIndex: idx) else { return }
            let pts = CMTime(value: Int64(idx), timescale: 30)
            self.enqueueFrame(pixelBuffer: pb, presentationTime: pts, pipeline: pipeline)
        }
        syntheticTimer = timer
        isRunning = true
        timer.resume()
        showStatus("Running Synthetic Stress Test (1280×720)")
    }

    private func enqueueFrame(pixelBuffer: CVPixelBuffer, presentationTime: CMTime, pipeline: MetalVideoPipeline) {
        let shouldProcess = runtime.withLock { state -> Bool in
            if state.inFlightFrames >= 2 {
                return false
            }
            state.inFlightFrames += 1
            return true
        }
        guard shouldProcess else { return }

        let boxedPipeline = UncheckedSendableBox(value: pipeline)
        let boxedBuffer = UncheckedSendableBox(value: pixelBuffer)

        processingQueue.async { [weak self] in
            guard let self else { return }

            let snapshot = self.runtime.withLock { state -> (VideoPipelineConfig, (any VideoFrameSink)?, (any MetalTextureSink)?, VideoToolboxRecorder?, Float) in
                let sink = state.sinkEnabled ? state.sink : nil
                let mSink: (any MetalTextureSink)? = state.syphonEnabled ? state.syphonSink : nil
                let pulse: Float = state.config.audioReactiveEnabled ? (state.audioBeatEngine?.currentPulse ?? 0.0) : 0.0
                return (state.config, sink, mSink, state.recorder, pulse)
            }

            do {
                try boxedPipeline.value.processPixelBufferPipelined(
                    boxedBuffer.value,
                    config: snapshot.0,
                    presentationTime: presentationTime,
                    sink: snapshot.1,
                    metalSink: snapshot.2,
                    audioPulse: snapshot.4
                ) { [weak self] result in
                    guard let self else { return }
                    defer {
                        self.runtime.withLock {
                            $0.inFlightFrames = max(0, $0.inFlightFrames - 1)
                        }
                    }

                    switch result {
                    case .success(let output):
                        self.frameBuffer.publishDirect(texture: output.texture)

                        let now = CFAbsoluteTimeGetCurrent()
                        let shouldPublishTelemetry = self.runtime.withLock { state -> Bool in
                            state.lastInputPixelBuffer = boxedBuffer.value
                            state.lastOutputPixelBuffer = output.pixelBuffer
                            state.lastOutputTexture = output.texture
                            state.lastTelemetry = output.telemetry
                            if now - state.lastTelemetryPublish >= 0.12 {
                                state.lastTelemetryPublish = now
                                return true
                            }
                            return false
                        }

                        if let recorder = snapshot.3, let outPB = output.pixelBuffer {
                            let recPTS: CMTime = self.runtime.withLock { state in
                                if let start = state.recordingStartPTS {
                                    return CMTimeSubtract(presentationTime, start)
                                }
                                state.recordingStartPTS = presentationTime
                                return .zero
                            }
                            try? recorder.append(outPB, presentationTime: recPTS)
                        }

                        if shouldPublishTelemetry {
                            let tel = output.telemetry
                            let pulse = snapshot.4
                            Task { @MainActor [weak self] in
                                self?.telemetry = tel
                                self?.audioBeatPulse = pulse
                            }
                        }

                    case .failure(let error):
                        let msg = error.localizedDescription
                        Task { @MainActor [weak self] in
                            self?.errorMessage = msg
                        }
                    }
                }
            } catch {
                self.runtime.withLock {
                    $0.inFlightFrames = max(0, $0.inFlightFrames - 1)
                }
                let msg = error.localizedDescription
                Task { @MainActor [weak self] in
                    self?.errorMessage = msg
                }
            }
        }
    }

    // MARK: - Recording

    public func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    public func startRecording() {
        guard !isRecording else { return }
        let fm = FileManager.default
        let moviesDir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Movies/Open360Link-Studio", isDirectory: true)
        do {
            try fm.createDirectory(at: moviesDir, withIntermediateDirectories: true)
            let url = moviesDir.appendingPathComponent("open360-\(Self.timestampSlug()).mp4")
            let dims = runtime.withLock { state -> (Int, Int) in
                if let pb = state.lastOutputPixelBuffer {
                    return (CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb))
                }
                return (config.captureProfile.outputWidth, config.captureProfile.outputHeight)
            }
            let fps = max(15.0, min(60.0, config.captureProfile.targetFPS))
            let bitrate = dims.0 >= 3840 ? 28_000_000 : 14_000_000
            let recorder = VideoToolboxRecorder(
                outputURL: url,
                width: dims.0,
                height: dims.1,
                codec: recordingCodec,
                bitrate: bitrate,
                fps: fps
            )
            try recorder.start(realTime: true)
            runtime.withLock {
                $0.recorder = recorder
                $0.recordingStartPTS = nil
            }
            recordingURL = url
            isRecording = true
            showStatus("Recording \(recordingCodec.rawValue.uppercased()) to \(url.lastPathComponent)")
        } catch {
            errorMessage = "Recording failed: \(error.localizedDescription)"
        }
    }

    public func stopRecording() {
        guard let recorder = runtime.withLock({ state -> VideoToolboxRecorder? in
            let r = state.recorder
            state.recorder = nil
            state.recordingStartPTS = nil
            return r
        }) else {
            isRecording = false
            return
        }
        isRecording = false
        let savedURL = recordingURL
        Task {
            do {
                try await recorder.finish()
                if let savedURL {
                    showStatus("Saved \(savedURL.lastPathComponent)")
                }
            } catch {
                errorMessage = "Finalize recording failed: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Snapshots & A/B Pack

    public func captureSnapshot() {
        let captured = runtime.withLock { state -> (CVPixelBuffer?, MTLTexture?) in
            (state.lastOutputPixelBuffer, state.lastOutputTexture)
        }
        guard captured.0 != nil || captured.1 != nil else {
            errorMessage = "No frame available yet. Start preview first."
            return
        }
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Pictures/Open360Link-Studio", isDirectory: true)
        let outURL = dir.appendingPathComponent("snapshot-\(Self.timestampSlug()).png")
        do {
            if let pb = captured.0 {
                try SnapshotExporter.savePNG(pixelBuffer: pb, to: outURL)
            } else if let tex = captured.1 {
                try SnapshotExporter.saveTexturePNG(texture: tex, to: outURL)
            }
            lastSnapshotURL = outURL
            showStatus("Saved \(outURL.lastPathComponent)")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Exports `raw.png`, `model_a.png`, `model_b.png`, `alpha_a.png`, `alpha_b.png`, and `contact_sheet.png`.
    public func captureABSnapshotPack() {
        guard !isExportingABPack else { return }
        isExportingABPack = true
        errorMessage = nil

        let currentConfig = config
        let boxedSourcePB = UncheckedSendableBox(value: runtime.withLock { $0.lastInputPixelBuffer })
        let outDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Pictures/Open360Link-AB/\(Self.timestampSlug())", isDirectory: true)

        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
                let framePB: CVPixelBuffer
                if let existing = boxedSourcePB.value {
                    framePB = existing
                } else {
                    let gen = SyntheticFrameGenerator(width: 1280, height: 720)
                    framePB = try gen.makeFrame(frameIndex: 0)
                }

                let packPipeline = try MetalVideoPipeline()
                let modelA = currentConfig.primaryMattingEngine
                let modelB: MattingEngineChoice = currentConfig.secondaryMattingEngine != .off
                    ? currentConfig.secondaryMattingEngine
                    : (modelA == .visionBalanced ? .visionFast : .visionBalanced)

                var cfgA = currentConfig
                cfgA.primaryMattingEngine = modelA
                cfgA.secondaryMattingEngine = .off
                cfgA.comparisonMode = .processed
                if cfgA.backgroundStyle == .none {
                    cfgA.backgroundStyle = .gaussianBlur
                }

                var cfgB = currentConfig
                cfgB.primaryMattingEngine = modelB
                cfgB.secondaryMattingEngine = .off
                cfgB.comparisonMode = .processed
                if cfgB.backgroundStyle == .none {
                    cfgB.backgroundStyle = .gaussianBlur
                }

                let outA = try packPipeline.processPixelBuffer(framePB, config: cfgA, presentationTime: .zero)
                packPipeline.resetState()
                let outB = try packPipeline.processPixelBuffer(framePB, config: cfgB, presentationTime: .zero)

                let rawURL = outDir.appendingPathComponent("raw.png")
                let modelAURL = outDir.appendingPathComponent("model_a.png")
                let modelBURL = outDir.appendingPathComponent("model_b.png")
                let alphaAURL = outDir.appendingPathComponent("alpha_a.png")
                let alphaBURL = outDir.appendingPathComponent("alpha_b.png")
                let sheetURL = outDir.appendingPathComponent("contact_sheet.png")

                try SnapshotExporter.saveTexturePNG(texture: outA.rawTexture, to: rawURL)
                try SnapshotExporter.saveTexturePNG(texture: outA.texture, to: modelAURL)
                try SnapshotExporter.saveTexturePNG(texture: outB.texture, to: modelBURL)
                try SnapshotExporter.saveTexturePNG(texture: outA.alphaTextureA ?? outA.rawTexture, to: alphaAURL)
                try SnapshotExporter.saveTexturePNG(texture: outB.alphaTextureA ?? outB.rawTexture, to: alphaBURL)

                let rawCG = Self.cgImage(from: outA.rawTexture)
                let aCG = Self.cgImage(from: outA.texture)
                let bCG = Self.cgImage(from: outB.texture)
                let alphaACG = outA.alphaTextureA.flatMap { Self.cgImage(from: $0) }
                let alphaBCG = outB.alphaTextureA.flatMap { Self.cgImage(from: $0) }

                let tiles: [(String, CGImage?)] = [
                    ("Raw Input (\(outA.telemetry.wireCodec))", rawCG),
                    ("Model A: \(modelA.shortName) (\(String(format: "%.1fms", outA.telemetry.mattingMs)))", aCG),
                    ("Model B: \(modelB.shortName) (\(String(format: "%.1fms", outB.telemetry.mattingMs)))", bCG),
                    ("Alpha A: \(modelA.shortName)", alphaACG),
                    ("Alpha B: \(modelB.shortName)", alphaBCG),
                    ("Guided: \(currentConfig.guidedFilterEnabled ? "ON" : "OFF") | Spill: \(currentConfig.spillRemovalEnabled ? "ON" : "OFF")", bCG),
                ]
                try Self.renderContactSheet(tiles: tiles, columns: 3, tileWidth: 640, tileHeight: 360, to: sheetURL)

                await MainActor.run { [weak self] in
                    self?.lastABPackURL = outDir
                    self?.isExportingABPack = false
                    self?.showStatus("Saved A/B pack to \(outDir.lastPathComponent)")
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.isExportingABPack = false
                    self?.errorMessage = "A/B pack failed: \(error.localizedDescription)"
                }
            }
        }
    }

    // MARK: - File Pickers

    public func chooseBackgroundFile(isVideo: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if isVideo {
            panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        } else {
            panel.allowedContentTypes = [.image, .png, .jpeg, .heic]
        }
        if panel.runModal() == .OK, let url = panel.url {
            config.backgroundStyle = isVideo ? .customVideo(url) : .customImage(url)
            showStatus("Backdrop: \(url.lastPathComponent)")
        }
    }

    public func chooseCustomLUT() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let cubeType = UTType(filenameExtension: "cube") {
            panel.allowedContentTypes = [cubeType]
        }
        if panel.runModal() == .OK, let url = panel.url {
            config.lutChoice = .custom(url)
            showStatus("LUT: \(url.lastPathComponent)")
        }
    }

    public func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    public func showStatus(_ message: String) {
        statusMessage = message
        statusTask?.cancel()
        statusTask = Task {
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            if !Task.isCancelled {
                statusMessage = nil
            }
        }
    }

    // MARK: - Helpers

    private nonisolated static func timestampSlug() -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        return fmt.string(from: Date())
    }

    private nonisolated static func cgImage(from texture: MTLTexture) -> CGImage? {
        let w = texture.width
        let h = texture.height
        let region = MTLRegionMake2D(0, 0, w, h)
        var rgba = [UInt8](repeating: 255, count: w * h * 4)

        switch texture.pixelFormat {
        case .rgba16Float:
            var raw = [UInt16](repeating: 0, count: w * h * 4)
            raw.withUnsafeMutableBytes { buf in
                texture.getBytes(buf.baseAddress!, bytesPerRow: w * 8, from: region, mipmapLevel: 0)
            }
            for i in 0..<(w * h) {
                let p = i * 4
                rgba[p] = UInt8(max(0, min(1, Float(Float16(bitPattern: raw[p])))) * 255.0 + 0.5)
                rgba[p + 1] = UInt8(max(0, min(1, Float(Float16(bitPattern: raw[p + 1])))) * 255.0 + 0.5)
                rgba[p + 2] = UInt8(max(0, min(1, Float(Float16(bitPattern: raw[p + 2])))) * 255.0 + 0.5)
            }
        case .r16Float:
            var raw = [UInt16](repeating: 0, count: w * h)
            raw.withUnsafeMutableBytes { buf in
                texture.getBytes(buf.baseAddress!, bytesPerRow: w * 2, from: region, mipmapLevel: 0)
            }
            for i in 0..<(w * h) {
                let v = UInt8(max(0, min(1, Float(Float16(bitPattern: raw[i])))) * 255.0 + 0.5)
                let p = i * 4
                rgba[p] = v; rgba[p + 1] = v; rgba[p + 2] = v
            }
        default:
            return nil
        }

        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private nonisolated static func renderContactSheet(
        tiles: [(String, CGImage?)],
        columns: Int,
        tileWidth: Int,
        tileHeight: Int,
        to url: URL
    ) throws {
        let rows = max(1, (tiles.count + columns - 1) / columns)
        let labelH = 28
        let pad = 8
        let canvasW = columns * tileWidth + (columns + 1) * pad
        let canvasH = rows * (tileHeight + labelH) + (rows + 1) * pad

        guard let ctx = CGContext(
            data: nil,
            width: canvasW,
            height: canvasH,
            bitsPerComponent: 8,
            bytesPerRow: canvasW * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            throw VideoEngineError.snapshotError("Failed to create contact sheet CGContext")
        }

        ctx.setFillColor(CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: canvasW, height: canvasH))

        let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, 14, nil)
        let textAttrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0.94, green: 0.96, blue: 0.98, alpha: 1.0),
        ]

        for (index, tile) in tiles.enumerated() {
            let col = index % columns
            let row = index / columns
            let x = pad + col * (tileWidth + pad)
            let yTop = canvasH - pad - row * (tileHeight + labelH + pad)
            let imageRect = CGRect(x: x, y: yTop - labelH - tileHeight, width: tileWidth, height: tileHeight)
            let barRect = CGRect(x: x, y: yTop - labelH, width: tileWidth, height: labelH)

            ctx.setFillColor(CGColor(red: 0.13, green: 0.15, blue: 0.18, alpha: 1.0))
            ctx.fill(barRect)
            ctx.setFillColor(CGColor(red: 0.03, green: 0.03, blue: 0.04, alpha: 1.0))
            ctx.fill(imageRect)

            if let img = tile.1 {
                ctx.draw(img, in: imageRect)
            }

            let attr = NSAttributedString(string: tile.0, attributes: textAttrs)
            let line = CTLineCreateWithAttributedString(attr)
            ctx.textPosition = CGPoint(x: CGFloat(x + 10), y: barRect.minY + 8)
            CTLineDraw(line, ctx)
        }

        guard let outImage = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw VideoEngineError.snapshotError("Failed to finalize contact sheet PNG")
        }
        CGImageDestinationAddImage(dest, outImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw VideoEngineError.snapshotError("CGImageDestinationFinalize failed for \(url.path)")
        }
    }
}
