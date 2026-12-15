import AppKit
import ApplicationServices
import CoreImage
import MachShared
import Synchronization
import Vision

/// Frames use global Quartz display points, with the origin at the top left.
public struct DesktopContext: Sendable, Equatable {
    public let appPID: pid_t
    public let windowID: CGWindowID
    public let frame: CGRect
    public let title: String
    public let appName: String
    public let appBundleId: String

    public init(appPID: pid_t, windowID: CGWindowID, frame: CGRect, title: String = "", appName: String = "",
                appBundleId: String = "") {
        self.appPID = appPID
        self.windowID = windowID
        self.frame = frame
        self.title = title
        self.appName = appName
        self.appBundleId = appBundleId
    }
}

public struct TrackedObject: Identifiable, Sendable {
    public fileprivate(set) var id: UUID
    public let appPID: pid_t
    public let windowID: CGWindowID
    public let role: String
    public let text: String
    public let alternateLabels: [String]
    public let frame: CGRect
    public let activationPoint: CGPoint
    public let confidence: Float
    public let lastObservedNs: UInt64
    public fileprivate(set) var lastVerifiedNs: UInt64

    public init(in context: DesktopContext, role: String, text: String, frame: CGRect,
                confidence: Float, observedNs: UInt64 = MachClock.nowNanos(), activationPoint: CGPoint? = nil,
                alternateLabels: [String] = []) {
        self.id = UUID()
        self.appPID = context.appPID
        self.windowID = context.windowID
        self.role = role
        self.text = text
        self.alternateLabels = alternateLabels
        self.frame = frame
        self.activationPoint = activationPoint ?? CGPoint(x: frame.midX, y: frame.midY)
        self.confidence = confidence
        self.lastObservedNs = observedNs
        self.lastVerifiedNs = observedNs
    }
}

/// Session-local state. AX labels and recognized screen text never go to disk.
public final class PersistentDesktopState: Sendable {
    public enum Source: Sendable { case accessibility, ocr }
    public static let shared = PersistentDesktopState()

    private struct Snapshot {
        var context: DesktopContext?
        var items: [Source: [TrackedObject]] = [:]
        var grounded: TrackedObject?

        mutating func validate(_ current: DesktopContext) {
            if current != context {
                context = current
                items.removeAll()
                grounded = nil
            }
        }
    }

    private let state = Mutex(Snapshot())

    public init() {}

    var observedContext: DesktopContext? { state.withLock { $0.context } }

    /// Replace a complete observation for one source, preserving identities across refreshes.
    public func observe(_ items: [TrackedObject], in context: DesktopContext, source: Source? = nil) {
        state.withLock { snapshot in
            snapshot.validate(context)
            let sources: [Source] = source.map { [$0] } ?? [.accessibility, .ocr]
            for kind in sources {
                let old = snapshot.items[kind] ?? []
                var used = Set<UUID>()
                snapshot.items[kind] = items.compactMap { item -> TrackedObject? in
                    guard item.appPID == context.appPID, item.windowID == context.windowID,
                          (item.role == "OCR") == (kind == .ocr), context.frame.intersects(item.frame)
                    else { return nil }
                    var refreshed = item
                    if let previous = old.first(where: {
                        $0.role == item.role && $0.text == item.text &&
                        $0.frame.intersects(item.frame) && !used.contains($0.id)
                    }) {
                        refreshed.id = previous.id
                        used.insert(previous.id)
                    }
                    return refreshed
                }
            }
        }
    }

    /// A live tracker owns one anchor at a time. An old capture worker may
    /// neither overwrite a newer template nor resurrect a previous window.
    func register(_ object: TrackedObject, in context: DesktopContext) {
        state.withLock { snapshot in
            snapshot.validate(context)
            snapshot.grounded = object
        }
    }

