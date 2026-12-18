import Foundation

public enum HybridCommand: Sendable, Equatable, Codable, CustomStringConvertible {
    case menu(path: String)
    case zoom(x: Int, y: Int, w: Int, h: Int, query: String?)
    case focusWindow(app: String, title: String)
    case openURL(String)
    case listTabs
    case readClipboard
    case setClipboard(String)
    case readTool(kind: String, argument: String)
    case runCmd(String)
    case remember(scope: String, key: String, value: String)
    case forget(key: String)
    case checklist(op: String, id: String, text: String?)
    case writeFile(path: String, content: String)
    case patchFile(path: String, target: String, replacement: String)
    case organizeFiles(directory: String, strategy: String, dryRun: Bool)
    case undoOrganize
    case webRead(url: String)
    case webSearch(query: String)
    case watchScreen(seconds: Double, frames: Int)
    case analyzeScreen
    case mailDraft(to: String, subject: String, body: String)
    case deckBuild(outputPath: String, theme: String, title: String, slidesSpec: String)
    case videoOp(op: String, input: String, output: String?, startSec: Double?, durationSec: Double?)
    case blenderPy(script: String)
    case clickLabel(String)
    case fillLabel(label: String, text: String)
    case selectLabel(label: String, option: String)
    case waitFor(label: String, timeoutMs: Int)

    public static let hybridVerbs: Set<String> = [
        "MENU", "ZOOM", "FOCUS_WINDOW", "OPEN_URL", "LIST_TABS", "READ_CLIPBOARD",
        "SET_CLIPBOARD", "READ_TOOL", "RUN_CMD", "REMEMBER", "FORGET", "CHECKLIST",
        "WRITE_FILE", "PATCH_FILE", "ORGANIZE_FILES", "UNDO_ORGANIZE", "WEB_READ",
        "WEB_SEARCH", "WATCH_SCREEN", "ANALYZE_SCREEN", "MAIL_DRAFT", "DECK_BUILD",
        "VIDEO_OP", "BLENDER_PY", "CLICK_LABEL", "FILL_LABEL", "SELECT_LABEL", "WAIT_FOR"
    ]

    static let readKinds: Set<String> = [
        "ls", "read_file", "git_status", "git_diff", "finder_selection", "mdfind"
    ]

    public var isMutating: Bool {
        switch self {
        case .runCmd, .setClipboard, .menu, .openURL, .writeFile, .patchFile, .undoOrganize, .mailDraft, .deckBuild, .blenderPy,
             .clickLabel, .fillLabel, .selectLabel:
            return true
        case .organizeFiles(_, _, let dryRun):
            return !dryRun
        case .videoOp(let op, _, _, _, _):
            return op.lowercased() != "probe"
        case .zoom, .focusWindow, .listTabs, .readClipboard, .readTool, .remember, .forget, .checklist,
             .webRead, .webSearch, .watchScreen, .analyzeScreen, .waitFor:
            return false
        }
    }

