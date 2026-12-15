import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import MachShared
import Synchronization

/// No window titles, typed contents or screenshots are included in warnings.
public struct InputGuardBlocked: LocalizedError, Sendable {
    public let reason: String
    public let occludingOwner: String?
    public let occludingPID: pid_t?

    public init(reason: String, occludingOwner: String? = nil, occludingPID: pid_t? = nil) {
        self.reason = reason
        self.occludingOwner = occludingOwner
        self.occludingPID = occludingPID
    }

    public var errorDescription: String? {
        let owner = occludingOwner.map { " (\($0))" } ?? ""
        let pid = occludingPID.map { " pid \($0)" } ?? ""
        return "Input blocked. \(reason)\(owner)\(pid)"
    }
}

/// Always check a new WindowServer snapshot. Permission panels can take
/// keyboard focus while NSWorkspace still reports the previous application.
public enum TopmostWindowGuard {
    private static let protectedOwners: Set<String> = [
        "CoreServicesUIAgent", "SecurityAgent", "UserNotificationCenter",
        "SystemUIServer", "authorizationhost", "LocalAuthenticationRemoteService",
        "AuthenticationServicesAgent", "loginwindow", "SecurityAgentHelper"
    ]

    private static func snapshot() throws -> [NSDictionary] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [NSDictionary], !list.isEmpty else {
            throw InputGuardBlocked(reason: "Cannot determine visible window ownership.")
        }
        return list
    }

    /// In addition to the z-order scan, check actual mouse dispatch. This
    /// rejects interactive regions of otherwise click-through system layers.
    public static func verifyClick(at point: CGPoint, expectedPID: pid_t? = nil,
                                   expectedWindowID: CGWindowID? = nil, expectedWindowFrame: CGRect? = nil) throws {
        guard point.x.isFinite, point.y.isFinite else {
            throw InputGuardBlocked(reason: "Click position is invalid.")
        }
        let windows = try snapshot()
        let cocoa = CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y)
        let receiver = CGWindowID(exactly: NSWindow.windowNumber(at: cocoa, belowWindowWithWindowNumber: 0))
        try validate(windows, at: point, receiver: receiver, expectedPID: expectedPID,
                     expectedWindowID: expectedWindowID, expectedWindowFrame: expectedWindowFrame)
    }

    public static func verifyKeyboard(expectedPID: pid_t? = nil, expectedWindowID: CGWindowID? = nil) throws {
        guard let app = NSWorkspace.shared.frontmostApplication else {
            throw InputGuardBlocked(reason: "Keyboard focus is unknown.")
        }
        let pid = app.processIdentifier
        try validateFocus(pid: pid, owner: app.localizedName, expectedPID: expectedPID)
        // Some apps expose no focused AX child. When one is available, it
        // must agree with the foreground PID even for a nonactivating panel.
        guard AXIsProcessTrusted() else {
            throw InputGuardBlocked(reason: "Accessibility permission is required to verify keyboard focus.")
        }
        let root = AXUIElementCreateSystemWide()
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &value)
        if result == .success {
            var focusedPID: pid_t = 0
            guard let value, CFGetTypeID(value) == AXUIElementGetTypeID(),
                  AXUIElementGetPid(value as! AXUIElement, &focusedPID) == .success else {
                throw InputGuardBlocked(reason: "Cannot verify the focused element.")
            }
            if focusedPID != pid {
                throw InputGuardBlocked(reason: "The focused element belongs to another process.",
                                        occludingOwner: NSRunningApplication(processIdentifier: focusedPID)?.localizedName,
                                        occludingPID: focusedPID)
            }
        } else if result != .noValue && result != .attributeUnsupported {
            throw InputGuardBlocked(reason: "Accessibility could not confirm keyboard focus.")
        }
        try validate(try snapshot(), at: nil, receiver: nil, expectedPID: pid, expectedWindowID: expectedWindowID)
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            throw InputGuardBlocked(reason: "The active application changed during keyboard verification.")
        }
    }

    package static func validateFocus(pid: pid_t, owner: String?, expectedPID: pid_t?) throws {
        guard pid > 0, pid != getpid(), expectedPID == nil || expectedPID == pid,
              let owner, !owner.isEmpty, !protectedOwners.contains(owner) else {
            throw InputGuardBlocked(reason: "Unexpected keyboard recipient.", occludingOwner: owner, occludingPID: pid)
        }
    }

    // Use the dictionaries directly. Avoid copying the unrelated windows'
    // attributes, especially titles, on every frame in the reaction loop.
    package static func validate(_ windows: [NSDictionary], at point: CGPoint?, receiver: CGWindowID?,
                                 expectedPID: pid_t?, expectedWindowID: CGWindowID?,
                                 expectedWindowFrame: CGRect? = nil) throws {
        let ownPID = getpid()
        var recipient: (pid: pid_t, id: CGWindowID, owner: String, bounds: CGRect)?
        var floating: (pid: pid_t, owner: String)?
        for row in windows {
            guard let layer = row[kCGWindowLayer] as? Int, let pid = row[kCGWindowOwnerPID] as? pid_t else {
                throw InputGuardBlocked(reason: "Incomplete window ownership metadata.")
            }
            guard layer >= 0, pid != ownPID, (row[kCGWindowAlpha] as? Double ?? 1) > 0.01 else { continue }
            guard let owner = row[kCGWindowOwnerName] as? String, !owner.isEmpty else {
                throw InputGuardBlocked(reason: "Window owner is unknown.", occludingPID: pid)
            }
            // An independent hit test below still rejects a click if a menu,
            // the Dock itself or an interactive screenshot tool would take it.
            if layer >= 20 {
                if owner == "Window Server" || owner == "WindowServer" || owner == "ControlCenter" { continue }
                if layer == 24 && (owner == "Screenshot" || owner == "screencaptureui") { continue }
                if layer == 20 && owner == "Dock" { continue }
                if owner == "SystemUIServer", (24...25).contains(layer),
                   let rect = row[kCGWindowBounds] as? NSDictionary,
                   let bounds = CGRect(dictionaryRepresentation: rect), bounds.height <= 60 { continue }
            }
            let protected = protectedOwners.contains(owner)
            if protected && (layer > 0 || point == nil) {
                throw InputGuardBlocked(reason: "A system dialog may own input.", occludingOwner: owner, occludingPID: pid)
            }
            if (3...19).contains(layer) {
                // When only a window ID is known, resolve its owner below.
                let unbound = expectedPID == nil && expectedWindowID == nil
                let foreign = (expectedPID ?? floating?.pid).map { $0 != pid } ?? false
                if unbound || foreign {
                    throw InputGuardBlocked(reason: "A foreign floating or modal window is visible.",
                                            occludingOwner: owner, occludingPID: pid)
                }
                floating = (pid, owner)
            }
            guard recipient == nil else { continue }
            if point == nil && (pid != expectedPID || (layer != 0 && !(3...19).contains(layer))) { continue }
            guard let id = row[kCGWindowNumber] as? CGWindowID,
                  let dictionary = row[kCGWindowBounds] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dictionary) else {
                throw InputGuardBlocked(reason: "Window geometry is unknown.", occludingOwner: owner, occludingPID: pid)
            }
            if let point, !bounds.contains(point) { continue }
            guard !protected else {
                throw InputGuardBlocked(reason: "A system dialog is at the target.", occludingOwner: owner, occludingPID: pid)
            }
            recipient = (pid, id, owner, bounds)
        }
        if let floating, floating.pid != (expectedPID ?? recipient?.pid) {
            throw InputGuardBlocked(reason: "A foreign floating or modal window is visible.",
                                    occludingOwner: floating.owner, occludingPID: floating.pid)
        }
        // Some foreground apps have no document window (e.g. a menu-bar
        // utility). In that case the caller can bind a shortcut to its PID.
        if point == nil && expectedWindowID == nil { return }
        guard let recipient, recipient.id != kCGNullWindowID, recipient.pid > 0 else {
            throw InputGuardBlocked(reason: "No visible destination window.")
        }
        if point != nil, receiver != recipient.id {
            // A visible portion of an otherwise transparent system layer can
            // be interactive. Identify the true receiver in the diagnostic.
            let hit = windows.first { $0[kCGWindowNumber] as? CGWindowID == receiver }
            throw InputGuardBlocked(reason: "WindowServer hit test disagrees with the visible target.",
                                    occludingOwner: hit?[kCGWindowOwnerName] as? String,
                                    occludingPID: hit?[kCGWindowOwnerPID] as? pid_t)
        }
        guard (expectedPID == nil || recipient.pid == expectedPID),
              (expectedWindowID == nil || recipient.id == expectedWindowID),
              (expectedWindowFrame == nil || recipient.bounds == expectedWindowFrame) else {
            throw InputGuardBlocked(reason: "The destination window changed or is covered.",
                                    occludingOwner: recipient.owner, occludingPID: recipient.pid)
        }
    }
}

