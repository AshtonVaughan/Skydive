import AppKit
import ApplicationServices

public enum WindowLayout: String, CaseIterable, Sendable {
    case left, right, topLeft = "top-left", topRight = "top-right"
    case bottomLeft = "bottom-left", bottomRight = "bottom-right", full, center, grid
}

/// The frame uses global, top-left Quartz points, as in DesktopContext.
/// Display indices follow NSScreen.screens, starting with the primary display at zero.
public struct VisibleWindowInfo: Codable, Sendable {
    public let appName: String
    public let pid: pid_t
    public let windowID: CGWindowID
    public let title: String
    public let frame: CGRect
    public let displayIndex: Int
    public let quadrant: String

    public init(appName: String, pid: pid_t, windowID: CGWindowID, title: String,
                frame: CGRect, displayIndex: Int, quadrant: String) {
        self.appName = appName
        self.pid = pid
        self.windowID = windowID
        self.title = title
        self.frame = frame
        self.displayIndex = displayIndex
        self.quadrant = quadrant
    }
}

public enum WindowManager {
    public enum Failure: LocalizedError {
        case invalidDisplay, invalidCount, noMatch, inaccessibleWindow, constrainedFrame, activation
        case accessibility(String, AXError)

        public var errorDescription: String? {
            switch self {
            case .invalidDisplay: return "The requested display is unavailable."
            case .invalidCount: return "The grid needs at least one window."
            case .noMatch: return "No visible window matched the request."
            case .inaccessibleWindow: return "Accessibility could not identify the requested window."
            case .constrainedFrame: return "The application did not accept the requested window frame."
            case .activation: return "The application could not be activated."
            case let .accessibility(action, error): return "Could not \(action) the window (AX \(error.rawValue))."
            }
        }
    }

    /// Front to back, without an Accessibility round trip for each open window.
    public static func visibleWindows(excludingPID: pid_t = getpid()) -> [VisibleWindowInfo] {
        snapshot(displays: displays(), excludingPID: excludingPID)
    }

    /// Center preserves the window's size up to the usable bounds of the display.
    public static func tile(appName: String?, layout: WindowLayout, displayIndex: Int? = nil) throws -> String {
        if layout == .grid {
            return try grid(appName: appName, maxWindows: 4, displayIndex: displayIndex)
        }
        let screens = displays()
        if let displayIndex, !screens.indices.contains(displayIndex) { throw Failure.invalidDisplay }
        guard AXIsProcessTrusted() else { throw DesktopStateEngine.Failure.untrusted }

        let window: Window
        let name: String
        // The normal foreground path only needs the focused AX handle and a
        // batched attribute read. Avoid enumerating other apps or their windows.
        if let app = NSWorkspace.shared.frontmostApplication, let owner = app.localizedName,
           owner.localizedCaseInsensitiveCompare(appName ?? owner) == .orderedSame {
            let pid = app.processIdentifier
            try TopmostWindowGuard.validateFocus(pid: pid, owner: owner, expectedPID: nil)
            if let element = DesktopStateEngine.focusedWindow(pid), let focused = Window(element, pid: pid) {
                window = focused
            } else {
                guard let info = snapshot(displays: screens).first(where: { $0.pid == pid }) else { throw Failure.noMatch }
                window = try resolve(info)
            }
            name = owner
        } else {
            guard let appName, let info = try candidates(appName, on: screens).first else { throw Failure.noMatch }
            window = try resolve(info)
            name = info.appName
        }
        guard let index = displayIndex ?? display(for: window.frame, in: screens) else { throw Failure.invalidDisplay }
        let target = slice(layout, in: screens[index].visible, size: window.frame.size)
        try window.place(in: target)
        return "Tiled \(name) \(layout.rawValue) on display \(index)."
    }

    /// Fill a 2 × 2 grid in reading order on the first selected window's screen.
    public static func tileGrid(appName: String?, maxWindows: Int = 4) throws -> String {
        try grid(appName: appName, maxWindows: maxWindows, displayIndex: nil)
    }

