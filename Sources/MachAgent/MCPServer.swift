import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import MachCore
import MachShared
import Metal
import Synchronization

// MARK: - CLI Entry Point

package func runMCP(_ options: ArraySlice<String>) async throws {
    var args = options
    while let opt = args.popFirst() {
        switch opt {
        case "--print-config":
            let target = args.first.map { $0.hasPrefix("--") ? "all" : (args.popFirst() ?? "all") } ?? "all"
            let snippet = try MCPConfigPrinter.render(target: target)
            FileHandle.standardOutput.write(Data((snippet + "\n").utf8))
            return
        case "--help", "-h":
            let help = """
            mach-agent mcp [--print-config [claude|codex|cursor|gemini|all]]

            Runs a native Swift Model Context Protocol (MCP) JSON-RPC 2.0 server over
            line-delimited stdio. All diagnostic output goes strictly to stderr.
            """
            FileHandle.standardError.write(Data((help + "\n").utf8))
            return
        default:
            throw AgentError("Unknown mcp option \(opt). Use --print-config [claude|codex|cursor|all].")
        }
    }

    let handler = MCPProtocolHandler()
    await runMCPStdioLoop(handler: handler)
}

// MARK: - Config Snippet Printer

package enum MCPConfigPrinter {
    package static let defaultAppBinaryPath = "/Applications/Slipstream.app/Contents/MacOS/Slipstream"

    package static func resolvedBinaryPath(fileManager: FileManager = .default) -> String {
        if fileManager.isExecutableFile(atPath: defaultAppBinaryPath) {
            return defaultAppBinaryPath
        }
        if let execPath = Bundle.main.executableURL?.resolvingSymlinksInPath().path,
           !execPath.isEmpty, fileManager.isExecutableFile(atPath: execPath) {
            return execPath
        }
        if let arg0 = CommandLine.arguments.first, !arg0.isEmpty {
            return URL(fileURLWithPath: arg0).standardizedFileURL.path
        }
        return defaultAppBinaryPath
    }

    package static func render(target: String, binaryPath: String? = nil) throws -> String {
        let bin = binaryPath ?? resolvedBinaryPath()
        let normalized = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        func jsonSnippet() throws -> String {
            let obj: [String: Any] = [
                "mcpServers": [
                    "slipstream": [
                        "command": bin,
                        "args": ["mcp"]
                    ]
                ]
            ]
            let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            return String(decoding: data, as: UTF8.self)
        }

        func tomlSnippet() -> String {
            let escaped = bin.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return """
            [mcp_servers.slipstream]
            command = "\(escaped)"
            args = ["mcp"]
            """
        }

        switch normalized {
        case "claude", "cursor", "gemini":
            return try jsonSnippet()
        case "codex":
            return tomlSnippet()
        case "all", "":
            let json = try jsonSnippet()
            let toml = tomlSnippet()
            return """
            # Claude Code (~/.claude.json or .mcp.json)
            \(json)

            # Cursor (~/.cursor/mcp.json)
            \(json)

            # Gemini CLI (~/.gemini/settings.json)
            \(json)

            # OpenAI Codex CLI (~/.codex/config.toml)
            \(toml)
            """
        default:
            throw AgentError("Unknown --print-config target '\(target)'. Expected claude, codex, cursor, gemini, or all.")
        }
    }
}

// MARK: - Stdio Transport (Strictly Clean stdout, Same-Pipe Preemption)

private func writeStderr(_ message: String) {
    FileHandle.standardError.write(Data(("slipstream-mcp: " + message + "\n").utf8))
}

private func runMCPStdioLoop(handler: MCPProtocolHandler) async {
    let stdoutLock = Mutex(())
    let writeLine: @Sendable (Data) -> Void = { payload in
        var line = payload
        line.append(0x0A) // LF
        stdoutLock.withLock { _ in
            FileHandle.standardOutput.write(line)
        }
    }

    // Read stdin on a dedicated blocking thread so we never starve the Swift
    // cooperative pool and can dispatch `desktop_stop` immediately even while
    // another tool call is in flight on the same pipe.
    let (lines, continuation) = AsyncStream<Data>.makeStream()
    let reader = Thread {
        var buffer = Data()
        let stdin = FileHandle.standardInput
        while true {
            let chunk = stdin.availableData
            if chunk.isEmpty {
                if !buffer.isEmpty {
                    continuation.yield(buffer)
                    buffer.removeAll()
                }
                break
            }
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                var line = buffer[..<nl]
                if line.last == 0x0D { line = line.dropLast() }
                if !line.isEmpty {
                    continuation.yield(Data(line))
                }
                buffer.removeSubrange(...nl)
            }
        }
        continuation.finish()
    }
    reader.name = "Slipstream.MCP.stdin"
    reader.qualityOfService = .userInteractive
    reader.start()

    let inflight = Mutex<[UUID: Task<Void, Never>]>([:])

    for await line in lines {
        // Fast-path preemption check: if this line is `desktop_stop`, execute it
        // immediately on the current task without waiting for any other tool.
        if MCPProtocolHandler.isImmediateStopRequest(line) {
            let pending = inflight.withLock { dict -> [Task<Void, Never>] in
                let list = Array(dict.values)
                dict.removeAll()
                return list
            }
            for task in pending { task.cancel() }
            if let reply = await handler.handle(line) {
                writeLine(reply)
            }
            continue
        }

        let taskID = UUID()
        let task = Task {
            defer { _ = inflight.withLock { $0.removeValue(forKey: taskID) } }
            if let reply = await handler.handle(line) {
                writeLine(reply)
            }
        }
        inflight.withLock { $0[taskID] = task }
    }

    let remaining = inflight.withLock { Array($0.values) }
    for task in remaining { await task.value }
    await handler.shutdown()
}

// MARK: - Shared Types & Timing Receipts

package struct MCPTimingReceipt: Codable, Sendable, Equatable {
    package let capture_ms: Double
    package let ground_ms: Double
    package let dispatch_ms: Double
    package let total_ms: Double

    package init(captureMs: Double = 0, groundMs: Double = 0, dispatchMs: Double = 0, totalMs: Double) {
        func r(_ v: Double) -> Double { (max(0, v) * 100).rounded() / 100 }
        self.capture_ms = r(captureMs)
        self.ground_ms = r(groundMs)
        self.dispatch_ms = r(dispatchMs)
        self.total_ms = r(totalMs)
    }
}