/// One automation session. Input is only enabled while both passive taps are live.
public final class NativeInputController: Sendable {
    private struct Session {
        var started = false
        var clicks: ClickGate
        var dispatchedNs: UInt64?
        let source: CGEventSource?
    }

    private let session: Mutex<Session>
    private let takeover = TakeoverMonitor()
    private let overlay: SkydiveCursorOverlay?

    /// Movement beyond the threshold in screen points bypasses the cooldown.
    /// At the same location a confirmed disappearance is also required.
    public init(minReclickMs: Int = 80, movementThreshold: CGFloat = 6,
                overlay: SkydiveCursorOverlay? = nil) {
        self.overlay = overlay
        let source = CGEventSource(stateID: .privateState)
        source?.userData = takeover.tag
        source?.localEventsSuppressionInterval = 0
        let gate = ClickGate(minReclickMs: max(0, minReclickMs), threshold: max(0, movementThreshold))
        session = Mutex(Session(clicks: gate, source: source))
    }

    deinit { stopMonitoring() }

    public var aborted: Bool { takeover.aborted.load(ordering: .acquiring) }
    public var lastClickPoint: CGPoint? { session.withLock { $0.clicks.last?.point } }
    public var lastClickNs: UInt64? { session.withLock { $0.clicks.last?.ns } }
    public var lastDispatchNs: UInt64? { session.withLock { $0.dispatchedNs } }

