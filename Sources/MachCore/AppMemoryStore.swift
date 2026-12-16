import Foundation

package struct AppQuirk: Codable, Sendable, Equatable {
    package let bundleID: String
    package let key: String
    package let value: String
    package let hitCount: Int
    package let updatedAt: Date

    var isValid: Bool {
        hitCount > 0 && !bundleID.isEmpty && !bundleID.contains(where: \.isWhitespace) &&
            !MemorySanitizer.containsSecret(bundleID) && MemorySanitizer.accepts(key: key, value: value)
    }
}

package final class AppMemoryStore: Sendable {
    private let storage: MemoryStorage

    package convenience init(fileURL: URL? = nil) {
        self.init(storage: MemoryStorage(appURL: fileURL))
    }

    init(storage: MemoryStorage) { self.storage = storage }

    @discardableResult
    package func remember(bundleID: String, key: String, value: String) -> Bool {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return storage.update(\.quirks) { quirks in
            let index = quirks.firstIndex { $0.bundleID == bundleID && $0.key == key }
            let count = index.map { quirks[$0].hitCount } ?? 0
            let quirk = AppQuirk(bundleID: bundleID, key: key, value: value,
                                 hitCount: count == Int.max ? count : count + 1, updatedAt: Date())
            guard quirk.isValid else { return false }
            if let index { quirks[index] = quirk } else { quirks.append(quirk) }
            return true
        }
    }

    @discardableResult
    package func forget(bundleID: String, key: String) -> Bool {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return storage.update(\.quirks) { quirks in
            let count = quirks.count
            quirks.removeAll { $0.bundleID == bundleID && $0.key == key }
            return quirks.count != count
        }
    }

    package func allQuirks() -> [AppQuirk] { storage.state.withLock { $0.quirks.value } }

    package func quirks(for bundleID: String) -> [AppQuirk] {
        allQuirks().filter { $0.bundleID == bundleID }
    }

    package func promptBlock(for bundleID: String) -> String { Self.format(allQuirks(), for: bundleID) }

    static func format(_ quirks: [AppQuirk], for bundleID: String) -> String {
        let matches = quirks.filter { $0.bundleID == bundleID }
        guard !matches.isEmpty else { return "" }
        let lines = matches.map { "\($0.key) = \($0.value)" }
        return (["Workspace knowledge for \(bundleID)"] + lines).joined(separator: "\n")
    }

    package func reset() {
        storage.update(\.quirks) { quirks in
            quirks.removeAll()
            return true
        }
    }
}
