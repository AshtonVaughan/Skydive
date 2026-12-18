import AppKit
import Foundation
import MachShared

/// Evidence for an individual action. A redraw is weaker evidence than a
/// value change, and neither alone establishes completion of the objective.
package struct PostActionVerification: Codable, Sendable {
    package let visualDeltaPct: Double
    package let axChanged: Bool
    package let focusChanged: Bool
    package let valueChanged: Bool
    package let applicationChanged: Bool
    package let windowChanged: Bool
    package let modalAppeared: Bool
    package let eventObserved: Bool
    package let activationConfirmed: Bool?
    package let verifiedOutcome: String

    package var meaningful: Bool {
        applicationChanged || windowChanged || modalAppeared || axChanged || focusChanged || valueChanged ||
            activationConfirmed == true || visualDeltaPct >= 0.002
    }

    package init(visualDeltaPct: Double, axChanged: Bool, focusChanged: Bool = false, valueChanged: Bool = false,
                 applicationChanged: Bool = false, windowChanged: Bool = false, modalAppeared: Bool = false,
                 eventObserved: Bool = false, activationConfirmed: Bool? = nil, verifiedOutcome: String) {
        self.visualDeltaPct = visualDeltaPct
        self.axChanged = axChanged
        self.focusChanged = focusChanged
        self.valueChanged = valueChanged
        self.applicationChanged = applicationChanged
        self.windowChanged = windowChanged
        self.modalAppeared = modalAppeared
        self.eventObserved = eventObserved
        self.activationConfirmed = activationConfirmed
        self.verifiedOutcome = verifiedOutcome
    }

    init(before: GoalObservation, after: GoalObservation, action: DesktopAction, event: Bool) {
        let a = before.snapshot, b = after.snapshot
        let app = before.context.appPID != after.context.appPID
        let window = app || before.context.windowID != after.context.windowID ||
            before.context.frame != after.context.frame || before.context.title != after.context.title
        let focus = a.focused?.id != b.focused?.id || a.focused?.frame != b.focused?.frame ||
            a.focused?.role != b.focused?.role
        let value = a.focused?.value != b.focused?.value
        let modal = !a.modal && b.modal
        let ax = b.axChanged(from: a)
        let delta = after.visualDeltaPct(from: before)
        let outcome: String
        var activation: Bool?
        var syntheticVerified = false
        switch action {
        case .card, .arrow, .circle, .highlight:
            syntheticVerified = true
            outcome = "Overlay displayed"
        case .recolor:
            syntheticVerified = true
            outcome = "Overlay recolored"
        case .clearOverlay:
            syntheticVerified = true
            outcome = "Overlays cleared"
        case .screenshot:
            syntheticVerified = true
            outcome = "Screenshot captured to clipboard"
        case .tile:
            syntheticVerified = true
            outcome = "Window tiled"
        case .hybrid(let command):
            switch command {
            case .zoom:
                syntheticVerified = true
                outcome = "Detail region captured"
            case .listTabs:
                syntheticVerified = true
                outcome = "Browser tabs inspected"
            case .readClipboard:
                syntheticVerified = true
                outcome = "Clipboard inspected"
            case .setClipboard:
                syntheticVerified = true
                outcome = "Clipboard updated"
            case .readTool(let kind, _):
                syntheticVerified = true
                outcome = "Read tool \(kind) completed"
            case .runCmd:
                syntheticVerified = true
                outcome = "Command completed"
            case .remember:
                syntheticVerified = true
                outcome = "Saved to standing memory"
            case .forget:
                syntheticVerified = true
                outcome = "Removed from standing memory"
            case .checklist:
                syntheticVerified = true
                outcome = "Updated task checklist"
            case .menu(let path):
                syntheticVerified = ax || app || window || modal || delta >= 0.002
                outcome = syntheticVerified ? "Invoked menu \(path)" : "Menu command had no visible effect"
            case .focusWindow:
                syntheticVerified = app || window || focus
                outcome = syntheticVerified ? "Window focused" : "Target window already frontmost"
            case .openURL:
                syntheticVerified = true
                outcome = "Opened URL"
            case .writeFile(let path, _):
                syntheticVerified = true
                outcome = "Wrote \(path)"
            case .patchFile(let path, _, _):
                syntheticVerified = true
                outcome = "Patched \(path)"
            case .organizeFiles:
                syntheticVerified = true
                outcome = "Organized files"
            case .undoOrganize:
                syntheticVerified = true
                outcome = "Reverted file organization"
            case .webRead:
                syntheticVerified = true
                outcome = "Read webpage"
            case .webSearch:
                syntheticVerified = true
                outcome = "Searched web"
            case .watchScreen:
                syntheticVerified = true
                outcome = "Watched screen storyboard"
            case .analyzeScreen:
                syntheticVerified = true
                outcome = "Analyzed screen"
            case .mailDraft:
                syntheticVerified = true
                outcome = "Opened Mail draft for review"
            case .deckBuild(let path, _, _, _):
                syntheticVerified = true
                outcome = "Built presentation at \(path)"
            case .videoOp(let op, _, _, _, _):
                syntheticVerified = true
                outcome = "Video \(op) completed"
            case .blenderPy:
                syntheticVerified = true
                outcome = "Blender script executed"
            case .clickLabel(let label):
                syntheticVerified = true
                outcome = "Clicked \(label)"
            case .fillLabel(let label, _):
                syntheticVerified = true
                outcome = "Filled \(label)"
            case .selectLabel(let label, let option):
                syntheticVerified = true
                outcome = "Selected \(option) in \(label)"
            case .waitFor(let label, _):
                syntheticVerified = true
                outcome = "Observed \(label)"
            }
        default:
            if case .open(let name) = action {
                let requested = name.lowercased().hasSuffix(".app") ? String(name.dropLast(4)) : name
                let bundleName = NSRunningApplication(processIdentifier: b.pid)?.bundleURL?.deletingPathExtension().lastPathComponent
                let matches = [b.appName, bundleName ?? ""].contains { $0.localizedCaseInsensitiveCompare(requested) == .orderedSame }
                activation = matches
                outcome = matches ? "Application is frontmost" : "Activation unconfirmed"
            } else if modal { outcome = "Modal appeared" }
            else if app { outcome = "Application changed" }
            else if window { outcome = "Window changed" }
            else if case .type(let text) = action, value, b.focused?.value?.localizedCaseInsensitiveContains(text) == true {
                outcome = "Entered text visible in focused control"
            } else if focus { outcome = "Focus changed" }
            else if value { outcome = "Focused value changed" }
            else if ax { outcome = "Accessibility state changed" }
            else if delta >= 0.002 { outcome = "Visual change only" }
            else { outcome = "No meaningful change observed" }
        }
        self.init(visualDeltaPct: delta, axChanged: ax || syntheticVerified, focusChanged: focus, valueChanged: value,
                  applicationChanged: app, windowChanged: window, modalAppeared: modal,
                  eventObserved: event || syntheticVerified, activationConfirmed: activation, verifiedOutcome: outcome)
    }
}

