import AppKit
import ApplicationServices
import Synchronization

/// Inspect whole fields before any truncation. A rejected value must never
/// become an apparently harmless prefix in a prompt or a saved snapshot.
package enum MemorySanitizer {
    private static let secrets = try? NSRegularExpression(pattern: [
        #"(?<![a-z0-9])sk-"#, #"gh[pousr]_"#, #"\b\w+_pat_"#, #"-----BEGIN"#,
        #"\bbearer(?:\s|$)"#, #"\bbasic\s+[a-z0-9+/]{12,}={0,2}"#,
        #"password|passwd|passphrase|passcode|credential|(?:api|private|access|auth)[ _-]?key"#,
        #"(?:token|secret)(?:\b|_|\w*\s*["']?\s*[:=])"#,
        #"\b(?:pwd|authorization|cookie|session[_-]?id|signature|otp|pin)\s*["']?\s*[:=]"#,
        #"://[^\s/?#]*@"#, #"\beyJ[\w-]+\.[\w-]+\.[\w-]+"#,
        #"\b(?:AKIA|ASIA)[A-Z0-9]{16}\b"#, #"\b[a-f0-9]{32,}\b"#
    ].joined(separator: "|"), options: .caseInsensitive)

    package static func containsSecret(_ text: String) -> Bool {
        guard let secrets else { return true }
        func matches(_ value: String) -> Bool {
            if secrets.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil { return true }
            // Also catch opaque key material without a recognizable prefix.
            guard value.utf8.count >= 24 else { return false }
            return value.split(whereSeparator: { !$0.isASCII || (!$0.isLetter && !$0.isNumber) }).contains {
                $0.utf8.count >= 24 && $0.contains(where: \.isLetter) && $0.contains(where: \.isNumber)
            }
        }
        let value = text.precomposedStringWithCompatibilityMapping
        if matches(value) { return true }
        guard value.contains("%"), let decoded = value.removingPercentEncoding else { return false }
        return matches(decoded.precomposedStringWithCompatibilityMapping)
    }

    static func safe(_ text: String?) -> String? {
        guard let text, !containsSecret(text) else { return nil }
        return text
    }

    static func accepts(key: String, value: String) -> Bool {
        let normalized = (key.removingPercentEncoding ?? key).precomposedStringWithCompatibilityMapping.lowercased()
        let parts = normalized.split { !$0.isLetter && !$0.isNumber }
        let label = parts.joined()
        let sensitive = ["password", "passwd", "token", "secret", "apikey", "privatekey",
                         "accesskey", "authorization", "credential", "sessionid", "cookie"]
        return !label.isEmpty && !key.contains(where: \.isNewline) &&
            !parts.contains(where: { ["otp", "pin", "pwd"].contains($0) }) &&
            !sensitive.contains(where: label.contains) && !containsSecret(key) &&
            !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !containsSecret(value)
    }
}

package struct AmbientEvent: Codable, Sendable, Equatable {
    package enum Kind: String, Codable, Sendable {
        case appSwitch, windowChange, browserURL, finderPath, clipboardMeta, userNote
    }

    package let timestamp: Date
    package let kind: Kind
    package let appName: String
    package let bundleID: String
    package let detail: String

    package init(timestamp: Date = Date(), kind: Kind, appName: String, bundleID: String, detail: String) {
        self.timestamp = timestamp
        self.kind = kind
        self.appName = appName
        self.bundleID = bundleID
        self.detail = detail
    }

    fileprivate func sanitized() -> AmbientEvent? {
        guard !DesktopSample.isSensitive(appName + " " + bundleID),
              ![appName, bundleID, detail].contains(where: MemorySanitizer.containsSecret) else { return nil }
        if kind == .windowChange, DesktopSample.isPrivate(detail) || DesktopSample.isSensitive(detail) { return nil }
        var value = detail
        if kind == .browserURL || (kind == .windowChange && detail.contains("://")) {
            guard var url = URLComponents(string: detail), let scheme = url.scheme?.lowercased(),
                  ["https", "http"].contains(scheme), let host = url.host, !host.isEmpty,
                  !DesktopSample.isSensitive(host), url.user == nil, url.password == nil else { return nil }
            url.query = nil
            url.fragment = nil
            guard let clean = url.string else { return nil }
            value = clean
        }
        func line(_ input: String, limit: Int) -> String {
            let text = input.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return String(text.prefix(limit))
        }
        return AmbientEvent(timestamp: timestamp, kind: kind, appName: line(appName, limit: 80),
                            bundleID: line(bundleID, limit: 160),
                            detail: line(value, limit: kind == .clipboardMeta ? 80 : 320))
    }
}

