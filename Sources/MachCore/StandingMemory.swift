import Foundation

package struct StandingEntry: Codable, Sendable, Equatable {
    package let id: UUID
    package let scope: String
    package let key: String
    package let value: String
    package let createdAt: Date
    package let updatedAt: Date

    var isValid: Bool {
        ["rule", "preference", "fact", "project"].contains(scope) &&
            MemorySanitizer.accepts(key: key, value: value)
    }
}

package final class StandingMemory: Sendable {
    private let storage: MemoryStorage

    package convenience init(fileURL: URL? = nil) {
        self.init(storage: MemoryStorage(standingURL: fileURL))
    }

    init(storage: MemoryStorage) { self.storage = storage }

    @discardableResult
    package func remember(scope: String, key: String, value: String) -> Bool {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return storage.update(\.standing) { entries in
            let index = entries.firstIndex { $0.key == key }
            let previous = index.map { entries[$0] }
            let now = Date()
            let entry = StandingEntry(id: previous?.id ?? UUID(), scope: scope, key: key, value: value,
                                      createdAt: previous?.createdAt ?? now, updatedAt: now)
            guard entry.isValid else { return false }
            if let index { entries[index] = entry } else { entries.append(entry) }
            return true
        }
    }

    private static func normalizeKey(_ raw: String) -> String {
        raw.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    @discardableResult
    package func forget(key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let normalized = Self.normalizeKey(trimmed)
        return storage.update(\.standing) { entries in
            let count = entries.count
            entries.removeAll { $0.key.caseInsensitiveCompare(trimmed) == .orderedSame }
            if entries.count != count { return true }
            if !normalized.isEmpty {
                entries.removeAll { Self.normalizeKey($0.key) == normalized }
                if entries.count != count { return true }
            }
            if trimmed.count >= 3 {
                entries.removeAll {
                    $0.key.localizedCaseInsensitiveContains(trimmed) ||
                        $0.value.localizedCaseInsensitiveContains(trimmed)
                }
            }
            return entries.count != count
        }
    }

    package func allEntries() -> [StandingEntry] { storage.state.withLock { $0.standing.value } }

    package func promptBlock() -> String { Self.format(allEntries()) }

    static func format(_ entries: [StandingEntry]) -> String {
        guard !entries.isEmpty else { return "" }
        let lines = entries.map { "[\($0.scope)] \($0.key) = \($0.value)" }
        return (["Standing instructions and profile"] + lines).joined(separator: "\n")
    }

    package func reset() {
        storage.update(\.standing) { entries in
            entries.removeAll()
            return true
        }
    }
}
