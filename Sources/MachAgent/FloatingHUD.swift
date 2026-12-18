import AppKit
import Combine
import MachCore
import Synchronization

@MainActor
func runHUD(_ arguments: ArraySlice<String>) throws {
    let options = try SemanticOptions(command: "hud", arguments: arguments)
    let app = NSApplication.shared
    let destinations = DestinationHistory()
    let bundled = Bundle.main.bundlePath.hasSuffix(".app")
    // A Finder launch may already have selected the regular policy.
    let policy: NSApplication.ActivationPolicy = bundled ? .regular : .accessory
    guard app.activationPolicy() == policy || app.setActivationPolicy(policy) else {
        throw AgentError("Could not start Skydive.")
    }
    let controller = FloatingHUD(options: options, arguments: arguments, destinations: destinations,
                                 bundled: bundled)
    controller.installMainMenu()
    app.delegate = controller
    withExtendedLifetime(controller) { app.run() }
}

private extension OperatingMode {
    var hint: String {
        switch self {
        case .control: return "Run one action"
        case .collaborate: return "Work together and check sensitive actions"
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
    private let voiceReply = VoiceReplyEngine()
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let destinations: DestinationHistory
    private let bundled: Bool
    private let store: AppSettingsStore
    private let helper = HoloHelper()
    private var preferences: AppSettings
    private var observer: AnyCancellable?
    private var settingsWindow: SkydiveSettingsWindow?
    private var demo: Task<Void, Never>?
    private var restoringDemo = false
    private var restoreAfterUnhide = false
    private var resettingMemory = false
    private var quitting = false
    private var mode: OperatingMode { preferences.mode }
    private var deep: Bool { preferences.modelSpeed == .deep }
    private var localOnly: Bool { options.localOnly || preferences.localOnly || mode == .observe }
    private let automaticThinking: Bool
    private var router = AdaptiveRouter()
    private let memoryStore = MemoryStore.live()
    private let skillEngine = SkillEngine()
    private var conversation: ConversationSession { memoryStore.session }
    private var voiceClassifier = VoiceSteeringClassifier()
    private var gate: NativeInputController?
    private var monitoringActive = false
    private var command: Task<Void, Never>?
    private var observeTask: Task<Void, Never>?
    private var watcher: Task<Void, Never>?
    private var folding: Task<Void, Never>?
    private var speech: SpeechEngine?
    private var voiceTask: Task<Void, Never>?
    private nonisolated let voiceGate = Mutex<(UUID?, NativeInputController?)>((nil, nil))
    private var pending: AsyncStream<String>.Continuation?
    private var pendingIsConfirmation = false
    private var signals: [DispatchSourceSignal] = []
    private let keys = HUDKeys()
    private var label = ""
    private let explicitQuietMs: Bool

    private nonisolated static let logQueue = DispatchQueue(label: "com.skydive.log", qos: .utility)
    private nonisolated(unsafe) static let logFormatter = ISO8601DateFormatter()
    private nonisolated static let maxLogBytes: UInt64 = 2 * 1024 * 1024

    private nonisolated static func log(_ line: String) {
        let now = Date()
        logQueue.async {
            let manager = FileManager.default
            let dir = URL.homeDirectory.appending(path: "Library/Logs/Skydive")
            try? manager.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appending(path: "skydive.log")
            if let attrs = try? manager.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? UInt64, size > maxLogBytes {
                let backup = dir.appending(path: "skydive.log.1")
                try? manager.removeItem(at: backup)
                try? manager.moveItem(at: url, to: backup)
            }
            let stamp = logFormatter.string(from: now)
            let entry = Data("[\(stamp)] \(line)\n".utf8)
            if let handle = try? FileHandle(forWritingTo: url) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: entry)
                try? handle.close()
            } else {
                try? entry.write(to: url, options: .atomic)
            }
        }
    }

    init(options: SemanticOptions, arguments: ArraySlice<String>, destinations: DestinationHistory, bundled: Bool) {
        self.options = options
        self.destinations = destinations
        self.bundled = bundled
        self.explicitQuietMs = arguments.contains("--quiet-ms")
        let store = AppSettingsStore()
        self.store = store
        var current = store.settings
        // Launch flags are session overrides. Never rewrite saved preferences on startup.
        if arguments.contains("--cursor-speed") { current.cursorSpeed = options.cursorSpeed }
        if options.thinking { current.modelSpeed = .deep }
        automaticThinking = options.thinkingEscalation
        preferences = current
        voiceReply.isEnabled = current.voiceRepliesEnabled
        cursor = SkydiveCursorOverlay(cursorSpeed: current.cursorSpeed)
        super.init()
    }

