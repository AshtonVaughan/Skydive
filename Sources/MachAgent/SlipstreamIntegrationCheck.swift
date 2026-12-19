import AppKit
import Carbon.HIToolbox
import Foundation
import MachCore
import MachShared

/// Offline integration checks for the Slipstream conversational planner, takeover
/// fence, window guard and default settings. Synthetic data only: no events are
/// posted, no apps are touched, no network or Keychain access, and no user
/// preferences are read or written.
func checkSlipstreamIntegration() async throws {
    try checkSlipstreamDecoder()
    try checkSlipstreamTakeoverFence()
    try checkSlipstreamWindowGuard()
    try await checkSlipstreamSettingsDefaults()
    print("Slipstream integration checks passed for prose replies, planner normalization, jitter deadzone, "
          + "child-overlay focus and Balanced/Collaborate defaults.")
}

// MARK: - ActionDecoder

private func slipstreamSSE(_ content: String, stop: Bool = false) throws -> String {
    var choice: [String: Any] = ["delta": ["content": content]]
    if stop { choice["finish_reason"] = "stop" }
    let data = try JSONSerialization.data(withJSONObject: ["choices": [choice]])
    return "data: " + String(decoding: data, as: UTF8.self)
}

/// Feed one complete planning turn and return every released action.
private func slipstreamPlanningTurn(_ chunks: [String]) throws -> (actions: [DesktopAction], ended: Bool) {
    var decoder = ActionDecoder(planning: true)
    var actions: [DesktopAction] = []
    for (index, chunk) in chunks.enumerated() {
        actions += try decoder.receive(try slipstreamSSE(chunk, stop: index == chunks.count - 1), elapsedMs: Double(index))
    }
    actions += try decoder.receive("data: [DONE]", elapsedMs: Double(chunks.count))
    return (actions, decoder.ended)
}

private func checkSlipstreamDecoder() throws {
    // A greeting has no desktop action. It must become a direct reply, not a crash or a click.
    let hello = try slipstreamPlanningTurn(["Hello! How can I help you today?"])
    guard hello.ended, hello.actions == [.completed("Hello! How can I help you today?")] else {
        throw AgentError("Conversational prose did not fall back to a direct reply.")
    }

    // Multi-line prose is buffered into one reply, even across token boundaries.
    let answer = try slipstreamPlanningTurn(["The active app is Safari.\nIts window ", "is titled \"Example Domain\"."])
    guard answer.ended,
          answer.actions == [.completed("The active app is Safari. Its window is titled \"Example Domain\".")] else {
        throw AgentError("Multi-line prose was split, truncated or dropped.")
    }

    // A short preamble before a real command is discarded; the command still runs.
    let preamble = try slipstreamPlanningTurn(["Sure, opening it now.\nOPEN Calculator\nDONE"])
    guard preamble.actions == [.open("Calculator"), .done] else {
        throw AgentError("A prose preamble swallowed the planner's command.")
    }

    // Bare PLAN headers are skipped, stray reasoning after a PLAN is ignored,
    // and comma/float/paren coordinates and "500ms" waits are normalized.
    let normalized = try slipstreamPlanningTurn([
        "PLAN\nPLAN:\nPLAN Compute the product\nI will click the keypad next.\n",
        "C 500, 320\n- DC 250.4 749.6\n`RC (10, 990)`\nS 500, 500, -120\n",
        "WAIT 500ms\nK CMD + A\nDRAG 1.2, 2.8, 999.4, 1000"
    ])
    let expected: [DesktopAction] = [
        .plan("Compute the product"), .click(500, 320), .doubleClick(250, 750), .rightClick(10, 990),
        .scrollAt(500, 500, -120), .wait(500), .shortcut("CMD+A"), .drag(1, 3, 999, 1000)
    ]
    guard normalized.ended, normalized.actions == expected else {
        throw AgentError("Planner normalization mismatch: \(normalized.actions.map(\.description)).")
    }

    // Normalization must not widen the grammar: out-of-range coordinates still fail.
    guard (try? slipstreamPlanningTurn(["C 500.0, 1000.6"])) == nil,
          (try? slipstreamPlanningTurn(["WAIT soonms"])) == nil else {
        throw AgentError("Normalization accepted an out-of-range or malformed command.")
    }

    // The single-action (non-planning) decoder stays strict about prose.
    var strict = ActionDecoder()
    guard (try? strict.receive(try slipstreamSSE("Hello there\n", stop: true), elapsedMs: 1)) == nil else {
        throw AgentError("Strict decoder accepted prose as an action.")
    }
}

