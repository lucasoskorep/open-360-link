import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation
import IOKit.audio

private let kVirtualCameraDeviceName = "Open 360 Link Virtual Camera"
private let kSourceStreamName = "Open 360 Link Virtual Camera"
private let kSinkStreamName = "Open 360 Link Studio Sink"
private let kProviderManufacturer = "Open 360 Link"
private let kDeviceModel = "Open 360 Link Studio Virtual Camera"

// Stable deterministic UUIDs so macOS clients remember the virtual camera across restarts.
private let kDeviceUUID = UUID(uuidString: "A7B42D10-3600-4E1A-9C51-0F3600110001")!
private let kSourceStreamUUID = UUID(uuidString: "A7B42D10-3600-4E1A-9C51-0F3600110002")!
private let kSinkStreamUUID = UUID(uuidString: "A7B42D10-3600-4E1A-9C51-0F3600110003")!

private let kStandbyIdleThresholdNs: UInt64 = 1_500_000_000 // 1.5s
private let kStandbyIntervalMs: Int = 500 // 2 fps
private let kDefaultSinkBufferQueueSize: Int = 3
private let kEmptyQueuePollDelayMs: Int = 4
private let kPostFramePollDelayMs: Int = 2
private let kErrorRetryDelayMs: Int = 20

private func currentHostTimeNs() -> UInt64 {
    let time = CMClockGetTime(CMClockGetHostTimeClock())
    let ns = CMTimeConvertScale(time, timescale: 1_000_000_000, method: .default)
    return ns.value > 0 ? UInt64(ns.value) : 0
}

private func makeBGRAFormatDescription(width: Int32, height: Int32) -> CMVideoFormatDescription? {
    let extensions: [CFString: Any] = [
        kCMFormatDescriptionExtension_FormatName: "BGRA",
        kCVImageBufferColorPrimariesKey: kCVImageBufferColorPrimaries_ITU_R_709_2,
        kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_709_2,
        kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
    ]
    var description: CMVideoFormatDescription?
    let status = CMVideoFormatDescriptionCreate(
        allocator: kCFAllocatorDefault,
        codecType: kCVPixelFormatType_32BGRA,
        width: width,
        height: height,
        extensions: extensions as CFDictionary,
        formatDescriptionOut: &description
    )
    return status == noErr ? description : nil
}

struct StreamFormatSpec {
    let width: Int32
    let height: Int32
    let minFrameDuration: CMTime
    let maxFrameDuration: CMTime
    let format: CMIOExtensionStreamFormat
    let formatDescription: CMVideoFormatDescription

    func clampedFrameDuration(_ requested: CMTime) -> CMTime {
        guard requested.isValid, requested.isNumeric, CMTimeGetSeconds(requested) > 0 else {
            return minFrameDuration
        }
        if CMTimeCompare(requested, minFrameDuration) < 0 {
            return minFrameDuration
        }
        if CMTimeCompare(requested, maxFrameDuration) > 0 {
            return maxFrameDuration
        }
        return requested
    }
}

private func buildSupportedFormats() -> [StreamFormatSpec] {
    let definitions: [(Int32, Int32, Int32, Int32)] = [
        // (width, height, minFPS, maxFPS)
        (1920, 1080, 30, 60),
        (3840, 2160, 30, 60),
    ]
    var specs: [StreamFormatSpec] = []
    for (width, height, minFPS, maxFPS) in definitions {
        guard let desc = makeBGRAFormatDescription(width: width, height: height) else {
            continue
        }
        let minDuration = CMTime(value: 1, timescale: maxFPS) // shortest duration = max FPS (60)
        let maxDuration = CMTime(value: 1, timescale: minFPS) // longest duration = min FPS (30)
        // validFrameDurations: nil advertises the full continuous 30–60 fps range to AVCaptureDevice / Zoom / OBS.
        let streamFormat = CMIOExtensionStreamFormat(
            formatDescription: desc,
            maxFrameDuration: maxDuration,
            minFrameDuration: minDuration,
            validFrameDurations: nil
        )
        specs.append(StreamFormatSpec(
            width: width,
            height: height,
            minFrameDuration: minDuration,
            maxFrameDuration: maxDuration,
            format: streamFormat,
            formatDescription: desc
        ))
    }
    return specs
}