    func installMainMenu() {
        NSApp.mainMenu = SkydiveMenus.main(target: self, settings: #selector(showSettings),
                                           toggle: #selector(toggle), reset: #selector(resetFromMenu))
        NSApp.windowsMenu = NSApp.mainMenu?.item(withTitle: "Window")?.submenu
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        cancelDemo()
        restoreAfterUnhide = false
        if sender.isHidden { sender.unhide(nil) }
        showCapsule()
        return false
    }

    func applicationWillHide(_ notification: Notification) {
        restoreAfterUnhide = hud.visible || restoringDemo && demo != nil
        dismissCapsule()
    }

    func applicationDidUnhide(_ notification: Notification) {
        guard restoreAfterUnhide else { return }
        restoreAfterUnhide = false
        if settingsWindow?.window?.isVisible == true {
            hud.show()
            updateMenu()
        } else {
            showCapsule()
        }
    }

    private func showCapsule() {
        hud.show(focus: mode != .observe, recenter: true)
        if mode == .observe, gate == nil, settingsWindow?.window?.isVisible != true {
            startObserving()
        }
        updateMenu()
    }

    private func startObserving() {
        guard mode == .observe, observeTask == nil, gate == nil, demo == nil, !quitting else { return }
        feedback("Watching locally", fold: true)
        observeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.observeTask = nil
                self.updateMenu()
            }
            do {
                try await observeLocally { [weak self] change in
                    guard let self, self.gate == nil else { return }
                    self.feedback(change, fold: true)
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled && self.mode == .observe {
                    self.feedback(error.localizedDescription, holdSeconds: 5.5)
                }
            }
        }
        updateMenu()
    }

    private func stopObserving() {
        observeTask?.cancel()
        observeTask = nil
    }

