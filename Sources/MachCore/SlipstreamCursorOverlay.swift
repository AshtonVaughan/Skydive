import AppKit
import QuartzCore

public enum CursorSpeed: String, CaseIterable, Codable, Sendable {
    case deliberate, balanced, fast, instant

    public var glideDuration: TimeInterval {
        switch self {
        case .deliberate: 0.350
        case .balanced: 0.180
        case .fast: 0.070
        case .instant: 0
        }
    }
}

/// Screen geometry is in points, independent of the backing store scale.
/// Quartz measures down from the primary display. Each panel measures up
/// from its own bottom left, including displays above or left of primary.
package struct CursorGeometry {
    let frame: CGRect
    let primaryHeight: CGFloat

    package init(frame: CGRect, primaryHeight: CGFloat) {
        self.frame = frame
        self.primaryHeight = primaryHeight
    }

    package func local(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x - frame.minX, y: primaryHeight - point.y - frame.minY)
    }

    package func local(_ rect: CGRect) -> CGRect {
        CGRect(origin: local(CGPoint(x: rect.minX, y: rect.maxY)), size: rect.size)
    }

    func global(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x + frame.minX, y: primaryHeight - point.y - frame.minY)
    }
}

// MARK: - Motion model

/// One sampled display frame of the pointer. `time` is seconds since the
/// flight began; `angle` is radians in the panel's y-up space.
package struct CursorFrame: Sendable, Equatable {
    package var time: TimeInterval
    package var position: CGPoint
    package var angle: CGFloat
    package var scale: CGFloat
    package var speed: CGFloat
}

/// A quadratic Bézier flight eased along its parameter by a quintic
/// minimum-jerk profile. `launch` is the normalised initial slope, which lets
/// an interrupted flight continue at the speed it already had instead of
/// stopping dead; it is 0 for a flight that starts at rest.
package struct CursorFlight: Sendable, Equatable {
    package var start: CGPoint
    package var control: CGPoint
    package var end: CGPoint
    package var duration: TimeInterval
    package var launch: CGFloat

    package init(start: CGPoint, control: CGPoint, end: CGPoint, duration: TimeInterval, launch: CGFloat = 0) {
        self.start = start
        self.control = control
        self.end = end
        self.duration = duration.isFinite ? max(0, duration) : 0
        // Above 2 the launched quintic can briefly reverse near arrival.
        self.launch = launch.isFinite ? min(CursorMotion.maxLaunch, max(0, launch)) : 0
    }

    package func mapped(_ transform: (CGPoint) -> CGPoint) -> CursorFlight {
        CursorFlight(start: transform(start), control: transform(control), end: transform(end),
                     duration: duration, launch: launch)
    }

    /// The control polygon's hull, which always contains the curve.
    package var bounds: CGRect {
        let xs = [start.x, control.x, end.x], ys = [start.y, control.y, end.y]
        let minX = xs.min() ?? 0, minY = ys.min() ?? 0
        return CGRect(x: minX, y: minY, width: (xs.max() ?? 0) - minX, height: (ys.max() ?? 0) - minY)
    }

    /// Eased Bézier parameter at a time since launch.
    package func parameter(at time: TimeInterval) -> CGFloat {
        guard duration > 0, time < duration else { return 1 }
        guard time > 0 else { return 0 }
        return CursorMotion.quintic(CGFloat(time / duration), launch: launch)
    }

    package func bezier(_ u: CGFloat) -> CGPoint {
        let v = 1 - u
        return CGPoint(x: v * v * start.x + 2 * v * u * control.x + u * u * end.x,
                       y: v * v * start.y + 2 * v * u * control.y + u * u * end.y)
    }

    /// dB/du.
    package func tangent(_ u: CGFloat) -> CGVector {
        CGVector(dx: 2 * (1 - u) * (control.x - start.x) + 2 * u * (end.x - control.x),
                 dy: 2 * (1 - u) * (control.y - start.y) + 2 * u * (end.y - control.y))
    }

    package func point(at time: TimeInterval) -> CGPoint { bezier(parameter(at: time)) }

    /// Points per second.
    package func velocity(at time: TimeInterval) -> CGVector {
        guard duration > 0, time >= 0, time < duration else { return .zero }
        let rate = CursorMotion.quinticSlope(CGFloat(time / duration), launch: launch) / CGFloat(duration)
        let d = tangent(parameter(at: time))
        return CGVector(dx: d.dx * rate, dy: d.dy * rate)
    }

    /// Points per second squared: B''·u'² + B'·u''.
    package func acceleration(at time: TimeInterval) -> CGVector {
        guard duration > 0, time >= 0, time < duration else { return .zero }
        let s = CGFloat(time / duration), T = CGFloat(duration)
        let rate = CursorMotion.quinticSlope(s, launch: launch) / T
        let accel = CursorMotion.quinticCurvature(s, launch: launch) / (T * T)
        let d = tangent(parameter(at: time))
        let dd = CGVector(dx: 2 * (start.x - 2 * control.x + end.x), dy: 2 * (start.y - 2 * control.y + end.y))
        return CGVector(dx: dd.dx * rate * rate + d.dx * accel, dy: dd.dy * rate * rate + d.dy * accel)
    }
}

