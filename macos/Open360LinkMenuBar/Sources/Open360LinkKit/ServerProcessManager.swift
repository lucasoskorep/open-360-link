import Foundation

/// Launches and supervises the bundled `open-360-link-server` helper process on localhost.
public final class ServerProcessManager: @unchecked Sendable {
    public let baseURL: URL
    private let externalServer: Bool
    private let lock = NSLock()
    private var process: Process?
    private var signalSources: [DispatchSourceSignal] = []

    public init(port: UInt16 = 19360) {
        if let envURL = ProcessInfo.processInfo.environment["OPEN_360_LINK_SERVER_URL"],
           let parsed = URL(string: envURL) {
            self.baseURL = parsed
            self.externalServer = true
        } else {
            let resolvedPort = ProcessInfo.processInfo.environment["OPEN_360_LINK_PORT"]
                .flatMap { UInt16($0) } ?? port
            self.baseURL = URL(string: "http://127.0.0.1:\(resolvedPort)")!
            self.externalServer = false
        }
        installSignalHandlers()
    }

    private func installSignalHandlers() {
        guard !externalServer else { return }
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            source.setEventHandler { [weak self] in
                self?.stop()
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    public static func locateServerBinary() -> URL? {
        let fm = FileManager.default
        if let envPath = ProcessInfo.processInfo.environment["OPEN_360_LINK_SERVER_BIN"],
           fm.isExecutableFile(atPath: envPath) {
            return URL(fileURLWithPath: envPath)
        }

        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            let bundled = execDir.appendingPathComponent("open-360-link-server")
            if fm.isExecutableFile(atPath: bundled.path) {
                return bundled
            }
        }

        let home = fm.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/Development/GitHub/open-360-link/target/release/open-360-link-server",
            "\(home)/Development/GitHub/open-360-link/target/debug/open-360-link-server",
            "\(home)/.local/bin/open-360-link-server",
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    public func startIfNeeded() throws {
        guard !externalServer else { return }
        lock.lock()
        defer { lock.unlock() }
        if let proc = process, proc.isRunning {
            return
        }
        guard let binary = Self.locateServerBinary() else {
            throw NSError(
                domain: "Open360LinkMenuBar",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Could not locate open-360-link-server helper binary."]
            )
        }

        let host = baseURL.host ?? "127.0.0.1"
        let port = baseURL.port ?? 19360

        let proc = Process()
        proc.executableURL = binary
        var args = ["--bind", "\(host):\(port)"]
        if let mock = ProcessInfo.processInfo.environment["OPEN_360_LINK_MOCK"], !mock.isEmpty {
            args.append(contentsOf: ["--mock", mock])
        }
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        self.process = proc
    }

    public func stop() {
        lock.lock()
        let proc = process
        process = nil
        lock.unlock()
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }

    deinit {
        stop()
    }
}
