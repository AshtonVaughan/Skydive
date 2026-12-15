// SemanticGroundingBench.swift — Benchmark C: held-out semantic GUI grounding.
//
// Each trial renders a fresh 1280×720 macOS-style scene OFFSCREEN from real AppKit controls
// (NSButton / SF Symbol toolbar buttons / checkboxes / NSSlider) plus a drawn nested menu, in
// Light or Dark appearance. Ground-truth boxes are the controls' alignment rects (the visible
// bezel, not the padded frame). Providers get the exact JPEG + a natural-language prompt and
// must return one (x, y); a strict hit means the point is inside the true box.

import Foundation
import AppKit
import Vision
import MachShared

// MARK: - Options & model

struct SemanticOptions {
    var trials = 12
    var seed: UInt64 = 42
    var providers: [String] = ["holo", "deepseek", "ocr"]
    var pushDashboard = false
    var outPath: String? = nil
    var runTag = "measured"
    var saveImages = false
    var holoURL = "http://127.0.0.1:4790/ground"
    var holoMode = "both"              // single | foveated | both (used when provider "holo" is selected)
    var holoMaxSide = 1280             // single-pass max_side sent to the server (1280 = true 720p)
    var holoCropSize = 384             // foveated fine-pass crop side
    var deepseekModel = "deepseek-flash"
    var deepseekCoords = "normalized"   // normalized (0–1000) | pixel (1280×720)
    var timeoutSec: Double = 30
    var warmup = true
}

struct GTBox: Codable {
    let x: Double, y: Double, w: Double, h: Double
    init(_ r: CGRect) { x = Double(r.minX); y = Double(r.minY); w = Double(r.width); h = Double(r.height) }
    func contains(_ px: Double, _ py: Double) -> Bool { px >= x && px <= x + w && py >= y && py <= y + h }
    var cx: Double { x + w / 2 }
    var cy: Double { y + h / 2 }
    /// Euclidean distance from point to the box (0 when inside).
    func distance(_ px: Double, _ py: Double) -> Double {
        let dx = max(x - px, 0, px - (x + w)), dy = max(y - py, 0, py - (y + h))
        return hypot(dx, dy)
    }
}

struct GTControl: Codable {
    let id: String
    let kind: String          // button | icon | checkbox | slider | menu
    let label: String
    let prompt: String
    let ocrQuery: String?     // text an OCR-only matcher may search for (nil for icons)
    let box: GTBox
}

struct GroundingPrediction: Codable {
    let provider: String
    var x: Double? = nil
    var y: Double? = nil
    var hit = false
    var centerErrorPx: Double? = nil   // distance to the true box centre
    var boxErrorPx: Double? = nil      // distance to the true box (0 when inside)
    var latencyMs: Double? = nil       // client-observed request → answer
    var ttftMs: Double? = nil          // first token / first byte
    var timeToActionMs: Double? = nil  // DeepSeek: first parseable "C x y"
    var serverTotalMs: Double? = nil   // Holo self-reported total_ms
    var raw: String? = nil
    var rawX: Double? = nil            // coordinates exactly as the model returned them
    var rawY: Double? = nil
    var confidence: Double? = nil      // OCR: 3 = exact label match, 2 = substring match
    var serverMode: String? = nil      // Holo: single | foveated | foveated-coarse-fallback …
    var coarseMs: Double? = nil        // Holo foveated: stage timings reported by the server
    var fineMs: Double? = nil
    var composedFrom: [String]? = nil  // hybrid: constituent providers actually consulted
    var error: String? = nil
}

struct GroundingTrial: Codable {
    let index: Int
    let theme: String
    let sceneSeed: UInt64
    let target: GTControl
    var predictions: [GroundingPrediction] = []
}

struct GroundingProviderSummary: Codable {
    let provider: String
    let status: String
    let note: String
    let trials: Int
    let predictions: Int
    let hits: Int
    let accuracyPct: Double
    let meanCenterErrorPx: Double?
    let latency: LatencyStats
    let ttft: LatencyStats?
    let timeToAction: LatencyStats?
    let serverTotal: LatencyStats?
    let accuracyByKind: [String: Double]
    let accuracyByTheme: [String: Double]
    let warmupMs: Double?
}

struct GroundingReport: Codable {
    let suite: String
    let benchmark: String
    let timestamp: String
    let seed: UInt64
    let runTag: String
    let imageSize: String
    let methodology: [String]
    let providers: [GroundingProviderSummary]
    let trials: [GroundingTrial]
}

// MARK: - Scene renderer (real AppKit controls, offscreen)

private final class FlippedCanvas: NSView {
    var paint: ((CGContext, CGRect) -> Void)?
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        paint?(ctx, bounds)
    }
}

struct RenderedScene {
    let image: CGImage
    let jpeg: Data
    let controls: [GTControl]
}

@MainActor
final class GroundingSceneRenderer {
    static let W: CGFloat = 1280, H: CGFloat = 720

