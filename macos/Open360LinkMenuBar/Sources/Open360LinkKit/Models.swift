import Foundation

/// Mirrors Rust `open_360_link_protocol::CameraModel` serde externally-tagged enum JSON.
public enum CameraModel: Equatable, Hashable, Sendable {
    case link
    case link2
    case link2C
    case puc3Gimbal(UInt16)
    case puc3Host
    case linkSimpleClass
    case unknown(UInt16)

    public var displayName: String {
        switch self {
        case .link: return "Insta360 Link"
        case .link2: return "Insta360 Link 2"
        case .link2C: return "Insta360 Link 2C"
        case .puc3Gimbal: return "Insta360 Link 2 Pro"
        case .puc3Host: return "Insta360 Link 2C Pro"
        case .linkSimpleClass: return "Insta360 Link (DFU)"
        case .unknown(let pid): return String(format: "Insta360 (0x%04x)", pid)
        }
    }
}

extension CameraModel: Codable {
    private enum CodingKeys: String, CodingKey {
        case puc3Gimbal = "Puc3Gimbal"
        case unknown = "Unknown"
    }

    public init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let raw = try? single.decode(String.self) {
            switch raw {
            case "Link": self = .link
            case "Link2": self = .link2
            case "Link2C": self = .link2C
            case "Puc3Host": self = .puc3Host
            case "LinkSimpleClass": self = .linkSimpleClass
            default: self = .unknown(0)
            }
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let pid = try container.decodeIfPresent(UInt16.self, forKey: .puc3Gimbal) {
            self = .puc3Gimbal(pid)
        } else if let pid = try container.decodeIfPresent(UInt16.self, forKey: .unknown) {
            self = .unknown(pid)
        } else {
            self = .unknown(0)
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .link:
            var c = encoder.singleValueContainer()
            try c.encode("Link")
        case .link2:
            var c = encoder.singleValueContainer()
            try c.encode("Link2")
        case .link2C:
            var c = encoder.singleValueContainer()
            try c.encode("Link2C")
        case .puc3Host:
            var c = encoder.singleValueContainer()
            try c.encode("Puc3Host")
        case .linkSimpleClass:
            var c = encoder.singleValueContainer()
            try c.encode("LinkSimpleClass")
        case .puc3Gimbal(let pid):
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(pid, forKey: .puc3Gimbal)
        case .unknown(let pid):
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(pid, forKey: .unknown)
        }
    }
}

/// Decodes Rust serde tuple `(EnumString, bool)` serialized as `["Name", true]`.
public struct TogglePair: Codable, Equatable, Hashable, Sendable {
    public let key: String
    public let enabled: Bool

    public init(key: String, enabled: Bool) {
        self.key = key
        self.enabled = enabled
    }

    public init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        self.key = try c.decode(String.self)
        self.enabled = try c.decode(Bool.self)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(key)
        try c.encode(enabled)
    }
}

public enum VideoMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case normal = "Normal"
    case autoTracking = "AutoTracking"
    case autoFraming = "AutoFraming"
    case deskView = "DeskView"
    case whiteBoard = "WhiteBoard"
    case smartWhiteBoard = "SmartWhiteBoard"
    case overheadShot = "OverheadShot"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .normal: return "Normal"
        case .autoTracking: return "AI Track"
        case .autoFraming: return "Auto Frame"
        case .deskView: return "DeskView"
        case .whiteBoard: return "Whiteboard"
        case .smartWhiteBoard: return "Smart WB"
        case .overheadShot: return "Overhead"
        }
    }

    public var symbolName: String {
        switch self {
        case .normal: return "video"
        case .autoTracking: return "person.crop.rectangle"
        case .autoFraming: return "person.2.crop.square.stack"
        case .deskView: return "rectangle.on.rectangle.angled"
        case .whiteBoard: return "rectangle.and.pencil.and.ellipsis"
        case .smartWhiteBoard: return "sparkles.rectangle.stack"
        case .overheadShot: return "arrow.down.to.line.compact"
        }
    }
}

public enum CompositionStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case head = "Head"
    case halfBody = "HalfBody"
    case wholeBody = "WholeBody"
    case custom = "Custom"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .head: return "Head"
        case .halfBody: return "Half Body"
        case .wholeBody: return "Whole Body"
        case .custom: return "Custom"
        }
    }

    public static let selectableCases: [CompositionStyle] = [.head, .halfBody, .wholeBody]
}

