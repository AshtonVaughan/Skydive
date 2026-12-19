import CryptoKit
import Darwin
import Foundation
import Synchronization

package final class SkillEngine: Sendable {
    // Readers take a copy-on-write snapshot. Only mutations queue behind disk I/O.
    private let entries: Mutex<[Entry]>
    private let writer = Mutex(())
    private let store: LearnedStore

    package init(learnedDirectory: URL? = nil) {
        let directory = learnedDirectory ?? FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/Slipstream/skills/learned", directoryHint: .isDirectory)
        let store = LearnedStore(directory: directory)
        self.store = store
        entries = Mutex((BuiltInSkills.all + store.load()).map(Entry.init))
    }

    private struct Keyword: Sendable {
        let text: String
        let firstWord: Substring
        let phrase: String?

        init?(_ raw: String) {
            let words = SkillEngine.words(raw)
            guard let first = words.first else { return nil }
            text = words.joined(separator: " ")
            firstWord = first
            phrase = words.count > 1 ? " " + text + " " : nil
        }
    }

    private struct Entry: Sendable {
        var book: SkillPlaybook
        let bundles: [String]
        let apps: [String]
        let titles: [String]
        let keywords: [Keyword]

        init(_ book: SkillPlaybook) {
            self.book = book
            bundles = book.bundleIDs.map(SkillEngine.bundleKey)
            apps = book.appNames.map { $0.lowercased() }
            titles = book.windowTitlePatterns.map { $0.lowercased() }.filter { !$0.isEmpty }
            var seen = Set<String>()
            keywords = book.intentKeywords.compactMap(Keyword.init).filter { seen.insert($0.text).inserted }
        }
    }

    private static func bundleKey(_ bundle: String) -> String {
        var key = bundle.lowercased()
        if key.hasPrefix("com.adobe.") {
            while let dot = key.lastIndex(of: "."), Int(key[key.index(after: dot)...]) != nil {
                key.removeSubrange(dot...)
            }
        }
        return key
    }

    private static func words(_ text: String) -> [Substring] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }
    }

    package func match(goal: String, bundleID: String?, appName: String?, windowTitle: String?,
                       limit: Int = 2) -> [SkillMatch] {
        guard limit > 0 else { return [] }
        let bundle = bundleID.map(Self.bundleKey)
        let app = appName?.lowercased()
        let title = windowTitle?.lowercased()
        let words = Self.words(goal)
        let tokens = Set(words)
        let phrase = " " + words.joined(separator: " ") + " "
        let snapshot = entries.withLock { $0 }
        var best = [SkillMatch]()
        best.reserveCapacity(min(snapshot.count, limit))

        for entry in snapshot {
            let book = entry.book
            // Keep unreliable recipes available for review and subsequent feedback.
            if !book.isBuiltIn && book.failureCount >= 3 && book.failureCount > book.successCount { continue }
            var score = 0.0
            var signals = [String]()
            if let bundle, !bundle.isEmpty, entry.bundles.contains(bundle) {
                signals.append("bundleID=\(bundle)")
                score += 30
            }
            if let app, !app.isEmpty, entry.apps.contains(app) {
                signals.append("app=\(app)")
                score += 15
            }
            if let title, let pattern = entry.titles.first(where: { title.contains($0) }) {
                signals.append("title=\(pattern)")
                score += 15
            }
            var hits = 0
            for keyword in entry.keywords where tokens.contains(keyword.firstWord) {
                if let pattern = keyword.phrase, !phrase.contains(pattern) { continue }
                signals.append("intent=\(keyword.text)")
                score += 25
                hits += 1
                if hits == 4 { break }
            }
            guard score > 0 else { continue }
            // Explicit teaching intent must take precedence over acting in the foreground app.
            if book.id == "live-teaching-overlays", hits > 0, Self.teachingGoals.contains(where: phrase.contains) {
                score += 150
                signals.append("teaching mode")
            }
            if !book.isBuiltIn {
                if hits >= 2 && book.successCount >= book.failureCount {
                    score += 25
                    signals.append("learned-match")
                }
                score += Double(book.successCount) - 2 * Double(book.failureCount)
            }
            guard score > 0 else { continue }
            let match = SkillMatch(playbook: book, score: score, matchedSignals: signals)
            let position = best.firstIndex { other in
                if score != other.score { return score > other.score }
                if book.isBuiltIn != other.playbook.isBuiltIn { return book.isBuiltIn }
                return book.id < other.playbook.id
            } ?? best.endIndex
            if position < limit {
                if best.count == limit { best.removeLast() }
                best.insert(match, at: position)
            }
        }
        return best
    }

    private static let teachingGoals = [
        " teach ", " teaching ", " guide me ", " show me how ", " show me where ", " walk me through ",
        " without clicking ", " don t click ", " point to ", " point out ", " annotate the screen ",
        " with overlays ", " use overlays ", " live overlays ", " overlay an arrow ", " overlay a card "
    ]

    /// Stable across queries with the same winners. No scores, timestamps or live user text.
    package func promptBlock(for matches: [SkillMatch], maxChars: Int = 2400) -> String {
        guard !matches.isEmpty, maxChars > 0 else { return "" }
        var block = "SKILLS • Verify live state and respect approvals. In teaching mode only annotate."
        guard block.count < maxChars else { return "" }
        for match in matches {
            let book = match.playbook
            let lines = [
                "[\(book.id)] \(book.name)",
                "Start: " + book.entrypoints.joined(separator: " | "),
                "Do: " + book.recipes.joined(separator: " | "),
                "Avoid: " + book.pitfalls.joined(separator: " | "),
                "Verify: " + book.verificationSignals.joined(separator: " | ")
            ]
            let section = "\n" + lines.joined(separator: "\n")
            // Keep complete instructions. Under a tight budget, prefer a verified starting point.
            let available = maxChars - block.count
            if section.count <= available {
                block += section
            } else if let first = book.entrypoints.first {
                let brief = "\n[\(book.id)] \(first)\n" + lines[3] + "\n" + lines[4]
                if brief.count <= available { block += brief }
                break
            }
        }
        return block.contains("\n") ? block : ""
    }

    package func allPlaybooks() -> [SkillPlaybook] {
        entries.withLock { $0 }.map(\.book)
    }

    package func learnedPlaybooks() -> [SkillPlaybook] {
        allPlaybooks().filter { !$0.isBuiltIn }
    }

    package func saveLearned(_ playbook: SkillPlaybook) throws {
        guard LearnedStore.valid(playbook) else { throw LearnedStore.Failure.invalidRecipe }
        try writer.withLock { _ in
            // Re-distilling the same procedure must not erase its reliability history.
            var updated = playbook
            if let prior = entries.withLock({ $0.first { $0.book.id == playbook.id }?.book }) {
                updated.successCount = max(prior.successCount, playbook.successCount)
                updated.failureCount = max(prior.failureCount, playbook.failureCount)
                updated.lastUsed = [prior.lastUsed, playbook.lastUsed].compactMap { $0 }.max()
            }
            try store.write(updated)
            let entry = Entry(updated)
            entries.withLock { rows in
                if let i = rows.firstIndex(where: { $0.book.id == playbook.id }) {
                    rows[i] = entry
                } else {
                    rows.append(entry)
                }
            }
        }
    }

    package func recordOutcome(skillID: String, succeeded: Bool) {
        writer.withLock { _ in
            guard var book = entries.withLock({ $0.first { $0.book.id == skillID }?.book }) else { return }
            if succeeded {
                if book.successCount < Int.max { book.successCount += 1 }
            } else if book.failureCount < Int.max {
                book.failureCount += 1
            }
            book.lastUsed = Date()
            // A transient write failure must not disable in-session demotion.
            if !book.isBuiltIn { try? store.write(book) }
            entries.withLock { rows in
                if let i = rows.firstIndex(where: { $0.book.id == skillID }) { rows[i].book = book }
            }
        }
    }

    package func deleteLearned(id: String) throws {
        try writer.withLock { _ in
            guard entries.withLock({ $0.contains { $0.book.id == id && !$0.book.isBuiltIn } }) else { return }
            try store.remove(id)
            entries.withLock { $0.removeAll { $0.book.id == id } }
        }
    }

    package func resetLearned() throws {
        try writer.withLock { _ in
            for book in learnedPlaybooks() {
                try store.remove(book.id)
                entries.withLock { $0.removeAll { $0.book.id == book.id } }
            }
        }
    }
}

