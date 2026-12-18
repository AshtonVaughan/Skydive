import AppKit
import ApplicationServices
import MachShared
import Synchronization

/// A single goal owns its ID space. Reordering the tree or moving focus does
/// not renumber controls, and a different goal cannot reuse a live AX handle.
package final class UniversalAppObserver: Sendable {
    package struct Element: Codable, Equatable, Sendable {
        package let id: Int
        package let label: String
        package let role: String
        package let value: String?
        package let focused: Bool
        package let frame: CGRect
        /// Center relative to the supplied window image. Menus live on a
        /// separate surface and must be pressed by ID, never by image point.
        package let center: [Int]
        package let screenCenter: [Int]
        package var menu: Bool { role == kAXMenuBarItemRole || role == kAXMenuItemRole }
    }

    package struct Snapshot: Codable, Sendable {
        package let appName: String
        package let bundleID: String
        package let pid: pid_t
        package let windowID: CGWindowID
        package let windowTitle: String
        package let windowFrame: CGRect
        package let runningApps: [String]
        package let menuBar: [String]
        package let openMenuItems: [String]
        package let elements: [Element]
        package let ocr: [Element]
        package let focused: Element?
        package let secureFocus: Bool
        package let modal: Bool
        package let fingerprint: String
        /// Concise visible readouts (static text and numeric values) such as a
        /// calculator display, slider value or URL. Never read from secure fields.
        package var readouts: [String] = []
        /// Other on-screen windows as "App · Title (quadrant)", for cross-app goals.
        package var visibleWindows: [String] = []

        private enum CodingKeys: String, CodingKey {
            case appName, bundleID, pid, windowID, windowTitle, windowFrame, runningApps, menuBar,
                 openMenuItems, elements, ocr, focused, secureFocus, modal, fingerprint, readouts, visibleWindows
        }

        package init(appName: String, bundleID: String, pid: pid_t, windowID: CGWindowID, windowTitle: String,
                     windowFrame: CGRect, runningApps: [String], menuBar: [String], openMenuItems: [String],
                     elements: [Element], ocr: [Element], focused: Element?, secureFocus: Bool, modal: Bool,
                     fingerprint: String, readouts: [String] = [], visibleWindows: [String] = []) {
            self.appName = appName
            self.bundleID = bundleID
            self.pid = pid
            self.windowID = windowID
            self.windowTitle = windowTitle
            self.windowFrame = windowFrame
            self.runningApps = runningApps
            self.menuBar = menuBar
            self.openMenuItems = openMenuItems
            self.elements = elements
            self.ocr = ocr
            self.focused = focused
            self.secureFocus = secureFocus
            self.modal = modal
            self.fingerprint = fingerprint
            self.readouts = readouts
            self.visibleWindows = visibleWindows
        }

        package init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            appName = try c.decode(String.self, forKey: .appName)
            bundleID = try c.decode(String.self, forKey: .bundleID)
            pid = try c.decode(pid_t.self, forKey: .pid)
            windowID = try c.decode(CGWindowID.self, forKey: .windowID)
            windowTitle = try c.decode(String.self, forKey: .windowTitle)
            windowFrame = try c.decode(CGRect.self, forKey: .windowFrame)
            runningApps = try c.decode([String].self, forKey: .runningApps)
            menuBar = try c.decode([String].self, forKey: .menuBar)
            openMenuItems = try c.decode([String].self, forKey: .openMenuItems)
            elements = try c.decode([Element].self, forKey: .elements)
            ocr = try c.decode([Element].self, forKey: .ocr)
            focused = try c.decodeIfPresent(Element.self, forKey: .focused)
            secureFocus = try c.decode(Bool.self, forKey: .secureFocus)
            modal = try c.decode(Bool.self, forKey: .modal)
            fingerprint = try c.decode(String.self, forKey: .fingerprint)
            readouts = try c.decodeIfPresent([String].self, forKey: .readouts) ?? []
            visibleWindows = try c.decodeIfPresent([String].self, forKey: .visibleWindows) ?? []
        }

        /// Matches the synthesized layout; the two context lists appear only when non-empty.
        package func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(appName, forKey: .appName)
            try c.encode(bundleID, forKey: .bundleID)
            try c.encode(pid, forKey: .pid)
            try c.encode(windowID, forKey: .windowID)
            try c.encode(windowTitle, forKey: .windowTitle)
            try c.encode(windowFrame, forKey: .windowFrame)
            try c.encode(runningApps, forKey: .runningApps)
            try c.encode(menuBar, forKey: .menuBar)
            try c.encode(openMenuItems, forKey: .openMenuItems)
            try c.encode(elements, forKey: .elements)
            try c.encode(ocr, forKey: .ocr)
            try c.encodeIfPresent(focused, forKey: .focused)
            try c.encode(secureFocus, forKey: .secureFocus)
            try c.encode(modal, forKey: .modal)
            try c.encode(fingerprint, forKey: .fingerprint)
            if !readouts.isEmpty { try c.encode(readouts, forKey: .readouts) }
            if !visibleWindows.isEmpty { try c.encode(visibleWindows, forKey: .visibleWindows) }
        }

        package func element(_ id: Int) -> Element? {
            guard (1...60).contains(id) else { return nil }
            return elements.first { $0.id == id }
        }

        package func axChanged(from before: Self) -> Bool {
            pid != before.pid || windowID != before.windowID || windowTitle != before.windowTitle ||
            windowFrame != before.windowFrame || focused != before.focused || secureFocus != before.secureFocus ||
            modal != before.modal || menuBar != before.menuBar || openMenuItems != before.openMenuItems ||
            elements.sorted { $0.id < $1.id } != before.elements.sorted { $0.id < $1.id }
        }
    }

    package init() {}

    private struct WindowKey: Hashable {
        let pid: pid_t
        let window: CGWindowID
    }
    private let prior = Mutex<[WindowKey: [Element]]>([:])

    static func normalized(_ point: CGPoint, in bounds: CGRect) -> [Int] {
        func unit(_ value: CGFloat) -> Int { Int((max(0, min(1, value)) * 1000).rounded()) }
        return [unit((point.x - bounds.minX) / bounds.width), unit((point.y - bounds.minY) / bounds.height)]
    }

    private static func element(_ item: TrackedObject, context: DesktopContext, id: Int,
                                value: String? = nil, focused: Bool = false) -> Element {
        let point = item.activationPoint
        var display = CGMainDisplayID(), count: UInt32 = 0
        _ = CGGetDisplaysWithPoint(point, 1, &display, &count)
        let screen = CGDisplayBounds(count > 0 ? display : CGMainDisplayID())
        let scope = item.role == kAXMenuBarItemRole || item.role == kAXMenuItemRole ? screen : context.frame
        return Element(id: id, label: String(item.text.prefix(120)), role: item.role, value: value,
                       focused: focused, frame: item.frame, center: normalized(point, in: scope),
                       screenCenter: normalized(point, in: screen))
    }

    /// Reserve existing IDs before allocating slots for newcomers. Match
    /// repeated labels by nearest position, independently of traversal order.
    private func assign(_ nodes: [Node], in context: DesktopContext) -> [Element] {
        let key = WindowKey(pid: context.appPID, window: context.windowID)
        return prior.withLock { table in
            let previous = table[key] ?? []
            var ids = Array(repeating: 0, count: nodes.count)
            var available = Set(1...60)
            for (i, node) in nodes.enumerated() {
                let item = node.item
                let label = String(item.text.prefix(120))
                let candidates = previous.filter {
                    available.contains($0.id) && $0.role == item.role && $0.label == label
                }
                func distance(_ match: Element) -> CGFloat {
                    hypot(match.frame.midX - item.frame.midX, match.frame.midY - item.frame.midY)
                }
                if let match = candidates.min(by: { distance($0) < distance($1) }) {
                    ids[i] = match.id
                    available.remove(match.id)
                }
            }
            var slots = available.sorted().makeIterator()
            let result = nodes.enumerated().map { i, node in
                Self.element(node.item, context: context, id: ids[i] != 0 ? ids[i] : slots.next()!,
                             value: node.value, focused: node.focused)
            }
            if table.count >= 32, table[key] == nil, let oldest = table.keys.first {
                table.removeValue(forKey: oldest)
            }
            table[key] = result
            return result
        }
    }

    package struct Node {
        let handle: AXUIElement
        let item: TrackedObject
        let value: String?
        let focused: Bool
        let enabled: Bool
        let secure: Bool
        let selected: Bool

        package init(handle: AXUIElement, item: TrackedObject, value: String? = nil, focused: Bool = false,
                     enabled: Bool = true, secure: Bool = false, selected: Bool = false) {
            self.handle = handle
            self.item = item
            self.value = value
            self.focused = focused
            self.enabled = enabled
            self.secure = secure
            self.selected = selected
        }

        var isMenu: Bool { item.role == kAXMenuBarItemRole || item.role == kAXMenuItemRole }

        private static let tickingRoles: Set<String> = [
            kAXProgressIndicatorRole, kAXValueIndicatorRole, kAXBusyIndicatorRole,
            "AXWebArea", "AXGroup", "AXStaticText"
        ]

        func agrees(with other: Node) -> Bool {
            let allowValueDrift = Self.tickingRoles.contains(item.role) ||
                (item.role == kAXSliderRole && ((value?.contains(":") == true) || (other.value?.contains(":") == true)))
            return CFEqual(handle, other.handle) && item.frame == other.item.frame && item.role == other.item.role &&
                item.text == other.item.text && (allowValueDrift || value == other.value) &&
                !secure && !other.secure && other.enabled
        }
    }

    package struct Discovery {
        package init() {}
        package var controls: [Node] = []
        package var bars: [Node] = []
        package var items: [Node] = []
        package var focused: Node?
        package var secureFocus = false
        var masked: [CGRect] = []
        package var modal = false
        /// Visible static-text readouts gathered during the AX walk (never secure).
        package var readouts: [String] = []
        var opening: [String] { items.map(\.item.text) }
    }

    package struct Result {
        package let snapshot: Snapshot
        let byID: [Int: Node]
        let controls: [TrackedObject]
        let focus: Node?
        let masked: [CGRect]
    }

    private static func isBrowserContext(_ context: DesktopContext) -> Bool {
        let bundle = context.appBundleId.lowercased()
        let name = context.appName.lowercased()
        return ["safari", "chrome", "brave", "edgemac", "firefox", "thebrowser"].contains {
            bundle.contains($0) || name.contains($0)
        }
    }

    /// Guarantee browser address bars (Smart Search Field / Address and Search)
    /// and top toolbar navigation buttons (Back, Forward, Reload, New Tab) stay
    /// in top-ranked AX slots even on dense web pages.
    private static func browserChromePriority(_ node: Node, in context: DesktopContext) -> CGFloat? {
        guard !node.focused else { return nil }
        let inTopToolbar = node.item.frame.midY <= context.frame.minY + 130
        guard inTopToolbar else { return nil }
        let labels = ([node.item.text] + node.item.alternateLabels).map { $0.lowercased() }
        let role = node.item.role
        let isAddressRole = role == kAXTextFieldRole || role == kAXComboBoxRole || role == kAXSearchFieldSubrole
        if isAddressRole && labels.contains(where: { label in
            label.contains("smart search") || label.contains("address") ||
            label.contains("search or enter website") || label.contains("location") || label.contains("url")
        }) {
            return -500
        }
        let isToolbarButton = role == kAXButtonRole || role == kAXMenuButtonRole || role == kAXPopUpButtonRole
        if isToolbarButton {
            let navLabels = ["back", "forward", "reload", "refresh", "stop", "new tab",
                             "show sidebar", "hide sidebar", "share", "show tab overview", "downloads"]
            if labels.contains(where: { label in
                navLabels.contains(where: { label == $0 || label.hasPrefix($0 + " ") })
            }) {
                let xOrder = max(0, node.item.frame.minX - context.frame.minX) * 0.01
                return -300 + xOrder
            }
        }
        return nil
    }

    package func summarize(_ discovery: Discovery, context: DesktopContext, words: [TrackedObject],
                           fingerprint: String) -> Result {
        let focus = discovery.focused
        let target = focus?.item.activationPoint ?? CGEvent(source: nil)?.location ??
            CGPoint(x: context.frame.midX, y: context.frame.midY)
        let prioritizeBrowser = Self.isBrowserContext(context)
        func score(_ node: Node) -> CGFloat {
            if node.focused { return -1000 }
            if prioritizeBrowser, let chromeScore = Self.browserChromePriority(node, in: context) {
                return chromeScore
            }
            let p = node.item.activationPoint
            return hypot(target.x - p.x, target.y - p.y)
        }
        let controls = discovery.controls.filter { $0.enabled && !$0.secure }.sorted { score($0) < score($1) }
        let menus = (discovery.items + discovery.bars).filter(\.enabled)
        let capacity = max(1, 60 - min(menus.count, discovery.items.isEmpty ? 12 : 50))
        let ranked = Array((Array(controls.prefix(capacity)) + menus + Array(controls.dropFirst(capacity))).prefix(60))
        let elements = assign(ranked, in: context)
        let byID = Dictionary(uniqueKeysWithValues: zip(elements.map(\.id), ranked))
        let focused = elements.first(where: \.focused)
        let apps = NSWorkspace.shared.runningApplications.compactMap {
            $0.activationPolicy == .regular ? $0.localizedName : nil
        }
        let ocr = words.prefix(80).enumerated().map {
            Self.element($0.element, context: context, id: $0.offset + 61)
        }
        let snapshot = Snapshot(appName: context.appName, bundleID: context.appBundleId, pid: context.appPID,
                                windowID: context.windowID, windowTitle: context.title, windowFrame: context.frame,
                                runningApps: Set(apps).sorted(), menuBar: discovery.bars.map(\.item.text),
                                openMenuItems: discovery.opening, elements: elements, ocr: ocr, focused: focused,
                                secureFocus: discovery.secureFocus, modal: discovery.modal, fingerprint: fingerprint,
                                readouts: Self.readouts(discovery.readouts, elements: elements),
                                visibleWindows: Self.visibleWindows(focusedWindow: context.windowID))
        return Result(snapshot: snapshot, byID: byID, controls: ranked.filter { !$0.isMenu }.map(\.item),
                      focus: focus, masked: discovery.masked)
    }

    private static let nodeKeys = [
        kAXPositionAttribute, kAXSizeAttribute, kAXRoleAttribute, kAXEnabledAttribute, kAXTitleAttribute,
        kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXSubroleAttribute, kAXFocusedAttribute,
        kAXHiddenAttribute, kAXSelectedAttribute, kAXModalAttribute, "AXProtectedContent"
    ]

    private static func attributes(_ element: AXUIElement, _ keys: [String]) -> [AnyObject]? {
        DesktopStateEngine.read(element, keys, timeout: 0.05)
    }

    private static func child(_ element: AXUIElement, _ key: String) -> AXUIElement? {
        guard let ref = attributes(element, [key])?.first, CFGetTypeID(ref) == AXUIElementGetTypeID()
        else { return nil }
        return (ref as! AXUIElement)
    }

    private static func secure(_ fields: [AnyObject]) -> Bool {
        fields[7] as? String == kAXSecureTextFieldSubrole || fields[12] as? Bool == true ||
        fields[2] as? String == kAXSecureTextFieldSubrole
    }

    /// Read values separately after ruling out protected text. Static labels
    /// are metadata, never a fallback for the contents of a secure edit box.
    private static func node(_ ref: AXUIElement, fields: [AnyObject], context: DesktopContext,
                             focused: Bool = false) -> Node? {
        guard let role = fields[2] as? String, let rect = DesktopStateEngine.frame(fields),
              fields[9] as? Bool != true else { return nil }
        let protected = secure(fields)
        let labels = fields[4...6].compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let editable = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, kAXCheckBoxRole, kAXSliderRole,
                        kAXPopUpButtonRole, kAXRadioButtonRole, kAXIncrementorRole, "AXSwitch"]
        var preview: String?
        if !protected, editable.contains(role), let value = attributes(ref, [kAXValueAttribute])?.first {
            if let text = value as? String { preview = String(text.prefix(120)) }
            else if let number = value as? NSNumber { preview = number.stringValue }
        }
        let search = role == kAXTextFieldRole && fields[7] as? String == kAXSearchFieldSubrole
        let item = TrackedObject(in: context, role: search ? kAXSearchFieldSubrole : role,
                                 text: protected ? "" : (labels.first ?? ""),
                                 frame: rect, confidence: 1,
                                 alternateLabels: protected ? [] : Array(labels.dropFirst()))
        return Node(handle: ref, item: item, value: preview, focused: focused || fields[8] as? Bool == true,
                    enabled: fields[3] as? Bool != false, secure: protected, selected: fields[10] as? Bool == true)
    }

    static func focus(in context: DesktopContext) -> (node: Node?, secure: Bool) {
        guard AXIsProcessTrusted(), let ref = child(AXUIElementCreateApplication(context.appPID), kAXFocusedUIElementAttribute),
              let fields = attributes(ref, nodeKeys) else { return (nil, false) }
        return (node(ref, fields: fields, context: context, focused: true), secure(fields))
    }

    private static func hit(at point: CGPoint, pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success else { return nil }
        return hit
    }

    static func validate(_ observed: Node, context: DesktopContext) throws -> Node {
        guard try DesktopStateEngine.frontmostOrDesktop() == context,
              let fields = attributes(observed.handle, nodeKeys),
              let live = node(observed.handle, fields: fields, context: context), observed.agrees(with: live)
        else { throw DesktopStateEngine.Failure.staleWindow }
        var ref = hit(at: live.item.activationPoint, pid: context.appPID)
        for _ in 0..<8 {
            guard let current = ref else { break }
            if CFEqual(current, observed.handle) { return live }
            ref = child(current, kAXParentAttribute)
        }
        throw DesktopStateEngine.Failure.staleWindow
    }

    // MARK: Readouts, window inventory and hybrid OCR

    static let readoutLimit = 25

    /// Returns a concise single-line readout, or nil for long prose and
    /// token-like strings that could be credentials.
    static func readout(_ raw: String, label: String? = nil) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 80, !text.contains(where: \.isNewline),
              !text.unicodeScalars.contains(where: { $0 == "\u{2022}" || $0 == "\u{25CF}" }) else { return nil }
        let words = text.split(separator: " ")
        if words.count == 1, text.count >= 20, text.contains(where: \.isLetter), text.contains(where: \.isNumber),
           !text.contains("/"), !text.contains(".") { return nil }
        guard let label, !label.isEmpty, label.caseInsensitiveCompare(text) != .orderedSame, label.count <= 40
        else { return text }
        return label + ": " + text
    }

    /// Numeric readouts first, then other short text, then control values that
    /// are numeric or URL-like. Toggle states are already on elements.
    static func readouts(_ texts: [String], elements: [Element]) -> [String] {
        let toggles: Set<String> = [kAXCheckBoxRole, kAXRadioButtonRole, "AXSwitch", kAXMenuItemRole, kAXMenuBarItemRole]
        let values = elements.compactMap { element -> String? in
            guard !toggles.contains(element.role), let value = element.value,
                  value.contains(where: \.isNumber) || value.contains("://") || value.hasPrefix("www.")
            else { return nil }
            return readout(value, label: element.label)
        }
        var seen = Set<String>()
        let ordered = texts.filter { $0.contains(where: \.isNumber) } + values + texts.filter { !$0.contains(where: \.isNumber) }
        return Array(ordered.filter { seen.insert($0).inserted }.prefix(readoutLimit))
    }

    /// Up to 12 normal-layer on-screen windows from other processes and this
    /// app's other windows, labeled with the quadrant of their display.
    static func visibleWindows(focusedWindow: CGWindowID) -> [String] {
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [NSDictionary] ?? []
        let me = getpid()
        var seen = Set<String>()
        var result = [String]()
        for window in info where result.count < 12 {
            guard window[kCGWindowLayer] as? Int == 0, window[kCGWindowOwnerPID] as? pid_t != me,
                  (window[kCGWindowAlpha] as? Double ?? 1) > 0.05,
                  let owner = (window[kCGWindowOwnerName] as? String)?.trimmingCharacters(in: .whitespaces),
                  !owner.isEmpty, let dictionary = window[kCGWindowBounds] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dictionary),
                  bounds.width >= 80, bounds.height >= 60 else { continue }
            let title = ((window[kCGWindowName] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var line = title.isEmpty ? owner : owner + " · " + String(title.prefix(60))
            line += " (" + quadrant(of: bounds) + ")"
            if window[kCGWindowNumber] as? CGWindowID == focusedWindow { line += " [focused]" }
            if seen.insert(line).inserted { result.append(line) }
        }
        return result
    }

    private static func quadrant(of bounds: CGRect) -> String {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        var display = CGMainDisplayID(), count: UInt32 = 0
        _ = CGGetDisplaysWithPoint(center, 1, &display, &count)
        let screen = CGDisplayBounds(count > 0 ? display : CGMainDisplayID())
        guard screen.width > 0, screen.height > 0 else { return "center" }
        if bounds.width >= screen.width * 0.8, bounds.height >= screen.height * 0.8 { return "full" }
        let x = (center.x - screen.minX) / screen.width, y = (center.y - screen.minY) / screen.height
        if abs(x - 0.5) < 0.15, abs(y - 0.5) < 0.15 { return "center" }
        let horizontal = abs(x - 0.5) < 0.15 ? "" : (x < 0.5 ? "left" : "right")
        let vertical = abs(y - 0.5) < 0.15 ? "" : (y < 0.5 ? "top" : "bottom")
        return [vertical, horizontal].filter { !$0.isEmpty }.joined(separator: "-")
    }

    private static let visualBundles: [String] = [
        "org.blenderfoundation.blender", "com.adobe.photoshop", "com.adobe.illustrator", "com.figma.desktop",
        "com.adobe.premierepro", "com.adobe.aftereffects", "com.blackmagic-design.davinciresolve",
        "com.apple.finalcut", "com.apple.calculator", "com.apple.safari", "com.google.chrome",
        "com.brave.browser", "com.microsoft.edgemac", "company.thebrowser.browser", "org.mozilla.firefox",
        "com.apple.preview", "com.apple.iwork.numbers", "com.microsoft.excel", "com.apple.iwork.keynote",
        "com.apple.iwork.pages", "com.microsoft.vscode", "com.tinyspeck.slackmacgap", "com.hnc.discord",
        "notion.id", "com.spotify.client", "com.apple.freeform", "com.apple.notes", "com.electron."
    ]
    private static let visualNames = [
        "blender", "photoshop", "illustrator", "figma", "premiere", "davinci resolve", "final cut",
        "calculator", "safari", "chrome", "preview", "numbers", "excel", "keynote", "freeform", "notes", "electron"
    ]
    private static let electronCache = Mutex<[String: Bool]>([:])

    /// Canvas, pro-media, browser, spreadsheet, calculator and Electron apps
    /// draw most labels and readouts without exposing them through AX.
    package static func isVisualApp(bundleID: String, appName: String) -> Bool {
        let bundle = bundleID.lowercased(), name = appName.lowercased()
        if visualBundles.contains(where: { bundle == $0 || bundle.hasPrefix($0.hasSuffix(".") ? $0 : $0 + ".") }) ||
            visualNames.contains(where: name.contains) { return true }
        guard !bundle.isEmpty else { return false }
        if let known = electronCache.withLock({ $0[bundle] }) { return known }
        let electron = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID).map {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent(
                "Contents/Frameworks/Electron Framework.framework").path)
        } ?? false
        electronCache.withLock { cache in
            if cache.count >= 128 { cache.removeAll() }
            cache[bundle] = electron
        }
        return electron
    }

    /// Like `ocr`, but also reads text in visual apps whose AX tree is dense
    /// yet unlabeled (canvases, browsers, readouts). Secure rects stay masked.
    package static func hybridOCR(_ buffer: CVPixelBuffer, in context: DesktopContext, controlCount: Int,
                                  bundleID: String, appName: String, masking secure: [CGRect],
                                  screenRect: (CGRect) -> CGRect) throws -> [TrackedObject] {
        guard controlCount < 8 || isVisualApp(bundleID: bundleID, appName: appName) else { return [] }
        return try maskedText(buffer, in: context, masking: secure, screenRect: screenRect)
    }

    package static func ocr(_ buffer: CVPixelBuffer, in context: DesktopContext, controlCount: Int,
                            masking secure: [CGRect], screenRect: (CGRect) -> CGRect) throws -> [TrackedObject] {
        guard controlCount < 8 else { return [] }
        return try maskedText(buffer, in: context, masking: secure, screenRect: screenRect)
    }

    static func maskedText(_ buffer: CVPixelBuffer, in context: DesktopContext, masking secure: [CGRect],
                           screenRect: (CGRect) -> CGRect) throws -> [TrackedObject] {
        try DesktopStateEngine.recognizeText(buffer, in: context, level: .fast, screenRect: screenRect)
            .filter { word in !secure.contains(where: { $0.intersects(word.frame) }) }
    }

    static func discover(_ context: DesktopContext) async throws -> Discovery {
        var result = Discovery()
        guard AXIsProcessTrusted() else { return result }
        let focus = self.focus(in: context)
        result.focused = focus.node
        result.secureFocus = focus.secure
        if let node = focus.node, node.secure { result.masked.append(node.item.frame) }
        try discoverMenus(context, result: &result)
        guard let window = DesktopStateEngine.focusedWindow(context.appPID) else { return result }
        let start = MachClock.nowNanos()
        let keys = nodeKeys + [kAXVisibleChildrenAttribute, kAXChildrenAttribute]
        var queue = [window]
        var seen = Set<AXUIElement>()
        var index = 0
        while index < queue.count, MachClock.elapsedMs(since: start) < 120 {
            try Task.checkCancellation()
            let ref = queue[index]
            index += 1
            guard seen.insert(ref).inserted, let fields = attributes(ref, keys),
                  fields[9] as? Bool != true, let role = fields[2] as? String else { continue }
            let subrole = fields[7] as? String
            if fields[11] as? Bool == true || role == kAXSheetRole ||
                subrole == kAXDialogSubrole || subrole == kAXSystemDialogSubrole { result.modal = true }
            if secure(fields) {
                if let frame = DesktopStateEngine.frame(fields) { result.masked.append(frame) }
                if fields[8] as? Bool == true { result.secureFocus = true }
                continue
            }
            if queue.count < 2048 {
                let children: [AXUIElement]
                if let vis = fields[13] as? [AXUIElement], !vis.isEmpty {
                    children = vis
                } else {
                    children = (fields[14] as? [AXUIElement]) ?? []
                }
                if !children.isEmpty {
                    queue.append(contentsOf: children.prefix(2048 - queue.count))
                }
            }
            if role == kAXStaticTextRole, result.readouts.count < Self.readoutLimit * 2,
               let frame = DesktopStateEngine.frame(fields), context.frame.contains(CGPoint(x: frame.midX, y: frame.midY)),
               !result.masked.contains(where: { $0.intersects(frame) }),
               let value = attributes(ref, [kAXValueAttribute])?.first {
                let text = (value as? String) ?? (value as? NSNumber)?.stringValue
                let label = [fields[5], fields[4]].lazy.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespaces) }
                    .first { !$0.isEmpty }
                if let text, let line = Self.readout(text, label: label) { result.readouts.append(line) }
            }
            guard DesktopStateEngine.roles.contains(role), role != kAXMenuItemRole, fields[3] as? Bool != false,
                  let frame = DesktopStateEngine.frame(fields) else { continue }
            let center = CGPoint(x: frame.midX, y: frame.midY)
            guard context.frame.contains(center), onDisplay(center) else { continue }
            let isFocus = focus.node.map { CFEqual($0.handle, ref) } ?? false
            if let item = node(ref, fields: fields, context: context, focused: isFocus) { result.controls.append(item) }
        }
        if let focused = focus.node, focused.enabled, !focused.secure, DesktopStateEngine.roles.contains(focused.item.role),
           !focused.isMenu, context.frame.contains(focused.item.activationPoint),
           !result.controls.contains(where: { CFEqual($0.handle, focused.handle) }) {
            result.controls.append(focused)
        }
        return result
    }

    private static func onDisplay(_ point: CGPoint) -> Bool {
        var count: UInt32 = 0
        return CGGetDisplaysWithPoint(point, 0, nil, &count) == .success && count > 0
    }

    private static func discoverMenus(_ context: DesktopContext, result: inout Discovery) throws {
        let app = AXUIElementCreateApplication(context.appPID)
        var menus = [AXUIElement]()
        if let bar = child(app, kAXMenuBarAttribute),
           let titles = attributes(bar, [kAXChildrenAttribute])?.first as? [AXUIElement] {
            for ref in titles.prefix(32) {
                try Task.checkCancellation()
                guard let fields = attributes(ref, nodeKeys + [kAXChildrenAttribute]),
                      let entry = node(ref, fields: fields, context: context),
                      entry.item.role == kAXMenuBarItemRole, !entry.item.text.isEmpty else { continue }
                result.bars.append(entry)
                if entry.selected, let list = fields[13] as? [AXUIElement] { menus.append(contentsOf: list) }
            }
        }

        // Context menus and submenus can be separate windows unrelated to
        // the window's AXChildren. Discover only this app's on-screen menus.
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [NSDictionary] ?? []
        for window in windows {
            guard window[kCGWindowOwnerPID] as? pid_t == context.appPID,
                  let level = window[kCGWindowLayer] as? Int, level >= NSWindow.Level.popUpMenu.rawValue,
                  let dictionary = window[kCGWindowBounds] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dictionary) else { continue }
            var ref = hit(at: CGPoint(x: bounds.midX, y: bounds.midY), pid: context.appPID)
            for _ in 0..<4 {
                guard let current = ref, let fields = attributes(current, [kAXRoleAttribute, kAXParentAttribute]) else { break }
                if fields[0] as? String == kAXMenuRole { menus.append(current); break }
                guard CFGetTypeID(fields[1]) == AXUIElementGetTypeID() else { break }
                ref = (fields[1] as! AXUIElement)
            }
        }
        var seen = Set<AXUIElement>()
        for menu in menus.prefix(8) where seen.insert(menu).inserted {
            guard let fields = attributes(menu, [kAXVisibleChildrenAttribute, kAXChildrenAttribute]) else { continue }
            let items: [AXUIElement]
            if let vis = fields[0] as? [AXUIElement], !vis.isEmpty {
                items = vis
            } else if let all = fields[1] as? [AXUIElement] {
                items = all
            } else {
                continue
            }
            for ref in items.prefix(80) where seen.insert(ref).inserted {
                try Task.checkCancellation()
                guard let values = attributes(ref, nodeKeys),
                      let entry = node(ref, fields: values, context: context),
                      entry.item.role == kAXMenuItemRole, !entry.item.text.isEmpty,
                      onDisplay(entry.item.activationPoint) else { continue }
                result.items.append(entry)
            }
        }
    }
}
