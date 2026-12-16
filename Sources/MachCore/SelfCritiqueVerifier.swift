import Foundation
import MachShared

/// Verdict on a `DONE <summary>` claim. `suggestedAction` is a crisp
/// corrective hint for the next planning turn when the claim is rejected.
package struct CritiqueAssessment: Sendable, Equatable {
    package let accepted: Bool
    package let reason: String
    package let suggestedAction: String?

    package init(accepted: Bool, reason: String, suggestedAction: String? = nil) {
        self.accepted = accepted
        self.reason = reason
        self.suggestedAction = suggestedAction
    }

    package static func accept(_ reason: String) -> Self { .init(accepted: true, reason: reason) }
    package static func reject(_ reason: String, _ hint: String) -> Self {
        .init(accepted: false, reason: reason, suggestedAction: hint)
    }
}

/// Live, observable desktop text plus a digest of what the agent actually did.
package struct CritiqueEvidence: Sendable {
    package var appName: String
    package var windowTitle: String
    package var focusedValue: String?
    /// AX labels and values, excluding menu chrome.
    package var elementTexts: [String]
    package var ocrTexts: [String]
    /// Extra recognized words (e.g. accurate OCR pass).
    package var extraWords: [String]
    /// Executed input actions, excluding waits.
    package var mutations: Int
    /// Mutations whose post-action verification showed meaningful change.
    package var meaningfulMutations: Int
    package var activationConfirmed: Bool
    /// Text returned by read-only tools (file reads, tab lists, clipboard).
    /// When non-empty, a claim is grounded even without UI mutations.
    package var toolOutputs: [String]
    /// Paths confirmed to exist on disk; each path and its file name count as evidence.
    package var verifiedFiles: [String]
    /// Executed protocol action descriptions (e.g. `TILE Safari left`, `WATCH_SCREEN 3.0 4`).
    package var executedActions: [String]

    package init(appName: String, windowTitle: String, focusedValue: String? = nil, elementTexts: [String] = [],
                 ocrTexts: [String] = [], extraWords: [String] = [], mutations: Int = 0,
                 meaningfulMutations: Int = 0, activationConfirmed: Bool = false,
                 toolOutputs: [String] = [], verifiedFiles: [String] = [], executedActions: [String] = []) {
        self.appName = appName
        self.windowTitle = windowTitle
        self.focusedValue = focusedValue
        self.elementTexts = elementTexts
        self.ocrTexts = ocrTexts
        self.extraWords = extraWords
        self.mutations = mutations
        self.meaningfulMutations = meaningfulMutations
        self.activationConfirmed = activationConfirmed
        self.toolOutputs = toolOutputs
        self.verifiedFiles = verifiedFiles
        self.executedActions = executedActions
    }

    /// Build from a live snapshot and the session ledger.
    package init(snapshot s: UniversalAppObserver.Snapshot, ledger: [AgentStep], extraWords: [String] = [],
                 toolOutputs: [String] = [], verifiedFiles: [String] = []) {
        let attempted = ledger.filter { $0.executed && !$0.action.hasPrefix("WAIT ") }
        self.init(appName: s.appName, windowTitle: s.windowTitle, focusedValue: s.focused?.value,
                  elementTexts: s.elements.filter { !$0.menu }.flatMap { [$0.label, $0.value ?? ""] },
                  ocrTexts: s.ocr.map(\.label), extraWords: extraWords, mutations: attempted.count,
                  meaningfulMutations: attempted.filter { $0.verification?.meaningful == true }.count,
                  activationConfirmed: attempted.last?.verification?.activationConfirmed == true,
                  toolOutputs: toolOutputs, verifiedFiles: verifiedFiles,
                  executedActions: attempted.map(\.action))
    }

    /// Every visible string, non-empty. The app name only counts once an
    /// activation was actually confirmed, so "Opened Notes" is not proven by
    /// an already-frontmost Notes.
    var visible: [String] {
        var all = [windowTitle] + elementTexts + ocrTexts + extraWords + toolOutputs
        for path in verifiedFiles {
            all.append(path)
            all.append((path as NSString).abbreviatingWithTildeInPath)
            all.append((path as NSString).lastPathComponent)
        }
        if let focusedValue { all.append(focusedValue) }
        if activationConfirmed || mutations == 0 { all.append(appName) }
        return all.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }
}

