import Foundation
import MachCore
import MachShared

/// A deliberately separate, read-only path. Its only collaborators are
/// window capture, Metal, local Vision and a short notification for the HUD.
@MainActor
func observeLocally(onChange: @escaping @MainActor @Sendable (String) -> Void) async throws {
    try requireCapture()
    let context = try DesktopStateEngine.frontmost()
    let device = try metalDevice()
    let capture = try ScreenCapturePipeline(device: device)
    let reduction = try await onWorker { try ObservationImage(device: device) }
    try await capture.start(windowID: context.windowID, fps: 60)
    do {
        onChange("Watching " + context.appName)
        var previous: CapturedFrame?
        var words = [String]()
        var lastAlert: UInt64 = 0
        while !Task.isCancelled {
            let reference = previous
            let update = try await onWorker { () -> (CapturedFrame, [String], Double)? in
                guard let frame = try capture.nextFrame(timeoutMs: 160) else { return nil }
                guard frame.windowID == context.windowID, frame.screenFrame == context.frame else {
                    throw DesktopStateEngine.Failure.staleWindow
                }
                let delta = try reduction.measure(frame.texture, bounds: frame.contentPixels,
                    previous: reference?.texture, priorBounds: reference?.contentPixels).visualDeltaPct
                guard reference == nil || delta > 0 else { return nil }
                let labels = try DesktopStateEngine.recognizeText(frame.pixelBuffer, in: context, level: .fast,
                                                                   screenRect: frame.screenRect).map(\.text)
                return (frame, labels, delta)
            }
            try Task.checkCancellation()
            guard let (frame, labels, delta) = update else { continue }
            if previous != nil, (words != labels || delta >= 0.02),
               MachClock.elapsedMs(since: lastAlert) > 650 {
                onChange(words != labels ? "Visible text changed" : String(format: "Visual change · %.2f%%", delta))
                lastAlert = MachClock.nowNanos()
            }
            previous = frame
            words = labels
            try await Task.sleep(for: .milliseconds(130))
        }
    } catch {
        await capture.stop()
        throw error
    }
    await capture.stop()
}