// MARK: - InputFence

private func slipstreamPointer(_ type: CGEventType, _ point: CGPoint) throws -> CGEvent {
    guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else {
        throw AgentError("Could not create a pointer fixture.")
    }
    event.flags = []
    return event
}

private func slipstreamKey(_ code: Int, down: Bool) throws -> CGEvent {
    guard let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down) else {
        throw AgentError("Could not create a key fixture.")
    }
    event.flags = []
    return event
}

private func checkSlipstreamTakeoverFence() throws {
    let threshold: CGFloat = 14
    let ms: UInt64 = 1_000_000
    let base: UInt64 = 10_000 * ms

    // 1–3 px hand tremor inside one 250 ms window stays below the deadzone.
    let fence = InputFence(mouseMoveThreshold: threshold, post: { _ in })
    let lease = fence.lease()
    let epoch = fence.sessionEpoch
    let jitter: [(CGFloat, CGFloat, UInt64)] = [
        (300, 300, 0), (301, 300, 8), (303, 301, 16), (301, 302, 24), (302, 300, 32), (300, 301, 40),
        // After the window lapses, tremor starts a fresh budget.
        (303, 301, 400), (300, 300, 410), (301, 302, 420)
    ]
    for (x, y, t) in jitter {
        fence.observe(.mouseMoved, try slipstreamPointer(.mouseMoved, CGPoint(x: x, y: y)), now: base + t * ms)
    }
    guard fence.sessionEpoch == epoch, !fence.yielded, !fence.aborted, fence.valid(lease) else {
        throw AgentError("Sub-deadzone mouse jitter revoked the agent's input lease.")
    }

    // Deliberate movement of at least 14 px revokes immediately.
    let move = try slipstreamPointer(.mouseMoved, CGPoint(x: 316, y: 302))
    let start = MachClock.nowNanos()
    fence.observe(.mouseMoved, move, now: base + 430 * ms)
    let moveMs = MachClock.elapsedMs(since: start)
    guard fence.yielded, !fence.valid(lease), fence.sessionEpoch != epoch, moveMs < 1 else {
        throw AgentError(String(format: "Intentional 14 px movement did not revoke within 1 ms (%.3f ms).", moveMs))
    }

    // Any physical click or key revokes in under a millisecond (p95 of 200 fresh fences).
    let click = try slipstreamPointer(.leftMouseDown, CGPoint(x: 500, y: 500))
    let letter = try slipstreamKey(kVK_ANSI_A, down: true)
    for (name, type, event) in [("click", CGEventType.leftMouseDown, click), ("key", .keyDown, letter)] {
        var samples: [Double] = []
        for _ in 0..<200 {
            let subject = InputFence(mouseMoveThreshold: threshold, post: { _ in })
            let ticket = subject.lease()
            let t0 = MachClock.nowNanos()
            subject.observe(type, event)
            samples.append(MachClock.elapsedMs(since: t0))
            guard subject.yielded, !subject.valid(ticket) else {
                throw AgentError("A physical \(name) failed to revoke the agent's lease.")
            }
        }
        let stats = LatencyStats.compute(from: samples)
        guard stats.p95Ms < 1 else {
            throw AgentError(String(format: "Physical %@ revocation p95 %.3f ms exceeds 1 ms.", name, stats.p95Ms))
        }
    }

    // Double Escape within one second is a hard, irreversible abort.
    let abort = InputFence(mouseMoveThreshold: threshold, post: { _ in })
    let escDown = try slipstreamKey(kVK_Escape, down: true), escUp = try slipstreamKey(kVK_Escape, down: false)
    abort.observe(.keyDown, escDown, now: base)
    abort.observe(.keyUp, escUp, now: base + 60 * ms)
    guard abort.yielded, !abort.aborted else { throw AgentError("Single Escape hard-aborted the session.") }
    abort.observe(.keyDown, escDown, now: base + 400 * ms)
    abort.observe(.keyUp, escUp, now: base + 460 * ms)
    abort.requestContinue()
    guard abort.aborted, !abort.resumeIfIdle(quietMs: 0, now: base + 10_000 * ms), !abort.valid(abort.lease()) else {
        throw AgentError("Double Escape did not hard-abort the session.")
    }
}

// MARK: - TopmostWindowGuard