package struct AgentStep: Encodable, Sendable {
    package let step: Int
    package let app: String
    package let window: String
    package let action: String
    package let intent: String?
    package let tier: String
    package let model: String?
    package let thinking: Bool
    package let escalation: String?
    package let resolvedLocally: Bool
    package let latencyMs: Double
    package let ttftMs: Double?
    package let totalMs: Double?
    package let observationMs: Double
    package let waitMs: Double?
    package let elapsedMs: Double
    package let executed: Bool
    package let beforeIndex: Int
    package let afterIndex: Int?
    package let directives: [String]
    package let verification: PostActionVerification?
    package let outcome: String
    package let stuck: Bool
    package let recolorMs: Double?
    package let screenshotPath: String?

    package init(step: Int, app: String, window: String, action: String, intent: String?, tier: String,
                 model: String?, thinking: Bool, escalation: String?, resolvedLocally: Bool, latencyMs: Double,
                 ttftMs: Double?, totalMs: Double?, observationMs: Double, waitMs: Double?, elapsedMs: Double,
                 executed: Bool, beforeIndex: Int, afterIndex: Int?, directives: [String],
                 verification: PostActionVerification?, outcome: String, stuck: Bool,
                 recolorMs: Double? = nil, screenshotPath: String? = nil) {
        self.step = step; self.app = app; self.window = window; self.action = action; self.intent = intent
        self.tier = tier; self.model = model; self.thinking = thinking; self.escalation = escalation
        self.resolvedLocally = resolvedLocally; self.latencyMs = latencyMs; self.ttftMs = ttftMs
        self.totalMs = totalMs; self.observationMs = observationMs; self.waitMs = waitMs; self.elapsedMs = elapsedMs
        self.executed = executed; self.beforeIndex = beforeIndex; self.afterIndex = afterIndex
        self.directives = directives; self.verification = verification; self.outcome = outcome; self.stuck = stuck
        self.recolorMs = recolorMs; self.screenshotPath = screenshotPath
    }
}

