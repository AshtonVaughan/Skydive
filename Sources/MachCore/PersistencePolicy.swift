import AppKit
import CoreGraphics
import Foundation

// MARK: - Adaptive step budget

/// A step budget that grows with verified progress and halts on sustained
/// stagnation. Verified milestones buy more room (up to a hard cap); a run of
/// consecutive steps without observable progress ends the goal early.
package struct AdaptiveStepBudget: Codable, Sendable, Equatable {
    package enum BudgetStatus: String, Codable, Sendable, Equatable {
        case `continue`
        case exhaustedSteps
        case exhaustedNoProgress
    }

    package let baseLimit: Int
    package let milestoneBonus: Int
    package let hardCap: Int
    package let maxConsecutiveDeadSteps: Int

    package private(set) var currentStep = 0
    package private(set) var currentLimit: Int
    package private(set) var verifiedMilestones = 0
    package private(set) var consecutiveDeadSteps = 0
    /// Times a dead streak was broken by real progress.
    package private(set) var totalRecoveries = 0

    package init(baseLimit: Int = 40, milestoneBonus: Int = 15, hardCap: Int = 80, maxConsecutiveDeadSteps: Int = 5) {
        let cap = max(1, hardCap)
        self.baseLimit = min(max(1, baseLimit), cap)
        self.milestoneBonus = max(0, milestoneBonus)
        self.hardCap = cap
        self.maxConsecutiveDeadSteps = max(1, maxConsecutiveDeadSteps)
        currentLimit = self.baseLimit
    }

    package var remainingSteps: Int { max(0, currentLimit - currentStep) }

    package var status: BudgetStatus {
        if consecutiveDeadSteps >= maxConsecutiveDeadSteps { return .exhaustedNoProgress }
        if currentStep >= currentLimit { return .exhaustedSteps }
        return .continue
    }

    /// Records one executed step. A completed milestone always counts as progress.
    @discardableResult
    package mutating func recordStep(madeProgress: Bool, milestoneCompleted: Bool) -> BudgetStatus {
        guard status == .continue else { return status }
        currentStep += 1
        if madeProgress || milestoneCompleted {
            if consecutiveDeadSteps > 0 { totalRecoveries += 1 }
            consecutiveDeadSteps = 0
        } else {
            consecutiveDeadSteps += 1
        }
        if milestoneCompleted {
            verifiedMilestones += 1
            currentLimit = min(hardCap, currentLimit + milestoneBonus)
        }
        return status
    }
}

// MARK: - Escalation ladder

