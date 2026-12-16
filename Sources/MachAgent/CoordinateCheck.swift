import Foundation
import MachCore

/// Exercise the same action conversion that handles streamed model output.
/// Fixtures use capture pixels, before conversion to global screen points.
func checkVisionCoordinates() throws {
    let full = CGRect(x: 0, y: 0, width: 1280, height: 720)
    let crop = CGRect(x: 41, y: 17, width: 321, height: 145)
    let tiny = CGRect(x: 17, y: 28, width: 1, height: 1)
    let context = StructuredDesktopContext(objective: "Choose", application: "Fixture", window: "View",
        observationId: "1", visibleElements: [(1064, "Choose", "AXButton", crop, true),
                                                (22, "Back", "AXButton", crop, false)])
    func resolve(_ command: String, _ image: CGRect?) throws -> DesktopAction {
        try DeepSeekCloudBrain.resolveModelAction(DesktopAction.parse(command), context: context, imageRect: image)
    }
    let cases: [(String, CGRect, DesktopAction)] = [
        ("C 500 366", full, .click(640, 264)),
        ("C 1000 0", full, .click(1279, 0)),
        ("C 0 1000", full, .click(0, 719)),
        ("C 0 0", crop, .click(41, 17)),
        ("C 500 500", crop, .click(202, 90)),
        ("C 999 999", crop, .click(361, 161)),
        ("C 1000 1000", crop, .click(361, 161)),
        ("C 250 900", tiny, .click(17, 28)),
        ("E 1064", crop, .element(1064))
    ]
    for (command, image, expected) in cases {
        let result = try resolve(command, image)
        guard result == expected else {
            throw AgentError("Expected \(expected) for \(command) in \(image), got \(result).")
        }
    }
    for invalid in ["C -1 0", "C 0 -1", "C 1001 500", "C 500 1001", "C 0.5 1"] {
        guard (try? resolve(invalid, full)) == nil else { throw AgentError("Accepted invalid action \(invalid).") }
    }
    // Stale or disabled element IDs resolve cleanly so GoalExecutor can report a recoverable ToolResult.
    guard try resolve("E 22", full) == .element(22), try resolve("E 123", full) == .element(123) else {
        throw AgentError("Expected recoverable element resolution for stale/disabled IDs.")
    }
    guard try resolve("E 1064", nil) == .element(1064),
          (try? resolve("C 500 500", nil)) == nil, (try? resolve("C 0 0", .zero)) == nil else {
        throw AgentError("Image and element reference validation failed.")
    }
    print("Vision coordinate checks passed for normalized clicks, crop offsets, edges and element IDs.")
}
