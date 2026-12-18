import Foundation
import MachShared
import Synchronization

/// What a spoken utterance asks of a running (or idle) agent.
public enum VoiceSteeringIntent: Sendable, Equatable {
    /// Abort the current action immediately.
    case hardStop
    /// Yield control to the user without discarding the plan.
    case pause
    /// Resume after a pause or a clarification gate.
    case resume
    /// Revert the most recent change.
    case undo
    /// Recolor the overlay. The payload is a lowercase color phrase such as "green" or "dark blue".
    case recolorOverlay(String)
    /// A short answer to a pending question. Numbers are canonical digits ("130", "2.5", "50%"),
    /// yes/no answers are "yes" or "no", anything else is the cleaned short phrase.
    case clarificationValue(String)
    /// A relative correction to the previous action ("zoom in more", "the other one").
    case relativeAdjustment(String)
    /// A complete spoken command.
    case instruction(String)

    /// Control intents interrupt the agent and must never be delivered twice for one utterance.
    public var isControl: Bool {
        switch self {
        case .hardStop, .pause, .resume, .undo: return true
        default: return false
        }
    }

    /// Strictly non-mutating interruption/steering commands safe to trigger from partial transcripts.
    public var isNonMutatingInterrupt: Bool {
        switch self {
        case .hardStop, .pause: return true
        default: return false
        }
    }

    /// Whether executing this intent can mutate desktop or workspace state.
    public var isMutating: Bool {
        switch self {
        case .undo, .recolorOverlay, .relativeAdjustment, .instruction: return true
        case .hardStop, .pause, .resume, .clarificationValue: return false
        }
    }
}

/// Guards spoken approval of destructive/sensitive confirmation dialogs by requiring
/// that speech began at or after the moment the dialog was presented
/// (`utteranceStartedAt >= confirmationPresentedAt`). Prevents pre-existing
/// mid-sentence speech from accidentally approving a newly displayed dialog.
public struct TemporalConfirmationGuard: Sendable {
    public enum Decision: Sendable, Equatable {
        case allow(phrase: String)
        case rejectPreExistingSpeech(utteranceStartedAt: Date, presentedAt: Date)
        case rejectExpired(now: Date, expiresAt: Date)
        case notAffirmative
    }

    public static let affirmativePhrases: Set<String> = [
        "yes", "yeah", "yep", "yup", "allow", "approve", "confirm", "confirmed",
        "go ahead", "proceed", "continue", "do it", "ok", "okay", "sure", "affirmative"
    ]

    public static let denialPhrases: Set<String> = [
        "no", "nope", "nah", "deny", "decline", "cancel", "stop", "don't", "dont", "reject", "abort"
    ]

    private static let politeSuffixes: Set<String> = ["please", "thanks", "thank", "you", "pls"]

    /// Normalizes a confirmation utterance and checks both semantic affirmativeness
    /// and strict temporal onset (`utteranceStartedAt >= confirmationPresentedAt`).
    public static func evaluate(
        transcript: String,
        utteranceStartedAt: Date,
        confirmationPresentedAt: Date,
        expiresAt: Date? = nil,
        now: Date = Date()
    ) -> Decision {
        let tokens = VoiceSteeringClassifier.tokenize(transcript)
            .filter { !politeSuffixes.contains($0) }
        guard !tokens.isEmpty, tokens.count <= 3 else { return .notAffirmative }
        let phrase = tokens.joined(separator: " ")
        guard affirmativePhrases.contains(phrase) else { return .notAffirmative }
        if let expiresAt, now > expiresAt {
            return .rejectExpired(now: now, expiresAt: expiresAt)
        }
        guard utteranceStartedAt >= confirmationPresentedAt else {
            return .rejectPreExistingSpeech(
                utteranceStartedAt: utteranceStartedAt,
                presentedAt: confirmationPresentedAt
            )
        }
        return .allow(phrase: phrase)
    }

