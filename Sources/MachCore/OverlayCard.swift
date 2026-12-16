import AppKit
import QuartzCore

/// Layout is computed once for the full message. Revealing a prefix of that
/// layout keeps words from jumping to another line while the user reads.
@MainActor
final class OverlayCard: NSView {
    enum Style { case card, text, question, step, progress, prompt, badge, label }

    let style: Style
    private let storage = NSTextStorage()
    private let layout = NSLayoutManager()
    private let container = NSTextContainer()
    private var reveal: Task<Void, Never>?
    private var lastReveal: ContinuousClock.Instant?
    private var glyphCount = 0
    private var glyphLimit = 0
    private var textOrigin = CGPoint.zero
    private var foreground = NSColor.black
    private var background = NSColor.white
    private(set) var completion: CGFloat = 0

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    init(style: Style) {
        self.style = style
        super.init(frame: .zero)
        wantsLayer = true
        let blur = NSShadow()
        blur.shadowColor = NSColor(white: 0.0, alpha: 0.18)
        blur.shadowBlurRadius = 9
        blur.shadowOffset = CGSize(width: 0, height: -3)
        shadow = blur
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        container.lineFragmentPadding = 0
        container.lineBreakMode = .byTruncatingTail
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    required init?(coder: NSCoder) { nil }
    isolated deinit { reveal?.cancel() }

    override func viewWillMove(toSuperview newSuperview: NSView?) {
        if newSuperview == nil { reveal?.cancel() }
        super.viewWillMove(toSuperview: newSuperview)
    }

    func setColor(_ color: NSColor, animated: Bool = false) {
        guard color != background else { return }
        let rgb = color.usingColorSpace(.sRGB) ?? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        func linear(_ value: CGFloat) -> CGFloat {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        let light = 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent)
            + 0.0722 * linear(rgb.blueComponent)
        let ink: NSColor = light > 0.179 ? .black : .white
        if foreground != ink {
            foreground = ink
            storage.addAttribute(.foregroundColor, value: ink, range: NSRange(location: 0, length: storage.length))
        }
        background = color
        // Transition the rendered contents together. The backing store and
        // accessibility state always reflect the new colors immediately.
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.16
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer?.add(fade, forKey: "color")
        } else {
            layer?.removeAnimation(forKey: "color")
        }
        needsDisplay = true
    }

