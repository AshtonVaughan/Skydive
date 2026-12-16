import AVFoundation
import Foundation

/// Spoken talk-back for short replies. Uses the best installed local English
/// voice, never the network, and can be cut off mid-word by the user.
///
/// The synthesizer is created on the first `speak`, so an idle engine owns no
/// audio resources and `bargeInStop()` on it is effectively free.
@MainActor
package final class VoiceReplyEngine: NSObject, AVSpeechSynthesizerDelegate {
    /// Longest reply spoken aloud. Anything longer belongs on screen.
    nonisolated package static let maxSpokenCharacters = 260

    package var isEnabled: Bool = true {
        didSet { if !isEnabled { bargeInStop() } }
    }
    package private(set) var isSpeaking: Bool = false
    package var onSpeakingChanged: ((Bool) -> Void)?

    private var synthesizer: AVSpeechSynthesizer?
    private var voice: AVSpeechSynthesisVoice?
    /// Utterances queued or speaking. Delegate callbacks for anything not
    /// in this set (e.g. after a barge-in) are stale and ignored.
    private var pending: Set<ObjectIdentifier> = []

    isolated deinit {
        synthesizer?.delegate = nil
        synthesizer?.stopSpeaking(at: .immediate)
    }

    /// Speak `text` as natural prose. Markdown, code and links are reduced to
    /// what a person would say, and long replies are trimmed at a sentence.
    package func speak(_ text: String, interruptExisting: Bool = true) {
        guard isEnabled else { return }
        let spoken = Self.sanitizeForSpeech(text)
        guard !spoken.isEmpty else { return }
        let synthesizer = self.synthesizer ?? makeSynthesizer()
        if interruptExisting, !pending.isEmpty {
            pending.removeAll()
            synthesizer.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: spoken)
        utterance.voice = voice
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * 1.04)
        utterance.preUtteranceDelay = 0
        utterance.postUtteranceDelay = 0
        pending.insert(ObjectIdentifier(utterance))
        setSpeaking(true)
        synthesizer.speak(utterance)
    }

    /// Hard stop for voice onset, physical takeover, Escape and Stop. State
    /// flips synchronously so callers never wait for the audio callback.
    package func bargeInStop() {
        guard !pending.isEmpty || isSpeaking else { return }
        pending.removeAll()
        synthesizer?.stopSpeaking(at: .immediate)
        setSpeaking(false)
    }

    private func makeSynthesizer() -> AVSpeechSynthesizer {
        let created = AVSpeechSynthesizer()
        created.delegate = self
        synthesizer = created
        voice = Self.preferredVoice()
        return created
    }

    private func setSpeaking(_ speaking: Bool) {
        guard speaking != isSpeaking else { return }
        isSpeaking = speaking
        onSpeakingChanged?(speaking)
    }

    private func finished(_ id: ObjectIdentifier) {
        guard pending.remove(id) != nil else { return }
        if pending.isEmpty { setSpeaking(false) }
    }

    // MARK: - Voice selection

    /// Highest-quality local English voice: premium, then enhanced, then
    /// default; US English first. Novelty and personal voices are skipped.
    static func preferredVoice() -> AVSpeechSynthesisVoice? {
        let candidates = AVSpeechSynthesisVoice.speechVoices().filter { voice in
            guard voice.language.hasPrefix("en") else { return false }
            if voice.voiceTraits.contains(.isNoveltyVoice) || voice.voiceTraits.contains(.isPersonalVoice) {
                return false
            }
            return true
        }
        func rank(_ voice: AVSpeechSynthesisVoice) -> Int {
            let quality: Int
            switch voice.quality {
            case .premium: quality = 3
            case .enhanced: quality = 2
            default: quality = 1
            }
            return quality * 10 + (voice.language == "en-US" ? 2 : (voice.language == "en-GB" ? 1 : 0))
        }
        if let best = candidates.max(by: { rank($0) < rank($1) }) { return best }
        return AVSpeechSynthesisVoice(language: "en-US")
    }

    // MARK: - Delegate

    nonisolated package func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                               didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in self?.finished(id) }
    }

    nonisolated package func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                               didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in self?.finished(id) }
    }

    // MARK: - Sanitizing

    /// Turn a chat-style reply into something pleasant to hear: no markdown
    /// markers, code blocks, raw URLs or long paths, and at most
    /// `maxSpokenCharacters` characters ending on a sentence where possible.
    nonisolated package static func sanitizeForSpeech(_ raw: String) -> String {
        func replace(_ text: String, _ pattern: String, _ template: String) -> String {
            text.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n")
        // Code is for the screen, not the ear.
        text = replace(text, "```[\\s\\S]*?(```|$)", "\n")
        text = replace(text, "<[^>\\n]{1,80}>", " ")
        // Images and links keep their visible text.
        text = replace(text, "!\\[([^\\]]*)\\]\\([^)]*\\)", "$1")
        text = replace(text, "\\[([^\\]]+)\\]\\([^)]*\\)", "$1")
        text = text.replacingOccurrences(of: "`", with: "")
        // URLs collapse to their site name; paths to their last component.
        text = replace(text, "(?i)\\b(?:https?|ftp)://(?:www\\.)?([a-z0-9.-]+)[^\\s)\\]>,;]*?(?=[.!?]?(?:\\s|$|[)\\]>,;]))",
                       "$1")
        text = replace(text, "(?i)\\bwww\\.([a-z0-9-]+(?:\\.[a-z0-9-]+)+)[^\\s)\\]>,;]*?(?=[.!?]?(?:\\s|$|[)\\]>,;]))",
                       "$1")
        text = replace(text, "(?<![\\w.])(?:~|\\.{1,2})?(?:/[\\w@+.-]+)*/([\\w@+-][\\w@+.-]*?)(?=[\\s,;:)!?]|\\.(?:\\s|$)|$)",
                       "$1")

        // Block structure: headings, bullets and quotes become sentences.
        var sentences: [String] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            line = replace(line, "^#{1,6}\\s*", "")
            line = replace(line, "^>+\\s*", "")
            line = replace(line, "^(?:[-*+•]|\\d{1,3}[.)])\\s+", "")
            line = replace(line, "^[-=*_|:\\s]{3,}$", "")
            line = line.trimmingCharacters(in: .whitespaces)
            guard line.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            if let last = line.last, !".!?:;,".contains(last) { line += "." }
            sentences.append(line)
        }
        text = sentences.joined(separator: " ")

        // Inline noise.
        text = text.replacingOccurrences(of: "**", with: "")
        text = text.replacingOccurrences(of: "~~", with: "")
        text = replace(text, "(?<!\\w)_+|_+(?!\\w)", "")
        text = text.replacingOccurrences(of: "_", with: " ")
        text = text.replacingOccurrences(of: "*", with: "")
        text = text.replacingOccurrences(of: "#", with: "")
        text = replace(text, "\\s*(?:->|=>|→|⇒)\\s*", " to ")
        text = replace(text, "\\s+&\\s+", " and ")
        text = replace(text, "[\\[\\]{}()<>|\\\\]", " ")
        text = replace(text, "\\s+", " ")
        text = replace(text, "\\s+([,.!?;:])", "$1")
        text = replace(text, "[,;:]+\\s*([.!?])", "$1")
        text = replace(text, "([.!?])(?:\\s*[.,;:])+", "$1")
        text = replace(text, "\\.{2,}", ".")
        text = text.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",;:")))
        return capped(text, limit: maxSpokenCharacters)
    }

    /// Cut at the last full sentence that keeps a meaningful share of the
    /// budget; otherwise at a word boundary with a trailing ellipsis.
    nonisolated static func capped(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let window = String(text.prefix(limit))
        if let end = window.lastIndex(where: { ".!?".contains($0) }),
           window.distance(from: window.startIndex, to: end) >= limit / 3 {
            return String(window[...end])
        }
        var cut = String(window.prefix(limit - 1))
        if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) >= limit / 2 {
            cut = String(cut[..<space])
        }
        cut = cut.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",;:-")))
        return cut + "…"
    }
}
