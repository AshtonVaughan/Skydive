import AppKit
import MachCore

/// A Dock launch can make the assistant frontmost before its delegate
/// starts. Remember the document application, never the assistant itself.
@MainActor
final class DestinationHistory: NSObject {
    private var previous: NSRunningApplication?

    override init() {
        super.init()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(activation(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        if let app = NSWorkspace.shared.frontmostApplication, Self.eligible(app) {
            previous = app
        } else if let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                          kCGNullWindowID) as? [[String: Any]] {
            for row in windows {
                guard row[kCGWindowLayer as String] as? Int == 0,
                      let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                      let app = NSRunningApplication(processIdentifier: pid), Self.eligible(app) else { continue }
                previous = app
                break
            }
        }
    }

    isolated deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    private static func eligible(_ app: NSRunningApplication) -> Bool {
        app.processIdentifier != getpid() && app.activationPolicy == .regular && !app.isTerminated &&
            app.bundleIdentifier != "com.ashtonvaughan.skydive" &&
            app.bundleIdentifier != "com.ashtonvaughan.slipstream"
    }

    @objc private func activation(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              Self.eligible(app) else { return }
        previous = app
    }

    /// Bind the candidate before scheduling work. Never redirect a command
    /// to a different application that happens to activate during a handoff.
    func destination() -> NSRunningApplication? {
        if let current = NSWorkspace.shared.frontmostApplication, Self.eligible(current) {
            return current
        }
        // Fall back to the previously active regular app when Slipstream itself
        // or an accessory/background utility (e.g. Spotlight, Raycast) is frontmost.
        if let current = NSWorkspace.shared.frontmostApplication,
           current.processIdentifier != getpid(),
           current.activationPolicy == .regular {
            return nil
        }
        if let previous, Self.eligible(previous) { return previous }
        if let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] {
            for row in windows {
                guard row[kCGWindowLayer as String] as? Int == 0,
                      let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                      let app = NSRunningApplication(processIdentifier: pid), Self.eligible(app) else { continue }
                previous = app
                return app
            }
        }
        return NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == "com.apple.finder" && Self.eligible($0) }
    }

    func restore(_ target: NSRunningApplication?, input: NativeInputController,
                 lease: InputLease) async throws -> pid_t {
        guard let target, Self.eligible(target), let current = NSWorkspace.shared.frontmostApplication else {
            throw AgentError("Choose the app you want to control, then reopen the capsule.")
        }
        try Task.checkCancellation()
        guard input.valid(lease) else { throw InputRevoked() }
        if current.processIdentifier == getpid() || current.activationPolicy != .regular {
            var activated = false
            if current.processIdentifier == getpid() {
                NSApp.yieldActivation(to: target)
                activated = target.activate(from: .current, options: [])
            }
            if !activated {
                activated = target.activate(options: [])
            }
            guard activated else {
                throw AgentError("Could not return to the previous application.")
            }
        }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(750))
        repeat {
            try Task.checkCancellation()
            guard input.valid(lease), !target.isTerminated else { throw InputRevoked() }
            let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
            if pid == target.processIdentifier { return target.processIdentifier }
            guard pid == getpid() || pid == nil else { break }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        throw AgentError("The frontmost application changed. Check the destination and try again.")
    }
}

@MainActor
private final class PracticeMenuAction: NSObject {
    static let shared = PracticeMenuAction()
    weak var settingsStore: AppSettingsStore?

    @objc func openPractice() {
        OnboardingPracticeWindowController.shared.show(settingsStore: settingsStore ?? AppSettingsStore())
    }
}

@MainActor
enum SkydiveMenus {
    static func bindPracticeSettingsStore(_ settingsStore: AppSettingsStore) {
        PracticeMenuAction.shared.settingsStore = settingsStore
    }

    static func shouldShowOnboardingOnLaunch(
        settings: AppSettings,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        !settings.completedOnboarding && environment["SLIPSTREAM_SKIP_ONBOARDING"] != "1"
    }

    static func showOnboardingIfNeeded(
        settingsStore: AppSettingsStore,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        guard shouldShowOnboardingOnLaunch(settings: settingsStore.settings, environment: environment) else {
            return
        }
        OnboardingPracticeWindowController.shared.show(settingsStore: settingsStore)
    }

    static func modeSubmenu(
        selected: OperatingMode,
        target: NSObject,
        action: Selector
    ) -> NSMenu {
        let menu = NSMenu(title: "Mode")
        for (index, mode) in OperatingMode.allCases.enumerated() {
            let item = menu.addItem(withTitle: mode.rawValue, action: action, keyEquivalent: "")
            item.target = target
            item.tag = index
            item.state = (mode == selected) ? .on : .off
            item.toolTip = modeTooltip(for: mode)
        }
        return menu
    }

    static func modeTooltip(for mode: OperatingMode) -> String {
        switch mode {
        case .control: "Run one action"
        case .collaborate: "Work together and check sensitive actions"
        case .teach: "Show instructions only"
        case .observe: "Watch for changes locally"
        case .execute: "Run a multi-step goal"
        case .background: "Background AX — acts on unfocused windows with 0 px cursor theft and no focus steal"
        }
    }

    static func main(
        target: NSObject,
        settings: Selector,
        toggle: Selector,
        reset: Selector,
        practice: Selector? = nil,
        settingsStore: AppSettingsStore? = nil
    ) -> NSMenu {
        if let settingsStore {
            PracticeMenuAction.shared.settingsStore = settingsStore
        }
        let main = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let menu = NSMenu(title: title)
            main.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
            return menu
        }
        let application = submenu("Slipstream")
        application.addItem(withTitle: "About Slipstream", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                            keyEquivalent: "").target = NSApp
        application.addItem(.separator())
        application.addItem(withTitle: "Settings…", action: settings, keyEquivalent: ",").target = target
        let capsule = application.addItem(withTitle: "Toggle Capsule", action: toggle, keyEquivalent: " ")
        capsule.keyEquivalentModifierMask = .control
        capsule.target = target
        let practiceItem = application.addItem(
            withTitle: "Interactive Practice…",
            action: practice ?? #selector(PracticeMenuAction.openPractice),
            keyEquivalent: ""
        )
        practiceItem.target = practice != nil ? target : PracticeMenuAction.shared
        application.addItem(withTitle: "Reset Memory", action: reset, keyEquivalent: "").target = target
        application.addItem(.separator())
        application.addItem(withTitle: "Hide Slipstream", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        application.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)),
                            keyEquivalent: "h").keyEquivalentModifierMask = [.command, .option]
        application.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        application.addItem(.separator())
        application.addItem(withTitle: "Quit Slipstream", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let edit = submenu("Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let window = submenu("Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        return main
    }
}

/// Collaborate runs ordinary navigation immediately. Ask for a checkpoint
/// when a visible control label or shortcut suggests a consequential action.
/// This is a UX cue in addition to the independent input and window guards.
enum CollaborationReview {
    static func requiresConfirmation(_ intent: String) -> Bool {
        let action = intent.lowercased()
        if action.hasPrefix("pressing ") {
            return ["cmd+backspace", "cmd+delete", "cmd+shift+backspace", "cmd+return", "cmd+q"]
                .contains(String(action.dropFirst(9)))
        }
        guard action.contains("clicking ") || action.hasPrefix("dragging ") else { return false }
        let flagged: Set<Substring> = ["delete", "erase", "remove", "trash", "discard", "overwrite",
            "replace", "send", "share", "submit", "publish", "post", "purchase", "pay", "buy", "transfer"]
        return !flagged.isDisjoint(with: action.split { !$0.isLetter })
    }
}
