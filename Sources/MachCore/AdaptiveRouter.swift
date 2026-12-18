import AppKit
import Foundation
import MachShared
import Metal

public enum RouteTier: String, Sendable {
    case shortcut, experience, tracked, accessibility, ocr, holo, cloud, unresolved

    var dashboardID: String? {
        switch self {
        case .shortcut: return "shortcut"
        case .experience: return "known-pos"
        case .tracked: return "known-ui"
        case .accessibility: return "ax-resolve"
        case .ocr: return "ocr-assist"
        case .holo: return "local-ai"
        case .cloud, .unresolved: return nil
        }
    }
}

/// All resolved click coordinates are global top-left Quartz screen points.
/// Confidence is a routing heuristic, not a calibrated probability.
public struct RouteDecision: Sendable {
    public let tier: RouteTier
    public let action: DesktopAction
    /// Resolved overlay/teaching annotations when a visual teaching request maps to
    /// one or more on-screen highlights, circles, arrows, or callout cards.
    public let annotations: [DesktopAction]
    public let latencyMs: Double
    public let confidence: Double
    public let resolvedLocally: Bool
    public let detail: String
    public let localResolutionPct: Double
    public let experienceHits: Int
    /// Original (uncached) route time divided by this verified lookup's time.
    public let experienceSpeedup: Double?
    public let ttftMs: Double?
    public let totalMs: Double?
    public let firstActionMs: Double?
    public let elementID: Int?
    public let holoMode: GroundingMode?
    public let coarseMs: Double?
    public let fineMs: Double?
    fileprivate let observation: UUID
    fileprivate let context: DesktopContext?
    fileprivate let object: TrackedObject?
    var targetRole: String? { object?.role }
    package var targetFrame: CGRect? { object?.frame }
    // Never project a free-form prompt or typed value into the overlay.
    package var targetLabel: String? {
        guard let object, ["AXButton", "AXLink", "AXMenuItem", "AXCheckBox", "OCR"].contains(object.role),
              !object.text.isEmpty, !object.text.contains(where: { $0.isNewline }) else { return nil }
        return String(object.text.prefix(48))
    }
    fileprivate let experience: ExperienceCache.Entry?
    fileprivate let visualHash: String?
}

private extension TrackedObject {
    // Fast Vision can report 0.5 for clear, correctly spelled text. An
    // unambiguous whole-label match provides evidence beyond OCR alone.
    var routingConfidence: Double {
        if role == "OCR", text.count >= 3 {
            return 0.5 + 0.5 * Double(confidence)
        }
        if role == "Grounded" { return min(0.8, Double(confidence)) }
        return Double(confidence)
    }
}

private struct Proposal {
    let tier: RouteTier
    let action: DesktopAction
    let confidence: Double
    let detail: String
    var context: DesktopContext?
    var object: TrackedObject?
    var ttftMs: Double?
    var totalMs: Double?
    var firstActionMs: Double?
    var elementID: Int?
    var remoteGrounding = false
    var experience: ExperienceCache.Entry?
    var visualHash: String?
    var grounding: GroundingResult?
    var annotations: [DesktopAction] = []

    static func point(_ point: CGPoint) -> DesktopAction {
        .click(Int(point.x.rounded()), Int(point.y.rounded()))
    }

    static func target(_ item: TrackedObject, tier: RouteTier, context: DesktopContext) -> Self {
        Proposal(tier: tier, action: point(item.activationPoint), confidence: item.routingConfidence,
                 detail: "Matched \(item.role)", context: context, object: item)
    }

    static func unresolved(_ detail: String) -> Self {
        Proposal(tier: .unresolved, action: .done, confidence: 0, detail: detail)
    }
}

/// Screen capture retains an immutable surface for the frame's lifetime.
/// Only the two image readers below may share it outside the router actor.
private struct FrameRead: @unchecked Sendable {
    let frame: CapturedFrame
}

