import AppKit
import ImageIO
import QuartzCore

@MainActor
private final class GuidePanel: NSPanel {
    override var canBecomeMain: Bool { false }
    override var canBecomeKey: Bool { false }
    override func constrainFrameRect(_ rect: NSRect, to screen: NSScreen?) -> NSRect { rect }

    init(frame: CGRect, interactive: Bool = false) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = interactive ? "Dismiss guide" : "Slipstream guidance"
        // Leave the command capsule and Stop above even a full-width guide.
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - (interactive ? 1 : 2))
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
        isOpaque = false
        ignoresMouseEvents = !interactive
        sharingType = ScreenCapturePipeline.preferredWindowSharingType
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        let root = NSView(frame: CGRect(origin: .zero, size: frame.size))
        root.wantsLayer = true
        contentView = root
        setFrame(frame, display: false)
    }

    func show(_ visible: Bool, bringToFront: Bool = false) {
        if visible == isVisible {
            if visible && bringToFront { orderFrontRegardless() }
            return
        }
        // The filter discovers offscreen windows too. Invalidate pending
        // frames before any pixels from a new panel can reach the display.
        if !visible { orderOut(nil) }
        ScreenCapturePipeline.overlayWindowsDidChange()
        if visible { orderFrontRegardless() }
    }
}

private final class GuideCloseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
private final class GuideActionButton: NSButton {
    var onClick: (() -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    @objc func invokeAction() {
        onClick?()
    }
}

@MainActor
private struct GuideMark {
    enum Kind { case outline, shaft, head, region }

    let kind: Kind
    let layer = CAShapeLayer()

    init(_ kind: Kind, path: CGPath, color: NSColor, scale: CGFloat) {
        self.kind = kind
        layer.contentsScale = scale
        layer.path = path
        layer.lineWidth = kind == .region ? 2 : (kind == .shaft ? 3.5 : 4)
        layer.lineCap = .round
        layer.lineJoin = .round
        layer.zPosition = kind == .region ? -2 : -1
        setColor(color, animated: false)
        guard kind != .region else { return }
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = 0.35
        layer.shadowRadius = 3
        layer.shadowOffset = CGSize(width: 0, height: -1)
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        // The stroke draws in over 220 ms like a pen; the head fades in as
        // the pen arrives so the tip never appears ahead of its shaft.
        let draw: CAAnimation
        if kind == .head {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = 0.1
            fade.beginTime = CACurrentMediaTime() + 0.14
            fade.fillMode = .backwards
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            draw = fade
        } else {
            let stroke = CABasicAnimation(keyPath: "strokeEnd")
            stroke.fromValue = 0
            stroke.toValue = 1
            stroke.duration = 0.22
            stroke.timingFunction = OverlayCard.springOut
            draw = stroke
        }
        layer.add(draw, forKey: "reveal")
    }

    func setColor(_ color: NSColor, animated: Bool) {
        let opaque = color.withAlphaComponent(1).cgColor
        let stroke = kind == .head ? nil : opaque
        let fill = kind == .region ? color.withAlphaComponent(0.18).cgColor : (kind == .head ? opaque : nil)
        let animate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        func transition(_ key: String, from: CGColor?, to: CGColor?) {
            guard animate, let from, let to, from != to else {
                layer.removeAnimation(forKey: key)
                return
            }
            let change = CABasicAnimation(keyPath: key)
            change.fromValue = from
            change.toValue = to
            change.duration = 0.16
            change.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(change, forKey: key)
        }
        if animated {
            let current = layer.presentation() ?? layer
            transition("strokeColor", from: current.strokeColor, to: stroke)
            transition("fillColor", from: current.fillColor, to: fill)
        }
        layer.strokeColor = stroke
        layer.fillColor = fill
    }
}

/// Session-local scene in top-left Quartz points. The scene owns the only
/// mutable references to its views. Callers retain IDs, never panel pointers.
@MainActor
public final class SlipstreamOverlayEngine: NSObject {
    public static let green = NSColor(srgbRed: 52/255, green: 198/255, blue: 88/255, alpha: 1)
    public var onDismiss: ((String) -> Void)?

    private static func color(named name: String) -> NSColor? {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty else { return nil }
        if cleaned.hasPrefix("#") {
            return hexColor(cleaned)
        }
        let parts = cleaned.split(whereSeparator: \.isWhitespace).map(String.init)
        if parts.count == 2, let base = baseColor(named: parts[1]) {
            return applyShade(parts[0], to: base) ?? base
        }
        return baseColor(named: cleaned)
    }

