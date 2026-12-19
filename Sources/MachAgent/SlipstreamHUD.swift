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

/// Colors are sRGB components so the values stay plain data that any
/// isolation domain can read and checks can compare.
package struct HUDOrbPalette: Sendable, Equatable {
    package var light: SIMD3<Double>
    package var depth: SIMD3<Double>
    package var haloOpacity: Double
    /// Seconds per silhouette turn; zero keeps the contour still.
    package var rotationPeriod: Double

    @MainActor
    fileprivate func color(_ rgb: SIMD3<Double>, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: alpha)
    }
}

extension HUDPhase {
    /// Pearl glass at rest, teal while listening, violet while thinking,
    /// electric blue while acting and warm amber while paused.
    var palette: HUDOrbPalette {
        switch self {
        case .idle:
            HUDOrbPalette(light: [0.88, 0.94, 0.98], depth: [0.60, 0.72, 0.84], haloOpacity: 0.32, rotationPeriod: 0)
        case .listening:
            HUDOrbPalette(light: [0.20, 0.95, 0.90], depth: [0.00, 0.60, 0.76], haloOpacity: 0.78, rotationPeriod: 23)
        case .thinking:
            HUDOrbPalette(light: [0.70, 0.56, 1.00], depth: [0.33, 0.22, 0.92], haloOpacity: 0.86, rotationPeriod: 9)
        case .acting:
            HUDOrbPalette(light: [0.16, 0.82, 1.00], depth: [0.03, 0.37, 1.00], haloOpacity: 1, rotationPeriod: 15)
        case .paused:
            HUDOrbPalette(light: [1.00, 0.73, 0.23], depth: [0.96, 0.48, 0.09], haloOpacity: 0.38, rotationPeriod: 0)
        }
    }

    var spokenName: String {
        switch self {
        case .idle: "Ready"
        case .listening: "Listening"
        case .thinking: "Thinking"
        case .acting: "Working"
        case .paused: "Paused"
        }
    }
}

/// Shared motion language: a fast departure that settles without a snap.
package enum HUDMotion {
    package static let controlPoints: (Float, Float, Float, Float) = (0.22, 1.0, 0.36, 1.0)
    package static let morphDuration: TimeInterval = 0.32
    package static let crossfadeDuration: TimeInterval = 0.34
    package static let fadeDuration: TimeInterval = 0.22

    package static func settle() -> CAMediaTimingFunction {
        let p = controlPoints
        return CAMediaTimingFunction(controlPoints: p.0, p.1, p.2, p.3)
    }

    @MainActor
    package static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
}

