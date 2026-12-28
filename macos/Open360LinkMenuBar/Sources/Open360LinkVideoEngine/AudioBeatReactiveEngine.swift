import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit

/// Real-time microphone OR macOS System Audio (Spotify / Music / Browser) beat-reactive envelope tracker.
///
/// - `.microphone`: Captures default macOS audio input via `AVAudioEngine`.
/// - `.systemAudio`: Captures system audio loopback via `ScreenCaptureKit` (`SCStream` audio-only,
///   excluding our own process audio, minimal 2x2 1fps video stub so GPU/CPU video overhead is ~0).
///
/// Both sources feed the same adaptive-floor RMS + transient beat-peak envelope (`0.0 ... 1.0`).
public final class AudioBeatReactiveEngine: NSObject, @unchecked Sendable {
    private let lock = NSLock()
    private var audioEngine: AVAudioEngine?
    private var scStream: SCStream?
    private var scOutputDelegate: SystemAudioStreamOutput?
    private let scQueue = DispatchQueue(label: "com.open360link.audio.system.loopback", qos: .userInteractive)

    private var _isRunning = false
    private var _activeSource: AudioBeatSource = .microphone
    private var _pulse: Float = 0.0
    private var _rmsLevel: Float = 0.0
    private var _runningFloor: Float = 0.015
    private var _sensitivity: Float = 0.75
    private var _lastError: String?

    public override init() {
        super.init()
    }

