import Foundation
import MachCore

/// Exercise the production parser, stream decoder and HTTP bodies offline.
func checkGrammar() throws {
    let commands: [DesktopAction] = [
        .click(0, 1000), .doubleClick(1, 2), .rightClick(3, 4), .drag(0, 1, 999, 1000),
        .element(4), .type("  résumé  "), .shortcut("CMD+SHIFT+G"), .scroll(-100), .scrollAt(0, 999, 40),
        .open("Example Editor"), .wait(300), .note("report", "Q3 final.pdf"),
        .plan("Verify report title"), .ask(3, "Set to what value?"), .completed("Title reads \"Q3 final\""), .done
    ]
    for action in commands {
        guard try DesktopAction.parse(action.description) == action,
              try JSONDecoder().decode(DesktopAction.self, from: JSONEncoder().encode(action)) == action else {
            throw AgentError("Universal action round-trip failed for \(action).")
        }
    }
    for key in ["CMD+S", "CMD+C", "CMD+V", "CMD+L", "CMD+A", "RETURN", "TAB", "ESC",
                "BACKSPACE", "UP", "DOWN", "LEFT", "RIGHT"] {
        guard try DesktopAction.parse("K " + key) == .shortcut(key) else { throw AgentError("Rejected key \(key).") }
    }
    guard try DesktopAction.parse("WAIT 9000") == .wait(2000),
          try DesktopAction.parse("NOTE url=https://example.com/?a=b") == .note("url", "https://example.com/?a=b") else {
        throw AgentError("Bounded wait or key=value parsing failed.")
    }
    for line in ["DC -1 2", "RC 3 1001", "DRAG 1 2 3", "DRAG 0 0 1 1001", "S 10 20", "S 0 0 2147483648",
                 "ASK 0 Value?", "ASK 1", "ASK 61 Value?", "OPEN", "OPEN /bin/sh", "OPEN https://example.com", "WAIT -1", "NOTE key", "NOTE =v",
                 "NOTE key=", "PLAN ", "K RETURN\nOPEN Other", "T " + String(repeating: "x", count: 4096)] {
        guard (try? DesktopAction.parse(line)) == nil else { throw AgentError("Malformed action accepted.") }
    }
    let rect = CGRect(x: 32, y: 48, width: 1280, height: 720)
    let points: [(DesktopAction, DesktopAction)] = [
        (.doubleClick(500, 500), .doubleClick(672, 408)),
        (.rightClick(1000, 1000), .rightClick(1311, 767)),
        (.drag(0, 1000, 500, 0), .drag(32, 767, 672, 48)),
        (.scrollAt(0, 500, -80), .scrollAt(32, 408, -80))
    ]
    for (command, expected) in points {
        guard try DeepSeekCloudBrain.resolveModelAction(command, context: nil, imageRect: rect) == expected,
              (try? DeepSeekCloudBrain.resolveModelAction(command, context: nil, imageRect: nil)) == nil else {
            throw AgentError("Incorrect normalized point mapping for \(command).")
        }
    }
    try checkPlanningStream()
    try checkPlanningPayload(rect)
    print("Universal commands, normalized gestures, planning stream and Flash thinking payload checks passed.")
}