    @discardableResult
    func refresh(_ id: UUID, match: GroundedMatch?, in context: DesktopContext) -> Bool {
        state.withLock { snapshot in
            guard snapshot.context == context, let old = snapshot.grounded, old.id == id else { return false }
            guard let match, context.frame.contains(match.screenPoint) else {
                snapshot.grounded = nil
                return false
            }
            var current = TrackedObject(in: context, role: old.role, text: old.text,
                                        frame: match.screenBounds, confidence: Float(match.confidence),
                                        activationPoint: match.screenPoint)
            current.id = id
            snapshot.grounded = current
            return true
        }
    }

    public func invalidate() {
        state.withLock { $0 = Snapshot() }
    }

    /// Snapshot the currently grounded control for an observation's ID table.
    /// Dispatch resolves it again by identity after any network round trip.
    func grounded(in context: DesktopContext, maxAgeMs: Double = 2_000) -> TrackedObject? {
        state.withLock { snapshot in
            guard snapshot.context == context, let item = snapshot.grounded,
                  MachClock.elapsedMs(since: item.lastVerifiedNs) <= maxAgeMs else { return nil }
            return item
        }
    }

    /// Reuse a verified observation without another walk of the accessibility
    /// tree. The caller supplies the current window, so changes invalidate it.
    public func resolve(_ label: String, in context: DesktopContext, maxAgeMs: Double = 2_000) -> TrackedObject? {
        state.withLock { snapshot in
            snapshot.validate(context)
            if let item = snapshot.grounded, MachClock.elapsedMs(since: item.lastVerifiedNs) <= maxAgeMs,
               DesktopStateEngine.match(label, among: [item]) != nil { return item }
            for source in [Source.accessibility, .ocr] {
                let fresh = (snapshot.items[source] ?? []).filter {
                    MachClock.elapsedMs(since: $0.lastVerifiedNs) <= maxAgeMs
                }
                if let match = DesktopStateEngine.match(label, among: fresh) { return match }
            }
            return nil
        }
    }
}

public enum DesktopStateEngine {
    public enum Failure: LocalizedError {
        case noWindow, untrusted, staleWindow, unreadableTree, offDisplay

        public var errorDescription: String? {
            switch self {
            case .noWindow: return "No visible frontmost application window was found."
            case .untrusted: return "Accessibility access is required to inspect controls."
            case .staleWindow: return "The focused window changed during inspection."
            case .unreadableTree: return "The focused window did not expose an accessibility tree."
            case .offDisplay: return "The frontmost window is outside the captured image."
            }
        }
    }

    static let roles: Set<String> = [
        kAXButtonRole, kAXRadioButtonRole, kAXCheckBoxRole, kAXMenuButtonRole, kAXPopUpButtonRole,
        kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, kAXMenuItemRole, kAXDisclosureTriangleRole,
        "AXLink", "AXSwitch", kAXSearchFieldSubrole, kAXSliderRole, kAXRowRole, "AXTab", kAXIncrementorRole, kAXColorWellRole
    ]

