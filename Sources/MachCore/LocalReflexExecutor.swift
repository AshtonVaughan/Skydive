import AppKit
import ApplicationServices
import CoreGraphics
import CoreVideo
import Foundation
import MachShared
import Vision

/// Frame-independent local semantic executor running 100% on-device with zero cloud calls.
/// Resolves semantic UI labels against live desktop state across 3 tiers:
///   Tier 0 — Live Accessibility tree (`~3–15 ms`)
///   Tier 1 — Fast Apple Vision OCR (`~25–45 ms`)
///   Tier 2 — Warm local Holo MLX grounding (`~130–220 ms`)
package enum LocalReflexExecutor {
    package enum TargetIntent: Sendable {
        case click
        case fill
        case select
        case wait
    }

    package enum MatchTier: String, Sendable {
        case ax = "AX"
        case ocr = "OCR"
        case holo = "Holo"
    }

    package struct ProbeMatch: Sendable {
        package let point: CGPoint
        package let frame: CGRect
        package let role: String
        package let score: Int
        package let tier: MatchTier
    }

    private struct FrameBox: @unchecked Sendable {
        let frame: CapturedFrame
    }

    private struct AXCandidate {
        let handle: AXUIElement
        let role: String
        let label: String
        let alternateLabels: [String]
        let frame: CGRect
        let enabled: Bool
        let isMenu: Bool

        var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
    }

    private struct AXScan {
        var candidates: [AXCandidate] = []
        var masked: [CGRect] = []
        var secureFocus = false
    }

    private struct ResolvedTarget {
        let point: CGPoint
        let frame: CGRect
        let role: String
        let score: Int
        let tier: MatchTier
        let context: DesktopContext
        let handle: AXUIElement?
        let isMenu: Bool

        var tierName: String { tier.rawValue }
        var isToggle: Bool {
            role == kAXCheckBoxRole || role == kAXRadioButtonRole || role == "AXSwitch"
        }
    }

    // MARK: - Role Sets & Normalization

    private static let clickPriorityRoles: Set<String> = [
        kAXButtonRole, "AXLink", kAXCheckBoxRole, kAXRadioButtonRole,
        kAXMenuItemRole, "AXTabButton", "AXTab", "AXSwitch",
        kAXMenuButtonRole, kAXPopUpButtonRole
    ]

    private static let clickableTextRoles: Set<String> = [
        kAXStaticTextRole, kAXRowRole, "AXCell", "AXGroup", "AXHeading"
    ]

    private static let inputRoles: Set<String> = [
        kAXTextFieldRole, kAXTextAreaRole, kAXSearchFieldSubrole, kAXComboBoxRole
    ]

    private static let selectRoles: Set<String> = [
        kAXPopUpButtonRole, kAXComboBoxRole, kAXMenuButtonRole
    ]

    private static let toggleRoles: Set<String> = [
        kAXCheckBoxRole, kAXRadioButtonRole, "AXSwitch"
    ]

    private static let scanRoles: Set<String> = DesktopStateEngine.roles.union([
        kAXStaticTextRole, "AXTabButton", "AXHeading", "AXCell", "AXGroup"
    ])

    private static let scanKeys: [String] = [
        kAXPositionAttribute,          // 0
        kAXSizeAttribute,              // 1
        kAXRoleAttribute,              // 2
        kAXEnabledAttribute,           // 3
        kAXTitleAttribute,             // 4
        kAXDescriptionAttribute,       // 5
        kAXPlaceholderValueAttribute,  // 6
        kAXSubroleAttribute,           // 7
        kAXHiddenAttribute,            // 8
        "AXProtectedContent",          // 9
        kAXVisibleChildrenAttribute,   // 10
        kAXChildrenAttribute           // 11
    ]

    private static func normalize(_ raw: String) -> String {
        let folded = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
        let stripped = folded.trimmingCharacters(in: CharacterSet(charactersIn: ":*•"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func words(of normalized: String) -> [String] {
        normalized.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { !$0.isEmpty }
    }

    // MARK: - Scoring

    /// Deterministic label-to-control relevance score (0 means no match).
    package static func score(
        label query: String,
        candidate: String,
        alternateLabels: [String] = [],
        role: String,
        intent: TargetIntent
    ) -> Int {
        let needle = normalize(query)
        guard !needle.isEmpty else { return 0 }
        let needleWords = words(of: needle)

        var bestText = 0
        let texts = [candidate] + alternateLabels
        for raw in texts {
            let hay = normalize(raw)
            guard !hay.isEmpty else { continue }
            var pts = 0
            if hay == needle {
                pts = 100
            } else if needle.count >= 2 && hay.hasPrefix(needle) {
                pts = 75
            } else if needle.count >= 2 && hay.contains(needle) {
                pts = 55
                if hay.count > 80 { pts -= 20 }
            } else if !needleWords.isEmpty {
                let hayWords = words(of: hay)
                if !hayWords.isEmpty {
                    let matched = needleWords.filter { w in
                        hayWords.contains { $0 == w || ($0.count >= 3 && w.count >= 3 && $0.hasPrefix(w)) }
                    }.count
                    if matched == needleWords.count {
                        pts = 45
                        if hay.count > 80 { pts -= 15 }
                    } else if needleWords.count >= 2 && matched * 2 >= needleWords.count && matched >= 2 {
                        pts = 35
                    }
                }
            }
            if pts > bestText { bestText = pts }
        }

        guard bestText > 0 else { return 0 }
        return bestText + roleBonus(role: role, intent: intent)
    }

    private static func roleBonus(role: String, intent: TargetIntent) -> Int {
        switch intent {
        case .click:
            if clickPriorityRoles.contains(role) { return 25 }
            if clickableTextRoles.contains(role) { return 12 }
            if inputRoles.contains(role) { return 5 }
            return 0
        case .fill:
            if inputRoles.contains(role) { return 30 }
            if role == kAXStaticTextRole || role == "AXHeading" { return 10 }
            return 0
        case .select:
            if selectRoles.contains(role) { return 30 }
            if role == kAXRadioButtonRole || role == kAXButtonRole { return 15 }
            if role == kAXStaticTextRole || role == "AXHeading" { return 10 }
            return 0
        case .wait:
            return 10
        }
    }

    /// Score candidates inside an already-observed `UniversalAppObserver.Snapshot`.
    package static func matchInSnapshot(
        _ label: String,
        snapshot: UniversalAppObserver.Snapshot,
        intent: TargetIntent
    ) -> (element: UniversalAppObserver.Element, score: Int)? {
        var best: (element: UniversalAppObserver.Element, score: Int)?
        for element in snapshot.elements {
            guard !element.frame.isEmpty,
                  element.menu || snapshot.windowFrame.intersects(element.frame) else { continue }
            let s = score(label: label, candidate: element.label, role: element.role, intent: intent)
            guard s >= 40 else { continue }
            if best == nil || s > best!.score {
                best = (element, s)
            }
        }
        return best
    }

    // MARK: - Public Reflex Actions

    package static func clickLabel(
        _ label: String,
        context: DesktopContext,
        stream: ScreenCapturePipeline?,
        input: NativeInputController,
        lease: InputLease,
        holoMode: GroundingMode,
        timeoutMs: Int = 1400
    ) async throws -> ToolResult {
        let start = MachClock.nowNanos()
        guard let target = try await resolveTarget(
            label: label, intent: .click, initialContext: context,
            stream: stream, input: input, lease: lease,
            holoMode: holoMode, timeoutMs: timeoutMs
        ) else {
            return ToolResult(
                ok: false,
                summary: "Could not find \"\(label)\" on screen within \(timeoutMs) ms.",
                data: nil, groundedPoint: nil
            )
        }

        try Task.checkCancellation()
        guard !input.aborted, input.valid(lease) else { throw InputRevoked() }

        let pid = target.context.appPID
        let windowID = target.context.windowID
        let windowFrame = target.context.frame
        let screenPt = clampedPoint(target.point, in: windowFrame)

        if target.isMenu, let handle = target.handle {
            do {
                try input.pressMenuItem(handle, expectedPID: pid, expectedWindowID: windowID == 0 ? nil : windowID)
                let ms = Int(MachClock.elapsedMs(since: start).rounded())
                return ToolResult(
                    ok: true,
                    summary: "Clicked \"\(label)\" locally via \(target.tierName) in \(ms) ms",
                    data: nil, groundedPoint: screenPt
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch is InputRevoked {
                throw InputRevoked()
            } catch {
                // Fall through to pointer click if menu item is inside window frame.
            }
        }

        await input.previewIntent(at: screenPt, under: lease)

        if target.isToggle, let handle = target.handle {
            let beforeVal = readAXToggleValue(handle)
            var clicked = (try? input.click(
                at: screenPt, newCommand: true, expectedPID: pid,
                expectedWindowID: windowID == 0 ? nil : windowID,
                expectedWindowFrame: windowFrame, targetLabel: String(label.prefix(48))
            )) ?? false
            if !clicked {
                clicked = (try? input.pressAX(handle, expectedPID: pid, expectedWindowID: windowID == 0 ? nil : windowID)) ?? false
            }
            try await Task.sleep(for: .milliseconds(40))
            try Task.checkCancellation()
            guard !input.aborted, input.valid(lease) else { throw InputRevoked() }

            if let beforeVal, readAXToggleValue(handle) == beforeVal {
                // Web `<label><input type="checkbox">` layouts often require clicking the left edge box.
                let edgePt = clampedPoint(
                    CGPoint(x: min(target.frame.maxX - 2, target.frame.minX + 10), y: target.frame.midY),
                    in: windowFrame
                )
                let retried = (try? input.click(
                    at: edgePt, newCommand: true, expectedPID: pid,
                    expectedWindowID: windowID == 0 ? nil : windowID,
                    expectedWindowFrame: windowFrame, targetLabel: String(label.prefix(48))
                )) ?? false
                clicked = clicked || retried
                try await Task.sleep(for: .milliseconds(40))
                try Task.checkCancellation()
                if readAXToggleValue(handle) == beforeVal {
                    _ = try? input.pressAX(handle, expectedPID: pid, expectedWindowID: windowID == 0 ? nil : windowID)
                }
                let ms = Int(MachClock.elapsedMs(since: start).rounded())
                return ToolResult(
                    ok: clicked || readAXToggleValue(handle) != beforeVal,
                    summary: "Clicked \"\(label)\" locally via \(target.tierName) in \(ms) ms",
                    data: nil, groundedPoint: edgePt
                )
            }
            let ms = Int(MachClock.elapsedMs(since: start).rounded())
            return ToolResult(
                ok: clicked,
                summary: clicked
                    ? "Clicked \"\(label)\" locally via \(target.tierName) in \(ms) ms"
                    : "Click on \"\(label)\" was not accepted.",
                data: nil, groundedPoint: screenPt
            )
        }

        var clicked = try input.click(
            at: screenPt, newCommand: true, expectedPID: pid,
            expectedWindowID: windowID == 0 ? nil : windowID,
            expectedWindowFrame: windowFrame, targetLabel: String(label.prefix(48))
        )
        if !clicked, let handle = target.handle {
            clicked = (try? input.pressAX(handle, expectedPID: pid, expectedWindowID: windowID == 0 ? nil : windowID)) ?? false
        }
        let ms = Int(MachClock.elapsedMs(since: start).rounded())
        return ToolResult(
            ok: clicked,
            summary: clicked
                ? "Clicked \"\(label)\" locally via \(target.tierName) in \(ms) ms"
                : "Click on \"\(label)\" was not accepted.",
            data: nil, groundedPoint: screenPt
        )
    }

    package static func fillLabel(
        _ label: String,
        text: String,
        context: DesktopContext,
        stream: ScreenCapturePipeline?,
        input: NativeInputController,
        lease: InputLease,
        holoMode: GroundingMode,
        timeoutMs: Int = 1400
    ) async throws -> ToolResult {
        let start = MachClock.nowNanos()
        guard let target = try await resolveTarget(
            label: label, intent: .fill, initialContext: context,
            stream: stream, input: input, lease: lease,
            holoMode: holoMode, timeoutMs: timeoutMs
        ) else {
            return ToolResult(
                ok: false,
                summary: "Could not find input field \"\(label)\" on screen within \(timeoutMs) ms.",
                data: nil, groundedPoint: nil
            )
        }

        try Task.checkCancellation()
        guard !input.aborted, input.valid(lease) else { throw InputRevoked() }

        let pid = target.context.appPID
        let windowID = target.context.windowID
        let optionalWindow: CGWindowID? = windowID == 0 ? nil : windowID
        let windowFrame = target.context.frame
        let screenPt = clampedPoint(target.point, in: windowFrame)

        await input.previewIntent(at: screenPt, under: lease)
        var focused = try input.click(
            at: screenPt, newCommand: true, expectedPID: pid,
            expectedWindowID: optionalWindow, expectedWindowFrame: windowFrame,
            targetLabel: String(label.prefix(48))
        )
        if !focused, let handle = target.handle {
            focused = (try? input.pressAX(handle, expectedPID: pid, expectedWindowID: optionalWindow)) ?? false
        }
        guard focused else {
            return ToolResult(ok: false, summary: "Could not focus \"\(label)\".", data: nil, groundedPoint: screenPt)
        }

        try await Task.sleep(for: .milliseconds(35))
        try Task.checkCancellation()
        guard !input.aborted, input.valid(lease) else { throw InputRevoked() }

        let liveFocus = UniversalAppObserver.focus(in: target.context)
        if liveFocus.secure {
            return ToolResult(ok: false, summary: "Refused to fill protected secure field \"\(label)\".", data: nil, groundedPoint: nil)
        }

        let existingValue = readExistingTextValue(handle: target.handle, focusNode: liveFocus.node)
        if let existingValue, !existingValue.isEmpty {
            try input.shortcut("CMD+A", expectedPID: pid, expectedWindowID: optionalWindow)
            try await Task.sleep(for: .milliseconds(15))
            try Task.checkCancellation()
            guard !input.aborted, input.valid(lease) else { throw InputRevoked() }
        }

        let decoded = FileAndWebTools.unescapeLiteral(text)
        try await typeDecodedText(decoded, input: input, lease: lease, pid: pid, windowID: optionalWindow)

        let ms = Int(MachClock.elapsedMs(since: start).rounded())
        return ToolResult(
            ok: true,
            summary: "Filled \"\(label)\" locally via \(target.tierName) in \(ms) ms",
            data: nil, groundedPoint: screenPt
        )
    }

    package static func selectLabel(
        _ label: String,
        option: String,
        context: DesktopContext,
        stream: ScreenCapturePipeline?,
        input: NativeInputController,
        lease: InputLease,
        holoMode: GroundingMode,
        timeoutMs: Int = 1400
    ) async throws -> ToolResult {
        let start = MachClock.nowNanos()
        guard let target = try await resolveTarget(
            label: label, intent: .select, initialContext: context,
            stream: stream, input: input, lease: lease,
            holoMode: holoMode, timeoutMs: timeoutMs
        ) else {
            return ToolResult(
                ok: false,
                summary: "Could not find selector \"\(label)\" on screen within \(timeoutMs) ms.",
                data: nil, groundedPoint: nil
            )
        }

        try Task.checkCancellation()
        guard !input.aborted, input.valid(lease) else { throw InputRevoked() }

        let pid = target.context.appPID
        let windowID = target.context.windowID
        let optionalWindow: CGWindowID? = windowID == 0 ? nil : windowID
        let windowFrame = target.context.frame
        let triggerPt = clampedPoint(target.point, in: windowFrame)

        await input.previewIntent(at: triggerPt, under: lease)
        var opened = try input.click(
            at: triggerPt, newCommand: true, expectedPID: pid,
            expectedWindowID: optionalWindow, expectedWindowFrame: windowFrame,
            targetLabel: String(label.prefix(48))
        )
        if !opened, let handle = target.handle {
            opened = (try? input.pressAX(handle, expectedPID: pid, expectedWindowID: optionalWindow)) ?? false
        }
        guard opened else {
            return ToolResult(ok: false, summary: "Could not open selector \"\(label)\".", data: nil, groundedPoint: triggerPt)
        }

        try await Task.sleep(for: .milliseconds(80))
        try Task.checkCancellation()
        guard !input.aborted, input.valid(lease) else { throw InputRevoked() }

        let optionDeadline = MachClock.nowNanos() &+ 500 * 1_000_000
        var chosenPoint: CGPoint?
        var selected = false
        var fallbackCapture: SemanticCapture?

        do {
            while !selected {
                try Task.checkCancellation()
                guard !input.aborted, input.valid(lease) else { throw InputRevoked() }
                let liveContext = (try? DesktopStateEngine.frontmost()) ?? target.context
                let scan = scanAX(in: liveContext, includeMenus: true, budgetMs: 45)

                // 1. Prefer AXMenuItem matches (native popups, <select> menus, AppKit menus).
                if let menuHit = bestMenuMatch(option: option, among: scan.candidates) {
                    do {
                        try input.pressMenuItem(
                            menuHit.handle,
                            expectedPID: liveContext.appPID,
                            expectedWindowID: liveContext.windowID == 0 ? nil : liveContext.windowID
                        )
                        chosenPoint = menuHit.center
                        selected = true
                        break
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch is InputRevoked {
                        throw InputRevoked()
                    } catch {
                        if liveContext.frame.contains(menuHit.center),
                           (try? input.click(
                               at: menuHit.center, newCommand: true,
                               expectedPID: liveContext.appPID,
                               expectedWindowID: liveContext.windowID == 0 ? nil : liveContext.windowID,
                               expectedWindowFrame: liveContext.frame,
                               targetLabel: String(option.prefix(48))
                           )) == true {
                            chosenPoint = menuHit.center
                            selected = true
                            break
                        }
                    }
                }

                // 2. Check custom SPA dropdown items exposed in AX (excluding the trigger itself).
                if let itemHit = bestDropdownOptionAX(option: option, among: scan.candidates, excludingFrame: target.frame) {
                    let pt = clampedPoint(itemHit.center, in: liveContext.frame)
                    if (try? input.click(
                        at: pt, newCommand: true,
                        expectedPID: liveContext.appPID,
                        expectedWindowID: liveContext.windowID == 0 ? nil : liveContext.windowID,
                        expectedWindowFrame: liveContext.frame,
                        targetLabel: String(option.prefix(48))
                    )) == true {
                        chosenPoint = pt
                        selected = true
                        break
                    }
                }

                // 3. Check fast Vision OCR for the option text.
                if let frame = try await acquireFrame(for: liveContext, stream: stream, fallback: &fallbackCapture),
                   let ocrWords = try? DesktopStateEngine.recognizeText(
                       frame.pixelBuffer, in: liveContext, level: .fast, screenRect: frame.screenRect
                   ) {
                    let filtered = ocrWords.filter { word in
                        !scan.masked.contains(where: { $0.intersects(word.frame) }) &&
                        !sameRect(word.frame, target.frame, tolerance: 6)
                    }
                    if let hit = bestOCRMatch(label: option, among: filtered, intent: .click) {
                        let pt = clampedPoint(hit.object.activationPoint, in: liveContext.frame)
                        if (try? input.click(
                            at: pt, newCommand: true,
                            expectedPID: liveContext.appPID,
                            expectedWindowID: liveContext.windowID == 0 ? nil : liveContext.windowID,
                            expectedWindowFrame: liveContext.frame,
                            targetLabel: String(option.prefix(48))
                        )) == true {
                            chosenPoint = pt
                            selected = true
                            break
                        }
                    }
                }

                if MachClock.nowNanos() >= optionDeadline { break }
                try await Task.sleep(for: .milliseconds(45))
            }
            if let fallbackCapture { await fallbackCapture.stream.stop() }
        } catch {
            if let fallbackCapture { await fallbackCapture.stream.stop() }
            throw error
        }

        // 4. Keyboard typeahead + RETURN fallback (works on native <select> and NSPopUpButton).
        if !selected {
            try Task.checkCancellation()
            guard !input.aborted, input.valid(lease) else { throw InputRevoked() }
            let cleanOption = option.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanOption.isEmpty, cleanOption.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil {
                try? input.typeText(cleanOption, expectedPID: pid, expectedWindowID: optionalWindow)
                try await Task.sleep(for: .milliseconds(50))
            }
            try input.shortcut("RETURN", expectedPID: pid, expectedWindowID: optionalWindow)
            selected = true
        }

        let ms = Int(MachClock.elapsedMs(since: start).rounded())
        return ToolResult(
            ok: selected,
            summary: "Selected \"\(option)\" in \"\(label)\" locally in \(ms) ms",
            data: nil, groundedPoint: chosenPoint ?? triggerPt
        )
    }

    package static func waitFor(
        _ label: String,
        timeoutMs: Int = 1500,
        context: DesktopContext,
        stream: ScreenCapturePipeline?,
        input: NativeInputController,
        lease: InputLease
    ) async throws -> ToolResult {
        let start = MachClock.nowNanos()
        let clamped = min(5000, max(200, timeoutMs))
        let deadline = start &+ UInt64(clamped) * 1_000_000
        var fallbackCapture: SemanticCapture?

        do {
            while true {
                try Task.checkCancellation()
                guard !input.aborted, input.valid(lease) else { throw InputRevoked() }
                let liveContext = (try? DesktopStateEngine.frontmost()) ?? context
                let scan = scanAX(in: liveContext, includeMenus: true, budgetMs: 40)

                if let axHit = bestAXMatch(label: label, intent: .wait, scan: scan, context: liveContext) {
                    if let fallbackCapture { await fallbackCapture.stream.stop() }
                    let ms = Int(MachClock.elapsedMs(since: start).rounded())
                    return ToolResult(
                        ok: true,
                        summary: "Found \"\(label)\" on screen via AX in \(ms) ms",
                        data: nil, groundedPoint: axHit.point
                    )
                }

                if let frame = try await acquireFrame(for: liveContext, stream: stream, fallback: &fallbackCapture),
                   let ocrWords = try? DesktopStateEngine.recognizeText(
                       frame.pixelBuffer, in: liveContext, level: .fast, screenRect: frame.screenRect
                   ) {
                    let safeWords = ocrWords.filter { word in
                        !scan.masked.contains(where: { $0.intersects(word.frame) })
                    }
                    if let ocrHit = bestOCRMatch(label: label, among: safeWords, intent: .wait) {
                        if let fallbackCapture { await fallbackCapture.stream.stop() }
                        let ms = Int(MachClock.elapsedMs(since: start).rounded())
                        return ToolResult(
                            ok: true,
                            summary: "Found \"\(label)\" on screen via OCR in \(ms) ms",
                            data: nil, groundedPoint: ocrHit.object.activationPoint
                        )
                    }
                }

                if MachClock.nowNanos() >= deadline { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            if let fallbackCapture { await fallbackCapture.stream.stop() }
        } catch {
            if let fallbackCapture { await fallbackCapture.stream.stop() }
            throw error
        }

        return ToolResult(
            ok: false,
            summary: "Timed out waiting for \"\(label)\" after \(clamped) ms.",
            data: nil, groundedPoint: nil
        )
    }

    // MARK: - Fast Single-Shot Probe (used by AdaptiveRouter)

    package static func probe(
        label: String,
        intent: TargetIntent,
        context: DesktopContext,
        frame: CapturedFrame?,
        holoMode: GroundingMode = .defaultMode,
        allowHolo: Bool = false
    ) async throws -> ProbeMatch? {
        try Task.checkCancellation()
        let scan = scanAX(in: context, includeMenus: intent == .click || intent == .select, budgetMs: 45)
        if let hit = bestAXMatch(label: label, intent: intent, scan: scan, context: context) {
            return ProbeMatch(point: hit.point, frame: hit.frame, role: hit.role, score: hit.score, tier: .ax)
        }
        if let frame {
            let box = FrameBox(frame: frame)
            if let ocrWords = try? DesktopStateEngine.recognizeText(
                box.frame.pixelBuffer, in: context, level: .fast, screenRect: box.frame.screenRect
            ) {
                let safeWords = ocrWords.filter { word in
                    !scan.masked.contains(where: { $0.intersects(word.frame) })
                }
                if let ocrHit = resolveOCRTarget(
                    label: label, intent: intent, ocrWords: safeWords,
                    scan: scan, context: context, allowOffsetFallback: !allowHolo
                ) {
                    return ProbeMatch(point: ocrHit.point, frame: ocrHit.frame, role: ocrHit.role, score: ocrHit.score, tier: .ocr)
                }
            }
            if allowHolo, intent != .wait {
                if let holoHit = try await resolveHoloTarget(
                    label: label, intent: intent, frameBox: box,
                    context: context, masked: scan.masked, holoMode: holoMode
                ) {
                    return ProbeMatch(point: holoHit.point, frame: holoHit.frame, role: holoHit.role, score: holoHit.score, tier: .holo)
                }
            }
        }
        return nil
    }

    // MARK: - Core 3-Tier Adaptive Polling Resolver

    private static func resolveTarget(
        label: String,
        intent: TargetIntent,
        initialContext: DesktopContext,
        stream: ScreenCapturePipeline?,
        input: NativeInputController,
        lease: InputLease,
        holoMode: GroundingMode,
        timeoutMs: Int = 1400
    ) async throws -> ResolvedTarget? {
        let start = MachClock.nowNanos()
        let effectiveTimeout = max(100, min(5000, timeoutMs))
        let deadline = start &+ UInt64(effectiveTimeout) * 1_000_000
        var fallbackCapture: SemanticCapture?
        var triedHolo = false
        var tick = 0
        var deferredFillOCR: ResolvedTarget?

        do {
            while true {
                try Task.checkCancellation()
                guard !input.aborted, input.valid(lease) else { throw InputRevoked() }

                let liveContext = (try? DesktopStateEngine.frontmost()) ?? initialContext
                guard liveContext.windowID != kCGNullWindowID || !liveContext.frame.isEmpty else {
                    if MachClock.nowNanos() >= deadline { break }
                    try await Task.sleep(for: .milliseconds(45))
                    tick += 1
                    continue
                }

                // Tier 0 — Live AX Tree Match (~3–15 ms)
                let scan = scanAX(in: liveContext, includeMenus: intent == .click || intent == .select, budgetMs: 45)
                if let axHit = bestAXMatch(label: label, intent: intent, scan: scan, context: liveContext) {
                    if let fallbackCapture { await fallbackCapture.stream.stop() }
                    return axHit
                }

                // Tier 1 — Fast Apple Vision OCR Match (~25–45 ms)
                let frame = try await acquireFrame(for: liveContext, stream: stream, fallback: &fallbackCapture)
                if let frame,
                   let ocrWords = try? DesktopStateEngine.recognizeText(
                       frame.pixelBuffer, in: liveContext, level: .fast, screenRect: frame.screenRect
                   ) {
                    let safeWords = ocrWords.filter { word in
                        !scan.masked.contains(where: { $0.intersects(word.frame) })
                    }
                    if let ocrHit = resolveOCRTarget(
                        label: label, intent: intent, ocrWords: safeWords,
                        scan: scan, context: liveContext, allowOffsetFallback: false
                    ) {
                        if let fallbackCapture { await fallbackCapture.stream.stop() }
                        return ocrHit
                    }
                    if intent == .fill, deferredFillOCR == nil {
                        deferredFillOCR = resolveOCRTarget(
                            label: label, intent: .fill, ocrWords: safeWords,
                            scan: scan, context: liveContext, allowOffsetFallback: true
                        )
                    }
                }

                // Tier 2 — Warm Local Holo MLX Grounding (~130–220 ms)
                let elapsed = MachClock.elapsedMs(since: start)
                if !triedHolo, intent != .wait, let frame,
                   (tick >= 2 || elapsed >= 90 || effectiveTimeout <= 250 || deferredFillOCR != nil) {
                    triedHolo = true
                    let box = FrameBox(frame: frame)
                    if let holoHit = try await resolveHoloTarget(
                        label: label, intent: intent, frameBox: box,
                        context: liveContext, masked: scan.masked, holoMode: holoMode
                    ) {
                        if let fallbackCapture { await fallbackCapture.stream.stop() }
                        return holoHit
                    }
                    if let deferredFillOCR {
                        if let fallbackCapture { await fallbackCapture.stream.stop() }
                        return deferredFillOCR
                    }
                }

                if MachClock.nowNanos() >= deadline { break }
                try await Task.sleep(for: .milliseconds(45))
                tick += 1
            }

            if let fallbackCapture { await fallbackCapture.stream.stop() }
            return deferredFillOCR
        } catch {
            if let fallbackCapture { await fallbackCapture.stream.stop() }
            throw error
        }
    }

    // MARK: - Tier 0: Live AX Discovery & Matching

    private static func scanAX(in context: DesktopContext, includeMenus: Bool, budgetMs: Double = 45) -> AXScan {
        var scan = AXScan()
        guard AXIsProcessTrusted() else { return scan }

        let focus = UniversalAppObserver.focus(in: context)
        scan.secureFocus = focus.secure
        if let node = focus.node, node.secure {
            scan.masked.append(node.item.frame)
        }

        if includeMenus {
            collectOpenMenuItems(in: context, into: &scan)
        }

        guard let window = DesktopStateEngine.focusedWindow(context.appPID) else { return scan }
        let start = MachClock.nowNanos()
        var queue = [window]
        var seen = Set<AXUIElement>()
        var index = 0
        let maxNodes = 1500

        while index < queue.count, MachClock.elapsedMs(since: start) < budgetMs {
            if Task.isCancelled { break }
            let ref = queue[index]
            index += 1
            guard seen.insert(ref).inserted,
                  let fields = DesktopStateEngine.read(ref, scanKeys, timeout: 0.04),
                  fields[8] as? Bool != true,
                  let role = fields[2] as? String else { continue }

            let subrole = fields[7] as? String
            let isSecure = subrole == kAXSecureTextFieldSubrole
                || role == kAXSecureTextFieldSubrole
                || fields[9] as? Bool == true
            if isSecure {
                if let frame = DesktopStateEngine.frame(fields) { scan.masked.append(frame) }
                continue
            }

            if queue.count < maxNodes {
                let children: [AXUIElement]
                if let visible = fields[10] as? [AXUIElement], !visible.isEmpty {
                    children = visible
                } else {
                    children = (fields[11] as? [AXUIElement]) ?? []
                }
                if !children.isEmpty {
                    queue.append(contentsOf: children.prefix(maxNodes - queue.count))
                }
            }

            guard scanRoles.contains(role), role != kAXMenuItemRole,
                  let rect = DesktopStateEngine.frame(fields),
                  rect.width >= 2, rect.height >= 2,
                  context.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) else { continue }

            let enabled = fields[3] as? Bool != false
            guard enabled else { continue }

            var labels = fields[4...6]
                .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            // In Safari/Chrome/AppKit, `<label>` / `AXStaticText` and `<select>` often expose text in `AXValue`.
            if role == kAXStaticTextRole || role == "AXHeading" || role == kAXPopUpButtonRole || role == kAXComboBoxRole {
                if let val = DesktopStateEngine.read(ref, [kAXValueAttribute], timeout: 0.03)?.first as? String {
                    let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, !labels.contains(trimmed) {
                        labels.append(trimmed)
                    }
                }
            }

            // Keep unlabeled input/select/checkbox controls so adjacent-label resolution can bind to them.
            let effectiveRole = (role == kAXTextFieldRole && subrole == kAXSearchFieldSubrole) ? kAXSearchFieldSubrole : role
            if labels.isEmpty && !inputRoles.contains(effectiveRole) && !selectRoles.contains(effectiveRole) && !toggleRoles.contains(effectiveRole) {
                continue
            }

            scan.candidates.append(AXCandidate(
                handle: ref,
                role: effectiveRole,
                label: labels.first ?? "",
                alternateLabels: Array(labels.dropFirst()),
                frame: rect,
                enabled: enabled,
                isMenu: false
            ))
        }

        return scan
    }

    private static func collectOpenMenuItems(in context: DesktopContext, into scan: inout AXScan) {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [NSDictionary] ?? []
        var menus: [AXUIElement] = []
        let app = AXUIElementCreateApplication(context.appPID)
        AXUIElementSetMessagingTimeout(app, 0.04)

        for window in windows {
            guard window[kCGWindowOwnerPID] as? pid_t == context.appPID,
                  let level = window[kCGWindowLayer] as? Int, level >= NSWindow.Level.popUpMenu.rawValue,
                  let dict = window[kCGWindowBounds] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict), !bounds.isEmpty else { continue }
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(app, Float(bounds.midX), Float(bounds.midY), &hit) == .success else { continue }
            var current = hit
            for _ in 0..<4 {
                guard let node = current,
                      let fields = DesktopStateEngine.read(node, [kAXRoleAttribute, kAXParentAttribute], timeout: 0.03) else { break }
                if fields[0] as? String == kAXMenuRole {
                    menus.append(node)
                    break
                }
                guard CFGetTypeID(fields[1]) == AXUIElementGetTypeID() else { break }
                current = (fields[1] as! AXUIElement)
            }
        }

        var seen = Set<AXUIElement>()
        let itemKeys = [
            kAXPositionAttribute, kAXSizeAttribute, kAXRoleAttribute,
            kAXEnabledAttribute, kAXTitleAttribute, kAXDescriptionAttribute
        ]
        for menu in menus.prefix(6) where seen.insert(menu).inserted {
            guard let fields = DesktopStateEngine.read(menu, [kAXVisibleChildrenAttribute, kAXChildrenAttribute], timeout: 0.04) else { continue }
            let children: [AXUIElement]
            if let vis = fields[0] as? [AXUIElement], !vis.isEmpty { children = vis }
            else if let all = fields[1] as? [AXUIElement] { children = all }
            else { continue }

            for ref in children.prefix(80) where seen.insert(ref).inserted {
                guard let vals = DesktopStateEngine.read(ref, itemKeys, timeout: 0.03),
                      let role = vals[2] as? String, role == kAXMenuItemRole,
                      vals[3] as? Bool != false,
                      let rect = DesktopStateEngine.frame(vals) else { continue }
                let labels = vals[4...5]
                    .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                guard let first = labels.first else { continue }
                scan.candidates.append(AXCandidate(
                    handle: ref,
                    role: role,
                    label: first,
                    alternateLabels: Array(labels.dropFirst()),
                    frame: rect,
                    enabled: true,
                    isMenu: true
                ))
            }
        }
    }

    private static func bestAXMatch(
        label: String,
        intent: TargetIntent,
        scan: AXScan,
        context: DesktopContext
    ) -> ResolvedTarget? {
        var best: (candidate: AXCandidate, score: Int)?
        for candidate in scan.candidates {
            guard !candidate.label.isEmpty || !candidate.alternateLabels.isEmpty else { continue }
            let s = score(
                label: label,
                candidate: candidate.label,
                alternateLabels: candidate.alternateLabels,
                role: candidate.role,
                intent: intent
            )
            guard s >= 40 else { continue }
            if best == nil || s > best!.score {
                best = (candidate, s)
            }
        }
        guard let hit = best else { return nil }

        // Adjacent control resolution when the label itself is an `AXStaticText` / `AXHeading`
        if hit.candidate.role == kAXStaticTextRole || hit.candidate.role == "AXHeading" {
            switch intent {
            case .fill:
                if let field = findAdjacentControl(near: hit.candidate.frame, roles: inputRoles, among: scan.candidates) {
                    return ResolvedTarget(
                        point: field.center, frame: field.frame, role: field.role,
                        score: hit.score + 20, tier: .ax, context: context,
                        handle: field.handle, isMenu: false
                    )
                }
                // Never type blindly into plain static text if no adjacent input exists; escalate to OCR/Holo.
                return nil
            case .select:
                if let selector = findAdjacentControl(near: hit.candidate.frame, roles: selectRoles, among: scan.candidates) {
                    return ResolvedTarget(
                        point: selector.center, frame: selector.frame, role: selector.role,
                        score: hit.score + 20, tier: .ax, context: context,
                        handle: selector.handle, isMenu: false
                    )
                }
            case .click:
                if let toggle = findAdjacentToggle(near: hit.candidate.frame, among: scan.candidates) {
                    return ResolvedTarget(
                        point: toggle.center, frame: toggle.frame, role: toggle.role,
                        score: hit.score + 15, tier: .ax, context: context,
                        handle: toggle.handle, isMenu: false
                    )
                }
            case .wait:
                break
            }
        }

        // For `.fill`, avoid clicking an unrelated button if an input field also matched.
        if intent == .fill, !inputRoles.contains(hit.candidate.role) {
            if let field = findAdjacentControl(near: hit.candidate.frame, roles: inputRoles, among: scan.candidates) {
                return ResolvedTarget(
                    point: field.center, frame: field.frame, role: field.role,
                    score: hit.score, tier: .ax, context: context,
                    handle: field.handle, isMenu: false
                )
            }
            return nil
        }

        return ResolvedTarget(
            point: hit.candidate.center,
            frame: hit.candidate.frame,
            role: hit.candidate.role,
            score: hit.score,
            tier: .ax,
            context: context,
            handle: hit.candidate.handle,
            isMenu: hit.candidate.isMenu
        )
    }

    private static func findAdjacentControl(
        near anchor: CGRect,
        roles: Set<String>,
        among candidates: [AXCandidate]
    ) -> AXCandidate? {
        var best: (candidate: AXCandidate, distance: CGFloat)?
        for candidate in candidates where roles.contains(candidate.role) && !candidate.isMenu {
            let f = candidate.frame
            // Case 1: To the right of the label (within 260 px, aligned vertically)
            let dxRight = f.minX - anchor.maxX
            let dyCenter = abs(f.midY - anchor.midY)
            if dxRight >= -16, dxRight <= 260, dyCenter <= max(28, f.height * 0.75) {
                let dist = max(0, dxRight) + dyCenter * 1.5
                if best == nil || dist < best!.distance {
                    best = (candidate, dist)
                }
                continue
            }
            // Case 2: Directly below the label (within 80 px, aligned horizontally)
            let dyBelow = f.minY - anchor.maxY
            let horizontalAligned = abs(f.minX - anchor.minX) <= 120
                || (f.minX <= anchor.maxX + 40 && f.maxX >= anchor.minX - 40)
            if dyBelow >= -8, dyBelow <= 80, horizontalAligned {
                let dist = max(0, dyBelow) * 1.2 + abs(f.minX - anchor.minX) * 0.5
                if best == nil || dist < best!.distance {
                    best = (candidate, dist)
                }
            }
        }
        return best?.candidate
    }

    private static func findAdjacentToggle(
        near anchor: CGRect,
        among candidates: [AXCandidate]
    ) -> AXCandidate? {
        var best: (candidate: AXCandidate, distance: CGFloat)?
        for candidate in candidates where toggleRoles.contains(candidate.role) && !candidate.isMenu {
            let f = candidate.frame
            if f.intersects(anchor) {
                return candidate
            }
            let dy = abs(f.midY - anchor.midY)
            guard dy <= max(20, anchor.height * 0.8) else { continue }
            let leftGap = anchor.minX - f.maxX
            let rightGap = f.minX - anchor.maxX
            if (leftGap >= -8 && leftGap <= 40) || (rightGap >= -8 && rightGap <= 40) {
                let dist = min(abs(leftGap), abs(rightGap)) + dy
                if best == nil || dist < best!.distance {
                    best = (candidate, dist)
                }
            }
        }
        return best?.candidate
    }

    private static func bestMenuMatch(option: String, among candidates: [AXCandidate]) -> AXCandidate? {
        var best: (candidate: AXCandidate, score: Int)?
        for candidate in candidates where candidate.isMenu {
            let s = score(
                label: option, candidate: candidate.label,
                alternateLabels: candidate.alternateLabels,
                role: candidate.role, intent: .click
            )
            guard s >= 45 else { continue }
            if best == nil || s > best!.score { best = (candidate, s) }
        }
        return best?.candidate
    }

    private static func bestDropdownOptionAX(
        option: String,
        among candidates: [AXCandidate],
        excludingFrame: CGRect
    ) -> AXCandidate? {
        var best: (candidate: AXCandidate, score: Int)?
        for candidate in candidates where !candidate.isMenu && !sameRect(candidate.frame, excludingFrame, tolerance: 6) {
            let s = score(
                label: option, candidate: candidate.label,
                alternateLabels: candidate.alternateLabels,
                role: candidate.role, intent: .click
            )
            guard s >= 45 else { continue }
            if best == nil || s > best!.score { best = (candidate, s) }
        }
        return best?.candidate
    }

    // MARK: - Tier 1: Fast Apple Vision OCR Matching

    private static func bestOCRMatch(
        label: String,
        among words: [TrackedObject],
        intent: TargetIntent
    ) -> (object: TrackedObject, score: Int)? {
        var best: (object: TrackedObject, score: Int)?
        for word in words {
            let s = score(label: label, candidate: word.text, role: "OCR", intent: intent)
            guard s >= 45 else { continue }
            if best == nil || s > best!.score || (s == best!.score && word.confidence > best!.object.confidence) {
                best = (word, s)
            }
        }
        return best
    }

    private static func resolveOCRTarget(
        label: String,
        intent: TargetIntent,
        ocrWords: [TrackedObject],
        scan: AXScan,
        context: DesktopContext,
        allowOffsetFallback: Bool
    ) -> ResolvedTarget? {
        guard let hit = bestOCRMatch(label: label, among: ocrWords, intent: intent) else { return nil }
        let rect = hit.object.frame

        switch intent {
        case .fill:
            if let field = findAdjacentControl(near: rect, roles: inputRoles, among: scan.candidates) {
                return ResolvedTarget(
                    point: field.center, frame: field.frame, role: field.role,
                    score: hit.score + 20, tier: .ocr, context: context,
                    handle: field.handle, isMenu: false
                )
            }
            guard allowOffsetFallback else { return nil }
            let below = CGPoint(x: rect.minX + min(max(rect.width * 0.5, 24), 100), y: rect.maxY + 22)
            let right = CGPoint(x: rect.maxX + 60, y: rect.midY)
            let pt = context.frame.contains(below) ? below : clampedPoint(right, in: context.frame)
            return ResolvedTarget(
                point: pt, frame: rect, role: "OCR",
                score: hit.score, tier: .ocr, context: context,
                handle: nil, isMenu: false
            )
        case .select:
            if let selector = findAdjacentControl(near: rect, roles: selectRoles, among: scan.candidates) {
                return ResolvedTarget(
                    point: selector.center, frame: selector.frame, role: selector.role,
                    score: hit.score + 20, tier: .ocr, context: context,
                    handle: selector.handle, isMenu: false
                )
            }
            return ResolvedTarget(
                point: hit.object.activationPoint, frame: rect, role: "OCR",
                score: hit.score, tier: .ocr, context: context,
                handle: nil, isMenu: false
            )
        case .click:
            if let toggle = findAdjacentToggle(near: rect, among: scan.candidates) {
                return ResolvedTarget(
                    point: toggle.center, frame: toggle.frame, role: toggle.role,
                    score: hit.score + 15, tier: .ocr, context: context,
                    handle: toggle.handle, isMenu: false
                )
            }
            return ResolvedTarget(
                point: hit.object.activationPoint, frame: rect, role: "OCR",
                score: hit.score, tier: .ocr, context: context,
                handle: nil, isMenu: false
            )
        case .wait:
            return ResolvedTarget(
                point: hit.object.activationPoint, frame: rect, role: "OCR",
                score: hit.score, tier: .ocr, context: context,
                handle: nil, isMenu: false
            )
        }
    }

    // MARK: - Tier 2: Warm Local Holo MLX Grounding

    private static func resolveHoloTarget(
        label: String,
        intent: TargetIntent,
        frameBox: FrameBox,
        context: DesktopContext,
        masked: [CGRect],
        holoMode: GroundingMode
    ) async throws -> ResolvedTarget? {
        let client = LocalGroundingClient(localOnly: true)
        guard await client.health() else { return nil }
        try Task.checkCancellation()
        let prompt: String
        switch intent {
        case .click, .wait: prompt = "Click \(label)"
        case .fill: prompt = "Click the text input field labeled \(label)"
        case .select: prompt = "Click the dropdown selector labeled \(label)"
        }
        guard let result = try? await client.ground(prompt: prompt, frame: frameBox.frame, mode: holoMode) else {
            return nil
        }
        try Task.checkCancellation()
        let pt = frameBox.frame.screenPoint(result.pixelPoint)
        guard context.frame.contains(pt), !masked.contains(where: { $0.contains(pt) }) else { return nil }
        let box = CGRect(x: pt.x - 16, y: pt.y - 12, width: 32, height: 24)
        return ResolvedTarget(
            point: pt, frame: box, role: "Grounded",
            score: 80, tier: .holo, context: context,
            handle: nil, isMenu: false
        )
    }

    // MARK: - Capture & Input Helpers

    private static func acquireFrame(
        for context: DesktopContext,
        stream: ScreenCapturePipeline?,
        fallback: inout SemanticCapture?
    ) async throws -> CapturedFrame? {
        if let latest = stream?.latest,
           latest.windowID == context.windowID,
           latest.screenFrame == context.frame {
            return latest
        }
        if let existing = fallback {
            if let latest = existing.stream.latest,
               latest.windowID == context.windowID,
               latest.screenFrame == context.frame {
                return latest
            }
            await existing.stream.stop()
            fallback = nil
        }
        guard context.windowID != kCGNullWindowID else { return nil }
        if let opened = try? await SemanticCapture.open(context) {
            fallback = opened
            return opened.frame
        }
        return nil
    }

    private static func readAXToggleValue(_ handle: AXUIElement) -> String? {
        guard let raw = DesktopStateEngine.read(handle, [kAXValueAttribute], timeout: 0.05)?.first else { return nil }
        if let num = raw as? NSNumber { return num.stringValue }
        if let str = raw as? String { return str }
        return nil
    }

    private static func readExistingTextValue(handle: AXUIElement?, focusNode: UniversalAppObserver.Node?) -> String? {
        if let val = focusNode?.value { return val }
        guard let handle,
              let raw = DesktopStateEngine.read(handle, [kAXValueAttribute], timeout: 0.04)?.first as? String else {
            return nil
        }
        return raw
    }

    /// Type decoded text safely even when it contains `\n` or `\t` (which `NativeInputController.typeText` rejects).
    private static func typeDecodedText(
        _ decoded: String,
        input: NativeInputController,
        lease: InputLease,
        pid: pid_t,
        windowID: CGWindowID?
    ) async throws {
        var chunk = ""
        func flushChunk() throws {
            guard !chunk.isEmpty else { return }
            try input.typeText(chunk, expectedPID: pid, expectedWindowID: windowID)
            chunk = ""
        }
        for ch in decoded {
            try Task.checkCancellation()
            guard !input.aborted, input.valid(lease) else { throw InputRevoked() }
            if ch == "\n" {
                try flushChunk()
                try input.shortcut("RETURN", expectedPID: pid, expectedWindowID: windowID)
                try await Task.sleep(for: .milliseconds(15))
            } else if ch == "\r" {
                continue
            } else if ch == "\t" {
                try flushChunk()
                try input.shortcut("TAB", expectedPID: pid, expectedWindowID: windowID)
                try await Task.sleep(for: .milliseconds(15))
            } else {
                chunk.append(ch)
            }
        }
        try flushChunk()
    }

    private static func clampedPoint(_ point: CGPoint, in frame: CGRect) -> CGPoint {
        guard !frame.isEmpty else { return point }
        let x = min(max(point.x, frame.minX + 1), frame.maxX - 1)
        let y = min(max(point.y, frame.minY + 1), frame.maxY - 1)
        return CGPoint(x: x, y: y)
    }

    private static func sameRect(_ a: CGRect, _ b: CGRect, tolerance: CGFloat) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance &&
        abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }
}
