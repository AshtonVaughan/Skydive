// BenchmarkGridWindow.swift — Project Mach Benchmarks A & B
//
// Pixels-only visual reaction benchmarks. FAIRNESS CONTRACT:
//   * No accessibility labels / identifiers on the playfield (accessibility element disabled).
//   * No IPC, no files, no stdout lines exposing target coordinates while a run is live.
//     The per-click event log (which contains coordinates) is written ONLY after the run ends.
//   * The agent under test must perceive the target via screen capture and click with real
//     OS mouse events (CGEvent → WindowServer → NSEvent mouseDown).

import AppKit
import QuartzCore
import MachShared

// MARK: - Deterministic PRNG

/// SplitMix64 (Steele, Lea, Flood 2014). Fully deterministic across platforms.
struct SplitMix64 {
    private(set) var state: UInt64
    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Unbiased integer in [0, bound) — Lemire's multiply-shift with rejection.
    mutating func nextInt(_ bound: Int) -> Int {
        precondition(bound > 0)
        let b = UInt64(bound)
        let threshold = (0 &- b) % b
        while true {
            let m = next().multipliedFullWidth(by: b)
            if m.low >= threshold { return Int(m.high) }
        }
    }

    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        range.lowerBound + nextInt(range.count)
    }

    /// Uniform double in [0, 1).
    mutating func nextDouble() -> Double { Double(next() >> 11) * 0x1.0p-53 }
}

// MARK: - Options

enum GridMode: String {
    case a = "grid-a"
    case b = "grid-b"

    var suite: String { self == .a ? "A" : "B" }
    var title: String {
        self == .a ? "Project Mach — Benchmark A (16x16 Grid)" : "Project Mach — Benchmark B (Generalised)"
    }
    var filePrefix: String { self == .a ? "benchA" : "benchB" }
}

struct GridOptions {
    var mode: GridMode
    var seed: UInt64 = 42
    var durationSec: Double = 60
    var warmupSec: Double = 1.0
    var name: String? = nil
    var runTag: String = "measured"
    var agentLabel: String = "mach-agent"
    var autoClose: Bool = false
    var pushDashboard: Bool = false
    var outPath: String? = nil
}

// MARK: - Palette / geometry helpers

enum Palette {
    static let background: UInt32 = 0x0F172A
    static let gridLine: UInt32 = 0x1E293B
    static let hudBackground: UInt32 = 0x020617
    static let skydiveBlue: UInt32 = 0x2563EB
    static let skydiveBlueLight: UInt32 = 0x3B82F6

    static let targetColors: [(name: String, hex: UInt32)] = [
        ("crimson", 0xEF4444), ("emerald", 0x10B981), ("gold", 0xF59E0B),
        ("magenta", 0xEC4899), ("cyan", 0x06B6D4), ("orange", 0xF97316),
    ]

    static func cg(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    static func ns(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(cgColor: cg(hex, alpha: alpha)) ?? .white
    }

    /// Linear blend of `hex` towards `toward` (t = weight of `hex`).
    static func blend(_ hex: UInt32, toward: UInt32, t: Double) -> UInt32 {
        func ch(_ v: UInt32, _ s: UInt32) -> Double { Double((v >> s) & 0xFF) }
        func mix(_ s: UInt32) -> UInt32 {
            UInt32((ch(hex, s) * t + ch(toward, s) * (1 - t)).rounded()) & 0xFF
        }
        return (mix(16) << 16) | (mix(8) << 8) | mix(0)
    }

    static func hexString(_ hex: UInt32) -> String { String(format: "#%06x", hex) }
}

enum TargetShape: String, Codable, CaseIterable {
    case circle, square, diamond, hexagon, triangle
}

struct GridLayout {
    let cols: Int
    let rows: Int
    let sizePx: CGFloat

    /// Integer pixel edge of column/row boundary `i` (keeps every cell pixel-aligned).
    func edge(_ i: Int, count: Int) -> CGFloat {
        (CGFloat(i) * sizePx / CGFloat(count)).rounded()
    }

