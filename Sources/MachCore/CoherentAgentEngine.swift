import AppKit
import MachShared

package struct GoalConfiguration: Sendable {
    package var maxSteps = 25
    package var execute = false
    package var localOnly = false
    package var thinkingEscalation = true
    package var thinking = false
    package var customInstructions = ""
    package var windowTitle: String?
    package var mode = GroundingMode.defaultMode
    package var pushDashboard = false
    package var pushPipeline = false
    package var reportURL: URL?
    package var cursorSpeed = CursorSpeed.fast
    package var quietMs = 1500
    package var onStatus: (@MainActor @Sendable (String) -> Void)?
    package var onPhase: (@MainActor @Sendable (String) -> Void)?
    package var onQuestion: (@MainActor @Sendable (String) async -> String?)?
    package var onApproval: (@MainActor @Sendable (String) async -> Bool)?
    package var initialOwner: pid_t?
    package var session: ConversationSession?
    package var overlay: SkydiveOverlayEngine?
    package init() {}
}

package enum GoalStop: String, Codable, Sendable {
    case preview, dispatched, done, unresolved, noProgress, maxSteps, takeover, blocked, failed
}

package struct PlanningPolicy {
    package static func initialReason(goal: String, apps: [String]) -> String? {
        let text = goal.lowercased()
        let parts = GoalPlan(goal).clauses
        let words = text.split(whereSeparator: \.isWhitespace)
        let names = apps.filter { $0.count > 1 && text.localizedCaseInsensitiveContains($0) }
        let switching = ["switch to ", " in another ", " across ", "launch ", "open ", "paste into "]
        if names.count >= 2 || (switching.contains(where: text.contains) &&
            (parts.count > 1 || words.count >= 7 || text.contains(" and "))) ||
            (text.contains("copy") && text.contains("paste")) ||
            (text.contains(" from ") && (text.contains(" into ") || text.contains(" to "))) {
            return "Multi-app planning"
        }
        if parts.count >= 3 || (parts.count > 1 && text.contains(" in ")) || words.count >= 20 ||
            [" if ", " unless ", " until ", " except ", " compare ", " where ", " without "].contains(where: text.contains) {
            return "Multiple constraints"
        }
        return nil
    }

    package static func model(escalate: Bool, thinking: Bool, stuck: Bool, reason: String?) -> PlanningModel {
        thinking || (escalate && (stuck || reason != nil)) ? .thinking : .flash
    }

    package static func mayResume(before: UniversalAppObserver.Snapshot, after: UniversalAppObserver.Snapshot,
                                  sameSelection: Bool, hasTextRange: Bool, delta: Double?) -> Bool {
        guard sameSelection, let delta, !after.secureFocus, !after.modal,
              !after.axChanged(from: before), before.ocr == after.ocr else { return false }
        return delta == 0 || (hasTextRange && delta < 0.01 && before.fingerprint == after.fingerprint)
    }

    /// Resolve a missing value only for an exact, unique field label.
    /// An answer to a question is data, never a new planner command.
    package static func localQuestion(_ prompt: String, in snapshot: UniversalAppObserver.Snapshot) -> DesktopAction? {
        let text = prompt.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard let verb = ["adjust ", "change ", "set "].first(where: text.hasPrefix) else { return nil }
        var name = String(text.dropFirst(verb.count))
        if name.hasPrefix("the ") { name.removeFirst(4) }
        let targets = snapshot.elements.filter { element in
            ["AXSlider", "AXIncrementor", "AXTextField", "AXSearchField", "AXComboBox"].contains(element.role)
                && element.label.lowercased() == name && !name.isEmpty && element.value != nil
        }
        guard targets.count == 1, let target = targets.first, let old = target.value, old.count < 120 else { return nil }
        let display = Double(old)?.isFinite == true ? " is " + old : ""
        return .ask(target.id, target.label + display + ". What value?")
    }

    /// Only editing a known field may carry a command into the next observation.
    /// All point proposals and element IDs expire with the frame that supplied them.
    package static func safePrefix(_ actions: [DesktopAction]) -> [DesktopAction] {
        guard let first = actions.first else { return [] }
        var accepted = [first]
        if case .element = first, actions.count > 1, case .type = actions[1] {
            accepted.append(actions[1])
        }
        if case .type = accepted.last, actions.count > accepted.count,
           actions[accepted.count] == .shortcut("RETURN") {
            accepted.append(.shortcut("RETURN"))
        }
        return accepted
    }

    package static func canContinue(after prior: DesktopAction, with next: DesktopAction,
                                    before: UniversalAppObserver.Snapshot,
                                    after: UniversalAppObserver.Snapshot) -> Bool {
        guard before.pid == after.pid, before.windowID == after.windowID, before.windowFrame == after.windowFrame,
              before.windowTitle == after.windowTitle, !after.modal, !after.secureFocus,
              after.openMenuItems.isEmpty, let field = after.focused, field.focused,
              ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(field.role)
        else { return false }
        switch (prior, next) {
        case (.element(let id), .type):
            guard let selected = before.element(id) else { return false }
            return selected.id == field.id && selected.role == field.role &&
                   selected.frame == field.frame && selected.label == field.label
        case (.type(let typed), .shortcut("RETURN")):
            // An ordinary form submission always needs a fresh planner decision.
            guard let old = before.focused, old.id == field.id, old.frame == field.frame,
                  field.role == "AXSearchField", old.role == field.role,
                  let updated = field.value, old.value != updated else { return false }
            return updated.contains(typed)
        default: return false
        }
    }

    package static func grounded(_ claim: String, visible: [String]) -> Bool {
        let normalized = claim.replacingOccurrences(of: "“", with: "\"").replacingOccurrences(of: "”", with: "\"")
        let parts = normalized.components(separatedBy: "\"")
        guard parts.count >= 3, parts.count % 2 == 1 else { return false }
        return stride(from: 1, to: parts.count, by: 2).allSatisfy { index in
            let evidence = parts[index].trimmingCharacters(in: .whitespaces)
            return !evidence.isEmpty && visible.contains {
                $0 == evidence || (evidence.count >= 3 && $0.localizedCaseInsensitiveContains(evidence))
            }
        }
    }
}

