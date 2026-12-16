import AppKit
import CoreServices
import Darwin
import Foundation

public enum ProAppBridge {
    /// Default macOS bindings, keyed by action. Values use NativeInputController's chord syntax.
    public static func knownShortcuts(for bundleID: String) -> [String: String] {
        switch applicationID(bundleID) {
        case "com.apple.safari", "com.google.chrome":
            return ["address bar": "CMD+L", "new tab": "CMD+T", "next tab": "CTRL+TAB",
                    "reopen closed tab": "CMD+SHIFT+T", "find": "CMD+F", "reload": "CMD+R",
                    "back": "CMD+[", "forward": "CMD+]"]
        case "com.apple.finder":
            return ["go to folder": "CMD+SHIFT+G", "new folder": "CMD+SHIFT+N", "open": "CMD+O",
                    "parent folder": "CMD+UP", "quick look": "SPACE", "get info": "CMD+I"]
        case "org.blenderfoundation.blender":
            return ["menu search": "F3", "add object": "SHIFT+A", "toggle edit mode": "TAB",
                    "move": "G", "rotate": "R", "scale": "S", "duplicate": "SHIFT+D"]
        case "com.adobe.photoshop":
            return ["new layer": "CMD+SHIFT+N", "free transform": "CMD+T", "fit on screen": "CMD+0",
                    "move tool": "V", "brush tool": "B", "crop tool": "C", "deselect": "CMD+D"]
        case "com.adobe.premierepro":
            return ["selection tool": "V", "razor tool": "C", "ripple edit tool": "B",
                    "play or pause": "SPACE", "mark in": "I", "mark out": "O", "import": "CMD+I"]
        case "com.blackmagic-design.davinciresolve":
            return ["selection mode": "A", "blade mode": "B", "play or pause": "SPACE",
                    "mark in": "I", "mark out": "O", "previous frame": "LEFT", "next frame": "RIGHT"]
        case "com.apple.iwork.keynote", "com.apple.keynote":
            return ["new slide": "CMD+SHIFT+N", "play presentation": "CMD+OPT+P",
                    "end presentation": "ESC", "fit slide": "CMD+OPT+0", "insert file": "CMD+SHIFT+V"]
        case "com.apple.iwork.pages", "com.apple.pages":
            return ["new document": "CMD+N", "insert page break": "CMD+RETURN", "find": "CMD+F",
                    "bold": "CMD+B", "italic": "CMD+I", "save": "CMD+S"]
        case "com.apple.iwork.numbers", "com.apple.numbers":
            return ["new spreadsheet": "CMD+N", "first sheet": "CMD+1", "start formula": "=",
                    "edit formula": "OPT+RETURN", "find": "CMD+F", "save": "CMD+S"]
        case "com.microsoft.excel":
            return ["new workbook": "CMD+N", "new sheet": "SHIFT+F11", "format cells": "CMD+1",
                    "edit cell": "F2", "find": "CMD+F", "save": "CMD+S"]
        case "com.apple.dt.xcode":
            return ["open quickly": "CMD+SHIFT+O", "find in workspace": "CMD+SHIFT+F",
                    "project navigator": "CMD+1", "build": "CMD+B", "run": "CMD+R", "test": "CMD+U"]
        case "com.microsoft.vscode", "com.microsoft.vscodeinsiders":
            return ["command palette": "CMD+SHIFT+P", "quick open": "CMD+P", "find in files": "CMD+SHIFT+F",
                    "go to line": "CTRL+G", "toggle terminal": "CTRL+`", "toggle sidebar": "CMD+B"]
        case "com.apple.terminal":
            return ["new tab": "CMD+T", "new window": "CMD+N", "find": "CMD+F",
                    "next tab": "CTRL+TAB", "previous tab": "CTRL+SHIFT+TAB"]
        case "com.apple.mail":
            return ["new message": "CMD+N", "reply": "CMD+R", "reply all": "CMD+SHIFT+R",
                    "forward": "CMD+SHIFT+F", "attach file": "CMD+SHIFT+A", "search": "CMD+OPT+F"]
        case "com.apple.textedit":
            return ["new document": "CMD+N", "open": "CMD+O", "save": "CMD+S", "find": "CMD+F",
                    "toggle plain text": "CMD+SHIFT+T", "show fonts": "CMD+T"]
        case "com.apple.calculator":
            return ["basic": "CMD+1", "scientific": "CMD+2", "programmer": "CMD+3",
                    "clear": "ESC", "clear all": "OPT+ESC", "equals": "="]
        case "com.apple.freeform":
            return ["new board": "CMD+N", "zoom to fit": "CMD+0", "zoom in": "CMD+=",
                    "zoom out": "CMD+-", "find": "CMD+F", "duplicate": "CMD+D"]
        case "com.apple.notes":
            return ["new note": "CMD+N", "new checklist": "CMD+SHIFT+L", "find": "CMD+F",
                    "find in all notes": "CMD+OPT+F", "title": "CMD+SHIFT+T",
                    "heading": "CMD+SHIFT+H", "body": "CMD+SHIFT+B"]
        default:
            return [:]
        }
    }