public enum TrackSpeed: String, Codable, CaseIterable, Identifiable, Sendable {
    case slow = "Slow"
    case normal = "Normal"
    case fast = "Fast"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .slow: return "Slow"
        case .normal: return "Normal"
        case .fast: return "Fast"
        }
    }
}

public enum AudioCaptureMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case voiceFocus = "VoiceFocus"
    case voiceSuppression = "VoiceSuppression"
    case musicBalance = "MusicBalance"
    case original = "Original"
    case soundWall = "SoundWall"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .voiceFocus: return "Voice Focus"
        case .voiceSuppression: return "Noise Suppression"
        case .musicBalance: return "Music Balance"
        case .original: return "Original Sound"
        case .soundWall: return "Sound Wall"
        }
    }
}

public enum FilterMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case none = "None"
    case style1 = "Style1"
    case style2 = "Style2"
    case fresh = "Fresh"
    case amber = "Amber"
    case film1 = "Film1"
    case film2 = "Film2"
    case cool = "Cool"
    case warm = "Warm"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .none: return "Natural"
        case .style1: return "Style 1"
        case .style2: return "Style 2"
        case .fresh: return "Fresh"
        case .amber: return "Amber"
        case .film1: return "Film 1"
        case .film2: return "Film 2"
        case .cool: return "Cool"
        case .warm: return "Warm"
        }
    }
}

public struct DeviceCapabilities: Codable, Equatable, Sendable {
    public let hasPhysicalGimbal: Bool
    public let supportPtzDrag: Bool
    public let supportAutoFraming: Bool
    public let supportHighlighting: Bool
    public let supportMirrorVertically: Bool
    public let supportTrackSpeed: Bool
    public let supportImageTemplate: Bool
    public let supportPrivacyMode: Bool
    public let supportAreaTrack: Bool
    public let supportRollAdjustment: Bool
    public let supportAiDenoise: Bool
    public let supportSoundWall: Bool
    public let supportSpeakTracking: Bool
    public let supportAutoTrack: Bool
    public let supportSmartAdjustment: Bool
    public let supportAudioCaptureMode: Bool
    public let supportHorizontalCorrection: Bool

    enum CodingKeys: String, CodingKey {
        case hasPhysicalGimbal = "has_physical_gimbal"
        case supportPtzDrag = "support_ptz_drag"
        case supportAutoFraming = "support_auto_framing"
        case supportHighlighting = "support_highlighting"
        case supportMirrorVertically = "support_mirror_vertically"
        case supportTrackSpeed = "support_track_speed"
        case supportImageTemplate = "support_image_template"
        case supportPrivacyMode = "support_privacy_mode"
        case supportAreaTrack = "support_area_track"
        case supportRollAdjustment = "support_roll_adjustment"
        case supportAiDenoise = "support_ai_denoise"
        case supportSoundWall = "support_sound_wall"
        case supportSpeakTracking = "support_speak_tracking"
        case supportAutoTrack = "support_auto_track"
        case supportSmartAdjustment = "support_smart_adjustment"
        case supportAudioCaptureMode = "support_audio_capture_mode"
        case supportHorizontalCorrection = "support_horizontal_correction"
    }
}

public struct DeviceInfo: Codable, Equatable, Sendable {
    public let deviceName: String
    public let firmwareVersion: String
    public let serialNumber: String

    enum CodingKeys: String, CodingKey {
        case deviceName = "device_name"
        case firmwareVersion = "firmware_version"
        case serialNumber = "serial_number"
    }
}

public struct PtzVersionInfo: Codable, Equatable, Sendable {
    public let version: String
    public let pan: Int16
    public let tilt: Int16
    public let zoom: UInt16
    public let status: UInt8
}

public struct PresetFlag: Codable, Equatable, Sendable {
    public let slotMask: UInt8
    public let currentSlot: UInt8
    public let maxSlots: UInt8

    enum CodingKeys: String, CodingKey {
        case slotMask = "slot_mask"
        case currentSlot = "current_slot"
        case maxSlots = "max_slots"
    }

    public func isSaved(slot: Int) -> Bool {
        guard slot >= 0 && slot < 8 else { return false }
        return (slotMask & UInt8(1 << slot)) != 0
    }

    public var slotCount: Int {
        max(1, min(6, Int(maxSlots)))
    }
}

