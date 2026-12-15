// UXGuardBench.swift — `mach-bench ux-guard`: takeover, overlay, co-presence and clarification invariants.
//
//   M5  Takeover → halt: a HID-level takeover event (tagged synthetic mouse move standing in for the user's
//       hand) is observed by a listen-only CGEventTap; the controller bumps a monotonic epoch, closes the
//       writer barrier and releases every synthetic held modifier in its ledger. Measures onset → detect →
//       barrier → verified release; counts post-barrier stale commits and stranded modifiers.
//       Double-Escape hard-cancel window (≤ 1.0 s) is checked with real monotonic delays.
//   M3  Retained overlay: a borderless click-through NSPanel with a CAShapeLayer arrow + rounded card is
//       updated N times; producer → CATransaction commit + flush latency. ScreenCaptureKit captures the
//       display with SCContentFilter(display:excludingApplications:exceptingWindows:) excluding this process
//       and must show 0 overlay pixels; a control capture without exclusion must show them.
//   CP  Background AX co-presence: AXPress / AXValue mutations on a real AppKit window that is never
//       activated; verifies effects, latency, 0 px cursor displacement and no focus steal.
//   M7/M8 Clarification slot-fill: missing numeric parameter → inline prompt → commit via AX → readback,
//       with stale-context rejection when the active control changes before the answer arrives.
//
// M5 and M7/M8 exercise a reference implementation inside mach-bench (the bench does not link MachCore):
// they validate the design and the OS-level latencies, not mach-agent itself.

import Foundation
import AppKit
import QuartzCore
import ApplicationServices
import ScreenCaptureKit
import CoreMedia
import MachShared

struct UXGuardOptions {
    var takeoverTrials = 200
    var overlayUpdates = 100
    var coPresenceTrials = 50
    var slotFillTrials = 20
    var runTag = "measured"
    var pushDashboard = false
    var outPath: String? = nil
}

struct UXSection: Codable {
    let id: String
    let name: String
    var status = "fail"
    var targets: [String: String] = [:]
    var stats: [String: LatencyStats] = [:]
    var metrics: [String: Double] = [:]
    var checks: [String: Bool] = [:]
    var notes: [String] = []
    var error: String? = nil
}

struct UXGuardReport: Codable {
    let suite: String
    let benchmark: String
    let timestamp: String
    let runTag: String
    let machine: [String: String]
    let sections: [UXSection]
    let passed: Int
    let methodology: [String]
}

// MARK: - M5 primitives (reference implementation)

/// Monotonic epoch fence: a writer may commit only with the current epoch while the barrier is open.
final class EpochFence: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var epoch: UInt64 = 0
    private var open = false
    private var barrierClosedNs: UInt64 = 0
    private(set) var commits = 0
    private(set) var refused = 0
    private(set) var postBarrierCommits = 0

    func arm() -> UInt64 { lock.withLock { epoch &+= 1; open = true; barrierClosedNs = 0; return epoch } }
    func token() -> UInt64 { lock.withLock { epoch } }

    /// Takeover: bump the epoch and close the barrier atomically; returns the close time.
    func revoke() -> UInt64 {
        lock.withLock {
            epoch &+= 1
            open = false
            barrierClosedNs = MachClock.nowNanos()
            return barrierClosedNs
        }
    }

    /// Commit an action planned under `token`. Commit time is stamped inside the same critical section.
    func commit(_ token: UInt64) -> Bool {
        lock.withLock {
            let now = MachClock.nowNanos()
            guard open, token == epoch else { refused += 1; return false }
            commits += 1
            if barrierClosedNs != 0 && now >= barrierClosedNs { postBarrierCommits += 1 }
            return true
        }
    }
}

/// Ledger of synthetic keys currently held down by the agent; release posts the matching key-ups.
final class HeldInputLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [CGKeyCode: CGEventFlags] = [:]
    private let source = CGEventSource(stateID: .hidSystemState)

    func press(_ key: CGKeyCode, flag: CGEventFlags) {
        lock.withLock { held[key] = flag }
        let e = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true)
        e?.type = .flagsChanged
        e?.flags = flag
        e?.post(tap: .cghidEventTap)
    }

    @discardableResult
    func releaseAll() -> Int {
        let keys = lock.withLock { () -> [CGKeyCode] in let k = Array(held.keys); held.removeAll(); return k }
        for k in keys {
            let e = CGEvent(keyboardEventSource: source, virtualKey: k, keyDown: false)
            e?.type = .flagsChanged
            e?.flags = []
            e?.post(tap: .cghidEventTap)
        }
        return keys.count
    }

    var count: Int { lock.withLock { held.count } }
}

/// Listen-only session event tap that reports tagged takeover events with their arrival time.
final class TakeoverTap: @unchecked Sendable {
    static let tag: Int64 = 0x4D_54_4B_4F // "MTKO"
    var onTakeover: ((UInt64) -> Void)?
    var onUserMove: (() -> Void)?
    private var tap: CFMachPort?
    private var loop: CFRunLoop?
    private let ready = DispatchSemaphore(value: 0)
    private(set) var started = false