    private static func baseColor(named name: String) -> NSColor? {
        switch name {
        case "white": .white
        case "green": green
        case "blue": .systemBlue
        case "cyan": .systemCyan
        case "yellow": .systemYellow
        case "amber": NSColor(srgbRed: 1, green: 0.72, blue: 0.13, alpha: 1)
        case "red": .systemRed
        case "pink": .systemPink
        case "purple": .systemPurple
        case "orange": .systemOrange
        case "teal": .systemTeal
        case "indigo": .systemIndigo
        case "mint": .systemMint
        case "violet": NSColor(srgbRed: 0.56, green: 0.27, blue: 0.96, alpha: 1)
        case "magenta": NSColor(srgbRed: 0.92, green: 0.16, blue: 0.68, alpha: 1)
        case "brown": .systemBrown
        case "gray", "grey": .systemGray
        case "gold", "golden": NSColor(srgbRed: 0.95, green: 0.77, blue: 0.19, alpha: 1)
        case "dark": NSColor(srgbRed: 0.10, green: 0.12, blue: 0.16, alpha: 1)
        case "light": NSColor(srgbRed: 0.94, green: 0.95, blue: 0.97, alpha: 1)
        case "black": .black
        case "navy": NSColor(srgbRed: 0.08, green: 0.16, blue: 0.42, alpha: 1)
        case "lavender": NSColor(srgbRed: 0.72, green: 0.62, blue: 0.96, alpha: 1)
        case "lime": NSColor(srgbRed: 0.52, green: 0.88, blue: 0.18, alpha: 1)
        case "turquoise", "aqua": NSColor(srgbRed: 0.18, green: 0.82, blue: 0.78, alpha: 1)
        case "coral": NSColor(srgbRed: 1.0, green: 0.46, blue: 0.36, alpha: 1)
        case "crimson": NSColor(srgbRed: 0.82, green: 0.08, blue: 0.22, alpha: 1)
        case "silver": NSColor(srgbRed: 0.76, green: 0.78, blue: 0.82, alpha: 1)
        case "beige": NSColor(srgbRed: 0.92, green: 0.87, blue: 0.76, alpha: 1)
        case "maroon": NSColor(srgbRed: 0.50, green: 0.08, blue: 0.14, alpha: 1)
        case "olive": NSColor(srgbRed: 0.46, green: 0.52, blue: 0.14, alpha: 1)
        default: nil
        }
    }

    private static func applyShade(_ shade: String, to base: NSColor) -> NSColor? {
        guard let rgb = base.usingColorSpace(.sRGB) else { return nil }
        let r = rgb.redComponent, g = rgb.greenComponent, b = rgb.blueComponent
        func mix(_ target: CGFloat, _ amount: CGFloat) -> NSColor {
            NSColor(srgbRed: r + (target - r) * amount,
                    green: g + (target - g) * amount,
                    blue: b + (target - b) * amount, alpha: 1)
        }
        switch shade {
        case "dark", "deep": return mix(0, 0.38)
        case "light", "pale", "pastel", "baby": return mix(1, 0.42)
        case "bright", "neon", "hot":
            return NSColor(srgbRed: min(1, r * 1.15), green: min(1, g * 1.15), blue: min(1, b * 1.15), alpha: 1)
        case "sky": return mix(1, 0.30)
        case "royal": return mix(0, 0.22)
        default: return nil
        }
    }

    private static func hexColor(_ hexString: String) -> NSColor? {
        let raw = String(hexString.dropFirst())
        let expanded: String
        switch raw.count {
        case 3:
            expanded = raw.map { "\($0)\($0)" }.joined()
        case 6:
            expanded = raw
        case 8:
            expanded = raw
        default:
            return nil
        }
        guard let value = UInt64(expanded, radix: 16) else { return nil }
        if expanded.count == 8 {
            let r = CGFloat((value >> 24) & 0xFF) / 255
            let g = CGFloat((value >> 16) & 0xFF) / 255
            let b = CGFloat((value >> 8) & 0xFF) / 255
            let a = CGFloat(value & 0xFF) / 255
            return NSColor(srgbRed: r, green: g, blue: b, alpha: max(0.2, a))
        }
        let r = CGFloat((value >> 16) & 0xFF) / 255
        let g = CGFloat((value >> 8) & 0xFF) / 255
        let b = CGFloat(value & 0xFF) / 255
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
    }

    @MainActor
    private struct Annotation {
        let id: String
        let anchor: CGPoint
        var owner: String?
        var card: OverlayCard?
        var target: CGRect?
        var label: OverlayCard?
        var shapes: [GuideMark] = []
        var dismiss: GuidePanel?
        var actionPanel: GuidePanel?
        var reference: GuidePanel?
        var width: CGFloat = 0
        var revision: UInt64 = 0

        func detach() {
            card?.removeFromSuperview()
            label?.removeFromSuperview()
            shapes.forEach { $0.layer.removeFromSuperlayer() }
            for panel in [dismiss, actionPanel, reference].compactMap({ $0 }) {
                panel.show(false)
                panel.close()
            }
        }
    }

    private var scene: [String: Annotation] = [:]
    private var order: [String] = []
    private var imageLoads: [String: Task<Void, Never>] = [:]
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
    package var closeControl: NSPanel? {
        if let hovered { return scene[hovered]?.dismiss ?? closePanel }
        return order.reversed().lazy.compactMap { self.scene[$0]?.dismiss }.first ?? closePanel
    }
    public var isEmpty: Bool { scene.isEmpty }
    /// Presentation order, oldest first. A pending image is not yet visible.
    public func activeAnnotationIDs() -> [String] { order }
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

    /// Display a question card with clickable action buttons (e.g. Allow / Cancel)
    /// in a separate non-activating interactive panel right below the card.
    public func askQuestion(id: String, text: String, at point: CGPoint,
                            actions: [(title: String, value: String, primary: Bool)],
                            onAction: @escaping @MainActor (String) -> Void) {
        card(.question, id: id, text: text, at: point, width: 360, color: .white)
        guard !actions.isEmpty, var item = scene[id], let cardView = item.card,
              let sheet = cardView.window else { return }
        item.actionPanel?.show(false)
        item.actionPanel?.close()
        let bar = makeActionPanel(actions: actions, onAction: onAction, scale: sheet.backingScaleFactor)
        item.actionPanel = bar
        positionActionPanel(bar, on: sheet, bounds: cardView.frame)
        scene[id] = item
        bar.show(true, bringToFront: true)
    }