    static let buttonPool = ["Export PDF", "Save Changes", "Cancel", "New Document", "Share", "Archive", "Delete Draft"]
    static let confusable = ["Save", "Save As…", "Export", "Export To…"]
    static let icons: [(symbol: String, label: String, phrase: String)] = [
        ("gearshape", "settings", "gear settings"),
        ("magnifyingglass", "search", "magnifying glass search"),
        ("bell", "notifications", "bell notifications"),
        ("arrow.down.circle", "download", "download arrow"),
        ("plus", "add", "plus add"),
    ]
    static let distractorIcons = ["square.and.arrow.up", "trash", "star", "folder"]
    static let checkboxes = ["Enable auto-save", "Dark appearance", "Local-only mode"]
    static let sliders = ["Cursor speed", "Zoom level"]
    static let menuItems = ["New Document", "Open…", "Open Recent", "Save", "Save As…", "Export", "Print…"]
    static let submenuItems = ["PDF…", "PNG Image…", "Web Page…"]

    private struct Theme {
        let window: UInt32, titlebar: UInt32, sidebar: UInt32, separator: UInt32
        let text: NSColor, secondary: NSColor, menuBg: UInt32, menuHighlight: UInt32
    }
    private let darkTheme = Theme(window: 0x1E1E1E, titlebar: 0x2B2B2B, sidebar: 0x262626, separator: 0x3A3A3A,
                                  text: NSColor(white: 0.92, alpha: 1), secondary: NSColor(white: 0.6, alpha: 1),
                                  menuBg: 0x2F2F31, menuHighlight: 0x0A64D8)
    private let lightTheme = Theme(window: 0xF2F2F2, titlebar: 0xFAFAFA, sidebar: 0xE6E6E8, separator: 0xD0D0D0,
                                   text: NSColor(white: 0.1, alpha: 1), secondary: NSColor(white: 0.45, alpha: 1),
                                   menuBg: 0xF6F6F6, menuHighlight: 0x0A64D8)

    func render(seed: UInt64, dark: Bool) -> RenderedScene {
        var rng = SplitMix64(seed: seed)
        let theme = dark ? darkTheme : lightTheme
        let W = Self.W, H = Self.H
        let root = FlippedCanvas(frame: NSRect(x: 0, y: 0, width: W, height: H))
        root.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        var controls: [GTControl] = []

        func box(of v: NSView) -> GTBox { GTBox(v.alignmentRect(forFrame: v.frame).integral) }

        // Menu geometry decided up-front so the canvas painter can draw it.
        let menuOnLeft = rng.nextInt(2) == 0
        let menuOrigin = CGPoint(x: menuOnLeft ? 260 + CGFloat(rng.nextInt(80)) : 760 + CGFloat(rng.nextInt(60)),
                                 y: 400 + CGFloat(rng.nextInt(40)))
        let menuW: CGFloat = 220, rowH: CGFloat = 24, subW: CGFloat = 180
        let exportRow = Self.menuItems.firstIndex(of: "Export")!
        let subOrigin = CGPoint(x: menuOrigin.x + menuW - 4, y: menuOrigin.y + 6 + CGFloat(exportRow) * rowH - 6)
        let titleText = ["Quarterly Report — Edited", "Launch Plan.pages", "Design Review Notes", "Budget FY27 — Draft"][rng.nextInt(4)]
        let sidebarItems = ["Documents", "Recents", "Shared with Me", "Archived Items", "Drafts Folder", "Templates"]

        root.paint = { ctx, bounds in
            func fill(_ r: CGRect, _ hex: UInt32, radius: CGFloat = 0) {
                ctx.setFillColor(Palette.cg(hex))
                if radius > 0 { ctx.addPath(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)); ctx.fillPath() }
                else { ctx.fill(r) }
            }
            func text(_ s: String, _ p: CGPoint, size: CGFloat = 13, weight: NSFont.Weight = .regular, color: NSColor) {
                (s as NSString).draw(at: p, withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color])
            }
            fill(bounds, theme.window)
            fill(CGRect(x: 0, y: 0, width: bounds.width, height: 52), theme.titlebar)
            fill(CGRect(x: 0, y: 52, width: bounds.width, height: 1), theme.separator)
            for (i, c) in [UInt32(0xFF5F57), 0xFEBC2E, 0x28C840].enumerated() {
                ctx.setFillColor(Palette.cg(c))
                ctx.fillEllipse(in: CGRect(x: 20 + CGFloat(i) * 20, y: 20, width: 12, height: 12))
            }
            text(titleText, CGPoint(x: 250, y: 17), size: 13, weight: .semibold, color: theme.text)
            fill(CGRect(x: 0, y: 53, width: 220, height: bounds.height - 53), theme.sidebar)
            text("LIBRARY", CGPoint(x: 18, y: 72), size: 10, weight: .semibold, color: theme.secondary)
            for (i, item) in sidebarItems.enumerated() {
                text(item, CGPoint(x: 18, y: 96 + CGFloat(i) * 28), color: theme.text)
            }
            text("Preferences", CGPoint(x: 640, y: 200), size: 11, weight: .semibold, color: theme.secondary)
            text("Last synced 4 minutes ago · 3 collaborators", CGPoint(x: 260, y: 680), size: 11, color: theme.secondary)

