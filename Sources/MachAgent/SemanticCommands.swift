import Darwin
import Foundation
import MachCore
import MachShared
import Synchronization

struct SemanticOptions: Sendable {
    let command: String
    var prompts: [String] = []
    var execute = false
    var localOnly = false
    var thinking = false
    var share = true
    var push = false
    var pushPipeline = false
    var holoMode = GroundingMode.defaultMode
    var cursorSpeed = CursorSpeed.fast
    var goal: String?
    var maxSteps = 40
    var quietMs = 1500
    var thinkingEscalation = true
    var reportURL: URL?
    var windowTitle: String?
    var persist = false
    var duration: Double?
    var file: URL?
    var chunkMs = 20
    var locale = Locale(identifier: "en-US")

    init(command: String, arguments: ArraySlice<String>) throws {
        self.command = command
        let goals = command == "complete-goal" || command == "hud"
        var args = arguments
        while let option = args.popFirst() {
            func value() throws -> String {
                guard let value = args.popFirst(), !value.hasPrefix("--"),
                      !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw AgentError("Missing value for \(option).")
                }
                return value
            }
            switch option {
            case "--prompt" where command == "assist" || command == "route": prompts.append(try value())
            case "--goal" where command == "complete-goal" && goal == nil: goal = try value()
            case "--window-title" where command == "complete-goal": windowTitle = try value()
            case "--thinking-escalation" where goals: thinkingEscalation = true
            case "--no-thinking-escalation" where goals: thinkingEscalation = false
            case "--quiet-ms" where goals:
                guard let ms = Int(try value()), (0...60_000).contains(ms) else {
                    throw AgentError("--quiet-ms must be between 0 and 60000.")
                }
                quietMs = ms
            case "--json-report" where goals:
                reportURL = URL(fileURLWithPath: (try value() as NSString).expandingTildeInPath)
            case "--max-steps" where goals:
                guard let n = Int(try value()), n > 0 else { throw AgentError("--max-steps must be a positive integer.") }
                maxSteps = n
            case "--cursor-speed" where goals:
                guard let speed = CursorSpeed(rawValue: try value()) else {
                    throw AgentError("--cursor-speed must be deliberate, balanced, fast or instant.")
                }
                cursorSpeed = speed
            case "--holo-mode":
                guard let mode = GroundingMode(rawValue: try value()) else {
                    throw AgentError("--holo-mode must be single or foveated.")
                }
                holoMode = mode
            case "--execute" where command != "assist" && command != "hud": execute = true
            case "--local-only": localOnly = true
            case "--thinking": thinking = true
            case "--share-screen", "--share-roi": share = true
            case "--push-dashboard": push = true
            case "--push-pipeline": pushPipeline = true
            case "--persist-experience": persist = true
            case "--duration" where command == "voice":
                guard let seconds = Double(try value()), seconds.isFinite, seconds > 0 else {
                    throw AgentError("Voice duration must be positive and finite.")
                }
                duration = seconds
            case "--audio-file" where command == "voice":
                file = URL(fileURLWithPath: try value())
            case "--chunk-ms" where command == "voice":
                guard let ms = Int(try value()), (1...1000).contains(ms) else {
                    throw AgentError("Audio chunk size must be between 1 and 1000 ms.")
                }
                chunkMs = ms
            case "--locale" where command == "voice":
                locale = Locale(identifier: try value())
            default: throw AgentError("Unsupported \(command) option \(option).")
            }
        }
        if command == "complete-goal", goal == nil { throw AgentError("complete-goal requires --goal.") }
        if ["assist", "route"].contains(command), prompts.isEmpty { throw AgentError("\(command) requires --prompt.") }
        if file == nil && arguments.contains("--chunk-ms") { throw AgentError("--chunk-ms requires --audio-file.") }
    }

    var configuration: GoalConfiguration {
        var config = GoalConfiguration()
        config.maxSteps = maxSteps
        config.cursorSpeed = cursorSpeed
        config.quietMs = quietMs
        config.execute = execute
        config.localOnly = localOnly
        config.thinkingEscalation = thinkingEscalation
        config.thinking = thinking
        config.windowTitle = windowTitle
        config.mode = holoMode
        config.pushDashboard = push
        config.pushPipeline = pushPipeline
        config.reportURL = reportURL
        return config
    }
}

