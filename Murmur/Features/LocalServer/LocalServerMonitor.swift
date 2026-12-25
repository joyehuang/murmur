import Combine
import Foundation
import os

/// What `GET /health` says about the local Murmur server.
struct LocalServerHealth: Equatable, Sendable {
    var speechModel: String?
    var polishModel: String?
    var isPolishConfigured = false
    var isHandoffConfigured = false

    init(_ json: [String: Any]) {
        speechModel = (json["asr"] as? [String: Any])?["model_repo"] as? String
        polishModel = json["polish_model"] as? String
        isPolishConfigured = json["polish_key_configured"] as? Bool ?? false
        isHandoffConfigured = (json["handoff_configured"] as? Bool)
            ?? (json["jojo_handoff_configured"] as? Bool)
            ?? false
    }
}

/// Watches the optional local server and can start it again through its LaunchAgent.
@MainActor
final class LocalServerMonitor: ObservableObject {
    static let shared = LocalServerMonitor()

    enum Problem: Equatable, Sendable {
        /// Nothing listens on the port, and no LaunchAgent would start it.
        case notInstalled
        /// A LaunchAgent exists, but launchd has not loaded it.
        case notLoaded
        /// launchd keeps restarting it. The value is its last exit code.
        case crashed(Int?)
        /// The process runs but does not answer in time.
        case notResponding
        /// The process drops connections, usually because it ran out of open files.
        case droppedConnection
        case httpError(Int)

        var reason: String {
            switch self {
            case .notInstalled:
                return String(localized: "No server is running at \(LocalServerMonitor.address), and there is no service to start.")
            case .notLoaded:
                return String(localized: "The server is installed but not running.")
            case .crashed(let code):
                guard let code else { return String(localized: "The server has stopped. macOS is starting it again.") }
                return String(localized: "The server stopped with exit code \(code). macOS is starting it again.")
            case .notResponding:
                return String(localized: "The server is running but not answering. It may be loading the model or stuck.")
            case .droppedConnection:
                return String(localized: "The server closes connections at once. It may have too many open files.")
            case .httpError(let status):
                return String(localized: "The server answered with an error (HTTP \(status)).")
            }
        }
    }

    enum State: Equatable, Sendable {
        case unknown
        case online(LocalServerHealth)
        case unreachable(Problem)
    }

    @Published private(set) var state: State = .unknown
    @Published private(set) var isReconnecting = false
    /// Why the last start failed.
    @Published private(set) var reconnectError: String?
    /// Cached LaunchAgent discovered off the main thread so SwiftUI renders never scan disk.
    @Published private(set) var installedAgent: LocalServerAgent?

    private let logger = Logger(subsystem: "app.murmur", category: "LocalServer")
    private var checkTask: Task<(state: State, agent: LocalServerAgent?), Never>?
    private var timer: Timer?

    nonisolated private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 4
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    private init() {
        Task {
            let port = Self.port
            installedAgent = await Self.findAgent(port: port)
        }
    }

    nonisolated static var address: String {
        let url = MurmurAPIClient().baseURL
        return "\(url.host ?? "127.0.0.1"):\(url.port ?? 80)"
    }

    /// Whether this Mac is set up to use the server. Without it, a missing server is not a problem worth showing.
    var isInUse: Bool {
        if case .online = state { return true }
        return !ServerPolish.loopbackModelNames().isEmpty || installedAgent != nil
    }

    var problem: Problem? {
        guard case .unreachable(let problem) = state else { return nil }
        return problem
    }

    var canStart: Bool {
        installedAgent != nil
    }

    nonisolated private static var port: Int { MurmurAPIClient().baseURL.port ?? 80 }

