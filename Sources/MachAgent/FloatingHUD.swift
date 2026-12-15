import AppKit
import Carbon.HIToolbox
import MachCore
import Synchronization

/// Start AppKit synchronously on the process's main thread. In particular,
/// never activate the agent or make the panel key when presenting the HUD.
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
    case guide = "Guide", assist = "Assist", execute = "Execute", local = "Local-Only"

    var hint: String {
        switch self {
        case .guide: return "Preview a command and highlight its target."
        case .assist: return "Preview · Cloud may see the screen."
        case .execute: return "Live control · Cloud may see the screen."
        case .local: return "Preview using local tools only."
        }
    }
}

/// A nonactivating panel can temporarily borrow keyboard focus from another
/// app for text editing. Only the command field should request it.
@MainActor
private final class CommandField: NSTextField {
    override var needsPanelToBecomeKey: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
private final class CommandPanel: NSPanel {
    override var canBecomeMain: Bool { false }
    override var canBecomeKey: Bool { true }

    // Accessory apps have no Edit menu to forward standard field shortcuts.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let editor = firstResponder as? NSTextView, editor.isFieldEditor,
           event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "a": editor.selectAll(nil)
            case "x": editor.cut(nil)
            case "c": editor.copy(nil)
            case "v": editor.paste(nil)
            case "z": editor.undoManager?.undo()
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
private final class FloatingHUD: NSObject, NSApplicationDelegate, NSTextFieldDelegate {
    private let options: SemanticOptions
    private let cursor: SkydiveCursorOverlay

    init(options: SemanticOptions) {
        self.options = options
        self.cursor = SkydiveCursorOverlay(cursorSpeed: options.cursorSpeed)
        super.init()
    }

    private let panel = CommandPanel(contentRect: NSRect(x: 0, y: 0, width: 492, height: 142),
                                     styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView, .hudWindow],
                                     backing: .buffered, defer: false)
    private let speeds = NSPopUpButton(frame: .zero, pullsDown: false)
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let toggleItem = NSMenuItem()
    private let field = CommandField()
    private let submitButton = NSButton()
    private let modes = NSSegmentedControl(labels: HUDMode.allCases.map(\.rawValue), trackingMode: .selectOne,
                                           target: nil, action: nil)
    private let dot = NSView()
    private let feedback = NSTextField(labelWithString: "")
    private var mode = HUDMode.guide
    private var router = AdaptiveRouter()
    private var gate: NativeInputController?
    private var command: Task<Void, Never>?
    private var watcher: Task<Void, Never>?
    private var monitors: [Any] = []
    private var signals: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildPanel()
        buildMenu()
        installStops()
        showPanel()
        // The system's proxy window for a menu bar item may report a sentinel
        // number outside the 32-bit WindowServer ID range.
        let ids = [panel, statusItem.button?.window].compactMap { window -> CGWindowID? in
            guard let number = window?.windowNumber, number > 0 else { return nil }
            return CGWindowID(exactly: number)
        }
        ScreenCapturePipeline.setOverlayWindowIDs(Set(ids))
    }

    func applicationWillTerminate(_ notification: Notification) {
        stop()
        cursor.close()
        monitors.forEach(NSEvent.removeMonitor)
        signals.forEach { $0.cancel() }
        NSStatusBar.system.removeStatusItem(statusItem)
        ScreenCapturePipeline.setOverlayWindowIDs([])
    }