    /// Spring-out curve shared by the entrance and leader draw-in so cards
    /// and arrows settle with the same feel.
    static var springOut: CAMediaTimingFunction { CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1) }

    /// Grow in from 94% and fade up over 180 ms. Only presentation state is
    /// animated, so the model frame, opacity and backing store stay final and
    /// a recolor during the entrance costs nothing extra. Instant under
    /// Reduce Motion.
    func animateEntrance() {
        guard let layer, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              bounds.width > 0, bounds.height > 0 else { return }
        // AppKit owns the backing layer's anchor point (bottom-left), so
        // scale about the center with an explicit transform instead.
        let cx = bounds.width / 2, cy = bounds.height / 2
        var start = CATransform3DMakeTranslation(cx, cy, 0)
        start = CATransform3DScale(start, 0.94, 0.94, 1)
        start = CATransform3DTranslate(start, -cx, -cy, 0)
        let curve = Self.springOut
        let scale = CABasicAnimation(keyPath: "transform")
        scale.fromValue = NSValue(caTransform3D: start)
        scale.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 0.18
        group.timingFunction = curve
        group.fillMode = .backwards
        group.isRemovedOnCompletion = true
        layer.add(group, forKey: "entrance")
    }

    func update(text: String, width: CGFloat, height: CGFloat, fraction: Double, duration: TimeInterval) {
        reveal?.cancel()
        let visible = layout.characterRange(forGlyphRange: NSRange(location: 0, length: glyphLimit),
                                            actualGlyphRange: nil)
        let retained = min(NSMaxRange(visible), text.commonPrefix(with: storage.string).utf16.count)
        // A producer may append text faster than one word per tick. Keep
        // the deadline as well as the visible prefix across those updates.
        let resume = retained > 0 ? lastReveal : nil
        lastReveal = nil
        completion = min(1, max(0, fraction))
        let large = style == .card
        let compact = style == .prompt || style == .label
        let numbered = style == .badge || style == .step
        let padX: CGFloat = large ? 20 : (compact ? 10 : 14)
        let padY: CGFloat = large ? 16 : (style == .label ? 4 : (compact ? 7 : 10))
        let progressHeight: CGFloat = style == .progress ? 14 : 0
        let font: NSFont
        switch style {
        case .card: font = .systemFont(ofSize: 17, weight: .medium)
        case .label: font = .systemFont(ofSize: 12, weight: .semibold)
        case .prompt: font = .systemFont(ofSize: 13, weight: .medium)
        case .badge, .step: font = .monospacedDigitSystemFont(ofSize: 15, weight: .bold)
        default: font = .systemFont(ofSize: 14.5, weight: .semibold)
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = large ? 3 : 2
        container.maximumNumberOfLines = style == .label || numbered ? 1 : (style == .prompt ? 3 : 0)
        container.size = CGSize(width: max(1, width - padX * 2), height: max(1, height - padY * 2 - progressHeight))
        storage.setAttributedString(NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: foreground, .paragraphStyle: paragraph
        ]))
        let range = layout.glyphRange(for: container)
        glyphCount = range.length
        glyphLimit = glyphCount
        let used = layout.usedRect(for: container).integral
        var size = CGSize(width: min(width, max(used.width + padX * 2, style == .progress ? 200 : 0)),
                          height: min(height, used.height + padY * 2 + progressHeight))
        textOrigin = CGPoint(x: padX - used.minX, y: padY - used.minY)
        if numbered {
            let diameter = min(width, height, max(32, used.width + 14))
            size = CGSize(width: diameter, height: style == .badge ? diameter : 32)
            textOrigin = CGPoint(x: size.width / 2 - used.midX, y: size.height / 2 - used.midY)
        }
        setFrameSize(size)
        setAccessibilityLabel(numbered ? "Step \(text)" : text)
        if style == .progress { setAccessibilityValue("\(Int((completion * 100).rounded()))%") }
        needsDisplay = true

        guard duration.isFinite, duration > 0, glyphCount > 1,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }

        // Convert word boundaries through TextKit. A UTF-16 offset is not a
        // glyph index (ligatures, combining marks and emoji can all differ).
        var stops: [Int] = []
        var first = 0
        for word in text.split(whereSeparator: \.isWhitespace) {
            let characters = NSRange(word.startIndex..<word.endIndex, in: text)
            let glyphs = layout.glyphRange(forCharacterRange: characters, actualCharacterRange: nil)
            let end = min(glyphCount, NSMaxRange(glyphs))
            if end > (stops.last ?? 0) { stops.append(end) }
            if characters.location < retained { first = max(0, stops.count - 1) }
            if end == glyphCount { break }
        }
        guard first + 1 < stops.count else { return }
        glyphLimit = stops[first]
        // A supplied duration is an upper bound. Use absolute deadlines so
        // an interrupted main run loop catches up instead of accumulating lag.
        let interval = min(0.018, duration / Double(stops.count - first - 1))
        let start = resume ?? ContinuousClock.now
        lastReveal = start
        reveal = Task { [weak self] in
            for index in (first + 1)..<stops.count {
                let deadline = start.advanced(by: .seconds(interval * Double(index - first)))
                do { try await ContinuousClock().sleep(until: deadline) } catch { return }
                guard let self, !Task.isCancelled else { return }
                let finish = index == stops.count - 1 || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                self.lastReveal = finish ? nil : deadline
                self.glyphLimit = finish ? self.glyphCount : stops[index]
                self.needsDisplay = true
                if finish { return }
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        // Draw the contour in the backing store so a shadow does not alias
        // rounded edges on a non-Retina display.
        let radius: CGFloat
        switch style {
        case .step, .badge: radius = bounds.height / 2
        case .card: radius = 18
        case .label: radius = 7
        case .prompt: radius = 10
        default: radius = 13
        }
        background.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        if style == .badge {
            let rim = bounds.insetBy(dx: 1, dy: 1)
            NSColor.white.withAlphaComponent(0.78).setStroke()
            let border = NSBezierPath(ovalIn: rim)
            border.lineWidth = 1.5
            border.stroke()
        }
        guard glyphLimit > 0 else { return }
        layout.drawGlyphs(forGlyphRange: NSRange(location: 0, length: glyphLimit), at: textOrigin)
        if style == .progress {
            var track = CGRect(x: 14, y: bounds.height - 14, width: bounds.width - 28, height: 4)
            foreground.withAlphaComponent(0.13).setFill()
            NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
            track.size.width *= completion
            NSColor.systemBlue.setFill()
            NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
        }
    }
}