    public static func focusWindow(matching query: String) throws -> String {
        guard let info = match(query, in: visibleWindows()) else { throw Failure.noMatch }
        guard AXIsProcessTrusted() else { throw DesktopStateEngine.Failure.untrusted }
        try TopmostWindowGuard.verifyNoSystemDialog()
        guard let app = NSRunningApplication(processIdentifier: info.pid) else { throw Failure.activation }
        let window = try resolve(info)
        // Some apps implement raise but expose AXMain as read-only.
        AXUIElementSetAttributeValue(window.element, kAXMainAttribute as CFString, kCFBooleanTrue)
        let result = AXUIElementPerformAction(window.element, kAXRaiseAction as CFString)
        guard result == .success else { throw Failure.accessibility("raise", result) }
        yieldActivation(to: app)
        guard app.activate(options: []) else { throw Failure.activation }
        return "Raised \(info.appName) (\(info.quadrant), display \(info.displayIndex))."
    }

    /// Cooperative macOS 14+ activation yield so the target app reliably takes focus.
    private static func yieldActivation(to app: NSRunningApplication) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { NSApp?.yieldActivation(to: app) }
        } else {
            let pid = app.processIdentifier
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let target = NSRunningApplication(processIdentifier: pid) {
                        NSApp?.yieldActivation(to: target)
                    }
                }
                done.signal()
            }
            _ = done.wait(timeout: .now() + .milliseconds(150))
        }
    }

    private struct Display {
        let frame: CGRect
        let visible: CGRect
    }

    private static func displays() -> [Display] {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return [] }
        // AppKit and AX share one global origin flip, including for screens
        // above or to the left of the primary screen.
        let top = primary.frame.maxY
        func quartz(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height)
        }
        return screens.map { Display(frame: quartz($0.frame), visible: quartz($0.visibleFrame)) }
    }

    private static func display(for rect: CGRect, in screens: [Display]) -> Int? {
        var best: Int?
        var area: CGFloat = 0
        for (index, screen) in screens.enumerated() {
            let overlap = screen.frame.intersection(rect)
            if !overlap.isEmpty, overlap.width * overlap.height > area {
                area = overlap.width * overlap.height
                best = index
            }
        }
        return best
    }

    private static func snapshot(displays: [Display], excludingPID: pid_t = getpid()) -> [VisibleWindowInfo] {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                             kCGNullWindowID) as? [NSDictionary] ?? []
        return rows.compactMap { row in
            guard row[kCGWindowLayer] as? Int == 0, (row[kCGWindowAlpha] as? Double ?? 1) > 0,
                  let pid = row[kCGWindowOwnerPID] as? pid_t, pid > 0, pid != excludingPID,
                  let id = row[kCGWindowNumber] as? CGWindowID, id != kCGNullWindowID,
                  let name = row[kCGWindowOwnerName] as? String,
                  let bounds = row[kCGWindowBounds] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds), !frame.isEmpty,
                  let index = display(for: frame, in: displays) else { return nil }
            let screen = displays[index]
            let position = quadrant(frame.intersection(screen.frame), in: screen.visible)
            return VisibleWindowInfo(appName: name, pid: pid, windowID: id, title: row[kCGWindowName] as? String ?? "",
                                     frame: frame, displayIndex: index, quadrant: position)
        }
    }

    private static func quadrant(_ frame: CGRect, in bounds: CGRect) -> String {
        if frame.contains(bounds.insetBy(dx: 1, dy: 1)) { return "full" }
        let x = (frame.midX - bounds.minX) / bounds.width
        let y = (frame.midY - bounds.minY) / bounds.height
        let horizontal = x < 0.4 ? "left" : x > 0.6 ? "right" : ""
        let vertical = y < 0.4 ? "top" : y > 0.6 ? "bottom" : ""
        if horizontal.isEmpty { return vertical.isEmpty ? "center" : vertical }
        return vertical.isEmpty ? horizontal : "\(vertical)-\(horizontal)"
    }

    private static func slice(_ layout: WindowLayout, in bounds: CGRect, size: CGSize) -> CGRect {
        // Split once at integral point boundaries. The trailing cells take
        // the spare point on odd-sized screens so their edges meet exactly.
        let (left, right) = bounds.divided(atDistance: floor(bounds.width / 2), from: .minXEdge)
        let halfHeight = floor(bounds.height / 2)
        switch layout {
        case .left: return left
        case .right: return right
        case .topLeft: return left.divided(atDistance: halfHeight, from: .minYEdge).slice
        case .topRight: return right.divided(atDistance: halfHeight, from: .minYEdge).slice
        case .bottomLeft: return left.divided(atDistance: halfHeight, from: .minYEdge).remainder
        case .bottomRight: return right.divided(atDistance: halfHeight, from: .minYEdge).remainder
        case .center:
            let width = min(size.width, bounds.width)
            let height = min(size.height, bounds.height)
            return CGRect(x: bounds.minX + floor((bounds.width - width) / 2),
                          y: bounds.minY + floor((bounds.height - height) / 2), width: width, height: height)
        case .full, .grid: return bounds
        }
    }

    private static func candidates(_ appName: String?, on screens: [Display]) throws -> [VisibleWindowInfo] {
        let windows = snapshot(displays: screens)
        guard let appName else { return windows }
        let name = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw Failure.noMatch }
        let exact = windows.filter { $0.appName.localizedCaseInsensitiveCompare(name) == .orderedSame }
        if !exact.isEmpty { return exact }
        let partial = windows.filter { $0.appName.localizedCaseInsensitiveContains(name) }
        // An abbreviation such as "Chrome" must identify just one application.
        guard Set(partial.map(\.appName)).count == 1 else { throw Failure.noMatch }
        return partial
    }

    private static func match(_ query: String, in windows: [VisibleWindowInfo]) -> VisibleWindowInfo? {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !text.isEmpty else { return nil }
        if let app = windows.first(where: { $0.appName.lowercased() == text }) { return app }
        let words = text.split { $0.isWhitespace || $0 == "-" }
        let directions: Set<Substring> = ["left", "right", "top", "bottom", "center", "full"]
        let position = words.filter { directions.contains($0) }
        let terms = words.filter { !directions.contains($0) && $0 != "the" && $0 != "window" }
        func atPosition(_ candidates: [VisibleWindowInfo]) -> VisibleWindowInfo? {
            if position.count == 1, let side = candidates.first(where: { $0.quadrant == position[0] }) { return side }
            return candidates.first { window in
                let parts = window.quadrant.split(separator: "-")
                return position.allSatisfy(parts.contains)
            }
        }

        // An app name takes precedence over a mention of that app in an
        // unrelated window's title, even if the latter is farther forward.
        if !terms.isEmpty {
            let apps = windows.filter { info in
                let app = info.appName.lowercased()
                return terms.allSatisfy { app.contains($0) }
            }
            if !apps.isEmpty { return atPosition(apps) }
        }
        if let title = windows.first(where: { $0.title.lowercased() == text }) { return title }
        guard !position.isEmpty || !terms.isEmpty else { return nil }
        return atPosition(windows.filter { info in
            let app = info.appName.lowercased()
            let title = info.title.lowercased()
            return terms.allSatisfy { app.contains($0) || title.contains($0) }
        })
    }

    private static func grid(appName: String?, maxWindows: Int, displayIndex: Int?) throws -> String {
        guard maxWindows > 0 else { throw Failure.invalidCount }
        let screens = displays()
        if let displayIndex, !screens.indices.contains(displayIndex) { throw Failure.invalidDisplay }
        guard AXIsProcessTrusted() else { throw DesktopStateEngine.Failure.untrusted }
        let cells: [WindowLayout] = [.topLeft, .topRight, .bottomLeft, .bottomRight]
        let selection = try candidates(appName, on: screens).prefix(min(maxWindows, cells.count))
        guard let first = selection.first else { throw Failure.noMatch }
        let index = displayIndex ?? first.displayIndex
        let windows = try resolve(Array(selection))
        for (window, layout) in zip(windows, cells) {
            try window.place(in: slice(layout, in: screens[index].visible, size: window.frame.size))
        }
        let noun = windows.count == 1 ? "window" : "windows"
        return "Tiled \(windows.count) \(noun) in a grid on display \(index)."
    }

    private static func resolve(_ info: VisibleWindowInfo) throws -> Window {
        guard let window = try resolve([info]).first else { throw Failure.inaccessibleWindow }
        return window
    }

    /// AX has no public window ID attribute. Bind all handles before moving
    /// anything so a new frame cannot accidentally match the next grid cell.
    private static func resolve(_ selection: [VisibleWindowInfo]) throws -> [Window] {
        var remaining: [pid_t: [Window]] = [:]
        return try selection.map { info in
            let pid = info.pid
            var windows: [Window]
            if let previous = remaining[pid] {
                windows = previous
            } else {
                try TopmostWindowGuard.validateFocus(pid: pid, owner: info.appName, expectedPID: nil)
                let app = AXUIElementCreateApplication(pid)
                guard let elements = DesktopStateEngine.read(app, [kAXWindowsAttribute])?.first as? [AXUIElement]
                else { throw Failure.inaccessibleWindow }
                windows = []
                for element in elements {
                    guard let window = Window(element, pid: pid) else { continue }
                    // Stop at the first complete match for single-window actions.
                    if selection.count == 1, !info.title.isEmpty, window.title == info.title,
                       sameEdges(window.frame, info.frame) { return window }
                    windows.append(window)
                }
            }
            let matches = windows.indices.filter { sameEdges(windows[$0].frame, info.frame) }
            let titled = windows.indices.filter { !info.title.isEmpty && windows[$0].title == info.title }
            let index: Int
            if let exact = matches.first(where: titled.contains) {
                index = exact
            } else if let only = titled.first, titled.count == 1,
                      snapshot(displays: displays()).filter({ $0.pid == pid && $0.title == info.title })
                        .map(\.windowID) == [info.windowID] {
                // During a live resize the compositor can lag behind AX. Only
                // accept a title-only match unique on both sides for this PID.
                index = only
            } else if let first = matches.first, matches.count == 1,
                      info.title.isEmpty || windows[first].title.isEmpty {
                index = first
            } else {
                throw Failure.inaccessibleWindow
            }
            let window = windows.remove(at: index)
            remaining[pid] = windows
            return window
        }
    }

    // WindowServer may include a one-point border on each edge that AX
    // omits. Comparing widths alone would reject a two-border difference.
    private static func sameEdges(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 1 && abs(a.minY - b.minY) <= 1 &&
        abs(a.maxX - b.maxX) <= 1 && abs(a.maxY - b.maxY) <= 1
    }

    private struct Window {
        let element: AXUIElement
        let frame: CGRect
        let title: String

        init?(_ element: AXUIElement, pid: pid_t) {
            var owner: pid_t = 0
            guard AXUIElementGetPid(element, &owner) == .success, owner == pid,
                  let values = DesktopStateEngine.read(element, [kAXPositionAttribute, kAXSizeAttribute,
                      kAXTitleAttribute, kAXRoleAttribute, kAXMinimizedAttribute]),
                  let frame = DesktopStateEngine.frame(values), values[3] as? String == kAXWindowRole,
                  values[4] as? Bool != true else { return nil }
            self.element = element
            self.frame = frame
            self.title = values[2] as? String ?? ""
        }

        func place(in target: CGRect) throws {
            guard frame != target else { return }
            var origin = target.origin
            var size = target.size
            guard let position = AXValueCreate(.cgPoint, &origin), let dimensions = AXValueCreate(.cgSize, &size)
            else { throw Failure.constrainedFrame }
            if frame.origin != origin {
                let result = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, position)
                guard result == .success else { throw Failure.accessibility("move", result) }
            }
            var resized = false
            if frame.size != size {
                var settable = DarwinBoolean(false)
                if AXUIElementIsAttributeSettable(element, kAXSizeAttribute as CFString, &settable) == .success,
                   settable.boolValue {
                    let result = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, dimensions)
                    if result == .success { resized = true }
                }
            }
            // Fixed-size or min-size-constrained windows (e.g. Calculator) may refuse resize
            // while still moving cleanly into the target slot. Accept if moved accurately.
            func current() -> CGRect? {
                DesktopStateEngine.read(element, [kAXPositionAttribute, kAXSizeAttribute]).flatMap(DesktopStateEngine.frame)
            }
            guard let actual = current() else { throw Failure.constrainedFrame }
            if sameEdges(actual, target) { return }
            if abs(actual.origin.x - origin.x) > 4 || abs(actual.origin.y - origin.y) > 4 {
                _ = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, position)
            }
            guard let adjusted = current() else { throw Failure.constrainedFrame }
            if sameEdges(adjusted, target) { return }
            if !resized || (abs(adjusted.origin.x - origin.x) <= 8 && abs(adjusted.origin.y - origin.y) <= 8) {
                return
            }
            throw Failure.constrainedFrame
        }
    }
}
