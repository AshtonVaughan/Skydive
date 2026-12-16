import Foundation
import MachCore

/// Offline checks. Never load the user's learned records or dispatch desktop actions.
package enum SuperSkillsCheck {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    package static func run() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = SkillEngine(learnedDirectory: folder)
        let expected: Set<String> = [
            "macos-universal", "safari-chrome", "vscode-cursor", "terminal-shell", "finder-files",
            "mail-gmail", "calendar-reminders", "notes-textedit", "spreadsheets", "docs-slides",
            "photoshop", "video-editing", "blender", "figma", "xcode", "preview-pdf", "messaging-chat",
            "live-teaching-overlays", "cross-app-research", "debugging-recovery", "website-building",
            "presentation-design", "file-organization", "video-watching", "screen-analysis"
        ]
        let catalog = engine.allPlaybooks()
        guard catalog.count == 25, Set(catalog.map(\.id)) == expected, catalog.allSatisfy(\.isBuiltIn) else {
            throw Failure("Expected exactly 25 distinct built-in playbooks.")
        }
        for book in catalog {
            let sections = [book.intentKeywords, book.entrypoints, book.recipes, book.pitfalls, book.verificationSignals]
            guard sections.allSatisfy({ !$0.isEmpty && $0.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } })
            else { throw Failure("Missing guidance in \(book.id).") }
        }
        try checkRouting(engine)
        try checkDistillation(engine, folder: folder)
        print("Super skills passed for 25 playbooks, nine workflows and verified recipe reuse.")
    }

    private static func checkRouting(_ engine: SkillEngine) throws {
        func expect(_ id: String, _ goal: String, bundle: String? = nil, app: String? = nil, title: String? = nil) throws {
            let matches = engine.match(goal: goal, bundleID: bundle, appName: app, windowTitle: title)
            guard matches.first?.playbook.id == id else {
                throw Failure("Expected \(id) first for '\(goal)', got \(matches.map { $0.playbook.id }).")
            }
            let prompt = engine.promptBlock(for: matches)
            for book in matches.map(\.playbook) {
                guard book.recipes.allSatisfy(prompt.contains) else {
                    throw Failure("Prompt lost \(book.id) instructions for '\(goal)'.")
                }
            }
        }
        try expect("blender", "Add a cube, bevel the mesh and render a scene")
        try expect("blender", "Set the camera view", bundle: "org.blenderfoundation.blender")
        try expect("video-editing", "Cut the timeline and adjust Lumetri", bundle: "com.adobe.PremierePro.26")
        try expect("video-editing", "Export video from the render queue", app: "DaVinci Resolve")
        try expect("video-editing", "Blade the clip", bundle: "com.apple.FinalCut")
        try expect("video-editing", "Trim this clip", app: "QuickTime Player", title: "Movie — QuickTime Player")
        try expect("website-building", "Build a responsive React landing page with Tailwind and preview in Chrome")
        try expect("website-building", "Create a website", title: "index.html")
        try expect("presentation-design", "Make a slide deck with speaker notes", app: "Keynote")
        try expect("presentation-design", "Design a Google Slides presentation and export to PDF")
        try expect("presentation-design", "Add an agenda", bundle: "com.microsoft.Powerpoint")
        try expect("mail-gmail", "Draft an email with attachments", bundle: "com.apple.mail")
        try expect("mail-gmail", "Compose a reply in Gmail", title: "Inbox - Gmail")
        try expect("file-organization", "Organize my Downloads folder by type", bundle: "com.apple.finder",
                   app: "Finder", title: "Downloads")
        try expect("finder-files", "Get info for a file in this folder", app: "Finder")
        try expect("safari-chrome", "Search the web for train times")
        try expect("safari-chrome", "Research travel times across tabs", bundle: "com.apple.Safari")
        try expect("cross-app-research", "Compare sources and synthesize a research brief with citations")
        try expect("video-watching", "Watch this YouTube video in Safari and explain what happens")
        try expect("video-watching", "Pause and rewind", app: "QuickTime Player", title: "Movie — QuickTime Player")
        try expect("video-watching", "Play fullscreen", bundle: "org.videolan.vlc")
        try expect("screen-analysis", "What's on my screen?")
        try expect("screen-analysis", "Explain this error message")
        try expect("screen-analysis", "Compare these windows side by side")
        try expect("live-teaching-overlays", "Teach me with an arrow without clicking", app: "Safari")

        // A foreground app can outweigh intent alone. Keep the full workflow in the same prompt.
        for (goal, title, id) in [
            ("Watch this video", "Tutorial - YouTube", "video-watching"),
            ("Compose an email", "Inbox - Gmail", "mail-gmail"),
            ("Explain this chart", "Dashboard", "screen-analysis")
        ] {
            let matches = engine.match(goal: goal, bundleID: "com.apple.Safari", appName: "Safari", windowTitle: title)
            let prompt = engine.promptBlock(for: matches)
            guard let book = matches.first(where: { $0.playbook.id == id })?.playbook,
                  book.recipes.allSatisfy(prompt.contains) else { throw Failure("Missing \(id) in Safari.") }
        }
    }

    private static func checkDistillation(_ engine: SkillEngine, folder: URL) throws {
        func trace(_ pairs: [(String, String)]) -> DistillationInput {
            DistillationInput(objective: "Save a plain text file in TextEdit for birchquill@example.org",
                              apps: ["TextEdit"], bundleIDs: ["com.apple.TextEdit"],
                              actions: pairs.map(\.0), outcomes: pairs.map(\.1), hadRecovery: true, stepCount: pairs.count)
        }
        let winning = [
            ("K CMD+N", "Window changed"), ("K CMD+A", "Selected"), ("T copperquill", "Focused value changed"),
            ("MENU File > Save", "Modal appeared"), ("K RETURN", "Verified token=silverbirch")
        ]
        let noise = [
            ("K CMD+W", "No meaningful change observed"), ("K CMD+P", "Action refused — escalating"),
            ("K CMD+X", "Dead repeat suppressed"), ("K TAB", "Subcontext updated (sheet)"),
            ("K CMD+O", "Window updated (resize)"), ("K CMD+D", "Verified but reverted"),
            ("K ESC", "Verified"), ("WAIT 400", "Verified"), ("K CMD+S", "Failed")
        ]
        let noisy = trace([
            winning[0], ("K CMD+P", "Modal appeared"), ("T discarded", "Focused value changed"), ("K ESCAPE", "Window changed")
        ] + noise + [
            winning[1], ("WAIT 150", "Window changed"), winning[1], ("K CMD+V", "Verified"), ("UNDO", "Verified"),
            winning[2], ("K CMD+Z", "Action refused"), winning[3], winning[4], winning[4]
        ])
        let book = SkillDistiller.distillLocally(noisy)
        let expected = ["K CMD+N", "K CMD+A", "Enter {value} in the verified field", "MENU File > Save", "K RETURN"]
        let json = String(decoding: try JSONEncoder().encode(book), as: UTF8.self).lowercased()
        guard SkillDistiller.shouldDistill(noisy), book.recipes == expected, book.successCount == 1,
              book.id == SkillDistiller.distillLocally(trace(winning)).id,
              !["birchquill", "copperquill", "silverbirch", "discarded"].contains(where: json.contains)
        else { throw Failure("Distillation changed the winning path, lost initial credit or retained private input.") }

        let empty = trace(noise)
        guard !SkillDistiller.shouldDistill(empty), SkillDistiller.distillLocally(empty).successCount == 0 else {
            throw Failure("Unverified actions earned credit.")
        }
        let long = trace([winning[0], ("LIST_TABS", "Found 3 browser tabs."), ("S 80", "Verified"),
                          ("READ_TOOL ls /tmp", "Inspection completed."), ("C 44 50", "Focus changed")] + winning.dropFirst())
        let steps = SkillDistiller.distillLocally(long).recipes
        guard steps.count <= 6, steps.first == expected.first, steps.suffix(4).elementsEqual(expected.suffix(4)) else {
            throw Failure("Long recipe lost the opening command, value or completion.")
        }
        let save = ["OPEN TextEdit", "K CMD+N", "K CMD+SHIFT+T", "T body", "K CMD+S", "K CMD+SHIFT+G",
                    "T folder", "K RETURN", "K CMD+A", "T filename", "K RETURN", "K CMD+W"]
        let saveSteps = SkillDistiller.distillLocally(trace(save.map { ($0, "Verified") })).recipes
        let fields = ["K CMD+N", "T first", "K TAB", "T second", "MENU File > Save", "T filename", "K RETURN"]
        let fieldSteps = SkillDistiller.distillLocally(trace(fields.map { ($0, "Verified") })).recipes
        for recipe in [saveSteps, fieldSteps] {
            guard recipe.count <= 6, recipe.filter({ $0.contains("{value}") }).count == 3 else {
                throw Failure("Compression lost a distinct input field.")
            }
        }
        guard fieldSteps.contains(where: { $0.contains("K TAB") }),
              saveSteps.contains(where: { $0.contains("K CMD+SHIFT+G") }), saveSteps.last == "K CMD+W" else {
            throw Failure("Compression lost field navigation or the final command.")
        }
        try engine.saveLearned(book)
        let reloaded = SkillEngine(learnedDirectory: folder)
        let match = reloaded.match(goal: "Save a plain text file in TextEdit", bundleID: "com.apple.TextEdit",
                                   appName: "TextEdit", windowTitle: nil).first
        guard match?.playbook.id == book.id, match?.playbook.successCount == 1 else {
            throw Failure("Verified recipe did not survive and win the next matching run.")
        }
    }
}
