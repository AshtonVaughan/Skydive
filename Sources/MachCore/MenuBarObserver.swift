import ApplicationServices
import Foundation
import Synchronization

package struct MenuItemEntry: Codable, Sendable {
    package let path: String
    package let enabled: Bool
    package let shortcut: String?

    package init(path: String, enabled: Bool, shortcut: String? = nil) {
        self.path = path
        self.enabled = enabled
        self.shortcut = shortcut
    }
}

package enum MenuBarObserver {
    // Limit outstanding work even when an application ignores AX timeouts.
    private static let readers = DispatchSemaphore(value: 2)

    /// AX calls stay on the worker. A stalled read can cost the caller only
    /// the remaining wait budget, and earlier entries are still available.
    package static func readMenuSummary(pid: pid_t, maxItems: Int = 45, budgetMs: Double = 25) -> [MenuItemEntry] {
        let start = DispatchTime.now()
        guard pid > 0, maxItems > 0, budgetMs.isFinite, budgetMs > 0, !Task.isCancelled,
              readers.wait(timeout: .now()) == .success else { return [] }
        let deadline = start + min(budgetMs, 25) * 0.9 / 1_000
        let complete = DispatchSemaphore(value: 0)
        let entries = Mutex<[MenuItemEntry]>([])
        let queue = DispatchQueue.global(qos: .userInitiated)
        // Timed semaphore waits can be coalesced by several milliseconds.
        // Request a strict wakeup and leave 10% for scheduling and return.
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.setEventHandler { complete.signal() }
        timer.schedule(deadline: deadline)
        timer.activate()
        defer { timer.cancel() }
        queue.async {
            defer {
                readers.signal()
                complete.signal()
            }
            guard DispatchTime.now() < deadline, AXIsProcessTrusted() else { return }
            let tree = Tree(pid: pid, deadline: deadline)
            tree.collect(maxItems: maxItems) { entry in
                entries.withLock { $0.append(entry) }
            }
        }
        _ = complete.wait(timeout: deadline)
        return entries.withLockIfAvailable { $0 } ?? []
    }

    package static func parseMenuPath(_ raw: String) -> [String] {
        // Prefer the canonical separator to preserve titles such as “Import/Export”.
        let parts = raw.split(separator: raw.contains(">") ? ">" : "/", omittingEmptySubsequences: false)
            .map { title(String($0)) }
        // An incomplete path must never resolve to a shorter, actionable command.
        return parts.contains(where: { key($0).isEmpty }) ? [] : parts
    }

    package static func compactSummary(entries: [MenuItemEntry]) -> String {
        var order = [String]()
        var groups = [String: [String]]()
        for entry in entries where entry.enabled {
            let parts = parseMenuPath(entry.path)
            guard let menu = parts.first, !isAppleMenu(menu) else { continue }
            if groups[menu] == nil {
                order.append(menu)
                groups[menu] = []
            }
            let item = parts.dropFirst().joined(separator: " > ")
            if !item.isEmpty, groups[menu]?.contains(item) == false { groups[menu]?.append(item) }
        }
        return order.map { menu in
            guard let items = groups[menu], !items.isEmpty else { return menu }
            return "\(menu): [\(items.joined(separator: ", "))]"
        }.joined(separator: " | ")
    }

    @discardableResult
    package static func invokeMenu(path: String, pid: pid_t) throws -> Bool {
        let parts = parseMenuPath(path)
        guard let first = parts.first, !isAppleMenu(first), pid > 0 else {
            throw InputGuardBlocked(reason: "Invalid application menu path.")
        }
        guard AXIsProcessTrusted() else { throw DesktopStateEngine.Failure.untrusted }
        let tree = Tree(pid: pid, deadline: .now() + .seconds(2))
        var candidates = tree.menuBar()
        for (index, name) in parts.enumerated() {
            try Task.checkCancellation()
            let role = index == 0 ? kAXMenuBarItemRole : kAXMenuItemRole
            let item = try tree.match(name, role: role, among: candidates)
            if index == parts.count - 1 {
                try tree.perform(on: item)
                return true
            }
            candidates = try tree.submenu(of: item)
        }
        throw InputGuardBlocked(reason: "Menu item not found.")
    }

    private static func title(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.hasSuffix("...") ? String(text.dropLast(3)) + "…" : text
    }

    private static func key(_ name: String) -> String {
        let stem = name.hasSuffix("…") ? String(name.dropLast()) : name
        return stem.trimmingCharacters(in: .whitespaces).lowercased()
    }

    private static func isAppleMenu(_ name: String) -> Bool {
        key(name) == "apple" || name == ""
    }

    private struct Item {
        let ref: AXUIElement
        let role: String
        let title: String
        let enabled: Bool
        let children: [AXUIElement]
        let shortcut: String?
    }

    /// All handles belong to a single traversal and stay on its calling thread.
    private struct Tree {
        let pid: pid_t
        let deadline: DispatchTime

        func read(_ ref: AXUIElement, _ keys: [String]) -> [AnyObject]? {
            let now = DispatchTime.now()
            guard now < deadline else { return nil }
            let seconds = Float(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
            return DesktopStateEngine.read(ref, keys, timeout: min(0.15, seconds))
        }

        func menuBar() -> [AXUIElement] {
            let app = AXUIElementCreateApplication(pid)
            guard let bar = read(app, [kAXMenuBarAttribute])?.first, CFGetTypeID(bar) == AXUIElementGetTypeID(),
                  let fields = read(bar as! AXUIElement, [kAXRoleAttribute, kAXChildrenAttribute]),
                  fields[0] as? String == kAXMenuBarRole else { return [] }
            return fields[1] as? [AXUIElement] ?? []
        }

        func item(_ ref: AXUIElement, role: String) -> Item? {
            let keys = [kAXRoleAttribute, kAXTitleAttribute, kAXEnabledAttribute, kAXHiddenAttribute,
                        kAXChildrenAttribute, kAXMenuItemCmdCharAttribute, kAXMenuItemCmdModifiersAttribute]
            guard let fields = read(ref, keys), fields[0] as? String == role, fields[3] as? Bool != true,
                  let raw = fields[1] as? String else { return nil }
            let name = title(raw)
            guard !name.isEmpty, role != kAXMenuBarItemRole || !isAppleMenu(name) else { return nil }
            return Item(ref: ref, role: role, title: name, enabled: fields[2] as? Bool == true,
                        children: fields[4] as? [AXUIElement] ?? [],
                        shortcut: shortcut(fields[5] as? String, modifiers: fields[6] as? NSNumber))
        }

        func shortcut(_ character: String?, modifiers: NSNumber?) -> String? {
            guard let character, !character.isEmpty, let modifiers else { return nil }
            let flags = AXMenuItemModifiers(rawValue: modifiers.uint32Value)
            var parts = [String]()
            if !flags.contains(.noCommand) { parts.append("CMD") }
            if flags.contains(.control) { parts.append("CTRL") }
            if flags.contains(.option) { parts.append("OPT") }
            if flags.contains(.shift) { parts.append("SHIFT") }
            parts.append(character.uppercased())
            let chord = parts.joined(separator: "+")
            return NativeInputController.isValidShortcut(chord) ? chord : nil
        }

        func commands(of parent: Item) -> [AXUIElement] {
            guard let first = parent.children.first,
                  let fields = read(first, [kAXRoleAttribute, kAXChildrenAttribute]) else { return [] }
            if fields[0] as? String == kAXMenuItemRole { return parent.children }
            guard fields[0] as? String == kAXMenuRole else { return [] }
            return fields[1] as? [AXUIElement] ?? []
        }

        func collect(maxItems: Int, emit: (MenuItemEntry) -> Void) {
            var menus = [Item]()
            for ref in menuBar() {
                guard DispatchTime.now() < deadline, menus.count < maxItems else { return }
                guard let menu = item(ref, role: kAXMenuBarItemRole) else { continue }
                menus.append(menu)
                emit(MenuItemEntry(path: menu.title, enabled: menu.enabled))
            }
            // Read across menus so a long application menu cannot crowd out File and Edit.
            var remaining = maxItems - menus.count
            guard remaining > 0 else { return }
            var lists = menus.map { commands(of: $0).makeIterator() }
            var more = true
            while more && remaining > 0 {
                more = false
                for i in lists.indices {
                    guard DispatchTime.now() < deadline, remaining > 0 else { return }
                    guard let ref = lists[i].next() else { continue }
                    more = true
                    guard let command = item(ref, role: kAXMenuItemRole) else { continue }
                    emit(MenuItemEntry(path: menus[i].title + " > " + command.title,
                                       enabled: menus[i].enabled && command.enabled, shortcut: command.shortcut))
                    remaining -= 1
                }
            }
        }

        func match(_ name: String, role: String, among refs: [AXUIElement]) throws -> Item {
            let wanted = key(name)
            var match: Item?
            for ref in refs {
                guard DispatchTime.now() < deadline else { throw InputGuardBlocked(reason: "Menu lookup timed out.") }
                guard let candidate = item(ref, role: role), key(candidate.title) == wanted else { continue }
                guard match == nil else { throw InputGuardBlocked(reason: "Ambiguous menu item “\(name)”.") }
                match = candidate
            }
            guard let match else { throw InputGuardBlocked(reason: "Menu item “\(name)” not found.") }
            guard match.enabled else { throw InputGuardBlocked(reason: "Menu item “\(name)” is disabled.") }
            return match
        }

        func submenu(of parent: Item) throws -> [AXUIElement] {
            let available = commands(of: parent)
            if !available.isEmpty { return available }
            try perform(on: parent, openingSubmenu: true)
            for _ in 0..<10 {
                try Task.checkCancellation()
                guard let current = item(parent.ref, role: parent.role), current.title == parent.title else { break }
                let loaded = commands(of: current)
                if !loaded.isEmpty { return loaded }
                Thread.sleep(forTimeInterval: 0.01)
            }
            throw InputGuardBlocked(reason: "Submenu “\(parent.title)” not found.")
        }

        func perform(on target: Item, openingSubmenu: Bool = false) throws {
            try TopmostWindowGuard.verifyKeyboard(expectedPID: pid)
            var owner: pid_t = 0
            guard AXUIElementGetPid(target.ref, &owner) == .success, owner == pid,
                  let live = item(target.ref, role: target.role), live.title == target.title, live.enabled else {
                throw InputGuardBlocked(reason: "Menu item “\(target.title)” changed or is disabled.")
            }
            var action = kAXPressAction
            if openingSubmenu {
                if read(live.ref, [kAXSelectedAttribute])?.first as? Bool == true { return }
                // An empty AXMenu is a lazy submenu. A leaf without that
                // container could execute a command, so only request AXShowMenu.
                if live.role == kAXMenuItemRole,
                   live.children.first.flatMap({ read($0, [kAXRoleAttribute])?.first as? String }) != kAXMenuRole {
                    action = kAXShowMenuAction
                }
            }
            try Task.checkCancellation()
            guard AXUIElementPerformAction(target.ref, action as CFString) == .success else {
                throw InputGuardBlocked(reason: "The application did not confirm the menu action on “\(target.title)”.")
            }
        }
    }
}
