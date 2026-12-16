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

    public static let hybridVerbs: Set<String> = [
        "MENU", "ZOOM", "FOCUS_WINDOW", "OPEN_URL", "LIST_TABS", "READ_CLIPBOARD",
        "SET_CLIPBOARD", "READ_TOOL", "RUN_CMD", "REMEMBER", "FORGET", "CHECKLIST"
    ]

    static let readKinds: Set<String> = [
        "ls", "read_file", "git_status", "git_diff", "finder_selection", "mdfind"
    ]

    public var isMutating: Bool {
        switch self {
        case .runCmd, .setClipboard, .menu, .openURL: true
        case .zoom, .focusWindow, .listTabs, .readClipboard, .readTool, .remember, .forget, .checklist: false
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
        }
    }

    private struct InvalidArguments: LocalizedError {
        let verb: String
        var errorDescription: String? { "Invalid arguments for \(verb)." }
    }

    /// Unknown verbs belong to the surrounding protocol. Once a verb matches,
    /// reject malformed input without echoing its potentially sensitive payload.
    public static func parse(_ line: String) throws -> HybridCommand? {
        let fields = line.split(maxSplits: 5, whereSeparator: \.isWhitespace)
        guard let first = fields.first, hybridVerbs.contains(String(first)) else { return nil }
        let invalid = InvalidArguments(verb: String(first))
        guard line.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { throw invalid }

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
        case "FORGET" where fields.count == 2: return .forget(key: String(fields[1]))
        case "CHECKLIST" where fields.count >= 3:
            let op = String(fields[1]).lowercased()
            let id = String(fields[2])
            if op == "done", fields.count == 3 { return .checklist(op: op, id: id, text: nil) }
            if op == "active" {
                let note = fields.count >= 4 ? tail(3) : nil
                return .checklist(op: op, id: id, text: (note?.isEmpty ?? true) ? nil : note)
            }
            guard (op == "add" || op == "fail" || op == "revise"), fields.count >= 4 else { throw invalid }
            return .checklist(op: op, id: id, text: tail(3))
        default: throw invalid
        }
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
