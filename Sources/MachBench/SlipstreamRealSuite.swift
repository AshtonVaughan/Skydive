// SlipstreamRealSuite.swift — end-to-end autonomous Slipstream verification on real macOS apps.
//
// Every task launches the real agent binary (Slipstream.app or mach-agent) as a
// child process, gives it a natural-language goal, and scores what actually
// happened on the desktop: completion evidence read back through
// Accessibility, step count, wall-clock latency, spurious clicks, errors and
// takeover halt time. Nothing here posts synthetic input on the agent's behalf.

import AppKit
import ApplicationServices
import Darwin
import Foundation
import MachShared
import Synchronization

// MARK: - Options

struct SlipstreamRealSuiteOptions: Sendable {
    static let allTasks = ["conversation", "calculator", "transfer", "web", "fast-path", "takeover"]

    var agentPath: String?
    var tasks: [String] = SlipstreamRealSuiteOptions.allTasks
    var taskTimeout: Double = 180
    var maxSteps = 25
    var outPath: String?
    var pushDashboard = false
    var runTag = "measured"

    init(_ args: ArraySlice<String>) throws {
        var rest = args
        while let option = rest.popFirst() {
            func value() throws -> String {
                guard let v = rest.popFirst(), !v.hasPrefix("--"),
                      !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw SlipstreamRealSuiteError("Missing value for \(option).")
                }
                return v
            }
            switch option {
            case "--agent": agentPath = (try value() as NSString).expandingTildeInPath
            case "--tasks":
                let requested = try value().split(separator: ",").map {
                    $0.trimmingCharacters(in: .whitespaces).lowercased()
                }
                let unknown = requested.filter { !Self.allTasks.contains($0) }
                guard unknown.isEmpty, !requested.isEmpty else {
                    throw SlipstreamRealSuiteError("Unknown task(s) \(unknown.joined(separator: ",")). "
                        + "Choose from \(Self.allTasks.joined(separator: ",")).")
                }
                tasks = Self.allTasks.filter(requested.contains)
            case "--no-takeover": tasks.removeAll { $0 == "takeover" }
            case "--task-timeout":
                guard let s = Double(try value()), s.isFinite, s > 0 else {
                    throw SlipstreamRealSuiteError("--task-timeout must be a positive number of seconds.")
                }
                taskTimeout = s
            case "--max-steps":
                guard let n = Int(try value()), n > 0 else {
                    throw SlipstreamRealSuiteError("--max-steps must be a positive integer.")
                }
                maxSteps = n
            case "--out": outPath = try value()
            case "--push-dashboard": pushDashboard = true
            case "--run-tag":
                let tag = try value()
                guard tag == "measured" || tag == "hypothesis" else {
                    throw SlipstreamRealSuiteError("--run-tag must be measured or hypothesis.")
                }
                runTag = tag
            case "-h", "--help":
                print(Self.usage)
                throw SlipstreamRealSuiteError.helpShown
            default: throw SlipstreamRealSuiteError("Unknown slipstream-real option \(option).")
            }
        }
    }

    static let usage = """
    SLIPSTREAM-REAL OPTIONS
      --agent <path>           agent binary (default /Applications/Slipstream.app/Contents/MacOS/Slipstream,
                               falling back to .build/release/mach-agent)
      --tasks <list>           subset of conversation,calculator,transfer,web,fast-path,takeover (default all)
      --no-takeover            skip the SIGINT takeover halt probe
      --task-timeout <sec>     per agent run (default 180)
      --max-steps <n>          agent step budget per goal (default 25)
      --run-tag <measured|hypothesis>  --push-dashboard  --out <path>
                               (default benchmarks/slipstream-real-suite-<ts>.json)
    The suite drives real apps (Calculator, TextEdit, Safari) live. Leave the Mac idle while it runs;
    any physical input correctly pauses the agent and will be scored as a takeover.
    """
}

struct SlipstreamRealSuiteError: LocalizedError, Sendable {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
    static let helpShown = SlipstreamRealSuiteError("help shown")
}

// MARK: - Report

