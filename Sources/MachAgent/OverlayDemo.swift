import AppKit
import MachCore

/// A local, visual-only timeline. No controller, speech session, app
/// activation, screen recording or input monitoring is needed for this demo.
@MainActor
func runOverlayDemo(_ arguments: ArraySlice<String>) throws {
    let duration: Double
    if arguments.isEmpty {
        duration = 5
    } else if arguments.count == 2, arguments.first == "--duration",
              let seconds = arguments.last.flatMap(Double.init), seconds.isFinite, seconds > 0, seconds <= 86_400 {
        duration = seconds
    } else {
        throw AgentError("Use overlay-demo [--duration <seconds>].")
    }
    let app = NSApplication.shared
    guard app.setActivationPolicy(.accessory) else {
        throw AgentError("An active macOS desktop is required for the overlay demo.")
    }
    let playback = Task { @MainActor in
        defer { app.terminate(nil) }
        try await playOverlayDemo(duration: duration)
    }
    withExtendedLifetime(playback) { app.run() }
}

/// The desktop app already has an event loop. Its menu runs just the
/// timeline, without changing activation policy or terminating the app.
@MainActor
func playOverlayDemo(duration: Double = 5) async throws {
    guard let area = NSScreen.main?.visibleFrame else { throw AgentError("No display is available.") }
    let hud = SlipstreamHUD()
    let overlay = SlipstreamOverlayEngine(hoverDismissal: false)
    hud.panels.forEach { $0.ignoresMouseEvents = true }
    let width = min(395, area.width * 0.63)
    let top = CGDisplayBounds(CGMainDisplayID()).height - area.maxY
    let point = CGPoint(x: area.midX - width / 2, y: top + max(170, area.height * 0.29))
    let end = CGPoint(x: point.x - min(90, area.width * 0.12), y: point.y + 98)
    let question = CGPoint(x: point.x + 12, y: point.y + 130)
    defer {
        overlay.clearAnnotations()
        overlay.close()
        hud.hide()
        hud.close()
    }
    let start = ContinuousClock.now
    func until(_ fraction: Double) async throws {
        try Task.checkCancellation()
        try await ContinuousClock().sleep(until: start.advanced(by: .seconds(duration * fraction)))
        try Task.checkCancellation()
    }
    hud.show()
    try await until(0.08)
    hud.present("Listening", voice: true, busy: false, compact: false)
    try await until(0.18)
    hud.present("Working", voice: false, busy: true, compact: false)
    overlay.displayCard(id: "guide", text: "Use the adjustment slider to change the color intensity of your clip.",
                        at: point, width: width, streamDuration: min(1.1, duration * 0.23))
    try await until(0.34)
    overlay.drawArrow(id: "pointer", from: CGPoint(x: point.x - 14, y: point.y + 32), to: end, owner: "guide")
    try await until(0.48)
    hud.present("Adjusting color", voice: false, busy: true, compact: true)
    overlay.updateAnnotation(id: "guide", color: SlipstreamOverlayEngine.green)
    try await until(0.65)
    hud.present("Listening", voice: true, busy: true, compact: false)
    overlay.askQuestion(id: "question", text: "Saturation is 114.4. What value?", at: question)
    try await until(0.79)
    hud.present("Waiting for mouse to stop moving", voice: false, busy: true, compact: false)
    try await until(1)
}
