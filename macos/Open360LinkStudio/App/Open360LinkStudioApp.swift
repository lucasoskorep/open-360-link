import AppKit
import SwiftUI

@main
struct Open360LinkStudioApp: App {
    @StateObject private var cameraVM = CameraViewModel()
    @StateObject private var studioVM = StudioViewModel()
    private let sinkClient: VirtualCameraSinkClient
    private let extensionInstaller: SystemExtensionInstaller

    init() {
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
