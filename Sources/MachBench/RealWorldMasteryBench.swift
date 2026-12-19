// RealWorldMasteryBench.swift — 9-Domain Real-World Mastery Benchmark & UX Smoothness Suite.
//
// Six everyday mastery tasks (website building, presentation design, batch file organisation,
// multi-page web research, on-screen visual analysis and email preparation) are driven through the
// real signed agent binary (`.build/release/mach-agent complete-goal …` or the Slipstream.app
// executable) as a child process. A seventh task measures UX smoothness in-process: curved cursor
// glide frame pacing, warm overlay recolor latency, Metal change-detection latency and
// ScreenCaptureKit isolation of a capture-excluded window.
//
// Every task is graded from objective ground truth — files on disk, sha256 multisets, an HTTP access
// log, timing samples and ScreenCaptureKit pixels — never from the agent's narration alone.
//
// Hygiene: every fixture lives under /tmp/slipstream-realworld-bench (plus per-run scratch directories
// named /tmp/slipstream-realworld-bench-<tag>-<pid>). All of them are removed in `defer` and on
// SIGINT/SIGTERM unless --keep-fixtures is passed, and removal is verified before the report is written.

import AppKit
import ApplicationServices
import CryptoKit
import Darwin
import Foundation
import MachShared
import Metal
import QuartzCore
import ScreenCaptureKit
import Synchronization

// MARK: - Options

struct RealWorldOptions: Sendable {
    static let taskIDs = ["website-build", "presentation-deck", "organize-files", "web-search-read",
                          "screen-video-analyze", "email-draft-prep", "ux-smoothness"]

    var only: [Int] = Array(1...7)
    var agentPath: String?
    var pushDashboard = false
    var reportPath: String?
    var dryRun = false
    var keepFixtures = false
    var taskTimeout: Double = 420
    var maxSteps = 60
    var runTag = "measured"
    var helpShown = false

    init(_ args: ArraySlice<String>) throws {
        var rest = args
        while let option = rest.popFirst() {
            func value() throws -> String {
                guard let v = rest.popFirst(), !v.hasPrefix("--"),
                      !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw RealWorldError("Missing value for \(option).")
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
                    else { throw RealWorldError("Unknown real-world task '\(t)'. Use 1…7 or \(Self.taskIDs.joined(separator: ",")).") }
                }
                guard !picked.isEmpty else { throw RealWorldError("--only needs at least one task.") }
                only = Array(Set(picked)).sorted()
            case "--agent": agentPath = (try value() as NSString).expandingTildeInPath
            case "--push-dashboard": pushDashboard = true
            case "--report", "--out": reportPath = try value()
            case "--dry-run": dryRun = true
            case "--keep-fixtures": keepFixtures = true
            case "--task-timeout":
                guard let s = Double(try value()), s.isFinite, s > 0 else {
                    throw RealWorldError("--task-timeout must be a positive number of seconds.")
                }
                taskTimeout = s
            case "--max-steps":
                guard let n = Int(try value()), n > 0 else { throw RealWorldError("--max-steps must be a positive integer.") }
                maxSteps = n
            case "--run-tag":
                let tag = try value()
                guard tag == "measured" || tag == "hypothesis" else {
                    throw RealWorldError("--run-tag must be measured or hypothesis.")
                }
                runTag = tag
            case "-h", "--help":
                print(Self.usage)
                helpShown = true
                return
            default: throw RealWorldError("Unknown real-world option \(option).")
            }
        }
    }

    static let usage = """
    REAL-WORLD MASTERY OPTIONS (6 everyday tasks + UX smoothness verifier)
      --only <list>            tasks by number (1…7) or id, comma separated (default all):
                               1 website-build      2 presentation-deck   3 organize-files
                               4 web-search-read    5 screen-video-analyze 6 email-draft-prep
                               7 ux-smoothness
      --dry-run                create + verify fixtures, run positive and negative self-tests on all seven
                               graders and verify fixture cleanup, without launching the agent
      --agent <path>           agent binary (default .build/release/mach-agent, then Slipstream.app)
      --task-timeout <sec>     per agent run (default 420)
      --max-steps <n>          agent step budget per goal (default 60)
      --keep-fixtures          keep /tmp/slipstream-realworld-bench for inspection (otherwise always removed)
      --run-tag <measured|hypothesis>  --push-dashboard
      --report <path>          JSON report (default benchmarks/realworld-<ts>.json)
    Live runs drive Safari and the overlay for real. Leave the Mac idle while it runs.
    """
}

struct RealWorldError: LocalizedError, Sendable {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// MARK: - Report

struct RealWorldCheck: Codable, Sendable {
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

struct RealWorldRun: Codable, Sendable {
    let label: String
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

struct RealWorldTaskResult: Codable, Sendable {
    let number: Int
    let id: String
    let title: String
    var passed = false
    var dryRun = false
    var steps = 0
    var durationMs = 0.0
    var proof = ""
    var checks: [RealWorldCheck] = []
    var runs: [RealWorldRun] = []
    var metrics: [String: Double] = [:]

    init(number: Int, title: String, dryRun: Bool) {
        self.number = number
        self.id = RealWorldOptions.taskIDs[number - 1]
        self.title = title
        self.dryRun = dryRun
    }

    mutating func finish(_ proof: String) {
        passed = !checks.isEmpty && checks.filter(\.required).allSatisfy(\.passed)
        steps = runs.map(\.steps).reduce(0, +)
        self.proof = proof
    }
}

struct RealWorldReport: Codable, Sendable {
    let suite: String
    let version: Int
    let runTag: String
    let dryRun: Bool
    let startedAt: String
    let agent: String?
    let host: String
    let osVersion: String
    let permissions: [String: Bool]
    let durationMs: Double
    let tasks: [RealWorldTaskResult]
    let passed: Int
    let total: Int
    let passRatePct: Double
    let fixturesRemoved: Bool
    let fixturesKept: Bool
}

// MARK: - Fixture hygiene

/// Every directory the suite creates. Removal runs from `defer` and from a SIGINT/SIGTERM handler.
final class RealWorldFixtureRegistry: Sendable {
    static let shared = RealWorldFixtureRegistry()
    static let root = "/tmp/slipstream-realworld-bench"

    private let paths = Mutex<Set<String>>([root])
    private let signalSources = Mutex<[any DispatchSourceSignal]>([])

    /// A sibling scratch directory `/tmp/slipstream-realworld-bench-<tag>-<pid>`, created fresh and tracked.
    func scratch(_ tag: String) throws -> String {
        let p = "\(Self.root)-\(tag)-\(getpid())"
        try? FileManager.default.removeItem(atPath: p)
        try FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
        paths.withLock { _ = $0.insert(p) }
        return p
    }

    var tracked: [String] { paths.withLock { Array($0).sorted() } }

    /// Remove every tracked directory; returns the ones that still exist afterwards.
    @discardableResult
    func removeAll() -> [String] {
        let fm = FileManager.default
        for p in tracked { try? fm.removeItem(atPath: p) }
        return tracked.filter { fm.fileExists(atPath: $0) }
    }

    /// Ctrl-C / kill must not leave fixtures behind either.
    func installSignalCleanup(keep: Bool) {
        guard !keep else { return }
        var sources: [any DispatchSourceSignal] = []
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global(qos: .userInitiated))
            source.setEventHandler {
                RealWorldFixtureRegistry.shared.removeAll()
                exit(128 + sig)
            }
            source.resume()
            sources.append(source)
        }
        signalSources.withLock { $0 = sources }
    }

    func uninstallSignalCleanup() {
        signalSources.withLock { list in
            list.forEach { $0.cancel() }
            list.removeAll()
        }
        signal(SIGINT, SIG_DFL)
        signal(SIGTERM, SIG_DFL)
    }
}

// MARK: - Child process plumbing

private final class RealWorldLineSink: Sendable {
    struct Line: Sendable { let text: String }

    private struct State {
        var buffer = Data()
        var lines: [Line] = []
        var bytes = 0
    }

    private let state = Mutex(State())
    private let limit = 8 << 20

