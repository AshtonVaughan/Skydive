import CoreVideo
import Foundation
import MachShared

/// One local routing pass against the immutable observation owned by the engine.
struct GoalTurn {
    let observation: GoalObservation
    let compound: Bool
}

package struct GoalPlan {
    package let clauses: [String]
    /// Honor explicit ordering outside quoted text. Free-form objectives stay
    /// intact for the planner, including commas in field contents.
    package init(_ goal: String) {
        var parts = [String]()
        var current = ""
        var quote: Character?
        var remaining = goal[...]
        while let first = remaining.first {
            if quote == nil {
                if let separator = [" and then ", ", then ", " then ", ";", "\n"].first(where: {
                    remaining.prefix($0.count).lowercased() == $0
                }) {
                    let clause = current.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clause.isEmpty { parts.append(clause) }
                    current = ""
                    remaining = remaining.dropFirst(separator.count)
                    continue
                }
                if first == "\"" || first == "“" { quote = first == "“" ? "”" : first }
                if first == "'", current.last?.isWhitespace ?? true { quote = first }
            } else if quote == first { quote = nil }
            current.append(first)
            remaining = remaining.dropFirst()
        }
        let last = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !last.isEmpty { parts.append(last) }
        clauses = parts
    }

    package static func literalText(_ prompt: String) throws -> String? {
        guard prompt.lowercased().hasPrefix("type ") else { return nil }
        var value = String(prompt.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
        if let start = value.first, let end = ["\"": "\"", "“": "”", "'": "'"][String(start)] {
            guard value.count > 2, value.hasSuffix(end), !value.dropFirst().dropLast().contains(end) else { return nil }
            value = String(value.dropFirst().dropLast())
        } else if [" into ", " in the ", " and ", " followed by "].contains(where: value.lowercased().contains) {
            return nil
        }
        guard !value.isEmpty else { return nil }
        _ = try DesktopAction.parse("T " + value)
        return value
    }

}

/// Commands supplied by a planner are in the original capture's pixels
/// after decoding. Local router decisions are already in screen points.
extension GoalObservation {
    var plannerElements: [StructuredDesktopContext.VisibleElement] {
        snapshot.elements.map { ($0.id, $0.label, $0.role, $0.frame, true) } +
        snapshot.ocr.map { ($0.id, $0.label, "OCR", $0.frame, true) }
    }

    func mapPixels(_ action: DesktopAction) throws -> DesktopAction {
        func point(_ x: Int, _ y: Int) throws -> (Int, Int) {
            guard context.windowID != 0, capture.frame.contentPixels.contains(CGPoint(x: x, y: y)) else {
                throw DesktopStateEngine.Failure.staleWindow
            }
            let p = screenPoint(x: x, y: y)
            let px = min(Int(ceil(context.frame.maxX)) - 1, Int(p.x.rounded()))
            let py = min(Int(ceil(context.frame.maxY)) - 1, Int(p.y.rounded()))
            guard context.frame.contains(CGPoint(x: px, y: py)) else { throw DesktopStateEngine.Failure.staleWindow }
            return (px, py)
        }
        func size(_ w: Int, _ h: Int) throws -> (Int, Int) {
            guard context.windowID != 0, capture.frame.contentPixels.width > 0, capture.frame.contentPixels.height > 0 else {
                throw DesktopStateEngine.Failure.staleWindow
            }
            let sw = max(1, Int((CGFloat(w) / capture.frame.contentPixels.width * context.frame.width).rounded()))
            let sh = max(1, Int((CGFloat(h) / capture.frame.contentPixels.height * context.frame.height).rounded()))
            return (sw, sh)
        }
        switch action {
        case let .click(x, y):
            let (x, y) = try point(x, y)
            return .click(x, y)
        case let .doubleClick(x, y):
            let (x, y) = try point(x, y)
            return .doubleClick(x, y)
        case let .rightClick(x, y):
            let (x, y) = try point(x, y)
            return .rightClick(x, y)
        case let .drag(a, b, c, d):
            let start = try point(a, b), end = try point(c, d)
            return .drag(start.0, start.1, end.0, end.1)
        case let .scrollAt(x, y, dy):
            let (x, y) = try point(x, y)
            return .scrollAt(x, y, dy)
        case let .card(id, x, y, text):
            let (px, py) = try point(x, y)
            return .card(id, px, py, text)
        case let .arrow(id, x1, y1, x2, y2):
            let start = try point(x1, y1), end = try point(x2, y2)
            return .arrow(id, start.0, start.1, end.0, end.1)
        case let .circle(id, x, y, w, h):
            let (px, py) = try point(x, y)
            let (sw, sh) = try size(w, h)
            return .circle(id, px, py, sw, sh)
        case let .highlight(id, x, y, w, h, color):
            let (px, py) = try point(x, y)
            let (sw, sh) = try size(w, h)
            return .highlight(id, px, py, sw, sh, color)
        default: return action
        }
    }

    /// Reject coordinates if the destination changed during inference. A
    /// flat canvas has no patch identity, so compare the patch bytes directly.
    private func unchanged(at p: CGPoint) -> Bool {
        let frame = capture.frame
        guard context.windowID != 0, context.frame.contains(p), let latest = capture.stream.latest,
              latest.screenFrame == frame.screenFrame, latest.windowID == frame.windowID,
              latest.contentPixels == frame.contentPixels else { return false }
        if latest.sequence == frame.sequence { return true }
        if let hash = ExperienceCache.fingerprint(frame, at: p, in: context) {
            return hash == ExperienceCache.fingerprint(latest, at: p, in: context)
        }
        let area = frame.contentPixels
        let x = area.minX + (p.x - context.frame.minX) * area.width / context.frame.width
        let y = area.minY + (p.y - context.frame.minY) * area.height / context.frame.height
        let box = CGRect(x: x - 24, y: y - 24, width: 48, height: 48).intersection(area).integral
        let a = frame.pixelBuffer, b = latest.pixelBuffer
        guard !box.isEmpty, box.minX >= 0, box.minY >= 0, Int(box.maxX) <= min(CVPixelBufferGetWidth(a), CVPixelBufferGetWidth(b)),
              Int(box.maxY) <= min(CVPixelBufferGetHeight(a), CVPixelBufferGetHeight(b)),
              CVPixelBufferLockBaseAddress(a, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly) }
        guard CVPixelBufferLockBaseAddress(b, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let left = CVPixelBufferGetBaseAddress(a), let right = CVPixelBufferGetBaseAddress(b) else { return false }
        let offset = Int(box.minX) * 4
        for y in Int(box.minY)..<Int(box.maxY) {
            if memcmp(left + y * CVPixelBufferGetBytesPerRow(a) + offset,
                      right + y * CVPixelBufferGetBytesPerRow(b) + offset, 4 * Int(box.width)) != 0 { return false }
        }
        return true
    }

    func destination(for action: DesktopAction) -> CGPoint? {
        let key: Int
        switch action {
        case .element(let id), .ask(let id, _): key = id
        default: return action.primaryPoint
        }
        if let item = snapshot.element(key), !item.menu {
            return CGPoint(x: item.frame.midX, y: item.frame.midY)
        }
        return action.primaryPoint
    }

    struct DispatchOutcome: Sendable {
        var sent: Bool
        var toolResult: ToolResult?
        var recolorMs: Double?
        var screenshotPath: String?
    }

    func dispatch(_ action: DesktopAction, input: NativeInputController, answer: String? = nil,
                  overlay: SkydiveOverlayEngine? = nil, session: ConversationSession? = nil,
                  memoryStore: MemoryStore? = nil, holoMode: GroundingMode = .defaultMode,
                  allowReadTools: Bool = true,
                  approveCommand: (@MainActor @Sendable (String) async -> Bool)? = nil) async throws -> DispatchOutcome {
        try Task.checkCancellation()
        guard !input.aborted, try DesktopStateEngine.frontmostOrDesktop() == context else {
            throw DesktopStateEngine.Failure.staleWindow
        }
        let pid = context.appPID, id = context.windowID, frame = context.frame
        let window: CGWindowID? = id == 0 ? nil : id
        if let p = action.primaryPoint, !unchanged(at: p) { throw DesktopStateEngine.Failure.staleWindow }
        func ok(_ sent: Bool) -> DispatchOutcome { DispatchOutcome(sent: sent) }
        switch action {
        case let .element(key):
            if snapshot.element(key)?.menu == true {
                try input.pressMenuItem(verifiedMenuItem(key), expectedPID: pid, expectedWindowID: window)
            } else {
                let live = try verifiedElement(key)
                let item = live.item
                guard id != 0, frame.contains(item.activationPoint) else { throw DesktopStateEngine.Failure.staleWindow }
                if (try? input.pressAX(live.handle, expectedPID: pid, expectedWindowID: id)) == true { return ok(true) }
                guard !input.aborted else { throw CancellationError() }
                return ok(try input.click(at: item.activationPoint, newCommand: true, expectedPID: pid,
                                          expectedWindowID: id, expectedWindowFrame: frame,
                                          targetLabel: item.role == "AXButton" ? String(item.text.prefix(48)) : nil))
            }
        case let .ask(key, _):
            guard let answer else { return ok(false) }
            let live = try verifiedElement(key)
            if try input.setAXValue(answer, on: live.handle, expectedPID: pid, expectedWindowID: id,
                                    replace: true, expectedOldValue: live.value) { return ok(true) }
            guard ["AXTextField", "AXSearchField", "AXComboBox"].contains(live.item.role),
                  let old = live.value else { return ok(false) }
            if !live.focused {
                _ = try verifiedElement(key)
                guard try input.click(at: live.item.activationPoint, newCommand: true, expectedPID: pid,
                                      expectedWindowID: id, expectedWindowFrame: frame) else { return ok(false) }
            }
            guard let focus = UniversalAppObserver.focus(in: context).node, live.agrees(with: focus) else { return ok(false) }
            if !old.isEmpty {
                guard try input.selectForReplacement(live.handle, previous: old, expectedPID: pid,
                                                     expectedWindowID: id) else { return ok(false) }
            }
            guard let checked = UniversalAppObserver.focus(in: context).node,
                  live.agrees(with: checked) else { return ok(false) }
            try input.typeText(answer, expectedPID: pid, expectedWindowID: id)
        case let .click(x, y):
            let point = CGPoint(x: x, y: y)
            let candidates = snapshot.elements.filter { !$0.menu && $0.frame.contains(point) &&
                ["AXButton", "AXCheckBox", "AXRadioButton", "AXLink", "AXSwitch"].contains($0.role) }
            if candidates.count == 1, let candidate = candidates.first {
                let entry = try verifiedElement(candidate.id)
                if try input.pressAX(entry.handle, expectedPID: pid, expectedWindowID: id) { return ok(true) }
                _ = try verifiedElement(candidate.id)
            }
            guard unchanged(at: point) else { throw DesktopStateEngine.Failure.staleWindow }
            return ok(try input.click(at: point, newCommand: true, expectedPID: pid,
                                      expectedWindowID: id, expectedWindowFrame: frame))
        case let .doubleClick(x, y):
            return ok(try input.doubleClick(at: CGPoint(x: x, y: y), expectedPID: pid, expectedWindowID: id,
                                            expectedWindowFrame: frame))
        case let .rightClick(x, y):
            return ok(try input.rightClick(at: CGPoint(x: x, y: y), expectedPID: pid, expectedWindowID: id,
                                           expectedWindowFrame: frame))
        case let .drag(x, y, u, v):
            let end = CGPoint(x: u, y: v)
            guard unchanged(at: end) else { throw DesktopStateEngine.Failure.staleWindow }
            return ok(try await input.drag(from: CGPoint(x: x, y: y), to: end, expectedPID: pid,
                                           expectedWindowID: id, expectedWindowFrame: frame))
        case .type(let text):
            try verifyFocus()
            if let handle = focusHandle, snapshot.focused?.value == "",
               try input.setAXValue(text, on: handle, expectedPID: pid, expectedWindowID: window) { return ok(true) }
            try verifyFocus()
            try input.typeText(text, expectedPID: pid, expectedWindowID: window)
        case .shortcut(let chord):
            try verifyFocus()
            try input.shortcut(chord, expectedPID: pid, expectedWindowID: window)
        case .scroll(let dy):
            guard id != 0 else { throw DesktopStateEngine.Failure.staleWindow }
            try input.scroll(by: dy, expectedPID: pid, expectedWindowID: id, expectedWindowFrame: frame)
        case let .scrollAt(x, y, dy):
            try input.scroll(by: dy, at: CGPoint(x: x, y: y), expectedPID: pid,
                             expectedWindowID: id, expectedWindowFrame: frame)
        case .open(let name):
            try await input.openApplication(named: name, expectedPID: pid, expectedWindowID: window)
        case .wait(let ms):
            try await Task.sleep(for: .milliseconds(min(2_000, max(0, ms))))
        case let .card(cardID, x, y, text):
            guard let overlay else { return ok(true) }
            await MainActor.run {
                overlay.displayCard(id: cardID, text: text, at: CGPoint(x: x, y: y))
                session?.setActiveOverlays(overlay.activeAnnotationIDs())
            }
        case let .arrow(arrowID, x1, y1, x2, y2):
            guard let overlay else { return ok(true) }
            await MainActor.run {
                overlay.drawArrow(id: arrowID, from: CGPoint(x: x1, y: y1), to: CGPoint(x: x2, y: y2))
                session?.setActiveOverlays(overlay.activeAnnotationIDs())
            }
        case let .circle(circleID, x, y, w, h):
            guard let overlay else { return ok(true) }
            await MainActor.run {
                overlay.drawCircle(id: circleID, rect: CGRect(x: x, y: y, width: max(12, w), height: max(12, h)))
                session?.setActiveOverlays(overlay.activeAnnotationIDs())
            }
        case let .highlight(hlID, x, y, w, h, color):
            guard let overlay else { return ok(true) }
            await MainActor.run {
                overlay.highlightRegion(id: hlID, rect: CGRect(x: x, y: y, width: max(12, w), height: max(12, h)),
                                        colorName: color)
                session?.setActiveOverlays(overlay.activeAnnotationIDs())
            }
        case let .recolor(targetID, color):
            guard let overlay else { return ok(true) }
            let recolorStart = MachClock.nowNanos()
            _ = await MainActor.run { overlay.recolor(id: targetID, colorName: color) }
            return DispatchOutcome(sent: true, recolorMs: MachClock.elapsedMs(since: recolorStart))
        case .clearOverlay:
            guard let overlay else { return ok(true) }
            await MainActor.run {
                overlay.clearAnnotations()
                session?.setActiveOverlays([])
            }
        case let .tile(app, layoutName):
            let appFilter = app.caseInsensitiveCompare("current") == .orderedSame || app == "." ? nil : app
            if layoutName.lowercased() == "grid" {
                _ = try await MainActor.run { try WindowManager.tileGrid(appName: appFilter) }
            } else if let layout = WindowLayout(rawValue: layoutName.lowercased()) {
                _ = try await MainActor.run { try WindowManager.tile(appName: appFilter, layout: layout) }
            } else {
                return ok(false)
            }
        case let .screenshot(noteKey):
            let url = try await MediaTools.captureWindowToFileAndClipboard(context: context)
            session?.setLastScreenshot(url.path)
            session?.setNote(noteKey, value: url.path)
            return DispatchOutcome(sent: true, screenshotPath: url.path)
        case .pasteClipboard:
            try verifyFocus()
            try input.shortcut("CMD+V", expectedPID: pid, expectedWindowID: window)
        case .undo:
            try verifyFocus()
            try input.shortcut("CMD+Z", expectedPID: pid, expectedWindowID: window)
        case let .hybrid(command):
            switch command {
            case let .menu(path):
                _ = try MenuBarObserver.invokeMenu(path: path, pid: pid)
                return ok(true)
            case let .zoom(x, y, w, h, query):
                let result = try await HybridToolkit.zoomCrop(
                    pixelBuffer: capture.frame.pixelBuffer,
                    normalizedRect: CGRect(x: x, y: y, width: w, height: h),
                    screenFrame: frame, query: query, holoMode: holoMode
                )
                return DispatchOutcome(sent: result.ok, toolResult: result)
            case let .focusWindow(app, title):
                let result = await MainActor.run { HybridToolkit.focusWindow(app: app, title: title) }
                return DispatchOutcome(sent: result.ok, toolResult: result)
            case let .openURL(url):
                let result = await MainActor.run { HybridToolkit.openURL(url) }
                return DispatchOutcome(sent: result.ok, toolResult: result)
            case .listTabs:
                let result = await MainActor.run { HybridToolkit.listBrowserTabs() }
                return DispatchOutcome(sent: result.ok, toolResult: result)
            case .readClipboard:
                let result = await MainActor.run { HybridToolkit.readClipboardSafe() }
                return DispatchOutcome(sent: result.ok, toolResult: result)
            case let .setClipboard(text):
                let result = await MainActor.run { HybridToolkit.setClipboardSafe(text) }
                return DispatchOutcome(sent: result.ok, toolResult: result)
            case let .readTool(kind, argument):
                guard allowReadTools else {
                    return DispatchOutcome(sent: true, toolResult: ToolResult(ok: false, summary: "Read tools are disabled in Settings.", data: nil, groundedPoint: nil))
                }
                let result = HybridToolkit.runReadTool(kind: kind, argument: argument)
                return DispatchOutcome(sent: true, toolResult: result)
            case let .runCmd(cmd):
                guard let approveCommand else {
                    return DispatchOutcome(sent: true, toolResult: ToolResult(ok: false, summary: "Command execution requires approval.", data: nil, groundedPoint: nil))
                }
                let result = await HybridToolkit.runWriteCommand(cmd, approved: true, approval: approveCommand)
                return DispatchOutcome(sent: true, toolResult: result)
            case let .remember(scope, key, value):
                let bundle = scope.lowercased() == "app" ? context.appBundleId : nil
                let saved = memoryStore?.remember(scope: scope, key: key, value: value, bundleID: bundle) ?? false
                return DispatchOutcome(sent: true, toolResult: ToolResult(ok: saved, summary: saved ? "Remembered \(key)" : "Refused to store sensitive value", data: nil, groundedPoint: nil))
            case let .forget(key):
                let removed = memoryStore?.forget(key: key) ?? false
                return DispatchOutcome(sent: true, toolResult: ToolResult(ok: true, summary: removed ? "Forgot \(key)" : "\(key) was not stored", data: nil, groundedPoint: nil))
            case .checklist:
                return ok(true)
            case let .writeFile(path, content):
                let result = await FileAndWebTools.writeFile(
                    path: path, content: content, approved: approveCommand != nil,
                    approval: approveCommand ?? { _ in false }
                )
                return DispatchOutcome(sent: true, toolResult: result)
            case let .patchFile(path, target, replacement):
                let result = await FileAndWebTools.patchFile(
                    path: path, target: target, replacement: replacement,
                    approved: approveCommand != nil, approval: approveCommand ?? { _ in false }
                )
                return DispatchOutcome(sent: true, toolResult: result)
            case let .organizeFiles(directory, strategy, dryRun):
                let result = await FileAndWebTools.organizeFiles(
                    directory: directory, strategy: strategy, dryRun: dryRun,
                    approved: dryRun || approveCommand != nil, approval: approveCommand ?? { _ in false }
                )
                return DispatchOutcome(sent: true, toolResult: result)
            case .undoOrganize:
                let result = FileAndWebTools.undoLastOrganize()
                return DispatchOutcome(sent: true, toolResult: result)
            case let .webRead(url):
                let result = await FileAndWebTools.webRead(urlString: url)
                return DispatchOutcome(sent: true, toolResult: result)
            case let .webSearch(query):
                let result = await FileAndWebTools.webSearch(query: query)
                return DispatchOutcome(sent: true, toolResult: result)
            case let .watchScreen(seconds, frames):
                let board = try await TemporalScreenWatcher.watchScreen(
                    durationSeconds: seconds, frameCount: frames, context: context
                )
                let crop = DeepSeekCloudBrain.Crop(jpeg: board.contactSheetJPEG, pixelRect: CGRect(x: 0, y: 0, width: 1280, height: 720))
                let result = ToolResult(ok: true, summary: board.summary, data: nil, zoomCrop: crop, groundedPoint: nil)
                return DispatchOutcome(sent: true, toolResult: result)
            case .analyzeScreen:
                let extra = (try? verificationWords()) ?? []
                let digest = TemporalScreenWatcher.analyzeScreenDigest(snapshot: snapshot, extraOCR: extra)
                let result = ToolResult(ok: true, summary: "Analyzed screen.", data: digest, groundedPoint: nil)
                return DispatchOutcome(sent: true, toolResult: result)
            case let .mailDraft(to, subject, body):
                let result = await MainActor.run {
                    CreativeMediaTools.draftEmail(to: to, subject: subject, body: body, attachmentPath: nil)
                }
                return DispatchOutcome(sent: true, toolResult: result)
            case let .deckBuild(outputPath, theme, title, slidesSpec):
                let parsedSlides: [(heading: String, bullets: [String], note: String?)] = slidesSpec
                    .components(separatedBy: ";;")
                    .compactMap { raw in
                        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return nil }
                        let parts = trimmed.components(separatedBy: "::")
                        let heading = parts.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Slide"
                        let bullets = (parts.count > 1 ? parts[1] : "")
                            .components(separatedBy: ";")
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                        let note = parts.count > 2 ? parts[2].trimmingCharacters(in: .whitespacesAndNewlines) : nil
                        return (heading: heading, bullets: bullets, note: note)
                    }
                let result = await CreativeMediaTools.buildPresentationHTML(
                    title: title, slides: parsedSlides, theme: theme, outputPath: outputPath,
                    approved: approveCommand != nil, approval: approveCommand ?? { _ in false }
                )
                return DispatchOutcome(sent: true, toolResult: result)
            case let .videoOp(op, input, output, startSec, durationSec):
                let result: ToolResult
                if op.lowercased() == "probe" {
                    result = CreativeMediaTools.videoProbe(path: input)
                } else {
                    result = await CreativeMediaTools.videoOperate(
                        op: op, inputPath: input, outputPath: output,
                        startSec: startSec, durationSec: durationSec,
                        approved: approveCommand != nil, approval: approveCommand ?? { _ in false }
                    )
                }
                return DispatchOutcome(sent: true, toolResult: result)
            case let .blenderPy(script):
                let result = await CreativeMediaTools.blenderScriptHelper(
                    scriptBody: script, blendFilePath: nil,
                    approved: approveCommand != nil, approval: approveCommand ?? { _ in false }
                )
                return DispatchOutcome(sent: true, toolResult: result)
            }
        default: return ok(false)
        }
        return ok(true)
    }
}
