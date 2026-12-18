import Foundation
import MachShared
import Synchronization

package struct SettleProfile: Sendable {
    package let firstChangeTimeoutMs: Int
    package let settleQuietMs: Int

    package init(firstChangeTimeoutMs: Int, settleQuietMs: Int) {
        self.firstChangeTimeoutMs = firstChangeTimeoutMs
        self.settleQuietMs = settleQuietMs
    }
}

package enum AdaptiveSettle {
    package static func profile(for action: DesktopAction) -> SettleProfile {
        switch action {
        case .open, .tile, .hybrid(.openURL), .hybrid(.focusWindow):
            return SettleProfile(firstChangeTimeoutMs: 450, settleQuietMs: 50)
        case .click, .doubleClick, .rightClick, .element, .drag, .hybrid(.menu):
            return SettleProfile(firstChangeTimeoutMs: 280, settleQuietMs: 35)
        case .shortcut(let chord):
            let canonical = PipelinedBatchPolicy.normalizedChord(chord)
            if canonical.contains("CMD+SHIFT") || PipelinedBatchPolicy.windowSpawningChords.contains(canonical) {
                return SettleProfile(firstChangeTimeoutMs: 220, settleQuietMs: 35)
            }
            return SettleProfile(firstChangeTimeoutMs: 140, settleQuietMs: 25)
        case .type, .pasteClipboard, .undo, .scroll, .scrollAt, .ask:
            return SettleProfile(firstChangeTimeoutMs: 140, settleQuietMs: 25)
        case .wait, .card, .arrow, .circle, .highlight, .recolor, .clearOverlay,
             .screenshot, .hybrid, .note, .plan, .completed, .done:
            return SettleProfile(firstChangeTimeoutMs: 0, settleQuietMs: 0)
        }
    }

    /// Tightened v5 GPU-assisted settle budgets for interactive execution.
    package static func fastProfile(for action: DesktopAction) -> SettleProfile {
        switch action {
        case .hybrid(.openURL):
            return SettleProfile(firstChangeTimeoutMs: 250, settleQuietMs: 45)
        case .open, .tile, .hybrid(.focusWindow):
            return SettleProfile(firstChangeTimeoutMs: 300, settleQuietMs: 40)
        case .click, .doubleClick, .rightClick, .element, .drag, .hybrid(.menu):
            return SettleProfile(firstChangeTimeoutMs: 120, settleQuietMs: 32)
        case .shortcut(let chord):
            let canonical = PipelinedBatchPolicy.normalizedChord(chord)
            if canonical.contains("CMD+SHIFT") || PipelinedBatchPolicy.windowSpawningChords.contains(canonical) {
                return SettleProfile(firstChangeTimeoutMs: 220, settleQuietMs: 32)
            }
            return SettleProfile(firstChangeTimeoutMs: 140, settleQuietMs: 32)
        case .type, .pasteClipboard, .undo, .scroll, .scrollAt, .ask:
            return SettleProfile(firstChangeTimeoutMs: 70, settleQuietMs: 25)
        case .hybrid(.clickLabel), .hybrid(.fillLabel), .hybrid(.selectLabel):
            return SettleProfile(firstChangeTimeoutMs: 80, settleQuietMs: 25)
        case .hybrid(.waitFor):
            return SettleProfile(firstChangeTimeoutMs: 0, settleQuietMs: 0)
        case .wait, .card, .arrow, .circle, .highlight, .recolor, .clearOverlay,
             .screenshot, .hybrid, .note, .plan, .completed, .done:
            return SettleProfile(firstChangeTimeoutMs: 0, settleQuietMs: 0)
        }
    }

    private struct FrameSnapshot: @unchecked Sendable {
        let frame: CapturedFrame
    }

    private final class SequenceBox: Sendable {
        let value: Atomic<UInt64>
        init(_ initial: UInt64) { self.value = Atomic(initial) }
    }

    private enum Signal: Sendable {
        case frame(FrameSnapshot)
        case transition(UInt64)
        case stopped(Error)
        case timeout
    }

    private static func isNew(_ frame: CapturedFrame, baseline: UInt64, afterNs: UInt64) -> Bool {
        // A pre-dispatch surface can be delivered after input. Comparing
        // durations avoids mixing the display clock with the continuous clock.
        frame.sequence > baseline && frame.captureNs > afterNs &&
            (frame.displayToCaptureMs ?? 0) < Double(frame.captureNs - afterNs) / 1e6
    }

    /// Measure the first-change budget from dispatch. Further visual changes
    /// restart the quiet interval, capped at one quiet interval beyond that budget.
    /// Exits early as soon as a visual change is observed and 2 consecutive
    /// 60 FPS frames (~32 ms) show GPU delta < 0.001.
    package static func waitUntilSettled(
        stream: ScreenCapturePipeline, baselineSequence: UInt64, afterNs: UInt64,
        profile: SettleProfile, transitioned: @escaping @Sendable () -> Bool
    ) async throws -> (changed: Bool, waitedMs: Double) {
        try Task.checkCancellation()
        let start = MachClock.nowNanos()
        let first = UInt64(UInt32(clamping: profile.firstChangeTimeoutMs)) * 1_000_000
        let quiet = UInt64(UInt32(clamping: profile.settleQuietMs)) * 1_000_000
        guard first > 0 else { return (false, 0) }
        var deadline = min(start, afterNs) + first
        let limit = deadline + quiet
        var sequence = baselineSequence
        var lastChange: UInt64?
        var previousFrame = stream.latest
        var visualChangeObserved = false
        var consecutiveQuietFrames = 0
        // Dispatch itself can span the first change and its quiet interval.
        if let frame = previousFrame, frame.captureNs <= deadline,
           isNew(frame, baseline: baselineSequence, afterNs: afterNs) {
            sequence = frame.sequence
            visualChangeObserved = true
            lastChange = frame.captureNs
            deadline = frame.captureNs + quiet
        }
        guard start < deadline else { return (lastChange != nil, 0) }

        // Independently scheduled sources keep a slow AX probe or surface
        // synchronization from blocking either the other probe or the timeout.
        let queue = DispatchQueue.global(qos: .userInitiated)
        let (signals, sink) = AsyncStream<Signal>.makeStream()
        let frames = DispatchSource.makeTimerSource(queue: queue)
        let transitions = DispatchSource.makeTimerSource(queue: queue)
        let timeout = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        let lastYielded = SequenceBox(sequence)
        frames.setEventHandler {
            do {
                // Retained snapshots need no pixel synchronization or dequeue.
                guard let frame = try stream.latest ?? stream.nextFrame(timeoutMs: 0),
                      isNew(frame, baseline: baselineSequence, afterNs: afterNs) else { return }
                let prev = lastYielded.value.load(ordering: .relaxed)
                guard frame.sequence > prev else { return }
                lastYielded.value.store(frame.sequence, ordering: .relaxed)
                sink.yield(.frame(FrameSnapshot(frame: frame)))
            } catch {
                sink.yield(.stopped(error))
            }
        }
        transitions.setEventHandler {
            if transitioned() { sink.yield(.transition(MachClock.nowNanos())) }
        }
        timeout.setEventHandler { sink.yield(.timeout) }
        frames.schedule(deadline: .now(), repeating: .milliseconds(4))
        transitions.schedule(deadline: .now(), repeating: .milliseconds(16))
        func armTimeout() {
            let now = MachClock.nowNanos()
            timeout.schedule(deadline: .now() + .nanoseconds(Int(max(deadline, now) - now)))
        }
        armTimeout()
        frames.activate()
        transitions.activate()
        timeout.activate()
        defer {
            frames.cancel()
            transitions.cancel()
            timeout.cancel()
            sink.finish()
        }

        var failure: Error?
        polling: for await signal in signals {
            try Task.checkCancellation()
            let time: UInt64
            switch signal {
            case let .frame(snapshot):
                let frame = snapshot.frame
                guard frame.sequence > sequence else { continue }
                sequence = frame.sequence
                let delta = previousFrame.flatMap { ObservationImage.measuredDelta(frame, from: $0) }
                previousFrame = frame
                if let delta, delta < 0.001 {
                    if visualChangeObserved || lastChange != nil {
                        consecutiveQuietFrames += 1
                        if consecutiveQuietFrames >= 2 { break polling }
                    }
                    continue
                }
                visualChangeObserved = true
                consecutiveQuietFrames = 0
                time = frame.captureNs
            case let .transition(detected):
                // A persistent change of focus is a single transition.
                transitions.cancel()
                time = detected
            case let .stopped(error):
                // Window closure can stop SCK before the AX change arrives.
                frames.cancel()
                failure = error
                continue
            case .timeout:
                if MachClock.nowNanos() >= deadline { break polling }
                armTimeout()
                continue
            }
            guard time <= deadline else { break }
            if let lastChange, time <= lastChange { continue }
            lastChange = time
            deadline = min(limit, time + quiet)
            if MachClock.nowNanos() >= deadline { break }
            armTimeout()
        }
        try Task.checkCancellation()
        if let failure, lastChange == nil { throw failure }
        return (lastChange != nil, MachClock.elapsedMs(since: start))
    }
}
