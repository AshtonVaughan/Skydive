import CoreVideo
import CryptoKit
import Foundation
import MachShared

/// A bounded value owned by a single router. An entry is a hint for what to
/// verify, never permission to execute a stored command. Only clicks are learned.
public struct ExperienceCache: Sendable {
    public struct Key: Hashable, Codable, Sendable {
        public let appBundleId: String
        public let windowTitleNormalized: String
        public let normalizedPrompt: String

        public init(context: DesktopContext, prompt: String) {
            // Unbundled programs have no stable identity across launches.
            appBundleId = context.appBundleId.isEmpty ? "pid:\(context.appPID)" : context.appBundleId
            windowTitleNormalized = Self.normalize(context.title)
            normalizedPrompt = Self.normalize(prompt)
        }

        private static func normalize(_ text: String) -> String {
            text.precomposedStringWithCanonicalMapping.lowercased()
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
    }

    public struct Entry: Codable, Sendable {
        public let key: Key
        public private(set) var action: DesktopAction
        public let relativeWindowPoint: CGPoint
        public let visualHash: String?
        public private(set) var hitCount: Int
        public private(set) var lastVerifiedNs: UInt64
        public let originalLatencyMs: Double
        let windowSize: CGSize
        let role: String
        let label: String
        let controlSize: CGSize

        func point(in context: DesktopContext) -> CGPoint? {
            let p = CGPoint(x: context.frame.minX + relativeWindowPoint.x,
                            y: context.frame.minY + relativeWindowPoint.y)
            guard case .click = action, context.windowID != 0, windowSize == context.frame.size,
                  context.frame.contains(p), context.frame.contains(CGPoint(x: p.x.rounded(), y: p.y.rounded()))
            else { return nil }
            return p
        }

        /// Compare a new observation, including the window identity and size.
        /// Never treat the monotonic timestamp as proof, even on the same boot.
        package func verifies(in context: DesktopContext, live: TrackedObject?, hash: String?) -> Bool {
            guard Key(context: context, prompt: key.normalizedPrompt) == key, let point = point(in: context)
            else { return false }
            if let visualHash { return !visualHash.isEmpty && hash == visualHash }
            guard let live, live.appPID == context.appPID, live.windowID == context.windowID,
                  live.role == role, live.text == label, !label.isEmpty, live.frame.size == controlSize,
                  live.frame.contains(point), live.confidence == 1 else { return false }
            return abs(live.activationPoint.x - point.x) < 0.51 && abs(live.activationPoint.y - point.y) < 0.51
        }

        fileprivate mutating func markHit(at point: CGPoint) {
            action = .click(Int(point.x.rounded()), Int(point.y.rounded()))
            if hitCount < Int.max { hitCount += 1 }
            lastVerifiedNs = MachClock.nowNanos()
        }
    }

    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/project-mach/experience.json")
    }

    private static let capacity = 256
    private var entries = [Key: Entry]()
    private let file: URL?
    private var dirty = false

    public init(file: URL? = nil) {
        self.file = file
        if let file, let data = try? Data(contentsOf: file) { restore(data) }
    }

    package mutating func restore(_ data: Data) {
        guard let records = try? JSONDecoder().decode([Entry].self, from: data) else { return }
        for row in records.prefix(Self.capacity) {
            guard case .click = row.action, !row.key.appBundleId.hasPrefix("pid:"),
                  !row.key.normalizedPrompt.isEmpty, (0..<Int.max).contains(row.hitCount),
                  row.originalLatencyMs.isFinite, row.originalLatencyMs > 0 else { continue }
            entries[row.key] = row
        }
    }

    package func encoded() throws -> Data {
        try JSONEncoder().encode(entries.values.filter { !$0.key.appBundleId.hasPrefix("pid:") })
    }

    /// Reset only the learned click records. Settings, credentials, user
    /// documents and any explicitly exported reports are independent.
    package mutating func clear() throws {
        entries.removeAll()
        dirty = false
        if let file { try Self.clearStoredRecords(at: file) }
    }

