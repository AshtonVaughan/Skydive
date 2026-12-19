import AppKit
import MachCore
import QuartzCore

// MARK: - View models

/// One line of the live plan. Lightweight and value-typed so any planner can
/// publish it from the main actor without sharing mutable state.
package struct HUDChecklistItem: Sendable, Equatable, Identifiable {
    package enum State: String, Sendable, Equatable, CaseIterable {
        case pending, active, done, failed

        /// `done` is terminal; a failed step may be retried or reset.
        package func canTransition(to next: State) -> Bool {
            switch (self, next) {
            case (.done, _): return next == .done
            case (.failed, .done): return false
            default: return true
            }
        }
    }

    package var id: String
    package var title: String
    package var state: State

    package init(id: String, title: String, state: State = .pending) {
        self.id = id
        self.title = title
        self.state = state
    }
}

package struct HUDLiveTelemetry: Sendable, Equatable {
    package var items: [HUDChecklistItem]
    package var activeSkillName: String?
    package var recoveryTierLabel: String?
    package var stepProgress: String?
    package var ambientHint: String?

    package init(items: [HUDChecklistItem] = [], activeSkillName: String? = nil, recoveryTierLabel: String? = nil,
                 stepProgress: String? = nil, ambientHint: String? = nil) {
        self.items = items
        self.activeSkillName = activeSkillName
        self.recoveryTierLabel = recoveryTierLabel
        self.stepProgress = stepProgress
        self.ambientHint = ambientHint
    }

    package var activeItem: HUDChecklistItem? { items.first { $0.state == .active } }
    package var completedCount: Int { items.lazy.filter { $0.state == .done }.count }
    package var isFinished: Bool { !items.isEmpty && items.allSatisfy { $0.state == .done } }
    package var isEmpty: Bool {
        items.isEmpty && Self.clean(activeSkillName) == nil && headerDetail == nil && Self.clean(ambientHint) == nil
    }

    /// `Step 3/5 · Tier 2 · Menu`, or nil when neither part is known.
    package var headerDetail: String? {
        let parts = [stepProgress, recoveryTierLabel].compactMap(Self.clean)
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Applies a legal transition. Activating a step demotes any other active
    /// step back to pending so exactly one row pulses at a time.
    @discardableResult
    package mutating func transition(_ id: String, to state: HUDChecklistItem.State) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }),
              items[index].state.canTransition(to: state) else { return false }
        if state == .active {
            for other in items.indices where other != index && items[other].state == .active {
                items[other].state = .pending
            }
        }
        items[index].state = state
        return true
    }

    package func transitioning(_ id: String, to state: HUDChecklistItem.State) -> HUDLiveTelemetry {
        var copy = self
        copy.transition(id, to: state)
        return copy
    }

    fileprivate static func clean(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

// MARK: - Layout

package enum LivingChecklistLayout {
    package static let width: CGFloat = 264
    package static let maxRows = 5
    static let padding = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
    static let headerHeight: CGFloat = 18
    static let headerGap: CGFloat = 7
    static let rowHeight: CGFloat = 20
    static let rowSpacing: CGFloat = 2
    static let hintHeight: CGFloat = 15
    static let hintGap: CGFloat = 5
    static let cornerRadius: CGFloat = 16

    /// Keeps one finished step above the focus for context, then fills
    /// downward so upcoming work stays visible.
    package static func visibleItems(_ items: [HUDChecklistItem], limit: Int = maxRows) -> ArraySlice<HUDChecklistItem> {
        guard items.count > limit else { return items[...] }
        let focus = items.firstIndex { $0.state == .active }
            ?? items.firstIndex { $0.state == .failed }
            ?? items.firstIndex { $0.state == .pending }
            ?? items.count - 1
        let start = min(max(focus - 1, 0), items.count - limit)
        return items[start..<(start + limit)]
    }

    package static func cardSize(for telemetry: HUDLiveTelemetry) -> CGSize {
        var height = padding.top + padding.bottom
        let header = HUDLiveTelemetry.clean(telemetry.activeSkillName) != nil || telemetry.headerDetail != nil
        let rows = visibleItems(telemetry.items).count
        if header { height += headerHeight }
        if rows > 0 {
            if header { height += headerGap }
            height += CGFloat(rows) * rowHeight + CGFloat(rows - 1) * rowSpacing
        }
        if HUDLiveTelemetry.clean(telemetry.ambientHint) != nil {
            if header || rows > 0 { height += hintGap }
            height += hintHeight
        }
        return CGSize(width: width, height: ceil(height))
    }

    /// Sits `gap` points above the capsule, or flips beneath it when the
    /// card would cross the top of the visible frame. Always clamped on-screen.
    package static func anchoredFrame(cardSize: CGSize, capsuleFrame: CGRect, visibleFrame: CGRect,
                                      gap: CGFloat = 10, margin: CGFloat = 8) -> (frame: CGRect, placedBelow: Bool) {
        let w = min(cardSize.width, max(1, visibleFrame.width - 2 * margin))
        let h = cardSize.height
        let above = capsuleFrame.maxY + gap
        let below = above + h > visibleFrame.maxY - margin
        var y = below ? capsuleFrame.minY - gap - h : above
        y = min(max(y, visibleFrame.minY + margin), visibleFrame.maxY - margin - h)
        let x = min(max(capsuleFrame.midX - w / 2, visibleFrame.minX + margin), visibleFrame.maxX - margin - w)
        return (CGRect(x: x.rounded(), y: y.rounded(), width: w, height: h), below)
    }
}

// MARK: - Popover

/// A passive status card that follows the capsule. It never takes focus or
/// clicks, and it is excluded from every screen capture.
@MainActor
package final class LivingChecklistPopover {
    private let panel: ChecklistPanel
    private let card: ChecklistCard
    private var telemetry = HUDLiveTelemetry()
    private var hideGeneration = 0
    private var morphingUntil: CFTimeInterval = 0
    package private(set) var placedBelow = false

    /// 180 ms entrance and a short height morph, both on the capsule's settle curve.
    package static let entranceDuration: TimeInterval = 0.18
    package static let entranceGlide: CGFloat = 6
    package static let morphDuration: TimeInterval = 0.24

    package init() {
        panel = ChecklistPanel(size: CGSize(width: LivingChecklistLayout.width, height: 60))
        card = ChecklistCard(frame: panel.contentLayoutRect)
        card.autoresizingMask = [.width, .height]
        panel.contentView = card
    }

    package var windowNumber: Int { panel.windowNumber }
    package var isVisible: Bool { panel.isVisible }
    package var frame: CGRect { panel.frame }
    /// Exposed for checks: the panel must stay inert under the pointer.
    package var isPassive: Bool {
        !panel.canBecomeKey && !panel.canBecomeMain && panel.ignoresMouseEvents && panel.sharingType == .none
            && panel.level == .floating
            && panel.collectionBehavior.isSuperset(of: [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle])
    }

    package func update(_ telemetry: HUDLiveTelemetry, anchoredTo capsuleFrame: CGRect) {
        guard !telemetry.isEmpty else {
            self.telemetry = telemetry
            hide(animated: true)
            return
        }
        hideGeneration &+= 1
        if telemetry != self.telemetry {
            self.telemetry = telemetry
            card.configure(telemetry)
        }
        let size = LivingChecklistLayout.cardSize(for: telemetry)
        let screen = NSScreen.screens.first { $0.frame.intersects(capsuleFrame) } ?? NSScreen.main
        let area = screen?.visibleFrame ?? capsuleFrame.insetBy(dx: -4096, dy: -4096)
        let placement = LivingChecklistLayout.anchoredFrame(cardSize: size, capsuleFrame: capsuleFrame, visibleFrame: area)
        placedBelow = placement.placedBelow
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let appearing = !panel.isVisible
        move(to: placement.frame, morph: !appearing && !reduce)

        guard appearing || panel.alphaValue < 1 else { return }
        if appearing { panel.alphaValue = reduce ? 1 : 0 }
        panel.orderFrontRegardless()
        if appearing { ScreenCapturePipeline.overlayWindowsDidChange() }
        guard !reduce else {
            panel.alphaValue = 1
            card.layer?.removeAnimation(forKey: "glide")
            return
        }
        if appearing {
            // Glide away from the capsule: up when above it, down when below.
            let glide = CABasicAnimation(keyPath: "transform.translation.y")
            glide.fromValue = placedBelow ? Self.entranceGlide : -Self.entranceGlide
            glide.toValue = 0
            glide.duration = Self.entranceDuration
            glide.timingFunction = HUDMotion.settle()
            card.layer?.add(glide, forKey: "glide")
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.entranceDuration
            context.timingFunction = HUDMotion.settle()
            panel.animator().alphaValue = 1
        }
    }

    /// Height changes while visible morph smoothly; position-only changes
    /// track the capsule immediately unless a morph is already in flight,
    /// in which case the morph is retargeted rather than fought.
    private func move(to target: CGRect, morph: Bool) {
        let now = CACurrentMediaTime()
        let resized = abs(panel.frame.height - target.height) > 0.5 || abs(panel.frame.width - target.width) > 0.5
        let inFlight = now < morphingUntil
        guard morph, resized || inFlight else {
            morphingUntil = 0
            if panel.frame != target { panel.setFrame(target, display: true) }
            return
        }
        guard panel.frame != target else { return }
        let duration = resized ? Self.morphDuration : max(0.06, morphingUntil - now)
        morphingUntil = now + duration
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = HUDMotion.settle()
            context.allowsImplicitAnimation = true
            panel.animator().setFrame(target, display: true)
        }
    }

    package func hide(animated: Bool = true) {
        guard panel.isVisible else { return }
        morphingUntil = 0
        hideGeneration &+= 1
        let generation = hideGeneration
        let finish = { [weak self] in
            guard let self, self.hideGeneration == generation else { return }
            self.panel.orderOut(nil)
            self.panel.alphaValue = 1
            self.card.layer?.removeAnimation(forKey: "glide")
            self.card.stopPulses()
            ScreenCapturePipeline.overlayWindowsDidChange()
        }
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { finish(); return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.14
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: {
            Task { @MainActor in finish() }
        })
    }

    package func close() {
        hideGeneration &+= 1
        card.stopPulses()
        let wasVisible = panel.isVisible
        panel.orderOut(nil)
        panel.close()
        if wasVisible { ScreenCapturePipeline.overlayWindowsDidChange() }
    }
}

