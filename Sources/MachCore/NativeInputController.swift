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
    private static let securityAuthOwners: Set<String> = [
        "CoreServicesUIAgent", "SecurityAgent",
        "authorizationhost", "LocalAuthenticationRemoteService",
        "AuthenticationServicesAgent", "loginwindow", "SecurityAgentHelper"
    ]
    private static let protectedOwners: Set<String> = securityAuthOwners.union([
        "UserNotificationCenter", "SystemUIServer"
    ])

    private static func snapshot() throws -> [NSDictionary] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [NSDictionary], !list.isEmpty else {
            throw InputGuardBlocked(reason: "Cannot determine visible window ownership.")
        }
        return list
    }

    private static func isIgnorableSystemOverlay(owner: String, layer: Int, bounds: CGRect?) -> Bool {
        if layer >= 500 && !securityAuthOwners.contains(owner) { return true }
        if layer >= 20 {
            if owner == "Window Server" || owner == "WindowServer" || owner == "ControlCenter" { return true }
            if owner == "CursorUIViewService" || owner == "TextInputMenuAgent" || owner == "OSDUIHelper" { return true }
            if layer == 24 && (owner == "Screenshot" || owner == "screencaptureui") { return true }
            if layer == 20 && owner == "Dock" { return true }
            if owner == "SystemUIServer", (24...25).contains(layer),
               let bounds, bounds.height <= 60 { return true }
        }
        return false
    }

    private static func sameFrame(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 2.0) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance &&
        abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }

    /// Thread-safe Quartz z-order hit test (safe off @MainActor).
    package static func topmostWindowID(at point: CGPoint, in windows: [NSDictionary]? = nil,
                                        excludingOwnPID: Bool = true) -> CGWindowID? {
        let list: [NSDictionary]
        if let windows {
            list = windows
        } else {
            list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                              kCGNullWindowID) as? [NSDictionary] ?? []
        }
        let ownPID = getpid()
        for row in list {
            guard let layer = row[kCGWindowLayer] as? Int, layer >= 0,
                  let pid = row[kCGWindowOwnerPID] as? pid_t else { continue }
            if excludingOwnPID && pid == ownPID { continue }
            guard (row[kCGWindowAlpha] as? Double ?? 1) > 0.01,
                  let id = row[kCGWindowNumber] as? CGWindowID, id != kCGNullWindowID,
                  let dict = row[kCGWindowBounds] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict),
                  !bounds.isEmpty else { continue }
            let owner = row[kCGWindowOwnerName] as? String ?? ""
            if isIgnorableSystemOverlay(owner: owner, layer: layer, bounds: bounds) { continue }
            if bounds.contains(point) { return id }
        }
        return nil
    }

    /// In addition to the z-order scan, check actual topmost hit target. This
    /// rejects interactive regions of otherwise click-through system layers.
    public static func verifyClick(at point: CGPoint, expectedPID: pid_t? = nil,
                                   expectedWindowID: CGWindowID? = nil, expectedWindowFrame: CGRect? = nil) throws {
        guard point.x.isFinite, point.y.isFinite else {
            throw InputGuardBlocked(reason: "Click position is invalid.")
        }
        let windows = try snapshot()
        let receiver = topmostWindowID(at: point, in: windows)
        try validate(windows, at: point, receiver: receiver, expectedPID: expectedPID,
                     expectedWindowID: expectedWindowID, expectedWindowFrame: expectedWindowFrame)
    }

    /// Verify no protected macOS authentication or permission dialog is visible
    /// before launching another application via Launch Services.
    public static func verifyNoSystemDialog() throws {
        let windows = try snapshot()
        let ownPID = getpid()
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        for row in windows {
            guard let layer = row[kCGWindowLayer] as? Int, let pid = row[kCGWindowOwnerPID] as? pid_t else { continue }
            guard layer >= 0, pid != ownPID, (row[kCGWindowAlpha] as? Double ?? 1) > 0.01 else { continue }
            guard let owner = row[kCGWindowOwnerName] as? String, !owner.isEmpty else { continue }
            let bounds = (row[kCGWindowBounds] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
            if isIgnorableSystemOverlay(owner: owner, layer: layer, bounds: bounds) { continue }
            if owner == "UserNotificationCenter" {
                // Non-focused notification banners do not own input; only block if active/key.
                if pid == frontmostPID && layer > 0 {
                    throw InputGuardBlocked(reason: "A system dialog may own input.", occludingOwner: owner, occludingPID: pid)
                }
                continue
            }
            if protectedOwners.contains(owner) && layer > 0 {
                throw InputGuardBlocked(reason: "A system dialog may own input.", occludingOwner: owner, occludingPID: pid)
            }
        }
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
                let helper = NSRunningApplication(processIdentifier: focusedPID)
                let isOpenSaveXPC = helper?.bundleIdentifier == "com.apple.appkit.xpc.openAndSavePanelService"
                if !isOpenSaveXPC {
                    throw InputGuardBlocked(reason: "The focused element belongs to another process.",
                                            occludingOwner: helper?.localizedName,
                                            occludingPID: focusedPID)
                }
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
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var expectedBounds: CGRect?
        if let expectedWindowID {
            for row in windows {
                if (expectedPID == nil || row[kCGWindowOwnerPID] as? pid_t == expectedPID),
                   row[kCGWindowNumber] as? CGWindowID == expectedWindowID,
                   let dict = row[kCGWindowBounds] as? NSDictionary,
                   let rect = CGRect(dictionaryRepresentation: dict) {
                    expectedBounds = rect
                    break
                }
            }
        }
        let targetBounds = expectedWindowFrame ?? expectedBounds
        var recipient: (pid: pid_t, id: CGWindowID, owner: String, bounds: CGRect, layer: Int)?
        for row in windows {
            guard let layer = row[kCGWindowLayer] as? Int, let pid = row[kCGWindowOwnerPID] as? pid_t else {
                throw InputGuardBlocked(reason: "Incomplete window ownership metadata.")
            }
            guard layer >= 0, pid != ownPID, (row[kCGWindowAlpha] as? Double ?? 1) > 0.01 else { continue }
            guard let owner = row[kCGWindowOwnerName] as? String, !owner.isEmpty else {
                throw InputGuardBlocked(reason: "Window owner is unknown.", occludingPID: pid)
            }
            let rowBounds = (row[kCGWindowBounds] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
            // An independent hit test below still rejects a click if a menu,
            // the Dock itself or an interactive screenshot tool would take it.
            if isIgnorableSystemOverlay(owner: owner, layer: layer, bounds: rowBounds) { continue }

            // Non-focused UserNotificationCenter banners must not globally block apps.
            // Reject only if the banner intersects the click point or owns keyboard focus.
            if owner == "UserNotificationCenter" {
                if let point {
                    if rowBounds?.contains(point) == true {
                        throw InputGuardBlocked(reason: "A system dialog is at the target.",
                                                occludingOwner: owner, occludingPID: pid)
                    }
                    continue
                } else {
                    if pid == frontmostPID || expectedPID == pid {
                        throw InputGuardBlocked(reason: "A system dialog may own input.",
                                                occludingOwner: owner, occludingPID: pid)
                    }
                    continue
                }
            }

            let isSecurityAuth = securityAuthOwners.contains(owner) || owner == "SystemUIServer"
            if isSecurityAuth && (layer > 0 || point == nil) {
                throw InputGuardBlocked(reason: "A system dialog may own input.", occludingOwner: owner, occludingPID: pid)
            }

            if (3...19).contains(layer) {
                let foreign = expectedPID.map { $0 != pid } ?? (expectedWindowID == nil)
                if let point {
                    // Reject a foreign floating window on click only if it actually intersects point.
                    if foreign, rowBounds?.contains(point) == true {
                        throw InputGuardBlocked(reason: "A foreign floating or modal window is visible.",
                                                occludingOwner: owner, occludingPID: pid)
                    }
                } else if foreign {
                    // On keyboard input, reject foreign floating/modal windows only if they
                    // own focus or are a modal (layer >= 8) meaningfully overlapping the target.
                    let ownsFocus = pid == frontmostPID
                    let meaningfulOverlap: Bool
                    if layer >= 8, let bounds = rowBounds, let target = targetBounds {
                        let overlap = target.intersection(bounds)
                        let overlapArea = overlap.isEmpty ? 0 : overlap.width * overlap.height
                        let minArea = min(bounds.width * bounds.height * 0.25, target.width * target.height * 0.15)
                        meaningfulOverlap = overlapArea > 0 && overlapArea >= minArea
                    } else {
                        meaningfulOverlap = false
                    }
                    if ownsFocus || meaningfulOverlap {
                        throw InputGuardBlocked(reason: "A foreign floating or modal window is visible.",
                                                occludingOwner: owner, occludingPID: pid)
                    }
                }
            }

            guard recipient == nil else { continue }
            if point == nil && (pid != expectedPID || (layer != 0 && !(3...19).contains(layer))) { continue }
            guard let id = row[kCGWindowNumber] as? CGWindowID, let bounds = rowBounds else {
                throw InputGuardBlocked(reason: "Window geometry is unknown.", occludingOwner: owner, occludingPID: pid)
            }
            // Skip same-app untitled child overlays (macOS traffic-light chrome and in-window
            // popovers), same-app floating utility palettes (NSFloatingWindowLevel == 3, e.g.
            // TextEdit Fonts/Colors/Inspectors even when overlapping the document), and attached
            // macOS Save/Open/Export/Print sheets when verifying keyboard focus.
            if point == nil, pid == expectedPID, id != expectedWindowID, (0...7).contains(layer) {
                let title = row[kCGWindowName] as? String ?? ""
                if bounds.width <= 90 && bounds.height <= 32 { continue }
                if layer == 3 { continue }
                if let parent = expectedBounds {
                    if ["Save", "Open", "Export", "Print"].contains(title),
                       parent.insetBy(dx: -160, dy: -160).intersects(bounds) { continue }
                    if title.isEmpty,
                       bounds.width < parent.width && bounds.height < parent.height,
                       parent.insetBy(dx: -16, dy: -16).intersects(bounds) { continue }
                }
            }
            if let point, !bounds.contains(point) { continue }
            guard !isSecurityAuth else {
                throw InputGuardBlocked(reason: "A system dialog is at the target.", occludingOwner: owner, occludingPID: pid)
            }
            recipient = (pid, id, owner, bounds, layer)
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
        let recipientTitle = windows.first { ($0[kCGWindowNumber] as? CGWindowID) == recipient.id }?[kCGWindowName] as? String ?? ""
        let isStandardSheet = ["Save", "Open", "Export", "Print"].contains(recipientTitle)
        let refFrame = expectedWindowFrame ?? expectedBounds
        let isAttachedSheet: Bool
        if let expectedPID, recipient.pid == expectedPID, recipient.id != expectedWindowID {
            if isStandardSheet, let refFrame, refFrame.insetBy(dx: -160, dy: -160).intersects(recipient.bounds) {
                isAttachedSheet = true
            } else if recipient.layer > 0, (refFrame == nil || refFrame!.insetBy(dx: -160, dy: -160).intersects(recipient.bounds)) {
                isAttachedSheet = true
            } else if recipient.layer == 0, recipientTitle.isEmpty,
                      let refFrame,
                      recipient.bounds.width < refFrame.width && recipient.bounds.height < refFrame.height,
                      refFrame.insetBy(dx: -16, dy: -16).intersects(recipient.bounds) {
                isAttachedSheet = true
            } else {
                isAttachedSheet = false
            }
        } else {
            isAttachedSheet = false
        }
        guard (expectedPID == nil || recipient.pid == expectedPID),
              isAttachedSheet || (expectedWindowID == nil || recipient.id == expectedWindowID),
              isAttachedSheet || (expectedWindowFrame == nil || sameFrame(recipient.bounds, expectedWindowFrame!, tolerance: 2.0)) else {
            throw InputGuardBlocked(reason: "The destination window changed or is covered.",
                                    occludingOwner: recipient.owner, occludingPID: recipient.pid)
        }
    }
}

/// One automation session. Input is only enabled while both passive taps are live.
public final class NativeInputController: Sendable {
    // This private Quartz source is immutable after initialization and used
    // only by the single writer selected below.
    private final class Origin: @unchecked Sendable {
        let source: CGEventSource?
        init(_ tag: Int64) {
            source = CGEventSource(stateID: .privateState)
            source?.userData = tag
            source?.localEventsSuppressionInterval = 0
        }
    }

    @TaskLocal private static var current: InputLease?
    private let writing = Atomic(false)
    private let started = Mutex(false)
    private let clicks: Mutex<ClickGate>
    private let takeover: TakeoverMonitor
    private let origin: Origin
    private let overlay: SlipstreamCursorOverlay?
    private var fence: InputFence { takeover.fence }

    public init(minReclickMs: Int = 25, movementThreshold: CGFloat = 6,
                mouseMoveTakeoverPx: CGFloat = 14,
                overlay: SlipstreamCursorOverlay? = nil) {
        self.overlay = overlay
        let fence = InputFence(mouseMoveThreshold: mouseMoveTakeoverPx, post: { $0.post(tap: .cghidEventTap) }) { [weak overlay] in
            if let overlay { Task { @MainActor in overlay.hide() } }
        }
        takeover = TakeoverMonitor(fence)
        origin = Origin(fence.tag)
        clicks = Mutex(ClickGate(minReclickMs: max(0, minReclickMs), threshold: max(0, movementThreshold)))
    }

    deinit { stopMonitoring() }

    public var aborted: Bool { fence.aborted }
    package var yielded: Bool { fence.yielded }
    package var sessionEpoch: UInt64 { fence.sessionEpoch }
    public var lastClickPoint: CGPoint? { clicks.withLock { $0.last?.point } }
    public var lastClickNs: UInt64? { clicks.withLock { $0.last?.ns } }
    public var lastDispatchNs: UInt64? { fence.lastDispatchNs }

    /// Records a non-HID dispatch (e.g. TILE, MENU, FOCUS_WINDOW, OPEN_URL) in `lastDispatchNs`.
    public func touchDispatchTimestamp() { fence.touchDispatchTimestamp() }

    package func lease() -> InputLease { fence.lease() }
    package func valid(_ proposal: InputLease) -> Bool { fence.valid(proposal) }
    package func everDispatched(_ proposal: InputLease) -> Bool { fence.everDispatched(proposal) }

    package nonisolated(nonsending) func withLease<R>(_ lease: InputLease, _ operation: nonisolated(nonsending) () async throws -> R) async throws -> R {
        guard valid(lease) else { throw InputRevoked() }
        try lease.consume()
        defer { lease.finish() }
        return try await Self.$current.withValue(lease) { try await operation() }
    }

    package func withLease<R>(_ lease: InputLease, _ operation: () throws -> R) throws -> R {
        guard valid(lease) else { throw InputRevoked() }
        try lease.consume()
        defer { lease.finish() }
        return try Self.$current.withValue(lease, operation: operation)
    }

    // Reserve one writer without holding any lock across AX IPC, window
    // checks, or paced gestures. A waiting writer must submit a new action.
    private func withWriter<R>(_ explicit: InputLease? = nil, _ action: (InputLease) throws -> R) throws -> R {
        let ticket = explicit ?? Self.current ?? lease()
        guard !ticket.isFinished, valid(ticket), !writing.exchange(true, ordering: .acquiringAndReleasing) else { throw InputRevoked() }
        defer { writing.store(false, ordering: .releasing) }
        try Task.checkCancellation()
        return try action(ticket)
    }

    public func abort() { fence.interrupt(cancel: true) }
    package func pause() { fence.interrupt(cancel: false) }
    package func requestContinue() { fence.requestContinue() }

    @discardableResult
    package func resumeIfIdle(quietMs: Int = 1_500) -> Bool { fence.resumeIfIdle(quietMs: quietMs) }

    package func resumeWhenIdle(quietMs: Int = 1_500) async throws {
        while !resumeIfIdle(quietMs: quietMs) {
            if aborted { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    package func setComposer(frames: [CGRect], keyboardFocused: Bool) {
        let height = CGDisplayBounds(CGMainDisplayID()).height
        let event = NSApp?.currentEvent
        let submitKey = event.flatMap { event -> Int64? in
            guard event.type == .keyDown, event.window != nil,
                  event.keyCode == kVK_Return || event.keyCode == kVK_ANSI_KeypadEnter,
                  CGEventSource.keyState(.hidSystemState, key: event.keyCode) else { return nil }
            return Int64(event.keyCode)
        }
        fence.setComposer(frames: frames.map {
            CGRect(x: $0.minX, y: height - $0.maxY, width: $0.width, height: $0.height)
        }, keyboardFocused: keyboardFocused, submitKey: submitKey)
    }

    /// All live sessions now monitor every pointer and keyboard event.
    public func startMonitoring(stopOnMouseActivity _: Bool = true) throws {
        try started.withLock { started in
            guard !aborted, !started else { throw InputError.sessionEnded }
            guard CGPreflightPostEventAccess(), origin.source != nil else { throw InputError.postAccess }
            try takeover.start()
            started = true
        }
    }

    public func stopMonitoring() {
        started.withLock { started in
            guard started else { return }
            takeover.stop()
            started = false
        }
    }

    public func noteDisappearance() {
        clicks.withLock { $0.disappeared = true }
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
        try withWriter { lease in
            guard takeover.canPost, point.x.isFinite, point.y.isFinite,
                  let source = origin.source else { return false }
            guard clicks.withLock({ $0.allows(point, now: MachClock.nowNanos(), newCommand: newCommand) }) else {
                FileHandle.standardError.write(Data("mach-agent info: ClickGate suppressed rapid re-click at (\(Int(point.x)), \(Int(point.y))).\n".utf8))
                return false
            }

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
            try fence.send(move, under: lease)
            try fence.send(down, under: lease, release: up)
            fence.release(lease)
            clicks.withLock { $0.record(point, now: MachClock.nowNanos()) }
            // Keep rendering entirely off the input path. Only an authorized,
            // balanced down/up pair can produce a ripple.
            if let overlay {
                Task { @MainActor [self] in
                    guard valid(lease) else { return }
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
        try withWriter { lease in
            guard takeover.canPost, let source = origin.source,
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
                    try movePointer(to: pointer, source: source, lease: lease)
                    try TopmostWindowGuard.verifyClick(at: pointer, expectedPID: expectedPID,
                                                       expectedWindowID: expectedWindowID,
                                                       expectedWindowFrame: expectedWindowFrame)
                }
                wheel.location = pointer
            }
            guard takeover.canPost else { throw InputError.sessionEnded }
            try fence.send(wheel, under: lease)
            showIntent(dy > 0 ? "Scrolling up" : "Scrolling down", under: lease)
        }
    }

    /// Avoid the pasteboard. Keep each UTF-16 surrogate pair in one event and
    /// check for takeover between batches, balancing every key down with an up.
    public func typeText(_ text: String, expectedPID: pid_t? = nil, expectedWindowID: CGWindowID? = nil) throws {
        guard text.utf8.count <= 4096, !text.isEmpty,
              text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
        else { throw InputError.invalidTextOrScroll }
        try withWriter { lease in
            guard let source = origin.source else { throw InputError.sessionEnded }
            let destination = expectedPID ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
            try authorize {
                try TopmostWindowGuard.verifyKeyboard(expectedPID: destination, expectedWindowID: expectedWindowID)
            }
            var first = true
            var index = 0
            for scalar in text.unicodeScalars {
                guard takeover.canPost else { throw InputError.sessionEnded }
                if let destination, NSWorkspace.shared.frontmostApplication?.processIdentifier != destination {
                    throw InputGuardBlocked(reason: "The active application changed during typing.")
                }
                if index > 0 && index % 8 == 0 {
                    try authorize { try TopmostWindowGuard.verifyNoSystemDialog() }
                }
                index += 1
                let ch = Character(scalar)
                let vk = Self.usKeyboardMapping(for: ch)?.0 ?? 0
                var u16 = Array(String(scalar).utf16)
                guard let down = CGEvent(keyboardEventSource: source, virtualKey: vk, keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: vk, keyDown: false)
                else { throw InputError.sessionEnded }
                // Always clear modifier/CapsLock flags and inject exact Unicode scalars so
                // CapsLock state or non-US keyboard layouts can never alter case or characters.
                down.flags = []
                up.flags = []
                down.keyboardSetUnicodeString(stringLength: u16.count, unicodeString: &u16)
                up.keyboardSetUnicodeString(stringLength: u16.count, unicodeString: &u16)
                try fence.send(down, under: lease, release: up)
                fence.release(lease)
                if first {
                    showIntent("Typing…", under: lease)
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
        try withWriter { lease in
            guard takeover.canPost, let source = origin.source else { throw InputError.sessionEnded }
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: shortcut.key, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: shortcut.key, keyDown: false)
            else { throw InputError.postAccess }
            down.flags = shortcut.flags
            up.flags = []
            try authorize {
                try TopmostWindowGuard.verifyKeyboard(expectedPID: expectedPID, expectedWindowID: expectedWindowID)
            }
            guard takeover.canPost else { throw InputError.sessionEnded }
            var postedFlags = false
            if !shortcut.flags.isEmpty {
                let modKey = shortcut.primaryModifierKey
                guard let flagsDown = CGEvent(keyboardEventSource: source, virtualKey: modKey, keyDown: true),
                      let flagsUp = CGEvent(keyboardEventSource: source, virtualKey: modKey, keyDown: false)
                else { throw InputError.postAccess }
                flagsDown.type = .flagsChanged
                flagsDown.flags = shortcut.flags
                flagsUp.type = .flagsChanged
                flagsUp.flags = []
                try fence.send(flagsDown, under: lease, release: flagsUp)
                postedFlags = true
                usleep(4_000)
            }
            defer {
                if postedFlags { fence.release(lease) }
            }
            try fence.send(down, under: lease, release: up)
            usleep(12_000)
            fence.release(lease)
            showIntent("Pressing " + chord, under: lease)
        }
    }

    @MainActor
    package func previewIntent(at point: CGPoint, under proposal: InputLease) {
        guard valid(proposal) else { return }
        overlay?.move(to: point)
    }

    package func showIntent(_ message: String, under proposal: InputLease? = nil) {
        guard let overlay else { return }
        let lease = proposal ?? Self.current ?? lease()
        Task { @MainActor [self] in
            if valid(lease) { overlay.showStatus(message) }
        }
    }
}

// Intentional compound pointer gestures retain one serialization slot. The
// reaction loop does not allocate any of their state on a normal single click.
extension NativeInputController {
    private func movePointer(to point: CGPoint, source: CGEventSource, lease: InputLease) throws {
        guard let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved,
                                 mouseCursorPosition: point, mouseButton: .left) else { throw InputError.postAccess }
        guard takeover.canPost else { throw InputError.sessionEnded }
        try fence.send(move, under: lease)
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
        try withWriter { lease in
            guard takeover.canPost, let source = origin.source else { return false }
            guard clicks.withLock({ $0.allows(point, now: MachClock.nowNanos(), newCommand: true) }) else {
                FileHandle.standardError.write(Data("mach-agent info: ClickGate suppressed rapid compound click at (\(Int(point.x)), \(Int(point.y))).\n".utf8))
                return false
            }
            try verifyPointer(point, pid: pid, window: window, frame: frame)
            try movePointer(to: point, source: source, lease: lease)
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
                try fence.send(down, under: lease, release: up)
                fence.release(lease)
                clicks.withLock { $0.record(point, now: MachClock.nowNanos()) }
            }
            if let overlay {
                Task { @MainActor [self] in
                    if valid(lease) { overlay.click(at: point, status: count == 2 ? "Double-clicking…" : "Right-clicking…") }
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
        let proposal = Self.current ?? lease()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInteractive).async { [self] in
                    continuation.resume(with: Result {
                        try dragGesture(from: start, to: end, pid: expectedPID, window: expectedWindowID,
                                        frame: expectedWindowFrame, proposal: proposal)
                    })
                }
            }
        } onCancel: {
            if self.valid(proposal) { self.abort() }
        }
    }

    private func dragGesture(from start: CGPoint, to end: CGPoint, pid: pid_t, window: CGWindowID,
                             frame: CGRect, proposal: InputLease) throws -> Bool {
        try withWriter(proposal) { lease in
            guard takeover.canPost, let source = origin.source, start != end else { return false }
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

            try movePointer(to: start, source: source, lease: lease)
            let down = try event(.leftMouseDown, at: start)
            let up = try event(.leftMouseUp, at: start)
            try verifyPointer(start, pid: pid, window: window, frame: frame)
            guard takeover.canPost else { return false }
            let dispatch = MachClock.nowNanos()
            try fence.send(down, under: lease, release: up)
            defer { fence.release(lease) }
            showIntent("Dragging…", under: lease)
            for tick in 1...ticks {
                guard takeover.canPost, valid(lease) else { return false }
                let wait = Double(tick) / 120 - MachClock.elapsedMs(since: dispatch) / 1000
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                guard takeover.canPost, valid(lease) else { return false }
                let t = CGFloat(tick) / CGFloat(ticks)
                let weight = t * t * (3 - 2 * t)
                let point = tick == ticks ? end : CGPoint(x: start.x + weight * dx, y: start.y + weight * dy)
                let move = try event(.leftMouseDragged, at: point)
                try fence.send(move, under: lease)
                if let overlay, tick % 4 == 0 || tick == ticks {
                    Task { @MainActor [self] in
                        if valid(lease) { overlay.move(to: point, status: "Dragging…") }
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
        let proposal = Self.current ?? lease()
        guard let url = await ApplicationLookup.resolve(name) else { throw InputError.unknownApp }
        try Task.checkCancellation()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.addsToRecentItems = false
        configuration.promptsUserIfNeeded = false
        configuration.allowsRunningApplicationSubstitution = false

        // Recheck ownership after the asynchronous lookup. Only the dispatch
        // itself is serialized, never the launch completion or app startup.
        final class LaunchGate: Sendable {
            private let pending = Mutex<CheckedContinuation<Void, Error>?>(nil)

            func arm(_ continuation: CheckedContinuation<Void, Error>) {
                pending.withLock { $0 = continuation }
            }

            func finish(_ result: Result<Void, Error>) {
                let continuation = pending.withLock { box -> CheckedContinuation<Void, Error>? in
                    defer { box = nil }
                    return box
                }
                continuation?.resume(with: result)
            }
        }
        let gate = LaunchGate()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                gate.arm(continuation)
                if Task.isCancelled {
                    gate.finish(.failure(CancellationError()))
                    return
                }
                do {
                    try withWriter(proposal) { lease in
                        try authorize {
                            // Launching an app via NSWorkspace does not send keyboard or click
                            // events to the previous window; only ensure no system/auth dialog is active.
                            try TopmostWindowGuard.verifyNoSystemDialog()
                        }
                        try Task.checkCancellation()
                        guard takeover.canPost else { throw InputError.sessionEnded }
                        showIntent("Opening " + name, under: lease)
                        try fence.acceptNative(lease)
                        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { app, error in
                            if let error {
                                gate.finish(.failure(error))
                            } else if app != nil {
                                // Accept .regular or transitioning cold-launch activation policies.
                                gate.finish(.success(()))
                            } else {
                                gate.finish(.failure(InputError.unknownApp))
                            }
                        }
                    }
                } catch { gate.finish(.failure(error)) }
            }
        } onCancel: {
            gate.finish(.failure(CancellationError()))
        }
    }

    /// A foreground application's menus can extend outside its document window.
    /// Use only the live, revalidated AX node and never weaken the geometric
    /// guard to allow a synthetic click outside the captured document.
    package func pressMenuItem(_ element: AXUIElement, expectedPID: pid_t, expectedWindowID: CGWindowID?) throws {
        try withWriter { lease in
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
            try fence.acceptNative(lease)
            guard AXUIElementPerformAction(element, kAXPressAction as CFString) == .success else {
                throw InputError.menuPress
            }
            showIntent("Selecting menu item…", under: lease)
        }
    }
}

extension NativeInputController {
    /// The caller has already resolved an observation ID or a fresh hit test.
    /// Reconfirm its owner, window, and editability before native dispatch.
    private func nativeRole(_ element: AXUIElement, pid: pid_t, window: CGWindowID?) throws -> String {
        guard takeover.canPost else { throw InputError.sessionEnded }
        var owner: pid_t = 0
        let keys = [kAXRoleAttribute, kAXSubroleAttribute, kAXEnabledAttribute, kAXHiddenAttribute,
                    "AXProtectedContent", kAXWindowAttribute]
        guard AXUIElementGetPid(element, &owner) == .success, owner == pid,
              let fields = DesktopStateEngine.read(element, keys),
              let role = fields[0] as? String, fields[2] as? Bool != false, fields[3] as? Bool != true,
              fields[4] as? Bool != true, role != kAXSecureTextFieldSubrole,
              fields[1] as? String != kAXSecureTextFieldSubrole else {
            throw InputGuardBlocked(reason: "The native target is stale, disabled or protected.")
        }
        if window != nil, CFGetTypeID(fields[5]) == AXUIElementGetTypeID() {
            guard let focused = DesktopStateEngine.focusedWindow(pid), CFEqual(focused, fields[5]) else {
                throw InputGuardBlocked(reason: "The native control belongs to a different window.")
            }
        }
        try authorize { try TopmostWindowGuard.verifyKeyboard(expectedPID: pid, expectedWindowID: window) }
        return role
    }

    /// An unsupported action may fall back to guarded pointer input. An IPC
    /// timeout has an unknown outcome and must not cause a duplicate press.
    package static func acceptedAX(_ result: AXError) throws -> Bool {
        switch result {
        case .success: return true
        case .actionUnsupported, .attributeUnsupported, .notImplemented: return false
        default: throw InputGuardBlocked(reason: "The native control did not confirm the action.")
        }
    }

    package func pressAX(_ element: AXUIElement, expectedPID: pid_t, expectedWindowID: CGWindowID?) throws -> Bool {
        try withWriter { lease in
            let role = try nativeRole(element, pid: expectedPID, window: expectedWindowID)
            guard DesktopStateEngine.roles.contains(role) else { return false }
            var names: CFArray?
            if AXUIElementCopyActionNames(element, &names) == .success,
               (names as? [String])?.contains(kAXPressAction) == true {
                try fence.acceptNative(lease)
                let accepted = try Self.acceptedAX(AXUIElementPerformAction(element, kAXPressAction as CFString))
                if accepted { showIntent("Activating control…", under: lease) }
                return accepted
            }
            // Editable fields frequently expose focus instead of AXPress.
            guard [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, kAXSearchFieldSubrole].contains(role)
            else { return false }
            var writable = DarwinBoolean(false)
            let focus = kAXFocusedAttribute as CFString
            guard AXUIElementIsAttributeSettable(element, focus, &writable) == .success, writable.boolValue
            else { return false }
            try fence.acceptNative(lease)
            guard try Self.acceptedAX(AXUIElementSetAttributeValue(element, focus, kCFBooleanTrue)) else { return false }
            return DesktopStateEngine.read(element, [kAXFocusedAttribute])?.first as? Bool == true
        }
    }

    /// Some controls forbid AXValue writes but support selecting text. Scope
    /// selection to this field, and verify the complete old value and range
    /// before falling back to keyboard input. Never synthesize Select All.
    package func selectForReplacement(_ element: AXUIElement, previous: String,
                                      expectedPID: pid_t, expectedWindowID: CGWindowID) throws -> Bool {
        try withWriter { lease in
            let role = try nativeRole(element, pid: expectedPID, window: expectedWindowID)
            guard [kAXTextFieldRole, kAXSearchFieldSubrole, kAXComboBoxRole].contains(role) else { return false }
            let key = kAXSelectedTextRangeAttribute as CFString
            var writable = DarwinBoolean(false)
            var range = CFRange(location: 0, length: previous.utf16.count)
            guard AXUIElementIsAttributeSettable(element, key, &writable) == .success, writable.boolValue,
                  let value = AXValueCreate(.cfRange, &range),
                  let current = DesktopStateEngine.read(element, [kAXValueAttribute, kAXFocusedAttribute]),
                  current[0] as? String == previous, current[1] as? Bool == true else { return false }
            try fence.acceptNative(lease)
            guard AXUIElementSetAttributeValue(element, key, value) == .success,
                  let check = DesktopStateEngine.read(element, [kAXValueAttribute, kAXFocusedAttribute,
                                                                 kAXSelectedTextRangeAttribute]),
                  check[0] as? String == previous, check[1] as? Bool == true,
                  CFGetTypeID(check[2]) == AXValueGetTypeID() else { return false }
            var live = CFRange()
            return AXValueGetValue(check[2] as! AXValue, .cfRange, &live) &&
                live.location == 0 && live.length == range.length
        }
    }

    package func setAXValue(_ value: String, on element: AXUIElement, expectedPID: pid_t,
                            expectedWindowID: CGWindowID?, replace: Bool = false,
                            expectedOldValue: String? = nil) throws -> Bool {
        try withWriter { lease in
            let role = try nativeRole(element, pid: expectedPID, window: expectedWindowID)
            let key = kAXValueAttribute as CFString
            var writable = DarwinBoolean(false)
            guard AXUIElementIsAttributeSettable(element, key, &writable) == .success, writable.boolValue,
                  let fields = DesktopStateEngine.read(element, [kAXValueAttribute, kAXMinValueAttribute,
                                                                 kAXMaxValueAttribute, kAXFocusedAttribute]),
                  replace || fields[3] as? Bool == true,
                  let old = fields[0] as? String ?? (fields[0] as? NSNumber)?.stringValue else { return false }
            guard let edit = try AXValueEdit.prepare(value, role: role, old: old, replace: replace,
                                                     expectedOldValue: expectedOldValue,
                                                     minimum: (fields[1] as? NSNumber)?.doubleValue,
                                                     maximum: (fields[2] as? NSNumber)?.doubleValue) else { return false }
            let payload = edit.payload
            try fence.acceptNative(lease)
            guard try Self.acceptedAX(AXUIElementSetAttributeValue(element, key, payload)) else { return false }
            guard let receipt = DesktopStateEngine.read(element, [kAXValueAttribute])?.first else {
                return false
            }
            if edit.matches(receipt) {
                showIntent("Updating value…", under: lease)
                return true
            }
            // Fall back cleanly to keyboard typing when readback differs (e.g. formatted fields).
            return false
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
    let fence: InputFence
    private let active = Atomic(false)
    private let loop = Mutex<CFRunLoop?>(nil)
    private let activeTaps = Mutex<[CFMachPort]>([])
    private let exited = DispatchGroup()

    init(_ fence: InputFence) { self.fence = fence }

    var canPost: Bool { active.load(ordering: .acquiring) && fence.running }

    fileprivate func reenableTaps() {
        let ports = activeTaps.withLock { $0 }
        for port in ports {
            CGEvent.tapEnable(tap: port, enable: true)
        }
    }

    func start() throws {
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
        guard active.load(ordering: .acquiring) else {
            stop()
            throw InputError.listenAccess
        }
    }

    func stop() {
        active.store(false, ordering: .releasing)
        fence.interrupt(cancel: true)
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
                fence.interrupt(cancel: true) // unexpected run loop exit
            }
            activeTaps.withLock { $0.removeAll() }
            for tap in taps { CFMachPortInvalidate(tap) }
            loop.withLock { $0 = nil }
        }

        // Quartz can silently remove key events from a mixed mask when access
        // is denied. Separate taps make that a startup failure.
        let masks: [[CGEventType]] = [
            [.keyDown, .keyUp, .flagsChanged],
            [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
             .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp, .rightMouseUp, .otherMouseUp, .scrollWheel]
        ]
        for types in masks {
            let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
            guard let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                eventsOfInterest: mask, callback: { _, type, event, info in
                    if let info {
                        let monitor = Unmanaged<TakeoverMonitor>.fromOpaque(info).takeUnretainedValue()
                        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                            monitor.reenableTaps()
                        }
                        monitor.fence.observe(type, event)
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
        activeTaps.withLock { $0 = taps }
        loop.withLock { $0 = current }
        active.store(true, ordering: .releasing)
        ready.signal()
        CFRunLoopRun()
    }

}

private struct Shortcut {
    let key: CGKeyCode
    var flags: CGEventFlags = []

    var primaryModifierKey: CGKeyCode {
        if flags.contains(.maskCommand) { return CGKeyCode(kVK_Command) }
        if flags.contains(.maskShift) { return CGKeyCode(kVK_Shift) }
        if flags.contains(.maskAlternate) { return CGKeyCode(kVK_Option) }
        if flags.contains(.maskControl) { return CGKeyCode(kVK_Control) }
        return CGKeyCode(kVK_Command)
    }

    init(_ chord: String) throws {
        let trimmed = chord.trimmingCharacters(in: .whitespaces).uppercased()
        guard !trimmed.isEmpty else { throw InputError.invalidChord }
        let parts: [String]
        if trimmed == "+" {
            parts = ["+"]
        } else if trimmed.hasSuffix("++") {
            let prefix = String(trimmed.dropLast(2))
            let mods = prefix.isEmpty ? [] : prefix.components(separatedBy: "+").map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            parts = mods + ["+"]
        } else {
            parts = trimmed.components(separatedBy: "+").map {
                $0.trimmingCharacters(in: .whitespaces)
            }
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
        "9": kVK_ANSI_9, ".": kVK_ANSI_Period, "PERIOD": kVK_ANSI_Period, "DOT": kVK_ANSI_Period,
        ",": kVK_ANSI_Comma, "COMMA": kVK_ANSI_Comma, "/": kVK_ANSI_Slash, "SLASH": kVK_ANSI_Slash,
        "\\": kVK_ANSI_Backslash, "BACKSLASH": kVK_ANSI_Backslash, "`": kVK_ANSI_Grave, "'": kVK_ANSI_Quote,
        ";": kVK_ANSI_Semicolon, "SEMICOLON": kVK_ANSI_Semicolon,
        "-": kVK_ANSI_Minus, "MINUS": kVK_ANSI_Minus, "HYPHEN": kVK_ANSI_Minus,
        "=": kVK_ANSI_Equal, "EQUAL": kVK_ANSI_Equal, "EQUALS": kVK_ANSI_Equal,
        "+": kVK_ANSI_Equal, "PLUS": kVK_ANSI_Equal,
        "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
        "TAB": kVK_Tab, "ENTER": kVK_Return, "RETURN": kVK_Return, "ESC": kVK_Escape,
        "ESCAPE": kVK_Escape, "SPACE": kVK_Space, "DELETE": kVK_Delete, "BACKSPACE": kVK_Delete,
        "FORWARDDELETE": kVK_ForwardDelete, "FWDDELETE": kVK_ForwardDelete, "DEL": kVK_ForwardDelete,
        "UP": kVK_UpArrow, "ARROWUP": kVK_UpArrow,
        "DOWN": kVK_DownArrow, "ARROWDOWN": kVK_DownArrow,
        "LEFT": kVK_LeftArrow, "ARROWLEFT": kVK_LeftArrow,
        "RIGHT": kVK_RightArrow, "ARROWRIGHT": kVK_RightArrow,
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
