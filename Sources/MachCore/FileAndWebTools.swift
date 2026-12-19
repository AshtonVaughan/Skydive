import Darwin
import Foundation
import Synchronization
import libxml2

package enum FileAndWebTools {
    package typealias Approval = @MainActor @Sendable (String) async -> Bool

    private static let mutations = Mutex(())

    private static func failure(_ message: String) -> ToolResult {
        ToolResult(ok: false, summary: message, data: nil, groundedPoint: nil)
    }

    private static func success(_ summary: String, data: String? = nil) -> ToolResult {
        guard !HybridToolkit.containsSecret(summary), data.map(HybridToolkit.containsSecret) != true else {
            return failure("Sensitive output withheld.")
        }
        return ToolResult(ok: true, summary: summary, data: data, groundedPoint: nil)
    }

    private enum FileError: String, Error {
        case unsafe = "Refused a protected, unowned or unsafe path."
        case changed = "A file or directory changed. Check the paths and retry."
        case collision = "Destination already exists. No files were overwritten."
        case sensitive = "Sensitive content refused."
        case invalid = "Expected an existing regular UTF-8 text file."
        case manifest = "Missing, invalid or stale undo manifest."
        case rollback = "Rollback incomplete. Check the affected directory before retrying."
        case io = "File operation failed. Check permissions and free space."
    }

    private static func failure(_ error: Error) -> ToolResult {
        failure(((error as? FileError) ?? .io).rawValue)
    }

    private static func checkContent(_ text: String) throws {
        if HybridToolkit.containsSecret(text) { throw FileError.sensitive }
    }

    /// Only the exact bytes inspected before approval can reach the writer.
    private struct Payload: Sendable {
        let data: Data

        init(_ text: String) throws {
            try checkContent(text)
            data = Data(text.utf8)
        }
    }

    // MARK: - Descriptor-relative file access

    private static func permittedName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..", !name.utf8.contains(UInt8(ascii: "/")),
              name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { return false }
        let folded = name.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
        return ![".ssh", ".gnupg", ".aws", ".devinhacker", "keychain", "keychains"].contains(folded)
            && !folded.hasSuffix(".keychain-db") && !folded.hasSuffix(".keychain")
    }

    private static func pathComponents(_ path: String) -> [String] {
        // POSIX treats '/' as a separator even when followed by a combining mark.
        path.utf8.split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Single-pass escape decoder: `\n` -> newline, `\r` -> CR, `\t` -> tab, `\\` -> `\`.
    /// Preserves double-escaped sequences like `\\n` in JS/Python source as literal `\n`.
    package static func unescapeLiteral(_ text: String) -> String {
        guard text.utf8.contains(UInt8(ascii: "\\")) else { return text }
        var result = ""
        result.reserveCapacity(text.count)
        var iterator = text.makeIterator()
        while let ch = iterator.next() {
            if ch == "\\", let next = iterator.next() {
                switch next {
                case "n": result.append("\n")
                case "t": result.append("\t")
                case "r": result.append("\r")
                case "\\": result.append("\\")
                default:
                    result.append("\\")
                    result.append(next)
                }
            } else {
                result.append(ch)
            }
        }
        return result
    }

    /// Expand only the current user's home and the two system aliases used by
    /// macOS temporary directories. Never resolve a caller-supplied symlink.
    package static func checkedPath(_ input: String) throws -> String {
        guard !input.isEmpty else { throw FileError.unsafe }
        var path = input
        if input == "~" || input.hasPrefix("~/") {
            path = FileManager.default.homeDirectoryForCurrentUser.path + input.dropFirst()
        } else if !input.hasPrefix("/") {
            guard !input.hasPrefix("~") else { throw FileError.unsafe }
            path = FileManager.default.currentDirectoryPath + "/" + input
        }
        var parts = pathComponents(path)
        guard let first = parts.first, parts.allSatisfy(permittedName) else { throw FileError.unsafe }
        if ["tmp", "var"].contains(first.lowercased()) { parts.insert("private", at: 0) }
        path = "/" + parts.joined(separator: "/")
        let lower = path.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil) + "/"
        let protected = ["/system/", "/library/", "/usr/", "/bin/", "/sbin/", "/etc/",
                         "/private/etc/", "/private/var/db/", "/dev/", "/.vol/"]
        guard !protected.contains(where: { lower.utf8.starts(with: $0.utf8) }), path.utf8.count < PATH_MAX else {
            throw FileError.unsafe
        }
        try checkContent(path)
        return path
    }

    private struct Identity: Codable, Equatable, Sendable {
        let device: dev_t
        let inode: ino_t

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
        }
    }

    private struct Version: Equatable, Sendable {
        let id: Identity
        let seconds: Int
        let nanoseconds: Int
        let mode: mode_t

        init(_ info: stat) throws {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else {
                throw FileError.unsafe
            }
            id = Identity(info)
            seconds = info.st_ctimespec.tv_sec
            nanoseconds = info.st_ctimespec.tv_nsec
            mode = info.st_mode & 0o777
        }
    }

    private final class Directory {
        let fd: Int32
        let id: Identity

        private static let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC

        /// Allow root-owned macOS system temporary directories (`/private/tmp`, `/tmp`,
        /// `/private/var/folders`, `/var/folders`, and 2-char bucket dirs under `/private/var/folders/`)
        /// while still requiring `st_uid == geteuid()` on user-owned subdirectories and files.
        private static func isAllowedSystemTempRoot(_ path: String, info: stat) -> Bool {
            guard info.st_uid == 0 else { return false }
            let clean = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
            if (clean == "/private/tmp" || clean == "/tmp") && (info.st_mode & S_ISVTX) != 0 {
                return true
            }
            if clean == "/private/var/folders" || clean == "/var/folders" {
                return true
            }
            if clean.hasPrefix("/private/var/folders/") {
                let rel = clean.dropFirst("/private/var/folders/".count)
                // Only allow the first system-owned hash bucket (e.g. /private/var/folders/xx).
                return !rel.isEmpty && !rel.contains("/")
            }
            return false
        }

        private init(descriptor: Int32, path: String? = nil) throws {
            guard descriptor >= 0 else { throw FileError.unsafe }
            var info = stat()
            let owned = fstat(descriptor, &info) == 0 && (
                info.st_uid == geteuid() || (path.map { Self.isAllowedSystemTempRoot($0, info: info) } ?? false)
            )
            guard owned else {
                close(descriptor)
                throw FileError.unsafe
            }
            fd = descriptor
            id = Identity(info)
        }

        convenience init(_ path: String, create: Bool = false) throws {
            let descriptor = open(path, Self.flags)
            if descriptor < 0, errno == ENOENT, create {
                let url = URL(fileURLWithPath: path, isDirectory: true)
                let parent = try Directory(url.deletingLastPathComponent().path, create: true)
                try self.init(parent: parent, name: url.lastPathComponent, create: true)
            } else {
                try self.init(descriptor: descriptor, path: path)
            }
        }

        convenience init(parent: Directory, name: String, create: Bool = false) throws {
            guard permittedName(name) else { throw FileError.unsafe }
            if create, mkdirat(parent.fd, name, 0o700) != 0 { throw FileError.collision }
            try self.init(descriptor: openat(parent.fd, name, Self.flags))
        }

        deinit { close(fd) }

        func entries(firstOnly: Bool = false) throws -> [String] {
            let copy = openat(fd, ".", Self.flags)
            guard copy >= 0 else { throw FileError.io }
            guard let stream = fdopendir(copy) else {
                close(copy)
                throw FileError.io
            }
            defer { closedir(stream) }
            var names = [String]()
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 { throw FileError.io }
                    break
                }
                let length = Int(entry.pointee.d_namlen)
                let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                    String(validating: $0.prefix(length), as: UTF8.self)
                }
                guard let name else { throw FileError.unsafe }
                if name == "." || name == ".." { continue }
                names.append(name)
                if firstOnly { break }
            }
            return names
        }

        func info(_ name: String) throws -> stat? {
            var value = stat()
            if fstatat(fd, name, &value, AT_SYMLINK_NOFOLLOW) == 0 { return value }
            if errno == ENOENT { return nil }
            throw FileError.io
        }

        func version(_ name: String) throws -> Version? {
            try info(name).map(Version.init)
        }

        static func snapshot(_ file: FilePath) throws -> Version? {
            let descriptor = open(file.parent, flags)
            if descriptor < 0, errno == ENOENT { return nil }
            return try Directory(descriptor: descriptor, path: file.parent).version(file.name)
        }

        func read(_ name: String) throws -> (text: String, version: Version) {
            guard let before = try version(name) else { throw FileError.invalid }
            let input = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_NOCTTY)
            guard input >= 0 else { throw FileError.unsafe }
            let handle = FileHandle(fileDescriptor: input, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(input, &info) == 0, try Version(info) == before else { throw FileError.changed }
            let data = try handle.readToEnd() ?? Data()
            guard !data.contains(0), let text = String(validating: data, as: UTF8.self) else { throw FileError.invalid }
            try checkContent(text)
            return (text, before)
        }

        func replace(_ name: String, with payload: Payload, expected: Version?, privateFile: Bool = false) throws {
            let temporary = ".slipstream-\(UUID().uuidString)"
            let output = openat(fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard output >= 0 else { throw FileError.io }
            defer { unlinkat(fd, temporary, 0) }
            let handle = FileHandle(fileDescriptor: output, closeOnDealloc: true)
            try handle.write(contentsOf: payload.data)
            if let expected, !privateFile, fchmod(output, expected.mode) != 0 { throw FileError.io }
            try handle.close()
            guard try version(name) == expected else { throw FileError.changed }
            let flags = UInt32(RENAME_NOFOLLOW_ANY | (expected == nil ? RENAME_EXCL : 0))
            guard renameatx_np(fd, temporary, fd, name, flags) == 0 else { throw FileError.io }
        }
    }

    private struct FilePath {
        let parent: String
        let name: String

        init(_ path: String) throws {
            guard !path.hasSuffix("/") else { throw FileError.unsafe }
            let url = URL(fileURLWithPath: try checkedPath(path), isDirectory: false)
            parent = url.deletingLastPathComponent().path
            name = url.lastPathComponent
        }
    }

    private static func authorized(_ prompt: String, by approval: Approval) async -> Bool {
        guard !Task.isCancelled, !HybridToolkit.containsSecret(prompt), await approval(prompt) else { return false }
        return !Task.isCancelled
    }

    // MARK: - Writing and patching

    package static func writeFile(path: String, content: String, approved: Bool, approval: Approval) async -> ToolResult {
        guard approved else { return failure("Write refused without approval.") }
        do {
            let file = try FilePath(path)
            var text = content
            if content.utf8.contains(UInt8(ascii: "\\")), !content.contains(where: \.isNewline) {
                try checkContent(content)
                text = unescapeLiteral(content)
            }
            let payload = try Payload(text)
            let bytes = payload.data.count
            let previous = try Directory.snapshot(file)
            guard await authorized("Write file \(path) (\(bytes) bytes)", by: approval) else {
                return failure("Write refused without approval.")
            }
            try mutations.withLock { _ in
                let parent = try Directory(file.parent, create: true)
                try parent.replace(file.name, with: payload, expected: previous)
            }
            let lines = text.count(where: \.isNewline) + (text.isEmpty || text.last?.isNewline == true ? 0 : 1)
            let count = bytes.formatted(.number.locale(Locale(identifier: "en_US")))
            return success("Wrote \(lines) \(lines == 1 ? "line" : "lines") (\(count) bytes) to \(path)")
        } catch { return failure(error) }
    }

    package static func patchFile(path: String, target: String, replacement: String, replaceAll: Bool = false,
                                  approved: Bool, approval: Approval) async -> ToolResult {
        guard approved else { return failure("Patch refused without approval.") }
        guard !target.isEmpty else { return failure("Provide a nonempty patch target.") }
        do {
            let file = try FilePath(path)
            try checkContent(target)
            try checkContent(replacement)
            let original = try Directory(file.parent).read(file.name)
            let decodedTarget = (!target.contains(where: \.isNewline) && target.utf8.contains(UInt8(ascii: "\\")))
                ? unescapeLiteral(target) : target
            let decodedReplacement = (!replacement.contains(where: \.isNewline) && replacement.utf8.contains(UInt8(ascii: "\\")))
                ? unescapeLiteral(replacement) : replacement
            try checkContent(decodedTarget)
            try checkContent(decodedReplacement)
            let source = original.text as NSString
            let effectiveTarget: String
            let first: NSRange
            let decodedHit = source.range(of: decodedTarget, options: .literal)
            if decodedHit.location != NSNotFound {
                effectiveTarget = decodedTarget
                first = decodedHit
            } else {
                let rawHit = source.range(of: target, options: .literal)
                guard rawHit.location != NSNotFound else { return failure("Target not found. Check spelling and whitespace.") }
                effectiveTarget = target
                first = rawHit
            }
            // Start one code unit later to catch overlapping matches as well.
            let remaining = NSRange(location: first.location + 1, length: source.length - first.location - 1)
            if !replaceAll, source.range(of: effectiveTarget, options: .literal, range: remaining).location != NSNotFound {
                return failure("Ambiguous target. Include more context or request replaceAll.")
            }
            let text = original.text.replacingOccurrences(of: effectiveTarget, with: decodedReplacement, options: .literal)
            let payload = try Payload(text)
            let action = replaceAll ? "Replace all matches in" : "Patch file"
            guard await authorized("\(action) \(path) (\(text.utf8.count) bytes)", by: approval) else {
                return failure("Patch refused without approval.")
            }
            try mutations.withLock { _ in
                try Directory(file.parent).replace(file.name, with: payload, expected: original.version)
            }
            return success("Patched \(path) (\(text.utf8.count) bytes)")
        } catch { return failure(error) }
    }
}

// MARK: - Batch organization

extension FileAndWebTools {
    private enum Strategy: String, Codable {
        case type = "by-type", date = "by-date", empty = "flatten-empty"

        func folder(for name: String, info: stat) -> String {
            if self == .date {
                let date = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec))
                let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: date)
                return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
            }
            return Self.category(for: name)
        }

        static func category(for name: String) -> String {
            switch (name as NSString).pathExtension.lowercased() {
            case "pdf", "doc", "docx", "pages", "rtf", "txt", "md", "odt", "epub": return "Documents"
            case "png", "jpeg", "jpg", "gif", "webp", "tif", "tiff", "heic", "heif", "bmp", "svg", "avif", "raw": return "Images"
            case "mp4", "mov", "m4v", "avi", "mkv", "webm", "mpeg", "mpg": return "Videos"
            case "mp3", "m4a", "wav", "ogg", "flac", "aac", "aiff", "opus": return "Audio"
            case "html", "htm", "css", "scss", "js", "jsx", "ts", "tsx", "vue", "py", "swift", "c", "h",
                 "cpp", "hpp", "m", "mm", "go", "rs", "rb", "sh", "zsh", "java", "kt", "php", "cs", "sql",
                 "xml", "json", "yaml", "yml", "toml": return "Code"
            case "zip", "rar", "7z", "tar", "gz", "bz2", "xz", "tgz", "dmg", "pkg": return "Archives"
            case "csv", "tsv", "xls", "xlsx", "numbers", "ods": return "Spreadsheets"
            case "key", "ppt", "pptx", "odp": return "Presentations"
            default: return "Other"
            }
        }
    }

    private static func eligible(_ name: String) -> Bool {
        permittedName(name) && name.utf8.first != UInt8(ascii: ".") && !name.lowercased().hasSuffix(".app")
    }

    private struct Move: Codable, Equatable {
        let from: String
        let to: String?
        let id: Identity
        let mode: mode_t?

        var folder: String? { to.map { ($0 as NSString).deletingLastPathComponent } }
        var description: String { to.map { "\(from) → \($0)" } ?? "Remove empty \(from)/" }
    }

    private struct Plan: Codable, Equatable {
        // Separate directory components keep long paths from looking like
        // opaque credentials adjacent to a Keynote filename in the JSON.
        let components: [String]
        let id: Identity
        let strategy: Strategy
        let moves: [Move]
        let created: [String]

        var root: String { "/" + components.joined(separator: "/") }
        var preview: String { moves.map(\.description).joined(separator: "\n") }

        func json() throws -> Payload {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys]
            return try Payload(String(decoding: encoder.encode(self), as: UTF8.self))
        }

        // Treat a disk manifest as untrusted. Restrict it to single-level moves
        // of the same basename under a validated, unchanged directory.
        func validate() throws {
            guard components.allSatisfy(permittedName), try checkedPath(root) == root, !moves.isEmpty,
                  Set(moves.map(\.from)).count == moves.count else { throw FileError.manifest }
            var folders = Set<String>()
            for move in moves {
                guard eligible(move.from) else { throw FileError.manifest }
                if strategy == .empty {
                    guard move.to == nil, let mode = move.mode, mode <= 0o777 else { throw FileError.manifest }
                } else {
                    guard let folder = move.folder, eligible(folder), move.to == folder + "/" + move.from,
                          move.mode == nil else { throw FileError.manifest }
                    if strategy == .type {
                        guard folder == Strategy.category(for: move.from) else { throw FileError.manifest }
                    } else if folder.range(of: #"^[0-9]{4}-(0[1-9]|1[0-2])$"#, options: .regularExpression) == nil {
                        throw FileError.manifest
                    }
                    folders.insert(folder)
                }
            }
            guard Set(created).isSubset(of: folders) else { throw FileError.manifest }
            try checkContent(preview)
        }
    }

    private static func manifestPath(_ url: URL?) throws -> FilePath {
        guard let url else { return try FilePath("~/.cache/slipstream-undo/last_organize.json") }
        guard url.isFileURL else { throw FileError.unsafe }
        return try FilePath(url.hasDirectoryPath ? url.appending(path: "last_organize.json").path : url.path)
    }

    private static func plan(in root: Directory, path: String, strategy: Strategy, manifest: FilePath) throws -> Plan {
        var moves = [Move]()
        var folders = [String: Directory]()
        var create = Set<String>()
        for name in try root.entries().sorted() where eligible(name) {
            if manifest.parent == path && name == manifest.name { continue }
            guard let info = try root.info(name), info.st_uid == geteuid(), info.st_flags & UInt32(UF_HIDDEN) == 0 else { continue }
            if strategy == .empty {
                guard info.st_mode & S_IFMT == S_IFDIR, manifest.parent != path + "/" + name,
                      try Directory(parent: root, name: name).entries(firstOnly: true).isEmpty else { continue }
                moves.append(Move(from: name, to: nil, id: Identity(info), mode: info.st_mode & 0o777))
            } else {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { continue }
                let folder = strategy.folder(for: name, info: info)
                if folders[folder] == nil, !create.contains(folder) {
                    if try root.info(folder) != nil {
                        folders[folder] = try Directory(parent: root, name: folder)
                    } else {
                        create.insert(folder)
                    }
                }
                if try folders[folder]?.info(name) != nil { throw FileError.collision }
                moves.append(Move(from: name, to: folder + "/" + name, id: Identity(info), mode: nil))
            }
        }
        let result = Plan(components: pathComponents(path), id: root.id, strategy: strategy,
                          moves: moves, created: create.sorted())
        if !moves.isEmpty { try result.validate() }
        return result
    }

    /// Return a record suitable for rollback, including the new inode of a recreated directory.
    @discardableResult
    private static func apply(_ move: Move, in root: Directory, folders: [String: Directory], undo: Bool) throws -> Move {
        if let folder = move.folder {
            guard let child = folders[folder] else { throw FileError.manifest }
            let (source, destination) = undo ? (child, root) : (root, child)
            guard try source.version(move.from)?.id == move.id else { throw FileError.changed }
            // Neither a concurrent Finder operation nor an undo may clobber a new file.
            let flags = UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)
            guard renameatx_np(source.fd, move.from, destination.fd, move.from, flags) == 0 else {
                throw errno == EEXIST ? FileError.collision : FileError.io
            }
        } else if undo {
            guard let mode = move.mode else { throw FileError.manifest }
            let restored = try Directory(parent: root, name: move.from, create: true)
            guard fchmod(restored.fd, mode) == 0 else {
                _ = unlinkat(root.fd, move.from, AT_REMOVEDIR)
                throw FileError.io
            }
            return Move(from: move.from, to: nil, id: restored.id, mode: mode)
        } else {
            guard try Directory(parent: root, name: move.from).id == move.id,
                  unlinkat(root.fd, move.from, AT_REMOVEDIR) == 0 else { throw FileError.changed }
        }
        return move
    }

    /// Each rename is atomic. A batch uses compensating moves in reverse order
    /// if any move or the final manifest update fails.
    private static func transact(_ plan: Plan, root: Directory, undo: Bool, commit: () throws -> Void) throws {
        guard plan.id == root.id else { throw FileError.changed }
        var folders = [String: Directory]()
        var completed = [Move]()
        func cleanFolders() {
            for name in plan.created {
                guard let directory = folders[name], let info = try? root.info(name), Identity(info) == directory.id else {
                    continue
                }
                _ = unlinkat(root.fd, name, AT_REMOVEDIR)
            }
        }
        do {
            if undo {
                for move in plan.moves where try root.info(move.from) != nil { throw FileError.collision }
            }
            let create = Set(plan.created)
            for name in Set(plan.moves.compactMap(\.folder)) {
                folders[name] = try Directory(parent: root, name: name, create: !undo && create.contains(name))
            }
            for move in plan.moves {
                try Task.checkCancellation()
                completed.append(try apply(move, in: root, folders: folders, undo: undo))
            }
            try commit()
            if undo { cleanFolders() }
        } catch {
            var restored = true
            for move in completed.reversed() {
                do { try apply(move, in: root, folders: folders, undo: !undo) }
                catch { restored = false }
            }
            if !undo { cleanFolders() }
            if !restored { throw FileError.rollback }
            throw error
        }
    }

    package static func organizeFiles(directory: String, strategy: String, dryRun: Bool, manifestURL: URL? = nil,
                                      approved: Bool, approval: Approval) async -> ToolResult {
        guard let strategy = Strategy(rawValue: strategy) else {
            return failure("Choose by-type, by-date or flatten-empty.")
        }
        guard dryRun || approved else { return failure("Organization refused without approval.") }
        do {
            let path = try checkedPath(directory)
            let manifest = try manifestPath(manifestURL)
            let batch = try plan(in: Directory(path), path: path, strategy: strategy, manifest: manifest)
            let count = batch.moves.count
            guard count > 0 else { return success("No changes needed.", data: "") }
            if dryRun { return success("Planned \(count) changes in \(directory)", data: batch.preview) }
            let json = try batch.json()
            let prompt = "Organize \(directory) (\(strategy.rawValue), \(count) changes)"
            guard await authorized(prompt, by: approval) else { return failure("Organization refused without approval.") }
            try mutations.withLock { _ in
                let root = try Directory(path)
                guard try plan(in: root, path: path, strategy: strategy, manifest: manifest) == batch else {
                    throw FileError.changed
                }
                let storage = try Directory(manifest.parent, create: true)
                let previous = try storage.version(manifest.name)
                if previous != nil {
                    let old = try storage.read(manifest.name)
                    guard (try? JSONDecoder().decode(Plan.self, from: Data(old.text.utf8))) != nil else {
                        throw FileError.collision
                    }
                }
                try transact(batch, root: root, undo: false) {
                    try storage.replace(manifest.name, with: json, expected: previous, privateFile: true)
                }
            }
            return success("Organized \(count) items in \(directory)", data: batch.preview)
        } catch { return failure(error) }
    }

    package static func undoLastOrganize(manifestURL: URL? = nil) -> ToolResult {
        do {
            return try mutations.withLock { _ in
                let file = try manifestPath(manifestURL)
                let storage = try Directory(file.parent)
                let saved = try storage.read(file.name)
                let batch = try JSONDecoder().decode(Plan.self, from: Data(saved.text.utf8))
                try batch.validate()
                try transact(batch, root: Directory(batch.root), undo: true) {
                    guard try storage.version(file.name) == saved.version,
                          unlinkat(storage.fd, file.name, 0) == 0 else { throw FileError.manifest }
                }
                return success("Restored \(batch.moves.count) items to \(batch.root)")
            }
        } catch { return failure(error) }
    }
}

// MARK: - Bounded, ephemeral web requests

extension FileAndWebTools {
    private static let bodyLimit = 512 * 1024

    private static func publicIPv4(_ address: in_addr) -> Bool {
        let ip = UInt32(bigEndian: address.s_addr)
        let a = ip >> 24, b = (ip >> 16) & 255
        return a != 0 && a != 10 && a != 127 && a < 224 && !(a == 169 && b == 254)
            && !(a == 172 && (16...31).contains(b)) && !(a == 192 && (b == 168 || b == 0))
            && !(a == 100 && (64...127).contains(b)) && !(a == 198 && (18...19).contains(b))
            && ip != 0xa83f8110 // Cloud platform virtual address.
    }

    private static func publicIPv6(_ address: in6_addr) -> Bool {
        withUnsafeBytes(of: address) { bytes in
            // Global unicast only. Exclude transition tunnels and embedded IPv4.
            bytes[0] & 0xe0 == 0x20 && !(bytes[0] == 0x20 && bytes[1] == 0x02)
                && !(bytes[0] == 0x20 && bytes[1] == 1 && bytes[2] == 0 && bytes[3] == 0)
        }
    }

    private static func loopback(_ host: String) -> Bool {
        ["localhost", "127.0.0.1", "::1"].contains(host.lowercased())
    }

    /// Syntactic checks also apply to links. Never resolve a page's links just to display them.
    package static func validatedWebURL(_ string: String) -> URL? {
        guard let url = HybridCommand.validatedURL(string), !HybridToolkit.containsSecret(string),
              var host = url.host(percentEncoded: true)?.lowercased() else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        if loopback(host) { return url }
        var v4 = in_addr(), v6 = in6_addr()
        // inet_aton also understands short, integer, hexadecimal and octal IPv4 literals.
        if inet_aton(host, &v4) == 1 { return publicIPv4(v4) ? url : nil }
        if inet_pton(AF_INET6, host, &v6) == 1 { return publicIPv6(v6) ? url : nil }
        guard host.contains("."), !host.hasSuffix(".local"), !host.hasSuffix(".internal"),
              !host.hasSuffix(".localhost") else { return nil }
        return url
    }

    private static func resolvesPublicly(_ host: String) -> Bool {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var head: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &head) == 0, let first = head else { return false }
        defer { freeaddrinfo(first) }
        var current = head
        while let entry = current?.pointee {
            guard let address = entry.ai_addr else { return false }
            switch entry.ai_family {
            case AF_INET:
                let v4 = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                guard publicIPv4(v4) else { return false }
            case AF_INET6:
                let v6 = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                guard publicIPv6(v6) else { return false }
            default: return false
            }
            current = entry.ai_next
        }
        return true
    }

    private static func canFetch(_ url: URL, allowLocal: Bool) async -> Bool {
        guard !Task.isCancelled, let host = url.host(percentEncoded: true) else { return false }
        if loopback(host) { return allowLocal }
        // URLSession resolves again at connection time. Check all answers here
        // and repeat for each redirect, without blocking a cooperative thread.
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: resolvesPublicly(host))
            }
        }
    }

    private final class Redirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            guard let string = request.url?.absoluteString, let next = validatedWebURL(string),
                  let previous = response.url?.host(percentEncoded: true),
                  await canFetch(next, allowLocal: loopback(previous)) else { return nil }
            return request
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 10
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config, delegate: Redirects(), delegateQueue: nil)
    }()

    private static func utf8SafePrefix(_ data: Data, maxBytes: Int) -> Data {
        guard data.count > maxBytes else { return data }
        var end = maxBytes
        if end > 0, (data[data.startIndex + end] & 0xC0) == 0x80 {
            while end > 0, (data[data.startIndex + end - 1] & 0xC0) == 0x80 {
                end -= 1
            }
            if end > 0 { end -= 1 }
        }
        return Data(data.prefix(end))
    }

    private static func fetch(_ url: URL) async throws -> (body: String, base: URL, html: Bool) {
        guard await canFetch(url, allowLocal: true) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,text/plain;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        let (rawData, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              http.statusCode != 202, let base = http.url else { throw URLError(.badServerResponse) }
        let mime = http.mimeType ?? "text/html"
        guard mime.hasPrefix("text/") || mime == "application/xhtml+xml" || mime == "application/json" else {
            throw URLError(.cannotDecodeContentData)
        }
        let bounded = utf8SafePrefix(rawData, maxBytes: bodyLimit)
        guard !bounded.contains(0) else { throw URLError(.cannotDecodeContentData) }
        let text: String
        if let utf8 = String(validating: bounded, as: UTF8.self) {
            text = utf8
        } else if let latin1 = String(data: bounded, encoding: .isoLatin1) {
            text = latin1
        } else {
            throw URLError(.cannotDecodeContentData)
        }
        return (text, base, mime == "text/html" || mime == "application/xhtml+xml")
    }

    package static func webRead(urlString: String, maxChars: Int = 10_000) async -> ToolResult {
        guard maxChars > 0, let url = validatedWebURL(urlString) else { return failure("Invalid or restricted web address or limit.") }
        do {
            let page = try await fetch(url)
            let text = page.html ? extractReadableText(html: page.body, baseURL: page.base) : page.body
            // HTML extraction already checks the entire document before truncation.
            guard !text.isEmpty, page.html || !HybridToolkit.containsSecret(text) else {
                return failure("Page is empty or sensitive.")
            }
            let output = String(text.prefix(maxChars))
            return success("Read \(output.count) characters.", data: output)
        } catch URLError.dataLengthExceedsMaximum {
            return failure("Page exceeds the 512 KB limit.")
        } catch {
            return failure("Could not read the page. Check the address and access restrictions.")
        }
    }
}

// MARK: - HTML and search

extension FileAndWebTools {
    /// The HTML parser decodes entities and repairs ordinary malformed markup.
    /// Borrow text and attribute pointers only while the owning document is live.
    private struct Page {
        let base: URL
        let search: Bool
        var title = ""
        var paragraph = ""
        var lines = [String]()
        var mainRange: Range<Int>?
        var links = [String]()
        var results = [String]()
        var seen = Set<URL>()
        var pendingResult: String?

        private static let ignored: Set<String> = ["script", "style", "noscript", "svg", "template"]
        private static let blocks: Set<String> = [
            "p", "div", "br", "main", "article", "section", "header", "footer", "li", "pre", "blockquote",
            "tr", "td", "th", "hr", "h1", "h2", "h3", "h4", "h5", "h6"
        ]

        init?(html: String, base: URL, search: Bool = false) {
            self.base = base
            self.search = search
            let flags = HTML_PARSE_NONET.rawValue | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue
            guard html.utf8.count <= bodyLimit * 2,
                  let doc = htmlReadMemory(html, Int32(html.utf8.count), nil, "UTF-8", Int32(flags)) else { return nil }
            defer { xmlFreeDoc(doc) }
            walk(xmlDocGetRootElement(doc))
            flush()
            finishResult()
        }

        private func clean(_ text: String) -> String {
            text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }

        private func attribute(_ node: xmlNodePtr, _ name: String) -> String? {
            guard let text = xmlHasProp(node, name)?.pointee.children?.pointee.content else { return nil }
            return String(cString: text)
        }

        private mutating func flush() {
            guard !paragraph.isEmpty else { return }
            let line = clean(paragraph)
            if !line.isEmpty { lines.append(line) }
            paragraph = ""
        }

        private mutating func walk(_ first: xmlNodePtr?, inline: Bool = false) {
            var next = first
            while let node = next {
                if search && results.count == 8 { return }
                let item = node.pointee
                next = item.next
                if item.type == XML_TEXT_NODE, let text = item.content {
                    if inline || !search { paragraph += String(cString: text) }
                    continue
                }
                guard item.type == XML_ELEMENT_NODE else { continue }
                let tag = String(cString: item.name)
                guard !Self.ignored.contains(tag), xmlHasProp(node, "hidden") == nil else { continue }
                let block = Self.blocks.contains(tag)
                if inline {
                    if block { paragraph += " " }
                    walk(item.children, inline: true)
                    if block { paragraph += " " }
                    continue
                }
                if block { flush() }
                if block, tag.first == "h", let level = Int(tag.dropFirst()) {
                    paragraph += String(repeating: "#", count: level) + " "
                }
                if tag == "main" && !search {
                    let start = lines.count
                    walk(item.children)
                    flush()
                    if start < lines.count { mainRange = start..<lines.count }
                } else if tag == "title" || tag == "a" {
                    var before = ""
                    swap(&paragraph, &before)
                    walk(item.children, inline: true)
                    let label = clean(paragraph)
                    swap(&paragraph, &before)
                    if tag == "title" {
                        if title.isEmpty { title = label }
                    } else {
                        recordLink(node, label: label)
                        if !search { paragraph += before }
                    }
                } else {
                    walk(item.children)
                }
                if block { flush() }
            }
        }

        private mutating func finishResult(snippet: String = "") {
            if let pendingResult, results.count < 8 { results.append("\(pendingResult) | \(snippet)") }
            pendingResult = nil
        }

        private mutating func recordLink(_ node: xmlNodePtr, label: String) {
            if search {
                let classes = (attribute(node, "class") ?? "").split(whereSeparator: \.isWhitespace)
                if classes.contains("result__snippet") {
                    finishResult(snippet: label)
                    return
                }
                guard classes.contains("result__a") else { return }
                finishResult()
                guard results.count < 8 else { return }
            }
            guard links.count < 25, !label.isEmpty, let raw = attribute(node, "href"),
                  !raw.isEmpty, !raw.hasPrefix("#"),
                  let url = URL(string: raw, relativeTo: base)?.absoluteURL else { return }
            var address = url.absoluteString
            if search, let host = url.host(), host == "duckduckgo.com" || host.hasSuffix(".duckduckgo.com"),
               let target = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "uddg" })?.value {
                address = target
            }
            guard let safe = validatedWebURL(address), seen.insert(safe).inserted else { return }
            if search {
                pendingResult = "\(label) | \(address)"
            } else {
                links.append("[\(label)](\(address))")
            }
        }
    }

    package static func extractReadableText(html: String, baseURL: URL) -> String {
        guard let page = Page(html: html, base: baseURL) else { return "" }
        var sections = [String]()
        if !page.title.isEmpty { sections.append("Title: " + page.title) }
        let body = page.lines[page.mainRange ?? page.lines.indices]
        if !body.isEmpty { sections.append(body.joined(separator: "\n")) }
        if !page.links.isEmpty { sections.append("Links:\n" + page.links.joined(separator: "\n")) }
        let text = sections.joined(separator: "\n\n")
        return HybridToolkit.containsSecret(text) ? "" : text
    }

    package static func webSearchURL(query: String, engine: String = "duckduckgo") -> URL? {
        let endpoint: String
        switch engine.lowercased() {
        case "duckduckgo": endpoint = "https://duckduckgo.com/"
        case "google": endpoint = "https://www.google.com/search"
        case "github": endpoint = "https://github.com/search"
        case "mdn": endpoint = "https://developer.mozilla.org/en-US/search"
        case "youtube": endpoint = "https://www.youtube.com/results"
        case "scholar": endpoint = "https://scholar.google.com/scholar"
        default: return nil
        }
        return searchURL(query, endpoint: endpoint, key: engine.lowercased() == "youtube" ? "search_query" : "q")
    }

    private static func searchURL(_ query: String, endpoint: String, key: String) -> URL? {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !HybridToolkit.containsSecret(text), var parts = URLComponents(string: endpoint) else { return nil }
        parts.queryItems = [URLQueryItem(name: key, value: text)]
        // Many search endpoints apply form decoding and would turn a literal + into a space.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let address = parts.string else { return nil }
        return validatedWebURL(address)
    }

    package static func extractSearchResults(html: String, baseURL: URL) -> [String] {
        guard let page = Page(html: html, base: baseURL, search: true),
              !HybridToolkit.containsSecret(page.results.joined(separator: "\n")) else { return [] }
        return page.results
    }

    package static func webSearch(query: String) async -> ToolResult {
        guard let url = searchURL(query, endpoint: "https://html.duckduckgo.com/html/", key: "q") else {
            return failure("Enter a valid, nonsensitive search query.")
        }
        do {
            let page = try await fetch(url)
            let results = extractSearchResults(html: page.body, baseURL: page.base)
            guard !results.isEmpty else { return failure("No readable search results returned.") }
            return success("Found \(results.count) results.", data: results.joined(separator: "\n"))
        } catch { return failure("Search is unavailable.") }
    }
}
