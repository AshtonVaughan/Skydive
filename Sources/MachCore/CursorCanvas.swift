import AppKit
import QuartzCore

@MainActor
private final class CursorPanel: NSPanel {
    override var canBecomeMain: Bool { false }
    override var canBecomeKey: Bool { false }
    override func constrainFrameRect(_ rect: NSRect, to screen: NSScreen?) -> NSRect { rect }
}

/// A frosted capsule. The host carries the shadow; the clip view carries a
/// spring-animated rounded mask so the width can glide between labels while
/// the glass underneath is simply sized to the wider of the two.
@MainActor
private final class Pill {
    let host: NSView
    let clip: NSView
    let glass: NSVisualEffectView
    let tint: CAGradientLayer
    let rim: CAShapeLayer
    let mask: CAShapeLayer
    let label: NSTextField
    var size: CGSize
    var text: String

    init(host: NSView, clip: NSView, glass: NSVisualEffectView, tint: CAGradientLayer, rim: CAShapeLayer,
         mask: CAShapeLayer, label: NSTextField, size: CGSize, text: String) {
        self.host = host
        self.clip = clip
        self.glass = glass
        self.tint = tint
        self.rim = rim
        self.mask = mask
        self.label = label
        self.size = size
        self.text = text
    }
}

/// One transparent sheet per display. Keep the glass surfaces small. Only the
/// status and callout text use behind-window sampling, never the whole sheet.
@MainActor
final class CursorCanvas {
    let panel: NSPanel
    private let geometry: CursorGeometry
    private let root: NSView
    private let ink = CALayer()
    private let pointer = CALayer()
    private let rate: CAFrameRateRange
    private let fps: Double
    private let scale: CGFloat
    private var pill: Pill?
    private weak var comet: CALayer?
    private weak var tether: CAShapeLayer?
    private weak var anchor: CALayer?
    private let sky = NSColor(srgbRed: 56/255, green: 189/255, blue: 248/255, alpha: 1)
    private let blue = NSColor(srgbRed: 37/255, green: 99/255, blue: 235/255, alpha: 1)
    private let cyan = NSColor(srgbRed: 0.55, green: 0.95, blue: 1, alpha: 1)
    private let frost = NSColor(srgbRed: 0.66, green: 0.95, blue: 1, alpha: 1)
    private static let pillHeight: CGFloat = 32
    private static let pillRadius: CGFloat = 16

    var globalBounds: CGRect {
        let frame = geometry.frame
        return CGRect(x: frame.minX, y: geometry.primaryHeight - frame.maxY,
                      width: frame.width, height: frame.height)
    }

    init(screen: NSScreen, primaryHeight: CGFloat) {
        geometry = CursorGeometry(frame: screen.frame, primaryHeight: primaryHeight)
        scale = screen.backingScaleFactor
        // 60, 75, 120 Hz: every keyframe lands on a native vsync.
        let native = Float(min(120, max(1, screen.maximumFramesPerSecond)))
        rate = CAFrameRateRange(minimum: min(60, native), maximum: native, preferred: native)
        fps = Double(native)
        panel = CursorPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.title = "Slipstream Cursor"
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.sharingType = ScreenCapturePipeline.preferredWindowSharingType
        panel.isReleasedWhenClosed = false
        panel.isExcludedFromWindowsMenu = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.appearance = NSAppearance(named: .darkAqua)
        root = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        root.setAccessibilityElement(false)
        root.wantsLayer = true
        panel.contentView = root
        panel.setFrame(screen.frame, display: false)
        ink.frame = root.bounds
        root.layer?.addSublayer(ink)
        configurePointer()
        root.layer?.addSublayer(pointer)
    }

