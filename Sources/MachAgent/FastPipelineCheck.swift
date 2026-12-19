import CoreGraphics
import Foundation
import MachCore
import MachShared
import Metal
import Synchronization

package enum FastPipelineCheck {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    package static func run() async throws {
        try checkProfiles()
        try checkMenu()
        try await checkTiming()
        try await checkPool()
    }

    private static func checkProfiles() throws {
        let cases: [(Int, Int, [DesktopAction])] = [
            (0, 0, [
                .wait(100), .card("a", 0, 0, "test"), .arrow("a", 0, 0, 1, 1),
                .circle("a", 0, 0, 1, 1), .highlight("a", 0, 0, 1, 1, "red"),
                .recolor("a", "blue"), .clearOverlay, .screenshot("test"),
                .hybrid(.listTabs), .hybrid(.readClipboard), .hybrid(.readTool(kind: "ls", argument: "")),
                .hybrid(.zoom(x: 0, y: 0, w: 1, h: 1, query: nil)),
                .hybrid(.remember(scope: "app", key: "k", value: "v")), .hybrid(.forget(key: "k")),
                .hybrid(.checklist(op: "done", id: "1", text: nil))
            ]),
            (140, 25, [.type("a"), .shortcut("CMD+A"), .pasteClipboard, .undo, .scroll(1), .scrollAt(0, 0, 1)]),
            (280, 35, [.click(0, 0), .doubleClick(0, 0), .rightClick(0, 0), .element(1),
                       .drag(0, 0, 1, 1), .hybrid(.menu(path: "File > New"))]),
            (450, 50, [.open("Finder"), .tile("current", "left"), .hybrid(.openURL("https://example.com")),
                       .hybrid(.focusWindow(app: "Finder", title: "Downloads"))])
        ]
        for (first, quiet, actions) in cases {
            for action in actions {
                let profile = AdaptiveSettle.profile(for: action)
                guard profile.firstChangeTimeoutMs == first, profile.settleQuietMs == quiet else {
                    throw Failure("Unexpected settle timing for \(action).")
                }
            }
        }
    }

    private static func checkMenu() throws {
        // Make hits observable even without AX permission or an open menu.
        let time = Mutex<UInt64>(0)
        let reads = Mutex(0)
        let cache = MenuBarCache(now: { time.withLock { $0 } }) { pid in
            let count = reads.withLock { $0 += 1; return $0 }
            return [MenuItemEntry(path: "File > Item \(pid)-\(count)", enabled: true)]
        }
        defer { cache.clear() }
        let original = cache.summary(for: 1)
        let start = MachClock.nowNanos()
        let hit = cache.summary(for: 1)
        let elapsed = MachClock.elapsedMs(since: start)
        guard original == "File: [Item 1-1]", hit == original, elapsed < 1 else {
            throw Failure("Menu cache missed or exceeded 1 ms (\(elapsed) ms).")
        }
        let other = cache.summary(for: 2)
        cache.invalidate(pid: 1)
        let refreshed = cache.summary(for: 1)
        guard refreshed != original, cache.summary(for: 2) == other else {
            throw Failure("Menu invalidation did not isolate the requested app.")
        }
        time.withLock { $0 = 7_999_999_999 }
        guard cache.summary(for: 1) == refreshed else { throw Failure("Menu expired early.") }
        time.withLock { $0 += 1 }
        let expired = cache.summary(for: 1)
        let forced = cache.summary(for: 1, forceRefresh: true)
        guard expired != refreshed, forced != expired, cache.summary(for: 1) == forced else {
            throw Failure("Menu TTL or forced refresh failed.")
        }
        cache.clear()
        let first = cache.summary(for: 1)
        guard first != forced else { throw Failure("Menu survived clear().") }
        for pid in 2...16 { _ = cache.summary(for: pid_t(pid)) }
        guard cache.summary(for: 1) == first else { throw Failure("Menu evicted below capacity.") }
        _ = cache.summary(for: 17)
        guard cache.summary(for: 1) != first else { throw Failure("Menu exceeded its 16-app limit.") }
    }

    private static func checkTiming() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        // An unstarted pipeline has no frames. Only the predicate can signal.
        let stream = try ScreenCapturePipeline(device: device)
        do {
            try await checkSettleTiming(stream: stream)
        } catch {
            await stream.stop()
            throw error
        }
        await stream.stop()
    }

    private static func checkSettleTiming(stream: ScreenCapturePipeline) async throws {
        let instant = try await AdaptiveSettle.waitUntilSettled(
            stream: stream, baselineSequence: 0, afterNs: MachClock.nowNanos(),
            profile: AdaptiveSettle.profile(for: .clearOverlay), transitioned: { true })
        guard !instant.changed, instant.waitedMs == 0 else { throw Failure("Overlay waited for a change.") }
        let edit = AdaptiveSettle.profile(for: .type("a"))
        let changed = try await AdaptiveSettle.waitUntilSettled(
            stream: stream, baselineSequence: 0, afterNs: MachClock.nowNanos(),
            profile: edit, transitioned: { true })
        guard changed.changed, changed.waitedMs >= 25, changed.waitedMs < 140 else {
            throw Failure("A persistent transition failed to settle after one quiet interval.")
        }
        let idle = try await AdaptiveSettle.waitUntilSettled(
            stream: stream, baselineSequence: 0, afterNs: MachClock.nowNanos(),
            profile: SettleProfile(firstChangeTimeoutMs: 20, settleQuietMs: 5), transitioned: { false })
        guard !idle.changed, idle.waitedMs >= 19, idle.waitedMs < 140 else {
            throw Failure("Idle capture did not respect the first-change deadline.")
        }
    }

    private static func checkPool() async throws {
        let pool = FastCapturePool()
        do {
            try await checkPoolReuse(pool)
        } catch {
            await pool.closeAll()
            throw error
        }
        await pool.closeAll()
        guard await pool.activeStreamCount == 0 else { throw Failure("Capture survived closeAll().") }
    }

    private static func checkPoolReuse(_ pool: FastCapturePool) async throws {
        guard await pool.activeStreamCount == 0, await pool.hits == 0, await pool.misses == 0,
              await pool.reuseRate == 0 else { throw Failure("Capture pool was not initially empty.") }
        let invalid = DesktopContext(appPID: getpid(), windowID: kCGNullWindowID, frame: .zero)
        do {
            _ = try await pool.acquire(context: invalid)
            throw Failure("Capture accepted an empty frame.")
        } catch DesktopStateEngine.Failure.staleWindow {}
        guard await pool.misses == 1, await pool.activeStreamCount == 0 else {
            throw Failure("Failed capture left a stream or lost a miss.")
        }
        if CGPreflightScreenCaptureAccess(), let context = try? DesktopStateEngine.frontmost(),
           context.windowID != kCGNullWindowID, context.appPID != getpid() {
            let cold = try await pool.acquire(context: context)
            await pool.invalidate(windowID: kCGNullWindowID)
            let warm = try await pool.acquire(context: context)
            guard !cold.reused, warm.reused, cold.stream === warm.stream,
                  warm.frame.sequence >= cold.frame.sequence, warm.frame.screenFrame == context.frame,
                  await pool.activeStreamCount == 1, await pool.hits == 1, await pool.misses == 2,
                  await pool.reuseRate == 1.0 / 3.0 else { throw Failure("Warm capture was not reused.") }
        } else {
            print("Live capture check skipped because no capturable foreground window is available.")
        }
    }
}
