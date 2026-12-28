import Foundation
import Network

/// Payload accepted by `POST /fx/burst` (Twitch EventSub / Kick / StreamElements / Stream Deck).
public struct FXBurstRequest: Codable, Sendable {
    public var mode: CreativeFXMode?
    public var palette: CreativeFXPalette?
    public var backdropMode: CreativeFXBackdropMode?
    public var duration: Double?
    public var trailDecay: Float?
    public var outlineWidth: Float?
    public var glowStrength: Float?
    public var bannerText: String?
    public var bannerSubtitle: String?

    public init(
        mode: CreativeFXMode? = .neonFringeTrail,
        palette: CreativeFXPalette? = .cyberpunkSpectrum,
        backdropMode: CreativeFXBackdropMode? = nil,
        duration: Double? = 5.0,
        trailDecay: Float? = 0.90,
        outlineWidth: Float? = 5.5,
        glowStrength: Float? = 0.95,
        bannerText: String? = nil,
        bannerSubtitle: String? = nil
    ) {
        self.mode = mode
        self.palette = palette
        self.backdropMode = backdropMode
        self.duration = duration
        self.trailDecay = trailDecay
        self.outlineWidth = outlineWidth
        self.glowStrength = glowStrength
        self.bannerText = bannerText
        self.bannerSubtitle = bannerSubtitle
    }
}

/// Payload accepted by `POST /overlay/text` to show a timed or persistent behind-subject headline.
public struct OverlayTextRequest: Codable, Sendable {
    public var title: String
    public var subtitle: String?
    public var duration: Double?

    public init(title: String, subtitle: String? = nil, duration: Double? = nil) {
        self.title = title
        self.subtitle = subtitle
        self.duration = duration
    }
}

/// Snapshot returned by `GET /health`.
public struct FXTriggerHealthSnapshot: Codable, Sendable {
    public var ok: Bool
    public var port: UInt16
    public var creativeFXMode: String
    public var creativeFXPalette: String
    public var behindOverlayMode: String
    public var burstActive: Bool
    public var audioReactiveEnabled: Bool
    public var audioPulse: Float

    public init(
        ok: Bool = true,
        port: UInt16,
        creativeFXMode: String,
        creativeFXPalette: String,
        behindOverlayMode: String,
        burstActive: Bool,
        audioReactiveEnabled: Bool,
        audioPulse: Float
    ) {
        self.ok = ok
        self.port = port
        self.creativeFXMode = creativeFXMode
        self.creativeFXPalette = creativeFXPalette
        self.behindOverlayMode = behindOverlayMode
        self.burstActive = burstActive
        self.audioReactiveEnabled = audioReactiveEnabled
        self.audioPulse = audioPulse
    }
}

/// Localhost-only HTTP/JSON trigger server (`127.0.0.1:19420`) for Twitch EventSub, Kick,
/// StreamElements, Streamer.bot, and Elgato Stream Deck webhooks.
public final class FXTriggerServer: @unchecked Sendable {
    public static let defaultPort: UInt16 = 19420

    public var onGetHealth: (() -> FXTriggerHealthSnapshot)?
    public var onTriggerBurst: ((FXBurstRequest) -> Void)?
    public var onSetPreset: ((FXBurstRequest) -> Void)?
    public var onResetFX: (() -> Void)?
    public var onSetOverlayText: ((OverlayTextRequest) -> Void)?

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.open360link.fx.trigger.server", qos: .userInitiated)
    private var listener: NWListener?
    private var _port: UInt16
    private var _isRunning = false

    public init(port: UInt16 = FXTriggerServer.defaultPort) {
        self._port = port
    }

    deinit {
        stop()
    }

