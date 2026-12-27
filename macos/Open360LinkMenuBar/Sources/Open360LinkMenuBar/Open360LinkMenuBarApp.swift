import SwiftUI

@main
struct Open360LinkMenuBarApp: App {
    @StateObject private var cameraVM = CameraViewModel()
    @StateObject private var studioVM = StudioViewModel()

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopoverView(vm: cameraVM)
        } label: {
            Image(systemName: cameraVM.menuBarIconName)
                .accessibilityLabel("Open 360 Link")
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
