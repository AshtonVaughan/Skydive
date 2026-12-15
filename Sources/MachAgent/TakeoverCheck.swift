import AppKit
import Carbon.HIToolbox
import MachCore
import MachShared
import Synchronization

/// Unposted events exercise the same gate as the live event tap. The
/// recording sink never sends a key, moves the cursor, or touches an app.
func checkTakeover() async throws {
    let input = NativeInputController()
    let proposal = input.lease(), other = NativeInputController()
    guard !other.valid(proposal), !input.everDispatched(proposal) else {
        throw AgentError("Lease escaped session ownership.")
    }
    try await input.withLease(proposal) { await Task.yield() }
    do {
        try await input.withLease(proposal) { await Task.yield() }
        throw AgentError("A single-use action could be replayed.")
    } catch is InputRevoked {}
    let delayed = input.lease()
    input.pause()
    let parked = input.lease()
    input.requestContinue()
    try await input.resumeWhenIdle()
    guard !input.valid(delayed), !input.valid(parked), input.valid(input.lease()),
          delayed.actionID > proposal.actionID, input.sessionEpoch > delayed.epoch else {
        throw AgentError("A late or paused proposal crossed the epoch fence.")
    }
    input.abort()
    input.requestContinue()
    guard !input.resumeIfIdle(quietMs: 0), input.aborted else { throw AgentError("Hard stop was reversible.") }

    guard let key = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Escape), keyDown: true),
          let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Escape), keyDown: false),
          let pointer = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                mouseCursorPosition: CGPoint(x: 44, y: 45), mouseButton: .left)
    else { throw AgentError("Could not create local event fixtures.") }
    key.flags = []
    keyUp.flags = []
    pointer.flags = []
    let second: UInt64 = 1_000_000_000
    for delta in [second - 1, second, second + 1] {
        let fence = InputFence(post: { _ in })
        fence.observe(.keyDown, key, now: second)
        key.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        fence.observe(.keyDown, key, now: second + 2)
        key.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        fence.observe(.keyDown, key, now: second + 3)
        guard !fence.aborted, fence.yielded else { throw AgentError("Repeated Escape counted as two presses.") }
        fence.observe(.keyUp, keyUp, now: second + 4)
        fence.observe(.keyDown, key, now: second + delta)
        guard fence.aborted == (delta <= second) else { throw AgentError("Double Escape boundary mismatch.") }
    }
    let events = InputFence(post: { _ in })
    events.setComposer(frames: [CGRect(x: 40, y: 40, width: 20, height: 20)], keyboardFocused: true)
    let original = events.sessionEpoch
    events.observe(.mouseMoved, pointer, now: 1)
    events.observe(.keyDown, key, now: 2)
    events.setComposer(frames: [], keyboardFocused: false)
    events.observe(.keyUp, keyUp, now: 3)
    guard original == events.sessionEpoch else { throw AgentError("Composer revoked its own session.") }
    events.observe(.leftMouseDown, pointer, now: 4)
    guard events.yielded, !events.resumeIfIdle(quietMs: 1_500, now: second * 3) else {
        throw AgentError("Resumed during a stationary physical drag.")
    }
    events.observe(.leftMouseUp, pointer, now: second * 3)
    events.observe(.scrollWheel, pointer, now: second * 4)
    guard !events.resumeIfIdle(quietMs: 1_500, now: second * 5),
          events.resumeIfIdle(quietMs: 1_500, now: 5_500_000_000) else {
        throw AgentError("Physical activity failed to extend the quiet window.")
    }

    struct Receipt {
        let type: CGEventType
        let point: CGPoint
        let flags: CGEventFlags
    }
    let log = Mutex<[Receipt]>([])
    let writer = InputFence(post: { event in
        log.withLock { $0.append(Receipt(type: event.type, point: event.location, flags: event.flags)) }
    })
    let lease = writer.lease()
    let start = CGPoint(x: 40, y: 40), end = CGPoint(x: 70, y: 68)
    guard let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left),
          let drag = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: end, mouseButton: .left),
          let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: start, mouseButton: .left),
          let shift = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Shift), keyDown: true),
          let shiftUp = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Shift), keyDown: false)
    else { throw AgentError("Missing drag fixtures.") }
    try writer.send(shift, under: lease, release: shiftUp)
    try writer.send(key, under: lease, release: keyUp)
    try writer.send(down, under: lease, release: up)
    try writer.send(drag, under: lease)
    pointer.flags = .maskShift
    writer.observe(.mouseMoved, pointer)
    writer.release(lease)
    writer.interrupt(cancel: true)
    guard log.withLock({ receipts in
        receipts.count == 6 && receipts[4].type == .leftMouseUp && receipts[4].point == end &&
        receipts[5].type == .keyUp && receipts[5].flags.contains(.maskShift)
    }) else { throw AgentError("Synthetic releases were out of order, duplicated, or cleared a physical modifier.") }

    pointer.flags = []
    var samples: [Double] = []
    for _ in 0..<1_000 {
        let ticket = events.lease()
        let start = MachClock.nowNanos()
        events.observe(.mouseMoved, pointer)
        samples.append(MachClock.elapsedMs(since: start))
        guard events.resumeIfIdle(quietMs: 0), (try? events.send(pointer, under: ticket)) == nil,
              (try? events.acceptNative(ticket)) == nil else {
            throw AgentError("A stale native or pointer dispatch crossed the barrier.")
        }
    }
    try checkNativeControlEdits()
    print(String(format: "Takeover checks passed. 1,000 simulated barriers, p95 %.4f ms, no stale writes.", samples.sorted()[949]))
}

private func checkNativeControlEdits() throws {
    let input = NativeInputController()
    let system = AXUIElementCreateSystemWide()
    guard (try? input.pressAX(system, expectedPID: getpid(), expectedWindowID: nil)) == nil,
          (try? input.setAXValue("1", on: system, expectedPID: getpid(), expectedWindowID: nil)) == nil,
          try NativeInputController.acceptedAX(.success),
          try !NativeInputController.acceptedAX(.actionUnsupported),
          (try? NativeInputController.acceptedAX(.cannotComplete)) == nil,
          try AXValueEdit.prepare("A", role: kAXTextFieldRole, old: "", replace: false, expectedOldValue: nil) == .text("A"),
          try AXValueEdit.prepare("A", role: kAXTextFieldRole, old: "Manual", replace: false, expectedOldValue: nil) == nil,
          try AXValueEdit.prepare("75", role: kAXSliderRole, old: "50", replace: true,
                                  expectedOldValue: "50", minimum: 0, maximum: 100) == .number(75),
          (try? AXValueEdit.prepare("120", role: kAXSliderRole, old: "50", replace: true,
                                    expectedOldValue: "50", minimum: 0, maximum: 100)) == nil,
          (try? AXValueEdit.prepare("75", role: kAXSliderRole, old: "51", replace: true,
                                    expectedOldValue: "50")) == nil,
          input.lastDispatchNs == nil else { throw AgentError("Native press or value-set safeguards failed.") }
    print("AX checks passed for direct edits, stale values, fallback eligibility and uncertain replies.")
}