    /// Safe from another thread even during a post. There is no delayed input queue.
    public func abort() {
        takeover.aborted.store(true, ordering: .releasing)
    }

    /// Goal sessions opt into immediate cancellation on any physical pointer
    /// input. The high-rate reaction loop retains its movement threshold.
    public func startMonitoring(stopOnMouseActivity: Bool = false) throws {
        try session.withLock { state in
            guard !aborted, !state.started else { throw InputError.sessionEnded }
            guard CGPreflightPostEventAccess(), state.source != nil else { throw InputError.postAccess }
            state.started = true
            try takeover.start(stopOnMouseActivity: stopOnMouseActivity)
        }
    }

    public func stopMonitoring() {
        // A drag can own the serialization lock for multiple display ticks.
        // Revoke permission now so it releases at its last safe location.
        takeover.disable()
        session.withLock { state in
            if state.started { takeover.stop() }
        }
    }

    /// Call only when the previous target was observed to disappear. An unchanged
    /// frame (no novelty) is not evidence of disappearance.
    public func noteDisappearance() {
        session.withLock { $0.clicks.disappeared = true }
    }

    // Do not turn a guard failure into a user cancellation. The caller needs
    // the structured reason to end the workflow and display the obstruction.
    private func authorize(_ verify: () throws -> Void) throws {
        do { try verify() }
        catch let blocked as InputGuardBlocked {
            FileHandle.standardError.write(Data("mach-agent warning: \(blocked.localizedDescription)\n".utf8))
            throw blocked
        }
    }

    @discardableResult
    public func click(at point: CGPoint, newCommand: Bool = false, expectedPID: pid_t? = nil,
                      expectedWindowID: CGWindowID? = nil, expectedWindowFrame: CGRect? = nil,
                      targetLabel: String? = nil) throws -> Bool {
        try session.withLock { state in
            guard takeover.canPost, point.x.isFinite, point.y.isFinite,
                  state.clicks.allows(point, now: MachClock.nowNanos(), newCommand: newCommand),
                  let source = state.source else { return false }

            func event(_ type: CGEventType) -> CGEvent? {
                CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
            }
            guard let move = event(.mouseMoved), let down = event(.leftMouseDown),
                  let up = event(.leftMouseUp) else {
                abort()
                return false
            }
            down.setIntegerValueField(.mouseEventClickState, value: 1)
            up.setIntegerValueField(.mouseEventClickState, value: 1)
            try authorize {
                try TopmostWindowGuard.verifyClick(at: point, expectedPID: expectedPID,
                                                   expectedWindowID: expectedWindowID,
                                                   expectedWindowFrame: expectedWindowFrame)
            }
            takeover.expectMove(to: point)
            guard takeover.canPost else { return false }
            move.post(tap: .cghidEventTap)
            guard takeover.canPost else { return false }
            state.dispatchedNs = MachClock.nowNanos()
            down.post(tap: .cghidEventTap)
            // Always balance an already-posted down, even if takeover races the pair.
            up.post(tap: .cghidEventTap)
            state.clicks.record(point, now: MachClock.nowNanos())
            // Keep rendering entirely off the input path. Only an authorized,
            // balanced down/up pair can produce a ripple.
            if let overlay {
                Task { @MainActor [self] in
                    guard !aborted else { return }
                    overlay.click(at: point, status: targetLabel.map { "Clicking " + $0 } ?? "Clicking…")
                }
            }
            return true
        }
    }

    /// Positive Quartz wheel deltas scroll up, negative deltas scroll down.
    public func scroll(by pixels: Int, at point: CGPoint? = nil, expectedPID: pid_t? = nil,
                       expectedWindowID: CGWindowID? = nil, expectedWindowFrame: CGRect? = nil) throws {
        guard let dy = Int32(exactly: pixels) else { throw InputError.invalidTextOrScroll }
        try session.withLock { state in
            guard takeover.canPost, let source = state.source,
                  let wheel = CGEvent(scrollWheelEvent2Source: source, units: .pixel,
                                      wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0)
            else { throw InputError.sessionEnded }
            try authorize {
                guard let pointer = point ?? CGEvent(source: nil)?.location else {
                    throw InputGuardBlocked(reason: "Unknown scroll destination.")
                }
                try TopmostWindowGuard.verifyClick(at: pointer, expectedPID: expectedPID,
                                                   expectedWindowID: expectedWindowID,
                                                   expectedWindowFrame: expectedWindowFrame)
                if point != nil {
                    // Wheel events can follow the physical pointer even with
                    // an explicit location. Check again after hover effects.
                    try movePointer(to: pointer, source: source)
                    try TopmostWindowGuard.verifyClick(at: pointer, expectedPID: expectedPID,
                                                       expectedWindowID: expectedWindowID,
                                                       expectedWindowFrame: expectedWindowFrame)
                }
                wheel.location = pointer
            }
            guard takeover.canPost else { throw InputError.sessionEnded }
            state.dispatchedNs = MachClock.nowNanos()
            wheel.post(tap: .cghidEventTap)
            showIntent(dy > 0 ? "Scrolling up" : "Scrolling down")
        }
    }

