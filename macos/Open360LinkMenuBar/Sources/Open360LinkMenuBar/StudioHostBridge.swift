import Foundation
import Open360LinkVideoEngine

@MainActor
public final class StudioHostBridge: ObservableObject {
    public static let shared = StudioHostBridge()
    public var videoFrameSink: (any VideoFrameSink)?
    @Published public var virtualCameraAvailable: Bool = false
    @Published public var virtualCameraEnabled: Bool = false
    @Published public var virtualCameraStatusText: String = "Not Installed"
    public var onInstallVirtualCamera: (() -> Void)?
    public var onSetVirtualCameraEnabled: ((Bool) -> Void)?
    public var onRefreshVirtualCameraStatus: (() -> Void)?
    public init() {}
}
