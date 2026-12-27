import CoreFoundation
import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation
import Open360LinkVideoEngine

public enum VirtualCameraSinkStatus: Equatable, Sendable {
    case disconnected
    case waitingForExtension
    case ready
    case streaming
    case error(String)

    public var isAvailable: Bool {
        switch self {
        case .ready, .streaming:
            return true
        case .disconnected, .waitingForExtension, .error:
            return false
        }
    }

    public var displayText: String {
        switch self {
        case .disconnected: return "Not Installed"
        case .waitingForExtension: return "Waiting for Virtual Camera"
        case .ready: return "Ready"
        case .streaming: return "Streaming"
        case .error(let msg): return "Error: \(msg)"
        }
    }
}

/// Discovers `"Open 360 Link Virtual Camera"` via CoreMediaIO and pushes zero-copy
/// `IOSurface`-backed `CVPixelBuffer` frames into its Sink Stream `CMSimpleQueue`.
///
/// Uses a single-producer/single-consumer safe drop-oldest pending slot: if the
/// CoreMediaIO sink queue is full when a new frame arrives, the newest frame replaces
/// any unsubmitted pending frame and is pushed as soon as `queueAlteredProc` fires.
public final class VirtualCameraSinkClient: VideoFrameSink, @unchecked Sendable {
    public static let deviceName = "Open 360 Link Virtual Camera"
    public static let sinkStreamName = "Open 360 Link Studio Sink"

    private let lock = NSLock()
    private var deviceID: CMIOObjectID = CMIOObjectID(kCMIOObjectUnknown)
    private var sinkStreamID: CMIOStreamID = CMIOObjectID(kCMIOStreamUnknown)
    private var sinkQueue: CMSimpleQueue?
    private var cachedFormatDescription: CMVideoFormatDescription?
    private var cachedWidth: Int32 = 0
    private var cachedHeight: Int32 = 0
    private var isStreamStarted = false
    private var isOutputEnabled = false
    private var pendingFrame: (pixelBuffer: CVPixelBuffer, presentationTime: CMTime)?
    private var queueAlteredToken: UnsafeMutableRawPointer?

    private var _status: VirtualCameraSinkStatus = .disconnected
    private var _framesSent: UInt64 = 0
    private var _framesDropped: UInt64 = 0

    public var onStatusChange: ((VirtualCameraSinkStatus) -> Void)?

    public init() {}

    deinit {
        stop()
    }

    public var status: VirtualCameraSinkStatus {
        lock.lock()
        defer { lock.unlock() }
        return _status
    }