    public var description: String {
        switch self {
        case .menu(let path): return "MENU \(path)"
        case let .zoom(x, y, w, h, query):
            return "ZOOM \(x) \(y) \(w) \(h)" + (query.map { " \($0)" } ?? "")
        case let .focusWindow(app, title):
            let name = app.contains(where: \.isWhitespace) ? "\"\(app)\"" : app
            return "FOCUS_WINDOW \(name) \(title)"
        case .openURL(let url): return "OPEN_URL \(url)"
        case .listTabs: return "LIST_TABS"
        case .readClipboard: return "READ_CLIPBOARD"
        case .setClipboard(let text): return "SET_CLIPBOARD \(text)"
        case let .readTool(kind, argument):
            return "READ_TOOL \(kind)" + (argument.isEmpty ? "" : " \(argument)")
        case .runCmd(let command): return "RUN_CMD \(command)"
        case let .remember(scope, key, value): return "REMEMBER \(scope) \(key) \(value)"
        case .forget(let key): return "FORGET \(key)"
        case let .checklist(op, id, text):
            return "CHECKLIST \(op) \(id)" + (text.map { " \($0)" } ?? "")
        case let .writeFile(path, content):
            let p = path.contains(where: \.isWhitespace) ? "\"\(path)\"" : path
            return "WRITE_FILE \(p) \(content)"
        case let .patchFile(path, target, replacement):
            let p = path.contains(where: \.isWhitespace) ? "\"\(path)\"" : path
            return "PATCH_FILE \(p) <<< \(target) >>> \(replacement)"
        case let .organizeFiles(dir, strategy, dryRun):
            let d = dir.contains(where: \.isWhitespace) ? "\"\(dir)\"" : dir
            return "ORGANIZE_FILES \(d) \(strategy) \(dryRun ? "dry-run" : "apply")"
        case .undoOrganize: return "UNDO_ORGANIZE"
        case let .webRead(url): return "WEB_READ \(url)"
        case let .webSearch(query): return "WEB_SEARCH \(query)"
        case let .watchScreen(sec, frames): return "WATCH_SCREEN \(sec) \(frames)"
        case .analyzeScreen: return "ANALYZE_SCREEN"
        case let .mailDraft(to, subject, body): return "MAIL_DRAFT \(to) | \(subject) | \(body)"
        case let .deckBuild(path, theme, title, spec): return "DECK_BUILD \(path) | \(theme) | \(title) | \(spec)"
        case let .videoOp(op, input, output, start, dur):
            let inPath = input.contains(where: \.isWhitespace) ? "\"\(input)\"" : input
            var parts = ["VIDEO_OP", op, inPath]
            if let output { parts.append(output.contains(where: \.isWhitespace) ? "\"\(output)\"" : output) }
            if let start { parts.append(String(start)) }
            if let dur { parts.append(String(dur)) }
            return parts.joined(separator: " ")
        case let .blenderPy(script): return "BLENDER_PY \(script)"
        case let .clickLabel(label): return "CLICK_LABEL \(label)"
        case let .fillLabel(label, text): return "FILL_LABEL \(label) | \(text)"
        case let .selectLabel(label, option): return "SELECT_LABEL \(label) | \(option)"
        case let .waitFor(label, timeoutMs): return "WAIT_FOR \(label) \(timeoutMs)"
        }
    }

    public var safeDescription: String {
        switch self {
        case .setClipboard: return "SET_CLIPBOARD [redacted]"
        case let .writeFile(path, _): return "WRITE_FILE \(path) [redacted]"
        case let .patchFile(path, _, _): return "PATCH_FILE \(path) [redacted]"
        case let .mailDraft(to, subject, _): return "MAIL_DRAFT \(to) | \(subject) | [redacted]"
        case let .fillLabel(label, _): return "FILL_LABEL \(label) | [redacted]"
        default: return description
        }
    }

    private struct InvalidArguments: LocalizedError {
        let verb: String
        var errorDescription: String? { "Invalid arguments for \(verb)." }
    }

    private static let disallowedCharacters = CharacterSet.controlCharacters
        .union(.newlines)
        .subtracting(CharacterSet(charactersIn: "\t"))

    /// Parse a leading path token (optionally quoted with `"` or `'`) and the remaining payload.
    private static func splitLeadingPath(_ raw: String) -> (path: String, rest: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard let firstChar = trimmed.first else { return nil }
        if firstChar == "\"" || firstChar == "'" {
            let afterOpen = trimmed.index(after: trimmed.startIndex)
            guard let close = trimmed[afterOpen...].firstIndex(of: firstChar) else { return nil }
            let path = String(trimmed[afterOpen..<close])
            guard !path.isEmpty else { return nil }
            let afterClose = trimmed.index(after: close)
            if afterClose < trimmed.endIndex {
                guard trimmed[afterClose].isWhitespace else { return nil }
            }
            let rest = String(trimmed[afterClose...]).trimmingCharacters(in: .whitespaces)
            return (path, rest)
        }
        guard let split = trimmed.firstIndex(where: \.isWhitespace) else {
            return (trimmed, "")
        }
        let path = String(trimmed[..<split])
        let rest = String(trimmed[split...]).trimmingCharacters(in: .whitespaces)
        return path.isEmpty ? nil : (path, rest)
    }