    func cellRect(col: Int, row: Int) -> CGRect {
        let x0 = edge(col, count: cols), x1 = edge(col + 1, count: cols)
        let y0 = edge(row, count: rows), y1 = edge(row + 1, count: rows)
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    func cell(at p: CGPoint) -> (col: Int, row: Int)? {
        guard p.x >= 0, p.y >= 0, p.x < sizePx, p.y < sizePx else { return nil }
        let col = min(cols - 1, Int(p.x * CGFloat(cols) / sizePx))
        let row = min(rows - 1, Int(p.y * CGFloat(rows) / sizePx))
        return (col, row)
    }

    var nominalCellPx: Double { Double(sizePx) / Double(cols) }
}

func shapePath(_ shape: TargetShape, in r: CGRect) -> CGPath {
    func polygon(_ pts: [CGPoint]) -> CGPath {
        let p = CGMutablePath()
        p.addLines(between: pts)
        p.closeSubpath()
        return p
    }
    switch shape {
    case .circle:
        return CGPath(ellipseIn: r, transform: nil)
    case .square:
        return CGPath(rect: r, transform: nil)
    case .diamond:
        return polygon([CGPoint(x: r.midX, y: r.minY), CGPoint(x: r.maxX, y: r.midY),
                        CGPoint(x: r.midX, y: r.maxY), CGPoint(x: r.minX, y: r.midY)])
    case .hexagon:
        let c = CGPoint(x: r.midX, y: r.midY), rad = min(r.width, r.height) / 2
        return polygon((0..<6).map { i in
            let a = Double(i) * .pi / 3
            return CGPoint(x: c.x + rad * CGFloat(cos(a)), y: c.y + rad * CGFloat(sin(a)))
        })
    case .triangle:
        // Flipped view coordinates: minY is the top.
        return polygon([CGPoint(x: r.midX, y: r.minY), CGPoint(x: r.maxX, y: r.maxY),
                        CGPoint(x: r.minX, y: r.maxY)])
    }
}

// MARK: - Run model

struct TargetSpec {
    let trial: Int
    let col: Int
    let row: Int
    let colorName: String
    let colorHex: UInt32
    let shape: TargetShape
    let sizePx: Double
}

struct Distractor: Codable {
    let col: Int
    let row: Int
    let shape: TargetShape
    let color: String
    let sizePx: Double
    let offsetX: Double
    let offsetY: Double
}

struct ClickEvent: Codable {
    let index: Int
    let trial: Int
    let hit: Bool
    let col: Int            // clicked cell (-1 = outside playfield)
    let row: Int
    let targetCol: Int
    let targetRow: Int
    let reactionMs: Double  // clickNs - targetPresentedNs
    let interClickMs: Double?
    let distanceCells: Double // euclidean cell distance previous target -> this target
    let clickOffsetPx: Double // distance from click to target centre
    let eventDispatchLagMs: Double // HID event timestamp -> mouseDown handler
    let tMs: Double         // since run start (first target present)
    let shape: String?
    let color: String?
    let sizePx: Double?
}

struct GridRunResult: Codable {
    struct GridInfo: Codable { let cols: Int; let rows: Int; let playfieldPx: Double; let nominalCellPx: Double; let hudPx: Double }
    struct DisplayInfo: Codable { let screen: String; let maxFPS: Int; let backingScale: Double; let frame: String }
    struct Reference: Codable {
        let skydiveFastestMs: Double
        let skydiveFastestCpm: Double
        let primaryTargetMs: Double
        let stretchTargetMs: Double
        let beatsSkydiveLatency: Bool
        let beatsSkydiveCpm: Bool
        let meetsPrimaryTarget: Bool
        let meetsStretchTarget: Bool
    }

    let suite: String
    let benchmark: String
    let name: String
    let runTag: String
    let agent: String
    let seed: UInt64
    let startedAt: String
    let configuredDurationSec: Double
    let activeDurationSec: Double
    let warmupSec: Double
    let completed: Bool
    let grid: GridInfo
    let display: DisplayInfo
    let hits: Int
    let misses: Int
    let totalClicks: Int
    let warmupClicks: Int
    let accuracyPct: Double
    let clicksPerMin: Double
    let wrongClicksPerMin: Double
    let reaction: LatencyStats
    let interHit: LatencyStats
    let eventDispatchLag: LatencyStats
    let presentOverhead: LatencyStats
    let reference: Reference
    let distractors: [Distractor]?
    let methodology: [String]
    let events: [ClickEvent]
}

// MARK: - Views

/// The 768×768 playfield. Exposes nothing to Accessibility.
final class PlayfieldView: NSView {
    weak var session: GridBenchmarkSession?
    var layout: GridLayout
    var mode: GridMode
    var target: TargetSpec?
    var distractors: [Distractor] = []
    var overlayText: String?