            // Drawn nested menu (NSMenu cannot be rendered offscreen).
            let shadow = dark ? 0x000000 : 0xB8B8B8 as UInt32
            fill(CGRect(x: menuOrigin.x + 2, y: menuOrigin.y + 3, width: menuW, height: CGFloat(Self.menuItems.count) * rowH + 12), shadow, radius: 8)
            fill(CGRect(x: menuOrigin.x, y: menuOrigin.y, width: menuW, height: CGFloat(Self.menuItems.count) * rowH + 12), theme.menuBg, radius: 8)
            for (i, item) in Self.menuItems.enumerated() {
                let r = CGRect(x: menuOrigin.x + 5, y: menuOrigin.y + 6 + CGFloat(i) * rowH, width: menuW - 10, height: rowH)
                let highlighted = i == exportRow
                if highlighted { fill(r, theme.menuHighlight, radius: 4) }
                let c = highlighted ? NSColor.white : theme.text
                text(item, CGPoint(x: r.minX + 14, y: r.minY + 4), color: c)
                if item == "Export" || item == "Open Recent" { text("›", CGPoint(x: r.maxX - 16, y: r.minY + 2), size: 15, color: c) }
                if item == "Save" { text("⌘S", CGPoint(x: r.maxX - 34, y: r.minY + 4), color: highlighted ? c : theme.secondary) }
            }
            let subH = CGFloat(Self.submenuItems.count) * rowH + 12
            fill(CGRect(x: subOrigin.x + 2, y: subOrigin.y + 3, width: subW, height: subH), shadow, radius: 8)
            fill(CGRect(x: subOrigin.x, y: subOrigin.y, width: subW, height: subH), theme.menuBg, radius: 8)
            for (i, item) in Self.submenuItems.enumerated() {
                text(item, CGPoint(x: subOrigin.x + 19, y: subOrigin.y + 10 + CGFloat(i) * rowH), color: theme.text)
            }
        }

        // Menu ground truth.
        for (i, item) in Self.submenuItems.enumerated() {
            let r = CGRect(x: subOrigin.x + 5, y: subOrigin.y + 6 + CGFloat(i) * rowH, width: subW - 10, height: rowH)
            controls.append(GTControl(id: "menu.export.\(i)", kind: "menu", label: item,
                                      prompt: "Click \(item) in the open Export submenu",
                                      ocrQuery: item, box: GTBox(r)))
        }
        for item in ["Open…", "Print…"] {
            let i = Self.menuItems.firstIndex(of: item)!
            let r = CGRect(x: menuOrigin.x + 5, y: menuOrigin.y + 6 + CGFloat(i) * rowH, width: menuW - 10, height: rowH)
            controls.append(GTControl(id: "menu.file.\(item)", kind: "menu", label: item,
                                      prompt: "Click \(item) in the open File menu", ocrQuery: item, box: GTBox(r)))
        }

        // Toolbar icons (targets + distractors), shuffled.
        var toolbar: [(symbol: String, label: String?, phrase: String?)] =
            Self.icons.map { ($0.symbol, $0.label, $0.phrase) } + Self.distractorIcons.map { ($0, nil, nil) }
        shuffle(&toolbar, &rng)
        var tx: CGFloat = 640 + CGFloat(rng.nextInt(60))
        for icon in toolbar {
            guard let img = NSImage(systemSymbolName: icon.symbol, accessibilityDescription: nil) else { continue }
            let b = NSButton(image: img, target: nil, action: nil)
            b.bezelStyle = .toolbar
            b.imageScaling = .scaleProportionallyDown
            b.frame = NSRect(x: tx, y: 12, width: 36, height: 28)
            root.addSubview(b)
            if let label = icon.label, let phrase = icon.phrase {
                controls.append(GTControl(id: "icon.\(label)", kind: "icon", label: label,
                                          prompt: "Click the \(phrase) icon in the toolbar", ocrQuery: nil, box: box(of: b)))
            }
            tx += 44 + CGFloat(rng.nextInt(8))
        }

        // Text buttons: all confusable pairs + 5 of the 7 pool buttons, shuffled into flowing rows.
        var pool = Self.buttonPool
        shuffle(&pool, &rng)
        var labels = Array(pool.prefix(5)) + Self.confusable
        shuffle(&labels, &rng)
        var bx: CGFloat = 260 + CGFloat(rng.nextInt(30)), by: CGFloat = 80 + CGFloat(rng.nextInt(16))
        for label in labels {
            let b = NSButton(title: label, target: nil, action: nil)
            b.bezelStyle = .push
            if label == "Save Changes" || label == "Export PDF" { b.keyEquivalent = rng.nextInt(2) == 0 ? "\r" : "" }
            if label == "Delete Draft" { b.hasDestructiveAction = true }
            b.sizeToFit()
            var f = b.frame
            f.size.width = max(f.width, 90)
            if bx + f.width > 1240 { bx = 260 + CGFloat(rng.nextInt(30)); by += 48 }
            f.origin = CGPoint(x: bx, y: by)
            b.frame = f
            root.addSubview(b)
            controls.append(GTControl(id: "button.\(label)", kind: "button", label: label,
                                      prompt: "Click the \(label) button", ocrQuery: label, box: box(of: b)))
            bx += f.width + 14 + CGFloat(rng.nextInt(24))
        }

        // Checkboxes (column, shuffled order, random states).
        var cbs = Self.checkboxes
        shuffle(&cbs, &rng)
        let cbY: CGFloat = max(by + 70, 210)
        for (i, title) in cbs.enumerated() {
            let c = NSButton(checkboxWithTitle: title, target: nil, action: nil)
            c.state = rng.nextInt(2) == 0 ? .on : .off
            c.sizeToFit()
            c.setFrameOrigin(CGPoint(x: 262, y: cbY + CGFloat(i) * 30))
            root.addSubview(c)
            controls.append(GTControl(id: "checkbox.\(title)", kind: "checkbox", label: title,
                                      prompt: "Click the checkbox next to \(title)", ocrQuery: title, box: box(of: c)))
        }

        // Sliders with leading labels.
        var sls = Self.sliders
        shuffle(&sls, &rng)
        for (i, title) in sls.enumerated() {
            let y = cbY + 4 + CGFloat(i) * 44
            let l = NSTextField(labelWithString: title)
            l.sizeToFit()
            l.setFrameOrigin(CGPoint(x: 640, y: y))
            root.addSubview(l)
            let s = NSSlider(value: Double(20 + rng.nextInt(60)), minValue: 0, maxValue: 100, target: nil, action: nil)
            s.frame = NSRect(x: 760, y: y - 3, width: 200 + CGFloat(rng.nextInt(60)), height: 22)
            root.addSubview(s)
            controls.append(GTControl(id: "slider.\(title)", kind: "slider", label: title,
                                      prompt: "Click the \(title) slider", ocrQuery: title, box: box(of: s)))
        }

        // Offscreen window (never ordered in) so controls get a backing & appearance.
        let win = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: W, height: H),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.appearance = root.appearance
        win.contentView = root
        root.layoutSubtreeIfNeeded()

        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(W), pixelsHigh: Int(H), bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: W, height: H)
        root.appearance!.performAsCurrentDrawingAppearance {
            root.cacheDisplay(in: root.bounds, to: rep)
        }
        win.contentView = nil
        let cg = rep.cgImage!
        let jpeg = NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: 0.92]) ?? Data()
        return RenderedScene(image: cg, jpeg: jpeg, controls: controls)
    }

    private func shuffle<T>(_ a: inout [T], _ rng: inout SplitMix64) {
        guard a.count > 1 else { return }
        for i in stride(from: a.count - 1, to: 0, by: -1) { a.swapAt(i, rng.nextInt(i + 1)) }
    }
}

