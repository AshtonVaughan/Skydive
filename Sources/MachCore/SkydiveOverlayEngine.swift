import AppKit
import QuartzCore

@MainActor
private final class GuidePanel: NSPanel {
    override var canBecomeMain: Bool { false }
    override var canBecomeKey: Bool { false }
    override func constrainFrameRect(_ rect: NSRect, to screen: NSScreen?) -> NSRect { rect }

    init(frame: CGRect, interactive: Bool = false) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = interactive ? "Dismiss guide" : "Mach guidance"
        // Leave the command capsule and Stop above even a full-width guide.
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - (interactive ? 1 : 2))
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
        isOpaque = false
        ignoresMouseEvents = !interactive
        sharingType = .none
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        let root = NSView(frame: CGRect(origin: .zero, size: frame.size))
        root.wantsLayer = true
        contentView = root
        setFrame(frame, display: false)
    }

    func show(_ visible: Bool) {
        guard visible != isVisible else { return }
        if visible { orderFrontRegardless() } else { orderOut(nil) }
        ScreenCapturePipeline.overlayWindowsDidChange()
    }
}

private final class GuideCloseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Session-local scene in top-left Quartz points. The scene owns the only
/// mutable references to its views. Callers retain IDs, never panel pointers.
@MainActor
public final class SkydiveOverlayEngine: NSObject {
    public static let green = NSColor(srgbRed: 52/255, green: 198/255, blue: 88/255, alpha: 1)
    public var onDismiss: ((String) -> Void)?

    private struct Annotation {
        let id: String
        let anchor: CGPoint
        var owner: String?
        var card: OverlayCard?
        var shapes: [CAShapeLayer] = []
        var width: CGFloat = 0
        var isFill = false
        var text: String = ""
        var color: NSColor
        var revision: UInt64 = 0
    }

    private var scene: [String: Annotation] = [:]
    private var order: [String] = []
    private var revision: UInt64 = 0
    private var sheets: [GuidePanel] = []
    private var primaryHeight: CGFloat = 0
    private var closePanel: GuidePanel?
    private var hovered: String?
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var closed = false
    private let hoverDismissal: Bool

    package var panels: [NSPanel] { sheets }
    package var closeControl: NSPanel? { closePanel }
    public var isEmpty: Bool { scene.isEmpty }
    public func revision(of id: String) -> UInt64? { scene[id]?.revision }
    public func anchor(of id: String) -> CGPoint? { scene[id]?.anchor }
    public func cardFrame(id: String) -> CGRect? {
        guard let card = scene[id]?.card, let sheet = card.window else { return nil }
        let frame = sheet.convertToScreen(card.frame)
        return CGRect(x: frame.minX, y: primaryHeight - frame.maxY, width: frame.width, height: frame.height)
    }