    /// Evaluates a `SpeechTranscript` event. Partial transcripts can never approve a confirmation.
    public static func evaluate(
        _ transcript: SpeechTranscript,
        confirmationPresentedAt: Date,
        expiresAt: Date? = nil,
        now: Date = Date()
    ) -> Decision {
        guard transcript.isFinal else { return .notAffirmative }
        return evaluate(
            transcript: transcript.text,
            utteranceStartedAt: transcript.utteranceStartedAt,
            confirmationPresentedAt: confirmationPresentedAt,
            expiresAt: expiresAt,
            now: now
        )
    }

    /// Convenience predicate returning `true` iff `evaluate(...)` returns `.allow`.
    public static func canApprove(
        transcript: String,
        utteranceStartedAt: Date,
        confirmationPresentedAt: Date,
        expiresAt: Date? = nil,
        now: Date = Date()
    ) -> Bool {
        if case .allow = evaluate(
            transcript: transcript,
            utteranceStartedAt: utteranceStartedAt,
            confirmationPresentedAt: confirmationPresentedAt,
            expiresAt: expiresAt,
            now: now
        ) {
            return true
        }
        return false
    }

    /// Returns `true` when `transcript` clearly denies/cancels a pending confirmation.
    public static func isDenial(_ transcript: String) -> Bool {
        let tokens = VoiceSteeringClassifier.tokenize(transcript)
            .filter { !politeSuffixes.contains($0) }
        guard !tokens.isEmpty, tokens.count <= 3 else { return false }
        let phrase = tokens.joined(separator: " ")
        return denialPhrases.contains(phrase)
    }
}

/// Deterministic, allocation-light classifier for live transcripts. Every call
/// is a single pass over at most a few dozen tokens; no regular expressions,
/// no model calls, no I/O.
///
/// Copies share deduplication state, so one classifier can be captured by the
/// partial and final transcript callbacks of the same voice session.
public struct VoiceSteeringClassifier: Sendable {
    /// Suppress repeats of the same control intent or identical final phrase inside this window.
    public let dedupWindowMs: Double
    private let state: DedupState

    public init(
        dedupWindowMs: Double = 1500,
        onStablePartialWarmup: (@Sendable (String) -> Void)? = nil
    ) {
        self.dedupWindowMs = max(0, dedupWindowMs)
        state = DedupState(onStablePartialWarmup: onStablePartialWarmup)
    }

    /// Optional speech-time read-only perception warmup callback. Fires at most
    /// once per utterance when a non-interrupting partial reaches >= 2 meaningful words.
    public var onStablePartialWarmup: (@Sendable (String) -> Void)? {
        state.warmupHandler
    }

    /// Installs or clears the strictly read-only perception warmup callback.
    public func setStablePartialWarmup(_ handler: (@Sendable (String) -> Void)?) {
        state.setWarmupHandler(handler)
    }

    // MARK: Public API

