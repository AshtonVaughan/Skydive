import ApplicationServices
import Foundation
import MachCore
import MachShared
import Vision

/// Use a separate GCD worker for blocking GPU, capture and OCR work.
func onWorker<T>(_ operation: @escaping () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInteractive).async {
            continuation.resume(with: Result { try operation() })
        }
    }
}

private func snapshot(_ context: DesktopContext) async throws -> CapturedFrame {
    try requireCapture()
    guard context.windowID != kCGNullWindowID else { throw AgentError("No capture ID for the focused window.") }
    let capture = try ScreenCapturePipeline(device: metalDevice())
    try await capture.start(windowID: context.windowID, fps: 60)
    let frame: CapturedFrame?
    do {
        frame = try await onWorker { try capture.nextFrame(timeoutMs: 2_000) }
    } catch {
        await capture.stop()
        throw error
    }
    await capture.stop()
    guard let frame else { throw AgentError("Timed out waiting for the focused window.") }
    guard try DesktopStateEngine.frontmost() == context else { throw DesktopStateEngine.Failure.staleWindow }
    return frame
}

private func recognize(_ frame: CapturedFrame, context: DesktopContext, accurate: Bool) async throws -> [TrackedObject] {
    let items = try await onWorker {
        try DesktopStateEngine.recognizeText(frame.pixelBuffer, in: context,
                                             level: accurate ? .accurate : .fast, screenRect: frame.screenRect)
    }
    guard try DesktopStateEngine.frontmost() == context else { throw DesktopStateEngine.Failure.staleWindow }
    PersistentDesktopState.shared.observe(items, in: context, source: .ocr)
    return items
}

func inspectDesktop(accurate: Bool) async throws {
    let context = try DesktopStateEngine.frontmost()
    print("\(context.appName) pid=\(context.appPID) window=\(context.windowID) \(context.title.debugDescription) \(context.frame)")
    do {
        let items = try DesktopStateEngine.accessibilityTargets(in: context)
        print("AX targets=\(items.count)")
        for item in items { print("  \(item.role) \(item.text.debugDescription) \(item.frame)") }
    } catch {
        print("AX unavailable. \(error.localizedDescription)")
    }
    let frame = try await snapshot(context)
    let start = MachClock.nowNanos()
    let words = try await recognize(frame, context: context, accurate: accurate)
    let elapsed = String(format: "%.2f", MachClock.elapsedMs(since: start))
    print("Vision \(accurate ? "accurate" : "fast") \(elapsed) ms, lines=\(words.count)")
    for item in words.prefix(12) { print("  \(item.text.debugDescription) \(item.frame)") }
}
