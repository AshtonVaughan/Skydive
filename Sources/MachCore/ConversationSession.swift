import Foundation
import Synchronization

/// Keep one instance per conversation across goals. No prompt data is written to disk.
package final class ConversationSession: Sendable {
    package struct Turn: Encodable, Sendable {
        package let userPrompt: String
        package let outcome: String
        package let appName: String?
        package let actionsSummary: String
        package let timestamp: Date
    }

    private struct State: Encodable, Sendable {
        var turns: [Turn] = []
        var notes: [String: String] = [:]
        var activeOverlayIDs: [String] = []
        var lastTargetApp: String?
        var lastScreenshotPath: String?
        var undoCount = 0
    }

    private let state = Mutex(State())

    package init() {}

    package var turns: [Turn] { state.withLock { $0.turns } }
    package var notes: [String: String] { state.withLock { $0.notes } }
    package var activeOverlayIDs: [String] { state.withLock { $0.activeOverlayIDs } }
    package var lastTargetApp: String? { state.withLock { $0.lastTargetApp } }
    package var lastScreenshotPath: String? { state.withLock { $0.lastScreenshotPath } }
    package var undoCount: Int { state.withLock { $0.undoCount } }

    package func recordTurn(prompt: String, outcome: String, app: String?, actions: [String]) {
        let summary = actions.map { $0.hasPrefix("T ") ? "T [redacted]" : $0 }.joined(separator: "\n")
        let undos = actions.count { $0 == "UNDO" }
        state.withLock { current in
            current.turns.append(Turn(userPrompt: prompt, outcome: outcome, appName: app,
                                      actionsSummary: summary, timestamp: Date()))
            if current.turns.count > 12 { current.turns.removeFirst() }
            if let app, !app.isEmpty { current.lastTargetApp = app }
            current.undoCount += undos
        }
    }

    package func recordTurn(prompt: String, outcome: String, app: String?, actions: String) {
        recordTurn(prompt: prompt, outcome: outcome, app: app, actions: actions.components(separatedBy: "\n"))
    }

    package func setNote(_ key: String, value: String) {
        state.withLock { $0.notes[key] = value }
    }

    package func setActiveOverlays(_ ids: [String]) {
        state.withLock { $0.activeOverlayIDs = ids }
    }

    package func setLastScreenshot(_ path: String?) {
        state.withLock { $0.lastScreenshotPath = path }
    }

    package func promptContextJSON() -> String {
        let snapshot = state.withLock { $0 }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(snapshot) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    package func reset() {
        state.withLock { $0 = State() }
    }
}
