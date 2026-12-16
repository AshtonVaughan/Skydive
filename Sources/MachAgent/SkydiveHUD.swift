import AppKit
import MachCore
import QuartzCore

enum HUDPhase: Equatable, Sendable {
    case idle, listening, thinking, acting, paused

    // Existing callers report both flags because voice can stay armed during a task.
    fileprivate static func resolve(_ text: String, voice: Bool, busy: Bool) -> Self {
        guard voice || busy else { return .idle }
        if text.hasPrefix("Paused") || text.hasPrefix("Waiting") || text == "Your answer" { return .paused }
        if voice && (!busy || text == "Listening" || text == "Starting voice") { return .listening }
        switch text {
        case "Working", "Thinking", "Thinking…", "Planning…", "Replanning…",
             "Checking progress…", "Checking value…", "Watching locally":
            return .thinking
        default:
            return .acting
        }
    }
}

@MainActor
private func withoutLayerActions(_ changes: () -> Void) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    changes()
}

/// The composer borrows focus only while editing. The compact controls
/// live in their own small panels so the space around them stays usable.
@MainActor
private final class HUDPanel: NSPanel {
    override var canBecomeMain: Bool { false }
    override var canBecomeKey: Bool { acceptsText }
    private let acceptsText: Bool
    var openSettings: (() -> Void)?

