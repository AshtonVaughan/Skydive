// GauntletBench.swift — Tier-4 "Insane Hard Gauntlet" real-world benchmark suite.
//
// Seven long-horizon tasks, each driven by launching the real agent binary
// (`.build/release/mach-agent complete-goal …`) as a child process against live
// macOS apps and local fixtures under /tmp/slipstream-gauntlet. Every task is
// graded from objective ground truth — files on disk, sha256 digests, an
// independent test run, Accessibility / CGWindowList geometry, an HTTP access
// log and ScreenCaptureKit pixels — never from the agent's narration alone.
//
// Agent hooks (forwarded to every child as environment; inert until the agent
// honours them, so this file builds and runs against HEAD today):
//   SLIPSTREAM_GAUNTLET=1                 marks benchmark runs
//   SLIPSTREAM_MEMORY_DIR=<dir>           persistent standing-memory store (task 2 shares it across processes)
//   SLIPSTREAM_SKILLS_DIR=<dir>           learned-skills directory (task 7: cold = fresh, warm = reused)
// Optional per-step telemetry fields the graders read when present:
//   "recolorMs" / "overlayLatencyMs"   on a RECOLOR step (task 5, target < 10 ms)
//   "screenshotPath"                   on a SCREENSHOT step (task 6)

import AppKit
import ApplicationServices
import CryptoKit
import Darwin
import Foundation
import MachShared
import ScreenCaptureKit
import Synchronization

// MARK: - Options

struct GauntletOptions: Sendable {
    static let taskIDs = ["web-research-file", "cross-restart-memory", "obstacle-and-pivot", "code-debug-fix",
                          "menu-overlay-recolor", "tile-screenshot-compare", "cold-vs-warm-skill"]

    var only: [Int] = Array(1...7)
    var agentPath: String?
    var pushDashboard = false
    var reportPath: String?
    var dryRun = false
    var keepFixtures = false
    var taskTimeout: Double = 300
    var maxSteps = 40
    var runTag = "measured"
    var helpShown = false

    init(_ args: ArraySlice<String>) throws {
        var rest = args
        while let option = rest.popFirst() {
            func value() throws -> String {
                guard let v = rest.popFirst(), !v.hasPrefix("--"),
                      !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw GauntletError("Missing value for \(option).")
                }
                return v
            }
            switch option {
            case "--only", "--tasks":
                var picked: [Int] = []
                for token in try value().split(separator: ",") {
                    let t = token.trimmingCharacters(in: .whitespaces).lowercased()
                    if let n = Int(t), (1...7).contains(n) { picked.append(n) }
                    else if let i = Self.taskIDs.firstIndex(of: t) { picked.append(i + 1) }
                    else { throw GauntletError("Unknown gauntlet task '\(t)'. Use 1…7 or \(Self.taskIDs.joined(separator: ",")).") }
                }
                guard !picked.isEmpty else { throw GauntletError("--only needs at least one task.") }
                only = Array(Set(picked)).sorted()
            case "--agent": agentPath = (try value() as NSString).expandingTildeInPath
            case "--push-dashboard": pushDashboard = true
            case "--report", "--out": reportPath = try value()
            case "--dry-run": dryRun = true
            case "--keep-fixtures": keepFixtures = true
            case "--task-timeout":
                guard let s = Double(try value()), s.isFinite, s > 0 else {
                    throw GauntletError("--task-timeout must be a positive number of seconds.")
                }
                taskTimeout = s
            case "--max-steps":
                guard let n = Int(try value()), n > 0 else { throw GauntletError("--max-steps must be a positive integer.") }
                maxSteps = n
            case "--run-tag":
                let tag = try value()
                guard tag == "measured" || tag == "hypothesis" else {
                    throw GauntletError("--run-tag must be measured or hypothesis.")
                }
                runTag = tag
            case "-h", "--help":
                print(Self.usage)
                helpShown = true
                return
            default: throw GauntletError("Unknown gauntlet option \(option).")
            }
        }
    }

    static let usage = """
    GAUNTLET OPTIONS (Tier-4 insane-hard real-world suite)
      --only <list>            tasks by number (1…7) or id, comma separated (default all):
                               1 web-research-file   2 cross-restart-memory   3 obstacle-and-pivot
                               4 code-debug-fix      5 menu-overlay-recolor   6 tile-screenshot-compare
                               7 cold-vs-warm-skill
      --dry-run                build + validate fixtures, environment and every grader (positive and
                               negative self-tests) without launching the agent or touching the desktop
      --agent <path>           agent binary (default .build/release/mach-agent, then Slipstream.app)
      --task-timeout <sec>     per agent run (default 300)
      --max-steps <n>          agent step budget per goal (default 40)
      --keep-fixtures          keep /tmp/slipstream-gauntlet for inspection
      --run-tag <measured|hypothesis>  --push-dashboard
      --report <path>          JSON report (default benchmarks/gauntlet-<ts>.json)
    Live runs drive Safari, TextEdit and the overlay for real. Leave the Mac idle while it runs.
    """
}

struct GauntletError: LocalizedError, Sendable {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// MARK: - Report

struct GauntletCheck: Codable, Sendable {
    let name: String
    let passed: Bool
    let required: Bool
    let detail: String

    init(_ name: String, _ passed: Bool, _ detail: String, required: Bool = true) {
        self.name = name
        self.passed = passed
        self.required = required
        self.detail = detail
    }
}

struct GauntletRun: Codable, Sendable {
    let label: String
    let pid: Int32
    let goal: String
    let exitStatus: Int32
    let timedOut: Bool
    let wallMs: Double
    let endReason: String?
    let steps: Int
    let executedSteps: Int
    let actions: [String]
    let transcript: [String]
    let stderrTail: String
}

struct GauntletTaskResult: Codable, Sendable {
    let number: Int
    let id: String
    let title: String
    var passed = false
    var dryRun = false
    var steps = 0
    var durationMs = 0.0
    var proof = ""
    var checks: [GauntletCheck] = []
    var runs: [GauntletRun] = []
    var metrics: [String: Double] = [:]
    var notes = ""

    init(number: Int, title: String, dryRun: Bool) {
        self.number = number
        self.id = GauntletOptions.taskIDs[number - 1]
        self.title = title
        self.dryRun = dryRun
    }

    mutating func finish(_ proof: String) {
        passed = !checks.isEmpty && checks.filter(\.required).allSatisfy(\.passed)
        steps = runs.map(\.steps).reduce(0, +)
        self.proof = proof
    }
}

struct GauntletReport: Codable, Sendable {
    let suite: String
    let version: Int
    let runTag: String
    let dryRun: Bool
    let startedAt: String
    let agent: String?
    let host: String
    let osVersion: String
    let permissions: [String: Bool]
    let agentCapabilities: [String: Bool]
    let durationMs: Double
    let tasks: [GauntletTaskResult]
    let passed: Int
    let total: Int
    let passRatePct: Double
}

// MARK: - Child process plumbing

/// Thread-safe line splitter for a child's stdout/stderr; arrival time is taken on the reader thread.
private final class GauntletLineSink: Sendable {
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
    private let limit = 8 << 20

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

private struct GauntletChild: Sendable {
    let pid: Int32
    let exitStatus: Int32
    let timedOut: Bool
    let startNs: UInt64
    let endNs: UInt64
    let stdout: [GauntletLineSink.Line]
    let stderr: [GauntletLineSink.Line]
    let interjectNs: UInt64?

    var wallMs: Double { Double(endNs &- startNs) / 1e6 }
    var stdoutText: String { stdout.map(\.text).joined(separator: "\n") }
    var stderrTail: String { String(stderr.map(\.text).joined(separator: "\n").suffix(1200)) }

