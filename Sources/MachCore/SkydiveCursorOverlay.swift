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

/// Visual feedback only. Public positions use global, top-left Quartz points.
/// Explicit Core Animation timelines keep interpolation on the compositor and
/// let each screen refresh independently with no polling or idle display link.
@MainActor
public final class SkydiveCursorOverlay: NSObject {
    public var cursorSpeed: CursorSpeed
    private var canvases: [CursorCanvas] = []
    private var dismissal: Task<Void, Never>?
    private var visibleUntil: CFTimeInterval = 0
    private var lastTip: CGPoint
    private var closed = false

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

    public func move(to point: CGPoint, status: String? = nil) {
        present(to: point, status: status, click: false)
    }

    public func click(at point: CGPoint, status: String = "Clicking…", hold: TimeInterval = 1.15) {
        present(to: point, status: status, click: true, hold: hold)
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

    private func present(to point: CGPoint, status: String?, click: Bool, hold: TimeInterval = 1.15) {
        guard !closed, point.x.isFinite, point.y.isFinite, hold.isFinite, hold > 0 else { return }
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        // On interruption start from the visible arrow, even mid-flight.
        let start = canvases.lazy.compactMap { $0.presentedTip }.first ?? lastTip
        let distance = hypot(point.x - start.x, point.y - start.y)
        guard distance.isFinite else { return }
        let glide = reduced || distance == 0 ? 0 : cursorSpeed.glideDuration
        let control = glide > 0 ? controlPoint(from: start, to: point, distance: distance) : point
        let lifetime = glide + max(click ? 0.32 : 0, hold)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for canvas in canvases {
            canvas.move(from: glide > 0 ? start : point, via: control, to: point,
                        text: status, glide: glide, lifetime: lifetime)
            if click { canvas.ripple(at: point, delay: glide, reduced: reduced) }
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