    init(title: String, size: CGSize, acceptsText: Bool = false) {
        self.acceptsText = acceptsText
        super.init(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        self.title = title
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isFloatingPanel = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        level = .floating
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        sharingType = .none
    }

    // When a nonactivating panel borrows focus, its app may not own
    // the system menu bar. Keep the same shortcuts in its field editor.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let editor = firstResponder as? NSTextView, editor.isFieldEditor,
           event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case ",": openSettings?()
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

private final class ComposerField: NSTextField {
    override var needsPanelToBecomeKey: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class StopDisk: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let diameter: CGFloat = bounds.height < 36 ? 18 : 27
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let side = diameter * 0.375
        NSColor.black.withAlphaComponent(isHighlighted ? 0.72 : 1).setFill()
        NSBezierPath(ovalIn: CGRect(x: center.x - diameter / 2, y: center.y - diameter / 2,
                                    width: diameter, height: diameter)).fill()
        NSColor.white.setFill()
        let square = CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
        NSBezierPath(roundedRect: square, xRadius: side * 0.2, yRadius: side * 0.2).fill()
    }
}

/// Let AppKit sample the desktop. Keep the lighting and focus halo separate
/// from the backdrop so neither clips the editable text or changes its tint.
private final class HUDGlass: NSView {
    private let material: NSView
    private let tint = CAGradientLayer()
    private let sheen = CAGradientLayer()
    private let inner = CALayer()
    private let rim = CALayer()
    private let badge: Bool
    private var hovered = false { didSet { if hovered != oldValue { illuminate() } } }
    var focused = false { didSet { if focused != oldValue { illuminate() } } }
    var onMoved: (() -> Void)?
    var onClicked: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit.isDescendant(of: material) ? self : hit
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let start = event.locationInWindow
        var dragged = false
        window.trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: 1.5, mode: .eventTracking) { next, stop in
            guard let next else { stop.pointee = true; return }
            if next.type == .leftMouseUp {
                stop.pointee = true
            } else if hypot(next.locationInWindow.x - start.x, next.locationInWindow.y - start.y) >= 4 {
                dragged = true
                stop.pointee = true
            }
        }
        if dragged {
            window.performDrag(with: event)
            onMoved?()
        } else {
            onClicked?()
        }
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    init(badge: Bool) {
        self.badge = badge
        let surface = NSView()
        surface.wantsLayer = true
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.contentView = surface
            material = glass
        } else {
            let blur = NSVisualEffectView()
            blur.material = .popover
            blur.state = .active
            blur.blendingMode = .behindWindow
            // Stretch just the middle pixel as the composer grows.
            let r: CGFloat = badge ? 15.5 : 20
            let mask = NSImage(size: CGSize(width: 2 * r + 1, height: 2 * r), flipped: false) { rect in
                NSColor.black.setFill()
                NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
                return true
            }
            mask.capInsets = NSEdgeInsets(top: 0, left: r, bottom: 0, right: r)
            mask.resizingMode = .stretch
            blur.maskImage = mask
            blur.addSubview(surface)
            surface.autoresizingMask = [.width, .height]
            material = blur
        }
        super.init(frame: .zero)
        wantsLayer = true
        addSubview(material)
        surface.layer?.addSublayer(tint)
        tint.masksToBounds = true
        tint.startPoint = CGPoint(x: 0.42, y: 1)
        tint.endPoint = CGPoint(x: 0.58, y: 0)
        tint.addSublayer(sheen)
        sheen.startPoint = CGPoint(x: 0.5, y: 1)
        sheen.endPoint = CGPoint(x: 0.5, y: 0)
        sheen.locations = [0, 0.07, 0.32, 0.58, 1]
        tint.addSublayer(inner)
        inner.borderWidth = 0.75
        layer?.addSublayer(rim)
        rim.shadowOffset = .zero
        rim.shadowRadius = 2.5
        rim.shadowOpacity = 0.85
        rim.borderWidth = badge ? 1 : 1.5
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
        refresh()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }

    func refresh() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let opaque = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let alpha: CGFloat = opaque ? 1 : (badge ? 0.52 : 0.44)
        let cyan = NSColor(srgbRed: 0.13, green: dark ? 0.81 : 0.58, blue: 1, alpha: 1)
        withoutLayerActions {
            tint.colors = dark ? [
                NSColor(srgbRed: 0.08, green: 0.35, blue: 0.51, alpha: alpha).cgColor,
                NSColor(srgbRed: 0.03, green: 0.19, blue: 0.32, alpha: alpha).cgColor,
                NSColor(srgbRed: 0.04, green: 0.25, blue: 0.46, alpha: alpha).cgColor
            ] : [
                NSColor(srgbRed: 0.70, green: 0.96, blue: 1, alpha: alpha).cgColor,
                NSColor(srgbRed: 0.56, green: 0.88, blue: 1, alpha: alpha).cgColor,
                NSColor(srgbRed: 0.43, green: 0.74, blue: 1, alpha: alpha).cgColor
            ]
            sheen.colors = [0.82, 0.34, 0.09, 0, 0.14].map { NSColor.white.withAlphaComponent($0).cgColor }
            inner.borderColor = NSColor.white.withAlphaComponent(dark ? 0.22 : 0.54).cgColor
            rim.borderColor = cyan.cgColor
            rim.shadowColor = cyan.cgColor
        }
        illuminate(animated: false)
    }

    private func illuminate(animated: Bool = true) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        func fade(_ layer: CALayer, to opacity: Float) {
            let start = layer.presentation()?.opacity ?? layer.opacity
            layer.opacity = opacity
            layer.removeAnimation(forKey: "opacity")
            guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            let change = CABasicAnimation(keyPath: "opacity")
            change.fromValue = start
            change.toValue = opacity
            change.duration = 0.18
            change.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(change, forKey: "opacity")
        }
        withoutLayerActions {
            fade(sheen, to: (dark ? 0.42 : 0.68) + (hovered ? 0.22 : 0))
            fade(rim, to: focused ? 0.94 : hovered ? 0.34 : 0)
        }
    }

    override func layout() {
        super.layout()
        let body = badge ? bounds : bounds.insetBy(dx: 4, dy: 4)
        guard body.width > 0, body.height > 0 else { return }
        let r = body.height / 2
        withoutLayerActions {
            material.frame = body
            if #available(macOS 26, *), let glass = material as? NSGlassEffectView {
                glass.cornerRadius = r
            }
            tint.frame = material.bounds
            tint.cornerRadius = r
            sheen.frame = tint.bounds
            inner.frame = tint.bounds.insetBy(dx: 1, dy: 1)
            inner.cornerRadius = r - 1
            rim.frame = badge ? body : body.insetBy(dx: -1, dy: -1)
            rim.cornerRadius = rim.bounds.height / 2
        }
    }
}

