// RealAppsBench.swift — `mach-bench real-apps`: end-to-end tasks in real macOS applications.
//
// Five multi-step tasks in Safari, Finder, TextEdit, Preview and Calculator. Every outcome is
// verified from ground truth the driver cannot fake: the HTTP POST received by a local server, the
// entries of a real .zip, the text of a real PDF (PDFKit), and files on disk.
//
// Fixtures live in /tmp/slipstream-real-bench (wiped before and after unless --keep-fixtures).
// The user's clipboard is snapshotted and restored. Apps that were not running are quit afterwards;
// apps that were running only lose the windows/tabs this benchmark opened.
//
// Drivers:
//   reference — scripted driver using live Accessibility lookups and real CGEvent input, gated so
//               input only lands in the expected app/window. Measures the primitives, not a planner.
//   external  — fixtures + instructions only; an external agent performs each task; mach-bench
//               verifies the outcome. Only external runs are agent scores.

import Foundation
import AppKit
import ApplicationServices
import PDFKit
import MachShared

let realBenchRoot = URL(fileURLWithPath: "/tmp/slipstream-real-bench", isDirectory: true)

struct RealAppsOptions {
    var tasks: Set<Int> = [1, 2, 3, 4, 5]
    var driver = "reference"
    var taskTimeout: Double? = nil
    var keepFixtures = false
    var runTag = "measured"
    var pushDashboard = false
    var outPath: String? = nil
}

struct RealTaskResult: Codable {
    let id: Int
    let name: String
    let apps: [String]
    var status = "fail"                 // pass | fail | skipped
    var durationSec: Double = 0
    var steps: [StepTiming] = []
    var verification = ""
    var checks: [String: Bool] = [:]    // each verified outcome
    var details: [String: String] = [:]
    var clicks = 0
    var keystrokes = 0
    var misclicks = 0
    var error: String? = nil
}

struct RealAppsReport: Codable {
    let suite: String
    let benchmark: String
    let timestamp: String
    let driver: String
    let runTag: String
    let environment: [String: String]
    let tasks: [RealTaskResult]
    let completionPct: Double
    let avgDurationSec: Double
    let totalClicks: Int
    let totalKeystrokes: Int
    let totalMisclicks: Int
    let methodology: [String]
}

// MARK: - Local web application (Task 1)

struct InventoryItem {
    let sku: String, name: String, category: String, warehouse: String, stock: Int, unitPrice: Double
}

final class FixtureWebServer: @unchecked Sendable {
    private var fd: Int32 = -1
    private(set) var port: UInt16 = 0
    private let lock = NSLock()
    private var running = false
    private var _requests: [String] = []
    private var _orders: [[String: Any]] = []
    let items: [InventoryItem]

    var requests: [String] { lock.withLock { _requests } }
    var orders: [[String: Any]] { lock.withLock { _orders } }

    init(items: [InventoryItem]) { self.items = items }

    func start() throws {
        signal(SIGPIPE, SIG_IGN)
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw RealAppsRunner.TaskError("socket() failed") }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0 // ephemeral
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(fd, 32) == 0 else { throw RealAppsRunner.TaskError("bind/listen failed") }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        port = UInt16(bigEndian: addr.sin_port)
        running = true
        let t = Thread { [weak self] in self?.acceptLoop() }
        t.name = "mach-bench.fixture-http"
        t.start()
    }

    func stop() {
        lock.withLock { running = false }
        if fd >= 0 { shutdown(fd, SHUT_RDWR); close(fd); fd = -1 }
    }

    private func acceptLoop() {
        while lock.withLock({ running }) {
            let c = accept(fd, nil, nil)
            if c < 0 { if lock.withLock({ running }) { continue } else { break } }
            var one: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.handle(c) }
        }
    }

    private func handle(_ c: Int32) {
        defer { close(c) }
        var buf = [UInt8](repeating: 0, count: 65536)
        var data = Data()
        var headerEnd: Range<Data.Index>?
        while headerEnd == nil {
            let n = recv(c, &buf, buf.count, 0)
            if n <= 0 { return }
            data.append(contentsOf: buf[0..<n])
            headerEnd = data.range(of: Data("\r\n\r\n".utf8))
            if data.count > 1_000_000 { return }
        }
        let head = String(decoding: data[..<headerEnd!.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return }
        let method = String(requestLine[0]), target = String(requestLine[1])
        let length = lines.compactMap { l -> Int? in
            let p = l.split(separator: ":", maxSplits: 1)
            return p.count == 2 && p[0].lowercased() == "content-length" ? Int(p[1].trimmingCharacters(in: .whitespaces)) : nil
        }.first ?? 0
        var body = data[headerEnd!.upperBound...]
        while body.count < length {
            let n = recv(c, &buf, buf.count, 0)
            if n <= 0 { break }
            body.append(contentsOf: buf[0..<n])
        }
        lock.withLock { _requests.append("\(method) \(target)") }
        let (status, type, payload) = route(method: method, target: target, body: Data(body))
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(payload.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        var out = Data(header.utf8); out.append(payload)
        out.withUnsafeBytes { p in var off = 0; while off < p.count { let n = send(c, p.baseAddress! + off, p.count - off, 0); if n <= 0 { break }; off += n } }
    }

    private static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    private func page(_ title: String, _ body: String) -> Data {
        Data("""
        <!doctype html><html lang="en"><head><meta charset="utf-8"><title>\(Self.esc(title))</title>
        <style>body{font:15px -apple-system,sans-serif;margin:32px;color:#111}table{border-collapse:collapse;width:100%}
        th,td{border-bottom:1px solid #ddd;padding:8px 10px;text-align:left}th{background:#f4f4f5}
        input,textarea{font:15px -apple-system;padding:6px;margin:4px 0 12px;width:320px}button{font:15px -apple-system;padding:8px 16px}
        nav{margin-bottom:20px;color:#555}.kpi{display:inline-block;margin-right:28px}</style></head>
        <body><nav>Mach Inventory · Operations Console</nav>\(body)</body></html>
        """.utf8)
    }

    private func route(method: String, target: String, body: Data) -> (String, String, Data) {
        let comps = URLComponents(string: target)
        let path = comps?.path ?? target
        if method == "POST", path == "/api/orders" {
            guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
                return ("400 Bad Request", "application/json", Data(#"{"ok":false}"#.utf8))
            }
            let id = lock.withLock { () -> Int in _orders.append(obj); return 1000 + _orders.count }
            return ("201 Created", "application/json", Data(#"{"ok":true,"id":"ORD-\#(id)"}"#.utf8))
        }
        guard method == "GET" else { return ("405 Method Not Allowed", "text/plain", Data()) }
        if path == "/" {
            let q = (comps?.queryItems?.first { $0.name == "q" }?.value ?? "").trimmingCharacters(in: .whitespaces)
            let shown = q.isEmpty ? items : items.filter { "\($0.sku) \($0.name) \($0.category)".localizedCaseInsensitiveContains(q) }
            let rows = shown.map { i in
                "<tr><td>\(i.sku)</td><td><a href=\"/item/\(i.sku)\">\(Self.esc(i.name))</a></td><td>\(i.category)</td><td>\(i.warehouse)</td><td>\(i.stock)</td><td>$\(String(format: "%.2f", i.unitPrice))</td></tr>"
            }.joined()
            let title = q.isEmpty ? "Mach Inventory — All items" : "Mach Inventory — Results for \(q)"
            return ("200 OK", "text/html; charset=utf-8", page(title, """
            <h1>Inventory</h1>
            <form method="get" action="/"><input name="q" value="\(Self.esc(q))" placeholder="Search inventory" aria-label="Search inventory"> <button type="submit">Search</button></form>
            <p>\(shown.count) of \(items.count) items</p>
            <table><thead><tr><th>SKU</th><th>Item</th><th>Category</th><th>Warehouse</th><th>Stock</th><th>Unit price</th></tr></thead><tbody>\(rows)</tbody></table>
            """))
        }
        if path.hasPrefix("/item/"), let item = items.first(where: { $0.sku == String(path.dropFirst(6)) }) {
            return ("200 OK", "text/html; charset=utf-8", page("Mach Inventory — \(item.name)", """
            <h1>\(Self.esc(item.name))</h1>
            <div class="kpi">SKU <b>\(item.sku)</b></div><div class="kpi">Warehouse <b>\(item.warehouse)</b></div>
            <div class="kpi">On hand <b>\(item.stock)</b></div><div class="kpi">Unit price <b>$\(String(format: "%.2f", item.unitPrice))</b></div>
            <p>Reorder point 30 units · Lead time 12 days · Supplier SV-\(item.sku.suffix(3))</p>
            <p><a href="/order/\(item.sku)">Create order</a> · <a href="/">Back to inventory</a></p>
            """))
        }
        if path.hasPrefix("/order/"), let item = items.first(where: { $0.sku == String(path.dropFirst(7)) }) {
            return ("200 OK", "text/html; charset=utf-8", page("Mach Inventory — Order \(item.sku)", """
            <h1>Create order — \(Self.esc(item.name))</h1>
            <form id="order">
              <label for="qty">Quantity</label><br><input id="qty" aria-label="Quantity" inputmode="numeric" autocomplete="off"><br>
              <label for="req">Requester email</label><br><input id="req" aria-label="Requester email" autocomplete="off"><br>
              <fieldset><legend>Priority</legend>
                <label><input type="radio" name="priority" value="Low"> Low</label>
                <label><input type="radio" name="priority" value="Normal" checked> Normal</label>
                <label><input type="radio" name="priority" value="High"> High</label></fieldset>
              <label for="notes">Notes</label><br><textarea id="notes" aria-label="Notes" rows="3" autocomplete="off"></textarea><br>
              <button type="submit">Submit order</button>
            </form>
            <p id="result"></p>
            <script>
            document.getElementById('order').addEventListener('submit', async (e) => {
              e.preventDefault();
              const body = { sku: '\(item.sku)', quantity: Number(document.getElementById('qty').value),
                requester: document.getElementById('req').value,
                priority: (document.querySelector('input[name=priority]:checked') || {}).value,
                notes: document.getElementById('notes').value };
              const r = await fetch('/api/orders', { method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify(body) });
              const j = await r.json();
              document.title = 'Mach Inventory — Order confirmed';
              document.getElementById('result').textContent = 'Order confirmed ' + j.id;
            });
            </script>
            """))
        }
        return ("404 Not Found", "text/plain", Data("not found".utf8))
    }

    static func catalogue() -> [InventoryItem] {
        let thermal: [InventoryItem] = [
            .init(sku: "TC-540", name: "Thermal Camera TC-540", category: "Imaging", warehouse: "Sydney", stock: 42, unitPrice: 1890),
            .init(sku: "TC-320", name: "Thermal Camera TC-320", category: "Imaging", warehouse: "Sydney", stock: 17, unitPrice: 1240),
            .init(sku: "TC-610", name: "Thermal Camera Pro TC-610", category: "Imaging", warehouse: "Sydney", stock: 23, unitPrice: 2650),
            .init(sku: "TC-880", name: "Thermal Imaging Kit TC-880", category: "Imaging", warehouse: "Bangkok", stock: 9, unitPrice: 3120),
            .init(sku: "TC-120", name: "Thermal Camera Lite TC-120", category: "Imaging", warehouse: "Singapore", stock: 5, unitPrice: 690),
            .init(sku: "TS-900", name: "Thermal Sensor Array TS-900", category: "Sensors", warehouse: "Sydney", stock: 11, unitPrice: 410),
            .init(sku: "TH-210", name: "Thermal Label Printer TH-210", category: "Printing", warehouse: "Sydney", stock: 3, unitPrice: 299),
        ]
        let names = ["Rack Server R760", "Switch 48-Port SW-48", "Fiber Patch Kit FP-12", "UPS 3kVA U-3000", "Laptop Dock D-220",
                     "Barcode Scanner BS-40", "Label Roll LR-100", "Router Edge RE-5", "NAS 8-Bay N-8", "SSD 4TB S-4000",
                     "Monitor 27in M-27", "Webcam 4K W-4K", "Headset Pro H-90", "Keyboard K-12", "Docking Cable DC-2",
                     "Access Point AP-7", "PoE Injector PI-1", "Smart PDU PD-24", "Rack Shelf RS-1", "KVM Switch KV-8",
                     "Tablet Kiosk TK-10", "Receipt Printer RP-80", "Camera Mount CM-3", "Power Strip PS-12", "Cable Tester CT-5",
                     "Fan Module FM-2", "Battery Pack BP-6", "Spare PSU SP-750"]
        let whs = ["Sydney", "Bangkok", "Singapore", "Auckland", "Melbourne"]
        var rng = SplitMix64(seed: 0x51_4E_56)
        let rest = names.enumerated().map { i, n in
            InventoryItem(sku: "GN-\(100 + i * 7)", name: n, category: ["Compute", "Network", "Peripherals", "Power"][i % 4],
                          warehouse: whs[rng.nextInt(whs.count)], stock: 4 + rng.nextInt(120), unitPrice: Double(40 + rng.nextInt(2400)))
        }
        var all = thermal + rest
        for i in stride(from: all.count - 1, to: 0, by: -1) { all.swapAt(i, rng.nextInt(i + 1)) }
        return all
    }
}

// MARK: - App helpers

struct AppHandle {
    let app: NSRunningApplication
    let ax: AXUIElement
    let wasRunning: Bool
    var pid: pid_t { app.processIdentifier }
}

enum RealAX {
    static func windows(_ h: AppHandle) -> [AXUIElement] {
        (AX.attr(h.ax, kAXWindowsAttribute) as? [AnyObject] ?? []).compactMap {
            CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil
        }
    }
    static func title(_ w: AXUIElement) -> String { AX.string(w, kAXTitleAttribute) ?? "" }
    /// Some apps (Safari) intermittently report no AXFocusedWindow; fall back to AXMainWindow.
    static func focusedWindowTitle(_ h: AppHandle) -> String {
        (AX.element(h.ax, kAXFocusedWindowAttribute) ?? AX.element(h.ax, kAXMainWindowAttribute)).map(title) ?? ""
    }

    static func setPosition(_ w: AXUIElement, _ p: CGPoint) {
        var pt = p
        if let v = AXValueCreate(.cgPoint, &pt) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v) }
    }
    static func setSize(_ w: AXUIElement, _ s: CGSize) {
        var sz = s
        if let v = AXValueCreate(.cgSize, &sz) { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, v) }
    }

    /// Press File ▸ <item…> through the AX menu bar (no synthetic mouse travel into the menu bar).
    static func pressMenu(_ h: AppHandle, menu: String, itemPrefix: String) -> Bool {
        guard let bar = AX.element(h.ax, kAXMenuBarAttribute),
              let top = AX.children(bar).first(where: { AX.string($0, kAXTitleAttribute) == menu }),
              let list = AX.children(top).first else { return false }
        guard let item = AX.children(list).first(where: {
            (AX.string($0, kAXTitleAttribute) ?? "").hasPrefix(itemPrefix) && (AX.attr($0, kAXEnabledAttribute) as? Bool ?? false)
        }) else { return false }   // disabled items are reported as unavailable, never pressed blind
        return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
    }

    static func text(of el: AXUIElement) -> String {
        [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute].compactMap { AX.string(el, $0) }.joined(separator: " ")
    }

    /// PID of the AX element under a screen point (hit test used to count misclicks).
    static func pidAt(_ p: CGPoint) -> pid_t? {
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &el) == .success, let el else { return nil }
        var pid: pid_t = 0
        return AXUIElementGetPid(el, &pid) == .success ? pid : nil
    }
}