    init(frame: NSRect, layout: GridLayout, mode: GridMode) {
        self.layout = layout
        self.mode = mode
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(false)
        setAccessibilityRole(.unknown)
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setShouldAntialias(false)
        ctx.setFillColor(Palette.cg(Palette.background))
        ctx.fill(bounds)

        // 1 px grid lines on interior boundaries.
        ctx.setFillColor(Palette.cg(Palette.gridLine))
        for i in 1..<layout.cols {
            ctx.fill(CGRect(x: layout.edge(i, count: layout.cols), y: 0, width: 1, height: layout.sizePx))
        }
        for i in 1..<layout.rows {
            ctx.fill(CGRect(x: 0, y: layout.edge(i, count: layout.rows), width: layout.sizePx, height: 1))
        }

        for d in distractors {
            let cell = layout.cellRect(col: d.col, row: d.row)
            let r = CGRect(x: cell.midX - d.sizePx / 2 + d.offsetX, y: cell.midY - d.sizePx / 2 + d.offsetY,
                           width: d.sizePx, height: d.sizePx).integral
            fillShape(ctx, d.shape, r, hex: UInt32(d.color.dropFirst(), radix: 16) ?? Palette.gridLine)
        }

        if let t = target {
            let cell = layout.cellRect(col: t.col, row: t.row)
            if mode == .a {
                ctx.setShouldAntialias(false)
                ctx.setFillColor(Palette.cg(Palette.skydiveBlueLight))
                ctx.fill(cell.insetBy(dx: 2, dy: 2).offsetBy(dx: 0.5, dy: 0.5).integral)
            } else {
                fillShape(ctx, t.shape, targetRect(t), hex: t.colorHex)
            }
        }

        if let text = overlayText {
            let para = NSMutableParagraphStyle()
            para.alignment = .center
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 18, weight: .semibold),
                .foregroundColor: NSColor(white: 0.85, alpha: 1),
                .paragraphStyle: para,
            ]
            (text as NSString).draw(in: CGRect(x: 0, y: bounds.midY - 40, width: bounds.width, height: 80),
                                    withAttributes: attrs)
        }
    }

    func targetRect(_ t: TargetSpec) -> CGRect {
        let cell = layout.cellRect(col: t.col, row: t.row)
        var r = CGRect(x: cell.midX - t.sizePx / 2, y: cell.midY - t.sizePx / 2, width: t.sizePx, height: t.sizePx).integral
        // Keep fully inside playfield (large targets in edge cells).
        r.origin.x = min(max(r.origin.x, 1), layout.sizePx - r.width - 1)
        r.origin.y = min(max(r.origin.y, 1), layout.sizePx - r.height - 1)
        return r
    }

    private func fillShape(_ ctx: CGContext, _ shape: TargetShape, _ r: CGRect, hex: UInt32) {
        let color = Palette.cg(hex)
        ctx.saveGState()
        if shape == .square {
            ctx.setShouldAntialias(false)
            ctx.setFillColor(color)
            ctx.fill(r)
        } else {
            ctx.setShouldAntialias(true)
            ctx.setFillColor(color)
            if shape == .hexagon || shape == .triangle {
                // "Rounded" polygon: inset path, then fill + round-join stroke.
                let k: CGFloat = 2
                ctx.addPath(shapePath(shape, in: r.insetBy(dx: k, dy: k)))
                ctx.setStrokeColor(color)
                ctx.setLineWidth(k * 2)
                ctx.setLineJoin(.round)
                ctx.drawPath(using: .fillStroke)
            } else {
                ctx.addPath(shapePath(shape, in: r))
                ctx.fillPath()
            }
        }
        ctx.restoreGState()
    }

