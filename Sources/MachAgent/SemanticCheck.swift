import Foundation
import MachCore

/// Repeatable checks for the parts of the semantic path that need no desktop,
/// network, microphone, speech assets or input permission.
func checkSemantics() async throws {
    let actions: [DesktopAction] = [.click(100, 25), .element(42), .shortcut("CMD+S"),
                                    .type("  Test 🖥️"), .scroll(-125), .done]
    for action in actions {
        guard try DesktopAction.parse(action.description) == action else {
            throw AgentError("Desktop action did not round-trip.")
        }
    }
    for text in ["E -1", "E 1 2", "E 1\nDONE", "C 0", "K CMD+CMD+S", "T ", "DONE\nextra"] {
        guard (try? DesktopAction.parse(text)) == nil else { throw AgentError("Invalid action accepted.") }
    }
    let rect = CGRect(x: 100, y: 80, width: 85, height: 26)
    let element: StructuredDesktopContext.VisibleElement = (42, "Continue", "AXButton", rect, true)
    func observation(_ elements: [StructuredDesktopContext.VisibleElement]) -> StructuredDesktopContext {
        .init(objective: "Continue", application: "Fixture", window: "Form",
              observationId: "1", visibleElements: elements)
    }
    let table = observation([element, (84, "Back", "AXButton", rect, false)])
    guard table.element(42)?.frame == rect, table.element(84)?.enabled == false,
          table.element(1) == nil, observation([element, element]).element(42) == nil else {
        throw AgentError("Observation-scoped element lookup failed.")
    }
    let window = DesktopContext(appPID: 1, windowID: 2, frame: CGRect(x: 0, y: 0, width: 800, height: 600))
    let state = PersistentDesktopState()
    let first = TrackedObject(in: window, role: element.role, text: element.label, frame: rect,
                              confidence: 1, alternateLabels: ["Next step"])
    let second = TrackedObject(in: window, role: element.role, text: element.label,
                               frame: rect.offsetBy(dx: 0, dy: 60), confidence: 1)
    state.observe([first, second], in: window)
    guard state.resolve("Continue", in: window) == nil else { throw AgentError("Ambiguous label resolved.") }
    state.observe([first], in: window)
    let moved = DesktopContext(appPID: 1, windowID: 2, frame: window.frame.offsetBy(dx: 2, dy: 0))
    guard state.resolve("continue", in: window)?.id == first.id,
          state.resolve("next step", in: window)?.id == first.id,
          state.resolve("Continue", in: moved) == nil, state.resolve("Continue", in: window) == nil else {
        throw AgentError("Moved window retained an obsolete object.")
    }
    let triggers = ["STOP!", "Cancel.", "halt", "Abort", "Stop Slipstream", "Cancel that"]
    let ordinary = ["stopwatch", "waiting", "cancellation", "threshold on", "hold that", "abortive",
                    "Please wait", "Hold, on", "don't stop", "click the stop button", "bus stop"]
    guard triggers.allSatisfy(SpeechEngine.isInterruption),
          !ordinary.contains(where: SpeechEngine.isInterruption) else { throw AgentError("Barge-in matching failed.") }
    let router = AdaptiveRouter()
    let save = try await router.route(prompt: "Save", localOnly: true)
    let empty = try await router.route(prompt: " ", localOnly: true)
    await router.close()
    guard save.tier == .shortcut, save.action == .shortcut("CMD+S"), save.localResolutionPct == 100,
          empty.tier == .unresolved, empty.localResolutionPct == 50,
          AdaptiveRouter.shortcut(for: "Click Save") == nil,
          AdaptiveRouter.shortcut(for: "scroll up") == .scroll(540) else {
        throw AgentError("Shortcut precedence or local resolution accounting failed.")
    }
    print("Semantic checks passed for actions, element IDs, state, shortcuts, local ratio and interrupt phrases.")
}
