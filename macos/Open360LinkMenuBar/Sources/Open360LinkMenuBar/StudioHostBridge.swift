import Foundation
import Open360LinkVideoEngine

@MainActor
public final class StudioHostBridge: ObservableObject {
    public static let shared = StudioHostBridge()
    public var videoFrameSink: (any VideoFrameSink)?
    @Published public var virtualCameraAvailable: Bool = false
    @Published public var virtualCameraEnabled: Bool = false
    @Published public var virtualCameraStatusText: String = "Not Installed"
    @Published public var virtualCameraNeedsApproval: Bool = false
    @Published public var virtualCameraErrorMessage: String? = nil
    public var onInstallVirtualCamera: (() -> Void)?
    public var onSetVirtualCameraEnabled: ((Bool) -> Void)?
    public var onRefreshVirtualCameraStatus: (() -> Void)?
    public var onOpenVirtualCameraSettings: (() -> Void)?
    public init() {}
}