/// The last submitted prompts, newest last, with shell-style recall. The
/// unsent draft is kept aside while browsing and returned past the newest entry.
package struct PromptHistory: Sendable, Equatable {
    package static let defaultCapacity = 30
    package let capacity: Int
    package private(set) var entries: [String] = []
    private var cursor: Int?
    private var draft: String?

    package init(capacity: Int = defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    package var isBrowsing: Bool { cursor != nil }

    package mutating func record(_ prompt: String) {
        endBrowsing()
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if entries.last != text { entries.append(text) }
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
    }

    /// One step older. `current` is saved as the draft on the first step.
    /// Returns nil when there is nothing older to show.
    package mutating func previous(current: String) -> String? {
        guard !entries.isEmpty else { return nil }
        let index: Int
        if let cursor {
            guard cursor > 0 else { return nil }
            index = cursor - 1
        } else {
            draft = current
            index = entries.count - 1
        }
        cursor = index
        return entries[index]
    }

    /// One step newer; past the newest entry the saved draft comes back.
    /// Returns nil when not browsing.
    package mutating func next() -> String? {
        guard let cursor else { return nil }
        if cursor + 1 < entries.count {
            self.cursor = cursor + 1
            return entries[cursor + 1]
        }
        let restored = draft ?? ""
        endBrowsing()
        return restored
    }

    package mutating func endBrowsing() {
        cursor = nil
        draft = nil
    }
}

/// Exponential moving average for microphone RMS. Rises quickly so speech
/// onsets feel immediate and falls gently so the orb breathes, not flickers.
package struct AudioLevelSmoother: Sendable, Equatable {
    package let attack: Float
    package let release: Float
    package private(set) var value: Float = 0

    package init(attack: Float = 0.55, release: Float = 0.16) {
        self.attack = min(1, max(0.01, attack))
        self.release = min(1, max(0.01, release))
    }

    @discardableResult
    package mutating func feed(_ sample: Float) -> Float {
        let x = sample.isFinite ? min(1, max(0, sample)) : 0
        value += (x - value) * (x > value ? attack : release)
        if x == 0 && value < 0.001 { value = 0 }
        value = min(1, max(0, value))
        return value
    }

    package mutating func reset() { value = 0 }
}

/// Short, single-line telemetry such as `⚡ Blender` or `142 ms`.
package enum HUDLiveBadge {
    package static let maxLength = 18

    package static func format(_ text: String?) -> String? {
        guard let text else { return nil }
        let words = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
        guard !words.isEmpty else { return nil }
        let line = words.joined(separator: " ")
        guard line.count > maxLength else { return line }
        return String(line.prefix(maxLength - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    package static func latency(milliseconds: Double) -> String? {
        guard milliseconds.isFinite, milliseconds >= 0 else { return nil }
        if milliseconds >= 10_000 { return String(format: "%.0f s", milliseconds / 1000) }
        if milliseconds >= 1000 { return String(format: "%.1f s", milliseconds / 1000) }
        return "\(Int(milliseconds.rounded())) ms"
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
        sharingType = ScreenCapturePipeline.preferredWindowSharingType
    }

    // When a nonactivating panel borrows focus, its app may not own
    // the system menu bar. Keep the same shortcuts in its field editor.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let editor = firstResponder as? NSTextView, editor.isFieldEditor {
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let key = event.charactersIgnoringModifiers?.lowercased()
            if mods == [.command, .shift], key == "z" {
                editor.undoManager?.redo()
                return true
            }
            if mods == .command {
                switch key {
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
        }
        return super.performKeyEquivalent(with: event)
    }
}

private final class ComposerField: NSTextField {
    override var needsPanelToBecomeKey: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class FirstMouseButton: NSButton {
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
    var onDragBegan: (() -> Void)?
    var onMoved: (() -> Void)?
    var onClicked: (() -> Void)?

    override var needsPanelToBecomeKey: Bool { !badge }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit.isDescendant(of: material) ? self : hit
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        // Acquire focus on the very first press inside the capsule before tracking drag.
        if !badge { onClicked?() }
        let start = event.locationInWindow
        var dragged = false
        window.trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: 1.5, mode: .eventTracking) { next, stop in
            guard let next else { stop.pointee = true; return }
            if next.type == .leftMouseUp {
                stop.pointee = true
            } else if hypot(next.locationInWindow.x - start.x, next.locationInWindow.y - start.y) >= 6 {
                dragged = true
                stop.pointee = true
            }
        }
        if dragged {
            onDragBegan?()
            window.performDrag(with: event)
            onMoved?()
        } else if badge {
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
            change.duration = HUDMotion.fadeDuration
            change.timingFunction = HUDMotion.settle()
            layer.add(change, forKey: "opacity")
        }
        withoutLayerActions {
            fade(sheen, to: (dark ? 0.42 : 0.68) + (hovered ? 0.22 : 0))
            fade(rim, to: focused ? 0.94 : hovered ? 0.34 : 0)
        }
    }

    /// A brief brightening of the top light, layered over whatever the
    /// hover and focus states are doing, to acknowledge Return.
    func pressSheen() {
        guard !HUDMotion.reduceMotion else { return }
        let flash = CABasicAnimation(keyPath: "opacity")
        flash.isAdditive = true
        flash.fromValue = 0.45
        flash.toValue = 0
        flash.duration = 0.3
        flash.timingFunction = HUDMotion.settle()
        sheen.add(flash, forKey: "press")
        let dip = CAKeyframeAnimation(keyPath: "opacity")
        dip.isAdditive = true
        dip.values = [0, 0.5, 0]
        dip.keyTimes = [0, 0.25, 1]
        dip.duration = 0.3
        rim.add(dip, forKey: "press")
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
    private var turnPeriod: Double = 0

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

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    func show(_ next: HUDPhase, animated: Bool) {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard phase != next || reduced != reduce else { return }
        let blend = animated && !reduce
        phase = next
        reduced = reduce
        let paused = next == .paused
        let listening = next == .listening
        let acting = next == .acting
        let palette = next.palette
        let light = palette.color(palette.light)
        let depth = palette.color(palette.depth)
        func crossfade(_ layer: CALayer, _ key: String, to value: Any) {
            let previous = layer.presentation()?.value(forKeyPath: key) ?? layer.value(forKeyPath: key)
            layer.setValue(value, forKeyPath: key)
            layer.removeAnimation(forKey: key)
            guard blend, let previous else { return }
            let transition = CABasicAnimation(keyPath: key)
            transition.fromValue = previous
            transition.toValue = value
            transition.duration = HUDMotion.crossfadeDuration
            transition.timingFunction = HUDMotion.settle()
            layer.add(transition, forKey: key)
        }
        setLevel(0)
        withoutLayerActions {
            crossfade(lens, "colors",
                      to: [NSColor.white.withAlphaComponent(0.98).cgColor, light.cgColor, depth.cgColor, light.cgColor])
            crossfade(edge, "lineWidth", to: acting ? 4 : 2.5)
            crossfade(edge, "opacity", to: acting ? 0.95 : 0.65)
            crossfade(halo, "colors", to: [light.cgColor, light.cgColor, light.withAlphaComponent(0).cgColor])
            crossfade(halo, "opacity", to: palette.haloOpacity)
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
            turnPeriod = 0
            return
        }
        let period = palette.rotationPeriod > 0 ? palette.rotationPeriod : 23
        if scallop.animation(forKey: "turn") == nil || turnPeriod != period {
            // Continue from the visible angle so a tempo change never jumps.
            let t = scallop.presentation()?.affineTransform() ?? scallop.affineTransform()
            let angle = atan2(t.b, t.a)
            withoutLayerActions {
                for shape in [scallop, edge] {
                    shape.setAffineTransform(CGAffineTransform(rotationAngle: angle))
                    shape.removeAnimation(forKey: "turn")
                }
            }
            let turn = CABasicAnimation(keyPath: "transform.rotation.z")
            turn.byValue = 2 * Double.pi
            turn.duration = period
            turn.repeatCount = .infinity
            scallop.add(turn, forKey: "turn")
            edge.add(turn, forKey: "turn")
            turnPeriod = period
        }
        if lens.animation(forKey: "breathe") == nil {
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
        guard dt.isFinite, dt > 0 else { return }
        let clampedDt = min(0.05, dt)
        let frequency: CGFloat = 36
        let offset = value - target
        let slope = velocity + frequency * offset
        let decay = exp(-frequency * clampedDt)
        value = target + (offset + slope * clampedDt) * decay
        velocity = (velocity - frequency * slope * clampedDt) * decay
        if !value.isFinite || !velocity.isFinite || (abs(value - target) < 0.15 && abs(velocity) < 6) {
            self = HUDSpring(target)
        }
    }
}

@MainActor
private final class DisplayLinkProxy: NSObject {
    weak var owner: SlipstreamHUD?
    init(owner: SlipstreamHUD) { self.owner = owner }
    @objc func tick(_ link: CADisplayLink) { owner?.tick(link) }
}

@MainActor
final class SlipstreamHUD: NSObject, NSTextFieldDelegate, NSWindowDelegate {
    private let composer = HUDPanel(title: "Slipstream", size: CGSize(width: 276, height: 48), acceptsText: true)
    private let badge = HUDPanel(title: "Task status", size: CGSize(width: 110, height: 31))
    private let orb = HUDPanel(title: "Voice", size: CGSize(width: VoiceOrb.diameter, height: VoiceOrb.diameter))
    private let glass = HUDGlass(badge: false)
    private let strip = HUDGlass(badge: true)
    private let field = ComposerField()
    private let microphone = FirstMouseButton()
    private let stop = StopDisk()
    private let miniStop = StopDisk()
    private let status = NSTextField(labelWithString: "")
    private let liveChip = NSTextField(labelWithString: "")
    private let pearl = VoiceOrb()
    private var position: CGFloat = 0.5
    private var display: NSScreen?
    private var compact = false
    private var voice = false
    private var phase: HUDPhase = .idle
    private var active: Bool { phase != .idle || voice }
    private var width = HUDSpring(276)
    private var stackOffset = HUDSpring(48)
    private var badgeWidth: CGFloat = 110
    private var badgeSpan = HUDSpring(110)
    private var history = PromptHistory()
    private var recalling = false
    private var smoother = AudioLevelSmoother()
    private(set) var liveBadge: String?
    private var displayLink: CADisplayLink?
    private var lastFrame: CFTimeInterval = 0
    private var sampleTime: CFTimeInterval = 0
    private var inputLevel: CGFloat = 0
    private var level: CGFloat = 0
    private var resizing = false
    private var draggingPanel = false
    private var wasDragged = false
    private var fadeGenerations: [ObjectIdentifier: UInt64] = [:]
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
        glass.onDragBegan = { [weak self] in
            self?.draggingPanel = true
            self?.wasDragged = true
        }
        glass.onMoved = { [weak self] in
            self?.draggingPanel = false
            self?.snapAfterDrag()
        }
        glass.onClicked = { [weak self] in self?.expand() }
        strip.onDragBegan = { [weak self] in
            self?.draggingPanel = true
            self?.wasDragged = true
        }
        strip.onMoved = { [weak self] in
            self?.draggingPanel = false
            self?.snapAfterDrag()
        }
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
        microphone.toolTip = "Switch voice and text (⌃⌥D)"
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
        liveChip.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        liveChip.alignment = .center
        liveChip.textColor = .secondaryLabelColor
        liveChip.lineBreakMode = .byTruncatingTail
        liveChip.maximumNumberOfLines = 1
        liveChip.wantsLayer = true
        liveChip.layer?.cornerRadius = 8
        liveChip.layer?.borderWidth = 0.5
        liveChip.isHidden = true
        field.autoresizingMask = [.width]
        microphone.autoresizingMask = [.minXMargin]
        stop.autoresizingMask = [.minXMargin]
        for item in [field, microphone, stop] { glass.addSubview(item) }
        strip.addSubview(status)
        strip.addSubview(liveChip)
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

    isolated deinit {
        stopFrames()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    func show(focus: Bool = false, recenter: Bool = false) {
        if recenter || display == nil {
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
        composer.becomesKeyOnlyIfNeeded = false
        composer.orderFrontRegardless()
        composer.makeKeyAndOrderFront(nil)
        if !composer.isKeyWindow {
            NSApp.activate(ignoringOtherApps: true)
            composer.makeKeyAndOrderFront(nil)
        }
        composer.makeFirstResponder(field)
        updateFrames()
    }

    func releaseEditor(clearDraft: Bool = false) {
        composer.makeFirstResponder(nil)
        composer.becomesKeyOnlyIfNeeded = true
        if clearDraft {
            history.endBrowsing()
            field.stringValue = ""
            arrange(animated: true)
        }
        if composer.isKeyWindow {
            composer.resignKey()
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
        if phase == .listening { voice = true }
        arrange(animated: true)
    }

    func setVoiceActive(_ active: Bool) {
        guard voice != active else { return }
        voice = active
        if !active && phase == .listening { phase = .idle }
        arrange(animated: true)
    }

    /// Accept normalized RMS values from the audio producer. Samples pass
    /// through an EMA first; an interrupted stream releases naturally even if
    /// its last sample was a peak.
    func setAudioLevel(_ rms: Float) {
        guard visible, phase == .listening, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            smoother.reset()
            return
        }
        inputLevel = CGFloat(smoother.feed(rms))
        sampleTime = CACurrentMediaTime()
        if inputLevel > 0 { startFrames() }
    }

    /// A small telemetry chip beside the status text while a task runs,
    /// such as `⚡ Blender` or `142 ms`. Pass nil to remove it.
    func setLiveBadge(_ text: String?) {
        let next = HUDLiveBadge.format(text)
        guard next != liveBadge else { return }
        liveBadge = next
        if let next { liveChip.stringValue = next }
        arrange(animated: true)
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
        // Editing a recalled prompt makes it the new draft.
        if !recalling { history.endBrowsing() }
        retargetWidth()
    }

    private func retargetWidth() {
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
        switch selector {
        case #selector(NSResponder.moveUp(_:)):
            if let recalled = history.previous(current: textView.string) {
                replaceDraft(recalled, in: textView)
                return true
            }
            // At the oldest entry stay put; with no history keep the default caret move.
            return history.isBrowsing
        case #selector(NSResponder.moveDown(_:)):
            guard let recalled = history.next() else { return false }
            replaceDraft(recalled, in: textView)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            // First Escape clears a draft; on an empty field it lets go of
            // focus. The global double-Escape stop still sees both presses.
            history.endBrowsing()
            if textView.string.isEmpty {
                releaseEditor()
            } else {
                replaceDraft("", in: textView)
            }
            return true
        case #selector(NSResponder.insertNewline(_:)):
            let text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return true }
            glass.pressSheen()
            history.record(text)
            releaseEditor()
            field.stringValue = ""
            arrange(animated: false)
            onSubmit?(text)
            return true
        default:
            return false
        }
    }

    /// Swaps the editor contents as one undoable change and parks the caret
    /// at the end, the way a launcher's recall feels.
    private func replaceDraft(_ text: String, in textView: NSTextView) {
        recalling = true
        defer { recalling = false }
        let whole = NSRange(location: 0, length: (textView.string as NSString).length)
        if textView.shouldChangeText(in: whole, replacementString: text) {
            textView.replaceCharacters(in: whole, with: text)
            textView.didChangeText()
        } else {
            textView.string = text
        }
        textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        textView.scrollRangeToVisible(textView.selectedRange())
        retargetWidth()
    }

    func updateFrames() {
        onUpdate?(panels.filter(\.isVisible).map(\.frame), composer.isKeyWindow)
    }

    func windowDidMove(_ notification: Notification) {
        guard !resizing else { return }
        updateFrames()
        guard draggingPanel, NSEvent.pressedMouseButtons != 0, let moved = notification.object as? NSPanel,
              let area = moved.screen?.visibleFrame else { return }
        wasDragged = true
        let x = (moved.frame.midX - area.minX) / max(1, area.width)
        position = x < 0.33 ? 0 : x > 0.67 ? 1 : 0.5
        display = moved.screen
    }

    func snapAfterDrag() {
        guard wasDragged else { return }
        wasDragged = false
        draggingPanel = false
        arrange(animated: true)
    }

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
        let proxy = DisplayLinkProxy(owner: self)
        let link = screen.displayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
        let fps = Float(min(120, max(1, screen.maximumFramesPerSecond)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, fps), maximum: fps, preferred: fps)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopFrames() {
        displayLink?.invalidate()
        displayLink = nil
    }

    fileprivate func tick(_ link: CADisplayLink) {
        let now = link.targetTimestamp
        let rawDt = now - lastFrame
        let dt = rawDt.isFinite ? max(0.001, min(0.05, rawDt)) : (1.0 / 60.0)
        lastFrame = now
        if width.moving || stackOffset.moving || badgeSpan.moving {
            width.advance(dt)
            stackOffset.advance(dt)
            badgeSpan.advance(dt)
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
        if inputLevel == 0 && level == 0 { smoother.reset() }
        if !width.moving && !stackOffset.moving && !badgeSpan.moving && level == 0 && inputLevel == 0 { stopFrames() }
    }

    private func positionPanels(in area: CGRect) {
        resizing = true
        defer { resizing = false }
        let w = width.value.rounded()
        let pill = badgeSpan.value.rounded()
        let rest = compact ? pill : min(276, area.width - 24)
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
        place(badge, width: pill, offset: y + (active ? VoiceOrb.diameter + 5 : 1), center: axis)
        layoutStrip()
    }

    /// Lays the status pill out against its current, possibly animating, width.
    private func layoutStrip() {
        let w = badge.frame.width
        let chip = liveChipWidth
        let trailing: CGFloat = active ? 31 : 8
        withoutLayerActions {
            status.frame = CGRect(x: active ? 12 : 8, y: 7,
                                  width: max(1, w - (active ? 12 : 8) - trailing - (chip > 0 ? chip + 6 : 0)),
                                  height: 17)
            liveChip.frame = CGRect(x: w - trailing - chip, y: 7, width: max(1, chip), height: 17)
            miniStop.frame = CGRect(x: w - 29, y: 0, width: 28, height: 31)
        }
    }

    private var liveChipWidth: CGFloat {
        guard active, liveBadge != nil else { return 0 }
        return min(132, ceil(liveChip.intrinsicContentSize.width) + 14)
    }

    /// Opacity changes ride the shared settle curve; Reduce Motion lands them instantly.
    private func fade(_ view: NSView, visible shown: Bool, animated: Bool) {
        let key = ObjectIdentifier(view)
        let generation = (fadeGenerations[key] ?? 0) &+ 1
        fadeGenerations[key] = generation
        let target: CGFloat = shown ? 1 : 0
        if !shown && view.isHidden { return }
        if shown && !view.isHidden && view.alphaValue == 1 { return }
        guard animated else {
            view.isHidden = !shown
            view.alphaValue = 1
            return
        }
        if shown && view.isHidden {
            view.alphaValue = 0
            view.isHidden = false
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = HUDMotion.fadeDuration
            context.timingFunction = HUDMotion.settle()
            view.animator().alphaValue = target
        }, completionHandler: { [weak self, weak view] in
            Task { @MainActor in
                guard let self, let view, self.fadeGenerations[key] == generation,
                      !shown, view.alphaValue == 0 else { return }
                view.isHidden = true
                view.alphaValue = 1
            }
        })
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
        let chipRoom = liveChipWidth > 0 ? liveChipWidth + 6 : 0
        badgeWidth = min(area.width - 24, 480,
                         max(84, ceil(status.intrinsicContentSize.width) + (active ? 48 : 28) + chipRoom))
        if animate && badge.isVisible && showStatus { badgeSpan.target = badgeWidth }
        else { badgeSpan = HUDSpring(badgeWidth) }
        if !visible || phase != .listening || reduce {
            inputLevel = 0
            level = 0
            smoother.reset()
        }
        if width.moving || stackOffset.moving || badgeSpan.moving { startFrames() }
        else if inputLevel == 0 && level == 0 { stopFrames() }

        // Retire the previous stack before moving a badge into the orb's slot.
        // Publish one coherent set of input regions after all panels are placed.
        let states = [(composer, visible && !compact), (orb, showOrb), (badge, showStatus)]
        let changes = states.filter { $0.0.isVisible != $0.1 }
        for (panel, shown) in changes where !shown {
            panel.contentView?.layer?.removeAnimation(forKey: "appear")
            panel.contentView?.layer?.removeAnimation(forKey: "glide")
            panel.orderOut(nil)
            panel.alphaValue = 1
        }
        pearl.show(showOrb ? phase : .idle, animated: animate)
        pearl.setAccessibilityValue(phase.spokenName)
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
        stop.isEnabled = active
        miniStop.isEnabled = active
        fade(stop, visible: active, animated: animate && composer.isVisible)
        status.alignment = active ? .left : .center
        fade(miniStop, visible: active, animated: animate && badge.isVisible)
        fade(liveChip, visible: liveChipWidth > 0, animated: animate && badge.isVisible)
        effectiveChipColors()
        layoutStrip()

        for (panel, shown) in changes where shown {
            guard animate else {
                panel.alphaValue = 1
                panel.orderFrontRegardless()
                continue
            }
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = HUDMotion.fadeDuration
                context.timingFunction = HUDMotion.settle()
                panel.animator().alphaValue = 1
            }
            let spring = CASpringAnimation(keyPath: "transform.scale")
            spring.fromValue = panel === composer ? 0.94 : 0.8
            spring.toValue = 1
            spring.duration = 0.41
            spring.damping = 25
            spring.stiffness = 320
            panel.contentView?.layer?.add(spring, forKey: "appear")
            // Settle down from the edge the stack hangs from.
            let glide = CABasicAnimation(keyPath: "transform.translation.y")
            glide.fromValue = 5
            glide.toValue = 0
            glide.duration = HUDMotion.morphDuration
            glide.timingFunction = HUDMotion.settle()
            panel.contentView?.layer?.add(glide, forKey: "glide")
        }
        if !changes.isEmpty { ScreenCapturePipeline.overlayWindowsDidChange() }
        updateFrames()
    }

    private func effectiveChipColors() {
        strip.effectiveAppearance.performAsCurrentDrawingAppearance {
            liveChip.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
            liveChip.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        }
    }
}
