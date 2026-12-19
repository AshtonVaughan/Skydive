import Combine
import Darwin
import Foundation

/// Decoded `/health` payload returned by `services/local_brain_server.py`.
package struct LocalBrainHealth: Decodable, Sendable, Equatable {
    package let ok: Bool
    package let ready: Bool
    package let loading: Bool
    package let model: String?
    package let backend: String?
    package let loadMs: Double?
    package let activeMemoryGB: Double?
    package let peakMemoryGB: Double?
    package let error: String?

    private enum CodingKeys: String, CodingKey {
        case ok, ready, loading, model, backend, error
        case loadMs = "load_ms"
        case activeMemoryGB = "active_memory_gb"
        case peakMemoryGB = "peak_memory_gb"
    }

    package init(
        ok: Bool,
        ready: Bool,
        loading: Bool = false,
        model: String? = nil,
        backend: String? = nil,
        loadMs: Double? = nil,
        activeMemoryGB: Double? = nil,
        peakMemoryGB: Double? = nil,
        error: String? = nil
    ) {
        self.ok = ok
        self.ready = ready
        self.loading = loading
        self.model = model
        self.backend = backend
        self.loadMs = loadMs
        self.activeMemoryGB = activeMemoryGB
        self.peakMemoryGB = peakMemoryGB
        self.error = error
    }
}

/// High-level readiness state for the local MLX-VLM brain server.
package enum LocalBrainStatus: Sendable, Equatable {
    case offline
    case loading(model: String?)
    case ready(model: String, activeMemoryGB: Double?)
    case failed(String)

    package var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    package var isReachable: Bool {
        switch self {
        case .loading, .ready: return true
        case .offline, .failed: return false
        }
    }

    package var model: String? {
        switch self {
        case let .ready(model, _): return model
        case let .loading(model): return model
        case .offline, .failed: return nil
        }
    }

    package var displayText: String {
        switch self {
        case .offline:
            return "Offline"
        case .loading:
            return "Starting…"
        case let .ready(_, memory):
            if let memory, memory.isFinite, memory >= 0 {
                return String(format: "Online (%.2f GB)", locale: Locale(identifier: "en_US_POSIX"), memory)
            }
            return "Online"
        case let .failed(message):
            return "Error: \(message)"
        }
    }
}

/// Resolved filesystem paths required to spawn `services/local_brain_server.py`.
package struct LocalBrainLaunchPaths: Sendable, Equatable {
    package let python: URL
    package let script: URL
    package let workingDirectory: URL

    package init(python: URL, script: URL, workingDirectory: URL) {
        self.python = python
        self.script = script
        self.workingDirectory = workingDirectory
    }
}

private struct LocalBrainProbeError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private final class LocalBrainRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

/// Tracks the child process and parent-owned stdin pipe so `LocalBrainHelper.deinit`
/// can safely close the pipe and terminate the helper even off the MainActor.
private final class LocalBrainProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var child: Process?
    private var parentPipeWrite: FileHandle?

    func set(child: Process?, pipeWrite: FileHandle?) {
        let oldPipe: FileHandle?
        lock.lock()
        oldPipe = parentPipeWrite
        self.child = child
        self.parentPipeWrite = pipeWrite
        lock.unlock()
        if let oldPipe, oldPipe !== pipeWrite {
            try? oldPipe.close()
        }
    }

    func clearIfSame(_ ended: Process) {
        let oldPipe: FileHandle?
        lock.lock()
        if child === ended {
            child = nil
            oldPipe = parentPipeWrite
            parentPipeWrite = nil
        } else {
            oldPipe = nil
        }
        lock.unlock()
        try? oldPipe?.close()
    }

    func closePipe() {
        let pipe: FileHandle?
        lock.lock()
        pipe = parentPipeWrite
        parentPipeWrite = nil
        lock.unlock()
        try? pipe?.close()
    }

    func terminateNow(waitMs: Int = 400) {
        let target: Process?
        let pipe: FileHandle?
        lock.lock()
        target = child
        child = nil
        pipe = parentPipeWrite
        parentPipeWrite = nil
        lock.unlock()
        try? pipe?.close()
        guard let target else { return }
        target.terminationHandler = nil
        if target.isRunning {
            target.terminate()
            let deadline = Date().addingTimeInterval(Double(waitMs) / 1000.0)
            while target.isRunning && Date() < deadline {
                usleep(10_000)
            }
            if target.isRunning {
                Darwin.kill(target.processIdentifier, SIGKILL)
            }
        }
    }
}

