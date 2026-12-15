import Foundation
import MachCore
import MachShared

/// Bounded, rolling latency samples. Counts cover the entire session.
private struct Series {
    private var values = [Double]()
    private var index = 0
    mutating func add(_ ms: Double) {
        guard ms.isFinite, ms >= 0 else { return }
        if values.count < 4_096 { values.append(ms) }
        else {
            values[index] = ms
            index = (index + 1) % values.count
        }
    }

    var stats: LatencyStats { LatencyStats.compute(from: values) }
}

struct Telemetry {
    private var acquisition = Series(), gpu = Series(), roi = Series(), control = Series()
    private var dispatch = Series(), toClick = Series(), fromDisplay = Series(), wall = Series()
    private var tracking = Series()
    private var processed = 0, clicks = 0
    private var lastUpdate = MachClock.nowNanos()
    private let reporting = DispatchQueue(label: "mach.telemetry", qos: .utility)
    private let publishing = DispatchGroup()
    var candidates = 0
    var blocked = 0

    mutating func frame(_ frame: CapturedFrame, detection: VisualDetection, decisionNs: UInt64) {
        processed += 1
        if let latency = frame.displayToCaptureMs { acquisition.add(latency) }
        gpu.add(detection.gpuMs)
        if detection.trackingMs > 0 { tracking.add(detection.trackingMs) }
        wall.add(detection.submitToCompletionMs)
        roi.add(detection.extractionMs)
        control.add(Double(decisionNs &- frame.captureNs) / 1_000_000)
    }

    mutating func click(_ frame: CapturedFrame, start: UInt64, end: UInt64) {
        clicks += 1
        dispatch.add(Double(end &- start) / 1_000_000)
        let elapsed = Double(end &- frame.captureNs) / 1_000_000
        toClick.add(elapsed)
        if let latency = frame.displayToCaptureMs { fromDisplay.add(latency + elapsed) }
    }

    mutating func report(_ capture: ScreenCapturePipeline, push: Bool, final: Bool = false) {
        guard final || MachClock.elapsedMs(since: lastUpdate) >= 1_000 else { return }
        lastUpdate = MachClock.nowNanos()
        let captured = capture.capturedCount, dropped = capture.droppedCount
        let counts = "captured=\(captured) processed=\(processed) dropped-obsolete=\(dropped) " +
                     "candidates=\(candidates) blocked=\(blocked) clicks=\(clicks)"
        let samples = [
            ("frame-acq", acquisition, "display to capture callback"),
            ("gpu-diff", gpu, "Metal 4 GPU execution"),
            ("dirty-roi", roi, "tile component extraction"),
            ("ctrl-loop", control, "callback to dispatch decision"),
            ("input-disp", dispatch, "move, down and up"),
            ("detect-to-click", toClick, "callback to completed post"),
            ("display-to-click", fromDisplay, "display timestamp to completed post"),
            ("gpu-wall", wall, "submit through feedback"),
            ("gpu-track", tracking, "GPU template search")
        ]
        let group = publishing
        reporting.async {
            var summary = [String]()
            for (id, series, description) in samples {
                let s = series.stats
                guard s.count > 0 else {
                    summary.append("\(id)=n/a")
                    continue
                }
                let percentiles = "\(s.meanMs)/\(s.medianMs)/\(s.p95Ms)"
                summary.append("\(id)=\(percentiles)")
                if push && ["frame-acq", "gpu-diff", "dirty-roi", "ctrl-loop", "input-disp"].contains(id) {
                    DispatchQueue.global(qos: .utility).async(group: group) {
                        DashboardClient.shared.recordPipelineStage(id: id, measuredMs: s.meanMs,
                            note: "\(description), avg/p50/p95 ms \(percentiles), n=\(s.count)")
                    }
                }
            }
            print("\(counts) | ms avg/p50/p95 " + summary.joined(separator: " "))
            fflush(stdout)
        }
        if final {
            reporting.sync {}
            _ = group.wait(timeout: .now() + 3)
        }
    }
}
