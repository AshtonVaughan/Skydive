import Foundation
import MachCore
import Synchronization

package enum FileAndWebToolsCheck {
    private enum Failure: Error {
        case protectedPath, approval, sensitiveWrite, atomicWrite, symlink, patch, ambiguous, missing
        case preview, collision, organize, move(String), skippedItem, undoCollision, undo, restore(String), date, flatten
        case staleEdit, manifest, webAddress, extraction, extractionTime(Duration), sensitivePage, search(String)
    }

    package static func run() async throws {
        try await isolated(checkFiles)
        try await isolated(checkOrganization)
        try await isolated(checkOtherStrategies)
        try await isolated(checkManifest)
        try await isolated { _ in try checkWeb() }
    }

    private static func isolated(_ check: (URL) async throws -> Void) async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        try await check(root)
    }

    private static func checkFiles(in root: URL) async throws {
        let manager = FileManager.default
        // Even if validation regresses, never grant permission to write outside the fixture.
        for path in ["~/.ssh/id_rsa", "/etc/hosts", "~/Library/Keychains/login.keychain-db",
                     "~/.AWS/credentials", "~/.gnupg/config", "~/.devinhacker/data", "/var/db/fixture",
                     "/System/fixture", "/Library/fixture", "/usr/fixture", "/bin/fixture", "/sbin/fixture"] {
            let prompted = Mutex(false)
            let result = await FileAndWebTools.writeFile(path: path, content: "fixture", approved: true) { _ in
                prompted.withLock { $0 = true }
                return false
            }
            guard !result.ok, !prompted.withLock({ $0 }) else { throw Failure.protectedPath }
        }
        let folder = root.appending(path: "nested")
        let file = folder.appending(path: "notes.md")
        let disabled = await FileAndWebTools.writeFile(path: file.path, content: "a", approved: false) { _ in true }
        let denied = await FileAndWebTools.writeFile(path: file.path, content: "b", approved: true) { _ in false }
        guard !disabled.ok, !denied.ok, !manager.fileExists(atPath: folder.path) else { throw Failure.approval }
        let sensitive = await FileAndWebTools.writeFile(path: file.path, content: "token=fixture", approved: true) { _ in true }
        guard !sensitive.ok, sensitive.data == nil, !manager.fileExists(atPath: file.path) else {
            throw Failure.sensitiveWrite
        }
        let first = await FileAndWebTools.writeFile(path: file.path, content: "original", approved: true) { _ in true }
        guard first.ok else { throw Failure.atomicWrite }
        let original = try FileHandle(forReadingFrom: file)
        defer { try? original.close() }
        let expected = "café\n\told old"
        let written = await FileAndWebTools.writeFile(path: file.path, content: #"café\n\told old"#, approved: true) {
            $0 == "Write file \(file.path) (\(expected.utf8.count) bytes)"
        }
        guard written.ok, try original.readToEnd() == Data("original".utf8),
              try String(contentsOf: file, encoding: .utf8) == expected else { throw Failure.atomicWrite }

        let link = root.appending(path: "link")
        let parentLink = root.appending(path: "alias")
        try manager.createSymbolicLink(at: link, withDestinationURL: file)
        try manager.createSymbolicLink(at: parentLink, withDestinationURL: folder)
        let unsafe = await FileAndWebTools.writeFile(path: link.path, content: "x", approved: true) { _ in true }
        let redirected = await FileAndWebTools.writeFile(path: parentLink.appending(path: "notes.md").path,
                                                          content: "x", approved: true) { _ in true }
        guard !unsafe.ok, !redirected.ok, try manager.destinationOfSymbolicLink(atPath: link.path) == file.path,
              try String(contentsOf: file, encoding: .utf8) == expected else { throw Failure.symlink }
        func patch(_ target: String, _ replacement: String, all: Bool = false) async -> ToolResult {
            await FileAndWebTools.patchFile(path: file.path, target: target, replacement: replacement,
                                            replaceAll: all, approved: true) { _ in true }
        }
        guard !(await patch("absent", "x")).ok else { throw Failure.missing }
        guard !(await patch("old", "x")).ok else { throw Failure.ambiguous }
        guard !(await patch("café", "token=fixture")).ok,
              try String(contentsOf: file, encoding: .utf8) == expected else { throw Failure.sensitiveWrite }
        guard await patch("café", "tea").ok, await patch("old", "new", all: true).ok,
              try String(contentsOf: file, encoding: .utf8) == "tea\n\tnew new" else { throw Failure.patch }
        let stale = await FileAndWebTools.patchFile(path: file.path, target: "tea", replacement: "coffee",
                                                   approved: true) { _ in
            do { try Data("new edit".utf8).write(to: file, options: .atomic) }
            catch { return false }
            return true
        }
        guard !stale.ok, try String(contentsOf: file, encoding: .utf8) == "new edit" else { throw Failure.staleEdit }
    }

    private static func checkOrganization(in root: URL) async throws {
        let manager = FileManager.default
        let folder = root.appending(path: "Downloads")
        let manifest = root.appending(path: "undo/last_organize.json")
        let files = ["a.png": "Images", "b.pdf": "Documents", "c.mp4": "Videos", "d.py": "Code",
                     "e.key": "Presentations", "f.zip": "Archives", "g.mp3": "Audio", "h.xlsx": "Spreadsheets",
                     "i.xyzzy": "Other", "j.JPG": "Images", "k.swift": "Code"]
        let names = Array(files.keys) + [".hidden"]
        let app = folder.appending(path: "Demo.app")
        let link = folder.appending(path: "alias.png")
        try manager.createDirectory(at: app, withIntermediateDirectories: true)
        for name in names { try Data(name.utf8).write(to: folder.appending(path: name)) }
        try manager.createSymbolicLink(atPath: link.path, withDestinationPath: "a.png")
        let initial = Set(try manager.contentsOfDirectory(atPath: folder.path))
        func organize(dryRun: Bool, allow: Bool) async -> ToolResult {
            await FileAndWebTools.organizeFiles(directory: folder.path, strategy: "by-type", dryRun: dryRun,
                                                manifestURL: manifest, approved: allow) { _ in allow }
        }
        let preview = await organize(dryRun: true, allow: false)
        let denied = await organize(dryRun: false, allow: false)
        let declined = await FileAndWebTools.organizeFiles(directory: folder.path, strategy: "by-type", dryRun: false,
                                                           manifestURL: manifest, approved: true) { _ in false }
        guard preview.ok, !denied.ok, !declined.ok, let plan = preview.data,
              files.allSatisfy({ plan.contains("\($0.value)/\($0.key)") }),
              try Set(manager.contentsOfDirectory(atPath: folder.path)) == initial,
              !manager.fileExists(atPath: manifest.deletingLastPathComponent().path) else { throw Failure.preview }
        let images = folder.appending(path: "Images")
        let existing = images.appending(path: "j.JPG")
        try manager.createDirectory(at: images, withIntermediateDirectories: false)
        try Data("keep".utf8).write(to: existing)
        guard !(await organize(dryRun: false, allow: true)).ok, try Data(contentsOf: existing) == Data("keep".utf8),
              try Set(manager.contentsOfDirectory(atPath: folder.path)) == initial.union(["Images"]),
              !manager.fileExists(atPath: manifest.path) else { throw Failure.collision }
        try manager.removeItem(at: images)
        guard await organize(dryRun: false, allow: true).ok,
              manager.fileExists(atPath: manifest.path) else { throw Failure.organize }
        for (name, category) in files {
            guard !manager.fileExists(atPath: folder.appending(path: name).path),
                  try Data(contentsOf: folder.appending(path: "\(category)/\(name)")) == Data(name.utf8) else {
                throw Failure.move(name)
            }
        }
        guard manager.fileExists(atPath: app.path), manager.fileExists(atPath: folder.appending(path: ".hidden").path),
              try manager.destinationOfSymbolicLink(atPath: link.path) == "a.png" else { throw Failure.skippedItem }

        // A newly created file at the original path must survive a failed undo.
        let conflict = folder.appending(path: "a.png")
        try Data("new".utf8).write(to: conflict)
        guard !FileAndWebTools.undoLastOrganize(manifestURL: manifest).ok,
              try Data(contentsOf: conflict) == Data("new".utf8),
              files.allSatisfy({ manager.fileExists(atPath: folder.appending(path: "\($0.value)/\($0.key)").path) })
        else { throw Failure.undoCollision }
        try manager.removeItem(at: conflict)
        guard FileAndWebTools.undoLastOrganize(manifestURL: manifest).ok else { throw Failure.undo }
        guard try Set(manager.contentsOfDirectory(atPath: folder.path)) == initial,
              !manager.fileExists(atPath: manifest.path) else { throw Failure.undo }
        for name in names {
            guard try Data(contentsOf: folder.appending(path: name)) == Data(name.utf8) else {
                throw Failure.restore(name)
            }
        }
    }

    private static func checkManifest(in root: URL) async throws {
        let manager = FileManager.default
        let folder = root.appending(path: "Downloads")
        let file = folder.appending(path: "e.key")
        let destination = folder.appending(path: "Presentations/e.key")
        let manifest = root.appending(path: "last_organize.json")
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("example".utf8).write(to: file)
        let result = await FileAndWebTools.organizeFiles(directory: folder.path, strategy: "by-type", dryRun: false,
                                                         manifestURL: manifest, approved: true) { _ in true }
        guard result.ok, manager.fileExists(atPath: destination.path) else { throw Failure.manifest }
        let original = try String(contentsOf: manifest, encoding: .utf8)
        let altered = original.replacingOccurrences(of: "e.key", with: "../e.key")
        try Data(altered.utf8).write(to: manifest)
        guard !FileAndWebTools.undoLastOrganize(manifestURL: manifest).ok,
              manager.fileExists(atPath: destination.path) else { throw Failure.manifest }
        try Data(original.utf8).write(to: manifest)
        guard FileAndWebTools.undoLastOrganize(manifestURL: manifest).ok,
              try String(contentsOf: file, encoding: .utf8) == "example" else { throw Failure.manifest }
    }

    private static func checkOtherStrategies(in root: URL) async throws {
        let manager = FileManager.default
        let folder = root.appending(path: "Desktop")
        let manifest = root.appending(path: "last_organize.json")
        let empty = folder.appending(path: "Empty")
        let file = folder.appending(path: "note.txt")
        let app = folder.appending(path: "Empty.app")
        try manager.createDirectory(at: empty, withIntermediateDirectories: true)
        try manager.createDirectory(at: app, withIntermediateDirectories: false)
        try Data("note".utf8).write(to: file)
        let date = Date(timeIntervalSince1970: 1_707_955_200) // Mid-February 2024 in all time zones.
        try manager.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        let byDate = await FileAndWebTools.organizeFiles(directory: folder.path, strategy: "by-date",
                                                        dryRun: false, manifestURL: manifest, approved: true) { _ in true }
        guard byDate.ok, manager.fileExists(atPath: folder.appending(path: "2024-02/note.txt").path),
              FileAndWebTools.undoLastOrganize(manifestURL: manifest).ok else { throw Failure.date }
        let clean = await FileAndWebTools.organizeFiles(directory: folder.path, strategy: "flatten-empty",
                                                       dryRun: false, manifestURL: manifest, approved: true) { _ in true }
        guard clean.ok, !manager.fileExists(atPath: empty.path), manager.fileExists(atPath: file.path),
              manager.fileExists(atPath: app.path),
              FileAndWebTools.undoLastOrganize(manifestURL: manifest).ok,
              manager.fileExists(atPath: empty.path) else { throw Failure.flatten }
    }

    private static func checkWeb() throws {
        guard let base = FileAndWebTools.validatedWebURL("http://127.0.0.1:8080/start"),
              FileAndWebTools.validatedWebURL("http://localhost:8080/") != nil else { throw Failure.webAddress }
        for invalid in ["file:///tmp/example", "https://user@example.org", "http://169.254.169.254/",
                        "http://192.168.0.1", "http://10.0.0.1", "http://[fc00::1]/", "http://172.16.0.1",
                        "http://0xa9fea9fe/", "http://[::ffff:169.254.169.254]/", "http://[fe80::1]/"] {
            guard FileAndWebTools.validatedWebURL(invalid) == nil else { throw Failure.webAddress }
        }
        let html = """
        <html><head><title>Notes &amp; tips</title><style>discard-style</style></head>
        <body><script>discard-script</script><noscript>discard-fallback</noscript><svg>discard-svg</svg>
        <nav>discard-navigation</nav><main><h1>Getting started</h1><p>&lt;code&gt;&nbsp;&quot;hello&#39;</p>
        <a href="/guide">Read <b>more</b></a></main></body></html>
        """
        let start = ContinuousClock.now
        let text = FileAndWebTools.extractReadableText(html: html, baseURL: base)
        let elapsed = start.duration(to: .now)
        guard text.contains("Notes & tips"), text.contains("# Getting started"), text.contains("<code> \"hello'"),
              text.contains("[Read more](http://127.0.0.1:8080/guide)"), !text.contains("discard-") else {
            throw Failure.extraction
        }
        guard elapsed < .milliseconds(5) else { throw Failure.extractionTime(elapsed) }
        guard FileAndWebTools.extractReadableText(html: "<p>token=fixture</p>", baseURL: base).isEmpty else {
            throw Failure.sensitivePage
        }
        let links = (0..<30).map { "<a href='/link/\($0)'>Item \($0)</a>" }.joined()
        let limited = FileAndWebTools.extractReadableText(html: links, baseURL: base)
        guard limited.contains("[Item 24]("), !limited.contains("[Item 25](") else { throw Failure.extraction }
        let query = "Swift & C++ #1"
        for engine in ["duckduckgo", "google", "github", "mdn", "youtube", "scholar"] {
            guard let url = FileAndWebTools.webSearchURL(query: query, engine: engine), url.scheme == "https",
                  let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.fragment == nil, parts.queryItems?.contains(where: { $0.value == query }) == true else {
                throw Failure.search(engine)
            }
        }
        let results = (0..<10).map { index in
            """
            <a class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.org%2F\(index)">Page \(index)</a>
            <a class="result__snippet">One &amp; <b>two</b></a>
            """
        }.joined()
        let entries = FileAndWebTools.extractSearchResults(html: results, baseURL: base)
        guard entries.count == 8, entries.first == "Page 0 | https://example.org/0 | One & two",
              FileAndWebTools.webSearchURL(query: "token=fixture") == nil else { throw Failure.search("results") }
    }
}
