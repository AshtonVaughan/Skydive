import Foundation
import MachCore
import MachShared

@available(macOS 26.0, *)
func react(_ config: ReactOptions) async throws {
    try requireCapture()
    let device = try metalDevice()
    let input = NativeInputController(minReclickMs: config.minReclickMs)
    let signals = [SIGINT, SIGTERM].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .userInteractive))
        source.setEventHandler { input.abort() }
        source.resume()
        return source
    }
    defer {
        for source in signals { source.cancel() }
        signal(SIGINT, SIG_DFL)
        signal(SIGTERM, SIG_DFL)
    }

    let engine = try MetalPerceptionEngine(device: device)
    let capture = try ScreenCapturePipeline(device: device)
    if !config.dryRun { try input.startMonitoring() }
    defer { input.stopMonitoring() }
    print("\(config.dryRun ? "Dry run" : "Live control") on \(config.windowTitle ?? "main display") " +
          "at up to \(config.fps) fps for \(config.duration)s. Ctrl+C stops control.")
    fflush(stdout)
    try await capture.start(windowTitle: config.windowTitle, fps: config.fps)
    do {
        try await onWorker {
            var loop = ReactionLoop(engine: engine, capture: capture, input: input, config: config)
            try loop.run()
        }
    } catch {
        await capture.stop()
        throw error
    }
    await capture.stop()
    if input.aborted { print("Stopped on signal or user takeover.") }
}

@available(macOS 26.0, *)
private struct ReactionLoop {
    let engine: MetalPerceptionEngine
    let capture: ScreenCapturePipeline
    let input: NativeInputController
    let config: ReactOptions
    var metrics = Telemetry()
    var previous: VisualTarget?
    var lastBounds: CGRect?
    let start = MachClock.nowNanos()

    var running: Bool {
        !input.aborted && MachClock.elapsedMs(since: start) < config.duration * 1_000
    }

    mutating func run() throws {
        defer { metrics.report(capture, push: config.push, final: true) }
        while running {
            try autoreleasepool {
                if let frame = try capture.nextFrame(timeoutMs: 8), running {
                    try process(frame)
                }
            }
            metrics.report(capture, push: config.push)
        }
    }

    mutating func process(_ frame: CapturedFrame) throws {
        let lease = input.lease()
        if input.yielded {
            previous = nil
            engine.reset()
            input.resumeIfIdle()
            return // Never reuse the frame that preceded resumption.
        }
        if let lastBounds, lastBounds != frame.screenFrame {
            previous = nil
            engine.reset()
        }
        lastBounds = frame.screenFrame
        let detection = try engine.detect(in: frame.texture, content: frame.contentPixels,
                                          insetTop: config.inset, previousTarget: previous,
                                          dirtyRects: frame.dirtyRects)
        var decisionNs = MachClock.nowNanos()
        defer { metrics.frame(frame, detection: detection, decisionNs: decisionNs) }
        if detection.previousDisappeared {
            input.noteDisappearance()
            previous = nil
        }
        guard let target = detection.target, running else { return }
        previous = target
        let pixel = target.clickPoint
        let screen = frame.screenPoint(pixel)
        metrics.candidates += 1
        if config.dryRun && metrics.candidates <= 5 {
            let point = String(format: "(%.1f, %.1f)", screen.x, screen.y)
            print("frame=\(frame.sequence) candidate=\(point) pixels=\(target.pixelCount)")
        }
        // Live window capture checks receiver ID and exact capture bounds in
        // the controller's single WindowServer snapshot immediately before HID.
        guard frame.contentPixels.contains(pixel), pixel.y >= frame.contentPixels.minY + CGFloat(config.inset),
              frame.screenFrame.contains(screen), running,
              (!config.dryRun && frame.windowID != nil) || frame.isClickSafe(at: screen) else {
            metrics.blocked += 1
            decisionNs = MachClock.nowNanos()
            return
        }
        // A newer surface could have arrived during the GPU pass or hit
        // test. Reacquire on that surface, never dispatch the stale estimate.
        guard frame.sequence == UInt64(capture.capturedCount) else {
            engine.reset()
            metrics.blocked += 1
            decisionNs = MachClock.nowNanos()
            return
        }
        decisionNs = MachClock.nowNanos()
        if !config.dryRun {
            do {
                let clicked = try input.withLease(lease) {
                    try input.click(at: screen, expectedWindowID: frame.windowID,
                                    expectedWindowFrame: frame.windowID == nil ? nil : frame.screenFrame)
                }
                guard clicked else { return }
            } catch is InputRevoked {
                previous = nil
                engine.reset()
                return
            } catch let block as InputGuardBlocked {
                metrics.blocked += 1
                throw block
            }
            metrics.click(frame, start: decisionNs, end: MachClock.nowNanos())
        }
    }
}