/// One independent record per recipe. Opaque filenames keep identifiers out of paths.
private struct LearnedStore: Sendable {
    enum Failure: LocalizedError {
        case invalidRecipe
        var errorDescription: String? { "Learned recipe is invalid, contains sensitive data or conflicts with a built-in." }
    }

    let directory: URL

    private func filename(_ id: String) -> String {
        let digest = SHA256.hash(data: Data(id.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".json"
    }

    static func valid(_ book: SkillPlaybook) -> Bool {
        !book.isBuiltIn && book.category == "learned" && !book.id.isEmpty &&
            !BuiltInSkills.all.contains { $0.id == book.id } &&
            book.successCount >= 0 && book.failureCount >= 0 &&
            SkillDistiller.isSafeForStorage(book)
    }

    func load() -> [SkillPlaybook] {
        guard directory.isFileURL,
              (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let files = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        else { return [] }
        let decoder = JSONDecoder()
        return files.compactMap { url -> SkillPlaybook? in
            guard url.pathExtension == "json",
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink == false,
                  let data = try? Data(contentsOf: url),
                  let book = try? decoder.decode(SkillPlaybook.self, from: data),
                  Self.valid(book), filename(book.id) == url.lastPathComponent else { return nil }
            return book
        }.sorted { $0.id < $1.id }
    }

    private func directoryDescriptor() throws -> Int32 {
        guard directory.isFileURL else { throw CocoaError(.fileWriteUnsupportedScheme) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        guard fchmod(fd, 0o700) == 0 else {
            let error = posixError()
            close(fd)
            throw error
        }
        return fd
    }

    func write(_ book: SkillPlaybook) throws {
        let data = try JSONEncoder().encode(book)
        let parent = try directoryDescriptor()
        defer { close(parent) }
        let temp = ".\(UUID().uuidString).tmp"
        let fd = openat(parent, temp, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        defer { unlinkat(parent, temp, 0) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        guard renameat(parent, temp, parent, filename(book.id)) == 0 else { throw posixError() }
    }

    func remove(_ id: String) throws {
        let parent = try directoryDescriptor()
        defer { close(parent) }
        guard unlinkat(parent, filename(id), 0) == 0 || errno == ENOENT else { throw posixError() }
    }

    private func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