/// The five ordered strategy tiers. Lower tiers are cheaper and more precise;
/// each failure moves the planner to the next untried tier.
package enum ActionModality: String, Codable, Sendable, CaseIterable, Comparable {
    case axShortcut
    case menuOrPalette
    case zoomAndHolo
    case hybridNativeTool
    case askUser

    package var tier: Int { Self.allCases.firstIndex(of: self)! + 1 }

    package static func < (lhs: Self, rhs: Self) -> Bool { lhs.tier < rhs.tier }

    package var title: String {
        switch self {
        case .axShortcut: return "direct AX element / keyboard shortcut"
        case .menuOrPalette: return "menu bar path / command palette"
        case .zoomAndHolo: return "zoomed visual grounding"
        case .hybridNativeTool: return "native tool"
        case .askUser: return "targeted question to the user"
        }
    }

    /// Concrete guidance the planner can act on immediately.
    package var guidance: String {
        switch self {
        case .axShortcut:
            return "Use E <id> on a listed element or a K shortcut the app documents."
        case .menuOrPalette:
            return "Use a MENU bar path or open the app's command palette (K cmd+shift+p, K f3, or K cmd+/). Never open Help Search during a Save or Open sheet."
        case .zoomAndHolo:
            return "Use ZOOM on the target region for a 2x crop, then click or drag the visually grounded point."
        case .hybridNativeTool:
            return "Use a native tool instead of the UI: OPEN_URL, LIST_TABS, FOCUS_WINDOW, SET_CLIPBOARD, READ_TOOL or TILE."
        case .askUser:
            return "Use ASK with one specific question naming exactly what is blocked or missing."
        }
    }

    /// Keyboard chords that open a menu search or command palette.
    package static let paletteChords: Set<String> = ["cmd+shift+p", "f3", "cmd+/", "cmd+shift+/", "cmd+k"]

    /// Classifies an executable action. Overlay, bookkeeping and terminal
    /// actions have no strategy tier and return `nil`.
    package static func classify(_ action: DesktopAction, in snapshot: UniversalAppObserver.Snapshot? = nil) -> Self? {
        switch action {
        case let .element(id):
            return snapshot?.element(id)?.menu == true ? .menuOrPalette : .axShortcut
        case let .shortcut(chord):
            return paletteChords.contains(normalizedChord(chord)) ? .menuOrPalette : .axShortcut
        case .type, .scroll, .pasteClipboard, .undo:
            return .axShortcut
        case .click, .doubleClick, .rightClick, .drag, .scrollAt:
            return .zoomAndHolo
        case .open, .tile, .screenshot:
            return .hybridNativeTool
        case .ask:
            return .askUser
        case .hybrid(let command):
            switch command {
            case .menu: return .menuOrPalette
            case .zoom, .watchScreen: return .zoomAndHolo
            case .focusWindow, .openURL, .listTabs, .readClipboard, .setClipboard, .readTool, .runCmd,
                 .writeFile, .patchFile, .organizeFiles, .undoOrganize, .webRead, .webSearch,
                 .analyzeScreen, .mailDraft, .deckBuild, .videoOp, .blenderPy:
                return .hybridNativeTool
            case .clickLabel, .fillLabel, .selectLabel:
                return .axShortcut
            case .remember, .forget, .checklist, .waitFor: return nil
            }
        case .card, .arrow, .circle, .highlight, .recolor, .clearOverlay, .wait, .note, .plan, .completed, .done:
            return nil
        }
    }

    /// Classifies a planner command verb (the first token of a command line).
    package static func classify(verb: String) -> Self? {
        switch verb.uppercased() {
        case "E", "K", "T", "S", "PASTE", "UNDO": return .axShortcut
        case "MENU", "PALETTE": return .menuOrPalette
        case "ZOOM", "C", "DC", "RC", "DRAG", "HOLO": return .zoomAndHolo
        case "OPEN", "OPEN_URL", "LIST_TABS", "FOCUS_WINDOW", "SET_CLIPBOARD", "READ_TOOL", "TILE", "SCREENSHOT":
            return .hybridNativeTool
        case "ASK": return .askUser
        default: return nil
        }
    }

    package static func normalizedChord(_ chord: String) -> String {
        chord.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "command", with: "cmd")
            .replacingOccurrences(of: "⌘", with: "cmd+")
            .replacingOccurrences(of: "⇧", with: "shift+")
            .replacingOccurrences(of: "++", with: "+")
    }
}

package struct EscalationDirective: Codable, Sendable, Equatable {
    package let failed: ActionModality
    package let next: ActionModality
    package let forceThinking: Bool
    /// True when every tier, including asking the user, has been spent.
    package let exhausted: Bool
    package let prompt: String
}

