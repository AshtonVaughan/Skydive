import Foundation
import MachShared

/// What one completed turn left behind, for resolving follow-ups.
package struct TurnSummary: Sendable, Codable, Equatable {
    package var prompt: String
    package var appName: String
    package var windowTitle: String
    package var outcome: String
    package var overlayIDs: [String]
    package var lastAction: String?

    package init(prompt: String, appName: String, windowTitle: String, outcome: String,
                 overlayIDs: [String] = [], lastAction: String? = nil) {
        self.prompt = prompt
        self.appName = appName
        self.windowTitle = windowTitle
        self.outcome = outcome
        self.overlayIDs = overlayIDs
        self.lastAction = lastAction
    }
}

package enum RelativeResolution: Sendable, Equatable {
    /// Revert the last turn locally (CMD+Z or overlay removal), no planner.
    case instantUndo
    case recolorOverlay(id: String, color: String)
    case clearOverlays
    /// Re-run the previous prompt verbatim.
    case repeatLast
    /// A context-dependent follow-up rewritten with crisp prior-turn context.
    case enrichedPrompt(String)
    case passthrough
}

/// Resolves short, context-dependent follow-ups ("undo", "make it red",
/// "now double it", "put that into TextEdit") against recent turns, so local
/// commands never reach the planner and cloud prompts never carry dangling
/// pronouns.
package enum RelativeCommandResolver {
    private static let undoPhrases: Set<String> = [
        "undo", "undo that", "undo it", "undo this", "undo the last", "undo the last thing", "undo last",
        "revert", "revert that", "revert it", "take that back", "take it back", "reverse that", "never mind undo",
        "nevermind undo", "cancel that change", "put it back"
    ]

    private static let clearPhrases: Set<String> = [
        "clear", "clear it", "clear that", "clear all", "clear them", "clear everything", "clear overlays",
        "clear the overlays", "clear the overlay", "clear highlights", "clear the highlights", "clear annotations",
        "clear the screen", "remove it", "remove that", "remove them", "remove the overlay", "remove the overlays",
        "remove overlays", "remove the highlight", "remove the highlights", "hide it", "hide that", "hide them",
        "hide the overlay", "hide the overlays", "dismiss", "dismiss it", "dismiss that", "dismiss them",
        "get rid of it", "get rid of that", "get rid of them", "close the overlay", "close the overlays",
        "erase it", "erase that", "erase them", "erase the overlay", "erase the overlays"
    ]

    private static let repeatPhrases: Set<String> = [
        "again", "do it again", "do that again", "repeat", "repeat that", "repeat it", "repeat the last",
        "once more", "one more time", "same again", "do it once more", "run it again", "rerun", "run that again"
    ]

    private static let colors: Set<String> = [
        "red", "orange", "yellow", "green", "mint", "teal", "cyan", "blue", "indigo", "purple", "violet",
        "pink", "magenta", "brown", "gray", "grey", "black", "white", "gold", "golden", "amber",
        "dark", "light", "navy", "lavender", "lime", "turquoise", "aqua", "coral", "crimson",
        "silver", "beige", "maroon", "olive"
    ]

    private static let shades: Set<String> = [
        "dark", "light", "bright", "pale", "deep", "neon", "pastel", "hot", "sky", "royal", "baby"
    ]

    private static let overlayNouns: Set<String> = [
        "it", "that", "this", "them", "those", "these", "overlay", "overlays", "highlight", "highlights",
        "box", "boxes", "circle", "circles", "arrow", "arrows", "outline", "outlines", "label", "labels",
        "annotation", "annotations", "card", "cards", "marker", "markers", "background", "reply", "guide", "guides"
    ]

    private static let ordinalSelectors: [String: String] = [
        "first": "first", "1st": "first", "1": "1",
        "second": "2", "2nd": "2", "2": "2",
        "third": "3", "3rd": "3", "3": "3",
        "fourth": "4", "4th": "4", "4": "4",
        "fifth": "5", "5th": "5", "5": "5",
        "last": "last", "latest": "last", "newest": "last",
        "all": "all", "every": "all"
    ]

    /// Words that only make sense against a previous turn.
    private static let anaphora: Set<String> = [
        "it", "that", "this", "them", "those", "these", "there", "same", "again", "instead", "previous",
        "result", "answer", "former", "latter", "above", "earlier", "before", "back"
    ]

    /// Transformations of a prior value or object.
    private static let transforms: Set<String> = [
        "double", "triple", "halve", "half", "square", "negate", "invert", "bigger", "smaller", "larger",
        "louder", "quieter", "brighter", "darker", "wider", "narrower", "taller", "shorter", "faster", "slower",
        "more", "less", "increase", "decrease", "add", "subtract", "multiply", "divide", "times", "plus", "minus"
    ]

    private static let leadIns = ["now ", "then ", "also ", "and ", "next ", "ok ", "okay ", "great ", "cool ", "nice "]

    package static func resolve(_ prompt: String, history: [TurnSummary], activeOverlays: [String],
                                notes: [String: String]) -> RelativeResolution {
        let phrase = normalize(prompt)
        guard !phrase.isEmpty else { return .passthrough }
        let words = phrase.split(separator: " ").map(String.init)

        if undoPhrases.contains(phrase), !history.isEmpty || !activeOverlays.isEmpty { return .instantUndo }

        if !activeOverlays.isEmpty {
            if clearPhrases.contains(phrase) { return .clearOverlays }
            if let recolor = recolor(phrase, words: words, overlays: activeOverlays) { return recolor }
        }

        if !history.isEmpty, repeatPhrases.contains(phrase) { return .repeatLast }

        guard let last = history.last, isRelative(phrase, words: words) else { return .passthrough }
        return .enrichedPrompt(enrich(prompt, last: last, history: history, overlays: activeOverlays, notes: notes))
    }

    // MARK: Matching

    /// Lowercase, collapse whitespace, strip punctuation and politeness.
    static func normalize(_ prompt: String) -> String {
        var text = prompt.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "#' ")).inverted)
            .joined(separator: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for prefix in ["please ", "can you ", "could you ", "hey ", "ok ", "okay "] where text.hasPrefix(prefix) {
            text.removeFirst(prefix.count)
        }
        for suffix in [" please", " thanks", " thank you", " for me"] where text.hasSuffix(suffix) {
            text.removeLast(suffix.count)
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    /// "make it red", "color that blue", "turn the box green", "change the first annotation card's background color to green".
    private static func recolor(_ phrase: String, words: [String], overlays: [String]) -> RelativeResolution? {
        guard let verb = words.first, ["make", "turn", "color", "colour", "change", "paint", "recolor", "set", "switch"].contains(verb)
        else { return nil }
        let cleaned = words.map { word -> String in
            if word.hasSuffix("'s"), word.count > 2 { return String(word.dropLast(2)) }
            return word
        }
        guard let colorIdx = cleaned.lastIndex(where: { colors.contains($0) || isHexColor($0) }),
              colorIdx > 0 else { return nil }
        var colorStart = colorIdx
        if colorStart > 1, shades.contains(cleaned[colorStart - 1]), !isHexColor(cleaned[colorIdx]) {
            colorStart -= 1
        }
        let rawColor = cleaned[colorStart...colorIdx].joined(separator: " ")
        let normalizedColor = rawColor.replacingOccurrences(of: "grey", with: "gray")
        let glue: Set<String> = [
            "the", "to", "a", "an", "color", "colour", "into", "of", "in", "active", "current", "its", "be"
        ]
        // Only overlay references; "make the text red" belongs to the app.
        let middle = cleaned[1..<colorStart]
        let trailing = colorIdx + 1 < cleaned.count ? cleaned[(colorIdx + 1)...] : []
        guard trailing.allSatisfy({ ["color", "colour", "background", "please"].contains($0) }) else { return nil }
        let objects = middle.filter { !glue.contains($0) && ordinalSelectors[$0] == nil }
        guard objects.allSatisfy({ overlayNouns.contains($0) || overlays.contains($0) }) else { return nil }
        if middle.contains("all") || middle.contains("every") {
            return .recolorOverlay(id: "all", color: normalizedColor)
        }
        if let named = overlays.last(where: { cleaned.contains($0.lowercased()) }) {
            return .recolorOverlay(id: named, color: normalizedColor)
        }
        if let ordinalWord = middle.first(where: { ordinalSelectors[$0] != nil }),
           let selector = ordinalSelectors[ordinalWord] {
            return .recolorOverlay(id: selector, color: normalizedColor)
        }
        guard let id = overlays.last else { return nil }
        return .recolorOverlay(id: id, color: normalizedColor)
    }

    private static func isHexColor(_ word: String) -> Bool {
        let hex = word.hasPrefix("#") ? word.dropFirst() : Substring(word)
        return word.hasPrefix("#") && [3, 6, 8].contains(hex.count) && hex.allSatisfy(\.isHexDigit)
    }

    /// Does the prompt depend on a previous turn to be understood?
    private static func isRelative(_ phrase: String, words: [String]) -> Bool {
        if ["try again", "try that again", "retry", "do the same", "do the same thing", "same thing", "same"]
            .contains(where: { phrase == $0 || phrase.hasPrefix($0 + " ") }) { return true }
        if leadIns.contains(where: phrase.hasPrefix), words.count <= 12 { return true }
        let short = words.count <= 10
        if short, words.contains(where: anaphora.contains) { return true }
        if short, words.contains(where: transforms.contains),
           words.contains(where: { anaphora.contains($0) || Double($0) != nil }) { return true }
        return words.count <= 3 && words.contains(where: transforms.contains)
    }

    // MARK: Rewriting

    private static func enrich(_ prompt: String, last: TurnSummary, history: [TurnSummary],
                               overlays: [String], notes: [String: String]) -> String {
        var lines: [String] = []
        if history.count >= 2 {
            let earlier = history[history.count - 2]
            lines.append("Earlier request: \"\(clip(earlier.prompt, 120))\" in \(clip(earlier.appName, 40)) → \(clip(earlier.outcome, 100))")
        }
        var previous = "Previous request: \"\(clip(last.prompt, 160))\" in \(clip(last.appName, 40))"
        if !last.windowTitle.isEmpty { previous += " (window \"\(clip(last.windowTitle, 80))\")" }
        previous += " → " + clip(last.outcome.isEmpty ? "no recorded outcome" : last.outcome, 160)
        lines.append(previous)
        if let action = last.lastAction, !action.isEmpty, !action.hasPrefix("T ") {
            lines.append("Last action: " + clip(action, 80))
        }
        let resultNumber = SelfCritiqueVerifier.numbers(in: last.outcome).last
        if let resultNumber { lines.append("Previous result value: " + resultNumber) }
        let ids = overlays.isEmpty ? last.overlayIDs : overlays
        if !ids.isEmpty { lines.append("Active overlays: " + ids.suffix(6).joined(separator: ", ")) }
        let relevant = notes.sorted { $0.key < $1.key }.suffix(6)
        if !relevant.isEmpty {
            lines.append("Notes: " + relevant.map { "\($0.key)=\(clip($0.value, 60))" }.joined(separator: "; "))
        }
        let phrase = normalize(prompt)
        if ["try again", "try that again", "retry"].contains(where: { phrase.hasPrefix($0) }) {
            lines.append("The previous attempt may not have succeeded; re-check the screen before acting.")
        }
        lines.append("Follow-up (resolve \"it\"/\"that\"/\"same\" against the previous request): "
                     + prompt.trimmingCharacters(in: .whitespacesAndNewlines))
        return lines.joined(separator: " — ")
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count <= limit ? flat : String(flat.prefix(limit - 1)) + "…"
    }
}