    func start() -> Bool {
        let t = Thread { [weak self] in self?.run() }
        t.name = "mach-bench.takeover-tap"
        t.qualityOfService = .userInteractive
        t.start()
        _ = ready.wait(timeout: .now() + 2)
        return started
    }

    private func run() {
        let mask = (1 << CGEventType.mouseMoved.rawValue) | (1 << CGEventType.leftMouseDragged.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            if let refcon {
                let me = Unmanaged<TakeoverTap>.fromOpaque(refcon).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let t = me.tap { CGEvent.tapEnable(tap: t, enable: true) }
                } else if event.getIntegerValueField(.eventSourceUserData) == TakeoverTap.tag {
                    me.onTakeover?(MachClock.nowNanos())
                } else {
                    me.onUserMove?()
                }
            }
            return Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                          eventsOfInterest: CGEventMask(mask), callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else { ready.signal(); return }
        self.tap = tap
        let src = CFMachPortCreateRunLoopSource(nil, tap, 0)
        loop = CFRunLoopGetCurrent()
        CFRunLoopAddSource(loop, src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        started = true
        ready.signal()
        CFRunLoopRun()
    }

    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let loop { CFRunLoopStop(loop) }
    }
}

/// Double-Escape classifier: a second Escape within `window` of the first is a Hard Cancel.
struct EscapeClassifier {
    let window: Double
    private var lastNs: UInt64?
    init(window: Double) { self.window = window }
    mutating func escape(at ns: UInt64) -> Bool {
        defer { lastNs = ns }
        guard let last = lastNs else { return false }
        if Double(ns &- last) / 1e9 <= window { lastNs = nil; return true }
        return false
    }
}

// MARK: - Main-thread fixtures

/// Overlay card colour used to detect leaks in captures (no ordinary desktop content uses it).
let overlayProbeRGB = (r: 255.0, g: 0.0, b: 200.0)

@MainActor
final class OverlayHarness {
    let panel: NSPanel
    private let arrow = CAShapeLayer()
    private let card = CALayer()
    private let text = CATextLayer()
    let size = CGSize(width: 420, height: 160)

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 160),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.ignoresMouseEvents = true             // click-through
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        let v = NSView(frame: NSRect(origin: .zero, size: size))
        v.wantsLayer = true
        panel.contentView = v
        guard let root = v.layer else { return }
        card.frame = CGRect(x: 60, y: 20, width: 340, height: 120)
        card.cornerRadius = 18
        card.backgroundColor = CGColor(srgbRed: overlayProbeRGB.r / 255, green: overlayProbeRGB.g / 255, blue: overlayProbeRGB.b / 255, alpha: 1)
        text.frame = CGRect(x: 80, y: 60, width: 300, height: 40)
        text.fontSize = 20
        text.foregroundColor = CGColor(gray: 1, alpha: 1)
        text.contentsScale = NSScreen.main?.backingScaleFactor ?? 1
        let path = CGMutablePath()
        path.addLines(between: [CGPoint(x: 6, y: 80), CGPoint(x: 52, y: 104), CGPoint(x: 40, y: 82), CGPoint(x: 52, y: 56)])
        path.closeSubpath()
        arrow.path = path
        arrow.fillColor = CGColor(gray: 1, alpha: 1)
        root.addSublayer(card); root.addSublayer(text); root.addSublayer(arrow)
    }

    func show(at origin: CGPoint) {
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
    }

    /// Apply one retained-overlay update in an explicit transaction and flush it to the render server.
    func apply(step: Int, origin: CGPoint) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel.setFrameOrigin(origin)
        arrow.fillColor = step % 2 == 0 ? CGColor(gray: 1, alpha: 1) : CGColor(srgbRed: 0.13, green: 0.77, blue: 0.37, alpha: 1)
        text.string = "Step \(step + 1): click Export"
        CATransaction.commit()
        CATransaction.flush()
    }

    var screenFrameCG: CGRect {
        let f = panel.frame
        let h = NSScreen.screens.first?.frame.height ?? f.maxY
        return CGRect(x: f.minX, y: h - f.maxY, width: f.width, height: f.height)
    }

    func close() { panel.orderOut(nil) }
}