    public init(hoverDismissal: Bool = true) {
        self.hoverDismissal = hoverDismissal
        super.init()
        rebuild()
        NotificationCenter.default.addObserver(self, selector: #selector(rebuild),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    isolated deinit { close() }

    @objc private func rebuild() {
        guard !closed else { return }
        // An old screen coordinate is no longer evidence of a target after
        // rearranging displays. Wait for the next verified projection.
        clearAnnotations()
        sheets.forEach { $0.close() }
        primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        sheets = NSScreen.screens.map { GuidePanel(frame: $0.frame) }
        ScreenCapturePipeline.overlayWindowsDidChange()
    }

    public func close() {
        guard !closed else { return }
        closed = true
        NotificationCenter.default.removeObserver(self)
        clearAnnotations()
        closePanel?.close()
        closePanel = nil
        sheets.forEach { $0.close() }
        sheets.removeAll()
        ScreenCapturePipeline.overlayWindowsDidChange()
    }

    public func displayCard(id: String, text: String, at point: CGPoint, width: CGFloat = 395,
                            color: NSColor = .white, streamDuration: TimeInterval = 0.85) {
        card(.card, id: id, text: text, at: point, width: width, color: color, duration: streamDuration)
    }

    public func displayText(id: String, text: String, at point: CGPoint, width: CGFloat = 320,
                            color: NSColor = .white, streamDuration: TimeInterval = 0.55) {
        card(.text, id: id, text: text, at: point, width: width, color: color, duration: streamDuration)
    }

    public func askQuestion(id: String, text: String, at point: CGPoint) {
        card(.question, id: id, text: text, at: point, width: 360, color: .white)
    }

    public func showStepNumber(id: String, number: Int, at point: CGPoint) {
        card(.step, id: id, text: String(number), at: point, width: 110, color: .systemBlue)
    }

    public func displayProgress(id: String, text: String, fraction: Double, at point: CGPoint) {
        guard fraction.isFinite else { return }
        card(.progress, id: id, text: text, at: point, width: 310, color: .white, fraction: fraction)
    }

    private func card(_ style: OverlayCard.Style, id: String, text: String, at point: CGPoint, width: CGFloat,
                      color: NSColor, duration: TimeInterval = 0, fraction: Double = 0) {
        guard canInsert(id), width.isFinite, !text.isEmpty,
              let sheet = sheets.first(where: {
                  CGRect(x: $0.frame.minX, y: primaryHeight - $0.frame.maxY,
                         width: $0.frame.width, height: $0.frame.height).contains(point)
              }),
              let root = sheet.contentView else { return }
        let view: OverlayCard
        if let previous = scene[id], let existing = previous.card, existing.window === sheet, existing.style == style {
            view = existing
        } else {
            removeAnnotation(id: id)
            view = OverlayCard(style: style)
            root.addSubview(view)
        }
        let message = String(text.prefix(2048))
        let limit = min(max(width, 96), root.bounds.width - 32)
        view.setColor(color)
        view.update(text: message, width: limit, height: root.bounds.height - 32, fraction: fraction, duration: duration)
        place(view, at: point, in: sheet)
        let item = Annotation(id: id, anchor: point, card: view, width: limit, text: message, color: color)
        store(item)
        sheet.show(true)
    }

    private func place(_ view: OverlayCard, at point: CGPoint, in panel: NSWindow) {
        let local = CursorGeometry(frame: panel.frame, primaryHeight: primaryHeight).local(point)
        let safe = panel.convertFromScreen(panel.screen?.visibleFrame ?? panel.frame).insetBy(dx: 16, dy: 16)
        let x = max(safe.minX, min(local.x, safe.maxX - view.frame.width))
        let y = min(safe.maxY, max(local.y, safe.minY + view.frame.height))
        view.setFrameOrigin(CGPoint(x: x.rounded(), y: (y - view.frame.height).rounded()))
    }

    public func drawArrow(id: String, from a: CGPoint, to b: CGPoint, color: NSColor = .white, owner: String? = nil) {
        let angle = atan2(b.y - a.y, b.x - a.x)
        let length = hypot(b.y - a.y, b.x - a.x)
        guard length.isFinite, length >= 4 else { return }
        let tip = CGPoint(x: b.x - cos(angle) * min(6, length * 0.1), y: b.y - sin(angle) * min(6, length * 0.1))
        let head = min(19, 0.32 * length)
        let path = CGMutablePath()
        path.move(to: a)
        path.addLine(to: tip)
        for offset in [-0.56, 0.56] {
            path.move(to: tip)
            path.addLine(to: CGPoint(x: tip.x - head * cos(angle + offset), y: tip.y - head * sin(angle + offset)))
        }
        shape(id: id, anchor: b, path: path, color: color, owner: owner)
    }

    public func drawCircle(id: String, rect: CGRect, color: NSColor = .systemBlue, owner: String? = nil) {
        guard valid(rect) else { return }
        shape(id: id, anchor: rect.origin, path: CGPath(ellipseIn: rect, transform: nil), color: color, owner: owner)
    }

    public func drawRectangle(id: String, rect: CGRect, color: NSColor = .systemBlue) {
        guard valid(rect) else { return }
        let radius = min(10, rect.width/2, rect.height/2)
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        shape(id: id, anchor: rect.origin, path: path, color: color)
    }

    public func highlightRegion(id: String, rect: CGRect, color: NSColor = .systemBlue) {
        guard valid(rect) else { return }
        shape(id: id, anchor: rect.origin, path: CGPath(rect: rect, transform: nil), color: color, fill: true)
    }

    private func valid(_ rect: CGRect) -> Bool {
        !rect.isEmpty && !rect.isInfinite && rect.minX.isFinite && rect.maxX.isFinite &&
            rect.minY.isFinite && rect.maxY.isFinite
    }

    private func shape(id: String, anchor: CGPoint, path: CGPath, color: NSColor, owner: String? = nil, fill: Bool = false) {
        guard canInsert(id) else { return }
        if let owner, (owner == id || scene[owner]?.card == nil) { return }
        var item = Annotation(id: id, anchor: anchor, owner: owner, isFill: fill, color: color)
        for sheet in sheets {
            var transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1,
                                              tx: -sheet.frame.minX, ty: primaryHeight - sheet.frame.minY)
            guard let local = path.copy(using: &transform), let root = sheet.contentView?.layer,
                  root.bounds.intersects(local.boundingBoxOfPath.insetBy(dx: -4, dy: -4)) else { continue }
            let ink = CAShapeLayer()
            ink.contentsScale = sheet.backingScaleFactor
            ink.path = local
            ink.lineWidth = fill ? 1 : 4
            ink.lineCap = .round
            ink.lineJoin = .round
            ink.zPosition = fill ? -2 : -1
            ink.strokeColor = color.withAlphaComponent(fill ? 0.4 : 1).cgColor
            ink.fillColor = fill ? color.withAlphaComponent(0.24).cgColor : nil
            if !fill {
                ink.shadowColor = NSColor.black.cgColor
                ink.shadowOpacity = 0.35
                ink.shadowRadius = 3
                ink.shadowOffset = CGSize(width: 0, height: -1)
                if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    let draw = CABasicAnimation(keyPath: "strokeEnd")
                    draw.duration = 0.28
                    draw.fromValue = 0
                    draw.toValue = 1
                    draw.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    ink.add(draw, forKey: "reveal")
                }
            }
            item.shapes.append(ink)
            root.addSublayer(ink)
            sheet.show(true)
        }
        guard !item.shapes.isEmpty else { return }
        removeAnnotation(id: id)
        store(item)
    }