    /// Fires on strictly non-mutating interruption/steering commands (`hardStop`, `pause`)
    /// as soon as the phrase appears in a partial transcript. Mutating commands such as
    /// `.undo` are never triggered from partial transcripts and require finalization.
    /// Each spoken occurrence fires at most once, however many times the recognizer revises the partial.
    public func classifyPartial(_ text: String, expectingClarification: Bool) -> VoiceSteeringIntent? {
        let tokens = Self.tokenize(text)
        state.notePartial()
        guard !tokens.isEmpty else { return nil }
        // While a question is pending, a bare "wait" or "stop" is still steering,
        // but short numeric answers must not be mistaken for anything else.
        var best: (intent: VoiceSteeringIntent, count: Int)?
        for (intent, count) in Self.partialControls(tokens) where count > 0 {
            guard intent.isNonMutatingInterrupt else { continue }
            if best == nil || Self.priority(intent) > Self.priority(best!.intent) { best = (intent, count) }
        }
        if let best {
            return state.firePartial(best.intent, occurrences: best.count, windowMs: dedupWindowMs) ? best.intent : nil
        }
        // Strictly read-only perception warmup once per utterance when a stable
        // partial reaches >= 2 non-filler words (never mutates desktop state).
        let meaningful = Self.stripFillers(tokens)
        if meaningful.count >= 2 {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                state.fireWarmupOnce(trimmed)
            }
        }
        return nil
    }

    /// Convenience overload accepting a `SpeechTranscript`.
    public func classifyPartial(_ transcript: SpeechTranscript, expectingClarification: Bool) -> VoiceSteeringIntent? {
        classifyPartial(transcript.text, expectingClarification: expectingClarification)
    }

    /// Parses a final utterance. Pure apart from closing the current utterance
    /// for partial deduplication; it always returns an intent.
    public func classifyFinal(_ text: String, expectingClarification: Bool) -> VoiceSteeringIntent {
        state.closeUtterance()
        return Self.parseFinal(text, expectingClarification: expectingClarification)
    }

    /// Like `classifyFinal`, but returns nil when this utterance's control
    /// intent was already delivered from a partial, or when the identical
    /// phrase was delivered inside the deduplication window.
    public func fireFinal(_ text: String, expectingClarification: Bool) -> VoiceSteeringIntent? {
        let intent = Self.parseFinal(text, expectingClarification: expectingClarification)
        let key = Self.tokenize(text).joined(separator: " ")
        return state.fireFinal(intent, key: key, windowMs: dedupWindowMs) ? intent : nil
    }

    /// Convenience overload accepting a finalized `SpeechTranscript`.
    public func fireFinal(_ transcript: SpeechTranscript, expectingClarification: Bool) -> VoiceSteeringIntent? {
        guard transcript.isFinal else { return nil }
        return fireFinal(transcript.text, expectingClarification: expectingClarification)
    }

    /// Evaluates whether a finalized spoken utterance may approve a confirmation
    /// dialog presented at `presentedAt`, rejecting speech that began before the dialog appeared.
    public func evaluateConfirmation(
        _ transcript: SpeechTranscript,
        presentedAt: Date,
        expiresAt: Date? = nil,
        now: Date = Date()
    ) -> TemporalConfirmationGuard.Decision {
        TemporalConfirmationGuard.evaluate(
            transcript,
            confirmationPresentedAt: presentedAt,
            expiresAt: expiresAt,
            now: now
        )
    }

    /// Forgets all deduplication history, e.g. when voice mode restarts.
    public func reset() { state.reset() }

    // MARK: Final parsing

    static func parseFinal(_ text: String, expectingClarification: Bool) -> VoiceSteeringIntent {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = tokenize(raw)
        let tokens = stripFillers(all)
        guard !tokens.isEmpty else {
            // "Okay." is an answer when a question is pending.
            if expectingClarification, let value = clarification(all) { return .clarificationValue(value) }
            return .instruction(raw)
        }

        // "Never mind, open Mail instead" → the remainder is the real command.
        if let remainder = commandAfterLeadingControl(raw) {
            return parseFinal(remainder, expectingClarification: expectingClarification)
        }

        if let control = wholeUtteranceControl(tokens) { return control }

        if expectingClarification, let value = clarification(tokens) { return .clarificationValue(value) }
        if let color = recolor(tokens) { return .recolorOverlay(color) }
        if let relative = relative(tokens) { return .relativeAdjustment(relative) }
        // A bare number has no other meaning, even without a pending question.
        if let number = number(stripPoliteness(tokens)) { return .clarificationValue(number) }
        return .instruction(raw)
    }

    // MARK: Vocabulary

    private static let fillers: Set<String> = [
        "um", "uh", "uhm", "erm", "er", "hmm", "mm", "ah", "hey", "okay", "ok", "so", "well",
        "like", "actually", "alright", "right", "now", "just", "and",
    ]
    private static let politeness: Set<String> = ["please", "thanks", "thank", "you", "pls"]
    /// Words that may follow a control verb without turning it into an instruction.
    private static let complements: Set<String> = [
        "it", "that", "this", "now", "please", "everything", "all", "there", "right", "a", "sec",
        "second", "moment", "minute", "for", "me", "the", "last", "one", "change", "step", "thing",
        "action", "up", "then", "again", "immediately", "quick", "bit", "no", "oh", "wait",
        "ok", "okay", "yeah", "yes", "already", "on", "here", "you", "thanks",
    ]
    private static let negators: Set<String> = ["dont", "don't", "never", "not", "no", "cant", "can't", "wont", "won't"]

    /// Single-word partial triggers. Exact token match only, so "stopwatch",
    /// "waiting" and "cancellation" never fire.
    private static let stopWords: Set<String> = ["stop", "abort", "cancel", "freeze", "halt"]
    private static let pauseWords: Set<String> = ["wait", "pause"]
    private static let undoWords: Set<String> = ["undo", "revert"]
    private static let resumeWords: Set<String> = ["continue", "resume", "proceed"]
    /// Nouns that turn a stop word into an ordinary phrase ("bus stop", "stop sign").
    private static let compoundAfter: Set<String> = ["sign", "signs", "button", "buttons", "watch", "time", "list"]
    private static let compoundBefore: Set<String> = ["bus", "full", "pit", "truck", "the", "a"]

    // MARK: Tokenizing

    static func tokenize(_ text: String) -> [String] {
        var out: [String] = []
        out.reserveCapacity(16)
        var word = ""
        func flush() { if !word.isEmpty { out.append(word); word = "" } }
        let scalars = Array(text.lowercased().unicodeScalars)
        for (i, scalar) in scalars.enumerated() {
            let c = Character(scalar)
            if c.isLetter || c.isNumber || c == "%" {
                word.append(c)
            } else if c == "'" || c == "’", !word.isEmpty {
                word.append("'")
            } else if (c == "." || c == ":"), !word.isEmpty, word.last?.isNumber == true,
                      i + 1 < scalars.count, Character(scalars[i + 1]).isNumber {
                word.append(c) // keep 2.5 and 1:30 whole
            } else {
                flush()
            }
        }
        flush()
        return out
    }

    private static func stripFillers(_ tokens: [String]) -> [String] {
        var start = 0
        while start < tokens.count, fillers.contains(tokens[start]) || politeness.contains(tokens[start]) { start += 1 }
        return Array(tokens[start...])
    }

    private static func stripPoliteness(_ tokens: [String]) -> [String] {
        tokens.filter { !politeness.contains($0) && !fillers.contains($0) }
    }

    // MARK: Partial controls

    private static func priority(_ intent: VoiceSteeringIntent) -> Int {
        switch intent {
        case .hardStop: return 3
        case .undo: return 2
        case .pause: return 1
        default: return 0
        }
    }

    /// Counts unnegated occurrences of strictly non-mutating partial-fireable controls
    /// (`hardStop` and `pause`). Mutating intents like `.undo` require a finalized transcript.
    private static func partialControls(_ t: [String]) -> [(VoiceSteeringIntent, Int)] {
        var stop = 0, pause = 0
        for i in t.indices {
            let w = t[i]
            let prev = i > 0 ? t[i - 1] : ""
            let next = i + 1 < t.count ? t[i + 1] : ""
            let negated = negators.contains(prev) || (prev == "to" && i > 1 && ["want", "need", "have"].contains(t[i - 2]))
            if stopWords.contains(w) {
                if negated || compoundAfter.contains(next) || (w == "stop" && compoundBefore.contains(prev)) { continue }
                stop += 1
            } else if pauseWords.contains(w) {
                if negated || compoundAfter.contains(next) { continue }
                pause += 1
            } else if w == "hold" && next == "on" {
                if !negated { pause += 1 }
            } else if w == "let", next == "me", i + 3 < t.count, t[i + 2] == "do",
                      ["this", "that", "it"].contains(t[i + 3]) {
                pause += 1
            }
        }
        return [(.hardStop, stop), (.pause, pause)]
    }

    // MARK: Whole-utterance controls

    /// Returns a control intent when the utterance consists only of control
    /// phrases plus fillers and complements ("okay stop", "undo that please",
    /// "hold on a sec", "you can keep going").
    private static func wholeUtteranceControl(_ t: [String]) -> VoiceSteeringIntent? {
        var found: VoiceSteeringIntent?
        var i = 0
        func take(_ intent: VoiceSteeringIntent, _ width: Int) {
            if found == nil || priority(intent) > priority(found!) { found = intent }
            i += width
        }
        while i < t.count {
            let w = t[i]
            let next = i + 1 < t.count ? t[i + 1] : ""
            let third = i + 2 < t.count ? t[i + 2] : ""
            if stopWords.contains(w) { take(.hardStop, 1) }
            else if pauseWords.contains(w) { take(.pause, 1) }
            else if w == "hold" && next == "on" { take(.pause, 2) }
            else if w == "let" && next == "me" && third == "do" { take(.pause, 3) }
            else if w == "let" && next == "me" && (third == "handle" || third == "take") { take(.pause, 3) }
            else if undoWords.contains(w) { take(.undo, 1) }
            else if w == "never" && next == "mind" { take(.undo, 2) }
            else if (w == "go" || w == "step") && next == "back" { take(.undo, 2) }
            else if ["bring", "put", "change", "set", "switch"].contains(w), ["that", "it", "this"].contains(next), third == "back" { take(.undo, 3) }
            else if resumeWords.contains(w) { take(.resume, 1) }
            else if (w == "keep" || w == "carry") && (next == "going" || next == "on") { take(.resume, 2) }
            else if w == "go" && (next == "ahead" || next == "on") { take(.resume, 2) }
            else if w == "you" && (next == "can" || next == "may") { i += 2 }
            else if (w == "i'm" || w == "im") && next == "done" { take(.resume, 2) }
            else if w == "done" && found == nil && t.count <= 2 { take(.resume, 1) }
            else if complements.contains(w) || fillers.contains(w) || politeness.contains(w) { i += 1 }
            else { return nil }
        }
        // "no" alone is an answer, not a control.
        return found
    }

    /// "Never mind, open Mail instead" / "Stop. Click Save." → the text after
    /// the leading control phrase, when it is separated by punctuation and long
    /// enough to be a command of its own.
    private static func commandAfterLeadingControl(_ raw: String) -> String? {
        guard let cut = raw.firstIndex(where: { ",.;!?—".contains($0) }) else { return nil }
        let head = tokenize(String(raw[..<cut]))
        guard !head.isEmpty, wholeUtteranceControl(head) != nil else { return nil }
        let tail = raw[raw.index(after: cut)...].trimmingCharacters(in: CharacterSet(charactersIn: " ,.;!?—"))
        let tailTokens = stripFillers(tokenize(tail))
        guard tailTokens.count >= 2, wholeUtteranceControl(tailTokens) == nil else { return nil }
        return tail
    }

    // MARK: Clarification

    private static let yes: Set<String> = ["yes", "yeah", "yep", "yup", "sure", "correct", "affirmative", "ok", "okay", "right", "exactly", "definitely"]
    private static let no: Set<String> = ["no", "nope", "nah", "negative", "incorrect"]

    private static func clarification(_ tokens: [String]) -> String? {
        let t = stripPoliteness(tokens)
        let all = tokens.filter { !politeness.contains($0) }
        if let n = number(t) { return n }
        if !all.isEmpty, all.count <= 3 {
            if all.allSatisfy({ yes.contains($0) || $0 == "do" || $0 == "it" || $0 == "that" || $0 == "is" }),
               all.contains(where: yes.contains) { return "yes" }
            if all.allSatisfy({ no.contains($0) || $0 == "thanks" || $0 == "not" || $0 == "dont" || $0 == "don't" }),
               all.contains(where: no.contains) { return "no" }
        }
        guard !t.isEmpty, t.count <= 4 else { return nil }
        // Short answers like "the second one" or "Safari": hand them back verbatim.
        return t.joined(separator: " ")
    }

    // MARK: Spoken numbers

    private static let units: [String: Int] = [
        "zero": 0, "oh": 0, "o": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
        "six": 6, "seven": 7, "eight": 8, "nine": 9,
    ]
    private static let teens: [String: Int] = [
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15,
        "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19,
    ]
    private static let tens: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fourty": 40, "fifty": 50, "sixty": 60,
        "seventy": 70, "eighty": 80, "ninety": 90,
    ]
    private static let scales: [String: Int] = ["thousand": 1000, "million": 1_000_000]

    /// Parses a token run that is entirely a number ("one thirty" → "130",
    /// "hundred and thirty" → "130", "two point five" → "2.5", "fifty percent"
    /// → "50%", "130" → "130", "1:30" → "130"). Returns nil if any token is
    /// not part of a number.
    static func number(_ input: [String]) -> String? {
        var t = input
        guard !t.isEmpty, t.count <= 12 else { return nil }
        var suffix = ""
        var sign = ""
        if t.last == "percent" { suffix = "%"; t.removeLast() }
        else if t.count >= 2, t[t.count - 2] == "per", t.last == "cent" { suffix = "%"; t.removeLast(2) }
        if t.first == "minus" || t.first == "negative" { sign = "-"; t.removeFirst() }
        guard !t.isEmpty else { return nil }

        // Recognizer-formatted digits: "130", "130%", "2.5", "1:30".
        if t.count == 1 {
            var w = t[0]
            if w.hasSuffix("%") { suffix = "%"; w.removeLast() }
            if !w.isEmpty, w.allSatisfy({ $0.isNumber || $0 == "." || $0 == ":" }),
               w.first?.isNumber == true, w.last?.isNumber == true,
               w.filter({ $0 == "." }).count <= 1 {
                return sign + w.replacingOccurrences(of: ":", with: "") + suffix
            }
        }

        enum Last { case none, unit, teen, tens, hundred, scale }
        var groups: [String] = []
        var total = 0, current = 0
        var last = Last.none
        var any = false
        var decimals = ""
        var inDecimal = false

        func flush() {
            if any { groups.append(String(total + current)) }
            total = 0; current = 0; last = .none; any = false
        }

        for (index, w) in t.enumerated() {
            if inDecimal {
                if let u = units[w] { decimals += String(u); continue }
                if w.allSatisfy(\.isNumber) { decimals += w; continue }
                return nil
            }
            if w == "and" && last == .hundred { continue }
            if (w == "a" || w == "an") && index + 1 < t.count && (t[index + 1] == "hundred" || scales[t[index + 1]] != nil) {
                current = 1; last = .unit; any = true; continue
            }
            if w == "point" || w == "dot" {
                guard any || groups.isEmpty else { return nil }
                inDecimal = true; continue
            }
            if let u = units[w] {
                switch last {
                case .tens, .hundred, .scale: current += u
                case .none: current = u
                case .unit, .teen: flush(); current = u
                }
                last = .unit; any = true
            } else if let v = teens[w] {
                switch last {
                case .hundred, .scale: current += v
                case .none: current = v
                case .unit, .teen, .tens: flush(); current = v
                }
                last = .teen; any = true
            } else if let v = tens[w] {
                switch last {
                case .hundred, .scale: current += v
                case .none: current = v
                case .unit, .teen, .tens: flush(); current = v
                }
                last = .tens; any = true
            } else if w == "hundred" {
                // "twelve hundred" → 1200; "hundred thirty" → 130.
                current = (current == 0 ? 1 : current) * 100
                last = .hundred; any = true
            } else if let s = scales[w] {
                total += (current == 0 ? 1 : current) * s
                current = 0; last = .scale; any = true
            } else if w.allSatisfy(\.isNumber) {
                // Mixed forms like "1 thirty" are rare; treat digit tokens as their own group.
                flush(); groups.append(w)
            } else {
                return nil
            }
        }
        flush()
        guard !groups.isEmpty else { return nil }
        var value = groups.joined()
        if inDecimal {
            guard !decimals.isEmpty else { return nil }
            value += "." + decimals
        }
        return sign + value + suffix
    }

    // MARK: Overlay recolor

    private static let colors: Set<String> = [
        "red", "orange", "yellow", "green", "blue", "purple", "violet", "pink", "white", "black",
        "gray", "grey", "teal", "cyan", "magenta", "indigo", "brown", "gold", "golden", "silver",
        "mint", "navy", "lavender", "lime", "turquoise", "aqua", "coral", "crimson", "amber",
        "beige", "maroon", "olive", "transparent", "clear", "rainbow",
    ]
    private static let shades: Set<String> = ["dark", "light", "bright", "pale", "deep", "neon", "pastel", "hot", "sky", "royal", "baby"]
    private static let recolorVerbs: Set<String> = ["make", "change", "turn", "set", "color", "colour", "paint", "recolor", "switch", "use"]
    private static let recolorTargets: Set<String> = [
        "it", "background", "overlay", "overlays", "glow", "highlight", "highlights", "cursor", "orb",
        "border", "outline", "theme", "color", "colour", "this", "that", "backdrop", "hud", "bubble",
        "card", "cards", "annotation", "annotations", "box", "boxes", "circle", "circles", "arrow", "arrows",
        "guide", "guides", "reply"
    ]
    private static let recolorOrdinals: Set<String> = [
        "first", "second", "third", "fourth", "fifth", "1st", "2nd", "3rd", "4th", "5th",
        "last", "latest", "all", "every", "1", "2", "3", "4", "5"
    ]

    private static func recolor(_ t: [String]) -> String? {
        let normalized = t.map { token -> String in
            if token.hasSuffix("'s"), token.count > 2 { return String(token.dropLast(2)) }
            return token
        }
        guard normalized.count <= 12, let verbIndex = normalized.firstIndex(where: recolorVerbs.contains),
              let colorIndex = normalized.lastIndex(where: colors.contains), colorIndex > verbIndex
        else { return nil }
        let between = normalized[(verbIndex + 1)..<colorIndex]
        guard between.contains(where: recolorTargets.contains) || normalized[verbIndex] == "color" || normalized[verbIndex] == "colour"
                || normalized[verbIndex] == "paint" || normalized[verbIndex] == "recolor" else { return nil }
        // Every word between the verb and the color must be a target, ordinal, article or preposition.
        let glue: Set<String> = ["the", "a", "an", "to", "into", "in", "back", "its", "it's", "your", "overlay's", "of", "more", "be", "active", "current"]
        guard between.allSatisfy({
            recolorTargets.contains($0) || recolorOrdinals.contains($0) || glue.contains($0) || shades.contains($0) || colors.contains($0)
        }) else { return nil }
        var start = colorIndex
        while start > verbIndex + 1, shades.contains(normalized[start - 1]) { start -= 1 }
        return normalized[start...colorIndex].joined(separator: " ")
    }

    // MARK: Relative adjustments

    private static let comparatives: Set<String> = [
        "bigger", "smaller", "larger", "higher", "lower", "wider", "narrower", "taller", "shorter",
        "faster", "slower", "louder", "quieter", "softer", "brighter", "dimmer", "darker", "lighter",
        "further", "farther", "closer", "harder", "longer", "thicker", "thinner",
    ]
    private static let referential: [[String]] = [
        ["other", "one"], ["next", "one"], ["previous", "one"], ["last", "one"], ["that", "one"],
        ["one", "below"], ["one", "above"], ["one", "before"], ["one", "after"], ["first", "one"],
        ["second", "one"], ["third", "one"], ["left", "one"], ["right", "one"], ["top", "one"],
        ["bottom", "one"], ["one", "more", "time"], ["do", "it", "again"], ["same", "again"],
    ]

    private static func relative(_ t: [String]) -> String? {
        let words = stripPoliteness(t)
        guard !words.isEmpty, words.count <= 6 else { return nil }
        let phrase = words.joined(separator: " ")
        if words.contains(where: comparatives.contains) && words.count <= 5 { return phrase }
        // "more"/"less"/"again" only count at the end ("zoom in more", not "open more tools").
        if let lastWord = words.last, ["more", "less", "again", "further", "slightly"].contains(lastWord) { return phrase }
        if words.count >= 2, words[words.count - 2] == "a", ["bit", "little", "touch", "tad"].contains(words[words.count - 1]) {
            return phrase
        }
        if words.count <= 4, words.contains("too") { return phrase }
        for pattern in referential where contains(words, pattern) { return phrase }
        return nil
    }

    private static func contains(_ words: [String], _ pattern: [String]) -> Bool {
        guard pattern.count <= words.count else { return false }
        for i in 0...(words.count - pattern.count) where Array(words[i..<(i + pattern.count)]) == pattern { return true }
        return false
    }
}