    override func mouseDown(with event: NSEvent) {
        // Timestamp FIRST — before any other work.
        let clickNs = MachClock.nowNanos()
        // NSEvent.timestamp and systemUptime share the mach_absolute_time base.
        let lagMs = max(0, (ProcessInfo.processInfo.systemUptime - event.timestamp) * 1000)
        let p = convert(event.locationInWindow, from: nil)
        session?.handleClick(at: p, clickNs: clickNs, dispatchLagMs: lagMs)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 /* esc */ || event.charactersIgnoringModifiers == "q" {
            session?.abort()
        } else {
            super.keyDown(with: event)
        }
    }
}

struct HUDSnapshot {
    var phase = "WARMUP"
    var secondsLeft: Double = 0
    var hits = 0
    var misses = 0
    var avgMs: Double?
    var p50Ms: Double?
    var cpm: Double = 0
    var footer = ""
}

final class HUDView: NSView {
    var snapshot = HUDSnapshot()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("unused") }
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override func isAccessibilityElement() -> Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setFillColor(Palette.cg(Palette.hudBackground))
        ctx.fill(bounds)
        ctx.setFillColor(Palette.cg(Palette.gridLine))
        ctx.fill(CGRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1))

        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
        let dim: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                                                  .foregroundColor: NSColor(white: 0.55, alpha: 1)]
        func attrs(_ c: NSColor) -> [NSAttributedString.Key: Any] { [.font: font, .foregroundColor: c] }

        let s = snapshot
        let line = NSMutableAttributedString()
        let phaseColor: NSColor = s.phase == "RUN" ? Palette.ns(0x22C55E) : (s.phase == "DONE" ? Palette.ns(0x94A3B8) : Palette.ns(0xF59E0B))
        line.append(NSAttributedString(string: "● \(s.phase)  ", attributes: attrs(phaseColor)))
        line.append(NSAttributedString(string: String(format: "T %5.1fs   HITS %4d   MISS %3d   ", s.secondsLeft, s.hits, s.misses),
                                       attributes: attrs(NSColor(white: 0.92, alpha: 1))))
        let avgColor: NSColor = (s.avgMs ?? 999) < 178 ? Palette.ns(0x22C55E) : Palette.ns(0xF59E0B)
        line.append(NSAttributedString(string: s.avgMs.map { String(format: "AVG %6.1f ms   ", $0) } ?? "AVG    —     ", attributes: attrs(avgColor)))
        line.append(NSAttributedString(string: s.p50Ms.map { String(format: "P50 %6.1f ms   ", $0) } ?? "P50    —     ", attributes: attrs(NSColor(white: 0.8, alpha: 1))))
        let cpmColor: NSColor = s.cpm > 322 ? Palette.ns(0x22C55E) : NSColor(white: 0.92, alpha: 1)
        line.append(NSAttributedString(string: String(format: "%5.1f cpm", s.cpm), attributes: attrs(cpmColor)))
        line.draw(at: CGPoint(x: 12, y: 7))

        let ref = NSMutableAttributedString(string: "Skydive Fastest ", attributes: dim)
        ref.append(NSAttributedString(string: "178 ms / 322 cpm", attributes: [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .bold),
                                                                              .foregroundColor: Palette.ns(Palette.skydiveBlueLight)]))
        ref.append(NSAttributedString(string: "   ·   Mach target 50 ms (stretch 25 ms)   ·   \(s.footer)", attributes: dim))
        ref.draw(at: CGPoint(x: 12, y: 27))
    }
}

// MARK: - Session controller

@MainActor
final class GridBenchmarkSession: NSObject, NSApplicationDelegate, NSWindowDelegate {
    enum Phase { case warmup, running, finished }

    let opts: GridOptions
    private var rng: SplitMix64
    let layout: GridLayout
    private let playfieldPx: CGFloat = 768
    private let hudPx: CGFloat = 48

    private var window: NSWindow!
    private var playfield: PlayfieldView!
    private var hud: HUDView!

    private(set) var phase: Phase = .warmup
    private var distractors: [Distractor] = []
    private var blockedCells = Set<Int>()
    private var target: TargetSpec?
    private var previousTarget: TargetSpec?
    private var trialCounter = 0