/// Manages the loopback-only local MLX-VLM brain server (`services/local_brain_server.py`).
/// A running server may belong to another application. Only the exact `Process`
/// launched by this instance can ever receive a restart or termination signal.
@MainActor
package final class LocalBrainHelper: ObservableObject {
    package nonisolated static let defaultPort = 4791
    package nonisolated static let defaultEndpoint = URL(string: "http://127.0.0.1:4791")!

    private nonisolated static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2
        config.timeoutIntervalForResource = 5
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.connectionProxyDictionary = [:]
        return URLSession(
            configuration: config,
            delegate: LocalBrainRedirectDelegate(),
            delegateQueue: nil
        )
    }()

    @Published package private(set) var status = "Checking…"
    @Published package private(set) var healthStatus: LocalBrainStatus = .offline
    @Published package private(set) var canStart = false
    @Published package private(set) var canRestart = false

    private let probe: () async throws -> LocalBrainHealth
    private let makeChild: (() -> Process)?
    private let lifecycle = LocalBrainProcessBox()
    private var child: Process?
    private var parentPipeWrite: FileHandle?
    private var checking: Task<Void, Never>?
    private var killEscalation: Task<Void, Never>?
    private var lastLaunchError: String?
    private var suspended = false
    private var closed = false
    private var restarting = false
    private var startIfMissing = false

    package convenience init(endpoint: URL = LocalBrainHelper.defaultEndpoint) {
        let env = ProcessInfo.processInfo.environment
        let effectiveEndpoint = Self.configuredEndpoint(defaultEndpoint: endpoint, env: env)
        let port = effectiveEndpoint.port ?? Self.defaultPort
        self.init(
            probe: { try await Self.fetchHealthReport(endpoint: effectiveEndpoint, timeoutMs: 750) },
            makeChild: Self.launcher(env: env, port: port)
        )
    }

    package init(
        probe: @escaping () async throws -> LocalBrainHealth,
        makeChild: (() -> Process)?
    ) {
        self.probe = probe
        self.makeChild = makeChild
    }

    deinit {
        lifecycle.terminateNow()
    }

    /// Probes the local brain server's `/health` endpoint over strict loopback.
    package nonisolated static func probeHealth(
        endpoint: URL = defaultEndpoint,
        timeoutMs: Int = 600
    ) async -> LocalBrainStatus {
        do {
            let report = try await fetchHealthReport(endpoint: endpoint, timeoutMs: timeoutMs)
            if report.ok && report.ready {
                return .ready(model: report.model ?? "Local", activeMemoryGB: report.activeMemoryGB)
            }
            if report.ok {
                return .loading(model: report.model)
            }
            return .failed(report.error ?? "Local brain reported unhealthy state.")
        } catch let error as URLError where error.code == .cannotConnectToHost
            || error.code == .timedOut
            || error.code == .networkConnectionLost
        {
            return .offline
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    package nonisolated static func fetchHealthReport(
        endpoint: URL = defaultEndpoint,
        timeoutMs: Int = 600
    ) async throws -> LocalBrainHealth {
        let request = try loopbackHealthRequest(for: endpoint, timeoutMs: timeoutMs)
        try Task.checkCancellation()
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw LocalBrainProbeError("Local brain returned HTTP \(code).")
        }
        try Task.checkCancellation()
        return try JSONDecoder().decode(LocalBrainHealth.self, from: data)
    }

    private nonisolated static func configuredEndpoint(defaultEndpoint: URL, env: [String: String]) -> URL {
        if let rawPort = env["SLIPSTREAM_LOCAL_BRAIN_PORT"],
           let parsedPort = Int(rawPort),
           (1...65535).contains(parsedPort),
           var comps = URLComponents(url: defaultEndpoint, resolvingAgainstBaseURL: false)
        {
            comps.host = "127.0.0.1"
            comps.port = parsedPort
            if let url = comps.url {
                return url
            }
        }
        return defaultEndpoint
    }

    private nonisolated static func loopbackHealthRequest(for endpoint: URL, timeoutMs: Int) throws -> URLRequest {
        guard var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              (1...65535).contains(parts.port ?? defaultPort)
        else {
            throw LocalBrainProbeError("Invalid local brain endpoint.")
        }
        // Canonicalize localhost to a literal, avoiding any DNS lookup or external traffic.
        switch host {
        case "127.0.0.1", "localhost":
            parts.host = "127.0.0.1"
        case "[::1]", "::1":
            parts.host = "[::1]"
        default:
            throw LocalBrainProbeError("Local brain requires a loopback endpoint.")
        }
        guard let base = parts.url else {
            throw LocalBrainProbeError("Invalid local brain endpoint.")
        }
        var request = URLRequest(url: base.appendingPathComponent("health"))
        request.httpMethod = "GET"
        request.timeoutInterval = max(0.1, Double(timeoutMs) / 1000.0)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("keep-alive", forHTTPHeaderField: "Connection")
        return request
    }

    /// Resolves `services/local_brain_server.py` and `.venv-mlx/bin/python` in priority order:
    /// 1. `SLIPSTREAM_LOCAL_BRAIN_SCRIPT` / `SLIPSTREAM_PYTHON` env overrides
    /// 2. Current working directory / executable ancestor directories (for dev builds)
    /// 3. `~/Library/Application Support/Slipstream/` (for standalone installed app bundles)
    package nonisolated static func resolveLaunchPaths(
        env: [String: String] = ProcessInfo.processInfo.environment,
        currentDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true),
        executableURL: URL? = Bundle.main.executableURL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        projectRootOverride: String? = Bundle.main.object(forInfoDictionaryKey: "SlipstreamProjectRoot") as? String
    ) -> LocalBrainLaunchPaths? {
        let fm = FileManager.default
        let candidateRoots = buildCandidateRoots(
            env: env,
            currentDirectory: currentDirectory,
            executableURL: executableURL,
            homeDirectory: homeDirectory,
            projectRootOverride: projectRootOverride
        )

        // 1. Resolve script path.
        var resolvedScript: URL?
        if let override = env["SLIPSTREAM_LOCAL_BRAIN_SCRIPT"],
           override.hasPrefix("/"),
           fm.isReadableFile(atPath: override)
        {
            resolvedScript = URL(fileURLWithPath: override)
        } else {
            for root in candidateRoots {
                let nested = root.appendingPathComponent("services/local_brain_server.py")
                if fm.isReadableFile(atPath: nested.path) {
                    resolvedScript = nested
                    break
                }
                let direct = root.appendingPathComponent("local_brain_server.py")
                if fm.isReadableFile(atPath: direct.path) {
                    resolvedScript = direct
                    break
                }
            }
        }

        guard let script = resolvedScript else { return nil }

        // Derive the repo/app root associated with the located script.
        let scriptParent = script.deletingLastPathComponent()
        let scriptRoot: URL = scriptParent.lastPathComponent == "services"
            ? scriptParent.deletingLastPathComponent()
            : scriptParent

        // 2. Resolve Python executable path.
        var resolvedPython: URL?
        if let override = env["SLIPSTREAM_PYTHON"],
           override.hasPrefix("/"),
           fm.isExecutableFile(atPath: override)
        {
            resolvedPython = URL(fileURLWithPath: override)
        } else {
            let pythonRoots = [scriptRoot] + candidateRoots.filter { $0.standardizedFileURL != scriptRoot.standardizedFileURL }
            for root in pythonRoots {
                let candidate = root.appendingPathComponent(".venv-mlx/bin/python")
                if fm.isExecutableFile(atPath: candidate.path) {
                    resolvedPython = candidate
                    break
                }
            }
        }

        guard let python = resolvedPython else { return nil }
        return LocalBrainLaunchPaths(
            python: python,
            script: script,
            workingDirectory: scriptRoot
        )
    }

    private nonisolated static func buildCandidateRoots(
        env: [String: String],
        currentDirectory: URL,
        executableURL: URL?,
        homeDirectory: URL,
        projectRootOverride: String?
    ) -> [URL] {
        var roots: [URL] = []
        var seen = Set<String>()

        func appendUnique(_ url: URL) {
            let standardized = url.standardizedFileURL
            let key = standardized.path
            if seen.insert(key).inserted {
                roots.append(standardized)
            }
        }

        func appendAncestors(startingAt start: URL, maxDepth: Int) {
            var current = start.standardizedFileURL
            for _ in 0...maxDepth {
                appendUnique(current)
                let parent = current.deletingLastPathComponent()
                if parent.path == current.path || parent.path == "/" {
                    break
                }
                current = parent
            }
        }

        // Priority 2a: Current working directory and ancestors.
        appendAncestors(startingAt: currentDirectory, maxDepth: 6)

        // Priority 2b: Executable directory and ancestors (covers .build/... and .app bundles).
        if let execDir = executableURL?.deletingLastPathComponent() {
            appendAncestors(startingAt: execDir, maxDepth: 8)
        }

        // Priority 2c: Project root env / Info.plist hint (parity with HoloHelper).
        if let root = env["SLIPSTREAM_PROJECT_ROOT"] ?? projectRootOverride, root.hasPrefix("/") {
            appendUnique(URL(fileURLWithPath: root, isDirectory: true))
        }

        // Priority 3: Standalone installed app bundle Application Support directory.
        let appSupport = homeDirectory
            .appendingPathComponent("Library/Application Support/Slipstream", isDirectory: true)
        appendUnique(appSupport)

        return roots
    }

    private nonisolated static func launcher(env: [String: String], port: Int) -> (() -> Process)? {
        guard let paths = resolveLaunchPaths(env: env) else { return nil }
        let environment = childEnvironment(env, port: port)
        let parentPID = String(ProcessInfo.processInfo.processIdentifier)
        return {
            let process = Process()
            process.executableURL = paths.python
            process.arguments = [
                "-I", "-B", paths.script.path,
                "--port", String(port),
                "--preload",
                "--parent-pid", parentPID,
            ]
            process.currentDirectoryURL = paths.workingDirectory
            process.environment = environment
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            return process
        }
    }

    /// Sanitized environment for the local brain subprocess. Never forwards API keys,
    /// proxies, dynamic loader overrides, or user `PYTHONPATH`.
    package nonisolated static func childEnvironment(
        _ env: [String: String],
        port: Int = defaultPort
    ) -> [String: String] {
        let allow = [
            "HOME", "TMPDIR", "LANG", "LC_ALL",
            "HF_HOME", "HF_HUB_CACHE", "HUGGINGFACE_HUB_CACHE", "XDG_CACHE_HOME",
            "SLIPSTREAM_LOCAL_MODEL",
        ]
        var result = env.filter { allow.contains($0.key) }
        result["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        result["SLIPSTREAM_LOCAL_BRAIN_PORT"] = String(port)
        result["HF_HUB_DISABLE_TELEMETRY"] = "1"
        if env["SLIPSTREAM_LOCAL_BRAIN_OFFLINE"] != "0" {
            result["HF_HUB_OFFLINE"] = "1"
            result["TRANSFORMERS_OFFLINE"] = "1"
        }
        return result
    }

    package func setSuspended(_ value: Bool) {
        guard !closed, value != suspended else { return }
        suspended = value
        if suspended {
            cancelChecks()
            publish("Paused (Observe)")
        } else {
            publish("Checking…")
            launchIfNeeded()
        }
    }

    package func launchIfNeeded() {
        guard !closed, !suspended, !restarting else { return }
        startIfMissing = true
        refresh()
    }

    package func refresh() {
        guard !closed, !suspended, !restarting, checking == nil else { return }
        checking = Task { [weak self, probe] in
            // Bound startup polling to 90 s (180 × 500 ms) for cold 9B MLX weight loads.
            for attempt in 0...180 {
                guard !Task.isCancelled else { return }
                let result: Result<LocalBrainHealth, Error>
                do { result = .success(try await probe()) }
                catch { result = .failure(error) }
                guard !Task.isCancelled, let self else { return }
                if !self.receive(result, warming: attempt < 180) {
                    self.checking = nil
                    return
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func receive(_ result: Result<LocalBrainHealth, Error>, warming: Bool) -> Bool {
        let launch = startIfMissing
        startIfMissing = false
        switch result {
        case let .success(report) where report.ok && report.ready:
            let next = LocalBrainStatus.ready(
                model: report.model ?? "Local",
                activeMemoryGB: report.activeMemoryGB
            )
            healthStatus = next
            publish(next.displayText)
        case let .success(report) where report.ok && warming:
            healthStatus = .loading(model: report.model)
            publish("Starting…")
            return true
        case let .success(report) where !report.ok:
            let message = report.error ?? "Model failed to load"
            healthStatus = .failed(message)
            publish("Error: \(message)", available: true)
        case let .failure(error as URLError) where error.code == .cannotConnectToHost:
            // Only an explicit connection refusal proves the loopback port is unoccupied.
            if launch && child == nil {
                lastLaunchError = nil
                start()
            }
            if let launchError = lastLaunchError {
                lastLaunchError = nil
                healthStatus = .failed(launchError)
                publish("Launch failed: \(launchError)", available: true)
                return false
            }
            if child?.isRunning == true && warming {
                healthStatus = .loading(model: nil)
                publish("Starting…")
                return true
            }
            healthStatus = .offline
            publish("Offline", available: true)
        default:
            healthStatus = .offline
            publish("Offline")
        }
        return false
    }

    private func publish(_ message: String, available: Bool = false) {
        status = message
        canStart = available && child == nil && makeChild != nil && !closed && !suspended
        canRestart = !closed && !suspended && !restarting && child?.isRunning == true
    }

    package func startOrRestart() {
        if canStart {
            launchIfNeeded() // Always check for an externally started server first.
        } else if canRestart, let child, child.isRunning {
            cancelChecks()
            restarting = true
            healthStatus = .loading(model: nil)
            publish("Starting…")
            closeParentPipe()
            child.terminate()
            let pid = child.processIdentifier
            killEscalation?.cancel()
            killEscalation = Task { [weak self] in
                for _ in 0..<20 {
                    if Task.isCancelled { return }
                    guard let self,
                          let running = self.child,
                          running.processIdentifier == pid,
                          running.isRunning
                    else {
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(20))
                }
                if let self,
                   let running = self.child,
                   running.processIdentifier == pid,
                   running.isRunning
                {
                    Darwin.kill(pid, SIGKILL)
                }
            }
        }
    }

    private func closeParentPipe() {
        if let pipe = parentPipeWrite {
            parentPipeWrite = nil
            try? pipe.close()
        }
        lifecycle.closePipe()
    }

    private func start() {
        guard let process = makeChild?() else { return }
        let pipe = Pipe()
        process.standardInput = pipe.fileHandleForReading
        process.terminationHandler = { [weak self] ended in
            Task { @MainActor in
                guard let self, self.child === ended else { return }
                self.child = nil
                self.closeParentPipe()
                self.lifecycle.clearIfSame(ended)
                let restart = self.restarting
                self.cancelChecks()
                guard !self.closed, !self.suspended else { return }
                self.healthStatus = .offline
                self.publish("Checking…")
                if restart { self.launchIfNeeded() }
                else { self.refresh() }
            }
        }
        do {
            try process.run()
            // Close the read end in the parent so only the child holds it;
            // closing parentPipeWrite (or crashing) delivers immediate EOF.
            try? pipe.fileHandleForReading.close()
            child = process
            parentPipeWrite = pipe.fileHandleForWriting
            lifecycle.set(child: process, pipeWrite: pipe.fileHandleForWriting)
            lastLaunchError = nil
        } catch {
            process.terminationHandler = nil
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
            lastLaunchError = error.localizedDescription
            healthStatus = .failed(error.localizedDescription)
            publish("Launch failed: \(error.localizedDescription)", available: true)
        }
    }

    private func cancelChecks() {
        checking?.cancel()
        checking = nil
        killEscalation?.cancel()
        killEscalation = nil
        startIfMissing = false
        restarting = false
    }

    package func shutdown() {
        closed = true
        cancelChecks()
        parentPipeWrite = nil
        child = nil
        lifecycle.terminateNow(waitMs: 400)
        healthStatus = .offline
        publish("Offline")
    }
}