/// Shared deduplication state. Copies of a classifier share one instance.
private final class DedupState: Sendable {
    private struct State {
        /// Occurrences of each control already delivered in the open utterance.
        var utterance: [Int: Int] = [:]
        /// Controls delivered from partials since the last final.
        var firedFromPartial: Set<Int> = []
        /// Last delivery time of each control, across utterances.
        var lastFiredNs: [Int: UInt64] = [:]
        var lastFinalKey = ""
        var lastFinalNs: UInt64 = 0
        var lastPartialNs: UInt64 = 0
        var warmupFiredForUtterance = false
        var onStablePartialWarmup: (@Sendable (String) -> Void)?
    }
    private let state: Mutex<State>

    init(onStablePartialWarmup: (@Sendable (String) -> Void)? = nil) {
        var initial = State()
        initial.onStablePartialWarmup = onStablePartialWarmup
        self.state = Mutex(initial)
    }

    var warmupHandler: (@Sendable (String) -> Void)? {
        state.withLock { $0.onStablePartialWarmup }
    }

    func setWarmupHandler(_ handler: (@Sendable (String) -> Void)?) {
        state.withLock { $0.onStablePartialWarmup = handler }
    }

    func fireWarmupOnce(_ text: String) {
        let callback: (@Sendable (String) -> Void)? = state.withLock { s in
            guard !s.warmupFiredForUtterance, let handler = s.onStablePartialWarmup else { return nil }
            s.warmupFiredForUtterance = true
            return handler
        }
        callback?(text)
    }