// MARK: - Provider Source

final class Open360CameraProviderSource: NSObject, CMIOExtensionProviderSource {
    private(set) var provider: CMIOExtensionProvider!
    private let queue: DispatchQueue
    private let deviceSource: Open360CameraDeviceSource

    init(clientQueue: DispatchQueue?) {
        let resolvedQueue = clientQueue ?? DispatchQueue(
            label: "com.anthonyumeh.Open360LinkStudio.CameraExtension.provider",
            qos: .userInteractive
        )
        self.queue = resolvedQueue
        self.deviceSource = Open360CameraDeviceSource(queue: resolvedQueue)
        super.init()

        self.provider = CMIOExtensionProvider(source: self, clientQueue: resolvedQueue)
        do {
            try self.provider.addDevice(deviceSource.device)
        } catch {
            NSLog("[Open360CameraExtension] Failed to add device: %@", error.localizedDescription)
        }
    }

    func connect(to client: CMIOExtensionClient) throws {
        // Accept local clients; CMIO enforces camera TCC permissions on source capture.
    }

    func disconnect(from client: CMIOExtensionClient) {
        deviceSource.handleClientDisconnect(client)
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        [
            .providerName,
            .providerManufacturer,
        ]
    }

    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let providerProperties = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerName) {
            providerProperties.name = kVirtualCameraDeviceName
        }
        if properties.contains(.providerManufacturer) {
            providerProperties.manufacturer = kProviderManufacturer
        }
        return providerProperties
    }

    func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {
        // All provider properties are read-only.
    }
}

// MARK: - Device Source

final class Open360CameraDeviceSource: NSObject, CMIOExtensionDeviceSource {
    private(set) var device: CMIOExtensionDevice!
    private let queue: DispatchQueue
    private let formatSpecs: [StreamFormatSpec]
    private let standbyRenderer = StandbyFrameRenderer()

    private let sourceStreamSource: Open360SourceStreamSource
    private let sinkStreamSource: Open360SinkStreamSource

    private var standbyTimer: DispatchSourceTimer?
    private var lastSinkFrameHostTimeNs: UInt64 = 0
    private var activeSinkClient: CMIOExtensionClient?
    private var isConsumingSink = false

    init(queue: DispatchQueue) {
        self.queue = queue
        self.formatSpecs = buildSupportedFormats()
        self.sourceStreamSource = Open360SourceStreamSource(formatSpecs: formatSpecs)
        self.sinkStreamSource = Open360SinkStreamSource(formatSpecs: formatSpecs)
        super.init()

        self.device = CMIOExtensionDevice(
            localizedName: kVirtualCameraDeviceName,
            deviceID: kDeviceUUID,
            legacyDeviceID: kDeviceUUID.uuidString,
            source: self
        )

        sourceStreamSource.onStreamingStateChanged = { [weak self] streaming in
            self?.handleSourceStreamingChanged(streaming)
        }
        sinkStreamSource.onStartRequested = { [weak self] in
            self?.beginSinkConsumptionIfNeeded()
        }
        sinkStreamSource.onStopRequested = { [weak self] in
            self?.stopSinkConsumption()
        }

        do {
            try device.addStream(sourceStreamSource.stream)
            try device.addStream(sinkStreamSource.stream)
        } catch {
            NSLog("[Open360CameraExtension] Failed to add streams: %@", error.localizedDescription)
        }
    }