    func start() {
        guard timer == nil else { return }
        Task { await check() }
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            Task { @MainActor in
                let monitor = LocalServerMonitor.shared
                if monitor.isInUse { await monitor.check() }
            }
        }
    }

    @discardableResult
    func check() async -> State {
        if let checkTask { return await checkTask.value.state }
        let task = Task { await Self.probe() }
        checkTask = task
        let outcome = await task.value
        checkTask = nil
        installedAgent = outcome.agent

        let wasOnline: Bool
        if case .online = state { wasOnline = true } else { wasOnline = false }
        let result = outcome.state
        if result != state {
            if case .unreachable(let problem) = result {
                logger.error("Local server unreachable: \(String(describing: problem), privacy: .public)")
            }
            state = result
        }
        if case .online = result {
            reconnectError = nil
            if !wasOnline {
                Task { await LearnedDictionaryStore.shared.load() }
            }
        }
        return result
    }

    /// Another request got through while the last check had failed.
    func reportSuccess() {
        if case .online = state { return }
        Task { await check() }
    }

    func reportFailure(_ error: Error) {
        guard !isReconnecting else { return }
        Task { await check() }
    }

    /// Starts the service again and waits until it answers.
    func reconnect() async {
        guard !isReconnecting else { return }
        isReconnecting = true
        reconnectError = nil
        defer { isReconnecting = false }

        if case .online = await check() {
            await MurmurStore.shared.refresh()
            await LearnedDictionaryStore.shared.load()
            return
        }
        let agent = await Self.findAgent(port: Self.port)
        installedAgent = agent
        guard let agent else {
            reconnectError = Problem.notInstalled.reason
            return
        }
        logger.notice("Starting \(agent.label, privacy: .public)")
        if let failure = await agent.restart() {
            reconnectError = String(localized: "macOS could not start the server: \(failure)")
            return
        }
        for _ in 0..<30 {
            try? await Task.sleep(for: .seconds(1))
            if case .online = await check() {
                await MurmurStore.shared.refresh()
                await LearnedDictionaryStore.shared.load()
                return
            }
        }
        reconnectError = String(localized: "The server did not come up within 30 seconds. Its log is at \(agent.logPath ?? "—").")
    }

    // MARK: - Probe

    nonisolated private static func findAgent(port: Int) async -> LocalServerAgent? {
        await Task.detached(priority: .utility) {
            LocalServerAgent.find(port: port)
        }.value
    }

    nonisolated private static func probe() async -> (state: State, agent: LocalServerAgent?) {
        let currentPort = port
        let url = MurmurAPIClient().baseURL.appendingPathComponent("health")
        let agent = await findAgent(port: currentPort)
        do {
            let (data, response) = try await session.data(from: url)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200, let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return (.unreachable(.httpError(status)), agent)
            }
            return (.online(LocalServerHealth(json)), agent)
        } catch {
            switch (error as? URLError)?.code {
            case .timedOut: return (.unreachable(.notResponding), agent)
            case .networkConnectionLost: return (.unreachable(.droppedConnection), agent)
            default: break
            }
            guard let agent else { return (.unreachable(.notInstalled), nil) }
            switch await agent.status() {
            case .notLoaded: return (.unreachable(.notLoaded), agent)
            case .running: return (.unreachable(.notResponding), agent)
            case .stopped(let code): return (.unreachable(.crashed(code)), agent)
            }
        }
    }
}

/// The user's LaunchAgent that serves the port, whatever its label is.
struct LocalServerAgent: Sendable {
    enum Status {
        case notLoaded
        case running
        case stopped(Int?)
    }

    let label: String
    let plistURL: URL
    let logPath: String?

    private static var domain: String { "gui/\(getuid())" }

    static func find(port: Int) -> LocalServerAgent? {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents")
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.lazy.filter { $0.pathExtension == "plist" }.compactMap { agent(at: $0, port: port) }.first
    }

    /// Nil unless the plist runs a server on `port`, given as an argument or as the `PORT` variable.
    static func agent(at url: URL, port: Int) -> LocalServerAgent? {
        guard let data = try? Data(contentsOf: url),
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let label = plist["Label"] as? String
        else { return nil }
        let arguments = plist["ProgramArguments"] as? [String] ?? []
        let environment = plist["EnvironmentVariables"] as? [String: String] ?? [:]
        let isServer = arguments.contains("server:app") && arguments.contains(String(port))
        let isRunScript = environment["MURMUR_SERVER"] == "1" && environment["PORT"] == String(port)
        guard isServer || isRunScript else { return nil }
        return LocalServerAgent(label: label, plistURL: url, logPath: plist["StandardErrorPath"] as? String)
    }

    func status() async -> Status {
        let result = await Self.launchctl("print", "\(Self.domain)/\(label)")
        guard result.code == 0 else { return .notLoaded }
        return Self.status(fromPrint: result.output)
    }

    static func status(fromPrint output: String) -> Status {
        func value(_ key: String) -> String? {
            output.split(separator: "\n").lazy
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { $0.hasPrefix("\(key) = ") }
                .map { String($0.dropFirst(key.count + 3)) }
        }
        if value("state") == "running" { return .running }
        return .stopped(value("last exit code").flatMap { Int($0.prefix { $0.isNumber || $0 == "-" }) })
    }

    /// Returns launchd's message if it refused.
    func restart() async -> String? {
        if case .notLoaded = await status() {
            // A service switched off with `launchctl disable` cannot be loaded before it is enabled.
            _ = await Self.launchctl("enable", "\(Self.domain)/\(label)")
            let loaded = await Self.launchctl("bootstrap", Self.domain, plistURL.path)
            guard loaded.code == 0 else { return loaded.output }
            return nil
        }
        let started = await Self.launchctl("kickstart", "-k", "\(Self.domain)/\(label)")
        return started.code == 0 ? nil : started.output
    }

    private static func launchctl(_ arguments: String...) async -> (code: Int32, output: String) {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do { try process.run() } catch { return (-1, error.localizedDescription) }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return (process.terminationStatus, text)
        }.value
    }
}
