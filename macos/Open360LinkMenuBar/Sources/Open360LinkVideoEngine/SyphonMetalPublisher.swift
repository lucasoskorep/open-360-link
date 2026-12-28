import CoreGraphics
import Foundation
import Metal
import ObjectiveC.runtime

/// Zero-copy GPU texture publisher wrapping `SyphonMetalServer` (`Syphon.framework`, BSD-2-Clause).
///
/// Dynamically loads `Syphon.framework` from the app bundle (`Contents/Frameworks/Syphon.framework`),
/// repository `Vendor/Syphon.framework`, or `/Applications/OBS.app/Contents/Frameworks/Syphon.framework`
/// so SwiftPM targets build and test without hard-linking a binary xcframework.
public final class SyphonMetalPublisher: MetalTextureSink, @unchecked Sendable {
    public static let defaultServerName = "Open 360 Link Studio (Alpha)"

    private let lock = NSLock()
    private let serverName: String
    private var serverObject: NSObject?
    private var activeDevice: MTLDevice?
    private var _isEnabled: Bool = false
    private var _wantsTransparentAlpha: Bool = true
    private var _framesPublished: UInt64 = 0
    private var _lastError: String?

    private typealias AllocIMP = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
    private typealias InitServerIMP = @convention(c) (UnsafeMutableRawPointer, Selector, NSString?, MTLDevice, NSDictionary?) -> Unmanaged<AnyObject>?
    private typealias PublishFrameIMP = @convention(c) (UnsafeMutableRawPointer, Selector, MTLTexture, MTLCommandBuffer, CGRect, Int8) -> Void
    private typealias HasClientsIMP = @convention(c) (UnsafeMutableRawPointer, Selector) -> Int8
    private typealias StopIMP = @convention(c) (UnsafeMutableRawPointer, Selector) -> Void

    private var publishIMP: PublishFrameIMP?
    private var hasClientsIMP: HasClientsIMP?
    private var stopIMP: StopIMP?

    private static let selInit = NSSelectorFromString("initWithName:device:options:")
    private static let selPublish = NSSelectorFromString("publishFrameTexture:onCommandBuffer:imageRegion:flipped:")
    private static let selHasClients = NSSelectorFromString("hasClients")
    private static let selStop = NSSelectorFromString("stop")

    public init(serverName: String = SyphonMetalPublisher.defaultServerName) {
        self.serverName = serverName
    }

    deinit {
        stop()
    }

    /// True if `Syphon.framework` can be located and loaded on this Mac.
    public static var isFrameworkAvailable: Bool {
        resolveSyphonServerClass() != nil
    }