// MARK: - Providers

protocol GroundingProvider: AnyObject {
    var name: String { get }
    /// nil = usable; otherwise the reason this provider is unavailable.
    func availability() async -> String?
    func predict(scene: RenderedScene, prompt: String, target: GTControl) async -> GroundingPrediction
}

final class HoloProvider: GroundingProvider {
    let name: String
    let url: URL
    let session: URLSession
    let mode: String       // single | foveated
    let maxSide: Int
    let cropSize: Int

    init(url: String, timeout: Double, mode: String, maxSide: Int, cropSize: Int) {
        self.name = "holo-\(mode)"
        self.mode = mode
        self.maxSide = mode == "foveated" ? 1280 : maxSide
        self.cropSize = cropSize
        self.url = URL(string: url)!
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout
        session = URLSession(configuration: cfg)
    }

    func availability() async -> String? {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{}".utf8)
        req.timeoutInterval = 3
        do {
            _ = try await session.data(for: req)
            return nil // any HTTP answer (even 4xx for the empty probe) means the server is up
        } catch {
            return "Holo server not reachable at \(url.absoluteString) (\(error.localizedDescription)) — start the local MLX grounding server first"
        }
    }

    func predict(scene: RenderedScene, prompt: String, target: GTControl) async -> GroundingPrediction {
        var p = GroundingPrediction(provider: name)
        var body: [String: Any] = ["prompt": prompt, "image_b64": scene.jpeg.base64EncodedString(),
                                   "width": 1280, "height": 720, "max_side": maxSide, "mode": mode]
        if mode == "foveated" { body["crop_size"] = cropSize }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let t0 = MachClock.nowNanos()
        do {
            let (data, resp) = try await session.data(for: req)
            p.latencyMs = MachClock.elapsedMs(since: t0)
            let raw = String(data: data.prefix(600), encoding: .utf8) ?? ""
            p.raw = raw
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                p.error = "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)"
                return p
            }
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  var x = (obj["x"] as? NSNumber)?.doubleValue, var y = (obj["y"] as? NSNumber)?.doubleValue else {
                p.error = "response missing numeric x/y"
                return p
            }
            // Coordinate-space normalisation (documented in report methodology).
            if (obj["normalized"] as? Bool) == true || (x <= 1 && y <= 1) {
                x *= 1280; y *= 720
            } else if let w = (obj["image_width"] as? NSNumber)?.doubleValue, let h = (obj["image_height"] as? NSNumber)?.doubleValue, w > 0, h > 0, (w != 1280 || h != 720) {
                x *= 1280 / w; y *= 720 / h
            }
            p.x = x; p.y = y
            p.ttftMs = (obj["ttft_ms"] as? NSNumber)?.doubleValue
            p.serverTotalMs = (obj["total_ms"] as? NSNumber)?.doubleValue
            p.serverMode = obj["mode"] as? String
            p.coarseMs = (obj["coarse_ms"] as? NSNumber)?.doubleValue
            p.fineMs = (obj["fine_ms"] as? NSNumber)?.doubleValue
        } catch {
            p.latencyMs = MachClock.elapsedMs(since: t0)
            p.error = error.localizedDescription
        }
        return p
    }
}

