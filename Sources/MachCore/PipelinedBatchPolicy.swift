import Foundation
import MachShared

/// Selects how much of a single planner reply may run as one pipelined batch,
/// and validates the live desktop between pipelined steps.
///
/// A batch is the longest *reversible* keyboard-driven prefix of a reply, capped
/// at `maxBatch` actions. Only the first action may target the frame the planner
/// saw (an element ID or a point); every later action must be keyboard input or
/// a wait, because element IDs and image coordinates expire with their frame.
///
/// Fences end a batch. A fenced action may still run when it is the very first
/// action of a reply, because the planner chose it against a fresh observation,
/// but nothing is ever pipelined after it and it is never appended to a batch.
package enum PipelinedBatchPolicy {
    /// Upper bound on actions dispatched for one cloud turn.
    package static let maxBatch = 8

    /// Roles that accept typed text without a fresh planner decision.
    package static let editableRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"
    ]

    /// Shortcuts that close, quit, delete or log out. Never pipelined.
    package static let destructiveChords: Set<String> = [
        "CMD+Q", "CMD+W", "CMD+BACKSPACE", "CMD+SHIFT+BACKSPACE", "CMD+ALT+BACKSPACE",
        "CMD+ALT+W", "CMD+SHIFT+W", "CMD+SHIFT+Q", "CMD+ALT+SHIFT+Q", "CMD+CTRL+Q",
        "CMD+ALT+ESC", "CMD+ALT+SHIFT+ESC"
    ]

    /// Shortcuts that irrevocably commit outbound content (send mail, post).
    /// Safe for a planner to choose on purpose, never safe to pipeline into.
    package static let commitChords: Set<String> = [
        "CMD+RETURN", "CMD+SHIFT+D", "CMD+P"
    ]

    /// Shortcuts that legitimately move keyboard focus to a new window or tab.
    package static let windowSpawningChords: Set<String> = [
        "CMD+N", "CMD+T", "CMD+SHIFT+N", "CMD+SHIFT+T", "CMD+ALT+N"
    ]

    /// Shortcuts that open an asynchronous modal sheet (such as Finder's Go to Folder)
    /// and must settle and be freshly observed before any text or Return is sent.
    package static let sheetOpeningChords: Set<String> = [
        "CMD+SHIFT+G"
    ]

    // MARK: Chords

    /// Canonical chord form: uppercase, aliases folded, modifiers ordered
    /// CMD, CTRL, ALT, SHIFT. `"command+delete"` becomes `"CMD+BACKSPACE"`.
    package static func normalizedChord(_ chord: String) -> String {
        let order = ["CMD", "CTRL", "ALT", "SHIFT"]
        let aliases = ["COMMAND": "CMD", "CONTROL": "CTRL", "OPTION": "ALT", "OPT": "ALT",
                       "DELETE": "BACKSPACE", "ENTER": "RETURN", "ESCAPE": "ESC"]
        let parts = chord.uppercased().split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { aliases[$0] ?? $0 }
        guard let key = parts.last else { return "" }
        let modifiers = Set(parts.dropLast()).sorted {
            (order.firstIndex(of: $0) ?? order.count) < (order.firstIndex(of: $1) ?? order.count)
        }
        return (modifiers + [key]).joined(separator: "+")
    }

    package static func isDestructive(_ chord: String) -> Bool {
        destructiveChords.contains(normalizedChord(chord))
    }

    package static func spawnsWindow(_ chord: String) -> Bool {
        windowSpawningChords.contains(normalizedChord(chord))
    }

    // MARK: Selection

    /// Why `action` ends a batch, or nil when it can be pipelined after
    /// another action.
    package static func fenceReason(for action: DesktopAction) -> String? {
        switch action {
        case .type, .wait, .pasteClipboard, .undo,
             .card, .arrow, .circle, .highlight, .recolor, .clearOverlay:
            return nil
        case .shortcut(let chord):
            let canonical = normalizedChord(chord)
            if destructiveChords.contains(canonical) { return "Destructive shortcut " + canonical }
            if commitChords.contains(canonical) { return "Committing shortcut " + canonical }
            if sheetOpeningChords.contains(canonical) { return "Sheet-opening shortcut " + canonical }
            return nil
        case .open: return "Application launch needs a fresh observation"
        case .tile: return "Window tiling changes geometry"
        case .screenshot: return "Screenshot needs a fresh observation"
        case .drag: return "Drag needs a fresh observation"
        case .ask: return "Clarification ends the turn"
        case .done, .completed: return "Completion claim ends the turn"
        case .note, .plan: return "Planner directive"
        case .element: return "Element IDs expire with their frame"
        case .click, .doubleClick, .rightClick, .scroll, .scrollAt:
            return "Image coordinates expire with their frame"
        case .hybrid(let command):
            switch command {
            case .remember, .forget, .checklist, .clickLabel, .fillLabel, .selectLabel, .waitFor:
                return nil
            default:
                return "Native tool needs a fresh observation"
            }
        }
    }

    private static func isOverlay(_ action: DesktopAction) -> Bool {
        switch action {
        case .card, .arrow, .circle, .highlight, .recolor, .clearOverlay: return true
        default: return false
        }
    }

    private static func isSemanticReflex(_ action: DesktopAction) -> Bool {
        switch action {
        case .hybrid(.clickLabel), .hybrid(.fillLabel), .hybrid(.selectLabel), .hybrid(.waitFor): return true
        default: return false
        }
    }

    private static func isNavigationOpener(_ action: DesktopAction) -> Bool {
        switch action {
        case .open, .hybrid(.openURL): return true
        default: return false
        }
    }

    private static func isAllowedAfterNavigation(_ action: DesktopAction) -> Bool {
        if isSemanticReflex(action) || isOverlay(action) { return true }
        switch action {
        case .wait, .hybrid(.remember), .hybrid(.forget), .hybrid(.checklist): return true
        default: return false
        }
    }

    /// May this action open a batch?
    private static func opensBatch(_ action: DesktopAction) -> Bool {
        switch action {
        case .element, .click, .doubleClick, .type, .wait, .open,
             .card, .arrow, .circle, .highlight, .recolor, .clearOverlay,
             .pasteClipboard, .undo:
            return true
        case .hybrid(let command):
            switch command {
            case .openURL, .clickLabel, .fillLabel, .selectLabel, .waitFor:
                return true
            default:
                return false
            }
        case .shortcut: return fenceReason(for: action) == nil
        default: return false
        }
    }

    /// The maximum safe prefix of `actions` to dispatch in one pipelined batch.
    /// The first action is always returned, so the planner's own decision is
    /// never discarded; everything after it must pass `fenceReason`.
    package static func selectBatch(_ actions: [DesktopAction]) -> [DesktopAction] {
        guard let first = actions.first else { return [] }
        var batch = [first]
        // Allow consecutive TILE commands in a single batch (e.g. TILE Safari left + TILE Notes right)
        // without allowing clicks or typing to follow geometry changes.
        if case .tile = first {
            for action in actions.dropFirst() {
                guard batch.count < maxBatch, case .tile = action else { break }
                batch.append(action)
            }
            return batch
        }
        guard opensBatch(first) else { return batch }
        let navigated = isNavigationOpener(first)
        for action in actions.dropFirst() {
            guard batch.count < maxBatch, fenceReason(for: action) == nil else { break }
            // After OPEN or OPEN_URL, only frame-independent semantic reflex, wait,
            // overlay, or memory/checklist directives may follow — never raw coordinates or focus-bound typing.
            if navigated && !isAllowedAfterNavigation(action) { break }
            batch.append(action)
        }
        // A trailing wait buys nothing without a following action, except
        // directly after a submission, where it lets the page settle before
        // the next observation.
        while batch.count > 1, case .wait = batch[batch.count - 1], !submits(batch[batch.count - 2]) {
            batch.removeLast()
        }
        return batch
    }

    private static func submits(_ action: DesktopAction) -> Bool {
        if case .shortcut(let chord) = action { return normalizedChord(chord) == "RETURN" || spawnsWindow(chord) }
        return false
    }

    // MARK: Between steps

    /// Validates the live desktop between two pipelined steps.
    /// Callers holding an input lease should use the `leaseValid:` overload.
    package static func shouldContinueBatch(after prior: DesktopAction, with next: DesktopAction,
                                            before: UniversalAppObserver.Snapshot,
                                            after: UniversalAppObserver.Snapshot) -> Bool {
        shouldContinueBatch(after: prior, with: next, before: before, after: after, leaseValid: true)
    }

    /// Continue only when the same application still owns the keyboard, no
    /// modal, menu or secure field appeared, the input lease survived, and the
    /// prior step left observable evidence that it landed where intended.
    package static func shouldContinueBatch(after prior: DesktopAction, with next: DesktopAction,
                                            before: UniversalAppObserver.Snapshot,
                                            after: UniversalAppObserver.Snapshot,
                                            leaseValid: Bool) -> Bool {
        if case .tile = prior, case .tile = next {
            return leaseValid && !after.modal && !after.secureFocus && after.openMenuItems.isEmpty
        }
        if isOverlay(prior) && isOverlay(next) {
            return true
        }
        if isSemanticReflex(next) {
            return leaseValid && !after.secureFocus && opensBatch(prior)
        }
        if isNavigationOpener(prior) || isSemanticReflex(prior) {
            switch next {
            case .wait, .card, .arrow, .circle, .highlight, .recolor, .clearOverlay,
                 .hybrid(.remember), .hybrid(.forget), .hybrid(.checklist):
                return leaseValid && !after.secureFocus
            default:
                break
            }
        }
        guard leaseValid, fenceReason(for: next) == nil, opensBatch(prior),
              before.pid == after.pid, !after.modal, !after.secureFocus, after.openMenuItems.isEmpty
        else { return false }

        // Only a new-window/tab shortcut may legitimately move us to another window.
        var windowMayChange = false
        if case .shortcut(let chord) = prior { windowMayChange = spawnsWindow(chord) }
        if !windowMayChange, before.windowID != after.windowID { return false }

        let field = after.focused.flatMap { $0.focused && editableRoles.contains($0.role) ? $0 : nil }
        let isCalculator = after.bundleID.caseInsensitiveCompare("com.apple.calculator") == .orderedSame ||
            after.appName.caseInsensitiveCompare("Calculator") == .orderedSame

        switch next {
        case .wait, .card, .arrow, .circle, .highlight, .recolor, .clearOverlay,
             .hybrid(.remember), .hybrid(.forget), .hybrid(.checklist):
            return true
        case .pasteClipboard, .undo:
            return true
        case .type:
            // Typed text must have an editable destination, except as the
            // continuation of an earlier keystroke into the same app-level
            // input surface (Calculator, terminals) that already accepted it.
            if let field {
                return targets(prior, field: field, before: before)
            }
            if isCalculator {
                switch prior {
                case .shortcut, .wait, .click, .element: return true
                case .type: return landed(prior, before: before, after: after)
                default: return false
                }
            }
            if case .type = prior { return landed(prior, before: before, after: after) }
            return false
        case .shortcut:
            switch prior {
            case .type:
                return landed(prior, before: before, after: after)
            case .element, .click, .doubleClick:
                return after.axChanged(from: before) || field != nil
            case .shortcut, .wait,
                 .hybrid(.clickLabel), .hybrid(.fillLabel), .hybrid(.selectLabel), .hybrid(.waitFor):
                return true
            default:
                return false
            }
        default:
            return false
        }
    }

    /// Does the focused editable field plausibly belong to the prior step?
    private static func targets(_ prior: DesktopAction, field: UniversalAppObserver.Element,
                                before: UniversalAppObserver.Snapshot) -> Bool {
        switch prior {
        case .element(let id):
            guard let selected = before.element(id) else { return false }
            if selected.id == field.id && selected.role == field.role && selected.label == field.label {
                return true
            }
            // Web forms often hand focus to an inner field of the pressed control.
            return selected.frame.intersects(field.frame) && !selected.frame.isEmpty
        case .click, .doubleClick:
            // The click must have produced (or kept) focus in an editable field.
            return true
        case .shortcut, .wait:
            // CMD+L, CMD+T, CMD+N, TAB, CMD+A: keyboard focus is now in an editable field.
            return true
        case .type:
            // Keep typing only into the same field.
            guard let old = before.focused else { return false }
            return old.id == field.id && old.role == field.role
        default:
            return false
        }
    }

    /// Evidence that typed text reached the application before submitting it.
    private static func landed(_ prior: DesktopAction, before: UniversalAppObserver.Snapshot,
                               after: UniversalAppObserver.Snapshot) -> Bool {
        guard case .type(let typed) = prior else { return false }
        if let value = after.focused?.value, editableRoles.contains(after.focused?.role ?? "") {
            // Autocomplete may extend the URL; it must never drop what we typed.
            let needle = typed.trimmingCharacters(in: .whitespaces)
            return value != before.focused?.value &&
                (needle.isEmpty || value.localizedCaseInsensitiveContains(needle))
        }
        // No editable focus (calculators, canvases): require any observable change.
        return after.axChanged(from: before) || after.fingerprint != before.fingerprint || after.ocr != before.ocr
    }
}
