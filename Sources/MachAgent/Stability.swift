import Darwin
import Foundation
import MachCore
import MachShared
import Synchronization

private struct StabilityOptions {
    var duration = 30.0
    var fps = 60
    var pushDashboard = false

    init(_ arguments: ArraySlice<String>) throws {
        var args = arguments
        while let option = args.popFirst() {
            switch option {
            case "--duration":
                guard let value = args.popFirst(), let seconds = Double(value),
                      seconds > 0, (seconds * 1_000).isFinite else {
                    throw AgentError("Stability duration must be positive and finite.")
                }
                duration = seconds
            case "--fps":
                guard let value = args.popFirst(), let rate = Int(value), (60...120).contains(rate) else {
                    throw AgentError("Stability FPS must be an integer from 60 to 120.")
                }
                fps = rate
            case "--push-dashboard": pushDashboard = true
            default: throw AgentError("Unsupported stability option \(option).")
            }
        }
    }
}

private struct ProcessSample: Encodable {
    let elapsedSeconds: Double
    let footprintMB: Double
    let thermalState: String
    let processedFrames: Int
    let droppedObsoleteFrames: Int

    init(elapsed: Double, processed: Int, drops: Int) throws {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { throw AgentError("TASK_VM_INFO failed (\(status)).") }
        elapsedSeconds = elapsed
        footprintMB = Double(info.phys_footprint) / 1_000_000
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermalState = "nominal"
        case .fair: thermalState = "fair"
        case .serious: thermalState = "serious"
        case .critical: thermalState = "critical"
        @unknown default: thermalState = "unknown"
        }
        processedFrames = processed
        droppedObsoleteFrames = drops
    }
}

private struct HalfMeasurements: Encodable {
    private(set) var frameCount = 0
    private(set) var meanMs = 0.0

    mutating func add(_ ms: Double) {
        frameCount += 1
        meanMs += (ms - meanMs) / Double(frameCount)
    }
}

/// Retain one day of per-second samples and a uniform reservoir of GPU timings.
/// The half means and capture counts always cover every measured frame.
private struct StabilityMeasurements {
    let warmupGpuMs: Double
    let width, height: Int
    var first = HalfMeasurements()
    var second = HalfMeasurements()
    var gpu = [Double]()
    var samples = [ProcessSample]()
    var sampleCount = 0
    var interrupted = false
    var processed: Int { first.frameCount + second.frameCount }

    mutating func record(_ ms: Double, firstHalf: Bool) {
        if firstHalf { first.add(ms) } else { second.add(ms) }
        if gpu.count < 65_536 {
            gpu.append(ms)
        } else {
            let slot = Int.random(in: 0..<processed)
            if slot < gpu.count { gpu[slot] = ms }
        }
    }

    mutating func sample(_ elapsed: Double, drops: Int) throws {
        let sample = try ProcessSample(elapsed: elapsed, processed: processed, drops: drops)
        if samples.count < 86_401 {
            samples.append(sample)
        } else {
            // Preserve the baseline at index zero even during multi-day runs.
            samples[1 + (sampleCount - 1) % (samples.count - 1)] = sample
        }
        sampleCount += 1
    }
}

private struct StabilityReport: Encodable {
    enum Status: String, Encodable {
        case passed, interrupted
        case droppedFrames = "dropped-frames"
        case insufficientFrames = "insufficient-frames"
    }

    let suite = "F"
    let name = "ScreenCaptureKit + Metal 4 full-frame GPU diff"
    let startedAt: Date
    let requestedDurationSeconds, durationSeconds: Double
    let fps: Int
    let width, height: Int
    let device: String
    let status: Status
    let capturedFrames, processedFrames, droppedObsoleteFrames: Int
    let unmeasuredFrames: Int
    let measuredFPS: Double
    let zeroDroppedObsoleteFrames: Bool
    let warmupFrames = 1
    let warmupGpuMs: Double
    let memoryMetric = "task_vm_info.phys_footprint / 1000000"
    let startMB, endMB, memoryDriftMB: Double
    let thermalState: String
    let sampleCount: Int
    let samples: [ProcessSample]
    let gpuDiff: LatencyStats
    let firstHalf, secondHalf: HalfMeasurements
    let gpuDriftMs, gpuDriftPct: Double?

