import AppKit
import Open360LinkKit
import SwiftUI

enum PopoverTab: String, CaseIterable, Identifiable {
    case gimbal = "Gimbal"
    case tracking = "Tracking"
    case audioImage = "Audio & Image"

    var id: String { rawValue }
}

public struct MenuBarPopoverView: View {
    @ObservedObject public var vm: CameraViewModel
    @ObservedObject private var hostBridge = StudioHostBridge.shared
    @Environment(\.openWindow) private var openWindow
    @State private var selectedTab: PopoverTab = .gimbal

    private let brandGreen = Color(red: 0.0, green: 0.85, blue: 0.44)

    public init(vm: CameraViewModel) {
        self.vm = vm
    }

    public var body: some View {
        VStack(spacing: 10) {
            headerSection
            studioQuickStrip

            if let err = vm.errorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                    Text(err)
                        .font(.caption)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(8)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }

            if let snap = vm.snapshot {
                quickActionBar(snap)

                Picker("Section", selection: $selectedTab) {
                    ForEach(PopoverTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        switch selectedTab {
                        case .gimbal:
                            gimbalTab(snap)
                        case .tracking:
                            trackingTab(snap)
                        case .audioImage:
                            audioImageTab(snap)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(maxHeight: 380)
            } else if vm.isConnecting {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Connecting to Insta360 Link...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "video.slash")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("Camera server offline")
                        .font(.callout.weight(.medium))
                    Button("Retry Connection") {
                        Task { await vm.bootAndConnect() }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, minHeight: 160)
            }

            if let toast = vm.statusToast {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(brandGreen)
                    Text(toast)
                        .font(.caption.weight(.medium))
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(brandGreen.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            }

            Divider()
            footerSection
        }
        .padding(12)
        .frame(width: 356)
    }

    // MARK: - Actions

    private func openStudio() {
        openWindow(id: "studio")
        vm.activateStudioWindow()
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: 8) {
            Image(systemName: vm.menuBarIconName)
                .font(.title3)
                .foregroundColor(vm.snapshot?.privacyMode == true ? .orange : brandGreen)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(vm.snapshot?.model.displayName ?? "Open 360 Link")
                        .font(.headline)
                        .lineLimit(1)
                    if vm.snapshot != nil {
                        Text(vm.isSimulated ? "SIM" : "USB")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                (vm.isSimulated ? Color.secondary : brandGreen).opacity(0.18),
                                in: Capsule()
                            )
                            .foregroundColor(vm.isSimulated ? .secondary : brandGreen)
                    }
                }
                if let fw = vm.snapshot?.deviceInfo.firmwareVersion, !fw.isEmpty {
                    Text("FW \(fw)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button {
                openStudio()
            } label: {
                Label("Studio", systemImage: "slider.horizontal.below.rectangle")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(brandGreen)
            .controlSize(.small)
            .help("Open Metal Studio preview & A/B window")

            Button {
                vm.refreshOrReconnect()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("Refresh & reconnect USB camera")
        }
    }

    // MARK: - Virtual Camera & Background Strip

    private var studioQuickStrip: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(hostBridge.virtualCameraEnabled ? brandGreen : (hostBridge.virtualCameraAvailable ? Color.yellow : Color.secondary))
                    .frame(width: 7, height: 7)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Virtual Camera")
                        .font(.caption.weight(.medium))
                    Text(hostBridge.virtualCameraStatusText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                if hostBridge.virtualCameraAvailable {
                    Toggle("", isOn: Binding(
                        get: { hostBridge.virtualCameraEnabled },
                        set: { enabled in
                            if let handler = hostBridge.onSetVirtualCameraEnabled {
                                handler(enabled)
                            } else {
                                hostBridge.virtualCameraEnabled = enabled
                            }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                } else if hostBridge.virtualCameraNeedsApproval {
                    Button("Open Settings") {
                        hostBridge.onOpenVirtualCameraSettings?()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                } else if let install = hostBridge.onInstallVirtualCamera {
                    Button("Install") {
                        install()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                } else {
                    Button("Setup") {
                        openStudio()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            HStack(spacing: 6) {
                Image(systemName: "person.and.background.dotted")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text("Background Mode & Bokeh")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Open in Studio ›") {
                    openStudio()
                }
                .buttonStyle(.borderless)
                .font(.caption2.weight(.semibold))
                .foregroundColor(brandGreen)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Quick Action Bar

    private func quickActionBar(_ snap: CameraStateSnapshot) -> some View {
        HStack(spacing: 6) {
            if snap.capabilities.supportPrivacyMode {
                Button {
                    vm.setPrivacySleep(!snap.privacyMode)
                } label: {
                    Label(
                        snap.privacyMode ? "Wake Camera" : "Privacy Sleep",
                        systemImage: snap.privacyMode ? "moon.fill" : "moon"
                    )
                    .font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(snap.privacyMode ? .orange : Color.secondary.opacity(0.35))
                .controlSize(.small)

                Button {
                    vm.setUltimatePrivacy(!snap.ultimatePrivacyEnabled)
                } label: {
                    Image(systemName: snap.ultimatePrivacyEnabled ? "mic.slash.fill" : "mic.fill")
                }
                .buttonStyle(.bordered)
                .tint(snap.ultimatePrivacyEnabled ? brandGreen : nil)
                .controlSize(.small)
                .help("Mute microphone in Privacy Mode")
            }

            Button {
                vm.resetGimbal()
            } label: {
                Label("Center", systemImage: "scope")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Recenter gimbal & reset zoom to 1.0x")
        }
    }

    // MARK: - Tab 1: Gimbal & Presets

    private func gimbalTab(_ snap: CameraStateSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionCard("Video Mode") {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    ForEach(snap.availableVideoModes) { mode in
                        let active = snap.videoMode == mode
                        Button {
                            vm.setVideoMode(active && mode != .normal ? .normal : mode)
                        } label: {
                            VStack(spacing: 3) {
                                Image(systemName: mode.symbolName)
                                    .font(.system(size: 13))
                                Text(mode.displayName)
                                    .font(.caption2.weight(.medium))
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.bordered)
                        .tint(active ? brandGreen : nil)
                    }
                }
            }

            sectionCard("Gimbal & Zoom") {
                HStack(alignment: .center, spacing: 14) {
                    if snap.capabilities.hasPhysicalGimbal {
                        VStack(spacing: 4) {
                            HoldPTZButton(symbol: "chevron.up", onStart: { vm.startRelativeMove(panDir: 0, tiltDir: -1) }, onStop: { vm.stopRelativeMove() })
                            HStack(spacing: 4) {
                                HoldPTZButton(symbol: "chevron.left", onStart: { vm.startRelativeMove(panDir: -1, tiltDir: 0) }, onStop: { vm.stopRelativeMove() })
                                Button {
                                    vm.resetGimbal()
                                } label: {
                                    Image(systemName: "house.fill")
                                        .font(.caption)
                                        .frame(width: 28, height: 24)
                                }
                                .buttonStyle(.bordered)
                                .help("Home Gimbal")
                                HoldPTZButton(symbol: "chevron.right", onStart: { vm.startRelativeMove(panDir: 1, tiltDir: 0) }, onStop: { vm.stopRelativeMove() })
                            }
                            HoldPTZButton(symbol: "chevron.down", onStart: { vm.startRelativeMove(panDir: 0, tiltDir: 1) }, onStop: { vm.stopRelativeMove() })
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Zoom")
                                .font(.caption.weight(.medium))
                            Spacer()
                            Text(String(format: "%.1fx", vm.zoomValue))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $vm.zoomValue, in: 1.0...4.0, step: 0.1) { editing in
                            if !editing {
                                vm.setZoom(vm.zoomValue)
                            }
                        }
                        HStack(spacing: 4) {
                            ForEach([1.0, 2.0, 3.0, 4.0], id: \.self) { z in
                                Button("\(Int(z))x") {
                                    vm.setZoom(z)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .tint(abs(vm.zoomValue - z) < 0.15 ? brandGreen : nil)
                            }
                        }
                    }
                }
            }

            sectionCard("Hardware Presets (Right-click to Save/Delete)") {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    ForEach(0..<snap.presetFlags.slotCount, id: \.self) { idx in
                        let saved = snap.presetFlags.isSaved(slot: idx)
                        let active = saved && Int(snap.presetFlags.currentSlot) == idx
                        Button {
                            if saved {
                                vm.recallPreset(idx)
                            } else {
                                vm.savePreset(idx)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: saved ? "bookmark.fill" : "plus")
                                    .font(.caption2)
                                Text("Preset \(idx + 1)")
                                    .font(.caption.weight(.medium))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(.bordered)
                        .tint(active ? brandGreen : (saved ? .accentColor : nil))
                        .contextMenu {
                            Button("Save Current View to Preset \(idx + 1)") {
                                vm.savePreset(idx)
                            }
                            if saved {
                                Button("Recall Preset \(idx + 1)") {
                                    vm.recallPreset(idx)
                                }
                                Divider()
                                Button("Delete Preset \(idx + 1)", role: .destructive) {
                                    vm.deletePreset(idx)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Tab 2: Tracking & Smart Composition

    private func trackingTab(_ snap: CameraStateSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionCard("Smart Composition") {
                Toggle("AI Zoom & Auto Framing", isOn: Binding(
                    get: { snap.aiZoomEnabled },
                    set: { vm.setAiZoom($0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)

                if snap.aiZoomEnabled {
                    Picker("Composition", selection: Binding(
                        get: { snap.compositionStyle },
                        set: { vm.setCompositionStyle($0) }
                    )) {
                        ForEach(CompositionStyle.selectableCases) { style in
                            Text(style.displayName).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }

            if snap.capabilities.supportTrackSpeed {
                sectionCard("Tracking Behavior") {
                    HStack {
                        Text("Tracking Speed")
                            .font(.caption.weight(.medium))
                        Spacer()
                        Picker("Speed", selection: Binding(
                            get: { snap.trackSpeed },
                            set: { vm.setTrackSpeed($0) }
                        )) {
                            ForEach(TrackSpeed.allCases) { spd in
                                Text(spd.displayName).tag(spd)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 170)
                    }

                    if snap.capabilities.supportSmartAdjustment {
                        Toggle("Smart Adjustment", isOn: Binding(
                            get: { snap.smartAdjustmentEnabled },
                            set: { vm.setSmartAdjustment($0) }
                        ))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    }
                }
            }

            sectionCard("Hand Gestures") {
                Toggle("Enable Gesture Control", isOn: Binding(
                    get: { snap.allGesturesEnabled },
                    set: { vm.setAllGestures($0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)

                HStack(spacing: 6) {
                    gestureToggle("✋ Track", key: "Palm", snap: snap)
                    gestureToggle("✌️ Board", key: "VShape", snap: snap)
                    gestureToggle("👆 Zoom", key: "LShape", snap: snap)
                }
                .disabled(!snap.allGesturesEnabled)
            }
        }
    }

    private func gestureToggle(_ title: String, key: String, snap: CameraStateSnapshot) -> some View {
        let on = snap.gestureEnabled(key)
        return Button(title) {
            vm.setGesture(key, enabled: !on)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .tint(on ? brandGreen : nil)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Tab 3: Audio & Image

    private func audioImageTab(_ snap: CameraStateSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionCard("Audio") {
                if snap.capabilities.supportAudioCaptureMode {
                    HStack {
                        Text("Mic Mode")
                            .font(.caption.weight(.medium))
                        Spacer()
                        Picker("Mic Mode", selection: Binding(
                            get: { snap.audioMode },
                            set: { vm.setAudioMode($0) }
                        )) {
                            ForEach(snap.availableAudioModes) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 175)
                    }
                }

                Toggle("AI Noise Reduction", isOn: Binding(
                    get: { snap.audioDenoise },
                    set: { vm.setAudioDenoise($0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            sectionCard("Exposure & Optics", trailingButton: ("Reset", { vm.resetImageDefaults() })) {
                Toggle("HDR", isOn: Binding(
                    get: { snap.hdrEnabled },
                    set: { vm.setHDR($0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)

                Toggle("Auto Exposure", isOn: Binding(
                    get: { snap.autoExposure },
                    set: { vm.setAutoExposure($0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(snap.hdrEnabled)

                if snap.autoExposure && !snap.hdrEnabled {
                    labeledSlider("EV", value: $vm.evValue, range: -3.0...3.0, step: 0.3, format: "%+.1f") {
                        vm.setEV(vm.evValue)
                    }
                } else if !snap.hdrEnabled {
                    labeledValueSlider(
                        "Manual ISO",
                        value: $vm.isoIndexValue,
                        range: 0...Double(CameraControlHelpers.isoValues.count - 1),
                        valueText: CameraControlHelpers.formatISO(vm.currentISOValue)
                    ) {
                        vm.setISOIndex(vm.isoIndexValue)
                    }

                    labeledValueSlider(
                        "Manual Shutter",
                        value: $vm.shutterIndexValue,
                        range: 0...Double(CameraControlHelpers.shutterDenoms.count - 1),
                        valueText: CameraControlHelpers.formatShutter(denominator: vm.currentShutterDenom)
                    ) {
                        vm.setShutterIndex(vm.shutterIndexValue)
                    }

                    HStack(spacing: 6) {
                        Button("1/60s (30fps)") {
                            vm.setShutter(60)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .tint(vm.currentShutterDenom == 60 ? brandGreen : nil)

                        Button("1/120s (60fps)") {
                            vm.setShutter(120)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .tint(vm.currentShutterDenom == 120 ? brandGreen : nil)

                        Spacer()
                        Text("180°")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Anti-Flicker")
                        .font(.caption)
                    Picker("Anti-Flicker", selection: Binding(
                        get: { CameraControlHelpers.antiFlickerMode(from: snap.powerLineFrequency) },
                        set: { vm.setAntiFlicker($0) }
                    )) {
                        ForEach(AntiFlickerMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                }

                Divider()

                Toggle("Auto White Balance", isOn: Binding(
                    get: { snap.wbAuto },
                    set: { vm.setAutoWhiteBalance($0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)

                if !snap.wbAuto {
                    labeledSlider("Kelvin", value: $vm.wbKelvinValue, range: 2000...10000, step: 100, format: "%.0fK") {
                        vm.setWBKelvin(vm.wbKelvinValue)
                    }
                }

                labeledSlider("Brightness", value: $vm.brightnessValue, range: 0...100, step: 1, format: "%.0f") {
                    vm.setBrightness(vm.brightnessValue)
                }

                labeledSlider("Contrast", value: $vm.contrastValue, range: 0...100, step: 1, format: "%.0f") {
                    vm.setContrast(vm.contrastValue)
                }

                labeledSlider("Saturation", value: $vm.saturationValue, range: 0...100, step: 1, format: "%.0f") {
                    vm.setSaturation(vm.saturationValue)
                }

                labeledSlider("Sharpness", value: $vm.sharpnessValue, range: 0...100, step: 1, format: "%.0f") {
                    vm.setSharpness(vm.sharpnessValue)
                }

                HStack {
                    Text("Filter")
                        .font(.caption.weight(.medium))
                    Spacer()
                    Picker("Filter", selection: Binding(
                        get: { snap.filterMode },
                        set: { vm.setFilterMode($0) }
                    )) {
                        ForEach(FilterMode.allCases) { f in
                            Text(f.displayName).tag(f)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 140)
                }

                Divider()

                HStack(spacing: 12) {
                    Toggle("Auto Focus", isOn: Binding(
                        get: { snap.autoFocus },
                        set: { vm.setAutoFocus($0) }
                    ))
                    .toggleStyle(.checkbox)
                    .controlSize(.small)

                    Toggle("H-Flip", isOn: Binding(
                        get: { snap.horizontalMirror },
                        set: { vm.setHorizontalMirror($0) }
                    ))
                    .toggleStyle(.checkbox)
                    .controlSize(.small)

                    if snap.capabilities.supportMirrorVertically {
                        Toggle("V-Flip", isOn: Binding(
                            get: { snap.verticalMirror },
                            set: { vm.setVerticalMirror($0) }
                        ))
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                    }
                }

                if !snap.autoFocus {
                    labeledSlider("Manual Focus", value: $vm.focusValue, range: 0...100, step: 1, format: "%.0f") {
                        vm.setFocus(vm.focusValue)
                    }
                }
            }
        }
    }

    private func labeledSlider(
        _ label: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        format: String,
        onCommit: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 2) {
            HStack {
                Text(label)
                    .font(.caption)
                Spacer()
                Text(String(format: format, value.wrappedValue))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, step: step) { editing in
                if !editing {
                    onCommit()
                }
            }
            .controlSize(.small)
        }
    }

    private func labeledValueSlider(
        _ label: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        valueText: String,
        onCommit: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 2) {
            HStack {
                Text(label)
                    .font(.caption)
                Spacer()
                Text(valueText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, step: 1.0) { editing in
                if !editing {
                    onCommit()
                }
            }
            .controlSize(.small)
        }
    }

    private func sectionCard<Content: View>(
        _ title: String,
        trailingButton: (String, () -> Void)? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let (label, action) = trailingButton {
                    Button(label, action: action)
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
            }
            content()
        }
        .padding(10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Footer

    private var footerSection: some View {
        HStack {
            Button {
                openStudio()
            } label: {
                Label("Open Studio", systemImage: "macwindow")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.borderless)

            Spacer()

            Button {
                vm.copyWebRemoteURL()
            } label: {
                Label("Copy API URL", systemImage: "link")
                    .font(.caption)
            }
            .buttonStyle(.borderless)

            Spacer()

            Button("Quit") {
                vm.quitApp()
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .foregroundColor(.secondary)
        }
    }
}

/// Press-and-hold directional button that starts relative gimbal motion on mouse-down and stops on release.
private struct HoldPTZButton: View {
    let symbol: String
    let onStart: () -> Void
    let onStop: () -> Void
    @State private var isPressed = false

    var body: some View {
        Image(systemName: symbol)
            .font(.caption.weight(.semibold))
            .frame(width: 28, height: 24)
            .background(
                (isPressed ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.08)),
                in: RoundedRectangle(cornerRadius: 6)
            )
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if !isPressed {
                            isPressed = true
                            onStart()
                        }
                    }
                    .onEnded { _ in
                        isPressed = false
                        onStop()
                    }
            )
    }
}