final class DeepSeekProvider: GroundingProvider {
    let name = "deepseek"
    let model: String
    let normalized: Bool
    let session: URLSession
    private let key: String?
    private let endpoint = URL(string: "https://api.deepseek.com/chat/completions")!

    init(model: String, coords: String, timeout: Double) {
        self.model = model
        self.normalized = coords == "normalized"
        let env = ProcessInfo.processInfo.environment["DEEPSEEK_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        key = (env?.isEmpty == false ? env : nil) ?? keychainSecret(service: "ProjectMach", account: "DEEPSEEK_API_KEY")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout * 2
        cfg.urlCache = nil
        session = URLSession(configuration: cfg)
    }

    func availability() async -> String? {
        key == nil ? "no DeepSeek key (env DEEPSEEK_API_KEY or Keychain service ProjectMach / account DEEPSEEK_API_KEY)" : nil
    }

    func predict(scene: RenderedScene, prompt: String, target: GTControl) async -> GroundingPrediction {
        var p = GroundingPrediction(provider: name)
        guard let key else { p.error = "no key"; return p }
        let system = normalized ? """
        You are a GUI grounding model. Locate the element the user asks for in the attached screenshot.
        Answer in NORMALIZED integer coordinates on a 0–1000 scale for BOTH axes, independent of the image's pixel size:
        (0,0) is the top-left corner and (1000,1000) is the bottom-right corner; 0 <= x <= 1000, 0 <= y <= 1000.
        Reply with exactly one line: C x y — the normalized centre of the element. No other text.
        """ : """
        You are a GUI grounding model. The attached screenshot is exactly 1280x720 pixels, origin at the top-left.
        Reply with exactly one line: C x y — the integer pixel coordinates of the centre of the element the user asks for.
        No other text.
        """
        let body: [String: Any] = [
            "model": model, "stream": true, "max_tokens": 24, "temperature": 0,
            "thinking": ["type": "disabled"],
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": [
                    ["type": "text", "text": prompt],
                    ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + scene.jpeg.base64EncodedString()]],
                ] as [[String: Any]]],
            ],
        ]
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let regex = try! NSRegularExpression(pattern: #"C\s+(-?\d+(?:\.\d+)?)\s*[, ]\s*(-?\d+(?:\.\d+)?)"#)
        let t0 = MachClock.nowNanos()
        var text = ""
        do {
            let (bytes, resp) = try await session.bytes(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                var errBody = ""
                for try await line in bytes.lines { errBody += line; if errBody.count > 500 { break } }
                p.latencyMs = MachClock.elapsedMs(since: t0)
                p.error = "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1): \(errBody.prefix(300))"
                return p
            }
            for try await line in bytes.lines {
                guard line.hasPrefix("data:") else { continue }
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" { break }
                guard let d = payload.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let choice = (obj["choices"] as? [[String: Any]])?.first,
                      let delta = choice["delta"] as? [String: Any] else { continue }
                if let c = delta["content"] as? String, !c.isEmpty {
                    if p.ttftMs == nil { p.ttftMs = MachClock.elapsedMs(since: t0) }
                    text += c
                    if p.timeToActionMs == nil,
                       let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                       let xr = Range(m.range(at: 1), in: text), let yr = Range(m.range(at: 2), in: text) {
                        p.timeToActionMs = MachClock.elapsedMs(since: t0)
                        let rx = Double(text[xr]) ?? 0, ry = Double(text[yr]) ?? 0
                        p.rawX = rx; p.rawY = ry
                        if normalized {
                            p.x = (rx / 1000.0 * 1280).rounded()
                            p.y = (ry / 1000.0 * 720).rounded()
                        } else {
                            p.x = rx; p.y = ry
                        }
                    }
                }
            }
            p.latencyMs = MachClock.elapsedMs(since: t0)
            p.raw = String(text.prefix(200))
            if p.x == nil { p.error = "no parseable 'C x y' in reply" }
        } catch {
            p.latencyMs = MachClock.elapsedMs(since: t0)
            p.raw = String(text.prefix(200))
            p.error = error.localizedDescription
        }
        return p
    }
}

final class OCRGroundingProvider: GroundingProvider {
    let name = "ocr"
    func availability() async -> String? { nil }

    static func normalize(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: "…", with: "...")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
    }

    func predict(scene: RenderedScene, prompt: String, target: GTControl) async -> GroundingPrediction {
        var p = GroundingPrediction(provider: name)
        let t0 = MachClock.nowNanos()
        guard let query = target.ocrQuery else {
            p.latencyMs = MachClock.elapsedMs(since: t0)
            p.error = "no text label (icon) — OCR cannot ground"
            return p
        }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .fast
        req.usesLanguageCorrection = false
        do { try VNImageRequestHandler(cgImage: scene.image, options: [:]).perform([req]) } catch {
            p.error = "Vision: \(error.localizedDescription)"; return p
        }
        let q = Self.normalize(query)
        var best: (score: Int, len: Int, box: CGRect)?
        for obs in req.results ?? [] {
            guard let cand = obs.topCandidates(1).first else { continue }
            let s = Self.normalize(cand.string)
            var score = 0
            var rect = obs.boundingBox
            if s == q { score = 3 }
            else if let r = cand.string.range(of: query.replacingOccurrences(of: "…", with: ""), options: .caseInsensitive) {
                score = 2
                if let sub = try? cand.boundingBox(for: r)?.boundingBox { rect = sub }
            }
            guard score > 0 else { continue }
            if best == nil || score > best!.score || (score == best!.score && s.count < best!.len) {
                best = (score, s.count, rect)
            }
        }
        p.latencyMs = MachClock.elapsedMs(since: t0)
        guard let b = best else { p.error = "label '\(query)' not found by OCR"; return p }
        p.x = Double(b.box.midX) * 1280
        p.y = (1 - Double(b.box.midY)) * 720
        p.confidence = Double(b.score)
        return p
    }
}