    private func dismissCapsule() {
        stop()
        folding?.cancel()
        hud.hide()
        hud.present("", voice: false, busy: false, compact: false, animated: false)
        updateMenu()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    func applicationDidFinishLaunching(_ notification: Notification) {
        item.button?.image = NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: "Skydive")
        hud.onSettings = { [weak self] in self?.showSettings() }
        hud.onSubmit = { [weak self] in self?.submit($0) }
        hud.onStop = { [weak self] in self?.stop() }
        hud.onVoice = { [weak self] in self?.toggleVoice() }
        hud.onUpdate = { [weak self] frames, focus in
            self?.gate?.setComposer(frames: frames, keyboardFocused: focus)
        }
        hud.onFocus = { [weak self] in
            guard let self, self.pending == nil, self.mode.canAct, self.gate != nil else { return }
            self.gate?.pause()
            self.feedback("Paused — type a new instruction", fold: false)
        }
        overlay.onDismiss = { [weak self] id in
            guard let self else { return }
            self.conversation.setActiveOverlays(self.overlay.activeAnnotationIDs())
            self.updateMenu()
            if id == "question" { self.stop() }
        }
        keys.start(toggle: { [weak self] in self?.toggle() },
                   voice: { [weak self] in self?.toggleVoice() },
                   dragEnd: { [weak self] in self?.hud.snapAfterDrag() },
                   stop: { [weak self] in
                       guard let self, !self.monitoringActive else { return }
                       self.stop()
                   })
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signals.append(source)
        }
        observer = store.$settings.dropFirst().removeDuplicates().sink { [weak self] value in
            self?.apply(value)
        }
        helper.setSuspended(mode == .observe)
        helper.launchIfNeeded()
        hud.show(focus: bundled && mode != .observe)
        updateMenu()
        let screenOK = CGPreflightScreenCaptureAccess()
        let accessOK = AXIsProcessTrusted()
        Self.log("launch bundled=\(bundled) mode=\(mode.rawValue) screen=\(screenOK) ax=\(accessOK) autoThinking=\(automaticThinking)")
        if let message = store.saveError { feedback(message, holdSeconds: 6) }
        else if bundled && (!screenOK || !accessOK) {
            feedback("Grant Screen Recording & Accessibility in Settings", holdSeconds: 8)
            showSettings()
        } else if mode == .observe { startObserving() }
        if !preferences.ambientTimelineEnabled { memoryStore.timeline.stop() }
        let windows = hud.panels + [item.button?.window].compactMap { $0 }
        let overlayIDs = Set(windows.compactMap { window in
            window.windowNumber > 0 ? CGWindowID(exactly: window.windowNumber) : nil
        })
        ScreenCapturePipeline.setOverlayWindowIDs(overlayIDs)
    }

    func applicationWillTerminate(_ notification: Notification) {
        quitting = true
        observer?.cancel()
        helper.shutdown()
        settingsWindow?.close()
        stop()
        folding?.cancel()
        memoryStore.timeline.stop()
        voiceReply.bargeInStop()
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
            let header = NSMenuItem.sectionHeader(title: text)
            header.isEnabled = false
            menu.addItem(header)
        }
        let show = entry(hud.visible ? "Hide Capsule" : "Show Capsule", #selector(toggle))
        show.keyEquivalent = " "
        show.keyEquivalentModifierMask = .control
        let settings = entry("Settings…", #selector(showSettings))
        settings.keyEquivalent = ","
        let voiceItem = entry(speech == nil ? "Start voice" : "End voice", #selector(toggleVoice),
                              enabled: mode != .observe)
        voiceItem.keyEquivalent = "d"
        voiceItem.keyEquivalentModifierMask = [.control, .option]
        _ = entry("Stop", #selector(stop), enabled: gate != nil || speech != nil || demo != nil || observeTask != nil)
        _ = entry("Clear annotations", #selector(clear), enabled: !overlay.isEmpty || cursor.isVisible)
        heading("Mode")
        for (index, value) in OperatingMode.allCases.enumerated() {
            entry(value.rawValue, #selector(selectMode), tag: index, selected: mode == value).toolTip = value.hint
        }
        heading("Model Speed")
        _ = entry("Fast (Flash)", #selector(selectModel), selected: !deep, enabled: gate == nil)
        _ = entry("Deep (Thinking)", #selector(selectModel), tag: 1, selected: deep, enabled: gate == nil)
        _ = entry("Local-Only Mode", #selector(toggleLocal), selected: localOnly,
                  enabled: !options.localOnly && mode != .observe)
        heading("Cursor Speed")
        for (index, speed) in CursorSpeed.allCases.enumerated() {
            let title = "\(speed.rawValue.capitalized)  ·  \(Int((speed.glideDuration * 1000).rounded())) ms"
            _ = entry(title, #selector(selectSpeed), tag: index, selected: cursor.cursorSpeed == speed, enabled: gate == nil)
        }
        menu.addItem(.separator())
        _ = entry("Cursor Demo", #selector(cursorPreview), enabled: gate == nil && demo == nil)
        _ = entry("Overlay Demo", #selector(overlayPreview), enabled: gate == nil && demo == nil)
        _ = entry("Reset Memory", #selector(resetFromMenu), enabled: !resettingMemory)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Skydive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        item.button?.toolTip = "Skydive · \(mode.rawValue) · \(mode.hint)"
        keys.setVisible(hud.visible)
    }

    @objc private func selectModel(_ sender: NSMenuItem) {
        guard gate == nil else { return }
        store.settings.modelSpeed = sender.tag == 1 ? .deep : .fast
    }

    @objc private func selectSpeed(_ sender: NSMenuItem) {
        guard gate == nil else { return }
        store.settings.cursorSpeed = CursorSpeed.allCases[sender.tag]
    }

    @objc private func selectMode(_ sender: NSMenuItem) {
        store.settings.mode = OperatingMode.allCases[sender.tag]
    }

    @objc private func toggleLocal() {
        guard !options.localOnly, mode != .observe else { return }
        store.settings.localOnly.toggle()
    }

    private func apply(_ value: AppSettings) {
        let changedMode = mode != value.mode
        if changedMode || preferences.localOnly != value.localOnly {
            stop()
        }
        preferences = value
        voiceReply.isEnabled = value.voiceRepliesEnabled
        cursor.cursorSpeed = value.cursorSpeed
        helper.setSuspended(mode == .observe)
        if value.ambientTimelineEnabled { memoryStore.timeline.start() } else { memoryStore.timeline.stop() }
        if changedMode {
            hud.show()
            if mode == .observe {
                if settingsWindow?.window?.isVisible != true { startObserving() }
            } else {
                stopObserving()
                feedback("\(mode.rawValue) · \(mode.hint)")
            }
        }
        updateMenu()
    }

    @objc private func showSettings() {
        if gate != nil || speech != nil || observeTask != nil { stop() }
        cancelDemo()
        hud.releaseEditor()
        if settingsWindow == nil {
            let window = SkydiveSettingsWindow(store: store, helper: helper, memoryStore: memoryStore,
                                               skillEngine: skillEngine, forceLocalOnly: options.localOnly) { [weak self] in
                try await self?.resetMemory()
            }
            window.onClose = { [weak self] in
                Task { @MainActor in
                    guard let self, !self.quitting, self.mode == .observe, self.gate == nil,
                          self.hud.visible, self.settingsWindow?.window?.isVisible != true else { return }
                    self.startObserving()
                }
            }
            settingsWindow = window
        }
        settingsWindow?.present()
    }

    @objc private func resetFromMenu() {
        Task {
            do { try await resetMemory() }
            catch { feedback("Couldn’t clear memory. " + error.localizedDescription) }
        }
    }

    private func resetMemory() async throws {
        guard !resettingMemory else { throw AgentError("Memory reset in progress.") }
        resettingMemory = true
        defer { resettingMemory = false; updateMenu() }
        let previous = router
        let active = command
        stop()
        await active?.value
        try await previous.resetMemory()
        try ExperienceCache.clearStoredRecords()
        _ = memoryStore.resetAll()
        do {
            try skillEngine.resetLearned()
        } catch {
            Self.log("resetLearned failed: \(error.localizedDescription)")
        }
        voiceClassifier.reset()
        if !hud.visible { hud.show() }
        feedback("Memory cleared ✓")
    }

    @objc private func cursorPreview() { runDemo(annotations: false) }
    @objc private func overlayPreview() { runDemo(annotations: true) }

    private func runDemo(annotations: Bool) {
        guard gate == nil, demo == nil else { return }
        stopObserving()
        stopVoice()
        clear()
        folding?.cancel()
        restoringDemo = hud.visible
        hud.releaseEditor()
        hud.hide()
        demo = Task { @MainActor in
            do {
                if annotations { try await playOverlayDemo() }
                else { try await cursorDemo([]) }
            } catch is CancellationError { return }
            catch { feedback(error.localizedDescription) }
            guard !Task.isCancelled else { return }
            demo = nil
            let shouldRestore = restoringDemo
            restoringDemo = false
            if shouldRestore { hud.show() }
            if mode == .observe && hud.visible { startObserving() }
            updateMenu()
        }
        updateMenu()
    }

    private func cancelDemo() {
        guard let demo else { return }
        demo.cancel()
        self.demo = nil
        let shouldRestore = restoringDemo
        restoringDemo = false
        if shouldRestore { hud.show() }
        updateMenu()
    }

    @objc private func toggle() {
        if demo == nil && hud.visible && !NSApp.isHidden {
            dismissCapsule()
        } else {
            cancelDemo()
            restoreAfterUnhide = false
            if NSApp.isHidden { NSApp.unhide(nil) }
            showCapsule()
        }
    }

    @objc private func clear() {
        if pending != nil { stop() }
        overlay.clearAnnotations()
        conversation.setActiveOverlays(overlay.activeAnnotationIDs())
        cursor.hide()
        updateMenu()
    }

    @objc private func stop() {
        let wasActive = gate != nil || speech != nil || demo != nil || observeTask != nil
        voiceReply.bargeInStop()
        stopObserving()
        gate?.abort()
        cancelDemo()
        command?.cancel()
        pending?.finish()
        if pending != nil { hud.releaseEditor(clearDraft: true) }
        pending = nil
        pendingIsConfirmation = false
        stopVoice()
        reset()
        hud.setLiveBadge(nil)
        hud.setPhase(.idle)
        overlay.clearAnnotations()
        conversation.setActiveOverlays([])
        cursor.hide()
        hud.releaseEditor()
        let previous = router
        router = AdaptiveRouter()
        // A reset awaits the old command and closes its router itself.
        if !resettingMemory { Task { await previous.close() } }
        updateMenu()
        if wasActive && !quitting { feedback("Stopped") }
    }

    private func reset() {
        watcher?.cancel()
        watcher = nil
        monitoringActive = false
        gate?.stopMonitoring()
        command = nil
        gate = nil
        voiceGate.withLock { $0.1 = nil }
        updateMenu()
    }

    private func feedback(_ message: String, fold: Bool = false, holdSeconds: Double = 4.5) {
        label = message
        folding?.cancel()
        hud.present(message, voice: speech != nil, busy: gate != nil, compact: fold)
        guard !fold else { return }
        folding = Task { [weak self] in
            try? await Task.sleep(for: .seconds(holdSeconds))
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
        hud.setAudioLevel(0)
        hud.setVoiceActive(false)
        if gate == nil { hud.setPhase(.idle) }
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
        voiceReply.bargeInStop()
        let session = UUID()
        voiceGate.withLock { $0.0 = session }
        voiceClassifier.reset()
        let token = SpeechEngine(locale: options.locale, onAbort: { [weak self] in
            self?.voiceGate.withLock { $0.0 == session ? $0.1 : nil }?.abort()
            Task { @MainActor in
                guard let self, self.voiceGate.withLock({ $0.0 == session }) else { return }
                self.stop()
            }
        }, onAudioLevel: { [weak self] level in
            Task { @MainActor in
                guard let self, self.speech != nil else { return }
                self.hud.setAudioLevel(level)
            }
        })
        speech = token
        hud.setVoiceActive(true)
        hud.setPhase(.listening)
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
                        if !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            self.voiceReply.bargeInStop()
                        }
                        if let partialIntent = self.voiceClassifier.classifyPartial(words, expectingClarification: self.pending != nil) {
                            switch partialIntent {
                            case .hardStop:
                                self.stop()
                                return
                            case .pause:
                                self.gate?.pause()
                                self.hud.setPhase(.paused)
                                self.feedback("Paused")
                                return
                            case .undo:
                                self.submit("undo")
                                return
                            default: break
                            }
                        }
                        self.feedback(words, fold: self.pending == nil)
                    }
                }, onFinal: { [weak self, weak token] words in
                    Task { @MainActor in
                        guard let self, let token, self.speech === token else { return }
                        guard let intent = self.voiceClassifier.fireFinal(words, expectingClarification: self.pending != nil) else { return }
                        switch intent {
                        case .hardStop: self.stop()
                        case .pause:
                            self.gate?.pause()
                            self.hud.setPhase(.paused)
                            self.feedback("Paused")
                        case .resume:
                            self.gate?.requestContinue()
                            self.hud.setPhase(.acting)
                            self.feedback("Continuing")
                        case .undo: self.submit("undo")
                        case .recolorOverlay(let color):
                            if self.overlay.handleCommand(words) || self.overlay.recolor(id: "last", colorName: color) {
                                self.feedback("Recolored \(color)")
                                self.updateMenu()
                            } else {
                                self.submit(words)
                            }
                        case .clarificationValue(let val):
                            self.submit(val)
                        case .relativeAdjustment(let text), .instruction(let text):
                            self.submit(text)
                        }
                    }
                }, onError: handler)
                guard let self, self.speech === token else { token.stop(); return }
                self.hud.setPhase(.listening)
                self.feedback("Listening")
            } catch { handler(error) }
        }
    }

    private static func isAffirmative(_ response: String?) -> Bool {
        guard let raw = response else { return false }
        let normalized = raw.lowercased()
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        return ["y", "yes", "ok", "okay", "approve", "allow", "continue", "confirm", "go"].contains(normalized)
    }

    private static func isDenial(_ response: String?) -> Bool {
        guard let raw = response else { return false }
        let normalized = raw.lowercased()
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        return ["n", "no", "nope", "deny", "decline", "cancel", "stop", "abort"].contains(normalized)
    }

    private static func isSafeStandardAction(_ action: String) -> Bool {
        let safePrefixes = [
            "Clicking ", "Double-clicking ", "Right-clicking ", "Opening ", "Typing", "Pressing ",
            "Filling ", "Selecting ", "Waiting ",
            "Dragging ", "Scrolling", "Showing ", "Pointing", "Circling ", "Highlighting ",
            "Recoloring ", "Clearing ", "Tiling ", "Capturing ", "Pasting", "Undoing",
            "Menu: ", "Zooming", "Focusing ", "Opening URL", "Reading ", "Updating ", "Inspecting ",
            "Remembering ", "Forgetting ", "Write file", "Patch file", "Organize",
            "Writing ", "Patching ", "Organizing ", "Drafting ", "Designing ", "Watching ",
            "Analyzing ", "Create ", "Replace ", "Video ", "Searching ", "Running Blender"
        ]
        if safePrefixes.contains(where: action.hasPrefix) { return true }
        if action.hasPrefix("Run ") && action.contains(" and create ") { return true }
        return false
    }

    private static func mentionsOverlayExplicitly(_ lower: String) -> Bool {
        let keywords = ["overlay", "annotation", "card", "reply", "highlight", "box", "circle", "arrow", "guide", "background", "recolor"]
        return keywords.contains(where: lower.contains)
    }

    private static func isColorOrOverlayEdit(_ lower: String) -> Bool {
        mentionsOverlayExplicitly(lower) || lower.contains("color") || lower.contains("colour")
    }

    private static func sanitizeOutcome(_ raw: String, result: GoalStop, mode: OperatingMode) -> (message: String, isError: Bool) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let auditMarkers = [
            "is not visible", "is not on screen", "Verify the value", "Re-read the result",
            "Milestone \"", "Completion claim lacks verified evidence", "Claimed file ",
            "Before DONE:", "still has unsaved changes", "still pending", "does not exist on disk"
        ]
        if auditMarkers.contains(where: { trimmed.contains($0) }) {
            return ("Couldn’t verify completion — check the window and try again.", true)
        }
        switch result {
        case .noProgress:
            return ("No progress. Check the target.", true)
        case .maxSteps where mode != .control:
            return ("Step limit reached", true)
        case .done:
            return (trimmed.isEmpty ? "Verified" : trimmed, false)
        case .unresolved:
            if trimmed.caseInsensitiveCompare("Declined") == .orderedSame {
                return ("Cancelled", false)
            }
            if trimmed.isEmpty || trimmed.caseInsensitiveCompare("unresolved") == .orderedSame {
                return ("Couldn’t complete that request.", true)
            }
            return (trimmed, true)
        case .failed, .blocked:
            return (trimmed.isEmpty ? "Action blocked." : trimmed, true)
        default:
            return (trimmed.isEmpty ? result.rawValue : trimmed, false)
        }
    }

    private func submit(_ raw: String) {
        let initialText = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        voiceReply.bargeInStop()
        let verb = initialText.lowercased().trimmingCharacters(in: .punctuationCharacters)
        guard !initialText.isEmpty, !resettingMemory, demo == nil else { return }
        if ["stop", "cancel", "abort"].contains(verb) { stop(); return }

        if let pending {
            if !pendingIsConfirmation || Self.isAffirmative(initialText) || Self.isDenial(initialText) {
                hud.releaseEditor(clearDraft: true)
                pending.yield(initialText)
                pending.finish()
                self.pending = nil
                self.pendingIsConfirmation = false
                return
            }
            // User typed a brand-new instruction while a confirmation prompt was open:
            // cancel the pending confirmation cleanly and steer into the new instruction.
            pending.yield("no")
            pending.finish()
            self.pending = nil
            self.pendingIsConfirmation = false
            overlay.removeAnnotation(id: "question")
            updateMenu()
        }

        let activeOverlays = overlay.activeAnnotationIDs()
        let nonReplyOverlays = activeOverlays.filter { $0 != "reply" }
        let allowOverlayCommands = !nonReplyOverlays.isEmpty || Self.mentionsOverlayExplicitly(initialText.lowercased())

        if allowOverlayCommands && overlay.handleCommand(initialText) {
            hud.releaseEditor(clearDraft: true)
            conversation.setActiveOverlays(overlay.activeAnnotationIDs())
            updateMenu()
            feedback("Updated overlays")
            Self.log("finish error=false status=Updated overlays")
            return
        }
        if verb == "continue", let gate {
            hud.releaseEditor(clearDraft: true)
            gate.requestContinue()
            return
        }
        if ["new session", "reset session"].contains(verb) {
            conversation.reset()
            overlay.clearAnnotations()
            conversation.setActiveOverlays([])
            updateMenu()
            feedback("New session started")
            return
        }
        let historySummaries = conversation.turns.map { turn in
            TurnSummary(prompt: turn.userPrompt, appName: turn.appName ?? "", windowTitle: "",
                        outcome: turn.outcome, overlayIDs: conversation.activeOverlayIDs,
                        lastAction: turn.actionsSummary.split(separator: "\n").last.map(String.init))
        }
        conversation.setActiveOverlays(activeOverlays)
        var text = initialText
        let resolverOverlays = allowOverlayCommands ? activeOverlays : []
        switch RelativeCommandResolver.resolve(initialText, history: historySummaries,
                                               activeOverlays: resolverOverlays, notes: conversation.notes) {
        case .clearOverlays:
            hud.releaseEditor(clearDraft: true)
            overlay.clearAnnotations()
            conversation.setActiveOverlays([])
            updateMenu()
            feedback("Cleared overlays")
            Self.log("finish error=false status=Cleared overlays")
            return
        case .recolorOverlay(let id, let color):
            hud.releaseEditor(clearDraft: true)
            if overlay.recolor(id: id, colorName: color) {
                feedback("Recolored \(color)")
                Self.log("finish error=false status=Recolored \(color)")
                updateMenu()
                return
            }
        case .repeatLast:
            if let lastPrompt = conversation.turns.last?.userPrompt { text = lastPrompt }
        case .instantUndo:
            text = "undo"
        case .enrichedPrompt(let enriched):
            text = enriched
        case .passthrough:
            if activeOverlays.isEmpty {
                let probe = RelativeCommandResolver.resolve(initialText, history: [],
                                                            activeOverlays: ["placeholder"], notes: [:])
                if case .clearOverlays = probe {
                    hud.releaseEditor(clearDraft: true)
                    overlay.clearAnnotations()
                    conversation.setActiveOverlays([])
                    updateMenu()
                    feedback("No annotations are currently on screen.")
                    Self.log("finish error=false status=No annotations are currently on screen.")
                    return
                }
                if case .recolorOverlay = probe {
                    hud.releaseEditor(clearDraft: true)
                    feedback("No annotations are currently on screen.")
                    Self.log("finish error=false status=No annotations are currently on screen.")
                    return
                }
            }
            break
        }
        if gate != nil {
            // Allow seamless live steering: cancel the running/paused task,
            // replace the router so stale state never leaks, and start immediately.
            gate?.abort()
            command?.cancel()
            reset()
            cursor.hide()
            let previousRouter = router
            router = AdaptiveRouter()
            Task { await previousRouter.close() }
        }
        stopObserving()
        hud.releaseEditor()
        let target = destinations.destination()
        let lower = text.lowercased()
        let opensApp = ["open ", "launch ", "switch to "].contains(where: lower.hasPrefix)
        let live = mode.canAct && cursor.cursorSpeed != .instant
        let input = NativeInputController(overlay: live ? cursor : nil)
        gate = input
        voiceGate.withLock { $0.1 = input }
        hud.updateFrames()
        hud.setPhase(.thinking)
        updateMenu()
        if !Self.isColorOrOverlayEdit(lower) {
            overlay.removeAnnotation(id: "reply")
            cursor.hide()
        }
        feedback(mode == .observe ? "Analyzing locally" : "Working")
        Self.log("submit mode=\(mode.rawValue) target=\(target?.localizedName ?? "none") opensApp=\(opensApp)")
        let activeRouter = router
        command = Task { [weak self, activeRouter, mode] in
            guard let self, self.gate === input else { return }
            var final = ""
            var isError = false
            // Hard watchdog so a wedged model or I/O call can never leave the HUD stuck busy.
            let watchdog = Task { [weak self] in
                try? await Task.sleep(for: .seconds(180))
                guard !Task.isCancelled, let self, self.gate === input else { return }
                Self.log("task timeout reached; cancelling active command")
                self.command?.cancel()
            }
            defer {
                watchdog.cancel()
                if self.gate === input {
                    if input.aborted { self.stop() }
                    else {
                        let refocus = self.preferences.keepFocus && !input.yielded && mode != .observe
                        self.reset()
                        self.hud.setLiveBadge(nil)
                        self.hud.setPhase(self.speech != nil ? .listening : .idle)
                        self.conversation.setActiveOverlays(self.overlay.activeAnnotationIDs())
                        Self.log("finish error=\(isError) status=\(final)")
                        if !isError && self.preferences.voiceRepliesEnabled && self.speech == nil && !final.isEmpty {
                            self.voiceReply.speak(final)
                        }
                        if !isError && final.count > 42 && mode != .teach {
                            self.overlay.displayCard(id: "reply", text: final, at: self.cardOrigin(), width: 420)
                            self.conversation.setActiveOverlays(self.overlay.activeAnnotationIDs())
                            self.feedback("Done", holdSeconds: 3.0)
                        } else {
                            self.feedback(final, holdSeconds: isError ? 6.5 : 4.5)
                        }
                        self.updateMenu()
                        if refocus && self.hud.visible { self.hud.expand() }
                        if mode == .observe && self.mode == .observe && self.hud.visible && !self.quitting {
                            self.startObserving()
                        }
                    }
                }
            }
            do {
                let owner: pid_t
                if target != nil {
                    // Restore destination BEFORE installing the takeover tap so
                    // macOS app-activation transitions never trip a false takeover.
                    let handoffLease = input.lease()
                    owner = try await self.destinations.restore(target, input: input, lease: handoffLease)
                } else if opensApp || mode == .observe {
                    if NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid(),
                       let finder = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.finder" }) {
                        NSApp.yieldActivation(to: finder)
                        _ = finder.activate(from: .current, options: [])
                        try? await Task.sleep(for: .milliseconds(80))
                    }
                    owner = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
                } else {
                    throw AgentError("Click the app you want to control, then reopen the capsule.")
                }
                try Task.checkCancellation()
                guard self.gate === input else { throw InputRevoked() }
                if mode.canAct {
                    // Brief settle avoids the Return keyUp from submitting the capsule tripping takeover.
                    try await Task.sleep(for: .milliseconds(40))
                    try Task.checkCancellation()
                    guard self.gate === input else { throw InputRevoked() }
                    try input.startMonitoring()
                    self.monitoringActive = true
                    self.hud.updateFrames()
                    self.watch(input)
                }
                let lease = input.lease()
                guard self.gate === input, input.valid(lease) else { throw InputRevoked() }
                switch mode {
                case .observe:
                    final = try await observeSnapshotSummary(for: text)
                case .teach:
                    let result = try await activeRouter.route(prompt: text, localOnly: self.localOnly,
                        thinking: self.deep, shareScreen: !self.localOnly, pushDashboard: self.options.push,
                        holoMode: self.options.holoMode, pushPipeline: self.options.pushPipeline,
                        customInstructions: self.preferences.customInstructions)
                    try Task.checkCancellation()
                    guard self.gate === input, NSWorkspace.shared.frontmostApplication?.processIdentifier == owner else {
                        throw AgentError("The frontmost app changed. Ask again.")
                    }
                    final = self.guide(result)
                    self.updateMenu()
                case .control, .collaborate, .execute:
                    guard (owner != getpid() || opensApp), !self.hud.hasFocus else {
                        throw AgentError("Choose a destination app before starting.")
                    }
                    let outcome = try await self.run(text, input: input, owner: owner == getpid() ? nil : owner, router: activeRouter)
                    final = outcome.message
                    isError = outcome.isError
                }
            } catch is CancellationError {
                isError = true
                final = "Cancelled"
            } catch {
                isError = true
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
                    if paused {
                        if !self.hud.hasFocus && !self.label.hasPrefix("Paused") && self.pending == nil {
                            self.feedback("Waiting for mouse to stop moving", fold: true)
                        }
                    } else if self.label == "Waiting for mouse to stop moving" || self.label.hasPrefix("Paused") {
                        self.feedback("Working", fold: true)
                    }
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    private func run(_ goal: String, input: NativeInputController, owner: pid_t?, router: AdaptiveRouter) async throws -> (message: String, isError: Bool) {
        var config = options.configuration
        config.execute = true
        config.cursorSpeed = cursor.cursorSpeed
        config.localOnly = localOnly
        config.customInstructions = preferences.customInstructions
        config.thinking = deep
        config.thinkingEscalation = automaticThinking || deep
        config.initialOwner = owner
        config.session = conversation
        config.memoryStore = memoryStore
        config.skillEngine = skillEngine
        config.allowReadTools = preferences.readOnlyNativeToolsEnabled
        config.autoDistillSkills = preferences.autoSkillDistillationEnabled
        config.overlay = overlay
        config.onChecklist = { [weak self] _, skillName, _, _ in
            guard let self, self.gate === input else { return }
            self.hud.setLiveBadge(skillName.map { "⚡ \($0)" })
        }
        if !explicitQuietMs { config.quietMs = 700 }
        if mode == .control { config.maxSteps = 1 }
        config.onPhase = { [weak self] phase in
            guard let self, self.gate === input else { return }
            switch phase {
            case "thinking": self.hud.setPhase(.thinking)
            case "acting": self.hud.setPhase(.acting)
            case "paused": self.hud.setPhase(.paused)
            case "listening": self.hud.setPhase(.listening)
            default: self.hud.setPhase(.idle)
            }
        }
        config.onStatus = { [weak self] status in
            guard let self, self.gate === input, self.pending == nil else { return }
            self.feedback(status, fold: true)
        }
        config.onQuestion = { [weak self] question in
            await self?.ask(question, input: input, isConfirmation: false)
        }
        if mode == .collaborate {
            config.onApproval = { [weak self] action in
                let risky = CollaborationReview.requiresConfirmation(action)
                    || action.hasPrefix("Running command")
                    || !Self.isSafeStandardAction(action)
                guard risky else { return true }
                let response = await self?.ask("\(action)\nContinue?", input: input, isConfirmation: true)
                return Self.isAffirmative(response)
            }
        } else if mode == .execute {
            config.onApproval = { [weak self] action in
                // Allow all standard UI & local file/creative tools; only confirm raw shell commands.
                if Self.isSafeStandardAction(action) && !action.hasPrefix("Running command") { return true }
                let response = await self?.ask("Run command:\n\(action)\nContinue?", input: input, isConfirmation: true)
                return Self.isAffirmative(response)
            }
        }
        let last = Mutex<AgentStep?>(nil)
        let result = try await CoherentAgentEngine.run(goal: goal, options: config, router: router, input: input,
            uncover: { [weak self] point in
                guard let self, self.gate === input else { return }
                self.hud.uncover(point)
            }, onStep: { step in last.withLock { $0 = step } })
        let step = last.withLock { $0 }
        return Self.sanitizeOutcome(step?.outcome ?? result.rawValue, result: result, mode: mode)
    }

    private func ask(_ question: String, input: NativeInputController, isConfirmation: Bool = false) async -> String? {
        guard gate === input, !input.aborted, !Task.isCancelled, pending == nil else { return nil }
        let (stream, answer) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
        pending = answer
        pendingIsConfirmation = isConfirmation
        if isConfirmation {
            overlay.askQuestion(
                id: "question",
                text: question,
                at: cardOrigin(),
                actions: [("Allow", "yes", true), ("Cancel", "no", false)]
            ) { [weak self] value in
                guard let self, self.gate === input, let current = self.pending else { return }
                self.hud.releaseEditor(clearDraft: true)
                current.yield(value)
                current.finish()
                self.pending = nil
                self.pendingIsConfirmation = false
            }
        } else {
            overlay.askQuestion(id: "question", text: question, at: cardOrigin())
        }
        updateMenu()
        if preferences.voiceRepliesEnabled && speech == nil { voiceReply.speak(question) }
        feedback(isConfirmation ? "Allow or Cancel?" : (speech == nil ? "Your answer" : "Listening"))
        if speech == nil { hud.expand() }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled else { return }
            answer.finish()
        }
        defer {
            timeout.cancel()
            if gate === input {
                hud.releaseEditor(clearDraft: true)
                pending = nil
                pendingIsConfirmation = false
                overlay.removeAnnotation(id: "question")
                updateMenu()
            }
        }
        for await response in stream { return response }
        return nil
    }

    private func cardOrigin() -> CGPoint {
        let area = hud.screen?.visibleFrame ?? CGDisplayBounds(CGMainDisplayID())
        return CGPoint(x: area.midX - 182, y: CGDisplayBounds(CGMainDisplayID()).height - area.maxY + 164)
    }

    @discardableResult
    private func guide(_ decision: RouteDecision) -> String {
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
            let message = "\(verb) \(target)."
            hud.uncover(point)
            let rect = decision.targetFrame.flatMap { frame in
                frame.contains(point) && frame.width <= 440 && frame.height <= 140 ? frame : nil
            } ?? CGRect(x: point.x - 14, y: point.y - 14, width: 28, height: 28)
            var at = origin
            let card = CGRect(origin: at, size: CGSize(width: 365, height: 84))
            if card.insetBy(dx: -40, dy: -40).intersects(rect) { at.y = rect.maxY + 62 }
            overlay.displayCard(id: id, text: message, at: at, width: 365)
            overlay.drawCircle(id: "target", rect: rect.insetBy(dx: -4, dy: -4), owner: id)
            if let frame = overlay.cardFrame(id: id) {
                let start = CGPoint(x: min(max(point.x, frame.minX - 10), frame.maxX + 10),
                                    y: min(max(point.y, frame.minY - 10), frame.maxY + 10))
                let distance = max(1, hypot(start.x - point.x, start.y - point.y))
                let tip = CGPoint(x: point.x + (start.x - point.x) * 24 / distance,
                                  y: point.y + (start.y - point.y) * 24 / distance)
                overlay.drawArrow(id: "guide", from: start, to: tip, owner: id)
            }
            return message
        case let .shortcut(keys):
            let message = "Press \(keys)."
            overlay.displayCard(id: id, text: message, at: origin)
            return message
        case let .scroll(delta), let .scrollAt(_, _, delta):
            let message = delta < 0 ? "Scroll down." : "Scroll up."
            overlay.displayCard(id: id, text: message, at: origin)
            return message
        case .done:
            let message = decision.detail.isEmpty ? "No matching control found on screen." : decision.detail
            overlay.displayCard(id: id, text: message, at: origin)
            return message
        case let .completed(text), let .plan(text):
            overlay.displayCard(id: id, text: text, at: origin)
            return text
        default:
            let message = decision.action.safeDescription
            overlay.displayCard(id: id, text: message, at: origin)
            return message
        }
    }
}
