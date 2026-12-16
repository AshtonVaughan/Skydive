import CoreGraphics
import Foundation
import MachCore

/// Deterministic checks for the persistence state machines. Pure data in,
/// pure data out: nothing here observes, moves, or types into a real app.
package enum PersistencePolicyCheck {
    package static func run() throws {
        try checkBudget()
        try checkLadder()
        try checkTakeover()
        try checkModalFluency()
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
    }

    private static func expect(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        if !condition { throw Failure(errorDescription: "PersistencePolicy: " + message()) }
    }

    // MARK: Budget

    private static func checkBudget() throws {
        var budget = AdaptiveStepBudget()
        try expect(budget.currentLimit == 40 && budget.status == .continue, "budget must start at 40")

        var limits: [Int] = []
        for _ in 0..<4 {
            try expect(budget.recordStep(madeProgress: true, milestoneCompleted: true) == .continue,
                       "milestone step must continue")
            limits.append(budget.currentLimit)
        }
        try expect(limits == [55, 70, 80, 80], "milestone limits were \(limits), expected [55, 70, 80, 80]")
        try expect(budget.verifiedMilestones == 4 && budget.currentLimit <= budget.hardCap, "cap exceeded")

        for step in 1...4 {
            try expect(budget.recordStep(madeProgress: false, milestoneCompleted: false) == .continue,
                       "dead step \(step) halted early")
        }
        _ = budget.recordStep(madeProgress: true, milestoneCompleted: false)
        try expect(budget.consecutiveDeadSteps == 0 && budget.totalRecoveries == 1, "progress must reset dead streak")

        var statuses: [AdaptiveStepBudget.BudgetStatus] = []
        for _ in 0..<5 { statuses.append(budget.recordStep(madeProgress: false, milestoneCompleted: false)) }
        try expect(statuses.prefix(4).allSatisfy { $0 == .continue } && statuses.last == .exhaustedNoProgress,
                   "five dead steps must halt, got \(statuses)")
        let frozen = budget.currentStep
        try expect(budget.recordStep(madeProgress: true, milestoneCompleted: true) == .exhaustedNoProgress
                   && budget.currentStep == frozen, "an exhausted budget must stay exhausted")

        var long = AdaptiveStepBudget()
        var last = AdaptiveStepBudget.BudgetStatus.continue
        while last == .continue {
            last = long.recordStep(madeProgress: true, milestoneCompleted: long.currentStep % 3 == 0)
            try expect(long.currentLimit <= 80 && long.currentStep <= 80, "budget grew beyond the hard cap")
        }
        try expect(last == .exhaustedSteps && long.currentStep == 80, "productive run must end exactly at 80")

        let plain = AdaptiveStepBudget()
        let decoded = try JSONDecoder().decode(AdaptiveStepBudget.self, from: JSONEncoder().encode(budget))
        try expect(decoded == budget && plain.remainingSteps == 40, "budget must round-trip through Codable")
    }

    // MARK: Ladder

    private static func checkLadder() throws {
        try expect(ActionModality.allCases.map(\.tier) == [1, 2, 3, 4, 5], "tiers must be ordered 1...5")
        let classified: [(DesktopAction, ActionModality?)] = [
            (.element(3), .axShortcut), (.shortcut("cmd+s"), .axShortcut),
            (.shortcut("Cmd + Shift + P"), .menuOrPalette), (.shortcut("f3"), .menuOrPalette),
            (.shortcut("cmd+/"), .menuOrPalette), (.click(10, 20), .zoomAndHolo), (.drag(1, 2, 3, 4), .zoomAndHolo),
            (.open("https://example.com"), .hybridNativeTool), (.tile("Safari", "left"), .hybridNativeTool),
            (.ask(1, "Which account?"), .askUser), (.note("k", "v"), nil), (.done, nil)
        ]
        for (action, modality) in classified {
            try expect(ActionModality.classify(action) == modality, "\(action) classified wrongly")
        }
        for (verb, modality) in [("MENU", ActionModality.menuOrPalette), ("ZOOM", .zoomAndHolo),
                                 ("OPEN_URL", .hybridNativeTool), ("LIST_TABS", .hybridNativeTool),
                                 ("FOCUS_WINDOW", .hybridNativeTool), ("SET_CLIPBOARD", .hybridNativeTool),
                                 ("READ_TOOL", .hybridNativeTool), ("ASK", .askUser), ("E", .axShortcut)] {
            try expect(ActionModality.classify(verb: verb) == modality, "verb \(verb) classified wrongly")
        }

        var ladder = EscalationLadder()
        let pid: pid_t = 501, window: CGWindowID = 77
        try expect(ladder.currentTier == .axShortcut && !ladder.forceThinking, "ladder must start at tier 1")

        let target = "el:AXButton:export"
        let first = ladder.recordFailure(action: .element(3), targetSignature: target, pid: pid, windowID: window,
                                         diagnosis: "the button stayed disabled")
        try expect(first.failed == .axShortcut && first.next == .menuOrPalette && first.forceThinking
                   && ladder.forceThinking && !first.exhausted, "first failure must escalate to tier 2")
        try expect(first.prompt.contains("the button stayed disabled") && first.prompt.contains("tier 2"),
                   "directive must say why and what next: \(first.prompt)")
        try expect(ladder.isDeadRepeat(action: .element(3), targetSignature: target, pid: pid, windowID: window),
                   "same modality on same target must be a dead repeat")
        try expect(ladder.isDeadRepeat(action: .shortcut("cmd+e"), targetSignature: target, pid: pid, windowID: window),
                   "another tier-1 action on the same target is still a dead repeat")
        try expect(!ladder.isDeadRepeat(action: .shortcut("f3"), targetSignature: target, pid: pid, windowID: window),
                   "a different modality must be allowed")
        try expect(!ladder.isDeadRepeat(action: .element(3), targetSignature: target, pid: pid, windowID: window + 1),
                   "a different window must be allowed")
        try expect(!ladder.isDeadRepeat(action: .element(3), targetSignature: "el:AXButton:save", pid: pid,
                                        windowID: window), "a different target must be allowed")
        try expect(!ladder.isDeadRepeat(action: .note("a", "b"), targetSignature: target, pid: pid, windowID: window),
                   "tierless actions are never dead repeats")

        let sequence: [(DesktopAction, ActionModality)] = [
            (.shortcut("cmd+shift+p"), .zoomAndHolo), (.click(400, 300), .hybridNativeTool),
            (.open("https://example.com/export"), .askUser)
        ]
        for (action, expected) in sequence {
            let directive = ladder.recordFailure(action: action, targetSignature: target, pid: pid, windowID: window,
                                                 diagnosis: "no verified change")
            try expect(directive.next == expected && ladder.currentTier == expected && directive.forceThinking,
                       "\(action) failure escalated to \(directive.next), expected \(expected)")
        }
        let spent = ladder.recordFailure(action: .ask(1, "Where is Export?"), targetSignature: target, pid: pid,
                                         windowID: window, diagnosis: "user did not answer")
        try expect(spent.exhausted && spent.next == .askUser && ladder.tried.count == 5,
                   "all five tiers must be spent before exhaustion")

        ladder.recordProgress()
        try expect(ladder.currentTier == .axShortcut && !ladder.forceThinking && ladder.failures.isEmpty
                   && !ladder.isDeadRepeat(action: .element(3), targetSignature: target, pid: pid, windowID: window),
                   "progress must reset the ladder")

        // Skipping ahead: a tier-3 failure from a fresh ladder goes to tier 4, then back-fills tier 1.
        var skip = EscalationLadder()
        try expect(skip.recordFailure(action: .click(1, 1), targetSignature: "pt", pid: pid, windowID: window,
                                      diagnosis: "").next == .hybridNativeTool, "escalation must move upward")
        let round = try JSONDecoder().decode(EscalationLadder.self, from: JSONEncoder().encode(skip))
        try expect(round == skip, "ladder must round-trip through Codable")
        try expect(EscalationLadder.targetSignature(for: .click(101, 102)) == EscalationLadder.targetSignature(for: .click(110, 120)),
                   "nearby clicks must share a target signature")
        skip.recordProgress()
    }

    // MARK: Takeover

    private static func element(id: Int, label: String, role: String, value: String? = nil,
                                focused: Bool = false) throws -> UniversalAppObserver.Element {
        var json: [String: Any] = [
            "id": id, "label": label, "role": role, "focused": focused,
            "frame": [[0, 0], [100, 20]], "center": [500, 500], "screenCenter": [500, 500]
        ]
        if let value { json["value"] = value }
        return try JSONDecoder().decode(UniversalAppObserver.Element.self,
                                        from: JSONSerialization.data(withJSONObject: json))
    }

    private static func snapshot(app: String, bundle: String, pid: pid_t, window: CGWindowID, title: String,
                                 elements: [UniversalAppObserver.Element] = [], focused: UniversalAppObserver.Element? = nil,
                                 secure: Bool = false, modal: Bool = false) -> UniversalAppObserver.Snapshot {
        UniversalAppObserver.Snapshot(appName: app, bundleID: bundle, pid: pid, windowID: window, windowTitle: title,
                                      windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600), runningApps: [app],
                                      menuBar: [], openMenuItems: [], elements: elements, ocr: [], focused: focused,
                                      secureFocus: secure, modal: modal, fingerprint: "\(pid)-\(window)")
    }

    private static func checkTakeover() throws {
        let policy = CollaborativeTakeoverPolicy()
        let notes = snapshot(app: "Notes", bundle: "com.apple.Notes", pid: 10, window: 1, title: "Todo")
        let search = try element(id: 4, label: "Search", role: "AXTextField", focused: true)
        let safari = snapshot(app: "Safari", bundle: "com.apple.Safari", pid: 20, window: 2, title: "Pricing",
                              elements: [search], focused: search)

        let switched = policy.evaluate(before: notes, after: safari, dispatchedMidFlight: false)
        try expect(switched.shouldAutoResume && switched.userChangedApp && !switched.userChangedWindow
                   && switched.userChangedFocus && !switched.userChangedValue, "app switch diff is wrong")
        let expected = "User intervened: switched to Safari 'Pricing' and focused Search field — "
            + "continue from this new state without undoing user edits"
        try expect(switched.noteForPlanner == expected, "note was: \(switched.noteForPlanner)")

        let midFlight = policy.evaluate(before: notes, after: safari, dispatchedMidFlight: true)
        try expect(midFlight.shouldAutoResume && midFlight.noteForPlanner.contains("in flight"),
                   "mid-flight takeover must ask for verification")

        let otherTab = snapshot(app: "Safari", bundle: "com.apple.Safari", pid: 20, window: 3, title: "Docs",
                                elements: [search], focused: search)
        let windowMove = policy.evaluate(before: safari, after: otherTab, dispatchedMidFlight: false)
        try expect(windowMove.shouldAutoResume && windowMove.userChangedWindow && !windowMove.userChangedApp
                   && !windowMove.userChangedFocus && windowMove.noteForPlanner.contains("'Docs'"),
                   "window switch diff is wrong: \(windowMove.noteForPlanner)")

        let typed = try element(id: 4, label: "Search", role: "AXTextField", value: "pro plan", focused: true)
        let edited = snapshot(app: "Safari", bundle: "com.apple.Safari", pid: 20, window: 2, title: "Pricing",
                              elements: [typed], focused: typed)
        let edit = policy.evaluate(before: safari, after: edited, dispatchedMidFlight: false)
        try expect(edit.shouldAutoResume && edit.userChangedValue && !edit.userChangedFocus
                   && edit.noteForPlanner.contains("edited Search field"), "value edit diff is wrong: \(edit.noteForPlanner)")

        let button = try element(id: 9, label: "Buy", role: "AXButton", focused: true)
        let refocus = snapshot(app: "Safari", bundle: "com.apple.Safari", pid: 20, window: 2, title: "Pricing",
                               elements: [search, button], focused: button)
        let focus = policy.evaluate(before: safari, after: refocus, dispatchedMidFlight: false)
        try expect(focus.userChangedFocus && !focus.userChangedApp && focus.noteForPlanner.contains("focused 'Buy' button"),
                   "focus diff is wrong: \(focus.noteForPlanner)")

        let idle = policy.evaluate(before: safari, after: safari, dispatchedMidFlight: false)
        try expect(idle.shouldAutoResume && !idle.changedAnything, "an idle takeover must resume unchanged")

        let password = try element(id: 5, label: "Password", role: "AXTextField", focused: true)
        let login = snapshot(app: "Safari", bundle: "com.apple.Safari", pid: 20, window: 2, title: "Sign In",
                             elements: [password], focused: password, secure: true)
        let paused = policy.evaluate(before: safari, after: login, dispatchedMidFlight: true)
        try expect(!paused.shouldAutoResume && paused.noteForPlanner.contains("paused"),
                   "secure focus must pause the agent")
    }

    // MARK: Modal fluency

    private static func checkModalFluency() throws {
        let owners: [pid_t: ModalFluencyPolicy.Owner] = [
            300: .init(name: "Open and Save Panel Service", bundleID: "com.apple.appkit.xpc.openAndSavePanelService"),
            301: .init(name: "QuickLookUIService", bundleID: "com.apple.quicklook.QuickLookUIService"),
            400: .init(name: "SecurityAgent", bundleID: "com.apple.SecurityAgent"),
            401: .init(name: "CoreServicesUIAgent", bundleID: "com.apple.coreservices.uiagent"),
            402: .init(name: "Keychain Access", bundleID: "com.apple.keychainaccess"),
            500: .init(name: "Messages", bundleID: "com.apple.MobileSMS")
        ]
        let policy = ModalFluencyPolicy { owners[$0] }
        func isContinue(_ d: ModalFluencyPolicy.Disposition) -> Bool {
            if case .continueInSubcontext = d { return true } else { return false }
        }
        func isBlock(_ d: ModalFluencyPolicy.Disposition) -> Bool {
            if case .blockForSecurity = d { return true } else { return false }
        }
        func isReobserve(_ d: ModalFluencyPolicy.Disposition) -> Bool {
            if case .reobserve = d { return true } else { return false }
        }

        let frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        let editor = DesktopContext(appPID: 42, windowID: 7, frame: frame, title: "Report", appName: "TextEdit",
                                    appBundleId: "com.apple.TextEdit")
        let plain = snapshot(app: "TextEdit", bundle: "com.apple.TextEdit", pid: 42, window: 7, title: "Report")
        let sheet = snapshot(app: "TextEdit", bundle: "com.apple.TextEdit", pid: 42, window: 7, title: "Report",
                             modal: true)

        try expect(isContinue(policy.classify(previous: editor, current: editor, snapshot: plain, occludingPID: 300)),
                   "open/save panel service must continue")
        try expect(isContinue(policy.classify(previous: editor, current: editor, snapshot: plain, occludingPID: 301)),
                   "Quick Look must continue")
        let panel = DesktopContext(appPID: 300, windowID: 90, frame: frame, title: "Save",
                                   appName: "Open and Save Panel Service",
                                   appBundleId: "com.apple.appkit.xpc.openAndSavePanelService")
        let panelSnapshot = snapshot(app: "Open and Save Panel Service",
                                     bundle: "com.apple.appkit.xpc.openAndSavePanelService", pid: 300, window: 90,
                                     title: "Save")
        try expect(isContinue(policy.classify(previous: editor, current: panel, snapshot: panelSnapshot,
                                              occludingPID: nil)), "frontmost panel service must continue")
        try expect(isContinue(policy.classify(previous: editor, current: editor, snapshot: sheet, occludingPID: 42)),
                   "same-PID sheet must continue")
        try expect(isContinue(policy.classify(previous: editor, current: editor, snapshot: sheet, occludingPID: nil)),
                   "in-window sheet must continue")
        let second = DesktopContext(appPID: 42, windowID: 8, frame: frame, title: "Untitled", appName: "TextEdit",
                                    appBundleId: "com.apple.TextEdit")
        try expect(isContinue(policy.classify(previous: editor, current: second, snapshot: plain, occludingPID: nil)),
                   "a new window of the same app must continue")

        for pid in [400, 401, 402] as [pid_t] {
            try expect(isBlock(policy.classify(previous: editor, current: editor, snapshot: plain, occludingPID: pid)),
                       "\(owners[pid]!.name) must block")
        }
        let agent = DesktopContext(appPID: 400, windowID: 1, frame: frame, appName: "SecurityAgent",
                                   appBundleId: "com.apple.SecurityAgent")
        try expect(isBlock(policy.classify(previous: editor, current: agent, snapshot: plain, occludingPID: nil)),
                   "frontmost SecurityAgent must block")
        let secure = snapshot(app: "TextEdit", bundle: "com.apple.TextEdit", pid: 42, window: 7, title: "Report",
                              secure: true)
        try expect(isBlock(policy.classify(previous: editor, current: editor, snapshot: secure, occludingPID: 42)),
                   "secure focus must block even inside a same-PID sheet")
        let secureRole = try element(id: 2, label: "Password", role: "AXSecureTextField", focused: true)
        let roleOnly = snapshot(app: "TextEdit", bundle: "com.apple.TextEdit", pid: 42, window: 7, title: "Report",
                                elements: [secureRole], focused: secureRole)
        try expect(isBlock(policy.classify(previous: editor, current: editor, snapshot: roleOnly, occludingPID: nil)),
                   "AXSecureTextField focus must block")

        try expect(isReobserve(policy.classify(previous: editor, current: editor, snapshot: plain, occludingPID: 500)),
                   "an unrelated occluding app must trigger a fresh observation")
        try expect(isReobserve(policy.classify(previous: editor, current: editor, snapshot: plain, occludingPID: 999)),
                   "an unknown occluder must trigger a fresh observation")
    }
}