    private func canInsert(_ id: String) -> Bool {
        !closed && !id.isEmpty && id.utf8.count <= 256 && (scene[id] != nil || scene.count < 128)
    }

    private func store(_ item: Annotation) {
        if scene[item.id] == nil { order.append(item.id) }
        revision &+= 1
        scene[item.id] = item
        scene[item.id]?.revision = revision
        if hoverDismissal && localMonitor == nil { startHover() }
    }

    /// Revision checks prevent a delayed edit from resurrecting or replacing
    /// a dismissed guide. Linked arrows keep their original endpoint.
    @discardableResult
    public func updateAnnotation(id: String, text: String? = nil, color: NSColor? = nil,
                                 streamDuration: TimeInterval = 0, expectedRevision: UInt64? = nil) -> Bool {
        guard var item = scene[id], expectedRevision == nil || expectedRevision == item.revision,
              text != nil || color != nil else { return false }
        if let text, (text.isEmpty || item.card == nil) { return false }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if let color {
            item.color = color
            item.card?.setColor(color)
            for line in item.shapes {
                line.strokeColor = color.withAlphaComponent(item.isFill ? 0.4 : 1).cgColor
                if item.isFill { line.fillColor = color.withAlphaComponent(0.24).cgColor }
            }
            for child in order where scene[child]?.owner == id {
                updateAnnotation(id: child, color: color)
            }
        }
        if let text, let card = item.card, let sheet = card.window {
            item.text = String(text.prefix(2048))
            card.update(text: item.text, width: item.width, height: sheet.frame.height - 32,
                        fraction: card.completion, duration: streamDuration)
            place(card, at: item.anchor, in: sheet)
        }
        store(item)
        return true
    }

    public func removeAnnotation(id: String, expectedRevision: UInt64? = nil) {
        guard expectedRevision == nil || scene[id]?.revision == expectedRevision,
              let item = scene.removeValue(forKey: id) else { return }
        if hovered == id { hideClose() }
        item.card?.removeFromSuperview()
        item.shapes.forEach { $0.removeFromSuperlayer() }
        order.removeAll { $0 == id }
        for child in order where scene[child]?.owner == id { removeAnnotation(id: child) }
        for panel in sheets where panel.contentView?.layer?.sublayers?.isEmpty != false { panel.show(false) }
        if scene.isEmpty { stopHover() }
    }

    public func clearAnnotations() {
        stopHover()
        for item in scene.values {
            item.card?.removeFromSuperview()
            item.shapes.forEach { $0.removeFromSuperlayer() }
        }
        order.removeAll()
        scene.removeAll()
        sheets.forEach { $0.show(false) }
    }