    private var launchNs: UInt64 = 0
    private var runStartNs: UInt64 = 0
    private var runEndNs: UInt64 = 0
    private var targetPresentedNs: UInt64 = 0
    private var lastClickNs: UInt64 = 0
    private var lastHitNs: UInt64 = 0
    private var startedAt = Date()

    private var events: [ClickEvent] = []
    private var hits = 0
    private var misses = 0
    private var warmupClicks = 0
    private var reactionHits: [Double] = []
    private var interHit: [Double] = []
    private var dispatchLags: [Double] = []
    private var presentOverheads: [Double] = []

    private var hudTimer: Timer?
    private var endTimer: Timer?
    private var finalized = false

    init(options: GridOptions) {
        self.opts = options
        var rng = SplitMix64(seed: options.seed)
        if options.mode == .a {
            layout = GridLayout(cols: 16, rows: 16, sizePx: 768)
        } else {
            let n = rng.nextInt(in: 12...18)
            layout = GridLayout(cols: n, rows: n, sizePx: 768)
        }
        self.rng = rng
        super.init()
        if options.mode == .b { generateDistractors() }
    }

    // MARK: Setup

    private func generateDistractors() {
        let count = rng.nextInt(in: 6...10)
        var used = Set<Int>()
        while distractors.count < count {
            let col = rng.nextInt(layout.cols), row = rng.nextInt(layout.rows)
            let key = row * layout.cols + col
            if used.contains(key) { continue }
            used.insert(key)
            let shape = TargetShape.allCases[rng.nextInt(TargetShape.allCases.count)]
            let base = Palette.targetColors[rng.nextInt(Palette.targetColors.count)].hex
            // Muted: same hue family as real targets (defeats naive colour thresholds) but
            // blended toward the slate background. Static for the whole run.
            let muted = Palette.blend(base, toward: Palette.background, t: 0.30 + 0.12 * rng.nextDouble())
            let size = Double(rng.nextInt(in: 22...40))
            let jitter = { (r: inout SplitMix64) in Double(r.nextInt(in: -4...4)) }
            distractors.append(Distractor(col: col, row: row, shape: shape, color: Palette.hexString(muted),
                                          sizePx: size, offsetX: jitter(&rng), offsetY: jitter(&rng)))
        }
        blockedCells = used
    }

    func buildWindow() {
        let content = NSRect(x: 0, y: 0, width: playfieldPx, height: playfieldPx + hudPx)
        window = NSWindow(contentRect: content, styleMask: [.titled, .closable, .miniaturizable],
                          backing: .buffered, defer: false)
        window.title = opts.mode.title
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.backgroundColor = Palette.ns(Palette.background)
        window.delegate = self
        window.level = .floating // keep the benchmark unobscured
        window.setAccessibilityElement(true)

        let container = NSView(frame: content)
        container.wantsLayer = true
        container.setAccessibilityElement(false)

        playfield = PlayfieldView(frame: NSRect(x: 0, y: 0, width: playfieldPx, height: playfieldPx),
                                  layout: layout, mode: opts.mode)
        playfield.session = self
        playfield.distractors = distractors
        hud = HUDView(frame: NSRect(x: 0, y: playfieldPx, width: playfieldPx, height: hudPx))

        container.addSubview(playfield)
        container.addSubview(hud)
        window.contentView = container
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        window.makeFirstResponder(playfield)
    }