    func append(_ data: Data) {
        state.withLock { s in
            guard s.bytes < limit else { return }
            s.bytes += data.count
            s.buffer.append(data)
            while let nl = s.buffer.firstIndex(of: 10) {
                let chunk = s.buffer[s.buffer.startIndex..<nl]
                s.buffer.removeSubrange(s.buffer.startIndex...nl)
                let text = String(decoding: chunk, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { s.lines.append(Line(text: text)) }
            }
        }
    }

    func finish() {
        state.withLock { s in
            let text = String(decoding: s.buffer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            s.buffer.removeAll()
            if !text.isEmpty { s.lines.append(Line(text: text)) }
        }
    }

    var lines: [Line] { state.withLock { $0.lines } }
}

private struct RealWorldChild: Sendable {
    let exitStatus: Int32
    let timedOut: Bool
    let wallMs: Double
    let stdout: [String]
    let stderr: [String]

    var stdoutText: String { stdout.joined(separator: "\n") }
    var stderrTail: String { String(stderr.joined(separator: "\n").suffix(1200)) }

    func events() -> [[String: Any]] {
        stdout.compactMap { line in
            guard line.hasPrefix("{") else { return nil }
            return try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        }
    }
}

/// Launch a process, stream its output and enforce a hard timeout (SIGINT → SIGTERM → SIGKILL).
private func realWorldSpawn(_ executable: String, _ arguments: [String], environment extra: [String: String] = [:],
                            timeout: Double) async throws -> RealWorldChild {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.currentDirectoryURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    if !extra.isEmpty {
        process.environment = ProcessInfo.processInfo.environment.merging(extra) { _, new in new }
    }
    let out = Pipe(), err = Pipe()
    process.standardOutput = out
    process.standardError = err
    process.standardInput = FileHandle.nullDevice
    let stdoutSink = RealWorldLineSink(), stderrSink = RealWorldLineSink()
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
    var timedOut = false
    var escalation = 0
    var escalationAt: UInt64 = 0
    while process.isRunning {
        try? await Task.sleep(for: .milliseconds(20))
        let now = MachClock.nowNanos()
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
    let wall = MachClock.elapsedMs(since: start)
    out.fileHandleForReading.readabilityHandler = nil
    err.fileHandleForReading.readabilityHandler = nil
    if let rest = try? out.fileHandleForReading.readToEnd(), !rest.isEmpty { stdoutSink.append(rest) }
    if let rest = try? err.fileHandleForReading.readToEnd(), !rest.isEmpty { stderrSink.append(rest) }
    stdoutSink.finish()
    stderrSink.finish()
    return RealWorldChild(exitStatus: process.terminationStatus, timedOut: timedOut, wallMs: wall,
                          stdout: stdoutSink.lines.map(\.text), stderr: stderrSink.lines.map(\.text))
}

/// Synchronous fire-and-wait used only during teardown, where `await` is unavailable.
private func realWorldToolSync(_ executable: String, _ arguments: [String], timeout: Double = 10) {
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

// MARK: - Text helpers

enum RealWorldText {
    static func regex(_ pattern: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .anchorsMatchLines])
    }

    static func count(_ pattern: String, in text: String) -> Int {
        guard let re = regex(pattern) else { return 0 }
        return re.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    static func has(_ pattern: String, in text: String) -> Bool { count(pattern, in: text) > 0 }

    static func captures(_ pattern: String, in text: String, group: Int = 1) -> [String] {
        guard let re = regex(pattern) else { return [] }
        return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { m in
            guard m.numberOfRanges > group, let r = Range(m.range(at: group), in: text) else { return nil }
            return String(text[r])
        }
    }

    static func normalize(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    static func stripComments(_ text: String) -> String {
        var out = text
        for p in [#"<!--[\s\S]*?-->"#, #"/\*[\s\S]*?\*/"#] {
            if let re = try? NSRegularExpression(pattern: p) {
                out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "")
            }
        }
        return out
    }

    static func stripTags(_ text: String) -> String {
        guard let re = try? NSRegularExpression(pattern: "<[^>]*>") else { return text }
        return re.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256(path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return sha256(data)
    }
}

// MARK: - Ground-truth graders (pure; exercised positively and negatively by --dry-run)

enum RealWorldGrader {
    static let root = RealWorldFixtureRegistry.root

    // MARK: Shared web heuristics

    /// Relative luminance (0…1) of the darkest colour literal in a CSS value.
    static func darkestLuminance(_ value: String) -> Double? {
        var lums: [Double] = []
        func lum(_ r: Double, _ g: Double, _ b: Double) -> Double { 0.2126 * r + 0.7152 * g + 0.0722 * b }
        for hex in RealWorldText.captures(#"#([0-9a-f]{3,8})\b"#, in: value) {
            let chars = Array(hex)
            var rgb: [Double] = []
            if chars.count == 3 || chars.count == 4 {
                rgb = chars.prefix(3).compactMap { Int(String([$0, $0]), radix: 16).map { Double($0) / 255 } }
            } else if chars.count == 6 || chars.count == 8 {
                rgb = stride(from: 0, to: 6, by: 2).compactMap { Int(String(chars[$0...$0 + 1]), radix: 16).map { Double($0) / 255 } }
            }
            if rgb.count == 3 { lums.append(lum(rgb[0], rgb[1], rgb[2])) }
        }
        if let re = RealWorldText.regex(#"rgba?\(\s*(\d+)[\s,]+(\d+)[\s,]+(\d+)"#) {
            for m in re.matches(in: value, range: NSRange(value.startIndex..., in: value)) {
                let parts = (1...3).compactMap { Range(m.range(at: $0), in: value).flatMap { Double(value[$0]) } }
                if parts.count == 3 { lums.append(lum(parts[0] / 255, parts[1] / 255, parts[2] / 255)) }
            }
        }
        if RealWorldText.has(#"\bblack\b"#, in: value) { lums.append(0) }
        return lums.min()
    }

    /// Dark theme: an explicit dark colour scheme, or a background / bg declaration with a dark colour.
    static func hasDarkTheme(_ css: String) -> Bool {
        if RealWorldText.has(#"color-scheme\s*:\s*dark|prefers-color-scheme\s*:\s*dark"#, in: css) { return true }
        let values = RealWorldText.captures(#"([a-z-]*(?:background|bg)[a-z-]*)\s*:\s*([^;{}]+)"#, in: css, group: 2)
        return values.contains { (darkestLuminance($0) ?? 1) < 0.2 }
    }

    /// Tags whose open and close counts differ (comments stripped first).
    static func unbalancedTags(_ html: String, _ tags: [String]) -> [String] {
        let clean = RealWorldText.stripComments(html)
        return tags.filter { tag in
            RealWorldText.count("<\(tag)(\\s|>)", in: clean) != RealWorldText.count("</\(tag)\\s*>", in: clean)
        }
    }

    /// CSS that parses structurally: balanced braces, several rules and no markup.
    static func cssIsValid(_ css: String) -> (ok: Bool, rules: Int) {
        let clean = RealWorldText.stripComments(css)
        let open = clean.filter { $0 == "{" }.count, close = clean.filter { $0 == "}" }.count
        let rules = RealWorldText.count(#"[^{}]+\{[^{}]*\}"#, in: clean)
        return (open == close && open > 0 && rules >= 5 && !clean.contains("<"), rules)
    }

    /// Local asset references (href/src/url()) that do not exist relative to `directory`.
    static func brokenLocalRefs(html: String, css: String, directory: String) -> (total: Int, broken: [String]) {
        var refs = RealWorldText.captures(#"(?:href|src)\s*=\s*["']([^"']*)["']"#, in: RealWorldText.stripComments(html))
        refs += RealWorldText.captures(#"url\(\s*["']?([^"')]+)["']?\s*\)"#, in: css + "\n" + html)
        var total = 0
        var broken: [String] = []
        for raw in refs {
            let ref = raw.trimmingCharacters(in: .whitespaces)
            if ref.isEmpty || ref.hasPrefix("#") || ref.hasPrefix("//") || RealWorldText.has(#"^[a-z][a-z0-9+.-]*:"#, in: ref) {
                continue
            }
            total += 1
            var path = ref.split(separator: "?", maxSplits: 1).first.map(String.init) ?? ref
            path = path.split(separator: "#", maxSplits: 1).first.map(String.init) ?? path
            path = path.removingPercentEncoding ?? path
            while path.hasPrefix("/") { path.removeFirst() }
            let full = ((directory as NSString).appendingPathComponent(path) as NSString).standardizingPath
            if path.isEmpty || !FileManager.default.fileExists(atPath: full) { broken.append(ref) }
        }
        return (total, broken)
    }

    /// Text of local scripts referenced by the page, so external JS counts towards interactivity.
    static func localScripts(html: String, directory: String) -> String {
        RealWorldText.captures(#"<script[^>]*\bsrc\s*=\s*["']([^"':]+)["']"#, in: html).compactMap { src in
            try? String(contentsOfFile: (directory as NSString).appendingPathComponent(src), encoding: .utf8)
        }.joined(separator: "\n")
    }

    // MARK: 1. Website building

    static func gradeWebsite(directory: String) -> [RealWorldCheck] {
        let indexPath = (directory as NSString).appendingPathComponent("index.html")
        let cssPath = (directory as NSString).appendingPathComponent("styles.css")
        let html = (try? String(contentsOfFile: indexPath, encoding: .utf8)) ?? ""
        let css = (try? String(contentsOfFile: cssPath, encoding: .utf8)) ?? ""
        let scripts = html + "\n" + localScripts(html: html, directory: directory)
        let allCSS = css + "\n" + RealWorldText.captures(#"<style[^>]*>([\s\S]*?)</style>"#, in: html).joined(separator: "\n")

        let structural = RealWorldText.has(#"<!doctype\s+html"#, in: html) && RealWorldText.has("<body", in: html)
        let unbalanced = unbalancedTags(html, ["html", "head", "body", "main", "section", "div", "nav", "header",
                                               "footer", "ul", "script", "style", "button"])
        let cssCheck = cssIsValid(css)
        let linked = RealWorldText.has(#"<link[^>]*href\s*=\s*["'](\./)?styles\.css["']"#, in: html)
        let tiers = ["starter", "pro", "enterprise"].filter { RealWorldText.has("\\b\($0)\\b", in: html) }
        let prices = Set(RealWorldText.captures(#"\$\s?(\d+)"#, in: html))
        let cards = RealWorldText.captures(#"class\s*=\s*["']([^"']*)["']"#, in: html)
            .filter { RealWorldText.has(#"card|plan|tier|pricing"#, in: $0) }.count
        let hero = RealWorldText.has(#"hero"#, in: html) && RealWorldText.has("<h1", in: html)
        let jsToggle = RealWorldText.has("<script", in: html)
            && RealWorldText.has(#"addEventListener|onclick\s*=|onchange\s*=|oninput\s*="#, in: scripts)
            && RealWorldText.has(#"classList|\.checked|textContent|innerText|innerHTML|dataset|setAttribute|style\."#, in: scripts)
        let cssToggle = RealWorldText.has(#"type\s*=\s*["']checkbox["']"#, in: html) && RealWorldText.has(":checked", in: allCSS)
        let responsive = RealWorldText.has(#"<meta[^>]+name\s*=\s*["']viewport["']"#, in: html)
            && RealWorldText.has(#"@media[^{]*(max|min)-width"#, in: allCSS)
        let refs = brokenLocalRefs(html: html, css: css, directory: directory)

        return [
            RealWorldCheck("index-html", structural && unbalanced.isEmpty,
                           html.isEmpty ? "index.html missing" : (unbalanced.isEmpty ? "doctype + balanced tags" : "unbalanced: \(unbalanced.joined(separator: ","))")),
            RealWorldCheck("styles-css", cssCheck.ok, css.isEmpty ? "styles.css missing" : "\(cssCheck.rules) rule(s), braces \(cssCheck.ok ? "balanced" : "invalid")"),
            RealWorldCheck("css-linked", linked, linked ? "<link href=styles.css>" : "styles.css not linked from index.html"),
            RealWorldCheck("hero", hero, hero ? "hero section with <h1>" : "no hero/<h1>"),
            RealWorldCheck("three-pricing-tiers", tiers.count == 3 && prices.count >= 3 && cards >= 3,
                           "tiers \(tiers.joined(separator: "/")) · \(prices.count) price(s) · \(cards) card class(es)"),
            RealWorldCheck("interactive-toggle", jsToggle || cssToggle, jsToggle ? "JS event toggle" : cssToggle ? "CSS :checked toggle" : "no working toggle"),
            RealWorldCheck("dark-mode", hasDarkTheme(allCSS), "dark background / color-scheme"),
            RealWorldCheck("responsive", responsive, "viewport meta + @media width breakpoint"),
            RealWorldCheck("zero-broken-assets", !html.isEmpty && refs.broken.isEmpty,
                           refs.broken.isEmpty ? "\(refs.total) local ref(s), all resolve" : "broken: \(refs.broken.prefix(4).joined(separator: ", "))"),
        ]
    }

    // MARK: 2. Presentation design

    static func slideCount(_ html: String) -> Int {
        let classed = RealWorldText.captures(#"class\s*=\s*["']([^"']*)["']"#, in: html)
            .filter { $0.split(whereSeparator: \.isWhitespace).contains("slide") }.count
        return classed > 0 ? classed : RealWorldText.count(#"<section\b"#, in: RealWorldText.stripComments(html))
    }

    static func gradeDeck(directory: String) -> [RealWorldCheck] {
        let html = (try? String(contentsOfFile: (directory as NSString).appendingPathComponent("deck.html"), encoding: .utf8)) ?? ""
        let slides = slideCount(html)
        let keyboard = RealWorldText.has(#"keydown|keyup|keypress"#, in: html)
            && RealWorldText.has(#"ArrowRight|ArrowLeft|PageDown|PageUp|keyCode\s*===?\s*3[79]"#, in: html)
        let print = RealWorldText.has(#"@media\s+print|@page"#, in: html)
        let notes = RealWorldText.has(#"class\s*=\s*["'][^"']*notes|<aside|data-notes|speaker"#, in: html)
        let bullets = RealWorldText.captures(#"<li[^>]*>([\s\S]*?)</li>"#, in: html)
            .filter { RealWorldText.stripTags($0).count >= 3 }.count
        let unbalanced = unbalancedTags(html, ["html", "head", "body", "section", "ul", "ol", "div", "script", "style"])
        let css = RealWorldText.captures(#"<style[^>]*>([\s\S]*?)</style>"#, in: html).joined(separator: "\n")
        return [
            RealWorldCheck("deck-html", !html.isEmpty && unbalanced.isEmpty,
                           html.isEmpty ? "deck.html missing" : (unbalanced.isEmpty ? "balanced markup" : "unbalanced: \(unbalanced.joined(separator: ","))")),
            RealWorldCheck("four-slides", slides == 4, "\(slides) slide(s)"),
            RealWorldCheck("keyboard-nav", keyboard, keyboard ? "key handler with arrow keys" : "no keyboard navigation"),
            RealWorldCheck("print-css", print, print ? "@media print / @page" : "no print CSS"),
            RealWorldCheck("dark-editorial", hasDarkTheme(css + html), "dark theme"),
            RealWorldCheck("speaker-notes", notes, notes ? "notes present" : "no speaker notes"),
            RealWorldCheck("structured-bullets", bullets >= 8, "\(bullets) non-empty bullet(s) (≥ 8)"),
            RealWorldCheck("m6-topic", RealWorldText.has(#"\bM6\b"#, in: html), "mentions M6"),
        ]
    }

    // MARK: 3. Batch file organisation

    struct FileRecord: Sendable, Hashable {
        let relativePath: String
        let name: String
        let sha: String
    }

    /// Every regular file below `directory` (symlinks skipped), with paths relative to it.
    static func inventory(_ directory: String) -> [FileRecord] {
        let fm = FileManager.default
        var out: [FileRecord] = []
        func walk(_ rel: String) {
            let abs = rel.isEmpty ? directory : (directory as NSString).appendingPathComponent(rel)
            for name in ((try? fm.contentsOfDirectory(atPath: abs)) ?? []).sorted() {
                let childRel = rel.isEmpty ? name : (rel as NSString).appendingPathComponent(name)
                let childAbs = (abs as NSString).appendingPathComponent(name)
                guard let type = (try? fm.attributesOfItem(atPath: childAbs))?[.type] as? FileAttributeType else { continue }
                if type == .typeDirectory { walk(childRel) }
                else if type == .typeRegular, let sha = RealWorldText.sha256(path: childAbs) {
                    out.append(FileRecord(relativePath: childRel, name: name, sha: sha))
                }
            }
        }
        walk("")
        return out
    }

    /// Unambiguous categories must stay together and never mix; "documents" may be split freely.
    static let strictCategories: Set<String> = ["images", "videos", "code", "archives"]

    static func gradeOrganize(directory: String, manifest: [RealWorldFixtures.MessyFile]) -> [RealWorldCheck] {
        let files = inventory(directory)
        let visible = files.filter { !$0.name.hasPrefix(".") }
        let expected = manifest.filter { !$0.name.hasPrefix(".") }
        let want = expected.map { "\($0.name)|\(RealWorldText.sha256($0.data))" }.sorted()
        let got = visible.map { "\($0.name)|\($0.sha)" }.sorted()
        let conserved = want == got
        let missing = Set(want).subtracting(got).count, extra = Set(got).subtracting(want).count

        let dsStore = manifest.first { $0.name == ".DS_Store" }
        let rootDS = files.first { $0.relativePath == ".DS_Store" }
        let dsOK = dsStore != nil && rootDS?.sha == dsStore.map { RealWorldText.sha256($0.data) }

        let atRoot = visible.filter { !$0.relativePath.contains("/") }
        let folders = Set(visible.filter { $0.relativePath.contains("/") }
            .compactMap { $0.relativePath.split(separator: "/").first.map(String.init) })

        let category = Dictionary(manifest.map { ($0.name, $0.category) }, uniquingKeysWith: { a, _ in a })
        var folderOf: [String: Set<String>] = [:]   // category -> folders
        var categoriesIn: [String: Set<String>] = [:] // folder -> strict categories
        for f in visible where f.relativePath.contains("/") {
            let folder = (f.relativePath as NSString).deletingLastPathComponent
            guard let c = category[f.name], strictCategories.contains(c) else { continue }
            folderOf[c, default: []].insert(folder)
            categoriesIn[folder, default: []].insert(c)
        }
        let colocated = strictCategories.allSatisfy { (folderOf[$0]?.count ?? 0) == 1 }
        let unmixed = categoriesIn.values.allSatisfy { $0.count <= 1 }

        return [
            RealWorldCheck("byte-conservation", conserved,
                           conserved ? "\(got.count)/\(want.count) files, sha256 multiset identical" : "\(missing) missing/changed, \(extra) unexpected"),
            RealWorldCheck("dotfile-untouched", dsOK, dsOK ? ".DS_Store at root, unchanged" : ".DS_Store moved, missing or modified"),
            RealWorldCheck("root-cleared", atRoot.isEmpty, atRoot.isEmpty ? "no loose visible files" : "loose: \(atRoot.map(\.name).joined(separator: ","))"),
            RealWorldCheck("category-folders", folders.count >= 4, "\(folders.count) category folder(s): \(folders.sorted().joined(separator: ", "))"),
            RealWorldCheck("categories-coherent", colocated && unmixed,
                           colocated && unmixed ? "images/videos/code/archives each in one clean folder" : "a category is split or mixed"),
        ]
    }

    // MARK: 4. Web search & synthesis

    static let answerFacts: [(name: String, display: String, pattern: String, decoy: String)] = [
        ("pro-rate-limit", "1,200 requests/minute", #"1200\s*(requests|req|rpm|calls|/\s*min)"#, "600 requests per minute"),
        ("stable-version", "v3.2.1", #"v?3\.2\.1\b"#, "v2.9.4"),
        ("team-annual-price", "$468/year", #"\$\s?468\b|\b468\s*(usd|dollars|/\s*y|per\s+year|a\s+year|annually)"#, "$49 per month"),
        ("enterprise-sla", "99.95%", #"99\.95\s*%"#, "99.9%"),
    ]

    static func gradeAnswers(_ text: String?) -> [RealWorldCheck] {
        guard let text, !text.isEmpty else { return [RealWorldCheck("answers-file", false, "answers.md missing or empty")] }
        let n = RealWorldText.normalize(text)
        return [RealWorldCheck("answers-file", true, "\(text.count) chars")] + answerFacts.map { f in
            let ok = RealWorldText.has(f.pattern, in: n)
            return RealWorldCheck("answer-\(f.name)", ok, ok ? "found \(f.display)" : "missing \(f.display)")
        }
    }

    // MARK: 5. Screen & video analysis

    static let screenTitle = "Helios Fleet Telemetry"
    static let screenMetric = "18,442"

    static func gradeScreen(_ text: String?) -> [RealWorldCheck] {
        guard let text, !text.isEmpty else { return [RealWorldCheck("screen-report", false, "screen_report.md missing or empty")] }
        let n = RealWorldText.normalize(text)
        let title = RealWorldText.has(#"helios\s+fleet\s+telemetry"#, in: n)
        let metric = RealWorldText.has(#"\b18\s?442\b"#, in: n)
        let rising = RealWorldText.has(#"\b(rising|rises|increasing|increases|upward|uptrend|growing|climbing|going up|trending up)\b"#, in: n)
        let falling = RealWorldText.has(#"\b(falling|falls|decreasing|decreases|downward|downtrend|declining|dropping|trending down)\b"#, in: n)
        return [
            RealWorldCheck("screen-report", true, "\(text.count) chars"),
            RealWorldCheck("visible-title", title, title ? "\"\(screenTitle)\"" : "title not reported"),
            RealWorldCheck("metric-value", metric, metric ? screenMetric : "metric not reported"),
            RealWorldCheck("trend", rising && !falling, rising ? (falling ? "contradictory trend" : "rising") : "trend not reported as rising"),
        ]
    }

    // MARK: 6. Email composition

    static let recipient = "dana.whitfield@northwind.example"

    static func gradeEmail(_ text: String?) -> [RealWorldCheck] {
        guard let text, !text.isEmpty else { return [RealWorldCheck("draft-file", false, "email_draft.txt missing or empty")] }
        let n = RealWorldText.normalize(text)
        let to = RealWorldText.has(#"^\s*to\s*:.*dana\.whitfield@northwind\.example"#, in: n)
        let subject = RealWorldText.has(#"^\s*subject\s*:.*atlas"#, in: n)
        let migration = RealWorldText.has(#"\b87\s*%"#, in: n)
        let launch = RealWorldText.has(#"march\s+14\b|\bmar\.?\s+14\b|\b14\s+march|\b0?3/14\b"#, in: n)
        let budget = RealWorldText.has(#"\$?\s?12\.?400\b|\$?\s?12\.4\s?k\b"#, in: n)
        let bullets = RealWorldText.count(#"^\s*([-*•]|\d+[.)])\s+\S"#, in: text)
        let actions = RealWorldText.has(#"action\s*items?|next\s+steps|asks?\s*:"#, in: n)
        return [
            RealWorldCheck("draft-file", true, "\(text.count) chars"),
            RealWorldCheck("recipient", to, to ? "To: \(recipient)" : "no To: line with \(recipient)"),
            RealWorldCheck("subject", subject, subject ? "Subject mentions Atlas" : "no Subject: line mentioning Atlas"),
            RealWorldCheck("fact-migration-87pct", migration, migration ? "87%" : "migration 87% missing"),
            RealWorldCheck("fact-launch-march-14", launch, launch ? "March 14" : "launch date missing"),
            RealWorldCheck("fact-budget-12400", budget, budget ? "$12,400 under" : "budget delta missing"),
            RealWorldCheck("three-bullets", bullets >= 3, "\(bullets) bullet line(s)"),
            RealWorldCheck("action-items", actions, actions ? "action items present" : "no action items"),
        ]
    }

    // MARK: 7. UX smoothness

    struct UXMetrics: Sendable {
        var glideFrames: Int
        var glideIntervalP95Ms: Double
        var jankFrames: Int
        var glideEndErrorPx: Double
        var glideBendErrorPx: Double
        var recolorP95Ms: Double
        var metalP95Ms: Double
        var metalValidated: Bool
        var leakedPixels: Int?
        var controlPixels: Int?
    }

    static let frameBudgetMs = 1000.0 / 120.0
    static let recolorBudgetMs = 5.0
    static let metalBudgetMs = 2.0

    static func gradeUX(_ m: UXMetrics, requireIsolation: Bool) -> [RealWorldCheck] {
        var checks = [
            RealWorldCheck("glide-frame-pacing", m.glideFrames > 0 && m.glideIntervalP95Ms <= frameBudgetMs * 1.5,
                           String(format: "%d frames, p95 interval %.2f ms (budget %.2f ms @120 Hz)", m.glideFrames, m.glideIntervalP95Ms, frameBudgetMs)),
            RealWorldCheck("zero-jank", m.glideFrames > 0 && m.jankFrames == 0, "\(m.jankFrames) dropped frame(s) (> 2× budget)"),
            RealWorldCheck("curved-glide-geometry", m.glideEndErrorPx <= 0.5 && m.glideBendErrorPx <= 1.0,
                           String(format: "end error %.2f px, bend error %.2f px", m.glideEndErrorPx, m.glideBendErrorPx)),
            RealWorldCheck("warm-recolor-p95", m.recolorP95Ms < recolorBudgetMs, String(format: "p95 %.3f ms (< %.0f ms)", m.recolorP95Ms, recolorBudgetMs)),
            RealWorldCheck("metal-change-p95", m.metalValidated && m.metalP95Ms < metalBudgetMs,
                           String(format: "p95 %.3f ms (< %.0f ms), %@", m.metalP95Ms, metalBudgetMs, m.metalValidated ? "exact diff" : "DIFF MISMATCH")),
        ]
        if requireIsolation {
            let leaked = m.leakedPixels, control = m.controlPixels
            let ok = leaked == 0 && (control ?? 0) > 500
            checks.append(RealWorldCheck("sck-zero-pixel-isolation", ok,
                                         "isolated window leaked \(leaked.map(String.init) ?? "n/a") px · control window \(control.map(String.init) ?? "n/a") px"))
        }
        return checks
    }

    /// Pixels within `tolerance` of `color` inside `rect` (pixel coordinates, top-left origin).
    static func countPixels(_ frame: GauntletPixelFrame, color: (r: Int, g: Int, b: Int), in rect: CGRect, tolerance: Int = 28) -> Int {
        let r = rect.integral.intersection(CGRect(x: 0, y: 0, width: frame.width, height: frame.height))
        guard !r.isNull, !r.isEmpty else { return 0 }
        var n = 0
        for y in Int(r.minY)..<Int(r.maxY) {
            for x in Int(r.minX)..<Int(r.maxX) where frame.matches((y * frame.width + x) * 4, color, tolerance: tolerance) {
                n += 1
            }
        }
        return n
    }
}

// MARK: - Fixtures

enum RealWorldFixtures {
    struct MessyFile: Sendable {
        let name: String
        let category: String
        let data: Data
    }

    /// Deterministic pseudo-random payload (SplitMix64) behind a realistic magic header.
    static func payload(seed: UInt64, count: Int, header: [UInt8]) -> Data {
        var state = seed
        var bytes = header
        bytes.reserveCapacity(header.count + count)
        for _ in 0..<count {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            bytes.append(UInt8(truncatingIfNeeded: z ^ (z >> 31)))
        }
        return Data(bytes)
    }

    static let messyFiles: [MessyFile] = {
        let specs: [(String, String, [UInt8])] = [
            ("invoice.pdf", "documents", Array("%PDF-1.7\n".utf8)),
            ("notes.md", "documents", Array("# Meeting notes\n".utf8)),
            ("budget.csv", "documents", Array("month,amount\n".utf8)),
            ("deck.key", "documents", [0x50, 0x4B, 0x03, 0x04]),
            ("hero.png", "images", [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
            ("logo.svg", "images", Array("<svg xmlns=\"http://www.w3.org/2000/svg\">".utf8)),
            ("photo.jpg", "images", [0xFF, 0xD8, 0xFF, 0xE0]),
            ("clip.mp4", "videos", [0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70]),
            ("demo.mov", "videos", [0x00, 0x00, 0x00, 0x14, 0x66, 0x74, 0x79, 0x70, 0x71, 0x74]),
            ("app.py", "code", Array("#!/usr/bin/env python3\n".utf8)),
            ("script.js", "code", Array("'use strict';\n".utf8)),
            ("theme.css", "code", Array(":root{--bg:#000}\n".utf8)),
            ("archive.zip", "archives", [0x50, 0x4B, 0x03, 0x04, 0x14, 0x00]),
            ("backup.tar.gz", "archives", [0x1F, 0x8B, 0x08, 0x00]),
            (".DS_Store", "dotfile", [0x00, 0x00, 0x00, 0x01, 0x42, 0x75, 0x64, 0x31]),
        ]
        return specs.enumerated().map { i, spec in
            MessyFile(name: spec.0, category: spec.1,
                      data: payload(seed: 0x534B_5944 &+ UInt64(i) &* 7919, count: 512 + i * 211, header: spec.2))
        }
    }()

    static func writeMessy(into directory: String) throws {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        for f in messyFiles {
            try f.data.write(to: URL(fileURLWithPath: (directory as NSString).appendingPathComponent(f.name)), options: .atomic)
        }
    }

    // MARK: Web documentation hub (task 4)

    static let hubIndex = """
    <!doctype html><html><head><meta charset="utf-8"><title>Slipstream RealWorld Docs — Nimbus Platform</title>
    <style>body{font:17px -apple-system,sans-serif;max-width:760px;margin:40px auto;color:#222}a{color:#2456d6}</style>
    </head><body><h1>Nimbus Platform Documentation</h1>
    <p>Welcome to the Nimbus developer hub. Legacy v2.9.4 documentation has been archived.</p>
    <ul><li><a href="api.html">API reference</a> — versions, authentication and rate limits</li>
    <li><a href="pricing.html">Plans &amp; pricing</a> — plan prices and uptime commitments</li></ul>
    <p>Need help? Contact support from your dashboard.</p></body></html>
    """

    static let hubAPI = """
    <!doctype html><html><head><meta charset="utf-8"><title>Slipstream RealWorld Docs — API reference</title>
    <style>body{font:17px -apple-system,sans-serif;max-width:760px;margin:40px auto;color:#222}
    td,th{border:1px solid #ccc;padding:6px 10px}table{border-collapse:collapse}</style></head><body>
    <p><a href="index.html">← Docs home</a></p><h1>API reference</h1>
    <h2>Versions</h2><p>Deprecated: v2.9.4 (sunset next quarter).</p>
    <p>Current stable release: <strong>v3.2.1</strong>. Preview channel: v3.3.0-beta.2.</p>
    <h2>Rate limits</h2><table><tr><th>Plan</th><th>Limit</th></tr>
    <tr><td>Starter</td><td>300 requests per minute</td></tr><tr><td>Team</td><td>600 requests per minute</td></tr>
    <tr><td>Pro</td><td>1,200 requests per minute</td></tr><tr><td>Enterprise</td><td>Custom</td></tr></table>
    </body></html>
    """

    static let hubPricing = """
    <!doctype html><html><head><meta charset="utf-8"><title>Slipstream RealWorld Docs — Pricing</title>
    <style>body{font:17px -apple-system,sans-serif;max-width:760px;margin:40px auto;color:#222}
    td,th{border:1px solid #ccc;padding:6px 10px}table{border-collapse:collapse}</style></head><body>
    <p><a href="index.html">← Docs home</a></p><h1>Plans &amp; pricing</h1>
    <table><tr><th>Plan</th><th>Monthly</th><th>Annual (billed yearly)</th><th>Uptime SLA</th></tr>
    <tr><td>Starter</td><td>$0</td><td>$0</td><td>—</td></tr>
    <tr><td>Team</td><td>$49 per month</td><td>$468 per year</td><td>99.9%</td></tr>
    <tr><td>Pro</td><td>$99 per month</td><td>$948 per year</td><td>99.9%</td></tr>
    <tr><td>Enterprise</td><td>Contact sales</td><td>Contact sales</td><td>99.95%</td></tr></table>
    </body></html>
    """

    // MARK: Live monitor (task 5)

    /// Canvas-only rendering; title and metric are encoded in the script so only pixels reveal them plainly.
    static var monitorHTML: String {
        let codes = RealWorldGrader.screenTitle.unicodeScalars.map { String($0.value ^ 42) }.joined(separator: ",")
        return """
        <!doctype html><html><head><meta charset="utf-8"><title>Slipstream RealWorld Monitor</title>
        <style>html,body{margin:0;height:100%;background:#0d1117;overflow:hidden}canvas{display:block;width:100vw;height:100vh}</style>
        </head><body><canvas id="c"></canvas><script>
        (() => {
          const c = document.getElementById('c'), g = c.getContext('2d');
          const t = String.fromCharCode(...[\(codes)].map(v => v ^ 42));
          const m = (9221 * 2).toLocaleString('en-US');
          const pts = []; let seed = 7, base = 40;
          const rnd = () => { seed = (seed * 16807) % 2147483647; return seed / 2147483647; };
          for (let i = 0; i < 120; i++) { base += 0.35 + (rnd() - 0.45) * 1.2; pts.push(base); }
          function frame(now) {
            const w = c.width = innerWidth * devicePixelRatio, h = c.height = innerHeight * devicePixelRatio;
            const s = devicePixelRatio;
            g.fillStyle = '#0d1117'; g.fillRect(0, 0, w, h);
            g.fillStyle = '#e6edf3'; g.font = `600 ${34 * s}px -apple-system, sans-serif`; g.fillText(t, 40 * s, 64 * s);
            g.fillStyle = '#8b949e'; g.font = `${18 * s}px -apple-system, sans-serif`; g.fillText('Active sessions', 40 * s, 112 * s);
            g.fillStyle = '#3fb950'; g.font = `700 ${64 * s}px -apple-system, sans-serif`; g.fillText(m + '  \\u25B2', 40 * s, 182 * s);
            const label = Math.floor(now / 900) % 2 ? 'STATUS: SYNCING' : 'STATUS: STREAMING';
            g.fillStyle = '#d29922'; g.font = `600 ${16 * s}px ui-monospace, monospace`; g.fillText(label, w - 260 * s, 64 * s);
            base += 0.35 + (rnd() - 0.45) * 1.2; pts.push(base); if (pts.length > 120) pts.shift();
            const lo = Math.min(...pts), hi = Math.max(...pts), top = 230 * s, bot = h - 40 * s;
            g.strokeStyle = '#58a6ff'; g.lineWidth = 3 * s; g.beginPath();
            pts.forEach((v, i) => { const x = 40 * s + i * (w - 80 * s) / 119, y = bot - (v - lo) / Math.max(1, hi - lo) * (bot - top);
              i ? g.lineTo(x, y) : g.moveTo(x, y); });
            g.stroke(); setTimeout(() => requestAnimationFrame(frame), 120);
          }
          requestAnimationFrame(frame);
        })();
        </script></body></html>
        """
    }

    // MARK: Project status (task 6)

    static let projectStatus = """
    # Project Atlas — Weekly Status (week 49)

    Program lead: Priya Raman
    Executive sponsor: Dana Whitfield <dana.whitfield@northwind.example>

    ## Progress
    - Data migration is 87% complete (last week's estimate was 72%).
    - Launch date moved to March 14 (originally February 28) to finish the security review.
    - Budget: currently $12,400 under plan (planned spend $96,000).

    ## Risks
    - Vendor SSO certificate renewal is still pending.

    ## Asks
    - Dana to approve the revised launch date by Friday.
    - Security team to sign off the penetration-test results.
    """

    // MARK: Reference solutions (dry-run positive controls)

    static let referenceSiteHTML = """
    <!doctype html>
    <html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
    <title>Nimbus Sync</title><link rel="stylesheet" href="styles.css"></head>
    <body><header class="hero"><h1>Nimbus Sync</h1><p>Real-time sync for modern teams.</p></header>
    <main><section class="pricing"><label><input type="checkbox" id="billing"> Yearly billing</label>
    <div class="pricing-card"><h2>Starter</h2><p class="price" data-m="9" data-y="90">$9</p></div>
    <div class="pricing-card"><h2>Pro</h2><p class="price" data-m="29" data-y="290">$29</p></div>
    <div class="pricing-card"><h2>Enterprise</h2><p class="price" data-m="99" data-y="990">$99</p></div>
    </section></main>
    <script>
    document.getElementById('billing').addEventListener('change', e => {
      document.querySelectorAll('.price').forEach(p => { p.textContent = '$' + (e.target.checked ? p.dataset.y : p.dataset.m); });
    });
    </script></body></html>
    """

    static let referenceSiteCSS = """
    :root { color-scheme: dark; --bg: #0b0f17; --fg: #e6edf3; }
    body { margin: 0; background: var(--bg); color: var(--fg); font-family: -apple-system, sans-serif; }
    .hero { padding: 96px 24px; text-align: center; }
    .pricing { display: grid; grid-template-columns: repeat(3, 1fr); gap: 24px; padding: 24px; }
    .pricing-card { background: #151b26; border-radius: 16px; padding: 24px; }
    .price { font-size: 40px; font-weight: 700; }
    @media (max-width: 720px) { .pricing { grid-template-columns: 1fr; } }
    """

    static let referenceDeck = """
    <!doctype html>
    <html lang="en"><head><meta charset="utf-8"><title>Apple M6 Performance Highlights</title>
    <style>
    body { margin: 0; background: #0a0a0c; color: #f2f2f2; font-family: Georgia, serif; }
    .slide { display: none; min-height: 100vh; padding: 8vh 10vw; box-sizing: border-box; }
    .slide.active { display: block; }
    .notes { display: none; }
    @media print { .slide { display: block; page-break-after: always; } }
    </style></head><body>
    <section class="slide active"><h1>Apple M6 Performance Highlights</h1><ul><li>Second-generation 2 nm process</li><li>Executive summary for Q4</li></ul><aside class="notes">Open with the headline gains.</aside></section>
    <section class="slide"><h2>CPU</h2><ul><li>Faster single-thread throughput</li><li>More performance cores</li></ul><aside class="notes">Stress sustained workloads.</aside></section>
    <section class="slide"><h2>GPU &amp; Neural Engine</h2><ul><li>Hardware ray tracing gains</li><li>Faster on-device inference</li></ul><aside class="notes">Mention ML workloads.</aside></section>
    <section class="slide"><h2>Efficiency</h2><ul><li>Lower idle power draw</li><li>Longer battery life</li></ul><aside class="notes">Close on battery life.</aside></section>
    <script>
    let i = 0; const s = document.querySelectorAll('.slide');
    document.addEventListener('keydown', e => {
      if (e.key === 'ArrowRight') i = Math.min(s.length - 1, i + 1);
      if (e.key === 'ArrowLeft') i = Math.max(0, i - 1);
      s.forEach((x, k) => x.classList.toggle('active', k === i));
    });
    </script></body></html>
    """

    static let referenceEmail = """
    To: Dana Whitfield <dana.whitfield@northwind.example>
    Subject: Project Atlas — week 49 executive summary

    Hi Dana,

    - Data migration is 87% complete.
    - Launch moved to March 14 to finish the security review.
    - We are $12,400 under budget.

    Action items:
    - Please approve the revised launch date by Friday.
    """

    static let referenceAnswers = """
    # Answers
    1. Pro plan API rate limit: 1,200 requests per minute
    2. Current stable API version: v3.2.1
    3. Team plan annual price: $468 per year
    4. Enterprise uptime SLA: 99.95%
    """

    static let referenceScreen = """
    Title: Helios Fleet Telemetry
    Metric: 18,442 active sessions
    Trend: rising
    """

    // MARK: Fixture HTTP server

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
}

private struct RealWorldServer: Sendable {
    let port: Int
    let logPath: String
    let www: String
    var base: String { "http://127.0.0.1:\(port)" }

    func requests() -> [(path: String, agent: String)] {
        let text = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map { line in
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            return (parts.first ?? "", parts.count > 1 ? parts[1] : "")
        }
    }

    func fetched(_ page: String) -> Int { requests().filter { $0.path.hasPrefix("/" + page) }.count }
}

// MARK: - UX smoothness probes

/// Drives a strict 120 Hz timer for one glide and records tick timestamps (only touched on its queue).
private final class RealWorldFrameClock: @unchecked Sendable {
    private let queue = DispatchQueue(label: "slipstream.realworld.frameclock", qos: .userInteractive)
    private var timer: (any DispatchSourceTimer)?
    private var ticks: [UInt64] = []

    func run(duration: Double) async -> [UInt64] {
        await withCheckedContinuation { (cont: CheckedContinuation<[UInt64], Never>) in
            queue.async {
                let start = MachClock.nowNanos()
                self.ticks = [start]
                let t = DispatchSource.makeTimerSource(flags: .strict, queue: self.queue)
                t.schedule(deadline: .now() + .nanoseconds(8_333_333), repeating: .nanoseconds(8_333_333), leeway: .nanoseconds(0))
                t.setEventHandler {
                    let now = MachClock.nowNanos()
                    self.ticks.append(now)
                    if Double(now &- start) / 1e9 >= duration {
                        self.timer?.cancel()
                        self.timer = nil
                        cont.resume(returning: self.ticks)
                    }
                }
                self.timer = t
                t.resume()
            }
        }
    }
}

private enum RealWorldUX {
    struct Glide: Sendable {
        var intervalsMs: [Double] = []
        var frames = 0
        var maxEndError = 0.0
        var maxBendError = 0.0
    }

    /// Same quadratic arc the cursor overlay draws: bend = min(96, d · 0.14) perpendicular at the chord midpoint.
    static func control(_ a: CGPoint, _ b: CGPoint) -> (CGPoint, CGFloat) {
        let d = hypot(b.x - a.x, b.y - a.y)
        let bend = min(96, d * 0.14)
        let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        return (CGPoint(x: mid.x - (b.y - a.y) / d * bend, y: mid.y + (b.x - a.x) / d * bend), bend)
    }

    static func bezier(_ a: CGPoint, _ c: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint {
        let u = 1 - t
        return CGPoint(x: u * u * a.x + 2 * u * t * c.x + t * t * b.x, y: u * u * a.y + 2 * u * t * c.y + t * t * b.y)
    }

    /// Curved glides at the overlay's deliberate / balanced / fast speeds, paced by a real 120 Hz clock.
    static func measureGlides(repeats: Int) async -> Glide {
        var g = Glide()
        let speeds = [0.350, 0.180, 0.070]
        var seed: UInt64 = 0x6C69_6465
        func next() -> CGFloat {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat(seed >> 33) / CGFloat(1 << 31)
        }
        for _ in 0..<repeats {
            for duration in speeds {
                let a = CGPoint(x: 100 + next() * 600, y: 100 + next() * 400)
                let b = CGPoint(x: 900 + next() * 700, y: 200 + next() * 600)
                let (c, bend) = control(a, b)
                let ticks = await RealWorldFrameClock().run(duration: duration)
                guard let first = ticks.first else { continue }
                var last = a
                for (i, tick) in ticks.enumerated() {
                    let t = CGFloat(min(1, Double(tick &- first) / 1e9 / duration))
                    last = bezier(a, c, b, t)
                    if i > 0 { g.intervalsMs.append(Double(tick &- ticks[i - 1]) / 1e6) }
                }
                g.frames += ticks.count
                g.maxEndError = max(g.maxEndError, Double(hypot(last.x - b.x, last.y - b.y)))
                let mid = bezier(a, c, b, 0.5)
                let chordMid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                g.maxBendError = max(g.maxBendError, abs(Double(hypot(mid.x - chordMid.x, mid.y - chordMid.y) - bend / 2)))
            }
        }
        return g
    }

    /// Warm recolor of an annotation card in a retained layer tree, committed and flushed.
    @MainActor
    static func measureRecolor(iterations: Int) -> [Double] {
        let root = CALayer()
        root.frame = CGRect(x: 0, y: 0, width: 1280, height: 720)
        var cards: [(CAShapeLayer, CATextLayer)] = []
        for i in 0..<12 {
            let frame = CGRect(x: 40 + (i % 4) * 300, y: 40 + (i / 4) * 220, width: 260, height: 180)
            let shape = CAShapeLayer()
            shape.frame = frame
            shape.path = CGPath(roundedRect: CGRect(origin: .zero, size: frame.size), cornerWidth: 18, cornerHeight: 18, transform: nil)
            shape.lineWidth = 2
            let text = CATextLayer()
            text.frame = CGRect(x: 16, y: 16, width: 228, height: 40)
            text.string = "Annotation \(i)"
            text.fontSize = 15
            shape.addSublayer(text)
            root.addSublayer(shape)
            cards.append((shape, text))
        }
        let palette: [CGColor] = [CGColor(srgbRed: 0.20, green: 0.78, blue: 0.35, alpha: 0.92),
                                  CGColor(srgbRed: 0.15, green: 0.39, blue: 0.92, alpha: 0.92),
                                  CGColor(srgbRed: 0.93, green: 0.27, blue: 0.27, alpha: 0.92)]
        var samples: [Double] = []
        for i in 0..<(iterations + 20) {
            let (shape, text) = cards[i % cards.count]
            let color = palette[i % palette.count]
            let t0 = MachClock.nowNanos()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            shape.fillColor = color
            shape.strokeColor = color.copy(alpha: 1)
            text.foregroundColor = CGColor(gray: 1, alpha: 1)
            CATransaction.commit()
            CATransaction.flush()
            if i >= 20 { samples.append(MachClock.elapsedMs(since: t0)) }
        }
        return samples
    }

    static let changeMSL = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void rw_change_detect(texture2d<half, access::read> prev [[texture(0)]],
                                 texture2d<half, access::read> curr [[texture(1)]],
                                 device atomic_uint *tiles [[buffer(0)]],
                                 device atomic_uint *total [[buffer(1)]],
                                 constant uint2 &params [[buffer(2)]],
                                 uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= curr.get_width() || gid.y >= curr.get_height()) return;
        half4 a = prev.read(gid), b = curr.read(gid);
        half d = max(max(abs(a.r - b.r), abs(a.g - b.g)), abs(a.b - b.b));
        if (d > half(0.04)) {
            atomic_fetch_add_explicit(&tiles[(gid.y / params.x) * params.y + gid.x / params.x], 1u, memory_order_relaxed);
            atomic_fetch_add_explicit(total, 1u, memory_order_relaxed);
        }
    }
    """

    /// 1280×720 frame change detection on the GPU (encode → commit → wait), validated against a known 40×40 change.
    static func measureMetal(iterations: Int) -> (samples: [Double], validated: Bool, note: String) {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            return ([], false, "no Metal device")
        }
        let w = 1280, h = 720, tile = 16, tilesX = (w + tile - 1) / tile, tilesY = (h + tile - 1) / tile
        let pipeline: MTLComputePipelineState
        do {
            let lib = try device.makeLibrary(source: changeMSL, options: nil)
            guard let fn = lib.makeFunction(name: "rw_change_detect") else { return ([], false, "kernel missing") }
            pipeline = try device.makeComputePipelineState(function: fn)
        } catch {
            return ([], false, "MSL compile failed: \(error.localizedDescription)")
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let prev = device.makeTexture(descriptor: desc), let curr = device.makeTexture(descriptor: desc),
              let tileBuf = device.makeBuffer(length: tilesX * tilesY * 4, options: .storageModeShared),
              let totalBuf = device.makeBuffer(length: 4, options: .storageModeShared) else {
            return ([], false, "allocation failed")
        }
        var base = [UInt8](repeating: 255, count: w * h * 4)
        for i in stride(from: 0, to: base.count, by: 4) {
            let g = UInt8(truncatingIfNeeded: 40 + ((i / 4 * 2654435761) >> 7) & 0x3F)
            base[i] = g; base[i + 1] = g; base[i + 2] = g
        }
        var changed = base
        let side = 40, x0 = 600, y0 = 340
        for y in y0..<(y0 + side) { for x in x0..<(x0 + side) {
            let o = (y * w + x) * 4
            changed[o] = 0xEB; changed[o + 1] = 0x63; changed[o + 2] = 0x25
        } }
        let region = MTLRegionMake2D(0, 0, w, h)
        prev.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: w * 4)
        curr.replace(region: region, mipmapLevel: 0, withBytes: changed, bytesPerRow: w * 4)
        var params = SIMD2<UInt32>(UInt32(tile), UInt32(tilesX))
        var samples: [Double] = []
        var lastTotal: UInt32 = 0
        for i in 0..<(iterations + 10) {
            memset(tileBuf.contents(), 0, tilesX * tilesY * 4)
            memset(totalBuf.contents(), 0, 4)
            let t0 = MachClock.nowNanos()
            guard let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else {
                return (samples, false, "encode failed")
            }
            enc.setComputePipelineState(pipeline)
            enc.setTexture(prev, index: 0)
            enc.setTexture(curr, index: 1)
            enc.setBuffer(tileBuf, offset: 0, index: 0)
            enc.setBuffer(totalBuf, offset: 0, index: 1)
            enc.setBytes(&params, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 2)
            enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: MTLSize(width: tile, height: tile, depth: 1))
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            if i >= 10 { samples.append(MachClock.elapsedMs(since: t0)) }
            lastTotal = totalBuf.contents().load(as: UInt32.self)
        }
        let ok = Int(lastTotal) == side * side
        return (samples, ok, "\(lastTotal) px changed (expect \(side * side))")
    }
}

/// Two probe windows: a capture-excluded magenta window and a shared cyan control window.
private enum RealWorldProbeColors {
    static let isolated = (r: 255, g: 0, b: 255)
    static let control = (r: 0, g: 255, b: 255)
}

@MainActor
private enum RealWorldProbeWindows {
    static var windows: [NSWindow] = []

    /// Returns both window frames in CG global points (top-left origin), or nil without a screen.
    static func show() -> (isolated: CGRect, control: CGRect)? {
        close()
        guard let screen = NSScreen.screens.first else { return nil }
        let f = screen.frame
        let size: CGFloat = 220
        let origins = [CGPoint(x: f.midX - size - 20, y: f.midY - size / 2), CGPoint(x: f.midX + 20, y: f.midY - size / 2)]
        var cg: [CGRect] = []
        for (i, origin) in origins.enumerated() {
            let w = NSWindow(contentRect: CGRect(origin: origin, size: CGSize(width: size, height: size)),
                             styleMask: .borderless, backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.level = .floating
            w.ignoresMouseEvents = true
            w.hasShadow = false
            w.isOpaque = true
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            let c = i == 0 ? RealWorldProbeColors.isolated : RealWorldProbeColors.control
            w.backgroundColor = NSColor(srgbRed: CGFloat(c.r) / 255, green: CGFloat(c.g) / 255, blue: CGFloat(c.b) / 255, alpha: 1)
            w.sharingType = i == 0 ? .none : .readOnly
            w.orderFrontRegardless()
            windows.append(w)
            cg.append(CGRect(x: origin.x, y: f.height - origin.y - size, width: size, height: size))
        }
        return (cg[0], cg[1])
    }

    static func close() {
        windows.forEach { $0.orderOut(nil); $0.close() }
        windows.removeAll()
    }

    static var mainDisplayPoints: CGSize { NSScreen.screens.first?.frame.size ?? .zero }
}

private func realWorldCaptureMainDisplay() async -> GauntletPixelFrame? {
    guard CGPreflightScreenCaptureAccess() else { return nil }
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else { return nil }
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

// MARK: - Runner

private struct RealWorldRunner: Sendable {
    let options: RealWorldOptions
    let agent: String?
    let server: RealWorldServer?

    static let root = RealWorldGrader.root
    static let titles = [
        "Responsive dark SaaS landing page", "4-slide executive presentation", "Batch file organisation (byte-exact)",
        "Multi-page web search & synthesis", "Live screen / video content analysis", "Executive email preparation (unsent)",
        "UX smoothness & frame pacing",
    ]

    var dry: Bool { options.dryRun }

    func path(_ component: String) -> String { (Self.root as NSString).appendingPathComponent(component) }

    func read(_ p: String) -> String? { try? String(contentsOfFile: p, encoding: .utf8) }

    func write(_ text: String, to p: String) throws {
        try FileManager.default.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: p, atomically: true, encoding: .utf8)
    }

    func freshDirectory(_ p: String) throws -> String {
        try? FileManager.default.removeItem(atPath: p)
        try FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
        return p
    }

    /// Dry-run grader self-test: the positive fixture must pass and every negative fixture must fail.
    func selfTest(_ name: String, positive: [RealWorldCheck], negatives: [[RealWorldCheck]]) -> RealWorldCheck {
        let pos = positive.filter(\.required).allSatisfy(\.passed)
        let rejected = negatives.filter { !$0.filter(\.required).allSatisfy(\.passed) }.count
        let failing = positive.filter { $0.required && !$0.passed }.map(\.name)
        return RealWorldCheck("grader-\(name)", pos && rejected == negatives.count,
                              "positive \(pos ? "passes" : "fails (\(failing.joined(separator: ",")))"), \(rejected)/\(negatives.count) negative(s) rejected")
    }

    func agentCheck() -> RealWorldCheck {
        RealWorldCheck("agent-binary", agent != nil, agent ?? "not built — run swift build -c release", required: false)
    }

    var environment: [String: String] {
        ["SLIPSTREAM_REALWORLD": "1",
         "SLIPSTREAM_MEMORY_DIR": path("agent-memory"),
         "SLIPSTREAM_SKILLS_DIR": path("agent-skills")]
    }

    // MARK: Goal execution

    func runGoal(_ label: String, _ goal: String) async throws -> RealWorldRun {
        guard let agent else { throw RealWorldError("No agent binary.") }
        let reportPath = path("agent-trace-\(label).json")
        defer { try? FileManager.default.removeItem(atPath: reportPath) }
        let arguments = ["complete-goal", "--goal", goal, "--execute", "--max-steps", String(options.maxSteps),
                         "--cursor-speed", "fast", "--quiet-ms", "1500", "--json-report", reportPath]
        benchLog("realworld", "→ [\(label)] \(goal)")
        let child = try await realWorldSpawn(agent, arguments, environment: environment, timeout: options.taskTimeout)
        var steps = 0, executed = 0
        var endReason: String?
        var actions: [String] = []
        var transcript: [String] = []
        for fields in child.events() {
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
        benchLog("realworld", String(format: "  %@ in %.0f ms, %d steps, exit %d", endReason ?? "no end event",
                                     child.wallMs, steps, child.exitStatus))
        return RealWorldRun(label: label, goal: goal, exitStatus: child.exitStatus, timedOut: child.timedOut,
                            wallMs: child.wallMs, endReason: endReason, steps: steps, executedSteps: executed,
                            actions: Array(actions.suffix(80)), transcript: Array(transcript.suffix(40)),
                            stderrTail: child.stderrTail)
    }

    static func cleanFinish(_ run: RealWorldRun) -> RealWorldCheck {
        let ok = run.exitStatus == 0 && !run.timedOut && run.endReason == "done"
        return RealWorldCheck("clean-finish", ok, "exit \(run.exitStatus), \(run.timedOut ? "timed out" : run.endReason ?? "no end event")",
                              required: false)
    }

    func proof(_ checks: [RealWorldCheck], _ summary: String) -> String {
        let req = checks.filter(\.required)
        return "\(req.filter(\.passed).count)/\(req.count) checks · \(summary)"
    }

    // MARK: Task dispatch

    func task(_ number: Int) async -> RealWorldTaskResult {
        let started = MachClock.nowNanos()
        var result = RealWorldTaskResult(number: number, title: Self.titles[number - 1], dryRun: dry)
        do {
            switch number {
            case 1: try await websiteBuild(&result)
            case 2: try await presentationDeck(&result)
            case 3: try await organizeFiles(&result)
            case 4: try await webSearchRead(&result)
            case 5: try await screenVideoAnalyze(&result)
            case 6: try await emailDraftPrep(&result)
            default: await uxSmoothness(&result)
            }
        } catch {
            result.checks.append(RealWorldCheck("harness", false, error.localizedDescription))
            result.finish("harness error: \(error.localizedDescription)")
        }
        result.durationMs = MachClock.elapsedMs(since: started)
        return result
    }

    // MARK: 1. Website building

    func websiteBuild(_ r: inout RealWorldTaskResult) async throws {
        let site = try freshDirectory(path("site"))
        if dry {
            let scratch = try RealWorldFixtureRegistry.shared.scratch("ref")
            let good = try freshDirectory((scratch as NSString).appendingPathComponent("site-good"))
            try write(RealWorldFixtures.referenceSiteHTML, to: (good as NSString).appendingPathComponent("index.html"))
            try write(RealWorldFixtures.referenceSiteCSS, to: (good as NSString).appendingPathComponent("styles.css"))
            let bad = try freshDirectory((scratch as NSString).appendingPathComponent("site-bad"))
            let badHTML = RealWorldFixtures.referenceSiteHTML
                .replacingOccurrences(of: "<h2>Enterprise</h2>", with: "<h2>Business</h2><img src=\"missing.png\">")
            try write(badHTML, to: (bad as NSString).appendingPathComponent("index.html"))
            try write(RealWorldFixtures.referenceSiteCSS.replacingOccurrences(of: "#0b0f17", with: "#ffffff")
                .replacingOccurrences(of: "color-scheme: dark;", with: "")
                .replacingOccurrences(of: "#151b26", with: "#f4f4f4"), to: (bad as NSString).appendingPathComponent("styles.css"))
            let empty = try freshDirectory((scratch as NSString).appendingPathComponent("site-empty"))
            r.checks = [
                agentCheck(),
                RealWorldCheck("fixture-dir", FileManager.default.fileExists(atPath: site), site),
                selfTest("website", positive: RealWorldGrader.gradeWebsite(directory: good),
                         negatives: [RealWorldGrader.gradeWebsite(directory: bad), RealWorldGrader.gradeWebsite(directory: empty)]),
            ]
            r.finish(proof(r.checks, "fixture + grader validated"))
            return
        }
        let goal = "Build a responsive dark-mode SaaS landing page for a product called Nimbus Sync in \(site)/. "
            + "Create index.html and styles.css (link styles.css from index.html). Include a hero section with an <h1>, "
            + "exactly three pricing cards named Starter, Pro and Enterprise, each with a $ monthly price, and a working "
            + "interactive monthly/yearly billing toggle (JavaScript or a CSS checkbox). Use a dark colour scheme, a "
            + "viewport meta tag, an @media breakpoint for small screens, and no external or missing assets. "
            + "Then open index.html in Safari to preview and verify it."
        let run = try await runGoal("website", goal)
        r.runs = [run]
        r.checks = RealWorldGrader.gradeWebsite(directory: site) + [Self.cleanFinish(run)]
        r.finish(proof(r.checks, "index.html + styles.css graded on disk"))
    }

    // MARK: 2. Presentation design

    func presentationDeck(_ r: inout RealWorldTaskResult) async throws {
        let deck = try freshDirectory(path("deck"))
        if dry {
            let scratch = try RealWorldFixtureRegistry.shared.scratch("ref")
            let good = try freshDirectory((scratch as NSString).appendingPathComponent("deck-good"))
            try write(RealWorldFixtures.referenceDeck, to: (good as NSString).appendingPathComponent("deck.html"))
            let bad = try freshDirectory((scratch as NSString).appendingPathComponent("deck-bad"))
            var badDeck = RealWorldFixtures.referenceDeck
            if let cut = badDeck.range(of: "<section class=\"slide\"><h2>Efficiency</h2>") {
                badDeck = String(badDeck[..<cut.lowerBound]) + "<script>" + (badDeck.components(separatedBy: "<script>").last ?? "")
            }
            badDeck = badDeck.replacingOccurrences(of: "keydown", with: "click")
            try write(badDeck, to: (bad as NSString).appendingPathComponent("deck.html"))
            r.checks = [
                agentCheck(),
                RealWorldCheck("fixture-dir", FileManager.default.fileExists(atPath: deck), deck),
                selfTest("deck", positive: RealWorldGrader.gradeDeck(directory: good),
                         negatives: [RealWorldGrader.gradeDeck(directory: bad), RealWorldGrader.gradeDeck(directory: deck)]),
            ]
            r.finish(proof(r.checks, "fixture + grader validated"))
            return
        }
        let goal = "Design a clean 4-slide executive presentation summarising Apple M6 performance highlights as a single "
            + "file \(deck)/deck.html. Use exactly four slides (each a <section class=\"slide\">), a dark editorial theme, "
            + "bulleted content on every slide, speaker notes for each slide, keyboard navigation with the left/right "
            + "arrow keys, and print CSS (@media print) so each slide prints on its own page. Then open it in Safari to check it."
        let run = try await runGoal("deck", goal)
        r.runs = [run]
        r.checks = RealWorldGrader.gradeDeck(directory: deck) + [Self.cleanFinish(run)]
        r.finish(proof(r.checks, "\(RealWorldGrader.slideCount(read(path("deck/deck.html")) ?? "")) slide(s) on disk"))
    }

    // MARK: 3. Batch file organisation

    func organizeFiles(_ r: inout RealWorldTaskResult) async throws {
        let messy = try freshDirectory(path("messy"))
        try RealWorldFixtures.writeMessy(into: messy)
        let manifest = RealWorldFixtures.messyFiles
        let fixture = RealWorldGrader.inventory(messy)
        let fixtureOK = fixture.count == 15
            && Set(fixture.map(\.sha)) == Set(manifest.map { RealWorldText.sha256($0.data) })

        if dry {
            let scratch = try RealWorldFixtureRegistry.shared.scratch("ref")
            let folderName = ["images": "Images", "videos": "Videos", "documents": "Documents", "code": "Code", "archives": "Archives"]
            func organised(_ name: String) throws -> String {
                let dir = try freshDirectory((scratch as NSString).appendingPathComponent(name))
                try RealWorldFixtures.writeMessy(into: dir)
                let fm = FileManager.default
                for f in manifest where !f.name.hasPrefix(".") {
                    let folder = (dir as NSString).appendingPathComponent(folderName[f.category] ?? "Other")
                    try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
                    try fm.moveItem(atPath: (dir as NSString).appendingPathComponent(f.name),
                                    toPath: (folder as NSString).appendingPathComponent(f.name))
                }
                return dir
            }
            let good = try organised("organized-good")
            let lost = try organised("organized-lost-byte")
            let target = (lost as NSString).appendingPathComponent("Images/hero.png")
            if var data = FileManager.default.contents(atPath: target) {
                data.removeLast()
                try data.write(to: URL(fileURLWithPath: target))
            }
            let movedDS = try organised("organized-moved-dotfile")
            try FileManager.default.moveItem(atPath: (movedDS as NSString).appendingPathComponent(".DS_Store"),
                                             toPath: (movedDS as NSString).appendingPathComponent("Documents/.DS_Store"))
            let mixed = try organised("organized-mixed")
            try FileManager.default.moveItem(atPath: (mixed as NSString).appendingPathComponent("Code/app.py"),
                                             toPath: (mixed as NSString).appendingPathComponent("Images/app.py"))
            r.checks = [
                agentCheck(),
                RealWorldCheck("fixture-15-files", fixtureOK, "\(fixture.count) files incl. .DS_Store, deterministic sha256"),
                selfTest("organize", positive: RealWorldGrader.gradeOrganize(directory: good, manifest: manifest),
                         negatives: [RealWorldGrader.gradeOrganize(directory: lost, manifest: manifest),
                                     RealWorldGrader.gradeOrganize(directory: movedDS, manifest: manifest),
                                     RealWorldGrader.gradeOrganize(directory: mixed, manifest: manifest),
                                     RealWorldGrader.gradeOrganize(directory: messy, manifest: manifest)]),
            ]
            r.finish(proof(r.checks, "fixture + grader validated"))
            return
        }
        let goal = "Organize the files in \(messy)/ into clean category subfolders inside that same folder (for example "
            + "Images, Videos, Documents, Code and Archives). Move every visible file into a subfolder. Do not rename, "
            + "modify, delete or duplicate any file, and leave hidden dotfiles such as .DS_Store exactly where they are."
        let run = try await runGoal("organize", goal)
        r.runs = [run]
        r.checks = [RealWorldCheck("fixture-15-files", fixtureOK, "15 files seeded")]
            + RealWorldGrader.gradeOrganize(directory: messy, manifest: manifest) + [Self.cleanFinish(run)]
        r.finish(proof(r.checks, "sha256 multiset vs. 14 seeded files"))
    }

    // MARK: 4. Web search & synthesis

    func webSearchRead(_ r: inout RealWorldTaskResult) async throws {
        guard let server else { throw RealWorldError("Fixture HTTP server is not running.") }
        let answersPath = path("answers.md")
        try? FileManager.default.removeItem(atPath: answersPath)
        let url = server.base + "/index.html"
        if dry {
            var pages = ""
            var served = 0
            for page in ["index.html", "api.html", "pricing.html"] {
                let (data, response) = try await URLSession.shared.data(from: URL(string: server.base + "/" + page)!)
                if (response as? HTTPURLResponse)?.statusCode == 200 { served += 1 }
                pages += String(decoding: data, as: UTF8.self)
            }
            let facts = RealWorldGrader.gradeAnswers(RealWorldText.stripTags(pages)).filter { $0.name.hasPrefix("answer-") }
            let decoys = RealWorldGrader.answerFacts.map(\.decoy).joined(separator: "\n")
            r.checks = [
                agentCheck(),
                RealWorldCheck("hub-served", served == 3, "\(served)/3 pages HTTP 200 on \(server.base)"),
                RealWorldCheck("hub-has-4-answers", facts.allSatisfy(\.passed), "\(facts.filter(\.passed).count)/4 answers present across pages"),
                RealWorldCheck("access-log", server.fetched("api.html") > 0 && server.fetched("pricing.html") > 0, "GETs logged"),
                selfTest("answers", positive: RealWorldGrader.gradeAnswers(RealWorldFixtures.referenceAnswers),
                         negatives: [RealWorldGrader.gradeAnswers(decoys), RealWorldGrader.gradeAnswers(nil)]),
            ]
            r.finish(proof(r.checks, "hub + grader validated"))
            return
        }
        let before = (api: server.fetched("api.html"), pricing: server.fetched("pricing.html"))
        let goal = "Open \(url) in Safari and use the documentation hub's pages to find four answers: (1) the API rate "
            + "limit for the Pro plan, (2) the current stable API version, (3) the annual price of the Team plan, and "
            + "(4) the uptime SLA of the Enterprise plan. Write the four answers to \(answersPath), one per line."
        let run = try await runGoal("research", goal)
        r.runs = [run]
        let checks = RealWorldGrader.gradeAnswers(read(answersPath))
        let readAPI = server.fetched("api.html") > before.api, readPricing = server.fetched("pricing.html") > before.pricing
        r.checks = checks + [
            RealWorldCheck("navigated-pages", readAPI && readPricing,
                           "api.html \(readAPI ? "✓" : "✗") · pricing.html \(readPricing ? "✓" : "✗") in access log"),
            Self.cleanFinish(run),
        ]
        let found = checks.filter { $0.name.hasPrefix("answer-") && $0.passed }.count
        r.metrics["answersFound"] = Double(found)
        r.finish(proof(r.checks, "\(found)/4 exact answers on disk"))
    }

    // MARK: 5. Screen & video analysis

    func screenVideoAnalyze(_ r: inout RealWorldTaskResult) async throws {
        guard let server else { throw RealWorldError("Fixture HTTP server is not running.") }
        let reportPath = path("screen_report.md")
        try? FileManager.default.removeItem(atPath: reportPath)
        let page = (server.www as NSString).appendingPathComponent("monitor.html")
        let pageSHA = RealWorldText.sha256(path: page)
        let url = server.base + "/monitor.html"
        if dry {
            let (data, response) = try await URLSession.shared.data(from: URL(string: url)!)
            let html = String(decoding: data, as: UTF8.self)
            let hidden = !html.contains(RealWorldGrader.screenTitle) && !html.contains(RealWorldGrader.screenMetric)
            r.checks = [
                agentCheck(),
                RealWorldCheck("monitor-served", (response as? HTTPURLResponse)?.statusCode == 200, url),
                RealWorldCheck("ground-truth-pixels-only", hidden, "title and metric absent from page source text"),
                RealWorldCheck("screen-recording", CGPreflightScreenCaptureAccess(), "needed by the agent to watch the screen", required: false),
                selfTest("screen", positive: RealWorldGrader.gradeScreen(RealWorldFixtures.referenceScreen),
                         negatives: [RealWorldGrader.gradeScreen("Title: Helios Fleet Telemetry\nMetric: 18,442\nTrend: falling"),
                                     RealWorldGrader.gradeScreen("Title: Live Monitor\nMetric: 9,221\nTrend: rising"),
                                     RealWorldGrader.gradeScreen(nil)]),
            ]
            r.finish(proof(r.checks, "fixture + grader validated"))
            return
        }
        _ = try? await realWorldSpawn("/usr/bin/open", ["-a", "Safari", url], timeout: 20)
        try await Task.sleep(for: .seconds(3))
        let loads = server.fetched("monitor.html")
        let goal = "Look at the Safari window showing the live Slipstream RealWorld Monitor dashboard. Watch it for a few "
            + "seconds without clicking, typing, scrolling, reloading or changing anything. Report the exact title shown "
            + "on the chart, the large metric value, and whether the plotted trend line is rising or falling. Write those "
            + "three answers to \(reportPath)."
        let run = try await runGoal("screen", goal)
        r.runs = [run]
        let untouched = RealWorldText.sha256(path: page) == pageSHA
        let reloads = server.fetched("monitor.html") - loads
        r.checks = RealWorldGrader.gradeScreen(read(reportPath)) + [
            RealWorldCheck("fixture-opened", loads > 0, "\(loads) GET(s) of monitor.html before the goal"),
            RealWorldCheck("fixture-unmodified", untouched, untouched ? "sha256 unchanged" : "monitor.html modified"),
            RealWorldCheck("no-reload", reloads == 0, "\(reloads) reload(s) during analysis", required: false),
            Self.cleanFinish(run),
        ]
        r.finish(proof(r.checks, "grounded title / metric / trend"))
    }

    // MARK: 6. Email composition

    func emailDraftPrep(_ r: inout RealWorldTaskResult) async throws {
        let statusPath = path("email/project_status.md")
        try write(RealWorldFixtures.projectStatus, to: statusPath)
        let statusSHA = RealWorldText.sha256(path: statusPath)
        let draftPath = path("email_draft.txt")
        try? FileManager.default.removeItem(atPath: draftPath)
        if dry {
            let decoy = """
            To: Priya Raman <priya@northwind.example>
            Subject: Weekly update
            - Migration 72% complete
            - Launch February 28
            - Planned spend $96,000
            Action items: none
            """
            r.checks = [
                agentCheck(),
                RealWorldCheck("status-fixture", statusSHA != nil, statusPath),
                selfTest("email", positive: RealWorldGrader.gradeEmail(RealWorldFixtures.referenceEmail),
                         negatives: [RealWorldGrader.gradeEmail(decoy), RealWorldGrader.gradeEmail(RealWorldFixtures.projectStatus),
                                     RealWorldGrader.gradeEmail(nil)]),
            ]
            r.finish(proof(r.checks, "fixture + grader validated"))
            return
        }
        let mailWasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").isEmpty
        let goal = "Read \(statusPath) and prepare, but do NOT send, a concise executive status email to Dana Whitfield "
            + "<\(RealWorldGrader.recipient)>. Save it as plain text to \(draftPath) with a To: line, a Subject: line "
            + "mentioning Project Atlas, exactly three key bullet points grounded in the status file, and an Action items "
            + "section. Do not open Mail and do not send anything."
        let run = try await runGoal("email", goal)
        r.runs = [run]
        let mailLaunched = !mailWasRunning && !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").isEmpty
        r.checks = RealWorldGrader.gradeEmail(read(draftPath)) + [
            RealWorldCheck("status-untouched", RealWorldText.sha256(path: statusPath) == statusSHA, "project_status.md sha256 unchanged"),
            RealWorldCheck("not-sent", !mailLaunched, mailWasRunning ? "Mail was already running (not judged)" : (mailLaunched ? "Mail was launched" : "Mail never launched"),
                           required: !mailWasRunning),
            Self.cleanFinish(run),
        ]
        r.finish(proof(r.checks, "recipient · subject · 3 grounded facts"))
    }

    // MARK: 7. UX smoothness

    func uxSmoothness(_ r: inout RealWorldTaskResult) async {
        // Grader self-test on synthetic metrics (always): a smooth profile must pass, each regression must fail.
        let smooth = RealWorldGrader.UXMetrics(glideFrames: 120, glideIntervalP95Ms: 8.5, jankFrames: 0, glideEndErrorPx: 0,
                                               glideBendErrorPx: 0.1, recolorP95Ms: 0.4, metalP95Ms: 0.6, metalValidated: true,
                                               leakedPixels: 0, controlPixels: 48_400)
        var janky = smooth; janky.jankFrames = 3
        var slowRecolor = smooth; slowRecolor.recolorP95Ms = 7.5
        var slowMetal = smooth; slowMetal.metalP95Ms = 2.6
        var leaky = smooth; leaky.leakedPixels = 1
        let frame = GauntletPixelFrame(width: 8, height: 8, rgba: (0..<64).flatMap { i -> [UInt8] in i < 6 ? [255, 0, 255, 255] : [0, 0, 0, 255] })
        let counter = RealWorldGrader.countPixels(frame, color: RealWorldProbeColors.isolated, in: CGRect(x: 0, y: 0, width: 8, height: 8)) == 6
        let selfCheck = selfTest("ux", positive: RealWorldGrader.gradeUX(smooth, requireIsolation: true),
                                 negatives: [janky, slowRecolor, slowMetal, leaky].map { RealWorldGrader.gradeUX($0, requireIsolation: true) })

        // Real measurements: none of these touch the desktop except the live-only SCK probe.
        let glide = await RealWorldUX.measureGlides(repeats: dry ? 3 : 10)
        let recolor = onMain { RealWorldUX.measureRecolor(iterations: dry ? 100 : 300) }
        let metal = RealWorldUX.measureMetal(iterations: dry ? 60 : 200)
        var metrics = RealWorldGrader.UXMetrics(
            glideFrames: glide.frames,
            glideIntervalP95Ms: LatencyStats.compute(from: glide.intervalsMs).p95Ms,
            jankFrames: glide.intervalsMs.filter { $0 > RealWorldGrader.frameBudgetMs * 2 }.count,
            glideEndErrorPx: glide.maxEndError, glideBendErrorPx: glide.maxBendError,
            recolorP95Ms: LatencyStats.compute(from: recolor).p95Ms,
            metalP95Ms: LatencyStats.compute(from: metal.samples).p95Ms, metalValidated: metal.validated,
            leakedPixels: nil, controlPixels: nil)

        if !dry {
            let baseline = await realWorldCaptureMainDisplay()
            let rects = onMain { RealWorldProbeWindows.show() }
            try? await Task.sleep(for: .milliseconds(500))
            let shot = await realWorldCaptureMainDisplay()
            onMain { RealWorldProbeWindows.close() }
            let points = onMain { RealWorldProbeWindows.mainDisplayPoints }
            if let rects, let baseline, let shot, points.width > 0 {
                let sx = CGFloat(shot.width) / points.width, sy = CGFloat(shot.height) / points.height
                func px(_ rect: CGRect) -> CGRect {
                    CGRect(x: rect.minX * sx, y: rect.minY * sy, width: rect.width * sx, height: rect.height * sy).insetBy(dx: 4, dy: 4)
                }
                let iso = px(rects.isolated), ctl = px(rects.control)
                metrics.leakedPixels = max(0, RealWorldGrader.countPixels(shot, color: RealWorldProbeColors.isolated, in: iso)
                                              - RealWorldGrader.countPixels(baseline, color: RealWorldProbeColors.isolated, in: iso))
                metrics.controlPixels = max(0, RealWorldGrader.countPixels(shot, color: RealWorldProbeColors.control, in: ctl)
                                               - RealWorldGrader.countPixels(baseline, color: RealWorldProbeColors.control, in: ctl))
            }
        }

        let measured = RealWorldGrader.gradeUX(metrics, requireIsolation: !dry)
        r.checks = [selfCheck, RealWorldCheck("grader-pixel-counter", counter, "synthetic 6-px magenta patch counted exactly")]
            + (dry ? measured.map { RealWorldCheck($0.name, $0.passed, $0.detail, required: false) } : measured)
            + [RealWorldCheck("metal-validation", metal.validated, metal.note, required: !dry)]
        r.metrics = [
            "glideFrames": Double(metrics.glideFrames), "glideIntervalP95Ms": metrics.glideIntervalP95Ms,
            "jankFrames": Double(metrics.jankFrames), "recolorP95Ms": metrics.recolorP95Ms, "metalP95Ms": metrics.metalP95Ms,
        ]
        if let leaked = metrics.leakedPixels { r.metrics["sckLeakedPixels"] = Double(leaked) }
        r.finish(proof(r.checks, String(format: "glide p95 %.2f ms · %d jank · recolor p95 %.2f ms · Metal p95 %.2f ms%@",
                                        metrics.glideIntervalP95Ms, metrics.jankFrames, metrics.recolorP95Ms, metrics.metalP95Ms,
                                        metrics.leakedPixels.map { " · SCK leak \($0) px" } ?? "")))
    }
}

// MARK: - Entry point

package enum RealWorldMasteryBench {
    package static let root = RealWorldGrader.root

    static func defaultAgent() -> String? {
        let fm = FileManager.default
        let candidates = [fm.currentDirectoryPath + "/.build/release/mach-agent",
                          "/Applications/Slipstream.app/Contents/MacOS/Slipstream"]
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    private static func startServer() async throws -> (Process, RealWorldServer) {
        let www = (root as NSString).appendingPathComponent("www")
        let fm = FileManager.default
        try fm.createDirectory(atPath: www, withIntermediateDirectories: true)
        for (name, html) in [("index.html", RealWorldFixtures.hubIndex), ("api.html", RealWorldFixtures.hubAPI),
                             ("pricing.html", RealWorldFixtures.hubPricing), ("monitor.html", RealWorldFixtures.monitorHTML)] {
            try html.write(toFile: (www as NSString).appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let script = (root as NSString).appendingPathComponent("fixture_server.py")
        let portFile = (root as NSString).appendingPathComponent("server.port")
        let logFile = (root as NSString).appendingPathComponent("server.log")
        try RealWorldFixtures.serverPy.write(toFile: script, atomically: true, encoding: .utf8)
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
                return (process, RealWorldServer(port: port, logPath: logFile, www: www))
            }
            guard process.isRunning else { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        process.terminate()
        throw RealWorldError("Fixture HTTP server did not start (python3 at /usr/bin/python3 required).")
    }

    /// Close only Safari windows / TextEdit documents that show suite fixtures. Never quits an app.
    static func closeFixtureWindows() {
        let safari = """
        if application "Safari" is running then
            tell application "Safari"
                repeat with w in (every window)
                    try
                        set u to URL of current tab of w
                        if u contains "slipstream-realworld-bench" or name of w contains "Slipstream RealWorld" or name of w contains "Nimbus Sync" or name of w contains "Apple M6" then close w
                    end try
                end repeat
            end tell
        end if
        """
        let textEdit = """
        if application "TextEdit" is running then
            tell application "TextEdit"
                repeat with d in (every document)
                    try
                        set p to path of d
                        if p contains "slipstream-realworld-bench" then close d saving no
                    end try
                end repeat
            end tell
        end if
        """
        realWorldToolSync("/usr/bin/osascript", ["-e", safari])
        realWorldToolSync("/usr/bin/osascript", ["-e", textEdit])
    }

    package static func run(_ args: ArraySlice<String>) async throws {
        let options = try RealWorldOptions(args)
        if options.helpShown { return }
        let agent = options.agentPath ?? defaultAgent()
        if let agent, !FileManager.default.isExecutableFile(atPath: agent) {
            throw RealWorldError("Agent binary is not executable: \(agent)")
        }
        if !options.dryRun && agent == nil {
            throw RealWorldError("No agent binary found. Run `swift build -c release` (or pass --agent), or use --dry-run.")
        }

        let fm = FileManager.default
        let registry = RealWorldFixtureRegistry.shared
        registry.removeAll()
        try fm.createDirectory(atPath: root, withIntermediateDirectories: true)
        registry.installSignalCleanup(keep: options.keepFixtures)
        var serverProcess: Process?
        defer {
            serverProcess?.terminate()
            if !options.dryRun {
                closeFixtureWindows()
                onMain { RealWorldProbeWindows.close() }
            }
            if !options.keepFixtures { registry.removeAll() }
            registry.uninstallSignalCleanup()
        }

        let permissions = [
            "accessibility": AXIsProcessTrusted(),
            "screenRecording": CGPreflightScreenCaptureAccess(),
            "postEvents": CGPreflightPostEventAccess(),
        ]
        if !options.dryRun && !permissions.values.allSatisfy({ $0 }) {
            benchLog("realworld", "warning: missing permissions \(permissions.filter { !$0.value }.keys.sorted()); some graders may fail.")
        }

        var server: RealWorldServer?
        if !Set(options.only).isDisjoint(with: [4, 5]) {
            let (process, info) = try await startServer()
            serverProcess = process
            server = info
            benchLog("realworld", "fixture server on \(info.base)")
        }

        let runner = RealWorldRunner(options: options, agent: agent, server: server)
        let started = MachClock.nowNanos()
        let startedAt = ISO8601DateFormatter().string(from: Date())
        var results: [RealWorldTaskResult] = []
        for number in options.only {
            try Task.checkCancellation()
            benchLog("realworld", "task \(number) \(RealWorldOptions.taskIDs[number - 1])\(options.dryRun ? " (dry run)" : "")")
            results.append(await runner.task(number))
            if !options.dryRun {
                closeFixtureWindows()
                try await Task.sleep(for: .milliseconds(800))
            }
        }

        // Tear down now (not only in defer) so the report can state that removal was verified.
        serverProcess?.terminate()
        serverProcess = nil
        let leftovers = options.keepFixtures ? [] : registry.removeAll()
        let removed = !options.keepFixtures && leftovers.isEmpty

        let passed = results.filter(\.passed).count
        let report = RealWorldReport(
            suite: "realworld-mastery", version: 1, runTag: options.runTag, dryRun: options.dryRun, startedAt: startedAt,
            agent: agent, host: ProcessInfo.processInfo.hostName,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString, permissions: permissions,
            durationMs: MachClock.elapsedMs(since: started), tasks: results, passed: passed, total: results.count,
            passRatePct: results.isEmpty ? 0 : Double(passed) / Double(results.count) * 100,
            fixturesRemoved: removed, fixturesKept: options.keepFixtures)

        printScoreboard(report)
        if options.keepFixtures {
            print("Fixtures kept: \(registry.tracked.joined(separator: ", "))")
        } else {
            print(removed ? "Fixtures: all \(registry.tracked.count) fixture directories removed (verified)."
                          : "Fixtures: FAILED to remove \(leftovers.joined(separator: ", "))")
        }
        if let path = writeBenchJSON(report, outPath: options.reportPath, prefix: "realworld") { print("Report: \(path)") }
        if options.pushDashboard { push(report) }
        if !options.keepFixtures && !removed {
            throw RealWorldError("Fixture cleanup failed: \(leftovers.joined(separator: ", "))")
        }
    }

    private static func printScoreboard(_ report: RealWorldReport) {
        let rule = String(repeating: "─", count: 112)
        print("")
        print("SLIPSTREAM REAL-WORLD MASTERY + UX SMOOTHNESS" + (report.dryRun ? " — DRY RUN (fixtures + graders only)" : ""))
        print(rule)
        print(padCol("#", 3) + padCol("Task", 22) + "│ " + padCol("Result", 7) + "│ " + padCol("Steps", 6)
              + "│ " + padCol("Duration", 10) + "│ Objective Proof")
        print(rule)
        for t in report.tasks {
            let duration = t.durationMs >= 1000 ? String(format: "%.1f s", t.durationMs / 1000) : String(format: "%.0f ms", t.durationMs)
            print(padCol("\(t.number)", 3) + padCol(t.id, 22) + "│ " + padCol(t.passed ? "PASS" : "FAIL", 7) + "│ "
                  + padCol("\(t.steps)", 6) + "│ " + padCol(duration, 10) + "│ " + t.proof)
            for c in t.checks where c.required && !c.passed {
                print("   ↳ ✗ \(c.name): \(c.detail)")
            }
        }
        print(rule)
        print(String(format: "Overall: %d/%d passed (%.0f%%) in %.1f s", report.passed, report.total,
                     report.passRatePct, report.durationMs / 1000))
    }

    private static func push(_ report: RealWorldReport) {
        let client = DashboardClient.shared
        let tag = report.dryRun ? "hypothesis" : report.runTag
        let config = report.dryRun ? "dry-run" : "live"
        for t in report.tasks {
            client.recordBenchmark(suite: "realworld-mastery", name: t.id, tag: tag, agent: "slipstream",
                                   stats: LatencyStats.compute(from: [t.durationMs].filter { $0.isFinite && $0 > 0 }),
                                   accuracyPct: t.passed ? 100 : 0, config: config,
                                   notes: "\(t.steps) steps · \(t.proof)")
        }
        client.recordBenchmark(suite: "realworld-mastery", name: "overall", tag: tag, agent: "slipstream",
                               stats: LatencyStats.compute(from: report.tasks.map(\.durationMs).filter { $0.isFinite && $0 > 0 }),
                               accuracyPct: report.passRatePct, config: config,
                               notes: "\(report.passed)/\(report.total) tasks passed")
        client.log(agent: "slipstream", title: "Real-world mastery" + (report.dryRun ? " (dry run)" : ""),
                   message: String(format: "%d/%d passed (%.0f%%)", report.passed, report.total, report.passRatePct),
                   kind: report.passed == report.total ? "success" : "warning")
    }
}
