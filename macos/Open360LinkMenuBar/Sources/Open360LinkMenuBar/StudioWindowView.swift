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

private enum StudioInspectorTab: String, CaseIterable, Identifiable {
    case looks = "Looks"
    case fxAR = "FX & AR"
    case matting = "Matting"
    case camera = "Camera"

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .looks: return "wand.and.stars"
        case .fxAR: return "sparkles"
        case .matting: return "slider.horizontal.3"
        case .camera: return "video.fill"
        }
    }
}

public struct StudioWindowView: View {
    @ObservedObject public var cameraVM: CameraViewModel
    @ObservedObject public var studioVM: StudioViewModel
    @ObservedObject private var hostBridge = StudioHostBridge.shared
    @State private var selectedInspectorTab: StudioInspectorTab = .looks

    public init(cameraVM: CameraViewModel, studioVM: StudioViewModel) {
        self.cameraVM = cameraVM
        self.studioVM = studioVM
    }

    public var body: some View {
        VStack(spacing: 0) {
            topBar
            StudioHairline()

            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    previewCanvas
                    StudioHairline()
                    comparisonBar
                }

                StudioHairline(vertical: true)

                inspectorSidebar
                    .frame(width: 324)
                    .background(StudioTheme.chromeBG)
            }
        }
        .background(StudioTheme.canvasBG)
        .preferredColorScheme(.dark)
        .frame(minWidth: 1080, minHeight: 680)
    }

    // MARK: - Top Broadcast Toolbar

    private var topBar: some View {
        HStack(spacing: 10) {
            // Source + Start/Stop group
            HStack(spacing: 6) {
                Image(systemName: "video.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(studioVM.isRunning ? StudioTheme.brandEmerald : StudioTheme.textSecondary)
                    .padding(.leading, 4)

                Picker("Source", selection: $studioVM.selectedSourceID) {
                    ForEach(studioVM.availableDevices, id: \.uniqueID) { device in
                        Text(device.localizedName).tag(device.uniqueID)
                    }
                    Divider()
                    Text("Synthetic Stress Test (Hair & Glasses)")
                        .tag(StudioViewModel.syntheticSourceID)
                }
                .labelsHidden()
                .frame(width: 210)
                .controlSize(.small)

                Button {
                    studioVM.refreshDevices()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(StudioTheme.textSecondary)
                        .frame(width: 22, height: 22)
                        .background(StudioTheme.elevatedBG.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Refresh video capture devices")

                Button {
                    studioVM.toggleCapture()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: studioVM.isRunning ? "stop.fill" : "play.fill")
                            .font(.system(size: 9.5, weight: .bold))
                        Text(studioVM.isRunning ? "Stop" : "Start")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundColor(studioVM.isRunning ? .white : Color.black.opacity(0.92))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(
                        (studioVM.isRunning ? StudioTheme.brandRed : StudioTheme.brandEmerald),
                        in: Capsule()
                    )
                    .shadow(
                        color: (studioVM.isRunning ? StudioTheme.brandRed : StudioTheme.brandEmerald).opacity(0.32),
                        radius: 6,
                        y: 1
                    )
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(StudioTheme.cardBG, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(StudioTheme.cardBorder, lineWidth: 1))

            // Record + Codec group
            HStack(spacing: 6) {
                Button {
                    studioVM.toggleRecording()
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(studioVM.isRecording ? StudioTheme.brandRed : StudioTheme.textMuted)
                            .frame(width: 7, height: 7)
                            .shadow(color: studioVM.isRecording ? StudioTheme.brandRed.opacity(0.8) : .clear, radius: 4)
                        Text(studioVM.isRecording ? "Stop Rec" : "Record")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(studioVM.isRecording ? StudioTheme.brandRed : StudioTheme.textPrimary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        (studioVM.isRecording ? StudioTheme.brandRed.opacity(0.16) : StudioTheme.elevatedBG.opacity(0.75)),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(studioVM.isRecording ? StudioTheme.brandRed.opacity(0.55) : StudioTheme.cardBorder, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)

                Picker("Codec", selection: $studioVM.recordingCodec) {
                    Text("HEVC").tag(VideoCodecChoice.hevc)
                    Text("H.264").tag(VideoCodecChoice.h264)
                }
                .labelsHidden()
                .frame(width: 68)
                .controlSize(.small)
                .disabled(studioVM.isRecording)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(StudioTheme.cardBG, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(StudioTheme.cardBorder, lineWidth: 1))

            // Snapshot & A/B Pack group
            HStack(spacing: 5) {
                Button {
                    studioVM.captureSnapshot()
                } label: {
                    Label("Snapshot", systemImage: "camera")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(StudioTheme.textPrimary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4.5)
                        .background(StudioTheme.elevatedBG.opacity(0.75), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(StudioTheme.cardBorder, lineWidth: 1))
                }
                .buttonStyle(.plain)

                Button {
                    studioVM.captureABSnapshotPack()
                } label: {
                    Group {
                        if studioVM.isExportingABPack {
                            HStack(spacing: 5) {
                                ProgressView().controlSize(.mini)
                                Text("Exporting…")
                            }
                        } else {
                            Label("A/B Pack", systemImage: "square.grid.2x2")
                        }
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(StudioTheme.textPrimary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4.5)
                    .background(StudioTheme.elevatedBG.opacity(0.75), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(StudioTheme.cardBorder, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(studioVM.isExportingABPack)
                .help("Capture Raw, Model A, Model B, Alpha Mattes & Contact Sheet")
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 4)
            .background(StudioTheme.cardBG, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(StudioTheme.cardBorder, lineWidth: 1))

            Spacer(minLength: 6)

            // Output broadcast pills
            HStack(spacing: 8) {
                syphonPill
                virtualCameraPill
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(StudioTheme.chromeBG)
    }

    private var syphonPill: some View {
        Button {
            studioVM.toggleSyphon()
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(
                        studioVM.syphonEnabled
                            ? StudioTheme.brandCyan
                            : (studioVM.syphonAvailable ? Color.white.opacity(0.45) : StudioTheme.textMuted)
                    )
                    .frame(width: 7, height: 7)
                    .shadow(color: studioVM.syphonEnabled ? StudioTheme.brandCyan.opacity(0.85) : .clear, radius: 5)
                Text(studioVM.syphonEnabled ? "Syphon: Alpha Live" : "Syphon (OBS)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(studioVM.syphonEnabled ? StudioTheme.brandCyan : StudioTheme.textPrimary.opacity(0.88))
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 5.5)
            .background(
                (studioVM.syphonEnabled ? StudioTheme.brandCyan.opacity(0.16) : StudioTheme.cardBG),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .stroke(
                        studioVM.syphonEnabled ? StudioTheme.brandCyan.opacity(0.65) : StudioTheme.cardBorder,
                        lineWidth: 1
                    )
            )
            .shadow(color: studioVM.syphonEnabled ? StudioTheme.brandCyan.opacity(0.28) : .clear, radius: 7)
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
            let dotColor: Color = hostBridge.virtualCameraEnabled
                ? StudioTheme.brandEmerald
                : (hostBridge.virtualCameraAvailable ? StudioTheme.brandAmber : StudioTheme.textMuted)

            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                    .shadow(color: hostBridge.virtualCameraEnabled ? StudioTheme.brandEmerald.opacity(0.85) : .clear, radius: 5)
                Text(
                    hostBridge.virtualCameraAvailable
                        ? (hostBridge.virtualCameraEnabled ? "Virtual Cam: Live" : "Virtual Cam: Off")
                        : "Virtual Cam: \(hostBridge.virtualCameraStatusText)"
                )
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(hostBridge.virtualCameraEnabled ? StudioTheme.brandEmerald : StudioTheme.textPrimary.opacity(0.88))
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 5.5)
            .background(
                (hostBridge.virtualCameraEnabled ? StudioTheme.brandEmerald.opacity(0.16) : StudioTheme.cardBG),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .stroke(
                        hostBridge.virtualCameraEnabled ? StudioTheme.brandEmerald.opacity(0.65) : StudioTheme.cardBorder,
                        lineWidth: 1
                    )
            )
            .shadow(color: hostBridge.virtualCameraEnabled ? StudioTheme.brandEmerald.opacity(0.28) : .clear, radius: 7)
        }
        .buttonStyle(.plain)
        .help(hostBridge.virtualCameraAvailable ? "Toggle Virtual Camera output" : "Install Virtual Camera System Extension")
    }

    // MARK: - Center Preview Stage

    private var previewCanvas: some View {
        ZStack {
            StudioTheme.canvasBG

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

            // Floating frosted telemetry pill (top-left)
            VStack {
                HStack {
                    telemetryHUD
                    Spacer()
                }
                Spacer()
            }
            .padding(14)

            // Refined idle studio hero card
            if !studioVM.isRunning {
                idleHeroCard
            }

            // Bottom toast / approval / error banners
            VStack(spacing: 6) {
                Spacer()
                if hostBridge.virtualCameraNeedsApproval {
                    HStack(spacing: 8) {
                        Image(systemName: "gear.badge.checkmark")
                            .foregroundColor(StudioTheme.brandAmber)
                        Text("Approve Open 360 Link Virtual Camera in System Settings → Login Items & Extensions → Camera Extensions.")
                            .font(.caption)
                            .lineLimit(2)
                        Spacer()
                        Button("Open System Settings") {
                            hostBridge.onOpenVirtualCameraSettings?()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(StudioTheme.brandAmber)
                        .controlSize(.mini)
                        Button("Refresh") {
                            hostBridge.onRefreshVirtualCameraStatus?()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(StudioTheme.chromeBG.opacity(0.92), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(StudioTheme.brandAmber.opacity(0.5), lineWidth: 1))
                } else if let vcamErr = hostBridge.virtualCameraErrorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(StudioTheme.brandAmber)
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
                    .background(StudioTheme.chromeBG.opacity(0.92), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(StudioTheme.brandAmber.opacity(0.5), lineWidth: 1))
                }

                if let err = studioVM.errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(StudioTheme.brandAmber)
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
                    .background(StudioTheme.chromeBG.opacity(0.92), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(StudioTheme.brandAmber.opacity(0.5), lineWidth: 1))
                } else if let msg = studioVM.statusMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(StudioTheme.brandEmerald)
                        Text(msg)
                            .font(.caption.weight(.medium))
                            .foregroundColor(StudioTheme.textPrimary)
                        if let packURL = studioVM.lastABPackURL, msg.contains("A/B pack") {
                            Button("Reveal") { studioVM.revealInFinder(packURL) }
                                .buttonStyle(.borderless)
                                .font(.caption.weight(.semibold))
                                .foregroundColor(StudioTheme.brandEmerald)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(StudioTheme.chromeBG.opacity(0.9), in: Capsule())
                    .overlay(Capsule().stroke(StudioTheme.brandEmerald.opacity(0.35), lineWidth: 1))
                    .shadow(color: .black.opacity(0.4), radius: 10, y: 4)
                }
            }
            .padding(14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var idleHeroCard: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                StudioTheme.brandEmerald.opacity(0.28),
                                StudioTheme.brandCyan.opacity(0.08),
                                Color.clear,
                            ],
                            center: .center,
                            startRadius: 6,
                            endRadius: 42
                        )
                    )
                    .frame(width: 78, height: 78)

                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(StudioTheme.elevatedBG)
                    .frame(width: 56, height: 56)
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(
                                LinearGradient(
                                    colors: [StudioTheme.brandEmerald.opacity(0.65), StudioTheme.brandCyan.opacity(0.4)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 1.25
                            )
                    )
                    .overlay(
                        Image(systemName: "video.badge.waveform")
                            .font(.system(size: 24, weight: .semibold))
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [StudioTheme.brandEmerald, StudioTheme.brandCyan],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                    )
            }

            VStack(spacing: 5) {
                Text("Open 360 Link Studio")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(StudioTheme.textPrimary)
                Text("Select your Insta360 Link 2 Pro or launch the deterministic Synthetic Stress Test.")
                    .font(.system(size: 12))
                    .foregroundColor(StudioTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }

            HStack(spacing: 10) {
                Button {
                    studioVM.startCapture()
                } label: {
                    Label("Start Preview", systemImage: "play.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Color.black.opacity(0.92))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(StudioTheme.brandEmerald, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .shadow(color: StudioTheme.brandEmerald.opacity(0.32), radius: 8, y: 2)
                }
                .buttonStyle(.plain)

                Button {
                    studioVM.useSyntheticFeedAndStart()
                } label: {
                    Label("Synthetic Stress Test", systemImage: "sparkles.tv")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(StudioTheme.textPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(StudioTheme.elevatedBG, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(StudioTheme.strongBorder, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 30)
        .padding(.vertical, 26)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(StudioTheme.chromeBG.opacity(0.92))
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.04), Color.clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(StudioTheme.cardBorder, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.55), radius: 28, y: 12)
    }

    private var telemetryHUD: some View {
        let t = studioVM.telemetry
        let fpsDotColor: Color = {
            guard studioVM.isRunning else { return StudioTheme.textMuted }
            if t.fps >= 28.0 { return StudioTheme.brandEmerald }
            return StudioTheme.brandAmber
        }()

        return HStack(spacing: 10) {
            HStack(spacing: 5) {
                Circle()
                    .fill(fpsDotColor)
                    .frame(width: 7, height: 7)
                    .shadow(color: studioVM.isRunning ? fpsDotColor.opacity(0.8) : .clear, radius: 4)
                hudMetric("FPS", String(format: "%.1f", t.fps), highlight: studioVM.isRunning ? fpsDotColor : .white)
            }

            hudDivider
            hudMetric("Total", String(format: "%.1fms", t.totalMs))
            hudMetric("Matting", String(format: "%.1fms", t.mattingMs))
            if t.secondaryMattingMs > 0 || studioVM.config.comparisonMode == .dualModelAB {
                hudMetric("Model B", String(format: "%.1fms", t.secondaryMattingMs), highlight: StudioTheme.brandCyan)
            }
            hudMetric("Guided", String(format: "%.1fms", t.guidedMs))
            if t.depthMs > 0 {
                hudMetric("Depth", String(format: "%.1fms", t.depthMs))
            }

            hudDivider
            hudMetric("Wire", t.wireCodec)
            hudMetric("Out", t.width > 0 ? "\(t.width)×\(t.height)" : "—")
            hudMetric(
                "VCam",
                hostBridge.virtualCameraEnabled ? "LIVE" : "OFF",
                highlight: hostBridge.virtualCameraEnabled ? StudioTheme.brandEmerald : StudioTheme.textSecondary
            )
            if studioVM.syphonEnabled {
                hudMetric("Syphon", "ALPHA", highlight: StudioTheme.brandCyan)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6.5)
        .background(
            ZStack {
                Capsule().fill(.ultraThinMaterial)
                Capsule().fill(StudioTheme.canvasBG.opacity(0.68))
            }
        )
        .overlay(Capsule().stroke(StudioTheme.strongBorder, lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 10, y: 3)
    }

    private var hudDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.14))
            .frame(width: 1, height: 11)
    }

    private func hudMetric(_ label: String, _ value: String, highlight: Color = .white) -> some View {
        HStack(spacing: 3.5) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(StudioTheme.textSecondary)
            Text(value)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundColor(highlight)
        }
    }

    // MARK: - Bottom A/B Comparison Dock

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
            .frame(maxWidth: 450)
            .controlSize(.small)

            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Text("A")
                        .font(.system(size: 10, weight: .heavy, design: .rounded))
                        .foregroundColor(Color.black.opacity(0.9))
                        .frame(width: 17, height: 17)
                        .background(StudioTheme.brandEmerald, in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                    Picker("Model A", selection: $studioVM.config.primaryMattingEngine) {
                        ForEach(MattingEngineChoice.allCases) { engine in
                            Text(engine.isAvailable ? engine.shortName : "\(engine.shortName) (Missing)")
                                .tag(engine)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 116)
                    .controlSize(.small)
                }

                HStack(spacing: 5) {
                    Text("B")
                        .font(.system(size: 10, weight: .heavy, design: .rounded))
                        .foregroundColor(Color.black.opacity(0.9))
                        .frame(width: 17, height: 17)
                        .background(StudioTheme.brandCyan, in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                    Picker("Model B", selection: $studioVM.config.secondaryMattingEngine) {
                        ForEach(MattingEngineChoice.allCases) { engine in
                            Text(engine.isAvailable ? engine.shortName : "\(engine.shortName) (Missing)")
                                .tag(engine)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 116)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(StudioTheme.cardBG, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(StudioTheme.cardBorder, lineWidth: 1))

            Spacer(minLength: 4)

            if studioVM.config.comparisonMode == .splitRawVsProcessed || studioVM.config.comparisonMode == .dualModelAB {
                HStack(spacing: 6) {
                    Text(String(format: "Split %.0f%%", studioVM.config.splitPosition * 100))
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(StudioTheme.textSecondary)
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
        .background(StudioTheme.chromeBG)
    }

    // MARK: - Right 4-Tab Pro Studio Inspector (324pt)

    private var inspectorSidebar: some View {
        VStack(spacing: 0) {
            inspectorTabBar
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .background(StudioTheme.chromeBG)

            StudioHairline()

            ScrollView {
                VStack(alignment: .leading, spacing: 11) {
                    switch selectedInspectorTab {
                    case .looks:
                        looksTabContent
                    case .fxAR:
                        fxARTabContent
                    case .matting:
                        mattingTabContent
                    case .camera:
                        cameraTabContent
                    }
                }
                .padding(11)
            }
        }
    }

    private var inspectorTabBar: some View {
        HStack(spacing: 4) {
            ForEach(StudioInspectorTab.allCases) { tab in
                let isSelected = selectedInspectorTab == tab
                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        selectedInspectorTab = tab
                    }
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.symbolName)
                            .font(.system(size: 11.5, weight: isSelected ? .bold : .medium))
                        Text(tab.rawValue)
                            .font(.system(size: 10, weight: isSelected ? .semibold : .medium))
                            .lineLimit(1)
                    }
                    .foregroundColor(isSelected ? StudioTheme.brandEmerald : StudioTheme.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6.5)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(isSelected ? StudioTheme.brandEmerald.opacity(0.14) : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(isSelected ? StudioTheme.brandEmerald.opacity(0.48) : Color.clear, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(StudioTheme.fieldBG, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(StudioTheme.cardBorder, lineWidth: 1))
    }

    // MARK: - Tab 1: Looks

    private var looksTabContent: some View {
        VStack(alignment: .leading, spacing: 11) {
            StudioProCard(
                title: "Studio Matting Presets",
                icon: "camera.filters",
                badge: studioVM.config.creativeFXMode == .off
                    ? .init(studioVM.config.primaryMattingEngine.shortName, color: StudioTheme.brandEmerald)
                    : nil
            ) {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                    StudioPresetTile(
                        title: "Hybrid R×FG 60",
                        subtitle: "1080p60 · Depth Bokeh",
                        accent: StudioTheme.brandEmerald,
                        isActive: studioVM.config.captureProfile == .smooth1080p60
                            && studioVM.config.primaryMattingEngine == .hybridRVMVisionFG
                            && studioVM.config.backgroundStyle == .depthBokeh
                            && studioVM.config.creativeFXMode == .off,
                        isDisabled: !MattingEngineChoice.hybridRVMVisionFG.isAvailable,
                        helpText: MattingEngineChoice.hybridRVMVisionFG.isAvailable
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

                    StudioPresetTile(
                        title: "Hybrid 512×FG 60",
                        subtitle: "1080p60 · Low Latency",
                        accent: StudioTheme.brandEmerald,
                        isActive: studioVM.config.captureProfile == .smooth1080p60
                            && studioVM.config.primaryMattingEngine == .hybridRVM512VisionFG
                            && studioVM.config.backgroundStyle == .depthBokeh
                            && studioVM.config.creativeFXMode == .off,
                        isDisabled: !MattingEngineChoice.hybridRVM512VisionFG.isAvailable,
                        helpText: MattingEngineChoice.hybridRVM512VisionFG.isAvailable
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

                    StudioPresetTile(
                        title: "Hybrid R×FG 4K→30",
                        subtitle: "4K Supersampled · 30fps",
                        accent: StudioTheme.brandEmerald,
                        isActive: studioVM.config.captureProfile == .studio4KTo1080p30
                            && studioVM.config.primaryMattingEngine == .hybridRVMVisionFG
                            && studioVM.config.backgroundStyle == .depthBokeh
                            && studioVM.config.creativeFXMode == .off,
                        isDisabled: !MattingEngineChoice.hybridRVMVisionFG.isAvailable,
                        helpText: MattingEngineChoice.hybridRVMVisionFG.isAvailable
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

                    StudioPresetTile(
                        title: "Hybrid R×V 60",
                        subtitle: "1080p60 · RVM × Vision",
                        accent: StudioTheme.brandEmerald,
                        isActive: studioVM.config.captureProfile == .smooth1080p60
                            && studioVM.config.primaryMattingEngine == .hybridRVMVision
                            && studioVM.config.backgroundStyle == .depthBokeh
                            && studioVM.config.creativeFXMode == .off,
                        isDisabled: !MattingEngineChoice.hybridRVMVision.isAvailable,
                        helpText: "1080p60, Hybrid RVM × Vision (async), Depth Bokeh (0.72), Guided+EMA+Spill"
                    ) {
                        applyPreset(
                            profile: .smooth1080p60,
                            engine: .hybridRVMVision,
                            background: .depthBokeh,
                            blurIntensity: 0.72,
                            label: "Hybrid R×V 60"
                        )
                    }

                    StudioPresetTile(
                        title: "Studio 30",
                        subtitle: "4K→30 · RVM 960×540",
                        accent: StudioTheme.brandEmerald,
                        isActive: studioVM.config.captureProfile == .studio4KTo1080p30
                            && studioVM.config.primaryMattingEngine == .rvm960x540
                            && studioVM.config.backgroundStyle == .depthBokeh
                            && studioVM.config.creativeFXMode == .off,
                        helpText: "4K→1080p30, RVM 960×540, Depth Bokeh (0.72)"
                    ) {
                        applyPreset(
                            profile: .studio4KTo1080p30,
                            engine: .rvm960x540,
                            background: .depthBokeh,
                            blurIntensity: 0.72,
                            label: "Studio 30"
                        )
                    }

                    StudioPresetTile(
                        title: "Crisp / Objects",
                        subtitle: "4K→30 · Vision-FG",
                        accent: StudioTheme.brandEmerald,
                        isActive: studioVM.config.captureProfile == .studio4KTo1080p30
                            && studioVM.config.primaryMattingEngine == .visionForegroundInstance
                            && studioVM.config.backgroundStyle == .depthBokeh
                            && studioVM.config.creativeFXMode == .off,
                        isDisabled: !MattingEngineChoice.visionForegroundInstance.isAvailable,
                        helpText: MattingEngineChoice.visionForegroundInstance.isAvailable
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

                    StudioPresetTile(
                        title: "Hybrid R×FG 4K60",
                        subtitle: "MetalFX 1080p→4K60",
                        accent: StudioTheme.brandCyan,
                        isActive: studioVM.config.captureProfile == .metalfx1080p60To4K
                            && studioVM.config.primaryMattingEngine == .hybridRVMVisionFG
                            && studioVM.config.creativeFXMode == .off,
                        isDisabled: !MattingEngineChoice.hybridRVMVisionFG.isAvailable,
                        helpText: "MetalFX 1080p60 → 4K60, Hybrid RVM × Vision-FG, Depth Bokeh (0.78)"
                    ) {
                        applyPreset(
                            profile: .metalfx1080p60To4K,
                            engine: .hybridRVMVisionFG,
                            background: .depthBokeh,
                            blurIntensity: 0.78,
                            label: "Hybrid R×FG 4K60"
                        )
                    }
                }
            }

            StudioProCard(
                title: "Creative FX Presets",
                icon: "sparkles",
                badge: studioVM.config.creativeFXMode != .off
                    ? .init("ACTIVE", color: StudioTheme.brandMagenta, pulsing: true)
                    : nil,
                trailingAction: studioVM.config.creativeFXMode != .off
                    ? ("Clear FX", { studioVM.config.creativeFXMode = .off })
                    : nil
            ) {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                    StudioPresetTile(
                        title: "Neon Trail FX",
                        subtitle: "Cyberpunk Aura Trail",
                        accent: StudioTheme.brandMagenta,
                        isActive: studioVM.config.creativeFXMode == .neonFringeTrail,
                        helpText: "Cyberpunk Neon Fringe Trail silhouette aura + motion trails (great for Twitch / Kick / OBS)"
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

                    StudioPresetTile(
                        title: "Noir Echo FX",
                        subtitle: "Monochrome Silhouette",
                        accent: StudioTheme.brandCyan,
                        isActive: studioVM.config.creativeFXMode == .silhouetteEcho,
                        helpText: "High-contrast monochrome silhouette motion echo (DJ / Boiler Room / music stream look)"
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

                    StudioPresetTile(
                        title: "RGB Split FX",
                        subtitle: "3-Frame Motion Glitch",
                        accent: StudioTheme.brandAmber,
                        isActive: studioVM.config.creativeFXMode == .rgbMotionSplit,
                        helpText: "3-frame delayed R/G/B silhouette motion trails (Spider-Verse / glitch look)"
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
            }

            StudioProCard(title: "Saved Presets", icon: "bookmark.fill") {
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
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 6)], alignment: .leading, spacing: 6) {
                        ForEach(studioVM.customPresets) { preset in
                            HStack(spacing: 4) {
                                Button {
                                    studioVM.applyCustomPreset(preset)
                                } label: {
                                    Text(preset.name)
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundColor(StudioTheme.textPrimary)
                                        .lineLimit(1)
                                }
                                .buttonStyle(.plain)

                                Button {
                                    studioVM.deleteCustomPreset(preset)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8, weight: .bold))
                                        .foregroundColor(StudioTheme.textSecondary)
                                }
                                .buttonStyle(.plain)
                                .help("Delete preset")
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4.5)
                            .background(StudioTheme.elevatedBG, in: Capsule())
                            .overlay(Capsule().stroke(StudioTheme.cardBorder, lineWidth: 1))
                            .contextMenu {
                                Button("Apply \(preset.name)") { studioVM.applyCustomPreset(preset) }
                                Button("Delete \(preset.name)", role: .destructive) { studioVM.deleteCustomPreset(preset) }
                            }
                        }
                    }
                }
            }

            StudioProCard(
                title: "Background & Bokeh",
                icon: "person.and.background.dotted",
                trailingAction: !studioVM.discoveredBackgrounds.isEmpty
                    ? ("Refresh", { studioVM.refreshAssets() })
                    : nil
            ) {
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
                    HStack(spacing: 6) {
                        Image(systemName: "photo.fill")
                            .font(.caption2)
                            .foregroundColor(StudioTheme.brandEmerald)
                        Text(url.lastPathComponent)
                            .font(.caption2)
                            .foregroundColor(StudioTheme.textSecondary)
                            .lineLimit(1)
                        Spacer()
                        Button("Change…") { studioVM.chooseBackgroundFile(isVideo: false) }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    }
                } else if case .customVideo(let url) = studioVM.config.backgroundStyle {
                    HStack(spacing: 6) {
                        Image(systemName: "film.fill")
                            .font(.caption2)
                            .foregroundColor(StudioTheme.brandCyan)
                        Text(url.lastPathComponent)
                            .font(.caption2)
                            .foregroundColor(StudioTheme.textSecondary)
                            .lineLimit(1)
                        Spacer()
                        Button("Change…") { studioVM.chooseBackgroundFile(isVideo: true) }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    }
                }

                if currentTag == .gaussianBlur || currentTag == .depthBokeh {
                    StudioProSliderRow(
                        title: "Blur Intensity",
                        value: $studioVM.config.blurIntensity,
                        range: 0...1,
                        format: "%.0f%%",
                        scale: 100
                    )
                }

                if !studioVM.discoveredBackgrounds.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Studio Backdrops")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(StudioTheme.textSecondary)

                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 7), GridItem(.flexible(), spacing: 7)], spacing: 7) {
                            ForEach(studioVM.discoveredBackgrounds, id: \.self) { url in
                                let label = url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "_", with: " ")
                                let isVideo = StudioPresetStore.isVideoURL(url)
                                let isSelected: Bool = {
                                    switch studioVM.config.backgroundStyle {
                                    case .customImage(let cur), .customVideo(let cur):
                                        return cur == url
                                    default:
                                        return false
                                    }
                                }()

                                StudioBackdropThumbCard(
                                    url: url,
                                    label: label,
                                    isSelected: isSelected,
                                    isVideo: isVideo,
                                    accent: isVideo ? StudioTheme.brandCyan : StudioTheme.brandEmerald
                                ) {
                                    if isVideo {
                                        studioVM.config.backgroundStyle = .customVideo(url)
                                    } else {
                                        studioVM.config.backgroundStyle = .customImage(url)
                                    }
                                }
                            }
                        }
                    }
                }
            }

            StudioProCard(title: "Image Quality & 3D LUTs", icon: "camera.aperture") {
                Toggle("Low-Light Denoise", isOn: $studioVM.config.lowLightDenoiseEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)

                if studioVM.config.lowLightDenoiseEnabled {
                    StudioProSliderRow(
                        title: "Denoise Strength",
                        value: $studioVM.config.denoiseStrength,
                        range: 0...1,
                        format: "%.0f%%",
                        scale: 100
                    )
                }

                Toggle("Face-Masked Skin Retouch", isOn: $studioVM.config.skinRetouchEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)

                if studioVM.config.skinRetouchEnabled {
                    StudioProSliderRow(
                        title: "Retouch Strength",
                        value: $studioVM.config.skinRetouchStrength,
                        range: 0...1,
                        format: "%.0f%%",
                        scale: 100
                    )
                }

                StudioProSliderRow(
                    title: "GPU Sharpen",
                    value: $studioVM.config.sharpenAmount,
                    range: 0...1,
                    format: "%.0f%%",
                    scale: 100
                )

                StudioHairline()

                HStack {
                    Text("3D .cube LUT")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(StudioTheme.textPrimary.opacity(0.9))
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
                    .frame(width: 144)
                    .controlSize(.small)
                }

                if case .custom(let url) = studioVM.config.lutChoice {
                    Text(url.lastPathComponent)
                        .font(.caption2)
                        .foregroundColor(StudioTheme.brandEmerald)
                        .lineLimit(1)
                }

                if !studioVM.discoveredLUTs.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Starter / Folder LUTs")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(StudioTheme.textSecondary)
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
                                    Button {
                                        studioVM.config.lutChoice = .custom(url)
                                    } label: {
                                        Text(label)
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundColor(active ? StudioTheme.brandEmerald : StudioTheme.textPrimary.opacity(0.85))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 4)
                                            .background(
                                                (active ? StudioTheme.brandEmerald.opacity(0.16) : StudioTheme.elevatedBG),
                                                in: Capsule()
                                            )
                                            .overlay(
                                                Capsule()
                                                    .stroke(active ? StudioTheme.brandEmerald.opacity(0.65) : StudioTheme.cardBorder, lineWidth: 1)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Tab 2: FX & AR

    private var fxARTabContent: some View {
        VStack(alignment: .leading, spacing: 11) {
            StudioProCard(
                title: "Creative Streaming FX",
                icon: "sparkles",
                badge: studioVM.config.creativeFXMode != .off
                    ? .init(studioVM.config.creativeFXMode.displayName, color: StudioTheme.brandMagenta, pulsing: true)
                    : nil
            ) {
                Picker("Effect", selection: $studioVM.config.creativeFXMode) {
                    ForEach(CreativeFXMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .controlSize(.small)

                if studioVM.config.creativeFXMode != .off {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Color Palette")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(StudioTheme.textSecondary)
                            Spacer()
                            Text(studioVM.config.creativeFXPalette.displayName)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundColor(StudioTheme.brandCyan)
                        }

                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                            ForEach(CreativeFXPalette.allCases) { pal in
                                let selected = studioVM.config.creativeFXPalette == pal
                                Button {
                                    studioVM.config.creativeFXPalette = pal
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        StudioPaletteSwatchBar(palette: pal, height: 9)
                                        Text(pal.displayName)
                                            .font(.system(size: 9.5, weight: selected ? .bold : .medium))
                                            .foregroundColor(selected ? .white : StudioTheme.textSecondary)
                                            .lineLimit(1)
                                    }
                                    .padding(6)
                                    .background(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .fill(selected ? StudioTheme.elevatedBG : StudioTheme.fieldBG.opacity(0.8))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .stroke(selected ? StudioTheme.brandCyan.opacity(0.85) : StudioTheme.cardBorder, lineWidth: selected ? 1.25 : 1)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    Picker("FX Canvas", selection: $studioVM.config.creativeFXBackdropMode) {
                        ForEach(CreativeFXBackdropMode.allCases) { bg in
                            Text(bg.displayName).tag(bg)
                        }
                    }
                    .controlSize(.small)

                    StudioProSliderRow(
                        title: "Trail Echo",
                        value: $studioVM.config.creativeFXTrailDecay,
                        range: 0.0...0.95,
                        format: "%.0f%%",
                        scale: 100,
                        accent: StudioTheme.brandCyan
                    )
                    StudioProSliderRow(
                        title: "Outline Width",
                        value: $studioVM.config.creativeFXOutlineWidth,
                        range: 1.0...12.0,
                        format: "%.1fpx",
                        accent: StudioTheme.brandCyan
                    )
                    StudioProSliderRow(
                        title: "Glow Bloom",
                        value: $studioVM.config.creativeFXGlowStrength,
                        range: 0.0...1.0,
                        format: "%.0f%%",
                        scale: 100,
                        accent: StudioTheme.brandMagenta
                    )

                    StudioHairline()

                    Toggle("Audio / Mic Beat Reactive", isOn: Binding(
                        get: { studioVM.config.audioReactiveEnabled },
                        set: { studioVM.setAudioReactiveEnabled($0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)

                    if studioVM.config.audioReactiveEnabled {
                        VStack(alignment: .leading, spacing: 7) {
                            Picker("Audio Source", selection: Binding(
                                get: { studioVM.config.audioBeatSource },
                                set: { studioVM.setAudioBeatSource($0) }
                            )) {
                                ForEach(AudioBeatSource.allCases) { src in
                                    Text(src.displayName).tag(src)
                                }
                            }
                            .controlSize(.small)

                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("Beat Pulse VU")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundColor(StudioTheme.textSecondary)
                                    Spacer()
                                    Text(String(format: "%.0f%%", studioVM.audioBeatPulse * 100))
                                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                        .foregroundColor(StudioTheme.brandCyan)
                                }

                                GeometryReader { geo in
                                    let clamped = CGFloat(max(0, min(1, studioVM.audioBeatPulse)))
                                    ZStack(alignment: .leading) {
                                        Capsule()
                                            .fill(StudioTheme.fieldBG)
                                            .overlay(Capsule().stroke(StudioTheme.cardBorder, lineWidth: 1))
                                        Capsule()
                                            .fill(
                                                LinearGradient(
                                                    colors: [
                                                        StudioTheme.brandCyan,
                                                        StudioTheme.brandEmerald,
                                                        StudioTheme.brandAmber,
                                                        StudioTheme.brandMagenta,
                                                    ],
                                                    startPoint: .leading,
                                                    endPoint: .trailing
                                                )
                                            )
                                            .frame(width: max(6, geo.size.width * clamped))
                                            .shadow(color: StudioTheme.brandCyan.opacity(0.45), radius: 5)
                                    }
                                }
                                .frame(height: 8)
                            }

                            StudioProSliderRow(
                                title: "Beat Sensitivity",
                                value: Binding(
                                    get: { studioVM.config.audioReactiveSensitivity },
                                    set: { studioVM.updateAudioSensitivity($0) }
                                ),
                                range: 0.1...1.5,
                                format: "%.0f%%",
                                scale: 100,
                                accent: StudioTheme.brandCyan
                            )
                        }
                    }
                }
            }

            StudioProCard(
                title: "Behind-Subject AR Overlay",
                icon: "square.3.layers.3d.down.right",
                badge: studioVM.config.behindOverlayMode != .off
                    ? .init("ON", color: StudioTheme.brandCyan)
                    : nil
            ) {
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
                    StudioProSliderRow(
                        title: "Vertical Position",
                        value: $studioVM.config.behindOverlayVerticalPos,
                        range: 0.15...0.85,
                        format: "%.0f%%",
                        scale: 100,
                        accent: StudioTheme.brandCyan
                    )
                    StudioProSliderRow(
                        title: "Title Scale",
                        value: $studioVM.config.behindOverlayScale,
                        range: 0.5...1.6,
                        format: "%.2fx",
                        accent: StudioTheme.brandCyan
                    )
                    StudioProSliderRow(
                        title: "Opacity",
                        value: $studioVM.config.behindOverlayOpacity,
                        range: 0.1...1.0,
                        format: "%.0f%%",
                        scale: 100,
                        accent: StudioTheme.brandCyan
                    )
                } else if studioVM.config.behindOverlayMode == .webURL {
                    TextField("https://streamelements.com/overlay/…", text: $studioVM.config.behindOverlayURL)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                    StudioProSliderRow(
                        title: "Opacity",
                        value: $studioVM.config.behindOverlayOpacity,
                        range: 0.1...1.0,
                        format: "%.0f%%",
                        scale: 100,
                        accent: StudioTheme.brandCyan
                    )
                    Text("Renders transparent browser alerts/chat behind your head & shoulders at 15 fps.")
                        .font(.caption2)
                        .foregroundColor(StudioTheme.textSecondary)
                }
            }

            StudioProCard(title: "Portable .fxpack Bundles", icon: "shippingbox") {
                HStack(spacing: 7) {
                    Button {
                        studioVM.exportFXPack()
                    } label: {
                        Label("Export .fxpack", systemImage: "square.and.arrow.up")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        studioVM.importFXPack()
                    } label: {
                        Label("Import .fxpack", systemImage: "square.and.arrow.down")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            StudioProCard(
                title: "OBS Syphon Alpha",
                icon: "rectangle.on.rectangle.angled",
                badge: studioVM.syphonEnabled
                    ? .init("LIVE", color: StudioTheme.brandCyan, pulsing: true)
                    : nil
            ) {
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
                        .foregroundColor(StudioTheme.textSecondary)
                }
            }

            StudioProCard(
                title: "Twitch / Kick / Stream Deck API",
                icon: "bolt.horizontal.circle",
                badge: studioVM.fxServerRunning
                    ? .init(":\(studioVM.fxServerPort)", color: StudioTheme.brandEmerald, pulsing: true)
                    : nil
            ) {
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
                            .font(.system(size: 11, weight: .semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(StudioTheme.brandMagenta)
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
                    HStack(spacing: 6) {
                        Circle()
                            .fill(StudioTheme.brandMagenta)
                            .frame(width: 6, height: 6)
                        Text("Active Burst: \(burst)")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(StudioTheme.brandMagenta)
                        Spacer()
                        Button("Cancel") { studioVM.restoreFromBurst() }
                            .buttonStyle(.borderless)
                            .font(.caption2.weight(.semibold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(StudioTheme.brandMagenta.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(StudioTheme.brandMagenta.opacity(0.4), lineWidth: 1))
                }

                if studioVM.fxServerRunning {
                    Text("POST http://127.0.0.1:\(studioVM.fxServerPort)/fx/burst  •  /fx/preset  •  /overlay/text")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(StudioTheme.textSecondary)
                        .padding(7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(StudioTheme.fieldBG, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(StudioTheme.cardBorder, lineWidth: 1))
                        .textSelection(.enabled)
                }
            }
        }
    }

    // MARK: - Tab 3: Matting

    private var mattingTabContent: some View {
        VStack(alignment: .leading, spacing: 11) {
            StudioProCard(
                title: "Capture Profile & Wire Codec",
                icon: "waveform.path.ecg",
                badge: .init(studioVM.telemetry.wireCodec, color: StudioTheme.brandCyan)
            ) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Capture Profile")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(StudioTheme.textSecondary)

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
                    .labelsHidden()
                    .controlSize(.small)
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("Wire Codec")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(StudioTheme.textSecondary)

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
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                }

                HStack(spacing: 6) {
                    mattingStatPill(
                        label: "ENGINE",
                        value: studioVM.config.primaryMattingEngine.shortName,
                        color: StudioTheme.brandEmerald
                    )
                    mattingStatPill(
                        label: "TARGET",
                        value: "\(studioVM.config.captureProfile.outputWidth)×\(studioVM.config.captureProfile.outputHeight)@\(Int(studioVM.config.captureProfile.targetFPS))",
                        color: StudioTheme.brandCyan
                    )
                }
            }

            StudioProCard(title: "GPU Edge Refinement", icon: "sparkles.rectangle.stack") {
                Toggle("Guided Filter", isOn: $studioVM.config.guidedFilterEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)

                if studioVM.config.guidedFilterEnabled {
                    StudioProSliderRow(
                        title: "Guided Diameter",
                        value: Binding(
                            get: { Double(studioVM.config.guidedKernelDiameter) },
                            set: { studioVM.config.guidedKernelDiameter = max(3, Int($0.rounded()) | 1) }
                        ),
                        range: 3...25,
                        step: 2,
                        valueText: "\(studioVM.config.guidedKernelDiameter)px"
                    )

                    StudioProSliderRow(
                        title: "Guided Epsilon",
                        value: $studioVM.config.guidedEpsilon,
                        range: 0.0001...0.02,
                        format: "%.4f"
                    )
                }

                StudioHairline()

                Toggle("Temporal EMA", isOn: $studioVM.config.temporalEMAEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)

                Toggle("Spill Removal", isOn: $studioVM.config.spillRemovalEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)

                if studioVM.config.spillRemovalEnabled {
                    StudioProSliderRow(
                        title: "Spill Strength",
                        value: $studioVM.config.spillStrength,
                        range: 0...1,
                        format: "%.0f%%",
                        scale: 100
                    )
                }

                StudioProSliderRow(
                    title: "Edge Rim Light",
                    value: $studioVM.config.rimLightStrength,
                    range: 0...1,
                    format: "%.0f%%",
                    scale: 100,
                    accent: StudioTheme.brandCyan
                )
            }
        }
    }

    private func mattingStatPill(label: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 8.5, weight: .bold))
                .tracking(0.6)
                .foregroundColor(StudioTheme.textMuted)
            Text(value)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundColor(color)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioTheme.fieldBG, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(StudioTheme.cardBorder, lineWidth: 1))
    }

    // MARK: - Tab 4: Camera

    private var cameraTabContent: some View {
        VStack(alignment: .leading, spacing: 11) {
            if let snap = cameraVM.snapshot {
                // Connected hardware identity card
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(StudioTheme.brandEmerald.opacity(0.14))
                            .frame(width: 34, height: 34)
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .stroke(StudioTheme.brandEmerald.opacity(0.4), lineWidth: 1)
                            )
                        Image(systemName: snap.privacyMode ? "video.slash.fill" : "video.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(snap.privacyMode ? StudioTheme.brandAmber : StudioTheme.brandEmerald)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(snap.model.displayName)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(StudioTheme.textPrimary)
                            .lineLimit(1)
                        if !snap.deviceInfo.firmwareVersion.isEmpty {
                            Text("Firmware \(snap.deviceInfo.firmwareVersion)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(StudioTheme.textSecondary)
                        }
                    }

                    Spacer()

                    StudioStatusBadge(
                        text: cameraVM.isSimulated ? "SIM" : "USB",
                        color: cameraVM.isSimulated ? StudioTheme.brandAmber : StudioTheme.brandEmerald,
                        pulsing: !cameraVM.isSimulated
                    )
                }
                .padding(11)
                .background(StudioTheme.cardBG, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(StudioTheme.cardBorder, lineWidth: 1))

                StudioProCard(title: "Video & AI Tracking Mode", icon: "person.viewfinder") {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                        ForEach(snap.availableVideoModes) { mode in
                            let active = snap.videoMode == mode
                            Button {
                                cameraVM.setVideoMode(active && mode != .normal ? .normal : mode)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: mode.symbolName)
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundColor(active ? StudioTheme.brandEmerald : StudioTheme.textSecondary)
                                    Text(mode.displayName)
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundColor(active ? .white : StudioTheme.textPrimary.opacity(0.85))
                                        .lineLimit(1)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 7)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(active ? StudioTheme.brandEmerald.opacity(0.15) : StudioTheme.elevatedBG.opacity(0.7))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .stroke(active ? StudioTheme.brandEmerald.opacity(0.75) : StudioTheme.cardBorder, lineWidth: active ? 1.25 : 1)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    StudioHairline()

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
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundColor(StudioTheme.textPrimary.opacity(0.9))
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
                            .frame(width: 162)
                            .controlSize(.small)
                        }
                    }
                }

                StudioProCard(
                    title: "Hand Gestures",
                    icon: "hand.raised",
                    badge: snap.allGesturesEnabled && snap.gestureEnabled("Palm")
                        ? .init("PALM ON", color: StudioTheme.brandAmber)
                        : nil
                ) {
                    Toggle("Hand Gestures (✋ Track)", isOn: Binding(
                        get: { snap.allGesturesEnabled },
                        set: { cameraVM.setAllGestures($0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)

                    if snap.allGesturesEnabled && snap.gestureEnabled("Palm") {
                        HStack(spacing: 6) {
                            Image(systemName: "hand.raised.fill")
                                .font(.caption2)
                                .foregroundColor(StudioTheme.brandAmber)
                            Text("Palm gesture is ON — waving hands toggles AI Tracking on/off.")
                                .font(.caption2.weight(.medium))
                                .foregroundColor(StudioTheme.brandAmber)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(StudioTheme.brandAmber.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(StudioTheme.brandAmber.opacity(0.42), lineWidth: 1))
                    }

                    if snap.allGesturesEnabled {
                        HStack(spacing: 6) {
                            studioGesturePill("✋ Track", key: "Palm", snap: snap)
                            studioGesturePill("✌️ Board", key: "VShape", snap: snap)
                            studioGesturePill("👆 Zoom", key: "LShape", snap: snap)
                        }
                    }
                }

                StudioProCard(title: "PTZ Gimbal & Optical Zoom", icon: "scope") {
                    HStack(alignment: .center, spacing: 12) {
                        if snap.capabilities.hasPhysicalGimbal {
                            StudioTactilePTZPad(
                                onMoveStart: { pan, tilt in
                                    cameraVM.startRelativeMove(panDir: pan, tiltDir: tilt)
                                },
                                onMoveStop: {
                                    cameraVM.stopRelativeMove()
                                },
                                onHome: {
                                    cameraVM.resetGimbal()
                                }
                            )
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            StudioProSliderRow(
                                title: "Zoom",
                                value: $cameraVM.zoomValue,
                                range: 1.0...4.0,
                                step: 0.1,
                                valueText: String(format: "%.1fx", cameraVM.zoomValue)
                            ) {
                                cameraVM.setZoom(cameraVM.zoomValue)
                            }

                            HStack(spacing: 5) {
                                ForEach([1.0, 2.0, 3.0, 4.0], id: \.self) { z in
                                    let selected = abs(cameraVM.zoomValue - z) < 0.15
                                    Button {
                                        cameraVM.setZoom(z)
                                    } label: {
                                        Text("\(Int(z))×")
                                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                            .foregroundColor(selected ? Color.black.opacity(0.92) : StudioTheme.textPrimary)
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 4.5)
                                            .background(
                                                (selected ? StudioTheme.brandEmerald : StudioTheme.elevatedBG),
                                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            )
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                    .stroke(selected ? StudioTheme.brandEmerald : StudioTheme.cardBorder, lineWidth: 1)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }

                StudioProCard(title: "Exposure & Privacy", icon: "sun.max") {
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
                }
            } else {
                StudioProCard(
                    title: "Camera Hardware",
                    icon: "video.slash",
                    badge: .init("OFFLINE", color: StudioTheme.brandAmber)
                ) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Hardware server offline. Connect your Insta360 Link camera or click Reconnect.")
                            .font(.caption)
                            .foregroundColor(StudioTheme.textSecondary)
                        Button {
                            cameraVM.refreshOrReconnect()
                        } label: {
                            Label("Reconnect Camera Server", systemImage: "arrow.clockwise")
                                .font(.system(size: 11.5, weight: .semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(StudioTheme.brandEmerald)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func studioGesturePill(_ title: String, key: String, snap: CameraStateSnapshot) -> some View {
        let on = snap.gestureEnabled(key)
        return Button {
            cameraVM.setGesture(key, enabled: !on)
        } label: {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(on ? StudioTheme.brandEmerald : StudioTheme.textSecondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(
                    (on ? StudioTheme.brandEmerald.opacity(0.15) : StudioTheme.elevatedBG.opacity(0.7)),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(on ? StudioTheme.brandEmerald.opacity(0.65) : StudioTheme.cardBorder, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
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
}
