import AVFoundation
import Foundation

/// Real-time microphone / audio beat-reactive envelope tracker.
///
/// Captures default macOS audio input via `AVAudioEngine` and extracts a normalized
/// `0.0 ... 1.0` pulse combining RMS loudness and fast-attack transient beat peaks
/// so Creative FX outline width, glow bloom, and palette hue shift pulse live with voice or music.
public final class AudioBeatReactiveEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var audioEngine: AVAudioEngine?
    private var _isRunning = false
    private var _pulse: Float = 0.0
    private var _rmsLevel: Float = 0.0
    private var _runningFloor: Float = 0.015
    private var _sensitivity: Float = 0.75
    private var _lastError: String?

    public init() {}

    deinit {
        stop()
    }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isRunning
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

    /// Starts capturing live microphone input. Calls completion on main thread with success/error.
    public func start(completion: ((Bool, String?) -> Void)? = nil) {
        let auth = AVCaptureDevice.authorizationStatus(for: .audio)
        switch auth {
        case .authorized:
            let (ok, err) = startEngineInternal()
            DispatchQueue.main.async { completion?(ok, err) }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                guard let self else { return }
                if granted {
                    let (ok, err) = self.startEngineInternal()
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

    public func stop() {
        lock.lock()
        let eng = audioEngine
        audioEngine = nil
        _isRunning = false
        _pulse = 0.0
        _rmsLevel = 0.0
        lock.unlock()

        if let eng {
            eng.inputNode.removeTap(onBus: 0)
            eng.stop()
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

    private func startEngineInternal() -> (Bool, String?) {
        lock.lock()
        if _isRunning {
            lock.unlock()
            return (true, nil)
        }
        lock.unlock()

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
}