    public func showStepNumber(id: String, number: Int, at point: CGPoint) {
        card(.step, id: id, text: String(number), at: point, width: 110, color: .systemBlue)
    }

    public func displayProgress(id: String, text: String, fraction: Double, at point: CGPoint) {
        guard fraction.isFinite else { return }
        card(.progress, id: id, text: text, at: point, width: 310, color: .white, fraction: fraction)
    }

    /// Center the numbered callout on the target.
    public func showStepBadge(id: String, number: Int, at point: CGPoint, owner: String? = nil) {
        card(.badge, id: id, text: String(number), at: point, width: 224, color: .systemBlue, owner: owner)
    }

    public func showInlinePrompt(id: String, text: String, near rect: CGRect) {
        guard valid(rect), let sheet = sheet(intersecting: rect) else { return }
        let visible = rect.intersection(quartzFrame(of: sheet))
        card(.prompt, id: id, text: text, at: CGPoint(x: visible.midX, y: visible.midY),
             width: 286, color: .white, target: rect)
    }

    /// Decode off the main actor. Leave an existing reference visible until
    /// its replacement is ready, and never install a canceled request.
    public func displayReferenceImage(id: String, imageURL: URL, at origin: CGPoint, maxWidth: CGFloat = 320) {
        guard canInsert(id), maxWidth.isFinite, maxWidth >= 1,
              let sheet = sheets.first(where: { quartzFrame(of: $0).contains(origin) }) else { return }
        let safe = safeArea(in: sheet)
        let width = min(maxWidth, safe.width)
        let pixels = min(4096, max(width, safe.height) * sheet.backingScaleFactor)
        imageLoads[id]?.cancel()
        imageLoads[id] = Task { [weak self, weak sheet] in
            let image = await Self.thumbnail(from: imageURL, maxPixels: pixels)
            guard !Task.isCancelled, let self else { return }
            self.imageLoads[id] = nil
            guard let image, let sheet, self.canInsert(id) else { return }
            self.presentReference(image, id: id, at: origin, width: width, in: sheet)
        }
    }

