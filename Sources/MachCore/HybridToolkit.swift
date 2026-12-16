import AppKit
import CoreImage
import CoreVideo
import Darwin
import ImageIO

package struct ToolResult: Codable, Sendable {
    package let ok: Bool
    package let summary: String
    package let data: String?
    // Infer the native crop type from the observation that consumes the same pixels.
    package var zoomCrop = Optional<GoalObservation>.none?.crop
    package let groundedPoint: CGPoint?

    fileprivate static func failure(_ summary: String) -> Self {
        Self(ok: false, summary: summary, data: nil, groundedPoint: nil)
    }

    fileprivate static func success(_ summary: String, data: String? = nil) -> Self {
        Self(ok: true, summary: summary, data: data, groundedPoint: nil)
    }
}

// The observation's crop is Sendable but has no wire representation.
extension ToolResult {
    private enum CodingKeys: CodingKey { case ok, summary, data, zoomCrop, groundedPoint }
    private struct EncodedCrop: Codable {
        let jpeg: Data
        let pixelRect: CGRect
    }

    package init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        ok = try values.decode(Bool.self, forKey: .ok)
        summary = try values.decode(String.self, forKey: .summary)
        data = try values.decodeIfPresent(String.self, forKey: .data)
        groundedPoint = try values.decodeIfPresent(CGPoint.self, forKey: .groundedPoint)
        if let crop = try values.decodeIfPresent(EncodedCrop.self, forKey: .zoomCrop) {
            zoomCrop = .init(jpeg: crop.jpeg, pixelRect: crop.pixelRect)
        }
    }

    package func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(ok, forKey: .ok)
        try values.encode(summary, forKey: .summary)
        try values.encodeIfPresent(data, forKey: .data)
        try values.encodeIfPresent(groundedPoint, forKey: .groundedPoint)
        if let zoomCrop {
            try values.encode(EncodedCrop(jpeg: zoomCrop.jpeg, pixelRect: zoomCrop.pixelRect), forKey: .zoomCrop)
        }
    }
}

