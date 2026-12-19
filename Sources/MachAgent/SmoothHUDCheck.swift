import AppKit
import Foundation

/// Headless checks for the capsule's interaction models: prompt recall, the
/// microphone level smoother, phase styling and the live telemetry chip.
/// Any panels created here are closed before returning.
@MainActor
package enum SmoothHUDCheck {
    package static func run() throws {
        try checkHistory()
        try checkSmoother()
        try checkPhases()
        try checkBadge()
        try checkMotion()
        try checkPopover()
        print("Smooth HUD: prompt recall, level smoothing, phase palettes, live badge and motion passed.")
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw AgentError("Smooth HUD: \(message)") }
    }

    private static func checkHistory() throws {
        var history = PromptHistory()
        try expect(history.capacity == 30 && history.previous(current: "draft") == nil && !history.isBrowsing,
                   "empty history has nothing to recall")
        try expect(history.next() == nil, "next without browsing")

        history.record("open Safari")
        history.record("  open Safari \n")
        history.record("   ")
        history.record("search flights")
        history.record("open Safari")
        try expect(history.entries == ["open Safari", "search flights", "open Safari"],
                   "trims, skips blanks and only collapses consecutive repeats")

        try expect(history.previous(current: "half typed") == "open Safari" && history.isBrowsing, "newest first")
        try expect(history.previous(current: "ignored") == "search flights", "second step")
        try expect(history.previous(current: "ignored") == "open Safari", "oldest")
        try expect(history.previous(current: "ignored") == nil && history.isBrowsing, "stops at the oldest")
        try expect(history.next() == "search flights" && history.next() == "open Safari", "steps forward")
        try expect(history.next() == "half typed" && !history.isBrowsing, "draft restored past the newest")
        try expect(history.next() == nil, "next after restoring the draft")

        _ = history.previous(current: "")
        history.record("new prompt")
        try expect(!history.isBrowsing && history.entries.last == "new prompt", "recording ends browsing")
        try expect(history.previous(current: "x") == "new prompt", "fresh browse starts at newest")
        history.endBrowsing()
        try expect(history.next() == nil, "end browsing drops the cursor")

        var capped = PromptHistory()
        for i in 0..<45 { capped.record("prompt \(i)") }
        try expect(capped.entries.count == 30 && capped.entries.first == "prompt 15"
                   && capped.entries.last == "prompt 44", "caps at 30 and evicts the oldest")
        var walked = 0
        while capped.previous(current: "") != nil { walked += 1 }
        try expect(walked == 30, "every retained prompt is reachable")
        try expect(PromptHistory(capacity: 0).capacity == 1, "capacity floor")
    }

    private static func checkSmoother() throws {
        var smoother = AudioLevelSmoother()
        try expect(smoother.value == 0, "starts silent")
        var previous: Float = 0
        for _ in 0..<40 {
            let next = smoother.feed(1)
            try expect(next > previous || next == 1, "rises monotonically")
            try expect((0...1).contains(next), "rise stays in bounds")
            previous = next
        }
        try expect(previous > 0.99, "converges toward a held level")
        for _ in 0..<200 {
            let next = smoother.feed(0)
            try expect(next <= previous && (0...1).contains(next), "falls monotonically")
            previous = next
        }
        try expect(previous == 0, "settles to exact silence")

        var attackOnly = AudioLevelSmoother()
        let up = attackOnly.feed(0.8)
        var releaseOnly = AudioLevelSmoother()
        for _ in 0..<60 { releaseOnly.feed(0.8) }
        let down = 0.8 - releaseOnly.feed(0)
        try expect(up > down, "attack is faster than release")

        var hostile = AudioLevelSmoother()
        for sample in [Float.nan, .infinity, -.infinity, -3, 7, .greatestFiniteMagnitude] {
            let v = hostile.feed(sample)
            try expect(v.isFinite && (0...1).contains(v), "bounded for \(sample)")
        }
        hostile.reset()
        try expect(hostile.value == 0, "reset")
    }

    private static func checkPhases() throws {
        let phases: [HUDPhase] = [.idle, .listening, .thinking, .acting, .paused]
        let palettes = phases.map(\.palette)
        for (phase, palette) in zip(phases, palettes) {
            let parts = [palette.light.x, palette.light.y, palette.light.z,
                         palette.depth.x, palette.depth.y, palette.depth.z, palette.haloOpacity]
            try expect(parts.allSatisfy { (0...1).contains($0) }, "\(phase) palette in range")
            try expect(palette.rotationPeriod >= 0 && !phase.spokenName.isEmpty, "\(phase) metadata")
        }
        for i in palettes.indices {
            for j in palettes.indices where j > i {
                try expect(palettes[i].light != palettes[j].light, "\(phases[i]) and \(phases[j]) are distinct")
            }
        }
        let listening = HUDPhase.listening.palette.light
        let thinking = HUDPhase.thinking.palette.light
        let paused = HUDPhase.paused.palette.light
        try expect(listening.y > listening.x && listening.y > 0.8, "listening reads teal")
        try expect(thinking.z > thinking.y && thinking.x > thinking.y, "thinking reads violet")
        try expect(paused.x > paused.z, "paused reads amber")
        try expect(HUDPhase.idle.palette.rotationPeriod == 0 && HUDPhase.paused.palette.rotationPeriod == 0,
                   "idle and paused stay still")
        let moving = phases.map(\.palette.rotationPeriod).filter { $0 > 0 }
        try expect(HUDPhase.thinking.palette.rotationPeriod == moving.min(), "thinking turns fastest")
    }

    private static func checkBadge() throws {
        try expect(HUDLiveBadge.format(nil) == nil && HUDLiveBadge.format(" \n\t ") == nil, "empty badge")
        try expect(HUDLiveBadge.format("⚡ Blender") == "⚡ Blender", "plain badge")
        try expect(HUDLiveBadge.format("  142\n ms ") == "142 ms", "collapses whitespace")
        let long = HUDLiveBadge.format("⚡ Final Cut Pro rendering timeline")
        try expect(long?.count == HUDLiveBadge.maxLength && long?.hasSuffix("…") == true, "truncates with ellipsis")
        try expect(HUDLiveBadge.latency(milliseconds: 141.6) == "142 ms", "milliseconds")
        try expect(HUDLiveBadge.latency(milliseconds: 1530) == "1.5 s"
                   && HUDLiveBadge.latency(milliseconds: 12_400) == "12 s", "seconds")
        try expect(HUDLiveBadge.latency(milliseconds: -1) == nil && HUDLiveBadge.latency(milliseconds: .nan) == nil,
                   "invalid latency")

        let hud = SlipstreamHUD()
        defer { hud.close() }
        hud.setLiveBadge("  ⚡  Blender ")
        try expect(hud.liveBadge == "⚡ Blender", "HUD keeps the formatted badge")
        hud.setLiveBadge("")
        try expect(hud.liveBadge == nil, "HUD clears the badge")
        hud.setAudioLevel(.nan)
        try expect(!hud.visible, "hidden HUD ignores audio")
    }

    private static func checkMotion() throws {
        let p = HUDMotion.controlPoints
        try expect(p.0 == 0.22 && p.1 == 1.0 && p.2 == 0.36 && p.3 == 1.0, "settle curve control points")
        var c1: [Float] = [0, 0]
        var c2: [Float] = [0, 0]
        let curve = HUDMotion.settle()
        curve.getControlPoint(at: 1, values: &c1)
        curve.getControlPoint(at: 2, values: &c2)
        try expect(c1 == [0.22, 1.0] && c2 == [0.36, 1.0], "timing function matches")
        try expect(HUDMotion.fadeDuration > 0 && HUDMotion.crossfadeDuration > 0 && HUDMotion.morphDuration > 0,
                   "durations")
        try expect(LivingChecklistPopover.entranceDuration == 0.18 && LivingChecklistPopover.entranceGlide == 6,
                   "checklist entrance")
    }

    private static func checkPopover() throws {
        let popover = LivingChecklistPopover()
        defer { popover.close() }
        try expect(popover.isPassive, "checklist stays passive")
        guard let display = NSScreen.main?.visibleFrame else { return }
        let capsule = CGRect(x: display.midX - 138, y: display.minY + 120, width: 276, height: 48)
        var live = HUDLiveTelemetry(items: [HUDChecklistItem(id: "a", title: "Open Blender", state: .active),
                                            HUDChecklistItem(id: "b", title: "Add cube")])
        popover.update(live, anchoredTo: capsule)
        try expect(popover.isVisible && !popover.placedBelow
                   && abs(popover.frame.minY - (capsule.maxY + 10)) <= 0.5, "first frame lands at once")
        live.transition("a", to: .done)
        live.transition("b", to: .active)
        popover.update(live, anchoredTo: capsule)
        try expect(popover.isVisible && popover.isPassive, "completing a step keeps the card passive")
        popover.hide(animated: false)
        try expect(!popover.isVisible, "hidden")
    }
}