package struct MCPRect: Codable, Sendable, Equatable {
    package let x: Double
    package let y: Double
    package let width: Double
    package let height: Double

    package init(_ rect: CGRect) {
        x = (Double(rect.origin.x) * 10).rounded() / 10
        y = (Double(rect.origin.y) * 10).rounded() / 10
        width = (Double(rect.size.width) * 10).rounded() / 10
        height = (Double(rect.size.height) * 10).rounded() / 10
    }

    package var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

package struct MCPObservedControl: Codable, Sendable, Equatable {
    package let label: String
    package let role: String
    package let frame: MCPRect
    package let center_x: Double
    package let center_y: Double

    package init(label: String, role: String, frame: CGRect) {
        self.label = label
        self.role = role
        self.frame = MCPRect(frame)
        self.center_x = (Double(frame.midX) * 10).rounded() / 10
        self.center_y = (Double(frame.midY) * 10).rounded() / 10
    }
}

package struct MCPObservationSnapshot: Sendable, Equatable {
    package let context: DesktopContext
    package let controls: [MCPObservedControl]
    package let ocrLines: [String]
    package let secureFocus: Bool
    package let captureMs: Double
    package let groundMs: Double

    package init(context: DesktopContext, controls: [MCPObservedControl], ocrLines: [String] = [],
                 secureFocus: Bool = false, captureMs: Double = 0, groundMs: Double = 0) {
        self.context = context
        self.controls = controls
        self.ocrLines = ocrLines
        self.secureFocus = secureFocus
        self.captureMs = captureMs
        self.groundMs = groundMs
    }
}

package struct MCPWindowInfo: Codable, Sendable, Equatable {
    package let window_id: UInt32
    package let title: String
    package let frame: MCPRect
    package let layer: Int
}

package struct MCPAppInfo: Codable, Sendable, Equatable {
    package let name: String
    package let bundle_id: String
    package let pid: Int32
    package let active: Bool
    package let windows: [MCPWindowInfo]
}

package struct MCPClickExecutionResult: Sendable, Equatable {
    package let dispatched: Bool
    package let method: String
    package let point: CGPoint
    package let resolvedLabel: String?
    package let groundMs: Double
    package let dispatchMs: Double
}

package struct MCPTypeExecutionResult: Sendable, Equatable {
    package let charactersTyped: Int
    package let pressedEnter: Bool
    package let dispatchMs: Double
}

package struct MCPAnnotateRequest: Sendable, Equatable {
    package let kind: String
    package let id: String
    package let text: String?
    package let x: Double
    package let y: Double
    package let width: Double
    package let height: Double
    package let toX: Double
    package let toY: Double
    package let color: String
    package let durationSec: Double?
}

package struct MCPObservationTokenRecord: Sendable {
    package let token: String
    package let context: DesktopContext
    package let controls: [MCPObservedControl]
    package let createdNs: UInt64
    package let epoch: UInt64
}

// MARK: - Safety Policy (Destructive Target Guard)

package enum MCPSafetyPolicy {
    /// Word-level destructive verbs and multi-word phrases. MCP clients may NEVER
    /// self-approve actions matching these; local user approval is mandatory.
    private static let destructiveWords: Set<String> = [
        "delete", "erase", "destroy", "wipe", "format", "trash", "remove", "uninstall",
        "send", "purchase", "buy", "pay", "checkout", "transfer", "wire", "charge",
        "quit", "shutdown", "restart", "reboot", "logout", "signout",
        "revoke", "publish", "permanently", "terminate", "kill", "purge", "nuke"
    ]

    private static let destructivePhrases: [String] = [
        "empty trash", "move to trash", "shut down", "log out", "sign out",
        "place order", "submit order", "confirm payment", "confirm purchase",
        "reset all", "factory reset", "delete account", "close account",
        "clear all", "drop table", "force quit"
    ]

    /// Returns the matched destructive keyword/phrase if the target text appears
    /// destructive, or `nil` for benign UI targets.
    package static func destructiveMatch(for text: String) -> String? {
        let normalized = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .lowercased()
        guard !normalized.isEmpty else { return nil }
        let words = normalized
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
        let joined = words.joined(separator: " ")

        for phrase in destructivePhrases {
            if joined.contains(phrase) { return phrase }
        }
        for word in words {
            if destructiveWords.contains(word) { return word }
        }
        return nil
    }

    private static let secureFieldHints: [String] = [
        "password", "passcode", "secret", "pin code", "cvv", "cvc",
        "security code", "ssn", "social security", "api key", "private key",
        "one-time code", "verification code", "2fa", "totp"
    ]

    package static func looksLikeSensitiveField(_ label: String) -> Bool {
        let lower = label.lowercased()
        return secureFieldHints.contains(where: { lower.contains($0) })
    }
}

// MARK: - Backend Protocol (Enables Pure Offline Unit Testing)

package protocol MCPBackend: Sendable {
    func observe(includeOCR: Bool, maxElements: Int) async throws -> MCPObservationSnapshot
    func currentFrontmost() throws -> DesktopContext
    func isFocusedElementSecure(in context: DesktopContext) -> Bool
    func click(token: MCPObservationTokenRecord, label: String?, point: CGPoint?,
               backgroundAX: Bool, doubleClick: Bool, rightClick: Bool,
               fence: InputFence, lease: InputLease) async throws -> MCPClickExecutionResult
    func typeText(token: MCPObservationTokenRecord, text: String, pressEnter: Bool,
                  fence: InputFence, lease: InputLease) async throws -> MCPTypeExecutionResult
    func annotate(_ request: MCPAnnotateRequest) async throws
    func listApps(includeBackground: Bool) -> [MCPAppInfo]
    func cancelInFlight() async
    func shutdown() async
}

// MARK: - Live macOS Backend

package final class LiveMCPBackend: MCPBackend, @unchecked Sendable {
    private let controllerBox = Mutex<NativeInputController?>(nil)
    private let overlayHolder = OverlayHolder()

    private final class OverlayHolder: @unchecked Sendable {
        @MainActor private var engine: SlipstreamOverlayEngine?
        @MainActor private var dismissTasks: [String: Task<Void, Never>] = [:]

        init() {}

        @MainActor
        func apply(_ req: MCPAnnotateRequest) {
            if req.kind == "clear" {
                dismissTasks.values.forEach { $0.cancel() }
                dismissTasks.removeAll()
                engine?.clearAnnotations()
                return
            }
            if engine == nil {
                _ = NSApplication.shared.setActivationPolicy(.accessory)
                engine = SlipstreamOverlayEngine(hoverDismissal: true)
            }
            guard let engine else { return }
            let color = Self.nsColor(named: req.color)
            switch req.kind {
            case "highlight":
                let rect = CGRect(x: req.x, y: req.y, width: max(8, req.width), height: max(8, req.height))
                engine.highlightRegion(id: req.id, rect: rect, colorName: req.color, label: req.text)
            case "arrow":
                engine.drawArrow(id: req.id, from: CGPoint(x: req.x, y: req.y),
                                 to: CGPoint(x: req.toX, y: req.toY), color: color)
            default:
                let text = req.text?.isEmpty == false ? req.text! : "Annotation"
                engine.displayCard(id: req.id, text: text, at: CGPoint(x: req.x, y: req.y), color: color)
            }
            dismissTasks.removeValue(forKey: req.id)?.cancel()
            if let duration = req.durationSec, duration.isFinite, duration > 0 {
                let id = req.id
                dismissTasks[id] = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(min(duration, 120)))
                    guard !Task.isCancelled else { return }
                    self?.engine?.removeAnnotation(id: id)
                    self?.dismissTasks.removeValue(forKey: id)
                }
            }
        }

        @MainActor
        func shutdown() {
            dismissTasks.values.forEach { $0.cancel() }
            dismissTasks.removeAll()
            engine?.close()
            engine = nil
        }

        @MainActor
        private static func nsColor(named name: String) -> NSColor {
            switch name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "green": return SlipstreamOverlayEngine.green
            case "blue": return .systemBlue
            case "cyan": return .systemCyan
            case "yellow": return .systemYellow
            case "red": return .systemRed
            case "orange": return .systemOrange
            case "purple": return .systemPurple
            case "pink": return .systemPink
            default: return .white
            }
        }
    }

    package init() {}

    private func ensureInputController() throws -> NativeInputController {
        try controllerBox.withLock { existing in
            if let existing, !existing.aborted {
                return existing
            }
            existing?.stopMonitoring()
            let controller = NativeInputController(minReclickMs: 25, movementThreshold: 4, mouseMoveTakeoverPx: 18)
            try controller.startMonitoring()
            existing = controller
            return controller
        }
    }

    package func observe(includeOCR: Bool, maxElements: Int) async throws -> MCPObservationSnapshot {
        let captureStart = MachClock.nowNanos()
        let context: DesktopContext
        do {
            context = try DesktopStateEngine.frontmost()
        } catch DesktopStateEngine.Failure.noWindow {
            guard let app = NSWorkspace.shared.frontmostApplication else {
                throw DesktopStateEngine.Failure.noWindow
            }
            context = DesktopContext(
                appPID: app.processIdentifier,
                windowID: kCGNullWindowID,
                frame: CGDisplayBounds(CGMainDisplayID()),
                title: "",
                appName: app.localizedName ?? "",
                appBundleId: app.bundleIdentifier ?? ""
            )
        }

        let secureFocus = isFocusedElementSecure(in: context)

        var controls: [MCPObservedControl] = []
        if AXIsProcessTrusted() {
            let axTargets = (try? DesktopStateEngine.accessibilityTargets(in: context, budgetMs: 250)) ?? []
            controls = axTargets.prefix(maxElements).map { target in
                MCPObservedControl(label: target.text, role: target.role, frame: target.frame)
            }
        }
        let captureMs = MachClock.elapsedMs(since: captureStart)

        var ocrLines: [String] = []
        var groundMs = 0.0
        if includeOCR && CGPreflightScreenCaptureAccess() && context.windowID != kCGNullWindowID {
            let ocrStart = MachClock.nowNanos()
            if let device = MTLCreateSystemDefaultDevice(),
               let capture = try? ScreenCapturePipeline(device: device) {
                do {
                    try await capture.start(windowID: context.windowID, fps: 30)
                    let frame: CapturedFrame? = try await withCheckedThrowingContinuation { cont in
                        DispatchQueue.global(qos: .userInteractive).async {
                            cont.resume(with: Result { try capture.nextFrame(timeoutMs: 1_200) })
                        }
                    }
                    await capture.stop()
                    if let frame {
                        let words = try DesktopStateEngine.recognizeText(
                            frame.pixelBuffer, in: context, level: .fast, screenRect: frame.screenRect
                        )
                        ocrLines = words.prefix(80).map(\.text)
                    }
                } catch {
                    await capture.stop()
                    writeStderr("OCR capture skipped: \(error.localizedDescription)")
                }
            }
            groundMs = MachClock.elapsedMs(since: ocrStart)
        }

        return MCPObservationSnapshot(
            context: context,
            controls: controls,
            ocrLines: ocrLines,
            secureFocus: secureFocus,
            captureMs: captureMs,
            groundMs: groundMs
        )
    }

    package func currentFrontmost() throws -> DesktopContext {
        try DesktopStateEngine.frontmost()
    }

    package func isFocusedElementSecure(in context: DesktopContext) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let systemWide = AXUIElementCreateSystemWide()
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &ref)
        let element: AXUIElement?
        if status == .success, let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() {
            element = (ref as! AXUIElement)
        } else {
            let app = AXUIElementCreateApplication(context.appPID)
            var appFocus: CFTypeRef?
            if AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &appFocus) == .success,
               let appFocus, CFGetTypeID(appFocus) == AXUIElementGetTypeID() {
                element = (appFocus as! AXUIElement)
            } else {
                element = nil
            }
        }
        guard let element else { return false }
        return Self.isAXElementSecure(element)
    }

    private static func isAXElementSecure(_ element: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(element, 0.1)
        let keys: [CFString] = [
            kAXRoleAttribute as CFString,
            kAXSubroleAttribute as CFString,
            "AXProtectedContent" as CFString,
            kAXTitleAttribute as CFString,
            kAXDescriptionAttribute as CFString,
            kAXPlaceholderValueAttribute as CFString
        ]
        var result: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &result) == .success,
              let values = result as? [AnyObject], values.count == keys.count else {
            return false
        }
        let role = values[0] as? String ?? ""
        let subrole = values[1] as? String ?? ""
        let protected = values[2] as? Bool ?? false
        if protected || role == kAXSecureTextFieldSubrole || subrole == kAXSecureTextFieldSubrole {
            return true
        }
        for idx in 3...5 {
            if let text = values[idx] as? String, MCPSafetyPolicy.looksLikeSensitiveField(text) {
                return true
            }
        }
        return false
    }

    package func click(token: MCPObservationTokenRecord, label: String?, point: CGPoint?,
                       backgroundAX: Bool, doubleClick: Bool, rightClick: Bool,
                       fence: InputFence, lease: InputLease) async throws -> MCPClickExecutionResult {
        let groundStart = MachClock.nowNanos()
        var resolvedPoint = point
        var resolvedLabel = label

        if let label, !label.isEmpty {
            if let matched = Self.matchControl(label: label, in: token.controls) {
                resolvedPoint = CGPoint(x: matched.center_x, y: matched.center_y)
                resolvedLabel = matched.label.isEmpty ? label : matched.label
            } else if AXIsProcessTrusted() {
                let liveTargets = (try? DesktopStateEngine.accessibilityTargets(in: token.context, budgetMs: 250)) ?? []
                if let liveMatch = DesktopStateEngine.match(label, among: liveTargets) {
                    resolvedPoint = liveMatch.activationPoint
                    resolvedLabel = liveMatch.text.isEmpty ? label : liveMatch.text
                }
            }
        }
        let groundMs = MachClock.elapsedMs(since: groundStart)

        let dispatchStart = MachClock.nowNanos()
        if backgroundAX {
            guard AXIsProcessTrusted() else {
                throw AgentError("Accessibility permission is required for background_ax clicks.")
            }
            guard let element = Self.findLiveAXElement(pid: token.context.appPID, label: resolvedLabel, point: resolvedPoint) else {
                throw AgentError("Could not resolve a live Accessibility control in \(token.context.appName) for background_ax press.")
            }
            guard !Self.isAXElementSecure(element) else {
                throw InputGuardBlocked(reason: "Refused to activate a protected or secure control.")
            }
            try fence.acceptNative(lease)
            let err = AXUIElementPerformAction(element, kAXPressAction as CFString)
            guard err == .success else {
                throw AgentError("Background AX press failed with AXError \(err.rawValue).")
            }
            let dispatchMs = MachClock.elapsedMs(since: dispatchStart)
            return MCPClickExecutionResult(
                dispatched: true,
                method: "background_ax",
                point: resolvedPoint ?? CGPoint(x: token.context.frame.midX, y: token.context.frame.midY),
                resolvedLabel: resolvedLabel,
                groundMs: groundMs,
                dispatchMs: dispatchMs
            )
        }

        guard let targetPoint = resolvedPoint else {
            throw AgentError("No target coordinates could be resolved. Supply (x, y) or a visible control label.")
        }
        guard fence.valid(lease) else { throw InputRevoked() }

        let controller = try ensureInputController()
        let controllerLease = controller.lease()
        let windowID: CGWindowID? = token.context.windowID == kCGNullWindowID ? nil : token.context.windowID

        let dispatched: Bool
        let method: String
        if doubleClick {
            guard let wid = windowID else {
                throw AgentError("double_click requires a bound window ID.")
            }
            dispatched = try controller.withLease(controllerLease) {
                try controller.doubleClick(at: targetPoint, expectedPID: token.context.appPID,
                                           expectedWindowID: wid, expectedWindowFrame: token.context.frame)
            }
            method = "double_click"
        } else if rightClick {
            guard let wid = windowID else {
                throw AgentError("right_click requires a bound window ID.")
            }
            dispatched = try controller.withLease(controllerLease) {
                try controller.rightClick(at: targetPoint, expectedPID: token.context.appPID,
                                          expectedWindowID: wid, expectedWindowFrame: token.context.frame)
            }
            method = "right_click"
        } else {
            dispatched = try controller.withLease(controllerLease) {
                try controller.click(at: targetPoint, newCommand: true, expectedPID: token.context.appPID,
                                     expectedWindowID: windowID, expectedWindowFrame: token.context.frame,
                                     targetLabel: resolvedLabel)
            }
            method = "native_click"
        }
        let dispatchMs = MachClock.elapsedMs(since: dispatchStart)
        return MCPClickExecutionResult(
            dispatched: dispatched,
            method: method,
            point: targetPoint,
            resolvedLabel: resolvedLabel,
            groundMs: groundMs,
            dispatchMs: dispatchMs
        )
    }

    package func typeText(token: MCPObservationTokenRecord, text: String, pressEnter: Bool,
                          fence: InputFence, lease: InputLease) async throws -> MCPTypeExecutionResult {
        let dispatchStart = MachClock.nowNanos()
        guard fence.valid(lease) else { throw InputRevoked() }
        let controller = try ensureInputController()
        let controllerLease = controller.lease()
        let windowID: CGWindowID? = token.context.windowID == kCGNullWindowID ? nil : token.context.windowID
        try controller.withLease(controllerLease) {
            try controller.typeText(text, expectedPID: token.context.appPID, expectedWindowID: windowID)
            if pressEnter {
                try controller.shortcut("RETURN", expectedPID: token.context.appPID, expectedWindowID: windowID)
            }
        }
        let dispatchMs = MachClock.elapsedMs(since: dispatchStart)
        return MCPTypeExecutionResult(charactersTyped: text.count, pressedEnter: pressEnter, dispatchMs: dispatchMs)
    }

    package func annotate(_ request: MCPAnnotateRequest) async throws {
        await MainActor.run {
            overlayHolder.apply(request)
        }
    }

    package func listApps(includeBackground: Bool) -> [MCPAppInfo] {
        let rawWindows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [NSDictionary] ?? []
        var windowsByPID: [pid_t: [MCPWindowInfo]] = [:]
        for row in rawWindows {
            guard let pid = row[kCGWindowOwnerPID] as? pid_t,
                  let layer = row[kCGWindowLayer] as? Int, layer >= 0,
                  let wid = row[kCGWindowNumber] as? CGWindowID,
                  let dict = row[kCGWindowBounds] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict),
                  !rect.isEmpty else { continue }
            let title = row[kCGWindowName] as? String ?? ""
            windowsByPID[pid, default: []].append(
                MCPWindowInfo(window_id: wid, title: title, frame: MCPRect(rect), layer: layer)
            )
        }

        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return NSWorkspace.shared.runningApplications.compactMap { app -> MCPAppInfo? in
            if !includeBackground && app.activationPolicy != .regular { return nil }
            let pid = app.processIdentifier
            return MCPAppInfo(
                name: app.localizedName ?? "",
                bundle_id: app.bundleIdentifier ?? "",
                pid: pid,
                active: pid == frontPID,
                windows: windowsByPID[pid] ?? []
            )
        }
    }

    package func cancelInFlight() async {
        controllerBox.withLock { existing in
            existing?.abort()
            existing?.stopMonitoring()
            existing = nil
        }
    }

    package func shutdown() async {
        await cancelInFlight()
        await MainActor.run {
            overlayHolder.shutdown()
        }
    }

    // MARK: - Live AX Lookup Helpers

    private static func matchControl(label: String, in controls: [MCPObservedControl]) -> MCPObservedControl? {
        func canonical(_ s: String) -> String {
            s.trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
        }
        let needle = canonical(label)
        guard !needle.isEmpty else { return nil }
        if let exact = controls.first(where: { canonical($0.label) == needle }) {
            return exact
        }
        return controls.first(where: { canonical($0.label).contains(needle) })
    }

    private static func findLiveAXElement(pid: pid_t, label: String?, point: CGPoint?) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        if let point {
            var hit: AXUIElement?
            if AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success, let hit {
                if let resolved = ascendToActionable(hit) {
                    return resolved
                }
                return hit
            }
        }
        guard let label, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let needle = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // Walk app's windows (supports background apps without raising/stealing focus).
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else { return nil }

        let keys: [CFString] = [
            kAXTitleAttribute as CFString,
            kAXDescriptionAttribute as CFString,
            kAXPlaceholderValueAttribute as CFString,
            kAXChildrenAttribute as CFString
        ]
        var queue = windows
        var idx = 0
        let start = MachClock.nowNanos()
        while idx < queue.count, idx < 1500, MachClock.elapsedMs(since: start) < 250 {
            let node = queue[idx]
            idx += 1
            AXUIElementSetMessagingTimeout(node, 0.08)
            var valuesRef: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(node, keys as CFArray, [], &valuesRef) == .success,
                  let values = valuesRef as? [AnyObject], values.count == keys.count else { continue }
            for i in 0...2 {
                if let text = (values[i] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                   !text.isEmpty, text == needle || text.contains(needle) {
                    return node
                }
            }
            if let children = values[3] as? [AXUIElement], queue.count < 1500 {
                queue.append(contentsOf: children.prefix(1500 - queue.count))
            }
        }
        return nil
    }

    private static func ascendToActionable(_ start: AXUIElement) -> AXUIElement? {
        var current: AXUIElement? = start
        for _ in 0..<5 {
            guard let node = current else { return nil }
            var actionsRef: CFArray?
            if AXUIElementCopyActionNames(node, &actionsRef) == .success,
               let actions = actionsRef as? [String], actions.contains(kAXPressAction) {
                return node
            }
            var parentRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(node, kAXParentAttribute as CFString, &parentRef) == .success,
               let parentRef, CFGetTypeID(parentRef) == AXUIElementGetTypeID() {
                current = (parentRef as! AXUIElement)
            } else {
                break
            }
        }
        return nil
    }
}

