import Foundation

/// Keep one instance per conversation across goals. Persistence is opt-in.
package final class ConversationSession: Sendable {
    package struct Turn: Codable, Sendable {
        package let userPrompt: String
        package let outcome: String
        package let appName: String?
        package let actionsSummary: String
        package let timestamp: Date

        fileprivate func sanitized() -> Turn {
            let lines = actionsSummary.components(separatedBy: .newlines).map { line in
                let action = line.trimmingCharacters(in: .whitespaces)
                return action.hasPrefix("T ") || action.hasPrefix("T\t") ? "T [redacted]" : line
            }
            return Turn(userPrompt: MemorySanitizer.safe(userPrompt) ?? "[redacted]",
                        outcome: MemorySanitizer.safe(outcome) ?? "[redacted]",
                        appName: MemorySanitizer.safe(appName),
                        actionsSummary: MemorySanitizer.safe(lines.joined(separator: "\n")) ?? "[redacted]",
                        timestamp: timestamp)
        }
    }

    private static let capacity = 30

    struct State: Codable, Sendable {
        var turns: [Turn] = []
        var notes: [String: String] = [:]
        var activeOverlayIDs: [String] = []
        var lastTargetApp: String?
        var lastScreenshotPath: String?
        var activeTaskSummary: String?
        var undoCount = 0

        func sanitized() -> State {
            State(turns: turns.suffix(capacity).map { $0.sanitized() },
                  notes: notes.filter { MemorySanitizer.accepts(key: $0.key, value: $0.value) },
                  activeOverlayIDs: activeOverlayIDs.compactMap(MemorySanitizer.safe),
                  lastTargetApp: MemorySanitizer.safe(lastTargetApp),
                  lastScreenshotPath: MemorySanitizer.safe(lastScreenshotPath),
                  activeTaskSummary: MemorySanitizer.safe(activeTaskSummary),
                  undoCount: max(0, undoCount))
        }
    }

    private let storage: MemoryStorage
    private let isPersistent: Bool

    package convenience init() { self.init(storageURL: nil) }

    package convenience init(storageURL: URL?) {
        self.init(storage: MemoryStorage(sessionURL: storageURL))
    }

    init(storage: MemoryStorage) {
        self.storage = storage
        isPersistent = storage.state.withLock { $0.session.isPersistent }
    }

    package static func persistent(baseDirectory: URL = MemoryStore.defaultDirectory) -> ConversationSession {
        ConversationSession(storageURL: baseDirectory.appending(path: "session.json"))
    }

    private var snapshot: State { storage.state.withLock { $0.session.value } }

    package var turns: [Turn] { snapshot.turns }
    package var notes: [String: String] { snapshot.notes }
    package var activeOverlayIDs: [String] { snapshot.activeOverlayIDs }
    package var lastTargetApp: String? { snapshot.lastTargetApp }
    package var lastScreenshotPath: String? { snapshot.lastScreenshotPath }
    package var activeTaskSummary: String? { snapshot.activeTaskSummary }
    package var undoCount: Int { snapshot.undoCount }

    private func update(_ change: (inout State) -> Void) {
        storage.update(\.session) { current in
            change(&current)
            return true
        }
    }

    package func recordTurn(prompt: String, outcome: String, app: String?, actions: [String]) {
        let summary = actions.map { $0.hasPrefix("T ") ? "T [redacted]" : $0 }.joined(separator: "\n")
        let undos = actions.count { $0 == "UNDO" }
        let input = Turn(userPrompt: prompt, outcome: outcome, appName: app, actionsSummary: summary, timestamp: Date())
        let turn = isPersistent ? input.sanitized() : input
        update { current in
            current.turns.append(turn)
            if current.turns.count > Self.capacity { current.turns.removeFirst() }
            if let app = turn.appName, !app.isEmpty { current.lastTargetApp = app }
            current.undoCount = min(current.undoCount, Int.max - undos) + undos
        }
    }

    package func recordTurn(prompt: String, outcome: String, app: String?, actions: String) {
        recordTurn(prompt: prompt, outcome: outcome, app: app, actions: actions.components(separatedBy: "\n"))
    }

    package func setNote(_ key: String, value: String) {
        guard !isPersistent || MemorySanitizer.accepts(key: key, value: value) else { return }
        update { $0.notes[key] = value }
    }

    package func setActiveOverlays(_ ids: [String]) {
        let safeIDs = isPersistent ? ids.compactMap(MemorySanitizer.safe) : ids
        update { $0.activeOverlayIDs = safeIDs }
    }

    package func setLastScreenshot(_ path: String?) {
        update { $0.lastScreenshotPath = isPersistent ? MemorySanitizer.safe(path) : path }
    }

    package func setActiveTaskSummary(_ summary: String?) {
        update { $0.activeTaskSummary = isPersistent ? MemorySanitizer.safe(summary) : summary }
    }

    package func promptContextJSON() -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(snapshot) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    package func reset() {
        update { $0 = State() }
    }
}