@MainActor
private final class ChecklistPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(size: CGSize) {
        super.init(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        title = "Slipstream Checklist"
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isFloatingPanel = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        isMovable = false
        ignoresMouseEvents = true
        level = .floating
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        sharingType = .none
        setAccessibilityRole(.group)
        setAccessibilityLabel("Task progress")
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Glass body matching the capsule: native glass where available, a masked
/// popover material otherwise, with the same cool tint and top sheen.
@MainActor
private final class ChecklistCard: NSView {
    private let material: NSView
    private let content = FlippedView()
    private let tint = CAGradientLayer()
    private let sheen = CAGradientLayer()
    private let inner = CALayer()
    private let skillBadge = PillBadge(symbol: "bolt.fill")
    private let detailBadge = PillBadge(symbol: nil)
    private let rows = (0..<LivingChecklistLayout.maxRows).map { _ in ChecklistRow() }
    private let hint = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        let r = LivingChecklistLayout.cornerRadius
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = r
            glass.contentView = content
            material = glass
        } else {
            let blur = NSVisualEffectView()
            blur.material = .popover
            blur.state = .active
            blur.blendingMode = .behindWindow
            let mask = NSImage(size: CGSize(width: 2 * r + 1, height: 2 * r + 1), flipped: false) { rect in
                NSColor.black.setFill()
                NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
                return true
            }
            mask.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
            mask.resizingMode = .stretch
            blur.maskImage = mask
            blur.addSubview(content)
            content.autoresizingMask = [.width, .height]
            material = blur
        }
        super.init(frame: frame)
        wantsLayer = true
        material.frame = bounds
        material.autoresizingMask = [.width, .height]
        addSubview(material)
        content.wantsLayer = true
        content.layer?.addSublayer(tint)
        tint.masksToBounds = true
        tint.cornerRadius = r
        tint.startPoint = CGPoint(x: 0.42, y: 1)
        tint.endPoint = CGPoint(x: 0.58, y: 0)
        tint.addSublayer(sheen)
        sheen.startPoint = CGPoint(x: 0.5, y: 0)
        sheen.endPoint = CGPoint(x: 0.5, y: 1)
        sheen.locations = [0, 0.1, 0.45, 1]
        tint.addSublayer(inner)
        inner.borderWidth = 0.75
        inner.cornerRadius = r - 1

        for view in [skillBadge, detailBadge] as [NSView] + rows { content.addSubview(view) }
        hint.font = .systemFont(ofSize: 10.5, weight: .regular)
        hint.textColor = .tertiaryLabelColor
        hint.lineBreakMode = .byTruncatingTail
        hint.maximumNumberOfLines = 1
        content.addSubview(hint)
        refreshTint()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshTint()
    }

