import ApplicationServices
import AppKit
import AVFoundation
import Speech
import Foundation
import MachCore
import Metal

struct AgentError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

func metalDevice() throws -> MTLDevice {
    guard let device = MTLCreateSystemDefaultDevice() else { throw AgentError("No Metal device is available.") }
    return device
}

func requireCapture() throws {
    guard CGPreflightScreenCaptureAccess() else {
        throw AgentError("Screen Recording access is required. Check Privacy & Security in System Settings.")
    }
}

/// Launch Services may insert a process serial number before the command.
/// Only consume it at the start, never inside a prompt or file name.
struct LaunchRequest {
    let command: String
    let options: ArraySlice<String>

    init(_ arguments: [String]) {
        let args = arguments.drop(while: { $0.hasPrefix("-psn_") })
        command = args.first ?? "hud"
        options = args.dropFirst()
    }
}

private let usage = """
Slipstream (mach-agent) — Native macOS local-first desktop steering & MCP server

mach-agent                 Open the Slipstream capsule
mach-agent --help          List commands
mach-agent check-perms
mach-agent doctor [--json] [--live-check]
mach-agent mcp [--print-config [claude|codex|cursor|gemini|all]]
mach-agent overlay-demo [--duration 5]
mach-agent cursor-demo [--duration <seconds>]
mach-agent hud [--holo-mode single|foveated] [--push-dashboard] [--push-pipeline]
               [--thinking-escalation | --no-thinking-escalation] [--thinking] [--local-only] [--max-steps 25]
               [--cursor-speed deliberate|balanced|fast|instant] [--json-report <path>] [--quiet-ms 1500]
mach-agent complete-goal --goal <instruction> [--max-steps 25] [--execute] [--local-only]
                         [--thinking-escalation | --no-thinking-escalation] [--thinking] [--json-report <path>] [--quiet-ms 1500]
                         [--holo-mode single|foveated] [--window-title <substring>]
                         [--cursor-speed deliberate|balanced|fast|instant] [--push-dashboard] [--push-pipeline]
mach-agent stability [--duration <seconds>] [--fps <60...120>] [--push-dashboard]
mach-agent react [--window-title <substring>] [--duration <seconds>] [--fps <60...120>]
                 [--min-reclick-ms <ms>] [--header-mask-px <pixels>] [--push-dashboard] [--dry-run]
mach-agent inspect [--accurate]
mach-agent route --prompt <instruction> [--execute] [--local-only] [--thinking]
                 [--share-screen] [--push-dashboard] [--persist-experience] [--push-pipeline]
                 [--holo-mode single|foveated]
mach-agent assist --prompt <instruction> [--local-only] [--thinking] [--share-screen] [--push-dashboard]
                  [--holo-mode single|foveated] [--push-pipeline]
mach-agent voice [--execute] [--local-only] [--duration <seconds>] [--push-dashboard]
                 [--thinking] [--share-screen]
                 [--audio-file <path> [--chunk-ms 20]] [--locale en-US]
mach-agent self-test

mcp runs Slipstream's native Swift MCP JSON-RPC 2.0 server over stdio (stdout strictly clean).
Use --print-config [claude|codex|cursor|gemini|all] to print copy-paste client configs.
doctor checks Apple Silicon/Metal readiness, macOS TCC permissions, live AX/ScreenCaptureKit,
optional local Holo helper, Keychain/BYOK credential readiness (secrets never printed), and
synthetic coordinate/parser self-checks. Pass --json or --live-check as needed.
react posts live clicks on the main display unless scoped to a window or run with --dry-run.
Defaults are 30 seconds, 120 fps, 80 ms for same-place reacquisition and no header mask.
--roi-inset-top is an alias for --header-mask-px. Physical input pauses live actions.
Press Escape twice within one second to cancel. Ctrl+C also stops a dry run.
route, voice and complete-goal preview one action until --execute is supplied.
complete-goal re-observes the frontmost window after each action. Use "then" between
explicit steps. --window-title requires a matching focused window and pins that window.
Goal planning in complete-goal and HUD sessions may send the objective, notes, visible
text, app names and a window image (main display for a windowless app) to your configured
provider, even during preview. Use --local-only to keep inference on this Mac. Complex tasks
and recovery enable thinking on deepseek-flash by default. --no-thinking-escalation disables
automatic escalation. --thinking forces thinking. The default model is deepseek-flash.
--json-report replaces the named file with the latest trace including UI text and notes.
Holo defaults to single mode with a 1280 px maximum side. Foveated mode is experimental.
cursor-demo shows four simulated clicks over four seconds without sending any input.
Live goals default to fast cursor feedback. Use instant to disable the overlay.
react never starts a cursor overlay.
For semantic commands --push-dashboard logs only. --push-pipeline also writes stage timings.
assist always previews. Repeat --prompt to reuse a session and its tracked controls.
route, assist and voice keep experience in memory by default. --persist-experience
writes verified click records, prompts and titles to ~/.cache/project-mach/experience.json.
The Slipstream capsule starts in Collaborate and remembers your mode. Teach only guides.
Observe watches locally. Control, Collaborate, Execute and Background may act. Cmd+, opens Settings.
Control+Space toggles the HUD. Control+Option+D toggles voice. Stop or hiding the HUD cancels the task.
Choose a mode, model speed and cursor speed in the menu bar. Live goals yield for 1500 ms
of physical idle by default. Say or type "continue" to request an earlier target check.
overlay-demo shows the capsule, orb and annotations without sending input.
stability measures the main display for 30 seconds at up to 60 fps by default.
Local recognition can use the focused window and loopback Holo. For route, assist and voice, cloud fallback sends
the prompt only unless --share-screen (or --share-roi) also allows UI labels and an
image crop, potentially the entire focused window. --local-only disables cloud fallback.
voice listens for 30 seconds by default. Say stop, wait, cancel, halt, abort or hold on
to interrupt. --audio-file feeds an existing recording without opening the microphone.
self-test checks Metal, routing, action parsing, MCP/doctor, safety policies and voice checks with synthetic data.
"""