// MARK: - Pure Testable JSON-RPC 2.0 MCP Protocol Handler

package final class MCPProtocolHandler: Sendable {
    package static let protocolVersion = "2024-11-05"
    package static let supportedProtocolVersions: Set<String> = ["2024-11-05", "2025-03-26", "2025-06-18"]
    package static let observationTokenTTLSeconds: Double = 15.0

    private struct RuntimeState {
        var epoch: UInt64 = 1
        var fence: InputFence = InputFence(post: { _ in })
        var tokens: [String: MCPObservationTokenRecord] = [:]
        var activeTasks: [UUID: Task<Void, Never>] = [:]
    }

    private let backend: any MCPBackend
    private let clock: @Sendable () -> UInt64
    private let state = Mutex(RuntimeState())

    package init(backend: any MCPBackend = LiveMCPBackend(),
                 clock: @escaping @Sendable () -> UInt64 = { MachClock.nowNanos() }) {
        self.backend = backend
        self.clock = clock
    }

    package var currentEpoch: UInt64 {
        state.withLock { $0.epoch }
    }

    /// Detects whether an incoming JSON-RPC line is a `tools/call` for `desktop_stop`
    /// so the stdio loop can preempt in-flight work immediately on the same pipe.
    package static func isImmediateStopRequest(_ data: Data) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["method"] as? String == "tools/call",
              let params = obj["params"] as? [String: Any],
              params["name"] as? String == "desktop_stop" else {
            return false
        }
        return true
    }

    /// Test helper: inspect whether a token is currently valid.
    package func isTokenValid(_ token: String) -> Bool {
        let now = clock()
        return state.withLock { st in
            guard let record = st.tokens[token], record.epoch == st.epoch else { return false }
            let ageSec = Double(now &- record.createdNs) / 1_000_000_000.0
            return now >= record.createdNs && ageSec <= Self.observationTokenTTLSeconds
        }
    }

    /// Handles a single JSON-RPC 2.0 request frame and returns a serialized
    /// JSON-RPC 2.0 response frame (or `nil` for notifications).
    package func handle(_ requestData: Data) async -> Data? {
        guard let rawObject = try? JSONSerialization.jsonObject(with: requestData) else {
            return encodeJSONRPCError(id: NSNull(), code: -32700, message: "Parse error: invalid JSON.")
        }
        guard let request = rawObject as? [String: Any],
              request["jsonrpc"] as? String == "2.0",
              let method = request["method"] as? String, !method.isEmpty else {
            let id = (rawObject as? [String: Any])?["id"] ?? NSNull()
            return encodeJSONRPCError(id: id, code: -32600, message: "Invalid Request: expected JSON-RPC 2.0 object with method.")
        }

        let hasID = request.keys.contains("id")
        let id: Any = request["id"] ?? NSNull()

        // JSON-RPC 2.0 notifications carry no `id` and must never receive a response.
        if !hasID || method.hasPrefix("notifications/") {
            if !hasID { return nil }
        }

        let params = request["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            let requestedVersion = params["protocolVersion"] as? String
            let negotiated = requestedVersion.flatMap { Self.supportedProtocolVersions.contains($0) ? $0 : nil }
                ?? Self.protocolVersion
            let result: [String: Any] = [
                "protocolVersion": negotiated,
                "capabilities": [
                    "tools": ["listChanged": false]
                ],
                "serverInfo": [
                    "name": "slipstream",
                    "version": "1.0.0"
                ],
                "instructions": "Call desktop_observe before desktop_click or desktop_type to mint a 15-second observation_token. Destructive targets always require local user approval and cannot be self-approved over MCP. Call desktop_stop at any time to immediately preempt in-flight input."
            ]
            return encodeJSONRPCResult(id: id, result: result)

        case "notifications/initialized":
            return hasID ? encodeJSONRPCResult(id: id, result: [String: Any]()) : nil

        case "ping":
            return encodeJSONRPCResult(id: id, result: [String: Any]())

        case "tools/list":
            return encodeJSONRPCResult(id: id, result: ["tools": Self.toolDefinitions()])

        case "tools/call":
            guard let name = params["name"] as? String, !name.isEmpty else {
                return encodeJSONRPCError(id: id, code: -32602, message: "Invalid params: missing tool name.")
            }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            let result = await dispatchTool(name: name, arguments: arguments)
            return encodeJSONRPCResult(id: id, result: result)

        default:
            return encodeJSONRPCError(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    package func shutdown() async {
        let tasks = state.withLock { st -> [Task<Void, Never>] in
            st.fence.interrupt(cancel: true)
            st.tokens.removeAll()
            let list = Array(st.activeTasks.values)
            st.activeTasks.removeAll()
            return list
        }
        for task in tasks { task.cancel() }
        await backend.shutdown()
    }

    // MARK: - Tool Dispatcher

    private func dispatchTool(name: String, arguments: [String: Any]) async -> [String: Any] {
        switch name {
        case "desktop_observe":
            return await handleObserve(arguments)
        case "desktop_click":
            return await handleClick(arguments)
        case "desktop_type":
            return await handleType(arguments)
        case "desktop_annotate":
            return await handleAnnotate(arguments)
        case "desktop_list_apps":
            return handleListApps(arguments)
        case "desktop_stop":
            return await handleStop(arguments)
        default:
            return toolPayload([
                "ok": false,
                "error": "unknown_tool",
                "message": "Unknown tool: \(name)"
            ], isError: true)
        }
    }

    // 1. desktop_observe
    private func handleObserve(_ args: [String: Any]) async -> [String: Any] {
        let totalStart = clock()
        let includeOCR = args["include_ocr"] as? Bool ?? false
        let rawMax = (args["max_elements"] as? Int) ?? (args["max_elements"] as? Double).map(Int.init) ?? 60
        let maxElements = max(1, min(200, rawMax))

        do {
            let snapshot = try await backend.observe(includeOCR: includeOCR, maxElements: maxElements)
            let createdNs = clock()
            let token = "obs_\(UUID().uuidString.lowercased())"
            let epoch: UInt64 = state.withLock { st in
                pruneExpiredTokens(&st, now: createdNs)
                let record = MCPObservationTokenRecord(
                    token: token,
                    context: snapshot.context,
                    controls: snapshot.controls,
                    createdNs: createdNs,
                    epoch: st.epoch
                )
                st.tokens[token] = record
                if st.tokens.count > 32 {
                    let oldest = st.tokens.values.min(by: { $0.createdNs < $1.createdNs })?.token
                    if let oldest, oldest != token { st.tokens.removeValue(forKey: oldest) }
                }
                return st.epoch
            }

            let totalMs = elapsedMs(since: totalStart)
            let timing = MCPTimingReceipt(
                captureMs: snapshot.captureMs,
                groundMs: snapshot.groundMs,
                dispatchMs: 0,
                totalMs: totalMs
            )

            let controlsJSON: [[String: Any]] = snapshot.controls.map { c in
                [
                    "label": c.label,
                    "role": c.role,
                    "center": ["x": c.center_x, "y": c.center_y],
                    "frame": ["x": c.frame.x, "y": c.frame.y, "width": c.frame.width, "height": c.frame.height]
                ]
            }
            var body: [String: Any] = [
                "ok": true,
                "observation_token": token,
                "expires_in_sec": Self.observationTokenTTLSeconds,
                "epoch": epoch,
                "app": snapshot.context.appName,
                "bundle_id": snapshot.context.appBundleId,
                "pid": snapshot.context.appPID,
                "window_id": snapshot.context.windowID,
                "window_title": snapshot.context.title,
                "window_frame": rectDict(snapshot.context.frame),
                "secure_focus": snapshot.secureFocus,
                "controls_count": controlsJSON.count,
                "controls": controlsJSON,
                "timing": timingDict(timing)
            ]
            if includeOCR {
                body["ocr_lines"] = snapshot.ocrLines
            }
            return toolPayload(body, isError: false)
        } catch {
            let timing = MCPTimingReceipt(totalMs: elapsedMs(since: totalStart))
            return toolPayload([
                "ok": false,
                "error": "observe_failed",
                "message": error.localizedDescription,
                "timing": timingDict(timing)
            ], isError: true)
        }
    }

    // 2. desktop_click
    private func handleClick(_ args: [String: Any]) async -> [String: Any] {
        let totalStart = clock()
        let tokenStr = (args["observation_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let label = (args["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let x = numberValue(args["x"])
        let y = numberValue(args["y"])
        let backgroundAX = args["background_ax"] as? Bool ?? false
        let doubleClick = args["double_click"] as? Bool ?? false
        let rightClick = args["right_click"] as? Bool ?? false

        let explicitPoint: CGPoint?
        if let x, let y, x.isFinite, y.isFinite {
            explicitPoint = CGPoint(x: x, y: y)
        } else {
            explicitPoint = nil
        }

        if (label == nil || label!.isEmpty) && explicitPoint == nil {
            let timing = MCPTimingReceipt(totalMs: elapsedMs(since: totalStart))
            return toolPayload([
                "ok": false,
                "error": "missing_target",
                "message": "Provide either 'label' or numeric ('x', 'y') coordinates.",
                "timing": timingDict(timing)
            ], isError: true)
        }

        // 1. Validate observation token (existence, epoch, 15s TTL).
        let validation = validateObservationToken(tokenStr)
        guard case .valid(let record, let fence, let lease) = validation else {
            let timing = MCPTimingReceipt(totalMs: elapsedMs(since: totalStart))
            return tokenFailurePayload(validation, timing: timing)
        }

        // 2. Destructive target check — MCP clients can NEVER self-approve.
        var candidateLabels: [String] = []
        if let label, !label.isEmpty { candidateLabels.append(label) }
        if let point = explicitPoint {
            for control in record.controls where control.frame.cgRect.contains(point) && !control.label.isEmpty {
                candidateLabels.append(control.label)
            }
        }
        if let label, !label.isEmpty {
            let lower = label.lowercased()
            for control in record.controls where control.label.lowercased().contains(lower) {
                candidateLabels.append(control.label)
            }
        }
        for candidate in candidateLabels {
            if let matchedKeyword = MCPSafetyPolicy.destructiveMatch(for: candidate) {
                let timing = MCPTimingReceipt(totalMs: elapsedMs(since: totalStart))
                return toolPayload([
                    "ok": false,
                    "dispatched": false,
                    "requires_local_user_approval": true,
                    "self_approval_forbidden": true,
                    "error": "destructive_target_requires_local_approval",
                    "matched_keyword": matchedKeyword,
                    "target_label": candidate,
                    "message": "Refused to click destructive target '\(candidate)' over MCP. Local user approval in the macOS UI is required.",
                    "timing": timingDict(timing)
                ], isError: true)
            }
        }

        // 3. Enforce live window identity before dispatching (for foreground clicks).
        if !backgroundAX {
            do {
                let live = try backend.currentFrontmost()
                guard live.appPID == record.context.appPID,
                      live.appBundleId == record.context.appBundleId,
                      record.context.windowID == kCGNullWindowID || live.windowID == record.context.windowID else {
                    let timing = MCPTimingReceipt(totalMs: elapsedMs(since: totalStart))
                    return toolPayload([
                        "ok": false,
                        "error": "window_changed",
                        "message": "Frontmost window changed since observation_token was minted. Call desktop_observe again.",
                        "expected_bundle_id": record.context.appBundleId,
                        "actual_bundle_id": live.appBundleId,
                        "timing": timingDict(timing)
                    ], isError: true)
                }
            } catch {
                let timing = MCPTimingReceipt(totalMs: elapsedMs(since: totalStart))
                return toolPayload([
                    "ok": false,
                    "error": "window_verification_failed",
                    "message": error.localizedDescription,
                    "timing": timingDict(timing)
                ], isError: true)
            }
        }

        // 4. Execute click under InputLease.
        guard fence.valid(lease) else {
            let timing = MCPTimingReceipt(totalMs: elapsedMs(since: totalStart))
            return toolPayload([
                "ok": false,
                "error": "input_lease_revoked",
                "message": "Input lease was revoked before dispatch. Call desktop_observe again.",
                "timing": timingDict(timing)
            ], isError: true)
        }

        do {
            let exec = try await backend.click(
                token: record,
                label: label,
                point: explicitPoint,
                backgroundAX: backgroundAX,
                doubleClick: doubleClick,
                rightClick: rightClick,
                fence: fence,
                lease: lease
            )
            let timing = MCPTimingReceipt(
                captureMs: 0,
                groundMs: exec.groundMs,
                dispatchMs: exec.dispatchMs,
                totalMs: elapsedMs(since: totalStart)
            )
            var body: [String: Any] = [
                "ok": exec.dispatched,
                "dispatched": exec.dispatched,
                "method": exec.method,
                "background_ax": backgroundAX,
                "point": ["x": (Double(exec.point.x) * 10).rounded() / 10,
                          "y": (Double(exec.point.y) * 10).rounded() / 10],
                "epoch": record.epoch,
                "timing": timingDict(timing)
            ]
            if let resolvedLabel = exec.resolvedLabel {
                body["target_label"] = resolvedLabel
            }
            return toolPayload(body, isError: !exec.dispatched)
        } catch {
            let timing = MCPTimingReceipt(totalMs: elapsedMs(since: totalStart))
            return toolPayload([
                "ok": false,
                "dispatched": false,
                "error": "click_failed",
                "message": error.localizedDescription,
                "timing": timingDict(timing)
            ], isError: true)
        }
    }

    // 3. desktop_type
    private func handleType(_ args: [String: Any]) async -> [String: Any] {
        let totalStart = clock()
        let tokenStr = (args["observation_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let text = args["text"] as? String, !text.isEmpty else {
            let timing = MCPTimingReceipt(totalMs: elapsedMs(since: totalStart))
            return toolPayload([
                "ok": false,
                "error": "missing_text",
                "message": "desktop_type requires a non-empty 'text' string.",
                "timing": timingDict(timing)
            ], isError: true)
        }
        let pressEnter = args["press_enter"] as? Bool ?? false

        let validation = validateObservationToken(tokenStr)
        guard case .valid(let record, let fence, let lease) = validation else {
            let timing = MCPTimingReceipt(totalMs: elapsedMs(since: totalStart))
            return tokenFailurePayload(validation, timing: timing)
        }

        // Verify live window identity.
        do {
            let live = try backend.currentFrontmost()
            guard live.appPID == record.context.appPID,
                  live.appBundleId == record.context.appBundleId,
                  record.context.windowID == kCGNullWindowID || live.windowID == record.context.windowID else {
                let timing = MCPTimingReceipt(totalMs: elapsedMs(since: totalStart))
                return toolPayload([
                    "ok": false,
                    "error": "window_changed",
                    "message": "Frontmost window changed since observation_token was minted. Call desktop_observe again.",
                    "timing": timingDict(timing)
                ], isError: true)
            }
        } catch {
            let timing = MCPTimingReceipt(totalMs: elapsedMs(since: totalStart))
            return toolPayload([
                "ok": false,
                "error": "window_verification_failed",
                "message": error.localizedDescription,
                "timing": timingDict(timing)
            ], isError: true)
        }

        // Block password / secure fields unconditionally.
        if backend.isFocusedElementSecure(in: record.context) {
            let timing = MCPTimingReceipt(totalMs: elapsedMs(since: totalStart))
            return toolPayload([
                "ok": false,
                "dispatched": false,
                "blocked_reason": "secure_field",
                "error": "secure_field_blocked",
                "message": "Refused to type into a password or secure text field.",
                "timing": timingDict(timing)
            ], isError: true)
        }

        guard fence.valid(lease) else {
            let timing = MCPTimingReceipt(totalMs: elapsedMs(since: totalStart))
            return toolPayload([
                "ok": false,
                "error": "input_lease_revoked",
                "message": "Input lease was revoked before typing. Call desktop_observe again.",
                "timing": timingDict(timing)
            ], isError: true)
        }

        do {
            let exec = try await backend.typeText(
                token: record,
                text: text,
                pressEnter: pressEnter,
                fence: fence,
                lease: lease
            )
            let timing = MCPTimingReceipt(
                captureMs: 0,
                groundMs: 0,
                dispatchMs: exec.dispatchMs,
                totalMs: elapsedMs(since: totalStart)
            )
            return toolPayload([
                "ok": true,
                "dispatched": true,
                "characters_typed": exec.charactersTyped,
                "pressed_enter": exec.pressedEnter,
                "epoch": record.epoch,
                "timing": timingDict(timing)
            ], isError: false)
        } catch {
            let timing = MCPTimingReceipt(totalMs: elapsedMs(since: totalStart))
            return toolPayload([
                "ok": false,
                "dispatched": false,
                "error": "type_failed",
                "message": error.localizedDescription,
                "timing": timingDict(timing)
            ], isError: true)
        }
    }

    // 4. desktop_annotate (read-only click-through teaching overlay — zero input!)
    private func handleAnnotate(_ args: [String: Any]) async -> [String: Any] {
        let totalStart = clock()
        let kind = (args["kind"] as? String ?? "card").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ["card", "highlight", "arrow", "clear"].contains(kind) else {
            let timing = MCPTimingReceipt(totalMs: elapsedMs(since: totalStart))
            return toolPayload([
                "ok": false,
                "posts_input": false,
                "error": "invalid_kind",
                "message": "kind must be one of: card, highlight, arrow, clear.",
                "timing": timingDict(timing)
            ], isError: true)
        }

        let id = (args["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "mcp-\(UUID().uuidString.prefix(8).lowercased())"
        let text = args["text"] as? String
        let x = numberValue(args["x"]) ?? 240
        let y = numberValue(args["y"]) ?? 200
        let width = numberValue(args["width"]) ?? 220
        let height = numberValue(args["height"]) ?? 48
        let toX = numberValue(args["to_x"]) ?? (x + 120)
        let toY = numberValue(args["to_y"]) ?? (y + 60)
        let color = (args["color"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "cyan"
        let durationSec = numberValue(args["duration_sec"])

        let request = MCPAnnotateRequest(
            kind: kind,
            id: id,
            text: text,
            x: x,
            y: y,
            width: width,
            height: height,
            toX: toX,
            toY: toY,
            color: color.isEmpty ? "cyan" : color,
            durationSec: durationSec
        )

        let dispatchStart = clock()
        do {
            try await backend.annotate(request)
            let dispatchMs = elapsedMs(since: dispatchStart)
            let timing = MCPTimingReceipt(captureMs: 0, groundMs: 0, dispatchMs: dispatchMs,
                                          totalMs: elapsedMs(since: totalStart))
            return toolPayload([
                "ok": true,
                "annotation_id": id,
                "kind": kind,
                "posts_input": false,
                "timing": timingDict(timing)
            ], isError: false)
        } catch {
            let timing = MCPTimingReceipt(totalMs: elapsedMs(since: totalStart))
            return toolPayload([
                "ok": false,
                "posts_input": false,
                "error": "annotate_failed",
                "message": error.localizedDescription,
                "timing": timingDict(timing)
            ], isError: true)
        }
    }

    // 5. desktop_list_apps
    private func handleListApps(_ args: [String: Any]) -> [String: Any] {
        let totalStart = clock()
        let includeBackground = args["include_background"] as? Bool ?? false
        let captureStart = clock()
        let apps = backend.listApps(includeBackground: includeBackground)
        let captureMs = elapsedMs(since: captureStart)
        let timing = MCPTimingReceipt(captureMs: captureMs, groundMs: 0, dispatchMs: 0,
                                      totalMs: elapsedMs(since: totalStart))

        let appsJSON: [[String: Any]] = apps.map { app in
            [
                "name": app.name,
                "bundle_id": app.bundle_id,
                "pid": app.pid,
                "active": app.active,
                "windows": app.windows.map { w in
                    [
                        "window_id": w.window_id,
                        "title": w.title,
                        "layer": w.layer,
                        "frame": ["x": w.frame.x, "y": w.frame.y, "width": w.frame.width, "height": w.frame.height]
                    ]
                }
            ]
        }
        return toolPayload([
            "ok": true,
            "count": appsJSON.count,
            "apps": appsJSON,
            "timing": timingDict(timing)
        ], isError: false)
    }

    // 6. desktop_stop (same-pipe preemption)
    private func handleStop(_ args: [String: Any]) async -> [String: Any] {
        let totalStart = clock()
        let reason = (args["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "user_or_client_stop"
        let dispatchStart = clock()

        let (invalidatedEpoch, newEpoch, revokedTokens, tasksToCancel) = state.withLock { st -> (UInt64, UInt64, Int, [Task<Void, Never>]) in
            let oldEpoch = st.epoch
            st.fence.interrupt(cancel: true)
            let tokenCount = st.tokens.count
            st.tokens.removeAll()
            let tasks = Array(st.activeTasks.values)
            st.activeTasks.removeAll()
            st.epoch &+= 1
            st.fence = InputFence(post: { _ in })
            return (oldEpoch, st.epoch, tokenCount, tasks)
        }

        for task in tasksToCancel { task.cancel() }
        await backend.cancelInFlight()

        let dispatchMs = elapsedMs(since: dispatchStart)
        let timing = MCPTimingReceipt(captureMs: 0, groundMs: 0, dispatchMs: dispatchMs,
                                      totalMs: elapsedMs(since: totalStart))
        return toolPayload([
            "ok": true,
            "stopped": true,
            "invalidated_epoch": invalidatedEpoch,
            "new_epoch": newEpoch,
            "revoked_tokens": revokedTokens,
            "cancelled_tasks": tasksToCancel.count,
            "reason": reason,
            "timing": timingDict(timing)
        ], isError: false)
    }

    // MARK: - Token Validation Helpers

    private enum TokenValidation {
        case missing
        case unknown
        case expired(ageSeconds: Double)
        case revoked(tokenEpoch: UInt64, currentEpoch: UInt64)
        case valid(MCPObservationTokenRecord, InputFence, InputLease)
    }

    private func validateObservationToken(_ token: String) -> TokenValidation {
        guard !token.isEmpty else { return .missing }
        let now = clock()
        return state.withLock { st in
            guard let record = st.tokens[token] else { return .unknown }
            if record.epoch != st.epoch {
                st.tokens.removeValue(forKey: token)
                return .revoked(tokenEpoch: record.epoch, currentEpoch: st.epoch)
            }
            let ageSec = now >= record.createdNs ? Double(now - record.createdNs) / 1_000_000_000.0 : 0
            if ageSec > Self.observationTokenTTLSeconds {
                st.tokens.removeValue(forKey: token)
                return .expired(ageSeconds: (ageSec * 100).rounded() / 100)
            }
            let lease = st.fence.lease()
            return .valid(record, st.fence, lease)
        }
    }

    private func pruneExpiredTokens(_ st: inout RuntimeState, now: UInt64) {
        let ttlNs = UInt64(Self.observationTokenTTLSeconds * 1_000_000_000.0)
        st.tokens = st.tokens.filter { _, record in
            record.epoch == st.epoch && now >= record.createdNs && (now - record.createdNs) <= ttlNs
        }
    }

    private func tokenFailurePayload(_ validation: TokenValidation, timing: MCPTimingReceipt) -> [String: Any] {
        switch validation {
        case .missing:
            return toolPayload([
                "ok": false,
                "error": "observation_token_missing",
                "message": "Missing required observation_token. Call desktop_observe first.",
                "timing": timingDict(timing)
            ], isError: true)
        case .unknown:
            return toolPayload([
                "ok": false,
                "error": "observation_token_invalid",
                "message": "Unknown or invalidated observation_token. Call desktop_observe to mint a fresh token.",
                "timing": timingDict(timing)
            ], isError: true)
        case .expired(let age):
            return toolPayload([
                "ok": false,
                "error": "observation_token_expired",
                "age_seconds": age,
                "ttl_seconds": Self.observationTokenTTLSeconds,
                "message": "observation_token expired (TTL \(Int(Self.observationTokenTTLSeconds))s). Call desktop_observe again.",
                "timing": timingDict(timing)
            ], isError: true)
        case .revoked(let oldEpoch, let currentEpoch):
            return toolPayload([
                "ok": false,
                "error": "observation_token_revoked",
                "token_epoch": oldEpoch,
                "current_epoch": currentEpoch,
                "message": "observation_token was revoked by desktop_stop. Call desktop_observe again.",
                "timing": timingDict(timing)
            ], isError: true)
        case .valid:
            return toolPayload(["ok": false, "error": "internal"], isError: true)
        }
    }

    // MARK: - Tool Schemas

    private static func toolDefinitions() -> [[String: Any]] {
        [
            [
                "name": "desktop_observe",
                "description": "Observe the frontmost macOS application window, Accessibility interactive controls, and optional OCR summary. Mints a 15-second observation_token bound to windowID, bundleID, and session epoch.",
                "annotations": [
                    "readOnlyHint": true,
                    "destructiveHint": false,
                    "idempotentHint": true
                ],
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "include_ocr": [
                            "type": "boolean",
                            "description": "When true and Screen Recording is granted, capture the frontmost window and include Vision OCR text lines.",
                            "default": false
                        ],
                        "max_elements": [
                            "type": "integer",
                            "description": "Maximum Accessibility controls to return (1-200, default 60).",
                            "default": 60
                        ]
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "desktop_click",
                "description": "Click a UI control by label or (x, y) screen coordinates using a valid observation_token. Supports background_ax=true for zero-cursor-theft Accessibility press. Destructive targets always require local user approval and cannot be self-approved.",
                "annotations": [
                    "readOnlyHint": false,
                    "destructiveHint": false
                ],
                "inputSchema": [
                    "type": "object",
                    "required": ["observation_token"],
                    "properties": [
                        "observation_token": [
                            "type": "string",
                            "description": "Short-lived obs_<uuid> token returned by desktop_observe."
                        ],
                        "label": [
                            "type": "string",
                            "description": "Visible Accessibility control label to click."
                        ],
                        "x": [
                            "type": "number",
                            "description": "Global Quartz screen point X coordinate."
                        ],
                        "y": [
                            "type": "number",
                            "description": "Global Quartz screen point Y coordinate."
                        ],
                        "background_ax": [
                            "type": "boolean",
                            "description": "Press directly via Accessibility AXPress without moving the mouse cursor or stealing focus.",
                            "default": false
                        ],
                        "double_click": [
                            "type": "boolean",
                            "default": false
                        ],
                        "right_click": [
                            "type": "boolean",
                            "default": false
                        ]
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "desktop_type",
                "description": "Type text into the currently focused non-secure text control using a valid observation_token. Enforces window identity, InputLease, and unconditionally blocks password/secure fields.",
                "annotations": [
                    "readOnlyHint": false,
                    "destructiveHint": false
                ],
                "inputSchema": [
                    "type": "object",
                    "required": ["observation_token", "text"],
                    "properties": [
                        "observation_token": [
                            "type": "string",
                            "description": "Short-lived obs_<uuid> token returned by desktop_observe."
                        ],
                        "text": [
                            "type": "string",
                            "description": "UTF-8 text to type (max 4096 bytes, no control characters)."
                        ],
                        "press_enter": [
                            "type": "boolean",
                            "description": "When true, press Return after typing.",
                            "default": false
                        ]
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "desktop_annotate",
                "description": "Display a read-only, click-through teaching overlay (callout card, region highlight, or arrow) via SlipstreamOverlayEngine. Never posts mouse or keyboard input.",
                "annotations": [
                    "readOnlyHint": true,
                    "destructiveHint": false
                ],
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "kind": [
                            "type": "string",
                            "enum": ["card", "highlight", "arrow", "clear"],
                            "default": "card"
                        ],
                        "id": ["type": "string"],
                        "text": ["type": "string"],
                        "x": ["type": "number"],
                        "y": ["type": "number"],
                        "width": ["type": "number"],
                        "height": ["type": "number"],
                        "to_x": ["type": "number"],
                        "to_y": ["type": "number"],
                        "color": ["type": "string", "default": "cyan"],
                        "duration_sec": ["type": "number"]
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "desktop_list_apps",
                "description": "List running macOS applications and their visible on-screen windows with bundle IDs and frames (read-only).",
                "annotations": [
                    "readOnlyHint": true,
                    "destructiveHint": false,
                    "idempotentHint": true
                ],
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "include_background": [
                            "type": "boolean",
                            "description": "Include background/agent apps in addition to regular GUI apps.",
                            "default": false
                        ]
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "desktop_stop",
                "description": "Same-pipe preemption tool. Immediately bumps the active InputLease epoch, revokes all observation tokens, and cancels any in-flight MCP input action.",
                "annotations": [
                    "readOnlyHint": false,
                    "destructiveHint": false,
                    "idempotentHint": true
                ],
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "reason": [
                            "type": "string",
                            "description": "Optional reason for stopping in-flight actions."
                        ]
                    ],
                    "additionalProperties": false
                ]
            ]
        ]
    }

    // MARK: - JSON-RPC Encoding Helpers

    private func elapsedMs(since startNs: UInt64) -> Double {
        let now = clock()
        guard now >= startNs else { return 0 }
        return Double(now - startNs) / 1_000_000.0
    }

    private func numberValue(_ raw: Any?) -> Double? {
        guard let raw else { return nil }
        if raw is Bool { return nil }
        if let n = raw as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            return n.doubleValue
        }
        if let d = raw as? Double { return d }
        if let i = raw as? Int { return Double(i) }
        return nil
    }

    private func rectDict(_ rect: CGRect) -> [String: Double] {
        let r = MCPRect(rect)
        return ["x": r.x, "y": r.y, "width": r.width, "height": r.height]
    }

    private func timingDict(_ t: MCPTimingReceipt) -> [String: Double] {
        [
            "capture_ms": t.capture_ms,
            "ground_ms": t.ground_ms,
            "dispatch_ms": t.dispatch_ms,
            "total_ms": t.total_ms
        ]
    }

    private func toolPayload(_ payload: [String: Any], isError: Bool) -> [String: Any] {
        let text: String
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes]) {
            text = String(decoding: data, as: UTF8.self)
        } else {
            text = "{\"ok\":false,\"error\":\"serialization_failed\"}"
        }
        return [
            "content": [
                ["type": "text", "text": text]
            ],
            "isError": isError
        ]
    }

    private func encodeJSONRPCResult(id: Any, result: [String: Any]) -> Data? {
        let envelope: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": result
        ]
        return try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private func encodeJSONRPCError(id: Any, code: Int, message: String) -> Data? {
        let envelope: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "error": [
                "code": code,
                "message": message
            ]
        ]
        return try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}
