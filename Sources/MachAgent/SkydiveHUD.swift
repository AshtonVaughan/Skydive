import AppKit
import MachCore
import QuartzCore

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

/// A masked live backdrop plus separate specular edge. The backdrop itself
/// must be masked, since clipping an ordinary layer doesn't clip window blur.
private final class HUDGlass: NSView {
    private let material = NSVisualEffectView()
    private let tint = CAGradientLayer()
    private let rim = CALayer()
    private let badge: Bool
    var focused = false { didSet { if focused != oldValue { refresh() } } }
    var onMoved: (() -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === material ? self : hit
    }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
        onMoved?()
    }

    init(badge: Bool) {
        self.badge = badge
        super.init(frame: .zero)
        wantsLayer = true
        material.material = .popover
        material.state = .active
        material.blendingMode = .behindWindow
        material.wantsLayer = true
        addSubview(material)
        material.layer?.addSublayer(tint)
        layer?.addSublayer(rim)
        refresh()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }

    private func refresh() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let alpha: CGFloat = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ? 1 : 0.81
        let base = dark ? NSColor(srgbRed: 54/255, green: 86/255, blue: 117/255, alpha: alpha)
                        : NSColor(srgbRed: 164/255, green: 194/255, blue: 213/255, alpha: alpha)
        let bottom = dark ? NSColor(srgbRed: 0.28, green: 0.31, blue: 0.48, alpha: alpha)
                          : NSColor(srgbRed: 0.69, green: 0.77, blue: 0.91, alpha: alpha)
        let blue = NSColor(srgbRed: 0.07, green: 0.56, blue: 1, alpha: 1)
        tint.colors = badge ? [base.withAlphaComponent(0.26).cgColor, bottom.withAlphaComponent(0.3).cgColor]
                            : [base.cgColor, bottom.cgColor]
        tint.borderWidth = 1
        tint.borderColor = NSColor.white.withAlphaComponent(dark ? 0.29 : 0.61).cgColor
        rim.borderColor = blue.cgColor
        rim.borderWidth = 2
        rim.shadowColor = blue.cgColor
        rim.shadowRadius = 3
        rim.shadowOffset = .zero
        rim.shadowOpacity = 0.8
        rim.opacity = focused ? 1 : 0
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let body = badge ? bounds : bounds.insetBy(dx: 4, dy: 4)
        let r = body.height / 2
        if material.frame.size != body.size, body.width > 0, body.height > 0 {
            material.maskImage = NSImage(size: body.size, flipped: false) { rect in
                NSColor.black.setFill()
                NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
                return true
            }
        }
        material.frame = body
        tint.frame = material.bounds
        tint.cornerRadius = r
        rim.frame = body.insetBy(dx: -2, dy: -2)
        rim.cornerRadius = r + 2
        CATransaction.commit()
    }
}

/// Six smooth lobes enclose a radial lens, two clipped highlights and a
/// white inner edge. The breathing loop runs on the compositor.
private final class VoiceOrb: NSButton {
    private let lens = CAGradientLayer()

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 64, height: 64))
        isBordered = false
        title = ""
        wantsLayer = true
        let path = CGMutablePath()
        for i in 0...240 {
            let t = CGFloat(i) * .pi / 120
            let r = 27.4 - 2.8 * cos(t * 6)
            let p = CGPoint(x: 32 + r * cos(t), y: 32 + r * sin(t))
            if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        path.closeSubpath()
        lens.frame = bounds
        lens.type = .radial
        lens.startPoint = CGPoint(x: 0.4, y: 0.4)
        lens.endPoint = CGPoint(x: 0.97, y: 0.99)
        lens.colors = [
            NSColor(srgbRed: 0.1, green: 0.52, blue: 1, alpha: 0.98).cgColor,
            NSColor(srgbRed: 0.31, green: 0.82, blue: 1, alpha: 0.91).cgColor,
            NSColor(srgbRed: 0.89, green: 0.98, blue: 1, alpha: 0.87).cgColor
        ]
        lens.locations = [0, 0.53, 0.98]
        let mask = CAShapeLayer()
        mask.path = path
        lens.mask = mask
        for (frame, color) in [(CGRect(x: 27, y: 30, width: 46, height: 38), NSColor.white),
                               (CGRect(x: -4, y: -7, width: 50, height: 38), NSColor.systemBlue)] {
            let patch = CAShapeLayer()
            patch.path = CGPath(ellipseIn: frame, transform: nil)
            patch.fillColor = color.withAlphaComponent(0.31).cgColor
            lens.addSublayer(patch)
        }
        let edge = CAShapeLayer()
        edge.path = path
        edge.lineWidth = 3
        edge.strokeColor = NSColor.white.withAlphaComponent(0.57).cgColor
        edge.fillColor = nil
        lens.addSublayer(edge)
        layer?.addSublayer(lens)
        let image = NSImageView(frame: bounds.insetBy(dx: 19, dy: 19))
        image.image = NSImage(systemSymbolName: "cursorarrow", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 21, weight: .bold))
        image.contentTintColor = NSColor(srgbRed: 0.04, green: 0.12, blue: 0.24, alpha: 0.94)
        image.setAccessibilityElement(false)
        addSubview(image)
        setAccessibilityLabel("Show command field")
        toolTip = "Talk or type"
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    func breathe(_ active: Bool) {
        let key = "breathing"
        guard active, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            lens.removeAnimation(forKey: key)
            return
        }
        if lens.animation(forKey: key) != nil { return }
        let pulse = CABasicAnimation(keyPath: "transform.scale")
        pulse.fromValue = 0.965
        pulse.toValue = 1.046
        pulse.duration = 0.76
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        pulse.repeatCount = .infinity
        pulse.autoreverses = true
        lens.add(pulse, forKey: key)
    }

    required init?(coder: NSCoder) { nil }
}