    /// Avoid the pasteboard. Keep each UTF-16 surrogate pair in one event and
    /// check for takeover between batches, balancing every key down with an up.
    public func typeText(_ text: String, expectedPID: pid_t? = nil, expectedWindowID: CGWindowID? = nil) throws {
        guard text.utf8.count <= 4096, !text.isEmpty,
              text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
        else { throw InputError.invalidTextOrScroll }
        try session.withLock { state in
            guard let source = state.source else { throw InputError.sessionEnded }
            let destination = expectedPID ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
            var first = true
            for scalar in text.unicodeScalars {
                try authorize {
                    try TopmostWindowGuard.verifyKeyboard(expectedPID: destination, expectedWindowID: expectedWindowID)
                }
                guard takeover.canPost else { throw InputError.sessionEnded }
                let ch = Character(scalar)
                if let (vk, shifted) = Self.usKeyboardMapping(for: ch) {
                    guard let down = CGEvent(keyboardEventSource: source, virtualKey: vk, keyDown: true),
                          let up = CGEvent(keyboardEventSource: source, virtualKey: vk, keyDown: false)
                    else { throw InputError.sessionEnded }
                    if shifted {
                        down.flags = .maskShift
                        up.flags = .maskShift
                    }
                    if first { state.dispatchedNs = MachClock.nowNanos() }
                    down.post(tap: .cghidEventTap)
                    up.post(tap: .cghidEventTap)
                } else {
                    var u16 = Array(String(scalar).utf16)
                    guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                          let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
                    else { throw InputError.sessionEnded }
                    down.keyboardSetUnicodeString(stringLength: u16.count, unicodeString: &u16)
                    up.keyboardSetUnicodeString(stringLength: u16.count, unicodeString: &u16)
                    if first { state.dispatchedNs = MachClock.nowNanos() }
                    down.post(tap: .cghidEventTap)
                    up.post(tap: .cghidEventTap)
                }
                if first {
                    showIntent("Typing…")
                    first = false
                }
                usleep(1200)
            }
        }
    }

    private static func usKeyboardMapping(for ch: Character) -> (CGKeyCode, Bool)? {
        switch ch {
        case "a": return (0, false); case "A": return (0, true)
        case "s": return (1, false); case "S": return (1, true)
        case "d": return (2, false); case "D": return (2, true)
        case "f": return (3, false); case "F": return (3, true)
        case "h": return (4, false); case "H": return (4, true)
        case "g": return (5, false); case "G": return (5, true)
        case "z": return (6, false); case "Z": return (6, true)
        case "x": return (7, false); case "X": return (7, true)
        case "c": return (8, false); case "C": return (8, true)
        case "v": return (9, false); case "V": return (9, true)
        case "b": return (11, false); case "B": return (11, true)
        case "q": return (12, false); case "Q": return (12, true)
        case "w": return (13, false); case "W": return (13, true)
        case "e": return (14, false); case "E": return (14, true)
        case "r": return (15, false); case "R": return (15, true)
        case "y": return (16, false); case "Y": return (16, true)
        case "t": return (17, false); case "T": return (17, true)
        case "1": return (18, false); case "!": return (18, true)
        case "2": return (19, false); case "@": return (19, true)
        case "3": return (20, false); case "#": return (20, true)
        case "4": return (21, false); case "$": return (21, true)
        case "6": return (22, false); case "^": return (22, true)
        case "5": return (23, false); case "%": return (23, true)
        case "=": return (24, false); case "+": return (24, true)
        case "9": return (25, false); case "(": return (25, true)
        case "7": return (26, false); case "&": return (26, true)
        case "-": return (27, false); case "_": return (27, true)
        case "8": return (28, false); case "*": return (28, true)
        case "0": return (29, false); case ")": return (29, true)
        case "]": return (30, false); case "}": return (30, true)
        case "o": return (31, false); case "O": return (31, true)
        case "u": return (32, false); case "U": return (32, true)
        case "[": return (33, false); case "{": return (33, true)
        case "i": return (34, false); case "I": return (34, true)
        case "p": return (35, false); case "P": return (35, true)
        case "l": return (37, false); case "L": return (37, true)
        case "j": return (38, false); case "J": return (38, true)
        case "'": return (39, false); case "\"": return (39, true)
        case "k": return (40, false); case "K": return (40, true)
        case ";": return (41, false); case ":": return (41, true)
        case "\\": return (42, false); case "|": return (42, true)
        case ",": return (43, false); case "<": return (43, true)
        case "/": return (44, false); case "?": return (44, true)
        case "n": return (45, false); case "N": return (45, true)
        case "m": return (46, false); case "M": return (46, true)
        case ".": return (47, false); case ">": return (47, true)
        case " ": return (49, false)
        case "`": return (50, false); case "~": return (50, true)
        default: return nil
        }
    }