    private func refreshTint() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let opaque = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let alpha: CGFloat = opaque ? 1 : 0.34
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tint.colors = dark ? [
            NSColor(srgbRed: 0.08, green: 0.35, blue: 0.51, alpha: alpha).cgColor,
            NSColor(srgbRed: 0.03, green: 0.19, blue: 0.32, alpha: alpha).cgColor,
            NSColor(srgbRed: 0.04, green: 0.25, blue: 0.46, alpha: alpha).cgColor
        ] : [
            NSColor(srgbRed: 0.70, green: 0.96, blue: 1, alpha: alpha).cgColor,
            NSColor(srgbRed: 0.56, green: 0.88, blue: 1, alpha: alpha).cgColor,
            NSColor(srgbRed: 0.43, green: 0.74, blue: 1, alpha: alpha).cgColor
        ]
        sheen.colors = [0.55, 0.18, 0, 0.06].map { NSColor.white.withAlphaComponent($0).cgColor }
        sheen.opacity = dark ? 0.42 : 0.68
        inner.borderColor = NSColor.white.withAlphaComponent(dark ? 0.18 : 0.5).cgColor
        CATransaction.commit()
    }

    func configure(_ telemetry: HUDLiveTelemetry) {
        let skill = HUDLiveTelemetry.clean(telemetry.activeSkillName)
        let detail = telemetry.headerDetail
        skillBadge.isHidden = skill == nil
        detailBadge.isHidden = detail == nil
        if let skill { skillBadge.text = skill }
        if let detail { detailBadge.text = detail }
        let visible = Array(LivingChecklistLayout.visibleItems(telemetry.items))
        for (index, row) in rows.enumerated() {
            if index < visible.count {
                row.isHidden = false
                row.configure(visible[index])
            } else {
                row.isHidden = true
                row.stopPulse()
            }
        }
        let hintText = HUDLiveTelemetry.clean(telemetry.ambientHint)
        hint.isHidden = hintText == nil
        hint.stringValue = hintText ?? ""
        setAccessibilityLabel(([skill, detail] + visible.map { "\($0.title), \($0.state.rawValue)" } + [hintText])
            .compactMap { $0 }.joined(separator: ". "))
        needsLayout = true
    }

    func stopPulses() { rows.forEach { $0.stopPulse() } }

    override func layout() {
        super.layout()
        let p = LivingChecklistLayout.padding
        let inner = bounds.width - p.left - p.right
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tint.frame = content.bounds
        sheen.frame = tint.bounds
        self.inner.frame = tint.bounds.insetBy(dx: 1, dy: 1)
        CATransaction.commit()

        var y = p.top
        if !skillBadge.isHidden || !detailBadge.isHidden {
            let h = LivingChecklistLayout.headerHeight
            var detailWidth: CGFloat = 0
            if !detailBadge.isHidden {
                detailWidth = min(detailBadge.fittingWidth, inner * (skillBadge.isHidden ? 1 : 0.55))
                detailBadge.frame = CGRect(x: bounds.width - p.right - detailWidth, y: y, width: detailWidth, height: h)
            }
            if !skillBadge.isHidden {
                let room = inner - (detailWidth > 0 ? detailWidth + 6 : 0)
                skillBadge.frame = CGRect(x: p.left, y: y, width: min(skillBadge.fittingWidth, room), height: h)
            }
            y += h + LivingChecklistLayout.headerGap
        }
        let shown = rows.filter { !$0.isHidden }
        for row in shown {
            row.frame = CGRect(x: p.left - 2, y: y, width: inner + 2, height: LivingChecklistLayout.rowHeight)
            y += LivingChecklistLayout.rowHeight + LivingChecklistLayout.rowSpacing
        }
        if !shown.isEmpty { y += LivingChecklistLayout.hintGap - LivingChecklistLayout.rowSpacing }
        if !hint.isHidden {
            hint.frame = CGRect(x: p.left, y: y, width: inner, height: LivingChecklistLayout.hintHeight)
        }
    }
}