struct ReactOptions {
    var windowTitle: String?
    var duration = 30.0
    var fps = 120
    var minReclickMs = 80
    var inset = 0
    var push = false
    var dryRun = false

    init(_ args: ArraySlice<String>) throws {
        var options = args
        while let option = options.popFirst() {
            func value() throws -> String {
                guard let v = options.popFirst(), !v.hasPrefix("--"),
                      !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else { throw AgentError("Missing value for \(option)") }
                return v
            }
            switch option {
            case "--window-title":
                windowTitle = try value()
            case "--duration":
                guard let n = Double(try value()), n.isFinite, n > 0 else {
                    throw AgentError("Duration must be positive and finite.")
                }
                duration = n
            case "--fps":
                guard let n = Int(try value()), (60...120).contains(n) else {
                    throw AgentError("FPS must be an integer from 60 to 120.")
                }
                fps = n
            case "--min-reclick-ms":
                guard let n = Int(try value()), n >= 0 else { throw AgentError("Invalid re-click delay.") }
                minReclickMs = n
            case "--header-mask-px", "--roi-inset-top":
                guard let n = Int(try value()), n >= 0 else { throw AgentError("Invalid top inset.") }
                inset = n
            case "--push-dashboard": push = true
            case "--dry-run": dryRun = true
            default: throw AgentError("Unknown react option \(option)")
            }
        }
    }
}