private extension DesktopAction {
    var isWait: Bool {
        if case .wait = self { return true }
        return false
    }
}

private struct Turn {
    var action: DesktopAction
    var tier: String
    var decision: RouteDecision?
    var model: PlanningModel?
    var reason: String?
    var directives: [DesktopAction] = []
    var tail: [DesktopAction] = []
    var latencyMs = 0.0
    var ttftMs: Double?
    var totalMs: Double?
    var detail: String?
    var metadataOnly = false

    func intent(in snapshot: UniversalAppObserver.Snapshot) -> String {
        let title: String?
        if case .element(let id) = action {
            title = snapshot.element(id)?.label
        } else if let label = decision?.targetLabel {
            title = label
        } else if let point = action.primaryPoint {
            title = (snapshot.elements + snapshot.ocr).first { $0.frame.contains(point) && !$0.label.isEmpty }?.label
        } else { title = nil }
        let target = title.flatMap { $0.isEmpty ? nil : String($0.prefix(60)) } ?? "control"
        switch action {
        case .element, .click: return "Clicking " + target
        case .doubleClick: return "Double-clicking " + target
        case .rightClick: return "Right-clicking " + target
        case .open(let name): return "Opening " + name
        case .type: return "Typing…"
        case .shortcut(let keys): return "Pressing " + keys
        case .drag: return "Dragging " + target
        case .scroll, .scrollAt: return "Scrolling…"
        case .card: return "Showing note…"
        case .arrow: return "Pointing…"
        case .circle: return "Circling control…"
        case .highlight: return "Highlighting region…"
        case .recolor(_, let color): return "Recoloring \(color)…"
        case .clearOverlay: return "Clearing overlays…"
        case .tile(let app, let layout): return "Tiling \(app) \(layout)"
        case .screenshot: return "Capturing screenshot…"
        case .pasteClipboard: return "Pasting…"
        case .undo: return "Undoing…"
        case .wait: return "Waiting…"
        case .ask: return "Checking value…"
        default: return "Working"
        }
    }
}