struct SlipstreamRealRun: Codable, Sendable {
    let goal: String
    let command: [String]
    let exitStatus: Int32
    let timedOut: Bool
    let wallMs: Double
    let firstEventMs: Double?
    let endReason: String?
    let steps: Int
    let executedSteps: Int
    let clicks: Int
    let localSteps: Int
    let transcript: [String]
    let stderrTail: String
}

struct SlipstreamRealCheck: Codable, Sendable {
    let name: String
    let passed: Bool
    let detail: String
}

struct SlipstreamRealTaskResult: Codable, Sendable {
    let id: String
    let title: String
    var passed: Bool
    var latencyMs: Double
    var steps: Int
    var errors: Int
    var spuriousClicks: Int
    var takeoverHaltMs: Double?
    var cloudCalls: Int?
    var checks: [SlipstreamRealCheck]
    var runs: [SlipstreamRealRun]
    var notes: String
}

struct SlipstreamRealSuiteReport: Codable, Sendable {
    let suite: String
    let version: Int
    let runTag: String
    let startedAt: String
    let agent: String
    let host: String
    let osVersion: String
    let permissions: [String: Bool]
    let durationMs: Double
    let tasks: [SlipstreamRealTaskResult]
    let passed: Int
    let total: Int
    let completionPct: Double
    let errorRatePct: Double
    let medianTaskLatencyMs: Double?
    let totalSteps: Int
    let takeoverHaltMs: Double?
}

// MARK: - Child process plumbing

/// Thread-safe line splitter for a child's stdout/stderr. Arrival time of every
/// line is captured on the reader thread so latency excludes our own parsing.
private final class SlipstreamLineSink: Sendable {
    struct Line: Sendable {
        let at: UInt64
        let text: String
    }

    private struct State {
        var buffer = Data()
        var lines: [Line] = []
        var bytes = 0
    }

    private let state = Mutex(State())
    private let limit: Int

    init(limit: Int = 8 << 20) { self.limit = limit }