@MainActor
final class CoPresenceFixture: NSObject {
    let window: NSWindow
    let button: NSButton
    let field: NSTextField
    let zoom: NSSlider
    let brightness: NSSlider
    private(set) var presses = 0
    private(set) var activeControl = "zoom"
    private let prompt: NSTextField

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 260), styleMask: [.titled], backing: .buffered, defer: false)
        button = NSButton(title: "Increment", target: nil, action: nil)
        field = NSTextField(frame: NSRect(x: 20, y: 150, width: 260, height: 24))
        zoom = NSSlider(value: 114.4, minValue: 0, maxValue: 200, target: nil, action: nil)
        brightness = NSSlider(value: 60, minValue: 0, maxValue: 100, target: nil, action: nil)
        prompt = NSTextField(labelWithString: "")
        super.init()
        window.title = "Mach Co-Presence Fixture"
        window.isReleasedWhenClosed = false
        let v = NSView(frame: window.contentRect(forFrameRect: window.frame))
        button.target = self; button.action = #selector(pressed)
        button.identifier = NSUserInterfaceItemIdentifier("cp-increment")
        button.frame = NSRect(x: 20, y: 200, width: 140, height: 32)
        field.identifier = NSUserInterfaceItemIdentifier("cp-field")
        field.isAutomaticTextCompletionEnabled = false
        zoom.identifier = NSUserInterfaceItemIdentifier("cp-zoom")
        zoom.frame = NSRect(x: 20, y: 100, width: 300, height: 24)
        zoom.setAccessibilityLabel("Zoom level")
        brightness.identifier = NSUserInterfaceItemIdentifier("cp-brightness")
        brightness.frame = NSRect(x: 20, y: 60, width: 300, height: 24)
        brightness.setAccessibilityLabel("Brightness")
        prompt.frame = NSRect(x: 20, y: 20, width: 420, height: 22)
        for s in [button, field, zoom, brightness, prompt] as [NSView] { v.addSubview(s) }
        window.contentView = v
    }

    @objc private func pressed() { presses += 1 }

    /// Shown without activating the app: the user's frontmost app keeps focus.
    func showInBackground() {
        if let s = NSScreen.main { window.setFrameOrigin(CGPoint(x: s.frame.maxX - 500, y: s.frame.minY + 120)) }
        window.orderFrontRegardless()
    }
    func close() { window.orderOut(nil) }
    var fieldText: String { field.stringValue }
    func setActive(_ id: String) { activeControl = id }
    func resetZoom() { zoom.doubleValue = 114.4; activeControl = "zoom"; prompt.stringValue = "" }

    func showPrompt(_ s: String) {
        CATransaction.begin()
        prompt.stringValue = s
        prompt.displayIfNeeded()
        CATransaction.commit()
        CATransaction.flush()
    }
}

// MARK: - Runner

final class UXGuardRunner: @unchecked Sendable {
    let opts: UXGuardOptions
    private lazy var axSelf = AXUIElementCreateApplication(getpid())
    init(options: UXGuardOptions) { opts = options }

    func run() async -> Int32 {
        guard AXIsProcessTrusted() else {
            print("ux-guard needs Accessibility access for the host process (event tap, AX co-presence).")
            return 3
        }
        AXUIElementSetMessagingTimeout(axSelf, 2.0)
        var sections: [UXSection] = []
        benchLog("ux-guard", "M5 takeover fence (\(opts.takeoverTrials) trials)…")
        sections.append(takeover())
        benchLog("ux-guard", "M3 overlay updates + SCContentFilter isolation…")
        sections.append(await overlay())
        let fixture = await MainActor.run { CoPresenceFixture() }
        await MainActor.run { fixture.showInBackground() }
        try? await Task.sleep(nanoseconds: 400_000_000)
        benchLog("ux-guard", "AX co-presence (\(opts.coPresenceTrials) mutations)…")
        sections.append(coPresence(fixture))
        benchLog("ux-guard", "M7/M8 clarification slot-fill (\(opts.slotFillTrials) trials)…")
        sections.append(slotFill(fixture))
        await MainActor.run { fixture.close() }

        let report = UXGuardReport(
            suite: "UX", benchmark: "Project Mach — UX guard (takeover, overlay, co-presence, clarification)",
            timestamp: ISO8601DateFormatter().string(from: Date()), runTag: opts.runTag,
            machine: ["model": collectMachineInfo().model, "macOS": ProcessInfo.processInfo.operatingSystemVersionString,
                      "display": collectMachineInfo().mainDisplay],
            sections: sections, passed: sections.filter { $0.status == "pass" }.count,
            methodology: [
                "All timings: MachClock (mach_continuous_time).",
                "M5: the takeover is a tagged synthetic HID mouse-move posted at the current cursor position (no displacement), standing in for the user's hand; a listen-only session CGEventTap detects it. The fence, ledger and writer are a reference implementation inside mach-bench. Held input = Right Option (kVK 61) pressed via flagsChanged for < 40 ms per trial; release is verified with CGEventSource.flagsState(.combinedSessionState).",
                "M5 double-Escape: the ≤ 1.0 s classifier is fed real monotonic timestamps separated by real sleeps (250, 950, 1050 ms). Escape key events are not posted, because they would reach the user's frontmost app.",
                "M3: update latency = producer timestamp on a background thread → main-thread apply → CATransaction.commit + flush returned. Isolation: SCScreenshotManager.captureSampleBuffer of the main display with SCContentFilter(display:excludingApplications:[this process]:exceptingWindows:[]); pixels within the overlay frame matching the probe colour (255,0,200 ±12) are counted. A control capture without exclusion must contain them.",
                "Co-presence: the fixture window is ordered front without activating the app; AXPress / AXValue are sent from a background thread to the live AX tree; cursor position is sampled before and after every mutation; the frontmost app is checked after every mutation.",
                "M7/M8: reference slot-fill pipeline. Missing numeric slot detected by parser → inline prompt rendered and flushed → answer → context fingerprint (active control id) re-checked → AX value set → AX readback. Odd trials switch the active control before the answer arrives and must be rejected.",
            ])
        let path = writeBenchJSON(report, outPath: opts.outPath, prefix: "ux-guard")
        printTable(report, path: path)
        if opts.pushDashboard { push(report) }
        return report.passed == sections.count ? 0 : 1
    }

