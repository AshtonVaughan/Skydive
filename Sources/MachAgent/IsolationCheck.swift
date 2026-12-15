import AppKit
import CoreVideo
import MachCore

/// Show an intentionally shareable marker. It must be absent even while a
/// display capture is live, independent of legacy per-window sharing flags.
@MainActor
func checkCaptureIsolation() async throws {
    guard CGPreflightScreenCaptureAccess() else {
        print("Live display exclusion test skipped — Screen Recording is unavailable.")
        return
    }
    let capture = try ScreenCapturePipeline(device: metalDevice())
    let display = CGDisplayBounds(CGMainDisplayID())
    let marker = NSPanel(contentRect: CGRect(x: display.midX - 18, y: display.midY - 18, width: 36, height: 36),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    marker.ignoresMouseEvents = true
    marker.level = .floating
    marker.hasShadow = false
    marker.backgroundColor = .magenta
    marker.sharingType = .readOnly
    marker.orderFrontRegardless()
    defer { marker.close() }
    func checkSurface() async throws {
        try await onWorker {
            guard let frame = try capture.nextFrame(timeoutMs: 1500),
                  CVPixelBufferLockBaseAddress(frame.pixelBuffer, .readOnly) == kCVReturnSuccess else {
                throw AgentError("No display frame available for isolation check.")
            }
            let buffer = frame.pixelBuffer
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw AgentError("Missing display surface.") }
            let offset = CVPixelBufferGetHeight(buffer) / 2 * CVPixelBufferGetBytesPerRow(buffer)
                + CVPixelBufferGetWidth(buffer) / 2 * 4
            let pixel = base.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
            if pixel[0] > 220 && pixel[1] < 40 && pixel[2] > 220 {
                throw AgentError("A shareable overlay leaked into display capture.")
            }
        }
    }
    func refresh() async throws {
        let previous = await capture.filterUpdates
        ScreenCapturePipeline.overlayWindowsDidChange()
        for _ in 0..<100 {
            if await capture.filterUpdates > previous { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw AgentError("No display filter refresh after overlay change.")
    }
    try await capture.start(windowTitle: nil, fps: 60)
    do {
        try await checkSurface()
        marker.orderOut(nil)
        try await refresh()
        marker.orderFrontRegardless()
        try await refresh()
        try await checkSurface()
    } catch {
        await capture.stop()
        throw error
    }
    await capture.stop()
    print("Display filter excluded a shareable marker before and after panel close/reopen.")
}
