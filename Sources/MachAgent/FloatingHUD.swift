import AppKit
import Carbon.HIToolbox
import MachCore
import Synchronization

@MainActor
func runHUD(_ arguments: ArraySlice<String>) throws {
    let options = try SemanticOptions(command: "hud", arguments: arguments)
    let app = NSApplication.shared
    guard app.setActivationPolicy(.accessory) else {
        throw AgentError("Could not start Mach as a menu bar accessory.")
    }
    let controller = FloatingHUD(options: options)
    app.delegate = controller
    withExtendedLifetime(controller) { app.run() }
}

private enum HUDMode: String, CaseIterable {
    case control = "Control", collaborate = "Collaborate", teach = "Teach", observe = "Observe", execute = "Execute"

    var hint: String {
        switch self {
        case .control: return "Run one action"
        case .collaborate: return "Confirm each action"
        case .teach: return "Show instructions only"
        case .observe: return "Watch for changes locally"
        case .execute: return "Run a multi-step goal"
        }
    }

    var canAct: Bool { self != .teach && self != .observe }
}

/// Each submitted command owns its task, input fence and clarification.
/// Late callbacks can never clear a newer task or answer its question.
@MainActor
private final class FloatingHUD: NSObject, NSApplicationDelegate {
    private let options: SemanticOptions
    private let cursor: SkydiveCursorOverlay
    private let hud = SkydiveHUD()
    private let overlay = SkydiveOverlayEngine()
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private var mode = HUDMode.teach
    private var deep: Bool
    private var router = AdaptiveRouter()
    private var gate: NativeInputController?
    private var command: Task<Void, Never>?
    private var watcher: Task<Void, Never>?
    private var folding: Task<Void, Never>?
    private var speech: SpeechEngine?
    private var voiceTask: Task<Void, Never>?
    private nonisolated let voiceGate = Mutex<(UUID?, NativeInputController?)>((nil, nil))
    private var pending: AsyncStream<String>.Continuation?
    private var signals: [DispatchSourceSignal] = []
    private let keys = HUDKeys()
    private var label = ""