    deinit {
        standbyTimer?.cancel()
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        [
            .deviceTransportType,
            .deviceModel,
        ]
    }

    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let deviceProperties = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceTransportType) {
            deviceProperties.transportType = Int(kIOAudioDeviceTransportTypeVirtual)
        }
        if properties.contains(.deviceModel) {
            deviceProperties.model = kDeviceModel
        }
        return deviceProperties
    }

    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {
        // All device properties are read-only.
    }

    func handleClientDisconnect(_ client: CMIOExtensionClient) {
        if activeSinkClient?.clientID == client.clientID {
            stopSinkConsumption()
        }
    }

    private func handleSourceStreamingChanged(_ streaming: Bool) {
        if streaming {
            startStandbyTimerIfNeeded()
            // Emit one standby frame immediately if no sink frame arrived recently.
            emitStandbyFrameIfIdle()
        } else {
            standbyTimer?.cancel()
            standbyTimer = nil
        }
    }

    private func startStandbyTimerIfNeeded() {
        guard standbyTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + .milliseconds(kStandbyIntervalMs),
            repeating: .milliseconds(kStandbyIntervalMs),
            leeway: .milliseconds(50)
        )
        timer.setEventHandler { [weak self] in
            self?.emitStandbyFrameIfIdle()
        }
        timer.resume()
        standbyTimer = timer
    }

    private func emitStandbyFrameIfIdle() {
        guard sourceStreamSource.isStreaming else { return }
        let nowNs = currentHostTimeNs()
        if lastSinkFrameHostTimeNs > 0 && nowNs >= lastSinkFrameHostTimeNs &&
            (nowNs - lastSinkFrameHostTimeNs) <= kStandbyIdleThresholdNs {
            return
        }

        let specIndex = min(max(sourceStreamSource.activeFormatIndex, 0), max(formatSpecs.count - 1, 0))
        guard formatSpecs.indices.contains(specIndex) else { return }
        let spec = formatSpecs[specIndex]
        let pts = CMClockGetTime(CMClockGetHostTimeClock())
        let standbyDuration = CMTime(value: Int64(kStandbyIntervalMs), timescale: 1000)

        guard let sampleBuffer = standbyRenderer.makeSampleBuffer(
            width: Int(spec.width),
            height: Int(spec.height),
            formatDescription: spec.formatDescription,
            presentationTime: pts,
            frameDuration: standbyDuration
        ) else {
            return
        }

        sourceStreamSource.stream.send(
            sampleBuffer,
            discontinuity: [],
            hostTimeInNanoseconds: nowNs
        )
    }

    private func beginSinkConsumptionIfNeeded() {
        guard sinkStreamSource.isStreaming else { return }
        guard !isConsumingSink else { return }
        guard let client = sinkStreamSource.stream.streamingClients.first else {
            queue.asyncAfter(deadline: .now() + .milliseconds(kErrorRetryDelayMs)) { [weak self] in
                self?.beginSinkConsumptionIfNeeded()
            }
            return
        }
        activeSinkClient = client
        isConsumingSink = true
        consumeNextSinkSampleBuffer(from: client)
    }

    private func stopSinkConsumption() {
        isConsumingSink = false
        activeSinkClient = nil
    }

    private func consumeNextSinkSampleBuffer(from client: CMIOExtensionClient) {
        guard isConsumingSink, sinkStreamSource.isStreaming else {
            isConsumingSink = false
            return
        }

        sinkStreamSource.stream.consumeSampleBuffer(from: client) { [weak self] sampleBuffer, sequenceNumber, discontinuity, hasMoreSampleBuffers, error in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self else { return }
                guard self.isConsumingSink, self.sinkStreamSource.isStreaming else {
                    self.isConsumingSink = false
                    return
                }

                if let error {
                    NSLog("[Open360CameraExtension] Sink consume error: %@", error.localizedDescription)
                    self.sinkStreamSource.incrementUnderrun()
                    if self.sinkStreamSource.stream.streamingClients.contains(where: { $0.clientID == client.clientID }) {
                        self.queue.asyncAfter(deadline: .now() + .milliseconds(kErrorRetryDelayMs)) { [weak self] in
                            self?.consumeNextSinkSampleBuffer(from: client)
                        }
                    } else {
                        self.stopSinkConsumption()
                    }
                    return
                }

                let nowNs = currentHostTimeNs()
                if let sampleBuffer {
                    self.lastSinkFrameHostTimeNs = nowNs

                    // Forward zero-copy IOSurface-backed sample buffer directly to active source clients.
                    if self.sourceStreamSource.isStreaming {
                        self.sourceStreamSource.stream.send(
                            sampleBuffer,
                            discontinuity: discontinuity,
                            hostTimeInNanoseconds: nowNs
                        )
                    }

                    // Notify sink client that this sequence number has been consumed.
                    let scheduled = CMIOExtensionScheduledOutput(
                        sequenceNumber: sequenceNumber,
                        hostTimeInNanoseconds: nowNs
                    )
                    self.sinkStreamSource.stream.notifyScheduledOutputChanged(scheduled)
                }

                if hasMoreSampleBuffers {
                    self.consumeNextSinkSampleBuffer(from: client)
                } else {
                    let delay = sampleBuffer == nil ? kEmptyQueuePollDelayMs : kPostFramePollDelayMs
                    self.queue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
                        self?.consumeNextSinkSampleBuffer(from: client)
                    }
                }
            }
        }
    }
}