@MainActor
private final class PillBadge: NSView {
    private let label = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private let hasIcon: Bool

    init(symbol: String?) {
        hasIcon = symbol != nil
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = LivingChecklistLayout.headerHeight / 2
        layer?.borderWidth = 0.5
        label.font = .systemFont(ofSize: 10.5, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        addSubview(label)
        if let symbol {
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 9, weight: .bold))
            icon.contentTintColor = .systemYellow
            addSubview(icon)
        }
    }

    required init?(coder: NSCoder) { nil }

    var text: String {
        get { label.stringValue }
        set { label.stringValue = newValue; needsLayout = true }
    }

    var fittingWidth: CGFloat { ceil(label.intrinsicContentSize.width) + (hasIcon ? 26 : 16) }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.07).cgColor
            layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        }
    }

    override func layout() {
        super.layout()
        let leading: CGFloat = hasIcon ? 18 : 8
        icon.frame = CGRect(x: 6, y: (bounds.height - 11) / 2, width: 10, height: 11)
        let h = ceil(label.intrinsicContentSize.height)
        label.frame = CGRect(x: leading, y: (bounds.height - h) / 2, width: max(0, bounds.width - leading - 8), height: h)
    }
}

@MainActor
private final class ChecklistRow: NSView {
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private var state: HUDChecklistItem.State?
    private var itemID: String?

