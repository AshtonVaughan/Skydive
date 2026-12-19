import Combine
import Darwin
import Foundation

/// Tracks the child process and parent-owned stdin pipe so `HoloHelper.deinit`
/// can safely close the pipe and terminate the helper even off the MainActor.
private final class HelperProcessBox: @unchecked Sendable {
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

/// A running server may belong to another application. Only the exact
/// Process launched here can ever receive a restart or termination signal.
@MainActor
package final class HoloHelper: ObservableObject {
    @Published package private(set) var status = "Checking…"
    @Published package private(set) var canStart = false
    @Published package private(set) var canRestart = false

    private let probe: () async throws -> LocalGroundingClient.Health
    private let makeChild: (() -> Process)?
    private let lifecycle = HelperProcessBox()
    private var child: Process?
    private var parentPipeWrite: FileHandle?
    private var checking: Task<Void, Never>?
    private var killEscalation: Task<Void, Never>?
    private var lastLaunchError: String?
    private var suspended = false
    private var closed = false
    private var restarting = false
    private var startIfMissing = false

    package convenience init() {
        let client = LocalGroundingClient(baseURL: "http://127.0.0.1:4790")
        let env = ProcessInfo.processInfo.environment
        let root = env["SLIPSTREAM_PROJECT_ROOT"] ?? Bundle.main.object(forInfoDictionaryKey: "SlipstreamProjectRoot") as? String
        self.init(probe: { try await client.healthReport() }, makeChild: Self.launcher(root: root, env: env))
    }

    package init(probe: @escaping () async throws -> LocalGroundingClient.Health, makeChild: (() -> Process)?) {
        self.probe = probe
        self.makeChild = makeChild
    }

    deinit {
        lifecycle.terminateNow()
    }

    private static func launcher(root: String?, env: [String: String]) -> (() -> Process)? {
        guard let root, root.hasPrefix("/") else { return nil }
        let directory = URL(fileURLWithPath: root, isDirectory: true)
        let python = directory.appendingPathComponent(".venv-mlx/bin/python")
        let script = directory.appendingPathComponent("services/holo_server.py")
        guard FileManager.default.isExecutableFile(atPath: python.path),
              FileManager.default.isReadableFile(atPath: script.path) else { return nil }
        let environment = childEnvironment(env)
        let parentPID = String(ProcessInfo.processInfo.processIdentifier)
        return {
            let process = Process()
            process.executableURL = python
            process.arguments = ["-I", "-B", script.path, "--parent-pid", parentPID]
            process.currentDirectoryURL = directory
            process.environment = environment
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
            // Bound the startup poll to 60 s (120 × 500 ms) for cold MLX weight loads.
            // The Settings window performs its own periodic refresh while visible.
            for attempt in 0...120 {
                guard !Task.isCancelled else { return }
                let result: Result<LocalGroundingClient.Health, Error>
                do { result = .success(try await probe()) }
                catch { result = .failure(error) }
                guard !Task.isCancelled, let self else { return }
                if !self.receive(result, warming: attempt < 120) {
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
            if launch && child == nil {
                lastLaunchError = nil
                start()
            }
            if let launchError = lastLaunchError {
                lastLaunchError = nil
                publish("Launch failed: \(launchError)", available: true)
                return false
            }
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
            closeParentPipe()
            child.terminate()
            let pid = child.processIdentifier
            killEscalation?.cancel()
            killEscalation = Task { [weak self] in
                for _ in 0..<20 {
                    if Task.isCancelled { return }
                    guard let self, let running = self.child, running.processIdentifier == pid, running.isRunning else {
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(20))
                }
                if let self, let running = self.child, running.processIdentifier == pid, running.isRunning {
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
        publish("Offline")
    }
}