    deinit {
        stop()
    }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isRunning
    }

    public var activeSource: AudioBeatSource {
        lock.lock()
        defer { lock.unlock() }
        return _activeSource
    }

    public var sensitivity: Float {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _sensitivity
        }
        set {
            lock.lock()
            _sensitivity = max(0.05, min(2.0, newValue))
            lock.unlock()
        }
    }

    /// Current smoothed beat/energy pulse in `[0.0, 1.0]`.
    public var currentPulse: Float {
        lock.lock()
        defer { lock.unlock() }
        return _pulse
    }

    public var lastError: String? {
        lock.lock()
        defer { lock.unlock() }
        return _lastError
    }

    /// Starts capturing live audio from either `.microphone` or `.systemAudio` (Spotify / macOS loopback).
    public func start(source: AudioBeatSource = .microphone, completion: ((Bool, String?) -> Void)? = nil) {
        stop()
        lock.lock()
        _activeSource = source
        _lastError = nil
        lock.unlock()

        switch source {
        case .microphone:
            startMicrophone(completion: completion)
        case .systemAudio:
            startSystemAudioLoopback(completion: completion)
        }
    }

    public func stop() {
        lock.lock()
        let eng = audioEngine
        let stream = scStream
        audioEngine = nil
        scStream = nil
        scOutputDelegate = nil
        _isRunning = false
        _pulse = 0.0
        _rmsLevel = 0.0
        lock.unlock()

        if let eng {
            eng.inputNode.removeTap(onBus: 0)
            eng.stop()
        }
        if let stream {
            Task {
                try? await stream.stopCapture()
            }
        }
    }

    /// Processes a chunk of PCM float samples and updates the beat/energy envelope (also directly unit-testable).
    @discardableResult
    public func processSamples(_ samples: UnsafeBufferPointer<Float>) -> Float {
        guard !samples.isEmpty else { return currentPulse }

        var sumSq: Float = 0.0
        var peak: Float = 0.0
        for s in samples {
            let a = abs(s)
            sumSq += s * s
            if a > peak { peak = a }
        }
        let rms = sqrt(sumSq / Float(samples.count))

        lock.lock()
        let sens = _sensitivity
        // Slowly track background noise floor so quiet rooms don't false-trigger
        let floorAlpha: Float = rms < _runningFloor ? 0.15 : 0.012
        _runningFloor = max(0.004, min(0.25, _runningFloor * (1.0 - floorAlpha) + rms * floorAlpha))

        // Transient punch above noise floor + absolute RMS gain
        let aboveFloor = max(0.0, rms - _runningFloor * 1.15)
        let gain = 3.2 + sens * 7.5
        let instantEnergy = min(1.0, aboveFloor * gain + max(0.0, peak - _runningFloor * 1.8) * (0.45 * sens))

        // Fast attack (0.72), smooth decay (0.82) for musical glow breathing
        if instantEnergy > _pulse {
            _pulse = _pulse * 0.28 + instantEnergy * 0.72
        } else {
            _pulse = _pulse * 0.82 + instantEnergy * 0.18
        }
        if _pulse < 0.01 { _pulse = 0.0 }
        _rmsLevel = rms
        let result = _pulse
        lock.unlock()
        return result
    }

    /// Extracts Float32 PCM samples from a `ScreenCaptureKit` audio `CMSampleBuffer` and updates pulse.
    fileprivate func processAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return
        }
        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0,
              asbd.mBitsPerChannel == 32 else {
            return
        }

        var blockBuffer: CMBlockBuffer?
        var audioBufferList = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: nil)
        )
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: &audioBufferList,
            bufferListSize: MemoryLayout<AudioBufferList>.size,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr, let data = audioBufferList.mBuffers.mData else { return }
        let sampleCount = Int(audioBufferList.mBuffers.mDataByteSize) / MemoryLayout<Float>.size
        guard sampleCount > 0 else { return }
        let ptr = data.assumingMemoryBound(to: Float.self)
        processSamples(UnsafeBufferPointer(start: ptr, count: sampleCount))
    }

    // MARK: - Microphone Capture

    private func startMicrophone(completion: ((Bool, String?) -> Void)?) {
        let auth = AVCaptureDevice.authorizationStatus(for: .audio)
        switch auth {
        case .authorized:
            let (ok, err) = startMicEngineInternal()
            DispatchQueue.main.async { completion?(ok, err) }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                guard let self else { return }
                if granted {
                    let (ok, err) = self.startMicEngineInternal()
                    DispatchQueue.main.async { completion?(ok, err) }
                } else {
                    self.lock.lock()
                    self._lastError = "Microphone permission denied in System Settings."
                    self.lock.unlock()
                    DispatchQueue.main.async { completion?(false, "Microphone permission denied in System Settings.") }
                }
            }
        case .denied, .restricted:
            lock.lock()
            _lastError = "Microphone permission denied in System Settings."
            lock.unlock()
            DispatchQueue.main.async { completion?(false, "Microphone permission denied in System Settings.") }
        @unknown default:
            DispatchQueue.main.async { completion?(false, "Unknown microphone authorization status.") }
        }
    }

    private func startMicEngineInternal() -> (Bool, String?) {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.channelCount > 0, hwFormat.sampleRate > 0 else {
            lock.lock()
            _lastError = "No active microphone input device found."
            lock.unlock()
            return (false, "No active microphone input device found.")
        }

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            guard let self, let channelData = buffer.floatChannelData else { return }
            let count = Int(buffer.frameLength)
            guard count > 0 else { return }
            let ptr = UnsafeBufferPointer(start: channelData[0], count: count)
            self.processSamples(ptr)
        }

        do {
            try engine.start()
            lock.lock()
            audioEngine = engine
            _isRunning = true
            _lastError = nil
            lock.unlock()
            return (true, nil)
        } catch {
            inputNode.removeTap(onBus: 0)
            let msg = "Audio engine failed to start: \(error.localizedDescription)"
            lock.lock()
            _lastError = msg
            lock.unlock()
            return (false, msg)
        }
    }

    // MARK: - System Audio Loopback (ScreenCaptureKit)

    private func startSystemAudioLoopback(completion: ((Bool, String?) -> Void)?) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let display = shareable.displays.first else {
                    let msg = "No display available for ScreenCaptureKit audio loopback."
                    self.lock.withLock { self._lastError = msg }
                    DispatchQueue.main.async { completion?(false, msg) }
                    return
                }

                let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
                let cfg = SCStreamConfiguration()
                // Minimal 2x2 @ 1fps video stub so ScreenCaptureKit streams system audio with ~0 video overhead
                cfg.width = 2
                cfg.height = 2
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
                cfg.showsCursor = false
                cfg.capturesAudio = true
                cfg.excludesCurrentProcessAudio = true
                cfg.sampleRate = 48_000
                cfg.channelCount = 2

                let outputDelegate = SystemAudioStreamOutput { [weak self] sampleBuffer in
                    self?.processAudioSampleBuffer(sampleBuffer)
                }
                let stream = SCStream(filter: filter, configuration: cfg, delegate: nil)
                try stream.addStreamOutput(outputDelegate, type: .audio, sampleHandlerQueue: self.scQueue)
                try await stream.startCapture()

                self.lock.withLock {
                    self.scStream = stream
                    self.scOutputDelegate = outputDelegate
                    self._isRunning = true
                    self._lastError = nil
                }
                DispatchQueue.main.async { completion?(true, nil) }
            } catch {
                let msg = "System Audio loopback needs Screen & System Audio Recording permission (\(error.localizedDescription))."
                self.lock.withLock { self._lastError = msg }
                DispatchQueue.main.async { completion?(false, msg) }
            }
        }
    }
}

private final class SystemAudioStreamOutput: NSObject, SCStreamOutput {
    private let handler: (CMSampleBuffer) -> Void

    init(handler: @escaping (CMSampleBuffer) -> Void) {
        self.handler = handler
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        handler(sampleBuffer)
    }
}
