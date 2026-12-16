import AppKit
import Foundation

/// Headless checks for the live checklist card and the memory settings model.
/// No clicks, preferences or network requests are involved.
package enum LivingUICheck {
    @MainActor
    package static func run() throws {
        try checkTelemetry()
        try checkViewModel()
        try checkAnchoring()
        print("Living UI: telemetry transitions, settings callbacks and checklist anchoring passed.")
    }

    @MainActor
    private static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw AgentError("Living UI: \(message)") }
    }

    @MainActor
    private static func checkTelemetry() throws {
        var live = HUDLiveTelemetry(items: [
            HUDChecklistItem(id: "a", title: "Open Safari"),
            HUDChecklistItem(id: "b", title: "Search flights"),
            HUDChecklistItem(id: "c", title: "Copy price")
        ], activeSkillName: "  Safari & Chrome ", recoveryTierLabel: "Tier 2 · Menu", stepProgress: "Step 1/3")
        try expect(!live.isEmpty && live.headerDetail == "Step 1/3 · Tier 2 · Menu", "header detail")
        try expect(HUDLiveTelemetry().isEmpty && HUDLiveTelemetry(stepProgress: "  ").isEmpty, "empty telemetry")

        try expect(live.transition("a", to: .active) && live.activeItem?.id == "a", "activate first step")
        try expect(live.transition("b", to: .active) && live.activeItem?.id == "b"
                   && live.items[0].state == .pending, "single active step")
        try expect(live.transition("b", to: .done) && live.transition("b", to: .active) == false, "done is terminal")
        try expect(live.transition("c", to: .failed) && !live.transition("c", to: .done), "failed must retry first")
        try expect(live.transition("c", to: .active) && live.transition("c", to: .done), "retry then finish")
        try expect(!live.transition("missing", to: .done), "unknown step")
        let finished = live.transitioning("a", to: .done)
        try expect(finished.isFinished && finished.completedCount == 3 && !live.isFinished, "value semantics")

        let many = (0..<8).map { HUDChecklistItem(id: "\($0)", title: "Step \($0)", state: $0 < 4 ? .done : $0 == 4 ? .active : .pending) }
        let window = LivingChecklistLayout.visibleItems(many)
        try expect(window.count == 5 && window.first?.id == "3" && window.contains { $0.state == .active }, "row window")
        let tail = LivingChecklistLayout.visibleItems(many.map { HUDChecklistItem(id: $0.id, title: $0.title, state: .done) })
        try expect(tail.first?.id == "3" && tail.last?.id == "7", "finished window shows the tail")
        let size = LivingChecklistLayout.cardSize(for: HUDLiveTelemetry(items: many, activeSkillName: "Finder"))
        try expect(size.width == LivingChecklistLayout.width && size.height > 100 && size.height < 160, "card size")
    }

    @MainActor
    private static func checkViewModel() throws {
        final class Log { var events: [String] = [] }
        let log = Log()
        let model = MemorySkillsViewModel(
            learnedSkills: [SettingsSkillItem(id: "s1", name: "Export PDF", successCount: 3, failureCount: 1)],
            callbacks: MemorySkillsSettingsCallbacks(
                onAddInstruction: { log.events.append("add:\($0.scope.rawValue):\($0.key)") },
                onDeleteInstruction: { log.events.append("delete:\($0)") },
                onDeleteSkill: { log.events.append("skill:\($0)") },
                onResetAll: { log.events.append("reset") },
                onToggleChanged: { log.events.append("toggle:\($0.rawValue)=\($1)") }))
        try expect(model.builtInSkillCount == 20, "built-in count")

        model.draftScope = .preference
        model.draftKey = "  Units "
        model.draftValue = ""
        try expect(!model.canAddDraft && model.addDraft() == nil && log.events.isEmpty, "rejects empty draft")
        model.draftValue = "Metric"
        guard let added = model.addDraft() else { throw AgentError("Living UI: add draft") }
        try expect(added.key == "Units" && model.draftKey.isEmpty && model.instructions == [added]
                   && log.events == ["add:preference:Units"], "add callback")
        let replacement = model.addInstruction(scope: .preference, key: "units", value: "Imperial")
        try expect(model.instructions.count == 1 && model.instructions.first == replacement
                   && log.events.suffix(2) == ["delete:\(added.id)", "add:preference:units"], "replace same key")

        log.events.removeAll()
        model.deleteInstruction(id: replacement?.id ?? "")
        model.deleteInstruction(id: "missing")
        model.deleteSkill(id: "s1")
        try expect(model.instructions.isEmpty && model.learnedSkills.isEmpty
                   && log.events == ["delete:\(replacement?.id ?? "")", "skill:s1"], "delete callbacks")

        log.events.removeAll()
        model.setToggle(.ambientTimeline, true)
        model.setToggle(.ambientTimeline, true)
        model.binding(.readOnlyNativeTools).wrappedValue = false
        model.replaceContents(toggles: [.autoSkillDistillation: false])
        try expect(model.ambientTimelineEnabled && !model.readOnlyNativeToolsEnabled && !model.autoSkillDistillationEnabled
                   && log.events == ["toggle:ambientTimeline=true", "toggle:readOnlyNativeTools=false"], "toggle callbacks")

        log.events.removeAll()
        model.replaceContents(instructions: [SettingsMemoryItem(scope: .rule, key: "Confirm", value: "Ask before sending")],
                              learnedSkills: [SettingsSkillItem(id: "s2", name: "Rename files")])
        model.resetAll()
        try expect(model.instructions.isEmpty && model.learnedSkills.isEmpty && log.events == ["reset"], "reset callback")
        _ = MemorySkillsSettingsView.makeHostingController(viewModel: model)
    }

    @MainActor
    private static func checkAnchoring() throws {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 944)
        let card = CGSize(width: LivingChecklistLayout.width, height: 140)

        let low = CGRect(x: 600, y: 200, width: 276, height: 48)
        let above = LivingChecklistLayout.anchoredFrame(cardSize: card, capsuleFrame: low, visibleFrame: screen)
        try expect(!above.placedBelow && above.frame.minY == low.maxY + 10 && above.frame.midX == low.midX, "anchor above")

        let top = CGRect(x: 600, y: 944 - 9 - 48, width: 276, height: 48)
        let below = LivingChecklistLayout.anchoredFrame(cardSize: card, capsuleFrame: top, visibleFrame: screen)
        try expect(below.placedBelow && below.frame.maxY == top.minY - 10, "flip below near top edge")

        let corner = CGRect(x: 1490, y: 900, width: 40, height: 30)
        let clamped = LivingChecklistLayout.anchoredFrame(cardSize: card, capsuleFrame: corner, visibleFrame: screen)
        try expect(clamped.placedBelow && clamped.frame.maxX <= screen.maxX - 8 && screen.contains(clamped.frame),
                   "clamp at right edge")
        let left = LivingChecklistLayout.anchoredFrame(cardSize: card, capsuleFrame: CGRect(x: -30, y: 100, width: 40, height: 30),
                                                       visibleFrame: screen)
        try expect(left.frame.minX == 8, "clamp at left edge")

        let popover = LivingChecklistPopover()
        defer { popover.close() }
        try expect(popover.isPassive && !popover.isVisible, "passive panel")
        guard let display = NSScreen.main?.visibleFrame else { return }
        let capsule = CGRect(x: display.midX - 138, y: display.maxY - 9 - 48, width: 276, height: 48)
        let telemetry = HUDLiveTelemetry(items: [HUDChecklistItem(id: "a", title: "Open Mail", state: .active)],
                                         activeSkillName: "Mail")
        popover.update(telemetry, anchoredTo: capsule)
        try expect(popover.isVisible && popover.placedBelow && popover.windowNumber > 0
                   && popover.frame.maxY <= capsule.minY - 10 + 0.5, "live panel flips below capsule")
        popover.hide(animated: false)
        try expect(!popover.isVisible, "hide")
        popover.update(HUDLiveTelemetry(), anchoredTo: capsule)
        try expect(!popover.isVisible, "empty telemetry stays hidden")
    }
}
