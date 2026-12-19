import AppKit
import MachCore
import QuartzCore

@MainActor
func checkCursorOverlay() async throws {
    let defaults = try SemanticOptions(command: "complete-goal", arguments: ["--goal", "Save", "--execute"])
    guard defaults.cursorSpeed == .fast, CursorSpeed.fast.glideDuration == 0.070,
          CursorSpeed.balanced.glideDuration == 0.18, CursorSpeed.deliberate.glideDuration == 0.35, CursorSpeed.instant.glideDuration == 0,
          (try? SemanticOptions(command: "complete-goal",
                                arguments: ["--goal", "Save", "--cursor-speed", "slow"])) == nil else {
        throw AgentError("Incorrect goal cursor defaults or validation.")
    }
    for speed in CursorSpeed.allCases {
        let options = try SemanticOptions(command: "complete-goal",
                                          arguments: ["--goal", "Save", "--cursor-speed", speed.rawValue])
        guard options.cursorSpeed == speed else { throw AgentError("Cursor speed selection failed.") }
    }
    let aboveLeft = CursorGeometry(frame: CGRect(x: -1440, y: 1080, width: 1440, height: 900), primaryHeight: 1080)
    let below = CursorGeometry(frame: CGRect(x: 0, y: -1080, width: 1920, height: 1080), primaryHeight: 1080)
    guard aboveLeft.local(CGPoint(x: -1400, y: -870)) == CGPoint(x: 40, y: 870),
          aboveLeft.local(CGRect(x: -1440, y: -900, width: 80, height: 30))
            == CGRect(x: 0, y: 870, width: 80, height: 30),
          below.local(CGPoint(x: 16.5, y: 1150)) == CGPoint(x: 16.5, y: 1010) else {
        throw AgentError("Quartz to panel coordinate mapping failed.")
    }

    let cursor = SlipstreamCursorOverlay(cursorSpeed: .instant)
    defer { cursor.close() }
    guard let primary = NSScreen.screens.first, let panel = cursor.panels.first,
          !cursor.isVisible, cursor.panels.count == NSScreen.screens.count,
          zip(cursor.panels, NSScreen.screens).allSatisfy({ window, screen in
              window.frame == screen.frame && window.ignoresMouseEvents && !window.isOpaque &&
              window.sharingType == .none && window.level == .screenSaver && !window.hasShadow &&
              !window.canBecomeKey && !window.canBecomeMain &&
              window.collectionBehavior.isSuperset(of: [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle])
          }) else { throw AgentError("Cursor panels must be full-screen, passive and hidden at rest.") }

    let point = CGPoint(x: primary.frame.width / 2, y: primary.frame.height / 2)
    let cocoa = CGPoint(x: primary.frame.midX, y: primary.frame.midY)
    let input = NativeInputController(overlay: cursor)
    guard try !input.click(at: point), !cursor.isVisible else {
        throw AgentError("An unarmed controller must not dispatch or draw feedback.")
    }
    cursor.click(at: point, status: "Preview")
    cursor.annotateCircle(rect: CGRect(x: point.x - 20, y: point.y - 12, width: 40, height: 24), label: "Target")
    cursor.annotateArrow(from: CGPoint(x: point.x - 120, y: point.y - 64), to: point)
    CATransaction.flush()
    guard panel.isVisible, !panel.isKeyWindow, !panel.isMainWindow,
          NSWindow.windowNumber(at: cocoa, belowWindowWithWindowNumber: 0) != panel.windowNumber,
          let root = panel.contentView?.layer,
          let pointer = root.sublayers?.first(where: { $0.name == "Slipstream pointer" }),
          let face = pointer.sublayers?.first as? CAShapeLayer, let path = face.path,
          let animation = pointer.animation(forKey: "visibility"),
          let preferred = animation.preferredFrameRateRange.preferred, preferred == Float(min(120, max(1, primary.maximumFramesPerSecond)))
    else { throw AgentError("Cursor click-through, rendering or display cadence check failed.") }
    var tip: CGPoint?
    path.applyWithBlock { element in
        if element.pointee.type == .moveToPoint && tip == nil { tip = element.pointee.points[0] }
    }
    guard let tip, face.convert(tip, to: root) == cocoa else {
        throw AgentError("Arrow tip is not aligned with the Quartz target.")
    }
    cursor.hide()
    guard !cursor.isVisible, panel.contentView?.subviews.isEmpty == true else {
        throw AgentError("Stale cursor or badges after hide.")
    }
    cursor.annotateArrow(from: .zero, to: point, label: nil, duration: 0.04)
    guard cursor.isVisible else { throw AgentError("A standalone annotation failed to open.") }
    try await Task.sleep(for: .milliseconds(100))
    guard !cursor.isVisible else { throw AgentError("Idle overlay did not dismiss.") }
    cursor.close()
    cursor.move(to: point)
    guard cursor.panels.isEmpty, !panel.isVisible else { throw AgentError("A closed overlay reopened.") }
    print("Cursor checks passed for speed, display mapping, arrow tip, click-through and lifecycle. " +
          "Requested up to \(Int(preferred)) Hz on the primary display.")
}
