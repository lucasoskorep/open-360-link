import SwiftUI

@main
struct Open360LinkMenuBarApp: App {
    @StateObject private var viewModel = CameraViewModel()

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopoverView(vm: viewModel)
        } label: {
            Image(systemName: viewModel.menuBarIconName)
                .accessibilityLabel("Open 360 Link")
        }
        .menuBarExtraStyle(.window)
    }
}
