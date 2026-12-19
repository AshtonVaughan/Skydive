import CoreGraphics
import Foundation
import MachCore
import MachShared

/// Offline checks for collision-free card placement and spoken talk-back.
/// Pure geometry and text only: no windows, no audio and no files.
@MainActor
package enum VoiceAndOverlayCheck {
    package static func run() throws {
        try checkPlacement()
        try checkSanitizer()
        try checkBargeIn()
        print("Voice and overlay checks passed for collision-free card placement, screen clamping, "
              + "speech sanitizing, length caps and instant barge-in.")
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        guard condition else { throw VoiceAndOverlayCheckError(message) }
    }

    // MARK: - Placement

    private static func checkPlacement() throws {
        let screen = CGRect(x: 16, y: 16, width: 1408, height: 868)
        let gap = SlipstreamOverlayEngine.cardSpacing
        let size = CGSize(width: 395, height: 120)
        func separated(_ a: CGRect, _ b: CGRect) -> Bool {
            !a.insetBy(dx: -(gap - 1), dy: -(gap - 1)).intersects(b)
        }

        // Nothing in the way: the request is kept exactly.
        let free = SlipstreamOverlayEngine.resolvedCardOrigin(
            requested: CGPoint(x: 200, y: 400), size: size, existingFrames: [], screenBounds: screen)
        try expect(free == CGPoint(x: 200, y: 400), "An unobstructed card must stay where it was requested.")

        // Four cards requested at the same spot fan out without overlap.
        var placed: [CGRect] = []
        for _ in 0..<4 {
            let origin = SlipstreamOverlayEngine.resolvedCardOrigin(
                requested: CGPoint(x: 500, y: 500), size: size, existingFrames: placed, screenBounds: screen)
            let frame = CGRect(origin: origin, size: size)
            try expect(screen.contains(frame), "A nudged card left the visible frame: \(frame).")
            for other in placed {
                try expect(separated(frame, other), "Cards \(frame) and \(other) overlap or touch.")
            }
            placed.append(frame)
        }
        try expect(placed[1].maxY + gap <= placed[0].minY + 0.5,
                   "The second card should settle below the first with breathing room.")

        // A request off the bottom-right corner next to an edge card is
        // clamped inside and still avoids it.
        let corner = CGRect(x: screen.maxX - size.width, y: screen.minY, width: size.width, height: size.height)
        let edge = SlipstreamOverlayEngine.resolvedCardOrigin(
            requested: CGPoint(x: 5000, y: -400), size: size, existingFrames: [corner], screenBounds: screen)
        let edgeFrame = CGRect(origin: edge, size: size)
        try expect(screen.contains(edgeFrame) && separated(edgeFrame, corner),
                   "An edge card must clamp on screen and clear its neighbour: \(edgeFrame).")

        // Degenerate frames are ignored rather than blocking placement.
        let ignored = SlipstreamOverlayEngine.resolvedCardOrigin(
            requested: CGPoint(x: 100, y: 100), size: size, existingFrames: [.null, .zero, .infinite],
            screenBounds: screen)
        try expect(ignored == CGPoint(x: 100, y: 100), "Null, empty or infinite frames must not block a card.")
    }

    // MARK: - Speech text

    private static func checkSanitizer() throws {
        let noisy = """
        ## Result
        **Done!** I saved `report.pdf` to `/Users/someone/Desktop/Reports/Q3/report-final.pdf`. \
        See [the guide](https://developer.apple.com/documentation/avfoundation) or https://www.example.com/a/b?c=1 for more.
        ```swift
        let secret = compute(42)
        ```
        - Total: 42 items
        - Size → 3.5 MB & growing
        """
        let spoken = VoiceReplyEngine.sanitizeForSpeech(noisy)
        let banned = ["*", "`", "#", "http", "www.", "/Users", "[", "]", "(", ")", "let secret", "→"]
        for token in banned {
            try expect(!spoken.contains(token), "Spoken text still contains \"\(token)\": \(spoken)")
        }
        for token in ["Result.", "Done!", "report-final.pdf", "the guide", "example.com", "42 items",
                      "3.5 MB and growing"] {
            try expect(spoken.contains(token), "Spoken text lost \"\(token)\": \(spoken)")
        }
        try expect(spoken.count <= VoiceReplyEngine.maxSpokenCharacters && !spoken.contains("  "),
                   "Spoken text must be compact: \(spoken)")

        let long = (1...40).map { "Step \($0) moves the slider a little further to the right." }.joined(separator: " ")
        let capped = VoiceReplyEngine.sanitizeForSpeech(long)
        try expect(capped.count <= 260 && capped.count >= 120 && capped.hasSuffix("."),
                   "Long replies must end on a sentence within 260 characters: \(capped.count).")

        let unbroken = String(repeating: "a", count: 600)
        try expect(VoiceReplyEngine.sanitizeForSpeech(unbroken).count <= 260, "Unbroken text must be capped.")
        try expect(VoiceReplyEngine.sanitizeForSpeech("```\ncode only\n```").isEmpty,
                   "A code-only reply must produce no speech.")
        try expect(VoiceReplyEngine.sanitizeForSpeech("The answer is 1,024 and/or 24/7.") ==
                   "The answer is 1,024 and/or 24/7.", "Plain prose and numbers must pass through unchanged.")
    }

    // MARK: - Barge-in

    private static func checkBargeIn() throws {
        let voice = VoiceReplyEngine()
        var changes: [Bool] = []
        voice.onSpeakingChanged = { changes.append($0) }
        var worst = 0.0
        for _ in 0..<20 {
            let start = MachClock.nowNanos()
            voice.bargeInStop()
            worst = max(worst, MachClock.elapsedMs(since: start))
        }
        try expect(worst < 10, "Idle barge-in took \(worst) ms.")
        try expect(!voice.isSpeaking && changes.isEmpty, "An idle barge-in must not report speech changes.")
        voice.isEnabled = false
        voice.speak("This must stay silent.")
        try expect(!voice.isSpeaking && changes.isEmpty, "A disabled engine must not speak.")
    }
}

private struct VoiceAndOverlayCheckError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
