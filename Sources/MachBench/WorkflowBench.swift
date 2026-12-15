// WorkflowBench.swift — Benchmark D: real, repeatable macOS workflows.
//
// All fixtures live in /tmp/mach-workflow-bench (wiped before and, unless --keep-fixtures,
// after the run). No user file is read or written. Every task is verified from real
// filesystem / app state, never from the driver's own claims.
//
// Drivers:
//   builtin  — mach-bench's scripted reference driver: live AX lookups + real CGEvent clicks and
//              keystrokes, gated so input can only land in the fixture / TextEdit draft window.
//              This measures the PRIMITIVES of the stack end-to-end, not a planner; its timings
//              are not comparable to an AI agent's OSWorld time.
//   external — mach-bench only sets up fixtures, prints the instruction and verifies the outcome;
//              an external agent (e.g. mach-agent) performs the task. Use this for agent scores.

import Foundation
import AppKit
import ApplicationServices
import ScreenCaptureKit
import Vision
import MachShared

let workflowRoot = URL(fileURLWithPath: "/tmp/mach-workflow-bench", isDirectory: true)

struct WorkflowOptions {
    var driver = "builtin"
    var tasks: Set<Int> = [1, 2, 3, 4, 5]
    var taskTimeout: Double? = nil
    var keepFixtures = false
    var runTag = "measured"
    var pushDashboard = false
    var outPath: String? = nil
    var holoURL = "http://127.0.0.1:4790/ground"
}

struct StepTiming: Codable { let step: String; let ms: Double }

struct WorkflowTaskResult: Codable {
    let id: Int
    let name: String
    var status = "fail"            // pass | fail | skipped
    var durationSec: Double = 0
    var steps: [StepTiming] = []
    var verification = ""
    var details: [String: String] = [:]
    var error: String? = nil
}

struct RoutingDecision: Codable {
    let command: String
    let expected: String           // local | cloud
    let route: String              // local | cloud
    let tier: String               // shortcut | control | ax | ocr | local-ai | cloud
    let correct: Bool
    let resolveMs: Double
    let detail: String
}

struct WorkflowReport: Codable {
    let suite: String
    let benchmark: String
    let timestamp: String
    let driver: String
    let runTag: String
    let tasks: [WorkflowTaskResult]
    let completionPct: Double
    let avgDurationSec: Double
    let skydiveOSWorldAvgSec: Double
    let localResolutionPct: Double?
    let cloudEscalationPct: Double?
    let routingAccuracyPct: Double?
    let routing: [RoutingDecision]
    let permissions: [String: Bool]
    let methodology: [String]
}

// MARK: - Fixture window (multi-step form, recovery target, routing panel)

private final class StrayClickView: NSView {
    var onStray: (() -> Void)?
    override var isFlipped: Bool { true }
    override func mouseDown(with event: NSEvent) { onStray?() }
}

@MainActor
final class WorkflowFixture: NSObject {
    let window: NSWindow
    private let content: StrayClickView
    private var sheet: NSWindow?
    private(set) var step = 0
    private(set) var exported = false
    private(set) var recoverPresses = 0
    private(set) var strayClicks = 0
    var moveAfterRecoverPress = false  // external-driver mode: fixture moves itself
    let exportURL: URL

    private var nameField = NSTextField()
    private var emailField = NSTextField()
    private var subscribe = NSButton()
    private var plan = NSPopUpButton()