// MARK: - Runner

final class SemanticGroundingRunner: @unchecked Sendable {
    let opts: SemanticOptions
    init(options: SemanticOptions) { opts = options }

    func run() async -> Int32 {
        let renderer = await MainActor.run { GroundingSceneRenderer() }
        var root = SplitMix64(seed: opts.seed)

        // Build held-out trials: kinds rotate so every category is covered; scene seeds derive from --seed.
        var kinds = ["button", "icon", "checkbox", "slider", "menu"]
        for i in stride(from: kinds.count - 1, to: 0, by: -1) { kinds.swapAt(i, root.nextInt(i + 1)) }
        var trials: [GroundingTrial] = []
        var scenes: [RenderedScene] = []
        let imgDir = opts.saveImages ? "benchmarks/benchC-\(fileTimestamp())-scenes" : nil
        if let imgDir { try? FileManager.default.createDirectory(atPath: imgDir, withIntermediateDirectories: true) }
        for i in 0..<opts.trials {
            let sceneSeed = root.next()
            let dark = i % 2 == 1
            let scene = await MainActor.run { renderer.render(seed: sceneSeed, dark: dark) }
            let kind = kinds[i % kinds.count]
            let candidates = scene.controls.filter { $0.kind == kind }
            let target = candidates[root.nextInt(candidates.count)]
            trials.append(GroundingTrial(index: i, theme: dark ? "dark" : "light", sceneSeed: sceneSeed, target: target))
            scenes.append(scene)
            if let imgDir { try? scene.jpeg.write(to: URL(fileURLWithPath: "\(imgDir)/trial-\(i).jpg")) }
        }
        benchLog("semantic-c", "rendered \(trials.count) held-out scenes (\(trials.filter { $0.theme == "dark" }.count) dark)")

        var providers: [GroundingProvider] = []
        for name in opts.providers {
            switch name {
            case "holo-single", "holo-foveated":
                providers.append(HoloProvider(url: opts.holoURL, timeout: opts.timeoutSec,
                                              mode: String(name.dropFirst(5)), maxSide: opts.holoMaxSide, cropSize: opts.holoCropSize))
            case "deepseek": providers.append(DeepSeekProvider(model: opts.deepseekModel, coords: opts.deepseekCoords, timeout: opts.timeoutSec))
            case "ocr": providers.append(OCRGroundingProvider())
            default: break
            }
        }

        var summaries: [GroundingProviderSummary] = []
        for provider in providers {
            if let why = await provider.availability() {
                benchLog("semantic-c", "\(provider.name): SKIPPED — \(why)")
                summaries.append(summarize(provider.name, status: "skipped", note: why, trials: trials, warmupMs: nil))
                continue
            }
            var warmupMs: Double?
            if opts.warmup, let s = scenes.first {
                let w = await provider.predict(scene: s, prompt: trials[0].target.prompt, target: trials[0].target)
                warmupMs = w.latencyMs
            }
            var consecutiveHTTPErrors = 0
            var aborted: String?
            for i in trials.indices {
                if let aborted {
                    var p = GroundingPrediction(provider: provider.name); p.error = "not run: \(aborted)"
                    trials[i].predictions.append(p); continue
                }
                var p = await provider.predict(scene: scenes[i], prompt: trials[i].target.prompt, target: trials[i].target)
                let box = trials[i].target.box
                if let x = p.x, let y = p.y {
                    p.hit = box.contains(x, y)
                    p.centerErrorPx = round3(hypot(x - box.cx, y - box.cy))
                    p.boxErrorPx = round3(box.distance(x, y))
                }
                if let e = p.error, e.hasPrefix("HTTP") { consecutiveHTTPErrors += 1 } else { consecutiveHTTPErrors = 0 }
                if consecutiveHTTPErrors >= 2 && !trials[..<i].contains(where: { $0.predictions.last?.provider == provider.name && $0.predictions.last?.x != nil }) {
                    aborted = "provider returned HTTP errors on the first trials (\(p.error ?? ""))"
                }
                benchLog("semantic-c", String(format: "%@ trial %2d %-8@ %@ %@", provider.name, i, trials[i].target.kind as NSString,
                                              p.hit ? "HIT " : "miss", p.latencyMs.map { String(format: "%.0f ms", $0) } ?? "-"))
                trials[i].predictions.append(p)
            }
            summaries.append(summarize(provider.name, status: aborted == nil ? "ok" : "error",
                                       note: aborted ?? "", trials: trials, warmupMs: warmupMs))
        }

        // Hybrid routes, composed from the per-trial calls measured above on the identical scenes.
        // Routing decisions use only information available at run time (never ground truth):
        // OCR is trusted only on an EXACT label match; otherwise the fallback provider is consulted.
        // Latency = OCR time + fallback time (sequential), i.e. what a serial router would pay.
        let okNames = Set(summaries.filter { $0.status == "ok" }.map(\.provider))
        for (hybrid, fallback) in [("hybrid-local", "holo-foveated"), ("hybrid-cloud", "deepseek")]
        where okNames.contains("ocr") && okNames.contains(fallback) {
            for i in trials.indices {
                guard let o = trials[i].predictions.first(where: { $0.provider == "ocr" }),
                      let f = trials[i].predictions.first(where: { $0.provider == fallback }) else { continue }
                var h = GroundingPrediction(provider: hybrid)
                let useOCR = (o.confidence ?? 0) >= 3 && o.x != nil
                let chosen = useOCR ? o : f
                h.x = chosen.x; h.y = chosen.y; h.hit = chosen.hit
                h.centerErrorPx = chosen.centerErrorPx; h.boxErrorPx = chosen.boxErrorPx
                h.latencyMs = useOCR ? o.latencyMs : (o.latencyMs ?? 0) + (f.latencyMs ?? 0)
                h.composedFrom = useOCR ? ["ocr"] : ["ocr", fallback]
                h.error = chosen.error
                trials[i].predictions.append(h)
            }
            let usedOCR = trials.filter { $0.predictions.first { $0.provider == hybrid }?.composedFrom == ["ocr"] }.count
            summaries.append(summarize(hybrid, status: "ok",
                                       note: "composed: OCR exact-match → \(fallback); OCR answered \(usedOCR)/\(trials.count) trials",
                                       trials: trials, warmupMs: nil))
        }

        let report = GroundingReport(
            suite: "C", benchmark: "Project Mach — Benchmark C (Held-Out Semantic GUI Grounding)",
            timestamp: ISO8601DateFormatter().string(from: Date()), seed: opts.seed, runTag: opts.runTag,
            imageSize: "1280x720",
            methodology: [
                "Scenes are rendered offscreen from real AppKit controls (NSButton push/toolbar/checkbox, NSSlider) plus a drawn File ▸ Export submenu; light and dark appearance alternate per trial. Layout, button subset, order and states derive from SplitMix64(--seed) and are never reused across trials (held-out).",
                "Ground truth = control alignmentRect (visible bezel, integral pixels). Strict hit = predicted point inside that box. centerErrorPx = distance to box centre.",
                "Every scene contains both members of the confusable pairs Save / Save As… and Export / Export To…, plus 4 toolbar distractor icons.",
                "Latency = client wall time (MachClock) from request send to parsed answer. DeepSeek: streaming SSE, thinking disabled, TTFT = first content delta, timeToAction = first parseable 'C x y'. Holo: ttft/total also reported by the server. One warm-up request per provider is excluded.",
                "DeepSeek coordinate protocol: \(opts.deepseekCoords == "normalized" ? "prompt requests integer 0–1000 normalized C x y; mapped back with round(x/1000·1280), round(y/1000·720). rawX/rawY keep the model's own numbers." : "prompt requests 1280×720 pixel C x y (original protocol).")",
                "Holo modes: holo-single sends mode=single, max_side=\(opts.holoMaxSide); holo-foveated sends mode=foveated, max_side=1280, crop_size=\(opts.holoCropSize) (server: 768 px coarse pass → native crop fine pass). serverMode/coarseMs/fineMs are recorded per trial.",
                "hybrid-local / hybrid-cloud are composed from the per-trial calls above on identical scenes: OCR answers only on an exact label match, otherwise the fallback provider's answer is used; latency = OCR + fallback (sequential).",
                "Holo coordinates: treated as 1280×720 pixels; if both ≤ 1 (or normalized:true) they are scaled from normalized; if image_width/image_height differ they are rescaled.",
                "OCR baseline: Vision .fast, matches the target's text label (exact > substring) and clicks its centre; icons have no label and count as misses; slider prompts resolve to the label, not the slider.",
            ],
            providers: summaries, trials: trials)
        let path = writeBenchJSON(report, outPath: opts.outPath, prefix: "benchC")
        printTable(report, path: path)
        if opts.pushDashboard { push(report) }
        return summaries.contains { $0.status == "error" } ? 1 : 0
    }

