import Foundation

public enum CameraAPIError: Error, LocalizedError {
    case invalidURL(String)
    case httpStatus(Int, String)
    case encodingFailed

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let url): return "Invalid server URL: \(url)"
        case .httpStatus(let code, let body): return "Server returned HTTP \(code): \(body)"
        case .encodingFailed: return "Failed to encode request payload"
        }
    }
}

public final class CameraAPIClient: Sendable {
    public let baseURL: URL
    private let session: URLSession
    private let decoder: JSONDecoder

    public init(baseURL: URL, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
        self.decoder = JSONDecoder()
    }

    public func fetchState() async throws -> CameraStateSnapshot {
        let url = baseURL.appendingPathComponent("api/state")
        let (data, response) = try await session.data(from: url)
        try validate(response: response, data: data)
        return try decoder.decode(CameraStateSnapshot.self, from: data)
    }

    public func reconnect() async throws -> ReconnectResponse {
        let url = baseURL.appendingPathComponent("api/reconnect")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{}".utf8)
        let (data, response) = try await session.data(for: req)
        try validate(response: response, data: data)
        return try decoder.decode(ReconnectResponse.self, from: data)
    }

    public func postPTZ(_ payload: [String: Any]) async throws -> CameraStateSnapshot {
        try await postSnapshot(path: "api/ptz", payload: payload)
    }

    public func setMode(_ mode: VideoMode, pitch: Int16? = nil) async throws -> CameraStateSnapshot {
        var payload: [String: Any] = ["mode": mode.rawValue]
        if let pitch {
            payload["pitch"] = Int(pitch)
        }
        return try await postSnapshot(path: "api/mode", payload: payload)
    }

    public func preset(action: String, index: Int) async throws -> CameraStateSnapshot {
        try await postSnapshot(path: "api/preset", payload: [
            "action": action,
            "index": index,
        ])
    }

    public func postTracking(_ payload: [String: Any]) async throws -> CameraStateSnapshot {
        try await postSnapshot(path: "api/tracking", payload: payload)
    }

    public func postAudio(_ payload: [String: Any]) async throws -> CameraStateSnapshot {
        try await postSnapshot(path: "api/audio", payload: payload)
    }

    public func postImage(_ payload: [String: Any]) async throws -> CameraStateSnapshot {
        try await postSnapshot(path: "api/image", payload: payload)
    }

    public func postSystem(_ payload: [String: Any]) async throws -> CameraStateSnapshot {
        try await postSnapshot(path: "api/system", payload: payload)
    }

    public func setExtendFunction(_ name: String, enabled: Bool) async throws -> CameraStateSnapshot {
        try await postSystem([
            "extend_function": [name, enabled],
        ])
    }

    private func postSnapshot(path: String, payload: [String: Any]) async throws -> CameraStateSnapshot {
        let url = baseURL.appendingPathComponent(path)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard JSONSerialization.isValidJSONObject(payload),
              let body = try? JSONSerialization.data(withJSONObject: payload) else {
            throw CameraAPIError.encodingFailed
        }
        req.httpBody = body
        let (data, response) = try await session.data(for: req)
        try validate(response: response, data: data)
        return try decoder.decode(CameraStateSnapshot.self, from: data)
    }

    private func validate(response: URLResponse, data: Data) throws {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw CameraAPIError.httpStatus(http.statusCode, text)
        }
    }
}
