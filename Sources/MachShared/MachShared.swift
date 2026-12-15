import Foundation
import CoreGraphics

// MARK: - Monotonic High-Resolution Clock
public enum MachClock {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    /// Monotonic nanoseconds since boot (immune to wall-clock adjustments).
    @inline(__always)
    public static func nowNanos() -> UInt64 {
        let ticks = mach_continuous_time()
        return (ticks &* UInt64(timebase.numer)) / UInt64(timebase.denom)
    }

    /// Monotonic milliseconds as Double.
    @inline(__always)
    public static func nowMs() -> Double {
        Double(nowNanos()) / 1_000_000.0
    }

    @inline(__always)
    public static func elapsedMs(since startNanos: UInt64) -> Double {
        Double(nowNanos() &- startNanos) / 1_000_000.0
    }
}

// MARK: - Statistical Summary
public struct LatencyStats: Codable, Sendable {
    public let count: Int
    public let meanMs: Double
    public let medianMs: Double
    public let p90Ms: Double
    public let p95Ms: Double
    public let p99Ms: Double
    public let minMs: Double
    public let maxMs: Double
    public let stdDevMs: Double

    public static func compute(from samples: [Double]) -> LatencyStats {
        guard !samples.isEmpty else {
            return LatencyStats(count: 0, meanMs: 0, medianMs: 0, p90Ms: 0, p95Ms: 0, p99Ms: 0, minMs: 0, maxMs: 0, stdDevMs: 0)
        }
        let sorted = samples.sorted()
        let n = sorted.count
        let sum = sorted.reduce(0, +)
        let mean = sum / Double(n)
        let variance = sorted.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) } / Double(n)

        func percentile(_ p: Double) -> Double {
            if n == 1 { return sorted[0] }
            let idx = p * Double(n - 1)
            let lo = Int(floor(idx))
            let hi = Int(ceil(idx))
            let frac = idx - Double(lo)
            return sorted[lo] * (1.0 - frac) + sorted[hi] * frac
        }

        return LatencyStats(
            count: n,
            meanMs: (mean * 100).rounded() / 100,
            medianMs: (percentile(0.50) * 100).rounded() / 100,
            p90Ms: (percentile(0.90) * 100).rounded() / 100,
            p95Ms: (percentile(0.95) * 100).rounded() / 100,
            p99Ms: (percentile(0.99) * 100).rounded() / 100,
            minMs: (sorted[0] * 100).rounded() / 100,
            maxMs: (sorted[n - 1] * 100).rounded() / 100,
            stdDevMs: (sqrt(variance) * 100).rounded() / 100
        )
    }
}

// MARK: - Live Dashboard Client
public final class DashboardClient {
    public static let shared = DashboardClient()
    public let baseURL: String
    private let session: URLSession

    public init(baseURL: String = ProcessInfo.processInfo.environment["DASHBOARD_URL"] ?? "http://127.0.0.1:4789") {
        self.baseURL = baseURL
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 3.0
        cfg.timeoutIntervalForResource = 5.0
        self.session = URLSession(configuration: cfg)
    }

    public func postSync(path: String, payload: [String: Any]) {
        guard let url = URL(string: baseURL + path),
              let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        let sem = DispatchSemaphore(value: 0)
        session.dataTask(with: req) { _, _, _ in sem.signal() }.resume()
        _ = sem.wait(timeout: .now() + 2.5)
    }

    public func postAsync(path: String, payload: [String: Any]) {
        guard let url = URL(string: baseURL + path),
              let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        session.dataTask(with: req) { _, _, _ in }.resume()
    }

    public func recordPipelineStage(id: String, measuredMs: Double, note: String = "") {
        postSync(path: "/api/pipeline/\(id)", payload: [
            "measuredMs": (measuredMs * 100).rounded() / 100,
            "note": note
        ])
    }

    public func recordBenchmark(
        suite: String,
        name: String,
        tag: String = "measured",
        agent: String = "orchestrator",
        stats: LatencyStats,
        cpm: Double? = nil,
        accuracyPct: Double? = nil,
        wrongClicksPerMin: Double? = nil,
        config: String = "",
        notes: String = ""
    ) {
        var payload: [String: Any] = [
            "suite": suite,
            "name": name,
            "tag": tag,
            "agent": agent,
            "meanMs": stats.meanMs,
            "medianMs": stats.medianMs,
            "p95Ms": stats.p95Ms,
            "p99Ms": stats.p99Ms,
            "config": config,
            "notes": notes
        ]
        if let cpm { payload["cpm"] = (cpm * 10).rounded() / 10 }
        if let accuracyPct { payload["accuracyPct"] = (accuracyPct * 100).rounded() / 100 }
        if let wrongClicksPerMin { payload["wrongClicksPerMin"] = (wrongClicksPerMin * 10).rounded() / 10 }
        postSync(path: "/api/benchmark", payload: payload)
    }

    public func log(agent: String, title: String, message: String, kind: String = "info") {
        postAsync(path: "/api/log", payload: [
            "agent": agent,
            "title": title,
            "message": message,
            "kind": kind
        ])
    }
}