    private func summarize(_ name: String, status: String, note: String, trials: [GroundingTrial], warmupMs: Double?) -> GroundingProviderSummary {
        let preds = trials.compactMap { t in t.predictions.first { $0.provider == name }.map { (t, $0) } }
        let made = preds.filter { $0.1.x != nil }
        let hits = preds.filter { $0.1.hit }.count
        func acc(_ subset: [(GroundingTrial, GroundingPrediction)]) -> Double {
            subset.isEmpty ? 0 : round3(Double(subset.filter { $0.1.hit }.count) / Double(subset.count) * 100)
        }
        var byKind: [String: Double] = [:], byTheme: [String: Double] = [:]
        for k in Set(preds.map { $0.0.target.kind }) { byKind[k] = acc(preds.filter { $0.0.target.kind == k }) }
        for th in Set(preds.map { $0.0.theme }) { byTheme[th] = acc(preds.filter { $0.0.theme == th }) }
        let lat = preds.compactMap { $0.1.error == nil || $0.1.x != nil ? $0.1.latencyMs : nil }
        let ttft = preds.compactMap { $0.1.ttftMs }
        let tta = preds.compactMap { $0.1.timeToActionMs }
        let srv = preds.compactMap { $0.1.serverTotalMs }
        let errs = made.compactMap { $0.1.centerErrorPx }
        return GroundingProviderSummary(
            provider: name, status: status, note: note, trials: trials.count, predictions: made.count, hits: hits,
            accuracyPct: preds.isEmpty || status == "skipped" ? 0 : round3(Double(hits) / Double(trials.count) * 100),
            meanCenterErrorPx: errs.isEmpty ? nil : round3(errs.reduce(0, +) / Double(errs.count)),
            latency: LatencyStats.compute(from: lat),
            ttft: ttft.isEmpty ? nil : LatencyStats.compute(from: ttft),
            timeToAction: tta.isEmpty ? nil : LatencyStats.compute(from: tta),
            serverTotal: srv.isEmpty ? nil : LatencyStats.compute(from: srv),
            accuracyByKind: byKind, accuracyByTheme: byTheme, warmupMs: warmupMs.map(round3))
    }