    public static func isCanvasHeavyApp(bundleID: String, appName: String) -> Bool {
        switch applicationID(bundleID) {
        case "org.blenderfoundation.blender", "com.adobe.photoshop", "com.adobe.illustrator",
             "com.figma.desktop", "com.adobe.premierepro", "com.blackmagic-design.davinciresolve",
             "com.apple.finalcut", "com.apple.finalcutpro", "com.adobe.aftereffects",
             "com.apple.logic10", "com.apple.logicpro", "com.unity3d.unityeditor",
             "com.epicgames.unrealeditor", "com.epicgames.ue4editor", "org.godotengine.godot",
             "com.apple.calculator", "com.apple.preview", "com.google.chrome", "com.apple.safari",
             "com.apple.freeform":
            return true
        default:
            break
        }

        var name = appName.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if name.hasSuffix(".app") { name.removeLast(4) }
        if name.hasPrefix("adobe ") { name.removeFirst(6) }
        if let space = name.lastIndex(of: " "),
           name[space...].dropFirst().allSatisfy({ $0.isNumber || $0 == "." }) {
            name.removeSubrange(space...)
        }
        switch name {
        case "blender", "photoshop", "illustrator", "figma", "premiere", "premiere pro",
             "davinci resolve", "davinci resolve studio", "final cut", "final cut pro",
             "after effects", "logic pro", "logic pro x", "unity", "unity editor", "unreal",
             "unreal engine", "unrealeditor", "unreal editor", "godot", "godot engine",
             "calculator", "preview", "chrome", "google chrome", "safari", "freeform":
            return true
        default:
            return false
        }
    }

    private static func applicationID(_ bundleID: String) -> String {
        var id = bundleID.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        // Some Adobe releases append their version to the bundle identifier.
        if id.hasPrefix("com.adobe.") {
            while let dot = id.lastIndex(of: "."), Int(id[id.index(after: dot)...]) != nil {
                id.removeSubrange(dot...)
            }
        }
        switch id {
        case "com.apple.safaritechnologypreview":
            return "com.apple.safari"
        case "com.google.chrome.beta", "com.google.chrome.dev", "com.google.chrome.canary":
            return "com.google.chrome"
        case "com.blackmagic-design.davinciresolvelite", "com.blackmagic-design.davinciresolvestudio":
            return "com.blackmagic-design.davinciresolve"
        default:
            return id
        }
    }