private func output(_ fields: [String: Any]) {
    guard var data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return }
    data.append(10)
    FileHandle.standardOutput.write(data)
}

private struct DecisionOutput: Encodable {
    let tier: String
    let action: String
    let detail: String
    let executed: Bool
    let resolvedLocally: Bool
    let latencyMs: Double
    let confidence: Double
    let localResolutionPct: Double
    let experienceHits: Int
    let experienceSpeedup: Double?
    let ttftMs: Double?
    let totalMs: Double?
    let firstActionMs: Double?
    let elementID: Int?
    let holoMode: String?
    let coarseMs: Double?
    let fineMs: Double?
}

private func decide(_ prompt: String, options: SemanticOptions, router: AdaptiveRouter,
                    input: NativeInputController, lease: InputLease) async throws {
    guard !input.aborted else { throw CancellationError() }
    guard input.valid(lease) else {
        output(["event": "discarded", "reason": "Input changed before planning."])
        return
    }
    let destination = options.execute ? try DesktopStateEngine.frontmost() : nil
    let result = try await router.route(prompt: prompt, localOnly: options.localOnly, thinking: options.thinking,
                                        shareScreen: options.share, pushDashboard: options.push,
                                        holoMode: options.holoMode, pushPipeline: options.pushPipeline)
    try Task.checkCancellation()
    guard !input.aborted else { throw CancellationError() }
    let executed: Bool
    if options.execute {
        do {
            executed = try await input.withLease(lease) {
                try await router.execute(result, using: input, expectedContext: destination)
            }
        } catch where !input.valid(lease) && !input.aborted {
            output(["event": "discarded", "reason": "Physical input invalidated this proposal."])
            return
        }
    } else { executed = false }
    writeDecision(result, executed: executed)
}

private func writeDecision(_ result: RouteDecision, executed: Bool) {
    let telemetry = DecisionOutput(tier: result.tier.rawValue, action: result.action.description,
                                   detail: result.detail, executed: executed, resolvedLocally: result.resolvedLocally,
                                   latencyMs: result.latencyMs, confidence: result.confidence,
                                   localResolutionPct: result.localResolutionPct, experienceHits: result.experienceHits,
                                   experienceSpeedup: result.experienceSpeedup, ttftMs: result.ttftMs,
                                   totalMs: result.totalMs, firstActionMs: result.firstActionMs,
                                   elementID: result.elementID, holoMode: result.holoMode?.rawValue,
                                   coarseMs: result.coarseMs, fineMs: result.fineMs)
    writeTelemetry(telemetry)
}

private func writeTelemetry(_ telemetry: some Encodable) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    guard var data = try? encoder.encode(telemetry) else { return }
    data.append(10)
    FileHandle.standardOutput.write(data)
}

@MainActor
func runSemantic(_ options: SemanticOptions) async throws {
    let liveCursor = options.goal != nil && options.execute && options.cursorSpeed != .instant
    let overlay = liveCursor ? SlipstreamCursorOverlay(cursorSpeed: options.cursorSpeed) : nil
    let screenOverlay = (options.goal != nil && options.execute) ? SlipstreamOverlayEngine() : nil
    defer {
        overlay?.close()
        screenOverlay?.close()
    }
    let env = ProcessInfo.processInfo.environment
    let memoryDir = env["SLIPSTREAM_MEMORY_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
    let skillsDir = env["SLIPSTREAM_SKILLS_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
    let memoryStore = memoryDir.map { MemoryStore(directory: $0) } ?? MemoryStore(directory: nil)
    let skillEngine = SkillEngine(learnedDirectory: skillsDir)
    let input = NativeInputController(overlay: overlay)
    let router = AdaptiveRouter(experienceCache: ExperienceCache(file: options.persist ? ExperienceCache.defaultURL : nil))
    if options.execute { try input.startMonitoring() }
    defer { input.stopMonitoring() }
    let signals = [SIGINT, SIGTERM].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .userInteractive))
        source.setEventHandler { input.abort() }
        source.resume()
        return source
    }
    defer {
        for source in signals { source.cancel() }
        signal(SIGINT, SIG_DFL)
        signal(SIGTERM, SIG_DFL)
    }
    let worker = Task {
        if let goal = options.goal {
            do {
                var configuration = options.configuration
                configuration.memoryStore = memoryStore
                configuration.session = memoryStore.session
                configuration.skillEngine = skillEngine
                configuration.overlay = screenOverlay
                if env["SLIPSTREAM_GAUNTLET"] == "1" || env["SLIPSTREAM_REALWORLD"] == "1" {
                    configuration.onApproval = { command in
                        let lower = command.lowercased()
                        let forbidden = ["sudo ", "rm -rf /", "rm -rf ~", "diskutil", "shutdown", "reboot", "mkfs", "dd if="]
                        return !forbidden.contains(where: lower.contains)
                    }
                }
                configuration.onStatus = { status in output(["event": "status", "message": status]) }
                let stop = try await CoherentAgentEngine.run(goal: goal, options: configuration,
                    router: router, input: input) { step in writeTelemetry(step) }
                output(["event": "goal-ended", "reason": stop.rawValue])
            } catch where input.aborted {
                output(["event": "goal-ended", "reason": "takeover"])
            }
        } else if options.command == "voice" {
            try await listen(options: options, router: router, input: input)
        } else {
            let requests = options.prompts.map { ($0, input.lease()) }
            for (prompt, lease) in requests {
                try await decide(prompt, options: options, router: router, input: input, lease: lease)
            }
        }
    }
    // The input gate closes synchronously on takeover. This watcher also
    // cancels expensive in-flight work and wakes an idle transcript consumer.
    let watcher = Task {
        while !input.aborted { try await Task.sleep(for: .milliseconds(5)) }
        worker.cancel()
    }
    let result = await worker.result
    watcher.cancel()
    await router.close()
    if !input.aborted {
        try result.get()
        await overlay?.finishFeedback()
    }
}