    public var port: UInt16 {
        lock.lock()
        defer { lock.unlock() }
        return _port
    }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isRunning
    }

    public func start() throws {
        lock.lock()
        if _isRunning {
            lock.unlock()
            return
        }
        let targetPort = _port
        lock.unlock()

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host("127.0.0.1"),
            port: NWEndpoint.Port(rawValue: targetPort) ?? .any
        )

        let nwListener = try NWListener(using: params)
        let readySem = DispatchSemaphore(value: 0)
        var startError: Error?

        nwListener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.lock.lock()
                if let actualPort = nwListener.port?.rawValue {
                    self._port = actualPort
                }
                self._isRunning = true
                self.lock.unlock()
                readySem.signal()
            case .failed(let err):
                self.lock.lock()
                self._isRunning = false
                self.lock.unlock()
                startError = err
                readySem.signal()
            case .cancelled:
                self.lock.lock()
                self._isRunning = false
                self.lock.unlock()
            default:
                break
            }
        }

        nwListener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }

        lock.lock()
        self.listener = nwListener
        lock.unlock()

        nwListener.start(queue: queue)
        _ = readySem.wait(timeout: .now() + 2.0)
        if let err = startError {
            stop()
            throw err
        }
    }

    public func stop() {
        lock.lock()
        let l = listener
        listener = nil
        _isRunning = false
        lock.unlock()
        l?.cancel()
    }

    // MARK: - Minimal HTTP/1.1 Request Handling

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveLoop(conn: conn, accumulated: Data())
    }

    private func receiveLoop(conn: NWConnection, accumulated: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else {
                conn.cancel()
                return
            }
            if error != nil {
                conn.cancel()
                return
            }
            var next = accumulated
            if let data, !data.isEmpty {
                next.append(data)
            }

            if self.hasCompleteHTTPMessage(next) || isComplete || next.count >= 131_072 {
                guard !next.isEmpty else {
                    conn.cancel()
                    return
                }
                let response = self.routeHTTPRequest(next)
                conn.send(content: response, completion: .contentProcessed { _ in
                    conn.cancel()
                })
            } else {
                self.receiveLoop(conn: conn, accumulated: next)
            }
        }
    }

    private func hasCompleteHTTPMessage(_ data: Data) -> Bool {
        let delimiter = Data("\r\n\r\n".utf8)
        guard let range = data.range(of: delimiter) else { return false }
        let headerData = data[..<range.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else { return true }

        var expectedLength = 0
        for line in headerText.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                let value = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                expectedLength = Int(value) ?? 0
                break
            }
        }
        let receivedBodyBytes = data.count - range.upperBound
        return receivedBodyBytes >= expectedLength
    }

    private func routeHTTPRequest(_ raw: Data) -> Data {
        guard let text = String(data: raw, encoding: .utf8) else {
            return makeJSONResponse(status: "400 Bad Request", body: #"{"ok":false,"error":"invalid utf8"}"#)
        }

        let parts = text.components(separatedBy: "\r\n\r\n")
        let headerLines = (parts.first ?? "").components(separatedBy: "\r\n")
        let requestLine = (headerLines.first ?? "").split(separator: " ")
        guard requestLine.count >= 2 else {
            return makeJSONResponse(status: "400 Bad Request", body: #"{"ok":false,"error":"malformed request"}"#)
        }

        let method = String(requestLine[0]).uppercased()
        let fullPath = String(requestLine[1])
        let path = fullPath.split(separator: "?").first.map(String.init) ?? fullPath
        let bodyString = parts.count > 1 ? parts.dropFirst().joined(separator: "\r\n\r\n") : ""
        let bodyData = Data(bodyString.utf8)

        if method == "OPTIONS" {
            return makeJSONResponse(status: "204 No Content", body: "")
        }

        switch (method, path) {
        case ("GET", "/health"), ("GET", "/"):
            let snap = onGetHealth?() ?? FXTriggerHealthSnapshot(
                port: port,
                creativeFXMode: "off",
                creativeFXPalette: "cyberpunkSpectrum",
                behindOverlayMode: "off",
                burstActive: false,
                audioReactiveEnabled: false,
                audioPulse: 0
            )
            let encoded = (try? JSONEncoder().encode(snap)).flatMap { String(data: $0, encoding: .utf8) } ?? #"{"ok":true}"#
            return makeJSONResponse(status: "200 OK", body: encoded)

        case ("POST", "/fx/burst"):
            let req = (try? JSONDecoder().decode(FXBurstRequest.self, from: bodyData)) ?? FXBurstRequest()
            onTriggerBurst?(req)
            return makeJSONResponse(status: "200 OK", body: #"{"ok":true,"action":"burst"}"#)

        case ("POST", "/fx/preset"):
            let req = (try? JSONDecoder().decode(FXBurstRequest.self, from: bodyData)) ?? FXBurstRequest()
            onSetPreset?(req)
            return makeJSONResponse(status: "200 OK", body: #"{"ok":true,"action":"preset"}"#)

        case ("POST", "/fx/reset"):
            onResetFX?()
            return makeJSONResponse(status: "200 OK", body: #"{"ok":true,"action":"reset"}"#)

        case ("POST", "/overlay/text"):
            guard let req = try? JSONDecoder().decode(OverlayTextRequest.self, from: bodyData) else {
                return makeJSONResponse(status: "400 Bad Request", body: #"{"ok":false,"error":"expected {\"title\":\"...\"}"}"#)
            }
            onSetOverlayText?(req)
            return makeJSONResponse(status: "200 OK", body: #"{"ok":true,"action":"overlay_text"}"#)

        default:
            return makeJSONResponse(status: "404 Not Found", body: #"{"ok":false,"error":"unknown route"}"#)
        }
    }

    private func makeJSONResponse(status: String, body: String) -> Data {
        let bodyBytes = Data(body.utf8)
        let header = """
        HTTP/1.1 \(status)\r
        Content-Type: application/json\r
        Access-Control-Allow-Origin: *\r
        Access-Control-Allow-Methods: GET, POST, OPTIONS\r
        Access-Control-Allow-Headers: Content-Type\r
        Content-Length: \(bodyBytes.count)\r
        Connection: close\r
        \r\n
        """
        var out = Data(header.utf8)
        out.append(bodyBytes)
        return out
    }
}