@MainActor
final class SkydiveHUD: NSObject, NSTextFieldDelegate, NSWindowDelegate {
    private let composer = HUDPanel(title: "Control computer", size: CGSize(width: 276, height: 48), acceptsText: true)
    private let badge = HUDPanel(title: "Task status", size: CGSize(width: 110, height: 31))
    private let orb = HUDPanel(title: "Voice", size: CGSize(width: 64, height: 64))
    private let glass = HUDGlass(badge: false)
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
    private var busy = false
    private var message = ""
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
        let strip = HUDGlass(badge: true)
        badge.contentView = strip
        glass.onMoved = { [weak self] in self?.snapAfterDrag() }
        strip.onMoved = { [weak self] in self?.snapAfterDrag() }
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
        for item in [field, microphone, stop] { glass.addSubview(item) }
        strip.addSubview(status)
        strip.addSubview(miniStop)
        NotificationCenter.default.addObserver(self, selector: #selector(displaysChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    @objc private func halt() { onStop?() }
    @objc private func toggleVoice() { onVoice?() }
    @objc private func displaysChanged() { arrange(animated: false) }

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
        arrange(animated: false)
    }

    func close() {
        NotificationCenter.default.removeObserver(self)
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
        if clearDraft { field.stringValue = "" }
        if composer.isKeyWindow {
            composer.orderOut(nil)
            if visible && !compact { composer.orderFrontRegardless() }
        }
        updateFrames()
    }

    func present(_ text: String, voice: Bool, busy: Bool, compact: Bool, animated: Bool = true) {
        self.message = text
        self.voice = voice
        self.busy = busy
        self.compact = compact && !hasFocus && field.stringValue.isEmpty && !text.isEmpty
        status.stringValue = text
        status.toolTip = text
        arrange(animated: animated)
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

    func controlTextDidChange(_ obj: Notification) { arrange(animated: false) }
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

    private func arrange(animated: Bool) {
        guard let area = screen?.visibleFrame else { return }
        resizing = true
        defer { resizing = false; updateFrames() }
        let active = busy || voice
        let contents = field.currentEditor()?.string ?? field.stringValue
        let body = min(520, max(268, ceil((contents as NSString).size(withAttributes: [.font: field.font!]).width)
                                  + (active ? 110 : 78)))
        let w = min(body + 8, area.width - 16)
        let label = min(480, max(84, ceil(status.intrinsicContentSize.width) + (active ? 48 : 28)))
        let top = area.maxY - 9
        let maxWidth = max(compact ? 0 : w, label)
        let center = area.minX + maxWidth / 2 + 12 + position * (area.width - maxWidth - 24)
        func frame(_ width: CGFloat, _ height: CGFloat, _ offset: CGFloat) -> CGRect {
            CGRect(x: (center - width / 2).rounded(), y: top - offset - height, width: width, height: height)
        }
        let folding = compact != !composer.isVisible
        let showStatus = visible && !message.isEmpty
        let showOrb = showStatus && active
        let y: CGFloat = compact ? 0 : 48
        let animate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        var changed = false
        func place(_ panel: HUDPanel, _ frame: CGRect, _ shown: Bool) {
            if shown != panel.isVisible {
                changed = true
                if shown {
                    panel.setFrame(frame, display: true)
                    panel.orderFrontRegardless()
                    if animate {
                        let spring = CASpringAnimation(keyPath: "transform.scale")
                        spring.fromValue = panel === composer ? 0.8 : 0.52
                        spring.toValue = 1
                        spring.duration = 0.41
                        spring.damping = 21
                        spring.stiffness = 290
                        panel.contentView?.layer?.add(spring, forKey: "appear")
                    }
                } else {
                    panel.orderOut(nil)
                }
            } else if frame != panel.frame {
                if animate && folding && panel.isVisible {
                    NSAnimationContext.runAnimationGroup { transaction in
                        transaction.duration = 0.37
                        transaction.timingFunction = CAMediaTimingFunction(controlPoints: 0.21, 0.86, 0.3, 1.08)
                        panel.animator().setFrame(frame, display: true)
                    }
                } else { panel.setFrame(frame, display: true) }
            }
        }
        place(composer, frame(w, 48, 0), visible && !compact)
        place(orb, frame(64, 64, y), showOrb)
        place(badge, frame(label, 31, y + (showOrb ? 53 : 1)), showStatus)
        pearl.breathe(showOrb && !message.hasPrefix("Waiting"))
        if changed { ScreenCapturePipeline.overlayWindowsDidChange() }

        let micX = w - (active ? 57 : 25)
        field.frame = CGRect(x: 19, y: 14, width: micX - 39, height: 20)
        field.placeholderAttributedString = NSAttributedString(string: voice ? "Talk or type" : "Control computer",
            attributes: [.foregroundColor: placeholderColor, .font: field.font!])
        microphone.frame = CGRect(x: micX - 16, y: 6, width: 32, height: 36)
        microphone.image = NSImage(systemSymbolName: voice ? "waveform" : "mic", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 17, weight: .medium))
        microphone.contentTintColor = .labelColor
        stop.frame = CGRect(x: w - 43, y: 5, width: 38, height: 38)
        stop.isHidden = !active
        status.alignment = active ? .left : .center
        status.frame = CGRect(x: active ? 12 : 8, y: 7, width: label - (active ? 43 : 16), height: 17)
        miniStop.frame = CGRect(x: label - 29, y: 0, width: 28, height: 31)
        miniStop.isHidden = !active
    }
}
