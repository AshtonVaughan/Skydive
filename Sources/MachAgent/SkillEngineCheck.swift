import Foundation
import MachCore

/// Offline checks. Only the injected throwaway directory receives learned records.
package enum SkillEngineCheck {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    package static func run() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = SkillEngine(learnedDirectory: folder)
        let expected: Set<String> = [
            "macos-universal", "safari-chrome", "vscode-cursor", "terminal-shell", "finder-files",
            "mail-gmail", "calendar-reminders", "notes-textedit", "spreadsheets", "docs-slides",
            "photoshop", "video-editing", "blender", "figma", "xcode", "preview-pdf", "messaging-chat",
            "live-teaching-overlays", "cross-app-research", "debugging-recovery",
            "website-building", "presentation-design", "file-organization", "video-watching", "screen-analysis"
        ]
        let catalog = engine.allPlaybooks()
        guard catalog.count == expected.count, Set(catalog.map(\.id)) == expected else {
            throw Failure("Built-in skills are missing or duplicated.")
        }
        func hasContent(_ lines: [String]) -> Bool {
            !lines.isEmpty && lines.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
        for skill in catalog {
            let sections = [skill.intentKeywords, skill.entrypoints, skill.recipes, skill.pitfalls, skill.verificationSignals]
            guard skill.isBuiltIn, !skill.name.isEmpty, ["app", "workflow", "recovery"].contains(skill.category),
                  sections.allSatisfy(hasContent)
            else { throw Failure("Incomplete built-in skill \(skill.id).") }
        }
        let median = try checkMatching(engine)
        let distilled = try checkDistillation()
        try checkLearning(engine, folder: folder, distilled: distilled)
        print("Skill checks passed for \(catalog.count) playbooks, learning and redaction. Median of 200 matches \(median) ms.")
    }

    private static func checkMatching(_ engine: SkillEngine) throws -> Double {
        let queries: [(id: String, goal: String, bundle: String?, app: String?, title: String?)] = [
            ("blender", "Add a cube to the scene", "org.blenderfoundation.blender", nil, nil),
            ("video-editing", "Cut a clip on the timeline", "com.adobe.PremierePro", "Adobe Premiere Pro", "Sequence 1"),
            ("vscode-cursor", "Find in files", "com.microsoft.VSCode", "Visual Studio Code", "main.swift"),
            ("safari-chrome", "Research travel times across tabs", "com.apple.Safari", "Safari", "Start Page"),
            ("live-teaching-overlays", "Teach me with an overlay and an arrow without clicking", "com.apple.Safari", "Safari", nil)
        ]
        var samples = [UInt64]()
        for index in 0..<200 {
            let q = queries[index % queries.count]
            let start = DispatchTime.now().uptimeNanoseconds
            let matches = engine.match(goal: q.goal, bundleID: q.bundle, appName: q.app, windowTitle: q.title)
            samples.append(DispatchTime.now().uptimeNanoseconds - start)
            guard let best = matches.first, best.playbook.id == q.id, !best.matchedSignals.isEmpty, matches.count <= 2 else {
                throw Failure("Expected \(q.id) first, got \(matches.map { $0.playbook.id }).")
            }
            if index < queries.count {
                let block = engine.promptBlock(for: matches)
                guard !block.isEmpty, block.count <= 2400, engine.promptBlock(for: matches, maxChars: 80).count <= 80,
                      engine.promptBlock(for: matches, maxChars: 0).isEmpty else { throw Failure("Skill prompt budget failed.") }
            }
        }
        samples.sort()
        let median = Double(samples[99] + samples[100]) / 2_000_000
        guard median < 3 else { throw Failure("Median match latency was \(median) ms.") }
        guard engine.match(goal: "", bundleID: nil, appName: nil, windowTitle: nil).isEmpty,
              engine.match(goal: "research", bundleID: nil, appName: nil, windowTitle: nil, limit: 0).isEmpty,
              engine.match(goal: "Remove video overlays", bundleID: "com.adobe.PremierePro", appName: nil,
                           windowTitle: nil).first?.playbook.id == "video-editing",
              engine.match(goal: "", bundleID: "com.adobe.PremierePro.26", appName: nil,
                           windowTitle: nil).first?.playbook.id == "video-editing" else {
            throw Failure("Empty queries, result limits or versioned bundle matching failed.")
        }
        return median
    }

    private static func checkDistillation() throws -> SkillPlaybook {
        func trace(_ actions: [String], _ outcomes: [String], recovery: Bool = false) -> DistillationInput {
            DistillationInput(objective: "Save copperquill in TextEdit with password=orbitlatch",
                              apps: ["TextEdit"], bundleIDs: ["com.apple.TextEdit"], actions: actions,
                              outcomes: outcomes, hadRecovery: recovery, stepCount: actions.count)
        }
        let actions = ["K CMD+N", "MENU File > Save", "K RETURN"]
        let proofs = ["Window changed", "Modal appeared", "Verified"]
        guard !SkillDistiller.shouldDistill(trace(actions, proofs)),
              SkillDistiller.shouldDistill(trace(actions, proofs, recovery: true)),
              SkillDistiller.shouldDistill(trace(actions + ["WAIT 100"], proofs + ["No meaningful change observed"])),
              !SkillDistiller.shouldDistill(trace(actions + ["DONE"], ["Verified", "Failed", "Verified", "Verified"])),
              !SkillDistiller.shouldDistill(trace(actions, ["Verified", "Verified", "Destination changed"], recovery: true)),
              !SkillDistiller.shouldDistill(trace(actions, ["Verified", "Verified", "Wasn’t saved"], recovery: true)),
              !SkillDistiller.shouldDistill(trace(actions + ["WAIT 100"], ["Verified", "Verified"])) else {
            throw Failure("Distillation must count verified actions and respect the recovery exception.")
        }
        let input = trace(["K CMD+N", "T copperquill", "K CMD+W", "MENU File > Save", "K RETURN"],
                          ["Window changed", "Focused value changed to copperquill", "No meaningful change observed",
                           "Modal appeared", "Verified token=silverbirch"], recovery: true)
        let skill = SkillDistiller.distillLocally(input)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(skill)
        let json = String(decoding: data, as: UTF8.self).lowercased()
        let guidance = (skill.entrypoints + skill.recipes).joined(separator: " ")
        guard !skill.isBuiltIn, skill.category == "learned", skill.appNames.contains("TextEdit"),
              skill.bundleIDs.contains("com.apple.TextEdit"), !skill.pitfalls.isEmpty, !skill.verificationSignals.isEmpty,
              guidance.contains("CMD+N"), guidance.contains("File > Save"), !guidance.contains("CMD+W"),
              !["copperquill", "orbitlatch", "silverbirch"].contains(where: { json.contains($0) }),
              try encoder.encode(SkillDistiller.distillLocally(input)) == data else {
            throw Failure("Local distillation leaked data, lost verified steps or varied between runs.")
        }
        return skill
    }

    private static func checkLearning(_ engine: SkillEngine, folder: URL, distilled: SkillPlaybook) throws {
        guard let base = engine.allPlaybooks().first(where: { $0.id == "vscode-cursor" }) else {
            throw Failure("Missing editor playbook.")
        }
        let skill = SkillPlaybook(id: "learned-editor", name: "Open a workspace file", category: "learned",
                                  bundleIDs: base.bundleIDs, appNames: base.appNames, intentKeywords: base.intentKeywords,
                                  windowTitlePatterns: base.windowTitlePatterns, entrypoints: ["K CMD+P"],
                                  recipes: ["Open the requested relative path."], pitfalls: ["Check the workspace first."],
                                  verificationSignals: ["Breadcrumbs show the requested file."])
        try engine.saveLearned(skill)
        let loaded = SkillEngine(learnedDirectory: folder)
        func matches(_ source: SkillEngine) -> [SkillMatch] {
            source.match(goal: "", bundleID: "com.microsoft.VSCode", appName: nil, windowTitle: nil)
        }
        let initial = matches(loaded)
        guard loaded.learnedPlaybooks().map(\.id) == [skill.id], initial.map({ $0.playbook.id }) == [base.id, skill.id],
              initial.last?.score == 30,
              loaded.match(goal: "", bundleID: nil, appName: "VS Code", windowTitle: nil).first?.score == 15,
              loaded.match(goal: "", bundleID: nil, appName: nil, windowTitle: "main.swift — Visual Studio Code").first?.score == 15,
              loaded.match(goal: "command palette", bundleID: nil, appName: nil, windowTitle: nil).first?.score == 25
        else { throw Failure("Reloaded triggers or base match weights failed.") }
        loaded.recordOutcome(skillID: skill.id, succeeded: true)
        guard let winner = matches(loaded).first, winner.playbook.id == skill.id, winner.score == 31 else {
            throw Failure("A successful recipe did not outrank an equally relevant built-in.")
        }
        for _ in 0..<2 { loaded.recordOutcome(skillID: skill.id, succeeded: false) }
        guard matches(loaded).first(where: { $0.playbook.id == skill.id })?.score == 27 else {
            throw Failure("Two failures should each subtract two points.")
        }
        loaded.recordOutcome(skillID: skill.id, succeeded: false)
        try loaded.saveLearned(skill)
        let restored = SkillEngine(learnedDirectory: folder)
        let demoted = matches(restored)
        guard let record = restored.learnedPlaybooks().first, record.successCount == 1, record.failureCount == 3,
              record.lastUsed != nil, demoted.first?.playbook.id == base.id,
              (demoted.first(where: { $0.playbook.id == skill.id })?.score ?? 0) < 25 else {
            throw Failure("Repeated failures did not demote the recipe or persist its outcomes.")
        }
        let manager = FileManager.default
        func mode(_ url: URL) throws -> Int? {
            (try manager.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
        }
        let files = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        guard try mode(folder) == 0o700, !files.isEmpty, try files.allSatisfy({ try mode($0) == 0o600 }) else {
            throw Failure("Learned playbook storage is not private.")
        }
        try restored.saveLearned(distilled)
        try restored.deleteLearned(id: skill.id)
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            restored.recordOutcome(skillID: distilled.id, succeeded: true)
        }
        let remaining = SkillEngine(learnedDirectory: folder)
        guard remaining.learnedPlaybooks().map(\.id) == [distilled.id],
              remaining.learnedPlaybooks().first?.successCount == distilled.successCount + 16 else {
            throw Failure("Selective deletion or concurrent outcome updates failed.")
        }
        try remaining.resetLearned()
        guard remaining.learnedPlaybooks().isEmpty, SkillEngine(learnedDirectory: folder).allPlaybooks().count == BuiltInSkills.all.count else {
            throw Failure("Reset failed to preserve only built-ins.")
        }
    }
}
