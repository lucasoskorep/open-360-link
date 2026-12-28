import AppKit
import SwiftUI

private struct StudioLaunchCoordinatorView: View {
    @Environment(\.openWindow) private var openWindow
    @State private var didHandleLaunch = false
    let autoOpenStudio: Bool
    let autoInstallVcam: Bool

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                guard !didHandleLaunch else { return }
                didHandleLaunch = true
                if autoOpenStudio {
                    openWindow(id: "studio")
                    NSApp.activate(ignoringOtherApps: true)
                }
                if autoInstallVcam {
                    StudioHostBridge.shared.onInstallVirtualCamera?()
                }
            }
            .onOpenURL { url in
                guard url.scheme?.lowercased() == "open360link" else { return }
                let host = (url.host ?? "").lowercased()
                if host == "studio" || host == "open" || host.isEmpty {
                    openWindow(id: "studio")
                    NSApp.activate(ignoringOtherApps: true)
                } else if host == "install-vcam" {
                    openWindow(id: "studio")
                    NSApp.activate(ignoringOtherApps: true)
                    StudioHostBridge.shared.onInstallVirtualCamera?()
                }
            }
    }
}

@main
struct Open360LinkStudioApp: App {
    @StateObject private var cameraVM = CameraViewModel()
    @StateObject private var studioVM = StudioViewModel()
    private let sinkClient: VirtualCameraSinkClient
    private let extensionInstaller: SystemExtensionInstaller
    private let shouldAutoOpenStudio: Bool
    private let shouldAutoInstallVcam: Bool

    init() {
        let args = ProcessInfo.processInfo.arguments
        let env = ProcessInfo.processInfo.environment
        self.shouldAutoOpenStudio = args.contains("--open-studio")
            || env["OPEN_360_LINK_OPEN_STUDIO"] == "1"
            || args.contains("--install-vcam")
        self.shouldAutoInstallVcam = args.contains("--install-vcam")
            || args.contains("--install-vcam-background")
            || env["OPEN_360_LINK_INSTALL_VCAM_BG"] == "1"

        let bridge = StudioHostBridge.shared
        let sink = VirtualCameraSinkClient()
        let installer = SystemExtensionInstaller(sinkClient: sink, bridge: bridge)

        self.sinkClient = sink
        self.extensionInstaller = installer

        bridge.videoFrameSink = sink
        sink.onStatusChange = { status in
            Task { @MainActor in
                bridge.virtualCameraAvailable = status.isAvailable
                bridge.virtualCameraStatusText = status.displayText
                if !status.isAvailable {
                    bridge.virtualCameraEnabled = false
                }
            }
        }
        bridge.onInstallVirtualCamera = { [weak installer] in
            installer?.install()
        }
        bridge.onSetVirtualCameraEnabled = { [weak sink] enabled in
            sink?.setEnabled(enabled)
            bridge.virtualCameraEnabled = enabled && (sink?.status.isAvailable ?? false)
        }
        bridge.onRefreshVirtualCameraStatus = { [weak installer] in
            installer?.refreshStatus()
        }
        bridge.onOpenVirtualCameraSettings = { [weak installer] in
            installer?.openCameraExtensionsSettings()
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak sink] _ in
            sink?.stop()
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopoverView(vm: cameraVM)
        } label: {
            Image(systemName: cameraVM.menuBarIconName)
                .accessibilityLabel("Open 360 Link Studio")
                .background(
                    StudioLaunchCoordinatorView(
                        autoOpenStudio: shouldAutoOpenStudio,
                        autoInstallVcam: shouldAutoInstallVcam
                    )
                )
        }
        .menuBarExtraStyle(.window)

        Window("Open 360 Link Studio", id: "studio") {
            StudioWindowView(cameraVM: cameraVM, studioVM: studioVM)
                .frame(minWidth: 1060, minHeight: 680)
        }
        .defaultSize(width: 1280, height: 780)
        .windowStyle(.titleBar)
    }
}
