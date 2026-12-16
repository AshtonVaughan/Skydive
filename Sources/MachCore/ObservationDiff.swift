import Foundation

/// Evidence from the observations on either side of a single desktop action.
package struct ObservationDiff: Codable, Sendable {
    package let appChanged: Bool
    package let windowChanged: Bool
    package let titleChanged: Bool
    package let addedControls: [String]
    package let removedControls: [String]
    package let focusDelta: String?
    package let valueDelta: String?
    package let readoutChanges: [String]
    package let visualDeltaPct: Double
    package let diagnosis: String

    package init(before: UniversalAppObserver.Snapshot, after: UniversalAppObserver.Snapshot,
                 visualDeltaPct: Double, action: DesktopAction) {
        appChanged = before.pid != after.pid || before.bundleID != after.bundleID || before.appName != after.appName
        let sameWindow = !appChanged && before.windowID == after.windowID
        windowChanged = !sameWindow || before.windowFrame != after.windowFrame
        titleChanged = before.windowTitle != after.windowTitle
        self.visualDeltaPct = visualDeltaPct.isFinite ? max(0, min(100, visualDeltaPct)) : 0

        let old = Self.labels(before), new = Self.labels(after)
        addedControls = Array(Self.additions(new, over: old).prefix(10))
        removedControls = Array(Self.additions(old, over: new).prefix(10))
        readoutChanges = Self.additions(after.readouts, over: before.readouts)
        focusDelta = Self.focusChange(before, after, sameWindow: sameWindow)
        valueDelta = sameWindow ? Self.valueChange(before, after) : nil

        if after.secureFocus {
            diagnosis = "A secure field has focus. Stop input and ask the user to take over."
        } else if after.modal {
            diagnosis = "A modal is present. Inspect it before continuing with the underlying window."
        } else if appChanged {
            diagnosis = "Switched to \(after.appName). Locate the target in the new app."
        } else if windowChanged || titleChanged {
            diagnosis = "Window \(windowChanged ? "changed" : "retitled"). Check the active document and targets."
        } else if Set(before.readouts) != Set(after.readouts) {
            diagnosis = "Readouts changed. Compare the result with the requested value."
        } else if valueDelta != nil {
            diagnosis = "Verify the new value against the goal before editing again."
        } else if focusDelta != nil {
            diagnosis = "Confirm the new focus before typing."
        } else if !addedControls.isEmpty || !removedControls.isEmpty {
            diagnosis = "Controls changed. Choose a target from the current observation."
        } else if after.axChanged(from: before) {
            diagnosis = "AX state changed. Verify the result before continuing."
        } else if self.visualDeltaPct >= 0.02 {
            // Use the same threshold as PostActionVerification for small redraws.
            diagnosis = String(format: "%.2f%% visual change only. Inspect the new frame.", self.visualDeltaPct)
        } else {
            diagnosis = Self.noChange(action, percent: self.visualDeltaPct)
        }
    }

    package var summaryLine: String {
        var parts = [diagnosis]
        if let valueDelta { parts.append(valueDelta) }
        if let focusDelta { parts.append(focusDelta) }
        if !readoutChanges.isEmpty { parts.append(readoutChanges.prefix(2).joined(separator: ", ")) }
        if !addedControls.isEmpty { parts.append("+" + addedControls.prefix(3).joined(separator: ", ")) }
        if !removedControls.isEmpty { parts.append("-" + removedControls.prefix(3).joined(separator: ", ")) }
        let line = parts.joined(separator: " | ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(line.prefix(220))
    }

    private typealias Snapshot = UniversalAppObserver.Snapshot
    private typealias Element = UniversalAppObserver.Element

    private static func labels(_ snapshot: Snapshot) -> [String] {
        snapshot.elements.compactMap { element in
            guard !snapshot.secureFocus || !element.focused else { return nil }
            return element.label.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Retain observation priority even when multiple rows have the same text.
    private static func additions(_ current: [String], over prior: [String]) -> [String] {
        var seen = Set(prior)
        return current.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    // IDs are window-local and a disappearing control can free its slot for a
    // different role or label. ID zero denotes a focus outside the ranked rows.
    private static func sameControl(_ a: Element, _ b: Element) -> Bool {
        a.id == b.id && a.role == b.role && a.label == b.label && (a.id != 0 || a.frame == b.frame)
    }

    private static func focusChange(_ before: Snapshot, _ after: Snapshot, sameWindow: Bool) -> String? {
        func name(_ snapshot: Snapshot) -> String {
            if snapshot.secureFocus { return "secure field" }
            guard let field = snapshot.focused else { return "none" }
            return field.label.isEmpty ? field.role : field.label
        }
        if before.secureFocus == after.secureFocus {
            if before.focused == nil && after.focused == nil { return nil }
            if sameWindow, let a = before.focused, let b = after.focused, sameControl(a, b) { return nil }
        }
        return "Focus moved: \(name(before)) -> \(name(after))"
    }

    private static func valueChange(_ before: Snapshot, _ after: Snapshot) -> String? {
        guard !before.secureFocus, !after.secureFocus else { return nil }
        func preview(_ text: String) -> String {
            text.isEmpty ? "(empty)" : UniversalAppObserver.readout(text) ?? "[redacted]"
        }
        func change(_ a: Element?, _ b: Element) -> String? {
            guard let a, sameControl(a, b), let old = a.value, let new = b.value, old != new else { return nil }
            return "Value changed: \(preview(old)) -> \(preview(new))"
        }
        if let focus = after.focused, let delta = change(before.focused, focus) { return delta }
        for element in after.elements where element.value != nil {
            if let delta = change(before.element(element.id), element) { return delta }
        }
        return nil
    }

    private static func noChange(_ action: DesktopAction, percent: Double) -> String {
        let amount = percent == 0 ? "0.0" : String(format: "%.3f", percent)
        let evidence = "\(amount)% visual change and no AX change."
        switch action {
        case .click, .doubleClick, .rightClick, .element:
            return "Click produced \(evidence) The target may be occluded or inactive. Try MENU, a shortcut, or ZOOM."
        case .scroll, .scrollAt:
            return "Scroll produced \(evidence) Check the scroll area and whether it reached the edge."
        case .type, .pasteClipboard, .shortcut:
            return "Input produced \(evidence) Verify the focused field and its value before retrying."
        case .drag:
            return "Drag produced \(evidence) Check the handle and drop location with ZOOM."
        case .open:
            return "Activation produced \(evidence) Check whether the requested app is already frontmost."
        default:
            return "\(evidence) Verify the expected outcome before repeating the action."
        }
    }
}