    init(_ run: StabilityMeasurements, options: StabilityOptions, capture: ScreenCapturePipeline,
         device: String, startedAt: Date) throws {
        samples = run.samples.sorted { $0.elapsedSeconds < $1.elapsedSeconds }
        guard let start = samples.first, let end = samples.last else { throw AgentError("No process samples.") }
        self.startedAt = startedAt
        self.device = device
        requestedDurationSeconds = options.duration
        durationSeconds = end.elapsedSeconds
        fps = options.fps
        width = run.width
        height = run.height
        capturedFrames = capture.capturedCount
        processedFrames = run.processed
        droppedObsoleteFrames = capture.droppedCount
        // A surface can arrive between the deadline and SCStream shutdown.
        // It was neither measured nor displaced by a newer surface.
        unmeasuredFrames = capturedFrames - processedFrames - droppedObsoleteFrames - warmupFrames
        measuredFPS = durationSeconds > 0 ? Double(processedFrames) / durationSeconds : 0
        zeroDroppedObsoleteFrames = droppedObsoleteFrames == 0
        warmupGpuMs = run.warmupGpuMs
        startMB = start.footprintMB
        endMB = end.footprintMB
        memoryDriftMB = endMB - startMB
        thermalState = end.thermalState
        sampleCount = run.sampleCount
        gpuDiff = LatencyStats.compute(from: run.gpu)
        firstHalf = run.first
        secondHalf = run.second
        let comparable = firstHalf.frameCount > 0 && secondHalf.frameCount > 0 && !run.interrupted
        gpuDriftMs = comparable ? secondHalf.meanMs - firstHalf.meanMs : nil
        gpuDriftPct = firstHalf.meanMs > 0 ? gpuDriftMs.map { 100 * $0 / run.first.meanMs } : nil
        if run.interrupted { status = .interrupted }
        else if !zeroDroppedObsoleteFrames { status = .droppedFrames }
        else { status = comparable ? .passed : .insufficientFrames }
    }

