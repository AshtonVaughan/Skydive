import Foundation

/// Everything the final audit may consult before a goal is reported finished.
package struct AuditEvidence: Sendable {
    package var objective: String
    package var checklist: LivingChecklist
    package var snapshot: UniversalAppObserver.Snapshot
    package var ledger: [AgentStep]
    /// Extra recognized words (accurate OCR pass, readouts, window list).
    package var extraWords: [String]
    /// Text returned by read-only tools such as READ_TOOL, LIST_TABS or READ_CLIPBOARD.
    package var toolOutputs: [String]
    /// Explicit local paths named in the objective (e.g. `~/Desktop/report.txt`).
    package var expectedFilePaths: [String]
    /// UI-level digest used for claim grounding. Derived from `snapshot` and
    /// `ledger` unless supplied directly.
    package var critique: CritiqueEvidence

    package init(objective: String, checklist: LivingChecklist, snapshot: UniversalAppObserver.Snapshot,
                 ledger: [AgentStep], extraWords: [String] = [], toolOutputs: [String] = [],
                 expectedFilePaths: [String]? = nil) {
        self.objective = objective
        self.checklist = checklist
        self.snapshot = snapshot
        self.ledger = ledger
        self.extraWords = extraWords
        self.toolOutputs = toolOutputs
        self.expectedFilePaths = expectedFilePaths ?? GoalAuditor.expectedOutputFilePaths(in: objective)
        self.critique = CritiqueEvidence(snapshot: snapshot, ledger: ledger,
                                         extraWords: snapshot.readouts + snapshot.visibleWindows + extraWords,
                                         toolOutputs: toolOutputs)
    }

    /// Build from an already-digested `CritiqueEvidence`, e.g. a synthetic fixture
    /// or a caller that summarized the ledger itself.
    package init(objective: String, checklist: LivingChecklist, snapshot: UniversalAppObserver.Snapshot,
                 critique: CritiqueEvidence, toolOutputs: [String] = [], expectedFilePaths: [String]? = nil) {
        self.objective = objective
        self.checklist = checklist
        self.snapshot = snapshot
        self.ledger = []
        self.extraWords = critique.extraWords
        self.toolOutputs = toolOutputs
        self.expectedFilePaths = expectedFilePaths ?? GoalAuditor.expectedOutputFilePaths(in: objective)
        var critique = critique
        critique.toolOutputs += toolOutputs
        self.critique = critique
    }
}

package struct GoalAuditResult: Sendable, Equatable {
    package let approved: Bool
    package let missingRequirements: [String]
    package let correctivePrompt: String?

    package init(approved: Bool, missingRequirements: [String] = [], correctivePrompt: String? = nil) {
        self.approved = approved
        self.missingRequirements = missingRequirements
        self.correctivePrompt = correctivePrompt
    }

    package static let approved = GoalAuditResult(approved: true)
}

