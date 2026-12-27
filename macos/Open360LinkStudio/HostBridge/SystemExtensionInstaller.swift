import AppKit
import Foundation
import OSLog
import SystemExtensions

public enum SystemExtensionStatus: Equatable, Sendable {
    case notInstalled
    case installing
    case needsApproval
    case active
    case error(String)

    public var displayText: String {
        switch self {
        case .notInstalled: return "Not Installed"
        case .installing: return "Installing…"
        case .needsApproval: return "Needs Approval in System Settings"
        case .active: return "Active"
        case .error(let message): return "Error: \(message)"
        }
    }
}

/// Manages activation and deactivation of the embedded `CameraExtension.systemextension`
/// and mirrors live state into `StudioHostBridge.shared`.
public final class SystemExtensionInstaller: NSObject, OSSystemExtensionRequestDelegate {
    public static let extensionIdentifier = "com.anthonyumeh.Open360LinkStudio.CameraExtension"
    private let logger = Logger(subsystem: "com.anthonyumeh.Open360LinkStudio", category: "SystemExtension")

    public private(set) var status: SystemExtensionStatus = .notInstalled
    private let sinkClient: VirtualCameraSinkClient
    private let bridge: StudioHostBridge

    @MainActor
    public init(sinkClient: VirtualCameraSinkClient, bridge: StudioHostBridge? = nil) {
        self.sinkClient = sinkClient
        self.bridge = bridge ?? .shared
        super.init()
        refreshStatus()
    }

    public func hasEmbeddedExtension() -> Bool {
        let extURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Library/SystemExtensions", isDirectory: true)
            .appendingPathComponent("\(Self.extensionIdentifier).systemextension", isDirectory: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: extURL.path, isDirectory: &isDir),
              isDir.boolValue,
              let extBundle = Bundle(url: extURL),
              extBundle.bundleIdentifier == Self.extensionIdentifier else {
            return false
        }
        return true
    }

    public func openCameraExtensionsSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") else {
            return
        }
        DispatchQueue.main.async {
            NSWorkspace.shared.open(url)
        }
    }

    public func install() {
        guard hasEmbeddedExtension() else {
            setStatus(.error("Camera extension bundle is missing (requires Team-signed Xcode build)."))
            return
        }
        setStatus(.installing)
        let request = OSSystemExtensionRequest.activationRequest(
            forExtensionWithIdentifier: Self.extensionIdentifier,
            queue: .main
        )
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    public func uninstall() {
        sinkClient.stop()
        let request = OSSystemExtensionRequest.deactivationRequest(
            forExtensionWithIdentifier: Self.extensionIdentifier,
            queue: .main
        )
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    public func refreshStatus() {
        if sinkClient.refresh() {
            setStatus(.active)
        } else if hasEmbeddedExtension() {
            if status != .needsApproval && status != .installing {
                setStatus(.notInstalled)
            }
        } else {
            setStatus(.error("Unsigned build — install requires Team-signed bundle"))
        }
    }

    private func retryConnectAfterActivation(remainingAttempts: Int) {
        guard remainingAttempts > 0 else {
            setStatus(.error("Extension activated, but virtual camera device did not appear yet."))
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(300)) { [weak self] in
            guard let self else { return }
            if self.sinkClient.refresh() {
                self.setStatus(.active)
            } else {
                self.retryConnectAfterActivation(remainingAttempts: remainingAttempts - 1)
            }
        }
    }

    private func setStatus(_ newStatus: SystemExtensionStatus) {
        status = newStatus
        Task { @MainActor in
            let available: Bool
            let needsApproval: Bool
            let errorText: String?
            switch newStatus {
            case .active:
                available = true
                needsApproval = false
                errorText = nil
            case .needsApproval:
                available = false
                needsApproval = true
                errorText = nil
            case .error(let message):
                available = false
                needsApproval = false
                errorText = message
            case .notInstalled, .installing:
                available = false
                needsApproval = false
                errorText = nil
            }
            self.bridge.virtualCameraAvailable = available
            self.bridge.virtualCameraStatusText = newStatus.displayText
            self.bridge.virtualCameraNeedsApproval = needsApproval
            self.bridge.virtualCameraErrorMessage = errorText
            if !available {
                self.bridge.virtualCameraEnabled = false
            }
        }
    }

    // MARK: - OSSystemExtensionRequestDelegate

    public func request(
        _ request: OSSystemExtensionRequest,
        actionForReplacingExtension existing: OSSystemExtensionProperties,
        withExtension ext: OSSystemExtensionProperties
    ) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }

    public func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        logger.notice("System extension \(request.identifier, privacy: .public) needs user approval in System Settings.")
        setStatus(.needsApproval)
        openCameraExtensionsSettings()
    }

    public func request(
        _ request: OSSystemExtensionRequest,
        didFinishWithResult result: OSSystemExtensionRequest.Result
    ) {
        switch result {
        case .completed:
            if sinkClient.refresh() {
                setStatus(.active)
            } else {
                setStatus(.installing)
                retryConnectAfterActivation(remainingAttempts: 8)
            }
        case .willCompleteAfterReboot:
            setStatus(.needsApproval)
        @unknown default:
            setStatus(.error("Unexpected system extension result (\(result.rawValue))"))
        }
    }

    public func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        let nsError = error as NSError
        logger.error("System extension request failed: domain=\(nsError.domain, privacy: .public) code=\(nsError.code) description=\(nsError.localizedDescription, privacy: .public)")
        if nsError.domain == OSSystemExtensionErrorDomain,
           let code = OSSystemExtensionError.Code(rawValue: nsError.code) {
            switch code {
            case .requestCanceled:
                setStatus(.notInstalled)
                return
            case .extensionNotFound:
                setStatus(.error("Embedded extension bundle not found (expected \(Self.extensionIdentifier).systemextension)."))
                return
            case .unsupportedParentBundleLocation:
                setStatus(.error("Move Open 360 Link Studio.app to /Applications first."))
                return
            case .missingEntitlement, .codeSignatureInvalid:
                setStatus(.error("Signing/entitlement error (\(code.rawValue)): \(nsError.localizedDescription)"))
                return
            default:
                break
            }
        }
        setStatus(.error(error.localizedDescription))
    }
}