/// Only the silhouette rotates. Reflections stay aligned with the desktop
/// light, and the glyph and audio bars stay upright.
private final class VoiceOrb: NSButton {
    static let diameter: CGFloat = 68
    private let halo = CAGradientLayer()
    private let response = CALayer()
    private let lens = CAGradientLayer()
    private let scallop = CAShapeLayer()
    private let edge = CAShapeLayer()
    private let glyph = NSImageView()
    private let waveform = CALayer()
    private let bars = (0..<4).map { _ in CALayer() }
    private var phase: HUDPhase = .idle
    private var reduced = false

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.diameter, height: Self.diameter))
        isBordered = false
        title = ""
        wantsLayer = true
        halo.frame = bounds
        halo.type = .radial
        halo.startPoint = CGPoint(x: 0.5, y: 0.5)
        halo.endPoint = CGPoint(x: 1, y: 1)
        halo.locations = [0, 0.68, 1]
        layer?.addSublayer(halo)
        response.frame = bounds
        layer?.addSublayer(response)
        let path = CGMutablePath()
        for i in 0..<240 {
            let angle = CGFloat(i) * .pi / 120
            let radius = 25.5 - 2.5 * cos(angle * 6)
            let point = CGPoint(x: bounds.midX + radius * cos(angle), y: bounds.midY + radius * sin(angle))
            if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.closeSubpath()
        for shape in [scallop, edge] {
            shape.frame = bounds
            shape.path = path
        }
        lens.frame = bounds
        lens.type = .radial
        lens.startPoint = CGPoint(x: 0.42, y: 0.62)
        lens.endPoint = CGPoint(x: 0.95, y: 1.15)
        lens.locations = [0, 0.46, 0.82, 1]
        lens.mask = scallop
        response.addSublayer(lens)

        let reflection = CAGradientLayer()
        reflection.frame = bounds
        reflection.startPoint = CGPoint(x: 0.36, y: 1)
        reflection.endPoint = CGPoint(x: 0.64, y: 0)
        reflection.colors = [0.95, 0.12, 0, 0.38].map { NSColor.white.withAlphaComponent($0).cgColor }
        reflection.locations = [0, 0.26, 0.48, 1]
        lens.addSublayer(reflection)
        edge.fillColor = nil
        edge.strokeColor = NSColor.white.cgColor
        lens.addSublayer(edge)

        let ink = NSColor(srgbRed: 0.025, green: 0.10, blue: 0.21, alpha: 0.94)
        glyph.frame = bounds.insetBy(dx: 21, dy: 21)
        glyph.contentTintColor = ink
        glyph.setAccessibilityElement(false)
        addSubview(glyph)
        waveform.frame = bounds
        for (i, bar) in bars.enumerated() {
            bar.position = CGPoint(x: bounds.midX + (CGFloat(i) - 1.5) * 6, y: bounds.midY)
            bar.bounds.size = CGSize(width: 3.5, height: [10, 19, 15, 9][i])
            bar.cornerRadius = 1.75
            bar.backgroundColor = ink.cgColor
            waveform.addSublayer(bar)
        }
        waveform.isHidden = true
        layer?.addSublayer(waveform)
        setAccessibilityLabel("Show command field")
        toolTip = "Talk or type"
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 1
        scallop.contentsScale = scale
        edge.contentsScale = scale
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    func show(_ next: HUDPhase, animated: Bool) {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard phase != next || reduced != reduce else { return }
        let blend = animated && !reduce && phase != .idle && next != .idle
        phase = next
        reduced = reduce
        let paused = next == .paused
        let listening = next == .listening
        let acting = next == .acting
        let light = paused ? NSColor(srgbRed: 1, green: 0.73, blue: 0.23, alpha: 1)
                           : NSColor(srgbRed: 0.12, green: 0.88, blue: 1, alpha: 1)
        let depth = paused ? NSColor(srgbRed: 0.96, green: 0.48, blue: 0.09, alpha: 1)
                           : NSColor(srgbRed: 0.03, green: acting ? 0.37 : 0.51, blue: 1, alpha: 1)
        func tint(_ layer: CAGradientLayer, _ colors: [CGColor]) {
            let previous = layer.presentation()?.colors ?? layer.colors
            layer.colors = colors
            layer.removeAnimation(forKey: "colors")
            guard blend, let previous else { return }
            let transition = CABasicAnimation(keyPath: "colors")
            transition.fromValue = previous
            transition.toValue = colors
            transition.duration = 0.23
            transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(transition, forKey: "colors")
        }
        setLevel(0)
        withoutLayerActions {
            tint(lens, [NSColor.white.withAlphaComponent(0.98).cgColor, light.cgColor, depth.cgColor, light.cgColor])
            edge.lineWidth = acting ? 4 : 2.5
            edge.opacity = acting ? 0.95 : 0.65
            tint(halo, [light.cgColor, light.cgColor, light.withAlphaComponent(0).cgColor])
            halo.opacity = paused ? 0.38 : acting ? 1 : 0.72
            let symbol = paused ? "pause.fill" : next == .thinking ? "ellipsis" : "cursorarrow"
            glyph.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 21, weight: .bold))
            glyph.isHidden = listening
            waveform.isHidden = !listening
        }
        halo.removeAnimation(forKey: "pulse")
        bars.forEach { $0.removeAnimation(forKey: "meter") }
        guard next != .idle, !paused, !reduce else {
            // Freeze both contours at the same visible angle, including when
            // Reduce Motion is turned on mid-turn.
            let rotation = scallop.presentation()?.transform ?? scallop.transform
            withoutLayerActions {
                for shape in [scallop, edge] {
                    shape.transform = rotation
                    shape.removeAnimation(forKey: "turn")
                }
            }
            lens.removeAnimation(forKey: "breathe")
            return
        }
        if scallop.animation(forKey: "turn") == nil {
            let turn = CABasicAnimation(keyPath: "transform.rotation.z")
            turn.byValue = 2 * Double.pi
            turn.duration = 23
            turn.repeatCount = .infinity
            scallop.add(turn, forKey: "turn")
            edge.add(turn, forKey: "turn")
            oscillate(lens, "transform.scale", 0.972, 1.026, duration: 1.32, key: "breathe")
        }
        if next == .thinking {
            oscillate(halo, "opacity", 0.32, 1, duration: 0.9, key: "pulse")
        } else if listening {
            for (i, bar) in bars.enumerated() {
                oscillate(bar, "bounds.size.height", 5, bar.bounds.height, duration: [0.29, 0.39, 0.25, 0.34][i],
                          key: "meter")
            }
        }
    }

    private func oscillate(_ layer: CALayer, _ property: String, _ low: CGFloat, _ high: CGFloat,
                           duration: TimeInterval, key: String) {
        let loop = CABasicAnimation(keyPath: property)
        loop.fromValue = low
        loop.toValue = high
        loop.duration = duration
        loop.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        loop.repeatCount = .infinity
        loop.autoreverses = true
        layer.add(loop, forKey: key)
    }

    func setLevel(_ level: CGFloat) {
        withoutLayerActions {
            let scale = 1 + 0.11 * level
            response.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
            waveform.setAffineTransform(CGAffineTransform(scaleX: 1, y: 1 + 0.52 * level))
        }
    }
}

