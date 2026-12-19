import AppKit
import MachCore
import MachShared
import QuartzCore

@MainActor
func checkOverlay() async throws {
    let guide = SlipstreamOverlayEngine()
    defer { guide.close() }
    guard guide.panels.count == NSScreen.screens.count, let primary = guide.panels.first,
          let root = primary.contentView, guide.panels.allSatisfy({
              !$0.canBecomeKey && !$0.canBecomeMain && !$0.isVisible && $0.ignoresMouseEvents &&
                  !$0.isOpaque && $0.sharingType == .none
          }) else { throw AgentError("Guide panels must start passive and hidden.") }

    let point = CGPoint(x: primary.frame.width / 2, y: primary.frame.height / 2)
    let tip = CGPoint(x: point.x - 92, y: point.y + 58)
    guide.displayCard(id: "instruction", text: "Adjust the slider to change the intensity.", at: point, streamDuration: 0.1)
    guide.drawArrow(id: "pointer", from: point, to: tip, owner: "instruction")
    guard let card = root.subviews.first, let revision = guide.revision(of: "instruction"),
          let arrow = root.layer?.sublayers?.compactMap({ $0 as? CAShapeLayer }).first,
          let originalPath = arrow.path, primary.isVisible, !primary.isKeyWindow else {
        throw AgentError("Retained card and leader failed to render.")
    }
    let original = card.frame
    let green = SlipstreamOverlayEngine.green.cgColor
    guard guide.handleCommand("Make the background green!"),
          let pixels = card.bitmapImageRepForCachingDisplay(in: card.bounds) else {
        throw AgentError("Could not render retained card.")
    }
    card.cacheDisplay(in: card.bounds, to: pixels)
    guide.removeAnnotation(id: "instruction", expectedRevision: revision)
    guard let sample = pixels.colorAt(x: pixels.pixelsWide / 2, y: 4)?.usingColorSpace(.sRGB),
          sample.greenComponent > max(sample.redComponent, sample.blueComponent) + 0.25,
          guide.anchor(of: "instruction") == point, guide.anchor(of: "pointer") == tip,
          root.subviews.first === card, card.frame == original,
          arrow.path == originalPath, arrow.strokeColor == green,
          !guide.updateAnnotation(id: "instruction", color: .red, expectedRevision: revision),
          guide.updateAnnotation(id: "instruction", text: "A shorter instruction."),
          card.frame.minX == original.minX, card.frame.maxY == original.maxY else {
        throw AgentError("Recolor or text update lost a retained guide, anchor or revision fence.")
    }
    var samples: [Double] = []
    for index in 0..<40 {
        let start = MachClock.nowNanos()
        guide.updateAnnotation(id: "instruction", color: index.isMultiple(of: 2) ? .white : SlipstreamOverlayEngine.green)
        card.displayIfNeeded()
        CATransaction.flush()
        samples.append(MachClock.elapsedMs(since: start))
    }
    guide.hover(at: primary.convertPoint(toScreen: CGPoint(x: card.frame.midX, y: card.frame.midY)))
    guard let close = guide.closeControl, close.isVisible, !close.ignoresMouseEvents,
          close.frame.width <= 24, !close.canBecomeKey, primary.ignoresMouseEvents else {
        throw AgentError("The close control must be separate from the click-through guide.")
    }
    guide.removeAnnotation(id: "instruction")
    guard guide.isEmpty, !close.isVisible, arrow.superlayer == nil, card.superview == nil,
          !guide.updateAnnotation(id: "instruction", text: "Late reply") else {
        throw AgentError("A stale guide or its arrow survived dismissal.")
    }

    let bounds = CGRect(origin: point, size: CGSize(width: 52, height: 28))
    guide.drawCircle(id: "circle", rect: bounds)
    guide.drawRectangle(id: "rectangle", rect: bounds)
    guide.highlightRegion(id: "band", rect: bounds)
    guide.displayText(id: "caption", text: "Annotation", at: point)
    guide.displayProgress(id: "progress", text: "Rendering", fraction: 0.5, at: point)
    guide.showStepNumber(id: "step", number: 1, at: point)
    guide.askQuestion(id: "value", text: "What value?", at: point)
    var dismissed = Set<String>()
    guide.onDismiss = { dismissed.insert($0) }
    guard guide.handleCommand("clear"), guide.isEmpty, !primary.isVisible,
          dismissed == ["circle", "rectangle", "band", "caption", "progress", "step", "value"] else {
        throw AgentError("Guide clearing left content or failed to notify its owner.")
    }
    try await Task.sleep(for: .milliseconds(20))
    guide.close()
    guide.displayText(id: "closed", text: "Late reply", at: point)
    guard guide.isEmpty, guide.panels.isEmpty else { throw AgentError("Closed guide reopened.") }
    let stats = LatencyStats.compute(from: samples)
    print("Overlay checks passed for retained anchors, recolor, revision fences, hover and clear. " +
          "Warm recolor submission p95 \(stats.p95Ms) ms.")
}
