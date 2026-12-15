// BenchCommon.swift — shared helpers for Benchmarks C, D & E.

import Foundation
import AppKit
import ApplicationServices
import LocalAuthentication
import Security
import MachShared

func benchLog(_ tag: String, _ s: String) {
    FileHandle.standardError.write(("[\(tag)] " + s + "\n").data(using: .utf8)!)
}

@inline(__always) func msBetween(_ t0: UInt64, _ t1: UInt64) -> Double { Double(Int64(bitPattern: t1 &- t0)) / 1e6 }

func padCol(_ s: String, _ n: Int) -> String {
    s.count >= n ? String(s.prefix(n)) : s + String(repeating: " ", count: n - s.count)
}

func fmtMs(_ v: Double?, width: Int = 8) -> String {
    guard let v else { return String(repeating: " ", count: width - 1) + "—" }
    return String(format: "%\(width).1f", v)
}

/// Encode a report, write it atomically, return the absolute path.
func writeBenchJSON<T: Encodable>(_ value: T, outPath: String?, prefix: String) -> String? {
    let path = outPath ?? "benchmarks/\(prefix)-\(fileTimestamp()).json"
    let url = URL(fileURLWithPath: path)
    do {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(value).write(to: url, options: .atomic)
        return url.path
    } catch {
        benchLog("bench", "failed to write \(path): \(error)")
        return nil
    }
}

/// Generic-password lookup that never shows UI. The value is never logged or written anywhere.
func keychainSecret(service: String, account: String) -> String? {
    let ctx = LAContext()
    ctx.interactionNotAllowed = true
    let q: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
        kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne, kSecUseAuthenticationContext: ctx,
    ]
    var item: CFTypeRef?
    guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let d = item as? Data,
          let s = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty
    else { return nil }
    return s
}

/// Runs `body` on a detached task while the main thread services AppKit; exits with its code.
@MainActor
func runHeadlessAppTask(policy: NSApplication.ActivationPolicy = .accessory,
                        _ body: @escaping @Sendable () async -> Int32) -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(policy)
    Task.detached(priority: .userInitiated) {
        let code = await body()
        fflush(stdout)
        exit(code)
    }
    app.run()
    exit(0)
}

// MARK: - Accessibility helpers

enum AX {
    static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    static func string(_ el: AXUIElement, _ name: String) -> String? { attr(el, name) as? String }

    static func children(_ el: AXUIElement) -> [AXUIElement] {
        guard let arr = attr(el, kAXChildrenAttribute) as? [AnyObject] else { return [] }
        return arr.compactMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }

    static func element(_ el: AXUIElement, _ name: String) -> AXUIElement? {
        guard let v = attr(el, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    /// Global frame in CG (top-left origin) screen coordinates — directly usable for CGEvent.
    static func frame(_ el: AXUIElement) -> CGRect? {
        guard let pv = attr(el, kAXPositionAttribute), let sv = attr(el, kAXSizeAttribute),
              CFGetTypeID(pv) == AXValueGetTypeID(), CFGetTypeID(sv) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &p)
        AXValueGetValue(sv as! AXValue, .cgSize, &s)
        return CGRect(origin: p, size: s)
    }

    /// Breadth-first search (bounded) for the first element satisfying `match`.
    static func find(in root: AXUIElement, maxNodes: Int = 4000, _ match: (AXUIElement) -> Bool) -> AXUIElement? {
        var queue = [root], i = 0
        while i < queue.count, i < maxNodes {
            let el = queue[i]; i += 1
            if match(el) { return el }
            queue.append(contentsOf: children(el))
        }
        return nil
    }

    static func byIdentifier(_ root: AXUIElement, _ id: String) -> AXUIElement? {
        find(in: root) { string($0, kAXIdentifierAttribute) == id }
    }
}

// MARK: - Real OS input (CGEvent → HID tap)

/// Posts real HID-level events. Clicks are gated by `clickGuard` (the topmost on-screen window
/// under the point must belong to the expected process) and keystrokes by `keyGuard` (expected
/// app frontmost with the expected window focused), so input can never land in a user's app.
final class HIDDriver: @unchecked Sendable {
    struct FocusLost: Error, CustomStringConvertible { let description: String }
    var clickGuard: (CGPoint) -> Bool = { _ in true }
    var keyGuard: () -> Bool = { true }
    /// PIDs whose floating/modal windows are acceptable (the bench itself + the target app).
    var allowedModalPIDs: Set<pid_t> = [getpid()]
    private(set) var clicks = 0
    private(set) var keystrokes = 0

    func click(_ p: CGPoint) throws {
        if let m = foreignModalWindow(allowedPIDs: allowedModalPIDs) {
            throw FocusLost(description: "foreign modal/floating window on screen (\(m)) — refusing to click")
        }
        guard clickGuard(p) else {
            throw FocusLost(description: "click guard failed at \(Int(p.x)),\(Int(p.y)) — topmost window there belongs to \(windowOwnerDescription(at: p)), not the fixture; aborted")
        }
        for t in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            let e = CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: .left)
            e?.setIntegerValueField(.mouseEventClickState, value: 1)
            e?.post(tap: .cghidEventTap)
            usleep(t == .mouseMoved ? 8_000 : 12_000)
        }
        clicks += 1
    }

    private func requireKeyFocus(_ what: String) throws {
        if let m = foreignModalWindow(allowedPIDs: allowedModalPIDs) {
            throw FocusLost(description: "foreign modal/floating window on screen (\(m)) before \(what) — it may own keyboard focus; aborted")
        }
        guard keyGuard() else { throw FocusLost(description: "key guard failed before \(what) — target app/window not focused; aborted to avoid typing into another app") }
    }

    func key(_ code: CGKeyCode, flags: CGEventFlags = []) throws {
        try requireKeyFocus("key \(code)")
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            e?.flags = flags
            e?.post(tap: .cghidEventTap)
            usleep(6_000)
        }
        keystrokes += 1
    }

    func type(_ text: String) throws {
        for ch in text {
            if ch == "\n" { try key(KeyCode.returnKey); continue }
            try requireKeyFocus("typing")
            // Real U.S.-layout virtual keycode + Shift where known, so input methods (e.g. Press-and-Hold)
            // see a plausible physical key; the Unicode string still carries the exact character.
            let (code, shift) = USKeyMap.code(for: ch) ?? (0, false)
            let units = Array(String(ch).utf16)
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
                e?.flags = shift ? .maskShift : []
                units.withUnsafeBufferPointer { e?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress) }
                e?.post(tap: .cghidEventTap)
                usleep(down ? 3_000 : 0)
            }
            keystrokes += 1
            usleep(8_000)
        }
    }
}