    public var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isEnabled
    }

    public var wantsTransparentAlpha: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _wantsTransparentAlpha
        }
        set {
            lock.lock()
            _wantsTransparentAlpha = newValue
            lock.unlock()
        }
    }

    public var framesPublished: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _framesPublished
    }

    public var lastError: String? {
        lock.lock()
        defer { lock.unlock() }
        return _lastError
    }

    public var hasClients: Bool {
        lock.lock()
        let obj = serverObject
        let fn = hasClientsIMP
        lock.unlock()
        guard let obj, let fn else { return false }
        return fn(Unmanaged.passUnretained(obj).toOpaque(), Self.selHasClients) != 0
    }

    @discardableResult
    public func setEnabled(_ enabled: Bool, device: MTLDevice? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        if !enabled {
            stopLocked()
            _isEnabled = false
            return true
        }

        _isEnabled = true
        _lastError = nil
        if let dev = device ?? activeDevice ?? MTLCreateSystemDefaultDevice() {
            return ensureServerLocked(device: dev)
        }
        return false
    }

    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        stopLocked()
        _isEnabled = false
    }

    public func publishTexture(_ texture: MTLTexture, on commandBuffer: MTLCommandBuffer) {
        lock.lock()
        guard _isEnabled else {
            lock.unlock()
            return
        }
        if !ensureServerLocked(device: texture.device) {
            lock.unlock()
            return
        }
        guard let obj = serverObject, let publish = publishIMP else {
            lock.unlock()
            return
        }
        _framesPublished &+= 1
        lock.unlock()

        let region = CGRect(x: 0, y: 0, width: texture.width, height: texture.height)
        // Metal textures have top-left origin; Syphon/OBS expects bottom-left (flipped = 1).
        publish(Unmanaged.passUnretained(obj).toOpaque(), Self.selPublish, texture, commandBuffer, region, 1)
    }

    // MARK: - Private Runtime Binding

    private func ensureServerLocked(device: MTLDevice) -> Bool {
        if let existing = serverObject, activeDevice === device {
            _ = existing
            return true
        }
        stopLocked()

        guard let serverClass = Self.resolveSyphonServerClass() else {
            _lastError = "Syphon.framework not found"
            return false
        }
        guard let allocFn = class_getClassMethod(serverClass, NSSelectorFromString("alloc")),
              let initMethod = class_getInstanceMethod(serverClass, Self.selInit),
              let publishMethod = class_getInstanceMethod(serverClass, Self.selPublish),
              let stopMethod = class_getInstanceMethod(serverClass, Self.selStop) else {
            _lastError = "SyphonMetalServer methods unavailable"
            return false
        }

        let allocImp = unsafeBitCast(method_getImplementation(allocFn), to: AllocIMP.self)
        guard let allocated = allocImp(serverClass, NSSelectorFromString("alloc")) else {
            _lastError = "Failed to allocate SyphonMetalServer"
            return false
        }

        let initImp = unsafeBitCast(method_getImplementation(initMethod), to: InitServerIMP.self)
        guard let initResult = initImp(allocated.toOpaque(), Self.selInit, serverName as NSString, device, nil),
              let initialized = initResult.takeRetainedValue() as? NSObject else {
            _lastError = "SyphonMetalServer init returned nil"
            return false
        }

        self.serverObject = initialized
        self.activeDevice = device
        self.publishIMP = unsafeBitCast(method_getImplementation(publishMethod), to: PublishFrameIMP.self)
        self.stopIMP = unsafeBitCast(method_getImplementation(stopMethod), to: StopIMP.self)
        if let clientsMethod = class_getInstanceMethod(serverClass, Self.selHasClients) {
            self.hasClientsIMP = unsafeBitCast(method_getImplementation(clientsMethod), to: HasClientsIMP.self)
        }
        self._lastError = nil
        return true
    }

    private func stopLocked() {
        if let obj = serverObject, let stopFn = stopIMP {
            stopFn(Unmanaged.passUnretained(obj).toOpaque(), Self.selStop)
        }
        serverObject = nil
        activeDevice = nil
        publishIMP = nil
        hasClientsIMP = nil
        stopIMP = nil
    }

    private static let loadLock = NSLock()
    private static var cachedServerClass: AnyClass?
    private static var didAttemptLoad = false

    private static func resolveSyphonServerClass() -> AnyClass? {
        loadLock.lock()
        defer { loadLock.unlock() }

        if let cls = cachedServerClass ?? NSClassFromString("SyphonMetalServer") {
            cachedServerClass = cls
            return cls
        }
        if didAttemptLoad {
            return cachedServerClass
        }
        didAttemptLoad = true

        for url in candidateFrameworkURLs() {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            guard let bundle = Bundle(url: url), bundle.load() else { continue }
            if let cls = NSClassFromString("SyphonMetalServer") {
                cachedServerClass = cls
                return cls
            }
        }
        return nil
    }

    private static func candidateFrameworkURLs() -> [URL] {
        var urls: [URL] = []
        if let env = ProcessInfo.processInfo.environment["OPEN_360_LINK_SYPHON_FRAMEWORK"], !env.isEmpty {
            urls.append(URL(fileURLWithPath: env, isDirectory: true))
        }
        if let fwURL = Bundle.main.privateFrameworksURL {
            urls.append(fwURL.appendingPathComponent("Syphon.framework", isDirectory: true))
        }
        urls.append(Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks/Syphon.framework", isDirectory: true))

        let sourceFile = URL(fileURLWithPath: #filePath)
        let repoMacosDir = sourceFile
            .deletingLastPathComponent() // Open360LinkVideoEngine
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // Open360LinkMenuBar
            .deletingLastPathComponent() // macos
        urls.append(repoMacosDir.appendingPathComponent("Open360LinkStudio/Vendor/Syphon.framework", isDirectory: true))

        // Standard OBS Studio install on macOS ships universal BSD Syphon 5
        urls.append(URL(fileURLWithPath: "/Applications/OBS.app/Contents/Frameworks/Syphon.framework", isDirectory: true))
        return urls
    }
}