package enum HybridToolkit {
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private enum CropError: Error { case invalidRegion, encodingFailed }

    /// Normalized and surface coordinates both start at the top left. Only Core Image flips Y.
    package static func zoomCrop(pixelBuffer: CVPixelBuffer, normalizedRect: CGRect, screenFrame: CGRect,
                                 query: String?, holoMode mode: GroundingMode,
                                 contentPixels: CGRect? = nil) async throws -> ToolResult {
        try Task.checkCancellation()
        for rect in [normalizedRect, screenFrame] {
            guard rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite,
                  rect.size.width > 0, rect.size.height > 0 else { throw CropError.invalidRegion }
        }
        let source = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = source.extent
        let area: CGRect = {
            if let content = contentPixels {
                let clipped = content.intersection(extent)
                if !clipped.isEmpty { return clipped }
            }
            return extent
        }()
        let region = normalizedRect.intersection(CGRect(x: 0, y: 0, width: 1000, height: 1000))
        guard !region.isEmpty, !area.isEmpty else { throw CropError.invalidRegion }
        let pixels = CGRect(x: area.minX + region.minX * area.width / 1000,
                            y: area.minY + region.minY * area.height / 1000,
                            width: region.width * area.width / 1000,
                            height: region.height * area.height / 1000)
            .integral.intersection(area)
        guard !pixels.isEmpty else { throw CropError.invalidRegion }
        let crop = CGRect(x: pixels.minX, y: extent.maxY - pixels.maxY, width: pixels.width, height: pixels.height)
        var image = source.cropped(to: crop).transformed(by: .init(translationX: -crop.minX, y: -crop.minY))
        let scale: CGFloat = max(pixels.width, pixels.height) <= 512 ? 2 : 1
        if scale > 1 {
            let output = CGRect(x: 0, y: 0, width: pixels.width * scale, height: pixels.height * scale)
            image = image.clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1
            ]).cropped(to: output)
        }
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let jpeg = context.jpegRepresentation(of: image, colorSpace: space, options: [quality: 0.96])
        else { throw CropError.encodingFailed }

        var point: CGPoint?
        if let query = query?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty,
           let hit = await locate(query, in: image, mode: mode) {
            point = CGPoint(x: screenFrame.minX + (pixels.minX - area.minX + hit.x / scale) * screenFrame.width / area.width,
                            y: screenFrame.minY + (pixels.minY - area.minY + hit.y / scale) * screenFrame.height / area.height)
        }
        return ToolResult(ok: true, summary: point == nil ? "Region captured." : "Target located.", data: nil,
                          zoomCrop: .init(jpeg: jpeg, pixelRect: pixels), groundedPoint: point)
    }

    private static func locate(_ query: String, in image: CIImage, mode: GroundingMode) async -> CGPoint? {
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, Int(image.extent.width), Int(image.extent.height),
                                  kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        context.render(image, to: buffer)
        let result = try? await LocalGroundingClient().ground(prompt: query, pixelBuffer: buffer, mode: mode)
        return result?.pixelPoint
    }

    @MainActor
    package static func focusWindow(app: String, title: String) -> ToolResult {
        let name = app.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !target.isEmpty, AXIsProcessTrusted() else {
            return .failure("A window name, title and Accessibility access are required.")
        }
        // Bind the title to a single application before raising anything. The public
        // window list can omit titles when screen recording permission is unavailable.
        let visible = WindowManager.visibleWindows()
        var matches = visible.filter { $0.appName.localizedCaseInsensitiveCompare(name) == .orderedSame }
        if matches.isEmpty { matches = visible.filter { $0.appName.localizedCaseInsensitiveContains(name) } }
        guard let owner = matches.first, matches.allSatisfy({ $0.pid == owner.pid }),
              let running = NSRunningApplication(processIdentifier: owner.pid),
              let windows = DesktopStateEngine.read(AXUIElementCreateApplication(owner.pid), [kAXWindowsAttribute])?
                .first as? [AXUIElement] else { return .failure("No unique matching application.") }
        var exact = [AXUIElement](), partial = [AXUIElement]()
        for window in windows {
            guard let attributes = DesktopStateEngine.read(window, [kAXTitleAttribute, kAXMinimizedAttribute]),
                  attributes[1] as? Bool != true, let text = attributes[0] as? String else { continue }
            if text.localizedCaseInsensitiveCompare(target) == .orderedSame { exact.append(window) }
            else if text.localizedCaseInsensitiveContains(target) { partial.append(window) }
        }
        let choices = exact.isEmpty ? partial : exact
        guard choices.count == 1, let window = choices.first else { return .failure("No unique matching window.") }
        do {
            try TopmostWindowGuard.verifyNoSystemDialog()
            try TopmostWindowGuard.validateFocus(pid: owner.pid, owner: owner.appName, expectedPID: nil)
        } catch { return .failure("Window focus is blocked.") }
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        let raised = AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success
        NSApp?.yieldActivation(to: running)
        let activated = running.isActive || running.activate()
        guard raised || activated else { return .failure("Could not raise the window.") }
        return .success("Window raised.")
    }

    @MainActor
    package static func openURL(_ urlString: String) -> ToolResult {
        guard let url = HybridCommand.validatedURL(urlString) else { return .failure("Invalid web address.") }
        return NSWorkspace.shared.open(url) ? .success("Opened web address.") : .failure("Could not open web address.")
    }

    /// Runs off `@MainActor` via `/usr/bin/osascript` with a hard 3-second timeout.
    package static func listBrowserTabs() -> ToolResult {
        var tabs = Array(ProAppBridge.safariTabs().prefix(30))
        if tabs.count < 30,
           !NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").isEmpty {
            let chromeScript = """
                tell application id "com.google.Chrome"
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
                                if (count of addresses) >= 30 then exit repeat
                            end repeat
                        end try
                        if (count of addresses) >= 30 then exit repeat
                    end repeat
                    set AppleScript's text item delimiters to linefeed
                    return addresses as text
                end tell
                """
            if let output = ProAppBridge.runOsascript(chromeScript, timeoutSeconds: 3.0) {
                let chromeTabs = output.split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                tabs.append(contentsOf: chromeTabs.prefix(max(0, 30 - tabs.count)))
            }
        }
        let safe = tabs.map { containsSecret($0) ? "[redacted]" : $0 }
        return .success("Found \(tabs.count) browser tabs.", data: safe.joined(separator: "\n"))
    }

    /// Reject the whole payload. A single matching line may introduce a multiline
    /// private key, and truncating first can remove a credential's context.
    package static func containsSecret(_ text: String) -> Bool {
        func sensitive(_ value: String) -> Bool {
            let lower = value.lowercased()
            if ["ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_", "xoxb-", "xoxp-", "-----begin", "-----end"]
                .contains(where: lower.contains) { return true }
            if value.range(of: #"\bAIza[0-9A-Za-z_-]{20,}"#, options: .regularExpression) != nil { return true }
            if lower.range(of: #"\bsk-[a-z0-9_-]{20,}|\b(?:password|passwd)\s*[:=]\s*\S{6,}"#,
                           options: .regularExpression) != nil { return true }
            if lower.range(of: #"bearer\s|://[^/\s@]+:[^/\s@]*@|(?:api[_-]?key|token|secret|pwd)["']?\s*[:=]"#,
                           options: .regularExpression) != nil { return true }
            guard ["key", "token", "secret", "pwd"].contains(where: lower.contains) else { return false }
            // Look on either side of the label. Cross line breaks for wrapped
            // assignments, without treating unrelated lines of source as a token.
            let label = #"\b(?:key|token|secret|pwd)\b"#
            let gap = #"(?:.{0,128}|[\s:="'-]{0,128})"#
            let opaque = #"[a-z0-9._+/=-]{41}"#
            let nearby = "\(label)\(gap)\(opaque)|\(opaque)\(gap)\(label)"
            let multiline = "(?s:\(label).{0,128}\(opaque)|\(opaque).{0,128}\(label))"
            return lower.range(of: nearby + "|" + multiline, options: .regularExpression) != nil
        }
        if sensitive(text) { return true }
        if text.contains("%"), let decoded = text.removingPercentEncoding { return sensitive(decoded) }
        return false
    }

    @MainActor
    package static func readClipboardSafe() -> ToolResult {
        let board = NSPasteboard.general
        guard board.availableType(from: [NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")]) == nil,
              let text = board.string(forType: .string), !containsSecret(text)
        else { return .failure("Clipboard text is unavailable or sensitive.") }
        return .success("Read clipboard text.", data: String(text.prefix(4000)))
    }

    @MainActor
    package static func setClipboardSafe(_ text: String) -> ToolResult {
        let expanded = text.contains("\n") ? text : FileAndWebTools.unescapeLiteral(text)
        guard !containsSecret(expanded) else { return .failure("Sensitive clipboard text refused.") }
        let board = NSPasteboard.general
        board.clearContents()
        guard board.setString(String(expanded.prefix(4000)), forType: .string) else {
            return .failure("Could not write clipboard text.")
        }
        return .success(expanded.count > 4000 ? "Copied the first 4000 characters." : "Copied text.")
    }

    private static func isProtectedReadPath(_ rawPath: String) -> Bool {
        let candidates = [rawPath, URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().path]
        let blockedComponents: Set<String> = [
            ".ssh", ".aws", ".gnupg", ".devinhacker",
            ".zsh_history", ".bash_history", ".sh_history", ".python_history",
            "keychains", "keychain"
        ]
        for candidate in candidates {
            let parts = candidate.split(separator: "/").map {
                String($0).folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
            }
            for part in parts {
                if blockedComponents.contains(part) ||
                    part.hasSuffix(".keychain-db") || part.hasSuffix(".keychain") {
                    return true
                }
            }
        }
        return false
    }

    private static let outputLimit = 8 * 1024
    // Retain enough lookahead to catch a credential label just past the output cutoff.
    private static let inspectionLimit = outputLimit + 512

    package static func runReadTool(kind: String, argument: String) -> ToolResult {
        let invalid = ToolResult.failure("Unsupported read tool or invalid argument.")
        guard HybridCommand.readKinds.contains(kind),
              argument.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { return invalid }
        let path = argument.isEmpty ? "." : (argument as NSString).expandingTildeInPath
        let executable: String
        let arguments: [String]
        var input: FileHandle?
        defer { try? input?.close() }
        switch kind {
        case "ls":
            executable = "/bin/ls"
            arguments = ["-1A", "--", path]
        case "read_file":
            guard !argument.isEmpty else { return invalid }
            guard !isProtectedReadPath(path) else { return .failure("Protected path refused.") }
            // Validate the open descriptor, then pass that same descriptor to the
            // child. A later path replacement cannot redirect it to a device or pipe.
            let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOCTTY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return .failure("Cannot open file.") }
            input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                return .failure("Only regular files can be inspected.")
            }
            executable = "/usr/bin/head"
            arguments = ["-c", String(inspectionLimit)]
        case "git_status", "git_diff":
            // Even read-only Git operations can run repository-defined filters.
            // Enforce the restriction in the child and fail closed without the sandbox.
            executable = "/usr/bin/sandbox-exec"
            let profile = #"(version 1)(allow default)(deny process-fork file-write* network*)(allow file-write* (literal "/dev/null"))"#
            let operation = kind == "git_status" ? ["status", "--porcelain=v1"] :
                ["diff", "--no-ext-diff", "--no-textconv", "--no-color"]
            arguments = ["-p", profile, "/usr/bin/git", "--no-optional-locks", "--no-pager", "-C", path,
                         "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false"] +
                operation + ["--ignore-submodules=all", "--"]
        case "finder_selection":
            guard argument.isEmpty else { return invalid }
            // Use a separate process so an unresponsive event target cannot exceed our deadline.
            executable = "/usr/bin/osascript"
            arguments = ["-e", """
                if application id "com.apple.finder" is not running then return ""
                tell application id "com.apple.finder"
                    set paths to {}
                    repeat with selectedItem in (get selection)
                        set end of paths to POSIX path of (selectedItem as alias)
                    end repeat
                end tell
                set AppleScript's text item delimiters to linefeed
                return paths as text
                """]
        case "mdfind":
            guard !argument.isEmpty, !argument.hasPrefix("-") else { return invalid }
            executable = "/usr/bin/mdfind"
            arguments = ["-0", argument]
        default: return invalid
        }
        return execute(executable, arguments, timeout: 3, readTool: kind, input: input)
    }

    /// The caller must both enable execution and obtain approval for this exact command.
    package static func runWriteCommand(_ command: String, approved: Bool, timeoutSeconds: Double = 15,
                                        approval: @MainActor @Sendable (String) async -> Bool = { _ in false }) async -> ToolResult {
        guard approved else { return .failure("Command refused without approval.") }
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !command.utf8.contains(0),
              timeoutSeconds.isFinite, timeoutSeconds > 0 else { return .failure("Invalid command or timeout.") }
        guard !Task.isCancelled, await approval(command), !Task.isCancelled else {
            return .failure("Command refused without approval.")
        }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: execute("/bin/zsh", ["-f", "-c", command], timeout: timeoutSeconds))
            }
        }
    }

    /// Drain one nonblocking pipe even after reaching the output limit. Waiting for
    /// exit before reading can deadlock when a child fills the kernel pipe buffer.
    private static func execute(_ path: String, _ arguments: [String], timeout: Double,
                                readTool: String? = nil, input: FileHandle? = nil) -> ToolResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardInput = input ?? FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        if readTool != nil {
            process.standardError = FileHandle.nullDevice
            process.environment = [
                "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
                "GIT_TERMINAL_PROMPT": "0", "GIT_NO_LAZY_FETCH": "1"
            ]
        } else {
            process.standardError = pipe
            var env = ProcessInfo.processInfo.environment
            let scrubbedKeys: Set<String> = [
                "DEEPSEEK_API_KEY", "OPENROUTER_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY",
                "AWS_SECRET_ACCESS_KEY", "AWS_ACCESS_KEY_ID", "AWS_SESSION_TOKEN",
                "GITHUB_TOKEN", "GH_TOKEN", "GOOGLE_API_KEY", "GEMINI_API_KEY", "STRIPE_SECRET_KEY"
            ]
            for key in Array(env.keys) {
                let upper = key.uppercased()
                if scrubbedKeys.contains(upper) || upper.hasSuffix("_API_KEY") || upper.hasSuffix("_SECRET_KEY") {
                    env.removeValue(forKey: key)
                }
            }
            process.environment = env
        }
        let reader = pipe.fileHandleForReading
        defer { try? reader.close() }
        let fd = reader.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return .failure("Cannot read command output.") }
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        let deadline = DispatchTime.now() + timeout
        do { try process.run() } catch { return .failure("Could not start command.") }
        let pid = process.processIdentifier
        func stop() {
            // Descendants can keep stdout open even after their parent exits.
            if getpgid(pid) == pid {
                kill(-pid, SIGKILL)
            } else {
                let reaper = Process()
                reaper.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
                reaper.arguments = ["-KILL", "-P", String(pid)]
                reaper.standardInput = FileHandle.nullDevice
                reaper.standardOutput = FileHandle.nullDevice
                reaper.standardError = FileHandle.nullDevice
                try? reaper.run()
                reaper.waitUntilExit()
                if process.isRunning { kill(pid, SIGKILL) }
            }
        }
        var output = Data()
        var records = 0
        var capped = false
        var bytes = [UInt8](repeating: 0, count: outputLimit)
        var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while true {
            let now = DispatchTime.now()
            guard now < deadline else {
                stop()
                return .failure("Command timed out.")
            }
            let count = Darwin.read(fd, &bytes, bytes.count)
            if count > 0 {
                output.append(contentsOf: bytes.prefix(min(count, inspectionLimit - output.count)))
                if readTool == "mdfind" {
                    records += bytes.prefix(count).count(where: { $0 == 0 })
                    if records >= 25 || output.count == inspectionLimit {
                        capped = true
                        stop()
                        break
                    }
                }
            } else if count == 0 {
                if finished.wait(timeout: deadline) == .success { break }
            } else if errno == EAGAIN {
                let remaining = (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000
                _ = poll(&pollFD, 1, Int32(min(remaining, 20)))
            } else if errno != EINTR {
                stop()
                return .failure("Could not read command output.")
            }
        }
        let status = capped ? 0 : process.terminationStatus
        if readTool != nil, status != 0 { return .failure("Inspection failed.") }
        if readTool == "read_file", output.contains(0) { return .failure("Binary file contents withheld.") }
        guard !containsSecret(String(decoding: output, as: UTF8.self)) else {
            return .failure("Sensitive output withheld.")
        }
        let safeSlice = utf8SafePrefix(output, maxBytes: outputLimit)
        var text = String(decoding: safeSlice, as: UTF8.self)
        if readTool == "mdfind" {
            text = text.split(separator: "\0", omittingEmptySubsequences: false).dropLast().prefix(25).joined(separator: "\n")
        }
        while text.utf8.count > outputLimit { text.removeLast() }
        let summary = readTool == nil ? "Command exited with status \(status)." : "Inspection completed."
        return ToolResult(ok: status == 0, summary: summary, data: text, groundedPoint: nil)
    }

    private static func utf8SafePrefix(_ data: Data, maxBytes: Int) -> Data {
        guard data.count > maxBytes else { return data }
        var end = maxBytes
        if end > 0, (data[data.startIndex + end] & 0xC0) == 0x80 {
            while end > 0, (data[data.startIndex + end - 1] & 0xC0) == 0x80 {
                end -= 1
            }
            if end > 0 { end -= 1 }
        }
        return Data(data.prefix(end))
    }
}