/// A floating / modal-panel / utility window (layers 3–19) owned by another process. System alerts
/// (e.g. TCC permission prompts from UserNotificationCenter, layer 8) can take keyboard focus
/// WITHOUT changing NSWorkspace.frontmostApplication, so synthetic input must stop while one exists.
func foreignModalWindow(allowedPIDs: Set<pid_t>) -> String? {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
    for w in list {
        guard let layer = w[kCGWindowLayer as String] as? Int, (3...19).contains(layer),
              let alpha = w[kCGWindowAlpha as String] as? Double, alpha > 0.01,
              let pid = (w[kCGWindowOwnerPID as String] as? NSNumber).map({ pid_t($0.int32Value) }),
              !allowedPIDs.contains(pid) else { continue }
        return "\(w[kCGWindowOwnerName as String] as? String ?? "?") (pid \(pid), layer \(layer))"
    }
    return nil
}

/// Known non-interactive, click-through system overlays: full-display windows at layer ≥ 20 owned by
/// screencaptureui ("Screenshot"), the Dock or the WindowServer. They appear in CGWindowList as covering
/// the whole screen but never receive clicks outside their visible chrome (verified: Benchmark A clicks
/// pass through them). Anything else that occludes the point — CoreServicesUIAgent, SecurityAgent,
/// UserNotificationCenter (TCC prompts), other apps such as an IDE, or an UNKNOWN full-screen
/// window — still blocks the click.
let clickThroughOverlayOwners: Set<String> = ["Screenshot", "screencaptureui", "Dock", "Window Server"]

func isFullDisplaySystemOverlay(owner: String?, layer: Int, bounds r: CGRect) -> Bool {
    guard layer >= 20, let owner, clickThroughOverlayOwners.contains(owner) else { return false }
    return NSScreen.screens.contains { s in
        let f = s.frame
        return abs(r.width - f.width) < 2 && abs(r.height - f.height) < 2
    }
}

func windowOwnerDescription(at p: CGPoint) -> String {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return "?" }
    for w in list {
        guard let layer = w[kCGWindowLayer as String] as? Int, layer >= 0, layer < 1000,
              let alpha = w[kCGWindowAlpha as String] as? Double, alpha > 0.01,
              let bd = w[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: bd), r.contains(p),
              !isFullDisplaySystemOverlay(owner: w[kCGWindowOwnerName as String] as? String, layer: layer, bounds: r) else { continue }
        return "\(w[kCGWindowOwnerName as String] as? String ?? "?") pid \(w[kCGWindowOwnerPID as String] ?? "?") layer \(layer) '\(w[kCGWindowName as String] as? String ?? "")' \(r)"
    }
    return "no window"
}

/// PID owning the topmost normal on-screen window containing `p` (CG global coordinates).
func windowOwnerPID(at p: CGPoint) -> pid_t? {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
    for w in list { // front-to-back order
        guard let layer = w[kCGWindowLayer as String] as? Int, layer >= 0, layer < 1000,
              let alpha = w[kCGWindowAlpha as String] as? Double, alpha > 0.01,
              let bd = w[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: bd), r.contains(p),
              !isFullDisplaySystemOverlay(owner: w[kCGWindowOwnerName as String] as? String, layer: layer, bounds: r) else { continue }
        return (w[kCGWindowOwnerPID as String] as? NSNumber).map { pid_t($0.int32Value) }
    }
    return nil
}

enum USKeyMap {
    private static let base: [Character: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
        "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
        "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
        "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50, " ": 49,
    ]
    private static let shifted: [Character: Character] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
        "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
    ]
    static func code(for ch: Character) -> (CGKeyCode, Bool)? {
        if let c = base[ch] { return (c, false) }
        if ch.isUppercase, let lower = ch.lowercased().first, let c = base[lower] { return (c, true) }
        if let b = shifted[ch], let c = base[b] { return (c, true) }
        return nil
    }
}

enum KeyCode {
    static let s: CGKeyCode = 1, w: CGKeyCode = 13, returnKey: CGKeyCode = 36, down: CGKeyCode = 125, escape: CGKeyCode = 53
}

/// Poll `cond` until true or timeout. Returns elapsed ms on success.
func waitFor(timeout: Double, interval: UInt32 = 10_000, _ cond: () -> Bool) -> Double? {
    let t0 = MachClock.nowNanos()
    while MachClock.elapsedMs(since: t0) < timeout * 1000 {
        if cond() { return MachClock.elapsedMs(since: t0) }
        usleep(interval)
    }
    return cond() ? MachClock.elapsedMs(since: t0) : nil
}

func onMain<T>(_ body: @MainActor () -> T) -> T {
    if Thread.isMainThread { return MainActor.assumeIsolated { body() } }
    return DispatchQueue.main.sync { MainActor.assumeIsolated { body() } }
}