package final class AmbientTimeline: Sendable {
    private static let lifetime: TimeInterval = 30 * 60
    private static let capacity = 60

    struct Buffer: Sendable {
        private var slots: [AmbientEvent] = []
        private var oldest = 0

        var ordered: [AmbientEvent] {
            if oldest == 0 { return slots }
            return Array(slots[oldest...] + slots[..<oldest])
        }

        mutating func expire() {
            let cutoff = Date().addingTimeInterval(-lifetime)
            guard slots.contains(where: { $0.timestamp <= cutoff }) else { return }
            slots = ordered.filter { $0.timestamp > cutoff }
            oldest = 0
        }

        mutating func append(_ event: AmbientEvent) {
            guard event.timestamp.timeIntervalSinceNow > -lifetime else { return }
            if slots.count < capacity {
                slots.append(event)
            } else {
                slots[oldest] = event
                oldest = (oldest + 1) % capacity
            }
        }
    }

    private let storage: MemoryStorage
    private let observation = Mutex<Task<Void, Never>?>(nil)

    package convenience init() { self.init(storage: MemoryStorage()) }

    init(storage: MemoryStorage) { self.storage = storage }

    deinit { stop() }

    package func record(_ event: AmbientEvent) {
        guard let clean = event.sanitized() else { return }
        storage.state.withLock { $0.events.append(clean) }
    }

    package func recentEvents(limit: Int = 12) -> [AmbientEvent] {
        let events = storage.state.withLock { state in
            state.events.expire()
            return state.events.ordered
        }
        return Array(events.sorted { $0.timestamp < $1.timestamp }.suffix(max(0, limit)))
    }

    package func promptSummary(limit: Int = 10) -> String {
        let events = recentEvents(limit: limit)
        guard !events.isEmpty else { return "" }
        let lines = events.map { event in
            let detail = event.detail.isEmpty ? "" : " · " + event.detail
            return "\(event.timestamp.ISO8601Format()) [\(event.kind.rawValue)] \(event.appName)\(detail)"
        }
        return (["Recent desktop activity (observations only)"] + lines).joined(separator: "\n")
    }

    package func clear() {
        storage.state.withLock {
            $0.events = Buffer()
            $0.generation &+= 1
        }
    }

    package func start() {
        observation.withLock { task in
            guard task == nil else { return }
            task = Task { @MainActor [weak self] in
                guard let storage = self?.storage, !Task.isCancelled else { return }
                await Self.observe(storage)
            }
        }
    }

    package func stop() {
        observation.withLock {
            $0?.cancel()
            $0 = nil
        }
    }

    /// Coalesce ticks while another application is slow to answer. AppKit
    /// stays on the main actor and only the PID and bundle cross to AX.
    @MainActor
    private static func observe(_ storage: MemoryStorage) async {
        let center = NSWorkspace.shared.notificationCenter
        let (ticks, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let token = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                       object: nil, queue: .main) { _ in continuation.yield(()) }
        let timer = Timer(timeInterval: 2.5, repeats: true) { _ in continuation.yield(()) }
        timer.tolerance = 0.25
        RunLoop.main.add(timer, forMode: .common)
        defer {
            timer.invalidate()
            center.removeObserver(token)
            continuation.finish()
        }

        var observedPID: pid_t?
        var clipboardCount = NSPasteboard.general.changeCount
        continuation.yield(())
        for await _ in ticks {
            guard !Task.isCancelled else { break }
            let count = NSPasteboard.general.changeCount
            let changed = clipboardCount != count
            clipboardCount = count
            let generation = storage.state.withLock { state in
                state.events.expire()
                return state.generation
            }
            guard let app = NSWorkspace.shared.frontmostApplication, let name = app.localizedName,
                  let bundle = app.bundleIdentifier else {
                observedPID = nil
                continue
            }
            let pid = app.processIdentifier
            // A newly activated application may not have a window yet. Keep
            // the switch pending until a sample from it has actually arrived.
            if observedPID != pid { observedPID = nil }
            let switched = observedPID == nil
            guard !DesktopSample.isSensitive(name + " " + bundle) else { continue }
            let sample = await Task.detached(priority: .utility) {
                DesktopSample.read(pid: pid, bundle: bundle)
            }.value
            guard !Task.isCancelled, let sample,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { continue }
            var events: [AmbientEvent] = []
            func add(_ kind: AmbientEvent.Kind, _ detail: String?) {
                guard let detail, let event = AmbientEvent(kind: kind, appName: name, bundleID: bundle,
                                                           detail: detail).sanitized() else { return }
                events.append(event)
            }
            if switched { add(.appSwitch, "") }
            add(.windowChange, sample.title)
            add(.browserURL, sample.url)
            add(.finderPath, sample.path)
            if changed, !switched, sample.canObserveClipboard, NSPasteboard.general.changeCount == count {
                add(.clipboardMeta, clipboardType())
            }
            storage.state.withLock { state in
                guard !Task.isCancelled, state.generation == generation else { return }
                observedPID = pid
                let previous = state.events.ordered
                for event in events {
                    if !switched, event.kind != .clipboardMeta,
                       let last = previous.last(where: { $0.kind == event.kind }),
                       last.bundleID == bundle, last.detail == event.detail { continue }
                    state.events.append(event)
                }
            }
        }
    }

    /// Read only advertised types, never pasteboard contents or custom type names.
    @MainActor
    private static func clipboardType() -> String? {
        guard let types = NSPasteboard.general.types, !types.isEmpty,
              !types.contains(where: { ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"]
                    .contains($0.rawValue) }) else { return nil }
        if types.contains(.fileURL) { return "File" }
        if types.contains(.png) || types.contains(.tiff) { return "Image" }
        if types.contains(.URL) { return "Link" }
        if types.contains(.string) { return "Text" }
        return "Other"
    }
}

