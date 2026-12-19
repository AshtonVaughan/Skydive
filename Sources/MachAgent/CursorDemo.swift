import AppKit
import MachCore

/// Animate the overlay directly. No controller, permissions, event tap or
/// pointer warp is needed, and the real mouse stays under the user's control.
@MainActor
func cursorDemo(_ arguments: ArraySlice<String>) async throws {
    let duration: Double
    if arguments.isEmpty {
        duration = 4
    } else if arguments.count == 2, arguments.first == "--duration",
              let value = arguments.last.flatMap(Double.init), value.isFinite, value > 0 {
        duration = value
    } else {
        throw AgentError("Use cursor-demo [--duration <positive seconds>].")
    }
    guard let screen = NSScreen.main else { throw AgentError("No display is available.") }
    let area = screen.visibleFrame
    let height = CGDisplayBounds(CGMainDisplayID()).height
    func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(x: area.minX + area.width * x, y: height - area.maxY + area.height * y)
    }
    let export = point(0.68, 0.58)
    let waypoints = [
        (point(0.28, 0.38), "Navigating Safari"),
        (point(0.52, 0.28), "Guiding…"),
        (export, "Clicking Export PDF"),
        (point(0.37, 0.65), "Preview complete")
    ]
    let cursor = SlipstreamCursorOverlay(cursorSpeed: .balanced)
    defer { cursor.close() }
    let clock = ContinuousClock()
    let start = clock.now
    let interval = duration / Double(waypoints.count)
    for (index, waypoint) in waypoints.enumerated() {
        let (position, text) = waypoint
        let last = index == waypoints.count - 1
        let hold = last ? max(0.32, interval - cursor.cursorSpeed.glideDuration) : interval + 0.2
        cursor.click(at: position, status: text, hold: hold)
        if index == 1 {
            cursor.annotateCircle(rect: CGRect(x: export.x - 62, y: export.y - 12, width: 124, height: 24),
                                  label: "Export PDF", duration: interval * 1.94)
            cursor.annotateArrow(from: CGPoint(x: export.x - 216, y: export.y - 87),
                                 to: CGPoint(x: export.x - 81, y: export.y), duration: interval * 1.65)
        }
        try await clock.sleep(until: start.advanced(by: .seconds(interval * Double(index + 1))))
    }
}