    public static func isValidShortcut(_ chord: String) -> Bool {
        (try? Shortcut(chord)) != nil
    }

    /// Uses macOS virtual key positions (US ANSI for letters, numbers and punctuation).
    public func shortcut(_ chord: String, expectedPID: pid_t? = nil, expectedWindowID: CGWindowID? = nil) throws {
        let shortcut = try Shortcut(chord)
        try session.withLock { state in
            guard takeover.canPost, let source = state.source else { throw InputError.sessionEnded }
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: shortcut.key, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: shortcut.key, keyDown: false)
            else { throw InputError.postAccess }
            down.flags = shortcut.flags
            up.flags = shortcut.flags
            try authorize {
                try TopmostWindowGuard.verifyKeyboard(expectedPID: expectedPID, expectedWindowID: expectedWindowID)
            }
            guard takeover.canPost else { throw InputError.sessionEnded }
            state.dispatchedNs = MachClock.nowNanos()
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            showIntent("Pressing " + chord)
        }
    }

    package func showIntent(_ message: String) {
        guard let overlay else { return }
        Task { @MainActor [self] in
            if !aborted { overlay.showStatus(message) }
        }
    }
}

// Intentional compound pointer gestures retain one serialization slot. The
// reaction loop does not allocate any of their state on a normal single click.
extension NativeInputController {
    private func movePointer(to point: CGPoint, source: CGEventSource) throws {
        guard let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved,
                                 mouseCursorPosition: point, mouseButton: .left) else { throw InputError.postAccess }
        takeover.expectMove(to: point)
        guard takeover.canPost else { throw InputError.sessionEnded }
        move.post(tap: .cghidEventTap)
    }

    private func verifyPointer(_ point: CGPoint, pid: pid_t, window: CGWindowID, frame: CGRect) throws {
        try authorize {
            guard window != kCGNullWindowID, frame.contains(point),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                throw InputGuardBlocked(reason: "Pointer gesture left the observed application or window.")
            }
            try TopmostWindowGuard.verifyClick(at: point, expectedPID: pid, expectedWindowID: window,
                                               expectedWindowFrame: frame)
        }
    }

    @discardableResult
    public func doubleClick(at point: CGPoint, expectedPID: pid_t, expectedWindowID: CGWindowID,
                            expectedWindowFrame: CGRect) throws -> Bool {
        try buttonGesture(at: point, button: .left, count: 2, pid: expectedPID, window: expectedWindowID,
                          frame: expectedWindowFrame)
    }

    @discardableResult
    public func rightClick(at point: CGPoint, expectedPID: pid_t, expectedWindowID: CGWindowID,
                           expectedWindowFrame: CGRect) throws -> Bool {
        try buttonGesture(at: point, button: .right, count: 1, pid: expectedPID, window: expectedWindowID,
                          frame: expectedWindowFrame)
    }

    private func buttonGesture(at point: CGPoint, button: CGMouseButton, count: Int, pid: pid_t,
                               window: CGWindowID, frame: CGRect) throws -> Bool {
        try session.withLock { state in
            guard takeover.canPost, let source = state.source,
                  state.clicks.allows(point, now: MachClock.nowNanos(), newCommand: true) else { return false }
            try verifyPointer(point, pid: pid, window: window, frame: frame)
            try movePointer(to: point, source: source)
            for index in 1...count {
                guard takeover.canPost else { return false }
                func event(_ type: CGEventType) -> CGEvent? {
                    let e = CGEvent(mouseEventSource: source, mouseType: type,
                                    mouseCursorPosition: point, mouseButton: button)
                    e?.setIntegerValueField(.mouseEventClickState, value: Int64(index))
                    return e
                }
                guard let down = event(button == .left ? .leftMouseDown : .rightMouseDown),
                      let up = event(button == .left ? .leftMouseUp : .rightMouseUp) else {
                    throw InputError.postAccess
                }
                // Hover and the first click can both expose a different target.
                try verifyPointer(point, pid: pid, window: window, frame: frame)
                guard takeover.canPost else { return false }
                if index == 1 { state.dispatchedNs = MachClock.nowNanos() }
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
                state.clicks.record(point, now: MachClock.nowNanos())
            }
            if let overlay {
                Task { @MainActor [self] in
                    if !aborted { overlay.click(at: point, status: count == 2 ? "Double-clicking…" : "Right-clicking…") }
                }
            }
            return true
        }
    }

    /// Pace the HID path on a dedicated worker so the main actor and takeover
    /// tap can cancel promptly. No motion events are queued ahead of time.
    @discardableResult
    public func drag(from start: CGPoint, to end: CGPoint, expectedPID: pid_t, expectedWindowID: CGWindowID,
                     expectedWindowFrame: CGRect) async throws -> Bool {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInteractive).async { [self] in
                    continuation.resume(with: Result {
                        try dragGesture(from: start, to: end, pid: expectedPID, window: expectedWindowID,
                                        frame: expectedWindowFrame)
                    })
                }
            }
        } onCancel: {
            self.abort()
        }
    }

    private func dragGesture(from start: CGPoint, to end: CGPoint, pid: pid_t, window: CGWindowID,
                             frame: CGRect) throws -> Bool {
        try session.withLock { state in
            guard takeover.canPost, let source = state.source, start != end else { return false }
            try verifyPointer(start, pid: pid, window: window, frame: frame)
            try verifyPointer(end, pid: pid, window: window, frame: frame)
            let dx = end.x - start.x, dy = end.y - start.y
            let ticks = Int(min(42, max(12, hypot(dx, dy) / 24)).rounded())
            func event(_ type: CGEventType, at point: CGPoint) throws -> CGEvent {
                guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point,
                                          mouseButton: .left) else { throw InputError.postAccess }
                event.setIntegerValueField(.mouseEventClickState, value: 1)
                event.setDoubleValueField(.mouseEventPressure, value: type == .leftMouseUp ? 0 : 1)
                return event
            }

            try movePointer(to: start, source: source)
            let down = try event(.leftMouseDown, at: start)
            let up = try event(.leftMouseUp, at: start)
            try verifyPointer(start, pid: pid, window: window, frame: frame)
            guard takeover.canPost else { return false }
            let dispatch = MachClock.nowNanos()
            state.dispatchedNs = dispatch
            down.post(tap: .cghidEventTap)
            // Always release at the last authorized position, never jump to
            // the proposed destination after cancellation or an occlusion.
            defer {
                up.timestamp = CGEventTimestamp(DispatchTime.now().uptimeNanoseconds)
                up.post(tap: .cghidEventTap)
            }
            showIntent("Dragging…")
            for tick in 1...ticks {
                guard takeover.canPost else { return false }
                let wait = Double(tick) / 120 - MachClock.elapsedMs(since: dispatch) / 1000
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                guard takeover.canPost else { return false }
                let t = CGFloat(tick) / CGFloat(ticks)
                let weight = t * t * (3 - 2 * t)
                let point = tick == ticks ? end : CGPoint(x: start.x + weight * dx, y: start.y + weight * dy)
                let move = try event(.leftMouseDragged, at: point)
                // Relative controls can consume deltas instead of positions.
                move.setIntegerValueField(.mouseEventDeltaX, value: Int64(point.x.rounded() - up.location.x.rounded()))
                move.setIntegerValueField(.mouseEventDeltaY, value: Int64(point.y.rounded() - up.location.y.rounded()))
                try verifyPointer(point, pid: pid, window: window, frame: frame)
                takeover.expectMove(to: point)
                guard takeover.canPost else { return false }
                up.location = point
                move.post(tap: .cghidEventTap)
                if let overlay, tick % 4 == 0 || tick == ticks {
                    Task { @MainActor [self] in
                        if !aborted { overlay.move(to: point, status: "Dragging…") }
                    }
                }
            }
            return true
        }
    }

    public static func installedApp(named name: String) async -> Bool {
        await ApplicationLookup.resolve(name) != nil
    }

    public func openApplication(named name: String, expectedPID: pid_t, expectedWindowID: CGWindowID?) async throws {
        guard takeover.canPost else { throw InputError.sessionEnded }
        guard let url = await ApplicationLookup.resolve(name) else { throw InputError.unknownApp }
        try Task.checkCancellation()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.addsToRecentItems = false
        configuration.promptsUserIfNeeded = false
        configuration.allowsRunningApplicationSubstitution = false

        // Recheck ownership after the asynchronous lookup. Only the dispatch
        // itself is serialized, never the launch completion or app startup.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            do {
                try session.withLock { state in
                    try authorize {
                        try TopmostWindowGuard.verifyKeyboard(expectedPID: expectedPID,
                                                              expectedWindowID: expectedWindowID)
                    }
                    try Task.checkCancellation()
                    guard takeover.canPost else { throw InputError.sessionEnded }
                    showIntent("Opening " + name)
                    state.dispatchedNs = MachClock.nowNanos()
                    NSWorkspace.shared.openApplication(at: url, configuration: configuration) { app, error in
                        if let error { continuation.resume(throwing: error) }
                        else if app?.activationPolicy == .regular { continuation.resume() }
                        else { continuation.resume(throwing: InputError.unknownApp) }
                    }
                }
            } catch { continuation.resume(throwing: error) }
        }
    }

    /// A foreground application's menus can extend outside its document window.
    /// Use only the live, revalidated AX node and never weaken the geometric
    /// guard to allow a synthetic click outside the captured document.
    package func pressMenuItem(_ element: AXUIElement, expectedPID: pid_t, expectedWindowID: CGWindowID?) throws {
        try session.withLock { state in
            guard takeover.canPost else { throw InputError.sessionEnded }
            try authorize {
                var owner: pid_t = 0
                guard AXUIElementGetPid(element, &owner) == .success, owner == expectedPID,
                      let values = DesktopStateEngine.read(element, [kAXRoleAttribute, kAXEnabledAttribute]),
                      let role = values[0] as? String, role == kAXMenuBarItemRole || role == kAXMenuItemRole,
                      values[1] as? Bool == true else {
                    throw InputGuardBlocked(reason: "The observed menu item is no longer available.")
                }
                try TopmostWindowGuard.verifyKeyboard(expectedPID: expectedPID, expectedWindowID: expectedWindowID)
            }
            guard takeover.canPost else { throw InputError.sessionEnded }
            state.dispatchedNs = MachClock.nowNanos()
            guard AXUIElementPerformAction(element, kAXPressAction as CFString) == .success else {
                throw InputError.menuPress
            }
            showIntent("Selecting menu item…")
        }
    }
}

