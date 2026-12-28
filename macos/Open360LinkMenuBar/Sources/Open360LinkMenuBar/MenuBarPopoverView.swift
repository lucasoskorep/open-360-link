import AppKit
import Open360LinkKit
import SwiftUI

enum PopoverTab: String, CaseIterable, Identifiable {
    case gimbal = "Gimbal"
    case tracking = "Tracking"
    case audioImage = "Audio & Image"

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .gimbal: return "scope"
        case .tracking: return "person.viewfinder"
        case .audioImage: return "slider.horizontal.3"
        }
    }
}

public struct MenuBarPopoverView: View {
    @ObservedObject public var vm: CameraViewModel
    @ObservedObject private var hostBridge = StudioHostBridge.shared
    @Environment(\.openWindow) private var openWindow
    @State private var selectedTab: PopoverTab = .gimbal

    public init(vm: CameraViewModel) {
        self.vm = vm
    }

    public var body: some View {
        VStack(spacing: 10) {
            headerSection
            studioQuickStrip

            if let err = vm.errorMessage {
                HStack(spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(StudioTheme.brandAmber)
                    Text(err)
                        .font(.caption)
                        .foregroundColor(StudioTheme.textPrimary)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(9)
                .background(StudioTheme.brandAmber.opacity(0.13), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(StudioTheme.brandAmber.opacity(0.45), lineWidth: 1))
            }

            if let snap = vm.snapshot {
                quickActionBar(snap)
                popoverTabSelector

                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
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
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Connecting to Insta360 Link…")
                        .font(.caption)
                        .foregroundColor(StudioTheme.textSecondary)
                }
                .frame(maxWidth: .infinity, minHeight: 150)
                .background(StudioTheme.cardBG, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(StudioTheme.cardBorder, lineWidth: 1))
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "video.slash")
                        .font(.title2)
                        .foregroundColor(StudioTheme.textSecondary)
                    Text("Camera server offline")
                        .font(.callout.weight(.semibold))
                        .foregroundColor(StudioTheme.textPrimary)
                    Button("Retry Connection") {
                        Task { await vm.bootAndConnect() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(StudioTheme.brandEmerald)
                    .controlSize(.small)
                }
                .frame(maxWidth: .infinity, minHeight: 150)
                .background(StudioTheme.cardBG, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(StudioTheme.cardBorder, lineWidth: 1))
            }

            if let toast = vm.statusToast {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(StudioTheme.brandEmerald)
                    Text(toast)
                        .font(.caption.weight(.medium))
                        .foregroundColor(StudioTheme.textPrimary)
                    Spacer()
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(StudioTheme.brandEmerald.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(StudioTheme.brandEmerald.opacity(0.4), lineWidth: 1))
            }

            StudioHairline()
            footerSection
        }
        .padding(12)
        .frame(width: 368)
        .background(StudioTheme.canvasBG)
        .preferredColorScheme(.dark)
    }

    // MARK: - Actions

    private func openStudio() {
        openWindow(id: "studio")
        vm.activateStudioWindow()
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill((vm.snapshot?.privacyMode == true ? StudioTheme.brandAmber : StudioTheme.brandEmerald).opacity(0.15))
                    .frame(width: 34, height: 34)
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .stroke((vm.snapshot?.privacyMode == true ? StudioTheme.brandAmber : StudioTheme.brandEmerald).opacity(0.45), lineWidth: 1)
                    )
                Image(systemName: vm.menuBarIconName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(vm.snapshot?.privacyMode == true ? StudioTheme.brandAmber : StudioTheme.brandEmerald)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(vm.snapshot?.model.displayName ?? "Open 360 Link")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(StudioTheme.textPrimary)
                        .lineLimit(1)
                    if vm.snapshot != nil {
                        StudioStatusBadge(
                            text: vm.isSimulated ? "SIM" : "USB",
                            color: vm.isSimulated ? StudioTheme.brandAmber : StudioTheme.brandEmerald,
                            pulsing: !vm.isSimulated
                        )
                    }
                }
                if let fw = vm.snapshot?.deviceInfo.firmwareVersion, !fw.isEmpty {
                    Text("FW \(fw)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(StudioTheme.textSecondary)
                }
            }

            Spacer(minLength: 4)