private func listen(options: SemanticOptions, router: AdaptiveRouter, input: NativeInputController) async throws {
    let (commands, sink) = AsyncThrowingStream<(String, InputLease), Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let latency = Mutex<Double?>(nil)
    let speech = SpeechEngine(locale: options.locale, onAbort: { input.abort() }, onInterrupt: { ms in
        latency.withLock { $0 = ms }
        sink.finish()
    })
    let partial: @Sendable (String) -> Void = { text in
        if !input.aborted { output(["event": "partial", "text": text]) }
    }
    let final: @Sendable (String) -> Void = { text in
        guard !input.aborted, !SpeechEngine.isInterruption(text) else { return }
        let command = text.trimmingCharacters(in: CharacterSet(charactersIn: ".!? \n"))
        guard !command.isEmpty else { return }
        if command.lowercased() == "continue" { input.requestContinue() }
        // A new utterance after a quiet interval gets a fresh lease. Never
        // renew a buffered command whose authorization has expired.
        input.resumeIfIdle(quietMs: options.quietMs)
        sink.yield((command, input.lease()))
    }
    let producer = Task {
        do {
            if let file = options.file {
                try await speech.recognizeAudioFile(url: file, chunkMs: options.chunkMs,
                                                    onPartial: partial, onFinal: final)
                sink.finish()
            } else {
                try await speech.start(onPartial: partial, onFinal: final, onError: { sink.finish(throwing: $0) })
                output(["event": "listening", "onDevice": true, "execute": options.execute])
            }
        } catch { sink.finish(throwing: error) }
    }
    let deadline = Task {
        if let seconds = options.duration ?? (options.file == nil ? 30 : nil) {
            try await Task.sleep(for: .seconds(seconds))
            input.abort()
            sink.finish()
        }
    }
    defer {
        producer.cancel()
        deadline.cancel()
        speech.stop()
        sink.finish()
        if let ms = latency.withLock({ $0 }) {
            output(["event": "interrupted", "latencyMs": ms])
            if options.pushPipeline {
                DashboardClient.shared.recordPipelineStage(id: "speech-interrupt", measuredMs: ms,
                    note: "Matching transcript callback to input abort, excluding recognition delay")
            } else if options.push {
                DashboardClient.shared.postSync(path: "/api/log", payload: [
                    "agent": "mach-agent", "kind": "info", "title": "Voice interrupted",
                    "message": String(format: "Callback to abort %.3f ms", ms)
                ])
            }
        }
    }
    for try await (text, lease) in commands {
        if input.yielded {
            output(["event": "status", "message": "Waiting for mouse to stop moving"])
            try await input.resumeWhenIdle(quietMs: options.quietMs)
        }
        if text.lowercased() == "continue" { continue }
        try await decide(text, options: options, router: router, input: input, lease: lease)
    }
}