    @concurrent
    private static func thumbnail(from url: URL, maxPixels: CGFloat) async -> CGImage? {
        func decode(_ file: URL) -> CGImage? {
            guard !Task.isCancelled, let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
        if url.isFileURL { return decode(url) }
        guard !Task.isCancelled, ["https", "http"].contains(url.scheme?.lowercased()) else { return nil }
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        guard let (file, response) = try? await session.download(from: url) else { return nil }
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        return decode(file)
    }

    private func presentReference(_ image: CGImage, id: String, at point: CGPoint, width: CGFloat, in sheet: GuidePanel) {
        let safe = safeArea(in: sheet)
        let inset = min(6, width / 8)
        let ratio = min(1, (width - 2 * inset) / CGFloat(image.width),
                        (safe.height - 2 * inset) / CGFloat(image.height))
        let size = CGSize(width: CGFloat(image.width) * ratio + 2 * inset,
                          height: CGFloat(image.height) * ratio + 2 * inset)
        let local = CursorGeometry(frame: sheet.frame, primaryHeight: primaryHeight).local(point)
        let origin = clamped(CGPoint(x: local.x, y: local.y - size.height), size: size, in: safe)
        let panel = GuidePanel(frame: sheet.convertToScreen(CGRect(origin: origin, size: size)), interactive: true)
        panel.title = "Reference image"
        panel.hasShadow = true
        let button = dismissButton(for: id, in: panel)
        button.setAccessibilityLabel("Dismiss reference image")
        button.layer?.backgroundColor = NSColor(white: 0.11, alpha: 0.84).cgColor
        button.layer?.cornerRadius = 14
        button.layer?.cornerCurve = .continuous
        button.layer?.borderWidth = 1 / sheet.backingScaleFactor
        button.layer?.borderColor = NSColor.white.withAlphaComponent(0.4).cgColor
        let photo = CALayer()
        photo.frame = button.bounds.insetBy(dx: inset, dy: inset)
        photo.contents = image
        photo.contentsScale = sheet.backingScaleFactor
        photo.contentsGravity = .resizeAspect
        photo.cornerRadius = 8
        photo.cornerCurve = .continuous
        photo.masksToBounds = true
        button.layer?.addSublayer(photo)
        removeAnnotation(id: id)
        store(Annotation(id: id, anchor: point, reference: panel))
        panel.show(true)
    }

    private func quartzFrame(of sheet: NSWindow) -> CGRect {
        CGRect(x: sheet.frame.minX, y: primaryHeight - sheet.frame.maxY,
               width: sheet.frame.width, height: sheet.frame.height)
    }

    private func sheet(intersecting rect: CGRect) -> GuidePanel? {
        func area(_ sheet: GuidePanel) -> CGFloat {
            let overlap = rect.intersection(quartzFrame(of: sheet))
            return overlap.width * overlap.height
        }
        guard let best = sheets.max(by: { area($0) < area($1) }), area(best) > 0 else { return nil }
        return best
    }

    private func safeArea(in sheet: NSWindow) -> CGRect {
        sheet.convertFromScreen(sheet.screen?.visibleFrame ?? sheet.frame).insetBy(dx: 16, dy: 16)
    }

    private func nearestSheet(to point: CGPoint) -> GuidePanel? {
        if let containing = sheets.first(where: { quartzFrame(of: $0).contains(point) }) {
            return containing
        }
        return sheets.min { a, b in
            let fa = quartzFrame(of: a), fb = quartzFrame(of: b)
            let da = hypot(max(fa.minX - point.x, 0, point.x - fa.maxX),
                           max(fa.minY - point.y, 0, point.y - fa.maxY))
            let db = hypot(max(fb.minX - point.x, 0, point.x - fb.maxX),
                           max(fb.minY - point.y, 0, point.y - fb.maxY))
            return da < db
        }
    }

    private func card(_ style: OverlayCard.Style, id: String, text: String, at point: CGPoint, width: CGFloat,
                      color: NSColor, duration: TimeInterval = 0, fraction: Double = 0,
                      owner: String? = nil, target: CGRect? = nil) {
        guard canInsert(id, owner: owner), width.isFinite, point.x.isFinite, point.y.isFinite, !text.isEmpty,
              let sheet = nearestSheet(to: point),
              let root = sheet.contentView else { return }
        let frame = quartzFrame(of: sheet)
        let clampedPoint = CGPoint(
            x: min(max(point.x, frame.minX), max(frame.minX, frame.maxX - 1)),
            y: min(max(point.y, frame.minY), max(frame.minY, frame.maxY - 1))
        )

        let view: OverlayCard
        let raise: Bool
        var entering = false
        if let existing = scene[id]?.card, existing.window === sheet, existing.style == style {
            view = existing
            raise = root.subviews.last !== view
            if raise { root.addSubview(view, positioned: .above, relativeTo: nil) }
        } else {
            removeAnnotation(id: id)
            view = OverlayCard(style: style)
            root.addSubview(view)
            raise = false
            entering = true
        }
        let safe = safeArea(in: sheet)
        let limit = min(max(width, 96), safe.width)
        view.setColor(color, animated: scene[id] != nil)
        view.update(text: String(text.prefix(2048)), width: limit, height: safe.height,
                    fraction: fraction, duration: duration)
        var item = Annotation(id: id, anchor: clampedPoint, owner: owner, card: view, target: target, width: limit)
        if style == .card && hoverDismissal {
            item.dismiss = scene[id]?.dismiss ?? makeClosePanel(for: id, scale: sheet.backingScaleFactor)
        }
        item.actionPanel = scene[id]?.actionPanel
        place(item, in: sheet)
        store(item)
        sheet.show(true)
        if entering { view.animateEntrance() }
        item.dismiss?.show(true, bringToFront: raise)
    }

    /// Styles that read as free-floating panels. Badges and steps sit on
    /// their target by design, and labels belong to a highlighted region.
    private static func avoidsCollisions(_ style: OverlayCard.Style) -> Bool {
        switch style {
        case .card, .text, .question, .progress: true
        case .prompt, .step, .badge, .label: false
        }
    }

    /// Breathing room kept between neighbouring cards and the display edge.
    public static let cardSpacing: CGFloat = 14

    /// Find the origin closest to `requested` whose frame clears every
    /// existing card by `cardSpacing` and stays inside `screenBounds`.
    /// Candidates nudge below, beside, then above each blocking card; the
    /// clamped request is returned unchanged when nothing collides or no
    /// clear spot exists. Coordinates may be in any consistent space with
    /// y increasing upward (AppKit) — "below" means smaller y.
    public static func resolvedCardOrigin(requested: CGPoint, size: CGSize, existingFrames: [CGRect],
                                          screenBounds: CGRect) -> CGPoint {
        let gap = cardSpacing
        func clamp(_ point: CGPoint) -> CGPoint {
            CGPoint(x: max(screenBounds.minX, min(point.x.rounded(), screenBounds.maxX - size.width)),
                    y: max(screenBounds.minY, min(point.y.rounded(), screenBounds.maxY - size.height)))
        }
        let obstacles = existingFrames.filter { !$0.isNull && !$0.isEmpty && !$0.isInfinite }
        func clear(_ origin: CGPoint) -> Bool {
            // A tolerance below one point keeps exact-gap neighbours legal
            // after rounding.
            let frame = CGRect(origin: origin, size: size).insetBy(dx: -(gap - 0.5), dy: -(gap - 0.5))
            return !obstacles.contains { $0.intersects(frame) }
        }
        let start = clamp(requested)
        guard !clear(start) else { return start }

        // Preference order breaks distance ties: below, right, left, above.
        var candidates: [(CGPoint, CGFloat)] = []
        for frame in obstacles {
            candidates.append((CGPoint(x: requested.x, y: frame.minY - gap - size.height), 0))
            candidates.append((CGPoint(x: frame.maxX + gap, y: requested.y), 1))
            candidates.append((CGPoint(x: frame.minX - gap - size.width, y: requested.y), 2))
            candidates.append((CGPoint(x: requested.x, y: frame.maxY + gap), 3))
            // Corner-aligned variants escape a row or column of cards.
            candidates.append((CGPoint(x: frame.minX, y: frame.minY - gap - size.height), 4))
            candidates.append((CGPoint(x: frame.maxX + gap, y: frame.maxY - size.height), 5))
        }
        var best: (origin: CGPoint, score: CGFloat)?
        for (point, rank) in candidates {
            let origin = clamp(point)
            guard clear(origin) else { continue }
            let score = hypot(origin.x - requested.x, origin.y - requested.y) + rank * 0.25
            if best.map({ score < $0.score }) ?? true { best = (origin, score) }
        }
        return best?.origin ?? start
    }

    private func place(_ item: Annotation, in sheet: NSWindow) {
        guard let view = item.card else { return }
        let geometry = CursorGeometry(frame: sheet.frame, primaryHeight: primaryHeight)
        let safe = safeArea(in: sheet)
        let size = view.frame.size
        let local = geometry.local(item.anchor)
        var origin = CGPoint(x: local.x, y: local.y - size.height)
        if let target = item.target {
            let rect = geometry.local(target).intersection(sheet.contentView?.bounds ?? safe)
            let x = rect.midX - size.width / 2
            let y = rect.midY - size.height / 2
            let gap: CGFloat = 12
            // Try either side first, then below and above. Clamp only after
            // choosing a side, so an edge prompt doesn't cover its control.
            let choices = [
                CGPoint(x: rect.maxX + gap, y: y), CGPoint(x: rect.minX - size.width - gap, y: y),
                CGPoint(x: x, y: rect.minY - size.height - gap), CGPoint(x: x, y: rect.maxY + gap)
            ].map { clamped($0, size: size, in: safe) }
            origin = choices.first { !CGRect(origin: $0, size: size).intersects(rect) } ?? choices[0]
        } else if view.style == .badge {
            origin = CGPoint(x: local.x - size.width / 2, y: local.y - size.height / 2)
        } else if Self.avoidsCollisions(view.style) {
            // Only older cards are obstacles, so a newer card never pushes an
            // earlier one around when that card's text later updates.
            let older = order.firstIndex(of: item.id).map { order[..<$0] } ?? order[...]
            let frames = older.compactMap { id -> CGRect? in
                guard let other = scene[id]?.card, other !== view, other.window === sheet,
                      Self.avoidsCollisions(other.style) else { return nil }
                return other.frame
            }
            origin = Self.resolvedCardOrigin(requested: origin, size: size, existingFrames: frames,
                                             screenBounds: safe)
        }
        view.setFrameOrigin(clamped(origin, size: size, in: safe))
        if let panel = item.dismiss {
            positionClose(panel, on: sheet, bounds: view.frame)
        } else if hovered == item.id, let closePanel {
            positionClose(closePanel, on: sheet, bounds: view.frame)
        }
        if let bar = item.actionPanel {
            positionActionPanel(bar, on: sheet, bounds: view.frame)
        }
    }

    private func clamped(_ point: CGPoint, size: CGSize, in area: CGRect) -> CGPoint {
        CGPoint(x: max(area.minX, min(point.x.rounded(), area.maxX - size.width)),
                y: max(area.minY, min(point.y.rounded(), area.maxY - size.height)))
    }

    public func drawArrow(id: String, from a: CGPoint, to b: CGPoint, color: NSColor = .white, owner: String? = nil) {
        let dx = b.x - a.x, dy = b.y - a.y
        let length = hypot(dx, dy)
        guard length.isFinite, length >= 4 else { return }
        let ux = dx / length, uy = dy / length
        let gap = min(6, length * 0.1)
        let tip = CGPoint(x: b.x - ux * gap, y: b.y - uy * gap)
        let bend = min(42, length * 0.14)
        let control = CGPoint(x: a.x + dx * 0.5 - uy * bend, y: a.y + dy * 0.5 + ux * bend)

        // Orient the head along the terminal tangent, with the rounded
        // shaft ending inside the notch so it never pokes through the tip.
        let tangent = hypot(tip.x - control.x, tip.y - control.y)
        guard tangent.isFinite, tangent > 0.001 else { return }
        let tx = (tip.x - control.x) / tangent, ty = (tip.y - control.y) / tangent
        let head = min(18, length * 0.38)
        let neck = CGPoint(x: tip.x - tx * head * 0.72, y: tip.y - ty * head * 0.72)
        let base = CGPoint(x: tip.x - tx * head, y: tip.y - ty * head)
        let wing = head * 0.49
        let shaft = CGMutablePath()
        shaft.move(to: a)
        shaft.addQuadCurve(to: neck, control: control)
        let pointer = CGMutablePath()
        pointer.move(to: tip)
        pointer.addLine(to: CGPoint(x: base.x - ty * wing, y: base.y + tx * wing))
        pointer.addLine(to: neck)
        pointer.addLine(to: CGPoint(x: base.x + ty * wing, y: base.y - tx * wing))
        pointer.closeSubpath()
        shape(id: id, anchor: b, marks: [(.shaft, shaft), (.head, pointer)], color: color, owner: owner)
    }

    public func drawCircle(id: String, rect: CGRect, color: NSColor = .systemBlue, owner: String? = nil) {
        guard valid(rect) else { return }
        let path = CGPath(ellipseIn: rect, transform: nil)
        shape(id: id, anchor: rect.origin, marks: [(.outline, path)], color: color, owner: owner)
    }

    public func drawRectangle(id: String, rect: CGRect, color: NSColor = .systemBlue) {
        guard valid(rect) else { return }
        let radius = min(10, rect.width/2, rect.height/2)
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        shape(id: id, anchor: rect.origin, marks: [(.outline, path)], color: color)
    }

    public func highlightRegion(id: String, rect: CGRect, color: NSColor) {
        highlightRegion(id: id, rect: rect, color: color, label: nil, owner: nil)
    }

    public func highlightRegion(id: String, rect: CGRect, colorName: String = "cyan",
                                label: String? = nil, owner: String? = nil) {
        guard let color = Self.color(named: colorName) else { return }
        highlightRegion(id: id, rect: rect, color: color, label: label, owner: owner)
    }

    private func highlightRegion(id: String, rect: CGRect, color: NSColor, label: String?, owner: String?) {
        guard valid(rect) else { return }
        let radius = min(12, rect.width / 2, rect.height / 2)
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        shape(id: id, anchor: rect.origin, marks: [(.region, path)], color: color, owner: owner, label: label)
    }

    private func valid(_ rect: CGRect) -> Bool {
        !rect.isEmpty && !rect.isInfinite && rect.minX.isFinite && rect.maxX.isFinite &&
            rect.minY.isFinite && rect.maxY.isFinite
    }

    private func shape(id: String, anchor: CGPoint, marks: [(GuideMark.Kind, CGPath)],
                       color: NSColor, owner: String? = nil, label: String? = nil) {
        guard canInsert(id, owner: owner) else { return }
        var item = Annotation(id: id, anchor: anchor, owner: owner)
        for sheet in sheets {
            guard let root = sheet.contentView, let layer = root.layer else { continue }
            var transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1,
                                              tx: -sheet.frame.minX, ty: primaryHeight - sheet.frame.minY)
            for (kind, path) in marks {
                guard let local = path.copy(using: &transform),
                      root.bounds.intersects(local.boundingBoxOfPath.insetBy(dx: -4, dy: -4)) else { continue }
                let mark = GuideMark(kind, path: local, color: color, scale: sheet.backingScaleFactor)
                item.shapes.append(mark)
                layer.addSublayer(mark.layer)
                if let label, !label.isEmpty, item.label == nil,
                   sheet === self.sheet(intersecting: path.boundingBoxOfPath) {
                    let bounds = local.boundingBoxOfPath.intersection(root.bounds)
                    let safe = safeArea(in: sheet)
                    let badge = OverlayCard(style: .label)
                    badge.setColor(color)
                    badge.update(text: String(label.prefix(128)), width: min(240, safe.width),
                                 height: safe.height, fraction: 0, duration: 0)
                    let corner = CGPoint(x: bounds.minX + 8, y: bounds.maxY - badge.frame.height / 2)
                    badge.setFrameOrigin(clamped(corner, size: badge.frame.size, in: safe))
                    root.addSubview(badge)
                    item.label = badge
                }
                sheet.show(true)
            }
        }
        guard !item.shapes.isEmpty else { return }
        removeAnnotation(id: id)
        store(item)
    }