    private func configurePointer() {
        // The tip is the layer's anchor. A rounded inner fork keeps the narrow
        // white stem distinct even on a 1x display. Tilt and press rotate and
        // scale about the tip, so the hotspot never drifts.
        pointer.name = "Slipstream pointer"
        pointer.bounds = CGRect(x: 0, y: 0, width: 28, height: 34)
        pointer.anchorPoint = CGPoint(x: 2.0/28, y: 32.0/34)
        pointer.opacity = 0
        pointer.zPosition = 2
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 2, y: 32))
        path.addLine(to: CGPoint(x: 24, y: 16))
        path.addQuadCurve(to: CGPoint(x: 23.5, y: 14.4), control: CGPoint(x: 25.4, y: 14.6))
        path.addLine(to: CGPoint(x: 15, y: 14))
        path.addLine(to: CGPoint(x: 20.1, y: 4.3))
        path.addLine(to: CGPoint(x: 14.6, y: 1.6))
        path.addLine(to: CGPoint(x: 9.7, y: 11.3))
        path.addLine(to: CGPoint(x: 4.2, y: 5.1))
        path.addQuadCurve(to: CGPoint(x: 2.7, y: 5.8), control: CGPoint(x: 2.8, y: 3.9))
        path.closeSubpath()
        // The wide cyan aura and tighter blue contact shadow share a fixed
        // silhouette, avoiding an alpha pass over the moving sublayers.
        pointer.shadowPath = path
        pointer.shadowColor = sky.cgColor
        pointer.shadowRadius = 11
        pointer.shadowOpacity = 0.68
        pointer.shadowOffset = .zero
        let face = CAShapeLayer()
        face.frame = pointer.bounds
        face.path = path
        face.contentsScale = scale
        face.fillColor = NSColor.white.cgColor
        face.shadowPath = path
        face.shadowColor = blue.cgColor
        face.shadowRadius = 3.5
        face.shadowOpacity = 0.9
        face.shadowOffset = CGSize(width: 0, height: -1)
        pointer.addSublayer(face)
        let edge = CAGradientLayer()
        edge.frame = pointer.bounds
        edge.colors = [blue.cgColor, sky.cgColor, NSColor(srgbRed: 0.39, green: 0.95, blue: 1, alpha: 1).cgColor]
        edge.locations = [0, 0.65, 1]
        edge.startPoint = CGPoint(x: 0.7, y: 0)
        edge.endPoint = CGPoint(x: 0.3, y: 1)
        let mask = CAShapeLayer()
        mask.frame = pointer.bounds
        mask.path = path
        mask.fillColor = nil
        mask.lineWidth = 2.2
        mask.lineJoin = .round
        mask.contentsScale = scale
        mask.strokeColor = NSColor.white.cgColor
        edge.mask = mask
        pointer.addSublayer(edge)
    }

    var presentedTip: CGPoint? {
        guard panel.isVisible, let layer = pointer.presentation(), layer.opacity > 0 else { return nil }
        return geometry.global(layer.position)
    }

    private func show() {
        if !panel.isVisible {
            panel.orderFrontRegardless()
            ScreenCapturePipeline.overlayWindowsDidChange()
        }
    }

    func fadeOut(duration: TimeInterval) {
        guard panel.isVisible, let layer = root.layer else { return }
        tween("opacity", from: 1, to: 0, duration: duration, on: layer)
    }

    func clear() {
        if panel.isVisible {
            panel.orderOut(nil)
            ScreenCapturePipeline.overlayWindowsDidChange()
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.layer?.removeAllAnimations()
        root.layer?.opacity = 1
        pointer.removeAllAnimations()
        ink.sublayers?.forEach { $0.removeFromSuperlayer() }
        root.subviews.forEach { $0.removeFromSuperview() }
        pill = nil
        CATransaction.commit()
    }

    // MARK: - Animation primitives

    private static let glide = CAMediaTimingFunction(controlPoints: 0.16, 0.84, 0.3, 1)

    private func tween(_ key: String, from: Any, to: Any, duration: TimeInterval, delay: TimeInterval = 0,
                       timing: CAMediaTimingFunction = CAMediaTimingFunction(name: .easeOut), on layer: CALayer,
                       forKey name: String? = nil) {
        guard duration > 0 else { return }
        let anim = CABasicAnimation(keyPath: key)
        anim.fromValue = from
        anim.toValue = to
        anim.duration = duration
        anim.preferredFrameRateRange = rate
        anim.timingFunction = timing
        if delay > 0 {
            // Relative delay starts at transaction commit, just like the
            // flight, even if drawing the first label takes several frames.
            let group = CAAnimationGroup()
            anim.beginTime = delay
            group.animations = [anim]
            group.duration = delay + duration
            group.preferredFrameRateRange = rate
            layer.add(group, forKey: name ?? key)
        } else {
            layer.add(anim, forKey: name ?? key)
        }
    }

    private func tween(_ key: String, from: Any, to: Any, duration: TimeInterval, delay: TimeInterval = 0,
                       timing: CAMediaTimingFunctionName, on layer: CALayer) {
        tween(key, from: from, to: to, duration: duration, delay: delay,
              timing: CAMediaTimingFunction(name: timing), on: layer)
    }

    /// Native-cadence keyframes: values land exactly on display ticks and are
    /// joined linearly, so the compositor reproduces the sampled curve.
    private func keyframes(_ key: String, values: [Any], times: [TimeInterval], duration: TimeInterval,
                           on layer: CALayer, forKey name: String? = nil) {
        guard duration > 0, values.count > 1, values.count == times.count else { return }
        let anim = CAKeyframeAnimation(keyPath: key)
        anim.values = values
        anim.keyTimes = times.map { NSNumber(value: min(1, max(0, $0 / duration))) }
        anim.calculationMode = .linear
        anim.duration = duration
        anim.preferredFrameRateRange = rate
        layer.add(anim, forKey: name ?? key)
    }

    /// Critically damped spring, so a resize never overshoots its glass.
    private func spring(_ key: String, from: Any, to: Any, on layer: CALayer) {
        let anim = CASpringAnimation(keyPath: key)
        anim.mass = 1
        anim.stiffness = 260
        anim.damping = 2 * sqrt(260)
        anim.fromValue = from
        anim.toValue = to
        anim.duration = anim.settlingDuration
        anim.preferredFrameRateRange = rate
        layer.add(anim, forKey: key)
    }

    /// The model is always invisible at rest. Replacing an animation cannot
    /// flash a stale label, even when the annotation outlives the pointer.
    private func fade(_ layer: CALayer, duration: TimeInterval, from opacity: Float = 0) {
        layer.opacity = 0
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.keyTimes = [0, NSNumber(value: min(0.18, 0.08 / duration)),
                         NSNumber(value: max(0.70, 1 - 0.18 / duration)), 1]
        fade.values = [opacity, 1, 1, 0]
        fade.duration = duration
        fade.preferredFrameRateRange = rate
        layer.add(fade, forKey: "visibility")
    }

    /// Dissolve from whatever is on screen, then reclaim.
    private func retire(_ layer: CALayer?, badge: NSView? = nil, duration: TimeInterval = 0.16) {
        guard let layer else { return }
        let current = layer.presentation()?.opacity ?? layer.opacity
        layer.opacity = 0
        tween("opacity", from: current, to: 0, duration: duration, on: layer, forKey: "visibility")
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.02) { [weak layer, weak badge] in
            if let badge { badge.removeFromSuperview() } else { layer?.removeFromSuperlayer() }
        }
    }

    // Reclaim each transient independently, even under a continuous stream of
    // actions that keeps the panel open. Never retain a dismissed canvas.
    private func removeAfterAnimation(_ layer: CALayer, badge: NSView? = nil, after duration: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak layer, weak badge] in
            layer?.removeFromSuperlayer()
            badge?.removeFromSuperview()
        }
    }

    // MARK: - Flight

    /// Legacy entry point: a resting, minimum-jerk flight along a quadratic.
    func move(from start: CGPoint, via control: CGPoint, to end: CGPoint, text: String?,
              glide: TimeInterval, lifetime: TimeInterval) {
        move(flight: CursorFlight(start: start, control: control, end: end, duration: glide),
             text: text, lifetime: lifetime, clicks: 0, dragOrigin: nil,
             reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    /// `global` and `dragOrigin` are Quartz points shared by every display.
    func move(flight global: CursorFlight, text: String?, lifetime: TimeInterval, clicks: Int,
              dragOrigin: CGPoint?, reduced: Bool) {
        let flight = global.mapped { geometry.local($0) }
        let a = flight.start, b = flight.end
        let span = flight.duration > 0 ? flight.bounds : CGRect(origin: b, size: .zero)
        let opacity = pointer.presentation()?.opacity ?? 0
        let inside = globalBounds.contains(global.end)
        retire(comet, duration: 0.08)
        comet = nil
        pointer.removeAllAnimations()
        if text?.isEmpty ?? true || !inside { dismissPill() }
        if dragOrigin == nil { retireTether() }
        guard root.bounds.intersects(span.insetBy(dx: -48, dy: -48)) else { return }
        show()

        let frames = CursorMotion.frames(for: flight, fps: fps, click: clicks > 0, reduced: reduced)
        let total = frames.last?.time ?? 0
        let times = frames.map(\.time)
        if flight.duration > 0, !reduced, hypot(b.x - a.x, b.y - a.y) > 24 { drawComet(flight) }
        pointer.position = b
        pointer.transform = CATransform3DIdentity
        keyframes("position", values: frames.map { NSValue(point: $0.position) }, times: times,
                  duration: total, on: pointer)
        if frames.contains(where: { $0.angle != 0 || $0.scale != 1 }) {
            let transforms = frames.map { frame -> NSValue in
                let turn = CATransform3DMakeRotation(frame.angle, 0, 0, 1)
                return NSValue(caTransform3D: CATransform3DScale(turn, frame.scale, frame.scale, 1))
            }
            keyframes("transform", values: transforms, times: times, duration: total, on: pointer)
        }
        fade(pointer, duration: lifetime, from: opacity)

        if let dragOrigin {
            drawTether(from: geometry.local(dragOrigin), flight: flight, frames: frames,
                       lifetime: lifetime, reduced: reduced)
        }
        guard let text, !text.isEmpty, inside else { return }
        showPill(text, flight: flight, frames: frames, lifetime: lifetime, reduced: reduced)
    }

    // MARK: - Comet trail

    /// A tapered ribbon of short quads, dim sky blue at the tail to bright
    /// cyan at the head. Each quad's path is keyframed at the native cadence,
    /// and its width follows the local speed so it vanishes at rest.
    private func drawComet(_ flight: CursorFlight) {
        let segments = CursorMotion.trailSegments
        let total = flight.duration + CursorMotion.trailWindow
        let count = max(2, Int((total * fps).rounded(.up)) + 1)
        var paths = Array(repeating: [CGPath](), count: segments)
        for j in 0..<segments { paths[j].reserveCapacity(count) }
        var times = [TimeInterval]()
        times.reserveCapacity(count)
        for i in 0..<count {
            let t = total * Double(i) / Double(count - 1)
            times.append(t)
            let points = CursorMotion.ribbon(for: flight, at: t, segments: segments)
            for j in 0..<segments {
                let quad = CGMutablePath()
                quad.move(to: points[j])
                quad.addLine(to: points[j + 1])
                quad.addLine(to: points[segments + 2 + j])
                quad.addLine(to: points[segments + 1 + j])
                quad.closeSubpath()
                paths[j].append(quad)
            }
        }
        let box = flight.bounds.insetBy(dx: -14, dy: -14)
        let container = CALayer()
        container.bounds = box
        container.position = CGPoint(x: box.midX, y: box.midY)
        container.shadowColor = sky.cgColor
        container.shadowRadius = 4
        container.shadowOpacity = 0.85
        container.shadowOffset = .zero
        for j in 0..<segments {
            let mix = CGFloat(j + 1) / CGFloat(segments)
            let shape = CAShapeLayer()
            shape.bounds = box
            shape.position = container.position
            shape.contentsScale = scale
            shape.fillColor = NSColor(srgbRed: 0.22 + 0.33 * mix, green: 0.74 + 0.21 * mix, blue: 0.97 + 0.03 * mix,
                                      alpha: 0.06 + 0.62 * mix * mix).cgColor
            shape.path = paths[j].last
            keyframes("path", values: paths[j], times: times, duration: total, on: shape)
            container.addSublayer(shape)
        }
        ink.addSublayer(container)
        comet = container
        removeAfterAnimation(container, after: total + 0.02)
    }

    // MARK: - Drag tether

    private func tetherPath(from origin: CGPoint, to tip: CGPoint) -> CGPath {
        // A light rope: sag below the chord, proportional to its length.
        let d = hypot(tip.x - origin.x, tip.y - origin.y)
        let sag = min(36, d * 0.12)
        let path = CGMutablePath()
        path.move(to: origin)
        path.addQuadCurve(to: tip, control: CGPoint(x: (origin.x + tip.x) / 2, y: (origin.y + tip.y) / 2 - sag))
        return path
    }

    private func drawTether(from origin: CGPoint, flight: CursorFlight, frames: [CursorFrame],
                            lifetime: TimeInterval, reduced: Bool) {
        let line: CAShapeLayer
        if let tether {
            line = tether
        } else {
            line = stroke(tetherPath(from: origin, to: flight.start), width: 2)
            line.strokeColor = cyan.withAlphaComponent(0.9).cgColor
            line.shadowColor = sky.cgColor
            line.shadowRadius = 5
            line.opacity = 0
            tether = line
        }
        let lineOpacity = line.presentation()?.opacity ?? 0
        line.path = tetherPath(from: origin, to: flight.end)
        keyframes("path", values: frames.map { tetherPath(from: origin, to: $0.position) },
                  times: frames.map(\.time), duration: frames.last?.time ?? 0, on: line)
        fade(line, duration: lifetime, from: lineOpacity)

        let pin: CALayer
        if let anchor {
            pin = anchor
        } else {
            pin = CALayer()
            pin.bounds = CGRect(x: -12, y: -12, width: 24, height: 24)
            pin.opacity = 0
            let ring = CAShapeLayer()
            ring.path = CGPath(ellipseIn: CGRect(x: -7, y: -7, width: 14, height: 14), transform: nil)
            ring.position = .zero
            ring.contentsScale = scale
            ring.strokeColor = frost.cgColor
            ring.fillColor = sky.withAlphaComponent(0.16).cgColor
            ring.lineWidth = 1.6
            ring.shadowColor = sky.cgColor
            ring.shadowRadius = 4
            ring.shadowOpacity = 0.9
            ring.shadowOffset = .zero
            let dot = CAShapeLayer()
            dot.path = CGPath(ellipseIn: CGRect(x: -2.5, y: -2.5, width: 5, height: 5), transform: nil)
            dot.contentsScale = scale
            dot.fillColor = cyan.cgColor
            pin.addSublayer(ring)
            pin.addSublayer(dot)
            if !reduced {
                let grow = CABasicAnimation(keyPath: "transform.scale")
                grow.fromValue = 1
                grow.toValue = 1.5
                let dim = CABasicAnimation(keyPath: "opacity")
                dim.fromValue = 0.95
                dim.toValue = 0.25
                let pulse = CAAnimationGroup()
                pulse.animations = [grow, dim]
                pulse.duration = 0.9
                pulse.repeatCount = .infinity
                pulse.timingFunction = CAMediaTimingFunction(name: .easeOut)
                pulse.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: rate.maximum,
                                                                 preferred: rate.preferred)
                ring.add(pulse, forKey: "pulse")
            }
            ink.addSublayer(pin)
            anchor = pin
        }
        pin.position = origin
        fade(pin, duration: lifetime, from: pin.presentation()?.opacity ?? 0)
    }

    private func retireTether() {
        retire(tether)
        retire(anchor)
        tether = nil
        anchor = nil
    }

    // MARK: - Intent pill

    private func showPill(_ text: String, flight: CursorFlight, frames: [CursorFrame], lifetime: TimeInterval,
                          reduced: Bool) {
        let previousOpacity = pill?.host.layer?.presentation()?.opacity ?? 0
        let previousPosition = pill?.host.layer?.presentation()?.position
        let current: Pill
        if let pill {
            current = pill
            if pill.text != text { morph(pill, to: text, reduced: reduced) }
        } else {
            current = badge(text, symbol: "cursorarrow.rays")
        }
        pill = current
        let b = flight.end
        let target = CursorMotion.pillFrame(tip: b, size: current.size, in: root.bounds)
        current.host.setFrameOrigin(target.origin)
        guard let layer = current.host.layer else { return }
        layer.removeAnimation(forKey: "position")
        let offset = CGPoint(x: layer.position.x - b.x, y: layer.position.y - b.y)
        // The pill trails the tip by a breath and absorbs any jump between
        // its old and new placement with the same minimum-jerk blend.
        let lag = flight.duration > 0 ? min(0.04, flight.duration * 0.2) : 0
        let first = CGPoint(x: flight.start.x + offset.x, y: flight.start.y + offset.y)
        var correction = CGVector.zero
        if previousOpacity > 0.01, let previousPosition {
            correction = CGVector(dx: previousPosition.x - first.x, dy: previousPosition.y - first.y)
        }
        let total = (frames.last?.time ?? 0) + lag
        guard total > 0 else { fade(layer, duration: lifetime, from: previousOpacity); return }
        var values: [NSValue] = []
        var times: [TimeInterval] = []
        values.reserveCapacity(frames.count + 1)
        times.reserveCapacity(frames.count + 1)
        func place(_ p: CGPoint, at t: TimeInterval) {
            let settle = 1 - CursorMotion.minimumJerk(CGFloat(t / total))
            values.append(NSValue(point: CGPoint(x: p.x + offset.x + correction.dx * settle,
                                                 y: p.y + offset.y + correction.dy * settle)))
            times.append(t)
        }
        if lag > 0 { place(flight.start, at: 0) }
        for frame in frames { place(frame.position, at: frame.time + lag) }
        keyframes("position", values: values, times: times, duration: total, on: layer)
        fade(layer, duration: lifetime, from: previousOpacity)
    }

    private func dismissPill() {
        guard let pill else { return }
        self.pill = nil
        retire(pill.host.layer, badge: pill.host)
    }

    private static var prefersDark: Bool {
        NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]).map { $0 == .darkAqua } ?? true
    }

    private func capsule(_ width: CGFloat, inset: CGFloat = 0) -> CGPath {
        let rect = CGRect(x: 0, y: 0, width: width, height: Self.pillHeight).insetBy(dx: inset, dy: inset)
        let radius = Self.pillRadius - inset
        return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    private func textWidth(_ label: NSTextField) -> CGFloat {
        label.sizeToFit()
        return min(280, label.frame.width.rounded(.up), max(1, root.bounds.width - 64))
    }

    /// Crossfade the text and glide the capsule to its new width. The glass
    /// keeps the wider size and the mask does the moving, so nothing on screen
    /// ever detaches, flashes or jumps a frame.
    private func morph(_ pill: Pill, to text: String, reduced: Bool) {
        let label = pill.label
        let oldWidth = pill.size.width
        label.stringValue = text
        let width = textWidth(label)
        let size = CGSize(width: width + 48, height: Self.pillHeight)
        let full = CGSize(width: max(pill.clip.frame.width, size.width), height: size.height)
        pill.host.setFrameSize(full)
        pill.clip.frame = NSRect(origin: .zero, size: full)
        pill.glass.frame = pill.clip.bounds
        pill.tint.frame = pill.glass.bounds
        pill.mask.frame = pill.clip.bounds
        label.frame = NSRect(x: 34, y: round((Self.pillHeight - label.frame.height) / 2),
                             width: width, height: label.frame.height)
        if let layer = label.layer {
            let crossfade = CATransition()
            crossfade.type = .fade
            crossfade.duration = reduced ? 0.12 : 0.2
            crossfade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(crossfade, forKey: "crossfade")
        }
        let fromMask = pill.mask.presentation()?.path ?? capsule(oldWidth)
        let fromRim = pill.rim.presentation()?.path ?? capsule(oldWidth, inset: 0.5 / scale)
        let fromShadow = pill.host.layer?.presentation()?.shadowPath ?? capsule(oldWidth)
        pill.mask.path = capsule(size.width)
        pill.rim.path = capsule(size.width, inset: 0.5 / scale)
        pill.host.layer?.shadowPath = capsule(size.width)
        if !reduced, abs(oldWidth - size.width) > 0.5 {
            spring("path", from: fromMask, to: capsule(size.width), on: pill.mask)
            spring("path", from: fromRim, to: capsule(size.width, inset: 0.5 / scale), on: pill.rim)
            if let host = pill.host.layer { spring("shadowPath", from: fromShadow, to: capsule(size.width), on: host) }
        }
        pill.size = size
        pill.text = text
    }

    private func badge(_ text: String, symbol: String) -> Pill {
        let dark = Self.prefersDark
        let solid = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = dark ? .white : NSColor(srgbRed: 0.05, green: 0.09, blue: 0.16, alpha: 1)
        label.usesSingleLineMode = true
        label.lineBreakMode = .byTruncatingTail
        let width = textWidth(label)
        let size = CGSize(width: width + 48, height: Self.pillHeight)

        let host = NSView(frame: NSRect(origin: .zero, size: size))
        host.wantsLayer = true
        host.layer?.shadowPath = capsule(size.width)
        host.layer?.shadowOffset = CGSize(width: 0, height: -3)
        host.layer?.shadowRadius = 7
        host.layer?.shadowOpacity = dark ? 0.26 : 0.16

        let clip = NSView(frame: host.bounds)
        clip.wantsLayer = true
        let mask = CAShapeLayer()
        mask.frame = clip.bounds
        mask.path = capsule(size.width)
        mask.fillColor = NSColor.black.cgColor
        clip.layer?.mask = mask

        // Behind-window blur under the mask. The text sits above the glass
        // so that vibrancy cannot wash it out against bright desktops.
        let glass = NSVisualEffectView(frame: clip.bounds)
        glass.material = dark ? .hudWindow : .popover
        glass.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.wantsLayer = true
        clip.addSubview(glass)
        let tint = CAGradientLayer()
        tint.frame = glass.bounds
        tint.locations = [0, 0.55, 0.9, 1]
        tint.colors = dark ? [
            NSColor(srgbRed: 0.02, green: 0.08, blue: 0.19, alpha: solid ? 1 : 0.68).cgColor,
            NSColor(srgbRed: 0.03, green: 0.13, blue: 0.22, alpha: solid ? 1 : 0.55).cgColor,
            NSColor(srgbRed: 0.13, green: 0.28, blue: 0.38, alpha: solid ? 1 : 0.42).cgColor,
            NSColor(srgbRed: 0.29, green: 0.48, blue: 0.61, alpha: solid ? 1 : 0.47).cgColor
        ] : [
            NSColor(srgbRed: 0.97, green: 0.99, blue: 1, alpha: solid ? 1 : 0.62).cgColor,
            NSColor(srgbRed: 0.93, green: 0.98, blue: 1, alpha: solid ? 1 : 0.52).cgColor,
            NSColor(srgbRed: 0.86, green: 0.95, blue: 1, alpha: solid ? 1 : 0.48).cgColor,
            NSColor(srgbRed: 0.80, green: 0.93, blue: 1, alpha: solid ? 1 : 0.55).cgColor
        ]
        let rim = CAShapeLayer()
        rim.path = capsule(size.width, inset: 0.5 / scale)
        rim.contentsScale = scale
        rim.fillColor = nil
        rim.lineWidth = 1 / scale
        rim.strokeColor = dark ? NSColor.white.withAlphaComponent(0.46).cgColor
                               : NSColor(srgbRed: 0.05, green: 0.35, blue: 0.55, alpha: 0.28).cgColor
        tint.addSublayer(rim)
        glass.layer?.addSublayer(tint)
        let icon = NSImageView(frame: NSRect(x: 11, y: 8, width: 16, height: 16))
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.contentTintColor = dark ? sky : blue
        label.frame = NSRect(x: 34, y: round((Self.pillHeight - label.frame.height) / 2),
                             width: width, height: label.frame.height)
        clip.addSubview(icon)
        clip.addSubview(label)
        host.addSubview(clip)
        host.setAccessibilityElement(false)
        root.addSubview(host)
        return Pill(host: host, clip: clip, glass: glass, tint: tint, rim: rim, mask: mask, label: label,
                    size: size, text: text)
    }

    // MARK: - Ink

    private func stroke(_ path: CGPath, width: CGFloat) -> CAShapeLayer {
        let shape = CAShapeLayer()
        shape.path = path
        shape.contentsScale = scale
        shape.strokeColor = sky.cgColor
        shape.lineWidth = width
        shape.lineCap = .round
        shape.lineJoin = .round
        shape.fillColor = nil
        shape.shadowColor = blue.cgColor
        shape.shadowRadius = 4
        shape.shadowOpacity = 0.96
        shape.shadowOffset = .zero
        ink.addSublayer(shape)
        return shape
    }

    /// Dual concentric frosted rings per press; a double click staggers a
    /// second pair so the two presses read as a rhythm, not a blur.
    func ripple(at point: CGPoint, delay: TimeInterval, reduced: Bool, count: Int = 1) {
        let center = geometry.local(point)
        guard root.bounds.insetBy(dx: -46, dy: -46).contains(center) else { return }
        show()
        func circle(_ r: CGFloat) -> CGPath {
            CGPath(ellipseIn: CGRect(x: -r, y: -r, width: 2*r, height: 2*r), transform: nil)
        }
        let duration = CursorMotion.rippleDuration
        for press in 0..<max(1, min(3, count)) {
            let start = delay + Double(press) * CursorMotion.doubleClickStagger
            let rings: [(radius: CGFloat, lag: TimeInterval, width: CGFloat)] = reduced
                ? [(19, 0, 1.75)]
                : [(37, 0, 1.75), (23, 0.045, 1.4)]
            for ring in rings {
                let outline = circle(ring.radius)
                let shape = stroke(outline, width: ring.width)
                shape.position = center
                shape.strokeColor = frost.cgColor
                shape.shadowColor = sky.cgColor
                shape.shadowRadius = 3
                shape.fillColor = sky.withAlphaComponent(ring.lag > 0 ? 0.08 : 0.13).cgColor
                shape.opacity = 0
                let begin = start + ring.lag
                if !reduced {
                    tween("path", from: circle(5), to: outline, duration: duration, delay: begin,
                          timing: Self.glide, on: shape)
                    tween("lineWidth", from: ring.width * 1.4, to: ring.width * 0.45, duration: duration,
                          delay: begin, on: shape)
                }
                tween("opacity", from: 1, to: 0, duration: duration, delay: begin, timing: .easeIn, on: shape)
                removeAfterAnimation(shape, after: begin + duration)
            }
        }
    }

    // MARK: - Annotations

    func circle(rect: CGRect, label: String?, duration: TimeInterval) {
        let target = geometry.local(rect).insetBy(dx: -7, dy: -7)
        let radius = min(target.width, target.height) * 0.5
        let path = CGPath(roundedRect: target, cornerWidth: radius, cornerHeight: radius, transform: nil)
        annotate(path, anchor: CGPoint(x: target.midX, y: target.maxY + 10), label: label, duration: duration)
    }

    func arrow(from: CGPoint, to: CGPoint, label: String?, duration: TimeInterval) {
        let a = geometry.local(from), b = geometry.local(to)
        let dx = b.x - a.x, dy = b.y - a.y
        let length = hypot(dx, dy)
        let head = min(18, length * 0.27)
        let bend = min(24, length * 0.13)
        let control = CGPoint(x: a.x + 0.5 * dx - bend * dy / length,
                              y: a.y + 0.5 * dy + bend * dx / length)
        let angle = atan2(b.y - control.y, b.x - control.x)
        func wing(_ offset: CGFloat) -> CGPoint {
            CGPoint(x: b.x - head * cos(angle + offset), y: b.y - head * sin(angle + offset))
        }
        let path = CGMutablePath()
        path.move(to: a)
        path.addQuadCurve(to: b, control: control)
        path.addLine(to: wing(0.52))
        path.move(to: b)
        path.addLine(to: wing(-0.52))
        annotate(path, anchor: CGPoint(x: a.x, y: a.y + 10), label: label, duration: duration)
    }

    private func annotate(_ path: CGPath, anchor: CGPoint, label: String?, duration: TimeInterval) {
        guard root.bounds.intersects(path.boundingBoxOfPath.insetBy(dx: -12, dy: -12)) else { return }
        show()
        let outline = stroke(path, width: 3.2)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            tween("strokeEnd", from: 0, to: 1, duration: min(duration * 0.42, 0.34), timing: Self.glide, on: outline)
        }
        fade(outline, duration: duration)
        var callout: NSView?
        if let label, !label.isEmpty, root.bounds.insetBy(dx: -1, dy: -50).contains(anchor) {
            let view = badge(label, symbol: "scope").host
            let x = min(root.bounds.width - view.frame.width - 8, max(8, anchor.x - view.frame.width/2))
            let y = min(root.bounds.height - view.frame.height - 8, max(8, anchor.y))
            view.setFrameOrigin(CGPoint(x: x.rounded(), y: y.rounded()))
            if let layer = view.layer { fade(layer, duration: duration) }
            callout = view
        }
        removeAfterAnimation(outline, badge: callout, after: duration)
    }
}