    private func installMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "Quit mach-bench", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu
        NSApp.mainMenu = main
    }

    // MARK: NSApplicationDelegate

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()
        buildWindow()
        NSApp.activate()
        launchNs = MachClock.nowNanos()
        startedAt = Date()

        hud.snapshot.footer = "\(opts.mode == .a ? "A 16×16" : "B \(layout.cols)×\(layout.rows)")  ·  seed \(opts.seed)  ·  \(opts.runTag)"
        refreshHUD()

        let hudTimer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshHUD() }
        }
        RunLoop.main.add(hudTimer, forMode: .common)
        self.hudTimer = hudTimer

        let warm = Timer(timeInterval: max(0, opts.warmupSec), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.beginRun() }
        }
        warm.tolerance = 0
        RunLoop.main.add(warm, forMode: .common)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        if phase == .running { finish(completed: false) }
    }

    // MARK: Run control

    private func beginRun() {
        guard phase == .warmup else { return }
        phase = .running
        presentNextTarget()
        runStartNs = targetPresentedNs
        let end = Timer(timeInterval: opts.durationSec, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish(completed: true) }
        }
        end.tolerance = 0
        RunLoop.main.add(end, forMode: .common)
        endTimer = end
    }

    func abort() {
        if phase == .running { finish(completed: false) }
        NSApp.terminate(nil)
    }

    private func makeNextTarget() -> TargetSpec {
        trialCounter += 1
        var col = 0, row = 0
        repeat {
            col = rng.nextInt(layout.cols)
            row = rng.nextInt(layout.rows)
        } while (previousTarget.map { $0.col == col && $0.row == row } ?? false)
            || blockedCells.contains(row * layout.cols + col)

        if opts.mode == .a {
            return TargetSpec(trial: trialCounter, col: col, row: row, colorName: "skydive-blue",
                              colorHex: Palette.skydiveBlueLight, shape: .square, sizePx: layout.nominalCellPx - 4)
        }
        let color = Palette.targetColors[rng.nextInt(Palette.targetColors.count)]
        let shape = TargetShape.allCases[rng.nextInt(TargetShape.allCases.count)]
        let size = Double(rng.nextInt(in: 32...56))
        return TargetSpec(trial: trialCounter, col: col, row: row, colorName: color.name,
                          colorHex: color.hex, shape: shape, sizePx: size)
    }

    /// Commit the next target and flush it to the WindowServer synchronously.
    private func presentNextTarget() {
        let t0 = MachClock.nowNanos()
        let next = makeNextTarget()
        target = next
        playfield.target = next
        playfield.needsDisplay = true
        playfield.displayIfNeeded()
        CATransaction.flush()
        targetPresentedNs = MachClock.nowNanos()
        presentOverheads.append(Double(targetPresentedNs &- t0) / 1e6)
    }

    func handleClick(at p: CGPoint, clickNs: UInt64, dispatchLagMs: Double) {
        guard phase == .running, let t = target else {
            if phase == .warmup { warmupClicks += 1 }
            return
        }
        let clicked = layout.cell(at: p)
        let hitRect = opts.mode == .a ? layout.cellRect(col: t.col, row: t.row)
                                      : playfield.targetRect(t).insetBy(dx: -2, dy: -2).union(layout.cellRect(col: t.col, row: t.row))
        let isHit = hitRect.contains(p)

        let tr = playfield.targetRect(t)
        let offset = hypot(Double(p.x - tr.midX), Double(p.y - tr.midY))
        let dist = previousTarget.map { hypot(Double($0.col - t.col), Double($0.row - t.row)) } ?? 0
        let reaction = Double(clickNs &- targetPresentedNs) / 1e6
        let inter: Double? = lastClickNs == 0 ? nil : Double(clickNs &- lastClickNs) / 1e6
        lastClickNs = clickNs

        events.append(ClickEvent(
            index: events.count, trial: t.trial, hit: isHit,
            col: clicked?.col ?? -1, row: clicked?.row ?? -1, targetCol: t.col, targetRow: t.row,
            reactionMs: round3(reaction), interClickMs: inter.map(round3), distanceCells: round3(dist),
            clickOffsetPx: round3(offset), eventDispatchLagMs: round3(dispatchLagMs),
            tMs: round3(Double(clickNs &- runStartNs) / 1e6),
            shape: opts.mode == .b ? t.shape.rawValue : nil,
            color: opts.mode == .b ? t.colorName : nil,
            sizePx: opts.mode == .b ? t.sizePx : nil))
        dispatchLags.append(dispatchLagMs)

        if isHit {
            hits += 1
            reactionHits.append(reaction)
            if lastHitNs != 0 { interHit.append(Double(clickNs &- lastHitNs) / 1e6) }
            lastHitNs = clickNs
            previousTarget = t
            presentNextTarget() // synchronous, immediately
        } else {
            misses += 1
        }
    }

    private func refreshHUD() {
        var s = hud.snapshot
        let now = MachClock.nowNanos()
        switch phase {
        case .warmup:
            s.phase = "WARMUP"
            s.secondsLeft = max(0, opts.warmupSec - Double(now &- launchNs) / 1e9)
        case .running:
            s.phase = "RUN"
            s.secondsLeft = max(0, opts.durationSec - Double(now &- runStartNs) / 1e9)
        case .finished:
            s.phase = "DONE"
            s.secondsLeft = 0
        }
        s.hits = hits
        s.misses = misses
        if !reactionHits.isEmpty {
            s.avgMs = reactionHits.reduce(0, +) / Double(reactionHits.count)
            let sorted = reactionHits.sorted()
            s.p50Ms = sorted[sorted.count / 2]
        }
        let endNs = phase == .finished ? runEndNs : now
        let elapsedMin = phase == .warmup ? 0 : Double(endNs &- runStartNs) / 6e10
        s.cpm = elapsedMin > 0.0005 ? Double(hits) / elapsedMin : 0
        hud.snapshot = s
        hud.needsDisplay = true
    }

    // MARK: Finish & export

    private func finish(completed: Bool) {
        guard !finalized, phase == .running else { return }
        finalized = true
        runEndNs = MachClock.nowNanos()
        phase = .finished
        endTimer?.invalidate()
        target = nil
        playfield.target = nil
        let reaction = LatencyStats.compute(from: reactionHits)
        playfield.overlayText = String(format: "RUN %@\n%d hits · %d misses · median %.1f ms",
                                       completed ? "COMPLETE" : "ABORTED", hits, misses, reaction.medianMs)
        playfield.needsDisplay = true
        refreshHUD()
        hudTimer?.invalidate()

        let result = buildResult(completed: completed, reaction: reaction)
        let path = writeResult(result)
        printSummary(result, path: path)
        if opts.pushDashboard { pushDashboard(result) }

        if opts.autoClose && completed {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
        }
    }

    private func buildResult(completed: Bool, reaction: LatencyStats) -> GridRunResult {
        let activeSec = Double(runEndNs &- runStartNs) / 1e9
        let minutes = max(activeSec / 60, 1e-9)
        let total = hits + misses
        let cpm = Double(hits) / minutes
        let screen = window.screen ?? NSScreen.main
        let display = GridRunResult.DisplayInfo(
            screen: screen?.localizedName ?? "unknown",
            maxFPS: screen?.maximumFramesPerSecond ?? 0,
            backingScale: Double(screen?.backingScaleFactor ?? 1),
            frame: screen.map { "\(Int($0.frame.width))x\(Int($0.frame.height))" } ?? "?")
        let ref = GridRunResult.Reference(
            skydiveFastestMs: 178, skydiveFastestCpm: 322, primaryTargetMs: 50, stretchTargetMs: 25,
            beatsSkydiveLatency: reaction.count > 0 && reaction.medianMs < 178,
            beatsSkydiveCpm: cpm > 322,
            meetsPrimaryTarget: reaction.count > 0 && reaction.medianMs <= 50,
            meetsStretchTarget: reaction.count > 0 && reaction.medianMs <= 25)
        var methodology = [
            "reactionMs = mouseDown handler MachClock (mach_continuous_time) − time CATransaction.flush() returned after drawing the target. It excludes compositor/scan-out latency (~1 display refresh) that the agent must also absorb, so true photon-to-click is ≈ reaction − 0…1 frame.",
            "clicksPerMin = hits / active minutes (first target present → end). wrongClicksPerMin = misses / active minutes.",
            "eventDispatchLagMs = systemUptime at handler − NSEvent.timestamp (HID event creation → AppKit dispatch).",
            "presentOverhead = time to pick, draw, displayIfNeeded and flush the next target (bench-side cost, included in agent inter-hit time).",
            "Target sequence is a pure function of --seed (SplitMix64); it never repeats the previous cell.",
            "Fairness: no AX labels, no IPC, no coordinate output until the run ends.",
        ]
        if opts.mode == .b {
            methodology.append("Benchmark B: per-trial random colour/shape/size (32–56 px); hit = target bbox (+2 px) ∪ target cell. Distractors are static muted shapes in target hue families, drawn from warmup onward; targets never spawn on distractor cells.")
        }
        return GridRunResult(
            suite: opts.mode.suite, benchmark: opts.mode.title,
            name: opts.name ?? "\(opts.mode.rawValue)-seed\(opts.seed)", runTag: opts.runTag, agent: opts.agentLabel,
            seed: opts.seed, startedAt: ISO8601DateFormatter().string(from: startedAt),
            configuredDurationSec: opts.durationSec, activeDurationSec: round3(activeSec), warmupSec: opts.warmupSec,
            completed: completed,
            grid: .init(cols: layout.cols, rows: layout.rows, playfieldPx: Double(playfieldPx),
                        nominalCellPx: round3(layout.nominalCellPx), hudPx: Double(hudPx)),
            display: display, hits: hits, misses: misses, totalClicks: total, warmupClicks: warmupClicks,
            accuracyPct: total > 0 ? round3(Double(hits) / Double(total) * 100) : 0,
            clicksPerMin: round3(cpm), wrongClicksPerMin: round3(Double(misses) / minutes),
            reaction: reaction, interHit: LatencyStats.compute(from: interHit),
            eventDispatchLag: LatencyStats.compute(from: dispatchLags),
            presentOverhead: LatencyStats.compute(from: presentOverheads),
            reference: ref, distractors: opts.mode == .b ? distractors : nil,
            methodology: methodology, events: events)
    }

    private func writeResult(_ r: GridRunResult) -> String? {
        let path = opts.outPath ?? "benchmarks/\(opts.mode.filePrefix)-\(fileTimestamp()).json"
        let url = URL(fileURLWithPath: path)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(r).write(to: url, options: .atomic)
            return url.path
        } catch {
            FileHandle.standardError.write("mach-bench: failed to write \(path): \(error)\n".data(using: .utf8)!)
            return nil
        }
    }

    private func printSummary(_ r: GridRunResult, path: String?) {
        let s = r.reaction
        print("""
        ── Project Mach Benchmark \(r.suite) ── \(r.name) [\(r.runTag)] \(r.completed ? "COMPLETE" : "ABORTED")
          grid \(r.grid.cols)x\(r.grid.rows)  seed \(r.seed)  active \(String(format: "%.2f", r.activeDurationSec)) s
          hits \(r.hits)  misses \(r.misses)  accuracy \(String(format: "%.2f", r.accuracyPct))%
          reaction ms  mean \(s.meanMs)  p50 \(s.medianMs)  p95 \(s.p95Ms)  p99 \(s.p99Ms)  (n=\(s.count))
          clicks/min \(String(format: "%.1f", r.clicksPerMin))  wrong/min \(String(format: "%.1f", r.wrongClicksPerMin))
          vs Skydive Fastest (178 ms / 322 cpm): latency \(r.reference.beatsSkydiveLatency ? "BEATS" : "behind")  cpm \(r.reference.beatsSkydiveCpm ? "BEATS" : "behind")
          primary 50 ms: \(r.reference.meetsPrimaryTarget ? "MET" : "not met")  stretch 25 ms: \(r.reference.meetsStretchTarget ? "MET" : "not met")
          results → \(path ?? "(write failed)")
        """)
    }

    private func pushDashboard(_ r: GridRunResult) {
        DashboardClient.shared.recordBenchmark(
            suite: r.suite, name: r.name, tag: r.runTag, agent: r.agent, stats: r.reaction,
            cpm: r.clicksPerMin, accuracyPct: r.accuracyPct, wrongClicksPerMin: r.wrongClicksPerMin,
            config: "grid=\(r.grid.cols)x\(r.grid.rows) seed=\(r.seed) dur=\(r.configuredDurationSec)s warmup=\(r.warmupSec)s",
            notes: "\(r.completed ? "complete" : "aborted"); hits=\(r.hits) misses=\(r.misses); interHit p50=\(r.interHit.medianMs)ms")
    }
}

// MARK: - Shared utils

@inline(__always) func round3(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }

func fileTimestamp() -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyyMMdd-HHmmss"
    return f.string(from: Date())
}

/// Entry point for grid-a / grid-b. Never returns.
@MainActor
func runGridBenchmark(_ opts: GridOptions) -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let session = GridBenchmarkSession(options: opts)
    app.delegate = session
    withExtendedLifetime(session) { app.run() }
    exit(0)
}