    func save(push: Bool) throws {
        let directory = URL(fileURLWithPath: "benchmarks", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let timestamp = Int64(startedAt.timeIntervalSince1970 * 1_000)
        let file = directory.appendingPathComponent("benchF-stability-\(timestamp).json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: file, options: .atomic)
        let change = gpuDriftMs.map { String(format: "%+.4f ms", $0) } ?? "unavailable"
        let memory = String(format: "%+.3f MB", memoryDriftMB)
        let notes = "\(status.rawValue), \(processedFrames) measured frames, \(droppedObsoleteFrames) obsolete drops, " +
                    "memory drift \(memory), thermal \(thermalState), GPU mean drift \(change)"
        print("Benchmark F \(notes)")
        if gpuDiff.count > 0 {
            print("GPU diff avg/p50/p95 ms \(gpuDiff.meanMs)/\(gpuDiff.medianMs)/\(gpuDiff.p95Ms)")
        }
        print(file.path)
        if push, status != .interrupted, gpuDiff.count > 0 {
            DashboardClient.shared.recordBenchmark(suite: suite, name: name, agent: "mach-agent", stats: gpuDiff,
                config: "\(device), \(width)x\(height), \(fps) fps limit, \(requestedDurationSeconds)s, 1 warmup frame",
                notes: notes)
        }
    }
}

private final class StabilityStop: Sendable {
    private let flag = Atomic(false)
    var requested: Bool { flag.load(ordering: .acquiring) }
    func stop() { flag.store(true, ordering: .releasing) }
}

@available(macOS 26.0, *)
private func measureStability(_ options: StabilityOptions, capture: ScreenCapturePipeline,
                              engine: MetalPerceptionEngine, stop: StabilityStop) throws -> StabilityMeasurements {
    // Allocate the resolution-dependent Metal buffers on a real frame before
    // measuring footprint drift. The warm-up's time and any drops are reported.
    let waiting = MachClock.nowNanos()
    var run: StabilityMeasurements
    while true {
        guard !stop.requested else { throw CancellationError() }
        guard MachClock.elapsedMs(since: waiting) < 3_000 else { throw AgentError("No initial display frame.") }
        if let warm = try autoreleasepool(invoking: { () throws -> StabilityMeasurements? in
            guard let frame = try capture.nextFrame(timeoutMs: 20) else { return nil }
            let result = try engine.detect(in: frame.texture, content: frame.contentPixels)
            return StabilityMeasurements(warmupGpuMs: result.gpuMs, width: frame.texture.width, height: frame.texture.height)
        }) {
            run = warm
            break
        }
    }

    let start = MachClock.nowNanos()
    func elapsed() -> Double { MachClock.elapsedMs(since: start) / 1_000 }
    try run.sample(0, drops: capture.droppedCount)
    var nextSample = 1.0
    while !stop.requested {
        let now = elapsed()
        if now >= options.duration { break }
        if now >= nextSample {
            try run.sample(now, drops: capture.droppedCount)
            nextSample = floor(now) + 1
        }
        // Wake on sample boundaries even if ScreenCaptureKit is idle. Never
        // replay an unchanged surface to fill the nominal frame budget.
        let wait = min(20, ceil((min(nextSample, options.duration) - now) * 1_000))
        try autoreleasepool {
            guard let frame = try capture.nextFrame(timeoutMs: Int(wait)), !stop.requested else { return }
            let timestamp = Double(max(frame.captureNs, start) - start) / 1e9
            guard timestamp < options.duration else { return }
            guard frame.texture.width == run.width, frame.texture.height == run.height else {
                throw AgentError("Display resolution changed during Benchmark F.")
            }
            // Compare equal-sized workloads in both halves, independent of damage.
            let result = try engine.detect(in: frame.texture, content: frame.contentPixels)
            run.record(result.gpuMs, firstHalf: timestamp < options.duration / 2)
        }
    }
    run.interrupted = stop.requested
    try run.sample(elapsed(), drops: capture.droppedCount)
    return run
}

func runStability(_ arguments: ArraySlice<String>) async throws {
    let options = try StabilityOptions(arguments)
    guard #available(macOS 26.0, *) else { throw AgentError("Metal 4 requires macOS 26 or later.") }
    try requireCapture()
    let device = try metalDevice()
    let engine = try MetalPerceptionEngine(device: device)
    let capture = try ScreenCapturePipeline(device: device)
    let stop = StabilityStop()
    let signals = [SIGINT, SIGTERM].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .userInteractive))
        source.setEventHandler { stop.stop() }
        source.resume()
        return source
    }
    defer {
        for source in signals { source.cancel() }
        signal(SIGINT, SIG_DFL)
        signal(SIGTERM, SIG_DFL)
    }
    try await capture.start(windowTitle: nil, fps: options.fps)
    let startedAt = Date()
    let run: StabilityMeasurements
    do {
        run = try await withTaskCancellationHandler {
            try await onWorker { try measureStability(options, capture: capture, engine: engine, stop: stop) }
        } onCancel: { stop.stop() }
    } catch {
        await capture.stop()
        throw error
    }
    await capture.stop()
    let report = try StabilityReport(run, options: options, capture: capture, device: device.name, startedAt: startedAt)
    try report.save(push: options.pushDashboard)
    if report.status == .droppedFrames { throw AgentError("Obsolete frames dropped during Benchmark F.") }
    if report.status == .insufficientFrames { throw AgentError("GPU drift requires captured frames in both halves.") }
}