// MARK: - Source Stream (Zoom / Meet / Teams / FaceTime / OBS)

final class Open360SourceStreamSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    private let formatSpecs: [StreamFormatSpec]
    private var streamingClientCount = 0

    var activeFormatIndex: Int = 0
    var activeFrameDuration: CMTime
    var activeMaxFrameDuration: CMTime
    var onStreamingStateChanged: ((Bool) -> Void)?

    var isStreaming: Bool {
        streamingClientCount > 0
    }

    init(formatSpecs: [StreamFormatSpec]) {
        self.formatSpecs = formatSpecs
        self.activeFrameDuration = formatSpecs.first?.minFrameDuration ?? CMTime(value: 1, timescale: 60)
        self.activeMaxFrameDuration = formatSpecs.first?.maxFrameDuration ?? CMTime(value: 1, timescale: 30)
        super.init()
        self.stream = CMIOExtensionStream(
            localizedName: kSourceStreamName,
            streamID: kSourceStreamUUID,
            direction: .source,
            clockType: .hostTime,
            source: self
        )
    }

    var formats: [CMIOExtensionStreamFormat] {
        formatSpecs.map(\.format)
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        [
            .streamActiveFormatIndex,
            .streamFrameDuration,
            .streamMaxFrameDuration,
        ]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let streamProperties = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) {
            streamProperties.activeFormatIndex = activeFormatIndex
        }
        if properties.contains(.streamFrameDuration) {
            streamProperties.frameDuration = activeFrameDuration
        }
        if properties.contains(.streamMaxFrameDuration) {
            streamProperties.maxFrameDuration = activeMaxFrameDuration
        }
        return streamProperties
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
        if let newIndex = streamProperties.activeFormatIndex {
            guard formatSpecs.indices.contains(newIndex) else {
                throw NSError(
                    domain: NSOSStatusErrorDomain,
                    code: Int(kCMIOHardwareIllegalOperationError),
                    userInfo: [NSLocalizedDescriptionKey: "Invalid activeFormatIndex \(newIndex)"]
                )
            }
            activeFormatIndex = newIndex
            let spec = formatSpecs[newIndex]
            activeFrameDuration = spec.clampedFrameDuration(activeFrameDuration)
            activeMaxFrameDuration = spec.clampedFrameDuration(activeMaxFrameDuration)
        }
        if let requestedDuration = streamProperties.frameDuration, formatSpecs.indices.contains(activeFormatIndex) {
            activeFrameDuration = formatSpecs[activeFormatIndex].clampedFrameDuration(requestedDuration)
        }
        if let requestedMaxDuration = streamProperties.maxFrameDuration, formatSpecs.indices.contains(activeFormatIndex) {
            activeMaxFrameDuration = formatSpecs[activeFormatIndex].clampedFrameDuration(requestedMaxDuration)
        }
    }

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        true
    }

    func startStream() throws {
        streamingClientCount += 1
        if streamingClientCount == 1 {
            onStreamingStateChanged?(true)
        }
    }

    func stopStream() throws {
        streamingClientCount = max(0, streamingClientCount - 1)
        if streamingClientCount == 0 {
            onStreamingStateChanged?(false)
        }
    }
}

// MARK: - Sink Stream (Zero-copy IOSurface frame ingestion from host app)

