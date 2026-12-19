import Darwin
import Foundation
import Synchronization

package final class MemoryStore: Sendable {
    package let standing: StandingMemory
    package let apps: AppMemoryStore
    package let timeline: AmbientTimeline
    package let session: ConversationSession

    private let storage: MemoryStorage
    private let directory: URL?

    static var defaultDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "Slipstream", directoryHint: .isDirectory)
    }

    package static func live() -> MemoryStore {
        let store = MemoryStore(directory: defaultDirectory)
        store.timeline.start()
        return store
    }

    package init(directory: URL?) {
        let storage = MemoryStorage(standingURL: directory?.appending(path: "instructions.json"),
                                    appURL: directory?.appending(path: "app_quirks.json"),
                                    sessionURL: directory?.appending(path: "session.json"))
        self.storage = storage
        self.directory = directory
        standing = StandingMemory(storage: storage)
        apps = AppMemoryStore(storage: storage)
        timeline = AmbientTimeline(storage: storage)
        session = ConversationSession(storage: storage)
    }

    @discardableResult
    package func remember(scope: String, key: String, value: String, bundleID: String? = nil) -> Bool {
        if let bundleID {
            return apps.remember(bundleID: bundleID, key: key, value: value)
        }
        return standing.remember(scope: scope, key: key, value: value)
    }

    @discardableResult
    package func forget(key: String, bundleID: String? = nil) -> Bool {
        if let bundleID { return apps.forget(bundleID: bundleID, key: key) }
        if standing.forget(key: key) { return true }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let normalized = trimmed.lowercased().filter { $0.isLetter || $0.isNumber }
        return storage.update(\.quirks) { quirks in
            let count = quirks.count
            quirks.removeAll { $0.key.caseInsensitiveCompare(trimmed) == .orderedSame }
            if quirks.count != count { return true }
            if !normalized.isEmpty {
                quirks.removeAll { $0.key.lowercased().filter { $0.isLetter || $0.isNumber } == normalized }
                if quirks.count != count { return true }
            }
            if trimmed.count >= 3 {
                quirks.removeAll {
                    $0.key.localizedCaseInsensitiveContains(trimmed) ||
                        $0.value.localizedCaseInsensitiveContains(trimmed)
                }
            }
            return quirks.count != count
        }
    }

    package func standingPromptBlock(bundleID: String? = nil) -> String {
        let (entries, quirks) = storage.state.withLock { ($0.standing.value, $0.quirks.value) }
        let instructions = StandingMemory.format(entries)
        let app = bundleID.map { AppMemoryStore.format(quirks, for: $0) } ?? ""
        return [instructions, app].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    package func ambientPromptBlock() -> String { timeline.promptSummary() }

    /// A reset covers direct references to each tier, including an in-flight desktop sample.
    @discardableResult
    package func resetAll() -> Bool {
        storage.state.withLock { state in
            func clear() {
                state.standing.clear()
                state.quirks.clear()
                state.session.clear()
                state.events = AmbientTimeline.Buffer()
                state.generation &+= 1
            }
            guard let directory else {
                clear()
                return true
            }
            return MemoryDisk.reset(directory, onCommit: clear)
        }
    }
}

/// One critical section covers all four views, including direct tier access.
final class MemoryStorage: Sendable {
    struct State: Sendable {
        var standing: MemoryRecord<[StandingEntry]>
        var quirks: MemoryRecord<[AppQuirk]>
        var session: MemoryRecord<ConversationSession.State>
        var events = AmbientTimeline.Buffer()
        var generation: UInt64 = 0
    }

    let state: Mutex<State>

    // A standalone tier supplies one URL. The coordinator supplies three siblings.
    init(standingURL: URL? = nil, appURL: URL? = nil, sessionURL: URL? = nil) {
        var initial = State(
            standing: MemoryRecord(standingURL, empty: []) { $0.filter(\.isValid) },
            quirks: MemoryRecord(appURL, empty: []) { $0.filter(\.isValid) },
            session: MemoryRecord(sessionURL, empty: ConversationSession.State()) { $0.sanitized() }
        )
        if let file = standingURL ?? appURL ?? sessionURL {
            try? MemoryDisk.withDirectory(file.deletingLastPathComponent()) { directory in
                try? initial.standing.refresh(in: directory)
                try? initial.quirks.refresh(in: directory)
                try? initial.session.refresh(in: directory)
            }
        }
        state = Mutex(initial)
    }

