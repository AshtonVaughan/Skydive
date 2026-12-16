import Foundation
import MachCore
import MachShared

/// A deliberately separate, read-only path. Its only collaborators are
/// window capture, Metal, local Vision and a short notification for the HUD.
/// Re-attaches automatically when the frontmost window changes or resizes.
@MainActor
func observeLocally(onChange: @escaping @MainActor @Sendable (String) -> Void) async throws {
    try requireCapture()
    let device = try metalDevice()
    let reduction = try await onWorker { try ObservationImage(device: device) }
    var lastAlert: UInt64 = 0

    while !Task.isCancelled {
        let context: DesktopContext
        do {
            context = try DesktopStateEngine.frontmost()
        } catch {
            try await Task.sleep(for: .milliseconds(250))
            continue
        }
        let capture = try ScreenCapturePipeline(device: device)
        do {
            try await capture.start(windowID: context.windowID, fps: 60)
        } catch {
            await capture.stop()
            try await Task.sleep(for: .milliseconds(250))
            continue
        }
        onChange("Watching " + (context.appName.isEmpty ? "desktop" : context.appName))
        var previous: CapturedFrame?
        var words = [String]()
        var reobserve = false
        do {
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
        } catch DesktopStateEngine.Failure.staleWindow {
            reobserve = true
        } catch is CancellationError {
            await capture.stop()
            throw CancellationError()
        } catch {
            await capture.stop()
            throw error
        }
        await capture.stop()
        if reobserve && !Task.isCancelled {
            try await Task.sleep(for: .milliseconds(150))
        }
    }
}

/// Captures one local read-only snapshot of the frontmost window and returns a
/// concise summary of what is visible (no cloud calls and no synthetic input).
@MainActor
func observeSnapshotSummary(for prompt: String) async throws -> String {
    try requireCapture()
    let context = try DesktopStateEngine.frontmost()
    let device = try metalDevice()
    let capture = try ScreenCapturePipeline(device: device)
    try await capture.start(windowID: context.windowID, fps: 60)
    let labels: [String]
    do {
        labels = try await onWorker {
            guard let frame = try capture.nextFrame(timeoutMs: 800) else { return [] }
            return try DesktopStateEngine.recognizeText(frame.pixelBuffer, in: context, level: .fast,
                                                        screenRect: frame.screenRect).map(\.text)
        }
    } catch {
        await capture.stop()
        throw error
    }
    await capture.stop()

    let appTitle = context.title.isEmpty ? context.appName : "\(context.appName) — \(context.title)"
    let unique = labels.reduce(into: [String]()) { out, text in
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty && !out.contains(clean) { out.append(clean) }
    }
    let queryTerms = prompt.lowercased()
        .split { !$0.isLetter && !$0.isNumber }
        .map(String.init)
        .filter { $0.count >= 3 && !["what", "show", "tell", "this", "that", "here", "screen", "window", "observe"].contains($0) }
    let matches = queryTerms.isEmpty ? [] : unique.filter { line in
        let low = line.lowercased()
        return queryTerms.contains(where: low.contains)
    }
    let excerpt = (matches.isEmpty ? unique : matches).prefix(6).joined(separator: " · ")
    if excerpt.isEmpty {
        return "Observing \(appTitle) (no readable text detected)."
    }
    let summary = "Observing \(appTitle): \(excerpt)"
    return summary.count <= 260 ? summary : String(summary.prefix(259)) + "…"
}