    private static func kind(_ intent: VoiceSteeringIntent) -> Int? {
        switch intent {
        case .hardStop: return 0
        case .pause: return 1
        case .resume: return 2
        case .undo: return 3
        default: return nil
        }
    }

    func firePartial(_ intent: VoiceSteeringIntent, occurrences: Int, windowMs: Double) -> Bool {
        // Defense in depth: partial transcripts may only trigger strictly non-mutating
        // interruption/steering intents (never `.undo` or other mutating actions).
        guard intent.isNonMutatingInterrupt, let kind = Self.kind(intent) else { return false }
        let now = MachClock.nowNanos()
        return state.withLock { s in
            // The recognizer re-sends and revises partials. Only a new spoken
            // occurrence, outside the window, fires again.
            let seen = s.utterance[kind, default: 0]
            guard occurrences > seen else {
                s.utterance[kind] = occurrences // follow downward revisions
                return false
            }
            s.utterance[kind] = occurrences
            if let last = s.lastFiredNs[kind], Double(now &- last) / 1_000_000 < windowMs { return false }
            s.lastFiredNs[kind] = now
            s.firedFromPartial.insert(kind)
            return true
        }
    }

    /// Every partial refreshes the open utterance. A long gap means the
    /// previous utterance ended without a final, so its counts are dropped.
    func notePartial() {
        let now = MachClock.nowNanos()
        state.withLock { s in
            if s.lastPartialNs != 0, Double(now &- s.lastPartialNs) / 1_000_000 > 2000 {
                s.utterance.removeAll(keepingCapacity: true)
                s.firedFromPartial.removeAll(keepingCapacity: true)
                s.warmupFiredForUtterance = false
            }
            s.lastPartialNs = now
        }
    }

    func closeUtterance() {
        state.withLock { s in
            s.utterance.removeAll(keepingCapacity: true)
            s.firedFromPartial.removeAll(keepingCapacity: true)
            s.warmupFiredForUtterance = false
        }
    }

    func fireFinal(_ intent: VoiceSteeringIntent, key: String, windowMs: Double) -> Bool {
        let now = MachClock.nowNanos()
        return state.withLock { s in
            defer {
                s.utterance.removeAll(keepingCapacity: true)
                s.firedFromPartial.removeAll(keepingCapacity: true)
                s.warmupFiredForUtterance = false
            }
            if let kind = Self.kind(intent) {
                if s.firedFromPartial.contains(kind) { return false }
                if let last = s.lastFiredNs[kind], Double(now &- last) / 1_000_000 < windowMs { return false }
                s.lastFiredNs[kind] = now
            }
            if !key.isEmpty, key == s.lastFinalKey, Double(now &- s.lastFinalNs) / 1_000_000 < windowMs { return false }
            s.lastFinalKey = key
            s.lastFinalNs = now
            return true
        }
    }

    func reset() {
        state.withLock { s in
            let handler = s.onStablePartialWarmup
            s = State()
            s.onStablePartialWarmup = handler
        }
    }
}