    public var framesSent: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _framesSent
    }

    public var framesDropped: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _framesDropped
    }

    public var isEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isOutputEnabled
    }

    public func setEnabled(_ enabled: Bool) {
        lock.lock()
        isOutputEnabled = enabled
        lock.unlock()

        if enabled {
            refresh()
        } else {
            stopStreamLocked()
            if let foundDeviceID = Self.findDeviceID(named: Self.deviceName) {
                if let foundStreamID = Self.findSinkStreamID(deviceID: foundDeviceID, preferredName: Self.sinkStreamName) {
                    lock.lock()
                    deviceID = foundDeviceID
                    sinkStreamID = foundStreamID
                    isStreamStarted = false
                    lock.unlock()
                    updateStatus(.ready)
                } else {
                    updateStatus(.waitingForExtension)
                }
            } else {
                updateStatus(.disconnected)
            }
        }
    }

    /// Re-discovers the virtual camera device and sink stream. Opens the CMIO sink stream
    /// lazily only when output is enabled so idle Studio never hogs the extension sink queue.
    @discardableResult
    public func refresh() -> Bool {
        guard let foundDeviceID = Self.findDeviceID(named: Self.deviceName) else {
            stopStreamLocked()
            updateStatus(.disconnected)
            return false
        }
        guard let foundStreamID = Self.findSinkStreamID(deviceID: foundDeviceID, preferredName: Self.sinkStreamName) else {
            stopStreamLocked()
            updateStatus(.waitingForExtension)
            return false
        }

        lock.lock()
        let enabled = isOutputEnabled
        let alreadyActive = isStreamStarted && deviceID == foundDeviceID && sinkStreamID == foundStreamID
        lock.unlock()

        if enabled {
            if alreadyActive {
                updateStatus(.streaming)
                return true
            }
            return startSinkStream(deviceID: foundDeviceID, streamID: foundStreamID)
        } else {
            stopStreamLocked()
            lock.lock()
            deviceID = foundDeviceID
            sinkStreamID = foundStreamID
            isStreamStarted = false
            lock.unlock()
            updateStatus(.ready)
            return true
        }
    }

    private func startSinkStream(deviceID foundDeviceID: CMIOObjectID, streamID foundStreamID: CMIOStreamID) -> Bool {
        stopStreamLocked()

        let retainedSelf = Unmanaged.passRetained(self).toOpaque()
        var unmanagedQueue: Unmanaged<CMSimpleQueue>?
        let copyStatus = CMIOStreamCopyBufferQueue(
            foundStreamID,
            Self.queueAlteredCallback,
            retainedSelf,
            &unmanagedQueue
        )

        guard copyStatus == noErr, let queue = unmanagedQueue?.takeRetainedValue() else {
            Unmanaged<VirtualCameraSinkClient>.fromOpaque(retainedSelf).release()
            updateStatus(.error("CMIOStreamCopyBufferQueue failed (\(copyStatus))"))
            return false
        }

        let startStatus = CMIODeviceStartStream(foundDeviceID, foundStreamID)
        guard startStatus == noErr else {
            var dummyQueue: Unmanaged<CMSimpleQueue>?
            _ = CMIOStreamCopyBufferQueue(foundStreamID, nil, nil, &dummyQueue)
            _ = dummyQueue?.takeRetainedValue()
            Unmanaged<VirtualCameraSinkClient>.fromOpaque(retainedSelf).release()
            updateStatus(.error("CMIODeviceStartStream failed (\(startStatus))"))
            return false
        }

        lock.lock()
        deviceID = foundDeviceID
        sinkStreamID = foundStreamID
        sinkQueue = queue
        queueAlteredToken = retainedSelf
        isStreamStarted = true
        pendingFrame = nil
        let nextStatus: VirtualCameraSinkStatus = isOutputEnabled ? .streaming : .ready
        lock.unlock()

        updateStatus(nextStatus)
        return true
    }

    /// Stops the sink stream and releases the `CMSimpleQueue`.
    public func stop() {
        stopStreamLocked()
        updateStatus(.disconnected)
    }

    private func stopStreamLocked() {
        lock.lock()
        let devID = deviceID
        let strID = sinkStreamID
        let started = isStreamStarted
        let token = queueAlteredToken
        deviceID = CMIOObjectID(kCMIOObjectUnknown)
        sinkStreamID = CMIOObjectID(kCMIOStreamUnknown)
        sinkQueue = nil
        queueAlteredToken = nil
        isStreamStarted = false
        pendingFrame = nil
        cachedFormatDescription = nil
        cachedWidth = 0
        cachedHeight = 0
        lock.unlock()

        if started && devID != CMIOObjectID(kCMIOObjectUnknown) && strID != CMIOObjectID(kCMIOStreamUnknown) {
            // Unregister queue altered proc before stopping stream.
            var dummyQueue: Unmanaged<CMSimpleQueue>?
            _ = CMIOStreamCopyBufferQueue(strID, nil, nil, &dummyQueue)
            _ = dummyQueue?.takeRetainedValue()
            _ = CMIODeviceStopStream(devID, strID)
        }
        if let token {
            Unmanaged<VirtualCameraSinkClient>.fromOpaque(token).release()
        }
    }

    // MARK: - VideoFrameSink

    public func submitFrame(_ pixelBuffer: CVPixelBuffer, presentationTime: CMTime) {
        lock.lock()
        guard isOutputEnabled else {
            lock.unlock()
            return
        }
        guard isStreamStarted, let queue = sinkQueue else {
            lock.unlock()
            return
        }

        let capacity = CMSimpleQueueGetCapacity(queue)
        let count = CMSimpleQueueGetCount(queue)
        if capacity > 0 && count >= capacity {
            // Queue is full: keep only the newest frame (drop-oldest without touching CMIO's dequeue side).
            if pendingFrame != nil {
                _framesDropped += 1
            }
            pendingFrame = (pixelBuffer, presentationTime)
            lock.unlock()
            return
        }

        let sampleBuffer = makeSampleBufferLocked(pixelBuffer: pixelBuffer, presentationTime: presentationTime)
        lock.unlock()

        guard let sampleBuffer else {
            lock.lock()
            _framesDropped += 1
            lock.unlock()
            return
        }

        enqueueSampleBuffer(sampleBuffer, queue: queue, fallbackFrame: (pixelBuffer, presentationTime))
    }

    private func flushPendingFrameIfPossible() {
        lock.lock()
        guard isOutputEnabled, isStreamStarted, let queue = sinkQueue, let pending = pendingFrame else {
            lock.unlock()
            return
        }
        let capacity = CMSimpleQueueGetCapacity(queue)
        let count = CMSimpleQueueGetCount(queue)
        guard capacity == 0 || count < capacity else {
            lock.unlock()
            return
        }
        pendingFrame = nil
        let sampleBuffer = makeSampleBufferLocked(pixelBuffer: pending.pixelBuffer, presentationTime: pending.presentationTime)
        lock.unlock()

        guard let sampleBuffer else {
            lock.lock()
            _framesDropped += 1
            lock.unlock()
            return
        }
        enqueueSampleBuffer(sampleBuffer, queue: queue, fallbackFrame: pending)
    }

    private func enqueueSampleBuffer(
        _ sampleBuffer: CMSampleBuffer,
        queue: CMSimpleQueue,
        fallbackFrame: (pixelBuffer: CVPixelBuffer, presentationTime: CMTime)
    ) {
        let rawBuffer = Unmanaged.passRetained(sampleBuffer).toOpaque()
        let status = CMSimpleQueueEnqueue(queue, element: rawBuffer)
        if status == noErr {
            lock.lock()
            _framesSent += 1
            let shouldMarkStreaming = (_status != .streaming)
            if shouldMarkStreaming {
                _status = .streaming
            }
            lock.unlock()
            if shouldMarkStreaming {
                onStatusChange?(.streaming)
            }
        } else {
            // Balance passRetained because CMIO did not take ownership of this sample buffer.
            Unmanaged<CMSampleBuffer>.fromOpaque(rawBuffer).release()
            lock.lock()
            _framesDropped += 1
            if status == kCMSimpleQueueError_QueueIsFull {
                pendingFrame = fallbackFrame
            }
            lock.unlock()
        }
    }

    private func makeSampleBufferLocked(
        pixelBuffer: CVPixelBuffer,
        presentationTime: CMTime
    ) -> CMSampleBuffer? {
        let width = Int32(CVPixelBufferGetWidth(pixelBuffer))
        let height = Int32(CVPixelBufferGetHeight(pixelBuffer))
        if cachedFormatDescription == nil || cachedWidth != width || cachedHeight != height {
            var formatDesc: CMVideoFormatDescription?
            let descStatus = CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &formatDesc
            )
            guard descStatus == noErr, let desc = formatDesc else {
                return nil
            }
            cachedFormatDescription = desc
            cachedWidth = width
            cachedHeight = height
        }
        guard let formatDescription = cachedFormatDescription else {
            return nil
        }

        let resolvedPTS = presentationTime.isValid && presentationTime.isNumeric
            ? presentationTime
            : CMClockGetTime(CMClockGetHostTimeClock())

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: resolvedPTS,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        return status == noErr ? sampleBuffer : nil
    }

    private func updateStatus(_ newStatus: VirtualCameraSinkStatus) {
        lock.lock()
        let changed = (_status != newStatus)
        _status = newStatus
        lock.unlock()
        if changed {
            onStatusChange?(newStatus)
        }
    }

    // MARK: - CoreMediaIO Discovery Helpers

    private static let queueAlteredCallback: CMIODeviceStreamQueueAlteredProc = { _, _, refCon in
        guard let refCon else { return }
        let client = Unmanaged<VirtualCameraSinkClient>.fromOpaque(refCon).takeUnretainedValue()
        client.flushPendingFrameIfPossible()
    }

    public static func isExtensionInstalled() -> Bool {
        guard let devID = findDeviceID(named: deviceName) else { return false }
        return findSinkStreamID(deviceID: devID, preferredName: sinkStreamName) != nil
    }

    private static func findDeviceID(named targetName: String) -> CMIOObjectID? {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var dataSize: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(
            CMIOObjectID(kCMIOObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return nil
        }

        let count = Int(dataSize) / MemoryLayout<CMIOObjectID>.size
        var devices = [CMIOObjectID](repeating: CMIOObjectID(kCMIOObjectUnknown), count: count)
        var usedSize: UInt32 = 0
        guard CMIOObjectGetPropertyData(
            CMIOObjectID(kCMIOObjectSystemObject),
            &address,
            0,
            nil,
            dataSize,
            &usedSize,
            &devices
        ) == noErr else {
            return nil
        }

        for device in devices {
            if let name = stringProperty(objectID: device, selector: kCMIOObjectPropertyName),
               name == targetName {
                return device
            }
        }
        return nil
    }

    private static func findSinkStreamID(deviceID: CMIOObjectID, preferredName: String) -> CMIOStreamID? {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyStreams),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var dataSize: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return nil
        }

        let count = Int(dataSize) / MemoryLayout<CMIOStreamID>.size
        var streams = [CMIOStreamID](repeating: CMIOObjectID(kCMIOStreamUnknown), count: count)
        var usedSize: UInt32 = 0
        guard CMIOObjectGetPropertyData(deviceID, &address, 0, nil, dataSize, &usedSize, &streams) == noErr else {
            return nil
        }

        // 1. Prefer exact localized name match (avoids CMIO direction 0/1 ambiguity).
        for stream in streams {
            if let name = stringProperty(objectID: stream, selector: kCMIOObjectPropertyName),
               name == preferredName {
                return stream
            }
        }

        // 2. Fallback: sink streams expose kCMIOStreamPropertyOutputBufferQueueSize.
        for stream in streams {
            var sinkAddr = CMIOObjectPropertyAddress(
                mSelector: CMIOObjectPropertySelector(kCMIOStreamPropertyOutputBufferQueueSize),
                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
            )
            if CMIOObjectHasProperty(stream, &sinkAddr) {
                return stream
            }
        }

        // 3. Final fallback: direction check (0 = output from host to sink on DAL).
        for stream in streams {
            if let direction = uint32Property(objectID: stream, selector: kCMIOStreamPropertyDirection),
               direction == 0 {
                return stream
            }
        }
        return nil
    }

    private static func stringProperty(objectID: CMIOObjectID, selector: Int) -> String? {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(selector),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        guard CMIOObjectHasProperty(objectID, &address) else { return nil }
        var dataSize: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(objectID, &address, 0, nil, &dataSize) == noErr,
              dataSize == UInt32(MemoryLayout<Unmanaged<CFString>?>.size) else {
            return nil
        }
        var value: Unmanaged<CFString>?
        var usedSize: UInt32 = 0
        let status = withUnsafeMutablePointer(to: &value) { ptr in
            CMIOObjectGetPropertyData(objectID, &address, 0, nil, dataSize, &usedSize, ptr)
        }
        guard status == noErr, let cfString = value?.takeRetainedValue() else {
            return nil
        }
        return cfString as String
    }

    private static func uint32Property(objectID: CMIOObjectID, selector: Int) -> UInt32? {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(selector),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        guard CMIOObjectHasProperty(objectID, &address) else { return nil }
        var value: UInt32 = 0
        var usedSize: UInt32 = 0
        let dataSize = UInt32(MemoryLayout<UInt32>.size)
        guard CMIOObjectGetPropertyData(objectID, &address, 0, nil, dataSize, &usedSize, &value) == noErr else {
            return nil
        }
        return value
    }
}