    private func canInsert(_ id: String, owner: String? = nil) -> Bool {
        guard !closed, !id.isEmpty, id.utf8.count <= 256 else { return false }
        if scene[id] == nil && imageLoads[id] == nil && scene.count + imageLoads.count >= 128,
           Set(scene.keys).union(imageLoads.keys).count >= 128 { return false }
        // A badge can itself own a leader. Reject dangling links and cycles
        // before replacing anything in the scene.
        var ancestor = owner
        while let parent = ancestor {
            guard parent != id, let item = scene[parent], item.card != nil else { return false }
            ancestor = item.owner
        }
        return true
    }

    private func store(_ item: Annotation, presenting: Bool = true) {
        imageLoads.removeValue(forKey: item.id)?.cancel()
        if presenting {
            order.removeAll { $0 == item.id }
            order.append(item.id)
        }
        revision &+= 1
        scene[item.id] = item
        scene[item.id]?.revision = revision
        if hoverDismissal && localMonitor == nil { startHover() }
    }

    /// Top-level annotations eligible for positional recoloring: cards, text,
    /// prompts, progress bars, and standalone boxes/circles/arrows/highlights.
    private func recolorableTargets(includeQuestions: Bool = true) -> [String] {
        order.filter { id in
            guard let item = scene[id], item.reference == nil, item.owner == nil else { return false }
            if let style = item.card?.style {
                if style == .badge || style == .step { return false }
                if !includeQuestions && style == .question { return false }
                return true
            }
            return !item.shapes.isEmpty
        }
    }