// MARK: - Runner

final class RealAppsRunner: @unchecked Sendable {
    struct TaskError: Error, CustomStringConvertible { let description: String; init(_ s: String) { description = s } }

    let opts: RealAppsOptions
    private let hid = HIDDriver()
    private var timeout: Double { opts.taskTimeout ?? (opts.driver == "external" ? 300 : 90) }
    private var current = RealTaskResult(id: 0, name: "", apps: [])
    private var extraPointerActions = 0   // modifier-clicks and drags (not counted by HIDDriver.click)

    init(options: RealAppsOptions) { opts = options }

    // MARK: Entry

    func run() async -> Int32 {
        let trusted = AXIsProcessTrusted(), canPost = CGPreflightPostEventAccess()
        if opts.driver == "reference" && !(trusted && canPost) {
            print("real-apps --driver reference needs Accessibility and post-event access for the host process.")
            return 3
        }
        let clipboard = onMain { PasteboardSnapshot.capture() }
        defer { onMain { clipboard.restore() } }
        closeStaleFixtureWindows()
        prepareRoot()

        let specs: [(Int, String, [String])] = [
            (1, "Safari web app: search → detail → order form POST", ["Safari"]),
            (2, "Finder: organise 12 files into folders + Compress to deliverable.zip", ["Finder"]),
            (3, "TextEdit multi-section report → Export as PDF → open in Preview", ["TextEdit", "Preview"]),
            (4, "Calculator 18450 × 0.175 + 4290 → clipboard → TextEdit summary", ["Calculator", "TextEdit"]),
            (5, "Cross-app context switching with window relocation", ["Finder", "TextEdit", "Calculator"]),
        ]
        var results: [RealTaskResult] = []
        for (id, name, apps) in specs where opts.tasks.contains(id) {
            current = RealTaskResult(id: id, name: name, apps: apps)
            benchLog("real-apps", "task \(id): \(name) [\(opts.driver)]")
            let c0 = hid.clicks, k0 = hid.keystrokes, e0 = extraPointerActions
            let t0 = MachClock.nowNanos()
            do {
                switch id {
                case 1: try await task1Safari()
                case 2: try await task2Finder()
                case 3: try await task3PDF()
                case 4: try await task4Calculator()
                default: try await task5CrossApp()
                }
            } catch {
                if current.status != "skipped" { current.status = "fail" }
                current.error = "\(error)"
            }
            current.durationSec = round3(MachClock.elapsedMs(since: t0) / 1000)
            current.clicks = hid.clicks - c0 + (extraPointerActions - e0)
            current.keystrokes = hid.keystrokes - k0
            benchLog("real-apps", "task \(id): \(current.status.uppercased()) in \(String(format: "%.1f", current.durationSec)) s \(current.error.map { "— \($0)" } ?? "")")
            results.append(current)
            try? await Task.sleep(nanoseconds: 600_000_000)
        }
        if !opts.keepFixtures { try? FileManager.default.removeItem(at: realBenchRoot) }

        let attempted = results.filter { $0.status != "skipped" }
        let passed = attempted.filter { $0.status == "pass" }
        let report = RealAppsReport(
            suite: "D", benchmark: "Project Mach — Real macOS Application Benchmarks (real-apps)",
            timestamp: ISO8601DateFormatter().string(from: Date()), driver: opts.driver, runTag: opts.runTag,
            environment: environment(),
            tasks: results,
            completionPct: attempted.isEmpty ? 0 : round3(Double(passed.count) / Double(attempted.count) * 100),
            avgDurationSec: passed.isEmpty ? 0 : round3(passed.map(\.durationSec).reduce(0, +) / Double(passed.count)),
            totalClicks: results.map(\.clicks).reduce(0, +), totalKeystrokes: results.map(\.keystrokes).reduce(0, +),
            totalMisclicks: results.map(\.misclicks).reduce(0, +),
            methodology: [
                "Real apps only: Safari, Finder, TextEdit, Preview, Calculator. Fixtures under /tmp/slipstream-real-bench; clipboard snapshotted and restored; apps not running beforehand are quit afterwards.",
                "Outcomes are verified from ground truth: the JSON body received by the local HTTP server (task 1), entries listed by /usr/bin/zipinfo (task 2), PDFKit text and page count (task 3), file contents on disk (tasks 4–5), plus AX state of the apps.",
                opts.driver == "reference"
                    ? "Driver = reference: scripted live-AX lookups + CGEvent clicks, drags and keystrokes; menu items via AXPress. Every click requires the topmost window under the point to belong to the target app; every keystroke requires that app frontmost with the expected window focused, and no foreign modal window on screen. Typed fields are read back via AX. This measures the primitives, not a planner, and is not an agent score."
                    : "Driver = external: mach-bench prepared fixtures, opened the starting app, printed the instruction and polled the verifier; an external agent performed the task.",
                "Misclicks (task 5) = clicks whose AX hit-test at the click point resolved to a different process than intended.",
                "durationSec = wall time for the whole task including app launch, verification and cleanup.",
            ])
        let path = writeBenchJSON(report, outPath: opts.outPath, prefix: "realapps")
        printTable(report, path: path)
        if opts.pushDashboard { push(report) }
        return passed.count == attempted.count ? 0 : 1
    }