    /// Restrict local follow-ups to explicit guide edits with a live referent.
    /// General instructions still go to the command router.
    @discardableResult
    public func handleCommand(_ command: String) -> Bool {
        guard !isEmpty else { return false }
        let words = command.lowercased().split { !$0.isLetter }.map(String.init)
        let normalized = words.joined(separator: " ")
        if ["clear", "clear annotations", "clear guides", "clear the screen"].contains(normalized) {
            let dismissed = order
            clearAnnotations()
            dismissed.forEach { onDismiss?($0) }
            return true
        }
        guard let id = order.last(where: { scene[$0]?.card?.style == .card || scene[$0]?.card?.style == .text }),
              let name = words.last,
              ["make the background", "make the card", "make it", "change the background to",
               "change the card to"].contains(words.dropLast().joined(separator: " ")) else { return false }
        let colors: [String: NSColor] = ["green": Self.green, "white": .white, "black": .black,
            "yellow": .systemYellow, "blue": .systemBlue, "purple": .systemPurple, "red": .systemRed]
        guard let color = colors[name] else { return false }
        return updateAnnotation(id: id, color: color)
    }

    // Only the 22 pt close affordance can receive clicks. The display-wide
    // panels stay passive even while the pointer is over an instruction.
    private func startHover() {
        guard localMonitor == nil else { return }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            self?.hover(at: NSEvent.mouseLocation)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            self?.hover(at: NSEvent.mouseLocation)
            return event
        }
    }

    private func stopHover() {
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
        hideClose()
    }

    private func hideClose() {
        hovered = nil
        closePanel?.show(false)
    }

    package func hover(at point: CGPoint) {
        guard hoverDismissal else { return }
        if let closePanel, closePanel.isVisible, closePanel.frame.insetBy(dx: -5, dy: -5).contains(point) { return }
        guard let sheet = sheets.first(where: { $0.isVisible && $0.frame.contains(point) }) else {
            hideClose()
            return
        }
        let local = sheet.convertPoint(fromScreen: point)
        for id in order.reversed() {
            if let card = scene[id]?.card, card.window === sheet, card.frame.insetBy(dx: -3, dy: -3).contains(local) {
                showClose(id, on: sheet, bounds: card.frame)
                return
            }
        }
        for id in order.reversed() {
            guard let item = scene[id] else { continue }
            for shape in item.shapes where shape.superlayer === sheet.contentView?.layer {
                guard let path = shape.path else { continue }
                let bounds = path.boundingBoxOfPath
                guard bounds.insetBy(dx: -5, dy: -5).contains(local) else { continue }
                if !item.isFill, hovered != id,
                   !path.copy(strokingWithWidth: 12, lineCap: .round, lineJoin: .round, miterLimit: 1).contains(local) {
                    continue
                }
                showClose(id, on: sheet, bounds: bounds)
                return
            }
        }
        hideClose()
    }

    private func showClose(_ id: String, on sheet: NSPanel, bounds: CGRect) {
        guard hovered != id else { return }
        hovered = id
        if closePanel == nil {
            let panel = GuidePanel(frame: CGRect(x: 0, y: 0, width: 22, height: 22), interactive: true)
            let button = GuideCloseButton(frame: CGRect(origin: .zero, size: panel.frame.size))
            button.isBordered = false
            button.title = ""
            button.setAccessibilityLabel("Dismiss guide")
            button.wantsLayer = true
            button.layer?.cornerRadius = 11
            button.layer?.backgroundColor = NSColor(white: 0.1, alpha: 0.95).cgColor
            let path = CGMutablePath()
            path.move(to: CGPoint(x: 7.5, y: 7.5))
            path.addLine(to: CGPoint(x: 14.5, y: 14.5))
            path.move(to: CGPoint(x: 14.5, y: 7.5))
            path.addLine(to: CGPoint(x: 7.5, y: 14.5))
            let cross = CAShapeLayer()
            cross.frame = button.bounds
            cross.path = path
            cross.lineCap = .round
            cross.lineWidth = 1.7
            cross.strokeColor = NSColor.white.cgColor
            cross.contentsScale = sheet.backingScaleFactor
            button.layer?.addSublayer(cross)
            button.target = self
            button.action = #selector(dismissHovered)
            panel.contentView = button
            closePanel = panel
        }
        let x = max(2, min(bounds.minX - 8, sheet.frame.width - 24))
        let y = min(sheet.frame.height - 24, max(2, bounds.maxY - 14))
        closePanel?.setFrameOrigin(sheet.convertPoint(toScreen: CGPoint(x: x, y: y)))
        closePanel?.show(true)
    }

    @objc private func dismissHovered() {
        guard let hovered else { return }
        removeAnnotation(id: hovered)
        onDismiss?(hovered)
    }
}