/// A single task owns the session and its observation lease. Concurrent goals
/// never share notes, element handles, pending actions or report files.
package final class CoherentAgentEngine {
    private let options: GoalConfiguration
    private let observer = UniversalAppObserver()
    private let router: AdaptiveRouter
    private let input: NativeInputController
    private let onStep: @Sendable (AgentStep) -> Void
    private let uncover: @MainActor @Sendable (CGPoint) -> Void
    private var memory: AgentSessionMemory
    private var snapshots: [UniversalAppObserver.Snapshot] = []
    private var pinned: DesktopContext?
    private var scene: GoalObservation?
    private var observingMs = 0.0
    private var planning = false
    private var pending: Turn?
    private var proposal: InputLease?
    private var metaTurns = 0
    private var requesting: (model: PlanningModel, reason: String?)?
    private let started = MachClock.nowNanos()

    private init(goal: String, options: GoalConfiguration, router: AdaptiveRouter, input: NativeInputController,
                 onStep: @escaping @Sendable (AgentStep) -> Void,
                 uncover: @escaping @MainActor @Sendable (CGPoint) -> Void) {
        self.options = options
        self.router = router
        self.input = input
        self.onStep = onStep
        self.uncover = uncover
        let priorNotes = options.session?.notes ?? [:]
        let priorHistory = (options.session?.turns ?? []).suffix(6).map { turn in
            let app = turn.appName.map { " [\($0)]" } ?? ""
            return "User: \(turn.userPrompt)\(app) -> \(turn.outcome)"
        }
        memory = AgentSessionMemory(objective: goal, priorNotes: priorNotes, priorHistory: priorHistory)
    }

    package static func run(goal: String, options: GoalConfiguration, router: AdaptiveRouter,
                            input: NativeInputController,
                            uncover: @escaping @MainActor @Sendable (CGPoint) -> Void = { _ in },
                            onStep: @escaping @Sendable (AgentStep) -> Void) async throws -> GoalStop {
        let session = CoherentAgentEngine(goal: goal, options: options, router: router, input: input,
                                          onStep: onStep, uncover: uncover)
        let stop: GoalStop
        do {
            stop = try await session.loop()
        } catch {
            await session.scene?.close()
            if input.aborted || error is CancellationError {
                try session.report(.takeover)
                return .takeover
            }
            try session.report(error is InputGuardBlocked ? .blocked : .failed, error: error.localizedDescription)
            throw error
        }
        await session.scene?.close()
        let result = input.aborted ? GoalStop.takeover : stop
        if let conv = options.session {
            for (k, v) in session.memory.notes { conv.setNote(k, value: v) }
            let executedActions = session.memory.ledger.filter(\.executed).map(\.action)
            let lastStep = session.memory.ledger.last
            conv.recordTurn(prompt: goal, outcome: lastStep?.outcome ?? result.rawValue,
                            app: lastStep?.app, actions: executedActions)
        }
        try session.report(result)
        return result
    }

    private func check() throws {
        try Task.checkCancellation()
        if input.aborted { throw CancellationError() }
        if let proposal, !input.valid(proposal) { throw InputRevoked() }
    }

    /// Cancellation is an optimization. The writer separately authenticates
    /// the same lease after any suspension, even for uncooperative clients.
    private func revocable<T>(_ lease: InputLease, _ operation: @escaping () async throws -> T) async throws -> T {
        try check()
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask { [input] in
                while input.valid(lease) { try await Task.sleep(for: .milliseconds(12)) }
                throw InputRevoked()
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            try check()
            return result
        }
    }

    /// Reacquisition always discards pending gestures and cloud continuations.
    /// An edit, changed selection, modal or different document parks the
    /// writer until the original target returns. Never restore user data.
    private func reconcile(_ original: GoalObservation, dispatched: Bool) async throws -> GoalObservation? {
        pending = nil
        requesting = nil
        proposal = nil
        memory.dismissQuestion()
        await scene?.close()
        if scene !== original { await original.close() }
        await options.onStatus?("Waiting for mouse to stop moving")
        while true {
            try await input.resumeWhenIdle(quietMs: options.quietMs)
            let fresh = input.lease()
            try check()
            let live: GoalObservation
            do { live = try await observe() }
            catch where input.yielded { continue }
            guard input.valid(fresh) else {
                await live.close()
                snapshots.removeLast()
                continue
            }
            if dispatched {
                // An already accepted AX request or partial drag cannot
                // safely be sent twice, even when the screen looks unchanged.
                await options.onStatus?("Paused after interruption. Type 'continue' or a new instruction.")
                return nil
            }
            let samePinned = pinned == nil || live.context == original.context
            if !live.snapshot.secureFocus, !live.snapshot.modal, samePinned, input.valid(fresh) {
                proposal = fresh
                await options.onStatus?("Working")
                return live
            }
            await live.close()
            if !input.yielded { input.pause() }
            await options.onStatus?("Paused: secure field or modal active. Dismiss it or type 'continue'.")
            // Do not spin or retain a screenshot history while paused.
            snapshots.removeLast()
            let parkedEpoch = input.sessionEpoch
            while input.sessionEpoch == parkedEpoch && input.yielded {
                try await Task.sleep(for: .milliseconds(120))
                if input.resumeIfIdle(quietMs: Int.max) { break }
            }
        }
    }

    private func observe() async throws -> GoalObservation {
        try check()
        let start = MachClock.nowNanos()
        var lastError: Error?
        var observed: GoalObservation?
        for attempt in 0..<3 {
            try check()
            do {
                observed = try await GoalObservation.open(windowTitle: pinned == nil ? options.windowTitle : nil, observer: observer)
                break
            } catch let failure as DesktopStateEngine.Failure
                where (failure == .staleWindow || failure == .offDisplay || failure == .noWindow) && attempt < 2 {
                lastError = failure
                try await Task.sleep(for: .milliseconds(160))
            }
        }
        guard let observed else { throw lastError ?? DesktopStateEngine.Failure.staleWindow }
        scene = observed
        observingMs = MachClock.elapsedMs(since: start)
        let ctx = observed.context
        if snapshots.isEmpty, let initial = options.initialOwner, initial != ctx.appPID {
            throw DesktopStateEngine.Failure.staleWindow
        }
        if pinned == nil, options.windowTitle != nil { pinned = ctx }
        snapshots.append(observed.snapshot)
        return observed
    }

    private func validateScope(_ observation: GoalObservation) throws {
        try check()
        let context = observation.context
        if let pinned, pinned.appPID != context.appPID || pinned.windowID != context.windowID {
            throw DesktopStateEngine.Failure.staleWindow
        }
        guard !observation.snapshot.secureFocus else {
            throw InputGuardBlocked(reason: "A secure text field has focus.", occludingPID: context.appPID)
        }
        try TopmostWindowGuard.validateFocus(pid: context.appPID, owner: context.appName, expectedPID: context.appPID)
    }

    private func loop() async throws -> GoalStop {
        guard !memory.plan.isEmpty, options.maxSteps > 0 else { return .unresolved }
        // Take the first lease before observing. Each subsequent step also
        // checks the epoch of the observation supplying its coordinates.
        var lease = input.lease()
        var before = try await observe()
        var number = 1
        while number <= options.maxSteps {
            proposal = lease
            let stepLease = lease
            let observed = before
            var retry = false
            requesting = nil
            let start = MachClock.nowNanos(), observationMs = observingMs, index = snapshots.count - 1
            let context = before.context
            var turn = Turn(action: .done, tier: "observation")
            var sent = false, outcome = "Not dispatched"
            var verification: PostActionVerification?
            var waitMs: Double?
            var next: GoalObservation?
            defer {
                if let requesting, turn.model == nil {
                    turn.model = requesting.model
                    turn.reason = requesting.reason
                    turn.tier = requesting.model.thinkingEnabled ? "deep" : "cloud"
                    turn.latencyMs = MachClock.elapsedMs(since: start)
                }
                let stepIntent = turn.intent(in: observed.snapshot)
                let record = AgentStep(step: number, app: context.appName, window: context.title,
                    action: turn.action.safeDescription, intent: stepIntent, tier: turn.tier, model: turn.model?.modelName,
                    thinking: turn.model?.thinkingEnabled ?? false, escalation: turn.reason,
                    resolvedLocally: turn.model == nil && turn.tier != "unresolved" && turn.tier != "observation",
                    latencyMs: turn.latencyMs, ttftMs: turn.ttftMs ?? turn.decision?.ttftMs,
                    totalMs: turn.totalMs ?? turn.decision?.totalMs, observationMs: observationMs, waitMs: waitMs,
                    elapsedMs: MachClock.elapsedMs(since: start), executed: sent,
                    beforeIndex: index, afterIndex: next == nil ? nil : snapshots.count - 1,
                    directives: turn.directives.map(\.safeDescription), verification: verification,
                    outcome: outcome, stuck: memory.stuck)
                if !retry {
                    memory.record(record)
                    onStep(record)
                    number += 1
                    // Do not bless the prior frame with a newly issued epoch.
                    let nextLease = input.lease()
                    if nextLease.epoch == stepLease.epoch { lease = nextLease }
                }
            }
            do {
                try validateScope(before)
                turn = try await revocable(stepLease) { [self] in try await propose(observed) }
                try check()
                for directive in turn.directives {
                    memory.apply(directive)
                    if case let .plan(summary) = directive {
                        input.showIntent(summary, under: stepLease)
                        await options.onStatus?(summary)
                        try check()
                    }
                }
                if turn.metadataOnly {
                    outcome = "Updated working memory"
                    if !options.execute { return .preview }
                    if turn.model == nil {
                        memory.advanceLocal()
                    } else {
                        metaTurns += 1
                        if metaTurns >= 2 { memory.flagStuck() }
                        if metaTurns >= 3 { return .noProgress }
                    }
                    if !planning && memory.subgoal.isEmpty { return .dispatched }
                    await before.close()
                    before = try await observe()
                    next = before
                    continue
                }
                metaTurns = 0
                if case .completed(let summary) = turn.action {
                    // Re-read after model latency. Require independent, current
                    // desktop evidence for all quoted parts of the claim.
                    input.showIntent("Verifying result…", under: stepLease)
                    await before.close()
                    let live = try await observe()
                    next = live
                    try validateScope(live)
                    if live.context == context {
                        let assessment = critique(summary, in: live)
                        if assessment.accepted {
                            outcome = summary
                            if !options.execute { return .preview }
                            memory.verified()
                            return .done
                        }
                        outcome = assessment.suggestedAction ?? "Completion claim lacks current evidence"
                    } else {
                        outcome = "Completion claim lacks current evidence"
                    }
                    if memory.stuck || !options.execute { return .unresolved }
                    memory.flagStuck()
                    before = live
                    continue
                }
                if turn.action == .done {
                    outcome = turn.detail ?? "No verified completion or safe action"
                    return memory.stuck ? .noProgress : .unresolved
                }
                guard options.execute else { outcome = "Preview only"; return .preview }
                let destination = before.destination(for: turn.action)
                guard !memory.stuck || !memory.repeats(turn.action, pid: context.appPID, window: context.windowID,
                                                       point: destination) else {
                    outcome = "Repeated ineffective action suppressed"
                    return .noProgress
                }
                let intent = turn.intent(in: before.snapshot)
                await options.onPhase?("acting")
                await options.onStatus?(intent)
                try check()
                var answer: String?
                if case let .ask(id, question) = turn.action {
                    guard let ask = options.onQuestion else {
                        outcome = "Value required. " + question
                        return .unresolved
                    }
                    let target = try before.targetForQuestion(id)
                    let token = memory.ask(question, about: target, epoch: stepLease.epoch)
                    let response = try await revocable(stepLease) {
                        await withTaskGroup(of: String?.self) { group in
                            group.addTask { await ask(question) }
                            group.addTask { try? await Task.sleep(for: .seconds(30)); return nil }
                            defer { group.cancelAll() }
                            return await group.next() ?? nil
                        }
                    }
                    guard let response, let value = memory.redeem(token, answer: response,
                        live: try before.targetForQuestion(id), epoch: input.sessionEpoch) else {
                        memory.dismissQuestion()
                        outcome = "Expired or invalid answer"
                        return .unresolved
                    }
                    if target.value == value {
                        outcome = "Requested value already present"
                        if turn.model == nil { memory.advanceLocal() }
                        if !planning && memory.subgoal.isEmpty { return .done }
                        await before.close()
                        before = try await observe()
                        next = before
                        continue
                    }
                    answer = value
                } else if let approve = options.onApproval, !turn.action.isWait {
                    guard try await revocable(stepLease, { await approve(intent) }) else {
                        outcome = "Declined"
                        return .unresolved
                    }
                }
                if let destination { await uncover(destination) }
                try check()
                if !turn.action.isWait && options.cursorSpeed != .instant {
                    if let destination { await input.previewIntent(at: destination, under: stepLease) }
                    try await Task.sleep(for: .seconds(options.cursorSpeed.glideDuration))
                    try check()
                }
                if case .open = turn.action, pinned != nil {
                    throw InputGuardBlocked(reason: "App activation is outside the pinned window.")
                }
                let dispatchStart = MachClock.nowNanos()
                sent = try await input.withLease(stepLease) {
                    if let decision = turn.decision {
                        return try await router.execute(decision, using: input, expectedContext: context)
                    }
                    return try await observed.dispatch(turn.action, input: input, answer: answer,
                                                       overlay: options.overlay, session: options.session)
                }
                try check()
                guard sent else { outcome = "Input refused"; return .noProgress }
                let waiting = MachClock.nowNanos()
                let event: Bool
                switch turn.action {
                case .wait, .card, .arrow, .circle, .highlight, .recolor, .clearOverlay, .screenshot:
                    event = true
                default:
                    event = try await before.waitForChange(after: input.lastDispatchNs ?? dispatchStart, timeoutMs: 800)
                }
                if case .wait = turn.action { waitMs = MachClock.elapsedMs(since: dispatchStart) }
                else { waitMs = MachClock.elapsedMs(since: waiting) }
                await before.close()
                let after = try await observe()
                next = after
                try check()
                let proof = PostActionVerification(before: before, after: after, action: turn.action, event: event)
                verification = proof
                outcome = proof.verifiedOutcome
                if case let .ask(id, _) = turn.action, let answer {
                    guard let old = before.snapshot.element(id), let new = after.snapshot.element(id),
                          before.context == after.context, old.frame == new.frame, old.label == new.label,
                          old.role == new.role, let value = new.value,
                          value == answer || (Double(value) != nil && Double(value) == Double(answer)) else {
                        outcome = "Value change unconfirmed. Automatic retry suppressed."
                        return .unresolved
                    }
                    outcome = "Control value verified"
                }
                memory.observe(turn.action, pid: context.appPID, window: context.windowID, verification: proof, point: destination)
                // Do not type the next clause into the old app after a failed
                // launch, or continue a script across an unexpected dialog.
                if proof.activationConfirmed == false {
                    memory.flagStuck()
                }
                if proof.modalAppeared && turn.model == nil && memory.plan.contains(where: { $0.status == "pending" }) {
                    if options.localOnly { return .unresolved }
                    planning = true
                }
                if turn.model == nil && !memory.stuck { memory.advanceLocal() }
                if !planning && !memory.stuck && memory.subgoal.isEmpty { return .dispatched }
                if memory.stuck && options.localOnly { return .noProgress }
                if !memory.stuck, let nextAction = turn.tail.first,
                   PipelinedBatchPolicy.shouldContinueBatch(after: turn.action, with: nextAction,
                                                            before: before.snapshot, after: after.snapshot,
                                                            leaseValid: input.valid(stepLease)) {
                    pending = Turn(action: nextAction, tier: turn.tier, model: turn.model, reason: turn.reason,
                                   tail: Array(turn.tail.dropFirst()))
                }
                before = after
            } catch where !input.valid(stepLease) && !input.aborted && !Task.isCancelled {
                let uncertain = input.everDispatched(stepLease)
                sent = uncertain
                outcome = uncertain ? "Interrupted during dispatch. Review required." : "Discarded stale proposal"
                guard let refreshed = try await reconcile(observed, dispatched: uncertain),
                      let replacement = proposal else { return .unresolved }
                before = refreshed
                lease = replacement
                retry = true
            } catch let blocked as InputGuardBlocked
                where !sent && !input.everDispatched(stepLease) && !input.aborted && !options.localOnly
                    && blocked.occludingPID == context.appPID && !memory.stuck {
                // The active app opened a sheet, popover, or resized its own window during inference.
                // Re-observe the updated window so the planner can problem-solve instead of aborting.
                outcome = "Window updated inside \(context.appName); re-observing"
                memory.flagStuck()
                await before.close()
                before = try await observe()
                next = before
            } catch DesktopStateEngine.Failure.staleWindow
                where !sent && !input.everDispatched(stepLease) && !input.aborted && !options.localOnly {
                // Replan a changed control or newly opened window in the same app.
                // A different application, pinned window violation, or takeover still stops.
                let current = try DesktopStateEngine.frontmostOrDesktop()
                let sameApp = current.appPID == context.appPID && (pinned == nil || current.windowID == context.windowID)
                guard sameApp else {
                    outcome = "Destination changed"
                    throw DesktopStateEngine.Failure.staleWindow
                }
                outcome = "Window updated inside \(context.appName); re-observing"
                if memory.ledger.last?.outcome.hasPrefix("Window updated inside") == true {
                    memory.flagStuck()
                }
                await before.close()
                before = try await observe()
                next = before
            } catch {
                sent = sent || input.everDispatched(stepLease)
                outcome = input.aborted || error is CancellationError ? "Cancelled" : error.localizedDescription
                throw error
            }
        }
        return .maxSteps
    }

    private func propose(_ observed: GoalObservation) async throws -> Turn {
        if let next = pending {
            pending = nil
            return next
        }
        let start = MachClock.nowNanos()
        let snapshot = observed.snapshot
        var reason = memory.stuck ? "Recovery after ineffective or repeated actions" : nil
        if reason == nil && memory.ledger.isEmpty {
            reason = PlanningPolicy.initialReason(goal: memory.objective, apps: snapshot.runningApps)
        }
        if !planning && (reason == nil || options.localOnly) {
            if var local = try await localTurn(observed) {
                local.latencyMs = MachClock.elapsedMs(since: start)
                return local
            }
        }
        guard !options.localOnly else {
            return Turn(action: .done, tier: "unresolved", latencyMs: MachClock.elapsedMs(since: start),
                        detail: "No confident local action")
        }
        let available = snapshot.elements.filter { !$0.menu }.count
        let newWindow = !snapshots.dropLast().contains { $0.pid == snapshot.pid && $0.windowID == snapshot.windowID }
        if reason == nil, memory.ledger.last?.verification?.applicationChanged == true {
            reason = "New application phase"
        }
        if reason == nil, (newWindow && available >= 42) || (available < 2 && snapshot.ocr.count < 3) || snapshot.modal {
            reason = "Dense, modal or unfamiliar interface"
        }
        let model = PlanningPolicy.model(escalate: options.thinkingEscalation, thinking: options.thinking,
                                         stuck: memory.stuck, reason: reason)
        planning = true
        requesting = (model, reason)
        try check()
        let status = memory.stuck ? "Replanning…" : (model.thinkingEnabled ? "Planning…" : "Checking progress…")
        input.showIntent(status, under: proposal)
        await options.onPhase?("thinking")
        await options.onStatus?(status)
        try check()
        let context = StructuredDesktopContext(objective: memory.objective, application: snapshot.appName,
            window: snapshot.windowTitle, observationId: UUID().uuidString, visibleElements: observed.plannerElements)
        let json = try memory.stateJSON(snapshot: snapshot, reason: reason ?? "Next step")
        let sessionJSON = options.session?.promptContextJSON()
        let reply: DeepSeekCloudBrain.Reply
        do {
            reply = try await DeepSeekCloudBrain().plan(prompt: memory.objective, context: context, crop: observed.crop,
                model: model, stateJSON: json, sessionJSON: sessionJSON,
                customInstructions: options.customInstructions)
        } catch {
            try check()
            // Retry once on transient formatting/stream slips before surfacing an error.
            let msg = error.localizedDescription
            guard msg.contains("invalid action") || msg.contains("malformed") else { throw error }
            reply = try await DeepSeekCloudBrain().plan(prompt: memory.objective, context: context, crop: observed.crop,
                model: .thinking, stateJSON: json, sessionJSON: sessionJSON,
                customInstructions: options.customInstructions)
        }
        try check()
        guard try DesktopStateEngine.frontmostOrDesktop() == observed.context else {
            throw DesktopStateEngine.Failure.staleWindow
        }
        let directives = reply.actions.prefix { action in
            switch action { case .note, .plan: true; default: false }
        }
        let actions = PipelinedBatchPolicy.selectBatch(Array(reply.actions.dropFirst(directives.count)))
        let rawFirst = actions.first ?? directives.last ?? .done
        let mapped: DesktopAction
        if case let .element(id) = rawFirst, observed.snapshot.element(id) == nil,
           let ocrItem = observed.snapshot.ocr.first(where: { $0.id == id }) {
            mapped = .click(Int(ocrItem.frame.midX.rounded()), Int(ocrItem.frame.midY.rounded()))
        } else {
            mapped = try observed.mapPixels(rawFirst)
        }
        let mappedTail = try actions.dropFirst().map { try observed.mapPixels($0) }
        return Turn(action: mapped, tier: model.thinkingEnabled ? "deep" : "cloud", model: model,
                    reason: reason, directives: Array(directives), tail: mappedTail,
                    latencyMs: MachClock.elapsedMs(since: start), ttftMs: reply.ttftMs, totalMs: reply.totalMs,
                    metadataOnly: actions.isEmpty && !directives.isEmpty)
    }

    private func localTurn(_ observed: GoalObservation) async throws -> Turn? {
        let prompt = memory.subgoal
        let lower = prompt.lowercased()
        let context = observed.context
        // Explicit protocol input uses the exact same validation and image
        // coordinate conversion as a planner reply. DONE is a claim, not input.
        if let command = prompt.split(separator: " ").first,
           ["C", "DC", "RC", "DRAG", "E", "T", "K", "S", "OPEN", "WAIT", "NOTE", "PLAN", "ASK"].contains(command) {
            let parsed = try DesktopAction.parse(prompt)
            switch parsed {
            case .note, .plan: return Turn(action: parsed, tier: "memory", directives: [parsed], metadataOnly: true)
            default: break
            }
            let table = StructuredDesktopContext(objective: prompt, application: context.appName, window: context.title,
                observationId: UUID().uuidString, visibleElements: observed.plannerElements)
            let pixels = try DeepSeekCloudBrain.resolveModelAction(parsed, context: table, imageRect: observed.crop.pixelRect)
            return Turn(action: try observed.mapPixels(pixels), tier: "command")
        }
        let compound = [" and ", " followed by ", " until ", " if ", " unless "].contains(where: lower.contains)
        if !compound, let prefix = ["open ", "launch ", "switch to "].first(where: lower.hasPrefix) {
            let name = String(prompt.dropFirst(prefix.count)).trimmingCharacters(in: CharacterSet(charactersIn: " \""))
            if await NativeInputController.installedApp(named: name) { return Turn(action: .open(name), tier: "application") }
            if prefix != "open " { return nil }
        }
        if let action = AdaptiveRouter.shortcut(for: prompt) { return Turn(action: action, tier: "shortcut") }
        if let action = PlanningPolicy.localQuestion(prompt, in: observed.snapshot) {
            return Turn(action: action, tier: "accessibility")
        }
        if let text = try GoalPlan.literalText(prompt) { return Turn(action: .type(text), tier: "shortcut") }
        guard !compound, !lower.hasPrefix("type ") else { return nil }
        if !observed.snapshot.openMenuItems.isEmpty || lower.hasPrefix("open menu ") {
            let query = ["open menu ", "choose ", "click ", "select "].first(where: lower.hasPrefix)
                .map { String(prompt.dropFirst($0.count)) } ?? prompt
            let targets = observed.snapshot.elements.filter { $0.menu && $0.label.caseInsensitiveCompare(query) == .orderedSame }
            if let target = targets.first, targets.count == 1 { return Turn(action: .element(target.id), tier: "accessibility") }
        }
        guard context.windowID != 0 else { return nil }
        let decision = try await router.decide(prompt: prompt, localOnly: true, thinking: false, shareScreen: false,
            pushDashboard: false, holoMode: options.mode, pushPipeline: false,
            turn: GoalTurn(observation: observed, compound: compound))
        guard decision.tier != .unresolved else { return nil }
        // Rebind AX targets to this observation's stable live handles. This
        // also covers controls unsupported by the legacy flat AX resolver.
        if let rect = decision.targetFrame, let role = decision.targetRole, role.hasPrefix("AX"),
           let item = observed.snapshot.elements.first(where: { $0.frame == rect && $0.role == role && !$0.menu }) {
            return Turn(action: .element(item.id), tier: decision.tier.rawValue)
        }
        return Turn(action: decision.action, tier: decision.tier.rawValue, decision: decision)
    }

    private func critique(_ summary: String, in observed: GoalObservation) -> CritiqueAssessment {
        let s = observed.snapshot
        let frameNums = "\(Int(s.windowFrame.minX.rounded())) \(Int(s.windowFrame.minY.rounded())) \(Int(s.windowFrame.width.rounded())) \(Int(s.windowFrame.height.rounded()))"
        let overlayInfo = options.session?.activeOverlayIDs ?? []
        let extra = s.readouts + s.visibleWindows + [frameNums] + overlayInfo + ((try? observed.verificationWords()) ?? [])
        let evidence = CritiqueEvidence(snapshot: s, ledger: memory.ledger, extraWords: extra)
        return SelfCritiqueVerifier.assess(claim: summary, evidence: evidence)
    }

    private func report(_ stop: GoalStop, error: String? = nil) throws {
        if options.pushDashboard || options.pushPipeline {
            let client = DashboardClient.shared
            let sent = memory.ledger.filter(\.executed).count
            client.postSync(path: "/api/log", payload: ["agent": "mach-agent", "kind": "info",
                "title": "Goal · " + stop.rawValue, "message": "\(memory.ledger.count) steps, \(sent) dispatched"])
            if options.pushPipeline, let last = memory.ledger.last {
                let id = last.model == nil ? RouteTier(rawValue: last.tier)?.dashboardID :
                    (last.thinking ? "cloud-complex" : "cloud-simple")
                if let id { client.recordPipelineStage(id: id, measuredMs: last.latencyMs, note: "Goal routing") }
            }
        }
        guard let url = options.reportURL else { return }
        struct Report: Encodable {
            let status: GoalStop
            let error: String?
            let elapsedMs: Double
            let observations: [UniversalAppObserver.Snapshot]
            let memory: AgentSessionMemory
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(Report(status: stop, error: error, elapsedMs: MachClock.elapsedMs(since: started),
                                             observations: snapshots, memory: memory))
        // Reports may include window contents. Use a private sibling and an
        // atomic rename, without following an existing destination symlink.
        var path = Array((url.path + ".XXXXXX").utf8CString)
        let fd = mkstemp(&path)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { unlink(path) }
        try file.write(contentsOf: data)
        try file.close()
        guard rename(path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