private struct ClickGate {
    let minReclickMs: Int
    let threshold: CGFloat
    private(set) var last: (point: CGPoint, ns: UInt64)?
    var disappeared = false

    func allows(_ point: CGPoint, now: UInt64, newCommand: Bool = false) -> Bool {
        guard let last else { return true }
        if hypot(point.x - last.point.x, point.y - last.point.y) > threshold { return true }
        return (disappeared || newCommand) && (now &- last.ns) / 1_000_000 >= UInt64(minReclickMs)
    }

    mutating func record(_ point: CGPoint, now: UInt64) {
        last = (point, now)
        disappeared = false
    }
}

/// The thread owns this context for the entire lifetime of the C callback.
/// No event-tap callback acquires the controller's input serialization lock.
private final class TakeoverMonitor: Sendable {
    let tag = Int64.random(in: 1...Int64.max)
    let aborted = Atomic(false)
    private let active = Atomic(false)
    private let strictPointer = Atomic(false)
    private let loop = Mutex<CFRunLoop?>(nil)
    private let expected = Mutex<(point: CGPoint, ns: UInt64)?>(nil)
    private let exited = DispatchGroup()

    var canPost: Bool {
        active.load(ordering: .acquiring) && !aborted.load(ordering: .acquiring)
    }

    func expectMove(to point: CGPoint) {
        expected.withLock { $0 = (point, MachClock.nowNanos()) }
    }