final class Open360SinkStreamSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    private let formatSpecs: [StreamFormatSpec]
    private var streamingClientCount = 0
    private var sinkBufferQueueSize: Int = kDefaultSinkBufferQueueSize
    private var sinkBuffersRequiredForStartup: Int = 1
    private var sinkBufferUnderrunCount: Int = 0
    private var sinkEndOfData: Int = 0

    var activeFormatIndex: Int = 0
    var activeFrameDuration: CMTime
    var activeMaxFrameDuration: CMTime
    var onStartRequested: (() -> Void)?
    var onStopRequested: (() -> Void)?

    var isStreaming: Bool {
        streamingClientCount > 0
    }

    init(formatSpecs: [StreamFormatSpec]) {
        self.formatSpecs = formatSpecs
        self.activeFrameDuration = formatSpecs.first?.minFrameDuration ?? CMTime(value: 1, timescale: 60)
        self.activeMaxFrameDuration = formatSpecs.first?.maxFrameDuration ?? CMTime(value: 1, timescale: 30)
        super.init()
        self.stream = CMIOExtensionStream(
            localizedName: kSinkStreamName,
            streamID: kSinkStreamUUID,
            direction: .sink,
            clockType: .hostTime,
            source: self
        )
    }

    func incrementUnderrun() {
        sinkBufferUnderrunCount += 1
    }

    var formats: [CMIOExtensionStreamFormat] {
        formatSpecs.map(\.format)
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        [
            .streamActiveFormatIndex,
            .streamFrameDuration,
            .streamMaxFrameDuration,
            .streamSinkBufferQueueSize,
            .streamSinkBuffersRequiredForStartup,
            .streamSinkBufferUnderrunCount,
            .streamSinkEndOfData,
        ]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let streamProperties = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) {
            streamProperties.activeFormatIndex = activeFormatIndex
        }
        if properties.contains(.streamFrameDuration) {
            streamProperties.frameDuration = activeFrameDuration
        }
        if properties.contains(.streamMaxFrameDuration) {
            streamProperties.maxFrameDuration = activeMaxFrameDuration
        }
        if properties.contains(.streamSinkBufferQueueSize) {
            streamProperties.sinkBufferQueueSize = sinkBufferQueueSize
        }
        if properties.contains(.streamSinkBuffersRequiredForStartup) {
            streamProperties.sinkBuffersRequiredForStartup = sinkBuffersRequiredForStartup
        }
        if properties.contains(.streamSinkBufferUnderrunCount) {
            streamProperties.sinkBufferUnderrunCount = sinkBufferUnderrunCount
        }
        if properties.contains(.streamSinkEndOfData) {
            streamProperties.sinkEndOfData = sinkEndOfData
        }
        return streamProperties
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
        if let newIndex = streamProperties.activeFormatIndex {
            guard formatSpecs.indices.contains(newIndex) else {
                throw NSError(
                    domain: NSOSStatusErrorDomain,
                    code: Int(kCMIOHardwareIllegalOperationError),
                    userInfo: [NSLocalizedDescriptionKey: "Invalid sink activeFormatIndex \(newIndex)"]
                )
            }
            activeFormatIndex = newIndex
            let spec = formatSpecs[newIndex]
            activeFrameDuration = spec.clampedFrameDuration(activeFrameDuration)
            activeMaxFrameDuration = spec.clampedFrameDuration(activeMaxFrameDuration)
        }
        if let requestedDuration = streamProperties.frameDuration, formatSpecs.indices.contains(activeFormatIndex) {
            activeFrameDuration = formatSpecs[activeFormatIndex].clampedFrameDuration(requestedDuration)
        }
        if let requestedMaxDuration = streamProperties.maxFrameDuration, formatSpecs.indices.contains(activeFormatIndex) {
            activeMaxFrameDuration = formatSpecs[activeFormatIndex].clampedFrameDuration(requestedMaxDuration)
        }
        if let queueSize = streamProperties.sinkBufferQueueSize {
            sinkBufferQueueSize = max(1, min(10, queueSize))
        }
        if let startup = streamProperties.sinkBuffersRequiredForStartup {
            sinkBuffersRequiredForStartup = max(1, min(sinkBufferQueueSize, startup))
        }
        if let endOfData = streamProperties.sinkEndOfData {
            sinkEndOfData = endOfData
        }
    }

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        true
    }

    func startStream() throws {
        streamingClientCount += 1
        sinkEndOfData = 0
        if streamingClientCount == 1 {
            onStartRequested?()
        }
    }

    func stopStream() throws {
        streamingClientCount = max(0, streamingClientCount - 1)
        if streamingClientCount == 0 {
            sinkEndOfData = 1
            onStopRequested?()
        }
    }
}
