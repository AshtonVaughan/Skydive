import Foundation
import MachCore

func checkGoalPlanning() throws {
    let action = #"data: {"choices":[{"delta":{"content":"E 1"}}]}"#
    let stop = #"data: {"choices":[{"delta":{"content":""},"finish_reason":"stop"}]}"#
    let truncated = #"data: {"choices":[{"delta":{"content":""},"finish_reason":"length"}]}"#
    var decoder = ActionDecoder()
    guard try decoder.receive(action, elapsedMs: 1).isEmpty else { throw AgentError("Incomplete action emitted.") }
    var unsafe = decoder
    guard (try? unsafe.receive("data: [DONE]", elapsedMs: 2)) == nil,
          (try? decoder.receive(truncated, elapsedMs: 2)) == nil,
          try decoder.receive(stop, elapsedMs: 2).isEmpty,
          try decoder.receive("data: [DONE]", elapsedMs: 3) == [.element(1), .done] else {
        throw AgentError("Single-action stream termination checks failed.")
    }
    let plan = GoalPlan(#"Click Name, then type "Smith; then Jones" and then press TAB; Save"#)
    guard plan.clauses == ["Click Name", #"type "Smith; then Jones""#, "press TAB", "Save"],
          try GoalPlan.literalText(plan.clauses[1]) == "Smith; then Jones",
          try GoalPlan.literalText("Type “Alice”") == "Alice",
          try GoalPlan.literalText("Type Alice into the name field") == nil,
          try GoalPlan.literalText("Click Name") == nil,
          GoalPlan("Find the most recent invoice").clauses.count == 1 else {
        throw AgentError("Goal clause or literal text parsing failed.")
    }
    let defaults = try SemanticOptions(command: "complete-goal", arguments: ["--goal", "Save"])
    let scoped = try SemanticOptions(command: "complete-goal", arguments: [
        "--goal", "Click Name", "--max-steps", "2", "--window-title", "Fixture",
        "--local-only", "--holo-mode", "foveated", "--push-dashboard"
    ])
    for command in ["route", "assist"] {
        let options = try SemanticOptions(command: command, arguments: ["--prompt", "Click Name"])
        guard options.holoMode == .single else { throw AgentError("\(command) must default to Holo single.") }
    }
    guard defaults.maxSteps == 40, defaults.thinkingEscalation, !defaults.execute, defaults.holoMode == .single,
          scoped.localOnly, scoped.maxSteps == 2, scoped.holoMode == .foveated, scoped.windowTitle == "Fixture",
          scoped.push, !scoped.pushPipeline,
          (try? SemanticOptions(command: "complete-goal", arguments: ["--goal", "x", "--max-steps", "0"])) == nil,
          (try? SemanticOptions(command: "route", arguments: ["--prompt", "x", "--holo-mode", "unknown"])) == nil else {
        throw AgentError("Goal scoping, mode defaults or pipeline opt-in failed.")
    }
    print("Goal checks passed for ordered actions, quoted text, preview defaults, limits and scope.")
}