    /// Lightweight quote-aware tokenizer for commands whose path arguments may contain spaces.
    private static func tokenizeQuoted(_ raw: String) -> [String]? {
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        var inToken = false
        for ch in raw {
            if let q = quote {
                if ch == q {
                    quote = nil
                } else {
                    current.append(ch)
                }
            } else if ch == "\"" || ch == "'" {
                if !inToken {
                    quote = ch
                    inToken = true
                } else {
                    current.append(ch)
                }
            } else if ch.isWhitespace {
                if inToken {
                    tokens.append(current)
                    current = ""
                    inToken = false
                }
            } else {
                current.append(ch)
                inToken = true
            }
        }
        guard quote == nil else { return nil }
        if inToken { tokens.append(current) }
        return tokens
    }

    /// Unknown verbs belong to the surrounding protocol. Once a verb matches,
    /// reject malformed input without echoing its potentially sensitive payload.
    public static func parse(_ line: String) throws -> HybridCommand? {
        let fields = line.split(maxSplits: 5, whereSeparator: \.isWhitespace)
        guard let first = fields.first, hybridVerbs.contains(String(first)) else { return nil }
        let invalid = InvalidArguments(verb: String(first))
        guard line.rangeOfCharacter(from: disallowedCharacters) == nil else { throw invalid }

        func tail(_ index: Int) -> String {
            guard fields.indices.contains(index) else { return "" }
            return line[fields[index].startIndex...].trimmingCharacters(in: .whitespaces)
        }

        switch first {
        case "MENU" where fields.count >= 2:
            let path = tail(1)
            let items = path.split(separator: ">", omittingEmptySubsequences: false)
            guard items.allSatisfy({ !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { throw invalid }
            return .menu(path: path)
        case "ZOOM" where fields.count >= 5:
            guard let x = Int(fields[1]), let y = Int(fields[2]), let w = Int(fields[3]), let h = Int(fields[4]),
                  (0...1000).contains(x), (0...1000).contains(y),
                  (1...1000).contains(w), (1...1000).contains(h) else { throw invalid }
            let query = tail(5)
            return .zoom(x: x, y: y, w: w, h: h, query: query.isEmpty ? nil : query)
        case "FOCUS_WINDOW" where fields.count >= 3:
            // Quote only the app name when it contains spaces. The title takes the rest of the line.
            if fields[1].hasPrefix("\"") {
                let parts = tail(1).dropFirst().split(separator: "\"", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2, parts[1].first?.isWhitespace == true else { throw invalid }
                let app = parts[0].trimmingCharacters(in: .whitespaces)
                let title = parts[1].trimmingCharacters(in: .whitespaces)
                guard !app.isEmpty, !title.isEmpty else { throw invalid }
                return .focusWindow(app: app, title: title)
            }
            return .focusWindow(app: String(fields[1]), title: tail(2))
        case "OPEN_URL" where fields.count == 2:
            let address = String(fields[1])
            guard validatedURL(address) != nil else { throw invalid }
            return .openURL(address)
        case "LIST_TABS" where fields.count == 1: return .listTabs
        case "READ_CLIPBOARD" where fields.count == 1: return .readClipboard
        case "SET_CLIPBOARD" where fields.count >= 2:
            // Only the first separator belongs to the protocol. Preserve intentional indentation.
            return .setClipboard(String(line[first.endIndex...].dropFirst()))
        case "READ_TOOL" where fields.count >= 2:
            let kind = String(fields[1])
            let argument = tail(2)
            guard readKinds.contains(kind),
                  kind != "finder_selection" || argument.isEmpty,
                  (kind != "read_file" && kind != "mdfind") || !argument.isEmpty else { throw invalid }
            return .readTool(kind: kind, argument: argument)
        case "RUN_CMD" where fields.count >= 2: return .runCmd(tail(1))
        case "REMEMBER" where fields.count >= 4:
            return .remember(scope: String(fields[1]), key: String(fields[2]), value: tail(3))
        case "FORGET" where fields.count >= 2:
            let scopes: Set<String> = ["rule", "fact", "preference", "project", "app"]
            let rawKey: String
            if fields.count >= 3, scopes.contains(fields[1].lowercased()) {
                rawKey = tail(2)
            } else {
                rawKey = tail(1)
            }
            let key = rawKey.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
            guard !key.isEmpty else { throw invalid }
            return .forget(key: key)
        case "CHECKLIST" where fields.count >= 3:
            let op = String(fields[1]).lowercased()
            let id = String(fields[2])
            if op == "done" || op == "active" {
                let note = fields.count >= 4 ? tail(3) : nil
                return .checklist(op: op, id: id, text: (note?.isEmpty ?? true) ? nil : note)
            }
            guard (op == "add" || op == "fail" || op == "revise"), fields.count >= 4 else { throw invalid }
            return .checklist(op: op, id: id, text: tail(3))
        case "WRITE_FILE" where fields.count >= 3:
            guard let (path, content) = splitLeadingPath(tail(1)), !content.isEmpty else { throw invalid }
            return .writeFile(path: path, content: content)
        case "PATCH_FILE" where fields.count >= 3:
            guard let (path, rest) = splitLeadingPath(tail(1)), !rest.isEmpty else { throw invalid }
            guard let oldStart = rest.range(of: "<<<"), let sep = rest.range(of: ">>>", range: oldStart.upperBound..<rest.endIndex) else {
                throw invalid
            }
            let target = String(rest[oldStart.upperBound..<sep.lowerBound]).trimmingCharacters(in: .whitespaces)
            let replacement = String(rest[sep.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard !target.isEmpty else { throw invalid }
            return .patchFile(path: path, target: target, replacement: replacement)
        case "ORGANIZE_FILES" where fields.count >= 3:
            guard let tokens = tokenizeQuoted(tail(1)), (2...3).contains(tokens.count),
                  !tokens[0].isEmpty, !tokens[1].isEmpty else { throw invalid }
            let mode = tokens.count >= 3 ? tokens[2].lowercased() : "apply"
            guard ["dry-run", "dryrun", "preview", "apply"].contains(mode) else { throw invalid }
            return .organizeFiles(directory: tokens[0], strategy: tokens[1], dryRun: mode != "apply")
        case "UNDO_ORGANIZE" where fields.count == 1:
            return .undoOrganize
        case "WEB_READ" where fields.count == 2:
            let address = String(fields[1])
            guard validatedURL(address) != nil else { throw invalid }
            return .webRead(url: address)
        case "WEB_SEARCH" where fields.count >= 2:
            return .webSearch(query: tail(1))
        case "WATCH_SCREEN":
            let sec = fields.count >= 2 ? (Double(fields[1]) ?? 3.0) : 3.0
            let frames = fields.count >= 3 ? (Int(fields[2]) ?? 4) : 4
            return .watchScreen(seconds: min(8.0, max(0.5, sec)), frames: min(6, max(2, frames)))
        case "ANALYZE_SCREEN" where fields.count == 1:
            return .analyzeScreen
        case "MAIL_DRAFT" where fields.count >= 2:
            let parts = tail(1).components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 3, !parts[0].isEmpty, !parts[1].isEmpty else { throw invalid }
            return .mailDraft(to: parts[0], subject: parts[1], body: parts.dropFirst(2).joined(separator: " | "))
        case "DECK_BUILD" where fields.count >= 2:
            let parts = tail(1).components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 4, !parts[0].isEmpty, !parts[2].isEmpty else { throw invalid }
            return .deckBuild(outputPath: parts[0], theme: parts[1], title: parts[2], slidesSpec: parts.dropFirst(3).joined(separator: " | "))
        case "VIDEO_OP" where fields.count >= 3:
            guard let tokens = tokenizeQuoted(tail(1)), tokens.count >= 2, !tokens[1].isEmpty else { throw invalid }
            let op = tokens[0].lowercased()
            let input = tokens[1]
            let output = tokens.count >= 3 ? tokens[2] : nil
            let start = tokens.count >= 4 ? Double(tokens[3]) : nil
            let dur = tokens.count >= 5 ? Double(tokens[4]) : nil
            return .videoOp(op: op, input: input, output: output, startSec: start, durationSec: dur)
        case "BLENDER_PY" where fields.count >= 2:
            return .blenderPy(script: tail(1))
        case "CLICK_LABEL" where fields.count >= 2:
            let label = stripOuterQuotes(tail(1))
            guard !label.isEmpty else { throw invalid }
            return .clickLabel(label)
        case "FILL_LABEL" where fields.count >= 2:
            let raw = tail(1)
            guard let bar = raw.firstIndex(of: "|") else { throw invalid }
            let label = stripOuterQuotes(String(raw[..<bar]).trimmingCharacters(in: .whitespaces))
            let afterBar = raw[raw.index(after: bar)...]
            let text = afterBar.hasPrefix(" ") ? String(afterBar.dropFirst()) : String(afterBar)
            guard !label.isEmpty, !text.isEmpty else { throw invalid }
            return .fillLabel(label: label, text: text)
        case "SELECT_LABEL" where fields.count >= 2:
            let raw = tail(1)
            guard let bar = raw.firstIndex(of: "|") else { throw invalid }
            let label = stripOuterQuotes(String(raw[..<bar]).trimmingCharacters(in: .whitespaces))
            let option = stripOuterQuotes(String(raw[raw.index(after: bar)...]).trimmingCharacters(in: .whitespaces))
            guard !label.isEmpty, !option.isEmpty else { throw invalid }
            return .selectLabel(label: label, option: option)
        case "WAIT_FOR" where fields.count >= 2:
            let raw = tail(1)
            guard !raw.isEmpty else { throw invalid }
            var label = raw
            var timeoutMs = 1500
            if let lastSpace = raw.lastIndex(where: \.isWhitespace) {
                let candidateTimeout = String(raw[raw.index(after: lastSpace)...]).trimmingCharacters(in: .whitespaces)
                let candidateLabel = String(raw[..<lastSpace]).trimmingCharacters(in: .whitespaces)
                if !candidateLabel.isEmpty,
                   candidateTimeout.allSatisfy({ $0.isASCII && $0.isNumber }),
                   let parsed = Int(candidateTimeout), parsed >= 50 {
                    label = candidateLabel
                    timeoutMs = min(5000, max(200, parsed))
                }
            }
            label = stripOuterQuotes(label)
            guard !label.isEmpty else { throw invalid }
            return .waitFor(label: label, timeoutMs: timeoutMs)
        default: throw invalid
        }
    }

    private static func stripOuterQuotes(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2, let first = trimmed.first, let last = trimmed.last,
              (first == "\"" && last == "\"") || (first == "'" && last == "'") else {
            return trimmed
        }
        let inner = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        return inner.contains(first) ? trimmed : inner
    }

    /// Shared by the parser and the native opener, including direct calls that bypass parsing.
    static func validatedURL(_ string: String) -> URL? {
        guard let parts = URLComponents(string: string, encodingInvalidCharacters: false),
              let scheme = parts.scheme?.lowercased(), scheme == "https" || scheme == "http",
              parts.user == nil, parts.password == nil,
              let host = parts.encodedHost, !host.isEmpty, !host.contains("%"),
              let decoded = string.removingPercentEncoding,
              decoded.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
              let address = parts.string, let end = parts.rangeOfHost?.upperBound else { return nil }
        // An empty or overflowing port also parses as nil.
        if address[end...].hasPrefix(":") {
            guard let port = parts.port, (1...65535).contains(port) else { return nil }
        }
        if host.hasPrefix("[") {
            var ipv6 = in6_addr()
            guard inet_pton(AF_INET6, String(host.dropFirst().dropLast()), &ipv6) == 1 else { return nil }
        } else {
            let domain = host.hasSuffix(".") ? host.dropLast() : host[...]
            guard domain.utf8.count <= 253 else { return nil }
            for label in domain.split(separator: ".", omittingEmptySubsequences: false) {
                guard (1...63).contains(label.utf8.count), label.first != "-", label.last != "-",
                      label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
            }
        }
        return parts.url
    }
}
