import CoreImage
import CoreVideo
import Foundation
import MachCore
import Synchronization

package enum HybridToolkitCheck {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    package static func run() throws {
        try checkProtocol()
        try checkReadTools()

        // This check has a synchronous CLI entry point. Bound the wait and keep
        // the async work independent of the calling actor.
        let outcome = Mutex<Result<Void, Error>?>(nil)
        let finished = DispatchSemaphore(value: 0)
        let task = Task.detached {
            defer { finished.signal() }
            do {
                try await checkRouting()
                try await checkCrop()
                outcome.withLock { $0 = .success(()) }
            } catch {
                outcome.withLock { $0 = .failure(error) }
            }
        }
        guard finished.wait(timeout: .now() + 10) == .success, let result = outcome.withLock({ $0 }) else {
            task.cancel()
            throw Failure("Hybrid toolkit check timed out.")
        }
        try result.get()
    }

    private static func checkProtocol() throws {
        let samples: [(String, HybridCommand, Bool)] = [
            ("MENU File > Export > PDF…", .menu(path: "File > Export > PDF…"), true),
            ("ZOOM 100 200 300 200", .zoom(x: 100, y: 200, w: 300, h: 200, query: nil), false),
            ("ZOOM 0 0 1000 1000 Find total", .zoom(x: 0, y: 0, w: 1000, h: 1000, query: "Find total"), false),
            ("FOCUS_WINDOW Safari Pricing", .focusWindow(app: "Safari", title: "Pricing"), false),
            (#"FOCUS_WINDOW "My App" New Page"#, .focusWindow(app: "My App", title: "New Page"), false),
            ("OPEN_URL https://example.com", .openURL("https://example.com"), true),
            ("LIST_TABS", .listTabs, false),
            ("READ_CLIPBOARD", .readClipboard, false),
            ("SET_CLIPBOARD  hello world", .setClipboard(" hello world"), true),
            ("READ_TOOL ls ~/Desktop", .readTool(kind: "ls", argument: "~/Desktop"), false),
            ("RUN_CMD swift test", .runCmd("swift test"), true),
            ("REMEMBER rule default_browser Chrome", .remember(scope: "rule", key: "default_browser", value: "Chrome"), false),
            ("FORGET default_browser", .forget(key: "default_browser"), false),
            ("CHECKLIST add m1 Open Safari", .checklist(op: "add", id: "m1", text: "Open Safari"), false),
            ("CHECKLIST done m1", .checklist(op: "done", id: "m1", text: nil), false),
            ("CHECKLIST done m1 verified on screen", .checklist(op: "done", id: "m1", text: "verified on screen"), false),
            ("CHECKLIST fail m1 no match", .checklist(op: "fail", id: "m1", text: "no match"), false)
        ]
        let verbs = Set(samples.map { String($0.0.prefix { $0 != " " }) })
        guard verbs.count == 12, HybridCommand.hybridVerbs.isSuperset(of: verbs),
              try HybridCommand.parse("UNKNOWN anything") == nil, try HybridCommand.parse("DONE") == nil else {
            throw Failure("Hybrid verbs interfered with other commands.")
        }
        for (line, expected, mutating) in samples {
            guard try HybridCommand.parse(line) == expected, expected.description == line,
                  expected.isMutating == mutating,
                  try JSONDecoder().decode(HybridCommand.self, from: JSONEncoder().encode(expected)) == expected else {
                throw Failure("Hybrid command did not round-trip.")
            }
        }
        for invalid in ["OPEN_URL file:///tmp", "OPEN_URL https://", "OPEN_URL https://u:p@example.com",
                        "OPEN_URL https://example.com:65536", "OPEN_URL https://example.com/%0a", "OPEN_URL http://bad;host",
                        "OPEN_URL https://example.com\nLIST_TABS", "READ_TOOL exec x", "READ_TOOL read_file",
                        "ZOOM 0 0 0 2", "ZOOM 1001 0 1 1", "MENU File >",
                        "LIST_TABS extra", "FOCUS_WINDOW Safari", "RUN_CMD", "REMEMBER rule", "FORGET"] {
            do { _ = try HybridCommand.parse(invalid) } catch { continue }
            throw Failure("Malformed hybrid command was accepted.")
        }
    }

    private static func checkReadTools() throws {
        let sensitive = ["sk-fixture1234567890abcdef", "ghp_fixture1234567890abcdef", "AIzaFixture1234567890abcdef",
                         "bEaReR fixture123456", "-----BEGIN PRIVATE KEY-----",
                         "password=fixture", "session token " + String(repeating: "A2bc", count: 12)]
        let benign = ["normal text", "task-1 card", "ask-hn discussion", "disk-usage", "mask-image", "Reset your password"]
        guard sensitive.allSatisfy(HybridToolkit.containsSecret), !benign.contains(where: HybridToolkit.containsSecret),
              !HybridToolkit.runReadTool(kind: "exec", argument: "pwd").ok else {
            throw Failure("Secret detection or the read tool allowlist failed.")
        }
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: directory) }
        let file = directory.appendingPathComponent("sample ; echo unexpected.txt")
        let text = "Test fixture 🪂\n"
        try Data(text.utf8).write(to: file)
        let listing = HybridToolkit.runReadTool(kind: "ls", argument: directory.path)
        let read = HybridToolkit.runReadTool(kind: "read_file", argument: file.path)
        guard listing.ok, listing.data?.contains(file.lastPathComponent) == true, read.ok, read.data == text else {
            throw Failure("Read tools did not handle a literal path.")
        }
        try Data(repeating: 65, count: 9000).write(to: file)
        guard HybridToolkit.runReadTool(kind: "read_file", argument: file.path).data?.utf8.count == 8192 else {
            throw Failure("File read exceeded or missed its byte limit.")
        }
        try Data(sensitive.joined(separator: "\n").utf8).write(to: file)
        let withheld = HybridToolkit.runReadTool(kind: "read_file", argument: file.path)
        guard !withheld.ok, withheld.data == nil, !HybridToolkit.containsSecret(withheld.summary) else {
            throw Failure("Sensitive file contents were returned.")
        }
        let boundary = String(repeating: " ", count: 8144) + String(repeating: "Ab.2", count: 12) + " key"
        try Data(boundary.utf8).write(to: file)
        guard !HybridToolkit.runReadTool(kind: "read_file", argument: file.path).ok,
              !HybridToolkit.runReadTool(kind: "read_file", argument: "/dev/zero").ok else {
            throw Failure("File inspection missed a boundary credential or accepted a device.")
        }
    }

    private static func checkRouting() async throws {
        let refused = await HybridToolkit.runWriteCommand("printf unexpected", approved: false)
        guard !refused.ok, refused.data == nil, refused.summary.contains("refused") else {
            throw Failure("Unapproved command was accepted.")
        }
        let router = AdaptiveRouter()
        for prompt in ["open Calculator", "launch Calculator", "switch to Calculator"] {
            let start = ContinuousClock.now
            let decision = try await router.route(prompt: prompt, localOnly: true)
            let elapsed = start.duration(to: .now)
            guard decision.action == .open("Calculator"), decision.tier == .shortcut,
                  decision.resolvedLocally, decision.holoMode == nil, elapsed < .milliseconds(50) else {
                throw Failure("Application shortcut failed or took at least 50 ms.")
            }
            print(String(format: "%@ routed locally in %.3f ms.", prompt, decision.latencyMs))
        }
        await router.close()
    }

    private static func checkCrop() async throws {
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, 200, 100, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess,
              let buffer else { throw Failure("Could not allocate the crop fixture.") }
        let frame = CGRect(x: -100, y: 20, width: 100, height: 50)
        let region = CGRect(x: 900, y: 100, width: 300, height: 400)
        let result = try await HybridToolkit.zoomCrop(pixelBuffer: buffer, normalizedRect: region,
                                                      screenFrame: frame, query: nil, holoMode: .single)
        let decoded = try JSONDecoder().decode(ToolResult.self, from: JSONEncoder().encode(result))
        guard decoded.ok, decoded.groundedPoint == nil, let crop = decoded.zoomCrop,
              crop.pixelRect == CGRect(x: 180, y: 10, width: 20, height: 40),
              CIImage(data: crop.jpeg)?.extent.size == CGSize(width: 40, height: 80) else {
            throw Failure("Crop clipping, scaling or serialization failed.")
        }
    }
}