    /// One URL per tab, in window order. Runs via `/usr/bin/osascript` off `@MainActor`
    /// with a hard 3-second timeout and never launches Safari.
    public static func safariTabs() -> [String] {
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").isEmpty else {
            return []
        }
        let script = """
            tell application id "com.apple.Safari"
                set addresses to {}
                repeat with browserWindow in windows
                    try
                        repeat with t in tabs of browserWindow
                            try
                                set u to URL of t
                                if u is not missing value and u is not "" then
                                    set end of addresses to u
                                end if
                            end try
                        end repeat
                    end try
                end repeat
                set AppleScript's text item delimiters to linefeed
                return addresses as text
            end tell
            """
        guard let output = runOsascript(script, timeoutSeconds: 3.0) else { return [] }
        return output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Run an AppleScript via `/usr/bin/osascript` off the main actor with a hard timeout.
    package static func runOsascript(_ script: String, arguments: [String] = [],
                                     timeoutSeconds: Double = 3.0) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script] + arguments
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let reader = pipe.fileHandleForReading
        defer { try? reader.close() }
        let fd = reader.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return nil }
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        let deadline = DispatchTime.now() + timeoutSeconds
        do { try process.run() } catch { return nil }
        let pid = process.processIdentifier
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while true {
            let now = DispatchTime.now()
            if now >= deadline {
                if process.isRunning { kill(pid, SIGKILL) }
                return nil
            }
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                let remaining = max(0, 65_536 - data.count)
                if remaining > 0 { data.append(contentsOf: buffer.prefix(min(count, remaining))) }
            } else if count == 0 {
                if done.wait(timeout: deadline) == .success { break }
            } else if errno == EAGAIN {
                let remMs = (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000
                _ = poll(&pfd, 1, Int32(min(remMs, 20)))
            } else if errno != EINTR {
                if process.isRunning { kill(pid, SIGKILL) }
                return nil
            }
        }
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Validate the entire batch before creating any tabs. Existing tabs are never reused.
    @MainActor
    public static func safariOpenURLs(_ urls: [String]) throws {
        guard !urls.isEmpty else { return }
        let addresses = try urls.map { text in
            guard text.rangeOfCharacter(from: .controlCharacters) == nil,
                  let parts = URLComponents(string: text),
                  let scheme = parts.scheme?.lowercased(), scheme == "https" || scheme == "http",
                  let host = parts.host, !host.isEmpty, host.rangeOfCharacter(from: .controlCharacters) == nil,
                  parts.user == nil, parts.password == nil,
                  let url = parts.url else { throw BridgeError.invalidURL }
            if let port = parts.port, !(1...65535).contains(port) { throw BridgeError.invalidURL }
            return url.absoluteString
        }
        _ = try run("""
            on run addresses
                with timeout of 10 seconds
                    tell application id "com.apple.Safari"
                        activate
                        repeat with addressItem in addresses
                            set targetURL to contents of addressItem
                            if (count of windows) is 0 then
                                make new document with properties {URL:targetURL}
                            else
                                tell front window to make new tab at end of tabs with properties {URL:targetURL}
                            end if
                        end repeat
                    end tell
                end timeout
                return {}
            end run
            """, arguments: addresses)
    }

    /// Returns POSIX paths. A native list keeps commas and newlines in file names intact.
    @MainActor
    public static func finderSelectedPaths() -> [String] {
        (try? run("""
            if application id "com.apple.finder" is not running then return {}
            with timeout of 5 seconds
                tell application id "com.apple.finder"
                    set paths to {}
                    repeat with selectedItem in (get selection)
                        try
                            set end of paths to POSIX path of (selectedItem as alias)
                        end try
                    end repeat
                    return paths
                end tell
            end timeout
            """)) ?? []
    }

    /// The script is always a literal. User data travels only in the run event's argument list.
    @MainActor
    private static func run(_ source: StaticString, arguments: [String] = []) throws -> [String] {
        guard let script = NSAppleScript(source: source.description) else { throw BridgeError.automation(nil) }
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass),
                                           eventID: AEEventID(kAEOpenApplication), targetDescriptor: nil,
                                           returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        let list = NSAppleEventDescriptor.list()
        for argument in arguments { list.insert(NSAppleEventDescriptor(string: argument), at: 0) }
        event.setParam(list, forKeyword: AEKeyword(keyDirectObject))
        var error: NSDictionary?
        let result = script.executeAppleEvent(event, error: &error)
        if let error { throw BridgeError.automation(error[NSAppleScript.errorNumber] as? Int) }
        return (0..<result.numberOfItems).compactMap { result.atIndex($0 + 1)?.stringValue }
    }

    private enum BridgeError: LocalizedError {
        case invalidURL
        case automation(Int?)

        var errorDescription: String? {
            switch self {
            case .invalidURL: return "Safari requires a valid HTTP or HTTPS URL without embedded credentials."
            case .automation(-1743): return "Check Safari access in System Settings → Privacy & Security → Automation."
            case .automation(let code?): return "AppleScript failed with error \(code)."
            case .automation(nil): return "AppleScript could not run."
            }
        }
    }
}
