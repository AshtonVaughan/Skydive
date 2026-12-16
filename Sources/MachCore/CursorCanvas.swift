import AppKit
import QuartzCore

@MainActor
private final class CursorPanel: NSPanel {
    override var canBecomeMain: Bool { false }
    override var canBecomeKey: Bool { false }
    override func constrainFrameRect(_ rect: NSRect, to screen: NSScreen?) -> NSRect { rect }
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
    private let scale: CGFloat
    private var pill: (text: String, view: NSView)?
    private weak var trail: CAShapeLayer?
    private let sky = NSColor(srgbRed: 56/255, green: 189/255, blue: 248/255, alpha: 1)
    private let blue = NSColor(srgbRed: 37/255, green: 99/255, blue: 235/255, alpha: 1)

    var globalBounds: CGRect {
        let frame = geometry.frame
        return CGRect(x: frame.minX, y: geometry.primaryHeight - frame.maxY,
                      width: frame.width, height: frame.height)
    }

    init(screen: NSScreen, primaryHeight: CGFloat) {
        geometry = CursorGeometry(frame: screen.frame, primaryHeight: primaryHeight)
        scale = screen.backingScaleFactor
        let fps = Float(min(120, max(1, screen.maximumFramesPerSecond)))
        rate = CAFrameRateRange(minimum: min(60, fps), maximum: fps, preferred: fps)
        panel = CursorPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.title = "Mach Cursor"
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.sharingType = .none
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
        // white stem distinct even on a 1x display.
        pointer.name = "Mach pointer"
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
        pointer.removeAllAnimations()
        ink.sublayers?.forEach { $0.removeFromSuperlayer() }
        root.subviews.forEach { $0.removeFromSuperview() }
        pill = nil
        CATransaction.commit()
    }

