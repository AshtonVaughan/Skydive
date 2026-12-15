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

        func agrees(with other: Node) -> Bool {
            CFEqual(handle, other.handle) && item.frame == other.item.frame && item.role == other.item.role &&
            item.text == other.item.text && value == other.value && !secure && !other.secure && other.enabled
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
        var opening: [String] { items.map(\.item.text) }
    }

    package struct Result {
        package let snapshot: Snapshot
        let byID: [Int: Node]
        let controls: [TrackedObject]
        let focus: Node?
        let masked: [CGRect]
    }

    package func summarize(_ discovery: Discovery, context: DesktopContext, words: [TrackedObject],
                           fingerprint: String) -> Result {
        let focus = discovery.focused
        let target = focus?.item.activationPoint ?? CGEvent(source: nil)?.location ??
            CGPoint(x: context.frame.midX, y: context.frame.midY)
        func distance(_ node: Node) -> CGFloat {
            let p = node.item.activationPoint
            return node.focused ? -1 : hypot(target.x - p.x, target.y - p.y)
        }
        let controls = discovery.controls.filter { $0.enabled && !$0.secure }.sorted { distance($0) < distance($1) }
        let menus = (discovery.items + discovery.bars).filter(\.enabled)
        let capacity = max(1, 60 - min(menus.count, discovery.items.isEmpty ? 12 : 50))
        let ranked = Array((Array(controls.prefix(capacity)) + menus + Array(controls.dropFirst(capacity))).prefix(60))
        let elements = assign(ranked, in: context)
        let byID = Dictionary(uniqueKeysWithValues: zip(elements.map(\.id), ranked))
        let focused = elements.first(where: \.focused) ?? focus.flatMap {
            $0.secure ? nil : Self.element($0.item, context: context, id: 0, value: $0.value, focused: true)
        }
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
                                secureFocus: discovery.secureFocus, modal: discovery.modal, fingerprint: fingerprint)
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
            if queue.count < 2048, let children = (fields[13] as? [AXUIElement]) ?? (fields[14] as? [AXUIElement]) {
                queue.append(contentsOf: children.prefix(2048 - queue.count))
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
            guard let fields = attributes(menu, [kAXVisibleChildrenAttribute, kAXChildrenAttribute]),
                  let items = (fields[0] as? [AXUIElement]) ?? (fields[1] as? [AXUIElement]) else { continue }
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