public struct CameraStateSnapshot: Codable, Equatable, Sendable {
    public let model: CameraModel
    public let capabilities: DeviceCapabilities
    public let deviceInfo: DeviceInfo
    public let ptzInfo: PtzVersionInfo
    public let deviceStatus: UInt32
    public let panArcsec: Int32
    public let tiltArcsec: Int32
    public let zoom: UInt16
    public let realZoom: UInt16
    public let roll: Int16
    public let focus: UInt16
    public let autoFocus: Bool
    public let brightness: Int16
    public let contrast: UInt16
    public let saturation: UInt16
    public let sharpness: UInt16
    public let wbKelvin: UInt16
    public let wbAuto: Bool
    public let powerLineFrequency: String
    public let shutterSpeed: UInt32
    public let autoExposure: Bool
    public let iso: UInt16
    public let evCompensation: Float
    public let videoMode: VideoMode
    public let compositionStyle: CompositionStyle
    public let trackSpeed: TrackSpeed
    public let gestures: [TogglePair]
    public let extendFunctions: [TogglePair]
    public let audioMode: AudioCaptureMode
    public let audioDenoise: Bool
    public let filterMode: FilterMode
    public let privacyMode: Bool
    public let horizontalCorrection: Bool
    public let presetFlags: PresetFlag

    enum CodingKeys: String, CodingKey {
        case model
        case capabilities
        case deviceInfo = "device_info"
        case ptzInfo = "ptz_info"
        case deviceStatus = "device_status"
        case panArcsec = "pan_arcsec"
        case tiltArcsec = "tilt_arcsec"
        case zoom
        case realZoom = "real_zoom"
        case roll
        case focus
        case autoFocus = "auto_focus"
        case brightness
        case contrast
        case saturation
        case sharpness
        case wbKelvin = "wb_kelvin"
        case wbAuto = "wb_auto"
        case powerLineFrequency = "power_line_frequency"
        case shutterSpeed = "shutter_speed"
        case autoExposure = "auto_exposure"
        case iso
        case evCompensation = "ev_compensation"
        case videoMode = "video_mode"
        case compositionStyle = "composition_style"
        case trackSpeed = "track_speed"
        case gestures
        case extendFunctions = "extend_functions"
        case audioMode = "audio_mode"
        case audioDenoise = "audio_denoise"
        case filterMode = "filter_mode"
        case privacyMode = "privacy_mode"
        case horizontalCorrection = "horizontal_correction"
        case presetFlags = "preset_flags"
    }

    public func extendFunctionEnabled(_ name: String) -> Bool {
        extendFunctions.first(where: { $0.key == name })?.enabled ?? false
    }

    public func gestureEnabled(_ name: String) -> Bool {
        gestures.first(where: { $0.key == name })?.enabled ?? false
    }

    public var aiZoomEnabled: Bool { extendFunctionEnabled("AiZoom") }
    public var hdrEnabled: Bool { extendFunctionEnabled("Hdr") }
    public var horizontalMirror: Bool { extendFunctionEnabled("HorizontalMirror") }
    public var verticalMirror: Bool { extendFunctionEnabled("VerticalMirror") }
    public var allGesturesEnabled: Bool { extendFunctionEnabled("AllGestures") }
    public var smartAdjustmentEnabled: Bool { extendFunctionEnabled("SmartAdjustment") }
    public var ultimatePrivacyEnabled: Bool { extendFunctionEnabled("UltimatePrivacyMode") }

    public var zoomFactor: Double {
        max(1.0, min(4.0, Double(zoom) / 100.0))
    }

    public var isSimulated: Bool {
        deviceInfo.serialNumber.hasPrefix("INSTA360SIM")
    }

    public var availableAudioModes: [AudioCaptureMode] {
        var modes: [AudioCaptureMode] = [.voiceFocus, .voiceSuppression, .musicBalance, .original]
        if capabilities.supportSoundWall {
            modes.append(.soundWall)
        }
        return modes
    }

    public var availableVideoModes: [VideoMode] {
        var modes: [VideoMode] = [.normal]
        if capabilities.supportAutoTrack {
            modes.append(.autoTracking)
        }
        if capabilities.supportAutoFraming {
            modes.append(.autoFraming)
        }
        modes.append(.deskView)
        modes.append(.whiteBoard)
        modes.append(.smartWhiteBoard)
        if model == .link {
            modes.append(.overheadShot)
        }
        return modes
    }
}

public struct ReconnectResponse: Codable, Equatable, Sendable {
    public let reconnected: Bool
    public let isMock: Bool
    public let snapshot: CameraStateSnapshot

    enum CodingKeys: String, CodingKey {
        case reconnected
        case isMock = "is_mock"
        case snapshot
    }
}