/// One router per interaction session. Each decision represents exactly one
/// action. After execution the next command starts from a new observation.
public actor AdaptiveRouter {
    private let state: PersistentDesktopState
    private var cache: ExperienceCache
    private var preview: VisualPreview?
    public private(set) var experienceHits = 0
    private var follow: GroundFollow?
    // A goal reopens capture after each step. Keep the small Metal reference
    // across observations rather than tying it to a long-running SCStream.
    private var trackedGoal: (key: ExperienceCache.Key, match: (CapturedFrame) throws -> GroundedMatch?)?
    private var cachedPerceptionEngine: (registryID: UInt64, engine: AnyObject)?
    private var previousAction: String?
    private var currentID: UUID?
    private var appBundles: Task<[String: URL], Never>? = Task.detached(priority: .userInitiated) {
        await AdaptiveRouter.indexBundles()
    }
    private var runningApps = AdaptiveRouter.runningAppNames()
    private var requests = 0
    private var local = 0
    private let reporting = DispatchQueue(label: "mach.route.telemetry", qos: .utility)

    public init(state: PersistentDesktopState = PersistentDesktopState(),
                experienceCache: ExperienceCache = ExperienceCache()) {
        self.state = state
        self.cache = experienceCache
    }

    deinit {
        appBundles?.cancel()
        if let follow { Task { await follow.stop() } }
    }

    public var localResolutionPct: Double {
        requests == 0 ? 0 : Double(local) * 100 / Double(requests)
    }

    package func resetMemory() async throws {
        currentID = nil
        previousAction = nil
        requests = 0
        local = 0
        experienceHits = 0
        try cache.clear()
        await close()
    }

    public func close() async {
        currentID = nil
        appBundles?.cancel()
        appBundles = nil
        runningApps.removeAll()
        trackedGoal = nil
        cachedPerceptionEngine = nil
        let old = follow
        follow = nil
        preview = nil
        state.invalidate()
        await old?.stop()
        do { try cache.flush() }
        catch {
            FileHandle.standardError.write(Data("Could not save experience cache: \(error.localizedDescription)\n".utf8))
        }
        await withCheckedContinuation { continuation in
            reporting.async { continuation.resume() }
        }
    }

    private static let shortcuts: [String: String] = [
        "save": "CMD+S", "copy": "CMD+C", "paste": "CMD+V", "undo": "CMD+Z",
        "redo": "CMD+SHIFT+Z", "select all": "CMD+A", "find": "CMD+F", "new tab": "CMD+T",
        "close": "CMD+W", "close tab": "CMD+W", "print": "CMD+P", "spotlight": "CMD+SPACE",
        "new window": "CMD+N", "new document": "CMD+N", "refresh": "CMD+R", "reload": "CMD+R",
        "reload page": "CMD+R", "refresh page": "CMD+R", "address bar": "CMD+L", "url bar": "CMD+L",
        "zoom in": "CMD+=", "zoom out": "CMD+-", "actual size": "CMD+0", "reset zoom": "CMD+0",
        "screenshot": "CMD+SHIFT+4", "take a screenshot": "CMD+SHIFT+4", "minimize": "CMD+M",
        "minimise": "CMD+M", "next tab": "CTRL+TAB", "previous tab": "CTRL+SHIFT+TAB",
        "back": "CMD+[", "go back": "CMD+[", "forward": "CMD+]", "go forward": "CMD+]",
        "page down": "PAGEDOWN", "page up": "PAGEUP",
        // No horizontal wheel action exists; arrow keys scroll focused scroll views.
        "scroll left": "LEFT", "scroll right": "RIGHT"
    ]

    /// Quitting discards unsaved state in some apps. Never resolve it to an
    /// instant chord; it must be confirmed through the planner instead.
    nonisolated static func isQuit(_ prompt: String) -> Bool {
        let text = prompt.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        return ["quit", "quit app", "quit the app", "quit application", "quit this app"].contains(text)
    }

    /// Prompts that ask to show a target rather than act on it.
    /// Overlay commands (`highlight`, `circle`, `draw`, `point out`, `annotate`) never click.
    private static let visualVerbs = ["point to ", "point at ", "point out ", "where is ", "where's ",
                                      "find the ", "find button ", "show me ", "locate ", "explain "]

    private static let overlayVerbs = [
        "highlight ", "circle ", "annotate ", "point out ",
        "draw a circle around ", "draw a circle on ", "draw a circle ",
        "draw an arrow to ", "draw an arrow at ", "draw an arrow ",
        "draw a box around ", "draw around ", "draw "
    ]

    nonisolated static func isClearOverlayRequest(_ prompt: String) -> Bool {
        let text = prompt.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        return ["clear overlay", "clear overlays", "clear annotations",
                "hide overlay", "hide overlays", "remove annotations"].contains(text)
    }

    nonisolated static func isOverlayRequest(_ prompt: String) -> Bool {
        let text = prompt.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return isClearOverlayRequest(text) || overlayVerbs.contains(where: text.hasPrefix)
    }

    nonisolated static func visualTarget(_ prompt: String) -> Bool {
        let text = prompt.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return visualVerbs.contains(where: text.hasPrefix) ||
            (text.hasPrefix("find ") && (text.hasSuffix(" button") || text.hasSuffix(" icon") || text.hasSuffix(" link")))
    }

    public nonisolated static func isTeachingRequest(_ prompt: String) -> Bool {
        isOverlayRequest(prompt) || visualTarget(prompt)
    }

    @available(macOS 26.0, *)
    private func perceptionEngine(for device: MTLDevice) throws -> MetalPerceptionEngine {
        if let cached = cachedPerceptionEngine,
           cached.registryID == device.registryID,
           let engine = cached.engine as? MetalPerceptionEngine {
            engine.reset()
            return engine
        }
        let engine = try MetalPerceptionEngine(device: device)
        cachedPerceptionEngine = (device.registryID, engine)
        return engine
    }

    public nonisolated static func shortcut(for prompt: String) -> DesktopAction? {
        let text = prompt.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if text == "scroll up" { return .scroll(540) }
        if text == "scroll down" { return .scroll(-540) }
        if isQuit(text) { return nil }
        if let chord = shortcuts[text] { return .shortcut(chord) }
        let explicit = text.hasPrefix("press ")
        let chord = explicit ? String(text.dropFirst(6)) : text
        if (explicit || chord.contains("+")) && NativeInputController.isValidShortcut(chord) {
            return .shortcut(chord.uppercased())
        }
        return nil
    }

    /// Detect direct single-intent reflex commands (e.g. `"click Save Draft"`,
    /// `"press Reply"`, `"type Hello into Search"`, `"fill Name with Ashton"`)
    /// so single-step prompts can resolve locally via AX/OCR/Holo without a cloud round-trip.
    public nonisolated static func localReflex(for prompt: String) -> HybridCommand? {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isNewline),
              !isQuit(trimmed), !isOverlayRequest(trimmed), !visualTarget(trimmed),
              shortcut(for: trimmed) == nil else { return nil }

        let lower = trimmed.lowercased()
        if containsCompoundConnectorOutsideQuotes(lower) { return nil }

        func stripQuotes(_ raw: String) -> String {
            var s = raw.trimmingCharacters(in: .whitespaces)
            if s.count >= 2,
               let first = s.first, let last = s.last,
               (first == "\"" && last == "\"") || (first == "'" && last == "'") || (first == "“" && last == "”") {
                let inner = String(s.dropFirst().dropLast())
                if !inner.contains(last) { s = inner }
            }
            return s.trimmingCharacters(in: .whitespaces)
        }

        func cleanTarget(_ raw: String, suffixes: [String]) -> String {
            var s = stripQuotes(raw)
            if s.lowercased().hasPrefix("the ") { s = String(s.dropFirst(4)).trimmingCharacters(in: .whitespaces) }
            for suffix in suffixes {
                if s.lowercased().hasSuffix(suffix) {
                    s = String(s.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                    break
                }
            }
            return stripQuotes(s)
        }

        let fieldSuffixes = [" text field", " input field", " search box", " search field", " text box", " field", " box", " input", " dropdown", " menu"]
        let clickSuffixes = [" button", " link", " checkbox", " tab", " menu item", " icon"]

        // 1. "type <text> into/in <label>" or "enter <text> into/in <label>"
        for prefix in ["type ", "enter "] {
            if lower.hasPrefix(prefix) {
                let body = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                if let (textPart, labelPart) = splitLastOutsideQuotes(body, separators: [" into ", " in "]) {
                    let text = stripQuotes(textPart)
                    let label = cleanTarget(labelPart, suffixes: fieldSuffixes)
                    if !text.isEmpty && !label.isEmpty {
                        return .fillLabel(label: label, text: text)
                    }
                }
                return nil
            }
        }

        // 2. "fill [in] <label> with <text>" or "set <label> to <text>"
        for (prefix, separators) in [
            ("fill in ", [" with ", " to "]),
            ("fill ", [" with ", " to "]),
            ("set ", [" to "])
        ] {
            if lower.hasPrefix(prefix) {
                let body = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                if let (labelPart, textPart) = splitFirstOutsideQuotes(body, separators: separators) {
                    let label = cleanTarget(labelPart, suffixes: fieldSuffixes)
                    let text = stripQuotes(textPart)
                    if !label.isEmpty && !text.isEmpty {
                        return .fillLabel(label: label, text: text)
                    }
                }
                return nil
            }
        }

        // 3. "select/choose <option> from/in <label>"
        for prefix in ["select ", "choose "] {
            if lower.hasPrefix(prefix) {
                let body = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                if let (optionPart, labelPart) = splitLastOutsideQuotes(body, separators: [" from ", " in "]) {
                    let option = stripQuotes(optionPart)
                    let label = cleanTarget(labelPart, suffixes: fieldSuffixes)
                    if !option.isEmpty && !label.isEmpty {
                        return .selectLabel(label: label, option: option)
                    }
                }
                return nil
            }
        }

        // 4. "wait for <label>"
        if lower.hasPrefix("wait for ") {
            let label = cleanTarget(String(trimmed.dropFirst(9)), suffixes: clickSuffixes)
            if !label.isEmpty { return .waitFor(label: label, timeoutMs: 1500) }
            return nil
        }

        // 5. Direct single-step click: "click [on] <label>", "press <label>", "tap <label>"
        for prefix in ["click on ", "click ", "press ", "tap "] {
            if lower.hasPrefix(prefix) {
                let label = cleanTarget(String(trimmed.dropFirst(prefix.count)), suffixes: clickSuffixes)
                if !label.isEmpty { return .clickLabel(label) }
                return nil
            }
        }

        return nil
    }

    private nonisolated static func containsCompoundConnectorOutsideQuotes(_ lower: String) -> Bool {
        let connectors = [" and then ", ", then ", " then ", " and ", " followed by ", " until ", " if ", " unless ", ";"]
        var quote: Character?
        var idx = lower.startIndex
        while idx < lower.endIndex {
            let ch = lower[idx]
            if let q = quote {
                if ch == q { quote = nil }
            } else {
                if ch == "\"" || ch == "“" { quote = ch == "“" ? "”" : ch }
                else if ch == "'", idx == lower.startIndex || lower[lower.index(before: idx)].isWhitespace { quote = ch }
                else {
                    let slice = lower[idx...]
                    if connectors.contains(where: { slice.hasPrefix($0) }) { return true }
                }
            }
            idx = lower.index(after: idx)
        }
        return false
    }

    private nonisolated static func splitFirstOutsideQuotes(_ text: String, separators: [String]) -> (String, String)? {
        let lower = text.lowercased()
        var quote: Character?
        var idx = text.startIndex
        var lowerIdx = lower.startIndex
        while idx < text.endIndex && lowerIdx < lower.endIndex {
            let ch = text[idx]
            if let q = quote {
                if ch == q { quote = nil }
            } else {
                if ch == "\"" || ch == "“" { quote = ch == "“" ? "”" : ch }
                else if ch == "'", idx == text.startIndex || text[text.index(before: idx)].isWhitespace { quote = ch }
                else {
                    for sep in separators where lower[lowerIdx...].hasPrefix(sep) {
                        let left = String(text[..<idx])
                        let after = text.index(idx, offsetBy: sep.count, limitedBy: text.endIndex) ?? text.endIndex
                        let right = String(text[after...])
                        return (left, right)
                    }
                }
            }
            idx = text.index(after: idx)
            lowerIdx = lower.index(after: lowerIdx)
        }
        return nil
    }

    private nonisolated static func splitLastOutsideQuotes(_ text: String, separators: [String]) -> (String, String)? {
        let lower = text.lowercased()
        var quote: Character?
        var idx = text.startIndex
        var lowerIdx = lower.startIndex
        var match: (String, String)?
        while idx < text.endIndex && lowerIdx < lower.endIndex {
            let ch = text[idx]
            if let q = quote {
                if ch == q { quote = nil }
            } else {
                if ch == "\"" || ch == "“" { quote = ch == "“" ? "”" : ch }
                else if ch == "'", idx == text.startIndex || text[text.index(before: idx)].isWhitespace { quote = ch }
                else {
                    for sep in separators where lower[lowerIdx...].hasPrefix(sep) {
                        let left = String(text[..<idx])
                        let after = text.index(idx, offsetBy: sep.count, limitedBy: text.endIndex) ?? text.endIndex
                        let right = String(text[after...])
                        match = (left, right)
                        break
                    }
                }
            }
            idx = text.index(after: idx)
            lowerIdx = lower.index(after: lowerIdx)
        }
        return match
    }

    /// Preserve literal labels first. Only strip natural-language decoration
    /// after a targeting verb, so "Close" and "Click Close" are distinct.
    private static func labels(for prompt: String) -> [String] {
        var label = prompt
        let visual = visualTarget(prompt) ? visualVerbs + ["find "] : []
        for prefix in ["click on ", "click ", "press ", "tap ", "select ", "choose ", "open "] + visual {
            if label.lowercased().hasPrefix(prefix) {
                label.removeFirst(prefix.count)
                break
            }
        }
        let quotes = CharacterSet(charactersIn: " \"'“”")
        var labels = [label.trimmingCharacters(in: quotes)]
        if label.lowercased().hasPrefix("the ") { label.removeFirst(4) }
        for suffix in [" button", " link", " text field", " field", " checkbox", " menu item", " tab", " icon"] {
            if label.lowercased().hasSuffix(suffix) {
                label.removeLast(suffix.count)
                break
            }
        }
        label = label.trimmingCharacters(in: quotes)
        if !label.isEmpty, label != labels.first { labels.append(label) }
        return labels
    }

    public func route(prompt: String, localOnly: Bool = false, thinking: Bool = false,
                      shareScreen: Bool = false, pushDashboard: Bool = false,
                      holoMode: GroundingMode = .defaultMode, pushPipeline: Bool = false,
                      customInstructions: String = "") async throws -> RouteDecision {
        try await decide(prompt: prompt, localOnly: localOnly, thinking: thinking, shareScreen: shareScreen,
                         pushDashboard: pushDashboard, holoMode: holoMode, pushPipeline: pushPipeline, turn: nil,
                         customInstructions: customInstructions)
    }

    // Build the directory index off the actor while taking the running-app
    // snapshot. Only open a bundle's metadata when its exact name is requested.
    private static func appNames(in root: URL) -> [String: Set<URL>] {
        var entries: [String: Set<URL>] = [:]
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.localizedNameKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [:] }
        for case let url as URL in files where url.pathExtension.lowercased() == "app" {
            if Task.isCancelled { return [:] }
            entries[url.deletingPathExtension().lastPathComponent.lowercased(), default: []].insert(url)
            if let localized = try? url.resourceValues(forKeys: [.localizedNameKey]).localizedName {
                entries[localized.lowercased(), default: []].insert(url)
            }
        }
        return entries
    }

    private static func indexBundles() async -> [String: URL] {
        let roots = FileManager.default.urls(for: .applicationDirectory,
                                             in: [.userDomainMask, .localDomainMask, .systemDomainMask])
        return await withTaskGroup(of: [String: Set<URL>].self) { group in
            for root in roots { group.addTask { appNames(in: root) } }
            var candidates: [String: Set<URL>] = [:]
            for await entries in group { candidates.merge(entries) { $0.union($1) } }
            return candidates.compactMapValues { $0.count == 1 ? $0.first : nil }
        }
    }

    private static func isRegularApp(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isApplicationKey, .isAliasFileKey, .isSymbolicLinkKey]),
              values.isApplication == true, values.isAliasFile == false, values.isSymbolicLink == false,
              let bundle = Bundle(url: url), let info = bundle.infoDictionary,
              info["CFBundlePackageType"] as? String == "APPL", bundle.executableURL != nil else { return false }
        return ["LSUIElement", "LSBackgroundOnly"].allSatisfy { key in
            (info[key] as? NSNumber)?.boolValue != true && (info[key] as? NSString)?.boolValue != true
        }
    }

    // Dispatch revalidates the chosen name through the native input controller.
    private static func runningAppNames() -> [String: Set<URL>] {
        var candidates: [String: Set<URL>] = [:]
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard !app.isTerminated, app.processIdentifier != getpid(), let url = app.bundleURL else { continue }
            for name in [app.localizedName, url.deletingPathExtension().lastPathComponent].compactMap({ $0 }) {
                candidates[name.lowercased(), default: []].insert(url)
            }
        }
        return candidates
    }

    private func applicationName(for input: String, id: UUID) async throws -> String? {
        let lower = input.lowercased()
        guard let prefix = ["open ", "launch ", "switch to "].first(where: lower.hasPrefix),
              !input.contains(where: \.isNewline),
              ![" and ", " then ", " followed by ", " until ", " if ", " unless ", ";", ","]
                .contains(where: lower.contains) else { return nil }
        var name = input.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        if name.count >= 2, name.first == "\"", name.last == "\"" {
            name = name.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
        }
        guard !name.isEmpty, !name.hasPrefix("."), name.utf8.count <= 255,
              name.rangeOfCharacter(from: .controlCharacters.union(CharacterSet(charactersIn: "/\\:"))) == nil
        else { return nil }
        let key = name.lowercased().hasSuffix(".app") ? name.dropLast(4).lowercased() : name.lowercased()
        let bundle: URL?
        if let running = runningApps[key] {
            bundle = running.count == 1 ? running.first : nil
        } else {
            bundle = await appBundles?.value[key]
            try check(id)
        }
        if let bundle, Self.isRegularApp(bundle) { return name }
        // Resolve ambiguous entries and newly installed apps live.
        let installed = await NativeInputController.installedApp(named: name)
        try check(id)
        return installed ? name : nil
    }

    func decide(prompt: String, localOnly: Bool, thinking: Bool, shareScreen: Bool, pushDashboard: Bool,
                holoMode: GroundingMode, pushPipeline: Bool, turn: GoalTurn?,
                customInstructions: String = "") async throws -> RouteDecision {
        let start = MachClock.nowNanos()
        let id = UUID()
        currentID = id
        try Task.checkCancellation()
        let input = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let selected: Proposal
        if input.isEmpty {
            selected = .unresolved("Empty instruction")
        } else if Self.isQuit(input) {
            selected = .unresolved("Quitting requires confirmation")
        } else if turn != nil, Self.isOverlayRequest(input) {
            // In goal/execute turns, overlay annotations defer to the planner and never click.
            selected = .unresolved("Overlay annotation requires the planner")
        } else if turn != nil, Self.visualTarget(input) {
            // A goal turn executes its decision. Showing a target is not a click.
            selected = .unresolved("Visual target query has no action")
        } else if turn == nil, Self.isClearOverlayRequest(input) {
            let ctx = try? DesktopStateEngine.frontmost()
            selected = Proposal(tier: .shortcut, action: .clearOverlay, confidence: 1,
                                detail: "Clear overlays", context: ctx, annotations: [.clearOverlay])
        } else if turn == nil, Self.shouldRouteAsTeaching(input) {
            selected = try await resolveTeaching(
                input, id: id, localOnly: localOnly, thinking: thinking, share: shareScreen,
                mode: holoMode, customInstructions: customInstructions
            )
        } else if let action = Self.shortcut(for: input) {
            selected = Proposal(tier: .shortcut, action: action, confidence: 1, detail: "Known macOS command",
                                context: turn?.observation.context)
        } else if let turn, let text = try GoalPlan.literalText(input) {
            selected = Proposal(tier: .shortcut, action: .type(text), confidence: 1,
                                detail: "Literal text entry", context: turn.observation.context)
        } else if turn?.compound != true, let name = try await applicationName(for: input, id: id) {
            selected = Proposal(tier: .shortcut, action: .open(name), confidence: 1,
                                detail: "Installed application", context: turn?.observation.context)
        } else {
            selected = try await resolve(input, id: id, localOnly: localOnly, thinking: thinking,
                                         share: shareScreen, push: pushPipeline, mode: holoMode, turn: turn,
                                         customInstructions: customInstructions)
        }
        try check(id)
        let latency = MachClock.elapsedMs(since: start)
        var speedup: Double?
        if let entry = selected.experience {
            experienceHits += 1
            if latency > 0 { speedup = entry.originalLatencyMs / latency }
        } else if selected.tier != .tracked, !(turn != nil && selected.tier == .cloud), let context = selected.context,
                  case .click(let x, let y) = selected.action {
            let point = selected.object?.activationPoint ?? CGPoint(x: x, y: y)
            cache.remember(prompt: input, context: context, point: point, item: selected.object,
                           visualHash: selected.visualHash, latencyMs: latency)
        }
        let isLocal = selected.tier != .cloud && selected.tier != .unresolved && !selected.remoteGrounding
        requests += 1
        if isLocal { local += 1 }
        let result = RouteDecision(tier: selected.tier, action: selected.action,
                                   annotations: selected.annotations, latencyMs: latency,
                                   confidence: selected.confidence, resolvedLocally: isLocal, detail: selected.detail,
                                   localResolutionPct: localResolutionPct, experienceHits: experienceHits,
                                   experienceSpeedup: speedup, ttftMs: selected.ttftMs,
                                   totalMs: selected.totalMs, firstActionMs: selected.firstActionMs,
                                   elementID: selected.elementID, holoMode: selected.grounding?.mode,
                                   coarseMs: selected.grounding?.coarseMs, fineMs: selected.grounding?.fineMs,
                                   observation: id, context: selected.context, object: selected.object,
                                   experience: selected.experience, visualHash: selected.visualHash)
        if pushDashboard || pushPipeline {
            reporting.async { [requests] in
                Self.publish(result, thinking: thinking, requests: requests, pipeline: pushPipeline)
            }
        }
        return result
    }

    private func check(_ id: UUID) throws {
        try Task.checkCancellation()
        guard currentID == id else { throw CancellationError() }
    }

    private func latestFrame(in context: DesktopContext) -> CapturedFrame? {
        let a = preview?.context == context ? preview?.latest : nil
        let b = follow?.context == context ? follow?.latest : nil
        guard let a, let b else { return a ?? b }
        return a.captureNs > b.captureNs ? a : b
    }

    private func reuse(_ prompt: String, in context: DesktopContext, id: UUID,
                       observed: CapturedFrame?) async throws -> Proposal? {
        let key = ExperienceCache.Key(context: context, prompt: prompt)
        guard let entry = cache[key] else { return nil }
        var live: TrackedObject?
        var hash: String?
        if let point = entry.point(in: context) {
            if entry.visualHash != nil {
                if observed == nil, latestFrame(in: context) == nil, let capture = try? await SemanticCapture.open(context) {
                    let lease = VisualPreview(capture.stream, in: context)
                    try check(id)
                    preview = lease
                }
                hash = (observed ?? latestFrame(in: context)).flatMap {
                    ExperienceCache.fingerprint($0, at: point, in: context)
                }
            } else {
                live = DesktopStateEngine.liveControl(at: point, in: context, role: entry.role)
            }
        }
        try check(id)
        guard let verified = cache.reuse(key, in: context, live: live, hash: hash) else {
            // A failed verification must not fall through to the same stale
            // item in the faster, label-based tracking table.
            state.invalidate()
            return nil
        }
        let proof = live == nil ? "visual patch" : "AX control"
        return Proposal(tier: .experience, action: verified.action, confidence: live == nil ? 0.8 : 1,
                        detail: "PastForward verified \(proof)", context: context, object: live,
                        experience: verified)
    }

    private func resolve(_ prompt: String, id: UUID, localOnly: Bool, thinking: Bool,
                         share: Bool, push: Bool, mode: GroundingMode, turn: GoalTurn?,
                         customInstructions: String) async throws -> Proposal {
        let labels = Self.labels(for: prompt)
        let scene = turn?.observation
        let context: DesktopContext?
        if let scene {
            context = scene.context
        } else if let observed = state.observedContext, DesktopStateEngine.isCurrent(observed) {
            context = observed
        } else {
            context = try? DesktopStateEngine.frontmost()
        }
        if preview?.context != context { preview = nil }
        if let old = follow, old.context != context {
            follow = nil
            await old.stop()
            try check(id)
        }
        guard let context else {
            state.invalidate()
            if localOnly { return .unresolved("No focused window available for local resolution") }
            return try await cloud(prompt, id: id, context: nil, items: [], frame: nil,
                                   thinking: thinking, customInstructions: customInstructions)
        }

        if state.observedContext != context { state.invalidate() }
        let reflex = turn?.compound == true ? nil : Self.localReflex(for: prompt)
        if let reflex {
            switch reflex {
            case .waitFor:
                return Proposal(tier: .accessibility, action: .hybrid(reflex), confidence: 0.9,
                                detail: "Local reflex wait", context: context)
            case let .fillLabel(label, _), let .selectLabel(label, _):
                let intent: LocalReflexExecutor.TargetIntent = {
                    if case .fillLabel = reflex { return .fill }
                    return .select
                }()
                if let axHit = try await LocalReflexExecutor.probe(
                    label: label, intent: intent, context: context, frame: nil, holoMode: mode, allowHolo: false
                ) {
                    try check(id)
                    return Proposal(tier: .accessibility, action: .hybrid(reflex),
                                    confidence: min(1.0, Double(axHit.score) / 100.0),
                                    detail: "Local reflex AX (\(axHit.role))", context: context)
                }
                let probeCapture: SemanticCapture?
                if let scene { probeCapture = scene.capture }
                else { probeCapture = try? await SemanticCapture.open(context) }
                let stopProbe = scene == nil
                let probed: LocalReflexExecutor.ProbeMatch?
                do {
                    if let probeCapture {
                        let read = FrameRead(frame: probeCapture.frame)
                        probed = try await LocalReflexExecutor.probe(
                            label: label, intent: intent, context: context,
                            frame: read.frame, holoMode: mode, allowHolo: localOnly || share
                        )
                    } else {
                        probed = nil
                    }
                    if stopProbe, let stream = probeCapture?.stream { await stream.stop() }
                } catch {
                    if stopProbe, let stream = probeCapture?.stream { await stream.stop() }
                    throw error
                }
                try check(id)
                if let probed {
                    let routeTier: RouteTier = switch probed.tier {
                    case .ax: .accessibility
                    case .ocr: .ocr
                    case .holo: .holo
                    }
                    return Proposal(tier: routeTier, action: .hybrid(reflex),
                                    confidence: min(1.0, Double(probed.score) / 100.0),
                                    detail: "Local reflex \(probed.tier.rawValue)", context: context)
                }
                if localOnly {
                    return .unresolved("No matched target for \"\(label)\"")
                }
            default:
                break
            }
        }
        if let experience = try await reuse(prompt, in: context, id: id, observed: scene?.capture.frame) {
            return experience
        }
        if let scene, let tracker = trackedGoal,
           tracker.key == ExperienceCache.Key(context: context, prompt: prompt) {
            let frame = scene.capture.frame
            if let match = try? tracker.match(frame), match.confidence >= 0.8,
               let hash = ExperienceCache.fingerprint(frame, at: match.screenPoint, in: context) {
                return Proposal(tier: .tracked, action: Proposal.point(match.screenPoint), confidence: match.confidence,
                                detail: "Verified Metal template", context: context, visualHash: hash)
            }
            trackedGoal = nil
        }
        for label in labels {
            if let hit = state.resolve(label, in: context), hit.routingConfidence >= 0.72 {
                if let scene {
                    let items = hit.role == "OCR" ? scene.words : scene.controls
                    guard let current = DesktopStateEngine.match(label, among: items),
                          current.role == hit.role, current.frame.intersects(hit.frame),
                          current.routingConfidence >= 0.72 else { continue }
                    return .target(current, tier: .tracked, context: context)
                }
                return .target(hit, tier: .tracked, context: context)
            }
        }
        var controls = [TrackedObject]()
        if AXIsProcessTrusted() {
            controls = scene?.controls ?? (try? DesktopStateEngine.accessibilityTargets(in: context, budgetMs: 100)) ?? []
            try check(id)
            state.observe(controls, in: context, source: .accessibility)
            for label in labels {
                if let target = DesktopStateEngine.match(label, among: controls) {
                    return .target(target, tier: .accessibility, context: context)
                }
            }
            if case let .clickLabel(reflexLabel) = reflex,
               let axHit = try await LocalReflexExecutor.probe(
                   label: reflexLabel, intent: .click, context: context,
                   frame: nil, holoMode: mode, allowHolo: false
               ), axHit.score >= 55 {
                try check(id)
                return Proposal(tier: .accessibility, action: .hybrid(.clickLabel(reflexLabel)),
                                confidence: min(1.0, Double(axHit.score) / 100.0),
                                detail: "Local reflex AX (\(axHit.role))", context: context)
            }
        }

        // Pixel acquisition happens only after the local semantic tiers miss.
        let capture: SemanticCapture?
        if let scene { capture = scene.capture }
        else { capture = try? await SemanticCapture.open(context) }
        // A goal step owns the stream through its post-dispatch change wait.
        var transferred = scene != nil
        defer {
            if let stream = capture?.stream, !transferred { Task { await stream.stop() } }
        }
        try check(id)
        let secureRects = scene?.maskedScreenRects ?? ObservationImage.secureScreenRects(in: context)
        var reason = "Screen capture unavailable"
        if let capture {
            let frame = capture.frame
            let words = scene?.words ?? (try? UniversalAppObserver.maskedText(
                frame.pixelBuffer, in: context, masking: secureRects, screenRect: frame.screenRect
            )) ?? []
            try check(id)
            guard try DesktopStateEngine.frontmost() == context else { throw DesktopStateEngine.Failure.staleWindow }
            state.observe(words, in: context, source: .ocr)
            for label in labels {
                if let item = DesktopStateEngine.match(label, among: words), item.routingConfidence >= 0.72 {
                    var proposal = Proposal.target(item, tier: .ocr, context: context)
                    proposal.visualHash = ExperienceCache.fingerprint(frame, at: item.activationPoint, in: context)
                    if scene == nil, proposal.visualHash != nil {
                        preview = VisualPreview(capture.stream, in: context)
                        transferred = true
                    }
                    return proposal
                }
            }
            if case let .clickLabel(reflexLabel) = reflex {
                var bestWordScore = 0
                for word in words {
                    let s = LocalReflexExecutor.score(label: reflexLabel, candidate: word.text, role: "OCR", intent: .click)
                    if s > bestWordScore { bestWordScore = s }
                }
                if bestWordScore >= 55 {
                    return Proposal(tier: .ocr, action: .hybrid(.clickLabel(reflexLabel)),
                                    confidence: min(1.0, Double(bestWordScore) / 100.0),
                                    detail: "Local reflex OCR", context: context)
                }
            }
            controls.append(contentsOf: words.filter { $0.routingConfidence >= 0.72 })
            reason = "No confident label match"
            // Holo always returns a point. Never coerce typing, multi-step
            // instructions or general reasoning into an arbitrary mouse click.
            let verb = prompt.lowercased().split(separator: " ").first ?? ""
            let pointing = ["click", "tap", "press", "select", "open", "choose", "locate"].contains(verb) ||
                (turn == nil && Self.visualTarget(prompt))
            if pointing && turn?.compound != true && !prompt.lowercased().contains(" then ") {
                let client = LocalGroundingClient(localOnly: localOnly || !share)
                if await client.health() {
                    try check(id)
                    do {
                        let read = FrameRead(frame: frame)
                        let redactionPixels = ObservationImage.pixelMasks(for: secureRects, in: read.frame)
                        let result = try await client.ground(prompt: prompt, frame: read.frame, mode: mode,
                                                             redactionPixelRects: redactionPixels)
                        try check(id)
                        guard try DesktopStateEngine.frontmost() == context else { throw DesktopStateEngine.Failure.staleWindow }
                        let point = frame.screenPoint(result.pixelPoint)
                        let description = "Holo " + result.mode.rawValue + (result.usedCoarseFallback ? " (coarse fallback)" : "")
                        if scene != nil, context.frame.contains(point) {
                            var anchor = point
                            if #available(macOS 26.0, *) {
                                let engine = try perceptionEngine(for: frame.texture.device)
                                let refined = try GroundFollow.refined(result.pixelPoint, frame: frame, engine: engine)
                                anchor = frame.screenPoint(refined)
                                let tracker = GroundedTemplateTracker(engine: engine)
                                try tracker.register(frame: frame, pixelPoint: refined)
                                trackedGoal = (ExperienceCache.Key(context: context, prompt: prompt), { try tracker.track(frame: $0) })
                            }
                            let rounded = CGPoint(x: anchor.x.rounded(), y: anchor.y.rounded())
                            if let digest = ExperienceCache.fingerprint(frame, at: rounded, in: context),
                               let latest = capture.stream.latest,
                               digest == ExperienceCache.fingerprint(latest, at: rounded, in: context) {
                                return Proposal(tier: .holo, action: Proposal.point(rounded), confidence: 0.8,
                                                detail: description, context: context, ttftMs: result.ttftMs,
                                                totalMs: result.serverMs, remoteGrounding: !client.isLoopback,
                                                visualHash: digest, grounding: result)
                            }
                        } else if context.frame.contains(point), #available(macOS 26.0, *) {
                            let tracker = GroundFollow(context: context, capture: capture.stream)
                            if let old = follow {
                                follow = nil
                                await old.stop()
                                try check(id)
                            }
                            if let (item, hash) = try tracker.begin(frame: frame, pixel: result.pixelPoint,
                                                                   label: labels.last ?? prompt, state: state, push: push) {
                                follow = tracker
                                transferred = true
                                preview = nil
                                return Proposal(tier: .holo, action: Proposal.point(item.activationPoint),
                                                confidence: min(0.8, Double(item.confidence)),
                                                detail: description + " with a tracked visual template",
                                                context: context, object: item,
                                                ttftMs: result.ttftMs, totalMs: result.serverMs,
                                                remoteGrounding: !client.isLoopback, visualHash: hash, grounding: result)
                            }
                        }
                        reason = "Holo target could not be verified"
                    } catch is CancellationError { throw CancellationError() }
                    catch let error as DesktopStateEngine.Failure { throw error }
                    catch { reason = "Local grounding failed" }
                } else { reason = "No matched label and Holo is not ready" }
            }
        }
        try check(id)
        if localOnly { return .unresolved(reason) }
        guard try DesktopStateEngine.frontmost() == context else { throw DesktopStateEngine.Failure.staleWindow }
        if share, let anchor = state.grounded(in: context) { controls.insert(anchor, at: 0) }
        var result = try await cloud(prompt, id: id, context: context, items: share ? controls : [],
                                     frame: share ? capture?.frame : nil, thinking: thinking,
                                     customInstructions: customInstructions, maskedRects: secureRects)
        if let capture, share, case .click(let x, let y) = result.action,
           result.object?.role.hasPrefix("AX") != true {
            let point = result.object?.activationPoint ?? CGPoint(x: x, y: y)
            if let digest = ExperienceCache.fingerprint(capture.frame, at: point, in: context),
               let current = capture.stream.latest,
               ExperienceCache.fingerprint(current, at: point, in: context) == digest {
                result.visualHash = digest
                preview = VisualPreview(capture.stream, in: context)
                transferred = true
            }
        }
        return result
    }

    private enum TeachingStyle: Equatable {
        case highlight(color: String)
        case circle
        case arrow
        case pointOut
        case annotate
        case explain
    }

    private nonisolated static func containsMultiTargetConnector(_ prompt: String) -> Bool {
        let lower = prompt.lowercased()
        var quote: Character?
        var idx = lower.startIndex
        let connectors = [" and ", ", ", ";"]
        while idx < lower.endIndex {
            let ch = lower[idx]
            if let q = quote {
                if ch == q { quote = nil }
            } else if ch == "\"" || ch == "“" {
                quote = ch == "“" ? "”" : ch
            } else if ch == "'", idx == lower.startIndex || lower[lower.index(before: idx)].isWhitespace {
                quote = ch
            } else {
                let slice = lower[idx...]
                if connectors.contains(where: { slice.hasPrefix($0) }) { return true }
            }
            idx = lower.index(after: idx)
        }
        return false
    }

    private nonisolated static func shouldRouteAsTeaching(_ prompt: String) -> Bool {
        if isOverlayRequest(prompt) { return true }
        let lower = prompt.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if lower.hasPrefix("explain ") { return true }
        return visualTarget(prompt) && containsMultiTargetConnector(prompt)
    }

    private nonisolated static func splitTeachingSegments(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        var quote: Character?
        var remaining = text[...]
        let separators = [" and then ", ", then ", " then ", ", and ", " and ", ";", ","]
        while let ch = remaining.first {
            if let q = quote {
                if ch == q { quote = nil }
                current.append(ch)
                remaining = remaining.dropFirst()
            } else {
                if let sep = separators.first(where: { remaining.prefix($0.count).lowercased() == $0 }) {
                    let part = current.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !part.isEmpty { result.append(part) }
                    current = ""
                    remaining = remaining.dropFirst(sep.count)
                    continue
                }
                if ch == "\"" || ch == "“" { quote = ch == "“" ? "”" : ch }
                else if ch == "'", current.last?.isWhitespace ?? true { quote = ch }
                current.append(ch)
                remaining = remaining.dropFirst()
            }
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { result.append(tail) }
        return result
    }

    private nonisolated static func parseTeachingClauses(_ prompt: String) -> [(style: TeachingStyle, target: String)] {
        let verbSpecs: [(prefix: String, style: TeachingStyle)] = [
            ("draw a circle around ", .circle),
            ("draw a circle on ", .circle),
            ("draw a circle ", .circle),
            ("draw an arrow to ", .arrow),
            ("draw an arrow at ", .arrow),
            ("draw an arrow ", .arrow),
            ("draw a box around ", .highlight(color: "blue")),
            ("draw around ", .circle),
            ("draw ", .circle),
            ("highlight ", .highlight(color: "blue")),
            ("circle ", .circle),
            ("annotate ", .annotate),
            ("point out ", .pointOut),
            ("point to ", .arrow),
            ("point at ", .arrow),
            ("explain ", .explain),
            ("show me ", .pointOut),
            ("where is ", .pointOut),
            ("where's ", .pointOut),
            ("locate ", .pointOut),
            ("find the ", .pointOut),
            ("find ", .pointOut)
        ]
        let colors = ["red", "green", "blue", "yellow", "orange", "purple", "cyan", "pink"]

        var inheritedStyle: TeachingStyle = .highlight(color: "blue")
        var clauses: [(style: TeachingStyle, target: String)] = []

        for rawSegment in splitTeachingSegments(prompt) {
            var segment = rawSegment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !segment.isEmpty else { continue }
            var style = inheritedStyle
            let lower = segment.lowercased()
            if let match = verbSpecs.first(where: { lower.hasPrefix($0.prefix) }) {
                style = match.style
                inheritedStyle = style
                segment = String(segment.dropFirst(match.prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            // Extract optional trailing color qualifier (e.g. "highlight Save in green").
            for color in colors {
                let suffix = " in " + color
                if segment.lowercased().hasSuffix(suffix) {
                    segment = String(segment.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if case .highlight = style { style = .highlight(color: color) }
                    break
                }
            }
            segment = segment.trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !segment.isEmpty {
                clauses.append((style: style, target: segment))
            }
        }
        return clauses
    }

    private nonisolated static func teachingLabels(for target: String) -> [String] {
        let quotes = CharacterSet(charactersIn: " \"'“”")
        var cleaned = target.trimmingCharacters(in: quotes)
        var candidates = [cleaned]
        if cleaned.lowercased().hasPrefix("the ") {
            cleaned = String(cleaned.dropFirst(4)).trimmingCharacters(in: .whitespaces)
        }
        for suffix in [" button", " link", " text field", " search field", " input field",
                       " field", " checkbox", " menu item", " tab", " icon", " control"] {
            if cleaned.lowercased().hasSuffix(suffix) {
                cleaned = String(cleaned.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        cleaned = cleaned.trimmingCharacters(in: quotes)
        if !cleaned.isEmpty, cleaned != candidates.first { candidates.append(cleaned) }
        return candidates.filter { !$0.isEmpty }
    }

    private nonisolated static func groupTargets(for target: String, in context: DesktopContext,
                                                 controls: [TrackedObject]) -> [TrackedObject]? {
        let lower = target.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = lower.hasPrefix("the ") ? String(lower.dropFirst(4)) : lower
        let trimmed = stripped.hasPrefix("all ") ? String(stripped.dropFirst(4)) : stripped
        let normalized = trimmed.hasPrefix("main ") ? String(trimmed.dropFirst(5)) : trimmed

        let filtered: [TrackedObject]?
        switch normalized {
        case "toolbar", "toolbar buttons", "top bar", "navigation", "nav bar":
            let topBand = context.frame.minY + 150
            filtered = controls.filter { $0.frame.midY <= topBand && !$0.text.isEmpty }
        case "buttons", "button":
            filtered = controls.filter {
                ["AXButton", "AXPopUpButton", "AXMenuButton", "AXRadioButton"].contains($0.role) && !$0.text.isEmpty
            }
        case "fields", "inputs", "text fields", "input fields":
            filtered = controls.filter {
                ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"].contains($0.role)
            }
        case "links":
            filtered = controls.filter { $0.role == "AXLink" && !$0.text.isEmpty }
        case "tabs":
            filtered = controls.filter { ($0.role == "AXRadioButton" || $0.role == "AXTab") && !$0.text.isEmpty }
        case "controls", "ui", "interface", "screen", "window", "elements":
            filtered = controls.filter { !$0.text.isEmpty }
        default:
            filtered = nil
        }
        guard let matched = filtered, !matched.isEmpty else { return nil }
        var picked: [TrackedObject] = []
        for item in matched {
            if !picked.contains(where: { $0.frame.intersects(item.frame) }) {
                picked.append(item)
                if picked.count >= 6 { break }
            }
        }
        return picked.isEmpty ? nil : picked
    }

    private nonisolated static func teachingActions(for matches: [(style: TeachingStyle, object: TrackedObject)],
                                                    in context: DesktopContext) -> [DesktopAction] {
        var actions: [DesktopAction] = []
        for (index, entry) in matches.enumerated() {
            let id = "teach_\(index + 1)"
            let padded = entry.object.frame.insetBy(dx: -4, dy: -4)
            let rx = Int(padded.minX.rounded())
            let ry = Int(padded.minY.rounded())
            let rw = max(16, Int(padded.width.rounded()))
            let rh = max(16, Int(padded.height.rounded()))
            let cx = Int(entry.object.activationPoint.x.rounded())
            let cy = Int(entry.object.activationPoint.y.rounded())
            let label = entry.object.text.isEmpty ? entry.object.role : String(entry.object.text.prefix(48))
            let cardX = Int(max(context.frame.minX + 12, min(context.frame.maxX - 240, padded.minX)).rounded())
            let cardY: Int = {
                let below = padded.maxY + 14
                if below + 48 <= context.frame.maxY { return Int(below.rounded()) }
                return Int(max(context.frame.minY + 12, padded.minY - 56).rounded())
            }()

            switch entry.style {
            case let .highlight(color):
                actions.append(.highlight(id, rx, ry, rw, rh, color))
            case .circle:
                actions.append(.circle(id, rx, ry, rw, rh))
            case .arrow:
                let startX = cx + (CGFloat(cx) > context.frame.midX ? -84 : 84)
                let startY = cy + (CGFloat(cy) > context.frame.midY ? -56 : 56)
                actions.append(.arrow(id, startX, startY, cx, cy))
            case .pointOut:
                actions.append(.circle(id, rx, ry, rw, rh))
                actions.append(.card("\(id)_card", cardX, cardY, label))
            case .annotate:
                actions.append(.highlight(id, rx, ry, rw, rh, "blue"))
                actions.append(.card("\(id)_card", cardX, cardY, "\(label) (\(entry.object.role))"))
            case .explain:
                actions.append(.circle(id, rx, ry, rw, rh))
                actions.append(.card("\(id)_card", cardX, cardY, "\(label) — \(entry.object.role)"))
            }
        }
        return actions
    }

    private func resolveTeaching(_ prompt: String, id: UUID, localOnly: Bool, thinking: Bool,
                                 share: Bool, mode: GroundingMode,
                                 customInstructions: String) async throws -> Proposal {
        let context: DesktopContext?
        if let observed = state.observedContext, DesktopStateEngine.isCurrent(observed) {
            context = observed
        } else {
            context = try? DesktopStateEngine.frontmost()
        }
        guard let context else {
            state.invalidate()
            return .unresolved("No focused window available for visual teaching")
        }
        if state.observedContext != context { state.invalidate() }

        let clauses = Self.parseTeachingClauses(prompt)
        let secureRects = ObservationImage.secureScreenRects(in: context)

        var controls: [TrackedObject] = []
        if AXIsProcessTrusted() {
            controls = (try? DesktopStateEngine.accessibilityTargets(in: context, budgetMs: 100)) ?? []
            try check(id)
            state.observe(controls, in: context, source: .accessibility)
        }

        var matched: [(style: TeachingStyle, object: TrackedObject)] = []
        var unmatched: [(style: TeachingStyle, target: String)] = []
        var bestTier: RouteTier = .accessibility
        var bestConfidence = 0.0

        func alreadyMatched(_ item: TrackedObject) -> Bool {
            matched.contains(where: { $0.object.frame == item.frame && $0.object.text == item.text })
        }

        for clause in clauses {
            if let group = Self.groupTargets(for: clause.target, in: context, controls: controls) {
                for item in group where !alreadyMatched(item) {
                    matched.append((clause.style, item))
                    bestConfidence = max(bestConfidence, item.routingConfidence)
                }
                continue
            }
            var hit: TrackedObject?
            for label in Self.teachingLabels(for: clause.target) {
                if let candidate = DesktopStateEngine.match(label, among: controls), !alreadyMatched(candidate) {
                    hit = candidate
                    break
                }
            }
            if let hit {
                matched.append((clause.style, hit))
                bestConfidence = max(bestConfidence, hit.routingConfidence)
            } else {
                unmatched.append(clause)
            }
        }

        var capture: SemanticCapture?
        defer {
            if let stream = capture?.stream { Task { await stream.stop() } }
        }

        // Fall back to masked OCR / Holo if any teaching targets are still unmatched.
        if !unmatched.isEmpty {
            capture = try? await SemanticCapture.open(context)
            try check(id)
            if let frame = capture?.frame {
                let words = (try? UniversalAppObserver.maskedText(
                    frame.pixelBuffer, in: context, masking: secureRects, screenRect: frame.screenRect
                )) ?? []
                try check(id)
                guard try DesktopStateEngine.frontmost() == context else { throw DesktopStateEngine.Failure.staleWindow }
                state.observe(words, in: context, source: .ocr)

                var stillUnmatched: [(style: TeachingStyle, target: String)] = []
                for clause in unmatched {
                    if let group = Self.groupTargets(for: clause.target, in: context, controls: words) {
                        for item in group where !alreadyMatched(item) {
                            matched.append((clause.style, item))
                            bestConfidence = max(bestConfidence, item.routingConfidence)
                            if matched.count == 1 { bestTier = .ocr }
                        }
                        continue
                    }
                    var hit: TrackedObject?
                    for label in Self.teachingLabels(for: clause.target) {
                        if let candidate = DesktopStateEngine.match(label, among: words),
                           candidate.routingConfidence >= 0.72, !alreadyMatched(candidate) {
                            hit = candidate
                            break
                        }
                    }
                    if let hit {
                        matched.append((clause.style, hit))
                        bestConfidence = max(bestConfidence, hit.routingConfidence)
                        if matched.count == 1 { bestTier = .ocr }
                    } else {
                        stillUnmatched.append(clause)
                    }
                }
                controls.append(contentsOf: words.filter { $0.routingConfidence >= 0.72 })

                // Try local Holo grounding for remaining unmatched targets (up to 3) if ready.
                if !stillUnmatched.isEmpty, stillUnmatched.count <= 3 {
                    let client = LocalGroundingClient(localOnly: localOnly || !share)
                    if await client.health() {
                        try check(id)
                        let read = FrameRead(frame: frame)
                        let redactionPixels = ObservationImage.pixelMasks(for: secureRects, in: read.frame)
                        for clause in stillUnmatched {
                            if let result = try? await client.ground(
                                prompt: "Locate \(clause.target)", frame: read.frame, mode: mode,
                                redactionPixelRects: redactionPixels
                            ) {
                                try check(id)
                                let pt = frame.screenPoint(result.pixelPoint)
                                if context.frame.contains(pt) {
                                    let box = CGRect(x: pt.x - 24, y: pt.y - 16, width: 48, height: 32)
                                    let obj = TrackedObject(
                                        in: context, role: "Grounded", text: clause.target,
                                        frame: box, confidence: 0.8, activationPoint: pt
                                    )
                                    matched.append((clause.style, obj))
                                    bestConfidence = max(bestConfidence, 0.8)
                                    if matched.count == 1 { bestTier = .holo }
                                }
                            }
                        }
                    }
                }
            }
        }

        if !matched.isEmpty {
            let actions = Self.teachingActions(for: matched, in: context)
            if let primary = actions.first {
                let names = matched.map(\.object.text).filter { !$0.isEmpty }.prefix(4).joined(separator: ", ")
                let detail = matched.count == 1
                    ? "Annotated \(names.isEmpty ? "target" : names)"
                    : "Annotated \(matched.count) targets: \(names)"
                return Proposal(
                    tier: bestTier,
                    action: primary,
                    confidence: max(0.75, bestConfidence),
                    detail: detail,
                    context: context,
                    object: matched.first?.object,
                    annotations: actions
                )
            }
        }

        if localOnly {
            return .unresolved("Could not locate teaching targets locally")
        }

        guard try DesktopStateEngine.frontmost() == context else { throw DesktopStateEngine.Failure.staleWindow }
        if capture == nil, share {
            capture = try? await SemanticCapture.open(context)
            try check(id)
        }
        return try await cloudTeach(
            prompt, id: id, context: context, items: share ? controls : [],
            frame: share ? capture?.frame : nil, thinking: thinking,
            customInstructions: customInstructions, maskedRects: secureRects
        )
    }

    private func cloudTeach(_ prompt: String, id: UUID, context: DesktopContext,
                            items: [TrackedObject], frame: CapturedFrame?, thinking: Bool,
                            customInstructions: String, maskedRects: [CGRect]) async throws -> Proposal {
        let objects = Array(items.lazy.filter { !$0.text.isEmpty }.prefix(80))
        let elements: [StructuredDesktopContext.VisibleElement] = objects.enumerated().map { index, item in
            (index + 1, String(item.text.prefix(160)), item.role, item.frame, true)
        }
        let structured = StructuredDesktopContext(
            objective: prompt, application: context.appName, window: context.title,
            observationId: id.uuidString, visibleElements: elements, previousAction: previousAction
        )
        let stateObj: [String: Any] = [
            "appName": context.appName,
            "windowTitle": context.title,
            "mode": "teach_overlay_only",
            "elements": objects.enumerated().map { index, item in
                [
                    "id": index + 1,
                    "label": String(item.text.prefix(120)),
                    "role": item.role,
                    "frame": [item.frame.minX.rounded(), item.frame.minY.rounded(),
                              item.frame.width.rounded(), item.frame.height.rounded()]
                ] as [String: Any]
            }
        ]
        let stateData = try JSONSerialization.data(withJSONObject: stateObj, options: .sortedKeys)
        let stateJSON = String(decoding: stateData, as: UTF8.self)

        var crop: DeepSeekCloudBrain.Crop?
        if let read = frame.map(FrameRead.init) {
            let captured = read.frame
            let redactionPixels = ObservationImage.pixelMasks(for: maskedRects, in: captured)
            crop = try await DeepSeekCloudBrain.dirtyJPEG(
                captured.pixelBuffer, dirtyRects: [captured.contentPixels], redactionRects: redactionPixels
            )
        }
        try check(id)
        let teachPrompt = "Teach mode (annotate only — emit HIGHLIGHT, CIRCLE, ARROW, CARD, or CLEAR_OVERLAY, never click or type): \(prompt)"
        let reply = try await DeepSeekCloudBrain().plan(
            prompt: teachPrompt, context: structured, crop: crop,
            model: thinking ? .thinking : .flash, stateJSON: stateJSON,
            customInstructions: customInstructions
        )
        try check(id)
        guard try DesktopStateEngine.frontmost() == context else { throw DesktopStateEngine.Failure.staleWindow }

        func mapOverlayToScreen(_ action: DesktopAction) -> DesktopAction? {
            guard let frame, frame.contentPixels.width > 0, frame.contentPixels.height > 0 else {
                switch action {
                case .recolor, .clearOverlay: return action
                default: return nil
                }
            }
            let sx = frame.screenFrame.width / frame.contentPixels.width
            let sy = frame.screenFrame.height / frame.contentPixels.height
            func pt(_ x: Int, _ y: Int) -> (Int, Int) {
                let p = frame.screenPoint(CGPoint(x: x, y: y))
                return (Int(p.x.rounded()), Int(p.y.rounded()))
            }
            switch action {
            case let .card(cid, x, y, text):
                let (px, py) = pt(x, y)
                return .card(cid, px, py, text)
            case let .arrow(aid, x1, y1, x2, y2):
                let a = pt(x1, y1), b = pt(x2, y2)
                return .arrow(aid, a.0, a.1, b.0, b.1)
            case let .circle(cid, x, y, w, h):
                let (px, py) = pt(x, y)
                return .circle(cid, px, py, max(12, Int((CGFloat(w) * sx).rounded())), max(12, Int((CGFloat(h) * sy).rounded())))
            case let .highlight(hid, x, y, w, h, color):
                let (px, py) = pt(x, y)
                return .highlight(hid, px, py, max(12, Int((CGFloat(w) * sx).rounded())), max(12, Int((CGFloat(h) * sy).rounded())), color)
            case .recolor, .clearOverlay:
                return action
            default:
                return nil
            }
        }

        let overlayActions = reply.actions.compactMap(mapOverlayToScreen)
        if let first = overlayActions.first {
            return Proposal(
                tier: .cloud,
                action: first,
                confidence: 0.75,
                detail: "Cloud teaching annotations (\(overlayActions.count))",
                context: context,
                ttftMs: reply.ttftMs,
                totalMs: reply.totalMs,
                firstActionMs: reply.firstActionMs,
                annotations: overlayActions
            )
        }
        if case let .completed(summary) = reply.actions.first(where: {
            if case .completed = $0 { return true }
            return false
        }) {
            return Proposal(
                tier: .cloud,
                action: .completed(summary),
                confidence: 0.7,
                detail: summary,
                context: context,
                ttftMs: reply.ttftMs,
                totalMs: reply.totalMs,
                firstActionMs: reply.firstActionMs
            )
        }
        return Proposal(
            tier: .unresolved,
            action: .done,
            confidence: 0,
            detail: "No teaching annotations returned",
            context: context,
            ttftMs: reply.ttftMs,
            totalMs: reply.totalMs,
            firstActionMs: reply.firstActionMs
        )
    }

    private func cloud(_ prompt: String, id: UUID, context: DesktopContext?,
                       items: [TrackedObject], frame: CapturedFrame?, thinking: Bool,
                       customInstructions: String, history: [String]? = nil,
                       maskedRects: [CGRect] = []) async throws -> Proposal {
        // Keep the object table in this request. A later observation can reuse
        // its integer IDs without redirecting a pending response.
        let objects = Array(items.lazy.filter { !$0.text.isEmpty }.prefix(120))
        var structured: StructuredDesktopContext?
        if let context, frame != nil || !objects.isEmpty {
            let elements: [StructuredDesktopContext.VisibleElement] = objects.enumerated().map { index, item in
                (index + 1, String(item.text.prefix(160)), item.role, item.frame, true)
            }
            structured = StructuredDesktopContext(objective: prompt, application: context.appName,
                         window: context.title, observationId: id.uuidString,
                         visibleElements: elements, previousAction: previousAction, stepHistory: history)
        }
        var crop: DeepSeekCloudBrain.Crop?
        if let read = frame.map(FrameRead.init) {
            let frame = read.frame
            let damage = history == nil ? frame.dirtyRects.map { $0.intersection(frame.contentPixels) } : [frame.contentPixels]
            let secureRects: [CGRect]
            if !maskedRects.isEmpty {
                secureRects = maskedRects
            } else if let context {
                secureRects = ObservationImage.secureScreenRects(in: context)
            } else {
                secureRects = []
            }
            let redactionPixels = ObservationImage.pixelMasks(for: secureRects, in: frame)
            crop = try await DeepSeekCloudBrain.dirtyJPEG(frame.pixelBuffer, dirtyRects: damage,
                                                          redactionRects: redactionPixels)
        }
        try check(id)
        let reply = try await DeepSeekCloudBrain().collect(prompt: prompt, context: structured,
                                                            crop: crop, thinking: thinking,
                                                            customInstructions: customInstructions)
        try check(id)
        if let context, try DesktopStateEngine.frontmost() != context { throw DesktopStateEngine.Failure.staleWindow }
        let first = reply.actions.first ?? .done
        var result = Proposal(tier: .cloud, action: first, confidence: 0.7,
                              detail: "Cloud proposal", context: context, ttftMs: reply.ttftMs,
                              totalMs: reply.totalMs, firstActionMs: reply.firstActionMs)
        switch first {
        case .element(let index):
            guard let element = structured?.element(index), element.enabled,
                  objects.indices.contains(index-1), let context else { throw DesktopStateEngine.Failure.staleWindow }
            var item = objects[index-1]
            if item.role == "Grounded" {
                guard let live = state.grounded(in: context), live.id == item.id else {
                    throw DesktopStateEngine.Failure.staleWindow
                }
                item = live
            }
            result = Proposal(tier: .cloud, action: Proposal.point(item.activationPoint), confidence: 0.9,
                              detail: "Resolved observation element \(element.id)", context: context,
                              object: item, ttftMs: reply.ttftMs, totalMs: reply.totalMs,
                              firstActionMs: reply.firstActionMs, elementID: index)
        case .click(let x, let y):
            let p = CGPoint(x: x, y: y)
            guard let frame, frame.contentPixels.contains(p), let context else {
                return Proposal(tier: .unresolved, action: .done, confidence: 0,
                                detail: "No shared pixels to verify the proposed coordinate",
                                ttftMs: reply.ttftMs, totalMs: reply.totalMs, firstActionMs: reply.firstActionMs)
            }
            result = Proposal(tier: .cloud, action: Proposal.point(frame.screenPoint(p)), confidence: 0.7,
                              detail: "Mapped cloud pixel to screen points", context: context,
                              ttftMs: reply.ttftMs, totalMs: reply.totalMs, firstActionMs: reply.firstActionMs)
        case .done:
            result = Proposal(tier: history == nil ? .unresolved : .cloud, action: .done, confidence: 0,
                              detail: history == nil ? "No cloud action" : "Planner returned DONE",
                              ttftMs: reply.ttftMs, totalMs: reply.totalMs, firstActionMs: reply.firstActionMs)
        default: break
        }
        return result
    }

    /// Re-read the selected control at dispatch time. A replacement command,
    /// app switch, lost template or a covering window invalidates the click.
    private func point(for decision: RouteDecision, proposed: CGPoint) async throws -> CGPoint {
        guard let ctx = decision.context, ctx.windowID != kCGNullWindowID else {
            throw DesktopStateEngine.Failure.staleWindow
        }
        var point = proposed
        if let entry = decision.experience {
            var live: TrackedObject?
            var hash: String?
            guard let anchor = entry.point(in: ctx) else { throw DesktopStateEngine.Failure.staleWindow }
            if entry.visualHash != nil {
                // A quiet desktop may have no recent updates. At dispatch,
                // force fresh pixels if the surface predates the last refresh.
                var frame = latestFrame(in: ctx)
                if frame.map({ MachClock.elapsedMs(since: $0.captureNs) > 16 }) ?? true {
                    let fresh = try await SemanticCapture.open(ctx)
                    frame = fresh.frame
                    await fresh.stream.stop()
                }
                hash = frame.flatMap { ExperienceCache.fingerprint($0, at: anchor, in: ctx) }
            } else {
                live = DesktopStateEngine.liveControl(at: anchor, in: ctx, role: entry.role)
            }
            try check(decision.observation)
            guard entry.verifies(in: ctx, live: live, hash: hash) else {
                cache.invalidate(entry.key)
                state.invalidate()
                throw DesktopStateEngine.Failure.staleWindow
            }
        } else if decision.object == nil, let hash = decision.visualHash {
            let image = try await SemanticCapture.open(ctx)
            let live = ExperienceCache.fingerprint(image.frame, at: point, in: ctx)
            await image.stream.stop()
            guard live == hash else { throw DesktopStateEngine.Failure.staleWindow }
        } else if let object = decision.object {
            // An explicit element ID can distinguish identical labels. Bind
            // such references to the original bounds on the fresh observation.
            func matchesReference(_ candidate: TrackedObject) -> Bool {
                candidate.role == object.role && (decision.elementID == nil || candidate.frame.intersects(object.frame))
            }
            let live: TrackedObject?
            switch object.role {
            case "Grounded":
                live = state.grounded(in: ctx)
                guard live?.id == object.id else { throw DesktopStateEngine.Failure.staleWindow }
            case "OCR":
                let image = try await SemanticCapture.open(ctx)
                await image.stream.stop()
                let fresh = try DesktopStateEngine.recognizeText(image.frame.pixelBuffer, in: ctx,
                                                                 screenRect: image.frame.screenRect)
                live = DesktopStateEngine.match(object.text, among: fresh.filter {
                    matchesReference($0) && $0.routingConfidence >= 0.72
                })
            default:
                let fresh = try DesktopStateEngine.accessibilityTargets(in: ctx)
                live = DesktopStateEngine.match(object.text, among: fresh.filter(matchesReference))
            }
            guard let live else { throw DesktopStateEngine.Failure.staleWindow }
            point = live.activationPoint
        }
        // NativeInputController checks the actual hit window immediately before posting.
        guard ctx.frame.contains(point), try DesktopStateEngine.frontmost() == ctx
        else { throw DesktopStateEngine.Failure.staleWindow }
        return point
    }

    @discardableResult
    public func execute(_ decision: RouteDecision, using input: NativeInputController,
                        expectedContext: DesktopContext? = nil) async throws -> Bool {
        try check(decision.observation)
        guard !input.aborted, decision.action != .done else { return false }
        guard let context = expectedContext ?? decision.context, context.windowID != kCGNullWindowID,
              decision.context == nil || decision.context == context,
              try DesktopStateEngine.frontmost() == context else {
            throw DesktopStateEngine.Failure.staleWindow
        }
        var action = decision.action
        if case .click(let x, let y) = action {
            let verified = try await point(for: decision, proposed: CGPoint(x: x, y: y))
            action = Proposal.point(verified)
        }
        try check(decision.observation)
        currentID = nil
        guard !input.aborted else { return false }
        switch action {
        case .open(let name) where decision.tier == .shortcut:
            // Only the locally verified shortcut can dispatch a launch on this route.
            try await input.openApplication(named: name, expectedPID: context.appPID, expectedWindowID: context.windowID)
        case .shortcut(let chord):
            try input.shortcut(chord, expectedPID: context.appPID, expectedWindowID: context.windowID)
        case .type(let text):
            let focused = UniversalAppObserver.focus(in: context)
            guard !focused.secure else { throw DesktopStateEngine.Failure.staleWindow }
            if let node = focused.node, node.value == "",
               try input.setAXValue(text, on: node.handle, expectedPID: context.appPID,
                                    expectedWindowID: context.windowID) { break }
            try input.typeText(text, expectedPID: context.appPID, expectedWindowID: context.windowID)
        case .scroll(let dy):
            try input.scroll(by: dy, at: CGPoint(x: context.frame.midX, y: context.frame.midY),
                             expectedPID: context.appPID, expectedWindowID: context.windowID,
                             expectedWindowFrame: context.frame)
        case .click(let x, let y):
            let point = CGPoint(x: x, y: y)
            let role = decision.targetRole.flatMap { $0.hasPrefix("AX") ? $0 : nil }
            let control = DesktopStateEngine.liveHandle(at: point, in: context, role: role)
            if let handle = control {
                // A pixel target within a canvas, slider or text editor may
                // refer to an exact offset. Preserve those point semantics.
                let precise = DesktopStateEngine.read(handle, [kAXRoleAttribute])?.first as? String
                if role != nil || ["AXButton", "AXCheckBox", "AXLink", "AXRadioButton", "AXSwitch"].contains(precise ?? "") {
                    if try input.pressAX(handle, expectedPID: context.appPID, expectedWindowID: context.windowID) { break }
                    guard let fresh = DesktopStateEngine.liveHandle(at: point, in: context, role: role),
                          CFEqual(handle, fresh) else { throw DesktopStateEngine.Failure.staleWindow }
                }
            } else if role != nil {
                throw DesktopStateEngine.Failure.staleWindow
            }
            // Each explicit command permits a fresh click after the cooldown.
            guard try input.click(at: CGPoint(x: x, y: y), newCommand: true, expectedPID: context.appPID,
                                  expectedWindowID: context.windowID, expectedWindowFrame: context.frame,
                                  targetLabel: decision.targetLabel) else { return false }
        case let .hybrid(.clickLabel(label)):
            let lease = input.lease()
            let result = try await LocalReflexExecutor.clickLabel(
                label, context: context, stream: nil,
                input: input, lease: lease, holoMode: decision.holoMode ?? .defaultMode
            )
            guard result.ok else { return false }
        case let .hybrid(.fillLabel(label, text)):
            let lease = input.lease()
            let result = try await LocalReflexExecutor.fillLabel(
                label, text: text, context: context, stream: nil,
                input: input, lease: lease, holoMode: decision.holoMode ?? .defaultMode
            )
            guard result.ok else { return false }
        case let .hybrid(.selectLabel(label, option)):
            let lease = input.lease()
            let result = try await LocalReflexExecutor.selectLabel(
                label, option: option, context: context, stream: nil,
                input: input, lease: lease, holoMode: decision.holoMode ?? .defaultMode
            )
            guard result.ok else { return false }
        case let .hybrid(.waitFor(label, timeoutMs)):
            let lease = input.lease()
            let result = try await LocalReflexExecutor.waitFor(
                label, timeoutMs: timeoutMs, context: context, stream: nil,
                input: input, lease: lease
            )
            guard result.ok else { return false }
        // Extended actions require a fresh goal observation and the coherent
        // engine's verification loop. Never accept them on a legacy route.
        default: return false
        }
        if case .type = action { previousAction = "T [redacted]" }
        else if case let .hybrid(command) = action { previousAction = command.safeDescription }
        else { previousAction = action.description }
        return true
    }

    private nonisolated static func publish(_ result: RouteDecision, thinking: Bool, requests: Int, pipeline: Bool) {
        let client = DashboardClient.shared
        let ratio = result.localResolutionPct
        var note = String(format: "Route %.3f ms, %.1f%% resolved locally across %d requests, %d experience hits",
                          result.latencyMs, ratio, requests, result.experienceHits)
        if let speedup = result.experienceSpeedup {
            note += String(format: ", %.2fx vs original route", speedup)
        }
        if let mode = result.holoMode { note += ", Holo " + mode.rawValue }
        client.postSync(path: "/api/log", payload: [
            "agent": "mach-agent", "kind": "info", "title": "Route · " + result.tier.rawValue, "message": note
        ])
        guard pipeline else { return }
        if let stage = result.tier.dashboardID {
            client.recordPipelineStage(id: stage, measuredMs: result.latencyMs, note: note)
        } else if let first = result.firstActionMs, let ttft = result.ttftMs, let total = result.totalMs {
            client.recordPipelineStage(id: thinking ? "cloud-complex" : "cloud-simple", measuredMs: first,
                note: String(format: "TTFT %.2f ms, total %.2f ms. ", ttft, total) + note)
        }
    }
}