    static func focusedWindow(_ pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        for key in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(app, key as CFString, &value) == .success,
               let value, CFGetTypeID(value) == AXUIElementGetTypeID() {
                return (value as! AXUIElement)
            }
        }
        return nil
    }

    /// Batch reads to avoid a round trip to the target application per attribute.
    static func read(_ element: AXUIElement, _ keys: [String], timeout: Float = 0.15) -> [AnyObject]? {
        AXUIElementSetMessagingTimeout(element, timeout)
        var result: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &result) == .success,
              let values = result as? [AnyObject], values.count == keys.count else { return nil }
        return values
    }

    static func frame(_ values: [AnyObject]) -> CGRect? {
        var point = CGPoint.zero
        var size = CGSize.zero
        guard CFGetTypeID(values[0]) == AXValueGetTypeID(), CFGetTypeID(values[1]) == AXValueGetTypeID(),
              AXValueGetValue(values[0] as! AXValue, .cgPoint, &point),
              AXValueGetValue(values[1] as! AXValue, .cgSize, &size),
              point.x.isFinite, point.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: point, size: size)
    }

    /// Match AX geometry against the public window list. The latter also works for OCR without AX trust.
    public static func frontmost() throws -> DesktopContext {
        guard let app = NSWorkspace.shared.frontmostApplication else { throw Failure.noWindow }
        let pid = app.processIdentifier
        let name = app.localizedName ?? ""
        var axFrame: CGRect?
        var isSheet = false
        var title = ""
        if AXIsProcessTrusted(), let window = focusedWindow(pid),
           let values = read(window, [kAXPositionAttribute, kAXSizeAttribute, kAXTitleAttribute, kAXRoleAttribute]) {
            axFrame = frame(values)
            title = values[2] as? String ?? ""
            isSheet = values[3] as? String == kAXSheetRole
        }

        if let window = visibleWindow(pid: pid, matching: axFrame, sheet: isSheet) {
            return DesktopContext(appPID: pid, windowID: window.id, frame: window.frame,
                                  title: title.isEmpty ? window.title : title, appName: name,
                                  appBundleId: app.bundleIdentifier ?? "")
        }
        if let axFrame {
            return DesktopContext(appPID: pid, windowID: kCGNullWindowID, frame: axFrame,
                                  title: title, appName: name, appBundleId: app.bundleIdentifier ?? "")
        }
        throw Failure.noWindow
    }

    /// A foreground application can be active without a document window.
    /// The null ID permits app-level commands, never window-bound clicks.
    static func frontmostOrDesktop() throws -> DesktopContext {
        do { return try frontmost() }
        catch Failure.noWindow {
            guard let app = NSWorkspace.shared.frontmostApplication else { throw Failure.noWindow }
            return DesktopContext(appPID: app.processIdentifier, windowID: kCGNullWindowID,
                                  frame: CGDisplayBounds(CGMainDisplayID()), appName: app.localizedName ?? "",
                                  appBundleId: app.bundleIdentifier ?? "")
        }
    }

    /// On a cache hit, validate against the frontmost app and its top window
    /// without waiting on that app's AX event loop. Require exact geometry and
    /// title here. A mismatch falls back to AX, as does every input dispatch.
    static func isCurrent(_ context: DesktopContext) -> Bool {
        guard context.windowID != kCGNullWindowID,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == context.appPID,
              let window = visibleWindow(pid: context.appPID, matching: nil) else { return false }
        return window.id == context.windowID && window.frame == context.frame && window.title == context.title
    }

    private static func visibleWindow(pid: pid_t, matching frame: CGRect?, sheet: Bool = false)
        -> (id: CGWindowID, frame: CGRect, title: String)? {
        // Lazy dictionary bridging avoids copying unrelated windows' metadata.
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                 kCGNullWindowID) as? [NSDictionary] ?? []
        for entry in windows {
            guard entry[kCGWindowOwnerPID] as? pid_t == pid,
                  let layer = entry[kCGWindowLayer] as? Int,
                  layer == 0 || (frame != nil && (3...19).contains(layer)),
                  let id = entry[kCGWindowNumber] as? CGWindowID,
                  let bounds = entry[kCGWindowBounds] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), !rect.isEmpty else { continue }
            // AXSheet reports its inner content. The composited surface can
            // include a title area and broad transparent margins. Bind only
            // to the actual same-process mouse receiver at the sheet center.
            if let frame, !sameBounds(frame, rect) {
                guard sheet, rect.contains(frame), entry[kCGWindowAlpha] as? Double != 0 else { continue }
                let hit = CGPoint(x: frame.midX, y: CGDisplayBounds(CGMainDisplayID()).height - frame.midY)
                guard NSWindow.windowNumber(at: hit, belowWindowWithWindowNumber: 0) == Int(id) else { continue }
            }
            return (id, rect, entry[kCGWindowName] as? String ?? "")
        }
        return nil
    }

    private static func sameBounds(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) <= 1 && abs(lhs.minY - rhs.minY) <= 1 &&
        abs(lhs.width - rhs.width) <= 1 && abs(lhs.height - rhs.height) <= 1
    }

    /// A single AX hit test plus batched attributes avoids a full tree walk on
    /// repeat commands. Resolve a child glyph to its enclosing control.
    static func liveControl(at point: CGPoint, in context: DesktopContext, role: String) -> TrackedObject? {
        liveNode(at: point, in: context, role: role)?.target
    }

    /// A direct native press must bind to the same control under the live
    /// hit point. Never carry a handle in the cross-observation cache.
    static func liveHandle(at point: CGPoint, in context: DesktopContext, role: String? = nil) -> AXUIElement? {
        liveNode(at: point, in: context, role: role)?.handle
    }

    private static func liveNode(at point: CGPoint, in context: DesktopContext, role: String?)
        -> (target: TrackedObject, handle: AXUIElement)? {
        guard context.frame.contains(point), role.map(roles.contains) ?? true, AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(context.appPID)
        AXUIElementSetMessagingTimeout(app, 0.05)
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &element) == .success
        else { return nil }
        let keys = [kAXPositionAttribute, kAXSizeAttribute, kAXRoleAttribute, kAXEnabledAttribute,
                    kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXParentAttribute]
        for _ in 0..<4 {
            guard let current = element, let values = read(current, keys) else { return nil }
            if let actual = values[2] as? String, roles.contains(actual), role == nil || actual == role {
                guard values[3] as? Bool == true, let bounds = frame(values), bounds.contains(point) else { return nil }
                let label = values[4...6].compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first(where: { !$0.isEmpty }) ?? ""
                if role != nil && label.isEmpty { return nil }
                let item = TrackedObject(in: context, role: actual, text: label, frame: bounds, confidence: 1)
                return (item, current)
            }
            guard CFGetTypeID(values[7]) == AXUIElementGetTypeID() else { return nil }
            element = (values[7] as! AXUIElement)
        }
        return nil
    }

    /// Bounded breadth-first traversal. Avoid reading editable values or password contents.
    public static func accessibilityTargets(in context: DesktopContext, budgetMs: Double = 750) throws -> [TrackedObject] {
        guard AXIsProcessTrusted() else { throw Failure.untrusted }
        guard let window = focusedWindow(context.appPID) else { throw Failure.unreadableTree }
        let keys = [kAXPositionAttribute, kAXSizeAttribute, kAXRoleAttribute, kAXEnabledAttribute,
                    kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXChildrenAttribute]
        let start = MachClock.nowNanos()
        let limit = 2_048
        var queue = [window]
        var targets: [TrackedObject] = []
        var index = 0
        while index < queue.count, MachClock.elapsedMs(since: start) < budgetMs {
            try Task.checkCancellation()
            let element = queue[index]
            index += 1
            guard let values = read(element, keys) else {
                if index == 1 { throw Failure.unreadableTree }
                continue
            }
            if let children = values[7] as? [AXUIElement], queue.count < limit {
                queue.append(contentsOf: children.prefix(limit - queue.count))
            }
            guard let role = values[2] as? String, roles.contains(role),
                  values[3] as? Bool != false, let bounds = frame(values),
                  context.frame.contains(CGPoint(x: bounds.midX, y: bounds.midY)) else { continue }
            let labels = values[4...6].compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            targets.append(TrackedObject(in: context, role: role, text: labels.first ?? "", frame: bounds,
                                         confidence: 1, alternateLabels: Array(labels.dropFirst())))
        }
        guard try frontmost() == context else { throw Failure.staleWindow }
        return targets
    }

    /// Crop before recognition. Vision and Core Image use a bottom-left origin.
    public static func recognizeText(_ buffer: CVPixelBuffer, in context: DesktopContext,
                                     level: VNRequestTextRecognitionLevel = .fast,
                                     screenRect: (CGRect) -> CGRect) throws -> [TrackedObject] {
        let image = CIImage(cvPixelBuffer: buffer)
        let display = screenRect(image.extent)
        let visible = context.frame.intersection(display)
        guard !visible.isEmpty else { throw Failure.offDisplay }
        let sx = image.extent.width / display.width
        let sy = image.extent.height / display.height
        let pixels = CGRect(x: (visible.minX - display.minX) * sx, y: (visible.minY - display.minY) * sy,
                            width: visible.width * sx, height: visible.height * sy)
            .integral.intersection(image.extent)
        let crop = CGRect(x: pixels.minX, y: image.extent.height - pixels.maxY,
                          width: pixels.width, height: pixels.height)
        let input = image.cropped(to: crop).transformed(by: .init(translationX: -crop.minX, y: -crop.minY))
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.usesLanguageCorrection = level == .accurate
        try VNImageRequestHandler(ciImage: input, orientation: .up).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let box = observation.boundingBox
            let rect = CGRect(x: pixels.minX + box.minX * pixels.width,
                              y: pixels.minY + (1 - box.maxY) * pixels.height,
                              width: box.width * pixels.width, height: box.height * pixels.height)
            let bounds = screenRect(rect).intersection(visible)
            guard !bounds.isEmpty else { return nil }
            return TrackedObject(in: context, role: "OCR", text: candidate.string,
                                 frame: bounds, confidence: candidate.confidence)
        }
    }

    /// Avoid picking an arbitrary control when multiple labels match the same request.
    public static func match(_ label: String, among targets: [TrackedObject]) -> TrackedObject? {
        func canonical(_ text: String) -> String {
            text.trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
        }
        let query = canonical(label)
        guard !query.isEmpty else { return nil }
        let matches = targets.filter { target in
            canonical(target.text) == query || target.alternateLabels.contains { canonical($0) == query }
        }
        guard let best = matches.max(by: { $0.confidence < $1.confidence }),
              matches.allSatisfy({ $0.frame.intersects(best.frame) }) else { return nil }
        return best
    }
}