private func checkSlipstreamWindowGuard() throws {
    let app: pid_t = getpid() + 1, other = app + 1
    let parent = CGRect(x: 100, y: 100, width: 1200, height: 800)
    func window(_ owner: String, _ pid: pid_t, _ id: CGWindowID, _ layer: Int, _ frame: CGRect,
                title: String = "") -> NSDictionary {
        [kCGWindowOwnerName: owner, kCGWindowOwnerPID: pid, kCGWindowNumber: id, kCGWindowLayer: layer,
         kCGWindowAlpha: 1.0, kCGWindowName: title, kCGWindowBounds: frame.dictionaryRepresentation]
    }
    let document = window("Safari", app, 10, 0, parent, title: "Example Domain")
    let trafficLights = window("Safari", app, 41, 0, CGRect(x: 108, y: 106, width: 66, height: 20))
    let autocomplete = window("Safari", app, 42, 0, CGRect(x: 220, y: 152, width: 952, height: 81))
    let floatingAutocomplete = window("Safari", app, 43, 3, CGRect(x: 220, y: 152, width: 952, height: 81))
    func keyboard(_ windows: [NSDictionary]) throws {
        try TopmostWindowGuard.validate(windows, at: nil, receiver: nil, expectedPID: app, expectedWindowID: 10)
    }
    func blocked(_ name: String, _ windows: [NSDictionary]) throws {
        do { try keyboard(windows) } catch is InputGuardBlocked { return }
        throw AgentError("Window guard allowed \(name).")
    }

    // Same-app untitled child overlays must not steal keyboard verification.
    try keyboard([trafficLights, document])
    try keyboard([autocomplete, document])
    try keyboard([trafficLights, autocomplete, document])
    try keyboard([floatingAutocomplete, trafficLights, document])

    // Everything else that could actually receive keys is still refused.
    try blocked("a different same-app document window",
                [window("Safari", app, 20, 0, parent.offsetBy(dx: 30, dy: 30), title: "Other Page"), document])
    try blocked("an untitled same-app window as large as the document",
                [window("Safari", app, 21, 0, parent.offsetBy(dx: 30, dy: 30)), document])
    try blocked("a small titled same-app window",
                [window("Safari", app, 22, 0, CGRect(x: 300, y: 300, width: 300, height: 120), title: "Downloads"), document])
    // Same-app attached sheets/modal panels are allowed (e.g. Save/Open/Print sheets).
    try keyboard([window("Safari", app, 99, 8, CGRect(x: 400, y: 300, width: 420, height: 200)), document])
    // Non-overlapping foreign floating panel away from the document is allowed; overlapping foreign modal is blocked.
    try keyboard([window("Notes", other, 31, 3, CGRect(x: 1400, y: 100, width: 300, height: 300)), document])
    try blocked("an overlapping foreign high-layer modal",
                [window("Notes", other, 32, 10, CGRect(x: 400, y: 300, width: 420, height: 240)), document])
    // Non-focused UserNotificationCenter banner away from document is allowed; SecurityAgent/CoreServicesUIAgent always block.
    try keyboard([trafficLights, window("UserNotificationCenter", other, 91, 8, CGRect(x: 1500, y: 40, width: 360, height: 90)), document])
    for owner in ["SecurityAgent", "CoreServicesUIAgent"] {
        try blocked("a protected \(owner) dialog",
                    [window(owner, other, 90, 8, CGRect(x: 600, y: 400, width: 420, height: 180)), document])
        try blocked("a protected \(owner) dialog beside a child overlay",
                    [trafficLights, window(owner, other, 91, 8, CGRect(x: 1500, y: 40, width: 360, height: 90)), document])
    }
}

// MARK: - Settings defaults

private func checkSlipstreamSettingsDefaults() async throws {
    let manager = FileManager.default
    let folder = manager.temporaryDirectory.appending(path: "slipstream-integration-" + UUID().uuidString,
                                                      directoryHint: .isDirectory)
    defer { try? manager.removeItem(at: folder) }
    let file = folder.appending(path: "settings.json")
    let (mode, speed, saveError) = await MainActor.run {
        let store = AppSettingsStore(file: file)
        return (store.settings.mode, store.settings.cursorSpeed, store.saveError)
    }
    guard mode == .collaborate, speed == .balanced, saveError == nil,
          abs(CursorSpeed.balanced.glideDuration - 0.180) < 1e-9,
          AppSettings().mode == .collaborate, AppSettings().cursorSpeed == .balanced,
          !manager.fileExists(atPath: file.path) else {
        throw AgentError("Slipstream must default to Collaborate with a Balanced 180 ms glide and write nothing on read.")
    }
}