/// Tracks failed strategies for the current subtask and forbids dead repeats:
/// the same modality on the same target in the same app window.
package struct EscalationLadder: Codable, Sendable, Equatable {
    package struct FailedAttempt: Codable, Sendable, Hashable {
        package let modality: ActionModality
        package let targetSignature: String
        package let pid: Int32
        package let windowID: UInt32
        package let diagnosis: String

        package func matches(_ modality: ActionModality, _ target: String, _ pid: pid_t, _ window: CGWindowID) -> Bool {
            self.modality == modality && targetSignature == target && self.pid == pid && windowID == window
        }
    }

    package private(set) var currentTier: ActionModality = .axShortcut
    package private(set) var failures: [FailedAttempt] = []
    package private(set) var forceThinking = false
    package private(set) var tried: Set<ActionModality> = []

    package init() {}

    package func isDeadRepeat(modality: ActionModality, targetSignature: String, pid: pid_t,
                              windowID: CGWindowID) -> Bool {
        failures.contains { $0.matches(modality, targetSignature, pid, windowID) }
    }

    package func isDeadRepeat(action: DesktopAction, targetSignature: String, pid: pid_t, windowID: CGWindowID,
                              snapshot: UniversalAppObserver.Snapshot? = nil) -> Bool {
        guard let modality = ActionModality.classify(action, in: snapshot) else { return false }
        return isDeadRepeat(modality: modality, targetSignature: targetSignature, pid: pid, windowID: windowID)
    }

    @discardableResult
    package mutating func recordFailure(action: DesktopAction, targetSignature: String, pid: pid_t,
                                        windowID: CGWindowID, diagnosis: String,
                                        snapshot: UniversalAppObserver.Snapshot? = nil) -> EscalationDirective {
        let modality = ActionModality.classify(action, in: snapshot) ?? currentTier
        let reason = diagnosis.trimmingCharacters(in: .whitespacesAndNewlines)
        let attempt = FailedAttempt(modality: modality, targetSignature: targetSignature, pid: pid,
                                    windowID: windowID, diagnosis: reason)
        if !failures.contains(attempt) { failures.append(attempt) }
        tried.insert(modality)

        let floor = max(modality, currentTier)
        let candidate = ActionModality.allCases.first { $0 > floor && !tried.contains($0) }
            ?? ActionModality.allCases.first { !tried.contains($0) }
        let exhausted = candidate == nil
        let next = candidate ?? .askUser
        currentTier = next
        forceThinking = true

        let why = reason.isEmpty ? "it produced no verified change" : reason
        var prompt = "RECOVERY: \"\(action)\" on \(targetSignature) failed via tier \(modality.tier) (\(modality.title)) "
            + "because \(why). Do NOT repeat \(modality.title) on this target."
        if exhausted {
            prompt += " Every strategy tier has been tried; ASK the user one precise question or stop with a clear explanation."
        } else {
            prompt += " Escalate to tier \(next.tier) (\(next.title)): \(next.guidance)"
        }
        return EscalationDirective(failed: modality, next: next, forceThinking: true, exhausted: exhausted,
                                   prompt: prompt)
    }

    /// Verified progress closes the subtask: the next one starts at tier 1 again.
    package mutating func recordProgress() {
        currentTier = .axShortcut
        failures.removeAll()
        tried.removeAll()
        forceThinking = false
    }

    /// A stable signature for the action's target, so repeats are detected
    /// even when the planner rephrases the same attempt.
    package static func targetSignature(for action: DesktopAction,
                                        in snapshot: UniversalAppObserver.Snapshot? = nil) -> String {
        func cell(_ x: Int, _ y: Int) -> String { "\(x / 25),\(y / 25)" }
        switch action {
        case let .element(id):
            if let element = snapshot?.element(id) { return "el:\(element.role):\(element.label.lowercased())" }
            return "el:#\(id)"
        case let .shortcut(chord): return "key:\(ActionModality.normalizedChord(chord))"
        case let .type(text): return "type:\(text.lowercased().prefix(40))"
        case let .scroll(dy): return "scroll:\(dy.signum())"
        case let .scrollAt(x, y, dy): return "scroll:\(cell(x, y)):\(dy.signum())"
        case let .click(x, y), let .doubleClick(x, y), let .rightClick(x, y): return "pt:\(cell(x, y))"
        case let .drag(x1, y1, x2, y2): return "drag:\(cell(x1, y1))>\(cell(x2, y2))"
        case let .open(name): return "open:\(name.lowercased())"
        case let .tile(app, layout): return "tile:\(app.lowercased()):\(layout.lowercased())"
        case let .ask(_, text): return "ask:\(text.lowercased().prefix(40))"
        default: return action.description.lowercased()
        }
    }
}

// MARK: - Collaborative takeover