/// Decides whether a completion claim is genuinely backed by what is on screen.
package enum SelfCritiqueVerifier {
    private static let stopwords: Set<String> = [
        "the", "and", "with", "for", "from", "into", "onto", "shows", "showing", "show", "result", "results",
        "now", "is", "are", "was", "were", "has", "have", "been", "done", "completed", "complete", "successfully",
        "it", "its", "this", "that", "to", "of", "in", "on", "at", "an", "a", "as", "by", "be", "you", "your",
        "task", "finished", "screen", "page", "window", "app", "value", "set", "there", "here", "which"
    ]

    /// Phrases after which the next number is the claimed outcome.
    private static let resultCues = ["=", "equals", " is ", " are ", " shows ", " reads ", " to ", " at ",
                                     " displays ", " returned ", " gives ", "→", "->", ":"]

    /// Verbs claiming a persistent side effect.
    private static let sideEffects = ["saved", "sent", "submitted", "deleted", "created", "renamed", "moved",
                                      "uploaded", "posted", "installed", "closed", "added", "removed", "typed",
                                      "entered", "pasted", "opened", "navigated"]

    package static func assess(claim: String, evidence: CritiqueEvidence) -> CritiqueAssessment {
        let summary = claim.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else {
            return .reject("Empty completion claim", "State the observed result, or continue the task.")
        }
        // A direct conversational reply or screen Q&A changes nothing to verify.
        // Tool output, when present, is still checked against the claim below.
        if evidence.mutations == 0 && evidence.toolOutputs.isEmpty {
            return .accept("Conversational reply with no UI mutations")
        }
        if evidence.mutations > 0 && evidence.meaningfulMutations == 0 && !evidence.activationConfirmed {
            let verb = sideEffects.first { summary.lowercased().contains($0) }
            let what = verb.map { "Claimed \"\($0)\" but" } ?? "Claimed completion but"
            return .reject("\(what) none of \(evidence.mutations) action(s) produced a verified change",
                           "Nothing changed on screen. Re-observe, then retry the step with a different target or shortcut before claiming DONE.")
        }

        let visible = evidence.visible
        let lowered = visible.map { $0.lowercased() }

        // 1. Quoted fragments must each appear verbatim (case-insensitive).
        for quote in quotedFragments(summary) where !contains(quote, in: visible) {
            return .reject("Quoted \"\(quote)\" is not visible",
                           "\"\(quote)\" is not on screen. Verify the value, or finish the step that produces it.")
        }

        // 2. Unsaved-document indicator contradicts a "saved" claim.
        let lowerSummary = summary.lowercased()
        if lowerSummary.contains("saved"), hasUnsavedIndicator(windowTitle: evidence.windowTitle) {
            return .reject("Claimed saved but the window title still shows unsaved edits",
                           "Press CMD+S and confirm any save sheet, then check the title no longer says Edited.")
        }

        // 3. URLs and domains must be visible (scheme, www and trailing slash ignored).
        for host in hosts(in: summary) where !lowered.contains(where: { $0.contains(host) }) {
            return .reject("Claimed \(host) but it is not visible",
                           "The page for \(host) is not showing. Check the address bar and navigate there before DONE.")
        }

        // Visual-only WATCH_SCREEN summaries and TILE window-layout geometry summaries
        // describe visual frames or window coordinates that do not appear as AX/OCR text.
        let isVisualWatch = evidence.executedActions.contains { $0.hasPrefix("WATCH_SCREEN") } ||
            evidence.toolOutputs.contains { $0.hasPrefix("WATCH_SCREEN") || $0.contains("keyframes over") }
        let isTileLayout = evidence.executedActions.contains { $0.hasPrefix("TILE ") }
        if isVisualWatch || isTileLayout {
            return .accept(isVisualWatch ? "Visual storyboard summary verified" : "Window tiling layout verified")
        }

        // 4. Numbers: every result number must be visible; otherwise at least one.
        let claimed = numbers(in: summary)
        if !claimed.isEmpty {
            let shown = Set(visible.flatMap { numbers(in: $0) }.compactMap(canonicalNumber))
            let results = resultNumbers(in: summary)
            let required = results.isEmpty ? claimed : results
            let missing = required.filter { canonicalNumber($0).map { !shown.contains($0) } ?? true }
            if !results.isEmpty, !missing.isEmpty {
                return .reject("Claimed \(missing.joined(separator: ", ")) but it is not visible",
                               hint(missing: missing, shown: shown))
            }
            if results.isEmpty, missing.count == required.count {
                return .reject("None of the claimed numbers \(claimed.joined(separator: ", ")) are visible",
                               hint(missing: missing, shown: shown))
            }
            return .accept("Claimed value \(required.first { !missing.contains($0) } ?? required[0]) is visible")
        }

        // 5. Content tokens: at least one must appear in live text.
        let tokens = summary.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
            .filter { $0.count >= 3 && !stopwords.contains($0) && !sideEffects.contains($0) }
        let matched = tokens.filter { token in lowered.contains { $0.contains(token) } }
        if let first = matched.first {
            return .accept("Verified progress; \"\(first)\" is visible")
        }
        if !quotedFragments(summary).isEmpty || !hosts(in: summary).isEmpty {
            return .accept("Quoted evidence is visible")
        }
        return .reject("No term from the claim is visible",
                       "Describe the result using text that is actually on screen, or continue the task.")
    }

    /// Convenience for the engine: snapshot + ledger in, verdict out.
    package static func assess(claim: String, snapshot: UniversalAppObserver.Snapshot, ledger: [AgentStep],
                               extraWords: [String] = []) -> CritiqueAssessment {
        assess(claim: claim, evidence: CritiqueEvidence(snapshot: snapshot, ledger: ledger, extraWords: extraWords))
    }

    /// True when a window title marks a macOS document with unsaved changes:
    /// "Report — Edited", "Report - Edited", or a leading dirty dot such as "• Report.txt".
    package static func hasUnsavedIndicator(windowTitle: String) -> Bool {
        let title = windowTitle.trimmingCharacters(in: .whitespaces)
        let lower = title.lowercased()
        if lower.hasSuffix(" — edited") || lower.hasSuffix(" – edited") || lower.hasSuffix(" - edited") {
            return true
        }
        return title.hasPrefix("•") || title.hasPrefix("●")
    }

    // MARK: Parsing

    private static let quoteEdgePunctuation = CharacterSet(charactersIn: ".,;:!?")

    static func quotedFragments(_ text: String) -> [String] {
        let normalized = text.replacingOccurrences(of: "“", with: "\"").replacingOccurrences(of: "”", with: "\"")
        let parts = normalized.components(separatedBy: "\"")
        guard parts.count >= 3 else { return [] }
        return stride(from: 1, to: parts.count - 1, by: 2)
            .map {
                parts[$0].trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: quoteEdgePunctuation)
                    .trimmingCharacters(in: .whitespaces)
            }
            .filter { !$0.isEmpty }
    }

    private static func contains(_ evidence: String, in visible: [String]) -> Bool {
        visible.contains { $0 == evidence || (evidence.count >= 3 && $0.localizedCaseInsensitiveContains(evidence)) }
            || (evidence.count < 3 && visible.contains { $0.localizedCaseInsensitiveCompare(evidence) == .orderedSame })
    }

    private static let fileExtensions: Set<String> = [
        "txt", "pdf", "png", "jpg", "jpeg", "gif", "heic", "doc", "docx", "rtf", "rtfd", "md", "csv", "xls",
        "xlsx", "pages", "key", "numbers", "swift", "app", "zip", "dmg", "mov", "mp3", "mp4", "json", "js", "py"
    ]

    /// Hostnames from URLs or bare domains, lowercased, without `www.`.
    static func hosts(in text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).compactMap { raw in
            var word = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”()[]<>,;!?"))
                .lowercased()
            while word.hasSuffix(".") { word.removeLast() }
            if let range = word.range(of: "://") { word = String(word[range.upperBound...]) }
            if let slash = word.firstIndex(of: "/") { word = String(word[..<slash]) }
            if word.hasPrefix("www.") { word.removeFirst(4) }
            let labels = word.split(separator: ".", omittingEmptySubsequences: false)
            guard labels.count >= 2, let tld = labels.last, tld.count >= 2, tld.allSatisfy(\.isLetter),
                  !fileExtensions.contains(String(tld)),
                  labels.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } })
            else { return nil }
            return word
        }
    }

    /// Numeric tokens, e.g. "1,234.5", "-3", "518". Thousands separators kept for display.
    static func numbers(in text: String) -> [String] {
        var result: [String] = []
        var current = ""
        let chars = Array(text)
        for (i, c) in chars.enumerated() {
            let next = i + 1 < chars.count ? chars[i + 1] : " "
            if c.isNumber || ((c == "." || c == ",") && !current.isEmpty && next.isNumber) {
                current.append(c)
            } else if c == "-" && current.isEmpty && next.isNumber && (i == 0 || chars[i - 1].isWhitespace) {
                current.append(c)
            } else if !current.isEmpty {
                result.append(current)
                current = ""
            }
        }
        if !current.isEmpty { result.append(current) }
        return result.filter { $0.contains(where: \.isNumber) }
    }

    /// Numbers following the last outcome cue ("= 518", "is 133", "to 100").
    static func resultNumbers(in text: String) -> [String] {
        let lower = " " + text.lowercased() + " "
        guard let cue = resultCues.compactMap({ lower.range(of: $0, options: .backwards) })
            .max(by: { $0.upperBound < $1.upperBound }) else { return [] }
        return numbers(in: String(lower[cue.upperBound...]))
    }

    /// "1,234.50" and "1234.5" compare equal; "518" and "518.0" compare equal.
    static func canonicalNumber(_ token: String) -> String? {
        let cleaned = token.replacingOccurrences(of: ",", with: "")
        guard let value = Double(cleaned), value.isFinite else { return nil }
        if value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
        return String(value)
    }

    private static func hint(missing: [String], shown: Set<String>) -> String {
        let candidates = shown.sorted().prefix(4)
        let seen = candidates.isEmpty ? "" : " Visible numbers: \(candidates.joined(separator: ", "))."
        return "\(missing.joined(separator: ", ")) is not on screen.\(seen) Re-read the result and report only visible values, or redo the calculation."
    }
}