extension DesktopAction {
    package var safeDescription: String {
        if case .type = self { return "T [redacted]" }
        if case .hybrid(.setClipboard) = self { return "SET_CLIPBOARD [redacted]" }
        if case .hybrid(.writeFile(let path, _)) = self { return "WRITE_FILE \(path) [redacted]" }
        if case .hybrid(.patchFile(let path, _, _)) = self { return "PATCH_FILE \(path) [redacted]" }
        if case .hybrid(.mailDraft(let to, let subject, _)) = self { return "MAIL_DRAFT \(to) | \(subject) | [redacted]" }
        return description
    }

    var primaryPoint: CGPoint? {
        switch self {
        case let .click(x, y), let .rightClick(x, y), let .doubleClick(x, y),
             let .drag(x, y, _, _), let .scrollAt(x, y, _): return CGPoint(x: x, y: y)
        default: return nil
        }
    }
}

/// Only the run that observed a control can redeem its question. Neither
/// the pending operation nor its answer is part of a report or planner JSON.
package struct PendingClarification: Sendable {
    package struct Target: Equatable, Sendable {
        let context: DesktopContext
        let id: Int
        let role: String
        let label: String
        let frame: CGRect
        let value: String?
        let selection: String?

        package init(context: DesktopContext, id: Int, role: String, label: String,
                     frame: CGRect, value: String?, selection: String? = nil) {
            self.context = context
            self.id = id
            self.role = role
            self.label = label
            self.frame = frame
            self.value = value
            self.selection = selection
        }

        var numeric: Bool {
            ["AXSlider", "AXIncrementor"].contains(role) || value.flatMap(Double.init) != nil
        }
    }

    package let id = UUID()
    package let target: Target
    package let question: String
    let epoch: UInt64
    let started: UInt64

    func cleanAnswer(_ raw: String) -> String? {
        let answer = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty, answer.count <= 512,
              !["stop", "cancel", "continue", "clear"].contains(answer.lowercased()),
              answer.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { return nil }
        if !target.numeric { return answer }
        if let n = Double(answer), n.isFinite { return answer }
        let parser = NumberFormatter()
        parser.locale = Locale(identifier: "en_US")
        parser.numberStyle = .spellOut
        guard let value = parser.number(from: answer), value.doubleValue.isFinite,
              parser.string(from: value)?.lowercased() == answer.lowercased() else { return nil }
        return value.stringValue
    }
}