/// Analytic critically damped spring. Retargeting on each keystroke preserves
/// velocity, including across slow frames or changes in display refresh rate.
private struct HUDSpring {
    var value: CGFloat
    var target: CGFloat
    var velocity: CGFloat = 0
    var moving: Bool { value != target || velocity != 0 }

    init(_ value: CGFloat) {
        self.value = value
        target = value
    }

    mutating func advance(_ dt: TimeInterval) {
        let frequency: CGFloat = 36
        let offset = value - target
        let slope = velocity + frequency * offset
        let decay = exp(-frequency * dt)
        value = target + (offset + slope * dt) * decay
        velocity = (velocity - frequency * slope * dt) * decay
        if abs(value - target) < 0.15 && abs(velocity) < 6 { self = HUDSpring(target) }
    }
}

@MainActor
final class SkydiveHUD: NSObject, NSTextFieldDelegate, NSWindowDelegate {
    private let composer = HUDPanel(title: "Control computer", size: CGSize(width: 276, height: 48), acceptsText: true)
    private let badge = HUDPanel(title: "Task status", size: CGSize(width: 110, height: 31))
    private let orb = HUDPanel(title: "Voice", size: CGSize(width: VoiceOrb.diameter, height: VoiceOrb.diameter))
    private let glass = HUDGlass(badge: false)
    private let strip = HUDGlass(badge: true)
    private let field = ComposerField()
    private let microphone = NSButton()
    private let stop = StopDisk()
    private let miniStop = StopDisk()
    private let status = NSTextField(labelWithString: "")
    private let pearl = VoiceOrb()
    private var position: CGFloat = 0.5
    private var display: NSScreen?
    private var compact = false
    private var voice = false
    private var phase: HUDPhase = .idle
    private var active: Bool { phase != .idle }
    private var width = HUDSpring(276)
    private var stackOffset = HUDSpring(48)
    private var badgeWidth: CGFloat = 110
    private var displayLink: CADisplayLink?
    private var lastFrame: CFTimeInterval = 0
    private var sampleTime: CFTimeInterval = 0
    private var inputLevel: CGFloat = 0
    private var level: CGFloat = 0
    private var resizing = false
    private let placeholderColor = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return NSColor.white.withAlphaComponent(0.85)
        }
        return NSColor(srgbRed: 0.06, green: 0.14, blue: 0.21, alpha: 0.83)
    }

    var onSettings: (() -> Void)? { didSet { composer.openSettings = onSettings } }
    var onSubmit: ((String) -> Void)?
    var onStop: (() -> Void)?
    var onVoice: (() -> Void)?
    var onFocus: (() -> Void)?
    var onUpdate: (([CGRect], Bool) -> Void)?
    private(set) var visible = false
    var hasFocus: Bool { composer.isKeyWindow }
    var panels: [NSPanel] { [composer, orb, badge] }
    var screen: NSScreen? {
        if let display, NSScreen.screens.contains(display) { return display }
        return NSScreen.main
    }

    override init() {
        super.init()
        composer.contentView = glass
        badge.contentView = strip
        glass.onMoved = { [weak self] in self?.snapAfterDrag() }
        glass.onClicked = { [weak self] in self?.expand() }
        strip.onMoved = { [weak self] in self?.snapAfterDrag() }
        strip.onClicked = { [weak self] in self?.expand() }
        orb.contentView = pearl
        for panel in panels { panel.delegate = self }
        field.isBordered = false
        field.drawsBackground = false
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.font = .systemFont(ofSize: 15, weight: .semibold)
        field.focusRingType = .none
        field.delegate = self
        field.setAccessibilityLabel("Command")
        microphone.isBordered = false
        microphone.title = ""
        microphone.toolTip = "Switch voice and text (⌘D)"
        microphone.setAccessibilityLabel("Switch voice and text")
        microphone.target = self
        microphone.action = #selector(toggleVoice)
        for button in [stop, miniStop] {
            button.title = ""
            button.isBordered = false
            button.setAccessibilityLabel("Stop")
            button.toolTip = "Stop (Escape twice)"
            button.target = self
            button.action = #selector(halt)
            button.sendAction(on: .leftMouseDown)
        }
        pearl.target = self
        pearl.action = #selector(expand)
        status.font = .systemFont(ofSize: 13, weight: .semibold)
        status.lineBreakMode = .byTruncatingTail
        status.maximumNumberOfLines = 1
        status.usesSingleLineMode = true
        field.autoresizingMask = [.width]
        microphone.autoresizingMask = [.minXMargin]
        stop.autoresizingMask = [.minXMargin]
        for item in [field, microphone, stop] { glass.addSubview(item) }
        strip.addSubview(status)
        strip.addSubview(miniStop)
        NotificationCenter.default.addObserver(self, selector: #selector(displaysChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displaysChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    @objc private func halt() { onStop?() }
    @objc private func toggleVoice() { onVoice?() }
    @objc private func displaysChanged() {
        stopFrames()
        glass.refresh()
        strip.refresh()
        arrange(animated: false)
    }

    func show(focus: Bool = false, recenter: Bool = false) {
        if recenter {
            position = 0.5
            display = NSScreen.main
        }
        visible = true
        compact = false
        display = display ?? NSScreen.main
        arrange(animated: true)
        if focus { expand() }
    }

    func hide() {
        visible = false
        stopFrames()
        arrange(animated: false)
    }

    func close() {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        hide()
        panels.forEach { $0.close() }
    }

    @objc func expand() {
        guard visible else { return }
        compact = false
        arrange(animated: true)
        composer.makeKeyAndOrderFront(nil)
        composer.makeFirstResponder(field)
        updateFrames()
    }

    func releaseEditor(clearDraft: Bool = false) {
        composer.makeFirstResponder(nil)
        if clearDraft {
            field.stringValue = ""
            arrange(animated: true)
        }
        if composer.isKeyWindow {
            composer.orderOut(nil)
            if visible && !compact { composer.orderFrontRegardless() }
        }
        updateFrames()
    }

    func present(_ text: String, voice: Bool, busy: Bool, compact: Bool, animated: Bool = true) {
        phase = .resolve(text, voice: voice, busy: busy)
        self.voice = voice
        self.compact = compact && !hasFocus && field.stringValue.isEmpty && !text.isEmpty
        status.stringValue = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        status.toolTip = text
        arrange(animated: animated)
    }

    func setPhase(_ phase: HUDPhase) {
        self.phase = phase
        voice = phase == .listening
        arrange(animated: true)
    }

    /// Accept normalized RMS values from the audio producer. An interrupted
    /// stream releases naturally even if its last sample was a peak.
    func setAudioLevel(_ rms: Float) {
        guard visible, phase == .listening, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        inputLevel = rms.isFinite ? CGFloat(min(1, max(0, rms))) : 0
        sampleTime = CACurrentMediaTime()
        if inputLevel > 0 { startFrames() }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        glass.focused = true
        (field.currentEditor() as? NSTextView)?.insertionPointColor = .systemBlue
        (field.currentEditor() as? NSTextView)?.allowsUndo = true
        updateFrames()
        onFocus?()
    }

    func windowDidResignKey(_ notification: Notification) {
        glass.focused = false
        updateFrames()
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let area = screen?.visibleFrame else { return }
        width.target = requestedWidth(in: area)
        guard width.moving else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            arrange(animated: false)
        } else {
            startFrames()
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
        let text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return true }
        releaseEditor()
        field.stringValue = ""
        arrange(animated: false)
        onSubmit?(text)
        return true
    }

    func updateFrames() {
        onUpdate?(panels.filter(\.isVisible).map(\.frame), composer.isKeyWindow)
    }

    func windowDidMove(_ notification: Notification) {
        guard !resizing else { return }
        updateFrames()
        guard NSEvent.pressedMouseButtons != 0, let moved = notification.object as? NSPanel,
              let area = moved.screen?.visibleFrame else { return }
        let x = (moved.frame.midX - area.minX) / max(1, area.width)
        position = x < 0.33 ? 0 : x > 0.67 ? 1 : 0.5
        display = moved.screen
    }

    func snapAfterDrag() { arrange(animated: true) }

    func uncover(_ point: CGPoint) {
        let local = CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y)
        guard panels.contains(where: { $0.isVisible && $0.frame.insetBy(dx: -32, dy: -32).contains(local) }),
              let area = screen?.visibleFrame else { return }
        position = local.x > area.midX ? 0 : 1
        arrange(animated: false)
    }

    private func requestedWidth(in area: CGRect) -> CGFloat {
        let contents = field.currentEditor()?.string ?? field.stringValue
        let measured = (contents as NSString).size(withAttributes: [.font: field.font!]).width
        return min(528, area.width - 24, max(276, ceil(measured) + (active ? 120 : 88)))
    }

    // AppKit must move the actual windows (and their input regions) during
    // resize. The display link sleeps for all steady-state orb animations.
    private func startFrames() {
        guard displayLink == nil, let screen else { return }
        lastFrame = CACurrentMediaTime()
        let link = screen.displayLink(target: self, selector: #selector(tick))
        let fps = Float(min(120, max(1, screen.maximumFramesPerSecond)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, fps), maximum: fps, preferred: fps)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopFrames() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.targetTimestamp
        let dt = now - lastFrame
        lastFrame = now
        if width.moving || stackOffset.moving {
            width.advance(dt)
            stackOffset.advance(dt)
            if let area = screen?.visibleFrame {
                positionPanels(in: area)
                updateFrames()
            }
        }
        if inputLevel > 0 || level > 0 {
            if now - sampleTime > 0.08 { inputLevel = 0 }
            let decay = exp(-dt / (inputLevel > level ? 0.028 : 0.17))
            level = inputLevel + (level - inputLevel) * decay
            if inputLevel == 0 && level < 0.001 { level = 0 }
            pearl.setLevel(level)
        }
        if !width.moving && !stackOffset.moving && level == 0 && inputLevel == 0 { stopFrames() }
    }

    private func positionPanels(in area: CGRect) {
        resizing = true
        defer { resizing = false }
        let w = width.value.rounded()
        let rest = compact ? badgeWidth : min(276, area.width - 24)
        let axis = area.minX + 12 + rest / 2 + position * (area.width - 24 - rest)
        let top = area.maxY - 9
        func place(_ panel: HUDPanel, width: CGFloat, offset: CGFloat, center: CGFloat) {
            let x = min(area.maxX - 12 - width, max(area.minX + 12, center - width / 2))
            let target = CGRect(x: x.rounded(), y: top - offset - panel.frame.height,
                                width: width, height: panel.frame.height)
            if panel.frame != target { panel.setFrame(target, display: true) }
        }
        // Grow toward the leading edge so an active Stop stays under the mouse.
        let center = active ? axis + (rest - w) / 2 : axis
        if !compact { place(composer, width: w, offset: 0, center: center) }
        let y = stackOffset.value.rounded()
        if active { place(orb, width: VoiceOrb.diameter, offset: y, center: axis) }
        place(badge, width: badgeWidth, offset: y + (active ? VoiceOrb.diameter + 5 : 1), center: axis)
    }

    private func arrange(animated: Bool) {
        guard let area = screen?.visibleFrame else { return }
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let animate = animated && !reduce && visible
        let showOrb = visible && active
        let showStatus = visible && !status.stringValue.isEmpty
        let w = requestedWidth(in: area)
        let y: CGFloat = compact ? 0 : 48
        if animate && composer.isVisible && !compact { width.target = w }
        else { width = HUDSpring(w) }
        if animate && orb.isVisible && showOrb { stackOffset.target = y }
        else { stackOffset = HUDSpring(y) }
        if !visible || phase != .listening || reduce {
            inputLevel = 0
            level = 0
        }
        if width.moving || stackOffset.moving { startFrames() }
        else if inputLevel == 0 && level == 0 { stopFrames() }

        // Retire the previous stack before moving a badge into the orb's slot.
        // Publish one coherent set of input regions after all panels are placed.
        let states = [(composer, visible && !compact), (orb, showOrb), (badge, showStatus)]
        let changes = states.filter { $0.0.isVisible != $0.1 }
        for (panel, shown) in changes where !shown {
            panel.contentView?.layer?.removeAnimation(forKey: "appear")
            panel.orderOut(nil)
        }
        pearl.show(showOrb ? phase : .idle, animated: animate)
        badgeWidth = min(area.width - 24, 480, max(84, ceil(status.intrinsicContentSize.width) + (active ? 48 : 28)))
        positionPanels(in: area)
        let micX = composer.frame.width - (active ? 59 : 25)
        field.frame = CGRect(x: 19, y: 14, width: max(1, micX - 39), height: 20)
        field.placeholderAttributedString = NSAttributedString(string: voice ? "Talk or type" : "Control computer",
            attributes: [.foregroundColor: placeholderColor, .font: field.font!])
        microphone.frame = CGRect(x: micX - 16, y: 6, width: 32, height: 36)
        microphone.image = NSImage(systemSymbolName: voice ? "waveform" : "mic", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 17, weight: .medium))
        microphone.contentTintColor = .labelColor
        stop.frame = CGRect(x: composer.frame.width - 43, y: 5, width: 38, height: 38)
        stop.isHidden = !active
        status.alignment = active ? .left : .center
        status.frame = CGRect(x: active ? 12 : 8, y: 7, width: badgeWidth - (active ? 43 : 16), height: 17)
        miniStop.frame = CGRect(x: badgeWidth - 29, y: 0, width: 28, height: 31)
        miniStop.isHidden = !active

        for (panel, shown) in changes where shown {
            panel.orderFrontRegardless()
            guard animate else { continue }
            let spring = CASpringAnimation(keyPath: "transform.scale")
            spring.fromValue = panel === composer ? 0.94 : 0.8
            spring.toValue = 1
            spring.duration = 0.41
            spring.damping = 25
            spring.stiffness = 320
            panel.contentView?.layer?.add(spring, forKey: "appear")
        }
        if !changes.isEmpty { ScreenCapturePipeline.overlayWindowsDidChange() }
        updateFrames()
    }
}