    override init(frame: NSRect) {
        super.init(frame: frame)
        icon.wantsLayer = true
        icon.imageScaling = .scaleProportionallyDown
        title.lineBreakMode = .byTruncatingTail
        title.maximumNumberOfLines = 1
        addSubview(icon)
        addSubview(title)
    }

    required init?(coder: NSCoder) { nil }

    func configure(_ item: HUDChecklistItem) {
        title.stringValue = item.title
        let sameItem = itemID == item.id
        itemID = item.id
        guard item.state != state || !sameItem else { return }
        // Only a step seen unfinished in this row earns the celebration, so
        // scrolling the row window or reappearing never replays it.
        let celebrate = sameItem && item.state == .done && state != nil && state != .done
        state = item.state
        let (symbol, color): (String, NSColor) = switch item.state {
        case .done: ("checkmark.circle.fill", .systemGreen)
        case .active: ("circle.dotted", .systemBlue)
        case .pending: ("circle", .tertiaryLabelColor)
        case .failed: ("exclamationmark.triangle.fill", .systemOrange)
        }
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: item.state.rawValue)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: item.state == .active ? .semibold : .regular))
        icon.contentTintColor = color
        title.font = .systemFont(ofSize: 12, weight: item.state == .active ? .semibold : .regular)
        title.textColor = switch item.state {
        case .active, .failed: .labelColor
        case .done: .secondaryLabelColor
        case .pending: .tertiaryLabelColor
        }
        icon.layer?.removeAnimation(forKey: "pulse")
        icon.layer?.removeAnimation(forKey: "pop")
        if item.state == .active { startPulse() }
        if celebrate { pop() }
    }

    /// A quick overshoot around the icon's center, then a soft settle.
    private func pop() {
        guard let layer = icon.layer, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let c = CGPoint(x: icon.bounds.midX, y: icon.bounds.midY)
        func scaled(_ k: CGFloat) -> NSValue {
            var t = CATransform3DMakeTranslation(c.x, c.y, 0)
            t = CATransform3DScale(t, k, k, 1)
            t = CATransform3DTranslate(t, -c.x, -c.y, 0)
            return NSValue(caTransform3D: t)
        }
        let pop = CAKeyframeAnimation(keyPath: "transform")
        pop.values = [scaled(0.7), scaled(1.3), scaled(0.94), scaled(1)]
        pop.keyTimes = [0, 0.38, 0.72, 1]
        pop.timingFunctions = [HUDMotion.settle(), CAMediaTimingFunction(name: .easeInEaseOut),
                               HUDMotion.settle()]
        pop.duration = 0.38
        layer.add(pop, forKey: "pop")
        let glow = CABasicAnimation(keyPath: "opacity")
        glow.fromValue = 0.45
        glow.toValue = 1
        glow.duration = 0.2
        title.wantsLayer = true
        title.layer?.add(glow, forKey: "pop")
    }

    private func startPulse() {
        guard let layer = icon.layer, layer.animation(forKey: "pulse") == nil,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1
        pulse.toValue = 0.35
        pulse.duration = 0.75
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(pulse, forKey: "pulse")
    }

    func stopPulse() {
        icon.layer?.removeAnimation(forKey: "pulse")
        icon.layer?.removeAnimation(forKey: "pop")
        state = nil
        itemID = nil
    }

    override func layout() {
        super.layout()
        icon.frame = CGRect(x: 2, y: (bounds.height - 15) / 2, width: 15, height: 15)
        let h = ceil(title.intrinsicContentSize.height)
        title.frame = CGRect(x: 24, y: (bounds.height - h) / 2, width: max(0, bounds.width - 26), height: h)
    }
}