    package static func clearStoredRecords(at file: URL = defaultURL) throws {
        if unlink(file.path) != 0, errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    public mutating func flush() throws {
        guard let file, dirty else { return }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try encoded().write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        dirty = false
    }

    public subscript(key: Key) -> Entry? { entries[key] }

    package mutating func remember(prompt: String, context: DesktopContext, point: CGPoint,
                                   item: TrackedObject?, visualHash: String?, latencyMs: Double) {
        let key = Key(context: context, prompt: prompt)
        guard !key.normalizedPrompt.isEmpty, latencyMs > 0, latencyMs.isFinite,
              context.windowID != 0, context.frame.contains(point),
              Int32(exactly: point.x.rounded()) != nil, Int32(exactly: point.y.rounded()) != nil
        else { return }
        if visualHash == nil {
            guard let item, item.role.hasPrefix("AX"), item.confidence == 1, !item.text.isEmpty,
                  item.appPID == context.appPID, item.windowID == context.windowID,
                  item.frame.contains(point), item.activationPoint == point else { return }
        }
        if entries[key] == nil, entries.count >= Self.capacity,
           let oldest = entries.min(by: { $0.value.lastVerifiedNs < $1.value.lastVerifiedNs }) {
            entries.removeValue(forKey: oldest.key)
        }
        entries[key] = Entry(key: key, action: .click(Int(point.x.rounded()), Int(point.y.rounded())),
                             relativeWindowPoint: CGPoint(x: point.x - context.frame.minX, y: point.y - context.frame.minY),
                             visualHash: visualHash, hitCount: 0, lastVerifiedNs: MachClock.nowNanos(),
                             originalLatencyMs: latencyMs, windowSize: context.frame.size,
                             role: item?.role ?? "Visual", label: visualHash == nil ? item?.text ?? "" : "",
                             controlSize: item?.frame.size ?? .zero)
        dirty = true
    }

    package mutating func reuse(_ key: Key, in context: DesktopContext, live: TrackedObject?,
                                hash: String?) -> Entry? {
        guard var row = entries[key] else { return nil }
        dirty = true
        guard row.verifies(in: context, live: live, hash: hash), let point = row.point(in: context) else {
            entries.removeValue(forKey: key)
            return nil
        }
        row.markHit(at: point)
        entries[key] = row
        return row
    }

    mutating func invalidate(_ key: Key) {
        if entries.removeValue(forKey: key) != nil { dirty = true }
    }

    /// Digest exact BGRA pixels around the activation point. A plain patch
    /// has no distinctive identity. Only the digest survives the capture.
    static func fingerprint(_ frame: CapturedFrame, at point: CGPoint, in context: DesktopContext) -> String? {
        guard frame.windowID == context.windowID, frame.screenFrame == context.frame,
              context.frame.contains(point) else { return nil }
        let area = frame.contentPixels
        let x = area.minX + (point.x - context.frame.minX) * area.width / context.frame.width
        let y = area.minY + (point.y - context.frame.minY) * area.height / context.frame.height
        let radius = min(128, max(48, Int((56 * area.width / context.frame.width).rounded())))
        return patchHash(frame.pixelBuffer, area: area, x: Int(x), y: Int(y), radius: radius)
    }

    package static func patchHash(_ buffer: CVPixelBuffer, area: CGRect, x: Int, y: Int, radius: Int) -> String? {
        let pixels = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              pixels.contains(area), area.contains(CGPoint(x: x, y: y)), (1...128).contains(radius),
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let left = max(x - radius, Int(ceil(area.minX))), top = max(y - radius, Int(ceil(area.minY)))
        let width = min(x + radius, Int(area.maxX)) - left
        let height = min(y + radius, Int(area.maxY)) - top
        guard width >= 8, height >= 8 else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        var patch = Data(capacity: 8 + width * height * 4)
        for dimension in [width, height, x - left, y - top] {
            withUnsafeBytes(of: UInt16(dimension).littleEndian) { patch.append(contentsOf: $0) }
        }
        var varied = false
        let origin = base.advanced(by: top * rowBytes + left * 4).assumingMemoryBound(to: UInt8.self)
        for row in 0..<height {
            let bytes = origin.advanced(by: row * rowBytes)
            if !varied {
                for i in stride(from: 0, to: width * 4, by: 4) {
                    if abs(Int(bytes[i]) - Int(origin[0])) > 16 ||
                        abs(Int(bytes[i+1]) - Int(origin[1])) > 16 ||
                        abs(Int(bytes[i+2]) - Int(origin[2])) > 16 {
                        varied = true
                        break
                    }
                }
            }
            patch.append(bytes, count: width * 4)
        }
        guard varied else { return nil }
        return Data(SHA256.hash(data: patch)).base64EncodedString()
    }
}