    /// Group edits start at top-level cards or standalone marks, so each linked
    /// child mark is updated exactly once. Supports "first", "last", "all",
    /// 1-based ordinals ("1", "2", ...), and explicit annotation IDs.
    @discardableResult
    public func recolor(id: String, colorName: String) -> Bool {
        guard let color = Self.color(named: colorName) else { return false }
        let selector = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch selector {
        case "first":
            guard let first = recolorableTargets().first else { return false }
            return updateAnnotation(id: first, color: color)
        case "last":
            guard let last = recolorableTargets().last else { return false }
            return updateAnnotation(id: last, color: color)
        case "all":
            let targets = recolorableTargets()
            guard !targets.isEmpty else { return false }
            for target in targets { updateAnnotation(id: target, color: color) }
            return true
        default:
            if let ordinal = Int(selector), ordinal >= 1 {
                let targets = recolorableTargets()
                guard ordinal <= targets.count else { return false }
                return updateAnnotation(id: targets[ordinal - 1], color: color)
            }
            return updateAnnotation(id: id, color: color)
        }
    }

    /// Revision checks prevent a delayed edit from resurrecting or replacing
    /// a dismissed guide. Linked arrows keep their original endpoint.
    @discardableResult
    public func updateAnnotation(id: String, text: String? = nil, color: NSColor? = nil,
                                 streamDuration: TimeInterval = 0, expectedRevision: UInt64? = nil) -> Bool {
        guard let item = scene[id], item.reference == nil,
              expectedRevision == nil || expectedRevision == item.revision,
              text != nil || color != nil else { return false }
        if let text, (text.isEmpty || item.card == nil) { return false }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if let color {
            item.card?.setColor(color, animated: true)
            item.label?.setColor(color, animated: true)
            item.shapes.forEach { $0.setColor(color, animated: true) }
            for child in order where scene[child]?.owner == id {
                updateAnnotation(id: child, color: color)
            }
        }
        if let text, let card = item.card, let sheet = card.window {
            card.update(text: String(text.prefix(2048)), width: item.width, height: safeArea(in: sheet).height,
                        fraction: card.completion, duration: streamDuration)
            place(item, in: sheet)
        }
        store(item, presenting: false)
        return true
    }

