import AppKit
import MachCore
import MachShared

/// Read-only checks. No event source, taps or input events are created.
func checkInputGuard() throws {
    let app: pid_t = getpid() + 1, other = app + 1
    let bounds = CGRect(x: 10, y: 10, width: 500, height: 330)
    let point = CGPoint(x: 20, y: 20)
    let away = CGRect(x: 200, y: 200, width: 120, height: 80)
    func window(_ owner: String, _ pid: pid_t, _ id: CGWindowID, _ layer: Int,
                _ frame: CGRect = bounds, alpha: Double = 1) -> NSDictionary {
        [kCGWindowOwnerName: owner, kCGWindowOwnerPID: pid, kCGWindowNumber: id,
         kCGWindowLayer: layer, kCGWindowAlpha: alpha, kCGWindowBounds: frame.dictionaryRepresentation]
    }
    let target = window("Fixture", app, 10, 0)
    let overlays = [window("Mach", getpid(), 11, 3), window("Window Server", other, 12, 24),
                    window("screencaptureui", other, 13, 24), window("Screenshot", other, 14, 24),
                    window("ControlCenter", other, 15, 25), window("Dock", other, 16, 20),
                    window("Invisible", other, 17, 8, alpha: 0)]
    func click(_ windows: [NSDictionary], receiver: CGWindowID? = 10) throws {
        try TopmostWindowGuard.validate(windows, at: point, receiver: receiver, expectedPID: app,
                                        expectedWindowID: 10, expectedWindowFrame: bounds)
    }
    func key(_ windows: [NSDictionary]) throws {
        try TopmostWindowGuard.validate(windows, at: nil, receiver: nil, expectedPID: app, expectedWindowID: 10)
    }
    func rejected(_ name: String, owner: String? = nil, pid: pid_t? = nil, _ body: () throws -> Void) throws {
        do { try body() }
        catch let issue as InputGuardBlocked {
            guard !issue.reason.isEmpty, owner == nil || issue.occludingOwner == owner,
                  pid == nil || issue.occludingPID == pid else {
                throw AgentError("Unexpected input guard diagnosis for \(name).")
            }
            return
        }
        throw AgentError("Input guard did not block \(name).")
    }
    try click(overlays + [target])
    try key(overlays + [target])
    try TopmostWindowGuard.validate(overlays + [target], at: point, receiver: 10, expectedPID: nil,
                                    expectedWindowID: 10, expectedWindowFrame: bounds)
    try click([window("Other", other, 44, 0, away), target])
    try TopmostWindowGuard.validateFocus(pid: app, owner: "Fixture", expectedPID: app)
    try rejected("empty snapshot") { try click([]) }
    try rejected("absent hit test") { try click([target], receiver: nil) }
    try rejected("interactive menu", owner: "ControlCenter", pid: other) {
        try click(overlays + [target], receiver: 15)
    }
    try rejected("foreign process", owner: "Other", pid: other) {
        try click([window("Other", other, 33, 0), target], receiver: 33)
    }
    try rejected("geometry change") { try click([window("Fixture", app, 10, 0, bounds.offsetBy(dx: 5, dy: 0))]) }
    // Minor 1 pt WindowServer border shift within 2 pt tolerance is accepted.
    try click([window("Fixture", app, 10, 0, bounds.offsetBy(dx: 1, dy: 0))])
    let switched = [window("Fixture", app, 20, 0), target]
    try rejected("wrong window in correct app") { try click(switched, receiver: 20) }
    try rejected("incorrect keyboard window") { try key(switched) }
    // Same-app attached sheets/panels (layer 8) are allowed for TextEdit/Save sheet workflows.
    try key([window("Fixture", app, 99, 8), target])
    try rejected("missing keyboard owner") {
        try TopmostWindowGuard.validateFocus(pid: app, owner: nil, expectedPID: app)
    }
    try rejected("wrong foreground process", owner: "Other", pid: other) {
        try TopmostWindowGuard.validateFocus(pid: other, owner: "Other", expectedPID: app)
    }
    // Non-overlapping foreign floating panel away from the click target does not block.
    try click([window("Other", other, 31, 3, away), target])
    // Overlapping foreign floating panel covering the click point is still rejected.
    try rejected("overlapping foreign floating panel", owner: "Other", pid: other) {
        try click([window("Other", other, 31, 3, bounds), target])
    }
    // Foreign high-layer modal overlapping the target window blocks keyboard input.
    try rejected("foreign keyboard modal", owner: "Other", pid: other) {
        try key([window("Other", other, 31, 19, bounds), target])
    }
    // Non-overlapping UserNotificationCenter banner away from click target must not block Safari/apps.
    try click([window("UserNotificationCenter", other, 90, 8, away), target])
    try rejected("overlapping UserNotificationCenter banner", owner: "UserNotificationCenter", pid: other) {
        try click([window("UserNotificationCenter", other, 90, 8, bounds), target])
    }
    for owner in ["SecurityAgent", "CoreServicesUIAgent", "SystemUIServer"] {
        // A TCC / security auth panel outside the pointer still blocks strictly.
        let covered = [window(owner, other, 90, 8, away), target]
        try rejected("system dialog", owner: owner, pid: other) { try click(covered) }
        try rejected("keyboard theft", owner: owner, pid: other) { try key(covered) }
        try rejected("system alert in display mode", owner: owner, pid: other) {
            try TopmostWindowGuard.validate(covered, at: point, receiver: 10,
                                            expectedPID: nil, expectedWindowID: nil)
        }
        try rejected("protected process", owner: owner, pid: other) {
            try TopmostWindowGuard.validateFocus(pid: other, owner: owner, expectedPID: other)
        }
        try rejected("normal-layer system dialog", owner: owner, pid: other) {
            try click([window(owner, other, 90, 0), target], receiver: 90)
        }
    }

    // The real desktop may be locked, covered, permission restricted or have
    // no foreground document. Never dismiss anything or require user input.
    let display = CGDisplayBounds(CGMainDisplayID())
    let center = CGPoint(x: display.midX, y: display.midY)
    try rejected("live click to a nonexistent process") {
        try TopmostWindowGuard.verifyClick(at: center, expectedPID: -1)
    }
    try rejected("live shortcut to a nonexistent process") {
        try TopmostWindowGuard.verifyKeyboard(expectedPID: -1)
    }
    func measure(_ name: String, _ check: () throws -> Void) throws {
        do {
            try check()
            var samples: [Double] = []
            for _ in 0..<64 {
                let start = MachClock.nowNanos()
                try check()
                samples.append(MachClock.elapsedMs(since: start))
            }
            let stats = LatencyStats.compute(from: samples)
            print("Live \(name) guard ms p50=\(stats.medianMs) p95=\(stats.p95Ms) n=\(stats.count)")
        } catch let blocked as InputGuardBlocked {
            print("Live \(name) check refused on the current desktop. \(blocked.reason)")
        }
    }
    try measure("click") { try TopmostWindowGuard.verifyClick(at: center) }
    try measure("keyboard") { try TopmostWindowGuard.verifyKeyboard() }
    print("Input guard checks passed for overlays, system dialogs, ownership and live rejection. No events posted.")
}