/// Turns a user interruption into context for the planner instead of an abort.
/// The agent continues from whatever state the user left, never undoing it,
/// except when the user is entering credentials.
package struct CollaborativeTakeoverPolicy: Sendable {
    package struct InterventionSummary: Sendable, Equatable {
        package let userChangedApp: Bool
        package let userChangedWindow: Bool
        package let userChangedFocus: Bool
        package let userChangedValue: Bool
        package let noteForPlanner: String
        package let shouldAutoResume: Bool

        package var changedAnything: Bool { userChangedApp || userChangedWindow || userChangedFocus || userChangedValue }
    }

    package init() {}

    package func evaluate(before: UniversalAppObserver.Snapshot, after: UniversalAppObserver.Snapshot,
                          dispatchedMidFlight: Bool) -> InterventionSummary {
        let changedApp = before.pid != after.pid || before.bundleID != after.bundleID
        let changedWindow = !changedApp && (before.windowID != after.windowID || before.windowTitle != after.windowTitle)
        let changedFocus = !Self.sameElement(before.focused, after.focused)
        let changedValue = Self.valuesChanged(before: before, after: after, sameApp: !changedApp)

        if after.secureFocus || after.focused?.role == Self.secureRole {
            let note = "User is entering credentials in \(Self.place(after)) — paused; "
                + "do not read, type into, or act on this field until the user explicitly asks to continue"
            return InterventionSummary(userChangedApp: changedApp, userChangedWindow: changedWindow,
                                       userChangedFocus: changedFocus, userChangedValue: changedValue,
                                       noteForPlanner: note, shouldAutoResume: false)
        }

        var parts: [String] = []
        if changedApp {
            parts.append("switched to \(Self.place(after))")
        } else if changedWindow {
            parts.append("moved to window \(Self.quoted(after.windowTitle)) in \(after.appName)")
        }
        if changedFocus {
            if let focused = after.focused {
                parts.append("focused \(Self.describe(focused))")
            } else {
                parts.append("cleared keyboard focus")
            }
        }
        if changedValue {
            if let focused = after.focused, Self.sameElement(before.focused, focused) || !changedFocus {
                parts.append("edited \(Self.describe(focused))")
            } else {
                parts.append("edited content")
            }
        }
        if after.modal && !before.modal { parts.append("opened a dialog") }

        var note: String
        if parts.isEmpty {
            note = "User intervened briefly without changing app, window, focus or values — continue the current plan"
        } else {
            note = "User intervened: " + Self.join(parts) + " — continue from this new state without undoing user edits"
        }
        if dispatchedMidFlight {
            note += "; an action was in flight during the takeover, so verify its effect before repeating it"
        }
        return InterventionSummary(userChangedApp: changedApp, userChangedWindow: changedWindow,
                                   userChangedFocus: changedFocus, userChangedValue: changedValue,
                                   noteForPlanner: note, shouldAutoResume: true)
    }

    static let secureRole = "AXSecureTextField"
    private static let textRoles: Set<String> = ["AXTextField", "AXSearchField", "AXTextArea", "AXComboBox"]

    private static func sameElement(_ a: UniversalAppObserver.Element?, _ b: UniversalAppObserver.Element?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (a?, b?): return a.role == b.role && a.label == b.label && a.id == b.id
        default: return false
        }
    }

    private static func valuesChanged(before: UniversalAppObserver.Snapshot, after: UniversalAppObserver.Snapshot,
                                      sameApp: Bool) -> Bool {
        if let a = before.focused, let b = after.focused, sameElement(a, b), a.value != b.value { return true }
        guard sameApp, before.windowID == after.windowID else { return false }
        let prior = Dictionary(before.elements.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return after.elements.contains { element in
            guard let old = prior[element.id], old.role == element.role, old.label == element.label else { return false }
            return old.value != element.value
        }
    }

    private static func place(_ snapshot: UniversalAppObserver.Snapshot) -> String {
        let title = snapshot.windowTitle.trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? snapshot.appName : "\(snapshot.appName) \(quoted(title))"
    }

    private static func quoted(_ text: String) -> String { "'\(text.prefix(60))'" }

    static func describe(_ element: UniversalAppObserver.Element) -> String {
        let label = element.label.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60)
        if textRoles.contains(element.role) {
            return label.isEmpty ? "a text field" : "\(label) field"
        }
        let noun = roleNoun(element.role)
        return label.isEmpty ? "a \(noun)" : "'\(label)' \(noun)"
    }

    private static func roleNoun(_ role: String) -> String {
        let bare = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
        var words = ""
        for character in bare {
            if character.isUppercase, !words.isEmpty { words.append(" ") }
            words.append(character)
        }
        return words.isEmpty ? "control" : words.lowercased()
    }

    private static func join(_ parts: [String]) -> String {
        guard parts.count > 1 else { return parts.first ?? "" }
        return parts.dropLast().joined(separator: ", ") + " and " + parts.last!
    }
}

// MARK: - Modal fluency

