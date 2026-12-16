import Foundation
import MachShared
import Synchronization

/// Short-lived observation hints. Menu invocation still validates the live AX path.
package final class MenuBarCache: Sendable {
    private struct Entry: Sendable {
        let generation: UInt64
        var timestamp: UInt64
        var pending: DispatchGroup?
        var summary = ""
    }

    private struct State {
        var generation: UInt64 = 0
        var entries: [pid_t: Entry] = [:]
    }

    private let state = Mutex(State())
    private let now: @Sendable () -> UInt64
    private let read: @Sendable (pid_t) -> [MenuItemEntry]

    package init(now: @escaping @Sendable () -> UInt64 = { MachClock.nowNanos() },
                 read: @escaping @Sendable (pid_t) -> [MenuItemEntry] = { MenuBarObserver.readMenuSummary(pid: $0) }) {
        self.now = now
        self.read = read
    }

    package func summary(for pid: pid_t, forceRefresh: Bool = false) -> String {
        guard pid > 0, !Task.isCancelled else { return "" }
        let (entry, shouldRead) = state.withLock { state in
            let timestamp = now()
            if !forceRefresh, let cached = state.entries[pid],
               timestamp &- cached.timestamp < 8_000_000_000 {
                return (cached, false)
            }
            if state.entries[pid] == nil, state.entries.count >= 16,
               let oldest = state.entries.min(by: { $0.value.generation < $1.value.generation }) {
                state.entries.removeValue(forKey: oldest.key)
            }
            state.generation &+= 1
            let pending = DispatchGroup()
            pending.enter()
            let entry = Entry(generation: state.generation, timestamp: timestamp, pending: pending)
            state.entries[pid] = entry
            return (entry, true)
        }
        guard let pending = entry.pending else { return entry.summary }
        if !shouldRead {
            // Share one of the observer's two reader slots. Keep the wait
            // outside the lock and within the observer's own time budget.
            _ = pending.wait(timeout: .now() + .milliseconds(25))
            return state.withLock { $0.entries[pid]?.summary ?? "" }
        }

        // AX can stall. A refresh, eviction or invalidation during this read
        // takes precedence when publishing the result.
        defer { pending.leave() }
        let summary = MenuBarObserver.compactSummary(entries: read(pid))
        state.withLock { state in
            guard state.entries[pid]?.pending === pending else { return }
            state.entries[pid] = Entry(generation: entry.generation, timestamp: now(), summary: summary)
        }
        return summary
    }

    package func invalidate(pid: pid_t) {
        state.withLock { $0.entries[pid] = nil }
    }

    package func clear() {
        state.withLock { $0.entries.removeAll() }
    }
}