    func start(stopOnMouseActivity: Bool) throws {
        strictPointer.store(stopOnMouseActivity, ordering: .releasing)
        let ready = DispatchSemaphore(value: 0)
        exited.enter()
        let thread = Thread { [self] in
            defer { exited.leave() }
            listen(ready: ready)
        }
        thread.name = "Mach user takeover"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        guard canPost else {
            stop()
            throw InputError.listenAccess
        }
    }

    func disable() {
        active.store(false, ordering: .releasing)
    }

    func stop() {
        disable()
        loop.withLock { runLoop in
            guard let runLoop else { return }
            // Also works if stop races the thread's first CFRunLoopRun.
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) {
                CFRunLoopStop(CFRunLoopGetCurrent())
            }
            CFRunLoopWakeUp(runLoop)
        }
        exited.wait()
    }

    private func listen(ready: DispatchSemaphore) {
        let current = CFRunLoopGetCurrent()!
        var taps: [CFMachPort] = []
        defer {
            if active.exchange(false, ordering: .acquiringAndReleasing) {
                aborted.store(true, ordering: .releasing) // unexpected run loop exit
            }
            for tap in taps { CFMachPortInvalidate(tap) }
            loop.withLock { $0 = nil }
        }

        // Quartz can silently remove key events from a mixed mask when access
        // is denied. Separate taps make that a startup failure.
        var pointer: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        if strictPointer.load(ordering: .acquiring) {
            pointer += [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        }
        let masks: [[CGEventType]] = [[.keyDown], pointer]
        for types in masks {
            let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
            guard let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                eventsOfInterest: mask, callback: { _, type, event, info in
                    if let info {
                        let monitor = Unmanaged<TakeoverMonitor>.fromOpaque(info).takeUnretainedValue()
                        monitor.observe(type, event)
                    }
                    return Unmanaged.passUnretained(event)
                }, userInfo: Unmanaged.passUnretained(self).toOpaque()
            ), let source = CFMachPortCreateRunLoopSource(nil, tap, 0),
               CGEvent.tapIsEnabled(tap: tap) else {
                ready.signal()
                return
            }
            taps.append(tap)
            CFRunLoopAddSource(current, source, .defaultMode)
        }
        if let cursor = CGEvent(source: nil)?.location { expected.withLock { $0 = (cursor, 0) } }
        loop.withLock { $0 = current }
        active.store(true, ordering: .releasing)
        ready.signal()
        CFRunLoopRun()
    }

    func observe(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            aborted.store(true, ordering: .releasing)
            return
        }
        guard event.getIntegerValueField(.eventSourceUserData) != tag else { return }
        if type == .keyDown {
            let key = event.getIntegerValueField(.keyboardEventKeycode)
            guard key == kVK_Escape ||
                (key == kVK_ANSI_Period && event.flags.contains([.maskCommand, .maskShift])) else { return }
        } else if !strictPointer.load(ordering: .acquiring) {
            // Allow one millisecond for pointer relocation. Keys have no grace period.
            guard let anchor = expected.withLock({ $0 }),
                  MachClock.nowNanos() &- anchor.ns >= 1_000_000 else { return }
            let point = event.location
            guard hypot(point.x - anchor.point.x, point.y - anchor.point.y) > 60 else { return }
        }
        aborted.store(true, ordering: .releasing)
    }
}