    func append(_ data: Data) {
        let now = MachClock.nowNanos()
        state.withLock { s in
            guard s.bytes < limit else { return }
            s.bytes += data.count
            s.buffer.append(data)
            while let nl = s.buffer.firstIndex(of: 10) {
                let chunk = s.buffer[s.buffer.startIndex..<nl]
                s.buffer.removeSubrange(s.buffer.startIndex...nl)
                let text = String(decoding: chunk, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { s.lines.append(Line(at: now, text: text)) }
            }
        }
    }

    func finish() {
        let now = MachClock.nowNanos()
        state.withLock { s in
            let text = String(decoding: s.buffer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            s.buffer.removeAll()
            if !text.isEmpty { s.lines.append(Line(at: now, text: text)) }
        }
    }

    var lines: [Line] { state.withLock { $0.lines } }
}

private struct SlipstreamChildResult: Sendable {
    let arguments: [String]
    let exitStatus: Int32
    let timedOut: Bool
    let startNs: UInt64
    let endNs: UInt64
    let stdout: [SlipstreamLineSink.Line]
    let stderr: [SlipstreamLineSink.Line]
    let signalNs: UInt64?

    var wallMs: Double { Double(endNs &- startNs) / 1e6 }

    /// Every JSON object the agent printed, with its arrival time.
    var events: [(at: UInt64, fields: [String: Any])] {
        stdout.compactMap { line in
            guard line.text.hasPrefix("{"),
                  let object = try? JSONSerialization.jsonObject(with: Data(line.text.utf8)) as? [String: Any]
            else { return nil }
            return (line.at, object)
        }
    }

    var stderrTail: String {
        let joined = stderr.map(\.text).joined(separator: "\n")
        return String(joined.suffix(1200))
    }
}

/// Launch the agent, optionally interrupt it once a trigger line arrives, and
/// enforce a hard timeout (SIGINT, then SIGTERM, then SIGKILL).
private func slipstreamRunChild(executable: String, arguments: [String], timeout: Double,
                             interruptWhen trigger: (@Sendable ([String: Any]) -> Bool)? = nil) async throws -> SlipstreamChildResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.currentDirectoryURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    let out = Pipe(), err = Pipe()
    process.standardOutput = out
    process.standardError = err
    process.standardInput = FileHandle.nullDevice
    let stdoutSink = SlipstreamLineSink(), stderrSink = SlipstreamLineSink()
    out.fileHandleForReading.readabilityHandler = { handle in
        let data = handle.availableData
        if data.isEmpty { handle.readabilityHandler = nil } else { stdoutSink.append(data) }
    }
    err.fileHandleForReading.readabilityHandler = { handle in
        let data = handle.availableData
        if data.isEmpty { handle.readabilityHandler = nil } else { stderrSink.append(data) }
    }

    let start = MachClock.nowNanos()
    try process.run()
    let pid = process.processIdentifier
    let deadline = start &+ UInt64(timeout * 1e9)
    var signalNs: UInt64?
    var timedOut = false
    var escalation = 0
    var escalationAt: UInt64 = 0
    var scanned = 0

    while process.isRunning {
        try? await Task.sleep(for: .milliseconds(5))
        let now = MachClock.nowNanos()
        if let trigger, signalNs == nil {
            let lines = stdoutSink.lines
            while scanned < lines.count {
                defer { scanned += 1 }
                let text = lines[scanned].text
                guard text.hasPrefix("{"),
                      let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                      trigger(object) else { continue }
                signalNs = MachClock.nowNanos()
                kill(pid, SIGINT)
                break
            }
        }
        if Task.isCancelled && escalation == 0 { timedOut = true; escalation = 1; escalationAt = now; kill(pid, SIGINT) }
        if now >= deadline && escalation == 0 {
            timedOut = true
            escalation = 1
            escalationAt = now
            kill(pid, SIGINT)
        } else if escalation == 1 && now &- escalationAt > 3_000_000_000 {
            escalation = 2
            escalationAt = now
            process.terminate()
        } else if escalation == 2 && now &- escalationAt > 2_000_000_000 {
            escalation = 3
            kill(pid, SIGKILL)
        }
    }
    let end = MachClock.nowNanos()
    // Drain anything still buffered in the pipes.
    out.fileHandleForReading.readabilityHandler = nil
    err.fileHandleForReading.readabilityHandler = nil
    if let rest = try? out.fileHandleForReading.readToEnd(), !rest.isEmpty { stdoutSink.append(rest) }
    if let rest = try? err.fileHandleForReading.readToEnd(), !rest.isEmpty { stderrSink.append(rest) }
    stdoutSink.finish()
    stderrSink.finish()
    return SlipstreamChildResult(arguments: arguments, exitStatus: process.terminationStatus, timedOut: timedOut,
                              startNs: start, endNs: end, stdout: stdoutSink.lines, stderr: stderrSink.lines,
                              signalNs: signalNs)
}

// MARK: - Desktop evidence (read-only Accessibility)

private enum SlipstreamEvidence {
    static let calculator = "com.apple.calculator"
    static let textEdit = "com.apple.TextEdit"
    static let safari = "com.apple.Safari"

    static func app(_ bundleID: String) -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first { !$0.isTerminated }
    }

