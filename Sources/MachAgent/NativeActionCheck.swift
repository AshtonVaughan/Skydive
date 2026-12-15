import AppKit
import MachCore

/// No tap is installed. A proposed operation must never leave an unarmed
/// controller, including compound gestures, AX presses and app activation.
func checkNativeActions() async throws {
    let input = NativeInputController()
    let frame = CGRect(x: 40, y: 40, width: 150, height: 100)
    let point = CGPoint(x: frame.midX, y: frame.midY)
    let pid = getpid(), window = CGWindowID.max
    guard try !input.doubleClick(at: point, expectedPID: pid, expectedWindowID: window, expectedWindowFrame: frame),
          try !input.rightClick(at: point, expectedPID: pid, expectedWindowID: window, expectedWindowFrame: frame),
          try await !input.drag(from: frame.origin, to: point, expectedPID: pid, expectedWindowID: window,
                                expectedWindowFrame: frame),
          (try? input.scroll(by: 10, at: point, expectedPID: pid, expectedWindowID: window)) == nil,
          (try? input.pressMenuItem(AXUIElementCreateSystemWide(), expectedPID: pid, expectedWindowID: window)) == nil,
          (try? await input.openApplication(named: "Test Fixture", expectedPID: pid, expectedWindowID: nil)) == nil,
          input.lastDispatchNs == nil, input.lastClickPoint == nil else {
        throw AgentError("An unarmed controller accepted input.")
    }
    for invalid in ["", ".app", "../Fixture", "/Applications/Fixture.app", "file:///Fixture", "a\nb"] {
        if await NativeInputController.installedApp(named: invalid) {
            throw AgentError("Application lookup accepted a path or invalid name.")
        }
    }
    print("Inactive input checks passed for double-click, right-click, drag, scroll, menu and app activation.")
}