private struct Shortcut {
    let key: CGKeyCode
    var flags: CGEventFlags = []

    init(_ chord: String) throws {
        let parts = chord.uppercased().components(separatedBy: "+").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard let name = parts.last, let code = Self.codes[name] else { throw InputError.invalidChord }
        key = CGKeyCode(code)
        for modifier in parts.dropLast() {
            let flag: CGEventFlags
            switch modifier {
            case "CMD", "COMMAND": flag = .maskCommand
            case "CTRL", "CONTROL": flag = .maskControl
            case "ALT", "OPTION", "OPT": flag = .maskAlternate
            case "SHIFT": flag = .maskShift
            default: throw InputError.invalidChord
            }
            guard flags.insert(flag).inserted else { throw InputError.invalidChord }
        }
    }

    private static let codes: [String: Int] = [
        "A": kVK_ANSI_A, "B": kVK_ANSI_B, "C": kVK_ANSI_C, "D": kVK_ANSI_D, "E": kVK_ANSI_E,
        "F": kVK_ANSI_F, "G": kVK_ANSI_G, "H": kVK_ANSI_H, "I": kVK_ANSI_I, "J": kVK_ANSI_J,
        "K": kVK_ANSI_K, "L": kVK_ANSI_L, "M": kVK_ANSI_M, "N": kVK_ANSI_N, "O": kVK_ANSI_O,
        "P": kVK_ANSI_P, "Q": kVK_ANSI_Q, "R": kVK_ANSI_R, "S": kVK_ANSI_S, "T": kVK_ANSI_T,
        "U": kVK_ANSI_U, "V": kVK_ANSI_V, "W": kVK_ANSI_W, "X": kVK_ANSI_X, "Y": kVK_ANSI_Y,
        "Z": kVK_ANSI_Z, "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
        "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8,
        "9": kVK_ANSI_9, ".": kVK_ANSI_Period, ",": kVK_ANSI_Comma, "/": kVK_ANSI_Slash,
        "\\": kVK_ANSI_Backslash, "`": kVK_ANSI_Grave, "'": kVK_ANSI_Quote, ";": kVK_ANSI_Semicolon,
        "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
        "TAB": kVK_Tab, "ENTER": kVK_Return, "RETURN": kVK_Return, "ESC": kVK_Escape,
        "ESCAPE": kVK_Escape, "SPACE": kVK_Space, "DELETE": kVK_Delete, "BACKSPACE": kVK_Delete,
        "UP": kVK_UpArrow, "DOWN": kVK_DownArrow, "LEFT": kVK_LeftArrow, "RIGHT": kVK_RightArrow,
        "HOME": kVK_Home, "END": kVK_End, "PAGEUP": kVK_PageUp, "PAGEDOWN": kVK_PageDown,
        "F1": kVK_F1, "F2": kVK_F2, "F3": kVK_F3, "F4": kVK_F4, "F5": kVK_F5, "F6": kVK_F6,
        "F7": kVK_F7, "F8": kVK_F8, "F9": kVK_F9, "F10": kVK_F10, "F11": kVK_F11, "F12": kVK_F12
    ]
}

private enum InputError: LocalizedError {
    case postAccess, listenAccess, sessionEnded, invalidChord, invalidTextOrScroll, menuPress, unknownApp

    var errorDescription: String? {
        switch self {
        case .postAccess: return "Cannot post input. Check Accessibility permission."
        case .listenAccess: return "Cannot monitor takeover. Check Input Monitoring and Accessibility permissions."
        case .sessionEnded: return "Input session is inactive or has been aborted."
        case .menuPress: return "The application did not confirm the menu action."
        case .unknownApp: return "Expected one installed desktop application matching that name."
        case .invalidTextOrScroll: return "Invalid text or scroll distance."
        case .invalidChord: return "Unknown shortcut. Use a chord such as CMD+S."
        }
    }
}