    private func buildPanel() {
        panel.title = "Project Mach — Assistant"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.titlebarSeparatorStyle = .none
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.sharingType = .none
        panel.animationBehavior = .none
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true

        let body = NSVisualEffectView(frame: NSRect(origin: .zero, size: panel.frame.size))
        body.material = .hudWindow
        body.state = .active
        body.blendingMode = .behindWindow
        body.wantsLayer = true
        panel.contentView = body

        let mark = NSImageView()
        mark.image = NSImage(systemSymbolName: "bolt.horizontal.fill", accessibilityDescription: nil)
        mark.setAccessibilityElement(false)
        mark.contentTintColor = .systemCyan
        let name = NSTextField(labelWithString: "Mach")
        name.font = .systemFont(ofSize: 16, weight: .semibold)
        modes.selectedSegment = 0
        modes.target = self
        modes.action = #selector(changeMode)
        modes.setAccessibilityLabel("Mode")
        for (index, option) in HUDMode.allCases.enumerated() {
            modes.setToolTip(option.hint, forSegment: index)
        }
        let stop = NSButton(title: "STOP", image: NSImage(systemSymbolName: "stop.fill",
                            accessibilityDescription: nil) ?? NSImage(), target: self, action: #selector(self.stop))
        // Native accent bezels dim when this accessory isn't active. Preserve
        // the emergency affordance even while another app owns focus.
        stop.isBordered = false
        stop.wantsLayer = true
        stop.layer?.backgroundColor = NSColor(srgbRed: 0.78, green: 0.16, blue: 0.20, alpha: 1).cgColor
        stop.layer?.cornerRadius = 9
        stop.layer?.cornerCurve = .continuous
        stop.contentTintColor = .white
        stop.font = .systemFont(ofSize: 12, weight: .bold)
        stop.imagePosition = .imageLeft
        stop.imageHugsTitle = true
        stop.toolTip = "Stop Mach (Esc or ⌘⇧.)"
        stop.sendAction(on: .leftMouseDown)

        let entry = NSView()
        entry.wantsLayer = true
        entry.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.09).cgColor
        entry.layer?.cornerRadius = 12
        entry.layer?.cornerCurve = .continuous
        entry.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        entry.layer?.borderWidth = 1
        field.isBordered = false
        field.drawsBackground = false
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.font = .systemFont(ofSize: 16)
        field.focusRingType = .none
        field.placeholderString = "Ask Mach to do something…"
        field.setAccessibilityLabel("Command")
        field.delegate = self
        submitButton.isBordered = false
        submitButton.image = NSImage(systemSymbolName: "arrow.up.circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 26, weight: .medium))
        submitButton.contentTintColor = .systemCyan
        submitButton.target = self
        submitButton.action = #selector(submit)
        submitButton.toolTip = "Submit command (Return)"
        submitButton.setAccessibilityLabel("Submit command")
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        feedback.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        feedback.textColor = NSColor(white: 0.91, alpha: 1)
        feedback.lineBreakMode = .byTruncatingTail
        feedback.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        speeds.controlSize = .small
        speeds.setAccessibilityLabel("Cursor speed")
        speeds.toolTip = "Cursor speed. Instant disables cursor feedback for live actions."
        for speed in CursorSpeed.allCases {
            speeds.addItem(withTitle: speed.rawValue.capitalized)
            speeds.lastItem?.image = NSImage(systemSymbolName: "cursorarrow.motionlines",
                accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        }
        speeds.selectItem(withTitle: cursor.cursorSpeed.rawValue.capitalized)
        speeds.target = self
        speeds.action = #selector(changeSpeed)
        for view in [mark, name, modes, stop, entry, dot, feedback, speeds] {
            view.translatesAutoresizingMaskIntoConstraints = false
            body.addSubview(view)
        }
        for view in [field, submitButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            entry.addSubview(view)
        }
        NSLayoutConstraint.activate([
            mark.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 16),
            mark.centerYAnchor.constraint(equalTo: modes.centerYAnchor),
            mark.widthAnchor.constraint(equalToConstant: 18),
            name.leadingAnchor.constraint(equalTo: mark.trailingAnchor, constant: 5),
            name.centerYAnchor.constraint(equalTo: modes.centerYAnchor),
            modes.leadingAnchor.constraint(equalTo: name.trailingAnchor, constant: 16),
            modes.centerYAnchor.constraint(equalTo: body.topAnchor, constant: 28),
            stop.leadingAnchor.constraint(equalTo: modes.trailingAnchor, constant: 12),
            stop.centerYAnchor.constraint(equalTo: modes.centerYAnchor),
            stop.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -16),
            stop.widthAnchor.constraint(equalToConstant: 78),
            stop.heightAnchor.constraint(equalToConstant: 28),
            entry.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 16),
            entry.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -16),
            entry.topAnchor.constraint(equalTo: body.topAnchor, constant: 52),
            entry.heightAnchor.constraint(equalToConstant: 46),
            field.leadingAnchor.constraint(equalTo: entry.leadingAnchor, constant: 12),
            field.trailingAnchor.constraint(equalTo: submitButton.leadingAnchor, constant: -8),
            field.centerYAnchor.constraint(equalTo: entry.centerYAnchor),
            submitButton.trailingAnchor.constraint(equalTo: entry.trailingAnchor, constant: -8),
            submitButton.centerYAnchor.constraint(equalTo: entry.centerYAnchor),
            submitButton.widthAnchor.constraint(equalToConstant: 32),
            submitButton.heightAnchor.constraint(equalToConstant: 32),
            dot.leadingAnchor.constraint(equalTo: entry.leadingAnchor, constant: 3),
            dot.centerYAnchor.constraint(equalTo: body.bottomAnchor, constant: -22),
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),
            feedback.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 9),
            feedback.trailingAnchor.constraint(equalTo: speeds.leadingAnchor, constant: -8),
            speeds.centerYAnchor.constraint(equalTo: dot.centerYAnchor),
            speeds.trailingAnchor.constraint(equalTo: entry.trailingAnchor),
            speeds.widthAnchor.constraint(equalToConstant: 106),
            feedback.centerYAnchor.constraint(equalTo: dot.centerYAnchor)
        ])
        if let area = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: area.maxX - panel.frame.width - 24, y: area.maxY - panel.frame.height - 24))
        }
        status(mode.hint)
    }

    private func buildMenu() {
        let button = statusItem.button
        button?.image = NSImage(systemSymbolName: "bolt.horizontal.fill", accessibilityDescription: "Project Mach")
        button?.toolTip = "Project Mach"
        let menu = NSMenu()
        toggleItem.target = self
        toggleItem.action = #selector(toggle)
        menu.addItem(toggleItem)
        let stop = menu.addItem(withTitle: "Stop Mach", action: #selector(self.stop), keyEquivalent: ".")
        stop.target = self
        stop.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Mach", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
    }

    private func installStops() {
        // Preview commands may run without input posting rights. Execute also
        // arms the lower-latency Quartz takeover tap before any work starts.
        func isStop(_ e: NSEvent) -> Bool {
            e.keyCode == kVK_Escape ||
                (e.keyCode == kVK_ANSI_Period && e.modifierFlags.contains([.command, .shift]))
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] e in
            guard isStop(e) else { return e }
            self?.stop()
            return nil
        }) { monitors.append(local) }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] e in
            guard let self, isStop(e), self.gate != nil || self.cursor.isVisible else { return }
            self.stop()
        }) { monitors.append(global) }
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signals.append(source)
        }
    }

    private func status(_ text: String, color: NSColor = .systemGreen) {
        dot.layer?.backgroundColor = color.cgColor
        feedback.stringValue = text
        feedback.toolTip = text
    }

    private func showPanel() {
        toggleItem.title = "Hide Mach"
        panel.orderFrontRegardless()
    }

    @objc private func toggle() {
        if panel.isVisible {
            stop()
            cursor.hide()
            panel.orderOut(nil)
            toggleItem.title = "Show Mach"
        } else {
            showPanel()
        }
    }

    @objc private func changeSpeed() {
        guard CursorSpeed.allCases.indices.contains(speeds.indexOfSelectedItem) else { return }
        cursor.hide()
        cursor.cursorSpeed = CursorSpeed.allCases[speeds.indexOfSelectedItem]
    }

    @objc private func changeMode() {
        let selected = modes.selectedSegment
        guard HUDMode.allCases.indices.contains(selected) else { return }
        if gate != nil { stop() }
        cursor.hide()
        modes.selectedSegment = selected
        mode = HUDMode.allCases[selected]
        let hint = options.localOnly && (mode == .execute || mode == .assist)
            ? (mode == .execute ? "Live multi-step control on this Mac." : "Preview a goal step on this Mac.") : mode.hint
        status(hint, color: mode == .execute ? .systemOrange : .systemGreen)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
        submit()
        return true
    }

    private func releaseEditor() {
        panel.makeFirstResponder(nil)
        if panel.isKeyWindow {
            // Relinquish the borrowed keyboard focus before posting commands.
            panel.orderOut(nil)
            panel.orderFrontRegardless()
        }
    }

    @objc private func stop() {
        let showFeedback = (cursor.isVisible || gate != nil) && cursor.cursorSpeed != .instant
        gate?.abort()
        command?.cancel()
        reset()
        cursor.hide()
        releaseEditor()
        let previous = router
        router = AdaptiveRouter()
        Task { await previous.close() }
        mode = .guide
        modes.selectedSegment = 0
        status("Stopped. Guide mode is ready.", color: .systemOrange)
        if showFeedback { cursor.showStatus("Stopped") }
    }

    private func reset() {
        watcher?.cancel()
        watcher = nil
        command = nil
        gate = nil
        speeds.isEnabled = true
        field.isEnabled = true
        submitButton.isEnabled = true
    }

    @objc private func submit() {
        let prompt = (field.currentEditor()?.string ?? field.stringValue).trimmingCharacters(in: .whitespacesAndNewlines)
        guard gate == nil, !prompt.isEmpty else { return }
        let owner = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let liveFeedback = mode == .execute && cursor.cursorSpeed != .instant
        let input = NativeInputController(overlay: liveFeedback ? cursor : nil)
        gate = input
        cursor.hide()
        releaseEditor()
        speeds.isEnabled = false
        field.isEnabled = false
        submitButton.isEnabled = false
        status(mode == .local ? "Resolving locally…" : "Resolving command…", color: .systemOrange)
        command = Task { [weak self, router, mode] in
            guard let self, self.gate === input else { return }
            defer {
                input.stopMonitoring()
                if self.gate === input { self.reset() }
            }
            do {
                if mode == .execute {
                    try input.startMonitoring(stopOnMouseActivity: true)
                    self.watcher = Task { [weak self] in
                        while !Task.isCancelled, self?.gate === input {
                            if input.aborted { self?.stop(); return }
                            try? await Task.sleep(for: .milliseconds(8))
                        }
                    }
                }
                if mode == .execute || mode == .assist {
                    guard let owner, owner != getpid(), !self.panel.isKeyWindow else {
                        throw AgentError("Choose a destination app before starting.")
                    }
                    var config = self.options.configuration
                    config.execute = mode == .execute
                    config.initialOwner = owner
                    let latest = Mutex<AgentStep?>(nil)
                    let result = try await CoherentAgentEngine.run(goal: prompt, options: config,
                        router: router, input: input, uncover: { [weak self] point in
                            self?.uncover(CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y))
                        }) { [weak self] step in
                            latest.withLock { $0 = step }
                            Task { @MainActor [weak self] in
                                guard let self, self.gate === input else { return }
                                self.status(Self.describe(step))
                            }
                        }
                    guard self.gate === input, !input.aborted else { self.stopIfCurrent(input); return }
                    let step = latest.withLock { $0 }
                    let summary = step.map(Self.describe) ?? "No available action"
                    let label: String
                    switch result {
                    case .done: label = step?.outcome ?? "Verified"
                    case .preview: label = "Preview · " + summary
                    case .noProgress: label = "Stopped · No progress"
                    case .maxSteps: label = "Step limit reached"
                    case .dispatched: label = "Sent · " + (step?.outcome ?? "Outcome unconfirmed")
                    default: label = step?.outcome ?? result.rawValue
                    }
                    self.status(label, color: [.done, .preview].contains(result) ? .systemGreen : .systemOrange)
                    self.feedback.toolTip = summary
                    return
                }
                let result = try await router.route(prompt: prompt, localOnly: mode == .local || self.options.localOnly,
                    pushDashboard: self.options.push, holoMode: self.options.holoMode, pushPipeline: self.options.pushPipeline)
                try Task.checkCancellation()
                guard self.gate === input, !input.aborted else { self.stopIfCurrent(input); return }
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == owner else {
                    throw AgentError("The active application changed. Try the command again.")
                }
                let label = "Preview"
                if case .click(let x, let y) = result.action {
                    let point = NSPoint(x: CGFloat(x), y: CGDisplayBounds(CGMainDisplayID()).height - CGFloat(y))
                    self.uncover(point)
                    self.guide(to: CGPoint(x: x, y: y), decision: result)
                }
                let timing = String(format: "%.2f ms", result.latencyMs)
                let fields = result.action == .done
                    ? ["Unresolved", timing, result.action.description, result.detail]
                    : [label, result.tier.rawValue, timing, result.action.description]
                self.status(fields.joined(separator: "  ·  "),
                            color: result.action == .done ? .systemOrange : .systemGreen)
                if result.action != .done { self.feedback.toolTip = result.detail + " — " + self.feedback.stringValue }
            } catch {
                guard self.gate === input else { return }
                if input.aborted || Task.isCancelled { self.stop() }
                else {
                    self.cursor.hide()
                    self.status(error.localizedDescription, color: .systemRed)
                }
            }
        }
    }

    private static func describe(_ step: AgentStep) -> String {
        let timing = String(format: "%.1f ms", step.latencyMs)
        return [step.model ?? step.tier, timing, step.action, step.outcome].joined(separator: " · ")
    }

    private func stopIfCurrent(_ input: NativeInputController) {
        if gate === input { stop() }
    }

    private func guide(to point: CGPoint, decision: RouteDecision) {
        let fallback = CGRect(x: point.x - 15, y: point.y - 15, width: 30, height: 30)
        let rect = decision.targetFrame.flatMap { frame in
            frame.contains(point) && frame.width <= 440 && frame.height <= 140 ? frame : nil
        } ?? fallback
        cursor.move(to: point, status: "Guiding…")
        cursor.annotateCircle(rect: rect, label: decision.targetLabel, duration: 1.8)
        let cocoa = CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(cocoa) }) else { return }
        let direction: CGFloat = rect.minX - screen.frame.minX > 160 ? -1 : 1
        let end = CGPoint(x: rect.midX + direction * (rect.width / 2 + 14), y: point.y)
        let start = CGPoint(x: end.x + direction * 92, y: end.y + (cocoa.y < screen.frame.midY ? -48 : 48))
        cursor.annotateArrow(from: start, to: end, duration: 1.6)
    }

    /// Keep the stop button visible while moving the HUD clear of the target.
    private func uncover(_ point: NSPoint) {
        guard panel.frame.insetBy(dx: -38, dy: -38).contains(point),
              let area = NSScreen.screens.first(where: { $0.frame.contains(point) })?.visibleFrame else { return }
        let x = point.x > area.midX ? area.minX + 24 : area.maxX - panel.frame.width - 24
        let y = point.y > area.midY ? area.minY + 24 : area.maxY - panel.frame.height - 24
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }
}