/// Critically damped rotational spring. The closed-form step is exact for a
/// target held over `dt`, so it never rings or diverges at any frame rate.
package struct TiltSpring: Sendable, Equatable {
    package var angle: CGFloat = 0
    package var rate: CGFloat = 0
    package var omega: CGFloat = 22

    package init(angle: CGFloat = 0, rate: CGFloat = 0, omega: CGFloat = 22) {
        self.angle = angle
        self.rate = rate
        self.omega = omega
    }

    package mutating func step(toward target: CGFloat, dt: CGFloat) {
        guard dt > 0, dt.isFinite else { return }
        let x0 = angle - target, w = omega
        let decay = exp(-w * dt)
        let x = (x0 + (rate + w * x0) * dt) * decay
        rate = (rate - w * (rate + w * x0) * dt) * decay
        angle = min(CursorMotion.maxTilt, max(-CursorMotion.maxTilt, target + x))
        if !angle.isFinite || !rate.isFinite { angle = 0; rate = 0 }
    }
}

/// Pure, allocation-light motion math shared by every display panel.
package enum CursorMotion {
    package static let maxTilt: CGFloat = 5 * .pi / 180
    package static let maxLaunch: CGFloat = 2
    package static let trailWindow: TimeInterval = 0.14
    package static let trailSegments = 7
    package static let rippleDuration: TimeInterval = 0.32
    package static let doubleClickStagger: TimeInterval = 0.11
    package static let clickSettle: TimeInterval = 0.36
    package static let maxSettle: TimeInterval = 0.45

    /// Minimum-jerk position profile 10t³ − 15t⁴ + 6t⁵: zero velocity and
    /// zero acceleration at both ends, like an unhurried human reach.
    package static func minimumJerk(_ t: CGFloat) -> CGFloat {
        let t = min(1, max(0, t))
        return t * t * t * (10 + t * (-15 + 6 * t))
    }

    /// 30t²(1 − t)².
    package static func minimumJerkSlope(_ t: CGFloat) -> CGFloat {
        let t = min(1, max(0, t))
        return 30 * t * t * (1 - t) * (1 - t)
    }

    /// 60t(1 − t)(1 − 2t).
    package static func minimumJerkCurvature(_ t: CGFloat) -> CGFloat {
        let t = min(1, max(0, t))
        return 60 * t * (1 - t) * (1 - 2 * t)
    }

    /// Quintic with x(0)=0, x′(0)=v, x″(0)=0, x(1)=1, x′(1)=0, x″(1)=0.
    /// With v = 0 this is exactly the minimum-jerk profile.
    package static func quintic(_ t: CGFloat, launch v: CGFloat) -> CGFloat {
        let t = min(1, max(0, t))
        guard v != 0 else { return minimumJerk(t) }
        return t * (v + t * t * ((10 - 6 * v) + t * ((-15 + 8 * v) + t * (6 - 3 * v))))
    }

    package static func quinticSlope(_ t: CGFloat, launch v: CGFloat) -> CGFloat {
        let t = min(1, max(0, t))
        return v + t * t * (3 * (10 - 6 * v) + t * (4 * (-15 + 8 * v) + t * 5 * (6 - 3 * v)))
    }

    package static func quinticCurvature(_ t: CGFloat, launch v: CGFloat) -> CGFloat {
        let t = min(1, max(0, t))
        return t * (6 * (10 - 6 * v) + t * (12 * (-15 + 8 * v) + t * 20 * (6 - 3 * v)))
    }

    /// Lean into horizontal travel and bank toward the inside of a turn.
    /// Positive is counterclockwise in the y-up panel space.
    package static func tiltTarget(velocity v: CGVector, acceleration a: CGVector) -> CGFloat {
        let speed = hypot(v.dx, v.dy)
        guard speed.isFinite, speed > 1 else { return 0 }
        let lean = -v.dx / 3200
        let turn = (v.dx * a.dy - v.dy * a.dx) / speed / 60000
        let blend = min(1, max(-1, lean + turn))
        return blend.isFinite ? blend * maxTilt : 0
    }

    /// Critically damped press: 1 → 0.88 → 1, peaking at 55 ms.
    package static func clickScale(_ elapsed: TimeInterval) -> CGFloat {
        guard elapsed > 0, elapsed < clickSettle else { return 1 }
        let x = CGFloat(elapsed / 0.055)
        return 1 - 0.12 * x * exp(1 - x)
    }

    /// One display tick of the motion model.
    package static func tick(_ spring: inout TiltSpring, flight: CursorFlight, time: TimeInterval,
                             dt: TimeInterval, click: Bool, reduced: Bool) -> CursorFrame {
        let v = flight.velocity(at: time)
        if reduced {
            spring = TiltSpring()
        } else {
            spring.step(toward: tiltTarget(velocity: v, acceleration: flight.acceleration(at: time)), dt: CGFloat(dt))
        }
        return CursorFrame(time: time, position: flight.point(at: time), angle: spring.angle,
                           scale: click && !reduced ? clickScale(time - flight.duration) : 1,
                           speed: hypot(v.dx, v.dy))
    }

    /// Frames at the display's native cadence: exactly ⌈duration·fps⌉ evenly
    /// spaced flight frames, then settle frames for the tilt and press. The
    /// last frame is always at rest so removing the animation cannot jump.
    package static func frames(for flight: CursorFlight, fps: Double, click: Bool, reduced: Bool) -> [CursorFrame] {
        let rate = fps.isFinite ? min(240, max(24, fps)) : 60
        let dt = 1 / rate
        let n = flight.duration > 0 ? max(1, Int((flight.duration * rate).rounded(.up))) : 0
        var spring = TiltSpring()
        var out: [CursorFrame] = []
        out.reserveCapacity(n + Int(maxSettle * rate) + 2)
        let step = n > 0 ? flight.duration / Double(n) : 0
        for i in 0...n {
            let t = n > 0 ? flight.duration * Double(i) / Double(n) : 0
            out.append(tick(&spring, flight: flight, time: t, dt: i == 0 ? 0 : step, click: click, reduced: reduced))
        }
        var t = flight.duration
        while t < flight.duration + maxSettle - dt / 2 {
            let pressed = click && !reduced && t - flight.duration < clickSettle
            if !pressed, abs(spring.angle) < 0.0005, abs(spring.rate) < 0.005 { break }
            t += dt
            out.append(tick(&spring, flight: flight, time: t, dt: dt, click: click, reduced: reduced))
        }
        if out.count > 1, let last = out.last {
            out[out.count - 1] = CursorFrame(time: last.time, position: flight.end, angle: 0, scale: 1, speed: 0)
        }
        return out
    }

    /// Tapered comet ribbon behind the head at `time`: `segments + 1` left
    /// edge points from tail to head, then the matching right edge points.
    /// Width scales with the local speed, so a stationary pointer has none.
    package static func ribbon(for flight: CursorFlight, at time: TimeInterval,
                               segments: Int = trailSegments, halfWidth: CGFloat = 3.6) -> [CGPoint] {
        let count = max(1, segments)
        var left = [CGPoint](), right = [CGPoint]()
        left.reserveCapacity(count * 2 + 2)
        right.reserveCapacity(count + 1)
        for j in 0...count {
            let along = CGFloat(j) / CGFloat(count)
            let tau = min(flight.duration, max(0, time - trailWindow * Double(1 - along)))
            let u = flight.parameter(at: tau)
            let p = flight.bezier(u)
            var d = flight.tangent(u)
            var length = hypot(d.dx, d.dy)
            if length < 1e-6 {
                d = CGVector(dx: flight.end.x - flight.start.x, dy: flight.end.y - flight.start.y)
                length = max(1e-6, hypot(d.dx, d.dy))
            }
            let v = flight.velocity(at: tau)
            let energy = min(1, hypot(v.dx, v.dy) / 1500)
            let w = halfWidth * pow(along, 0.9) * energy
            let nx = -d.dy / length * w, ny = d.dx / length * w
            left.append(CGPoint(x: p.x + nx, y: p.y + ny))
            right.append(CGPoint(x: p.x - nx, y: p.y - ny))
        }
        left.append(contentsOf: right)
        return left
    }

    /// Place the intent pill below-right of the tip, flip it when it would
    /// leave the display, then clamp so it never clips any edge.
    package static func pillFrame(tip: CGPoint, size: CGSize, in bounds: CGRect, margin: CGFloat = 8) -> CGRect {
        var x = tip.x + 26
        if x + size.width > bounds.maxX - margin { x = tip.x - size.width - 18 }
        var y = tip.y - 20 - size.height
        if y < bounds.minY + margin { y = tip.y + 18 }
        x = min(max(x, bounds.minX + margin), bounds.maxX - margin - size.width)
        y = min(max(y, bounds.minY + margin), bounds.maxY - margin - size.height)
        if size.width > bounds.width - 2 * margin { x = bounds.minX + margin }
        if size.height > bounds.height - 2 * margin { y = bounds.minY + margin }
        return CGRect(origin: CGPoint(x: x.rounded(.down), y: y.rounded(.down)), size: size)
    }
}