            Button {
                openStudio()
            } label: {
                Label("Studio", systemImage: "slider.horizontal.below.rectangle")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Color.black.opacity(0.92))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(StudioTheme.brandEmerald, in: Capsule())
                    .shadow(color: StudioTheme.brandEmerald.opacity(0.32), radius: 6, y: 1)
            }
            .buttonStyle(.plain)
            .help("Open Metal Studio preview & A/B window")

            Button {
                vm.refreshOrReconnect()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(StudioTheme.textSecondary)
                    .frame(width: 24, height: 24)
                    .background(StudioTheme.cardBG, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(StudioTheme.cardBorder, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("Refresh & reconnect USB camera")
        }
    }

    // MARK: - Virtual Camera & Background Strip

    private var studioQuickStrip: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                let dotColor: Color = hostBridge.virtualCameraEnabled
                    ? StudioTheme.brandEmerald
                    : (hostBridge.virtualCameraAvailable ? StudioTheme.brandAmber : StudioTheme.textMuted)
                Circle()
                    .fill(dotColor)
                    .frame(width: 8, height: 8)
                    .shadow(color: hostBridge.virtualCameraEnabled ? StudioTheme.brandEmerald.opacity(0.85) : .clear, radius: 4)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Virtual Camera")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(StudioTheme.textPrimary)
                    Text(hostBridge.virtualCameraStatusText)
                        .font(.system(size: 10))
                        .foregroundColor(StudioTheme.textSecondary)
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
                    .tint(StudioTheme.brandEmerald)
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

            StudioHairline()

            HStack(spacing: 6) {
                Image(systemName: "person.and.background.dotted")
                    .font(.caption2)
                    .foregroundColor(StudioTheme.brandCyan)
                Text("Background Mode & Bokeh")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(StudioTheme.textSecondary)
                Spacer()
                Button("Open in Studio ›") {
                    openStudio()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(StudioTheme.brandEmerald)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(StudioTheme.cardBG, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(StudioTheme.cardBorder, lineWidth: 1))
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
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(snap.privacyMode ? Color.black.opacity(0.92) : StudioTheme.textPrimary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(
                        (snap.privacyMode ? StudioTheme.brandAmber : StudioTheme.cardBG),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(snap.privacyMode ? StudioTheme.brandAmber : StudioTheme.cardBorder, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)

                Button {
                    vm.setUltimatePrivacy(!snap.ultimatePrivacyEnabled)
                } label: {
                    Image(systemName: snap.ultimatePrivacyEnabled ? "mic.slash.fill" : "mic.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(snap.ultimatePrivacyEnabled ? StudioTheme.brandEmerald : StudioTheme.textSecondary)
                        .frame(width: 32, height: 27)
                        .background(
                            (snap.ultimatePrivacyEnabled ? StudioTheme.brandEmerald.opacity(0.16) : StudioTheme.cardBG),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(snap.ultimatePrivacyEnabled ? StudioTheme.brandEmerald.opacity(0.6) : StudioTheme.cardBorder, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .help("Mute microphone in Privacy Mode")
            }

            Button {
                vm.resetGimbal()
            } label: {
                Label("Center", systemImage: "scope")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(StudioTheme.textPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(StudioTheme.cardBG, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(StudioTheme.cardBorder, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("Recenter gimbal & reset zoom to 1.0x")
        }
    }

    // MARK: - Tab Selector

    private var popoverTabSelector: some View {
        HStack(spacing: 4) {
            ForEach(PopoverTab.allCases) { tab in
                let isSelected = selectedTab == tab
                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        selectedTab = tab
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: tab.symbolName)
                            .font(.system(size: 10.5, weight: isSelected ? .bold : .medium))
                        Text(tab.rawValue)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                            .lineLimit(1)
                    }
                    .foregroundColor(isSelected ? StudioTheme.brandEmerald : StudioTheme.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(isSelected ? StudioTheme.brandEmerald.opacity(0.14) : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(isSelected ? StudioTheme.brandEmerald.opacity(0.48) : Color.clear, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(StudioTheme.chromeBG, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(StudioTheme.cardBorder, lineWidth: 1))
    }

    // MARK: - Tab 1: Gimbal & Presets

    private func gimbalTab(_ snap: CameraStateSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            StudioProCard(title: "Video Mode", icon: "video.fill") {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                    ForEach(snap.availableVideoModes) { mode in
                        let active = snap.videoMode == mode
                        Button {
                            vm.setVideoMode(active && mode != .normal ? .normal : mode)
                        } label: {
                            VStack(spacing: 4) {
                                Image(systemName: mode.symbolName)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(active ? StudioTheme.brandEmerald : StudioTheme.textSecondary)
                                Text(mode.displayName)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundColor(active ? .white : StudioTheme.textPrimary.opacity(0.85))
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(active ? StudioTheme.brandEmerald.opacity(0.16) : StudioTheme.elevatedBG.opacity(0.7))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(active ? StudioTheme.brandEmerald.opacity(0.75) : StudioTheme.cardBorder, lineWidth: active ? 1.25 : 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            StudioProCard(title: "Gimbal & Zoom", icon: "scope") {
                HStack(alignment: .center, spacing: 12) {
                    if snap.capabilities.hasPhysicalGimbal {
                        StudioTactilePTZPad(
                            onMoveStart: { pan, tilt in
                                vm.startRelativeMove(panDir: pan, tiltDir: tilt)
                            },
                            onMoveStop: {
                                vm.stopRelativeMove()
                            },
                            onHome: {
                                vm.resetGimbal()
                            }
                        )
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        StudioProSliderRow(
                            title: "Zoom",
                            value: $vm.zoomValue,
                            range: 1.0...4.0,
                            step: 0.1,
                            valueText: String(format: "%.1fx", vm.zoomValue)
                        ) {
                            vm.setZoom(vm.zoomValue)
                        }

                        HStack(spacing: 5) {
                            ForEach([1.0, 2.0, 3.0, 4.0], id: \.self) { z in
                                let selected = abs(vm.zoomValue - z) < 0.15
                                Button {
                                    vm.setZoom(z)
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

            StudioProCard(title: "Hardware Presets (Right-click to Save)", icon: "bookmark.fill") {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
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
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundColor(active ? StudioTheme.brandEmerald : (saved ? StudioTheme.brandCyan : StudioTheme.textMuted))
                                Text("Preset \(idx + 1)")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundColor(active ? .white : StudioTheme.textPrimary.opacity(saved ? 0.92 : 0.65))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(active ? StudioTheme.brandEmerald.opacity(0.16) : StudioTheme.elevatedBG.opacity(saved ? 0.85 : 0.45))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .stroke(
                                        active
                                            ? StudioTheme.brandEmerald.opacity(0.75)
                                            : (saved ? StudioTheme.brandCyan.opacity(0.35) : StudioTheme.cardBorder),
                                        lineWidth: 1
                                    )
                            )
                        }
                        .buttonStyle(.plain)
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
        VStack(alignment: .leading, spacing: 10) {
            StudioProCard(title: "Smart Composition", icon: "person.crop.rectangle") {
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
                    .controlSize(.small)
                }
            }

            if snap.capabilities.supportTrackSpeed {
                StudioProCard(title: "Tracking Behavior", icon: "gauge.medium") {
                    HStack {
                        Text("Tracking Speed")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(StudioTheme.textPrimary.opacity(0.9))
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
                        .controlSize(.small)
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

            StudioProCard(
                title: "Hand Gestures",
                icon: "hand.raised",
                badge: snap.allGesturesEnabled && snap.gestureEnabled("Palm")
                    ? .init("PALM ON", color: StudioTheme.brandAmber)
                    : nil
            ) {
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
                .opacity(snap.allGesturesEnabled ? 1.0 : 0.45)
            }
        }
    }

    private func gestureToggle(_ title: String, key: String, snap: CameraStateSnapshot) -> some View {
        let on = snap.gestureEnabled(key)
        return Button {
            vm.setGesture(key, enabled: !on)
        } label: {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(on ? StudioTheme.brandEmerald : StudioTheme.textSecondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5.5)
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

    // MARK: - Tab 3: Audio & Image

    private func audioImageTab(_ snap: CameraStateSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            StudioProCard(title: "Audio", icon: "waveform") {
                if snap.capabilities.supportAudioCaptureMode {
                    HStack {
                        Text("Mic Mode")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(StudioTheme.textPrimary.opacity(0.9))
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
                        .controlSize(.small)
                    }
                }

                Toggle("AI Noise Reduction", isOn: Binding(
                    get: { snap.audioDenoise },
                    set: { vm.setAudioDenoise($0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            StudioProCard(
                title: "Exposure & Optics",
                icon: "camera.aperture",
                trailingAction: ("Reset", { vm.resetImageDefaults() })
            ) {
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
                    StudioProSliderRow(
                        title: "EV",
                        value: $vm.evValue,
                        range: -3.0...3.0,
                        step: 0.3,
                        valueText: String(format: "%+.1f", vm.evValue)
                    ) {
                        vm.setEV(vm.evValue)
                    }
                } else if !snap.hdrEnabled {
                    StudioProSliderRow(
                        title: "Manual ISO",
                        value: $vm.isoIndexValue,
                        range: 0...Double(CameraControlHelpers.isoValues.count - 1),
                        step: 1.0,
                        valueText: CameraControlHelpers.formatISO(vm.currentISOValue)
                    ) {
                        vm.setISOIndex(vm.isoIndexValue)
                    }

                    StudioProSliderRow(
                        title: "Manual Shutter",
                        value: $vm.shutterIndexValue,
                        range: 0...Double(CameraControlHelpers.shutterDenoms.count - 1),
                        step: 1.0,
                        valueText: CameraControlHelpers.formatShutter(denominator: vm.currentShutterDenom)
                    ) {
                        vm.setShutterIndex(vm.shutterIndexValue)
                    }

                    HStack(spacing: 6) {
                        shutterQuickPill("1/60s (30fps)", denom: 60)
                        shutterQuickPill("1/120s (60fps)", denom: 120)
                        Spacer()
                        Text("180°")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundColor(StudioTheme.textMuted)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Anti-Flicker")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(StudioTheme.textSecondary)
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

                StudioHairline()

                Toggle("Auto White Balance", isOn: Binding(
                    get: { snap.wbAuto },
                    set: { vm.setAutoWhiteBalance($0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)

                if !snap.wbAuto {
                    StudioProSliderRow(
                        title: "Kelvin",
                        value: $vm.wbKelvinValue,
                        range: 2000...10000,
                        step: 100,
                        valueText: String(format: "%.0fK", vm.wbKelvinValue),
                        accent: StudioTheme.brandAmber
                    ) {
                        vm.setWBKelvin(vm.wbKelvinValue)
                    }
                }

                StudioProSliderRow(
                    title: "Brightness",
                    value: $vm.brightnessValue,
                    range: 0...100,
                    step: 1,
                    valueText: String(format: "%.0f", vm.brightnessValue)
                ) {
                    vm.setBrightness(vm.brightnessValue)
                }

                StudioProSliderRow(
                    title: "Contrast",
                    value: $vm.contrastValue,
                    range: 0...100,
                    step: 1,
                    valueText: String(format: "%.0f", vm.contrastValue)
                ) {
                    vm.setContrast(vm.contrastValue)
                }

                StudioProSliderRow(
                    title: "Saturation",
                    value: $vm.saturationValue,
                    range: 0...100,
                    step: 1,
                    valueText: String(format: "%.0f", vm.saturationValue)
                ) {
                    vm.setSaturation(vm.saturationValue)
                }

                StudioProSliderRow(
                    title: "Sharpness",
                    value: $vm.sharpnessValue,
                    range: 0...100,
                    step: 1,
                    valueText: String(format: "%.0f", vm.sharpnessValue)
                ) {
                    vm.setSharpness(vm.sharpnessValue)
                }

                HStack {
                    Text("Filter")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(StudioTheme.textPrimary.opacity(0.9))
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
                    .frame(width: 145)
                    .controlSize(.small)
                }

                StudioHairline()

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
                    StudioProSliderRow(
                        title: "Manual Focus",
                        value: $vm.focusValue,
                        range: 0...100,
                        step: 1,
                        valueText: String(format: "%.0f", vm.focusValue),
                        accent: StudioTheme.brandCyan
                    ) {
                        vm.setFocus(vm.focusValue)
                    }
                }
            }
        }
    }

    private func shutterQuickPill(_ label: String, denom: Int) -> some View {
        let active = vm.currentShutterDenom == denom
        return Button {
            vm.setShutter(denom)
        } label: {
            Text(label)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(active ? StudioTheme.brandEmerald : StudioTheme.textSecondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(
                    (active ? StudioTheme.brandEmerald.opacity(0.15) : StudioTheme.elevatedBG),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(active ? StudioTheme.brandEmerald.opacity(0.6) : StudioTheme.cardBorder, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Footer

    private var footerSection: some View {
        HStack {
            Button {
                openStudio()
            } label: {
                Label("Open Studio", systemImage: "macwindow")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(StudioTheme.textPrimary.opacity(0.88))
            }
            .buttonStyle(.plain)

            Spacer()

            Button {
                vm.copyWebRemoteURL()
            } label: {
                Label("Copy API URL", systemImage: "link")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(StudioTheme.textSecondary)
            }
            .buttonStyle(.plain)

            Spacer()

            Button("Quit") {
                vm.quitApp()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(StudioTheme.textMuted)
        }
    }
}