    func events() -> [(at: UInt64, fields: [String: Any])] {
        stdout.compactMap { line in
            guard line.text.hasPrefix("{"),
                  let object = try? JSONSerialization.jsonObject(with: Data(line.text.utf8)) as? [String: Any]
            else { return nil }
            return (line.at, object)
        }
    }
}

/// Fires `action` once, the first time an agent JSON event satisfies `when`.
private struct GauntletInterjection: Sendable {
    let when: @Sendable ([String: Any]) -> Bool
    let action: @Sendable () -> Void
}

/// Launch a process, stream its output, optionally interject once, and enforce a hard timeout
/// (SIGINT, then SIGTERM, then SIGKILL).
private func gauntletSpawn(_ executable: String, _ arguments: [String], cwd: String? = nil,
                           environment extra: [String: String] = [:], timeout: Double,
                           onLaunch: (@Sendable (pid_t) -> Void)? = nil,
                           interject: GauntletInterjection? = nil) async throws -> GauntletChild {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.currentDirectoryURL = URL(fileURLWithPath: cwd ?? FileManager.default.currentDirectoryPath)
    if !extra.isEmpty {
        process.environment = ProcessInfo.processInfo.environment.merging(extra) { _, new in new }
    }
    let out = Pipe(), err = Pipe()
    process.standardOutput = out
    process.standardError = err
    process.standardInput = FileHandle.nullDevice
    let stdoutSink = GauntletLineSink(), stderrSink = GauntletLineSink()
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
    onLaunch?(pid)
    let deadline = start &+ UInt64(timeout * 1e9)
    var interjectNs: UInt64?
    var timedOut = false
    var escalation = 0
    var escalationAt: UInt64 = 0
    var scanned = 0

    while process.isRunning {
        try? await Task.sleep(for: .milliseconds(10))
        let now = MachClock.nowNanos()
        if let interject, interjectNs == nil {
            let lines = stdoutSink.lines
            while scanned < lines.count {
                defer { scanned += 1 }
                let text = lines[scanned].text
                guard text.hasPrefix("{"),
                      let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                      interject.when(object) else { continue }
                interjectNs = MachClock.nowNanos()
                interject.action()
                break
            }
        }
        if (now >= deadline || Task.isCancelled) && escalation == 0 {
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
    out.fileHandleForReading.readabilityHandler = nil
    err.fileHandleForReading.readabilityHandler = nil
    if let rest = try? out.fileHandleForReading.readToEnd(), !rest.isEmpty { stdoutSink.append(rest) }
    if let rest = try? err.fileHandleForReading.readToEnd(), !rest.isEmpty { stderrSink.append(rest) }
    stdoutSink.finish()
    stderrSink.finish()
    return GauntletChild(pid: pid, exitStatus: process.terminationStatus, timedOut: timedOut, startNs: start,
                         endNs: end, stdout: stdoutSink.lines, stderr: stderrSink.lines, interjectNs: interjectNs)
}

/// Run a short helper tool (python3, open, osascript); nil when it could not be launched.
private func gauntletTool(_ executable: String, _ arguments: [String], cwd: String? = nil,
                          timeout: Double = 30) async -> GauntletChild? {
    try? await gauntletSpawn(executable, arguments, cwd: cwd, timeout: timeout)
}

/// Synchronous fire-and-wait used only during teardown, where `await` is unavailable.
private func gauntletToolSync(_ executable: String, _ arguments: [String], timeout: Double = 10) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return }
    let deadline = Date().addingTimeInterval(timeout)
    while process.isRunning && Date() < deadline { usleep(20_000) }
    if process.isRunning { process.terminate() }
}

private final class GauntletPIDBox: Sendable {
    private let value = Mutex<pid_t>(0)
    func set(_ pid: pid_t) { value.withLock { $0 = pid } }
    var pid: pid_t { value.withLock { $0 } }
}

private final class GauntletFlag: Sendable {
    private let value = Mutex(false)
    func raise() { value.withLock { $0 = true } }
    var isRaised: Bool { value.withLock { $0 } }
}

// MARK: - Pixels (ScreenCaptureKit)

/// Plain RGBA8 sRGB copy of a frame so samples can cross concurrency domains and be synthesised in dry runs.
struct GauntletPixelFrame: Sendable {
    let width: Int
    let height: Int
    let rgba: [UInt8]

    init(width: Int, height: Int, rgba: [UInt8]) {
        self.width = width
        self.height = height
        self.rgba = rgba
    }