/// Mandatory final gate: a goal is only reported finished when every
/// milestone is closed, every claimed file is on disk, and the claim is
/// grounded in live screen text or tool output.
package enum GoalAuditor {
    /// Verbs that make a file path in the claim an assertion that the file exists.
    private static let fileEffects = ["saved", "save", "wrote", "written", "created", "exported", "downloaded",
                                      "moved", "copied", "renamed", "stored", "generated", "output"]
    private static let saveRequests = ["save", "export", "write", "store", "download"]

    package static func audit(claim: String, evidence: AuditEvidence) -> GoalAuditResult {
        var missing: [String] = []
        var hints: [String] = []
        let lowerClaim = claim.lowercased()
        let lowerObjective = evidence.objective.lowercased()
        let checklist = evidence.checklist
        let conversational = evidence.critique.mutations == 0 && evidence.toolOutputs.isEmpty
            && !checklist.plannerEdited && checklist.totalCount <= 1

        // 1. Every milestone must be closed, unless this was a plain Q&A reply
        //    whose only milestone is the auto-seeded objective.
        if !conversational {
            for item in checklist.incompleteItems where item.status != .active {
                if item.status == .failed {
                    let why = item.evidence.map { " (\($0))" } ?? ""
                    missing.append("Milestone \"\(item.title)\" failed\(why)")
                } else {
                    missing.append("Milestone \"\(item.title)\" is still pending")
                }
            }
            if !missing.isEmpty {
                hints.append("Finish the open milestones and mark each done with observed evidence.")
            }
        }

        // 2. Claimed or requested output files must exist on disk.
        let claimsFile = fileEffects.contains { containsWord($0, in: lowerClaim) }
        var paths = claimsFile || evidence.critique.mutations > 0 ? expectedOutputFilePaths(in: claim, defaultInclude: true) : []
        if !conversational, saveRequests.contains(where: { containsWord($0, in: lowerObjective) }) {
            paths += evidence.expectedFilePaths
        }
        let allowEmpty = containsWord("create", in: lowerObjective) || containsWord("touch", in: lowerObjective) ||
            containsWord("empty", in: lowerObjective) || containsWord("created", in: lowerClaim)
        var verified: [String] = []
        var seen = Set<String>()
        for raw in paths {
            let path = expand(raw)
            guard seen.insert(path).inserted else { continue }
            if fileHasContent(path, allowEmpty: allowEmpty) {
                verified.append(path)
            } else {
                missing.append("Claimed file \(raw) does not exist on disk — save it before finishing")
                hints.append("Save the file to \(raw) (CMD+S, confirm the location and name), then confirm it exists.")
            }
        }

        // 3. Unsaved document when the objective asked to save.
        let title = evidence.critique.windowTitle
        if !conversational, !lowerClaim.contains("saved"),
           saveRequests.contains(where: { containsWord($0, in: lowerObjective) }),
           SelfCritiqueVerifier.hasUnsavedIndicator(windowTitle: title) {
            missing.append("Document \"\(title)\" still has unsaved changes")
            hints.append("Press CMD+S and confirm any save sheet until the title no longer shows unsaved edits.")
        }

        // 4. The claim itself must be grounded in live text or tool output.
        var critique = evidence.critique
        critique.verifiedFiles += verified
        let assessment = SelfCritiqueVerifier.assess(claim: claim, evidence: critique)
        if !assessment.accepted {
            missing.append(assessment.reason)
            if let hint = assessment.suggestedAction { hints.append(hint) }
        }

        guard !missing.isEmpty else { return .approved }
        var prompt = "Not finished. Before DONE:"
        for (n, item) in missing.enumerated() { prompt += "\n\(n + 1). \(item)" }
        var uniqueHints: [String] = []
        for hint in hints where !uniqueHints.contains(hint) { uniqueHints.append(hint) }
        if !uniqueHints.isEmpty { prompt += "\nNext: " + uniqueHints.joined(separator: " ") }
        return GoalAuditResult(approved: false, missingRequirements: missing, correctivePrompt: prompt)
    }

    // MARK: Paths

    /// Explicit local paths: `~/…`, `/tmp/…`, `/Users/…` and other absolute
    /// paths with at least two components, `file://` URLs, and quoted paths
    /// containing spaces. Trailing sentence punctuation is dropped.
    package static func filePaths(in text: String) -> [String] {
        var found: [String] = []
        var remainder = text
        for quote in SelfCritiqueVerifier.quotedFragments(text) {
            let candidate = normalize(quote)
            if isLocalPath(candidate) {
                found.append(candidate)
                remainder = remainder.replacingOccurrences(of: quote, with: " ")
            }
        }
        for token in remainder.split(whereSeparator: \.isWhitespace) {
            var word = String(token).trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’()[]<>,;!?`"))
            while let last = word.last, ".:".contains(last) { word.removeLast() }
            word = normalize(word)
            if isLocalPath(word) { found.append(word) }
        }
        var seen = Set<String>()
        return found.filter { seen.insert($0).inserted }
    }

    private static func normalize(_ raw: String) -> String {
        var path = raw.trimmingCharacters(in: .whitespaces)
        if path.lowercased().hasPrefix("file://") {
            path = String(path.dropFirst(7))
            path = path.removingPercentEncoding ?? path
        }
        return path
    }

    private static func isLocalPath(_ path: String) -> Bool {
        guard !path.contains("://"), path.count > 2 else { return false }
        if path.hasPrefix("~/") { return path.count > 2 }
        guard path.hasPrefix("/") else { return false }
        let parts = path.split(separator: "/")
        return parts.count >= 2 && !path.hasPrefix("//")
    }

    private static func expand(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }

    /// Extract only paths that the text asks to create, write, save, or export to
    /// (excluding read-only input paths or paths requested to be deleted/removed).
    package static func expectedOutputFilePaths(in text: String, defaultInclude: Bool = false) -> [String] {
        let all = filePaths(in: text)
        guard !all.isEmpty else { return [] }
        let lower = text.lowercased()
        let writeCues = ["save to ", "save as ", "save at ", "write to ", "write ", "create ", "export to ",
                         "export as ", "output to ", "output ", "store at ", "store in ", "download to ",
                         "into ", " to ", " at ", " as "]
        let readOrDeleteCues = ["delete ", "remove ", "trash ", "unlink ", "rm ", "erase ", "clean ",
                                "read ", "open ", "inspect ", "from ", "source ", "input ", "probe ",
                                "analyze ", "check ", "parse ", "load "]
        var explicitOutputs: [String] = []
        var nonExcluded: [String] = []
        for path in all {
            guard let range = lower.range(of: path.lowercased()) else {
                if defaultInclude { nonExcluded.append(path) }
                continue
            }
            let prefixStart = lower.index(range.lowerBound, offsetBy: -48, limitedBy: lower.startIndex) ?? lower.startIndex
            let prefix = String(lower[prefixStart..<range.lowerBound])
            let lastWrite = writeCues.compactMap { prefix.range(of: $0, options: .backwards)?.upperBound }.max()
            let lastReadOrDelete = readOrDeleteCues.compactMap { prefix.range(of: $0, options: .backwards)?.upperBound }.max()
            if let rd = lastReadOrDelete, lastWrite == nil || rd >= lastWrite! {
                continue
            }
            if lastWrite != nil {
                explicitOutputs.append(path)
            }
            nonExcluded.append(path)
        }
        if !explicitOutputs.isEmpty { return explicitOutputs }
        return defaultInclude || saveRequests.contains(where: { containsWord($0, in: lower) }) ? nonExcluded : []
    }

    /// A regular file (with at least one byte unless `allowEmpty` is set), or an existing directory.
    private static func fileHasContent(_ path: String, allowEmpty: Bool = false) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return false }
        if isDirectory.boolValue || allowEmpty { return true }
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue ?? 0
        return size > 0
    }

    private static func containsWord(_ word: String, in text: String) -> Bool {
        text.split { !$0.isLetter }.contains { $0 == word || ($0.hasPrefix(word) && $0.count <= word.count + 3) }
    }
}