    public func removeAnnotation(id: String, expectedRevision: UInt64? = nil) {
        guard expectedRevision == nil || scene[id]?.revision == expectedRevision else { return }
        imageLoads.removeValue(forKey: id)?.cancel()
        guard let item = scene.removeValue(forKey: id) else { return }
        if hovered == id { hideClose() }
        item.detach()
        order.removeAll { $0 == id }
        for child in order where scene[child]?.owner == id { removeAnnotation(id: child) }
        for panel in sheets where panel.contentView?.layer?.sublayers?.isEmpty != false { panel.show(false) }
        if scene.isEmpty { stopHover() }
    }

    public func clearAnnotations() {
        stopHover()
        imageLoads.values.forEach { $0.cancel() }
        imageLoads.removeAll()
        scene.values.forEach { $0.detach() }
        order.removeAll()
        scene.removeAll()
        sheets.forEach { $0.show(false) }
    }

    /// Restrict local follow-ups to explicit guide edits with a live referent.
    /// General instructions still go to the command router.
    @discardableResult
    public func handleCommand(_ command: String) -> Bool {
        guard !isEmpty || !imageLoads.isEmpty else { return false }
        let cleanedText = command.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "'s", with: "")
        let words = cleanedText
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "# ")).inverted)
            .joined(separator: " ")
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        let normalized = words.joined(separator: " ")
        let clearCommands: Set<String> = [
            "clear", "clear annotations", "clear guides", "clear the screen", "clear overlays",
            "clear all", "clear the overlays", "clear the annotations", "clear cards", "clear highlights",
            "dismiss overlays", "dismiss annotations", "hide overlays", "remove overlays"
        ]
        if clearCommands.contains(normalized) {
            let dismissed = order
            clearAnnotations()
            dismissed.forEach { onDismiss?($0) }
            return true
        }
        guard words.count >= 2,
              let verb = words.first,
              ["make", "change", "set", "turn", "recolor", "color", "colour", "paint", "switch"].contains(verb)
        else { return false }

        // Resolve trailing color (either "#hex", "shade color", or "color").
        var colorEnd = words.count - 1
        while colorEnd > 0 && ["color", "colour", "background", "please"].contains(words[colorEnd]) {
            colorEnd -= 1
        }
        guard colorEnd >= 1 else { return false }
        var colorStart = colorEnd
        var resolvedColorName = words[colorEnd]
        if colorEnd >= 2 {
            let twoWord = "\(words[colorEnd - 1]) \(words[colorEnd])"
            if Self.color(named: twoWord) != nil && Self.baseColor(named: words[colorEnd]) != nil
                && ["dark", "light", "bright", "pale", "deep", "neon", "pastel", "hot", "sky", "royal", "baby"]
                .contains(words[colorEnd - 1]) {
                colorStart = colorEnd - 1
                resolvedColorName = twoWord
            }
        }
        guard Self.color(named: resolvedColorName) != nil else { return false }

        let middle = Array(words[1..<colorStart])
        let ordinalMap: [String: String] = [
            "first": "first", "1st": "first", "1": "1",
            "second": "2", "2nd": "2", "2": "2",
            "third": "3", "3rd": "3", "3": "3",
            "fourth": "4", "4th": "4", "4": "4",
            "fifth": "5", "5th": "5", "5": "5",
            "last": "last", "latest": "last",
            "all": "all", "every": "all"
        ]
        let overlayTargets: Set<String> = [
            "it", "that", "this", "them", "background", "card", "cards", "annotation", "annotations",
            "overlay", "overlays", "highlight", "highlights", "box", "boxes", "circle", "circles",
            "arrow", "arrows", "guide", "guides", "outline", "outlines", "reply", "label", "labels"
        ]
        let glue: Set<String> = [
            "the", "a", "an", "to", "into", "in", "of", "color", "colour", "active", "current", "its", "be"
        ]
        guard middle.allSatisfy({
            overlayTargets.contains($0) || ordinalMap[$0] != nil || glue.contains($0) || scene[$0] != nil
        }) else { return false }
        let hasTarget = middle.contains { overlayTargets.contains($0) || ordinalMap[$0] != nil || scene[$0] != nil }
            || ["recolor", "color", "colour", "paint"].contains(verb)
        guard hasTarget else { return false }

        if middle.contains("all") || middle.contains("every") {
            return recolor(id: "all", colorName: resolvedColorName)
        }
        if let explicitID = order.last(where: { middle.contains($0.lowercased()) }) {
            return recolor(id: explicitID, colorName: resolvedColorName)
        }
        if let ordWord = middle.first(where: { ordinalMap[$0] != nil }), let selector = ordinalMap[ordWord] {
            return recolor(id: selector, colorName: resolvedColorName)
        }
        // Questions can be waiting for a literal color instruction; skip them for implicit "make it <color>".
        guard let targetID = recolorableTargets(includeQuestions: false).last else { return false }
        return recolor(id: targetID, colorName: resolvedColorName)
    }

    // The display-wide panels stay passive. Only the small dismiss buttons
    // and the reference image itself receive clicks.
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
            guard let item = scene[id], let view = item.card ?? item.label, view.window === sheet,
                  view.frame.insetBy(dx: -3, dy: -3).contains(local) else { continue }
            showClose(id, on: sheet, bounds: view.frame)
            return
        }
        for id in order.reversed() {
            guard let item = scene[id] else { continue }
            for mark in item.shapes where mark.layer.superlayer === sheet.contentView?.layer {
                guard let path = mark.layer.path else { continue }
                // O(1) control-point bbox fast-reject before exact curve bounds / stroking.
                guard path.boundingBox.insetBy(dx: -8, dy: -8).contains(local) else { continue }
                let bounds = path.boundingBoxOfPath
                guard bounds.insetBy(dx: -6, dy: -6).contains(local) else { continue }
                if mark.kind != .region, hovered != id,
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
        if scene[id]?.dismiss != nil {
            closePanel?.show(false)
            return
        }
        let panel = closePanel ?? makeClosePanel(for: id, scale: sheet.backingScaleFactor)
        closePanel = panel
        panel.contentView?.identifier = NSUserInterfaceItemIdentifier(id)
        positionClose(panel, on: sheet, bounds: bounds)
        panel.show(true)
    }

    private func positionClose(_ panel: GuidePanel, on sheet: NSWindow, bounds: CGRect) {
        let area = sheet.convertFromScreen(sheet.screen?.visibleFrame ?? sheet.frame)
        let origin = CGPoint(x: bounds.minX - 8, y: bounds.maxY - 14)
        panel.setFrameOrigin(sheet.convertPoint(toScreen: clamped(origin, size: panel.frame.size, in: area)))
    }

    private func dismissButton(for id: String, in panel: GuidePanel) -> GuideCloseButton {
        let button = GuideCloseButton(frame: CGRect(origin: .zero, size: panel.frame.size))
        button.isBordered = false
        button.title = ""
        button.identifier = NSUserInterfaceItemIdentifier(id)
        button.setAccessibilityLabel("Dismiss guide")
        button.wantsLayer = true
        button.target = self
        button.action = #selector(dismissClicked(_:))
        panel.contentView = button
        return button
    }

    private func makeClosePanel(for id: String, scale: CGFloat) -> GuidePanel {
        let panel = GuidePanel(frame: CGRect(x: 0, y: 0, width: 22, height: 22), interactive: true)
        let button = dismissButton(for: id, in: panel)
        button.layer?.cornerRadius = 11
        button.layer?.backgroundColor = NSColor(white: 0.1, alpha: 0.95).cgColor
        button.layer?.borderWidth = 1 / scale
        button.layer?.borderColor = NSColor.white.withAlphaComponent(0.55).cgColor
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
        cross.contentsScale = scale
        button.layer?.addSublayer(cross)
        return panel
    }

    private func positionActionPanel(_ panel: GuidePanel, on sheet: NSWindow, bounds: CGRect) {
        let area = sheet.convertFromScreen(sheet.screen?.visibleFrame ?? sheet.frame)
        let gap: CGFloat = 8
        let yBelow = bounds.minY - gap - panel.frame.height
        let y = yBelow >= area.minY ? yBelow : bounds.maxY + gap
        let origin = CGPoint(x: bounds.maxX - panel.frame.width, y: y)
        panel.setFrameOrigin(sheet.convertPoint(toScreen: clamped(origin, size: panel.frame.size, in: area)))
    }

    private func makeActionPanel(actions: [(title: String, value: String, primary: Bool)],
                                 onAction: @escaping @MainActor (String) -> Void,
                                 scale: CGFloat) -> GuidePanel {
        let buttonHeight: CGFloat = 30
        let spacing: CGFloat = 8
        let pad: CGFloat = 6
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let widths = actions.map { action -> CGFloat in
            let w = ceil((action.title as NSString).size(withAttributes: [.font: font]).width)
            return max(74, w + 28)
        }
        let totalWidth = widths.reduce(0, +) + spacing * CGFloat(max(0, actions.count - 1)) + pad * 2
        let panel = GuidePanel(frame: CGRect(x: 0, y: 0, width: totalWidth, height: buttonHeight + pad * 2),
                               interactive: true)
        panel.title = "Confirm action"
        panel.hasShadow = true
        let container = NSView(frame: CGRect(x: 0, y: 0, width: totalWidth, height: buttonHeight + pad * 2))
        container.wantsLayer = true
        container.layer?.cornerRadius = 14
        container.layer?.cornerCurve = .continuous
        container.layer?.backgroundColor = NSColor(white: 0.12, alpha: 0.92).cgColor
        container.layer?.borderWidth = 1 / scale
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        var x = pad
        for (index, action) in actions.enumerated() {
            let w = widths[index]
            let button = GuideActionButton(frame: CGRect(x: x, y: pad, width: w, height: buttonHeight))
            button.isBordered = false
            button.title = ""
            button.wantsLayer = true
            button.layer?.cornerRadius = 9
            button.layer?.cornerCurve = .continuous
            button.layer?.backgroundColor = action.primary
                ? NSColor.systemBlue.cgColor
                : NSColor.white.withAlphaComponent(0.16).cgColor
            button.attributedTitle = NSAttributedString(
                string: action.title,
                attributes: [.font: font, .foregroundColor: NSColor.white]
            )
            button.setAccessibilityLabel(action.title)
            button.onClick = { onAction(action.value) }
            button.target = button
            button.action = #selector(GuideActionButton.invokeAction)
            container.addSubview(button)
            x += w + spacing
        }
        panel.contentView = container
        return panel
    }

    @objc private func dismissClicked(_ button: GuideCloseButton) {
        guard let id = button.identifier?.rawValue, let item = scene[id], let panel = button.window,
              panel === item.dismiss || panel === item.reference || (panel === closePanel && id == hovered)
        else { return }
        removeAnnotation(id: id)
        onDismiss?(id)
    }
}