/// Distinguishes legitimate sub-contexts (file panels, Quick Look, same-app
/// sheets and windows) from security surfaces that must never be driven.
package struct ModalFluencyPolicy: Sendable {
    package enum Disposition: Sendable, Equatable {
        case continueInSubcontext(reason: String)
        case reobserve(reason: String)
        case blockForSecurity(reason: String)
    }

    package struct Owner: Sendable, Equatable {
        package let name: String
        package let bundleID: String
        package init(name: String, bundleID: String) {
            self.name = name
            self.bundleID = bundleID
        }
    }

    package static let securityOwnerNames: Set<String> = [
        "SecurityAgent", "SecurityAgentHelper", "CoreServicesUIAgent", "Keychain Access",
        "AuthenticationServicesAgent", "loginwindow", "coreautha", "LocalAuthenticationRemoteService",
        "authorizationhost"
    ]
    package static let securityBundleIDs: Set<String> = [
        "com.apple.SecurityAgent", "com.apple.SecurityAgentHelper", "com.apple.coreservices.uiagent",
        "com.apple.keychainaccess", "com.apple.AuthenticationServicesCore.AuthenticationServicesAgent",
        "com.apple.loginwindow", "com.apple.LocalAuthentication.UIAgent",
        "com.apple.LocalAuthenticationRemoteService", "com.apple.authorizationhost"
    ]
    package static let subcontextBundleIDs: Set<String> = [
        "com.apple.appkit.xpc.openAndSavePanelService", "com.apple.quicklook.QuickLookUIService",
        "com.apple.quicklook.ui.helper", "com.apple.appkit.xpc.sandboxedServiceRunner"
    ]
    package static let subcontextOwnerNames: Set<String> = [
        "Open and Save Panel Service", "QuickLookUIService", "Quick Look", "com.apple.appkit.xpc.openAndSavePanelService"
    ]

    package static func isSecurityOwner(_ name: String?) -> Bool {
        guard let name, !name.isEmpty else { return false }
        return securityOwnerNames.contains(name) || securityBundleIDs.contains(name)
    }

    private let ownerLookup: @Sendable (pid_t) -> Owner?

    /// `ownerLookup` resolves an occluding PID to its process identity. The
    /// default consults the running-application table.
    package init(ownerLookup: @escaping @Sendable (pid_t) -> Owner? = { ModalFluencyPolicy.runningOwner($0) }) {
        self.ownerLookup = ownerLookup
    }

    package static func runningOwner(_ pid: pid_t) -> Owner? {
        guard pid > 0, let app = NSRunningApplication(processIdentifier: pid) else { return nil }
        return Owner(name: app.localizedName ?? "", bundleID: app.bundleIdentifier ?? "")
    }

    package func classify(previous: DesktopContext, current: DesktopContext, snapshot: UniversalAppObserver.Snapshot,
                          occludingPID: pid_t?, occludingOwner: String? = nil) -> Disposition {
        // Security surfaces win over every other rule and abort immediately.
        if snapshot.secureFocus || snapshot.focused?.role == CollaborativeTakeoverPolicy.secureRole {
            return .blockForSecurity(reason: "secure text field focused in \(snapshot.appName)")
        }
        let currentOwner = Owner(name: current.appName, bundleID: current.appBundleId)
        let snapshotOwner = Owner(name: snapshot.appName, bundleID: snapshot.bundleID)
        let occluder = occludingPID.flatMap { $0 == previous.appPID || $0 == current.appPID ? nil : ownerLookup($0) }
        let namedOccluder = occludingOwner.flatMap { $0.isEmpty ? nil : Owner(name: $0, bundleID: "") }
        let candidates = [currentOwner, snapshotOwner] + [occluder, namedOccluder].compactMap { $0 }
        for owner in candidates where Self.isSecurity(owner) {
            return .blockForSecurity(reason: "\(owner.name.isEmpty ? owner.bundleID : owner.name) is requesting authentication")
        }

        if let owner = [occluder, namedOccluder, currentOwner, snapshotOwner].compactMap({ $0 }).first(where: Self.isSubcontext) {
            return .continueInSubcontext(reason: "system \(Self.subcontextKind(owner)) opened for \(previous.appName)")
        }
        if let occludingPID, occludingPID == previous.appPID || occludingPID == current.appPID {
            return .continueInSubcontext(reason: "\(current.appName) presented its own sheet, palette, or popover")
        }
        if current.appPID == previous.appPID {
            if current.windowID != previous.windowID {
                return .continueInSubcontext(reason: "\(current.appName) opened a new window \(Self.titled(current))")
            }
            if snapshot.modal {
                return .continueInSubcontext(reason: "\(current.appName) presented an in-window sheet or inspector")
            }
            if occludingPID == nil {
                return .continueInSubcontext(reason: "same context in \(current.appName)")
            }
        }
        if let occludingPID {
            let name = occluder.map { $0.name.isEmpty ? $0.bundleID : $0.name }
                ?? (occludingOwner?.isEmpty == false ? occludingOwner! : "pid \(occludingPID)")
            return .reobserve(reason: "\(name) is covering \(previous.appName); refresh the observation before acting")
        }
        return .reobserve(reason: "frontmost context moved from \(previous.appName) to \(current.appName)")
    }

    private static func isSecurity(_ owner: Owner) -> Bool {
        securityOwnerNames.contains(owner.name) || securityBundleIDs.contains(owner.bundleID)
    }

    private static func isSubcontext(_ owner: Owner) -> Bool {
        subcontextOwnerNames.contains(owner.name) || subcontextBundleIDs.contains(owner.bundleID)
    }

    private static func subcontextKind(_ owner: Owner) -> String {
        owner.bundleID.contains("quicklook") || owner.name.contains("Quick") ? "Quick Look preview" : "open/save panel"
    }

    private static func titled(_ context: DesktopContext) -> String {
        context.title.isEmpty ? "" : "'\(context.title.prefix(60))'"
    }
}
