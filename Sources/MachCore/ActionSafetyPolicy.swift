import CoreGraphics
import CryptoKit
import Foundation

/// Ordered risk classification for typed desktop and hybrid actions.
package enum ActionRiskTier: Int, Codable, Sendable, Comparable {
    case readOnly = 0
    case standardInteractive = 1
    case mutatingNavigation = 2
    case destructiveOrPrivileged = 3

    package static func < (lhs: ActionRiskTier, rhs: ActionRiskTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Typed authorization outcome produced by `ActionSafetyPolicy`.
package enum ActionSafetyDecision: Sendable, Equatable {
    case autoApprove(reason: String)
    case requireConfirmation(risk: ActionRiskTier, reason: String)
    case deny(reason: String)

    package var isAutoApproved: Bool {
        if case .autoApprove = self { return true }
        return false
    }

    package var requiresConfirmation: Bool {
        if case .requireConfirmation = self { return true }
        return false
    }

    package var isDenied: Bool {
        if case .deny = self { return true }
        return false
    }
}

/// Typed runtime context accompanying a candidate `DesktopAction` or `HybridCommand`.
package struct ActionSafetyContext: Sendable, Equatable {
    package let appName: String
    package let appBundleID: String
    package let windowID: CGWindowID?
    package let windowTitle: String
    package let targetLabel: String?
    package let targetRole: String?
    package let isSecureField: Bool
    package let isBackgroundAX: Bool
    package let operatingMode: OperatingMode

    package init(
        appName: String = "",
        appBundleID: String = "",
        windowID: CGWindowID? = nil,
        windowTitle: String = "",
        targetLabel: String? = nil,
        targetRole: String? = nil,
        isSecureField: Bool = false,
        isBackgroundAX: Bool = false,
        operatingMode: OperatingMode = .collaborate
    ) {
        self.appName = appName
        self.appBundleID = appBundleID
        self.windowID = windowID
        self.windowTitle = windowTitle
        self.targetLabel = targetLabel
        self.targetRole = targetRole
        self.isSecureField = isSecureField
        self.isBackgroundAX = isBackgroundAX
        self.operatingMode = operatingMode
    }

    package init(
        desktopContext: DesktopContext,
        target: TrackedObject? = nil,
        isSecureField: Bool = false,
        isBackgroundAX: Bool = false,
        operatingMode: OperatingMode = .collaborate
    ) {
        self.init(
            appName: desktopContext.appName,
            appBundleID: desktopContext.appBundleId,
            windowID: desktopContext.windowID == kCGNullWindowID ? nil : desktopContext.windowID,
            windowTitle: desktopContext.title,
            targetLabel: target?.text,
            targetRole: target?.role,
            isSecureField: isSecureField || target?.role == "AXSecureTextField",
            isBackgroundAX: isBackgroundAX,
            operatingMode: operatingMode
        )
    }

    package init(
        snapshot: UniversalAppObserver.Snapshot,
        target: UniversalAppObserver.Element? = nil,
        isBackgroundAX: Bool = false,
        operatingMode: OperatingMode = .collaborate
    ) {
        let resolvedTarget = target ?? snapshot.focused
        self.init(
            appName: snapshot.appName,
            appBundleID: snapshot.bundleID,
            windowID: snapshot.windowID == kCGNullWindowID ? nil : snapshot.windowID,
            windowTitle: snapshot.windowTitle,
            targetLabel: resolvedTarget?.label,
            targetRole: resolvedTarget?.role,
            isSecureField: snapshot.secureFocus || resolvedTarget?.role == "AXSecureTextField",
            isBackgroundAX: isBackgroundAX,
            operatingMode: operatingMode
        )
    }
}

/// Cryptographically bound confirmation ticket tying user approval to one exact
/// action digest, window ID, input lease epoch, and utterance onset window.
package struct ConfirmationTicket: Identifiable, Sendable, Equatable, Codable {
    package let id: UUID
    package let actionDigest: String
    package let windowID: CGWindowID?
    package let leaseEpoch: UInt64
    package let presentedAt: Date
    package let expiresAt: Date
    package let risk: ActionRiskTier
    package let summary: String

    package init(
        id: UUID = UUID(),
        actionDigest: String,
        windowID: CGWindowID?,
        leaseEpoch: UInt64,
        presentedAt: Date = Date(),
        expiresAt: Date,
        risk: ActionRiskTier = .destructiveOrPrivileged,
        summary: String = ""
    ) {
        self.id = id
        self.actionDigest = actionDigest
        self.windowID = windowID
        self.leaseEpoch = leaseEpoch
        self.presentedAt = presentedAt
        self.expiresAt = expiresAt
        self.risk = risk
        self.summary = summary
    }

    package init(
        id: UUID = UUID(),
        actionDigest: String,
        windowID: CGWindowID?,
        leaseEpoch: UInt64,
        presentedAt: Date = Date(),
        ttlSeconds: TimeInterval = 30,
        risk: ActionRiskTier = .destructiveOrPrivileged,
        summary: String = ""
    ) {
        self.init(
            id: id,
            actionDigest: actionDigest,
            windowID: windowID,
            leaseEpoch: leaseEpoch,
            presentedAt: presentedAt,
            expiresAt: presentedAt.addingTimeInterval(max(1, ttlSeconds)),
            risk: risk,
            summary: summary
        )
    }

    /// Validates that this ticket is unexpired, still bound to the active window
    /// and input lease epoch, and (for spoken approval) was approved by speech that
    /// started at or after `presentedAt`.
    package func isValid(
        at now: Date = Date(),
        currentWindowID: CGWindowID?,
        currentLeaseEpoch: UInt64,
        utteranceStartedAt: Date? = nil,
        expectedActionDigest: String? = nil
    ) -> Bool {
        guard now >= presentedAt, now <= expiresAt else { return false }
        guard currentLeaseEpoch == leaseEpoch else { return false }
        if let boundWindow = windowID {
            guard let currentWindowID, currentWindowID == boundWindow else { return false }
        }
        if let expectedActionDigest {
            guard expectedActionDigest == actionDigest else { return false }
        }
        if let utteranceStartedAt {
            guard utteranceStartedAt >= presentedAt else { return false }
        }
        return true
    }
}

/// Typed action safety evaluator replacing fragile human-readable display-string
/// prefix checks. Inspects `DesktopAction` / `HybridCommand` payloads, normalized
/// key chords, terminal/security app contexts, password/keychain fields, and
/// background AX vs foreground pointer semantics.
package enum ActionSafetyPolicy {
    // MARK: - Canonical Vocabularies

    private static let terminalBundleIDs: Set<String> = [
        "com.apple.terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "dev.warp.warp-stable",
        "org.alacritty",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "co.zeit.hyper"
    ]

    private static let terminalAppNames: Set<String> = [
        "terminal", "iterm", "iterm2", "ghostty", "warp", "alacritty", "kitty", "wezterm", "hyper"
    ]

    private static let securityBundleIDs: Set<String> = [
        "com.apple.securityagent",
        "com.apple.keychainaccess",
        "com.apple.localauthentication.uiagent",
        "com.apple.coreauthui",
        "com.apple.systempreferences.security"
    ]

    private static let securityAppNames: Set<String> = [
        "securityagent", "keychain access", "passwords", "1password", "bitwarden", "keepassxc"
    ]

    private static let credentialLabelTokens: Set<String> = [
        "password", "passwd", "passcode", "passkey", "keychain", "pin",
        "cvv", "cvc", "otp", "totp", "secret", "token"
    ]

    private static let credentialLabelPhrases: [String] = [
        "one-time code", "one time code", "verification code", "security code",
        "credit card", "card number", "social security", "api key", "private key",
        "master password", "admin password", "touch id", "allow keychain"
    ]

    private static let destructiveLabelTokens: Set<String> = [
        "delete", "erase", "format", "wipe", "destroy", "purge", "remove", "trash",
        "discard", "overwrite", "replace", "send", "share", "submit", "publish",
        "post", "purchase", "pay", "buy", "checkout", "transfer", "wire",
        "uninstall", "revoke", "reset", "reboot", "restart", "shutdown",
        "terminate", "kill", "authorize", "quit"
    ]

    private static let destructiveLabelPhrases: [String] = [
        "empty trash", "submit payment", "place order", "complete purchase",
        "confirm purchase", "pay now", "buy now", "send money", "wire transfer",
        "permanently delete", "delete permanently", "erase disk", "erase all",
        "factory reset", "delete account", "close account", "revoke access",
        "force quit", "sign out", "log out", "shut down", "send message", "send email"
    ]

    private static let blockedShellPatterns: [String] = [
        "rm -rf /", "rm -fr /", "rm -rf ~", "rm -rf /*",
        "mkfs", "dd if=", "diskutil erase", "diskutil apfs delete",
        "csrutil ", "nvram ", "shutdown ", "reboot", "halt",
        ":(){:|:&};:", "chmod -r 777 /", "chown -r ", "sudo "
    ]

    private static let blockedPathPrefixes: [String] = [
        "/system", "/usr", "/bin", "/sbin", "/etc", "/private/etc",
        "/var/root", "/library/keychains"
    ]

    private static let blockedPathSubstrings: [String] = [
        "/.ssh/", "/.gnupg/", "/.aws/", "/library/keychains/",
        "/.devinhacker/", "/.env", "id_rsa", "id_ed25519"
    ]

    // MARK: - Public Evaluation API

    /// Produces a deterministic SHA-256 digest binding the typed action, target
    /// window, and target control label/role for `ConfirmationTicket` verification.
    package static func actionDigest(
        for action: DesktopAction,
        context: ActionSafetyContext = ActionSafetyContext()
    ) -> String {
        let canonical = [
            action.description,
            context.appBundleID.lowercased(),
            context.appName.lowercased(),
            context.windowID.map(String.init) ?? "none",
            context.targetRole ?? "",
            context.targetLabel ?? "",
            context.isBackgroundAX ? "bg_ax" : "fg"
        ].joined(separator: "\u{1F}")
        return SHA256.hash(data: Data(canonical.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// Creates a bound `ConfirmationTicket` for an action requiring user approval.
    package static func issueTicket(
        for action: DesktopAction,
        context: ActionSafetyContext,
        leaseEpoch: UInt64,
        risk: ActionRiskTier = .destructiveOrPrivileged,
        summary: String,
        presentedAt: Date = Date(),
        ttlSeconds: TimeInterval = 30
    ) -> ConfirmationTicket {
        ConfirmationTicket(
            actionDigest: actionDigest(for: action, context: context),
            windowID: context.windowID,
            leaseEpoch: leaseEpoch,
            presentedAt: presentedAt,
            ttlSeconds: ttlSeconds,
            risk: risk,
            summary: summary
        )
    }

    /// Evaluates a typed `HybridCommand` directly.
    package static func evaluate(
        _ command: HybridCommand,
        context: ActionSafetyContext = ActionSafetyContext()
    ) -> ActionSafetyDecision {
        evaluate(.hybrid(command), context: context)
    }

    /// Classifies the intrinsic `ActionRiskTier` of `action` in `context`.
    package static func riskTier(
        for action: DesktopAction,
        context: ActionSafetyContext = ActionSafetyContext()
    ) -> ActionRiskTier {
        switch evaluate(action, context: context) {
        case .autoApprove:
            return isReadOnlyAction(action) ? .readOnly : .standardInteractive
        case .requireConfirmation(let risk, _):
            return risk
        case .deny:
            return .destructiveOrPrivileged
        }
    }

    /// Evaluates whether a typed `DesktopAction` may run automatically, requires
    /// explicit confirmation, or must be denied outright.
    package static func evaluate(
        _ action: DesktopAction,
        context: ActionSafetyContext = ActionSafetyContext()
    ) -> ActionSafetyDecision {
        // 1. Read-only / visual-annotation actions never mutate desktop state.
        if isReadOnlyAction(action) {
            return .autoApprove(reason: "Read-only or visual annotation action.")
        }

        // 2. Observe and Teach modes prohibit desktop mutations.
        if context.operatingMode == .observe {
            return .deny(reason: "Observe mode is read-only and blocks desktop mutations.")
        }
        if context.operatingMode == .teach {
            return .deny(reason: "Teach mode shows guidance overlays only and blocks desktop mutations.")
        }

        // 3. Hard block on secure password fields and macOS security authentication dialogs.
        if isSecureOrKeychainTarget(context: context) {
            return .deny(reason: "Automated input into password, keychain, or security authentication controls is blocked.")
        }

        // 4. Evaluate each typed action variant directly (never by human-readable display prefixes).
        switch action {
        case .wait, .note, .plan, .ask, .completed, .done,
             .card, .arrow, .circle, .highlight, .recolor, .clearOverlay, .screenshot:
            return .autoApprove(reason: "Read-only or visual annotation action.")

        case .scroll, .scrollAt:
            if context.operatingMode == .background && !context.isBackgroundAX {
                return .requireConfirmation(
                    risk: .mutatingNavigation,
                    reason: "Foreground scrolling would move the user's cursor in Background mode."
                )
            }
            return .autoApprove(reason: "Scroll navigation.")

        case .shortcut(let chord):
            return evaluateShortcut(chord, context: context)

        case .type(let text):
            return evaluateTextInput(text, isPaste: false, context: context)

        case .pasteClipboard:
            return evaluateTextInput("", isPaste: true, context: context)

        case .click, .doubleClick, .rightClick, .drag, .element:
            return evaluatePointerOrElement(action, context: context)

        case .open(let appName):
            if isSecurityApp(name: appName, bundleID: "") {
                return .requireConfirmation(
                    risk: .destructiveOrPrivileged,
                    reason: "Opening security or credential application “\(appName)” requires confirmation."
                )
            }
            return .autoApprove(reason: "Launching application.")

        case .tile:
            return .autoApprove(reason: "Window layout adjustment.")

        case .undo:
            return .autoApprove(reason: "Explicit undo action.")

        case .hybrid(let command):
            return evaluateHybrid(command, context: context)
        }
    }

    // MARK: - Specialized Evaluators

    private static func isReadOnlyAction(_ action: DesktopAction) -> Bool {
        switch action {
        case .wait, .note, .plan, .ask, .completed, .done,
             .card, .arrow, .circle, .highlight, .recolor, .clearOverlay, .screenshot:
            return true
        case .hybrid(let command):
            return !command.isMutating
        default:
            return false
        }
    }

    private static func evaluateShortcut(_ chord: String, context: ActionSafetyContext) -> ActionSafetyDecision {
        let normalized = normalizeShortcut(chord)
        let mods = normalized.modifiers
        let key = normalized.key

        // Destructive / irreversible shortcuts
        if mods == ["CMD"], key == "Q" {
            return .requireConfirmation(risk: .destructiveOrPrivileged, reason: "Quitting an application (⌘Q) requires confirmation.")
        }
        if mods == ["CMD"], key == "BACKSPACE" {
            return .requireConfirmation(risk: .destructiveOrPrivileged, reason: "Deleting or moving items to Trash (⌘⌫) requires confirmation.")
        }
        if mods == ["CMD", "SHIFT"], key == "BACKSPACE" {
            return .requireConfirmation(risk: .destructiveOrPrivileged, reason: "Emptying Trash (⇧⌘⌫) requires confirmation.")
        }
        if mods == ["CMD", "OPT", "SHIFT"], key == "BACKSPACE" {
            return .requireConfirmation(risk: .destructiveOrPrivileged, reason: "Force-emptying Trash (⌥⇧⌘⌫) requires confirmation.")
        }
        if mods == ["CMD", "OPT"], key == "ESC" {
            return .requireConfirmation(risk: .destructiveOrPrivileged, reason: "Force Quit (⌥⌘⎋) requires confirmation.")
        }
        if mods == ["CMD"], key == "RETURN" {
            return .requireConfirmation(risk: .destructiveOrPrivileged, reason: "Submitting or sending via ⌘↩ requires confirmation.")
        }
        if mods == ["CMD", "SHIFT"], key == "D",
           context.appBundleID.lowercased().contains("mail") || context.appName.lowercased() == "mail" {
            return .requireConfirmation(risk: .destructiveOrPrivileged, reason: "Sending email via ⇧⌘D requires confirmation.")
        }

        // Terminal shell execution shortcuts
        if isTerminalApp(name: context.appName, bundleID: context.appBundleID) {
            if key == "RETURN" || (mods == ["CMD"] && key == "V") || (mods == ["CTRL"] && (key == "D" || key == "C")) {
                return .requireConfirmation(
                    risk: .destructiveOrPrivileged,
                    reason: "Sending shell control/execution shortcut (\(chord)) to \(context.appName.isEmpty ? "Terminal" : context.appName) requires confirmation."
                )
            }
        }

        if let label = context.targetLabel, let match = destructiveLabelMatch(in: label) {
            if key == "RETURN" || key == "SPACE" {
                return .requireConfirmation(
                    risk: .destructiveOrPrivileged,
                    reason: "Activating “\(label)” (matched “\(match)”) via keyboard requires confirmation."
                )
            }
        }

        return .autoApprove(reason: "Standard keyboard shortcut.")
    }

    private static func evaluateTextInput(
        _ text: String,
        isPaste: Bool,
        context: ActionSafetyContext
    ) -> ActionSafetyDecision {
        if isTerminalApp(name: context.appName, bundleID: context.appBundleID) {
            if !text.isEmpty, isBlockedShellCommand(text) {
                return .deny(reason: "Blocked catastrophic shell command in terminal input.")
            }
            return .requireConfirmation(
                risk: .destructiveOrPrivileged,
                reason: isPaste
                    ? "Pasting into a terminal shell requires confirmation."
                    : "Typing shell commands into a terminal requires confirmation."
            )
        }
        return .autoApprove(reason: isPaste ? "Standard clipboard paste." : "Standard text entry.")
    }

    private static func evaluatePointerOrElement(
        _ action: DesktopAction,
        context: ActionSafetyContext
    ) -> ActionSafetyDecision {
        if let label = context.targetLabel, !label.isEmpty {
            if isCredentialLabel(label) {
                return .deny(reason: "Interacting with credential/password control “\(label)” is blocked.")
            }
            if let match = destructiveLabelMatch(in: label) {
                return .requireConfirmation(
                    risk: .destructiveOrPrivileged,
                    reason: "Activating “\(label)” (matched “\(match)”) requires confirmation."
                )
            }
        }

        // In Background mode, prefer background AX actions (0 px cursor theft);
        // foreground pixel clicks/drags must be confirmed so they don't steal focus unexpectedly.
        if context.operatingMode == .background && !context.isBackgroundAX {
            switch action {
            case .click, .doubleClick, .rightClick, .drag:
                return .requireConfirmation(
                    risk: .mutatingNavigation,
                    reason: "Foreground pointer input would steal cursor/focus in Background mode."
                )
            default:
                break
            }
        }

        if context.isBackgroundAX {
            return .autoApprove(reason: "Non-destructive background AX interaction.")
        }
        return .autoApprove(reason: "Standard interactive control.")
    }

    private static func evaluateHybrid(
        _ command: HybridCommand,
        context: ActionSafetyContext
    ) -> ActionSafetyDecision {
        switch command {
        case .zoom, .focusWindow, .listTabs, .readClipboard, .readTool,
             .remember, .forget, .checklist, .webRead, .webSearch,
             .watchScreen, .analyzeScreen, .waitFor:
            return .autoApprove(reason: "Read-only hybrid tool.")

        case .organizeFiles(_, _, let dryRun) where dryRun:
            return .autoApprove(reason: "Dry-run file organization preview.")

        case .videoOp(let op, _, _, _, _) where op.lowercased() == "probe":
            return .autoApprove(reason: "Read-only video metadata probe.")

        case .runCmd(let shellCommand):
            if isBlockedShellCommand(shellCommand) {
                return .deny(reason: "Blocked high-risk shell command.")
            }
            return .requireConfirmation(
                risk: .destructiveOrPrivileged,
                reason: "Shell command execution requires confirmation."
            )

        case .clickLabel(let label):
            if isCredentialLabel(label) {
                return .deny(reason: "Clicking credential/password control “\(label)” is blocked.")
            }
            if let match = destructiveLabelMatch(in: label) {
                return .requireConfirmation(
                    risk: .destructiveOrPrivileged,
                    reason: "Clicking “\(label)” (matched “\(match)”) requires confirmation."
                )
            }
            return .autoApprove(reason: "Standard semantic click.")

        case .fillLabel(let label, let text):
            if isCredentialLabel(label) {
                return .deny(reason: "Automated entry into password or credential field “\(label)” is blocked.")
            }
            if isTerminalApp(name: context.appName, bundleID: context.appBundleID) {
                if isBlockedShellCommand(text) {
                    return .deny(reason: "Blocked catastrophic shell command.")
                }
                return .requireConfirmation(
                    risk: .destructiveOrPrivileged,
                    reason: "Filling input in a terminal requires confirmation."
                )
            }
            return .autoApprove(reason: "Standard semantic text fill.")

        case .selectLabel(let label, let option):
            if isCredentialLabel(label) {
                return .deny(reason: "Selecting in credential control “\(label)” is blocked.")
            }
            if let match = destructiveLabelMatch(in: label) ?? destructiveLabelMatch(in: option) {
                return .requireConfirmation(
                    risk: .destructiveOrPrivileged,
                    reason: "Selecting “\(option)” in “\(label)” (matched “\(match)”) requires confirmation."
                )
            }
            return .autoApprove(reason: "Standard semantic selection.")

        case .menu(let path):
            let segments = path.split(separator: ">").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            for segment in segments.reversed() {
                if isCredentialLabel(segment) {
                    return .deny(reason: "Menu action “\(path)” touches credentials and is blocked.")
                }
                if let match = destructiveLabelMatch(in: segment) {
                    return .requireConfirmation(
                        risk: .destructiveOrPrivileged,
                        reason: "Menu action “\(path)” (matched “\(match)”) requires confirmation."
                    )
                }
            }
            return .autoApprove(reason: "Standard menu command.")

        case .writeFile(let path, _), .patchFile(let path, _, _):
            if isProtectedFilePath(path) {
                return .deny(reason: "Modifying protected or credential path “\(path)” is blocked.")
            }
            return .requireConfirmation(
                risk: .mutatingNavigation,
                reason: "Writing or patching file “\(path)” requires confirmation."
            )

        case .organizeFiles(let directory, _, _):
            if isProtectedFilePath(directory) {
                return .deny(reason: "Organizing protected directory “\(directory)” is blocked.")
            }
            return .requireConfirmation(
                risk: .mutatingNavigation,
                reason: "Moving files in “\(directory)” requires confirmation."
            )

        case .undoOrganize:
            return .requireConfirmation(
                risk: .mutatingNavigation,
                reason: "Reverting file organization moves requires confirmation."
            )

        case .blenderPy:
            return .requireConfirmation(
                risk: .destructiveOrPrivileged,
                reason: "Executing arbitrary Blender Python script requires confirmation."
            )

        case .deckBuild(let outputPath, _, _, _):
            if isProtectedFilePath(outputPath) {
                return .deny(reason: "Writing deck to protected path “\(outputPath)” is blocked.")
            }
            return .autoApprove(reason: "Local slide deck generation.")

        case .videoOp(_, let input, let output, _, _):
            if isProtectedFilePath(input) || (output.map(isProtectedFilePath) ?? false) {
                return .deny(reason: "Video operation targets a protected path.")
            }
            return .autoApprove(reason: "Local media processing.")

        case .mailDraft:
            return .autoApprove(reason: "Composing a local mail draft without sending.")

        case .openURL(let urlString):
            guard let url = URL(string: urlString),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "https" || scheme == "http" else {
                return .deny(reason: "Blocked non-HTTP(S) URL scheme.")
            }
            return .autoApprove(reason: "Opening HTTP(S) URL.")

        case .setClipboard:
            return .autoApprove(reason: "Updating clipboard text.")
        }
    }

    // MARK: - Helpers

    private static func normalizeShortcut(_ raw: String) -> (modifiers: Set<String>, key: String) {
        let cleaned = raw
            .replacingOccurrences(of: "⌘", with: "CMD+")
            .replacingOccurrences(of: "⇧", with: "SHIFT+")
            .replacingOccurrences(of: "⌥", with: "OPT+")
            .replacingOccurrences(of: "⌃", with: "CTRL+")
            .replacingOccurrences(of: "⌫", with: "BACKSPACE")
            .replacingOccurrences(of: "⌦", with: "FORWARDDELETE")
            .replacingOccurrences(of: "↩", with: "RETURN")
            .replacingOccurrences(of: "⎋", with: "ESC")

        let parts = cleaned
            .uppercased()
            .split(whereSeparator: { $0 == "+" || $0 == "-" || $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty }

        var mods = Set<String>()
        var key = ""
        for token in parts {
            switch token {
            case "CMD", "COMMAND", "META", "SUPER": mods.insert("CMD")
            case "SHIFT": mods.insert("SHIFT")
            case "OPT", "OPTION", "ALT": mods.insert("OPT")
            case "CTRL", "CONTROL": mods.insert("CTRL")
            case "DELETE", "BACKSPACE", "DEL": key = "BACKSPACE"
            case "ENTER", "RETURN": key = "RETURN"
            case "ESCAPE", "ESC": key = "ESC"
            default: key = token
            }
        }
        return (mods, key)
    }

    private static func isTerminalApp(name: String, bundleID: String) -> Bool {
        let lowerBundle = bundleID.lowercased()
        let lowerName = name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return terminalBundleIDs.contains(lowerBundle) || terminalAppNames.contains(lowerName)
    }

    private static func isSecurityApp(name: String, bundleID: String) -> Bool {
        let lowerBundle = bundleID.lowercased()
        let lowerName = name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if securityBundleIDs.contains(lowerBundle) || securityAppNames.contains(lowerName) {
            return true
        }
        return lowerBundle.contains("keychain") || lowerBundle.contains("securityagent")
            || lowerBundle.contains("localauthentication")
    }

    private static func isSecureOrKeychainTarget(context: ActionSafetyContext) -> Bool {
        if context.isSecureField || context.targetRole == "AXSecureTextField" {
            return true
        }
        if isSecurityApp(name: context.appName, bundleID: context.appBundleID) {
            return true
        }
        if isCredentialLabel(context.windowTitle) {
            return true
        }
        if let label = context.targetLabel, isCredentialLabel(label) {
            return true
        }
        return false
    }

    private static func isCredentialLabel(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        if credentialLabelPhrases.contains(where: { lower.contains($0) }) {
            return true
        }
        let tokens = tokenize(lower)
        return !credentialLabelTokens.isDisjoint(with: tokens)
    }

    private static func destructiveLabelMatch(in raw: String) -> String? {
        let lower = raw.lowercased()
        if let phrase = destructiveLabelPhrases.first(where: { lower.contains($0) }) {
            return phrase
        }
        let tokens = tokenize(lower)
        for token in tokens where destructiveLabelTokens.contains(token) {
            return token
        }
        return nil
    }

    private static func isBlockedShellCommand(_ command: String) -> Bool {
        let normalized = command
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        if blockedShellPatterns.contains(where: { normalized.contains($0) }) {
            return true
        }
        if (normalized.contains("curl ") || normalized.contains("wget ")) &&
            (normalized.contains("| sh") || normalized.contains("| bash") || normalized.contains("| zsh")) {
            return true
        }
        return false
    }

    private static func isProtectedFilePath(_ path: String) -> Bool {
        let expanded = (path as NSString).expandingTildeInPath
        let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path.lowercased()
        if blockedPathPrefixes.contains(where: { standardized == $0 || standardized.hasPrefix($0 + "/") }) {
            return true
        }
        return blockedPathSubstrings.contains(where: { standardized.contains($0) })
    }

    private static func tokenize(_ text: String) -> [String] {
        text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }
}
