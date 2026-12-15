import AppKit
import QuartzCore

/// Layout is computed once for the full message. Revealing a prefix of that
/// layout keeps words from jumping to another line while the user reads.
@MainActor
final class OverlayCard: NSView {
    enum Style { case card, text, question, step, progress }

    let style: Style
    private let storage = NSTextStorage()
    private let layout = NSLayoutManager()
    private let container = NSTextContainer()
    private var reveal: Task<Void, Never>?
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

    func setColor(_ color: NSColor) {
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
        needsDisplay = true
    }

    func update(text: String, width: CGFloat, height: CGFloat, fraction: Double, duration: TimeInterval) {
        reveal?.cancel()
        completion = min(1, max(0, fraction))
        let large = style == .card
        let padX: CGFloat = large ? 20 : 14
        let padY: CGFloat = large ? 16 : 10
        let progressHeight: CGFloat = style == .progress ? 14 : 0
        let font = NSFont.systemFont(ofSize: large ? 17 : 14.5, weight: large ? .medium : .semibold)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = large ? 3 : 2
        let textSize = CGSize(width: max(40, width - padX * 2 - 12), height: max(20, height - padY * 2 - progressHeight))
        container.size = textSize
        storage.setAttributedString(NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: foreground, .paragraphStyle: paragraph
        ]))
        let range = layout.glyphRange(for: container)
        glyphCount = range.length
        glyphLimit = glyphCount
        let used = layout.usedRect(for: container).integral
        var size = CGSize(width: min(width, max(used.width + padX * 2 + 8, style == .progress ? 200 : 0)),
                          height: min(height, used.height + padY * 2 + progressHeight))
        textOrigin = CGPoint(x: padX, y: padY)
        if style == .step {
            size = CGSize(width: max(32, used.width + 14), height: 32)
            textOrigin = CGPoint(x: (size.width - used.width) / 2, y: (size.height - used.height) / 2)
        }
        setFrameSize(size)
        setAccessibilityLabel(style == .step ? "Step \(text)" : text)
        if style == .progress { setAccessibilityValue("\(Int((completion * 100).rounded()))%") }
        needsDisplay = true

        guard duration.isFinite, duration > 0, glyphCount > 1,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let started = CACurrentMediaTime()
        let interval = min(duration, 12)
        glyphLimit = 1
        reveal = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                guard let self else { return }
                let fraction = min(1, (CACurrentMediaTime() - started) / interval)
                let limit = max(1, Int(ceil(Double(self.glyphCount) * fraction)))
                if limit != self.glyphLimit {
                    self.glyphLimit = limit
                    self.needsDisplay = true
                }
                if limit >= self.glyphCount { return }
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        // Draw the contour in the backing store so a shadow does not alias
        // rounded edges on a non-Retina display.
        let radius: CGFloat = style == .step ? 16 : (style == .card ? 18 : 13)
        background.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        guard glyphLimit > 0 else { return }
        layout.drawGlyphs(forGlyphRange: NSRange(location: 0, length: glyphLimit), at: textOrigin)
        if glyphLimit < glyphCount {
            let last = layout.boundingRect(forGlyphRange: NSRange(location: glyphLimit - 1, length: 1), in: container)
            foreground.setFill()
            NSBezierPath(ovalIn: CGRect(x: min(bounds.width - 11, textOrigin.x + last.maxX + 4),
                                        y: textOrigin.y + last.midY - 3.5, width: 7, height: 7)).fill()
        }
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