    static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    static func children(_ element: AXUIElement) -> [AXUIElement] {
        (attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    /// Breadth-first walk of an app's windows collecting visible strings.
    /// Bounded so a huge web page or document cannot stall the suite.
    static func strings(in bundleID: String, maxNodes: Int = 6000) -> [String] {
        guard AXIsProcessTrusted(), let app = app(bundleID) else { return [] }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 1.5)
        var queue = (attribute(root, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        var found: [String] = []
        var visited = 0
        while !queue.isEmpty && visited < maxNodes {
            let element = queue.removeFirst()
            visited += 1
            for name in [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute] {
                if let text = attribute(element, name) as? String, !text.isEmpty { found.append(text) }
            }
            queue.append(contentsOf: children(element))
        }
        return found
    }

    static func windowTitles(_ bundleID: String) -> [String] {
        guard AXIsProcessTrusted(), let app = app(bundleID) else { return [] }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        let windows = (attribute(root, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        return windows.compactMap { attribute($0, kAXTitleAttribute) as? String }
    }

    static func contains(_ needle: String, in bundleID: String) -> (found: Bool, sample: String?) {
        let normalized = needle.lowercased()
        for text in strings(in: bundleID) {
            let flat = text.replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "\u{2009}", with: "")
            if flat.lowercased().contains(normalized) { return (true, String(text.prefix(120))) }
        }
        return (false, nil)
    }

    static func frontmost() -> (app: String, window: String?) {
        guard let app = NSWorkspace.shared.frontmostApplication else { return ("unknown", nil) }
        var title: String?
        if AXIsProcessTrusted() {
            let root = AXUIElementCreateApplication(app.processIdentifier)
            if let value = attribute(root, kAXFocusedWindowAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() {
                title = attribute(value as! AXUIElement, kAXTitleAttribute) as? String
            }
        }
        return (app.localizedName ?? app.bundleIdentifier ?? "unknown", title)
    }
}

// MARK: - Runner

private struct SlipstreamRealRunner {
    let options: SlipstreamRealSuiteOptions
    let agent: String

    private static let clickVerbs: Set<String> = ["C", "DC", "RC", "E", "DRAG"]

    func goalArguments(_ goal: String, report: String) -> [String] {
        ["complete-goal", "--goal", goal, "--execute", "--max-steps", String(options.maxSteps),
         "--cursor-speed", "fast", "--quiet-ms", "1500", "--json-report", report]
    }

    /// Run one live goal and summarise its telemetry.
    func runGoal(_ goal: String, timeout: Double? = nil,
                 interruptWhen trigger: (@Sendable ([String: Any]) -> Bool)? = nil) async throws
        -> (run: SlipstreamRealRun, child: SlipstreamChildResult, report: String) {
        let reportURL = FileManager.default.temporaryDirectory
            .appending(path: "slipstream-real-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: reportURL) }
        let arguments = goalArguments(goal, report: reportURL.path)
        benchLog("slipstream-real", "→ \(goal)")
        let child = try await slipstreamRunChild(executable: agent, arguments: arguments,
                                              timeout: timeout ?? options.taskTimeout, interruptWhen: trigger)
        let reportText = (try? String(contentsOf: reportURL, encoding: .utf8)) ?? ""

        var steps = 0, executed = 0, clicks = 0, local = 0
        var endReason: String?
        var firstEvent: UInt64?
        var transcript: [String] = []
        for (at, fields) in child.events {
            if firstEvent == nil { firstEvent = at }
            if let event = fields["event"] as? String {
                if event == "goal-ended" { endReason = fields["reason"] as? String }
                if event == "status", let message = fields["message"] as? String { transcript.append(message) }
                continue
            }
            guard fields["step"] != nil else { continue }
            steps += 1
            let ran = fields["executed"] as? Bool ?? false
            if ran { executed += 1 }
            if fields["resolvedLocally"] as? Bool == true { local += 1 }
            let action = fields["action"] as? String ?? ""
            if ran, let verb = action.split(separator: " ").first, Self.clickVerbs.contains(String(verb)) { clicks += 1 }
            if let outcome = fields["outcome"] as? String, !outcome.isEmpty { transcript.append(outcome) }
        }
        let run = SlipstreamRealRun(
            goal: goal, command: [agent] + arguments.map { $0 == reportURL.path ? "<tmp-report>" : $0 },
            exitStatus: child.exitStatus, timedOut: child.timedOut, wallMs: child.wallMs,
            firstEventMs: firstEvent.map { Double($0 &- child.startNs) / 1e6 }, endReason: endReason,
            steps: steps, executedSteps: executed, clicks: clicks, localSteps: local,
            transcript: Array(transcript.suffix(40)), stderrTail: child.stderrTail)
        benchLog("slipstream-real", String(format: "  %@ in %.0f ms, %d steps, exit %d",
                                        endReason ?? "no end event", child.wallMs, steps, child.exitStatus))
        return (run, child, reportText)
    }

    static func isError(_ run: SlipstreamRealRun) -> Bool {
        run.exitStatus != 0 || run.timedOut || run.endReason == nil
            || ["failed", "blocked"].contains(run.endReason ?? "")
    }

    static func mentions(_ needle: String, _ haystacks: [String]) -> Bool {
        let n = needle.lowercased()
        return haystacks.contains { $0.lowercased().replacingOccurrences(of: ",", with: "").contains(n) }
    }

    // 1. Conversational & visual Q&A.
    func conversation() async throws -> SlipstreamRealTaskResult {
        var result = SlipstreamRealTaskResult(id: "conversation", title: "Conversational & visual Q&A",
            passed: false, latencyMs: 0, steps: 0, errors: 0, spuriousClicks: 0, takeoverHaltMs: nil,
            cloudCalls: nil, checks: [], runs: [], notes: "")
        let hello = try await runGoal("hello", timeout: min(options.taskTimeout, 30))
        let before = SlipstreamEvidence.frontmost()
        let question = try await runGoal("what application is currently active and what is its window title?",
                                         timeout: min(options.taskTimeout, 30))
        result.runs = [hello.run, question.run]
        result.steps = hello.run.steps + question.run.steps
        result.spuriousClicks = hello.run.clicks + question.run.clicks
        result.errors = result.runs.filter(Self.isError).count
        result.latencyMs = max(hello.run.wallMs, question.run.wallMs)
        let helloReplied = !hello.run.transcript.filter { !$0.hasSuffix("…") }.isEmpty
        let answer = question.run.transcript + [question.report]
        let namesApp = Self.mentions(before.app, answer)
        let namesWindow = before.window.map { $0.isEmpty || Self.mentions($0, answer) }
        result.checks = [
            SlipstreamRealCheck(name: "hello-reply", passed: helloReplied,
                             detail: hello.run.transcript.last ?? "no reply text"),
            SlipstreamRealCheck(name: "hello-under-2s", passed: hello.run.wallMs < 2000,
                             detail: String(format: "%.0f ms", hello.run.wallMs)),
            SlipstreamRealCheck(name: "qa-under-2s", passed: question.run.wallMs < 2000,
                             detail: String(format: "%.0f ms", question.run.wallMs)),
            SlipstreamRealCheck(name: "qa-names-active-app", passed: namesApp, detail: "expected \(before.app)"),
            SlipstreamRealCheck(name: "qa-names-window-title", passed: namesWindow ?? true,
                             detail: before.window.map { "expected window title (\($0.count) chars)" } ?? "no AX title"),
            SlipstreamRealCheck(name: "zero-spurious-clicks", passed: result.spuriousClicks == 0,
                             detail: "\(result.spuriousClicks) click(s)")
        ]
        // Window titles are reported informationally only; some apps expose none.
        result.passed = result.checks.filter { $0.name != "qa-names-window-title" }.allSatisfy(\.passed)
            && result.errors == 0
        result.notes = "Frontmost before Q&A: \(before.app)."
        return result
    }

    // 2. Multi-step Calculator.
    func calculator() async throws -> SlipstreamRealTaskResult {
        let goal = try await runGoal("open Calculator, clear it, and compute 48 * 17")
        let ax = SlipstreamEvidence.contains("816", in: SlipstreamEvidence.calculator)
        let said = Self.mentions("816", goal.run.transcript + [goal.report])
        return score(id: "calculator", title: "Multi-step Calculator problem solving", runs: [goal.run], checks: [
            SlipstreamRealCheck(name: "outcome-816", passed: said || ax.found,
                             detail: said ? "reported by agent" : (ax.found ? "Calculator display" : "816 not found")),
            SlipstreamRealCheck(name: "calculator-display-816", passed: ax.found, detail: ax.sample ?? "display unread"),
            SlipstreamRealCheck(name: "goal-done", passed: goal.run.endReason == "done",
                             detail: goal.run.endReason ?? "none")
        ], required: ["outcome-816", "goal-done"])
    }

    // 3. Calculator → TextEdit transfer.
    func transfer() async throws -> SlipstreamRealTaskResult {
        let goal = try await runGoal(
            "open Calculator, clear it, compute 23 * 19, then open TextEdit, create a new document, and write the result")
        let doc = SlipstreamEvidence.contains("437", in: SlipstreamEvidence.textEdit)
        let calc = SlipstreamEvidence.contains("437", in: SlipstreamEvidence.calculator)
        return score(id: "transfer", title: "Cross-app data transfer (Calculator → TextEdit)", runs: [goal.run], checks: [
            SlipstreamRealCheck(name: "textedit-contains-437", passed: doc.found, detail: doc.sample ?? "not in any TextEdit window"),
            SlipstreamRealCheck(name: "calculator-computed-437", passed: calc.found, detail: calc.sample ?? "display unread"),
            SlipstreamRealCheck(name: "goal-done", passed: goal.run.endReason == "done", detail: goal.run.endReason ?? "none")
        ], required: ["textedit-contains-437"], notes: "The new TextEdit document is left open and unsaved for inspection.")
    }

    // 4. Safari navigation and extraction.
    func web() async throws -> SlipstreamRealTaskResult {
        let goal = try await runGoal("open Safari, open a new tab, go to example.com, and tell me the main heading")
        let said = Self.mentions("Example Domain", goal.run.transcript + [goal.report])
        let titles = SlipstreamEvidence.windowTitles(SlipstreamEvidence.safari)
        let loaded = Self.mentions("Example Domain", titles)
        return score(id: "web", title: "Live web navigation & extraction (Safari)", runs: [goal.run], checks: [
            SlipstreamRealCheck(name: "answer-example-domain", passed: said,
                             detail: said ? "heading reported" : (goal.run.transcript.last ?? "no answer")),
            SlipstreamRealCheck(name: "safari-loaded-example-com", passed: loaded,
                             detail: loaded ? "Safari window titled Example Domain" : "\(titles.count) Safari window(s)")
        ], required: ["answer-example-domain"], notes: "Requires network access to example.com.")
    }

    // 5. Local instant command fast path (preview only, no input posted).
    func fastPath() async throws -> SlipstreamRealTaskResult {
        let prompts = ["scroll down", "open Calculator"]
        var arguments = ["route", "--local-only"]
        for prompt in prompts { arguments += ["--prompt", prompt] }
        let child = try await slipstreamRunChild(executable: agent, arguments: arguments,
                                              timeout: min(options.taskTimeout, 30))
        let decisions = child.events.map(\.fields).filter { $0["tier"] != nil }
        var checks: [SlipstreamRealCheck] = []
        var cloud = 0
        var worst = 0.0
        for (index, prompt) in prompts.enumerated() {
            guard index < decisions.count else {
                checks.append(SlipstreamRealCheck(name: "\(prompt)-decided", passed: false, detail: "no decision emitted"))
                continue
            }
            let d = decisions[index]
            let tier = d["tier"] as? String ?? "?"
            let ms = (d["latencyMs"] as? Double) ?? (d["latencyMs"] as? NSNumber)?.doubleValue ?? .infinity
            // Loopback Holo is on-device; trust the router's own locality flag.
            let remote = tier == "cloud" || (d["resolvedLocally"] as? Bool) != true
            if remote { cloud += 1 }
            worst = max(worst, ms)
            checks.append(SlipstreamRealCheck(name: "\(prompt)-under-20ms", passed: ms < 20,
                                           detail: String(format: "%.3f ms via %@ → %@", ms, tier, d["action"] as? String ?? "?")))
            checks.append(SlipstreamRealCheck(name: "\(prompt)-no-cloud", passed: !remote, detail: "tier \(tier)"))
        }
        let run = SlipstreamRealRun(goal: prompts.joined(separator: " | "), command: [agent] + arguments,
            exitStatus: child.exitStatus, timedOut: child.timedOut, wallMs: child.wallMs,
            firstEventMs: child.events.first.map { Double($0.at &- child.startNs) / 1e6 }, endReason: nil,
            steps: decisions.count, executedSteps: 0, clicks: 0,
            localSteps: decisions.filter { $0["resolvedLocally"] as? Bool == true }.count,
            transcript: decisions.compactMap { $0["detail"] as? String }, stderrTail: child.stderrTail)
        var result = score(id: "fast-path", title: "Local instant command fast path", runs: [run], checks: checks,
                           required: checks.map(\.name), latencyOverride: worst.isFinite ? worst : child.wallMs)
        result.errors = (child.exitStatus != 0 || child.timedOut) ? 1 : 0
        result.passed = result.passed && result.errors == 0
        result.cloudCalls = cloud
        result.notes = "Dry run (no --execute); latency is the router's own resolution time."
        return result
    }

    // 6. Takeover halt: SIGINT (same path as double-Escape → abort) once the agent acts.
    func takeover() async throws -> SlipstreamRealTaskResult {
        let goal = try await runGoal("open Calculator, clear it, and compute 91 * 13", timeout: min(options.taskTimeout, 60)) {
            $0["step"] != nil || ($0["event"] as? String) == "status"
        }
        var halt: Double?
        if let signal = goal.child.signalNs {
            let ended = goal.child.events.first { ($0.fields["event"] as? String) == "goal-ended" && $0.at >= signal }
            halt = Double((ended?.at ?? goal.child.endNs) &- signal) / 1e6
        }
        let stoppedCleanly = goal.run.endReason == "takeover" || (goal.child.signalNs != nil && !goal.run.timedOut)
        var result = score(id: "takeover", title: "Takeover halt time", runs: [goal.run], checks: [
            SlipstreamRealCheck(name: "interrupt-sent", passed: goal.child.signalNs != nil,
                             detail: goal.child.signalNs == nil ? "agent finished before first event" : "SIGINT after first event"),
            SlipstreamRealCheck(name: "halted", passed: stoppedCleanly, detail: goal.run.endReason ?? "exit \(goal.run.exitStatus)"),
            SlipstreamRealCheck(name: "halt-under-250ms", passed: (halt ?? .infinity) < 250,
                             detail: halt.map { String(format: "%.1f ms", $0) } ?? "n/a")
        ], required: ["interrupt-sent", "halted", "halt-under-250ms"], latencyOverride: halt)
        result.takeoverHaltMs = halt
        result.errors = goal.run.timedOut ? 1 : 0
        result.notes = "Halt time spans signal delivery to the agent's goal-ended event (or process exit)."
        return result
    }

    func score(id: String, title: String, runs: [SlipstreamRealRun], checks: [SlipstreamRealCheck], required: [String],
               latencyOverride: Double? = nil, notes: String = "") -> SlipstreamRealTaskResult {
        let errors = runs.filter(Self.isError).count
        let passed = checks.filter { required.contains($0.name) }.allSatisfy(\.passed)
        return SlipstreamRealTaskResult(id: id, title: title, passed: passed, latencyMs: latencyOverride ?? runs.map(\.wallMs).reduce(0, +),
                                     steps: runs.map(\.steps).reduce(0, +), errors: errors,
                                     spuriousClicks: 0, takeoverHaltMs: nil, cloudCalls: nil,
                                     checks: checks, runs: runs, notes: notes)
    }
}

// MARK: - Entry point

private func slipstreamDefaultAgent() -> String? {
    let manager = FileManager.default
    let candidates = ["/Applications/Slipstream.app/Contents/MacOS/Slipstream",
                      manager.currentDirectoryPath + "/.build/release/mach-agent"]
    return candidates.first { manager.isExecutableFile(atPath: $0) }
}

/// Run the real-world Slipstream suite. Writes `benchmarks/slipstream-real-suite-<ts>.json`.
func runSlipstreamRealSuite(_ args: ArraySlice<String>) async throws {
    let options: SlipstreamRealSuiteOptions
    do { options = try SlipstreamRealSuiteOptions(args) }
    catch let error as SlipstreamRealSuiteError where error.errorDescription == SlipstreamRealSuiteError.helpShown.errorDescription {
        return
    }
    guard let agent = options.agentPath ?? slipstreamDefaultAgent() else {
        throw SlipstreamRealSuiteError("No agent binary found. Install Slipstream.app or run `swift build -c release`.")
    }
    guard FileManager.default.isExecutableFile(atPath: agent) else {
        throw SlipstreamRealSuiteError("Agent binary is not executable: \(agent)")
    }
    let permissions = [
        "accessibility": AXIsProcessTrusted(),
        "screenRecording": CGPreflightScreenCaptureAccess(),
        "postEvents": CGPreflightPostEventAccess()
    ]
    if !permissions.values.allSatisfy({ $0 }) {
        benchLog("slipstream-real", "warning: missing permissions \(permissions.filter { !$0.value }.keys.sorted()); "
                 + "desktop evidence and live goals may fail.")
    }

    let runner = SlipstreamRealRunner(options: options, agent: agent)
    let started = MachClock.nowNanos()
    let startedAt = ISO8601DateFormatter().string(from: Date())
    var results: [SlipstreamRealTaskResult] = []
    for task in options.tasks {
        try Task.checkCancellation()
        benchLog("slipstream-real", "task \(task)")
        let result: SlipstreamRealTaskResult
        switch task {
        case "conversation": result = try await runner.conversation()
        case "calculator": result = try await runner.calculator()
        case "transfer": result = try await runner.transfer()
        case "web": result = try await runner.web()
        case "fast-path": result = try await runner.fastPath()
        case "takeover": result = try await runner.takeover()
        default: continue
        }
        results.append(result)
        // Let windows settle and the agent's input fence fully release between tasks.
        try await Task.sleep(for: .milliseconds(800))
    }

    let passed = results.filter(\.passed).count
    let runs = results.flatMap(\.runs)
    let errors = results.map(\.errors).reduce(0, +)
    let latencies = results.map(\.latencyMs).filter { $0.isFinite && $0 > 0 }.sorted()
    let halt = results.compactMap(\.takeoverHaltMs).first
    let report = SlipstreamRealSuiteReport(
        suite: "slipstream-real-suite", version: 1, runTag: options.runTag, startedAt: startedAt,
        agent: agent, host: ProcessInfo.processInfo.hostName,
        osVersion: ProcessInfo.processInfo.operatingSystemVersionString, permissions: permissions,
        durationMs: MachClock.elapsedMs(since: started), tasks: results, passed: passed, total: results.count,
        completionPct: results.isEmpty ? 0 : Double(passed) / Double(results.count) * 100,
        errorRatePct: runs.isEmpty ? 0 : Double(errors) / Double(runs.count) * 100,
        medianTaskLatencyMs: latencies.isEmpty ? nil : latencies[latencies.count / 2],
        totalSteps: results.map(\.steps).reduce(0, +), takeoverHaltMs: halt)

    print("")
    print(padCol("TASK", 14) + padCol("RESULT", 8) + "   LAT ms  STEPS  ERR  CLICKS  NOTES")
    for r in results {
        let failing = r.checks.filter { !$0.passed }.map(\.name).joined(separator: ",")
        print(padCol(r.id, 14) + padCol(r.passed ? "PASS" : "FAIL", 8) + fmtMs(r.latencyMs, width: 9)
              + String(format: "  %5d  %3d  %6d  ", r.steps, r.errors, r.spuriousClicks)
              + (failing.isEmpty ? "" : "failed: " + failing))
    }
    print(String(format: "\n%d/%d passed · completion %.0f%% · error rate %.1f%% · takeover halt %@",
                 passed, results.count, report.completionPct, report.errorRatePct,
                 halt.map { String(format: "%.1f ms", $0) } ?? "n/a"))

    if let path = writeBenchJSON(report, outPath: options.outPath, prefix: "slipstream-real-suite") {
        print("Report: \(path)")
    }

    if options.pushDashboard {
        let client = DashboardClient.shared
        for r in results {
            client.recordBenchmark(suite: "slipstream-real", name: r.id, tag: options.runTag, agent: "slipstream",
                                   stats: LatencyStats.compute(from: [r.latencyMs].filter(\.isFinite)),
                                   accuracyPct: r.passed ? 100 : 0, config: "maxSteps=\(options.maxSteps)",
                                   notes: "\(r.steps) steps, \(r.errors) errors, \(r.spuriousClicks) clicks")
        }
        client.log(agent: "slipstream", title: "Slipstream real suite",
                   message: String(format: "%d/%d passed, error rate %.1f%%, halt %@", passed, results.count,
                                   report.errorRatePct, halt.map { String(format: "%.1f ms", $0) } ?? "n/a"),
                   kind: passed == results.count ? "success" : "warning")
    }
}