    // MARK: M5

    private func takeover() -> UXSection {
        var s = UXSection(id: "M5", name: "Takeover → halt + held-input cleanup")
        s.targets = ["onsetToCleanP50": "< 10 ms", "onsetToCleanP95": "< 25 ms", "postBarrierCommits": "0", "strandedModifiers": "0",
                     "doubleEscape": "≤ 1.0 s → Hard Cancel; > 1.0 s → no"]
        let tap = TakeoverTap()
        guard tap.start() else { s.error = "could not create a listen-only event tap"; return s }
        defer { tap.stop() }
        let fence = EpochFence(), ledger = HeldInputLedger()
        defer { ledger.releaseAll() }
        let rightOption: CGKeyCode = 61

        var detect: [Double] = [], barrier: [Double] = [], clean: [Double] = []
        var stranded = 0, missed = 0, holdObserved = 0, userMoves = 0
        let lock = NSLock()
        var detectNs: UInt64 = 0, barrierNs: UInt64 = 0
        let signal = DispatchSemaphore(value: 0)
        tap.onTakeover = { t in
            // Hot path on the tap thread: revoke first, then release held synthetic input.
            let closed = fence.revoke()
            ledger.releaseAll()
            lock.withLock { detectNs = t; barrierNs = closed }
            signal.signal()
        }
        tap.onUserMove = { lock.withLock { userMoves += 1 } }

        var rng = SplitMix64(seed: 0x55_58_47)
        let src = CGEventSource(stateID: .hidSystemState)
        for _ in 0..<opts.takeoverTrials {
            let token0 = fence.arm()
            ledger.press(rightOption, flag: .maskAlternate)
            if waitFor(timeout: 0.05, interval: 500, { CGEventSource.flagsState(.combinedSessionState).contains(.maskAlternate) }) != nil { holdObserved += 1 }
            // Writer: plans actions under the current token and commits after a short planning delay.
            let writerStop = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                var tok = token0
                while writerStop.wait(timeout: .now()) == .timedOut {
                    usleep(UInt32.random(in: 50...600))
                    _ = fence.commit(tok)
                    tok = fence.token() // re-plan with whatever epoch is current (a stale token must be refused)
                }
            }
            usleep(UInt32(5_000 + rng.nextInt(30_000)))
            let pos = CGEvent(source: nil)?.location ?? .zero
            let t0 = MachClock.nowNanos()
            let ev = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: pos, mouseButton: .left)
            ev?.setIntegerValueField(.eventSourceUserData, value: TakeoverTap.tag)
            ev?.post(tap: .cghidEventTap)
            if signal.wait(timeout: .now() + 0.25) == .timedOut {
                missed += 1
                writerStop.signal()
                ledger.releaseAll()
                continue
            }
            // Verified release: the combined modifier state no longer reports Option.
            let released = waitFor(timeout: 0.1, interval: 200) { !CGEventSource.flagsState(.combinedSessionState).contains(.maskAlternate) } != nil
            let tClean = MachClock.nowNanos()
            if !released || ledger.count != 0 { stranded += 1 }
            let (d, b) = lock.withLock { (detectNs, barrierNs) }
            detect.append(msBetween(t0, d)); barrier.append(msBetween(t0, b)); clean.append(msBetween(t0, tClean))
            usleep(3_000)
            writerStop.signal()
            usleep(2_000)
        }
        let endStranded = CGEventSource.flagsState(.combinedSessionState).contains(.maskAlternate)

        // Double-Escape window with real elapsed time.
        func pair(_ gapMs: UInt32) -> (Bool, Double) {
            var c = EscapeClassifier(window: 1.0)
            let a = MachClock.nowNanos(); _ = c.escape(at: a)
            usleep(gapMs * 1000)
            let b = MachClock.nowNanos()
            return (c.escape(at: b), msBetween(a, b))
        }
        let e250 = pair(250), e950 = pair(950), e1050 = pair(1050)

        let cleanStats = LatencyStats.compute(from: clean)
        s.stats = ["onsetToDetect": LatencyStats.compute(from: detect), "onsetToBarrierClosed": LatencyStats.compute(from: barrier),
                   "onsetToVerifiedRelease": cleanStats]
        s.metrics = ["trials": Double(opts.takeoverTrials), "missedTakeovers": Double(missed), "postBarrierCommits": Double(fence.postBarrierCommits),
                     "refusedStaleCommits": Double(fence.refused), "acceptedCommits": Double(fence.commits),
                     "strandedModifiers": Double(stranded + (endStranded ? 1 : 0)), "holdObservedTrials": Double(holdObserved),
                     "userMovesDuringRun": Double(userMoves),
                     "escapeGap250ms": round3(e250.1), "escapeGap950ms": round3(e950.1), "escapeGap1050ms": round3(e1050.1)]
        s.checks = ["p50<10ms": cleanStats.medianMs < 10, "p95<25ms": cleanStats.p95Ms < 25,
                    "0 post-barrier commits": fence.postBarrierCommits == 0, "0 stranded modifiers": stranded == 0 && !endStranded,
                    "0 missed takeovers": missed == 0,
                    "held modifier observable": holdObserved == opts.takeoverTrials,
                    "250 ms → Hard Cancel": e250.0, "950 ms → Hard Cancel": e950.0, "1050 ms → no Hard Cancel": !e1050.0]
        s.status = s.checks.values.allSatisfy { $0 } ? "pass" : "fail"
        return s
    }

    // MARK: M3

    private func countProbe(_ pb: CVPixelBuffer, in rect: CGRect, scale: CGFloat, colour: (r: Double, g: Double, b: Double)) -> Int {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return -1 }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
        let p = base.assumingMemoryBound(to: UInt8.self)
        let x0 = max(0, Int(rect.minX * scale)), x1 = min(w, Int(rect.maxX * scale))
        let y0 = max(0, Int(rect.minY * scale)), y1 = min(h, Int(rect.maxY * scale))
        var n = 0
        for y in y0..<max(y0, y1) {
            for x in x0..<max(x0, x1) {
                let o = y * bpr + x * 4 // BGRA
                let b = Double(p[o]), g = Double(p[o + 1]), r = Double(p[o + 2])
                if abs(r - colour.r) <= 14 && abs(g - colour.g) <= 14 && abs(b - colour.b) <= 14 { n += 1 }
            }
        }
        return n
    }

    private func rgb(_ pb: CVPixelBuffer, at p: CGPoint, scale: CGFloat) -> (r: Double, g: Double, b: Double)? {
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let x = Int(p.x * scale), y = Int(p.y * scale), bpr = CVPixelBufferGetBytesPerRow(pb)
        guard x >= 0, y >= 0, x < CVPixelBufferGetWidth(pb), y < CVPixelBufferGetHeight(pb) else { return nil }
        let q = base.assumingMemoryBound(to: UInt8.self) + y * bpr + x * 4
        return (Double(q[2]), Double(q[1]), Double(q[0]))
    }

    private func pixel(_ pb: CVPixelBuffer, at p: CGPoint, scale: CGFloat) -> String {
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return "?" }
        let x = Int(p.x * scale), y = Int(p.y * scale), bpr = CVPixelBufferGetBytesPerRow(pb)
        guard x >= 0, y >= 0, x < CVPixelBufferGetWidth(pb), y < CVPixelBufferGetHeight(pb) else { return "out" }
        let q = base.assumingMemoryBound(to: UInt8.self) + y * bpr + x * 4
        return "rgb(\(q[2]),\(q[1]),\(q[0]))"
    }

    private func capture(_ filter: SCContentFilter) async -> CVPixelBuffer? {
        let cfg = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        cfg.width = Int(filter.contentRect.width * scale); cfg.height = Int(filter.contentRect.height * scale)
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = false
        guard let sb = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: cfg) else { return nil }
        return CMSampleBufferGetImageBuffer(sb)
    }

    /// Synchronous producer loop (runs on the runner's background task): enqueue → main apply → flush.
    private func runOverlayUpdates(_ harness: OverlayHarness, base: CGPoint) -> ([Double], [Double], [Double]) {
        var total: [Double] = [], queueWait: [Double] = [], apply: [Double] = []
        let lock = NSLock()
        let done = DispatchSemaphore(value: 0)
        for i in 0..<opts.overlayUpdates {
            let origin = CGPoint(x: base.x + CGFloat((i % 10) * 6), y: base.y + CGFloat((i % 7) * 5))
            let t0 = MachClock.nowNanos()
            DispatchQueue.main.async {
                let t1 = MachClock.nowNanos()
                MainActor.assumeIsolated { harness.apply(step: i, origin: origin) }
                let t2 = MachClock.nowNanos()
                lock.withLock { total.append(msBetween(t0, t2)); queueWait.append(msBetween(t0, t1)); apply.append(msBetween(t1, t2)) }
                done.signal()
            }
            _ = done.wait(timeout: .now() + 1)
            usleep(8_000) // ~120 Hz producer cadence
        }
        return lock.withLock { (total, queueWait, apply) }
    }

    private func overlay() async -> UXSection {
        var s = UXSection(id: "M3", name: "Retained overlay updates + SCContentFilter capture isolation")
        s.targets = ["updateP95": "< 10 ms", "excludedCaptureOverlayPixels": "0", "controlCaptureOverlayPixels": "> 0"]
        let harness = await MainActor.run { OverlayHarness() }
        guard let screen = await MainActor.run(body: { NSScreen.main?.frame }) else { s.error = "no screen"; return s }
        let base = CGPoint(x: screen.midX - 210, y: screen.midY + 120)
        await MainActor.run { harness.show(at: base) }
        try? await Task.sleep(nanoseconds: 300_000_000)

        // Producer on a background thread; consumer applies on the main thread.
        let (total, queueWait, apply) = runOverlayUpdates(harness, base: base)
        let totalStats = LatencyStats.compute(from: total)
        s.stats = ["producerToFlush": totalStats, "mainQueueWait": LatencyStats.compute(from: queueWait), "applyCommitFlush": LatencyStats.compute(from: apply)]

        // Capture isolation (needs Screen Recording).
        var excluded = -1, control = -1
        if CGPreflightScreenCaptureAccess(),
           let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
           let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) {
            try? await Task.sleep(nanoseconds: 200_000_000)
            let rect = await MainActor.run { harness.screenFrameCG }
            let me = content.applications.filter { $0.processID == getpid() }
            let isolated = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])
            let plain = SCContentFilter(display: display, excludingWindows: [])
            let scale = CGFloat(isolated.pointPixelScale)
            // The card is drawn in sRGB (255,0,200) but captures arrive colour-converted for the display, so the
            // signature is calibrated from the control capture (card centre) and then counted in both captures.
            let cardCentre = CGPoint(x: rect.minX + 230, y: rect.minY + 80)
            let controlPB = await capture(plain)
            let isolatedPB = await capture(isolated)
            if let c = controlPB, let sig = rgb(c, at: cardCentre, scale: scale) {
                s.notes.append("calibrated card signature rgb(\(Int(sig.r)),\(Int(sig.g)),\(Int(sig.b))) from control capture (drawn as sRGB 255,0,200)")
                control = countProbe(c, in: rect, scale: scale, colour: sig)
                if let i = isolatedPB {
                    excluded = countProbe(i, in: rect, scale: scale, colour: sig)
                    s.notes.append("isolated card-centre pixel \(pixel(i, at: cardCentre, scale: scale)) (what is behind the overlay)")
                }
            }
            s.metrics["ownAppInShareableContent"] = me.isEmpty ? 0 : 1
            s.notes.append("Overlay frame (CG): \(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width))×\(Int(rect.height)); card ≈ \(Int(340 * 120 * scale * scale)) probe pixels expected when visible.")
        } else {
            s.notes.append("Screen Recording not granted — isolation not measured.")
        }
        await MainActor.run { harness.close() }
        s.metrics["updates"] = Double(opts.overlayUpdates)
        s.metrics["excludedCaptureOverlayPixels"] = Double(excluded)
        s.metrics["controlCaptureOverlayPixels"] = Double(control)
        s.checks = ["update p95 < 10 ms": totalStats.p95Ms < 10, "0 overlay pixels with exclusion": excluded == 0,
                    "control capture sees overlay": control > 1000]
        s.status = s.checks.values.allSatisfy { $0 } ? "pass" : "fail"
        return s
    }

    // MARK: Co-presence

    private func coPresence(_ fx: CoPresenceFixture) -> UXSection {
        var s = UXSection(id: "CP", name: "Background AX co-presence (no cursor, no focus steal)")
        s.targets = ["mutationsSucceeded": "\(opts.coPresenceTrials)/\(opts.coPresenceTrials)", "cursorDisplacementPx": "0", "focusSteals": "0"]
        guard let button = AX.byIdentifier(axSelf, "cp-increment"), let field = AX.byIdentifier(axSelf, "cp-field") else {
            s.error = "fixture controls not found via AX"; return s
        }
        let frontBefore = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let pressesBefore = onMain { fx.presses }
        var lat: [Double] = [], pressLat: [Double] = [], setLat: [Double] = []
        var ok = 0, maxDisp = 0.0, focusSteals = 0, expectedPresses = 0, pressOK = 0, setOK = 0, pressErr = "", setErr = "", axErrorReturns = 0
        for i in 0..<opts.coPresenceTrials {
            let c0 = CGEvent(source: nil)?.location ?? .zero
            let t0 = MachClock.nowNanos()
            var success = false
            if i % 2 == 0 {
                let e = AXUIElementPerformAction(button, kAXPressAction as CFString)
                let t1 = MachClock.nowNanos()
                expectedPresses += 1
                // Ground truth is the effect (the button's action ran), not the AX return code.
                if e != .success { axErrorReturns += 1 }
                success = waitFor(timeout: 0.5, interval: 200, { onMain { fx.presses } - pressesBefore == expectedPresses }) != nil
                if success { pressOK += 1 } else { pressErr = "AXError \(e.rawValue), presses \(onMain { fx.presses } - pressesBefore)/\(expectedPresses)" }
                pressLat.append(msBetween(t0, t1))
            } else {
                let text = "co-presence \(i)"
                let e = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, text as CFString)
                let t1 = MachClock.nowNanos()
                if e != .success { axErrorReturns += 1 }
                success = waitFor(timeout: 0.5, interval: 200, { onMain { fx.fieldText } == text }) != nil
                if success { setOK += 1 } else { setErr = "AXError \(e.rawValue), field '\(onMain { fx.fieldText })'" }
                setLat.append(msBetween(t0, t1))
            }
            lat.append(msBetween(t0, MachClock.nowNanos()))
            if success { ok += 1 }
            let c1 = CGEvent(source: nil)?.location ?? .zero
            maxDisp = max(maxDisp, hypot(Double(c1.x - c0.x), Double(c1.y - c0.y)))
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() && frontBefore != getpid() { focusSteals += 1 }
        }
        s.stats = ["mutationVerified": LatencyStats.compute(from: lat), "axPressCall": LatencyStats.compute(from: pressLat),
                   "axSetValueCall": LatencyStats.compute(from: setLat)]
        s.metrics = ["mutations": Double(opts.coPresenceTrials), "succeeded": Double(ok), "maxCursorDisplacementPx": maxDisp,
                     "focusSteals": Double(focusSteals), "pressOK": Double(pressOK), "setValueOK": Double(setOK),
                     "axErrorReturnsWithVerifiedEffect": Double(axErrorReturns)]
        if axErrorReturns > 0 { s.notes.append("\(axErrorReturns) AX calls returned an error code although the effect was verified (AXPress on a button in a non-key window returns kAXErrorFailure −25200 after running the action). Success is judged on the verified effect.") }
        if !pressErr.isEmpty { s.notes.append("last press failure: \(pressErr)") }
        if !setErr.isEmpty { s.notes.append("last setValue failure: \(setErr)") }
        s.checks = ["all mutations verified": ok == opts.coPresenceTrials, "0 px cursor displacement": maxDisp == 0, "0 focus steals": focusSteals == 0]
        s.notes.append("Cursor displacement is the maximum distance between the cursor position sampled before and after each mutation; if the user moved the mouse during the run this would be > 0 for reasons unrelated to the bench.")
        s.status = s.checks.values.allSatisfy { $0 } ? "pass" : "fail"
        return s
    }

    // MARK: M7/M8

    private func slotFill(_ fx: CoPresenceFixture) -> UXSection {
        var s = UXSection(id: "M7/M8", name: "Clarification slot-fill + stale-context rejection")
        s.targets = ["staleCommits": "0", "readbackCorrect": "all fresh trials"]
        guard let zoom = AX.byIdentifier(axSelf, "cp-zoom") else { s.error = "zoom slider not found via AX"; return s }
        var detectLat: [Double] = [], promptLat: [Double] = [], commitLat: [Double] = [], readLat: [Double] = []
        var fresh = 0, freshOK = 0, stale = 0, staleRejected = 0, staleCommits = 0, initialReads = 0
        let command = "Set the zoom level"
        var rng = SplitMix64(seed: 0x4D_37_38)
        for i in 0..<opts.slotFillTrials {
            onMain { fx.resetZoom() }
            usleep(50_000)
            // Live value read via AX.
            let r0 = MachClock.nowNanos()
            let live = (AX.attr(zoom, kAXValueAttribute) as? NSNumber)?.doubleValue ?? .nan
            readLat.append(msBetween(r0, MachClock.nowNanos()))
            if abs(live - 114.4) < 0.05 { initialReads += 1 }
            // Missing-slot detection.
            let d0 = MachClock.nowNanos()
            let hasNumber = command.range(of: #"-?\d+(\.\d+)?"#, options: .regularExpression) != nil
            let d1 = MachClock.nowNanos()
            detectLat.append(msBetween(d0, d1))
            guard !hasNumber else { continue }
            // Inline prompt anchored to the control, rendered and flushed.
            let p0 = MachClock.nowNanos()
            onMain { fx.showPrompt(String(format: "Zoom level is %.1f — what should it be?", live)) }
            promptLat.append(msBetween(p0, MachClock.nowNanos()))
            let fingerprint = onMain { fx.activeControl }
            let isStale = i % 2 == 1
            usleep(UInt32(50_000 + rng.nextInt(150_000)))     // the user's answer arrives later
            if isStale { onMain { fx.setActive("brightness") } } // context changed before the answer
            let answer = 130.0
            let c0 = MachClock.nowNanos()
            if onMain({ fx.activeControl }) != fingerprint {
                stale += 1; staleRejected += 1
                continue
            }
            if isStale { stale += 1; staleCommits += 1 }
            fresh += 1
            AXUIElementSetAttributeValue(zoom, kAXValueAttribute as CFString, NSNumber(value: answer))
            let back = waitFor(timeout: 0.5, interval: 500) { abs(((AX.attr(zoom, kAXValueAttribute) as? NSNumber)?.doubleValue ?? -1) - answer) < 0.05 } != nil
            commitLat.append(msBetween(c0, MachClock.nowNanos()))
            if back { freshOK += 1 }
        }
        onMain { fx.resetZoom() }
        s.stats = ["missingSlotDetect": LatencyStats.compute(from: detectLat), "inlinePromptRender": LatencyStats.compute(from: promptLat),
                   "commitAndReadback": LatencyStats.compute(from: commitLat), "axLiveRead": LatencyStats.compute(from: readLat)]
        s.metrics = ["trials": Double(opts.slotFillTrials), "freshTrials": Double(fresh), "freshReadbackCorrect": Double(freshOK),
                     "staleTrials": Double(stale), "staleRejected": Double(staleRejected), "staleCommits": Double(staleCommits),
                     "initialValueReads114.4": Double(initialReads)]
        s.checks = ["live value read 114.4": initialReads == opts.slotFillTrials, "all fresh commits read back 130": fresh > 0 && freshOK == fresh,
                    "0 stale commits": staleCommits == 0, "all stale answers rejected": staleRejected == stale]
        s.status = s.checks.values.allSatisfy { $0 } ? "pass" : "fail"
        return s
    }

    // MARK: Output

    private func printTable(_ r: UXGuardReport, path: String?) {
        let line = " " + String(repeating: "─", count: 104) + "\n"
        var out = "\n Project Mach — ux-guard   \(r.machine["model"] ?? "") · \(r.machine["display"] ?? "")\n" + line
        for sec in r.sections {
            out += " \(padCol(sec.id, 6)) \(padCol(sec.name, 64)) \(sec.status.uppercased())\(sec.error.map { " — \($0)" } ?? "")\n"
            for (k, v) in sec.stats.sorted(by: { $0.key < $1.key }) where v.count > 0 {
                out += String(format: "        %@ p50 %.3f ms  p95 %.3f ms  p99 %.3f ms  (n=%d)\n", padCol(k, 26) as NSString, v.medianMs, v.p95Ms, v.p99Ms, v.count)
            }
            let checks = sec.checks.sorted { $0.key < $1.key }.map { "\($0.value ? "✓" : "✗") \($0.key)" }.joined(separator: " · ")
            if !checks.isEmpty { out += "        \(checks)\n" }
        }
        out += line + " \(r.passed)/\(r.sections.count) sections pass   results → \(path ?? "(write failed)")\n"
        print(out)
    }

    private func push(_ r: UXGuardReport) {
        for sec in r.sections {
            guard let key = ["M5": "onsetToVerifiedRelease", "M3": "producerToFlush", "CP": "mutationVerified", "M7/M8": "commitAndReadback"][sec.id],
                  let st = sec.stats[key], st.count > 0 else { continue }
            let passed = sec.checks.filter(\.value).count
            DashboardClient.shared.recordBenchmark(
                suite: "UX", name: "ux-guard-\(sec.id)", tag: r.runTag, agent: "mach-bench", stats: st,
                accuracyPct: sec.checks.isEmpty ? nil : Double(passed) / Double(sec.checks.count) * 100,
                config: sec.metrics.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " "),
                notes: "\(sec.name): \(sec.status); " + sec.checks.map { "\($0.value ? "✓" : "✗") \($0.key)" }.sorted().joined(separator: ", "))
        }
        if let m5 = r.sections.first(where: { $0.id == "M5" }) {
            if let st = m5.stats["onsetToVerifiedRelease"], st.count > 0 {
                DashboardClient.shared.recordPipelineStage(id: "takeover", measuredMs: st.medianMs,
                    note: "ux-guard M5 reference fence: takeover onset → epoch bump → barrier → verified modifier release, p95 \(st.p95Ms) ms, n=\(st.count) (mach-bench reference, not mach-agent)")
            }
            if let st = m5.stats["onsetToBarrierClosed"], st.count > 0 {
                DashboardClient.shared.recordPipelineStage(id: "cancel-pending", measuredMs: st.medianMs,
                    note: "ux-guard M5 reference fence: onset → barrier closed (pending writes refused), p95 \(st.p95Ms) ms; post-barrier commits \(Int(m5.metrics["postBarrierCommits"] ?? -1)) (mach-bench reference)")
            }
        }
        benchLog("ux-guard", "pushed to dashboard")
    }
}
