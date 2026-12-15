import Combine
import Foundation

/// A running server may belong to another application. Only the exact
/// Process launched here can ever receive a restart or termination signal.
@MainActor
package final class HoloHelper: ObservableObject {
    @Published package private(set) var status = "Checking…"
    @Published package private(set) var canStart = false
    @Published package private(set) var canRestart = false

    private let probe: () async throws -> LocalGroundingClient.Health
    private let makeChild: (() -> Process)?
    private var child: Process?
    private var checking: Task<Void, Never>?
    private var suspended = false
    private var closed = false
    private var restarting = false
    private var startIfMissing = false

    package convenience init() {
        let client = LocalGroundingClient(baseURL: "http://127.0.0.1:4790")
        let env = ProcessInfo.processInfo.environment
        let root = env["SKYDIVE_PROJECT_ROOT"] ?? Bundle.main.object(forInfoDictionaryKey: "SkydiveProjectRoot") as? String
        self.init(probe: { try await client.healthReport() }, makeChild: Self.launcher(root: root, env: env))
    }

    package init(probe: @escaping () async throws -> LocalGroundingClient.Health, makeChild: (() -> Process)?) {
        self.probe = probe
        self.makeChild = makeChild
    }

    private static func launcher(root: String?, env: [String: String]) -> (() -> Process)? {
        guard let root, root.hasPrefix("/") else { return nil }
        let directory = URL(fileURLWithPath: root, isDirectory: true)
        let python = directory.appendingPathComponent(".venv-mlx/bin/python")
        let script = directory.appendingPathComponent("services/holo_server.py")
        guard FileManager.default.isExecutableFile(atPath: python.path),
              FileManager.default.isReadableFile(atPath: script.path) else { return nil }
        let environment = childEnvironment(env)
        return {
            let process = Process()
            process.executableURL = python
            process.arguments = ["-I", "-B", script.path]
            process.currentDirectoryURL = directory
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            return process
        }
    }

    /// The helper runs on cached weights. Do not pass through the app's
    /// credentials, proxies, dynamic loader configuration or Python path.
    package static func childEnvironment(_ env: [String: String]) -> [String: String] {
        let allow = ["HOME", "TMPDIR", "LANG", "LC_ALL", "HF_HOME", "HF_HUB_CACHE",
                     "HUGGINGFACE_HUB_CACHE", "XDG_CACHE_HOME"]
        var result = env.filter { allow.contains($0.key) }
        result["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        result["HOLO_HOST"] = "127.0.0.1"
        result["HOLO_PORT"] = "4790"
        result["HF_HUB_OFFLINE"] = "1"
        result["TRANSFORMERS_OFFLINE"] = "1"
        result["HF_HUB_DISABLE_TELEMETRY"] = "1"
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
            // Bound the startup poll. The Settings window performs its own
            // periodic refresh while visible, including after a slow load.
            for attempt in 0...60 {
                guard !Task.isCancelled else { return }
                let result: Result<LocalGroundingClient.Health, Error>
                do { result = .success(try await probe()) }
                catch { result = .failure(error) }
                guard !Task.isCancelled, let self else { return }
                if !self.receive(result, warming: attempt < 60) {
                    self.checking = nil
                    return
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func receive(_ result: Result<LocalGroundingClient.Health, Error>, warming: Bool) -> Bool {
        let launch = startIfMissing
        startIfMissing = false
        switch result {
        case let .success(report) where report.ok && report.ready:
            if let memory = report.activeMemoryGB, memory.isFinite, memory >= 0 {
                publish(String(format: "Online (%.2f GB)", locale: Locale(identifier: "en_US_POSIX"), memory))
            } else {
                publish("Online")
            }
        case let .success(report) where report.ok && warming:
            publish("Starting…")
            return true
        case let .failure(error as URLError) where error.code == .cannotConnectToHost:
            // The server binds its port only after loading the model. A
            // timeout or malformed response is never evidence of a free port.
            if launch && child == nil { start() }
            if child?.isRunning == true && warming {
                publish("Starting…")
                return true
            }
            publish("Offline", available: true)
        default:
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
            launchIfNeeded() // Check for an externally started server first.
        } else if canRestart, let child, child.isRunning {
            cancelChecks()
            restarting = true
            publish("Starting…")
            child.terminate()
        }
    }

    private func start() {
        guard let process = makeChild?() else { return }
        process.terminationHandler = { [weak self] ended in
            Task { @MainActor in
                guard let self, self.child === ended else { return }
                self.child = nil
                let restart = self.restarting
                self.cancelChecks()
                guard !self.closed, !self.suspended else { return }
                self.publish("Checking…")
                if restart { self.launchIfNeeded() }
                else { self.refresh() }
            }
        }
        do {
            try process.run()
            child = process
        } catch {
            process.terminationHandler = nil
        }
    }

    private func cancelChecks() {
        checking?.cancel()
        checking = nil
        startIfMissing = false
        restarting = false
    }

    package func shutdown() {
        closed = true
        cancelChecks()
        if let child {
            child.terminationHandler = nil
            if child.isRunning { child.terminate() }
            self.child = nil
        }
        publish("Offline")
    }
}