/// A direct set replaces the entire value. Ordinary typing can use it only
/// for an empty text control. A replacement must match the complete prior
/// value supplied by the observation, never a truncated prefix.
package enum AXValueEdit: Equatable {
    case text(String)
    case number(Double)

    package static func prepare(_ string: String, role: String, old: String,
                                replace: Bool, expectedOldValue: String?,
                                minimum: Double? = nil, maximum: Double? = nil) throws -> AXValueEdit? {
        guard !string.isEmpty, string.utf8.count <= 4096,
              string.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            throw InputGuardBlocked(reason: "Invalid value for an editable control.")
        }
        if replace || expectedOldValue != nil {
            guard let expectedOldValue, expectedOldValue == old else {
                throw InputGuardBlocked(reason: "The control value changed before replacement.")
            }
        }
        if !replace && !old.isEmpty {
            return nil
        }
        switch role {
        case kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, kAXSearchFieldSubrole:
            return .text(string)
        case kAXSliderRole, kAXIncrementorRole:
            guard replace, let value = Double(string), value.isFinite,
                  minimum.map({ $0 <= value }) ?? true, maximum.map({ $0 >= value }) ?? true else {
                throw InputGuardBlocked(reason: "The requested control value is outside its allowed range.")
            }
            return .number(value)
        default: return nil
        }
    }

    var payload: CFTypeRef {
        switch self {
        case .text(let text): return text as CFString
        case .number(let number): return NSNumber(value: number)
        }
    }

    func matches(_ value: AnyObject?) -> Bool {
        switch self {
        case .text(let text): return value as? String == text
        case .number(let number): return (value as? NSNumber)?.doubleValue == number
        }
    }
}
