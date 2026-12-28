import AVFoundation
import Open360LinkKit
import Open360LinkVideoEngine
import SwiftUI

private enum BackgroundStyleTag: String, CaseIterable, Identifiable {
    case none = "None"
    case gaussianBlur = "Gaussian Blur"
    case depthBokeh = "Depth Bokeh"
    case customImage = "Custom Image"
    case customVideo = "Custom Video"

    var id: String { rawValue }

    static func from(_ style: Open360LinkVideoEngine.BackgroundStyle) -> BackgroundStyleTag {
        switch style {
        case .none: return .none
        case .gaussianBlur: return .gaussianBlur
        case .depthBokeh: return .depthBokeh
        case .customImage: return .customImage
        case .customVideo: return .customVideo
        }
    }
}

private enum LUTTag: String, CaseIterable, Identifiable {
    case none = "None"
    case naturalClean = "Natural Clean"
    case warmStudio = "Warm Studio"
    case tealCinema = "Teal Cinema"
    case custom = "Custom .cube"

    var id: String { rawValue }

    static func from(_ choice: CubeLUTChoice) -> LUTTag {
        switch choice {
        case .none: return .none
        case .naturalClean: return .naturalClean
        case .warmStudio: return .warmStudio
        case .tealCinema: return .tealCinema
        case .custom: return .custom
        }
    }
}

public struct StudioWindowView: View {
    @ObservedObject public var cameraVM: CameraViewModel
    @ObservedObject public var studioVM: StudioViewModel
    @ObservedObject private var hostBridge = StudioHostBridge.shared

    private let brandGreen = Color(red: 0.0, green: 0.85, blue: 0.44)
    private let canvasBG = Color(red: 0.055, green: 0.059, blue: 0.071)
    private let chromeBG = Color(red: 0.095, green: 0.102, blue: 0.12)

    public init(cameraVM: CameraViewModel, studioVM: StudioViewModel) {
        self.cameraVM = cameraVM
        self.studioVM = studioVM
    }