    private func printTable(_ r: GroundingReport, path: String?) {
        var out = "\n Project Mach — Benchmark C (held-out semantic grounding)   seed \(r.seed) · \(r.trials.count) trials · 1280×720\n"
        let line = " " + String(repeating: "─", count: 112) + "\n"
        out += line
        out += " \(padCol("provider", 14)) \(padCol("status", 8)) hits/n    acc%   err px │ latency  mean      p50      p95 │ ttft p50  action p50\n"
        out += line
        for p in r.providers {
            out += " \(padCol(p.provider, 14)) \(padCol(p.status, 8)) \(padCol("\(p.hits)/\(p.trials)", 8)) \(String(format: "%6.1f", p.accuracyPct)) \(fmtMs(p.meanCenterErrorPx)) │       \(fmtMs(p.latency.count > 0 ? p.latency.meanMs : nil)) \(fmtMs(p.latency.count > 0 ? p.latency.medianMs : nil)) \(fmtMs(p.latency.count > 0 ? p.latency.p95Ms : nil)) │ \(fmtMs(p.ttft?.medianMs))   \(fmtMs(p.timeToAction?.medianMs))\n"
            if p.status == "ok" {
                if p.provider.hasPrefix("hybrid") { out += "     \(p.note)\n" }
                let kinds = p.accuracyByKind.keys.sorted().map { "\($0) \(Int(p.accuracyByKind[$0]!.rounded()))%" }.joined(separator: " · ")
                let themes = p.accuracyByTheme.keys.sorted().map { "\($0) \(Int(p.accuracyByTheme[$0]!.rounded()))%" }.joined(separator: " · ")
                out += "     by kind: \(kinds)   |   by theme: \(themes)\n"
            } else if !p.note.isEmpty {
                out += "     \(p.note)\n"
            }
        }
        out += line + " results → \(path ?? "(write failed)")\n"
        print(out)
    }

    /// local-ai gets the Holo mode with the higher accuracy (ties → lower median latency).
    private func preferredHolo(_ r: GroundingReport) -> String? {
        r.providers.filter { $0.provider.hasPrefix("holo-") && $0.status == "ok" && $0.latency.count > 0 }
            .max { a, b in a.accuracyPct != b.accuracyPct ? a.accuracyPct < b.accuracyPct : a.latency.medianMs > b.latency.medianMs }?.provider
    }

    private func push(_ r: GroundingReport) {
        for p in r.providers where p.status == "ok" {
            DashboardClient.shared.recordBenchmark(
                suite: "C", name: "C-\(p.provider)", tag: r.runTag, agent: p.provider, stats: p.latency,
                accuracyPct: p.accuracyPct,
                config: "trials=\(p.trials) seed=\(r.seed) 1280x720 light+dark\(p.provider == "deepseek" ? " coords=\(opts.deepseekCoords)" : "")",
                notes: "strict-hit \(p.hits)/\(p.trials); mean centre err \(p.meanCenterErrorPx.map { String(format: "%.1f", $0) } ?? "-") px; by kind \(p.accuracyByKind.map { "\($0.key)=\(Int($0.value))%" }.sorted().joined(separator: ","))")
            if p.provider.hasPrefix("holo-"), p.latency.count > 0, p.provider == preferredHolo(r) {
                let other = r.providers.first { $0.provider.hasPrefix("holo-") && $0.provider != p.provider && $0.status == "ok" }
                DashboardClient.shared.recordPipelineStage(id: "local-ai", measuredMs: p.latency.medianMs,
                    note: "Benchmark C \(p.provider) p50 client round-trip, acc \(p.accuracyPct)% (n=\(p.trials))" +
                          (other.map { "; \($0.provider) \($0.accuracyPct)% @ \($0.latency.medianMs) ms" } ?? ""))
            }
            if p.provider == "deepseek" {
                let s = p.timeToAction ?? p.latency
                if s.count > 0 {
                    DashboardClient.shared.recordPipelineStage(id: "cloud-simple", measuredMs: s.medianMs,
                        note: "Benchmark C DeepSeek p50 request→first parseable action (TTFT p50 \(p.ttft?.medianMs ?? 0) ms), acc \(p.accuracyPct)%")
                }
            }
        }
        benchLog("semantic-c", "pushed results to dashboard")
    }
}