    @discardableResult
    func update<Value>(_ path: WritableKeyPath<State, MemoryRecord<Value>>,
                       _ change: (inout Value) -> Bool) -> Bool {
        state.withLock { $0[keyPath: path].update(change) }
    }
}

struct MemoryRecord<Value: Codable & Sendable>: Sendable {
    private let url: URL?
    private let empty: Value
    private let sanitize: @Sendable (Value) -> Value
    private(set) var value: Value
    private var fileNumber: ino_t?
    var isPersistent: Bool { url != nil }

    fileprivate init(_ url: URL?, empty: Value, sanitize: @escaping @Sendable (Value) -> Value) {
        self.url = url
        self.empty = empty
        self.value = empty
        self.sanitize = sanitize
    }

    fileprivate mutating func clear() {
        value = empty
        fileNumber = nil
    }

    /// Every successful write replaces the inode. Refresh a stale instance
    /// under the directory lock so it cannot resurrect data after a reset.
    fileprivate mutating func refresh(in directory: Int32) throws {
        guard let url else { return }
        let fd = openat(directory, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 && errno == ENOENT {
            clear()
            return
        }
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_mode & 0o7777 == 0o600 || fchmod(fd, 0o600) == 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
        guard fileNumber != info.st_ino else { return }
        let data = try file.readToEnd() ?? Data()
        // Leave a damaged file untouched until the next explicit edit or reset.
        value = (try? JSONDecoder().decode(Value.self, from: data)).map(sanitize) ?? empty
        fileNumber = info.st_ino
    }

    fileprivate mutating func update(_ change: (inout Value) -> Bool) -> Bool {
        guard let url else { return change(&value) }
        do {
            return try MemoryDisk.withDirectory(url.deletingLastPathComponent()) { directory in
                try refresh(in: directory)
                var next = value
                guard change(&next) else { return false }
                fileNumber = try MemoryDisk.save(next, to: url, in: directory)
                value = next
                return true
            }
        } catch {
            return false
        }
    }
}

private enum MemoryDisk {
    private static let resetMarker = ".slipstream-memory-reset"
    private static let stagingFile = ".slipstream-memory-write"

    static func withDirectory<T>(_ url: URL, _ body: (Int32) throws -> T) throws -> T {
        guard url.isFileURL else { throw CocoaError(.fileWriteUnsupportedScheme) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(url.path, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & 0o7777 == 0o700 || fchmod(fd, 0o700) == 0,
              flock(fd, LOCK_EX) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        // Only one writer owns the directory. A remaining staging file was
        // interrupted before rename and must not survive a later reset.
        guard unlinkat(fd, stagingFile, 0) == 0 || errno == ENOENT else { throw CocoaError(.fileWriteUnknown) }
        // A marker commits the wipe before the first unlink. Finish any interrupted
        // reset before letting a reader or writer see part of the old generation.
        if fstatat(fd, resetMarker, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            try finishReset(fd)
        } else if errno != ENOENT {
            throw CocoaError(.fileReadNoPermission)
        }
        return try body(fd)
    }

    static func save(_ value: some Encodable, to url: URL, in directory: Int32) throws -> ino_t {
        let data = try JSONEncoder().encode(value)
        let fd = openat(directory, stagingFile, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { unlinkat(directory, stagingFile, 0) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fchmod(fd, 0o600) == 0, fstat(fd, &info) == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try file.write(contentsOf: data)
        try file.close()
        guard renameat(directory, stagingFile, directory, url.lastPathComponent) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        return info.st_ino
    }

    static func reset(_ directory: URL, onCommit: () -> Void) -> Bool {
        do {
            try withDirectory(directory) { fd in
                let marker = openat(fd, resetMarker, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
                guard marker >= 0 else { throw CocoaError(.fileWriteNoPermission) }
                close(marker)
                onCommit()
                try finishReset(fd)
            }
            return true
        } catch {
            return false
        }
    }

    private static func finishReset(_ directory: Int32) throws {
        for name in ["instructions.json", "app_quirks.json", "session.json", resetMarker] {
            guard unlinkat(directory, name, 0) == 0 || errno == ENOENT else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
    }
}