private func checkPlanningStream() throws {
    let reasoning = #"data: {"choices":[{"delta":{"reasoning_content":"K RETURN\n"}}]}"#
    let prefix = #"data: {"choices":[{"delta":{"content":"PLAN Search\nNOTE id 173\nE 4\nT quar"}}]}"#
    let suffix = #"data: {"choices":[{"delta":{"content":"terly report\nK RETURN"},"finish_reason":"stop"}]}"#
    let end = "data: [DONE]"
    var stream = ActionDecoder(planning: true)
    guard try stream.receive(reasoning, elapsedMs: 1).isEmpty,
          try stream.receive(prefix, elapsedMs: 2) == [.plan("Search"), .note("id", "173"), .element(4)],
          try stream.receive(suffix, elapsedMs: 3) == [.type("quarterly report")], !stream.ended,
          try stream.receive(end, elapsedMs: 4) == [.shortcut("RETURN")], stream.ended else {
        throw AgentError("SSE boundaries or implicit completion corrupted a planning turn.")
    }

    var verified = ActionDecoder(planning: true)
    let claim = #"data: {"choices":[{"delta":{"content":"DONE Visible \"Report\""},"finish_reason":"stop"}]}"#
    guard try verified.receive(claim, elapsedMs: 1).isEmpty,
          try verified.receive(end, elapsedMs: 2) == [.completed("Visible \"Report\"")], verified.ended else {
        throw AgentError("Explicit completion claim lost.")
    }
    let bad = #"data: {"choices":[{"delta":{"content":"DONE\nK RETURN\n"}}]}"#
    var incomplete = ActionDecoder(planning: true)
    var trailing = ActionDecoder(planning: true)
    _ = try incomplete.receive(prefix, elapsedMs: 1)
    guard (try? incomplete.receive(end, elapsedMs: 2)) == nil,
          (try? trailing.receive(bad, elapsedMs: 1)) == nil else {
        throw AgentError("Accepted a truncated or out-of-order planning turn.")
    }

    // Verify DSML wrapper unwrapping and trailing closing-tag stripping.
    var dsml = ActionDecoder(planning: true)
    let wrapped = #"data: {"choices":[{"delta":{"content":"<｜｜DSML｜｜ calls>\n<｜｜DSML｜｜ invoke name=\"RUN_CMD\" string=\"true\">echo ok</｜｜DSML｜｜ parameter>\n</｜｜DSML｜｜ invoke>\n</｜｜DSML｜｜ calls>"},"finish_reason":"stop"}]}"#
    let firstBatch = try dsml.receive(wrapped, elapsedMs: 1)
    let finalBatch = try dsml.receive(end, elapsedMs: 2)
    guard (firstBatch + finalBatch) == [.hybrid(.runCmd("echo ok"))] else {
        throw AgentError("DSML tool wrapper failed to unwrap cleanly.")
    }
}

private func checkPlanningPayload(_ rect: CGRect) throws {
    let context = StructuredDesktopContext(objective: "Search", application: "Fixture", window: "Form",
        observationId: "sample", visibleElements: [(4, "Search", "AXTextField", rect, true)])
    let state = #"{"notes":{"id":"173"},"elements":[{"id":4,"label":"Search"}]}"#
    let crop = DeepSeekCloudBrain.Crop(jpeg: Data([0xff, 0xd8, 0xff, 0xd9]), pixelRect: rect)
    let cases: [(PlanningModel, String, String)] = [
        (.flash, "deepseek-flash", "disabled"), (.thinking, "deepseek-flash", "enabled")
    ]
    for (model, name, thinking) in cases {
        let data = try DeepSeekCloudBrain.requestBody(prompt: context.objective, context: context, crop: crop,
                                                      model: model, stateJSON: state)
        guard let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              body["model"] as? String == name, body["stream"] as? Bool == true,
              (body["thinking"] as? [String: String])?["type"] == thinking,
              let tokens = body["max_tokens"] as? Int, model == .flash ? tokens == 1024 : tokens >= 4096,
              let messages = body["messages"] as? [[String: Any]], messages.count == 2,
              let parts = messages.last?["content"] as? [[String: Any]], parts.count == 2,
              let text = parts.first?["text"] as? String,
              let turn = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              turn["objective"] as? String == context.objective,
              ((turn["state"] as? [String: Any])?["notes"] as? [String: String])?["id"] == "173",
              (parts.last?["image_url"] as? [String: String])?["url"] ==
                "data:image/jpeg;base64," + crop.jpeg.base64EncodedString() else {
            throw AgentError("Incorrect planner model, thinking, state or image payload.")
        }
    }
}