// MARK: - Overlay

/// Visual feedback only. Public positions use global, top-left Quartz points.
/// Every flight is sampled once at each display's native refresh cadence and
/// handed to Core Animation as keyframes, so interpolation stays on the
/// compositor with no polling or idle display link.
@MainActor
public final class SlipstreamCursorOverlay: NSObject {
    public var cursorSpeed: CursorSpeed
    private var canvases: [CursorCanvas] = []
    private var dismissal: Task<Void, Never>?
    private var visibleUntil: CFTimeInterval = 0
    private var lastTip: CGPoint
    private var closed = false
    private var flight: (path: CursorFlight, began: CFTimeInterval)?
    private var dragOrigin: CGPoint?

    public var isVisible: Bool { canvases.contains { $0.panel.isVisible } }
    package var panels: [NSPanel] { canvases.map(\.panel) }

    public init(cursorSpeed: CursorSpeed = .balanced) {
        self.cursorSpeed = cursorSpeed
        lastTip = Self.mouseLocation()
        super.init()
        rebuild()
        NotificationCenter.default.addObserver(self, selector: #selector(rebuild),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    isolated deinit { close() }

    private static func mouseLocation() -> CGPoint {
        let p = NSEvent.mouseLocation
        return CGPoint(x: p.x, y: CGDisplayBounds(CGMainDisplayID()).height - p.y)
    }

    @objc private func rebuild() {
        guard !closed else { return }
        hide()
        canvases.forEach { $0.panel.close() }
        let height = CGDisplayBounds(CGMainDisplayID()).height
        canvases = NSScreen.screens.map { CursorCanvas(screen: $0, primaryHeight: height) }
    }

    /// A "Dragging…" status continues a drag: the overlay tethers the pointer
    /// to where the drag began until a different intent arrives.
    public func move(to point: CGPoint, status: String? = nil) {
        let dragging = status?.hasPrefix("Dragging") == true
        present(to: point, status: status, clicks: 0, dragging: dragging)
    }

    public func click(at point: CGPoint, status: String = "Clicking…", hold: TimeInterval = 1.15) {
        present(to: point, status: status, clicks: status.hasPrefix("Double") ? 2 : 1, hold: hold)
    }

    /// Staggered twin ripple.
    public func doubleClick(at point: CGPoint, status: String = "Double-clicking…", hold: TimeInterval = 1.15) {
        present(to: point, status: status, clicks: 2, hold: hold)
    }

    /// Glowing tether from `origin` to the pointer, with a pulsing anchor.
    public func drag(from origin: CGPoint, to point: CGPoint, status: String = "Dragging…",
                     hold: TimeInterval = 1.15) {
        guard origin.x.isFinite, origin.y.isFinite else { return }
        dragOrigin = origin
        present(to: point, status: status, clicks: 0, hold: hold, dragging: true)
    }

    public func showStatus(_ text: String) {
        move(to: Self.mouseLocation(), status: text)
    }

    /// Pick the bend once in Quartz space so two displays draw the same arc
    /// across their seam. A quadratic reaches half the control offset at t=½.
    private func controlPoint(from start: CGPoint, to end: CGPoint, distance: CGFloat) -> CGPoint {
        guard distance > 0 else { return end }
        let dx = end.x - start.x, dy = end.y - start.y
        let mid = CGPoint(x: start.x + dx / 2, y: start.y + dy / 2)
        let bend = min(96, distance * 0.14)
        let offset = CGPoint(x: -dy / distance * bend, y: dx / distance * bend)
        let control = CGPoint(x: mid.x + offset.x, y: mid.y + offset.y)
        // Along a screen edge, bend inward so the pointer stays in sight.
        if let screen = canvases.first(where: { $0.globalBounds.contains(start) && $0.globalBounds.contains(end) }),
           !screen.globalBounds.contains(control) {
            return CGPoint(x: mid.x - offset.x, y: mid.y - offset.y)
        }
        return control
    }

    /// Carry the speed of an interrupted flight into the next one.
    private func launch(toward control: CGPoint, from start: CGPoint, glide: TimeInterval, now: CFTimeInterval) -> CGFloat {
        guard glide > 0, let active = flight else { return 0 }
        let elapsed = now - active.began
        guard elapsed >= 0, elapsed < active.path.duration else { return 0 }
        let v = active.path.velocity(at: elapsed)
        let tx = control.x - start.x, ty = control.y - start.y
        let lead = hypot(tx, ty)
        guard lead > 0.25 else { return 0 }
        let along = (v.dx * tx + v.dy * ty) / lead
        return along * CGFloat(glide) / (2 * lead)
    }

    private func present(to point: CGPoint, status: String?, clicks: Int, hold: TimeInterval = 1.15,
                         dragging: Bool = false) {
        guard !closed, point.x.isFinite, point.y.isFinite, hold.isFinite, hold > 0 else { return }
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let now = CACurrentMediaTime()
        // On interruption start from the visible arrow, even mid-flight.
        let start = canvases.lazy.compactMap { $0.presentedTip }.first ?? lastTip
        let distance = hypot(point.x - start.x, point.y - start.y)
        guard distance.isFinite else { return }
        if dragging {
            if dragOrigin == nil { dragOrigin = start }
        } else {
            dragOrigin = nil
        }
        let glide = reduced || distance == 0 ? 0 : cursorSpeed.glideDuration
        // A drag follows the hand in a straight line; free flights arc.
        let control = glide == 0 ? point : dragging
            ? CGPoint(x: (start.x + point.x) / 2, y: (start.y + point.y) / 2)
            : controlPoint(from: start, to: point, distance: distance)
        let path = CursorFlight(start: glide > 0 ? start : point, control: control, end: point, duration: glide,
                                launch: launch(toward: control, from: start, glide: glide, now: now))
        flight = (path, now)
        let press = clicks > 0 ? CursorMotion.rippleDuration + Double(clicks - 1) * CursorMotion.doubleClickStagger : 0
        let lifetime = glide + max(press, hold)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for canvas in canvases {
            canvas.move(flight: path, text: status, lifetime: lifetime, clicks: clicks,
                        dragOrigin: dragOrigin, reduced: reduced)
            if clicks > 0 { canvas.ripple(at: point, delay: glide, reduced: reduced, count: clicks) }
        }
        CATransaction.commit()
        lastTip = point
        dismissAfter(lifetime)
    }

    public func annotateCircle(rect: CGRect, label: String? = nil, duration: TimeInterval = 1.6) {
        guard !closed, !rect.isEmpty, !rect.isInfinite, rect.minX.isFinite, rect.maxX.isFinite,
              rect.minY.isFinite, rect.maxY.isFinite, duration.isFinite, duration > 0 else { return }
        annotate(duration: duration) { $0.circle(rect: rect, label: label, duration: duration) }
    }

    public func annotateArrow(from: CGPoint, to: CGPoint, label: String? = nil, duration: TimeInterval = 1.6) {
        guard !closed, from.x.isFinite, from.y.isFinite, to.x.isFinite, to.y.isFinite,
              from != to, duration.isFinite, duration > 0 else { return }
        annotate(duration: duration) { $0.arrow(from: from, to: to, label: label, duration: duration) }
    }

    private func annotate(duration: TimeInterval, draw: (CursorCanvas) -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        canvases.forEach(draw)
        CATransaction.commit()
        dismissAfter(duration)
    }

    private func dismissAfter(_ duration: TimeInterval) {
        let deadline = CACurrentMediaTime() + duration
        guard deadline > visibleUntil else { return }
        visibleUntil = deadline
        dismissal?.cancel()
        dismissal = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(duration)) }
            catch { return }
            self?.hide()
        }
    }

    /// Drain the last visual only at CLI shutdown, never between input events.
    package func finishFeedback() async {
        let remaining = visibleUntil - CACurrentMediaTime()
        guard remaining > 0 else { return }
        let duration = min(remaining, cursorSpeed.glideDuration + 0.34)
        if duration > 0.14 {
            try? await Task.sleep(for: .seconds(duration - 0.14))
            canvases.forEach { $0.fadeOut(duration: 0.14) }
        }
        try? await Task.sleep(for: .seconds(min(duration, 0.14)))
    }

    public func hide() {
        dismissal?.cancel()
        dismissal = nil
        visibleUntil = 0
        flight = nil
        dragOrigin = nil
        canvases.forEach { $0.clear() }
        lastTip = Self.mouseLocation()
    }

    public func close() {
        guard !closed else { return }
        closed = true
        NotificationCenter.default.removeObserver(self)
        hide()
        canvases.forEach { $0.panel.close() }
        canvases.removeAll()
    }
}
