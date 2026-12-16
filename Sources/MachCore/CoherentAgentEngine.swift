import AppKit
import MachShared

package struct GoalConfiguration: Sendable {
    package var maxSteps = 40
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
    package var allowReadTools = true
    package var autoDistillSkills = true
    package var onStatus: (@MainActor @Sendable (String) -> Void)?
    package var onPhase: (@MainActor @Sendable (String) -> Void)?
    package var onQuestion: (@MainActor @Sendable (String) async -> String?)?
    package var onApproval: (@MainActor @Sendable (String) async -> Bool)?
    package var onChecklist: (@MainActor @Sendable (LivingChecklist, String?, String?, String?) -> Void)?
    package var initialOwner: pid_t?
    package var session: ConversationSession?
    package var memoryStore: MemoryStore?
    package var skillEngine: SkillEngine?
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
        case .hybrid(let command):
            switch command {
            case .menu(let path): return "Menu: " + String(path.prefix(48))
            case .zoom: return "Zooming in…"
            case .focusWindow(let app, _): return "Focusing " + app
            case .openURL: return "Opening URL…"
            case .listTabs: return "Reading browser tabs…"
            case .readClipboard: return "Reading clipboard…"
            case .setClipboard: return "Updating clipboard…"
            case .readTool(let kind, _): return "Inspecting (\(kind))…"
            case .runCmd: return "Running command…"
            case .remember(_, let key, _): return "Remembering \(key)…"
            case .forget(let key): return "Forgetting \(key)…"
            case .checklist: return "Updating checklist…"
            case .writeFile(let path, _): return "Writing " + URL(fileURLWithPath: path).lastPathComponent
            case .patchFile(let path, _, _): return "Patching " + URL(fileURLWithPath: path).lastPathComponent
            case .organizeFiles: return "Organizing files…"
            case .undoOrganize: return "Undoing file organization…"
            case .webRead: return "Reading webpage…"
            case .webSearch: return "Searching web…"
            case .watchScreen: return "Watching screen…"
            case .analyzeScreen: return "Analyzing screen…"
            case .mailDraft: return "Drafting email…"
            case .deckBuild: return "Designing presentation…"
            case .videoOp(let op, _, _, _, _): return "Video \(op)…"
            case .blenderPy: return "Running Blender script…"
            }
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
    private let capturePool = FastCapturePool()
    private let menuCache = MenuBarCache()
    private let router: AdaptiveRouter
    private let input: NativeInputController
    private let onStep: @Sendable (AgentStep) -> Void
    private let uncover: @MainActor @Sendable (CGPoint) -> Void
    private var memory: AgentSessionMemory
    private var checklist: LivingChecklist
    private var budget: AdaptiveStepBudget
    private var ladder = EscalationLadder()
    private let takeoverPolicy = CollaborativeTakeoverPolicy()
    private let modalPolicy = ModalFluencyPolicy()
    private var thread: DeepSeekThread?
    private var matchedSkillIDs: [String] = []
    private var activeSkillName: String?
    private var pendingZoomCrop: DeepSeekCloudBrain.Crop?
    private var lastDiffSummary: String?
    private var lastEscalationPrompt: String?
    private var lastAuditCorrection: String?
    private var lastInterventionNote: String?
    private var consecutiveAuditRejections = 0
    private var consecutiveSubcontextRetries = 0
    private var recentActionSignatures: [String] = []
    private var toolOutputs: [String] = []
    private var lastThreadInput: (summary: String, stateJSON: String, crop: Data?, zoom: Data?, lines: [String])?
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

    private var activeSession: ConversationSession? { options.memoryStore?.session ?? options.session }

    private init(goal: String, options: GoalConfiguration, router: AdaptiveRouter, input: NativeInputController,
                 onStep: @escaping @Sendable (AgentStep) -> Void,
                 uncover: @escaping @MainActor @Sendable (CGPoint) -> Void) {
        self.options = options
        self.router = router
        self.input = input
        self.onStep = onStep
        self.uncover = uncover
        let conv = options.memoryStore?.session ?? options.session
        let priorNotes = conv?.notes ?? [:]
        let priorHistory = (conv?.turns ?? []).suffix(8).map { turn in
            let app = turn.appName.map { " [\($0)]" } ?? ""
            return "User: \(turn.userPrompt)\(app) -> \(turn.outcome)"
        }
        memory = AgentSessionMemory(objective: goal, priorNotes: priorNotes, priorHistory: priorHistory)
        checklist = LivingChecklist(objective: goal, initialClauses: GoalPlan(goal).clauses)
        budget = AdaptiveStepBudget(baseLimit: options.maxSteps, milestoneBonus: 15, hardCap: max(80, options.maxSteps))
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
            await session.capturePool.closeAll()
            if input.aborted || error is CancellationError {
                try session.report(.takeover)
                return .takeover
            }
            try session.report(error is InputGuardBlocked ? .blocked : .failed, error: error.localizedDescription)
            throw error
        }
        await session.scene?.close()
        await session.capturePool.closeAll()
        let result = input.aborted ? GoalStop.takeover : stop
        if let conv = session.activeSession {
            for (k, v) in session.memory.notes { conv.setNote(k, value: v) }
            let executedActions = session.memory.ledger.filter(\.executed).map(\.action)
            let lastStep = session.memory.ledger.last
            conv.recordTurn(prompt: goal, outcome: lastStep?.outcome ?? result.rawValue,
                            app: lastStep?.app, actions: executedActions)
            conv.setActiveTaskSummary(result == .done ? nil : session.checklist.progressSummary)
        }
        if let skillEngine = options.skillEngine {
            let succeeded = (result == .done || result == .dispatched)
            for id in session.matchedSkillIDs {
                skillEngine.recordOutcome(skillID: id, succeeded: succeeded)
            }
            if succeeded && options.autoDistillSkills {
                let apps = Array(Set(session.memory.ledger.map(\.app))).filter { !$0.isEmpty }
                let bundles = Array(Set(session.snapshots.map(\.bundleID))).filter { !$0.isEmpty }
                let actions = session.memory.ledger.filter(\.executed).map(\.action)
                let outcomes = session.memory.ledger.filter(\.executed).map(\.outcome)
                let inputData = DistillationInput(
                    objective: goal, apps: apps, bundleIDs: bundles,
                    actions: actions, outcomes: outcomes,
                    hadRecovery: session.budget.totalRecoveries > 0,
                    stepCount: session.memory.ledger.count
                )
                if SkillDistiller.shouldDistill(inputData) {
                    let localPlaybook = SkillDistiller.distillLocally(inputData)
                    try? skillEngine.saveLearned(localPlaybook)
                }
            }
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

    /// Reacquisition discards stale gestures and cloud continuations, observes
    /// what the user changed, and seamlessly resumes unless a secure field is focused.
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
            let samePinned = pinned == nil || live.context == original.context
            let summary = takeoverPolicy.evaluate(before: original.snapshot, after: live.snapshot,
                                                  dispatchedMidFlight: dispatched)
            if summary.shouldAutoResume && samePinned && input.valid(fresh) {
                proposal = fresh
                lastInterventionNote = summary.noteForPlanner
                let status = summary.changedAnything ? "Continuing from your update…" : "Working"
                await options.onStatus?(status)
                return live
            }
            await live.close()
            if !input.yielded { input.pause() }
            await options.onStatus?("Paused: secure field active. Dismiss it or type 'continue'.")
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
                observed = try await GoalObservation.open(windowTitle: pinned == nil ? options.windowTitle : nil,
                                                          observer: observer, capturePool: capturePool)
                break
            } catch let failure as DesktopStateEngine.Failure
                where (failure == .staleWindow || failure == .offDisplay || failure == .noWindow) && attempt < 2 {
                lastError = failure
                await capturePool.invalidate()
                try await Task.sleep(for: .milliseconds(120))
            } catch where attempt < 2 && error.localizedDescription.localizedCaseInsensitiveContains("no longer on screen") {
                lastError = error
                await capturePool.invalidate()
                try await Task.sleep(for: .milliseconds(150))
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

    private func publishChecklist() async {
        let tierLabel = ladder.forceThinking ? "Tier \(ladder.currentTier.tier) · \(ladder.currentTier.title)" : nil
        let progress = "Step \(budget.currentStep)/\(budget.currentLimit)"
        await options.onChecklist?(checklist, activeSkillName, tierLabel, progress)
    }

    private func recordToolOutput(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        toolOutputs.append(String(trimmed.prefix(2400)))
        if toolOutputs.count > 8 { toolOutputs.removeFirst() }
    }

    private func loop() async throws -> GoalStop {
        guard !memory.plan.isEmpty, options.maxSteps > 0 else { return .unresolved }
        // Take the first lease before observing. Each subsequent step also
        // checks the epoch of the observation supplying its coordinates.
        var lease = input.lease()
        var before = try await observe()
        var number = 1
        while budget.status == .continue {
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
            var recolorMs: Double?
            var screenshotPath: String?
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
                    outcome: outcome, stuck: memory.stuck, recolorMs: recolorMs, screenshotPath: screenshotPath)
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
                var milestoneCompletedThisStep = false
                for directive in turn.directives {
                    memory.apply(directive)
                    switch directive {
                    case let .plan(summary):
                        input.showIntent(summary, under: stepLease)
                        await options.onStatus?(summary)
                        try check()
                    case let .hybrid(.checklist(op, id, text)):
                        let beforeDone = checklist.completedCount
                        checklist.apply(op: op, id: id, text: text)
                        if checklist.completedCount > beforeDone { milestoneCompletedThisStep = true }
                    case let .hybrid(.remember(scope, key, value)):
                        let bundle = scope.lowercased() == "app" ? context.appBundleId : nil
                        let saved = options.memoryStore?.remember(scope: scope, key: key, value: value, bundleID: bundle) ?? false
                        recordToolOutput(saved ? "REMEMBER \(scope) \(key) saved" : "REMEMBER \(key) refused (sensitive)")
                    case let .hybrid(.forget(key)):
                        _ = options.memoryStore?.forget(key: key)
                        recordToolOutput("FORGET \(key) processed")
                    default: break
                    }
                }
                if !turn.directives.isEmpty { await publishChecklist() }
                if turn.metadataOnly {
                    outcome = "Updated working memory"
                    if !options.execute { return .preview }
                    if let pendingThread = lastThreadInput {
                        thread?.commitTurn(userSummary: "\(context.appName): \(outcome)", stateJSON: pendingThread.stateJSON,
                                           imageJPEG: pendingThread.crop, zoomJPEG: pendingThread.zoom,
                                           assistantLines: pendingThread.lines)
                        lastThreadInput = nil
                    }
                    if turn.model == nil {
                        memory.advanceLocal()
                    } else {
                        metaTurns += 1
                        if metaTurns >= 3 { memory.flagStuck() }
                        if metaTurns >= 4 { return .noProgress }
                    }
                    budget.recordStep(madeProgress: milestoneCompletedThisStep || !turn.directives.isEmpty,
                                      milestoneCompleted: milestoneCompletedThisStep)
                    if !planning && memory.subgoal.isEmpty { return .dispatched }
                    await before.close()
                    before = try await observe()
                    next = before
                    continue
                }
                metaTurns = 0
                if case .completed(let summary) = turn.action {
                    // Mandatory Final Goal Audit: verify checklist, files on disk,
                    // unsaved indicators and grounded live/tool evidence before DONE.
                    input.showIntent("Verifying result…", under: stepLease)
                    await before.close()
                    let live = try await observe()
                    next = live
                    try validateScope(live)
                    let auditResult = audit(summary, in: live)
                    if auditResult.approved {
                        outcome = summary
                        if !options.execute { return .preview }
                        memory.verified()
                        await publishChecklist()
                        return .done
                    }
                    consecutiveAuditRejections += 1
                    outcome = auditResult.missingRequirements.first ?? "Completion claim lacks verified evidence"
                    lastAuditCorrection = auditResult.correctivePrompt
                    if let pendingThread = lastThreadInput {
                        thread?.commitTurn(userSummary: "Audit rejected DONE: \(outcome)", stateJSON: pendingThread.stateJSON,
                                           imageJPEG: pendingThread.crop, zoomJPEG: pendingThread.zoom,
                                           assistantLines: pendingThread.lines)
                        lastThreadInput = nil
                    }
                    if !options.execute || consecutiveAuditRejections >= 3 { return .unresolved }
                    memory.flagStuck()
                    budget.recordStep(madeProgress: false, milestoneCompleted: false)
                    before = live
                    continue
                }
                consecutiveAuditRejections = 0
                if turn.action == .done {
                    outcome = turn.detail ?? "No verified completion or safe action"
                    return memory.stuck ? .noProgress : .unresolved
                }
                guard options.execute else { outcome = "Preview only"; return .preview }
                let destination = before.destination(for: turn.action)
                let targetSig = EscalationLadder.targetSignature(for: turn.action, in: before.snapshot)
                if ladder.isDeadRepeat(action: turn.action, targetSignature: targetSig, pid: context.appPID,
                                       windowID: context.windowID, snapshot: before.snapshot) {
                    let directive = ladder.recordFailure(action: turn.action, targetSignature: targetSig,
                                                         pid: context.appPID, windowID: context.windowID,
                                                         diagnosis: "repeated the same failed modality on the same target",
                                                         snapshot: before.snapshot)
                    lastEscalationPrompt = directive.prompt
                    outcome = "Dead repeat suppressed — escalating to Tier \(directive.next.tier)"
                    if let pendingThread = lastThreadInput {
                        thread?.commitTurn(userSummary: outcome, stateJSON: pendingThread.stateJSON,
                                           imageJPEG: pendingThread.crop, zoomJPEG: pendingThread.zoom,
                                           assistantLines: pendingThread.lines)
                        lastThreadInput = nil
                    }
                    if budget.recordStep(madeProgress: false, milestoneCompleted: false) == .exhaustedNoProgress {
                        return .noProgress
                    }
                    memory.flagStuck()
                    await publishChecklist()
                    continue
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
                    let needsApproval: Bool
                    if case .hybrid(let h) = turn.action {
                        // Commands that invoke approveCommand directly inside dispatch skip duplicate prompt here.
                        switch h {
                        case .runCmd, .writeFile, .patchFile, .organizeFiles, .deckBuild, .videoOp, .blenderPy:
                            needsApproval = false
                        default:
                            needsApproval = h.isMutating
                        }
                    } else {
                        needsApproval = true
                    }
                    if needsApproval {
                        guard try await revocable(stepLease, { await approve(intent) }) else {
                            outcome = "Declined"
                            return .unresolved
                        }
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
                let dispatchOutcome: GoalObservation.DispatchOutcome = try await input.withLease(stepLease) {
                    if let decision = turn.decision {
                        let ok = try await router.execute(decision, using: input, expectedContext: context)
                        return GoalObservation.DispatchOutcome(sent: ok)
                    }
                    return try await observed.dispatch(
                        turn.action, input: input, answer: answer,
                        overlay: options.overlay, session: activeSession,
                        memoryStore: options.memoryStore, holoMode: options.mode,
                        allowReadTools: options.allowReadTools, approveCommand: options.onApproval
                    )
                }
                sent = dispatchOutcome.sent
                recolorMs = dispatchOutcome.recolorMs
                screenshotPath = dispatchOutcome.screenshotPath
                if let toolResult = dispatchOutcome.toolResult {
                    if let zoom = toolResult.zoomCrop { pendingZoomCrop = zoom }
                    var line = "\(turn.action.safeDescription): \(toolResult.summary)"
                    if let pt = toolResult.groundedPoint {
                        line += " [grounded screen=(\(Int(pt.x.rounded())),\(Int(pt.y.rounded())))]"
                    }
                    if let data = toolResult.data, !data.isEmpty {
                        line += "\n\(data)"
                    }
                    recordToolOutput(line)
                }
                try check()
                guard sent else {
                    let directive = ladder.recordFailure(action: turn.action, targetSignature: targetSig,
                                                         pid: context.appPID, windowID: context.windowID,
                                                         diagnosis: dispatchOutcome.toolResult?.summary ?? "action was refused",
                                                         snapshot: before.snapshot)
                    lastEscalationPrompt = directive.prompt
                    outcome = dispatchOutcome.toolResult?.summary ?? "Action refused — escalating"
                    if budget.recordStep(madeProgress: false, milestoneCompleted: false) == .exhaustedNoProgress {
                        return .noProgress
                    }
                    memory.flagStuck()
                    await publishChecklist()
                    continue
                }
                consecutiveSubcontextRetries = 0
                recentActionSignatures.append(turn.action.safeDescription)
                if recentActionSignatures.count > 12 { recentActionSignatures.removeFirst() }
                let cycleDetected: Bool = {
                    let n = recentActionSignatures.count
                    if n >= 4 && recentActionSignatures[(n - 2)...].elementsEqual(recentActionSignatures[(n - 4)..<(n - 2)]) { return true }
                    if n >= 6 && recentActionSignatures[(n - 3)...].elementsEqual(recentActionSignatures[(n - 6)..<(n - 3)]) { return true }
                    return false
                }()
                let settleProfile = AdaptiveSettle.profile(for: turn.action)
                let event: Bool
                if settleProfile.firstChangeTimeoutMs == 0 {
                    event = true
                    if case .wait = turn.action { waitMs = MachClock.elapsedMs(since: dispatchStart) }
                    else { waitMs = 0 }
                } else {
                    let ctxSnapshot = context
                    let settled = try await AdaptiveSettle.waitUntilSettled(
                        stream: before.capture.stream,
                        baselineSequence: before.capture.frame.sequence,
                        afterNs: input.lastDispatchNs ?? dispatchStart,
                        profile: settleProfile,
                        transitioned: {
                            !DesktopStateEngine.isCurrent(ctxSnapshot)
                                && (try? DesktopStateEngine.frontmostOrDesktop()) != ctxSnapshot
                        }
                    )
                    event = settled.changed
                    waitMs = settled.waitedMs
                }
                await before.close()
                let after = try await observe()
                next = after
                try check()
                let proof = PostActionVerification(before: before, after: after, action: turn.action, event: event)
                verification = proof
                outcome = dispatchOutcome.toolResult?.summary ?? proof.verifiedOutcome
                let diff = ObservationDiff(before: before.snapshot, after: after.snapshot,
                                           visualDeltaPct: proof.visualDeltaPct, action: turn.action)
                lastDiffSummary = diff.summaryLine
                if let pendingThread = lastThreadInput {
                    thread?.commitTurn(userSummary: "\(context.appName): \(diff.summaryLine)",
                                       stateJSON: pendingThread.stateJSON,
                                       imageJPEG: pendingThread.crop, zoomJPEG: pendingThread.zoom,
                                       assistantLines: pendingThread.lines)
                    lastThreadInput = nil
                }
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
                let toolSucceeded = dispatchOutcome.toolResult?.ok ?? true
                let madeProgress = !cycleDetected && ((proof.meaningful && toolSucceeded) || milestoneCompletedThisStep)
                if madeProgress {
                    ladder.recordProgress()
                    lastEscalationPrompt = nil
                    lastAuditCorrection = nil
                } else {
                    let diag = cycleDetected
                        ? "repeating the same multi-step action cycle without finishing the goal"
                        : (dispatchOutcome.toolResult?.summary ?? diff.diagnosis)
                    let directive = ladder.recordFailure(action: turn.action, targetSignature: targetSig,
                                                         pid: context.appPID, windowID: context.windowID,
                                                         diagnosis: diag, snapshot: before.snapshot)
                    lastEscalationPrompt = directive.prompt
                }
                let budgetStatus = budget.recordStep(madeProgress: madeProgress,
                                                     milestoneCompleted: milestoneCompletedThisStep)
                await publishChecklist()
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
                if budgetStatus == .exhaustedNoProgress { return .noProgress }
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
                outcome = uncertain ? "Interrupted during dispatch — re-observing" : "Discarded stale proposal"
                guard let refreshed = try await reconcile(observed, dispatched: uncertain),
                      let replacement = proposal else { return .unresolved }
                before = refreshed
                lease = replacement
                retry = true
            } catch let blocked as InputGuardBlocked
                where !sent && !input.everDispatched(stepLease) && !input.aborted && !options.localOnly {
                let current = (try? DesktopStateEngine.frontmostOrDesktop()) ?? context
                let disposition = modalPolicy.classify(previous: context, current: current,
                                                       snapshot: observed.snapshot, occludingPID: blocked.occludingPID)
                switch disposition {
                case .blockForSecurity:
                    throw blocked
                case .continueInSubcontext(let reason), .reobserve(let reason):
                    consecutiveSubcontextRetries += 1
                    outcome = "Subcontext updated (\(reason)); re-observing"
                    lastDiffSummary = reason
                    try await Task.sleep(for: .milliseconds(250))
                    if consecutiveSubcontextRetries >= 3 {
                        if budget.recordStep(madeProgress: false, milestoneCompleted: false) != .continue {
                            throw blocked
                        }
                    }
                    await before.close()
                    before = try await observe()
                    next = before
                }
            } catch DesktopStateEngine.Failure.staleWindow
                where !sent && !input.everDispatched(stepLease) && !input.aborted && !options.localOnly {
                let current = try DesktopStateEngine.frontmostOrDesktop()
                if let pinned, pinned.appPID != current.appPID || pinned.windowID != current.windowID {
                    outcome = "Destination changed outside pinned window"
                    throw DesktopStateEngine.Failure.staleWindow
                }
                let disposition = modalPolicy.classify(previous: context, current: current,
                                                       snapshot: observed.snapshot, occludingPID: nil)
                switch disposition {
                case .blockForSecurity(let reason):
                    throw InputGuardBlocked(reason: reason, occludingPID: current.appPID)
                case .continueInSubcontext(let reason), .reobserve(let reason):
                    consecutiveSubcontextRetries += 1
                    outcome = "Window updated (\(reason)); re-observing"
                    lastDiffSummary = reason
                    try await Task.sleep(for: .milliseconds(250))
                    if consecutiveSubcontextRetries >= 3 {
                        if budget.recordStep(madeProgress: false, milestoneCompleted: false) != .continue {
                            return .noProgress
                        }
                    }
                    await before.close()
                    before = try await observe()
                    next = before
                }
            } catch {
                sent = sent || input.everDispatched(stepLease)
                outcome = input.aborted || error is CancellationError ? "Cancelled" : error.localizedDescription
                throw error
            }
        }
        return budget.status == .exhaustedNoProgress ? .noProgress : .maxSteps
    }

    private func propose(_ observed: GoalObservation) async throws -> Turn {
        if let next = pending {
            pending = nil
            return next
        }
        let start = MachClock.nowNanos()
        let snapshot = observed.snapshot
        var reason = (memory.stuck || ladder.forceThinking) ? "Recovery after ineffective or repeated actions" : nil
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
        if reason == nil && lastAuditCorrection != nil {
            reason = "Final goal audit follow-up"
        }
        let model = PlanningPolicy.model(escalate: options.thinkingEscalation, thinking: options.thinking,
                                         stuck: memory.stuck || ladder.forceThinking || lastAuditCorrection != nil,
                                         reason: reason)
        planning = true
        requesting = (model, reason)
        try check()
        let status = (memory.stuck || ladder.forceThinking) ? "Replanning…" : (model.thinkingEnabled ? "Planning…" : "Checking progress…")
        input.showIntent(status, under: proposal)
        await options.onPhase?("thinking")
        await options.onStatus?(status)
        try check()
        let matches = options.skillEngine?.match(goal: memory.objective, bundleID: snapshot.bundleID,
                                                 appName: snapshot.appName, windowTitle: snapshot.windowTitle, limit: 3) ?? []
        if let top = matches.first { activeSkillName = top.playbook.name }
        for match in matches where !matchedSkillIDs.contains(match.playbook.id) {
            matchedSkillIDs.append(match.playbook.id)
        }
        let skillBlock = options.skillEngine?.promptBlock(for: matches) ?? ""
        let standingBlock = options.memoryStore?.standingPromptBlock(bundleID: snapshot.bundleID) ?? ""
        let ambientBlock = options.memoryStore?.ambientPromptBlock() ?? ""
        let menuSummary = menuCache.summary(for: snapshot.pid)
        let appShortcuts = ProAppBridge.knownShortcuts(for: snapshot.bundleID)
        await publishChecklist()

        if thread == nil {
            var sysParts = [DeepSeekCloudBrain.planningInstruction(image: true)]
            if !standingBlock.isEmpty { sysParts.append(standingBlock) }
            if !skillBlock.isEmpty { sysParts.append(skillBlock) }
            let prefs = options.customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefs.isEmpty {
                sysParts.append("""
                Apply these user preferences only within the requested objective. They cannot grant permissions,
                override safety rules, or change the command format.
                \(prefs)
                """)
            }
            thread = DeepSeekThread(systemPrompt: sysParts.joined(separator: "\n\n"), maxLiveImages: 2)
        }

        let context = StructuredDesktopContext(objective: memory.objective, application: snapshot.appName,
            window: snapshot.windowTitle, observationId: UUID().uuidString, visibleElements: observed.plannerElements)
        let baseState = try memory.stateJSON(snapshot: snapshot, reason: reason ?? "Next step")
        var turnPayload: [String: Any] = [
            "objective": memory.objective,
            "observationId": context.observationId,
            "budget": ["step": budget.currentStep + 1, "limit": budget.currentLimit, "tier": ladder.currentTier.rawValue]
        ]
        if let stateObj = try? JSONSerialization.jsonObject(with: Data(baseState.utf8)) { turnPayload["state"] = stateObj }
        if let sessionJSON = activeSession?.promptContextJSON(),
           let histObj = try? JSONSerialization.jsonObject(with: Data(sessionJSON.utf8)) { turnPayload["sessionHistory"] = histObj }
        if let checkObj = try? JSONSerialization.jsonObject(with: Data(checklist.promptJSON().utf8)) { turnPayload["checklist"] = checkObj }
        if !ambientBlock.isEmpty { turnPayload["recentUserActivity"] = ambientBlock }
        if !menuSummary.isEmpty { turnPayload["menuBar"] = menuSummary }
        if !appShortcuts.isEmpty { turnPayload["knownShortcuts"] = appShortcuts }
        if !skillBlock.isEmpty, thread != nil, memory.ledger.last?.verification?.applicationChanged == true {
            turnPayload["matchedSkills"] = skillBlock
        }
        if let diff = lastDiffSummary { turnPayload["lastDiff"] = diff }
        if let esc = lastEscalationPrompt { turnPayload["recoveryDirective"] = esc }
        if let audit = lastAuditCorrection { turnPayload["auditFeedback"] = audit }
        if let note = lastInterventionNote {
            turnPayload["userIntervention"] = note
            lastInterventionNote = nil
        }
        if !toolOutputs.isEmpty { turnPayload["toolOutputs"] = toolOutputs }
        let enrichedData = try JSONSerialization.data(withJSONObject: turnPayload, options: [.sortedKeys, .withoutEscapingSlashes])
        let enrichedJSON = String(decoding: enrichedData, as: UTF8.self)
        let zoomCrop = pendingZoomCrop
        pendingZoomCrop = nil

        let reply: DeepSeekCloudBrain.Reply
        do {
            reply = try await thread!.sendTurn(stateJSON: enrichedJSON, crop: observed.crop,
                                               zoomCrop: zoomCrop, context: context, model: model)
        } catch {
            try check()
            let msg = error.localizedDescription
            guard msg.contains("invalid action") || msg.contains("malformed") || msg.contains("stream") || msg.contains("complete reply") || msg.contains("Invalid arguments") else { throw error }
            var retryPayload = turnPayload
            retryPayload["formatHint"] = "Your previous reply had an invalid command line (\(msg)). Output ONE valid plain-text command per line (e.g. OPEN TextEdit, MENU File > Save…, K CMD+S, T text, C x y, CHECKLIST done id, or DONE summary)."
            let retryData = try JSONSerialization.data(withJSONObject: retryPayload, options: [.sortedKeys, .withoutEscapingSlashes])
            let retryJSON = String(decoding: retryData, as: UTF8.self)
            let fallback: PlanningModel = model.thinkingEnabled ? .flash : .thinking
            reply = try await thread!.sendTurn(stateJSON: retryJSON, crop: observed.crop,
                                               zoomCrop: zoomCrop, context: context, model: fallback)
        }
        try check()
        guard try DesktopStateEngine.frontmostOrDesktop() == observed.context else {
            throw DesktopStateEngine.Failure.staleWindow
        }
        lastThreadInput = (
            summary: "\(snapshot.appName) '\(snapshot.windowTitle.prefix(40))'",
            stateJSON: enrichedJSON,
            crop: observed.crop.jpeg,
            zoom: zoomCrop?.jpeg,
            lines: reply.actions.map(\.safeDescription)
        )
        let directives = reply.actions.prefix { action in
            switch action {
            case .note, .plan, .hybrid(.checklist), .hybrid(.remember), .hybrid(.forget): return true
            default: return false
            }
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
           (["C", "DC", "RC", "DRAG", "E", "T", "K", "S", "OPEN", "WAIT", "NOTE", "PLAN", "ASK"]
                + Array(HybridCommand.hybridVerbs)).contains(String(command)) {
            let parsed = try DesktopAction.parse(prompt)
            switch parsed {
            case .note, .plan, .hybrid(.checklist), .hybrid(.remember), .hybrid(.forget):
                return Turn(action: parsed, tier: "memory", directives: [parsed], metadataOnly: true)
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

    private func audit(_ summary: String, in observed: GoalObservation) -> GoalAuditResult {
        let s = observed.snapshot
        let frameNums = "\(Int(s.windowFrame.minX.rounded())) \(Int(s.windowFrame.minY.rounded())) \(Int(s.windowFrame.width.rounded())) \(Int(s.windowFrame.height.rounded()))"
        let overlayInfo = activeSession?.activeOverlayIDs ?? []
        let standingFacts = (options.memoryStore?.standing.allEntries() ?? []).map { "\($0.key) \($0.value)" }
        let noteFacts = memory.notes.map { "\($0.key) \($0.value)" }
        let extra = [memory.objective, frameNums] + overlayInfo + standingFacts + noteFacts + ((try? observed.verificationWords()) ?? [])
        let evidence = AuditEvidence(objective: memory.objective, checklist: checklist, snapshot: s,
                                     ledger: memory.ledger, extraWords: extra, toolOutputs: toolOutputs)
        return GoalAuditor.audit(claim: summary, evidence: evidence)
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