    init(options: SemanticOptions) {
        self.options = options
        deep = options.thinking
        cursor = SkydiveCursorOverlay(cursorSpeed: options.cursorSpeed)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        item.button?.image = NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: "Project Mach")
        hud.onSubmit = { [weak self] in self?.submit($0) }
        hud.onStop = { [weak self] in self?.stop() }
        hud.onVoice = { [weak self] in self?.toggleVoice() }
        hud.onUpdate = { [weak self] frames, focus in
            self?.gate?.setComposer(frames: frames, keyboardFocused: focus)
        }
        hud.onFocus = { [weak self] in
            guard let self, self.pending == nil, self.mode.canAct else { return }
            self.gate?.pause()
        }
        overlay.onDismiss = { [weak self] id in
            if id == "question" { self?.stop() }
        }
        keys.start(toggle: { [weak self] in self?.toggle() },
                   voice: { [weak self] in self?.toggleVoice() },
                   dragEnd: { [weak self] in self?.hud.snapAfterDrag() },
                   stop: { [weak self] in
                       guard let self, self.gate == nil || !self.mode.canAct else { return }
                       self.stop()
                   })
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signals.append(source)
        }
        hud.show()
        updateMenu()
        let windows = hud.panels + [item.button?.window].compactMap { $0 }
        ScreenCapturePipeline.setOverlayWindowIDs(Set(windows.compactMap { window in
            window.windowNumber > 0 ? CGWindowID(exactly: window.windowNumber) : nil
        }))
    }

    func applicationWillTerminate(_ notification: Notification) {
        stop()
        cursor.close()
        overlay.close()
        hud.close()
        keys.close()
        signals.forEach { $0.cancel() }
        NSStatusBar.system.removeStatusItem(item)
        ScreenCapturePipeline.setOverlayWindowIDs([])
    }

    private func updateMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func entry(_ title: String, _ selector: Selector, tag: Int = 0, selected: Bool = false,
                   enabled: Bool = true) -> NSMenuItem {
            let row = menu.addItem(withTitle: title, action: selector, keyEquivalent: "")
            row.target = self
            row.state = selected ? .on : .off
            row.tag = tag
            row.isEnabled = enabled
            return row
        }
        func heading(_ text: String) {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: text))
        }
        _ = entry(hud.visible ? "Hide Mach     ⌃Space" : "Show Mach     ⌃Space", #selector(toggle))
        _ = entry(speech == nil ? "Start voice     ⌘D" : "End voice     ⌘D", #selector(toggleVoice),
                  enabled: mode != .observe)
        _ = entry("Stop", #selector(stop))
        _ = entry("Clear annotations", #selector(clear))
        heading("Mode")
        for (index, value) in HUDMode.allCases.enumerated() {
            entry(value.rawValue, #selector(selectMode), tag: index, selected: mode == value).toolTip = value.hint
        }
        heading("Model speed")
        _ = entry("Default", #selector(selectModel), selected: !deep, enabled: gate == nil)
        _ = entry("Deep", #selector(selectModel), tag: 1, selected: deep, enabled: gate == nil)
        heading("Action speed")
        for (index, speed) in CursorSpeed.allCases.enumerated() {
            let title = "\(speed.rawValue.capitalized)  ·  \(Int((speed.glideDuration * 1000).rounded())) ms"
            _ = entry(title, #selector(selectSpeed), tag: index, selected: cursor.cursorSpeed == speed, enabled: gate == nil)
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Mach", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        item.button?.toolTip = "Mach · \(mode.rawValue) · \(mode.hint)"
        keys.setVisible(hud.visible)
    }

    @objc private func selectModel(_ sender: NSMenuItem) {
        guard gate == nil else { return }
        deep = sender.tag == 1
        updateMenu()
    }

    @objc private func selectSpeed(_ sender: NSMenuItem) {
        guard gate == nil else { return }
        cursor.cursorSpeed = CursorSpeed.allCases[sender.tag]
        updateMenu()
    }

    @objc private func selectMode(_ sender: NSMenuItem) {
        stop()
        mode = HUDMode.allCases[sender.tag]
        hud.show()
        updateMenu()
        if mode == .observe { submit("Observe") }
        else { feedback("\(mode.rawValue) · \(mode.hint)") }
    }

    @objc private func toggle() {
        if hud.visible {
            stop()
            hud.hide()
        } else {
            hud.show(focus: true)
        }
        updateMenu()
    }

    @objc private func clear() {
        if pending != nil { stop() }
        overlay.clearAnnotations()
        cursor.hide()
    }

    @objc private func stop() {
        gate?.abort()
        command?.cancel()
        pending?.finish()
        if pending != nil { hud.releaseEditor(clearDraft: true) }
        pending = nil
        stopVoice()
        reset()
        overlay.clearAnnotations()
        cursor.hide()
        hud.releaseEditor()
        let previous = router
        router = AdaptiveRouter()
        Task { await previous.close() }
        feedback("Stopped")
    }

    private func reset() {
        watcher?.cancel()
        watcher = nil
        gate?.stopMonitoring()
        command = nil
        gate = nil
        voiceGate.withLock { $0.1 = nil }
        updateMenu()
    }

    private func feedback(_ message: String, fold: Bool = false) {
        label = message
        folding?.cancel()
        hud.present(message, voice: speech != nil, busy: gate != nil, compact: fold)
        guard !fold else { return }
        folding = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled, let self, self.pending == nil else { return }
            let compact = self.gate != nil || self.speech != nil
            let text = self.gate != nil ? self.label : self.speech != nil ? "Listening" : ""
            self.hud.present(text, voice: self.speech != nil, busy: self.gate != nil, compact: compact)
        }
    }

    private func stopVoice() {
        voiceGate.withLock { $0.0 = nil }
        voiceTask?.cancel()
        voiceTask = nil
        let old = speech
        speech = nil
        old?.stop()
    }

    @objc private func toggleVoice() {
        guard mode != .observe else { feedback("Voice is off while observing"); return }
        if !hud.visible { hud.show() }
        if speech != nil {
            stopVoice()
            feedback(gate != nil ? label : "")
            if pending != nil { hud.expand() }
            updateMenu()
            return
        }
        let session = UUID()
        voiceGate.withLock { $0.0 = session }
        let token = SpeechEngine(locale: options.locale, onAbort: { [weak self] in
            self?.voiceGate.withLock { $0.0 == session ? $0.1 : nil }?.abort()
            Task { @MainActor in
                guard let self, self.voiceGate.withLock({ $0.0 == session }) else { return }
                self.stop()
            }
        })
        speech = token
        updateMenu()
        feedback("Starting voice")
        voiceTask = Task { [weak self, token] in
            let handler: @Sendable (Error) -> Void = { [weak self, weak token] error in
                Task { @MainActor in
                    guard let self, let token, self.speech === token else { return }
                    self.stopVoice()
                    self.updateMenu()
                    self.feedback(error.localizedDescription)
                }
            }
            do {
                try await token.start(onPartial: { [weak self, weak token] words in
                    Task { @MainActor in
                        guard let self, let token, self.speech === token, self.gate?.yielded != true else { return }
                        self.feedback(words, fold: self.pending == nil)
                    }
                }, onFinal: { [weak self, weak token] words in
                    Task { @MainActor in
                        guard let self, let token, self.speech === token, !SpeechEngine.isInterruption(words) else { return }
                        self.submit(words)
                    }
                }, onError: handler)
                guard let self, self.speech === token else { token.stop(); return }
                self.feedback("Listening")
            } catch { handler(error) }
        }
    }

    private func submit(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let verb = text.lowercased().trimmingCharacters(in: .punctuationCharacters)
        guard !text.isEmpty else { return }
        if ["stop", "cancel", "abort"].contains(verb) { stop(); return }
        if overlay.handleCommand(text) { return }
        if let pending {
            hud.releaseEditor(clearDraft: true)
            pending.yield(text)
            pending.finish()
            self.pending = nil
            return
        }
        if verb == "continue", let gate {
            hud.releaseEditor(clearDraft: true)
            gate.requestContinue()
            return
        }
        guard gate == nil else {
            feedback("Stop the current task before starting another.")
            return
        }
        hud.releaseEditor()
        let owner = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let live = mode.canAct && cursor.cursorSpeed != .instant
        let input = NativeInputController(overlay: live ? cursor : nil)
        gate = input
        voiceGate.withLock { $0.1 = input }
        hud.updateFrames()
        updateMenu()
        clear()
        feedback(mode == .observe ? "Watching locally" : "Working")
        command = Task { [weak self, router, mode] in
            guard let self, self.gate === input else { return }
            var final = ""
            defer {
                if self.gate === input {
                    if input.aborted { self.stop() }
                    else {
                        self.reset()
                        self.feedback(final)
                    }
                }
            }
            do {
                switch mode {
                case .observe:
                    try await observeLocally { [weak self] change in
                        guard let self, self.gate === input else { return }
                        self.feedback(change, fold: true)
                    }
                case .teach:
                    let result = try await router.route(prompt: text, localOnly: self.options.localOnly,
                        thinking: self.deep, shareScreen: self.options.share, pushDashboard: self.options.push,
                        holoMode: self.options.holoMode, pushPipeline: self.options.pushPipeline)
                    try Task.checkCancellation()
                    guard self.gate === input, NSWorkspace.shared.frontmostApplication?.processIdentifier == owner else {
                        throw AgentError("The frontmost app changed. Ask again.")
                    }
                    self.guide(result)
                    final = String(format: "%@ · %.1f ms", result.tier.rawValue.capitalized, result.latencyMs)
                case .control, .collaborate, .execute:
                    guard let owner, owner != getpid(), !self.hud.hasFocus else {
                        throw AgentError("Choose a destination app before starting.")
                    }
                    try input.startMonitoring()
                    self.watch(input)
                    final = try await self.run(text, input: input, owner: owner, router: router)
                }
            } catch {
                final = error.localizedDescription
            }
        }
    }

    private func watch(_ input: NativeInputController) {
        watcher = Task { [weak self] in
            var paused = false
            while !Task.isCancelled, let self, self.gate === input {
                if input.aborted { self.stop(); return }
                if input.yielded != paused {
                    paused = input.yielded
                    self.feedback(paused ? "Waiting for mouse to stop moving" : "Working", fold: true)
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    private func run(_ goal: String, input: NativeInputController, owner: pid_t, router: AdaptiveRouter) async throws -> String {
        var config = options.configuration
        config.execute = true
        config.cursorSpeed = cursor.cursorSpeed
        config.thinking = deep
        config.initialOwner = owner
        if mode == .control { config.maxSteps = 1 }
        config.onStatus = { [weak self] status in
            guard let self, self.gate === input, self.pending == nil else { return }
            self.feedback(status, fold: true)
        }
        config.onQuestion = { [weak self] question in
            await self?.ask(question, input: input)
        }
        if mode == .collaborate {
            config.onApproval = { [weak self] action in
                let response = await self?.ask("\(action)\nContinue?", input: input)
                return ["yes", "continue", "confirm"].contains(response?.lowercased()
                    .trimmingCharacters(in: .punctuationCharacters) ?? "")
            }
        }
        let last = Mutex<AgentStep?>(nil)
        let result = try await CoherentAgentEngine.run(goal: goal, options: config, router: router, input: input,
            uncover: { [weak self] point in
                guard let self, self.gate === input else { return }
                self.hud.uncover(point)
            }, onStep: { step in last.withLock { $0 = step } })
        let step = last.withLock { $0 }
        switch result {
        case .noProgress: return "No progress. Check the target."
        case .maxSteps where mode != .control: return "Step limit reached"
        case .done: return step?.outcome ?? "Verified"
        default: return step?.outcome ?? result.rawValue
        }
    }

    private func ask(_ question: String, input: NativeInputController) async -> String? {
        guard gate === input, !input.aborted, !Task.isCancelled, pending == nil else { return nil }
        let (stream, answer) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
        pending = answer
        overlay.askQuestion(id: "question", text: question, at: cardOrigin())
        feedback(speech == nil ? "Your answer" : "Listening")
        if speech == nil { hud.expand() }
        defer {
            if gate === input {
                hud.releaseEditor(clearDraft: true)
                pending = nil
                overlay.removeAnnotation(id: "question")
            }
        }
        for await answer in stream { return answer }
        return nil
    }

    private func cardOrigin() -> CGPoint {
        let area = hud.screen?.visibleFrame ?? CGDisplayBounds(CGMainDisplayID())
        return CGPoint(x: area.midX - 182, y: CGDisplayBounds(CGMainDisplayID()).height - area.maxY + 164)
    }

    private func guide(_ decision: RouteDecision) {
        let id = "instruction"
        let origin = cardOrigin()
        switch decision.action {
        case let .click(x, y), let .rightClick(x, y), let .doubleClick(x, y):
            let point = CGPoint(x: x, y: y)
            let target = decision.targetLabel ?? "the indicated control"
            let verb = switch decision.action {
            case .rightClick: "Right-click"
            case .doubleClick: "Double-click"
            default: "Click"
            }
            hud.uncover(point)
            let rect = decision.targetFrame.flatMap { frame in
                frame.contains(point) && frame.width <= 440 && frame.height <= 140 ? frame : nil
            } ?? CGRect(x: point.x - 14, y: point.y - 14, width: 28, height: 28)
            var at = origin
            let card = CGRect(origin: at, size: CGSize(width: 365, height: 84))
            if card.insetBy(dx: -40, dy: -40).intersects(rect) { at.y = rect.maxY + 62 }
            overlay.displayCard(id: id, text: "\(verb) \(target).", at: at, width: 365)
            overlay.drawCircle(id: "target", rect: rect.insetBy(dx: -4, dy: -4), owner: id)
            guard let frame = overlay.cardFrame(id: id) else { return }
            let start = CGPoint(x: min(max(point.x, frame.minX - 10), frame.maxX + 10),
                                y: min(max(point.y, frame.minY - 10), frame.maxY + 10))
            let distance = max(1, hypot(start.x - point.x, start.y - point.y))
            let tip = CGPoint(x: point.x + (start.x - point.x) * 24 / distance,
                              y: point.y + (start.y - point.y) * 24 / distance)
            overlay.drawArrow(id: "guide", from: start, to: tip, owner: id)
        case let .shortcut(keys): overlay.displayCard(id: id, text: "Press \(keys).", at: origin)
        case let .scroll(delta), let .scrollAt(_, _, delta):
            overlay.displayCard(id: id, text: delta < 0 ? "Scroll down." : "Scroll up.", at: origin)
        case .done: overlay.displayCard(id: id, text: decision.detail, at: origin)
        case let .completed(text), let .plan(text): overlay.displayCard(id: id, text: text, at: origin)
        default: overlay.displayCard(id: id, text: decision.action.safeDescription, at: origin)
        }
    }
}
