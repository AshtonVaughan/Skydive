import Carbon.HIToolbox
import CoreGraphics
import Foundation
import MachShared
import Synchronization

/// A one-use proposal. The receipt lives with the proposal, so delayed
/// verification does not confuse two actions in the same session.
package final class InputLease: Sendable {
    package let epoch: UInt64
    package let actionID: UInt64
    private let owner: Int64
    private let used = Atomic(false)
    private let finished = Atomic(false)
    fileprivate let accepted = Atomic(false)

    fileprivate init(owner: Int64, epoch: UInt64, actionID: UInt64) {
        self.owner = owner
        self.epoch = epoch
        self.actionID = actionID
    }

    fileprivate func matches(_ owner: Int64) -> Bool { self.owner == owner }

    var isFinished: Bool { finished.load(ordering: .acquiring) }
    func finish() { finished.store(true, ordering: .releasing) }

    func consume() throws {
        guard !used.exchange(true, ordering: .acquiringAndReleasing) else { throw InputRevoked() }
    }
}

package struct InputRevoked: LocalizedError, Sendable {
    package init() {}
    package var errorDescription: String? { "Input lease revoked. A fresh observation is required." }
}

/// A held event owns exactly one preallocated release. The original source
/// tag survives a takeover. An interrupted drag releases at its last posted
/// location, even if the thread pacing the drag is still asleep.
private struct HeldInput {
    let lease: InputLease
    let release: CGEvent
}

private struct EscapeSequence {
    var down = false
    var previous: UInt64?

    mutating func observe(pressed: Bool, repeating: Bool, now: UInt64) -> Bool {
        guard pressed else { down = false; return false }
        guard !down, !repeating else { return false }
        down = true
        defer { previous = now }
        return previous.map { now &- $0 <= 1_000_000_000 } ?? false
    }
}

