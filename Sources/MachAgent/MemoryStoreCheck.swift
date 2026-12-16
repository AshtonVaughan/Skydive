import Foundation
import MachCore

/// Exercises only a disposable directory and manually supplied desktop events.
package enum MemoryStoreCheck {
    private enum Failure: Error {
        case sessionIsolation, turnHistory, sessionReload, permissions, standingReload, appReload
        case acceptedSecret, persistedSecret, expiredEvent, eventCapacity, summary, reset, concurrentWrite
    }

    private static let bundle = "test.editor"

    package static func run() throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? manager.removeItem(at: folder) }
        let store = MemoryStore(directory: folder)
        guard store.remember(scope: "preference", key: "units", value: "metric", bundleID: nil),
              let entry = store.standing.allEntries().first else { throw Failure.standingReload }
        for _ in 0..<2 {
            guard store.remember(scope: "app", key: "layout", value: "split panes", bundleID: bundle)
            else { throw Failure.appReload }
        }
        try checkSession(store.session, url: folder.appending(path: "session.json"))
        try checkTimeline(store.timeline)

        func mode(_ url: URL) throws -> Int? {
            let attributes = try manager.attributesOfItem(atPath: url.path)
            return (attributes[.posixPermissions] as? NSNumber)?.intValue
        }
        guard try mode(folder) == 0o700 else { throw Failure.permissions }
        for name in ["instructions.json", "app_quirks.json", "session.json"] {
            guard try mode(folder.appending(path: name)) == 0o600 else { throw Failure.permissions }
        }

        let restored = MemoryStore(directory: folder)
        let entries = restored.standing.allEntries()
        guard entries.count == 1, entries.first?.id == entry.id, entries.first?.value == "metric",
              restored.standingPromptBlock(bundleID: nil).contains("metric") else { throw Failure.standingReload }
        let quirks = restored.apps.quirks(for: bundle)
        guard quirks.count == 1, quirks.first?.value == "split panes", quirks.first?.hitCount == 2,
              restored.standingPromptBlock(bundleID: bundle).contains("split panes"),
              !restored.standingPromptBlock(bundleID: "test.other").contains("split panes")
        else { throw Failure.appReload }

        let writers = [store, restored]
        DispatchQueue.concurrentPerform(iterations: 16) { index in
            writers[index % 2].apps.remember(bundleID: bundle, key: "layout", value: "split panes")
        }
        let apps = AppMemoryStore(fileURL: folder.appending(path: "app_quirks.json"))
        guard apps.quirks(for: bundle).first?.hitCount == 18 else { throw Failure.concurrentWrite }

        try checkSecrets(store, folder: folder)
        guard store.resetAll() else { throw Failure.reset }
        for empty in [store, MemoryStore(directory: folder)] {
            guard empty.standing.allEntries().isEmpty, empty.apps.allQuirks().isEmpty,
                  empty.timeline.recentEvents().isEmpty,
                  empty.session.promptContextJSON() == ConversationSession().promptContextJSON()
            else { throw Failure.reset }
        }
        // Handles opened before the reset must not write their old snapshots back.
        restored.session.setNote("new", value: "fresh")
        guard restored.remember(scope: "fact", key: "new", value: "fresh"),
              apps.remember(bundleID: bundle, key: "new", value: "fresh") else { throw Failure.reset }
        let fresh = MemoryStore(directory: folder)
        guard fresh.standing.allEntries().map(\.key) == ["new"], fresh.apps.allQuirks().map(\.key) == ["new"],
              fresh.session.turns.isEmpty, fresh.session.notes == ["new": "fresh"],
              fresh.forget(key: "new"), fresh.forget(key: "new", bundleID: bundle) else { throw Failure.reset }
        fresh.session.reset()
        let cleared = MemoryStore(directory: folder)
        guard cleared.standing.allEntries().isEmpty, cleared.apps.allQuirks().isEmpty,
              cleared.session.notes.isEmpty else { throw Failure.reset }
    }

    private static func checkSession(_ session: ConversationSession, url: URL) throws {
        let transient = ConversationSession()
        transient.setNote("draft", value: "local")
        guard transient.notes["draft"] == "local", ConversationSession().notes.isEmpty,
              session.notes.isEmpty else { throw Failure.sessionIsolation }

        for i in 1...31 {
            session.recordTurn(prompt: "Page \(i)", outcome: "Opened", app: "Editor", actions: ["T fixture"])
        }
        let history = ConversationSession(storageURL: url).turns
        guard history.count == 30, history.first?.userPrompt == "Page 2", history.last?.userPrompt == "Page 31",
              history.last?.actionsSummary == "T [redacted]" else { throw Failure.turnHistory }
        session.recordTurn(prompt: "Revert", outcome: "Done", app: "Editor", actions: "UNDO")
        session.setNote("page", value: "31")
        session.setActiveOverlays(["hint"])
        session.setLastScreenshot("/tmp/example.png")
        session.setActiveTaskSummary("Review draft")
        let loaded = ConversationSession(storageURL: url)
        guard loaded.turns.count == 30, loaded.undoCount == 1, loaded.lastTargetApp == "Editor",
              loaded.notes["page"] == "31", loaded.activeOverlayIDs == ["hint"],
              loaded.lastScreenshotPath == "/tmp/example.png", loaded.activeTaskSummary == "Review draft"
        else { throw Failure.sessionReload }
    }

    private static func checkSecrets(_ store: MemoryStore, folder: URL) throws {
        let marker = "sk-1234567890abcdef"
        let fixtures = [("field", marker), ("field", "ghp_example"), ("field", "Bearer example"),
                        ("field", "-----BEGIN PRIVATE KEY-----"), ("password", "hidden"), ("token", "hidden"),
                        ("accessToken", "hidden"), ("field", "secret_key=hidden"), ("field", "access_key=hidden")]
        for (key, value) in fixtures {
            guard !store.standing.remember(scope: "fact", key: key, value: value),
                  !store.apps.remember(bundleID: bundle, key: key, value: value) else { throw Failure.acceptedSecret }
        }
        store.timeline.record(AmbientEvent(timestamp: Date(), kind: .userNote, appName: "Editor",
                                           bundleID: bundle, detail: marker))
        guard !store.ambientPromptBlock().contains(marker) else { throw Failure.acceptedSecret }
        let session = store.session
        session.recordTurn(prompt: marker, outcome: marker, app: marker, actions: ["NOTE field \(marker)"])
        session.setNote("password", value: "hidden")
        session.setNote(marker, value: "hidden")
        session.setNote("field", value: marker)
        session.setActiveOverlays([marker])
        session.setLastScreenshot(marker)
        session.setActiveTaskSummary(marker)
        let json = try String(contentsOf: folder.appending(path: "session.json"), encoding: .utf8)
        guard !json.contains(marker), !json.contains("hidden"), !json.contains("T fixture")
        else { throw Failure.persistedSecret }
    }

    private static func checkTimeline(_ timeline: AmbientTimeline) throws {
        let now = Date()
        func add(_ detail: String, age: TimeInterval) {
            timeline.record(AmbientEvent(timestamp: now.addingTimeInterval(-age), kind: .userNote,
                                         appName: "Editor", bundleID: bundle, detail: detail))
        }
        add("expired", age: 1_801)
        add("recent", age: 1_740)
        guard timeline.recentEvents().map(\.detail) == ["recent"] else { throw Failure.expiredEvent }
        for i in 1...61 { add("Event \(i)", age: TimeInterval(61 - i)) }
        let events = timeline.recentEvents(limit: 100)
        guard events.count == 60, events.first?.detail == "Event 2", events.last?.detail == "Event 61",
              timeline.recentEvents().count == 12 else { throw Failure.eventCapacity }
        let summary = timeline.promptSummary(limit: 1)
        guard summary.contains("Editor"), summary.contains("Event 61"), !summary.contains("Event 60")
        else { throw Failure.summary }
        timeline.clear()
        timeline.record(AmbientEvent(kind: .windowChange, appName: "Safari", bundleID: "com.apple.Safari",
                                     detail: "Example — Private Browsing"))
        timeline.record(AmbientEvent(kind: .clipboardMeta, appName: "Keychain Access", bundleID: "test.keys",
                                     detail: "Text"))
        timeline.record(AmbientEvent(kind: .browserURL, appName: "Safari", bundleID: "com.apple.Safari",
                                     detail: "https://example.org/page?ref=campaign#section"))
        guard timeline.recentEvents().map(\.detail) == ["https://example.org/page"] else { throw Failure.summary }
    }
}
