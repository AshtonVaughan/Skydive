import Foundation
import MachCore

func checkCoherence() throws {
    var memory = AgentSessionMemory(objective: "Record a price then check it in another app")
    memory.apply(.note("price", "42.70"))
    memory.apply(.note("location", "https://example.org/report"))
    memory.apply(.plan("Compare with the recorded price"))
    let quiet = PostActionVerification(visualDeltaPct: 0, axChanged: false, verifiedOutcome: "Unchanged")
    let progress = PostActionVerification(visualDeltaPct: 0, axChanged: true, valueChanged: true,
                                          verifiedOutcome: "Updated")
    memory.observe(.click(10, 30), pid: 4, window: 9, verification: quiet)
    guard !memory.stuck else { throw AgentError("A single inconclusive action triggered recovery.") }
    memory.observe(.scroll(-40), pid: 4, window: 9, verification: quiet)
    guard memory.stuck else { throw AgentError("Two unproductive actions did not trigger recovery.") }
    memory.observe(.click(30, 10), pid: 7, window: 12, verification: progress)
    guard !memory.stuck, memory.notes["price"] == "42.70", memory.notes["location"] == "https://example.org/report",
          memory.subgoal == "Compare with the recorded price", memory.plan.contains(where: { $0.status == "active" })
    else { throw AgentError("Working memory or recovery did not survive an app switch.") }
    memory.observe(.click(31, 11), pid: 7, window: 12, verification: progress)
    guard memory.stuck, !memory.repeats(.click(31, 11), pid: 8, window: 12),
          DesktopAction.type("secret").safeDescription == "T [redacted]" else {
        throw AgentError("Repeated coordinates or typed text were mishandled.")
    }
    let initial = PlanningPolicy.initialReason(goal: "Copy the rate from one app and paste it into another", apps: [])
    let normal = PlanningPolicy.initialReason(goal: "Click the selection", apps: [])
    guard initial != nil, normal == nil,
          PlanningPolicy.model(escalate: true, thinking: false, stuck: false, reason: initial) == .thinking,
          PlanningPolicy.model(escalate: false, thinking: false, stuck: true, reason: nil) == .flash,
          PlanningPolicy.model(escalate: true, thinking: false, stuck: true, reason: nil) == .thinking,
          PlanningPolicy.model(escalate: true, thinking: false, stuck: false, reason: nil) == .flash,
          PlanningPolicy.model(escalate: true, thinking: true, stuck: false, reason: nil) == .thinking else {
        throw AgentError("Unexpected cloud escalation policy.")
    }
    let search: [DesktopAction] = [.element(4), .type("term"), .shortcut("RETURN")]
    guard PlanningPolicy.safePrefix(search + [.click(9, 9)]) == search,
          PlanningPolicy.safePrefix([.open("Fixture"), .type("x")]) == [.open("Fixture")],
          PlanningPolicy.safePrefix([.element(4), .shortcut("CMD+W")]) == [.element(4)],
          !PlanningPolicy.grounded("Saved", visible: ["Save"]),
          !PlanningPolicy.grounded("Saved “wrong.pdf”", visible: ["right.pdf"]),
          PlanningPolicy.grounded("Exported “right.pdf”", visible: ["right.pdf"]) else {
        throw AgentError("Unsafe batch or unsupported completion claim accepted.")
    }
    let args = try SemanticOptions(command: "complete-goal",
        arguments: ["--goal", "Preview", "--no-thinking-escalation", "--json-report", "trace.json"])
    let hud = try SemanticOptions(command: "hud", arguments: ["--max-steps", "5", "--local-only"])
    guard !args.configuration.thinkingEscalation, args.reportURL?.lastPathComponent == "trace.json",
          hud.configuration.maxSteps == 5, hud.localOnly, hud.cursorSpeed == .fast else {
        throw AgentError("Coherent CLI configuration check failed.")
    }
    print("Coherence checks passed for cross-app notes, checklist, loops, Flash thinking escalation, batches and completion evidence.")
}
