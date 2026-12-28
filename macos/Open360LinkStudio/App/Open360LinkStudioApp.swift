import AppKit
import SwiftUI

private extension Notification.Name {
    static let openStudioWindow = Notification.Name("Open360LinkStudio.openStudioWindow")
}

private final class StudioAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NotificationCenter.default.post(name: .openStudioWindow, object: nil)
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard url.scheme?.lowercased() == "open360link" else { continue }
            let host = (url.host ?? "").lowercased()
            if host == "studio" || host == "open" || host.isEmpty {
                NotificationCenter.default.post(name: .openStudioWindow, object: nil)
            } else if host == "install-vcam" {
                NotificationCenter.default.post(name: .openStudioWindow, object: nil)
                StudioHostBridge.shared.onInstallVirtualCamera?()
            }
        }
    }
}

private struct StudioLaunchCoordinatorView: View {
    @Environment(\.openWindow) private var openWindow
    @State private var didHandleLaunch = false
    let autoOpenStudio: Bool
    let autoInstallVcam: Bool

    private func showStudioWindow() {
        NSApp.setActivationPolicy(.regular)
        openWindow(id: "studio")
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            for window in NSApp.windows where window.title == "Open 360 Link Studio" {
                window.makeKeyAndOrderFront(nil)
            }
        }
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                guard !didHandleLaunch else { return }
                didHandleLaunch = true
                if autoOpenStudio {
                    showStudioWindow()
                }
                if autoInstallVcam {
                    StudioHostBridge.shared.onInstallVirtualCamera?()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .openStudioWindow)) { _ in
                showStudioWindow()
            }
            .onOpenURL { url in
                guard url.scheme?.lowercased() == "open360link" else { return }
                let host = (url.host ?? "").lowercased()
                if host == "studio" || host == "open" || host.isEmpty {
                    showStudioWindow()
                } else if host == "install-vcam" {
                    showStudioWindow()
                    StudioHostBridge.shared.onInstallVirtualCamera?()
                }
            }
    }
}

@main
struct Open360LinkStudioApp: App {
    @NSApplicationDelegateAdaptor(StudioAppDelegate.self) private var appDelegate
    @StateObject private var cameraVM = CameraViewModel()
    @StateObject private var studioVM = StudioViewModel()
    private let sinkClient: VirtualCameraSinkClient
    private let extensionInstaller: SystemExtensionInstaller
    private let shouldAutoOpenStudio: Bool
    private let shouldAutoInstallVcam: Bool

    init() {
        let args = ProcessInfo.processInfo.arguments
        let env = ProcessInfo.processInfo.environment
        let isBackgroundLaunch = args.contains("--background")
            || args.contains("--install-vcam-background")
            || env["OPEN_360_LINK_BACKGROUND"] == "1"
            || env["OPEN_360_LINK_INSTALL_VCAM_BG"] == "1"
        self.shouldAutoOpenStudio = !isBackgroundLaunch
            || args.contains("--open-studio")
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
                .onAppear {
                    NSApp.setActivationPolicy(.regular)
                }
                .onDisappear {
                    NSApp.setActivationPolicy(.accessory)
                }
        }
        .defaultSize(width: 1280, height: 780)
        .windowStyle(.titleBar)
    }
}