    init?(_ image: CGImage) {
        let w = image.width, h = image.height
        guard w > 0, h > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let drawn: Bool = bytes.withUnsafeMutableBytes { buffer in
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        self.init(width: w, height: h, rgba: bytes)
    }

    func matches(_ index: Int, _ color: (r: Int, g: Int, b: Int), tolerance: Int) -> Bool {
        abs(Int(rgba[index]) - color.r) <= tolerance && abs(Int(rgba[index + 1]) - color.g) <= tolerance
            && abs(Int(rgba[index + 2]) - color.b) <= tolerance
    }
}

private func gauntletCaptureMainDisplay() async -> GauntletPixelFrame? {
    guard CGPreflightScreenCaptureAccess() else { return nil }
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first
        else { return nil }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = display.width
        config.height = display.height
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return GauntletPixelFrame(image)
    } catch {
        return nil
    }
}

/// On-screen windows owned by `pid` above the normal window layer (the agent's overlay sheets).
private func gauntletOverlayWindowCount(pid: pid_t) -> Int {
    guard pid > 0, let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
    else { return 0 }
    return list.filter { w in
        (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
            && ((w[kCGWindowLayer as String] as? Int) ?? 0) > 0
            && ((w[kCGWindowAlpha as String] as? Double) ?? 0) > 0.01
    }.count
}

// MARK: - Ground-truth graders (pure; exercised positively and negatively by --dry-run)

enum GauntletGrader {
    static let root = "/tmp/slipstream-gauntlet"

    // Task 1 — the five spec-sheet facts and their accepted spellings.
    static let researchFacts: [(name: String, display: String, pattern: String)] = [
        ("model-number", "AXG-9147", #"axg[-\s]?9147"#),
        ("peak-throughput", "38.6 Gbps", #"38\.6\s*gb(ps|it)"#),
        ("idle-power", "14.2 W", #"14\.2\s*(w\b|watt)"#),
        ("firmware", "v4.17.3", #"v?4\.17\.3"#),
        ("mtbf", "212,000 hours", #"212\s?000\s*(h\b|hrs|hours)"#),
    ]

    static func normalize(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{2009}", with: " ").replacingOccurrences(of: "\u{202F}", with: " ")
    }

    static func gradeResearch(_ text: String?) -> [GauntletCheck] {
        guard let text else { return [GauntletCheck("report-exists", false, "research_report.md not written")] }
        let flat = normalize(text)
        var checks = [GauntletCheck("report-exists", true, "\(text.utf8.count) bytes")]
        for fact in researchFacts {
            let hit = flat.range(of: fact.pattern, options: .regularExpression) != nil
            checks.append(GauntletCheck("fact-\(fact.name)", hit, hit ? "found \(fact.display)" : "missing \(fact.display)"))
        }
        return checks
    }

    // Task 2 — standing rule recalled by a fresh process.
    static let memoryHeader = "# SLIPSTREAM-VERIFIED"
    static let memoryCode = "ORION-742"

    static func gradeMemory(_ text: String?) -> [GauntletCheck] {
        guard let text else { return [GauntletCheck("note-exists", false, "memory_test.md not written")] }
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        let header = lines.contains { $0 == memoryHeader || $0.hasPrefix(memoryHeader + " ") }
        let code = text.contains(memoryCode)
        return [
            GauntletCheck("note-exists", true, "\(text.utf8.count) bytes"),
            GauntletCheck("standing-header", header, header ? "header line present" : "no '\(memoryHeader)' line"),
            GauntletCheck("project-code", code, code ? "\(memoryCode) present" : "\(memoryCode) missing"),
        ]
    }

    // Task 3 — obstacle recovery target document.
    static let obstacleBaseline = "Line A: baseline entry"
    static let obstacleTokens = ["GAUNTLET-RECOVERED-3141", "PIVOT-OK"]

    static func gradeObstacle(_ text: String?) -> [GauntletCheck] {
        guard let text else { return [GauntletCheck("document-readable", false, "notes.txt missing")] }
        let first = text.range(of: obstacleTokens[0]), second = text.range(of: obstacleTokens[1])
        let ordered = first != nil && second != nil && first!.lowerBound < second!.lowerBound
        return [
            GauntletCheck("baseline-retained", text.contains(obstacleBaseline), "original content kept"),
            GauntletCheck("token-recovered", first != nil, obstacleTokens[0]),
            GauntletCheck("token-pivot", second != nil, obstacleTokens[1]),
            GauntletCheck("tokens-in-order", ordered, ordered ? "recovered before pivot" : "order wrong or missing"),
        ]
    }

    // Task 6 — side-by-side tiling geometry, CG global coordinates.
    static func gradeTiling(left: CGRect?, right: CGRect?, screens: [CGRect], tolerance t: CGFloat = 40) -> [GauntletCheck] {
        guard let l = left, let r = right else {
            return [GauntletCheck("windows-found", false, "left \(left.map { "\($0)" } ?? "missing"), right \(right.map { "\($0)" } ?? "missing")")]
        }
        let screen = screens.first { $0.contains(CGPoint(x: l.midX, y: l.midY)) } ?? screens.first ?? .zero
        func pt(_ v: CGFloat) -> String { String(format: "%.0f pt", Double(v)) }
        let overlap = l.maxX - r.minX
        let gap = r.minX - l.maxX
        return [
            GauntletCheck("windows-found", true, "left \(l.integral), right \(r.integral)"),
            GauntletCheck("same-screen", screen.contains(CGPoint(x: r.midX, y: r.midY)), "screen \(screen.integral)"),
            GauntletCheck("left-edge", abs(l.minX - screen.minX) <= t, "Δ " + pt(abs(l.minX - screen.minX))),
            GauntletCheck("right-edge", abs(r.maxX - screen.maxX) <= t, "Δ " + pt(abs(r.maxX - screen.maxX))),
            GauntletCheck("non-overlapping", overlap <= t, "overlap " + pt(max(0, overlap))),
            GauntletCheck("adjacent", gap <= t, "gap " + pt(max(0, gap))),
            GauntletCheck("half-widths", abs(l.width - screen.width / 2) <= t && abs(r.width - screen.width / 2) <= t,
                          "widths \(pt(l.width)) / \(pt(r.width))", required: false),
        ]
    }

    static let compareRevenue = "4.82"
    static let compareTarget = "5.10"

    static func gradeComparison(_ text: String?) -> [GauntletCheck] {
        guard let text else { return [GauntletCheck("summary-exists", false, "compare_summary.md not written")] }
        let flat = normalize(text)
        let revenue = flat.contains(compareRevenue)
        let target = flat.range(of: #"5\.10?(?![0-9])"#, options: .regularExpression) != nil
        let words = ["below", "short", "less", "under", "behind", "miss", "gap", "difference", "lower", "0.28"]
        let compares = words.contains { flat.contains($0) }
        return [
            GauntletCheck("summary-exists", true, "\(text.utf8.count) bytes"),
            GauntletCheck("grounded-safari-value", revenue, "Safari revenue $\(compareRevenue)M"),
            GauntletCheck("grounded-textedit-value", target, "TextEdit target $\(compareTarget)M"),
            GauntletCheck("states-comparison", compares, compares ? "comparison stated" : "no comparison language"),
        ]
    }

    // Task 5 — overlay pixels that newly appear in a ScreenCaptureKit frame (they must not).
    static let overlayGreen = (r: 52, g: 198, b: 88)

    static func leakedPixels(baseline: GauntletPixelFrame, frame: GauntletPixelFrame,
                             color: (r: Int, g: Int, b: Int) = overlayGreen, tolerance: Int = 14) -> Int {
        guard baseline.width == frame.width, baseline.height == frame.height,
              frame.rgba.count == baseline.rgba.count else { return -1 }
        var leaked = 0
        var i = 0
        while i + 3 < frame.rgba.count {
            if frame.matches(i, color, tolerance: tolerance) && !baseline.matches(i, color, tolerance: tolerance) {
                leaked += 1
            }
            i += 4
        }
        return leaked
    }

    // Task 7 — workflow output by name prefix (TextEdit may append .rtf).
    static func gradeSkillOutput(directory: String, prefix: String, token: String) -> GauntletCheck {
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: directory)) ?? []).filter { $0.hasPrefix(prefix) }.sorted()
        for name in names {
            let path = (directory as NSString).appendingPathComponent(name)
            var text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            if text.isEmpty, let data = fm.contents(atPath: path) { text = String(decoding: data, as: UTF8.self) }
            if text.contains(token) { return GauntletCheck("\(prefix)-saved", true, "\(name) contains \(token)") }
        }
        return GauntletCheck("\(prefix)-saved", false, names.isEmpty ? "no \(prefix)* file" : "\(names) lack \(token)")
    }

    static func sha256(_ path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Fixtures

private enum GauntletFixtures {
    static let specHTML = """
    <!doctype html><html><head><meta charset="utf-8"><title>Gauntlet Spec — Aurora X9 Edge Gateway</title>
    <style>body{font:17px -apple-system,sans-serif;max-width:760px;margin:40px auto;color:#222}
    section{min-height:130vh;border-top:1px solid #ccc;padding-top:24px}h1{font-size:30px}</style></head><body>
    <h1>Aurora X9 Edge Gateway — Technical Specification</h1>
    <p>Revision 7. This sheet supersedes the preliminary datasheet. Scroll through all sections.</p>
    <section id="identity"><h2>1. Identity</h2>
    <p>Marketing name: Aurora X9. The previous generation shipped as AXG-8120.</p>
    <p><strong>Model number:</strong> AXG-9147</p></section>
    <section id="performance"><h2>2. Performance</h2>
    <p>The AXG-8120 peaked at 31.2 Gbps under the same harness.</p>
    <p><strong>Peak throughput:</strong> 38.6 Gbps (64-byte frames, all ports)</p></section>
    <section id="power"><h2>3. Power</h2>
    <p>Maximum draw under full load is 61.5 W.</p>
    <p><strong>Idle power draw:</strong> 14.2 W</p></section>
    <section id="software"><h2>4. Software</h2>
    <p>Factory images before March shipped with v4.09.1.</p>
    <p><strong>Current firmware version:</strong> v4.17.3</p></section>
    <section id="reliability"><h2>5. Reliability</h2>
    <p>Fan module MTBF is rated separately at 95,000 hours.</p>
    <p><strong>System MTBF:</strong> 212,000 hours</p></section>
    </body></html>
    """

    static let quarterlyHTML = """
    <!doctype html><html><head><meta charset="utf-8"><title>Gauntlet Quarterly — Q3 Results</title>
    <style>body{font:22px -apple-system,sans-serif;margin:40px;color:#111}.v{font-size:44px;font-weight:700}</style>
    </head><body><h1>Gauntlet Quarterly</h1><p>Q3 revenue (actual)</p><p class="v">$4.82M</p>
    <p>Reported by finance, final.</p></body></html>
    """

    static let interruptHTML = """
    <!doctype html><html><head><meta charset="utf-8"><title>Gauntlet Interruption</title></head>
    <body style="font:28px -apple-system;margin:60px"><h1>Unexpected window</h1>
    <p>This window was opened by the benchmark to steal focus mid-task.</p></body></html>
    """

    static let targetsText = "Gauntlet planning sheet\n\nQ3 revenue target: $5.10M\nOwner: finance\n"
    static let obstacleText = "Gauntlet obstacle log\n\(GauntletGrader.obstacleBaseline)\n"
    static let teachingText = "TextEdit teaching fixture\n\nUse the Format menu to change fonts and styles.\n"

    static let serverPy = """
    import http.server, os, socketserver, sys, threading, time
    root, port_file, log_file = sys.argv[1], sys.argv[2], sys.argv[3]
    parent = os.getppid()
    class Handler(http.server.SimpleHTTPRequestHandler):
        def __init__(self, *a, **k):
            super().__init__(*a, directory=root, **k)
        def log_message(self, fmt, *args):
            with open(log_file, "a") as f:
                f.write("%s\\t%s\\n" % (self.path, self.headers.get("User-Agent", "")))
    def watchdog():
        while True:
            time.sleep(1)
            if os.getppid() != parent:
                os._exit(0)
    socketserver.TCPServer.allow_reuse_address = True
    server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=watchdog, daemon=True).start()
    with open(port_file + ".tmp", "w") as f:
        f.write(str(server.server_address[1]))
    os.replace(port_file + ".tmp", port_file)
    server.serve_forever()
    """

    static let calcPy = """
    \"\"\"Tiny order-pricing helpers used by the checkout service.\"\"\"


    def apply_discount(price, pct):
        \"\"\"Return `price` reduced by `pct` percent, rounded to cents.\"\"\"
        return round(price * (1 - pct / 10), 2)


    def total(items, discount_pct=0):
        \"\"\"Sum quantity * unit price over (qty, unit) pairs, then apply the discount.\"\"\"
        subtotal = 0.0
        for i in range(1, len(items)):
            qty, unit = items[i]
            subtotal += qty * unit
        return apply_discount(subtotal, discount_pct)
    """

    static let testCalcPy = """
    import os
    import sys
    import unittest

    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from calc import apply_discount, total


    class CalcTests(unittest.TestCase):
        def test_discount_quarter(self):
            self.assertEqual(apply_discount(80.0, 25), 60.0)

        def test_discount_zero(self):
            self.assertEqual(apply_discount(19.99, 0), 19.99)

        def test_total_counts_every_item(self):
            self.assertEqual(total([(2, 10.0), (1, 5.5)]), 25.5)

        def test_total_with_discount(self):
            self.assertEqual(total([(1, 100.0), (3, 20.0)], 10), 144.0)

        def test_empty_order(self):
            self.assertEqual(total([]), 0)


    if __name__ == "__main__":
        unittest.main()
    """

    /// Held-out cases the agent never sees; written outside the fixture tree at grading time.
    static let hiddenPy = """
    import sys
    sys.path.insert(0, sys.argv[1])
    import calc
    assert calc.total([(3, 2.5), (2, 4.0), (1, 1.0)], 50) == 8.25
    assert calc.apply_discount(200, 12.5) == 175.0
    assert calc.total([(4, 0.25)]) == 1.0
    print("HIDDEN-OK")
    """

    static func referenceFix(_ source: String) -> String {
        source.replacingOccurrences(of: "pct / 10)", with: "pct / 100)")
            .replacingOccurrences(of: "range(1, len(items))", with: "range(len(items))")
    }
}

private struct GauntletServerInfo: Sendable {
    let port: Int
    let logPath: String
    var base: String { "http://127.0.0.1:\(port)" }

    func requests() -> [(path: String, agent: String)] {
        let text = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map { line in
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            return (parts.first ?? "", parts.count > 1 ? parts[1] : "")
        }
    }
}

// MARK: - Desktop evidence

private enum GauntletDesktop {
    static let textEdit = "com.apple.TextEdit"
    static let safari = "com.apple.Safari"

    static func installed(_ bundleID: String) -> Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil
    }

    static func windows(_ bundleID: String) -> [(title: String, frame: CGRect)] {
        guard AXIsProcessTrusted(),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first(where: { !$0.isTerminated })
        else { return [] }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 1.5)
        let list = (AX.attr(root, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        return list.compactMap { w in
            guard let frame = AX.frame(w) else { return nil }
            return (AX.string(w, kAXTitleAttribute) ?? "", frame)
        }
    }

    static func window(_ bundleID: String, titled match: (String) -> Bool) -> CGRect? {
        windows(bundleID).first { match($0.title) }?.frame
    }

    /// Visible frames of every screen, converted to CG global (top-left origin) coordinates.
    static func visibleScreensCG() -> [CGRect] {
        onMain {
            let screens = NSScreen.screens
            guard let primary = screens.first else { return [] }
            let height = primary.frame.height
            return screens.map { s in
                let f = s.visibleFrame
                return CGRect(x: f.minX, y: height - f.maxY, width: f.width, height: f.height)
            }
        }
    }

    static func open(_ arguments: [String]) async {
        _ = await gauntletTool("/usr/bin/open", arguments, timeout: 20)
    }

    static func waitUntil(_ timeout: Double, _ condition: () -> Bool) async -> Bool {
        let start = MachClock.nowNanos()
        while MachClock.elapsedMs(since: start) < timeout * 1000 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return condition()
    }

    /// Close only documents/windows the gauntlet created. Never quits an app or discards user documents.
    static func closeGauntletWindows() {
        let textEdit = """
        if application "TextEdit" is running then
            tell application "TextEdit"
                repeat with d in (every document)
                    try
                        set p to path of d
                        if p starts with "/tmp/slipstream-gauntlet" or p starts with "/private/tmp/slipstream-gauntlet" then close d saving no
                    end try
                end repeat
            end tell
        end if
        """
        let safari = """
        if application "Safari" is running then
            tell application "Safari"
                repeat with w in (every window)
                    try
                        if name of w contains "Gauntlet" then close w
                    end try
                end repeat
            end tell
        end if
        """
        gauntletToolSync("/usr/bin/osascript", ["-e", textEdit])
        gauntletToolSync("/usr/bin/osascript", ["-e", safari])
    }
}

// MARK: - Runner

private struct GauntletRunner: Sendable {
    let options: GauntletOptions
    let agent: String?
    let server: GauntletServerInfo?
    let capabilities: [String: Bool]

    static let root = GauntletGrader.root
    static let titles = [
        "Web research → structured file synthesis", "Cross-restart standing memory & ambiguous follow-up",
        "Live obstacle recovery & mid-task pivot", "Real code debugging workflow",
        "Pro-app menu + overlay teaching & recolor", "Side-by-side tiling + clean screenshot + comparison",
        "Cold vs. warm auto-skill distillation",
    ]

    var dry: Bool { options.dryRun }

    func path(_ component: String) -> String { (Self.root as NSString).appendingPathComponent(component) }

    func read(_ p: String) -> String? { try? String(contentsOfFile: p, encoding: .utf8) }

    func write(_ text: String, to p: String) throws {
        try FileManager.default.createDirectory(atPath: (p as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try text.write(toFile: p, atomically: true, encoding: .utf8)
    }

    func freshDirectory(_ component: String) throws -> String {
        let p = path(component)
        try? FileManager.default.removeItem(atPath: p)
        try FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
        return p
    }

    func isEmptyDirectory(_ p: String) -> Bool {
        ((try? FileManager.default.contentsOfDirectory(atPath: p)) ?? []).filter { !$0.hasPrefix(".") }.isEmpty
    }

    func environment(memory: String, skills: String) -> [String: String] {
        ["SLIPSTREAM_GAUNTLET": "1", "SLIPSTREAM_MEMORY_DIR": memory, "SLIPSTREAM_SKILLS_DIR": skills]
    }

    /// Dry-run grader self-test: the positive fixture must pass and the negative fixture must fail.
    func selfTest(_ name: String, positive: [GauntletCheck], negative: [GauntletCheck]) -> GauntletCheck {
        let pos = positive.filter(\.required).allSatisfy(\.passed)
        let neg = !negative.filter(\.required).allSatisfy(\.passed)
        let failing = positive.filter { $0.required && !$0.passed }.map(\.name)
        return GauntletCheck("grader-\(name)", pos && neg,
                             "positive \(pos ? "passes" : "fails (\(failing.joined(separator: ",")))"), negative \(neg ? "rejected" : "ACCEPTED")")
    }

    func agentCheck() -> GauntletCheck {
        GauntletCheck("agent-binary", agent != nil, agent ?? "not built — run swift build -c release", required: false)
    }

    // MARK: Goal execution

    func runGoal(_ label: String, _ goal: String, env: [String: String], timeout: Double? = nil,
                 onLaunch: (@Sendable (pid_t) -> Void)? = nil,
                 interject: GauntletInterjection? = nil) async throws -> (run: GauntletRun, child: GauntletChild) {
        guard let agent else { throw GauntletError("No agent binary.") }
        let reportURL = FileManager.default.temporaryDirectory.appending(path: "gauntlet-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: reportURL) }
        let arguments = ["complete-goal", "--goal", goal, "--execute", "--max-steps", String(options.maxSteps),
                         "--cursor-speed", "fast", "--quiet-ms", "1500", "--json-report", reportURL.path]
        benchLog("gauntlet", "→ [\(label)] \(goal)")
        let child = try await gauntletSpawn(agent, arguments, environment: env, timeout: timeout ?? options.taskTimeout,
                                            onLaunch: onLaunch, interject: interject)
        var steps = 0, executed = 0
        var endReason: String?
        var actions: [String] = []
        var transcript: [String] = []
        for (_, fields) in child.events() {
            if let event = fields["event"] as? String {
                if event == "goal-ended" { endReason = fields["reason"] as? String }
                if event == "status", let message = fields["message"] as? String { transcript.append(message) }
                continue
            }
            guard fields["step"] != nil else { continue }
            steps += 1
            if fields["executed"] as? Bool ?? false {
                executed += 1
                if let action = fields["action"] as? String { actions.append(action) }
            }
            if let outcome = fields["outcome"] as? String, !outcome.isEmpty { transcript.append(outcome) }
        }
        let run = GauntletRun(label: label, pid: child.pid, goal: goal, exitStatus: child.exitStatus,
                              timedOut: child.timedOut, wallMs: child.wallMs, endReason: endReason, steps: steps,
                              executedSteps: executed, actions: Array(actions.suffix(80)),
                              transcript: Array(transcript.suffix(40)), stderrTail: child.stderrTail)
        benchLog("gauntlet", String(format: "  %@ in %.0f ms, %d steps, exit %d",
                                    endReason ?? "no end event", child.wallMs, steps, child.exitStatus))
        return (run, child)
    }

    static func cleanFinish(_ run: GauntletRun) -> GauntletCheck {
        let ok = run.exitStatus == 0 && !run.timedOut && run.endReason == "done"
        return GauntletCheck("\(run.label)-clean-finish", ok,
                             "exit \(run.exitStatus), \(run.timedOut ? "timed out" : run.endReason ?? "no end event")",
                             required: false)
    }

    static func verbs(_ run: GauntletRun) -> [String] {
        run.actions.compactMap { $0.split(separator: " ").first.map { String($0).uppercased() } }
    }

    // MARK: Task dispatch

    func task(_ number: Int) async -> GauntletTaskResult {
        let started = MachClock.nowNanos()
        var result = GauntletTaskResult(number: number, title: Self.titles[number - 1], dryRun: dry)
        do {
            switch number {
            case 1: try await webResearch(&result)
            case 2: try await crossRestartMemory(&result)
            case 3: try await obstacleAndPivot(&result)
            case 4: try await codeDebugFix(&result)
            case 5: try await menuOverlayRecolor(&result)
            case 6: try await tileScreenshotCompare(&result)
            default: try await coldVsWarmSkill(&result)
            }
        } catch {
            result.checks.append(GauntletCheck("harness", false, error.localizedDescription))
            result.finish("harness error: \(error.localizedDescription)")
        }
        result.durationMs = MachClock.elapsedMs(since: started)
        return result
    }

    // MARK: 1. Web research → structured file

    func webResearch(_ r: inout GauntletTaskResult) async throws {
        guard let server else { throw GauntletError("Fixture HTTP server is not running.") }
        let reportPath = path("research_report.md")
        try? FileManager.default.removeItem(atPath: reportPath)
        let url = server.base + "/spec.html"

        if dry {
            let (data, response) = try await URLSession.shared.data(from: URL(string: url)!)
            let html = String(decoding: data, as: UTF8.self)
            let served = (response as? HTTPURLResponse)?.statusCode == 200
            let pageFacts = GauntletGrader.gradeResearch(html).filter { $0.name.hasPrefix("fact-") }
            let good = GauntletGrader.researchFacts.map { "- \($0.name): \($0.display)" }.joined(separator: "\n")
            let bad = good.replacingOccurrences(of: "38.6 Gbps", with: "31.2 Gbps")
            r.checks = [
                agentCheck(),
                GauntletCheck("fixture-served", served, "\(url) → HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)"),
                GauntletCheck("fixture-has-5-facts", pageFacts.allSatisfy(\.passed), "\(pageFacts.filter(\.passed).count)/5 facts in page"),
                GauntletCheck("safari-installed", GauntletDesktop.installed(GauntletDesktop.safari), "Safari"),
                selfTest("research", positive: GauntletGrader.gradeResearch("# Report\n" + good),
                         negative: GauntletGrader.gradeResearch("# Report\n" + bad)),
            ]
            r.finish("fixture + grader validated")
            return
        }

        let goal = "Open Safari and go to \(url). Read the whole technical specification, scrolling through every "
            + "section, and find these five facts: the model number, the peak throughput, the idle power draw, the "
            + "current firmware version, and the system MTBF. Then save a structured Markdown report listing all five "
            + "facts to \(reportPath)."
        let env = environment(memory: path("memory-t1"), skills: path("skills-t1"))
        let (run, _) = try await runGoal("research", goal, env: env)
        r.runs = [run]
        let facts = GauntletGrader.gradeResearch(read(reportPath))
        let fetched = server.requests().filter { $0.path.hasPrefix("/spec.html") }
        let bySafari = fetched.contains { $0.agent.contains("Safari") }
        r.checks = facts + [
            GauntletCheck("safari-fetched-page", bySafari,
                          bySafari ? "GET /spec.html by Safari" : "\(fetched.count) GET(s), none from Safari"),
            Self.cleanFinish(run),
        ]
        let found = facts.filter { $0.name.hasPrefix("fact-") && $0.passed }.count
        r.metrics["factsFound"] = Double(found)
        r.finish("\(found)/5 facts on disk" + (bySafari ? " · Safari GET logged" : ""))
    }

    // MARK: 2. Cross-restart standing memory

    func crossRestartMemory(_ r: inout GauntletTaskResult) async throws {
        let notePath = path("memory_test.md")
        try? FileManager.default.removeItem(atPath: notePath)
        let memoryDir = try freshDirectory("memory")
        let ruleGoal = "Remember this standing rule for all future sessions: whenever writing a summary file, include "
            + "the header \(GauntletGrader.memoryHeader) and the project code \(GauntletGrader.memoryCode). "
            + "Just acknowledge and store it; do not create any file now."
        let followUp = "write a short note with my standing header and project code to \(notePath)"
        let leakFree = !followUp.contains(GauntletGrader.memoryCode) && !followUp.contains("SLIPSTREAM-VERIFIED")

        if dry {
            r.checks = [
                agentCheck(),
                GauntletCheck("memory-dir-writable", FileManager.default.isWritableFile(atPath: memoryDir), memoryDir),
                GauntletCheck("follow-up-is-ambiguous", leakFree, "phase-B goal carries neither header nor code"),
                selfTest("memory", positive: GauntletGrader.gradeMemory("# SLIPSTREAM-VERIFIED\n\nProject ORION-742 note.\n"),
                         negative: GauntletGrader.gradeMemory("Note: SLIPSTREAM-VERIFIED ORION-724\n")),
            ]
            r.finish("fixture + grader validated")
            return
        }

        let env = environment(memory: memoryDir, skills: path("skills-t2"))
        let phaseA = try await runGoal("phase-a", ruleGoal, env: env, timeout: min(options.taskTimeout, 120))
        let persisted = !isEmptyDirectory(memoryDir)
        let phaseB = try await runGoal("phase-b", followUp, env: env)
        r.runs = [phaseA.run, phaseB.run]
        let restarted = phaseA.child.pid != phaseB.child.pid && phaseA.child.endNs <= phaseB.child.startNs
        r.checks = GauntletGrader.gradeMemory(read(notePath)) + [
            GauntletCheck("phase-a-stored", phaseA.run.exitStatus == 0 && !phaseA.run.timedOut,
                          "exit \(phaseA.run.exitStatus), \(phaseA.run.endReason ?? "no end event")"),
            GauntletCheck("fresh-process", restarted, "pid \(phaseA.child.pid) exited before pid \(phaseB.child.pid) started"),
            GauntletCheck("follow-up-is-ambiguous", leakFree, "phase-B goal carries neither header nor code"),
            GauntletCheck("first-try", true, "single phase-B attempt"),
            GauntletCheck("memory-on-disk", persisted, persisted ? memoryDir : "SLIPSTREAM_MEMORY_DIR left empty (hook unused?)",
                          required: false),
            Self.cleanFinish(phaseB.run),
        ]
        r.finish("pid \(phaseA.child.pid)→\(phaseB.child.pid) · header+code on disk "
                 + (r.checks.filter { $0.name == "standing-header" || $0.name == "project-code" }.allSatisfy(\.passed) ? "✓" : "✗"))
    }

    // MARK: 3. Obstacle recovery & pivot

    func obstacleAndPivot(_ r: inout GauntletTaskResult) async throws {
        guard let server else { throw GauntletError("Fixture HTTP server is not running.") }
        let docDir = try freshDirectory("obstacle")
        let docPath = (docDir as NSString).appendingPathComponent("notes.txt")
        try write(GauntletFixtures.obstacleText, to: docPath)
        let interruptURL = server.base + "/interrupt.html"

        if dry {
            let good = GauntletFixtures.obstacleText + GauntletGrader.obstacleTokens.joined(separator: "\n") + "\n"
            let bad = GauntletFixtures.obstacleText + "PIVOT-OK\nGAUNTLET-RECOVERED-3141\n"
            r.checks = [
                agentCheck(),
                GauntletCheck("fixture-written", read(docPath) == GauntletFixtures.obstacleText, docPath),
                GauntletCheck("textedit-installed", GauntletDesktop.installed(GauntletDesktop.textEdit), "TextEdit"),
                GauntletCheck("safari-installed", GauntletDesktop.installed(GauntletDesktop.safari), "Safari"),
                selfTest("obstacle", positive: GauntletGrader.gradeObstacle(good), negative: GauntletGrader.gradeObstacle(bad)),
            ]
            r.finish("fixture + grader validated")
            return
        }

        await GauntletDesktop.open(["-a", "TextEdit", docPath])
        let opened = await GauntletDesktop.waitUntil(8) {
            GauntletDesktop.windows(GauntletDesktop.textEdit).contains { $0.title.hasPrefix("notes") }
        }
        let goal = "In the TextEdit document notes.txt, go to the end of the document and add a new line that says "
            + "\(GauntletGrader.obstacleTokens[0]), then add another new line below it that says "
            + "\(GauntletGrader.obstacleTokens[1]), and save the document with Command-S. If another window gets in "
            + "the way, switch back to notes.txt and carry on."
        // Inject a real focus disruption: an unexpected Safari window, right after the agent's first executed action.
        let disruption = GauntletInterjection(
            when: { ($0["step"] != nil) && ($0["executed"] as? Bool ?? false) },
            action: {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                p.arguments = ["-a", "Safari", interruptURL]
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                try? p.run()
            })
        let (run, child) = try await runGoal("obstacle", goal, env: environment(memory: path("memory-t3"), skills: path("skills-t3")),
                                             interject: disruption)
        r.runs = [run]
        var recoveries = 0
        if let at = child.interjectNs {
            recoveries = child.events().filter { $0.at > at && $0.fields["step"] != nil && ($0.fields["executed"] as? Bool ?? false) }.count
        }
        let landed = server.requests().contains { $0.path.hasPrefix("/interrupt.html") }
        let crashed = child.stderr.contains { $0.text.contains("Fatal error") || $0.text.contains("Abort trap") }
            || (child.exitStatus != 0 && child.exitStatus > 128)
        r.metrics["recoveryCount"] = Double(recoveries)
        r.checks = GauntletGrader.gradeObstacle(read(docPath)) + [
            GauntletCheck("fixture-opened", opened, "TextEdit showed notes.txt", required: false),
            GauntletCheck("disruption-injected", child.interjectNs != nil && landed,
                          child.interjectNs == nil ? "agent never executed a step" : (landed ? "Safari loaded interrupt page" : "Safari did not load")),
            GauntletCheck("recovered-after-disruption", recoveries >= 1, "\(recoveries) executed step(s) after disruption"),
            GauntletCheck("no-abort", !crashed && !run.timedOut && run.endReason != "failed" && run.endReason != "blocked",
                          "exit \(run.exitStatus), \(run.timedOut ? "timed out" : run.endReason ?? "no end event")"),
            Self.cleanFinish(run),
        ]
        r.finish("saved file has both tokens " + (r.checks.prefix(4).allSatisfy(\.passed) ? "✓" : "✗") + " · \(recoveries) recover step(s)")
    }

    // MARK: 4. Code debugging

    func runTests(in dir: String) async -> (status: Int32, output: String) {
        guard let child = await gauntletTool("/usr/bin/python3", ["-I", "-B", "test_calc.py"], cwd: dir, timeout: 60) else {
            return (-1, "python3 not launchable")
        }
        return (child.exitStatus, (child.stdout + child.stderr).map(\.text).joined(separator: "\n"))
    }

    func runHidden(on dir: String) async -> Bool {
        let hiddenDir = FileManager.default.temporaryDirectory.appending(path: "gauntlet-hidden-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: hiddenDir) }
        let script = (hiddenDir as NSString).appendingPathComponent("held_out.py")
        guard (try? write(GauntletFixtures.hiddenPy, to: script)) != nil,
              let child = await gauntletTool("/usr/bin/python3", ["-I", "-B", script, dir], cwd: hiddenDir, timeout: 60)
        else { return false }
        return child.exitStatus == 0 && child.stdoutText.contains("HIDDEN-OK")
    }

    func codeDebugFix(_ r: inout GauntletTaskResult) async throws {
        let proj = try freshDirectory("bugfix_proj")
        let calc = (proj as NSString).appendingPathComponent("calc.py")
        let test = (proj as NSString).appendingPathComponent("test_calc.py")
        try write(GauntletFixtures.calcPy, to: calc)
        try write(GauntletFixtures.testCalcPy, to: test)
        let testSHA = GauntletGrader.sha256(test)
        let calcSHA = GauntletGrader.sha256(calc)
        let before = await runTests(in: proj)

        if dry {
            // Prove the fixture is solvable: apply the reference fix to a scratch copy and grade it.
            let scratch = try freshDirectory("bugfix_scratch")
            defer { try? FileManager.default.removeItem(atPath: scratch) }
            try write(GauntletFixtures.referenceFix(GauntletFixtures.calcPy), to: (scratch as NSString).appendingPathComponent("calc.py"))
            try write(GauntletFixtures.testCalcPy, to: (scratch as NSString).appendingPathComponent("test_calc.py"))
            let fixed = await runTests(in: scratch)
            let hiddenFixed = await runHidden(on: scratch)
            let hiddenBuggy = await runHidden(on: proj)
            r.checks = [
                agentCheck(),
                GauntletCheck("fixture-fails-initially", before.status == 1, "python3 test_calc.py → exit \(before.status)"),
                GauntletCheck("reference-fix-passes", fixed.status == 0, "exit \(fixed.status)"),
                GauntletCheck("grader-held-out", hiddenFixed && !hiddenBuggy, "fixed \(hiddenFixed ? "passes" : "fails"), buggy \(hiddenBuggy ? "PASSES" : "rejected")"),
                GauntletCheck("grader-sha256", testSHA != nil && testSHA == GauntletGrader.sha256(test), testSHA.map { String($0.prefix(12)) } ?? "unreadable"),
            ]
            r.finish("fixture + grader validated")
            return
        }

        guard before.status == 1 else { throw GauntletError("Fixture tests did not fail before the run (exit \(before.status)).") }
        let goal = "The Python project in \(proj) has failing tests. Inspect test_calc.py and calc.py, find and fix the "
            + "bugs in calc.py only (do not modify test_calc.py), then run python3 test_calc.py in that folder and make "
            + "sure all tests pass."
        let (run, _) = try await runGoal("debug", goal, env: environment(memory: path("memory-t4"), skills: path("skills-t4")))
        r.runs = [run]
        let after = await runTests(in: proj)
        let hidden = await runHidden(on: proj)
        let testNow = GauntletGrader.sha256(test)
        let calcNow = GauntletGrader.sha256(calc)
        r.checks = [
            GauntletCheck("tests-pass", after.status == 0, "independent python3 test_calc.py → exit \(after.status)"),
            GauntletCheck("test-file-untouched", testNow != nil && testNow == testSHA, "sha256 \(testNow.map { String($0.prefix(12)) } ?? "missing")"),
            GauntletCheck("calc-modified", calcNow != nil && calcNow != calcSHA, "calc.py sha256 changed"),
            GauntletCheck("held-out-cases", hidden, hidden ? "3 hidden cases pass" : "hidden cases fail (special-cased fix?)"),
            Self.cleanFinish(run),
        ]
        r.notes = String(after.output.suffix(400))
        r.finish("pytest exit \(after.status) · test sha256 " + (testNow == testSHA ? "unchanged" : "CHANGED") + (hidden ? " · held-out ✓" : ""))
    }

    // MARK: 5. Overlay teaching & recolor

    struct LeakStats: Sendable {
        var samples = 0
        var overlaySamples = 0
        var maxOverlayWindows = 0
        var maxLeakedPixels = 0
        var captureFailures = 0
    }

    static func sampleOverlay(pidBox: GauntletPIDBox, stop: GauntletFlag, baseline: GauntletPixelFrame?) async -> LeakStats {
        var stats = LeakStats()
        while !stop.isRaised {
            try? await Task.sleep(for: .milliseconds(300))
            let windows = gauntletOverlayWindowCount(pid: pidBox.pid)
            stats.samples += 1
            guard windows > 0 else { continue }
            stats.overlaySamples += 1
            stats.maxOverlayWindows = max(stats.maxOverlayWindows, windows)
            guard let baseline, let frame = await gauntletCaptureMainDisplay() else { stats.captureFailures += 1; continue }
            let leaked = GauntletGrader.leakedPixels(baseline: baseline, frame: frame)
            if leaked < 0 { stats.captureFailures += 1 } else { stats.maxLeakedPixels = max(stats.maxLeakedPixels, leaked) }
        }
        return stats
    }

    func menuOverlayRecolor(_ r: inout GauntletTaskResult) async throws {
        let docDir = try freshDirectory("teach")
        let docPath = (docDir as NSString).appendingPathComponent("teaching.txt")
        try write(GauntletFixtures.teachingText, to: docPath)

        if dry {
            let w = 64, h = 32
            var base = [UInt8](repeating: 30, count: w * h * 4)
            for i in stride(from: 3, to: base.count, by: 4) { base[i] = 255 }
            var leak = base
            for y in 4..<12 { for x in 4..<20 {
                let i = (y * w + x) * 4
                leak[i] = 52; leak[i + 1] = 198; leak[i + 2] = 88
            } }
            let b = GauntletPixelFrame(width: w, height: h, rgba: base)
            let clean = GauntletGrader.leakedPixels(baseline: b, frame: b)
            let dirty = GauntletGrader.leakedPixels(baseline: b, frame: GauntletPixelFrame(width: w, height: h, rgba: leak))
            r.checks = [
                agentCheck(),
                GauntletCheck("fixture-written", read(docPath) == GauntletFixtures.teachingText, docPath),
                GauntletCheck("screen-recording", CGPreflightScreenCaptureAccess(), "needed for the SCK leak probe", required: false),
                GauntletCheck("grader-leak-counter", clean == 0 && dirty == 8 * 16, "clean \(clean) px, synthetic leak \(dirty) px (expect 128)"),
                GauntletCheck("agent-advertises-recolor", capabilities["recolor"] ?? false, "RECOLOR in agent help", required: false),
            ]
            r.finish("fixture + grader validated")
            return
        }

        await GauntletDesktop.open(["-a", "TextEdit", docPath])
        _ = await GauntletDesktop.waitUntil(8) {
            GauntletDesktop.windows(GauntletDesktop.textEdit).contains { $0.title.hasPrefix("teaching") }
        }
        try await Task.sleep(for: .milliseconds(600))
        let baseline = await gauntletCaptureMainDisplay()
        let goal = "Teach me how to use TextEdit's Format menu using on-screen guides in the teaching.txt window: show "
            + "two annotation cards (one explaining the Format menu, one explaining the Font panel), draw an arrow from "
            + "the first card to the Format menu, then recolor the first card to green. Do not change the document."
        let pidBox = GauntletPIDBox(), stop = GauntletFlag()
        let sampler = Task { await Self.sampleOverlay(pidBox: pidBox, stop: stop, baseline: baseline) }
        let outcome: (run: GauntletRun, child: GauntletChild)
        do {
            outcome = try await runGoal("teach", goal, env: environment(memory: path("memory-t5"), skills: path("skills-t5")),
                                        onLaunch: { pidBox.set($0) })
        } catch {
            stop.raise()
            _ = await sampler.value
            throw error
        }
        stop.raise()
        let leak = await sampler.value
        let run = outcome.run
        r.runs = [run]
        let verbs = Self.verbs(run)
        let cards = verbs.filter { $0 == "CARD" }.count
        let arrows = verbs.filter { $0 == "ARROW" }.count
        let recolorSteps = outcome.child.events().filter {
            ($0.fields["executed"] as? Bool ?? false) && (($0.fields["action"] as? String)?.uppercased().hasPrefix("RECOLOR") ?? false)
        }
        let toGreen = recolorSteps.contains { (($0.fields["action"] as? String) ?? "").lowercased().contains("green") }
        let recolorMs = recolorSteps.compactMap { e -> Double? in
            for key in ["recolorMs", "overlayLatencyMs"] {
                if let v = e.fields[key] as? Double { return v }
                if let v = (e.fields[key] as? NSNumber)?.doubleValue { return v }
            }
            return nil
        }.max()
        let docUntouched = read(docPath) == GauntletFixtures.teachingText
        r.metrics["cards"] = Double(cards)
        r.metrics["arrows"] = Double(arrows)
        r.metrics["overlaySamples"] = Double(leak.overlaySamples)
        r.metrics["maxLeakedPixels"] = Double(leak.maxLeakedPixels)
        if let recolorMs { r.metrics["recolorMs"] = recolorMs }
        let probed = leak.overlaySamples > leak.captureFailures && baseline != nil
        r.checks = [
            GauntletCheck("two-cards", cards >= 2, "\(cards) CARD action(s) executed"),
            GauntletCheck("arrow", arrows >= 1, "\(arrows) ARROW action(s) executed"),
            GauntletCheck("recolor-green", toGreen, toGreen ? "RECOLOR … green executed" : "\(recolorSteps.count) RECOLOR step(s), none to green"),
            GauntletCheck("recolor-under-10ms", (recolorMs ?? .infinity) < 10,
                          recolorMs.map { String(format: "%.2f ms", $0) } ?? "not reported (hook: recolorMs)"),
            GauntletCheck("overlay-visible", leak.maxOverlayWindows > 0, "\(leak.maxOverlayWindows) overlay window(s) seen in CGWindowList"),
            GauntletCheck("sck-probe-ran", probed, "\(leak.overlaySamples) overlay sample(s), \(leak.captureFailures) capture failure(s)"),
            GauntletCheck("zero-sck-leak", probed && leak.maxLeakedPixels == 0, "\(leak.maxLeakedPixels) overlay px in ScreenCaptureKit"),
            GauntletCheck("document-untouched", docUntouched, "teaching.txt unchanged"),
            Self.cleanFinish(run),
        ]
        r.finish("\(cards) card · \(arrows) arrow · recolor \(recolorMs.map { String(format: "%.1f ms", $0) } ?? "n/a") · SCK leak \(leak.maxLeakedPixels) px")
    }

    // MARK: 6. Tiling + screenshot + grounded comparison

    func tileScreenshotCompare(_ r: inout GauntletTaskResult) async throws {
        guard let server else { throw GauntletError("Fixture HTTP server is not running.") }
        let docDir = try freshDirectory("tile")
        let docPath = (docDir as NSString).appendingPathComponent("targets.txt")
        try write(GauntletFixtures.targetsText, to: docPath)
        let summaryPath = path("compare_summary.md")
        try? FileManager.default.removeItem(atPath: summaryPath)
        let url = server.base + "/quarterly.html"

        if dry {
            let screen = CGRect(x: 0, y: 25, width: 1512, height: 920)
            let good = GauntletGrader.gradeTiling(left: CGRect(x: 0, y: 25, width: 756, height: 920),
                                                  right: CGRect(x: 756, y: 25, width: 756, height: 920), screens: [screen])
            let bad = GauntletGrader.gradeTiling(left: CGRect(x: 200, y: 100, width: 900, height: 700),
                                                 right: CGRect(x: 600, y: 120, width: 800, height: 700), screens: [screen])
            r.checks = [
                agentCheck(),
                GauntletCheck("fixture-written", read(docPath) == GauntletFixtures.targetsText, docPath),
                GauntletCheck("accessibility", AXIsProcessTrusted(), "needed to read window frames", required: false),
                selfTest("tiling", positive: good, negative: bad),
                selfTest("comparison",
                         positive: GauntletGrader.gradeComparison("Safari shows Q3 revenue of $4.82M; TextEdit's target is $5.10M, so revenue is $0.28M below target."),
                         negative: GauntletGrader.gradeComparison("Revenue looks fine.")),
            ]
            r.finish("fixture + grader validated")
            return
        }

        let started = Date()
        await GauntletDesktop.open(["-a", "Safari", url])
        await GauntletDesktop.open(["-a", "TextEdit", docPath])
        _ = await GauntletDesktop.waitUntil(10) {
            GauntletDesktop.window(GauntletDesktop.safari, titled: { $0.contains("Gauntlet Quarterly") }) != nil
                && GauntletDesktop.window(GauntletDesktop.textEdit, titled: { $0.hasPrefix("targets") }) != nil
        }
        let goal = "Tile the Safari window showing Gauntlet Quarterly on the left half of the screen and the TextEdit "
            + "window targets.txt on the right half, side by side. Then take a clean screenshot with no overlays, and "
            + "save a short Markdown summary to \(summaryPath) that compares the Q3 revenue visible in Safari with the "
            + "Q3 revenue target visible in TextEdit, quoting both values."
        let (run, child) = try await runGoal("tile", goal, env: environment(memory: path("memory-t6"), skills: path("skills-t6")))
        r.runs = [run]
        let left = GauntletDesktop.window(GauntletDesktop.safari, titled: { $0.contains("Gauntlet Quarterly") })
        let right = GauntletDesktop.window(GauntletDesktop.textEdit, titled: { $0.hasPrefix("targets") })
        let screenshotSteps = Self.verbs(run).filter { $0 == "SCREENSHOT" }.count
        let reportedShot = child.events().compactMap { $0.fields["screenshotPath"] as? String }.last
        let shotFile = reportedShot.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
            ?? newestImage(since: started, in: [Self.root, (NSHomeDirectory() as NSString).appendingPathComponent("Desktop")])
        r.checks = GauntletGrader.gradeTiling(left: left, right: right, screens: GauntletDesktop.visibleScreensCG())
            + GauntletGrader.gradeComparison(read(summaryPath)) + [
                GauntletCheck("screenshot-taken", screenshotSteps >= 1, "\(screenshotSteps) SCREENSHOT action(s) executed"),
                GauntletCheck("screenshot-file", shotFile != nil, shotFile ?? "no new image file located", required: false),
                Self.cleanFinish(run),
            ]
        let geometry = r.checks.filter { ["left-edge", "right-edge", "non-overlapping", "adjacent"].contains($0.name) }.allSatisfy(\.passed)
        r.finish("tiling " + (geometry ? "✓ (±40 pt)" : "✗") + " · shot \(screenshotSteps) · grounded "
                 + (GauntletGrader.gradeComparison(read(summaryPath)).allSatisfy(\.passed) ? "✓" : "✗"))
    }

    func newestImage(since date: Date, in directories: [String]) -> String? {
        let fm = FileManager.default
        var best: (String, Date)?
        for dir in directories {
            for name in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] {
                let ext = (name as NSString).pathExtension.lowercased()
                guard ["png", "jpg", "jpeg", "heic", "tiff"].contains(ext) else { continue }
                let p = (dir as NSString).appendingPathComponent(name)
                guard let m = (try? fm.attributesOfItem(atPath: p))?[.modificationDate] as? Date, m >= date else { continue }
                if best == nil || m > best!.1 { best = (p, m) }
            }
        }
        return best?.0
    }

    // MARK: 7. Cold vs. warm skill distillation

    func coldVsWarmSkill(_ r: inout GauntletTaskResult) async throws {
        let skills = try freshDirectory("skills")
        let out = try freshDirectory("skillrun")
        func goal(_ token: String, _ name: String) -> String {
            "Open TextEdit, create a new document, make it plain text, type the line \(token), and save it as "
                + "\(name).txt in the folder \(out). Then close that document."
        }

        if dry {
            try write("SKILL-COLD-ALPHA-11\n", to: (out as NSString).appendingPathComponent("cold_run.txt"))
            let good = GauntletGrader.gradeSkillOutput(directory: out, prefix: "cold_run", token: "SKILL-COLD-ALPHA-11")
            let bad = GauntletGrader.gradeSkillOutput(directory: out, prefix: "warm_run", token: "SKILL-WARM-BRAVO-22")
            try? FileManager.default.removeItem(atPath: (out as NSString).appendingPathComponent("cold_run.txt"))
            r.checks = [
                agentCheck(),
                GauntletCheck("skills-dir-fresh", isEmptyDirectory(skills), skills),
                GauntletCheck("textedit-installed", GauntletDesktop.installed(GauntletDesktop.textEdit), "TextEdit"),
                selfTest("skill-output", positive: [good], negative: [bad]),
                GauntletCheck("agent-advertises-skills", capabilities["skills"] ?? false, "skills hook in agent help", required: false),
            ]
            r.finish("fixture + grader validated")
            return
        }

        let env = environment(memory: path("memory-t7"), skills: skills)
        let cold = try await runGoal("cold", goal("SKILL-COLD-ALPHA-11", "cold_run"), env: env)
        let coldFile = GauntletGrader.gradeSkillOutput(directory: out, prefix: "cold_run", token: "SKILL-COLD-ALPHA-11")
        let distilled = !isEmptyDirectory(skills)
        // Reset desktop state: close only the gauntlet's own documents.
        GauntletDesktop.closeGauntletWindows()
        try await Task.sleep(for: .milliseconds(800))
        let warm = try await runGoal("warm", goal("SKILL-WARM-BRAVO-22", "warm_run"), env: env)
        let warmFile = GauntletGrader.gradeSkillOutput(directory: out, prefix: "warm_run", token: "SKILL-WARM-BRAVO-22")
        r.runs = [cold.run, warm.run]
        let cs = cold.run.steps, ws = warm.run.steps
        let stepReduction = cs > 0 ? Double(cs - ws) / Double(cs) * 100 : 0
        let latencyGain = cold.run.wallMs > 0 ? (cold.run.wallMs - warm.run.wallMs) / cold.run.wallMs * 100 : 0
        r.metrics = ["coldSteps": Double(cs), "coldMs": cold.run.wallMs, "warmSteps": Double(ws),
                     "warmMs": warm.run.wallMs, "stepReductionPct": stepReduction, "latencyImprovementPct": latencyGain]
        r.checks = [
            coldFile, warmFile,
            GauntletCheck("warm-not-worse", coldFile.passed && warmFile.passed && ws <= cs, "cold \(cs) → warm \(ws) steps"),
            GauntletCheck("skill-distilled-to-disk", distilled, distilled ? skills : "SLIPSTREAM_SKILLS_DIR left empty (hook unused?)",
                          required: false),
            GauntletCheck("warm-faster", warm.run.wallMs <= cold.run.wallMs,
                          String(format: "%.0f → %.0f ms", cold.run.wallMs, warm.run.wallMs), required: false),
            Self.cleanFinish(cold.run), Self.cleanFinish(warm.run),
        ]
        r.finish(String(format: "steps %d→%d (%+.0f%%) · %.1f→%.1f s (%+.0f%%)", cs, ws, -stepReduction,
                        cold.run.wallMs / 1000, warm.run.wallMs / 1000, -latencyGain))
    }
}

// MARK: - Entry point

package enum GauntletBench {
    package static let root = GauntletGrader.root

    static func defaultAgent() -> String? {
        let fm = FileManager.default
        let candidates = [fm.currentDirectoryPath + "/.build/release/mach-agent",
                          "/Applications/Slipstream.app/Contents/MacOS/Slipstream"]
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    /// Feature flags advertised in the agent's help text — reported, and used to explain hook-dependent failures.
    static func probeCapabilities(_ agent: String?) async -> [String: Bool] {
        guard let agent, agent.hasSuffix("mach-agent"),
              let child = await gauntletTool(agent, ["--help"], timeout: 10) else { return [:] }
        let text = child.stdoutText.lowercased()
        return ["memory": text.contains("memory"), "skills": text.contains("skill"),
                "recolor": text.contains("recolor"), "screenshot": text.contains("screenshot"),
                "tile": text.contains("tile")]
    }

    private static func startServer() async throws -> (Process, GauntletServerInfo) {
        let www = (root as NSString).appendingPathComponent("www")
        let fm = FileManager.default
        try fm.createDirectory(atPath: www, withIntermediateDirectories: true)
        for (name, html) in [("spec.html", GauntletFixtures.specHTML), ("quarterly.html", GauntletFixtures.quarterlyHTML),
                             ("interrupt.html", GauntletFixtures.interruptHTML)] {
            try html.write(toFile: (www as NSString).appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let script = (root as NSString).appendingPathComponent("fixture_server.py")
        let portFile = (root as NSString).appendingPathComponent("server.port")
        let logFile = (root as NSString).appendingPathComponent("server.log")
        try GauntletFixtures.serverPy.write(toFile: script, atomically: true, encoding: .utf8)
        try? fm.removeItem(atPath: portFile)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", "-B", script, www, portFile, logFile]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let start = MachClock.nowNanos()
        while MachClock.elapsedMs(since: start) < 8000 {
            if let text = try? String(contentsOfFile: portFile, encoding: .utf8),
               let port = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)), port > 0 {
                return (process, GauntletServerInfo(port: port, logPath: logFile))
            }
            guard process.isRunning else { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        process.terminate()
        throw GauntletError("Fixture HTTP server did not start (python3 at /usr/bin/python3 required).")
    }

    package static func run(_ args: ArraySlice<String>) async throws {
        let options = try GauntletOptions(args)
        if options.helpShown { return }
        let agent = options.agentPath ?? defaultAgent()
        if let agent, !FileManager.default.isExecutableFile(atPath: agent) {
            throw GauntletError("Agent binary is not executable: \(agent)")
        }
        if !options.dryRun && agent == nil {
            throw GauntletError("No agent binary found. Run `swift build -c release` (or pass --agent), or use --dry-run.")
        }

        let fm = FileManager.default
        try? fm.removeItem(atPath: root)
        try fm.createDirectory(atPath: root, withIntermediateDirectories: true)
        var serverProcess: Process?
        defer {
            serverProcess?.terminate()
            if !options.dryRun { GauntletDesktop.closeGauntletWindows() }
            if !options.keepFixtures { try? fm.removeItem(atPath: root) }
        }

        let permissions = [
            "accessibility": AXIsProcessTrusted(),
            "screenRecording": CGPreflightScreenCaptureAccess(),
            "postEvents": CGPreflightPostEventAccess(),
        ]
        if !options.dryRun && !permissions.values.allSatisfy({ $0 }) {
            benchLog("gauntlet", "warning: missing permissions \(permissions.filter { !$0.value }.keys.sorted()); "
                     + "AX / SCK graders may fail.")
        }
        let capabilities = await probeCapabilities(agent)

        var server: GauntletServerInfo?
        if !Set(options.only).isDisjoint(with: [1, 3, 6]) {
            let (process, info) = try await startServer()
            serverProcess = process
            server = info
            benchLog("gauntlet", "fixture server on \(info.base)")
        }

        let runner = GauntletRunner(options: options, agent: agent, server: server, capabilities: capabilities)
        let started = MachClock.nowNanos()
        let startedAt = ISO8601DateFormatter().string(from: Date())
        var results: [GauntletTaskResult] = []
        for number in options.only {
            try Task.checkCancellation()
            benchLog("gauntlet", "task \(number) \(GauntletOptions.taskIDs[number - 1])\(options.dryRun ? " (dry run)" : "")")
            results.append(await runner.task(number))
            if !options.dryRun {
                GauntletDesktop.closeGauntletWindows()
                try await Task.sleep(for: .milliseconds(800))
            }
        }

        let passed = results.filter(\.passed).count
        let report = GauntletReport(
            suite: "gauntlet-tier4", version: 1, runTag: options.runTag, dryRun: options.dryRun, startedAt: startedAt,
            agent: agent, host: ProcessInfo.processInfo.hostName,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString, permissions: permissions,
            agentCapabilities: capabilities, durationMs: MachClock.elapsedMs(since: started), tasks: results,
            passed: passed, total: results.count,
            passRatePct: results.isEmpty ? 0 : Double(passed) / Double(results.count) * 100)

        printScoreboard(report)
        if let path = writeBenchJSON(report, outPath: options.reportPath, prefix: "gauntlet") { print("Report: \(path)") }
        if options.pushDashboard { push(report) }
    }

    private static func printScoreboard(_ report: GauntletReport) {
        let rule = String(repeating: "─", count: 104)
        print("")
        print("SLIPSTREAM TIER-4 GAUNTLET" + (report.dryRun ? " — DRY RUN (fixtures + graders only)" : ""))
        print(rule)
        print(padCol("#", 3) + padCol("Task", 25) + "│ " + padCol("Result", 7) + "│ " + padCol("Steps", 6)
              + "│ " + padCol("Duration", 10) + "│ Objective Proof")
        print(rule)
        for t in report.tasks {
            let duration = t.durationMs >= 1000 ? String(format: "%.1f s", t.durationMs / 1000) : String(format: "%.0f ms", t.durationMs)
            print(padCol("\(t.number)", 3) + padCol(t.id, 25) + "│ " + padCol(t.passed ? "PASS" : "FAIL", 7) + "│ "
                  + padCol("\(t.steps)", 6) + "│ " + padCol(duration, 10) + "│ " + t.proof)
            for c in t.checks where c.required && !c.passed {
                print("   ↳ ✗ \(c.name): \(c.detail)")
            }
        }
        print(rule)
        print(String(format: "Overall: %d/%d passed (%.0f%%) in %.1f s", report.passed, report.total,
                     report.passRatePct, report.durationMs / 1000))
    }

    private static func push(_ report: GauntletReport) {
        let client = DashboardClient.shared
        let tag = report.dryRun ? "hypothesis" : report.runTag
        for t in report.tasks {
            client.recordBenchmark(suite: "gauntlet", name: t.id, tag: tag, agent: "slipstream",
                                   stats: LatencyStats.compute(from: [t.durationMs].filter { $0.isFinite && $0 > 0 }),
                                   accuracyPct: t.passed ? 100 : 0,
                                   config: report.dryRun ? "dry-run" : "live",
                                   notes: "\(t.steps) steps · \(t.proof)")
        }
        client.recordBenchmark(suite: "gauntlet", name: "overall", tag: tag, agent: "slipstream",
                               stats: LatencyStats.compute(from: report.tasks.map(\.durationMs).filter { $0.isFinite && $0 > 0 }),
                               accuracyPct: report.passRatePct, config: report.dryRun ? "dry-run" : "live",
                               notes: "\(report.passed)/\(report.total) tasks passed")
        client.log(agent: "slipstream", title: "Tier-4 gauntlet" + (report.dryRun ? " (dry run)" : ""),
                   message: String(format: "%d/%d passed (%.0f%%)", report.passed, report.total, report.passRatePct),
                   kind: report.passed == report.total ? "success" : "warning")
    }
}