    private func environment() -> [String: String] {
        var env = ["macOS": ProcessInfo.processInfo.operatingSystemVersionString, "model": sysctlModel()]
        for (name, id) in [("Safari", "com.apple.Safari"), ("Finder", "com.apple.finder"), ("TextEdit", "com.apple.TextEdit"),
                           ("Preview", "com.apple.Preview"), ("Calculator", "com.apple.calculator")] {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id),
               let v = Bundle(url: url)?.infoDictionary?["CFBundleShortVersionString"] as? String { env[name] = v }
        }
        return env
    }

    private func sysctlModel() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(1, size))
        sysctlbyname("hw.model", &buf, &size, nil, 0)
        return String(cString: buf)
    }

    private func prepareRoot() {
        try? FileManager.default.removeItem(at: realBenchRoot)
        try? FileManager.default.createDirectory(at: realBenchRoot, withIntermediateDirectories: true)
    }

    // MARK: Shared mechanics

    private func step(_ name: String, _ body: () throws -> Void) rethrows {
        let t0 = MachClock.nowNanos()
        try body()
        current.steps.append(StepTiming(step: name, ms: round3(MachClock.elapsedMs(since: t0))))
    }

    private func stepAsync(_ name: String, _ body: () async throws -> Void) async rethrows {
        let t0 = MachClock.nowNanos()
        try await body()
        current.steps.append(StepTiming(step: name, ms: round3(MachClock.elapsedMs(since: t0))))
    }

    private func check(_ name: String, _ ok: Bool) { current.checks[name] = ok }

    private func launch(_ bundleID: String, open urls: [URL] = []) async throws -> AppHandle {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            current.status = "skipped"; throw TaskError("\(bundleID) not installed")
        }
        let wasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        let app: NSRunningApplication
        if urls.isEmpty {
            app = try await NSWorkspace.shared.openApplication(at: appURL, configuration: cfg)
        } else {
            app = try await NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: cfg)
        }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 3.0)
        return AppHandle(app: app, ax: ax, wasRunning: wasRunning)
    }

    private func waitWindow(_ h: AppHandle, timeout: Double = 12, _ match: @escaping (String) -> Bool) throws -> AXUIElement {
        var found: AXUIElement?
        _ = waitFor(timeout: timeout, interval: 50_000) {
            found = RealAX.windows(h).first { match(RealAX.title($0)) }
            return found != nil
        }
        guard let w = found else { throw TaskError("window not found in \(h.app.localizedName ?? "app") (have: \(RealAX.windows(h).map(RealAX.title)))") }
        return w
    }

    /// Bring a specific window of an app to the front and arm the input guards for it.
    private func focus(_ h: AppHandle, _ window: AXUIElement, title match: @escaping (String) -> Bool) throws {
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        h.app.activate()
        armGuards(h, title: match)
        if waitFor(timeout: 3, interval: 30_000, hid.keyGuard) == nil {
            // Cooperative activation can be refused; a guarded click on the window's own title bar activates it.
            if let f = AX.frame(window) { try hid.click(CGPoint(x: f.midX, y: f.minY + 12)) }
            guard waitFor(timeout: 2, interval: 30_000, hid.keyGuard) != nil else {
                throw TaskError("could not focus \(h.app.localizedName ?? "app") window '\(RealAX.title(window))'")
            }
        }
    }

    private func armGuards(_ h: AppHandle, title match: @escaping (String) -> Bool) {
        let pid = h.pid
        hid.allowedModalPIDs = [getpid(), pid]
        hid.clickGuard = { windowOwnerPID(at: $0) == pid }
        hid.keyGuard = {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
            if match(RealAX.focusedWindowTitle(h)) { return true }
            // A sheet/panel belonging to the same app (e.g. the Export as PDF save sheet) is acceptable.
            guard let fw = AX.element(h.ax, kAXFocusedWindowAttribute) else { return false }
            let role = AX.string(fw, kAXRoleAttribute), sub = AX.string(fw, kAXSubroleAttribute)
            return role == "AXSheet" || sub == "AXDialog" || (AX.element(fw, kAXParentAttribute).map { match(RealAX.title($0)) } ?? false)
        }
    }

    /// Click with an AX hit test first; a different owning process counts as a misclick and aborts.
    private func verifiedClick(_ p: CGPoint, expect pid: pid_t, flags: CGEventFlags = []) throws {
        if let hit = RealAX.pidAt(p), hit != pid {
            current.misclicks += 1
            throw TaskError("misclick prevented at \(Int(p.x)),\(Int(p.y)): element belongs to pid \(hit), expected \(pid)")
        }
        if flags.isEmpty { try hid.click(p); return }
        guard hid.clickGuard(p) else { throw TaskError("click guard failed at \(Int(p.x)),\(Int(p.y))") }
        extraPointerActions += 1
        for t in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            let e = CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: .left)
            e?.flags = flags
            e?.post(tap: .cghidEventTap)
            usleep(12_000)
        }
    }

    /// Name shown in the Finder list row under a screen point (AX hit test → enclosing AXRow → name field).
    static func finderRowName(at p: CGPoint) -> String? {
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &el) == .success, var cur = el else { return nil }
        for _ in 0..<6 {
            if AX.string(cur, kAXRoleAttribute) == "AXRow" {
                return AX.find(in: cur, maxNodes: 12) { AX.string($0, kAXRoleAttribute) == "AXTextField" }.flatMap { AX.string($0, kAXValueAttribute) }
            }
            guard let parent = AX.element(cur, kAXParentAttribute) else { return nil }
            cur = parent
        }
        return nil
    }

    /// Closed-loop drag: before releasing, confirm via AX that the pointer is over the intended target;
    /// re-aim up to twice with a fresh target point, otherwise cancel with Escape (never drop blind).
    private func drag(from a: CGPoint, to b: CGPoint, expect pid: pid_t,
                      confirm: ((CGPoint) -> Bool)? = nil, reaim: (() -> CGPoint?)? = nil) throws -> Bool {
        guard hid.clickGuard(a), hid.clickGuard(b) else { throw TaskError("drag guard failed (\(Int(a.x)),\(Int(a.y)) → \(Int(b.x)),\(Int(b.y)))") }
        if let m = foreignModalWindow(allowedPIDs: hid.allowedModalPIDs) { throw TaskError("foreign modal window \(m) — drag aborted") }
        func post(_ t: CGEventType, _ p: CGPoint) {
            CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
        }
        extraPointerActions += 1
        post(.mouseMoved, a); usleep(40_000)
        post(.leftMouseDown, a); usleep(180_000)
        let n = 14
        for i in 1...n {
            let t = CGFloat(i) / CGFloat(n)
            post(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
            usleep(18_000)
        }
        usleep(350_000)
        var target = b
        if let confirm {
            var ok = confirm(target)
            for _ in 0..<2 where !ok {
                guard let fresh = reaim?() else { break }
                post(.leftMouseDragged, fresh); usleep(300_000)
                target = fresh
                ok = confirm(target)
            }
            if !ok {
                // Cancel the drag: Escape while dragging, then release.
                for down in [true, false] { CGEvent(keyboardEventSource: nil, virtualKey: KeyCode.escape, keyDown: down)?.post(tap: .cghidEventTap) }
                usleep(150_000)
                post(.leftMouseUp, target)
                usleep(200_000)
                return false
            }
        }
        post(.leftMouseUp, target)
        usleep(120_000)
        return true
    }

    private func typeChecked(_ text: String, into el: AXUIElement, label: String) throws {
        if let f = AX.frame(el) { try hid.click(CGPoint(x: f.midX, y: f.midY)) }
        try hid.key(0, flags: .maskCommand) // select any existing text
        try hid.type(text)
        if waitFor(timeout: 0.8, interval: 30_000, { AX.string(el, kAXValueAttribute) == text }) != nil { return }
        current.details["retype.\(label)"] = "true"
        if let f = AX.frame(el) { try hid.click(CGPoint(x: f.midX, y: f.midY)) }
        try hid.key(0, flags: .maskCommand)
        try hid.type(text)
        guard waitFor(timeout: 0.8, interval: 30_000, { AX.string(el, kAXValueAttribute) == text }) != nil else {
            throw TaskError("field '\(label)' reads '\(AX.string(el, kAXValueAttribute) ?? "")' after retype")
        }
    }

    /// TextEdit accepts keystrokes only once its text view is first responder; wait for that via AX.
    private func waitTextAreaReady(_ h: AppHandle, _ window: AXUIElement) throws -> AXUIElement {
        var area: AXUIElement?
        let ok = waitFor(timeout: 4, interval: 40_000) {
            area = AX.find(in: window, maxNodes: 200) { AX.string($0, kAXRoleAttribute) == "AXTextArea" }
            guard let a = area, let focused = AX.element(h.ax, kAXFocusedUIElementAttribute) else { return false }
            return CFEqual(a, focused)
        }
        guard ok != nil, let area else { throw TaskError("text area of '\(RealAX.title(window))' never became first responder") }
        usleep(150_000)
        return area
    }

    /// Run an entry sequence into a text area, read the result back via AX and redo the whole
    /// sequence once (CMD+A first) if it differs. Each redo is recorded in the task details.
    private func enterVerified(_ area: AXUIElement, label: String, reference: String? = nil,
                               expect: @escaping (String) -> Bool, _ sequence: () throws -> Void) throws {
        func value() -> String { AX.string(area, kAXValueAttribute) ?? "" }
        func mismatch(_ got: String) -> String {
            guard let ref = reference else { return String(got.prefix(80)) }
            let g = Array(got), r = Array(ref)
            var i = 0
            while i < min(g.count, r.count), g[i] == r[i] { i += 1 }
            let lo = max(0, i - 15)
            return "first difference at char \(i)/\(r.count): expected …\(String(r[lo..<min(r.count, i + 15)]))… got …\(String(g[lo..<min(g.count, i + 15)]))… (len \(g.count))"
        }
        try sequence()
        if waitFor(timeout: 4, interval: 50_000, { expect(value()) }) != nil { return }
        current.details["redo.\(label)"] = mismatch(value())
        try hid.key(0, flags: .maskCommand)
        usleep(150_000)
        try sequence()
        guard waitFor(timeout: 4, interval: 50_000, { expect(value()) }) != nil else {
            throw TaskError("\(label): text still differs after one redo — \(mismatch(value()))")
        }
    }

    /// Safety net: if a save panel defaulted to a user folder, remove ONLY a report.pdf created during
    /// this run whose PDF text contains this benchmark's marker, and record that it happened.
    private func removeStrayExports(since start: Date, marker: String) {
        // Only TextEdit's own iCloud container (the observed default of its save panel). Documents/Desktop/
        // Downloads are deliberately NOT probed: reading them triggers macOS privacy prompts.
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [home.appendingPathComponent("Library/Mobile Documents/com~apple~TextEdit/Documents/report.pdf")]
        for url in candidates {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let created = attrs[.creationDate] as? Date, created >= start.addingTimeInterval(-2),
                  let text = PDFDocument(url: url)?.string, text.contains(marker) else { continue }
            try? FileManager.default.removeItem(at: url)
            current.details["removedStrayExport"] = url.path
            check("exportLandedInFixtureFolder", false)
        }
    }

    private func quitIfLaunched(_ h: AppHandle) {
        if !h.wasRunning { h.app.terminate() }
    }

    /// Close a document window we opened (CMD+W only while that exact window is focused). If a save or
    /// conflict sheet appears for the fixture document, discard via AX ("Don't Save"/"Delete"/"Revert").
    private func closeWindow(_ h: AppHandle, title match: @escaping (String) -> Bool) {
        armGuards(h, title: match)
        if !hid.keyGuard(), let w = RealAX.windows(h).first(where: { match(RealAX.title($0)) }) {
            try? focus(h, w, title: match) // raise + activate, guarded title-bar click if activation is refused
        }
        if hid.keyGuard() { try? hid.key(13, flags: .maskCommand) }
        if waitFor(timeout: 2, interval: 50_000, { !RealAX.windows(h).contains { match(RealAX.title($0)) } }) != nil { return }
        for w in RealAX.windows(h) where match(RealAX.title(w)) && Self.isFixtureDocument(w) {
            Self.dismissSheet(w)
            if let b = AX.element(w, kAXCloseButtonAttribute) { AXUIElementPerformAction(b, kAXPressAction as CFString) }
            usleep(300_000)
            Self.dismissSheet(w)
        }
    }

    static func isFixtureDocument(_ w: AXUIElement) -> Bool {
        let doc = AX.string(w, kAXDocumentAttribute) ?? ""
        return doc.contains("/tmp/slipstream-real-bench") || doc.contains("/private/tmp/slipstream-real-bench")
    }

    /// Discard-type buttons only — never "Save", which could write elsewhere.
    static func dismissSheet(_ w: AXUIElement) {
        guard let sheet = AX.children(w).first(where: { AX.string($0, kAXRoleAttribute) == "AXSheet" }) else { return }
        for title in ["Don\u{2019}t Save", "Don't Save", "Delete", "Revert", "Cancel"] {
            if let b = AX.find(in: sheet, maxNodes: 200, { AX.string($0, kAXRoleAttribute) == "AXButton" && AX.string($0, kAXTitleAttribute) == title }) {
                AXUIElementPerformAction(b, kAXPressAction as CFString)
                return
            }
        }
    }

    /// Close any windows left over from a previous run whose document lives in the fixture folder,
    /// BEFORE fixtures are recreated (recreating files under an open document causes autosave conflicts).
    private func closeStaleFixtureWindows() {
        for id in ["com.apple.TextEdit", "com.apple.Preview"] {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: id) {
                let ax = AXUIElementCreateApplication(app.processIdentifier)
                let h = AppHandle(app: app, ax: ax, wasRunning: true)
                for w in RealAX.windows(h) where Self.isFixtureDocument(w) {
                    Self.dismissSheet(w)
                    if let b = AX.element(w, kAXCloseButtonAttribute) { AXUIElementPerformAction(b, kAXPressAction as CFString) }
                    usleep(300_000)
                    Self.dismissSheet(w)
                    current.details["closedStaleFixtureWindow"] = RealAX.title(w)
                }
            }
        }
    }

    private func externalWait(_ instruction: String, _ verify: () -> Bool) -> Bool {
        print("\n▶ TASK \(current.id) — \(instruction)\n  (waiting up to \(Int(timeout)) s for the verified outcome)")
        return waitFor(timeout: timeout, interval: 250_000, verify) != nil
    }

    // MARK: Task 1 — Safari

    private func task1Safari() async throws {
        let server = FixtureWebServer(items: FixtureWebServer.catalogue())
        try server.start()
        defer { server.stop() }
        let base = URL(string: "http://127.0.0.1:\(server.port)/")!
        let target = server.items.first { $0.sku == "TC-320" }!
        let expected: (String, Int, String, String, String) = ("TC-320", 25, "ops@mach.dev", "High", "Restock before Q1 audit")
        current.details["url"] = base.absoluteString
        current.details["expectedSKU"] = target.sku

        func posted() -> [String: Any]? { server.orders.last }
        func matches(_ o: [String: Any]) -> Bool {
            (o["sku"] as? String) == expected.0 && (o["quantity"] as? NSNumber)?.intValue == expected.1
                && (o["requester"] as? String) == expected.2 && (o["priority"] as? String) == expected.3
                && (o["notes"] as? String) == expected.4
        }
        // Strict: every submitted order must be the correct one — a wrong order is a real-world error.
        func verify() -> Bool { !server.orders.isEmpty && server.orders.allSatisfy(matches) }

        let safari = try await launch("com.apple.Safari", open: [base])
        defer {
            closeSafariFixtureTabs(safari, server: server)
            quitIfLaunched(safari)
        }
        if opts.driver == "external" {
            let ok = externalWait("In Safari (\(base.absoluteString)): search the inventory for thermal, find the THERMAL CAMERA stocked in SYDNEY with the LOWEST quantity, open it, create an order for 25 units, requester ops@mach.dev, priority High, notes \"Restock before Q1 audit\", and submit.", verify)
            finishTask1(server: server, ok: ok, verify: verify)
            return
        }

        // Wait for THIS run's landing page (exact title) — a stale fixture tab from an earlier run must not match.
        let win = try waitWindow(safari) { $0 == "Mach Inventory — All items" }
        try focus(safari, win) { $0 == "Mach Inventory — All items" }
        armGuards(safari) { $0.hasPrefix("Mach Inventory") }   // follow the page through navigation
        func webArea() -> AXUIElement? {
            guard let w = AX.element(safari.ax, kAXFocusedWindowAttribute) else { return nil }
            return AX.find(in: w, maxNodes: 3000) { AX.string($0, kAXRoleAttribute) == "AXWebArea" }
        }
        func web(_ role: String, _ text: @escaping (String) -> Bool, timeout: Double = 8) throws -> AXUIElement {
            var found: AXUIElement?
            _ = waitFor(timeout: timeout, interval: 60_000) {
                guard let area = webArea() else { return false }
                found = AX.find(in: area, maxNodes: 3000) { el in
                    guard AX.string(el, kAXRoleAttribute) == role else { return false }
                    let label = RealAX.text(of: el) + " " + (AX.string(el, kAXValueAttribute) ?? "")
                    if text(label) { return true }
                    // links/buttons often carry their text in a child static text
                    return AX.children(el).contains { text(AX.string($0, kAXValueAttribute) ?? "") }
                }
                return found != nil
            }
            guard let found else { throw TaskError("web element \(role) not found") }
            return found
        }
        func clickEl(_ el: AXUIElement) throws {
            AXUIElementPerformAction(el, "AXScrollToVisible" as CFString)
            usleep(250_000)
            guard let f = AX.frame(el), let wf = AX.element(safari.ax, kAXFocusedWindowAttribute).flatMap(AX.frame),
                  wf.contains(CGPoint(x: f.midX, y: f.midY)) else {
                throw TaskError("web element not visible inside the Safari window after scrolling")
            }
            try verifiedClick(CGPoint(x: f.midX, y: f.midY), expect: safari.pid)
        }
        func waitTitle(_ prefix: String) throws {
            guard waitFor(timeout: 8, interval: 50_000, { RealAX.focusedWindowTitle(safari).hasPrefix(prefix) }) != nil else {
                throw TaskError("Safari never showed page '\(prefix)…' (title: \(RealAX.focusedWindowTitle(safari)))")
            }
            usleep(200_000)
        }

        try step("search") {
            let field = try web("AXTextField") { $0.contains("Search inventory") }
            try clickEl(field)
            try hid.type("thermal")
            try hid.key(KeyCode.returnKey)
            guard waitFor(timeout: 8, interval: 50_000, { server.requests.contains { $0.hasPrefix("GET /?q=thermal") } }) != nil else { throw TaskError("search request never reached the server") }
            try waitTitle("Mach Inventory — Results for thermal")
        }
        try step("open-item") {
            // The reference driver knows the answer (TC-320); an agent must derive it from the table.
            let link = try web("AXLink") { $0.contains(target.name) && !$0.contains("Pro") && !$0.contains("Lite") }
            try clickEl(link)
            guard waitFor(timeout: 8, interval: 50_000, { server.requests.contains("GET /item/TC-320") }) != nil else { throw TaskError("item page not requested") }
            try waitTitle("Mach Inventory — \(target.name)")
        }
        try step("open-order-form") {
            let link = try web("AXLink") { $0.contains("Create order") }
            try clickEl(link)
            guard waitFor(timeout: 8, interval: 50_000, { server.requests.contains("GET /order/TC-320") }) != nil else { throw TaskError("order page not requested") }
            try waitTitle("Mach Inventory — Order TC-320")
        }
        try step("fill-form") {
            try typeChecked("25", into: try web("AXTextField") { $0.contains("Quantity") }, label: "quantity")
            try typeChecked(expected.2, into: try web("AXTextField") { $0.contains("Requester email") }, label: "requester")
            try clickEl(try web("AXRadioButton") { $0.contains("High") })
            try typeChecked(expected.4, into: try web("AXTextArea") { $0.contains("Notes") }, label: "notes")
        }
        try step("submit") {
            try clickEl(try web("AXButton") { $0.contains("Submit order") })
            _ = waitFor(timeout: 6, interval: 50_000) { posted() != nil }
        }
        finishTask1(server: server, ok: verify(), verify: verify)
    }

    /// Close ONLY the tabs this benchmark opened: CMD+W while our tab is active (guarded), then the
    /// per-tab "close tab" AX action for any remaining unselected fixture tab. Never closes a window.
    private func closeSafariFixtureTabs(_ safari: AppHandle, server: FixtureWebServer) {
        var titles: Set<String> = ["All items", "Order confirmed", "Order TC-320", "Results for thermal"]
        for i in server.items { titles.insert(i.name); titles.insert("Order \(i.sku)") }
        func isFixture(_ t: String) -> Bool { t.hasPrefix("Mach Inventory") || titles.contains(t) }
        closeWindow(safari) { $0.hasPrefix("Mach Inventory") }
        func tabButtons() -> [AXUIElement] {
            RealAX.windows(safari).flatMap { w -> [AXUIElement] in
                var out: [AXUIElement] = []
                _ = AX.find(in: w, maxNodes: 400) { el in
                    if AX.string(el, kAXSubroleAttribute) == "AXTabButton" { out.append(el) }
                    return false
                }
                return out
            }
        }
        for tab in tabButtons() where isFixture(AX.string(tab, kAXTitleAttribute) ?? "") {
            var names: CFArray?
            AXUIElementCopyActionNames(tab, &names)
            if let close = ((names as? [String]) ?? []).first(where: { $0.lowercased().contains("close tab") }) {
                AXUIElementPerformAction(tab, close as CFString)
                usleep(300_000)
            }
        }
        let left = tabButtons().compactMap { AX.string($0, kAXTitleAttribute) }.filter(isFixture)
        if !left.isEmpty { current.details["safariTabsLeftOpen"] = left.joined(separator: ", ") }
    }

    private func finishTask1(server: FixtureWebServer, ok: Bool, verify: () -> Bool) {
        let reqs = server.requests
        check("searched", reqs.contains { $0.contains("q=thermal") || $0.contains("q=Thermal") })
        check("visitedItemTC320", reqs.contains("GET /item/TC-320"))
        check("orderPostedMatches", ok)
        check("noWrongOrdersSubmitted", server.orders.count == server.orders.filter { ($0["sku"] as? String) == "TC-320" && ($0["quantity"] as? NSNumber)?.intValue == 25 }.count)
        current.details["ordersSubmitted"] = "\(server.orders.count)"
        current.details["httpRequests"] = "\(reqs.count)"
        if let o = server.orders.last, let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) {
            current.details["postedJSON"] = String(decoding: d, as: UTF8.self)
        }
        current.verification = ok ? "server received POST /api/orders with sku TC-320 ×25, ops@mach.dev, High, notes" : "no matching order POST"
        current.status = ok && current.checks.values.allSatisfy({ $0 }) ? "pass" : "fail"
    }

    // MARK: Task 2 — Finder

    private static let inboxFiles: [(String, String)] = [
        ("meeting-notes.md", "docs"), ("roadmap.md", "docs"), ("release-notes.md", "docs"), ("onboarding.md", "docs"),
        ("sales-q3.csv", "data"), ("users-export.csv", "data"), ("metrics.json", "data"), ("config.json", "data"),
        ("logo.png", "assets"), ("hero-banner.png", "assets"), ("icon-512.png", "assets"), ("screenshot-01.png", "assets"),
    ]

    private func makeInbox() throws -> URL {
        let inbox = realBenchRoot.appendingPathComponent("inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        for (name, _) in Self.inboxFiles {
            let url = inbox.appendingPathComponent(name)
            switch url.pathExtension {
            case "md": try "# \(name.replacingOccurrences(of: ".md", with: ""))\n\n- owner: platform\n- status: draft\n".write(to: url, atomically: true, encoding: .utf8)
            case "csv": try "region,units,revenue\nSydney,128,48200\nBangkok,96,31950\nSingapore,74,29800\n".write(to: url, atomically: true, encoding: .utf8)
            case "json": try #"{"name":"\#(name)","version":3,"enabled":true}"#.write(to: url, atomically: true, encoding: .utf8)
            default: try Self.pngData(seed: UInt64(name.hashValue & 0xFFFF)).write(to: url)
            }
        }
        return inbox
    }

    private static func pngData(seed: UInt64) -> Data {
        let w = 64, h = 64
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        var rng = SplitMix64(seed: seed)
        ctx.setFillColor(CGColor(red: rng.nextDouble(), green: rng.nextDouble(), blue: rng.nextDouble(), alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        return NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:]) ?? Data()
    }

    private func zipEntries(_ url: URL) -> [String] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/zipinfo")
        p.arguments = ["-1", url.path]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return out.split(separator: "\n").map(String.init).filter { !$0.hasPrefix("__MACOSX") && !$0.hasSuffix(".DS_Store") }
    }

    private func verifyTask2(_ inbox: URL) -> (Bool, [String: Bool], String) {
        let fm = FileManager.default
        var checks: [String: Bool] = [:]
        let organised = Self.inboxFiles.allSatisfy { fm.fileExists(atPath: inbox.appendingPathComponent("\($0.1)/\($0.0)").path) }
        let loose = ((try? fm.contentsOfDirectory(atPath: inbox.path)) ?? []).filter { n in Self.inboxFiles.contains { $0.0 == n } }
        checks["allFilesInCorrectFolder"] = organised
        checks["noLooseFilesInInbox"] = loose.isEmpty
        let zip = [inbox.appendingPathComponent("deliverable.zip"), realBenchRoot.appendingPathComponent("deliverable.zip")]
            .first { fm.fileExists(atPath: $0.path) }
        checks["deliverableZipExists"] = zip != nil
        var entries: [String] = []
        if let zip { entries = zipEntries(zip) }
        let inZip = Self.inboxFiles.allSatisfy { f in entries.contains { $0 == "\(f.1)/\(f.0)" || $0.hasSuffix("/\(f.1)/\(f.0)") } }
        checks["zipContainsAll12AtFolderPaths"] = inZip
        let ok = checks.values.allSatisfy { $0 }
        return (ok, checks, "zip \(zip?.lastPathComponent ?? "missing"): \(entries.filter { !$0.hasSuffix("/") }.count) files")
    }

    private func task2Finder() async throws {
        let inbox = try makeInbox()
        let finder = try await launch("com.apple.finder", open: [inbox])
        defer { if opts.driver == "reference" { closeWindow(finder) { $0 == "inbox" } } }
        if opts.driver == "external" {
            _ = externalWait("In Finder (\(inbox.path)): create folders docs, data and assets; move the .md files into docs, .csv/.json into data and .png into assets; then compress the three folders into deliverable.zip (in the inbox folder).") { verifyTask2(inbox).0 }
        } else {
            let win = try waitWindow(finder) { $0 == "inbox" }
            RealAX.setPosition(win, CGPoint(x: 120, y: 90))
            RealAX.setSize(win, CGSize(width: 900, height: 720))
            try focus(finder, win) { $0 == "inbox" }
            try step("list-view") { try hid.key(19, flags: .maskCommand) } // CMD+2
            usleep(400_000)
            for folder in ["docs", "data", "assets"] {
                try step("new-folder-\(folder)") {
                    let untitled = inbox.appendingPathComponent("untitled folder")
                    func isDir(_ u: URL) -> Bool { var d: ObjCBool = false; return FileManager.default.fileExists(atPath: u.path, isDirectory: &d) && d.boolValue }
                    for attempt in 0..<2 {
                        if isDir(inbox.appendingPathComponent(folder)) { return }   // a slow previous attempt succeeded late
                        if !isDir(untitled) {
                            try focus(finder, win) { $0 == "inbox" }
                            try hid.key(45, flags: [.maskCommand, .maskShift]) // CMD+SHIFT+N
                        }
                        // Type the name only once Finder has really created the folder and opened its name editor.
                        guard waitFor(timeout: 3, interval: 50_000, { isDir(untitled) }) != nil else { continue }
                        usleep(500_000)
                        try hid.type(folder)
                        try hid.key(KeyCode.returnKey)
                        if waitFor(timeout: 5, interval: 50_000, { isDir(inbox.appendingPathComponent(folder)) }) != nil { return }
                        current.details["newFolderRetry.\(folder)"] = "\(attempt + 1)"
                    }
                    throw TaskError("folder \(folder) not created")
                }
                usleep(600_000)
            }

            func rowFrame(_ name: String) -> CGRect? {
                guard let outline = Self.finderListView(win) else { return nil }
                for row in AX.children(outline) where AX.string(row, kAXRoleAttribute) == "AXRow" {
                    if let tf = AX.find(in: row, maxNodes: 20, { el in
                        let role = AX.string(el, kAXRoleAttribute)
                        return (role == "AXTextField" || role == "AXStaticText") && AX.string(el, kAXValueAttribute) == name
                    }), let f = AX.frame(tf) { return f }
                }
                return nil
            }

            /// Row geometry must be identical across two reads 200 ms apart (Finder animates re-sorts).
            func stableFrames(_ a: String, _ b: String) -> (CGRect, CGRect)? {
                var result: (CGRect, CGRect)?
                _ = waitFor(timeout: 3, interval: 100_000) {
                    guard let a1 = rowFrame(a), let b1 = rowFrame(b) else { return false }
                    usleep(200_000)
                    guard let a2 = rowFrame(a), let b2 = rowFrame(b), a1 == a2, b1 == b2 else { return false }
                    result = (a2, b2); return true
                }
                return result
            }
            let folders = ["docs", "data", "assets"]
            for (file, folder) in Self.inboxFiles {
                try step("drag-\(file)") {
                    let dest = inbox.appendingPathComponent("\(folder)/\(file)")
                    if FileManager.default.fileExists(atPath: dest.path) { current.details["alreadyInPlace.\(file)"] = "true"; return }
                    for attempt in 0..<2 {
                        guard let (src, dst) = stableFrames(file, folder) else { throw TaskError("rows for \(file) / \(folder) not visible or not stable") }
                        let dropped = try drag(from: CGPoint(x: src.minX + min(40, src.width / 2), y: src.midY),
                                               to: CGPoint(x: dst.minX + min(30, dst.width / 2), y: dst.midY), expect: finder.pid,
                                               confirm: { Self.finderRowName(at: $0) == folder },
                                               reaim: { rowFrame(folder).map { CGPoint(x: $0.minX + min(30, $0.width / 2), y: $0.midY) } })
                        if !dropped { current.details["dropCancelled.\(file)"] = "\(attempt + 1)"; continue }
                        if waitFor(timeout: 2.5, interval: 50_000, { FileManager.default.fileExists(atPath: dest.path) }) != nil {
                            usleep(250_000)
                            return
                        }
                        if let wrong = folders.first(where: { $0 != folder && FileManager.default.fileExists(atPath: inbox.appendingPathComponent("\($0)/\(file)").path) }) {
                            current.misclicks += 1
                            throw TaskError("misdrop: \(file) landed in \(wrong)/ instead of \(folder)/")
                        }
                        current.details["dragRetry.\(file)"] = "\(attempt + 1)"   // drop did not register; file still in inbox
                    }
                    throw TaskError("\(file) did not move into \(folder)")
                }
            }
            try step("select-folders") {
                guard let a = rowFrame("assets"), let d = rowFrame("data"), let c = rowFrame("docs") else { throw TaskError("folder rows missing") }
                try verifiedClick(CGPoint(x: a.minX + 20, y: a.midY), expect: finder.pid)
                try verifiedClick(CGPoint(x: d.minX + 20, y: d.midY), expect: finder.pid, flags: .maskCommand)
                try verifiedClick(CGPoint(x: c.minX + 20, y: c.midY), expect: finder.pid, flags: .maskCommand)
                let selected = Self.finderListView(win).map { (AX.attr($0, kAXSelectedRowsAttribute) as? [AnyObject] ?? []).count } ?? 0
                if selected == 3 {
                    current.details["selection"] = "click"
                } else {
                    guard Self.finderSelect(win, names: ["assets", "data", "docs"]) else { throw TaskError("could not select the 3 folders") }
                    current.details["selection"] = "ax-fallback (clicks selected \(selected))"
                }
            }
            try step("compress") {
                guard RealAX.pressMenu(finder, menu: "File", itemPrefix: "Compress") else { throw TaskError("File ▸ Compress not available") }
                guard waitFor(timeout: 8, interval: 100_000, { FileManager.default.fileExists(atPath: inbox.appendingPathComponent("Archive.zip").path) }) != nil else {
                    throw TaskError("Archive.zip not created")
                }
            }
            try step("rename-archive") {
                usleep(500_000)
                guard rowFrame("Archive.zip") != nil else { throw TaskError("Archive.zip row missing") }
                guard Self.finderSelect(win, names: ["Archive.zip"]) else { throw TaskError("could not select Archive.zip") }
                try focus(finder, win) { $0 == "inbox" }
                usleep(300_000)
                guard RealAX.pressMenu(finder, menu: "File", itemPrefix: "Rename") else { throw TaskError("File ▸ Rename not available") }
                usleep(600_000)
                try hid.type("deliverable")                                                 // field preselects the base name
                try hid.key(KeyCode.returnKey)
                guard waitFor(timeout: 4, interval: 50_000, {
                    FileManager.default.fileExists(atPath: inbox.appendingPathComponent("deliverable.zip").path)
                }) != nil else { throw TaskError("Archive.zip was not renamed to deliverable.zip") }
            }
        }
        let (ok, checks, note) = verifyTask2(inbox)
        for (k, v) in checks { check(k, v) }
        current.verification = ok ? "12/12 files organised; \(note) with docs/, data/, assets/ paths" : "verification failed — \(note)"
        current.status = ok ? "pass" : "fail"
    }

    /// Select exactly the named rows in Finder's list via AX and verify the selection.
    static func finderSelect(_ window: AXUIElement, names: [String]) -> Bool {
        guard let list = finderListView(window) else { return false }
        let rows = AX.children(list).filter { row in
            AX.string(row, kAXRoleAttribute) == "AXRow" &&
                (AX.find(in: row, maxNodes: 12) { AX.string($0, kAXRoleAttribute) == "AXTextField" }.flatMap { AX.string($0, kAXValueAttribute) }).map(names.contains) == true
        }
        guard rows.count == names.count else { return false }
        AXUIElementSetAttributeValue(list, kAXSelectedRowsAttribute as CFString, rows as CFArray)
        usleep(200_000)
        let selected = (AX.attr(list, kAXSelectedRowsAttribute) as? [AnyObject] ?? []).count
        return selected == names.count
    }

    /// Finder's file list (identifier "ListView") — NOT the sidebar, which is also an AXOutline.
    static func finderListView(_ window: AXUIElement) -> AXUIElement? {
        AX.find(in: window, maxNodes: 1500) { AX.string($0, kAXRoleAttribute) == "AXOutline" && AX.string($0, kAXIdentifierAttribute) == "ListView" }
            ?? AX.find(in: window, maxNodes: 1500) { el in
                AX.string(el, kAXRoleAttribute) == "AXOutline" &&
                    AX.children(el).contains { row in AX.find(in: row, maxNodes: 12) { AX.string($0, kAXRoleAttribute) == "AXTextField" } != nil }
            }
    }

    // MARK: Task 3 — TextEdit → PDF → Preview

    private static let reportLines = [
        "Project Mach Performance Summary", "",
        "1. Reflex Layer", "Median display to click latency is 2.3 ms on the M6.", "",
        "2. Semantic Grounding", "Local single pass grounding reaches 83 percent on held out scenes.", "",
        "3. Next Steps", "Fix foveated cropping and run a long soak test.",
    ]

    private func verifyPDF(_ url: URL) -> (Bool, Int, [String: Bool]) {
        guard let doc = PDFDocument(url: url) else { return (false, 0, ["pdfReadable": false]) }
        let text = (doc.string ?? "").replacingOccurrences(of: "\n", with: " ")
        var checks: [String: Bool] = ["pdfReadable": true, "atLeastOnePage": doc.pageCount >= 1]
        for heading in ["Project Mach Performance Summary", "1. Reflex Layer", "2. Semantic Grounding", "3. Next Steps", "2.3 ms", "83 percent"] {
            checks["pdfContains '\(heading)'"] = text.contains(heading)
        }
        return (checks.values.allSatisfy { $0 }, doc.pageCount, checks)
    }

    private func task3PDF() async throws {
        let src = realBenchRoot.appendingPathComponent("report.txt")
        let pdf = realBenchRoot.appendingPathComponent("report.pdf")
        try Data().write(to: src)
        let textEdit = try await launch("com.apple.TextEdit", open: [src])
        defer {
            if opts.driver == "reference" { closeWindow(textEdit) { $0.hasPrefix("report") } }
            quitIfLaunched(textEdit)
        }
        if opts.driver == "external" {
            _ = externalWait("In TextEdit (report.txt) write the report below, save, then File ▸ Export as PDF to \(pdf.path), and open it in Preview:\n" + Self.reportLines.joined(separator: "\n")) { verifyPDF(pdf).0 }
        } else {
            let win = try waitWindow(textEdit) { $0.hasPrefix("report") }
            try focus(textEdit, win) { $0.hasPrefix("report") }
            let area = try waitTextAreaReady(textEdit, win)
            let body = Self.reportLines.joined(separator: "\n")
            try step("type-report") {
                try enterVerified(area, label: "report", reference: body, expect: { $0.trimmingCharacters(in: .whitespacesAndNewlines) == body }) {
                    try hid.type(body)
                }
            }
            check("typedTextMatches", true)
            try step("save") { try hid.key(KeyCode.s, flags: .maskCommand) }
            let exportStart = Date()
            defer { removeStrayExports(since: exportStart, marker: "Project Mach Performance Summary") }
            try step("export-pdf") {
                guard RealAX.pressMenu(textEdit, menu: "File", itemPrefix: "Export as PDF") else { throw TaskError("File ▸ Export as PDF… not found") }
                var sheet: AXUIElement?
                guard waitFor(timeout: 5, interval: 50_000, {
                    sheet = AX.find(in: win, maxNodes: 300) { AX.string($0, kAXRoleAttribute) == "AXSheet" }
                    return sheet != nil
                }) != nil, let sheet else { throw TaskError("export sheet did not appear") }
                usleep(500_000)
                // Never trust the panel's default folder (it can be iCloud Drive): go to the fixture folder explicitly.
                try hid.key(5, flags: [.maskCommand, .maskShift])     // CMD+SHIFT+G — Go to Folder
                usleep(700_000)
                try hid.type(realBenchRoot.path + "/")
                usleep(300_000)
                try hid.key(KeyCode.returnKey)
                usleep(900_000)
                if let name = AX.find(in: sheet, maxNodes: 400, { el in
                    AX.string(el, kAXRoleAttribute) == "AXTextField" && (AX.string(el, kAXValueAttribute) ?? "").lowercased().hasSuffix(".pdf")
                }) {
                    if AX.string(name, kAXValueAttribute) != "report.pdf" {
                        AXUIElementSetAttributeValue(name, kAXValueAttribute as CFString, "report.pdf" as CFString)
                    }
                    current.details["exportName"] = AX.string(name, kAXValueAttribute) ?? ""
                }
                try hid.key(KeyCode.returnKey)
                guard waitFor(timeout: 8, interval: 100_000, {
                    let size = (try? FileManager.default.attributesOfItem(atPath: pdf.path))?[.size] as? Int ?? 0
                    return size > 0
                }) != nil else { throw TaskError("report.pdf not written to \(pdf.path)") }
            }
            try await stepAsync("open-in-preview") {
                let preview = try await launch("com.apple.Preview", open: [pdf])
                defer { closeWindow(preview) { $0.contains("report") }; quitIfLaunched(preview) }
                let w = try waitWindow(preview, timeout: 10) { $0.contains("report") }
                check("previewOpenedPDF", true)
                current.details["previewWindow"] = RealAX.title(w)
            }
        }
        let (ok, pages, checks) = verifyPDF(pdf)
        for (k, v) in checks { check(k, v) }
        current.details["pdfPages"] = "\(pages)"
        current.verification = ok ? "PDFKit: \(pages) page(s), all 3 sections + key figures present" : "PDF missing or content mismatch"
        current.status = ok && (opts.driver == "external" || current.checks["previewOpenedPDF"] == true) ? "pass" : "fail"
    }

    // MARK: Task 4 — Calculator → clipboard → TextEdit

    private static func normalisedNumber(_ s: String) -> String {
        s.replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "\u{00A0}", with: "")
    }

    private func calculatorDisplay(_ h: AppHandle) -> String {
        guard let w = AX.element(h.ax, kAXFocusedWindowAttribute) ?? RealAX.windows(h).first else { return "" }
        var values: [String] = []
        _ = AX.find(in: w, maxNodes: 400) { el in
            if AX.string(el, kAXRoleAttribute) == "AXStaticText", let v = AX.string(el, kAXValueAttribute),
               !v.isEmpty, v.allSatisfy({ "0123456789.,-\u{00A0}".contains($0) }) { values.append(v) }
            return false
        }
        return values.last ?? ""
    }

    private func task4Calculator() async throws {
        let summary = realBenchRoot.appendingPathComponent("summary.txt")
        try Data().write(to: summary)
        func verify() -> Bool {
            Self.normalisedNumber((try? String(contentsOf: summary, encoding: .utf8)) ?? "").contains("Quarterly fee total: 7518.75")
        }
        let calc = try await launch("com.apple.calculator")
        defer { quitIfLaunched(calc) }
        if opts.driver == "external" {
            let te = try await launch("com.apple.TextEdit", open: [summary])
            defer { quitIfLaunched(te) }
            let ok = externalWait("Use Calculator to compute 18450 × 0.175 + 4290, copy the result, paste it into summary.txt in TextEdit after the text \"Quarterly fee total: \" and save.", verify)
            check("summaryHasQuarterlyFeeTotal7518.75", ok)
            current.status = ok ? "pass" : "fail"
            current.verification = ok ? "summary.txt contains 'Quarterly fee total: 7518.75'" : "value not found on disk"
            return
        }
        let cw = try waitWindow(calc) { _ in true }
        try focus(calc, cw) { _ in true }
        try step("clear") { try hid.key(KeyCode.escape); try hid.key(KeyCode.escape) }
        try step("compute") { try hid.type("18450*0.175+4290=") }
        let shown = calculatorDisplay(calc)
        current.details["calculatorDisplay"] = shown
        check("calculatorShows7518.75", Self.normalisedNumber(shown) == "7518.75")
        try step("copy") { try hid.key(8, flags: .maskCommand) }   // CMD+C
        usleep(200_000)
        let copied = onMain { NSPasteboard.general.string(forType: .string) ?? "" }
        current.details["clipboard"] = copied
        check("clipboardHolds7518.75", Self.normalisedNumber(copied).contains("7518.75"))

        let te = try await launch("com.apple.TextEdit", open: [summary])
        defer { closeWindow(te) { $0.hasPrefix("summary") }; quitIfLaunched(te) }
        let tw = try waitWindow(te) { $0.hasPrefix("summary") }
        try focus(te, tw) { $0.hasPrefix("summary") }
        let area = try waitTextAreaReady(te, tw)
        try step("paste-into-summary") {
            try enterVerified(area, label: "summary", expect: {
                Self.normalisedNumber($0).hasPrefix("Quarterly fee total: 7518.75") && $0.contains("Source: Calculator")
            }) {
                try hid.type("Quarterly fee total: ")
                try hid.key(125, flags: .maskCommand)            // CMD+↓ commits/collapses any selection before pasting
                try hid.key(9, flags: .maskCommand)              // CMD+V (Calculator result from the clipboard)
                try hid.type("\nSource: Calculator 18450 x 0.175 + 4290\n")
            }
            try hid.key(KeyCode.s, flags: .maskCommand)
        }
        let ok = waitFor(timeout: 3, interval: 50_000, verify) != nil
        check("summaryHasQuarterlyFeeTotal7518.75", ok)
        current.details["summary"] = (try? String(contentsOf: summary, encoding: .utf8)) ?? ""
        current.verification = ok ? "Calculator → clipboard → TextEdit; summary.txt on disk has 'Quarterly fee total: 7518.75'" : "'Quarterly fee total: 7518.75' not found on disk"
        current.status = ok && current.checks.values.allSatisfy({ $0 }) ? "pass" : "fail"
    }

    // MARK: Task 5 — cross-app context switching with window relocation

    private func task5CrossApp() async throws {
        let dir = realBenchRoot.appendingPathComponent("cross", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ledger = dir.appendingPathComponent("ledger.txt")
        try Data().write(to: ledger)
        try "Batch 32 has 15 cartons.\n".write(to: dir.appendingPathComponent("batch-notes.txt"), atomically: true, encoding: .utf8)
        func ledgerOK() -> Bool { Self.normalisedNumber((try? String(contentsOf: ledger, encoding: .utf8)) ?? "").contains("Batch total: 480") }

        let finder = try await launch("com.apple.finder", open: [dir])
        let calc = try await launch("com.apple.calculator")
        let te = try await launch("com.apple.TextEdit", open: [ledger])
        defer {
            if opts.driver == "reference" {
                closeWindow(te) { $0.hasPrefix("ledger") }
                closeWindow(finder) { $0 == "cross" }
            }
            quitIfLaunched(te); quitIfLaunched(calc)
        }
        if opts.driver == "external" {
            let ok = externalWait("Read batch-notes.txt in Finder (\(dir.path)); in Calculator multiply the batch number by the carton count; type \"Batch total: \" followed by the result into ledger.txt in TextEdit and save. Windows may move while you work.", ledgerOK)
            check("ledgerHasBatchTotal480", ok)
            current.status = ok ? "pass" : "fail"
            current.verification = ok ? "ledger.txt contains Batch total: 480" : "ledger.txt not updated"
            return
        }

        let fw = try waitWindow(finder) { $0 == "cross" }
        let cw = try waitWindow(calc) { _ in true }
        let tw = try waitWindow(te) { $0.hasPrefix("ledger") }
        var moves: [(AXUIElement, CGPoint)] = []
        func place(_ w: AXUIElement, _ p: CGPoint) { RealAX.setPosition(w, p); moves.append((w, p)) }
        step("arrange-windows") {
            place(fw, CGPoint(x: 40, y: 80)); RealAX.setSize(fw, CGSize(width: 640, height: 420))
            place(tw, CGPoint(x: 720, y: 80)); RealAX.setSize(tw, CGSize(width: 640, height: 420))
            place(cw, CGPoint(x: 1460, y: 120))
            usleep(300_000)
        }
        // Calculator: activate by a verified click on its own title bar, then compute 32 × 15.
        try step("calculator-compute") {
            try focus(calc, cw) { _ in true }
            try hid.key(KeyCode.escape); try hid.key(KeyCode.escape)
            try hid.type("32*15=")
            try hid.key(8, flags: .maskCommand)
        }
        current.details["calculatorDisplay"] = calculatorDisplay(calc)
        check("calculatorShows480", Self.normalisedNumber(calculatorDisplay(calc)) == "480")
        // Mid-workflow relocation: every window moves; stale coordinates are now wrong.
        let staleTextEdit = AX.frame(tw)
        step("relocate-windows") {
            place(cw, CGPoint(x: 820, y: 560))
            place(tw, CGPoint(x: 80, y: 560))
            place(fw, CGPoint(x: 1180, y: 90))
            usleep(400_000)
        }
        if let s = staleTextEdit, let n = AX.frame(tw) { current.details["staleTextEditPointStillInside"] = "\(n.contains(CGPoint(x: s.midX, y: s.midY)))" }
        try step("textedit-paste") {
            armGuards(te) { $0.hasPrefix("ledger") }
            guard let area = AX.find(in: tw, maxNodes: 200, { AX.string($0, kAXRoleAttribute) == "AXTextArea" }),
                  let f = AX.frame(area) else { throw TaskError("ledger text area not found") }
            let visible = f.intersection(AX.frame(tw) ?? f)
            try verifiedClick(CGPoint(x: visible.midX, y: visible.minY + min(40, visible.height / 2)), expect: te.pid)
            if waitFor(timeout: 1, interval: 30_000, hid.keyGuard) == nil {
                current.details["activationAssist.textedit"] = "click did not activate; raised via AX"
                try focus(te, tw) { $0.hasPrefix("ledger") }
            }
            try enterVerified(area, label: "ledger", expect: { Self.normalisedNumber($0).hasPrefix("Batch total: 480") }) {
                try hid.type("Batch total: ")
                try hid.key(125, flags: .maskCommand)
                try hid.key(9, flags: .maskCommand)
                try hid.type("\n")
            }
            try hid.key(KeyCode.s, flags: .maskCommand)
        }
        try step("finder-select-ledger") {
            armGuards(finder) { $0 == "cross" }
            guard let f = AX.frame(fw) else { throw TaskError("finder frame") }
            try verifiedClick(CGPoint(x: f.midX, y: f.minY + 12), expect: finder.pid)
            if waitFor(timeout: 1, interval: 30_000, hid.keyGuard) == nil {
                current.details["activationAssist.finder"] = "click did not activate; raised via AX"
                try focus(finder, fw) { $0 == "cross" }
            }
            try hid.type("ledger")
            usleep(400_000)
        }
        let selected: String = {
            guard let outline = Self.finderListView(fw) else { return "" }
            let rows = (AX.attr(outline, kAXSelectedRowsAttribute) as? [AnyObject]) ?? (AX.attr(outline, kAXSelectedChildrenAttribute) as? [AnyObject]) ?? []
            for r in rows.compactMap({ CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }) {
                if let t = AX.find(in: r, maxNodes: 20, { (AX.string($0, kAXValueAttribute) ?? AX.string($0, kAXTitleAttribute) ?? "").hasPrefix("ledger") }) {
                    return AX.string(t, kAXValueAttribute) ?? AX.string(t, kAXTitleAttribute) ?? ""
                }
            }
            return ""
        }()
        current.details["finderSelection"] = selected
        check("finderSelectedLedger", selected.hasPrefix("ledger"))
        let ok = waitFor(timeout: 3, interval: 50_000, ledgerOK) != nil
        check("ledgerHasBatchTotal480", ok)
        let placed = moves.suffix(3).allSatisfy { w, p in
            guard let f = AX.frame(w) else { return false }
            return abs(f.minX - p.x) <= 3 && abs(f.minY - p.y) <= 3
        }
        check("windowsAtRequestedPositions", placed)
        check("zeroMisclicks", current.misclicks == 0)
        current.details["windowMoves"] = "\(moves.count)"
        current.verification = "ledger \(ok ? "has" : "MISSING") 'Batch total: 480'; \(moves.count) window moves; \(current.misclicks) misclicks"
        current.status = current.checks.values.allSatisfy({ $0 }) ? "pass" : "fail"
    }

    // MARK: Output

    private func printTable(_ r: RealAppsReport, path: String?) {
        let line = " " + String(repeating: "─", count: 108) + "\n"
        var out = "\n Project Mach — real-apps (driver: \(r.driver))   macOS \(r.environment["macOS"] ?? "?")\n" + line
        out += " #  \(padCol("task", 66)) \(padCol("status", 7)) seconds clicks keys miss\n" + line
        for t in r.tasks {
            out += " \(t.id)  \(padCol(t.name, 66)) \(padCol(t.status.uppercased(), 7)) \(String(format: "%7.1f", t.durationSec)) \(String(format: "%6d %4d %4d", t.clicks, t.keystrokes, t.misclicks))\n"
            out += "      \(t.error ?? t.verification)\n"
            let failed = t.checks.filter { !$0.value }.map(\.key).sorted()
            if !failed.isEmpty { out += "      failed checks: \(failed.joined(separator: ", "))\n" }
        }
        out += line + String(format: " completion %.0f%%   avg duration (passed) %.1f s   clicks %d   keystrokes %d   misclicks %d\n",
                             r.completionPct, r.avgDurationSec, r.totalClicks, r.totalKeystrokes, r.totalMisclicks)
        out += line + " results → \(path ?? "(write failed)")\n"
        print(out)
    }

    private func push(_ r: RealAppsReport) {
        let durations = r.tasks.filter { $0.status == "pass" }.map { $0.durationSec * 1000 }
        DashboardClient.shared.recordBenchmark(
            suite: "D", name: "real-apps-\(r.driver)", tag: r.runTag,
            agent: r.driver == "reference" ? "mach-bench-reference-driver" : "external-agent",
            stats: LatencyStats.compute(from: durations), accuracyPct: r.completionPct,
            config: "tasks=\(r.tasks.map { "\($0.id)" }.joined(separator: ",")) driver=\(r.driver)",
            notes: "real apps (Safari/Finder/TextEdit/Preview/Calculator); \(r.tasks.filter { $0.status == "pass" }.count)/\(r.tasks.count) passed; misclicks \(r.totalMisclicks)")
        if r.driver == "external" {
            DashboardClient.shared.postSync(path: "/api/osworld", payload: [
                "currentScore": r.completionPct, "currentAvgSec": r.avgDurationSec, "currentDriver": "external",
                "currentNote": "real-apps: \(r.tasks.count) multi-step tasks in Safari/Finder/TextEdit/Preview/Calculator"])
        }
        benchLog("real-apps", "pushed results to dashboard")
    }
}

// MARK: - Clipboard snapshot

struct PasteboardSnapshot {
    let items: [[(NSPasteboard.PasteboardType, Data)]]

    @MainActor static func capture() -> PasteboardSnapshot {
        let items = (NSPasteboard.general.pasteboardItems ?? []).map { item in
            item.types.compactMap { t in item.data(forType: t).map { (t, $0) } }
        }
        return PasteboardSnapshot(items: items)
    }

    @MainActor func restore() {
        let pb = NSPasteboard.general
        pb.clearContents()
        let objects: [NSPasteboardItem] = items.map { pairs in
            let it = NSPasteboardItem()
            for (t, d) in pairs { it.setData(d, forType: t) }
            return it
        }
        if !objects.isEmpty { pb.writeObjects(objects) }
    }
}