/// The tap never waits for accessibility, the planner, window checks,
/// event construction, gesture pacing or the main actor. Only the final
/// Quartz post shares the revocation lock. After a barrier only releases
/// owned by the previous epoch are permitted.
package final class InputFence: Sendable {
    private enum Mode { case running, yielded, cancelled }
    private struct State {
        var mode = Mode.running
        var lastActivity: UInt64 = 0
        var lastKeyEventNs: UInt64 = 0
        var continueRequested = false
        var escape = EscapeSequence()
        var held: [HeldInput] = []
        var physicalKeys = Set<Int64>()
        var physicalButtons = Set<Int64>()
        var physicalFlags: CGEventFlags = []
        var composer: [CGRect] = []
        var composerKeys = Set<Int64>()
        var composerButtons = Set<Int64>()
        var keyboardFocused = false
        var lastDispatchNs: UInt64?
        var lastPointer: CGPoint?
        var pointerDistance: CGFloat = 0
        var pointerWindowStart: UInt64 = 0
        var yieldAnchor: CGPoint?
    }

    private static let modifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand]
    let tag = Int64.random(in: 1...Int64.max)
    private let epoch = Atomic<UInt64>(1)
    private let sequence = Atomic<UInt64>(0)
    private let state = Mutex(State())
    private let mouseMoveThreshold: CGFloat
    private let post: @Sendable (CGEvent) -> Void
    private let onBarrier: @Sendable () -> Void

    package init(mouseMoveThreshold: CGFloat = 0,
                 post: @escaping @Sendable (CGEvent) -> Void,
                 onBarrier: @escaping @Sendable () -> Void = {}) {
        self.mouseMoveThreshold = max(0, mouseMoveThreshold)
        self.post = post
        self.onBarrier = onBarrier
    }

    package var sessionEpoch: UInt64 { epoch.load(ordering: .acquiring) }
    package var yielded: Bool { state.withLock { $0.mode == .yielded } }
    package var aborted: Bool { state.withLock { $0.mode == .cancelled } }
    var running: Bool { state.withLock { $0.mode == .running } }
    var lastDispatchNs: UInt64? { state.withLock { $0.lastDispatchNs } }

    package func lease() -> InputLease {
        let generation = sessionEpoch
        let id = sequence.wrappingAdd(1, ordering: .relaxed).newValue
        return InputLease(owner: tag, epoch: generation, actionID: id)
    }

    package func valid(_ lease: InputLease) -> Bool {
        state.withLock { permits(lease, state: $0) }
    }

    func everDispatched(_ lease: InputLease) -> Bool {
        lease.matches(tag) && lease.accepted.load(ordering: .acquiring)
    }

    private func permits(_ lease: InputLease, state: borrowing State) -> Bool {
        state.mode == .running && lease.matches(tag) && lease.epoch == sessionEpoch
    }

    private func mark(_ lease: InputLease, state: inout State) {
        if !lease.accepted.exchange(true, ordering: .acquiringAndReleasing) {
            state.lastDispatchNs = MachClock.nowNanos()
        }
    }

    package func touchDispatchTimestamp() {
        state.withLock { $0.lastDispatchNs = MachClock.nowNanos() }
    }

    /// AX and Launch Services calls cannot be recalled once issued. Record
    /// acceptance conservatively before crossing that boundary, never hold
    /// the event lock waiting for an external application to answer.
    package func acceptNative(_ lease: InputLease) throws {
        try state.withLock { state in
            guard !lease.isFinished, permits(lease, state: state) else { throw InputRevoked() }
            mark(lease, state: &state)
        }
    }

    /// A press and its eventual release share one authorization. No raw
    /// down event can be posted without reserving its matching up first.
    package func send(_ event: CGEvent, under lease: InputLease, release: CGEvent? = nil) throws {
        try state.withLock { state in
            guard !lease.isFinished, permits(lease, state: state) else { throw InputRevoked() }
            switch event.type {
            case .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .flagsChanged:
                if state.keyboardFocused && (event.type == .keyDown || event.type == .flagsChanged) {
                    throw InputGuardBlocked(reason: "The command field has keyboard focus.")
                }
                guard let release else { throw InputRevoked() }
                state.held.append(HeldInput(lease: lease, release: release))
            case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
                guard let last = state.held.last, last.lease === lease else { throw InputRevoked() }
                let old = last.release.location, point = event.location
                event.setIntegerValueField(.mouseEventDeltaX, value: Int64(point.x.rounded() - old.x.rounded()))
                event.setIntegerValueField(.mouseEventDeltaY, value: Int64(point.y.rounded() - old.y.rounded()))
                last.release.location = point
            case .mouseMoved, .scrollWheel: break
            default: throw InputRevoked()
            }
            if event.type != .mouseMoved { mark(lease, state: &state) }
            post(event)
        }
    }

    package func release(_ lease: InputLease) {
        state.withLock { state in
            guard state.held.last?.lease === lease else { return }
            releaseLast(state: &state, interrupted: false)
        }
    }

    private func releaseLast(state: inout State, interrupted: Bool) {
        let event = state.held.removeLast().release
        if interrupted {
            if event.type == .keyUp || event.type == .flagsChanged {
                let key = event.getIntegerValueField(.keyboardEventKeycode)
                // Never manufacture an up on a physical modifier still down.
                if let flag = Self.modifier(key), state.physicalFlags.contains(flag) { return }
                event.flags = state.physicalFlags
            } else {
                event.flags.formUnion(state.physicalFlags)
            }
        }
        event.timestamp = DispatchTime.now().uptimeNanoseconds
        post(event)
    }

    private static func modifier(_ key: Int64) -> CGEventFlags? {
        switch Int(key) {
        case kVK_Shift, kVK_RightShift: return .maskShift
        case kVK_Control, kVK_RightControl: return .maskControl
        case kVK_Command, kVK_RightCommand: return .maskCommand
        case kVK_Option, kVK_RightOption: return .maskAlternate
        default: return nil
        }
    }

    private func revoke(_ state: inout State, cancel: Bool, now: UInt64) -> Bool {
        guard state.mode != .cancelled else { return false }
        let transition = state.mode == .running || cancel
        epoch.wrappingAdd(1, ordering: .acquiringAndReleasing)
        state.mode = cancel ? .cancelled : .yielded
        state.lastActivity = now
        state.continueRequested = false
        while !state.held.isEmpty { releaseLast(state: &state, interrupted: true) }
        return transition
    }

    package func interrupt(cancel: Bool) {
        if state.withLock({ revoke(&$0, cancel: cancel, now: MachClock.nowNanos()) }) { onBarrier() }
    }

    package func setComposer(frames: [CGRect], keyboardFocused: Bool, submitKey: Int64? = nil) {
        state.withLock {
            $0.composer = frames
            $0.keyboardFocused = keyboardFocused
            // The initial Return press can precede installation of the tap.
            if let submitKey { $0.composerKeys.insert(submitKey) }
        }
    }

    /// Retain down state only until release to avoid resuming during a
    /// stationary drag or a modifier held longer than the quiet window.
    package func observe(_ type: CGEventType, _ event: CGEvent, now: UInt64 = MachClock.nowNanos(),
                         tap: CFMachPort? = nil) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        guard event.getIntegerValueField(.eventSourceUserData) != tag else { return }
        let changed = state.withLock { state -> Bool in
            guard state.mode != .cancelled else { return false }
            state.physicalFlags = event.flags.intersection(Self.modifiers)
            var cancel = false
            switch type {
            case .keyDown, .keyUp, .flagsChanged:
                state.lastKeyEventNs = now
                let code = event.getIntegerValueField(.keyboardEventKeycode)
                let wasExternal = state.physicalKeys.contains(code)
                if type == .keyUp { state.physicalKeys.remove(code) }
                if code == kVK_Escape && type != .flagsChanged {
                    cancel = state.escape.observe(pressed: type == .keyDown,
                        repeating: event.getIntegerValueField(.keyboardEventAutorepeat) != 0, now: now)
                }
                if type == .keyDown && code == kVK_ANSI_Period && event.flags.contains([.maskCommand, .maskShift]) {
                    cancel = true
                }
                // A Return press can close the composer before its up is
                // delivered. Attribute both edges to the same recipient.
                let wasComposer = state.composerKeys.contains(code)
                if type == .keyUp { state.composerKeys.remove(code) }
                if !cancel && !wasExternal && (state.keyboardFocused || (wasComposer && type == .keyUp)) {
                    if type == .keyDown { state.composerKeys.insert(code) }
                    return false
                }
                if type == .keyDown {
                    state.composerKeys.remove(code)
                    state.physicalKeys.insert(code)
                }
            default:
                let button = event.getIntegerValueField(.mouseEventButtonNumber)
                let wasExternal = !state.physicalButtons.isEmpty
                let inside = !wasExternal && state.composer.contains(where: { $0.contains(event.location) })
                switch type {
                case .leftMouseUp, .rightMouseUp, .otherMouseUp:
                    state.physicalButtons.remove(button)
                    if state.composerButtons.remove(button) != nil || inside { return false }
                case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                    if inside {
                        state.composerButtons.insert(button)
                        return false
                    }
                    state.composerButtons.remove(button)
                    state.physicalButtons.insert(button)
                case .mouseMoved:
                    if inside { return false }
                    if mouseMoveThreshold > 0 && !wasExternal {
                        let loc = event.location
                        if state.mode == .yielded {
                            if let anchor = state.yieldAnchor, hypot(loc.x - anchor.x, loc.y - anchor.y) < 4 {
                                return false
                            }
                            state.yieldAnchor = loc
                        } else {
                            if let prev = state.lastPointer, now >= state.pointerWindowStart,
                               (now - state.pointerWindowStart) <= 250_000_000 {
                                let step = hypot(loc.x - prev.x, loc.y - prev.y)
                                state.pointerDistance += step
                            } else {
                                state.pointerDistance = 0
                                state.pointerWindowStart = now
                            }
                            state.lastPointer = loc
                            if state.pointerDistance < mouseMoveThreshold {
                                return false
                            }
                            state.pointerDistance = 0
                            state.yieldAnchor = loc
                        }
                    }
                default: if inside { return false }
                }
            }
            return revoke(&state, cancel: cancel, now: now)
        }
        if changed { onBarrier() }
    }

    package func requestContinue() {
        state.withLock { if $0.mode == .yielded { $0.continueRequested = true } }
    }

    package func resumeIfIdle(quietMs: Int, now: UInt64 = MachClock.nowNanos()) -> Bool {
        state.withLock { state in
            if state.mode != .yielded { return state.mode == .running }
            // Clear stuck physical keys/modifiers when macOS swallows key-up events
            // (e.g. during Cmd+Tab or Mission Control) after >3 s with no key events.
            let staleThresholdNs: UInt64 = 3_000_000_000
            let keyIdle = state.lastKeyEventNs == 0
                || (now >= state.lastKeyEventNs && (now - state.lastKeyEventNs) > staleThresholdNs)
            let activityIdle = now >= state.lastActivity && (now - state.lastActivity) > staleThresholdNs
            if keyIdle && activityIdle {
                if !state.physicalKeys.isEmpty {
                    state.physicalKeys = state.physicalKeys.filter { code in
                        guard let keyCode = CGKeyCode(exactly: code) else { return false }
                        return CGEventSource.keyState(.hidSystemState, key: keyCode)
                    }
                }
                if !state.physicalFlags.isEmpty {
                    let liveFlags = CGEventSource.flagsState(.hidSystemState).intersection(Self.modifiers)
                    state.physicalFlags.formIntersection(liveFlags)
                }
            }
            guard !state.keyboardFocused, state.physicalButtons.isEmpty, state.physicalKeys.isEmpty,
                  state.physicalFlags.isEmpty, now >= state.lastActivity,
                  state.continueRequested || (now - state.lastActivity) / 1_000_000 >= UInt64(max(0, quietMs))
            else { return false }
            // A proposal created *while paused* must never become valid.
            epoch.wrappingAdd(1, ordering: .acquiringAndReleasing)
            state.mode = .running
            state.continueRequested = false
            state.lastPointer = nil
            state.pointerDistance = 0
            state.yieldAnchor = nil
            return true
        }
    }
}