private struct DesktopSample: Sendable {
    var title: String?
    var url: String?
    var path: String?
    var canObserveClipboard = false

    private static let benignBankPhrases = [
        "food bank", "blood bank", "data bank", "memory bank", "word bank",
        "power bank", "river bank", "sand bank", "piggy bank", "seed bank", "sound bank"
    ]

    static func isSensitive(_ text: String) -> Bool {
        let value = text.lowercased()
        if ["keychain", "1password", "agilebits", "bitwarden", "keepass", "lastpass",
            "chase", "wellsfargo", "citi.com", "capitalone", "revolut", "paypal"]
            .contains(where: value.contains) {
            return true
        }
        if value.range(of: #"\bpasswords?\b"#, options: .regularExpression) != nil {
            return true
        }
        if value.range(of: #"\bbank(?:ing|s)?\b"#, options: .regularExpression) != nil {
            let stripped = benignBankPhrases.reduce(value) { $0.replacingOccurrences(of: $1, with: " ") }
            if stripped.range(of: #"\bbank(?:ing|s)?\b"#, options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }

    // A private Safari title can be localized independently of this process.
    // Use word boundaries for Latin indicators so "Privacy & Security" is not dropped.
    static func isPrivate(_ text: String) -> Bool {
        let value = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        if value.range(of: #"\b(?:private|inprivate|incognito|prive|privee|privada|privado|prywatne|prywatna|peribadi|pribadi|yksityinen|zasebno)\b"#,
                       options: .regularExpression) != nil {
            return true
        }
        if value.range(of: #"\b(?:rieng tu|ozel dolasma|anonymous browsing)\b"#,
                       options: .regularExpression) != nil {
            return true
        }
        return ["ιδιωτικ", "приват", "частный",
                "גלישה פרטית", "تصفح خاص", "गोपनीय", "ส่วนตัว", "プライベート", "无痕", "私密", "개인정보"]
            .contains(where: value.contains)
    }

    static func read(pid: pid_t, bundle: String) -> DesktopSample? {
        guard AXIsProcessTrusted() else { return DesktopSample() }
        func read(_ element: AXUIElement, _ keys: [String]) -> [AnyObject]? {
            DesktopStateEngine.read(element, keys, timeout: 0.05)
        }
        guard let app = read(AXUIElementCreateApplication(pid), [kAXFocusedWindowAttribute, kAXFocusedUIElementAttribute]),
              CFGetTypeID(app[0]) == AXUIElementGetTypeID(), CFGetTypeID(app[1]) == AXUIElementGetTypeID(),
              let focus = read(app[1] as! AXUIElement, [kAXRoleAttribute, kAXSubroleAttribute, "AXProtectedContent"]),
              let role = focus[0] as? String, role != kAXSecureTextFieldSubrole,
              focus[1] as? String != kAXSecureTextFieldSubrole, focus[2] as? Bool != true else { return nil }

        let window = app[0] as! AXUIElement
        let keys = [kAXTitleAttribute, kAXDescriptionAttribute, kAXRoleDescriptionAttribute, kAXSubroleAttribute]
        guard let attributes = read(window, keys), let title = attributes[0] as? String,
              !title.isEmpty, !attributes.compactMap({ $0 as? String }).contains(where: isPrivate),
              !isSensitive(title), !MemorySanitizer.containsSecret(title) else { return nil }
        var sample = DesktopSample(title: title, canObserveClipboard: true)
        let safari = bundle == "com.apple.Safari" || bundle == "com.apple.SafariTechnologyPreview"
        if safari || bundle == "com.apple.finder" {
            // Require ordinary browser chrome. Check its privacy indicators
            // again in the document batch in case the user switched tabs.
            if safari {
                guard attributes[3] as? String == kAXStandardWindowSubrole,
                      let description = attributes[2] as? String, !description.isEmpty else { return nil }
            }
            guard let document = read(window, keys + [kAXDocumentAttribute]),
                  keys.indices.allSatisfy({ attributes[$0] as? String == document[$0] as? String }) else { return nil }
            let address = (document[4] as? URL)?.absoluteString ?? document[4] as? String
            if safari {
                guard let address, !isSensitive(address), !MemorySanitizer.containsSecret(address),
                      let url = URLComponents(string: address), let scheme = url.scheme?.lowercased(),
                      ["https", "http"].contains(scheme), url.host != nil, url.user == nil, url.password == nil
                else { return nil }
                sample.url = address
            } else if let address, let folder = URL(string: address), folder.isFileURL {
                sample.path = folder.path
            }
        }
        return sample
    }
}