private func run(_ command: String, _ options: ArraySlice<String>) async throws {
    switch command {
    case "help", "--help", "-h": print(usage)
    case "check-perms" where options.isEmpty:
        let permissions = [
            "screenRecording": CGPreflightScreenCaptureAccess(),
            "accessibility": AXIsProcessTrusted(),
            "postEvents": CGPreflightPostEventAccess(),
            "listenEvents": CGPreflightListenEventAccess(),
            "microphone": AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            "speechRecognition": SFSpeechRecognizer.authorizationStatus() == .authorized,
            "voiceUsageDescriptions": ["NSMicrophoneUsageDescription", "NSSpeechRecognitionUsageDescription"]
                .allSatisfy { Bundle.main.object(forInfoDictionaryKey: $0) is String }
        ]
        let json = try JSONSerialization.data(withJSONObject: permissions, options: [.sortedKeys])
        print(String(decoding: json, as: UTF8.self))
    case "mcp":
        try await runMCP(options)
    case "doctor":
        try await runDoctor(options)
    case "cursor-demo":
        try await cursorDemo(options)
    case "react":
        let config = try ReactOptions(options)
        guard #available(macOS 26.0, *) else { throw AgentError("Metal 4 requires macOS 26 or later.") }
        try await react(config)
    case "inspect" where options.isEmpty || options.elementsEqual(["--accurate"]):
        try await inspectDesktop(accurate: !options.isEmpty)
    case "assist", "route", "voice", "complete-goal":
        try await runSemantic(try SemanticOptions(command: command, arguments: options))
    case "stability":
        try await runStability(options)
    case "self-test" where options.isEmpty:
        guard #available(macOS 26.0, *) else { throw AgentError("Metal 4 requires macOS 26 or later.") }
        try checkPerception(device: metalDevice())
        try checkVisionCoordinates()
        try checkExperience()
        try await checkAppSettings()
        try await checkHoloHelper()
        try await checkDesktopApp()
        try checkInputGuard()
        try await checkTakeover()
        try await checkOverlay()
        try await checkCaptureIsolation()
        try checkClarification()
        try checkGroundingPayloads()
        try await checkCursorOverlay()
        try checkGoalPlanning()
        try checkGrammar()
        try await checkObserver()
        try await checkNativeActions()
        try checkCoherence()
        try await checkSemantics()
        try await checkSlipstreamIntegration()
        try MemoryStoreCheck.run()
        try SkillEngineCheck.run()
        try ThreadAndMenuCheck.run()
        try HybridToolkitCheck.run()
        try PersistencePolicyCheck.run()
        try GoalAuditorCheck.run()
        try await LivingUICheck.run()
        try await FastPipelineCheck.run()
        try await FileAndWebToolsCheck.run()
        try await CreativeMediaCheck.run()
        try SuperSkillsCheck.run()
        try await SmoothCursorCheck.run()
        try await SmoothHUDCheck.run()
        try await VoiceAndOverlayCheck.run()
        try RealWorldSuiteCheck.run()
        try await checkMCPAndDoctor()
        try await checkPhaseABFeatures()
    default: throw AgentError("Unknown command or options for \(command). Run mach-agent --help.")
    }
}

do {
    let request = LaunchRequest(Array(CommandLine.arguments.dropFirst()))
    let command = request.command
    let options = request.options
    if command == "hud" {
        try runHUD(options)
    } else if command == "overlay-demo" {
        try runOverlayDemo(options)
    } else {
        // Initialize the AppKit window-server connection on the main thread
        // before the first asynchronous hit test, without activating this CLI.
        if command == "cursor-demo" || (command == "complete-goal" && options.contains("--execute")) {
            _ = NSApplication.shared.setActivationPolicy(.accessory)
        } else if command == "self-test" || command == "complete-goal" || options.contains("--execute") || command == "react" {
            _ = NSApplication.shared
        }
        try await run(command, options)
    }
} catch let error as InputGuardBlocked {
    var issue: [String: Any] = ["event": "input-blocked", "reason": error.reason]
    issue["occludingOwner"] = error.occludingOwner
    issue["occludingPID"] = error.occludingPID
    if var data = try? JSONSerialization.data(withJSONObject: issue, options: .sortedKeys) {
        data.append(10)
        FileHandle.standardError.write(data)
    }
    exit(EXIT_FAILURE)
} catch {
    FileHandle.standardError.write(Data("mach-agent: \(error.localizedDescription)\n".utf8))
    exit(EXIT_FAILURE)
}