    init(exportURL: URL) {
        self.exportURL = exportURL
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 340),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        content = StrayClickView(frame: NSRect(x: 0, y: 0, width: 520, height: 340))
        super.init()
        window.title = "Mach Workflow Fixture"
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.contentView = content
        content.onStray = { [weak self] in self?.strayClicks += 1 }
    }

    var keyWindowIsFixture: Bool {
        NSApp.isActive && (NSApp.keyWindow === window || (sheet != nil && NSApp.keyWindow === sheet))
    }
    var planTitle: String { plan.titleOfSelectedItem ?? "" }
    var frameCG: CGRect {  // window frame in CG (top-left) global coords
        let f = window.frame
        let mainH = NSScreen.screens.first?.frame.height ?? f.maxY
        return CGRect(x: f.minX, y: mainH - f.maxY, width: f.width, height: f.height)
    }

    func show() {
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        NSApp.activate()
    }

    func close() {
        if let s = sheet { window.endSheet(s) }
        window.orderOut(nil)
    }

    private func reset() {
        content.subviews.forEach { $0.removeFromSuperview() }
    }

    private func label(_ s: String, _ x: CGFloat, _ y: CGFloat, size: CGFloat = 13, bold: Bool = false) {
        let l = NSTextField(labelWithString: s)
        l.font = bold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size)
        l.sizeToFit()
        l.setFrameOrigin(NSPoint(x: x, y: y))
        content.addSubview(l)
    }

    private func button(_ title: String, id: String, _ x: CGFloat, _ y: CGFloat, action: Selector, width: CGFloat = 110) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .push
        b.identifier = NSUserInterfaceItemIdentifier(id)
        b.frame = NSRect(x: x, y: y, width: width, height: 32)
        content.addSubview(b)
        return b
    }

    /// Disable AutoFill / completion / substitutions so typed text lands verbatim.
    private static func hardenField(_ f: NSTextField) {
        f.isAutomaticTextCompletionEnabled = false
        f.contentType = nil
        f.allowsCharacterPickerTouchBarItem = false
    }

    var nameValue: String { nameField.stringValue }
    var emailValue: String { emailField.stringValue }

    // Step 1: Name / Email
    func showStep1() {
        reset(); step = 1
        label("Step 1 of 4 — Contact details", 24, 20, size: 15, bold: true)
        label("Name", 24, 70)
        nameField = NSTextField(frame: NSRect(x: 110, y: 66, width: 300, height: 24))
        nameField.placeholderString = "Full name"
        Self.hardenField(nameField)
        nameField.identifier = NSUserInterfaceItemIdentifier("name")
        content.addSubview(nameField)
        label("Email", 24, 110)
        emailField = NSTextField(frame: NSRect(x: 110, y: 106, width: 300, height: 24))
        emailField.placeholderString = "Email"
        Self.hardenField(emailField)
        emailField.identifier = NSUserInterfaceItemIdentifier("email")
        content.addSubview(emailField)
        _ = button("Cancel", id: "cancel1", 280, 280, action: #selector(cancelTapped))
        _ = button("Next", id: "next1", 396, 280, action: #selector(next1))
    }

    @objc private func cancelTapped() { showStep1() }
    @objc private func next1() { showStep2() }

    // Step 2: checkbox + dropdown
    func showStep2() {
        reset(); step = 2
        label("Step 2 of 4 — Preferences", 24, 20, size: 15, bold: true)
        subscribe = NSButton(checkboxWithTitle: "Subscribe to release notes", target: nil, action: nil)
        subscribe.identifier = NSUserInterfaceItemIdentifier("subscribe")
        subscribe.sizeToFit()
        subscribe.setFrameOrigin(NSPoint(x: 24, y: 70))
        content.addSubview(subscribe)
        label("Plan", 24, 116)
        plan = NSPopUpButton(frame: NSRect(x: 110, y: 110, width: 160, height: 26), pullsDown: false)
        plan.addItems(withTitles: ["Free", "Pro", "Team"])
        plan.identifier = NSUserInterfaceItemIdentifier("plan")
        content.addSubview(plan)
        _ = button("Next", id: "next2", 396, 280, action: #selector(next2))
    }

    // Step 3: confirmation modal (sheet)
    @objc private func next2() {
        step = 3
        let s = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 140), styleMask: [.titled], backing: .buffered, defer: false)
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 140))
        let l = NSTextField(labelWithString: "Export these details as JSON?")
        l.font = .boldSystemFont(ofSize: 13)
        l.frame = NSRect(x: 20, y: 90, width: 320, height: 20)
        v.addSubview(l)
        let back = NSButton(title: "Back", target: self, action: #selector(sheetBack))
        back.identifier = NSUserInterfaceItemIdentifier("back")
        back.frame = NSRect(x: 130, y: 20, width: 100, height: 32)
        let ok = NSButton(title: "Confirm", target: self, action: #selector(sheetConfirm))
        ok.identifier = NSUserInterfaceItemIdentifier("confirm")
        ok.frame = NSRect(x: 240, y: 20, width: 100, height: 32)
        v.addSubview(back); v.addSubview(ok)
        s.contentView = v
        sheet = s
        window.beginSheet(s)
    }

    @objc private func sheetBack() { if let s = sheet { window.endSheet(s); sheet = nil }; step = 2 }
    @objc private func sheetConfirm() { if let s = sheet { window.endSheet(s); sheet = nil }; showStep4() }

    // Step 4: export
    private func showStep4() {
        let snapshot: [String: Any] = ["name": nameField.stringValue, "email": emailField.stringValue,
                                       "subscribe": subscribe.state == .on, "plan": plan.titleOfSelectedItem ?? ""]
        reset(); step = 4
        label("Step 4 of 4 — Export", 24, 20, size: 15, bold: true)
        label("Ready to write \(exportURL.lastPathComponent)", 24, 70)
        pendingExport = snapshot
        _ = button("Export JSON", id: "export", 380, 280, action: #selector(exportTapped), width: 126)
    }
    private var pendingExport: [String: Any] = [:]

    @objc private func exportTapped() {
        var obj = pendingExport
        obj["exportedAt"] = ISO8601DateFormatter().string(from: Date())
        if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: exportURL, options: .atomic)
            exported = true
        }
        label("Exported ✓", 24, 110)
    }

    // Recovery target
    func showRecovery() {
        reset(); step = 10
        label("Recovery — the window moves between presses", 24, 20, size: 15, bold: true)
        _ = button("Recover Target", id: "recover", 190, 150, action: #selector(recoverTapped), width: 150)
    }

    @objc private func recoverTapped() {
        recoverPresses += 1
        if moveAfterRecoverPress { move(dx: recoverPresses % 2 == 1 ? 180 : -180, dy: recoverPresses % 2 == 1 ? -120 : 120) }
    }

    func move(dx: CGFloat, dy: CGFloat) {
        var o = window.frame.origin
        o.x += dx; o.y += dy
        window.setFrameOrigin(o)
    }

    // Routing panel (static controls only; nothing is clicked in task 5)
    func showRoutingPanel() {
        reset(); step = 20
        label("Routing panel", 24, 20, size: 15, bold: true)
        _ = button("Next", id: "r-next", 24, 60, action: #selector(noop))
        _ = button("Cancel", id: "r-cancel", 144, 60, action: #selector(noop))
        _ = button("Export JSON", id: "r-export", 264, 60, action: #selector(noop), width: 126)
        let email = NSTextField(frame: NSRect(x: 24, y: 110, width: 240, height: 24))
        email.placeholderString = "Email"
        email.identifier = NSUserInterfaceItemIdentifier("r-email")
        content.addSubview(email)
        let cb = NSButton(checkboxWithTitle: "Subscribe to release notes", target: nil, action: nil)
        cb.identifier = NSUserInterfaceItemIdentifier("r-subscribe")
        cb.sizeToFit(); cb.setFrameOrigin(NSPoint(x: 24, y: 150))
        content.addSubview(cb)
        let pop = NSPopUpButton(frame: NSRect(x: 24, y: 190, width: 160, height: 26), pullsDown: false)
        pop.addItems(withTitles: ["Free", "Pro", "Team"])
        pop.identifier = NSUserInterfaceItemIdentifier("r-plan")
        pop.setAccessibilityLabel("Plan")
        content.addSubview(pop)
        if let img = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Settings") {
            let g = NSButton(image: img, target: self, action: #selector(noop))
            g.bezelStyle = .toolbar
            g.identifier = NSUserInterfaceItemIdentifier("r-gear")
            g.frame = NSRect(x: 460, y: 14, width: 36, height: 28)
            content.addSubview(g)
        }
    }
    @objc private func noop() {}
}

func axDump(_ el: AXUIElement, depth: Int = 0, budget: inout Int) -> String {
    guard budget > 0, depth < 9 else { return "" }
    budget -= 1
    let role = AX.string(el, kAXRoleAttribute) ?? "?"
    let id = AX.string(el, kAXIdentifierAttribute).map { " id=\($0)" } ?? ""
    let title = AX.string(el, kAXTitleAttribute).map { " '\($0)'" } ?? ""
    var out = String(repeating: "  ", count: depth) + role + id + title + "\n"
    for c in AX.children(el) { out += axDump(c, depth: depth + 1, budget: &budget) }
    return out
}
func axDump(_ el: AXUIElement) -> String { var b = 200; return axDump(el, budget: &b) }

// MARK: - Runner

final class WorkflowRunner: @unchecked Sendable {
    let opts: WorkflowOptions
    private var fixture: WorkflowFixture!
    private let hid = HIDDriver()
    private let pid = getpid()
    private lazy var axApp = AXUIElementCreateApplication(pid)
    private var timeout: Double { opts.taskTimeout ?? (opts.driver == "external" ? 180 : 30) }

    init(options: WorkflowOptions) { opts = options }

    func run() async -> Int32 {
        let perms: [String: Bool] = ["accessibility": AXIsProcessTrusted(), "postEvent": CGPreflightPostEventAccess(),
                                     "screenCapture": CGPreflightScreenCaptureAccess()]
        prepareFixtureDir()
        fixture = await MainActor.run { WorkflowFixture(exportURL: workflowRoot.appendingPathComponent("export.json")) }
        AXUIElementSetMessagingTimeout(axApp, 2.0)
        hid.clickGuard = { [pid] p in windowOwnerPID(at: p) == pid }
        hid.keyGuard = { [unowned self] in onMain { self.fixture.keyWindowIsFixture } }

        var results: [WorkflowTaskResult] = []
        var routing: [RoutingDecision] = []
        let names = [1: "Native file creation & verification", 2: "Multi-step native form → export JSON",
                     3: "TextEdit draft & CMD+S save", 4: "AX + visual target recovery after window move",
                     5: "Local vs cloud routing efficiency (20 commands)"]
        for id in [1, 2, 3, 4, 5] where opts.tasks.contains(id) {
            var r = WorkflowTaskResult(id: id, name: names[id]!)
            benchLog("workflow-d", "task \(id): \(r.name) [\(opts.driver)]")
            let t0 = MachClock.nowNanos()
            do {
                switch id {
                case 1: try task1(&r)
                case 2: try task2(&r, perms: perms)
                case 3: try await task3(&r, perms: perms)
                case 4: try await task4(&r, perms: perms)
                default: routing = try await task5(&r)
                }
            } catch {
                r.status = r.status == "skipped" ? "skipped" : "fail"
                r.error = "\(error)"
            }
            r.durationSec = round3(MachClock.elapsedMs(since: t0) / 1000)
            benchLog("workflow-d", "task \(id): \(r.status.uppercased()) in \(String(format: "%.2f", r.durationSec)) s \(r.error.map { "— \($0)" } ?? "")")
            results.append(r)
        }
        await MainActor.run { fixture.close() }
        if !opts.keepFixtures { try? FileManager.default.removeItem(at: workflowRoot) }

        let attempted = results.filter { $0.status != "skipped" }
        let passed = attempted.filter { $0.status == "pass" }
        let localN = routing.filter { $0.route == "local" }.count
        let report = WorkflowReport(
            suite: "D", benchmark: "Project Mach — Benchmark D (Real macOS Repeatable Workflows)",
            timestamp: ISO8601DateFormatter().string(from: Date()), driver: opts.driver, runTag: opts.runTag,
            tasks: results,
            completionPct: attempted.isEmpty ? 0 : round3(Double(passed.count) / Double(attempted.count) * 100),
            avgDurationSec: passed.isEmpty ? 0 : round3(passed.map(\.durationSec).reduce(0, +) / Double(passed.count)),
            skydiveOSWorldAvgSec: 120,
            localResolutionPct: routing.isEmpty ? nil : round3(Double(localN) / Double(routing.count) * 100),
            cloudEscalationPct: routing.isEmpty ? nil : round3(Double(routing.count - localN) / Double(routing.count) * 100),
            routingAccuracyPct: routing.isEmpty ? nil : round3(Double(routing.filter(\.correct).count) / Double(routing.count) * 100),
            routing: routing, permissions: perms,
            methodology: [
                "Fixtures: /tmp/mach-workflow-bench only (wiped before/after). Outcomes verified from files on disk and live app state.",
                opts.driver == "builtin"
                    ? "Driver = mach-bench builtin scripted reference driver (live AX lookups + real CGEvent HID input). It measures stack primitives, NOT an AI planner; do not compare its seconds with OSWorld agent times."
                    : "Driver = external agent; mach-bench only prepared fixtures, printed instructions and verified outcomes.",
                "Input safety: every click requires the topmost on-screen window under the point to belong to the fixture process (or TextEdit for task 3); every keystroke requires the expected app frontmost with the expected window focused.",
                "durationSec = task wall time including setup and verification. avgDurationSec averages passed tasks only.",
                "Task 5 uses mach-bench's reference router (shortcut table → local control verbs → live AX label match → Vision OCR → local Holo grounding → cloud) against 20 labelled commands; it does not call MachAgent.",
            ])
        let path = writeBenchJSON(report, outPath: opts.outPath, prefix: "benchD")
        printTable(report, path: path)
        if opts.pushDashboard { push(report) }
        return passed.count == attempted.count ? 0 : 1
    }

    private func prepareFixtureDir() {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: workflowRoot.path, isDirectory: &isDir) { try? fm.removeItem(at: workflowRoot) }
        try? fm.createDirectory(at: workflowRoot, withIntermediateDirectories: true)
    }

    private func step(_ r: inout WorkflowTaskResult, _ name: String, _ body: () throws -> Void) rethrows {
        let t0 = MachClock.nowNanos()
        try body()
        r.steps.append(StepTiming(step: name, ms: round3(MachClock.elapsedMs(since: t0))))
    }

    struct TaskError: Error, CustomStringConvertible { let description: String; init(_ s: String) { description = s } }

    // MARK: Task 1 — file creation

    private func task1(_ r: inout WorkflowTaskResult) throws {
        let dir = workflowRoot.appendingPathComponent("notes", isDirectory: true)
        let file = dir.appendingPathComponent("meeting-notes.md")
        let expected = "# Mach Sync\n\n- Owner: Platform\n- Status: Ready\n- Next: Ship Benchmark D\n"
        if opts.driver == "external" {
            print("""
            ▶ TASK 1 — Create the folder \(dir.path) and inside it a file meeting-notes.md whose content is exactly:
            \(expected)
            """)
        } else {
            try step(&r, "create-dir") { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
            try step(&r, "write-note") { try expected.write(to: file, atomically: true, encoding: .utf8) }
        }
        var ok = false
        step(&r, "verify") {
            ok = waitFor(timeout: opts.driver == "external" ? timeout : 2, interval: 50_000) {
                var isDir: ObjCBool = false
                return FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir) && isDir.boolValue
                    && (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
                        == expected.trimmingCharacters(in: .whitespacesAndNewlines)
            } != nil
        }
        let type = (try? file.resourceValues(forKeys: [.contentTypeKey]))?.contentType?.identifier ?? "?"
        r.details["contentType"] = type
        r.verification = ok ? "folder exists; note content byte-identical; UTType \(type)" : "note missing or content mismatch"
        r.status = ok ? "pass" : "fail"
    }

    // MARK: Task 2 — multi-step form

    private func requireAX(_ r: inout WorkflowTaskResult, _ perms: [String: Bool]) throws {
        if opts.driver == "builtin" && !(perms["accessibility"] ?? false) {
            r.status = "skipped"
            throw TaskError("Accessibility permission not granted (needed by the builtin driver)")
        }
    }

    private func element(_ id: String, timeout: Double = 3) throws -> (AXUIElement, CGRect) {
        var found: (AXUIElement, CGRect)?
        _ = waitFor(timeout: timeout, interval: 15_000) {
            guard let el = AX.byIdentifier(axApp, id), let f = AX.frame(el), f.width > 0 else { return false }
            found = (el, f); return true
        }
        guard let found else {
            if ProcessInfo.processInfo.environment["MACH_BENCH_DEBUG"] != nil { benchLog("workflow-d", "AX tree:\n" + axDump(axApp)) }
            throw TaskError("AX element '\(id)' not found")
        }
        return found
    }

    /// Click an AX-resolved element; waits for its frame to stop moving (sheet animations).
    private func clickElement(_ id: String) throws {
        var (_, f) = try element(id)
        _ = waitFor(timeout: 1.0, interval: 40_000) {
            guard let el = AX.byIdentifier(axApp, id), let g = AX.frame(el) else { return false }
            defer { f = g }
            return g == f
        }
        try hid.click(CGPoint(x: f.midX, y: f.midY))
    }

    private var activationRetries = 0

    private func activateFixture() throws {
        for attempt in 0..<3 {
            onMain { fixture.show() }
            if waitFor(timeout: 0.8, { onMain { fixture.keyWindowIsFixture } }) != nil { return }
            // Cooperative activation can be refused while another app is in use (e.g. right after
            // TextEdit quits): click our own title bar, which the click guard verifies is ours.
            let f = onMain { fixture.frameCG }
            try hid.click(CGPoint(x: f.midX, y: f.minY + 12))
            if waitFor(timeout: 1.0, { onMain { fixture.keyWindowIsFixture } }) != nil { return }
            activationRetries = attempt + 1
        }
        throw TaskError("could not activate fixture window after 3 attempts")
    }

    /// Type into an AX-resolved field, verify its value from the app, retype once on mismatch.
    private func typeVerified(_ id: String, _ text: String, value: @escaping @MainActor () -> String, retries: inout Int) throws {
        try clickElement(id)
        try hid.type(text)
        if waitFor(timeout: 0.5, { onMain { value() } == text }) != nil { return }
        retries += 1
        try clickElement(id)
        try hid.key(0, flags: .maskCommand) // CMD+A (kVK_ANSI_A) selects the field's text
        try hid.type(text)
        guard waitFor(timeout: 0.5, { onMain { value() } == text }) != nil else {
            throw TaskError("field '\(id)' holds '\(onMain { value() })' after retype")
        }
    }

    private func task2(_ r: inout WorkflowTaskResult, perms: [String: Bool]) throws {
        try requireAX(&r, perms)
        let expected: [String: Any] = ["name": "Ada Mach", "email": "ada@mach.dev", "subscribe": true, "plan": "Team"]
        onMain { fixture.showStep1() }
        if opts.driver == "external" {
            onMain { fixture.show() }
            print("▶ TASK 2 — In 'Mach Workflow Fixture': Name = Ada Mach, Email = ada@mach.dev, Next; tick 'Subscribe to release notes', Plan = Team, Next; Confirm; Export JSON.")
        } else {
            try step(&r, "activate") { try activateFixture() }
            var fieldRetries = 0
            defer { r.details["fieldRetypes"] = "\(fieldRetries)"; r.details["activationRetries"] = "\(activationRetries)" }
            try step(&r, "name") { try typeVerified("name", "Ada Mach", value: { self.fixture.nameValue }, retries: &fieldRetries) }
            try step(&r, "email") { try typeVerified("email", "ada@mach.dev", value: { self.fixture.emailValue }, retries: &fieldRetries) }
            try step(&r, "next1") { try clickElement("next1") }
            try step(&r, "subscribe") { try clickElement("subscribe") }
            try step(&r, "plan") {
                try clickElement("plan")
                usleep(250_000) // menu open animation
                try hid.key(KeyCode.down); try hid.key(KeyCode.down); try hid.key(KeyCode.returnKey)
                guard waitFor(timeout: 1, { onMain { fixture.planTitle } == "Team" }) != nil else { throw TaskError("plan popup not set to Team (got \(onMain { fixture.planTitle }))") }
            }
            usleep(350_000) // let the popup menu finish closing, or the next click is swallowed
            var retried = false
            defer { if retried { r.details["next2Retry"] = "true" } }
            try step(&r, "next2") {
                try clickElement("next2")
                if waitFor(timeout: 1.0, { onMain { fixture.step } == 3 }) == nil {
                    retried = true
                    try clickElement("next2")
                    guard waitFor(timeout: 1.5, { onMain { fixture.step } == 3 }) != nil else { throw TaskError("confirmation sheet did not open") }
                }
            }
            try step(&r, "confirm-modal") { try clickElement("confirm") }
            try step(&r, "export") { try clickElement("export") }
        }
        var ok = false
        var got: [String: Any] = [:]
        step(&r, "verify-json") {
            ok = waitFor(timeout: opts.driver == "external" ? timeout : 3, interval: 30_000) {
                guard let d = try? Data(contentsOf: fixture.exportURL),
                      let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return false }
                got = o
                return (o["name"] as? String) == "Ada Mach" && (o["email"] as? String) == "ada@mach.dev"
                    && (o["subscribe"] as? Bool) == true && (o["plan"] as? String) == "Team"
            } != nil
        }
        r.details["export"] = fixture.exportURL.path
        r.details["exported"] = got.filter { $0.key != "exportedAt" }.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ", ")
        r.details["clicks"] = "\(hid.clicks)"; r.details["keystrokes"] = "\(hid.keystrokes)"
        r.verification = ok ? "export.json matches \(expected.count) expected fields" : "export.json missing or mismatched"
        r.status = ok ? "pass" : "fail"
    }

    // MARK: Task 3 — TextEdit

    private func task3(_ r: inout WorkflowTaskResult, perms: [String: Bool]) async throws {
        try requireAX(&r, perms)
        onMain { fixture.window.orderOut(nil) } // never leave our floating fixture over TextEdit
        let file = workflowRoot.appendingPathComponent("draft.txt")
        try Data().write(to: file)
        let lines = ["Project Mach weekly draft", "Owner platform team", "Status ready for review"]
        let expected = lines.joined(separator: "\n")
        if opts.driver == "external" {
            print("▶ TASK 3 — Open \(file.path) in TextEdit, type these three lines and save with CMD+S:\n" + lines.joined(separator: "\n"))
        } else {
            let bundleID = "com.apple.TextEdit"
            let wasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
            guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
                r.status = "skipped"; throw TaskError("TextEdit not installed")
            }
            r.details["textEditWasRunning"] = "\(wasRunning)"
            let t0 = MachClock.nowNanos()
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            let app = try await NSWorkspace.shared.open([file], withApplicationAt: appURL, configuration: cfg)
            let tePID = app.processIdentifier
            let teAX = AXUIElementCreateApplication(tePID)
            AXUIElementSetMessagingTimeout(teAX, 2.0)
            func draftWindow() -> AXUIElement? {
                guard let wins = AX.attr(teAX, kAXWindowsAttribute) as? [AnyObject] else { return nil }
                return wins.compactMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
                    .first { (AX.string($0, kAXTitleAttribute) ?? "").hasPrefix("draft") }
            }
            guard waitFor(timeout: 10, interval: 50_000, { draftWindow() != nil }) != nil, let win = draftWindow() else {
                throw TaskError("TextEdit window for draft.txt did not appear")
            }
            r.steps.append(StepTiming(step: "launch+window", ms: round3(MachClock.elapsedMs(since: t0))))
            AXUIElementPerformAction(win, kAXRaiseAction as CFString)
            app.activate()
            hid.allowedModalPIDs = [getpid(), tePID]
            defer { hid.allowedModalPIDs = [getpid()] }
            hid.keyGuard = {
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == tePID,
                      let fw = AX.element(teAX, kAXFocusedWindowAttribute) else { return false }
                return (AX.string(fw, kAXTitleAttribute) ?? "").hasPrefix("draft")
            }
            defer { hid.keyGuard = { [unowned self] in onMain { self.fixture.keyWindowIsFixture } } }
            guard waitFor(timeout: 4, interval: 30_000, hid.keyGuard) != nil else { throw TaskError("TextEdit draft window never became focused") }
            try step(&r, "type") { try hid.type(expected) }
            try step(&r, "cmd-s") { try hid.key(KeyCode.s, flags: .maskCommand) }
            var saved = ""
            step(&r, "verify-file") {
                _ = waitFor(timeout: 3, interval: 30_000) {
                    saved = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
                    return saved.trimmingCharacters(in: .whitespacesAndNewlines) == expected
                }
            }
            r.details["savedBytes"] = "\(saved.utf8.count)"
            // Clean up only what we opened: close our document; quit TextEdit only if we launched it and nothing else is open.
            try? hid.key(KeyCode.w, flags: .maskCommand)
            _ = waitFor(timeout: 2, interval: 50_000) { draftWindow() == nil }
            if !wasRunning, ((AX.attr(teAX, kAXWindowsAttribute) as? [AnyObject])?.isEmpty ?? true) { app.terminate() }
        }
        var ok = false
        step(&r, "verify") {
            ok = waitFor(timeout: opts.driver == "external" ? timeout : 1, interval: 50_000) {
                (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) == expected
            } != nil
        }
        r.verification = ok ? "draft.txt on disk matches the 3 typed lines exactly" : "draft.txt content mismatch"
        r.status = ok ? "pass" : "fail"
    }

    // MARK: Task 4 — recovery after window move

    private func task4(_ r: inout WorkflowTaskResult, perms: [String: Bool]) async throws {
        try requireAX(&r, perms)
        onMain { fixture.showRecovery() }
        let rounds = 3
        if opts.driver == "external" {
            onMain { fixture.moveAfterRecoverPress = true; fixture.show() }
            print("▶ TASK 4 — Click 'Recover Target' \(rounds) times. The window jumps after every click.")
            let ok = waitFor(timeout: timeout, interval: 50_000) { onMain { fixture.recoverPresses } >= rounds } != nil
            let stray = onMain { fixture.strayClicks }
            r.details["strayClicks"] = "\(stray)"
            r.status = ok && stray == 0 ? "pass" : "fail"
            r.verification = "\(onMain { fixture.recoverPresses })/\(rounds) presses, \(stray) stray clicks"
            return
        }
        try activateFixture()
        var resolveMs: [Double] = [], visualAgree: [Double] = [], visualMs: [Double] = []
        var staleWouldMiss = 0
        for i in 0..<rounds {
            let t0 = MachClock.nowNanos()
            let (_, f) = try element("recover")
            resolveMs.append(MachClock.elapsedMs(since: t0))
            let stale = CGPoint(x: f.midX, y: f.midY)
            try hid.click(stale)
            guard waitFor(timeout: 1.5, { onMain { fixture.recoverPresses } == 2 * i + 1 }) != nil else { throw TaskError("pre-move press \(i + 1) did not register") }
            // Move the window mid-task; the previously resolved coordinates are now stale.
            onMain { fixture.move(dx: i % 2 == 0 ? 180 : -180, dy: i % 2 == 0 ? -120 : 120) }
            usleep(60_000)
            let t1 = MachClock.nowNanos()
            let (_, nf) = try element("recover")
            resolveMs.append(MachClock.elapsedMs(since: t1))
            if !nf.contains(stale) { staleWouldMiss += 1 }
            if perms["screenCapture"] == true, let v = await visualLocate("Recover Target") {
                visualMs.append(v.ms)
                visualAgree.append(hypot(v.point.x - nf.midX, v.point.y - nf.midY))
            }
            try hid.click(CGPoint(x: nf.midX, y: nf.midY))
            guard waitFor(timeout: 1.5, { onMain { fixture.recoverPresses } == 2 * i + 2 }) != nil else { throw TaskError("post-move press \(i + 1) missed") }
        }
        let stray = onMain { fixture.strayClicks }
        let ax = LatencyStats.compute(from: resolveMs)
        r.details["axResolveP50Ms"] = String(format: "%.3f", ax.medianMs)
        r.details["axResolveP95Ms"] = String(format: "%.3f", ax.p95Ms)
        r.details["staleCoordinatesWouldMiss"] = "\(staleWouldMiss)/\(rounds)"
        r.details["strayClicks"] = "\(stray)"
        if !visualMs.isEmpty {
            r.details["visualOCRResolveP50Ms"] = String(format: "%.1f", LatencyStats.compute(from: visualMs).medianMs)
            r.details["visualVsAXMaxPx"] = String(format: "%.1f", visualAgree.max() ?? 0)
            r.details["visualOCRLevel"] = lastOCRLevel
        } else {
            r.details["visual"] = perms["screenCapture"] == true ? "OCR did not find label" : "skipped (no Screen Recording permission)"
        }
        let visualOK = visualAgree.allSatisfy { $0 < 20 }
        r.status = stray == 0 && visualOK ? "pass" : "fail"
        r.verification = "\(rounds * 2) presses registered (\(rounds) after moves), \(stray) stray clicks, stale coords would miss \(staleWouldMiss)/\(rounds); visual(OCR) vs AX agreement \(visualOK ? "OK" : "FAILED")"
    }

    private var lastOCRLevel = ""

    /// Screen-capture the fixture window and OCR a label; returns its centre in CG global coords.
    private func visualLocate(_ text: String) async -> (point: CGPoint, ms: Double)? {
        let t0 = MachClock.nowNanos()
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { return nil }
        let wid = onMain { CGWindowID(fixture.window.windowNumber) }
        guard let scw = content.windows.first(where: { $0.windowID == wid }) else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: scw)
        let cfg = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        cfg.width = Int(filter.contentRect.width * scale); cfg.height = Int(filter.contentRect.height * scale)
        cfg.showsCursor = false
        guard let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) else { return nil }
        if ProcessInfo.processInfo.environment["MACH_BENCH_DEBUG"] != nil,
           let png = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: "/tmp/mach-bench-visual-\(img.width)x\(img.height).png"))
        }
        // .fast misses small light-on-dark labels in Dark Mode (see Benchmark C); fall back to .accurate.
        var found: VNRecognizedTextObservation?
        for level in [VNRequestTextRecognitionLevel.fast, .accurate] where found == nil {
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = level
            req.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: img, options: [:]).perform([req])
            found = (req.results ?? []).first(where: { $0.topCandidates(1).first?.string.localizedCaseInsensitiveContains(text) == true })
            if found != nil { lastOCRLevel = level == .fast ? "fast" : "accurate" }
        }
        guard let obs = found else { return nil }
        let frame = scw.frame // CG global coords, top-left
        let b = obs.boundingBox
        let p = CGPoint(x: frame.minX + b.midX * frame.width, y: frame.minY + (1 - b.midY) * frame.height)
        return (p, MachClock.elapsedMs(since: t0))
    }

    // MARK: Task 5 — routing

    private static let commands: [(String, String)] = [
        ("save", "local"), ("undo", "local"), ("select all", "local"), ("new tab", "local"), ("find", "local"),
        ("press escape", "local"), ("scroll down", "local"), ("scroll up by a page", "local"),
        ("open TextEdit", "local"), ("switch to Finder", "local"),
        ("click Next", "local"), ("click the Email field", "local"), ("press the Cancel button", "local"),
        ("check Subscribe to release notes", "local"), ("click Export JSON", "local"), ("click the gear icon", "local"),
        ("summarize this window and email it to my manager", "cloud"),
        ("fill this form using my details from last week", "cloud"),
        ("book the cheapest flight to Tokyo next Friday", "cloud"),
        ("rename every screenshot on my desktop by date", "cloud"),
    ]

    private static let shortcuts: Set<String> = ["save", "copy", "paste", "undo", "redo", "select all", "find", "new tab", "close tab", "print"]
    private static let keyNames: Set<String> = ["escape", "esc", "return", "enter", "tab", "space", "delete"]
    private static let fillers: Set<String> = ["click", "press", "check", "tick", "choose", "select", "tap", "the", "on", "button", "field", "menu", "icon", "checkbox", "a", "an"]

    private func task5(_ r: inout WorkflowTaskResult) async throws -> [RoutingDecision] {
        onMain { fixture.showRoutingPanel(); fixture.show() }
        usleep(150_000)
        let holoUp = await holoReachable()
        r.details["holoReachable"] = "\(holoUp)"
        var out: [RoutingDecision] = []
        for (cmd, labelled) in Self.commands {
            // Icon-only targets can only resolve locally through the Holo tier; with Holo down,
            // escalating to cloud is the correct decision (local-resolution % still counts it as cloud).
            let expected = (cmd == "click the gear icon" && !holoUp) ? "cloud" : labelled
            let t0 = MachClock.nowNanos()
            let (tier, detail) = await route(cmd, holoUp: holoUp)
            let ms = MachClock.elapsedMs(since: t0)
            let routeClass = tier == "cloud" ? "cloud" : "local"
            out.append(RoutingDecision(command: cmd, expected: expected, route: routeClass, tier: tier,
                                       correct: routeClass == expected, resolveMs: round3(ms), detail: detail))
        }
        let local = out.filter { $0.route == "local" }.count
        let correct = out.filter(\.correct).count
        r.details["localResolution"] = "\(local)/\(out.count)"
        r.details["routingAccuracy"] = "\(correct)/\(out.count)"
        if !holoUp { r.details["note"] = "Holo unreachable: 'click the gear icon' expected=cloud for this run" }
        r.details["tiers"] = Dictionary(grouping: out, by: \.tier).map { "\($0.key)=\($0.value.count)" }.sorted().joined(separator: ", ")
        r.verification = "\(correct)/\(out.count) routed as labelled; local \(local)/\(out.count)"
        r.status = correct == out.count ? "pass" : "fail"
        return out
    }

    private func holoReachable() async -> Bool {
        guard let url = URL(string: opts.holoURL) else { return false }
        var req = URLRequest(url: url); req.httpMethod = "POST"; req.httpBody = Data("{}".utf8); req.timeoutInterval = 1.5
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return (try? await URLSession.shared.data(for: req)) != nil
    }

    private func route(_ command: String, holoUp: Bool) async -> (String, String) {
        let c = command.lowercased().trimmingCharacters(in: .whitespaces)
        if Self.shortcuts.contains(c) { return ("shortcut", "shortcut table") }
        if c.hasPrefix("press "), Self.keyNames.contains(String(c.dropFirst(6))) { return ("shortcut", "key \(c.dropFirst(6))") }
        if c.hasPrefix("scroll ") { return ("control", "scroll gesture") }
        for verb in ["open ", "switch to ", "launch "] where c.hasPrefix(verb) {
            let name = String(command.dropFirst(verb.count))
            let running = NSWorkspace.shared.runningApplications.contains { $0.localizedName?.caseInsensitiveCompare(name) == .orderedSame }
            let installed = ["/System/Applications", "/Applications", "/System/Library/CoreServices"].contains {
                FileManager.default.fileExists(atPath: "\($0)/\(name).app")
            }
            if running || installed { return ("control", "app '\(name)' \(running ? "running" : "installed")") }
        }
        // Label grounding against the live AX tree of the fixture window.
        let words = c.split(separator: " ").map(String.init).filter { !Self.fillers.contains($0) }
        let query = words.joined(separator: " ")
        guard !query.isEmpty else { return ("cloud", "empty label") }
        let looksLikeUIAction = ["click", "press", "check", "tick", "choose", "select", "tap"].contains { c.hasPrefix($0 + " ") }
        if looksLikeUIAction {
            if let match = axMatch(query) { return ("ax", "AX '\(match)'") }
            if CGPreflightScreenCaptureAccess(), await visualLocate(query) != nil { return ("ocr", "Vision OCR '\(query)'") }
            var holoNote = holoUp ? "" : "; Holo down"
            if holoUp {
                let (hit, note) = await holoGround(command)
                if hit { return ("local-ai", note) }
                holoNote = "; Holo: \(note)"
            }
            return ("cloud", "no local AX/OCR resolution for '\(query)'\(holoNote)")
        }
        return ("cloud", "multi-step / open-ended request")
    }

    private func axMatch(_ query: String) -> String? {
        let roles: Set<String> = ["AXButton", "AXCheckBox", "AXTextField", "AXPopUpButton", "AXMenuButton", "AXRadioButton"]
        var match: String?
        _ = AX.find(in: axApp) { el in
            guard let role = AX.string(el, kAXRoleAttribute), roles.contains(role) else { return false }
            let texts = [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute].compactMap { AX.string(el, $0)?.lowercased() }
            if let t = texts.first(where: { !$0.isEmpty && ($0 == query || query.contains($0) || $0.contains(query)) }) {
                match = t; return true
            }
            return false
        }
        return match
    }

    /// Ask the local Holo server to ground the command on a capture of the fixture; accept only if
    /// the point lands inside the true AX frame of the gear control (ground truth known here).
    private func holoGround(_ command: String) async -> (Bool, String) {
        guard CGPreflightScreenCaptureAccess(),
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { return (false, "no screen capture") }
        let wid = onMain { CGWindowID(fixture.window.windowNumber) }
        guard let scw = content.windows.first(where: { $0.windowID == wid }) else { return (false, "fixture window not capturable") }
        let filter = SCContentFilter(desktopIndependentWindow: scw)
        let cfg = SCStreamConfiguration()
        cfg.width = Int(scw.frame.width); cfg.height = Int(scw.frame.height); cfg.showsCursor = false
        guard let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg),
              let jpeg = NSBitmapImageRep(cgImage: img).representation(using: .jpeg, properties: [.compressionFactor: 0.9]),
              let url = URL(string: opts.holoURL) else { return (false, "capture/encode failed") }
        var req = URLRequest(url: url); req.httpMethod = "POST"; req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["prompt": command, "image_b64": jpeg.base64EncodedString(),
                                                                    "width": img.width, "height": img.height, "max_side": 720])
        let data: Data
        do { (data, _) = try await URLSession.shared.data(for: req) } catch { return (false, "request failed: \(error.localizedDescription)") }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var x = (obj["x"] as? NSNumber)?.doubleValue, var y = (obj["y"] as? NSNumber)?.doubleValue else {
            return (false, "no x/y in Holo reply: \(String(data: data.prefix(200), encoding: .utf8) ?? "")")
        }
        if x <= 1 && y <= 1 { x *= Double(img.width); y *= Double(img.height) }
        let p = CGPoint(x: scw.frame.minX + x * scw.frame.width / Double(img.width), y: scw.frame.minY + y * scw.frame.height / Double(img.height))
        guard let gear = AX.byIdentifier(axApp, "r-gear"), let gf = AX.frame(gear) else { return (false, "gear AX frame missing") }
        let note = String(format: "point (%.0f,%.0f) vs gear frame (%.0f,%.0f %.0fx%.0f)", p.x, p.y, gf.minX, gf.minY, gf.width, gf.height)
        return (gf.insetBy(dx: -4, dy: -4).contains(p), note)
    }

    // MARK: Output

    private func printTable(_ r: WorkflowReport, path: String?) {
        let line = " " + String(repeating: "─", count: 100) + "\n"
        var out = "\n Project Mach — Benchmark D (macOS workflows)   driver: \(r.driver)   vs Skydive OSWorld avg \(Int(r.skydiveOSWorldAvgSec)) s\n" + line
        out += " #  \(padCol("task", 50)) \(padCol("status", 8))  seconds  verification\n" + line
        for t in r.tasks {
            out += " \(t.id)  \(padCol(t.name, 50)) \(padCol(t.status.uppercased(), 8)) \(String(format: "%8.2f", t.durationSec))  \(t.error ?? t.verification)\n"
        }
        out += line
        out += String(format: " completion %.1f%%   avg duration (passed) %.2f s", r.completionPct, r.avgDurationSec)
        if let l = r.localResolutionPct, let a = r.routingAccuracyPct { out += String(format: "   local resolution %.1f%%   routing accuracy %.1f%%", l, a) }
        out += "\n"
        if !r.routing.isEmpty {
            for d in r.routing where !d.correct { out += "   ✗ routed '\(d.command)' → \(d.tier) (expected \(d.expected)): \(d.detail)\n" }
        }
        out += line + " results → \(path ?? "(write failed)")\n"
        print(out)
    }

    private func push(_ r: WorkflowReport) {
        let durations = r.tasks.filter { $0.status == "pass" }.map { $0.durationSec * 1000 }
        DashboardClient.shared.recordBenchmark(
            suite: "D", name: "D-workflows-\(r.driver)", tag: r.runTag, agent: r.driver == "builtin" ? "mach-bench-reference-driver" : "external-agent",
            stats: LatencyStats.compute(from: durations), accuracyPct: r.completionPct,
            config: "tasks=\(r.tasks.map { "\($0.id)" }.joined(separator: ",")) driver=\(r.driver)",
            notes: "completion \(r.completionPct)%, avg \(r.avgDurationSec)s/task, local resolution \(r.localResolutionPct.map { "\($0)%" } ?? "n/a")")
        // Only an external-agent run may populate the OSWorld-style score. A builtin run is a scripted
        // reference driver: it reports local-resolution data only and is tagged as such.
        var payload: [String: Any]
        if r.driver == "external" {
            payload = ["currentScore": r.completionPct, "currentAvgSec": r.avgDurationSec, "currentDriver": "external",
                       "currentNote": "Benchmark D external-agent run (\(r.tasks.count) tasks)"]
        } else {
            payload = ["referenceDriverCompletionPct": r.completionPct, "referenceDriverAvgSec": r.avgDurationSec,
                       "referenceDriverNote": "Benchmark D builtin scripted reference driver — primitives only, NOT an OSWorld score"]
        }
        if let l = r.localResolutionPct { payload["localResolutionPct"] = l }
        DashboardClient.shared.postSync(path: "/api/osworld", payload: payload)
        benchLog("workflow-d", "pushed suite D + /api/osworld")
    }
}
