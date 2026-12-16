import CoreGraphics
import Foundation
import MachCore

/// Offline checks for the living checklist and the mandatory final goal audit.
/// Synthetic snapshots only; the sole side effect is one temporary file that
/// is removed before returning.
package enum GoalAuditorCheck {
    package static func run() throws {
        try checkChecklist()
        try checkAuditor()
        print("Goal auditor checks passed for checklist ops, progress summary, prompt JSON, pending milestones, "
              + "missing files, grounded tool output, unsaved documents and conversational replies.")
    }

    // MARK: - LivingChecklist

    private static func checkChecklist() throws {
        var list = LivingChecklist(objective: "Write a report and save it",
                                   initialClauses: ["Open TextEdit", " ", "open textedit", "Type the report"])
        try expect(list.totalCount == 2 && list.milestones.map(\.id) == ["c1", "c2"],
                   "Seeding must drop blank and duplicate clauses.")
        try expect(!list.plannerEdited && !list.allComplete, "A seeded list is neither edited nor complete.")

        list.apply(op: "ADD", id: "save", text: "Save report to Desktop")
        list.apply(op: "add", id: "verify", text: "Verify file exists")
        list.apply(op: "add", id: "ignored", text: "  ")
        list.apply(op: "explode", id: "c1", text: "x")
        try expect(list.totalCount == 4 && list.plannerEdited, "add must append milestones and ignore empty text.")

        list.apply(op: "active", id: "c1", text: nil)
        list.apply(op: "done", id: "c1", text: "TextEdit is frontmost")
        list.apply(op: "done", id: "c2", text: "Body text visible")
        list.apply(op: "active", id: "save", text: nil)
        try expect(list.completedCount == 2 && list.progressSummary == "2/4 · Save report to Desktop",
                   "progressSummary mismatch: \(list.progressSummary)")

        list.apply(op: "active", id: "verify", text: nil)
        try expect(list.milestones.filter { $0.status == .active }.map(\.id) == ["verify"],
                   "Only one milestone may be active at a time.")

        list.apply(op: "fail", id: "verify", text: "Not found in Finder")
        list.apply(op: "revise", id: "verify", text: "Verify report.txt exists")
        list.apply(op: "done", id: "unknown", text: "nothing")
        let verify = list.milestones.first { $0.id == "verify" }
        try expect(verify?.status == .failed && verify?.title == "Verify report.txt exists"
                   && verify?.evidence == "Not found in Finder", "fail/revise must keep status and evidence.")
        try expect(list.incompleteItems.map(\.id) == ["save", "verify"] && list.totalCount == 4,
                   "incompleteItems must list pending and failed milestones only.")

        let json = list.promptJSON()
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        let items = object?["milestones"] as? [[String: Any]]
        try expect(!json.contains("\n") && json.hasPrefix("{\"milestones\":") && !json.contains("updatedAt"),
                   "promptJSON must be compact, key-sorted and timestamp-free: \(json)")
        try expect(object?["progress"] as? String == "2/4" && items?.count == 4
                   && items?.last?["status"] as? String == "failed", "promptJSON content mismatch: \(json)")

        let round = try JSONDecoder().decode(LivingChecklist.self, from: JSONEncoder().encode(list))
        try expect(round.milestones == list.milestones && round.plannerEdited, "Codable round trip lost data.")

        list.apply(op: "done", id: "save", text: "Saved")
        list.apply(op: "done", id: "verify", text: "Exists")
        try expect(list.allComplete && list.progressSummary == "4/4 · All milestones done",
                   "Completed list summary mismatch: \(list.progressSummary)")
        try expect(LivingChecklist(objective: "Hi").progressSummary == "0/0 · Hi", "Empty list summary mismatch.")
    }

    // MARK: - GoalAuditor

    private static func snapshot(app: String = "TextEdit", title: String, texts: [String] = [],
                                 readouts: [String] = []) -> UniversalAppObserver.Snapshot {
        UniversalAppObserver.Snapshot(appName: app, bundleID: "com.example.\(app.lowercased())", pid: 1, windowID: 1,
                                      windowTitle: title, windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                                      runningApps: [app], menuBar: [], openMenuItems: [], elements: [], ocr: [],
                                      focused: nil, secureFocus: false, modal: false, fingerprint: "fixture",
                                      readouts: readouts + texts)
    }

    private static func ui(_ s: UniversalAppObserver.Snapshot, mutations: Int = 3) -> CritiqueEvidence {
        CritiqueEvidence(appName: s.appName, windowTitle: s.windowTitle, elementTexts: s.readouts,
                         mutations: mutations, meaningfulMutations: mutations, activationConfirmed: true)
    }

    private static func checkAuditor() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("goal-auditor-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("report.txt").path
        let missingFile = dir.appendingPathComponent("missing.txt").path
        let emptyFile = dir.appendingPathComponent("empty.txt").path
        try Data("Quarterly revenue 4,210".utf8).write(to: URL(fileURLWithPath: file))
        try Data().write(to: URL(fileURLWithPath: emptyFile))

        let objective = "Write the revenue report and save it to \(file)"
        var list = LivingChecklist(objective: objective, initialClauses: ["Type the report", "Save the report"])
        let screen = snapshot(title: "report.txt", texts: ["Quarterly revenue 4,210"])

        // 1. A pending milestone blocks approval and is named exactly.
        list.apply(op: "done", id: "c1", text: "Typed")
        var result = GoalAuditor.audit(claim: "Saved report.txt with revenue 4,210",
                                       evidence: AuditEvidence(objective: objective, checklist: list,
                                                               snapshot: screen, critique: ui(screen)))
        try expect(!result.approved && result.missingRequirements == ["Milestone \"Save the report\" is still pending"]
                   && result.correctivePrompt?.contains("Save the report") == true,
                   "Pending milestone was not rejected: \(result)")

        // 2. A claimed file that is not on disk (or is empty) is rejected.
        list.apply(op: "done", id: "c2", text: "Saved")
        for path in [missingFile, emptyFile] {
            result = GoalAuditor.audit(claim: "Saved the report to \(path).",
                                       evidence: AuditEvidence(objective: "Write the revenue report", checklist: list,
                                                               snapshot: screen, critique: ui(screen)))
            try expect(!result.approved
                       && result.missingRequirements.contains("Claimed file \(path) does not exist on disk — save it before finishing"),
                       "Missing or empty file was not rejected: \(result)")
        }

        // 3. Real file, closed milestones and grounded number: approved.
        result = GoalAuditor.audit(claim: "Saved \(file) — revenue is 4,210",
                                   evidence: AuditEvidence(objective: objective, checklist: list,
                                                           snapshot: screen, critique: ui(screen)))
        try expect(result == .approved, "Grounded completion was not approved: \(result)")

        // 4. A hallucinated number is rejected even when everything else checks out.
        result = GoalAuditor.audit(claim: "Saved \(file) — revenue is 9,999",
                                   evidence: AuditEvidence(objective: objective, checklist: list,
                                                           snapshot: screen, critique: ui(screen)))
        try expect(!result.approved && result.correctivePrompt?.contains("9,999") == true,
                   "Hallucinated number was approved: \(result)")

        // 5. Unsaved document when the objective asked to save.
        let dirty = snapshot(title: "• report.txt", texts: ["Quarterly revenue 4,210"])
        result = GoalAuditor.audit(claim: "Report typed with revenue 4,210",
                                   evidence: AuditEvidence(objective: objective, checklist: list,
                                                           snapshot: dirty, critique: ui(dirty)))
        try expect(!result.approved && result.missingRequirements.contains { $0.contains("unsaved") },
                   "Dirty document was approved: \(result)")
        result = GoalAuditor.audit(claim: "Saved report.txt with revenue 4,210",
                                   evidence: AuditEvidence(objective: objective, checklist: list,
                                                           snapshot: snapshot(title: "report.txt — Edited"),
                                                           critique: ui(snapshot(title: "report.txt — Edited"))))
        try expect(!result.approved, "\"Edited\" title contradicted a saved claim but was approved: \(result)")

        // 6. Tool output grounds numbers and quotes with no UI mutations; it also catches fabrication.
        let toolList = LivingChecklist(objective: "How many lines are in the log?",
                                       initialClauses: ["Read the log"])
        var readList = toolList
        readList.apply(op: "done", id: "c1", text: "READ_TOOL returned the file")
        let idle = snapshot(app: "Finder", title: "Desktop")
        let tool = ["Lines: 128\nLast entry: \"backup complete\""]
        result = GoalAuditor.audit(claim: "The log has 128 lines; last entry \"backup complete\"",
                                   evidence: AuditEvidence(objective: toolList.objective, checklist: readList,
                                                           snapshot: idle, ledger: [], toolOutputs: tool))
        try expect(result == .approved, "Tool-grounded answer was rejected: \(result)")
        result = GoalAuditor.audit(claim: "The log has 512 lines",
                                   evidence: AuditEvidence(objective: toolList.objective, checklist: readList,
                                                           snapshot: idle, ledger: [], toolOutputs: tool))
        try expect(!result.approved, "Number absent from tool output was approved: \(result)")

        // 7. Conversational Q&A: no actions, one auto-seeded clause, approved cleanly.
        let chat = LivingChecklist(objective: "What app is frontmost?", initialClauses: ["What app is frontmost?"])
        result = GoalAuditor.audit(claim: "Finder is the frontmost app.",
                                   evidence: AuditEvidence(objective: chat.objective, checklist: chat,
                                                           snapshot: idle, ledger: []))
        try expect(result == .approved && result.correctivePrompt == nil,
                   "Conversational reply was not approved: \(result)")

        // Path extraction: tilde, quoted paths with spaces, file URLs; no URLs or fractions.
        let paths = GoalAuditor.filePaths(in: "Saved \"~/Desktop/My Report.txt\" and /tmp/a.csv, file:///tmp/b%20c.md. "
                                          + "See https://example.com/x/y or 1/2 of /usr")
        try expect(paths == ["~/Desktop/My Report.txt", "/tmp/a.csv", "/tmp/b c.md"],
                   "File path extraction mismatch: \(paths)")
    }

    private static func expect(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        if !condition { throw AgentError(message()) }
    }
}
