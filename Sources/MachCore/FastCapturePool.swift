import AppKit
import MachShared
import Metal

/// One task owns one active capture. Borrowers leave the stream running
/// between observations and call closeAll() when the task ends.
package actor FastCapturePool {
    private struct Entry: Sendable {
        let pid: pid_t
        let windowID: CGWindowID
        let size: CGSize
        let fps: Int
        let stream: ScreenCapturePipeline
    }

    private var entry: Entry?
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    package private(set) var hits = 0
    package private(set) var misses = 0
    package var reuseRate: Double {
        let total = hits + misses
        return total == 0 ? 0 : Double(hits) / Double(total)
    }
    package var activeStreamCount: Int { entry == nil ? 0 : 1 }

    package init() {}

    deinit {
        if let stream = entry?.stream { Task { await stream.stop() } }
    }

    // Actor reentrancy must not let a second start or a close overtake an
    // unfinished start. Suspend contenders without blocking an executor.
    private func enter() async {
        if busy {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            busy = true
        }
    }

    private func leave() {
        if waiters.isEmpty { busy = false }
        else { waiters.removeFirst().resume() }
    }

    package func acquire(context: DesktopContext, fps: Int = 60) async throws
        -> sending (stream: ScreenCapturePipeline, frame: CapturedFrame, reused: Bool) {
        await enter()
        defer { leave() }
        try Task.checkCancellation()

        if let entry, entry.pid == context.appPID, entry.windowID == context.windowID,
           entry.size == context.frame.size, entry.fps == fps {
            // A static window can keep its last complete surface indefinitely.
            // Only wait for a callback if the snapshot is missing or out of date.
            let deadline = ContinuousClock.now + .milliseconds(60)
            while !Self.matches(entry.stream.latest, context), ContinuousClock.now < deadline {
                try await Task.sleep(until: min(.now + .milliseconds(2), deadline), tolerance: .zero)
            }
            // Re-read after the WindowServer round trip. A new surface or
            // a stop callback may have arrived during validation.
            if Self.isLive(context, snapshot: entry.stream.latest),
               let frame = entry.stream.latest, Self.matches(frame, context) {
                hits += 1
                return (entry.stream, frame, true)
            }
        }

        misses += 1
        await stopCurrent()
        try Task.checkCancellation()
        guard Self.isLive(context) else { throw DesktopStateEngine.Failure.staleWindow }
        guard CGPreflightScreenCaptureAccess(), let device = MTLCreateSystemDefaultDevice() else {
            throw DesktopStateEngine.Failure.offDisplay
        }
        let stream = try ScreenCapturePipeline(device: device, retainLatest: true)
        do {
            if context.windowID == kCGNullWindowID {
                try await stream.start(windowTitle: nil, fps: fps)
            } else {
                try await stream.start(windowID: context.windowID, fps: fps)
            }
            // nextFrame synchronizes the initial surface and can block on SCK.
            try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    ready.resume(with: Result {
                        guard try stream.nextFrame(timeoutMs: 1_500) != nil else {
                            throw DesktopStateEngine.Failure.offDisplay
                        }
                    })
                }
            }
            try Task.checkCancellation()
            guard Self.isLive(context), let frame = stream.latest, Self.matches(frame, context) else {
                throw DesktopStateEngine.Failure.staleWindow
            }
            entry = Entry(pid: context.appPID, windowID: context.windowID, size: context.frame.size,
                          fps: fps, stream: stream)
            return (stream, frame, false)
        } catch {
            await stream.stop()
            throw error
        }
    }

    package func invalidate(windowID: CGWindowID? = nil) async {
        await enter()
        defer { leave() }
        if let windowID, entry?.windowID != windowID { return }
        await stopCurrent()
    }

    package func closeAll() async { await invalidate() }

    private func stopCurrent() async {
        guard let stream = entry?.stream else { return }
        await stream.stop()
        entry = nil
    }

    private static func matches(_ frame: CapturedFrame?, _ context: DesktopContext) -> Bool {
        guard let frame else { return false }
        return (frame.windowID ?? kCGNullWindowID) == context.windowID && frame.screenFrame == context.frame
    }

    private static func isLive(_ context: DesktopContext, snapshot: CapturedFrame? = nil) -> Bool {
        guard !context.frame.isEmpty,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == context.appPID else { return false }
        if context.windowID == kCGNullWindowID {
            return context.frame == CGDisplayBounds(CGMainDisplayID())
        }
        // A complete matching sample from the last two 60 Hz refreshes
        // already supplies live geometry. SCK clears latest on suspend/stop.
        // Revalidate idle surfaces and all new captures with WindowServer.
        if let snapshot, matches(snapshot, context),
           MachClock.elapsedMs(since: snapshot.captureNs) + (snapshot.displayToCaptureMs ?? 0) < 2_000.0 / 60 {
            return true
        }
        guard let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, context.windowID) as? [NSDictionary],
              let window = info.first, window[kCGWindowOwnerPID] as? pid_t == context.appPID,
              window[kCGWindowIsOnscreen] as? Bool == true,
              let bounds = window[kCGWindowBounds] as? NSDictionary else { return false }
        return CGRect(dictionaryRepresentation: bounds) == context.frame
    }
}
