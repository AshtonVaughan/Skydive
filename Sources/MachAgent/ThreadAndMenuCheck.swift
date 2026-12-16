import Foundation
import MachCore

/// Offline fixtures only. No credentials, live menus or desktop captures.
package enum ThreadAndMenuCheck {
    package static func run() throws {
        try checkHistory()
        try checkDiff()
        try checkMenus()
    }

    private typealias Object = [String: Any]

    private static func checkHistory() throws {
        let prompt = "Protocol\nMemory / cafe\u{301}\nSkills\nPreferences\n"
        let thread = DeepSeekThread(systemPrompt: prompt)
        let system = try JSONSerialization.data(withJSONObject: ["role": "system", "content": prompt],
                                                options: [.sortedKeys, .withoutEscapingSlashes])
        func frame(_ i: Int) -> Data { Data([0xff, 0xd8, UInt8(i), 0xff, 0xd9]) }
        func state(_ i: Int) -> String { "{\"step\":\(i)}" }
        func imageURLs(_ message: Object) -> [String] {
            let blocks = message["content"] as? [Object] ?? []
            return blocks.compactMap { ($0["image_url"] as? [String: String])?["url"] }
        }
        func url(_ i: Int) -> String { "data:image/jpeg;base64," + frame(i).base64EncodedString() }
        func commit(_ i: Int) {
            thread.commitTurn(userSummary: "Step \(i)", stateJSON: state(i), imageJPEG: frame(i),
                              assistantLines: ["PLAN Step \(i)", "T text \(i)  "])
        }

        for i in 0..<5 {
            let data = try thread.requestBody(nextStateJSON: state(i), nextImageJPEG: frame(i))
            guard data == (try thread.requestBody(nextStateJSON: state(i), nextImageJPEG: frame(i))),
                  data.range(of: system) != nil,
                  let body = try JSONSerialization.jsonObject(with: data) as? Object,
                  body["model"] as? String == PlanningModel.flash.modelName, body["stream"] as? Bool == true,
                  let messages = body["messages"] as? [Object], messages.count == 2 * i + 2,
                  messages.first?["role"] as? String == "system",
                  let prefix = messages.first?["content"] as? String, prefix.utf8.elementsEqual(prompt.utf8),
                  messages.flatMap(imageURLs) == (max(0, i - 1)...i).map(url) else {
                throw AgentError("Unstable request prefix, route or image window on turn \(i).")
            }
            for j in 0...i {
                let user = messages[1 + 2 * j]
                guard user["role"] as? String == "user" else { throw AgentError("Out-of-order user message.") }
                if j < i - 1 {
                    guard user["content"] as? String == "[Frame omitted] Step \(j)" else {
                        throw AgentError("Expired frame lost its summary.")
                    }
                } else {
                    guard let parts = user["content"] as? [Object], parts.count == 2,
                          parts.first?["text"] as? String == state(j), parts.last?["type"] as? String == "image_url",
                          imageURLs(user) == [url(j)] else { throw AgentError("Incorrect live observation.") }
                }
                if j < i {
                    let reply = messages[2 + 2 * j]
                    guard reply["role"] as? String == "assistant",
                          reply["content"] as? String == "PLAN Step \(j)\nT text \(j)  " else {
                        throw AgentError("A previous reply changed or was reordered.")
                    }
                }
            }
            commit(i)
        }

        let zoom = try thread.requestBody(nextStateJSON: state(5), nextImageJPEG: frame(5),
                                          zoomImageJPEG: frame(6), model: .thinking)
        guard let body = try JSONSerialization.jsonObject(with: zoom) as? Object,
              body["model"] as? String == PlanningModel.flash.modelName,
              let messages = body["messages"] as? [Object], messages.count == 12,
              messages.flatMap(imageURLs) == [url(5), url(6)],
              messages[9]["content"] as? String == "[Frame omitted] Step 4" else {
            throw AgentError("The detail image displaced the current frame or exceeded the image limit.")
        }
        for i in 5..<20 { commit(i) }
        let rolled = try thread.requestBody(nextStateJSON: state(20))
        guard let payload = try JSONSerialization.jsonObject(with: rolled) as? Object,
              let tail = payload["messages"] as? [Object], tail.count == 34,
              tail[1]["content"] as? String == "[Frame omitted] Step 4",
              tail.last?["content"] as? String == state(20), tail.flatMap(imageURLs) == [url(19)] else {
            throw AgentError("Rolling history split a turn or retained expired observations.")
        }
        for limit in 0...3 {
            let scoped = DeepSeekThread(systemPrompt: prompt, maxLiveImages: limit)
            scoped.commitTurn(userSummary: "Step 0", stateJSON: state(0), imageJPEG: frame(0),
                              zoomJPEG: frame(1), assistantLines: ["K RETURN"])
            let data = try scoped.requestBody(nextStateJSON: state(1), nextImageJPEG: frame(2),
                                              zoomImageJPEG: frame(3))
            let expected = limit == 3 ? [url(0), url(2), url(3)] : Array([url(2), url(3)].prefix(limit))
            guard let payload = try JSONSerialization.jsonObject(with: data) as? Object,
                  let turns = payload["messages"] as? [Object], turns.count == 4,
                  turns.flatMap(imageURLs) == expected,
                  limit > 0 || turns.last?["content"] as? String == state(1) else {
                throw AgentError("Image limit \(limit) failed to prioritize the newest observation.")
            }
        }
    }

    private static func checkDiff() throws {
        typealias Element = UniversalAppObserver.Element
        typealias Snapshot = UniversalAppObserver.Snapshot
        func row(_ id: Int, _ label: String, value: String? = nil, focused: Bool = false) throws -> Element {
            var object: Object = ["id": id, "label": label, "role": value == nil ? "AXButton" : "AXSlider",
                                  "focused": focused, "frame": [[0, 0], [100, 24]],
                                  "center": [50, 12], "screenCenter": [50, 12]]
            object["value"] = value
            return try JSONDecoder().decode(Element.self, from: JSONSerialization.data(withJSONObject: object))
        }
        func snapshot(_ rows: [Element], _ readouts: [String]) -> Snapshot {
            Snapshot(appName: "Fixture", bundleID: "test.fixture", pid: 1, windowID: 7, windowTitle: "Workspace",
                     windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600), runningApps: [], menuBar: [],
                     openMenuItems: [], elements: rows, ocr: [], focused: rows.first(where: \.focused),
                     secureFocus: false, modal: false, fingerprint: "test", readouts: readouts)
        }
        let before = try snapshot([row(1, "Size", value: "114.4", focused: true), row(2, "Adjust")], ["114.4", "px"])
        let after = try snapshot([row(2, "Apply"), row(1, "Size", value: "130", focused: true)], ["130", "px"])
        let diff = ObservationDiff(before: before, after: after, visualDeltaPct: 0.2, action: .element(1))
        guard !diff.appChanged, !diff.windowChanged, !diff.titleChanged,
              diff.addedControls == ["Apply"], diff.removedControls == ["Adjust"],
              diff.focusDelta == nil, diff.valueDelta == "Value changed: 114.4 -> 130",
              diff.readoutChanges == ["130"], diff.visualDeltaPct == 0.2, diff.summaryLine.count <= 220 else {
            throw AgentError("Incorrect AX control, value or readout changes.")
        }
        let moved = try snapshot([row(2, "Apply", focused: true)], [])
        let focus = ObservationDiff(before: after, after: moved, visualDeltaPct: 0, action: .element(2))
        guard focus.focusDelta == "Focus moved: Size -> Apply", focus.valueDelta == nil else {
            throw AgentError("Focus movement was confused with a value edit.")
        }
        let idle = ObservationDiff(before: before, after: before, visualDeltaPct: 0, action: .click(20, 10))
        guard idle.diagnosis.contains("no AX change"), idle.diagnosis.contains("MENU"),
              !idle.summaryLine.isEmpty, idle.summaryLine.count <= 220 else {
            throw AgentError("An ineffective click needs an actionable diagnosis.")
        }
    }

    private static func checkMenus() throws {
        let path = ["File", "Export", "PDF…"]
        let entries = [MenuItemEntry(path: "Apple", enabled: true), MenuItemEntry(path: "File", enabled: true),
                       MenuItemEntry(path: "File > New", enabled: true, shortcut: "CMD+N"),
                       MenuItemEntry(path: "Edit > Copy", enabled: true),
                       MenuItemEntry(path: "File > Open...", enabled: true),
                       MenuItemEntry(path: "Edit > Paste", enabled: false)]
        guard MenuBarObserver.parseMenuPath("  File > Export  > PDF…\n") == path,
              MenuBarObserver.parseMenuPath("File / Export / PDF...") == path,
              MenuBarObserver.parseMenuPath("File / Export / PDF") == ["File", "Export", "PDF"],
              MenuBarObserver.parseMenuPath("File > Import/Export") == ["File", "Import/Export"],
              MenuBarObserver.parseMenuPath("File > Export > ").isEmpty,
              MenuBarObserver.compactSummary(entries: entries) == "File: [New, Open…] | Edit: [Copy]",
              MenuBarObserver.compactSummary(entries: []).isEmpty else {
            throw AgentError("Menu paths, ellipses or grouped commands were formatted incorrectly.")
        }
    }
}
