import CryptoKit
import Foundation

/// Fast hygiene check for the real-world mastery suite: deterministic fixture hashing, byte-exact
/// conservation across a reorganisation, and temp-directory cleanup that leaves zero files behind
/// even when the body throws.
package enum RealWorldSuiteCheck {
    private enum Failure: Error {
        case nondeterministicFixture, fixtureCount, conservation, dotfileMoved, leftover, cleanupOnThrow
    }

    private struct Expected: Error {}

    private static let prefix = "slipstream-realworld-check-"

    /// 15 fixtures (14 visible + .DS_Store) with deterministic SplitMix64 payloads.
    private static func fixtures() -> [(name: String, folder: String, data: Data)] {
        let specs: [(String, String)] = [
            ("invoice.pdf", "Documents"), ("notes.md", "Documents"), ("budget.csv", "Documents"), ("deck.key", "Documents"),
            ("hero.png", "Images"), ("logo.svg", "Images"), ("photo.jpg", "Images"), ("clip.mp4", "Videos"),
            ("demo.mov", "Videos"), ("app.py", "Code"), ("script.js", "Code"), ("theme.css", "Code"),
            ("archive.zip", "Archives"), ("backup.tar.gz", "Archives"), (".DS_Store", ""),
        ]
        return specs.enumerated().map { index, spec in
            var state = 0x534B_5944 &+ UInt64(index) &* 7919
            var bytes = [UInt8](spec.0.utf8)
            for _ in 0..<(512 + index * 211) {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                bytes.append(UInt8(truncatingIfNeeded: z ^ (z >> 31)))
            }
            return (spec.0, spec.1, Data(bytes))
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// name|sha256 for every regular file below `root`, sorted (a multiset fingerprint).
    private static func fingerprint(_ root: URL, includeHidden: Bool) throws -> [String] {
        let manager = FileManager.default
        guard let walker = manager.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        var out: [String] = []
        for case let url as URL in walker {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                  includeHidden || !url.lastPathComponent.hasPrefix(".") else { continue }
            out.append("\(url.lastPathComponent)|\(digest(try Data(contentsOf: url)))")
        }
        return out.sorted()
    }

    /// Runs `body` in a fresh, uniquely named temp directory that is always removed afterwards.
    private static func withScratch<T>(_ body: (URL) throws -> T) throws -> (value: T, url: URL) {
        let manager = FileManager.default
        let url = manager.temporaryDirectory.appending(path: prefix + UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: url) }
        return (try body(url), url)
    }

    private static func write(_ files: [(name: String, folder: String, data: Data)], into dir: URL) throws {
        for file in files {
            try file.data.write(to: dir.appending(path: file.name), options: .atomic)
        }
    }

    package static func run() throws {
        let manager = FileManager.default
        let files = fixtures()
        guard files.count == 15, files.filter({ !$0.name.hasPrefix(".") }).count == 14 else { throw Failure.fixtureCount }

        // Two independent generations hash identically, and every payload is distinct.
        let first = files.map { digest($0.data) }, second = fixtures().map { digest($0.data) }
        guard first == second, Set(first).count == files.count else { throw Failure.nondeterministicFixture }

        let (_, scratch) = try withScratch { dir -> Void in
            try write(files, into: dir)
            let before = try fingerprint(dir, includeHidden: false)
            let dotfile = dir.appending(path: ".DS_Store")
            let dotfileDigest = digest(try Data(contentsOf: dotfile))
            for file in files where !file.folder.isEmpty {
                let folder = dir.appending(path: file.folder, directoryHint: .isDirectory)
                try manager.createDirectory(at: folder, withIntermediateDirectories: true)
                try manager.moveItem(at: dir.appending(path: file.name), to: folder.appending(path: file.name))
            }
            guard try fingerprint(dir, includeHidden: false) == before, before.count == 14 else { throw Failure.conservation }
            guard manager.fileExists(atPath: dotfile.path),
                  digest(try Data(contentsOf: dotfile)) == dotfileDigest else { throw Failure.dotfileMoved }

            // A single lost byte must break the multiset.
            let probe = dir.appending(path: "Images/hero.png")
            var data = try Data(contentsOf: probe)
            data.removeLast()
            try data.write(to: probe)
            guard try fingerprint(dir, includeHidden: false) != before else { throw Failure.conservation }
        }
        guard !manager.fileExists(atPath: scratch.path) else { throw Failure.leftover }

        // Cleanup must also happen when the body throws.
        var thrownScratch: URL?
        do {
            _ = try withScratch { dir -> Void in
                thrownScratch = dir
                try write(files, into: dir)
                throw Expected()
            }
            throw Failure.cleanupOnThrow
        } catch is Expected {}
        guard let thrownScratch, !manager.fileExists(atPath: thrownScratch.path) else { throw Failure.cleanupOnThrow }

        // Zero leftovers from this check anywhere in the temp directory.
        let leftovers = (try? manager.contentsOfDirectory(atPath: manager.temporaryDirectory.path))?
            .filter { [scratch.lastPathComponent, thrownScratch.lastPathComponent].contains($0) } ?? []
        guard leftovers.isEmpty else { throw Failure.leftover }
    }
}