    public var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider().background(Color.white.opacity(0.08))

            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    previewCanvas
                    Divider().background(Color.white.opacity(0.08))
                    comparisonBar
                }

                Divider().background(Color.white.opacity(0.08))

                controlsSidebar
                    .frame(width: 300)
                    .background(chromeBG)
            }
        }
        .background(canvasBG)
        .preferredColorScheme(.dark)
        .frame(minWidth: 1060, minHeight: 680)
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Picker("Source", selection: $studioVM.selectedSourceID) {
                    ForEach(studioVM.availableDevices, id: \.uniqueID) { device in
                        Text(device.localizedName).tag(device.uniqueID)
                    }
                    Divider()
                    Text("Synthetic Stress Test (Hair & Glasses)")
                        .tag(StudioViewModel.syntheticSourceID)
                }
                .labelsHidden()
                .frame(width: 225)
                .controlSize(.small)

                Button {
                    studioVM.refreshDevices()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Refresh video capture devices")
            }

            Button {
                studioVM.toggleCapture()
            } label: {
                Label(
                    studioVM.isRunning ? "Stop" : "Start",
                    systemImage: studioVM.isRunning ? "stop.fill" : "play.fill"
                )
                .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(studioVM.isRunning ? .red.opacity(0.85) : brandGreen)
            .controlSize(.small)

            Divider().frame(height: 18)

            HStack(spacing: 4) {
                Button {
                    studioVM.toggleRecording()
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(studioVM.isRecording ? Color.red : Color.secondary)
                            .frame(width: 7, height: 7)
                        Text(studioVM.isRecording ? "Stop Rec" : "Record")
                            .font(.caption.weight(.semibold))
                    }
                }
                .buttonStyle(.bordered)
                .tint(studioVM.isRecording ? .red : nil)
                .controlSize(.small)

                Picker("Codec", selection: $studioVM.recordingCodec) {
                    Text("HEVC").tag(VideoCodecChoice.hevc)
                    Text("H.264").tag(VideoCodecChoice.h264)
                }
                .labelsHidden()
                .frame(width: 72)
                .controlSize(.small)
                .disabled(studioVM.isRecording)
            }

            Button {
                studioVM.captureSnapshot()
            } label: {
                Label("Snapshot", systemImage: "camera")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                studioVM.captureABSnapshotPack()
            } label: {
                if studioVM.isExportingABPack {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Label("Capture A/B Pack", systemImage: "square.grid.2x2")
                        .font(.caption.weight(.medium))
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(studioVM.isExportingABPack)

            Spacer()

            syphonPill
            virtualCameraPill
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(chromeBG)
    }

    private var syphonPill: some View {
        Button {
            studioVM.toggleSyphon()
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(
                        studioVM.syphonEnabled
                            ? Color.cyan
                            : (studioVM.syphonAvailable ? Color.white.opacity(0.45) : Color.secondary)
                    )
                    .frame(width: 7, height: 7)
                Text(studioVM.syphonEnabled ? "Syphon: Live" : "Syphon (OBS)")
                    .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                (studioVM.syphonEnabled ? Color.cyan : Color.white).opacity(studioVM.syphonEnabled ? 0.2 : 0.08),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .stroke(
                        studioVM.syphonEnabled ? Color.cyan.opacity(0.65) : Color.white.opacity(0.14),
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .help("Publish zero-copy transparent Metal texture to OBS Syphon Client (no green screen)")
    }

    private var virtualCameraPill: some View {
        Button {
            if hostBridge.virtualCameraAvailable {
                let next = !hostBridge.virtualCameraEnabled
                if let handler = hostBridge.onSetVirtualCameraEnabled {
                    handler(next)
                } else {
                    hostBridge.virtualCameraEnabled = next
                }
            } else if let install = hostBridge.onInstallVirtualCamera {
                install()
            } else {
                studioVM.showStatus("Virtual Camera requires the signed Open360LinkStudio host app.")
            }
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(
                        hostBridge.virtualCameraEnabled
                            ? brandGreen
                            : (hostBridge.virtualCameraAvailable ? Color.yellow : Color.secondary)
                    )
                    .frame(width: 7, height: 7)
                Text(
                    hostBridge.virtualCameraAvailable
                        ? (hostBridge.virtualCameraEnabled ? "Virtual Cam: Live" : "Virtual Cam: Off")
                        : "Virtual Cam: \(hostBridge.virtualCameraStatusText)"
                )
                .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                (hostBridge.virtualCameraEnabled ? brandGreen : Color.white).opacity(hostBridge.virtualCameraEnabled ? 0.2 : 0.08),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .stroke(
                        hostBridge.virtualCameraEnabled ? brandGreen.opacity(0.6) : Color.white.opacity(0.14),
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .help(hostBridge.virtualCameraAvailable ? "Toggle Virtual Camera output" : "Install Virtual Camera System Extension")
    }

    // MARK: - Center Preview Canvas

    private var previewCanvas: some View {
        ZStack {
            canvasBG

            MetalPreviewView(
                frameBuffer: studioVM.frameBuffer,
                comparisonMode: studioVM.config.comparisonMode,
                splitPosition: $studioVM.config.splitPosition,
                leftLabel: studioVM.config.comparisonMode == .dualModelAB
                    ? studioVM.config.primaryMattingEngine.shortName
                    : (studioVM.config.comparisonMode == .splitRawVsProcessed ? "Raw" : nil),
                rightLabel: studioVM.config.comparisonMode == .dualModelAB
                    ? studioVM.config.secondaryMattingEngine.shortName
                    : (studioVM.config.comparisonMode == .splitRawVsProcessed ? "Processed" : nil)
            )

            // Floating telemetry HUD (top-left)
            VStack {
                HStack {
                    telemetryHUD
                    Spacer()
                }
                Spacer()
            }
            .padding(12)

            // Idle state call-to-action
            if !studioVM.isRunning {
                VStack(spacing: 12) {
                    Image(systemName: "video.badge.waveform")
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary)
                    Text("Open 360 Link Studio")
                        .font(.title3.weight(.semibold))
                    Text("Select your Insta360 Link 2 Pro or run the deterministic Synthetic Stress Test.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        Button("Start Preview") {
                            studioVM.startCapture()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(brandGreen)

                        Button("Synthetic Stress Test") {
                            studioVM.useSyntheticFeedAndStart()
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(24)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
            }

            // Bottom toast / error banner
            VStack(spacing: 6) {
                Spacer()
                if hostBridge.virtualCameraNeedsApproval {
                    HStack(spacing: 8) {
                        Image(systemName: "gear.badge.checkmark")
                            .foregroundColor(.yellow)
                        Text("Approve Open 360 Link Virtual Camera in System Settings → Login Items & Extensions → Camera Extensions.")
                            .font(.caption)
                            .lineLimit(2)
                        Spacer()
                        Button("Open System Settings") {
                            hostBridge.onOpenVirtualCameraSettings?()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.yellow)
                        .controlSize(.mini)
                        Button("Refresh") {
                            hostBridge.onRefreshVirtualCameraStatus?()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.yellow.opacity(0.45), lineWidth: 1))
                } else if let vcamErr = hostBridge.virtualCameraErrorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                        Text("Virtual Camera: \(vcamErr)")
                            .font(.caption)
                            .lineLimit(3)
                        Spacer()
                        Button("Dismiss") {
                            hostBridge.virtualCameraErrorMessage = nil
                        }
                        .buttonStyle(.borderless)
                        .font(.caption2)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.45), lineWidth: 1))
                }

                if let err = studioVM.errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                        Text(err)
                            .font(.caption)
                            .lineLimit(2)
                        Spacer()
                        Button("Dismiss") { studioVM.errorMessage = nil }
                            .buttonStyle(.borderless)
                            .font(.caption2)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.45), lineWidth: 1))
                } else if let msg = studioVM.statusMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(brandGreen)
                        Text(msg)
                            .font(.caption.weight(.medium))
                        if let packURL = studioVM.lastABPackURL, msg.contains("A/B pack") {
                            Button("Reveal") { studioVM.revealInFinder(packURL) }
                                .buttonStyle(.borderless)
                                .font(.caption.weight(.semibold))
                                .foregroundColor(brandGreen)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.black.opacity(0.75), in: Capsule())
                }
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var telemetryHUD: some View {
        let t = studioVM.telemetry
        return HStack(spacing: 10) {
            hudMetric("FPS", String(format: "%.1f", t.fps))
            hudMetric("Total", String(format: "%.1fms", t.totalMs))
            hudMetric("Matting", String(format: "%.1fms", t.mattingMs))
            if t.secondaryMattingMs > 0 || studioVM.config.comparisonMode == .dualModelAB {
                hudMetric("Model B", String(format: "%.1fms", t.secondaryMattingMs))
            }
            hudMetric("Guided", String(format: "%.1fms", t.guidedMs))
            if t.depthMs > 0 {
                hudMetric("Depth", String(format: "%.1fms", t.depthMs))
            }
            hudMetric("Wire", t.wireCodec)
            hudMetric("Out", t.width > 0 ? "\(t.width)×\(t.height)" : "—")
            hudMetric("VCam", hostBridge.virtualCameraEnabled ? "LIVE" : "OFF")
            if studioVM.syphonEnabled {
                hudMetric("Syphon", "ALPHA")
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.68), in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1))
    }

    private func hudMetric(_ label: String, _ value: String) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundColor(.white)
        }
    }

    // MARK: - Bottom A/B Comparison Bar

    private var comparisonBar: some View {
        HStack(spacing: 12) {
            Picker("Mode", selection: $studioVM.config.comparisonMode) {
                Text("Processed").tag(PreviewComparisonMode.processed)
                Text("Split Wipe").tag(PreviewComparisonMode.splitRawVsProcessed)
                Text("Model A vs B").tag(PreviewComparisonMode.dualModelAB)
                Text("Alpha Matte").tag(PreviewComparisonMode.alphaMatte)
                Text("Fringe Heatmap").tag(PreviewComparisonMode.edgeFringeHeatmap)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 460)
            .controlSize(.small)

            HStack(spacing: 4) {
                Text("A")
                    .font(.caption2.weight(.bold))
                    .foregroundColor(brandGreen)
                Picker("Model A", selection: $studioVM.config.primaryMattingEngine) {
                    ForEach(MattingEngineChoice.allCases) { engine in
                        Text(engine.isAvailable ? engine.shortName : "\(engine.shortName) (Missing)")
                            .tag(engine)
                    }
                }
                .labelsHidden()
                .frame(width: 118)
                .controlSize(.small)
            }

            HStack(spacing: 4) {
                Text("B")
                    .font(.caption2.weight(.bold))
                    .foregroundColor(.cyan)
                Picker("Model B", selection: $studioVM.config.secondaryMattingEngine) {
                    ForEach(MattingEngineChoice.allCases) { engine in
                        Text(engine.isAvailable ? engine.shortName : "\(engine.shortName) (Missing)")
                            .tag(engine)
                    }
                }
                .labelsHidden()
                .frame(width: 118)
                .controlSize(.small)
            }

            Spacer()

            if studioVM.config.comparisonMode == .splitRawVsProcessed || studioVM.config.comparisonMode == .dualModelAB {
                HStack(spacing: 6) {
                    Text(String(format: "Split %.0f%%", studioVM.config.splitPosition * 100))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button("50%") {
                        studioVM.config.splitPosition = 0.5
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(chromeBG)
    }

    // MARK: - Right Controls Sidebar

    private var controlsSidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                sidebarSection("Quick Presets") {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                        presetButton(
                            title: "Hybrid R×FG 60",
                            isActive: studioVM.config.captureProfile == .smooth1080p60
                                && studioVM.config.primaryMattingEngine == .hybridRVMVisionFG
                                && studioVM.config.backgroundStyle == .depthBokeh,
                            help: MattingEngineChoice.hybridRVMVisionFG.isAvailable
                                ? "1080p60, Hybrid RVM-960 × Vision-FG (async), Depth Bokeh (0.78), Guided+EMA+Spill"
                                : "Requires macOS 14+ and RVM 960×540 model"
                        ) {
                            applyPreset(
                                profile: .smooth1080p60,
                                engine: .hybridRVMVisionFG,
                                background: .depthBokeh,
                                blurIntensity: 0.78,
                                label: "Hybrid R×FG 60"
                            )
                        }
                        .disabled(!MattingEngineChoice.hybridRVMVisionFG.isAvailable)

                        presetButton(
                            title: "Hybrid 512×FG 60",
                            isActive: studioVM.config.captureProfile == .smooth1080p60
                                && studioVM.config.primaryMattingEngine == .hybridRVM512VisionFG
                                && studioVM.config.backgroundStyle == .depthBokeh,
                            help: MattingEngineChoice.hybridRVM512VisionFG.isAvailable
                                ? "1080p60 locked, Hybrid RVM-512 × Vision-FG (async), Depth Bokeh (0.78), Fast Guided+EMA+Spill"
                                : "Requires macOS 14+ and RVM 512×288 model"
                        ) {
                            applyPreset(
                                profile: .smooth1080p60,
                                engine: .hybridRVM512VisionFG,
                                background: .depthBokeh,
                                blurIntensity: 0.78,
                                label: "Hybrid 512×FG 60"
                            )
                        }
                        .disabled(!MattingEngineChoice.hybridRVM512VisionFG.isAvailable)

                        presetButton(
                            title: "Hybrid R×FG 4K→30",
                            isActive: studioVM.config.captureProfile == .studio4KTo1080p30
                                && studioVM.config.primaryMattingEngine == .hybridRVMVisionFG
                                && studioVM.config.backgroundStyle == .depthBokeh,
                            help: MattingEngineChoice.hybridRVMVisionFG.isAvailable
                                ? "4K→1080p30 supersampled, Hybrid RVM × Vision-FG, Depth Bokeh (0.78), Guided+EMA+Spill"
                                : "Requires macOS 14+ and RVM 960×540 model"
                        ) {
                            applyPreset(
                                profile: .studio4KTo1080p30,
                                engine: .hybridRVMVisionFG,
                                background: .depthBokeh,
                                blurIntensity: 0.78,
                                label: "Hybrid R×FG 4K→30"
                            )
                        }
                        .disabled(!MattingEngineChoice.hybridRVMVisionFG.isAvailable)

                        presetButton(
                            title: "Hybrid R×V 60",
                            isActive: studioVM.config.captureProfile == .smooth1080p60
                                && studioVM.config.primaryMattingEngine == .hybridRVMVision
                                && studioVM.config.backgroundStyle == .depthBokeh,
                            help: "1080p60, Hybrid RVM × Vision (async), Depth Bokeh (0.72), Guided+EMA+Spill"
                        ) {
                            applyPreset(
                                profile: .smooth1080p60,
                                engine: .hybridRVMVision,
                                background: .depthBokeh,
                                blurIntensity: 0.72,
                                label: "Hybrid R×V 60"
                            )
                        }
                        .disabled(!MattingEngineChoice.hybridRVMVision.isAvailable)

                        presetButton(
                            title: "Studio 30",
                            isActive: studioVM.config.captureProfile == .studio4KTo1080p30
                                && studioVM.config.primaryMattingEngine == .rvm960x540
                                && studioVM.config.backgroundStyle == .depthBokeh,
                            help: "4K→1080p30, RVM 960×540, Depth Bokeh (0.72)"
                        ) {
                            applyPreset(
                                profile: .studio4KTo1080p30,
                                engine: .rvm960x540,
                                background: .depthBokeh,
                                blurIntensity: 0.72,
                                label: "Studio 30"
                            )
                        }

                        presetButton(
                            title: "Crisp / Objects",
                            isActive: studioVM.config.captureProfile == .studio4KTo1080p30
                                && studioVM.config.primaryMattingEngine == .visionForegroundInstance
                                && studioVM.config.backgroundStyle == .depthBokeh,
                            help: MattingEngineChoice.visionForegroundInstance.isAvailable
                                ? "4K→1080p30, Vision ForegroundInstance, Depth Bokeh (0.72)"
                                : "Requires macOS 14 or newer"
                        ) {
                            applyPreset(
                                profile: .studio4KTo1080p30,
                                engine: .visionForegroundInstance,
                                background: .depthBokeh,
                                blurIntensity: 0.72,
                                label: "Crisp / Objects"
                            )
                        }
                        .disabled(!MattingEngineChoice.visionForegroundInstance.isAvailable)
                        presetButton(
                            title: "Hybrid R×FG 4K60",
                            isActive: studioVM.config.captureProfile == .metalfx1080p60To4K
                                && studioVM.config.primaryMattingEngine == .hybridRVMVisionFG
                                && studioVM.config.creativeFXMode == .off,
                            help: "MetalFX 1080p60 → 4K60, Hybrid RVM × Vision-FG, Depth Bokeh (0.78)"
                        ) {
                            applyPreset(
                                profile: .metalfx1080p60To4K,
                                engine: .hybridRVMVisionFG,
                                background: .depthBokeh,
                                blurIntensity: 0.78,
                                label: "Hybrid R×FG 4K60"
                            )
                        }
                        .disabled(!MattingEngineChoice.hybridRVMVisionFG.isAvailable)

                        presetButton(
                            title: "Neon Trail FX",
                            isActive: studioVM.config.creativeFXMode == .neonFringeTrail,
                            help: "Cyberpunk Neon Fringe Trail silhouette aura + motion trails (great for Twitch / Kick / OBS)"
                        ) {
                            applyCreativeFXPreset(
                                mode: .neonFringeTrail,
                                palette: .cyberpunkSpectrum,
                                backdrop: studioVM.syphonEnabled ? .transparentAlpha : .darkVoid,
                                trailDecay: 0.86,
                                outlineWidth: 4.5,
                                glow: 0.82,
                                label: "Neon Trail FX"
                            )
                        }

                        presetButton(
                            title: "Noir Echo FX",
                            isActive: studioVM.config.creativeFXMode == .silhouetteEcho,
                            help: "High-contrast monochrome silhouette motion echo (DJ / Boiler Room / music stream look)"
                        ) {
                            applyCreativeFXPreset(
                                mode: .silhouetteEcho,
                                palette: .cyberpunkSpectrum,
                                backdrop: studioVM.syphonEnabled ? .transparentAlpha : .darkVoid,
                                trailDecay: 0.88,
                                outlineWidth: 3.5,
                                glow: 0.70,
                                label: "Noir Echo FX"
                            )
                        }

                        presetButton(
                            title: "RGB Split FX",
                            isActive: studioVM.config.creativeFXMode == .rgbMotionSplit,
                            help: "3-frame delayed R/G/B silhouette motion trails (Spider-Verse / glitch look)"
                        ) {
                            applyCreativeFXPreset(
                                mode: .rgbMotionSplit,
                                palette: .cyberpunkSpectrum,
                                backdrop: studioVM.syphonEnabled ? .transparentAlpha : .darkVoid,
                                trailDecay: 0.80,
                                outlineWidth: 4.0,
                                glow: 0.85,
                                label: "RGB Split FX"
                            )
                        }
                    }

                    Divider().background(Color.white.opacity(0.08))

                    HStack(spacing: 6) {
                        TextField("Save current tuning…", text: $studioVM.newPresetName)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .onSubmit {
                                studioVM.saveCurrentPreset()
                            }
                        Button("+ Save") {
                            studioVM.saveCurrentPreset()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(studioVM.newPresetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if !studioVM.customPresets.isEmpty {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 95), spacing: 6)], alignment: .leading, spacing: 6) {
                            ForEach(studioVM.customPresets) { preset in
                                HStack(spacing: 3) {
                                    Button {
                                        studioVM.applyCustomPreset(preset)
                                    } label: {
                                        Text(preset.name)
                                            .font(.caption2.weight(.medium))
                                            .lineLimit(1)
                                    }
                                    .buttonStyle(.plain)
                                    Button {
                                        studioVM.deleteCustomPreset(preset)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 8, weight: .bold))
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Delete preset")
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(Color.white.opacity(0.08), in: Capsule())
                                .contextMenu {
                                    Button("Apply \(preset.name)") { studioVM.applyCustomPreset(preset) }
                                    Button("Delete \(preset.name)", role: .destructive) { studioVM.deleteCustomPreset(preset) }
                                }
                            }
                        }
                    }
                }

                sidebarSection("Creative FX (Twitch / Kick / OBS)") {
                    Picker("Effect", selection: $studioVM.config.creativeFXMode) {
                        ForEach(CreativeFXMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .controlSize(.small)

                    if studioVM.config.creativeFXMode != .off {
                        Picker("Palette", selection: $studioVM.config.creativeFXPalette) {
                            ForEach(CreativeFXPalette.allCases) { pal in
                                Text(pal.displayName).tag(pal)
                            }
                        }
                        .controlSize(.small)

                        Picker("FX Canvas", selection: $studioVM.config.creativeFXBackdropMode) {
                            ForEach(CreativeFXBackdropMode.allCases) { bg in
                                Text(bg.displayName).tag(bg)
                            }
                        }
                        .controlSize(.small)

                        studioSlider("Trail Echo", value: $studioVM.config.creativeFXTrailDecay, in: 0.0...0.95, format: "%.0f%%", scale: 100)
                        studioSlider("Outline Width", value: $studioVM.config.creativeFXOutlineWidth, in: 1.0...12.0, format: "%.1fpx")
                        studioSlider("Glow Bloom", value: $studioVM.config.creativeFXGlowStrength, in: 0.0...1.0, format: "%.0f%%", scale: 100)

                        Divider().background(Color.white.opacity(0.08))

                        Toggle("Audio / Mic Beat Reactive", isOn: Binding(
                            get: { studioVM.config.audioReactiveEnabled },
                            set: { studioVM.setAudioReactiveEnabled($0) }
                        ))
                        .toggleStyle(.switch)
                        .controlSize(.small)

                        if studioVM.config.audioReactiveEnabled {
                            VStack(alignment: .leading, spacing: 5) {
                                Picker("Audio Source", selection: Binding(
                                    get: { studioVM.config.audioBeatSource },
                                    set: { studioVM.setAudioBeatSource($0) }
                                )) {
                                    ForEach(AudioBeatSource.allCases) { src in
                                        Text(src.displayName).tag(src)
                                    }
                                }
                                .controlSize(.small)

                                HStack {
                                    Text("Beat Pulse")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text(String(format: "%.0f%%", studioVM.audioBeatPulse * 100))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundColor(.cyan)
                                }
                                GeometryReader { geo in
                                    ZStack(alignment: .leading) {
                                        Capsule().fill(Color.white.opacity(0.1))
                                        Capsule()
                                            .fill(LinearGradient(colors: [.cyan, brandGreen, .pink], startPoint: .leading, endPoint: .trailing))
                                            .frame(width: max(4, geo.size.width * CGFloat(studioVM.audioBeatPulse)))
                                    }
                                }
                                .frame(height: 6)

                                studioSlider(
                                    "Beat Sensitivity",
                                    value: Binding(
                                        get: { studioVM.config.audioReactiveSensitivity },
                                        set: { studioVM.updateAudioSensitivity($0) }
                                    ),
                                    in: 0.1...1.5,
                                    format: "%.0f%%",
                                    scale: 100
                                )
                            }
                        }
                    }

                    Divider().background(Color.white.opacity(0.08))

                    HStack(spacing: 6) {
                        Button {
                            studioVM.exportFXPack()
                        } label: {
                            Label("Export .fxpack", systemImage: "square.and.arrow.up")
                                .font(.caption2.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            studioVM.importFXPack()
                        } label: {
                            Label("Import .fxpack", systemImage: "square.and.arrow.down")
                                .font(.caption2.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Divider().background(Color.white.opacity(0.08))

                    Toggle("OBS Syphon Alpha Output", isOn: Binding(
                        get: { studioVM.syphonEnabled },
                        set: { studioVM.setSyphonEnabled($0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)

                    if studioVM.syphonEnabled {
                        Toggle("Transparent Subject Cutout", isOn: $studioVM.syphonTransparentCutout)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                        Text("In OBS: add Syphon Client → select \"Open 360 Link Studio (Alpha)\" → enable Allow Transparency.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                sidebarSection("Behind-Subject Overlay (AR)") {
                    Picker("Layer", selection: $studioVM.config.behindOverlayMode) {
                        ForEach(BehindSubjectOverlayMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .controlSize(.small)

                    if studioVM.config.behindOverlayMode == .broadcastTitle {
                        TextField("Headline (behind your head)", text: $studioVM.config.behindOverlayTitle)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                        TextField("Subtitle / Handle", text: $studioVM.config.behindOverlaySubtitle)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                        studioSlider("Vertical Position", value: $studioVM.config.behindOverlayVerticalPos, in: 0.15...0.85, format: "%.0f%%", scale: 100)
                        studioSlider("Title Scale", value: $studioVM.config.behindOverlayScale, in: 0.5...1.6, format: "%.2fx")
                        studioSlider("Opacity", value: $studioVM.config.behindOverlayOpacity, in: 0.1...1.0, format: "%.0f%%", scale: 100)
                    } else if studioVM.config.behindOverlayMode == .webURL {
                        TextField("https://streamelements.com/overlay/…", text: $studioVM.config.behindOverlayURL)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                        studioSlider("Opacity", value: $studioVM.config.behindOverlayOpacity, in: 0.1...1.0, format: "%.0f%%", scale: 100)
                        Text("Renders transparent browser alerts/chat behind your head & shoulders at 15 fps.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                sidebarSection("Twitch / Kick / Stream Deck API") {
                    Toggle("Local Webhook Server (:\(studioVM.fxServerPort))", isOn: Binding(
                        get: { studioVM.fxServerRunning },
                        set: { studioVM.setFXServerEnabled($0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)

                    HStack(spacing: 6) {
                        Button {
                            studioVM.triggerDemoSubBurst()
                        } label: {
                            Label("Test 5s Sub Burst", systemImage: "sparkles")
                                .font(.caption2.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.pink)
                        .controlSize(.small)

                        Button {
                            studioVM.copyWebhookCurlCommand()
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Copy POST /fx/burst curl command for Stream Deck / Streamer.bot")
                    }

                    if let burst = studioVM.activeBurstLabel {
                        HStack {
                            Text("Active Burst: \(burst)")
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(.pink)
                            Spacer()
                            Button("Cancel") { studioVM.restoreFromBurst() }
                                .buttonStyle(.borderless)
                                .font(.caption2)
                        }
                    }

                    if studioVM.fxServerRunning {
                        Text("POST http://127.0.0.1:\(studioVM.fxServerPort)/fx/burst  •  /fx/preset  •  /overlay/text")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }

                sidebarSection("Capture") {
                    Picker("Profile", selection: Binding(
                        get: { studioVM.config.captureProfile },
                        set: { newProfile in
                            studioVM.config.captureProfile = newProfile
                            studioVM.restartCaptureIfRunning()
                        }
                    )) {
                        ForEach(CaptureProfile.allCases) { profile in
                            Text(profile.displayName).tag(profile)
                        }
                    }
                    .controlSize(.small)

                    Picker("Wire Codec", selection: Binding(
                        get: { studioVM.config.wireFormatPreference },
                        set: { newPref in
                            studioVM.config.wireFormatPreference = newPref
                            studioVM.restartCaptureIfRunning()
                        }
                    )) {
                        Text("Auto 2vuy").tag(WireFormatPreference.auto2vuy)
                        Text("Force 2vuy").tag(WireFormatPreference.force2vuy)
                        Text("Force 420v").tag(WireFormatPreference.force420v)
                    }
                    .controlSize(.small)
                }

                sidebarSection("Background") {
                    let currentTag = BackgroundStyleTag.from(studioVM.config.backgroundStyle)
                    Picker("Style", selection: Binding(
                        get: { currentTag },
                        set: { tag in
                            switch tag {
                            case .none:
                                studioVM.config.backgroundStyle = .none
                            case .gaussianBlur:
                                studioVM.config.backgroundStyle = .gaussianBlur
                            case .depthBokeh:
                                studioVM.config.backgroundStyle = .depthBokeh
                            case .customImage:
                                studioVM.chooseBackgroundFile(isVideo: false)
                            case .customVideo:
                                studioVM.chooseBackgroundFile(isVideo: true)
                            }
                        }
                    )) {
                        ForEach(BackgroundStyleTag.allCases) { tag in
                            Text(tag.rawValue).tag(tag)
                        }
                    }
                    .controlSize(.small)

                    if case .customImage(let url) = studioVM.config.backgroundStyle {
                        HStack {
                            Text(url.lastPathComponent)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                            Button("Change…") { studioVM.chooseBackgroundFile(isVideo: false) }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }
                    } else if case .customVideo(let url) = studioVM.config.backgroundStyle {
                        HStack {
                            Text(url.lastPathComponent)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                            Button("Change…") { studioVM.chooseBackgroundFile(isVideo: true) }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }
                    }

                    if currentTag == .gaussianBlur || currentTag == .depthBokeh {
                        studioSlider("Blur Intensity", value: $studioVM.config.blurIntensity, in: 0...1, format: "%.0f%%", scale: 100)
                    }

                    if !studioVM.discoveredBackgrounds.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Studio Backdrops")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button {
                                    studioVM.refreshAssets()
                                } label: {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.caption2)
                                }
                                .buttonStyle(.borderless)
                                .help("Refresh ~/Pictures/Open360Link-Assets")
                            }
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 5) {
                                    ForEach(studioVM.discoveredBackgrounds, id: \.self) { url in
                                        let label = url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "_", with: " ")
                                        let isSelected: Bool = {
                                            switch studioVM.config.backgroundStyle {
                                            case .customImage(let cur), .customVideo(let cur):
                                                return cur == url
                                            default:
                                                return false
                                            }
                                        }()
                                        Button(label) {
                                            if StudioPresetStore.isVideoURL(url) {
                                                studioVM.config.backgroundStyle = .customVideo(url)
                                            } else {
                                                studioVM.config.backgroundStyle = .customImage(url)
                                            }
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                        .tint(isSelected ? brandGreen : nil)
                                    }
                                }
                            }
                        }
                    }
                }

                sidebarSection("Edge Refinement") {
                    Toggle("Guided Filter", isOn: $studioVM.config.guidedFilterEnabled)
                        .toggleStyle(.switch)
                        .controlSize(.small)

                    if studioVM.config.guidedFilterEnabled {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("Guided Diameter")
                                    .font(.caption)
                                Spacer()
                                Text("\(studioVM.config.guidedKernelDiameter)px")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Slider(
                                value: Binding(
                                    get: { Double(studioVM.config.guidedKernelDiameter) },
                                    set: { studioVM.config.guidedKernelDiameter = max(3, Int($0.rounded()) | 1) }
                                ),
                                in: 3...25,
                                step: 2
                            )
                            .controlSize(.small)
                        }

                        studioSlider("Guided Epsilon", value: $studioVM.config.guidedEpsilon, in: 0.0001...0.02, format: "%.4f")
                    }

                    Toggle("Temporal EMA", isOn: $studioVM.config.temporalEMAEnabled)
                        .toggleStyle(.switch)
                        .controlSize(.small)

                    Toggle("Spill Removal", isOn: $studioVM.config.spillRemovalEnabled)
                        .toggleStyle(.switch)
                        .controlSize(.small)

                    if studioVM.config.spillRemovalEnabled {
                        studioSlider("Spill Strength", value: $studioVM.config.spillStrength, in: 0...1, format: "%.0f%%", scale: 100)
                    }

                    studioSlider("Edge Rim Light", value: $studioVM.config.rimLightStrength, in: 0...1, format: "%.0f%%", scale: 100)
                }

                sidebarSection("Image Quality") {
                    Toggle("Low-Light Denoise", isOn: $studioVM.config.lowLightDenoiseEnabled)
                        .toggleStyle(.switch)
                        .controlSize(.small)

                    if studioVM.config.lowLightDenoiseEnabled {
                        studioSlider("Denoise Strength", value: $studioVM.config.denoiseStrength, in: 0...1, format: "%.0f%%", scale: 100)
                    }

                    Toggle("Face-Masked Skin Retouch", isOn: $studioVM.config.skinRetouchEnabled)
                        .toggleStyle(.switch)
                        .controlSize(.small)

                    if studioVM.config.skinRetouchEnabled {
                        studioSlider("Retouch Strength", value: $studioVM.config.skinRetouchStrength, in: 0...1, format: "%.0f%%", scale: 100)
                    }

                    studioSlider("GPU Sharpen", value: $studioVM.config.sharpenAmount, in: 0...1, format: "%.0f%%", scale: 100)

                    HStack {
                        Text("3D .cube LUT")
                            .font(.caption)
                        Spacer()
                        Picker("LUT", selection: Binding(
                            get: { LUTTag.from(studioVM.config.lutChoice) },
                            set: { tag in
                                switch tag {
                                case .none: studioVM.config.lutChoice = .none
                                case .naturalClean: studioVM.config.lutChoice = .naturalClean
                                case .warmStudio: studioVM.config.lutChoice = .warmStudio
                                case .tealCinema: studioVM.config.lutChoice = .tealCinema
                                case .custom: studioVM.chooseCustomLUT()
                                }
                            }
                        )) {
                            Text("None").tag(LUTTag.none)
                            Text("Natural Clean").tag(LUTTag.naturalClean)
                            Text("Warm Studio").tag(LUTTag.warmStudio)
                            Text("Teal Cinema").tag(LUTTag.tealCinema)
                            Text("Load .cube…").tag(LUTTag.custom)
                        }
                        .labelsHidden()
                        .frame(width: 136)
                        .controlSize(.small)
                    }

                    if case .custom(let url) = studioVM.config.lutChoice {
                        Text(url.lastPathComponent)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    if !studioVM.discoveredLUTs.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Starter / Folder LUTs")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 5) {
                                    ForEach(studioVM.discoveredLUTs, id: \.self) { url in
                                        let label = url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "_", with: " ")
                                        let active: Bool = {
                                            if case .custom(let cur) = studioVM.config.lutChoice {
                                                return cur == url
                                            }
                                            return false
                                        }()
                                        Button(label) {
                                            studioVM.config.lutChoice = .custom(url)
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                        .tint(active ? brandGreen : nil)
                                    }
                                }
                            }
                        }
                    }
                }

                sidebarSection("AI Tracking, Gimbal & Hardware") {
                    if let snap = cameraVM.snapshot {
                        HStack {
                            Text(snap.model.displayName)
                                .font(.caption.weight(.medium))
                            Spacer()
                            Text(cameraVM.isSimulated ? "SIM" : "USB")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background((cameraVM.isSimulated ? Color.secondary : brandGreen).opacity(0.2), in: Capsule())
                                .foregroundColor(cameraVM.isSimulated ? .secondary : brandGreen)
                        }

                        // Video / AI Tracking Mode buttons
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 5), GridItem(.flexible(), spacing: 5)], spacing: 5) {
                            ForEach(snap.availableVideoModes) { mode in
                                let active = snap.videoMode == mode
                                Button {
                                    cameraVM.setVideoMode(active && mode != .normal ? .normal : mode)
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: mode.symbolName)
                                            .font(.caption2)
                                        Text(mode.displayName)
                                            .font(.caption2.weight(.semibold))
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 4)
                                }
                                .buttonStyle(.bordered)
                                .tint(active ? brandGreen : nil)
                                .controlSize(.small)
                            }
                        }

                        Toggle("AI Zoom & Auto Framing", isOn: Binding(
                            get: { snap.aiZoomEnabled },
                            set: { cameraVM.setAiZoom($0) }
                        ))
                        .toggleStyle(.switch)
                        .controlSize(.small)

                        if snap.aiZoomEnabled {
                            Picker("Framing", selection: Binding(
                                get: { snap.compositionStyle },
                                set: { cameraVM.setCompositionStyle($0) }
                            )) {
                                ForEach(CompositionStyle.selectableCases) { style in
                                    Text(style.displayName).tag(style)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .controlSize(.small)
                        }

                        if snap.capabilities.supportTrackSpeed {
                            HStack {
                                Text("Track Speed")
                                    .font(.caption)
                                Spacer()
                                Picker("Speed", selection: Binding(
                                    get: { snap.trackSpeed },
                                    set: { cameraVM.setTrackSpeed($0) }
                                )) {
                                    ForEach(TrackSpeed.allCases) { spd in
                                        Text(spd.displayName).tag(spd)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .frame(width: 156)
                                .controlSize(.small)
                            }
                        }

                        Divider().background(Color.white.opacity(0.08))

                        // Hand Gestures (explicit warning because open-palm waves toggle AI Tracking in firmware!)
                        Toggle("Hand Gestures (✋ Track)", isOn: Binding(
                            get: { snap.allGesturesEnabled },
                            set: { cameraVM.setAllGestures($0) }
                        ))
                        .toggleStyle(.switch)
                        .controlSize(.small)

                        if snap.allGesturesEnabled && snap.gestureEnabled("Palm") {
                            HStack(spacing: 5) {
                                Image(systemName: "hand.raised.fill")
                                    .font(.caption2)
                                    .foregroundColor(.orange)
                                Text("Palm gesture is ON — waving hands toggles AI Tracking on/off.")
                                    .font(.caption2)
                                    .foregroundColor(.orange)
                            }
                        }

                        if snap.allGesturesEnabled {
                            HStack(spacing: 5) {
                                studioGesturePill("✋ Track", key: "Palm", snap: snap)
                                studioGesturePill("✌️ Board", key: "VShape", snap: snap)
                                studioGesturePill("👆 Zoom", key: "LShape", snap: snap)
                            }
                        }

                        Divider().background(Color.white.opacity(0.08))

                        // Gimbal D-Pad + Zoom
                        HStack(alignment: .center, spacing: 10) {
                            if snap.capabilities.hasPhysicalGimbal {
                                VStack(spacing: 3) {
                                    HoldPTZButton(symbol: "chevron.up", onStart: { cameraVM.startRelativeMove(panDir: 0, tiltDir: -1) }, onStop: { cameraVM.stopRelativeMove() })
                                    HStack(spacing: 3) {
                                        HoldPTZButton(symbol: "chevron.left", onStart: { cameraVM.startRelativeMove(panDir: -1, tiltDir: 0) }, onStop: { cameraVM.stopRelativeMove() })
                                        Button {
                                            cameraVM.resetGimbal()
                                        } label: {
                                            Image(systemName: "house.fill")
                                                .font(.caption2)
                                                .frame(width: 28, height: 24)
                                        }
                                        .buttonStyle(.bordered)
                                        .help("Center Gimbal & 1x Zoom")
                                        HoldPTZButton(symbol: "chevron.right", onStart: { cameraVM.startRelativeMove(panDir: 1, tiltDir: 0) }, onStop: { cameraVM.stopRelativeMove() })
                                    }
                                    HoldPTZButton(symbol: "chevron.down", onStart: { cameraVM.startRelativeMove(panDir: 0, tiltDir: 1) }, onStop: { cameraVM.stopRelativeMove() })
                                }
                            }

                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text("Zoom")
                                        .font(.caption)
                                    Spacer()
                                    Text(String(format: "%.1fx", cameraVM.zoomValue))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Slider(value: $cameraVM.zoomValue, in: 1.0...4.0, step: 0.1) { editing in
                                    if !editing {
                                        cameraVM.setZoom(cameraVM.zoomValue)
                                    }
                                }
                                .controlSize(.small)
                                HStack(spacing: 4) {
                                    ForEach([1.0, 2.0, 3.0, 4.0], id: \.self) { z in
                                        Button("\(Int(z))x") {
                                            cameraVM.setZoom(z)
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                        .tint(abs(cameraVM.zoomValue - z) < 0.15 ? brandGreen : nil)
                                    }
                                }
                            }
                        }

                        Divider().background(Color.white.opacity(0.08))

                        Toggle("HDR", isOn: Binding(
                            get: { snap.hdrEnabled },
                            set: { cameraVM.setHDR($0) }
                        ))
                        .toggleStyle(.switch)
                        .controlSize(.small)

                        Toggle("Auto Exposure", isOn: Binding(
                            get: { snap.autoExposure },
                            set: { cameraVM.setAutoExposure($0) }
                        ))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(snap.hdrEnabled)

                        if snap.capabilities.supportPrivacyMode {
                            Toggle("Camera Privacy Sleep", isOn: Binding(
                                get: { snap.privacyMode },
                                set: { cameraVM.setPrivacySleep($0) }
                            ))
                            .toggleStyle(.switch)
                            .controlSize(.small)
                        }
                    } else {
                        Text("Hardware server offline. Click Refresh to reconnect.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Button("Reconnect Camera Server") {
                            cameraVM.refreshOrReconnect()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
            .padding(12)
        }
    }

    private func studioGesturePill(_ title: String, key: String, snap: CameraStateSnapshot) -> some View {
        let on = snap.gestureEnabled(key)
        return Button(title) {
            cameraVM.setGesture(key, enabled: !on)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .tint(on ? brandGreen : nil)
        .frame(maxWidth: .infinity)
    }

    private func presetButton(
        title: String,
        isActive: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
        }
        .buttonStyle(.bordered)
        .tint(isActive ? brandGreen : nil)
        .controlSize(.small)
        .help(help)
    }

    private func applyPreset(
        profile: CaptureProfile,
        engine: MattingEngineChoice,
        background: Open360LinkVideoEngine.BackgroundStyle,
        blurIntensity: Float,
        label: String
    ) {
        let profileChanged = studioVM.config.captureProfile != profile
        studioVM.config.captureProfile = profile
        studioVM.config.primaryMattingEngine = engine
        studioVM.config.backgroundStyle = background
        studioVM.config.blurIntensity = blurIntensity
        studioVM.config.guidedFilterEnabled = true
        studioVM.config.temporalEMAEnabled = true
        studioVM.config.spillRemovalEnabled = true
        studioVM.config.creativeFXMode = .off
        if profileChanged {
            studioVM.restartCaptureIfRunning()
        }
        studioVM.showStatus("Applied preset: \(label)")
    }

    private func applyCreativeFXPreset(
        mode: CreativeFXMode,
        palette: CreativeFXPalette,
        backdrop: CreativeFXBackdropMode,
        trailDecay: Float,
        outlineWidth: Float,
        glow: Float,
        label: String
    ) {
        studioVM.config.comparisonMode = .processed
        studioVM.config.creativeFXMode = mode
        studioVM.config.creativeFXPalette = palette
        studioVM.config.creativeFXBackdropMode = backdrop
        studioVM.config.creativeFXTrailDecay = trailDecay
        studioVM.config.creativeFXOutlineWidth = outlineWidth
        studioVM.config.creativeFXGlowStrength = glow
        studioVM.showStatus("Applied FX: \(label)")
    }

    private func sidebarSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.caption2.weight(.bold))
                .foregroundStyle(.secondary)
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
    }

    private func studioSlider(
        _ label: String,
        value: Binding<Float>,
        in range: ClosedRange<Float>,
        format: String,
        scale: Float = 1.0
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label)
                    .font(.caption)
                Spacer()
                Text(String(format: format, value.wrappedValue * scale))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(
                value: Binding(
                    get: { Double(value.wrappedValue) },
                    set: { value.wrappedValue = Float($0) }
                ),
                in: Double(range.lowerBound)...Double(range.upperBound)
            )
            .controlSize(.small)
        }
    }
}