/// One task owns this value. Only an explicit report serializes its contents.
/// Persist facts across observations without ingesting the system clipboard.
package struct AgentSessionMemory: Encodable, Sendable {
    package struct Item: Codable, Sendable {
        package let text: String
        package var status: String
    }
    package let objective: String
    package private(set) var plan: [Item]
    package private(set) var subgoal: String
    package private(set) var notes: [String: String]
    private let priorNotes: [String: String]
    private let priorHistory: [String]
    package private(set) var stuck = false
    package private(set) var ledger: [AgentStep] = []
    private var prior: (action: DesktopAction, point: CGPoint?, pid: pid_t, window: CGWindowID)?
    private var unchanged = 0
    package private(set) var clarification: PendingClarification?

    @discardableResult
    package mutating func ask(_ question: String, about target: PendingClarification.Target,
                              epoch: UInt64, now: UInt64 = MachClock.nowNanos()) -> UUID {
        let item = PendingClarification(target: target, question: question, epoch: epoch, started: now)
        clarification = item
        return item.id
    }

    package mutating func dismissQuestion() { clarification = nil }

    /// A stale response cannot consume a newer question. Redeeming a
    /// matching ID burns it before returning a value to the single writer.
    package mutating func redeem(_ id: UUID, answer: String, live: PendingClarification.Target,
                                 epoch: UInt64, now: UInt64 = MachClock.nowNanos()) -> String? {
        guard let item = clarification, id == item.id else { return nil }
        clarification = nil
        guard item.target == live, epoch == item.epoch, now >= item.started,
              now - item.started <= 30_000_000_000 else { return nil }
        return item.cleanAnswer(answer)
    }

    private enum CodingKeys: String, CodingKey { case objective, plan, subgoal, notes, stuck, ledger }

    package init(objective: String, priorNotes: [String: String] = [:], priorHistory: [String] = []) {
        self.objective = objective
        self.priorNotes = priorNotes
        self.priorHistory = priorHistory
        notes = priorNotes
        let clauses = GoalPlan(objective).clauses
        plan = clauses.enumerated().map { Item(text: $1, status: $0 == 0 ? "active" : "pending") }
        subgoal = clauses.first ?? objective
    }

    package mutating func apply(_ directive: DesktopAction) {
        switch directive {
        case let .note(key, value): notes[key] = value
        case let .plan(summary):
            guard summary != subgoal else { return }
            if let active = plan.firstIndex(where: { $0.status == "active" }) {
                plan[active].status = ledger.last?.verification?.meaningful == true ? "observed" : "revised"
            }
            if let next = plan.firstIndex(where: { $0.text == summary && $0.status == "pending" }) {
                plan[next].status = "active"
            } else {
                plan.insert(Item(text: summary, status: "active"),
                            at: plan.firstIndex(where: { $0.status == "pending" }) ?? plan.endIndex)
            }
            subgoal = summary
        default: break
        }
    }

    mutating func advanceLocal() {
        if let active = plan.firstIndex(where: { $0.status == "active" }) {
            plan[active].status = "dispatched"
        }
        if let next = plan.firstIndex(where: { $0.status == "pending" }) {
            plan[next].status = "active"
            subgoal = plan[next].text
        } else { subgoal = "" }
    }

    mutating func verified() {
        for index in plan.indices where plan[index].status == "active" {
            plan[index].status = "verified"
        }
        subgoal = ""
    }

    package func repeats(_ action: DesktopAction, pid: pid_t, window: CGWindowID, point: CGPoint? = nil) -> Bool {
        guard let prior, prior.pid == pid, prior.window == window else { return false }
        if prior.action == action { return true }
        guard let a = prior.point, let b = point ?? action.primaryPoint else { return false }
        return hypot(a.x - b.x, a.y - b.y) <= 3
    }

    package mutating func observe(_ action: DesktopAction, pid: pid_t, window: CGWindowID,
                                  verification: PostActionVerification, point: CGPoint? = nil) {
        unchanged = verification.meaningful ? 0 : unchanged + 1
        let desc = action.safeDescription
        let oscillating = ledger.suffix(3).contains { $0.executed && $0.action == desc }
        stuck = unchanged >= 2 || repeats(action, pid: pid, window: window, point: point) || oscillating
        prior = (action, point ?? action.primaryPoint, pid, window)
    }

    mutating func flagStuck() { stuck = true }
    mutating func record(_ step: AgentStep) { ledger.append(step) }

    func stateJSON(snapshot: UniversalAppObserver.Snapshot, reason: String) throws -> String {
        struct State: Encodable {
            let snapshot: UniversalAppObserver.Snapshot
            let objective: String
            let plan: [Item]
            let subgoal: String
            let notes: [String: String]
            let priorNotes: [String: String]?
            let priorHistory: [String]?
            let recent: [AgentStep]
            let stuck: Bool
            let reason: String
        }
        let state = State(snapshot: snapshot, objective: objective, plan: plan, subgoal: subgoal, notes: notes,
                          priorNotes: priorNotes.isEmpty ? nil : priorNotes,
                          priorHistory: priorHistory.isEmpty ? nil : priorHistory,
                          recent: Array(ledger.suffix(8)), stuck: stuck, reason: reason)
        return String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
    }
}