    private func tween(_ key: String, from: Any, to: Any, duration: TimeInterval,
                       delay: TimeInterval = 0, timing: CAMediaTimingFunctionName = .easeOut, on layer: CALayer) {
        guard duration > 0 else { return }
        let anim = CABasicAnimation(keyPath: key)
        anim.fromValue = from
        anim.toValue = to
        anim.duration = duration
        anim.preferredFrameRateRange = rate
        anim.timingFunction = CAMediaTimingFunction(name: timing)
        if delay > 0 {
            // Relative delay starts at transaction commit, just like the
            // flight, even if drawing the first label takes several frames.
            let group = CAAnimationGroup()
            anim.beginTime = delay
            group.animations = [anim]
            group.duration = delay + duration
            group.preferredFrameRateRange = rate
            layer.add(group, forKey: key)
        } else {
            layer.add(anim, forKey: key)
        }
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

    private func fly(_ layer: CALayer, along path: CGPath, duration: TimeInterval) {
        guard duration > 0 else { return }
        // Keep the label at its final offset from the tip throughout the
        // curve. The arrow remains upright, even when the tangent turns.
        let end = path.currentPoint
        var offset = CGAffineTransform(translationX: layer.position.x - end.x, y: layer.position.y - end.y)
        let flight = CAKeyframeAnimation(keyPath: "position")
        flight.path = path.copy(using: &offset)
        flight.duration = duration
        flight.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        flight.preferredFrameRateRange = rate
        layer.add(flight, forKey: "position")
    }

    private func drawTrail(along path: CGPath, distance: CGFloat, glide: TimeInterval) {
        // A short time offset with a distance cap avoids drawing a streak
        // across the entire desktop on a fast, long flight.
        let lag = glide * min(0.16, 72 / distance)
        let tail = stroke(path, width: 2.2)
        trail = tail
        tail.shadowColor = sky.cgColor
        tail.shadowRadius = 3
        tail.opacity = 0
        tween("strokeEnd", from: 0, to: 1, duration: glide, timing: .easeInEaseOut, on: tail)
        tween("strokeStart", from: 0, to: 1, duration: glide, delay: lag, timing: .easeInEaseOut, on: tail)
        let light = CAKeyframeAnimation(keyPath: "opacity")
        light.values = [0, 0.56, 0.44, 0]
        light.keyTimes = [0, 0.18, 0.72, 1]
        light.duration = glide + lag
        light.preferredFrameRateRange = rate
        tail.add(light, forKey: "light")
        removeAfterAnimation(tail, after: light.duration)
    }

    func move(from start: CGPoint, via control: CGPoint, to end: CGPoint, text: String?,
              glide: TimeInterval, lifetime: TimeInterval) {
        let a = geometry.local(start), b = geometry.local(end)
        let path = CGMutablePath()
        path.move(to: a)
        if glide > 0 { path.addQuadCurve(to: b, control: geometry.local(control)) }
        let span = glide > 0 ? path.boundingBoxOfPath : CGRect(origin: b, size: .zero)
        let opacity = pointer.presentation()?.opacity ?? 0
        trail?.removeFromSuperlayer()
        pointer.removeAllAnimations()
        if pill?.text != text || !globalBounds.contains(end) {
            pill?.view.removeFromSuperview()
            pill = nil
        }
        guard root.bounds.intersects(span.insetBy(dx: -48, dy: -48)) else { return }
        show()
        let distance = hypot(b.x - a.x, b.y - a.y)
        if glide > 0, distance > 12 { drawTrail(along: path, distance: distance, glide: glide) }
        pointer.position = b
        fly(pointer, along: path, duration: glide)
        fade(pointer, duration: lifetime, from: opacity)

        guard let text, !text.isEmpty, globalBounds.contains(end) else { return }
        let previousOpacity = pill?.view.layer?.presentation()?.opacity ?? 0
        let view = pill?.view ?? badge(text, symbol: "cursorarrow.rays")
        pill = (text, view)
        let size = view.frame.size
        let x = b.x + 26 + size.width <= root.bounds.maxX - 8 ? b.x + 26 : b.x - size.width - 18
        let y = b.y - 20 - size.height >= 8 ? b.y - 20 - size.height : b.y + 18
        let origin = CGPoint(x: max(8, x.rounded()), y: y.rounded())
        view.setFrameOrigin(origin)
        if let layer = view.layer {
            layer.removeAnimation(forKey: "position")
            fly(layer, along: path, duration: glide)
            fade(layer, duration: lifetime, from: previousOpacity)
        }
    }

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

    // Reclaim each transient independently, even under a continuous stream of
    // actions that keeps the panel open. Never retain a dismissed canvas.
    private func removeAfterAnimation(_ layer: CALayer, badge: NSView? = nil, after duration: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak layer, weak badge] in
            layer?.removeFromSuperlayer()
            badge?.removeFromSuperview()
        }
    }

    func ripple(at point: CGPoint, delay: TimeInterval, reduced: Bool) {
        let center = geometry.local(point)
        guard root.bounds.insetBy(dx: -46, dy: -46).contains(center) else { return }
        show()
        func circle(_ r: CGFloat) -> CGPath {
            CGPath(ellipseIn: CGRect(x: -r, y: -r, width: 2*r, height: 2*r), transform: nil)
        }
        // Animate the path, keeping the stroke sharp as the radius grows.
        let outline = circle(reduced ? 19 : 37)
        let ring = stroke(outline, width: 1.75)
        ring.position = center
        ring.strokeColor = NSColor(srgbRed: 0.66, green: 0.95, blue: 1, alpha: 1).cgColor
        ring.shadowRadius = 3
        ring.fillColor = sky.withAlphaComponent(0.15).cgColor
        ring.opacity = 0
        if !reduced { tween("path", from: circle(5), to: outline, duration: 0.32, delay: delay, on: ring) }
        tween("opacity", from: 1, to: 0, duration: 0.32, delay: delay, timing: .easeIn, on: ring)
        removeAfterAnimation(ring, after: delay + 0.32)
    }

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
            tween("strokeEnd", from: 0, to: 1, duration: min(duration * 0.42, 0.34), on: outline)
        }
        fade(outline, duration: duration)
        var callout: NSView?
        if let label, !label.isEmpty, root.bounds.insetBy(dx: -1, dy: -50).contains(anchor) {
            let view = badge(label, symbol: "scope")
            let x = min(root.bounds.width - view.frame.width - 8, max(8, anchor.x - view.frame.width/2))
            let y = min(root.bounds.height - view.frame.height - 8, max(8, anchor.y))
            view.setFrameOrigin(CGPoint(x: x.rounded(), y: y.rounded()))
            if let layer = view.layer { fade(layer, duration: duration) }
            callout = view
        }
        removeAfterAnimation(outline, badge: callout, after: duration)
    }

    private func badge(_ text: String, symbol: String) -> NSView {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.usesSingleLineMode = true
        label.lineBreakMode = .byTruncatingTail
        label.sizeToFit()
        let width = min(280, label.frame.width.rounded(.up), max(1, root.bounds.width - 64))
        let surface = NSView(frame: NSRect(x: 0, y: 0, width: width + 48, height: 32))
        surface.wantsLayer = true
        surface.layer?.shadowPath = CGPath(roundedRect: surface.bounds, cornerWidth: 16, cornerHeight: 16, transform: nil)
        surface.layer?.shadowOffset = CGSize(width: 0, height: -3)
        surface.layer?.shadowRadius = 7
        surface.layer?.shadowOpacity = 0.26

        // Mask the actual behind-window blur. The text sits above the glass
        // so that vibrancy cannot wash it out against bright desktops.
        let glass = NSVisualEffectView(frame: surface.bounds)
        glass.material = .hudWindow
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.wantsLayer = true
        glass.maskImage = NSImage(size: glass.bounds.size, flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 16, yRadius: 16).fill()
            return true
        }
        surface.addSubview(glass)
        let solid = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let tint = CAGradientLayer()
        tint.frame = glass.bounds
        tint.cornerRadius = 16
        tint.borderWidth = 1 / scale
        tint.borderColor = NSColor.white.withAlphaComponent(0.46).cgColor
        tint.locations = [0, 0.55, 0.9, 1]
        tint.colors = [
            NSColor(srgbRed: 0.02, green: 0.08, blue: 0.19, alpha: solid ? 1 : 0.68).cgColor,
            NSColor(srgbRed: 0.03, green: 0.13, blue: 0.22, alpha: solid ? 1 : 0.55).cgColor,
            NSColor(srgbRed: 0.13, green: 0.28, blue: 0.38, alpha: solid ? 1 : 0.42).cgColor,
            NSColor(srgbRed: 0.29, green: 0.48, blue: 0.61, alpha: solid ? 1 : 0.47).cgColor
        ]
        glass.layer?.addSublayer(tint)
        let icon = NSImageView(frame: NSRect(x: 11, y: 8, width: 16, height: 16))
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.contentTintColor = sky
        label.frame = NSRect(x: 34, y: round((32 - label.frame.height) / 2), width: width, height: label.frame.height)
        surface.addSubview(icon)
        surface.addSubview(label)
        surface.setAccessibilityElement(false)
        root.addSubview(surface)
        return surface
    }
}
