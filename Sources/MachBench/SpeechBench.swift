// SpeechBench.swift — Benchmark E: reproducible on-device streaming speech + barge-in.
//
// 6 canonical commands are synthesised with /usr/bin/say (fixed voice/rate, 16 kHz mono), then
// streamed in real-time-paced 20 ms PCM chunks into SFSpeechAudioBufferRecognitionRequest with
// requiresOnDeviceRecognition = true and partial results on. Chunk k (covering audio
// [20k, 20k+20) ms) is appended at stream start + 20(k+1) ms, exactly like a live mic buffer.
//
// TCC: a bare command-line binary that calls SFSpeechRecognizer.requestAuthorization is killed
// (no NSSpeechRecognitionUsageDescription). speech-e therefore re-launches itself inside a
// generated, ad-hoc-signed MachBenchSpeech.app next to the executable (Package.swift untouched).

import Foundation
import AppKit
import AVFoundation
import Speech
import MachShared

let speechWrapperBundleID = "dev.projectmach.machbench.speech"

struct SpeechOptions {
    var repeats = 3
    var voice = "Samantha"
    var rate = 180
    var noWrapper = false
    var runTag = "measured"
    var pushDashboard = false
    var outPath: String? = nil
    var cwd: String? = nil
    var statusFile: String? = nil
    var productionPath = false
    var audioDir: String? = nil
    var passthrough: [String] = []
}

struct SpeechCommandSpec: Codable {
    let id: Int
    let text: String
    let category: String      // shortcut | local-control | grounding | interrupt | complex
    let expectedIntent: String
    var file = ""
    var durationMs: Double = 0
    var onsetMs: Double = 0   // leading silence before speech energy
    var lastVoicedMs: Double? = nil // last 10 ms voiced window (populated in --production-path mode)
}

struct SpeechTrial: Codable {
    let commandId: Int
    let repeatIndex: Int
    var transcript = ""
    var partials = 0
    var firstPartialMs: Double? = nil        // speech onset → first partial
    var interruptMs: Double? = nil           // speech onset → first partial containing stop/wait/cancel
    var finalAfterAudioEndMs: Double? = nil  // audio end → isFinal
    var routeMs: Double? = nil               // router cost on the final transcript
    var finalPlusRouteMs: Double? = nil
    var earliestCorrectIntentMs: Double? = nil // relative to audio end (negative = before audio ended)
    // Production-path adaptive-endpointing breakdown (nil in legacy endAudio() mode)
    var lastVoicedFromOnsetMs: Double? = nil     // speech onset → last voiced 20 ms chunk
    var endpointAfterLastVoicedMs: Double? = nil // last voiced chunk → adaptive endpoint commitment
    var onsetToEndpointMs: Double? = nil         // speech onset → adaptive endpoint commitment
    var endpointToFinalMs: Double? = nil         // endpoint commitment → recognizer isFinal
    var localParseMs: Double? = nil              // committed transcript → local command parse
    var lastVoicedToParseMs: Double? = nil       // last voiced chunk → local command parse complete
    var endpointReason: String? = nil            // vad_silence_settled | stable_fallback | recognizer_final | timeout
    var intent = ""
    var intentCorrect = false
    var wordAccuracyPct: Double = 0
    var error: String? = nil
}

struct SpeechReport: Codable {
    let suite: String
    let benchmark: String
    let timestamp: String
    let runTag: String
    let status: String
    let note: String
    let recognizer: [String: String]
    let synthesis: [String: String]
    let commands: [SpeechCommandSpec]
    let speechPartial: LatencyStats?
    let speechInterrupt: LatencyStats?
    let speechSimple: LatencyStats?
    let finalAfterAudioEndAll: LatencyStats?
    let complexFinalPlusRoute: LatencyStats?
    // Production-path adaptive-endpointing summary stats (nil in legacy endAudio() mode)
    var benchmarkMode: String? = nil
    var voicedDuration: LatencyStats? = nil
    var endpointAfterLastVoiced: LatencyStats? = nil
    var lastVoicedToCommandParse: LatencyStats? = nil
    var localCommandParse: LatencyStats? = nil
    let wordAccuracyPct: Double
    let intentAccuracyPct: Double
    let methodology: [String]
    let trials: [SpeechTrial]
}

// MARK: - Entry point (wrapper handling)

func runSpeechBenchmark(_ opts: SpeechOptions) -> Never {
    let inWrapper = Bundle.main.bundleIdentifier == speechWrapperBundleID
    if !inWrapper && !opts.noWrapper {
        exit(relaunchInSpeechWrapper(opts))
    }
    if let cwd = opts.cwd { FileManager.default.changeCurrentDirectoryPath(cwd) }
    let runner = SpeechRunner(options: opts)
    MainActor.assumeIsolated {
        runHeadlessAppTask {
            let code = await runner.run()
            if let f = opts.statusFile { try? "\(code)".write(toFile: f, atomically: true, encoding: .utf8) }
            return code
        }
    }
}

/// Build/refresh MachBenchSpeech.app around the current executable and run speech-e inside it
/// via LaunchServices, mirroring its stdout/stderr live. Returns the inner exit code.
private func relaunchInSpeechWrapper(_ opts: SpeechOptions) -> Int32 {
    let fm = FileManager.default
    guard let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return 2 }
    let app = exe.deletingLastPathComponent().appendingPathComponent("MachBenchSpeech.app")
    let macos = app.appendingPathComponent("Contents/MacOS")
    let dest = macos.appendingPathComponent("mach-bench")
    if !fm.contentsEqual(atPath: exe.path, andPath: dest.path) {
        benchLog("speech-e", "building wrapper \(app.path) (a new binary changes the code signature — macOS may ask for Speech Recognition access again)")
        try? fm.removeItem(at: app)
        do {
            try fm.createDirectory(at: macos, withIntermediateDirectories: true)
            try fm.copyItem(at: exe, to: dest)
            let plist: [String: Any] = [
                "CFBundleIdentifier": speechWrapperBundleID, "CFBundleExecutable": "mach-bench",
                "CFBundleName": "MachBenchSpeech", "CFBundleDisplayName": "Mach Bench Speech",
                "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "1.0", "CFBundleVersion": "1",
                "LSUIElement": true, "LSMinimumSystemVersion": "15.0",
                "NSSpeechRecognitionUsageDescription": "Project Mach Benchmark E transcribes synthesised test commands on-device to measure speech latency.",
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: app.appendingPathComponent("Contents/Info.plist"))
            let sign = Process()
            sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            sign.arguments = ["--force", "--sign", "-", app.path]
            sign.standardError = FileHandle.nullDevice
            try sign.run(); sign.waitUntilExit()
            guard sign.terminationStatus == 0 else { benchLog("speech-e", "codesign failed"); return 2 }
        } catch {
            benchLog("speech-e", "wrapper build failed: \(error)")
            return 2
        }
    }

    let tmp = fm.temporaryDirectory.appendingPathComponent("mach-speech-\(getpid())")
    try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
    let outF = tmp.appendingPathComponent("stdout.log"), errF = tmp.appendingPathComponent("stderr.log")
    let status = tmp.appendingPathComponent("status")
    fm.createFile(atPath: outF.path, contents: nil); fm.createFile(atPath: errF.path, contents: nil)

    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = ["-W", "-n", "--stdout", outF.path, "--stderr", errF.path, app.path, "--args", "speech-e",
                   "--cwd", fm.currentDirectoryPath, "--status-file", status.path] + opts.passthrough
    do { try p.run() } catch { benchLog("speech-e", "open failed: \(error)"); return 2 }

    // Mirror output live.
    let outH = try? FileHandle(forReadingFrom: outF), errH = try? FileHandle(forReadingFrom: errF)
    func pump() {
        if let d = outH?.readDataToEndOfFile(), !d.isEmpty { FileHandle.standardOutput.write(d) }
        if let d = errH?.readDataToEndOfFile(), !d.isEmpty { FileHandle.standardError.write(d) }
    }
    while p.isRunning { pump(); usleep(100_000) }
    pump()
    let code = Int32((try? String(contentsOf: status, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 2
    try? fm.removeItem(at: tmp)
    return code
}

// MARK: - Runner

final class SpeechRunner: @unchecked Sendable {
    let opts: SpeechOptions
    init(options: SpeechOptions) { opts = options }

    static let commandSpecs: [SpeechCommandSpec] = [
        .init(id: 1, text: "Save", category: "shortcut", expectedIntent: "shortcut"),
        .init(id: 2, text: "Scroll down", category: "local-control", expectedIntent: "scroll"),
        .init(id: 3, text: "Click the Export PDF button", category: "grounding", expectedIntent: "ground"),
        .init(id: 4, text: "Stop", category: "interrupt", expectedIntent: "interrupt"),
        .init(id: 5, text: "Wait, cancel that", category: "interrupt", expectedIntent: "interrupt"),
        .init(id: 6, text: "Open Safari and search for Apple M6 benchmarks", category: "complex", expectedIntent: "complex"),
    ]

    static func words(_ s: String) -> [String] {
        s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// Minimal intent router used for timing the "routed command" step.
    static func route(_ text: String) -> String {
        let w = words(text)
        let set = Set(w)
        if !set.isDisjoint(with: ["stop", "wait", "cancel"]) && w.count <= 4 { return "interrupt" }
        if w.first == "open" && w.count > 3 { return "complex" }
        if set.contains("scroll") { return "scroll" }
        if w.first == "click" || w.first == "press" { return "ground" }
        if w == ["save"] { return "shortcut" }
        return "unknown"
    }

    static func wordAccuracy(_ ref: String, _ hyp: String) -> Double {
        let r = words(ref), h = words(hyp)
        guard !r.isEmpty else { return 0 }
        var d = Array(0...h.count)
        for i in 1...r.count {
            var prev = d[0]; d[0] = i
            for j in stride(from: 1, through: h.count, by: 1) {
                let tmp = d[j]
                d[j] = min(d[j] + 1, d[j - 1] + 1, prev + (r[i - 1] == h[j - 1] ? 0 : 1))
                prev = tmp
            }
        }
        return max(0, 1 - Double(d[h.count]) / Double(r.count)) * 100
    }

    func run() async -> Int32 {
        var auth = SFSpeechRecognizer.authorizationStatus()
        if auth == .notDetermined {
            benchLog("speech-e", "requesting Speech Recognition access (approve 'Mach Bench Speech' in the macOS prompt)…")
            final class Box: @unchecked Sendable { let lock = NSLock(); var value: SFSpeechRecognizerAuthorizationStatus? }
            let box = Box()
            SFSpeechRecognizer.requestAuthorization { s in box.lock.withLock { box.value = s } }
            let deadline = MachClock.nowNanos() + 120_000_000_000 // user has 2 minutes to answer the prompt
            while MachClock.nowNanos() < deadline, box.lock.withLock({ box.value }) == nil {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            auth = box.lock.withLock { box.value } ?? .notDetermined
        }
        guard auth == .authorized else {
            let msg = """
            Speech Recognition access is \(auth == .denied ? "DENIED" : auth == .restricted ? "RESTRICTED" : "not granted") for Mach Bench Speech (\(speechWrapperBundleID)).
            Fix: System Settings › Privacy & Security › Speech Recognition → enable "Mach Bench Speech", then re-run `mach-bench speech-e`.
            (To re-trigger the prompt: tccutil reset SpeechRecognition \(speechWrapperBundleID))
            """
            print(msg)
            _ = writeBenchJSON(emptyReport(status: "skipped", note: msg), outPath: opts.outPath, prefix: "benchE")
            return 3
        }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) else {
            print("en-US SFSpeechRecognizer unavailable"); return 2
        }
        guard recognizer.supportsOnDeviceRecognition else {
            let msg = "On-device recognition is not supported for en-US on this Mac (download the Siri/Dictation language assets)."
            print(msg)
            _ = writeBenchJSON(emptyReport(status: "error", note: msg), outPath: opts.outPath, prefix: "benchE")
            return 2
        }
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInteractive
        recognizer.queue = q

        // Synthesis (or load recorded audio from --audio-dir if supplied).
        let productionMode = opts.productionPath
            || ProcessInfo.processInfo.environment["MACH_SPEECH_PRODUCTION_PATH"] == "1"
        let voice = voiceAvailable(opts.voice) ? opts.voice : nil
        var specs = Self.commandSpecs
        var buffers: [AVAudioPCMBuffer] = []
        for i in specs.indices {
            let loaded: (path: String, buf: AVAudioPCMBuffer)?
            if let dir = opts.audioDir, let recorded = findRecordedAudio(in: dir, commandId: specs[i].id),
               let buf = loadPCM(recorded) {
                loaded = (recorded, buf)
            } else {
                let path = "/tmp/mach-speech-\(specs[i].id).aiff"
                var args = ["-r", "\(opts.rate)", "--data-format=BEI16@16000", "-o", path, specs[i].text]
                if let voice { args = ["-v", voice] + args }
                let say = Process()
                say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
                say.arguments = args
                do { try say.run(); say.waitUntilExit() } catch { print("say failed: \(error)"); return 2 }
                guard say.terminationStatus == 0, let buf = loadPCM(path) else { print("could not synthesise '\(specs[i].text)'"); return 2 }
                loaded = (path, buf)
            }
            guard let (path, buf) = loaded else { return 2 }
            specs[i].file = path
            specs[i].durationMs = round3(Double(buf.frameLength) / buf.format.sampleRate * 1000)
            specs[i].onsetMs = round3(onsetMs(buf))
            if productionMode {
                specs[i].lastVoicedMs = round3(lastVoicedOffsetMs(buf))
            }
            buffers.append(buf)
        }
        let modeNote = productionMode ? " [production-path adaptive endpointer]" : ""
        benchLog("speech-e", "prepared \(specs.count) commands with voice \(voice ?? "system default") @ \(opts.rate) wpm\(modeNote)")

        var trials: [SpeechTrial] = []
        for rep in 0..<opts.repeats {
            for (i, spec) in specs.enumerated() {
                let t: SpeechTrial
                if productionMode {
                    t = await runProductionPathTrial(recognizer: recognizer, spec: spec, buffer: buffers[i], repeatIndex: rep)
                    benchLog("speech-e", String(format: "rep %d #%d %-38@ → %-32@ partial %@ endpoint %@ parse %@ %@",
                                                rep, spec.id, "\"\(spec.text)\"" as NSString, "\"\(t.transcript)\"" as NSString,
                                                t.firstPartialMs.map { String(format: "%.0fms", $0) } ?? "-",
                                                t.endpointAfterLastVoicedMs.map { String(format: "%.0fms", $0) } ?? "-",
                                                t.lastVoicedToParseMs.map { String(format: "%.0fms", $0) } ?? "-",
                                                t.intentCorrect ? "✓" : "✗ \(t.intent)"))
                } else {
                    t = await runTrial(recognizer: recognizer, spec: spec, buffer: buffers[i], repeatIndex: rep)
                    benchLog("speech-e", String(format: "rep %d #%d %-48@ → %-40@ partial %@ final+route %@ %@",
                                                rep, spec.id, "\"\(spec.text)\"" as NSString, "\"\(t.transcript)\"" as NSString,
                                                t.firstPartialMs.map { String(format: "%.0fms", $0) } ?? "-",
                                                t.finalPlusRouteMs.map { String(format: "%.0fms", $0) } ?? "-",
                                                t.intentCorrect ? "✓" : "✗ \(t.intent)"))
                }
                trials.append(t)
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }

        func stats(_ xs: [Double]) -> LatencyStats? { xs.isEmpty ? nil : LatencyStats.compute(from: xs) }
        let byId = Dictionary(grouping: trials, by: \.commandId)
        let simpleIds: Set<Int> = [1, 2]
        let baseMethodology: [String] = productionMode ? [
            "Mode: --production-path (--replay-endpoint). Streams 20 ms chunks followed by live trailing silence chunks without manually calling endAudio() at EOF.",
            "Adaptive endpointer (matches SpeechEngine.swift): tracks noise floor [0.0005, 0.018], voiced = RMS > max(0.006, noiseFloor * 3), commits when !transcript.isEmpty && ((silenceMs >= 1150 && stableMs >= 350) || (stableMs >= 2600 && silenceMs >= 200)).",
            "Breakdown: speech onset → last voiced sample (voicedDuration), onset → first partial (speechPartial), last voiced → endpoint commit (endpointAfterLastVoiced), endpoint commit → local command parse (localCommandParse), and last voiced → local command parse (lastVoicedToCommandParse).",
            "speech-interrupt = first partial containing stop/wait/cancel − onset (triggers immediately on partial without waiting for endpointing).",
            "Accuracy: word accuracy = 1 − WER vs reference text; intent accuracy = router(committed/final transcript) == expected intent."
        ] : [
            "Audio: /usr/bin/say, fixed voice/rate, 16 kHz mono 16-bit; onset = first 10 ms window with RMS > 0.01.",
            "Streaming: 20 ms chunks appended at streamStart + 20·(k+1) ms (real-time mic-equivalent pacing, MachClock-scheduled). SFSpeechRecognizer en-US, requiresOnDeviceRecognition = true, shouldReportPartialResults = true, results on a dedicated userInteractive OperationQueue.",
            "speech-partial = first non-empty partial − speech onset (onset = streamStart + onsetMs). Includes ≥20 ms chunk buffering inherent to live capture.",
            "speech-interrupt = first partial containing stop/wait/cancel − onset, over commands 4 and 5.",
            "speech-simple = (isFinal − audio end, after endAudio()) + router time, over commands 1 (Save) and 2 (Scroll down). Note the recognizer is told the utterance ended via endAudio(); a live system would need an endpointer, which adds its own silence timeout.",
            "earliestCorrectIntentMs = first partial whose routed intent is correct, relative to audio end (negative = actionable before speech finished).",
            "Accuracy: word accuracy = 1 − WER vs the synthesis text; intent accuracy = router(final transcript) == expected intent.",
        ]
        let report = SpeechReport(
            suite: "E",
            benchmark: productionMode
                ? "Project Mach — Benchmark E (Production-Path Adaptive Endpointing)"
                : "Project Mach — Benchmark E (On-Device Speech & Voice Interruption)",
            timestamp: ISO8601DateFormatter().string(from: Date()), runTag: opts.runTag, status: "ok", note: "",
            recognizer: ["locale": "en-US", "onDevice": "true", "supportsOnDevice": "\(recognizer.supportsOnDeviceRecognition)"],
            synthesis: ["voice": voice ?? "system default", "rateWpm": "\(opts.rate)", "format": "16 kHz mono 16-bit AIFF", "chunkMs": "20"],
            commands: specs,
            speechPartial: stats(trials.compactMap(\.firstPartialMs)),
            speechInterrupt: stats(trials.filter { [4, 5].contains($0.commandId) }.compactMap(\.interruptMs)),
            speechSimple: productionMode
                ? stats(trials.filter { simpleIds.contains($0.commandId) }.compactMap(\.lastVoicedToParseMs))
                : stats(trials.filter { simpleIds.contains($0.commandId) }.compactMap(\.finalPlusRouteMs)),
            finalAfterAudioEndAll: stats(trials.compactMap(\.finalAfterAudioEndMs)),
            complexFinalPlusRoute: productionMode
                ? stats((byId[6] ?? []).compactMap(\.lastVoicedToParseMs))
                : stats((byId[6] ?? []).compactMap(\.finalPlusRouteMs)),
            benchmarkMode: productionMode ? "production-path" : nil,
            voicedDuration: productionMode ? stats(trials.compactMap(\.lastVoicedFromOnsetMs)) : nil,
            endpointAfterLastVoiced: productionMode ? stats(trials.compactMap(\.endpointAfterLastVoicedMs)) : nil,
            lastVoicedToCommandParse: productionMode ? stats(trials.compactMap(\.lastVoicedToParseMs)) : nil,
            localCommandParse: productionMode ? stats(trials.compactMap(\.localParseMs)) : nil,
            wordAccuracyPct: round3(trials.map(\.wordAccuracyPct).reduce(0, +) / Double(max(1, trials.count))),
            intentAccuracyPct: round3(Double(trials.filter(\.intentCorrect).count) / Double(max(1, trials.count)) * 100),
            methodology: baseMethodology,
            trials: trials)
        let prefix = productionMode ? "benchE-production" : "benchE"
        let path = writeBenchJSON(report, outPath: opts.outPath, prefix: prefix)
        printTable(report, path: path)
        if opts.pushDashboard { push(report) }
        return 0
    }

    private func emptyReport(status: String, note: String) -> SpeechReport {
        SpeechReport(suite: "E", benchmark: "Project Mach — Benchmark E (On-Device Speech & Voice Interruption)",
                     timestamp: ISO8601DateFormatter().string(from: Date()), runTag: opts.runTag, status: status, note: note,
                     recognizer: [:], synthesis: [:], commands: Self.commandSpecs, speechPartial: nil, speechInterrupt: nil,
                     speechSimple: nil, finalAfterAudioEndAll: nil, complexFinalPlusRoute: nil, wordAccuracyPct: 0,
                     intentAccuracyPct: 0, methodology: [], trials: [])
    }

    private func voiceAvailable(_ name: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-v", "?"]
        let pipe = Pipe()
        p.standardOutput = pipe
        guard (try? p.run()) != nil else { return false }
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitUntilExit()
        return out.split(separator: "\n").contains { $0.hasPrefix(name + " ") }
    }

    private func loadPCM(_ path: String) -> AVAudioPCMBuffer? {
        guard let f = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { return nil }
        guard let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)) else { return nil }
        try? f.read(into: buf)
        return buf.frameLength > 0 ? buf : nil
    }

    private func findRecordedAudio(in dir: String, commandId: Int) -> String? {
        let fm = FileManager.default
        for ext in ["wav", "aiff", "aif", "caf", "m4a"] {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent("\(commandId).\(ext)").path
            if fm.isReadableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    private func lastVoicedOffsetMs(_ buf: AVAudioPCMBuffer) -> Double {
        guard let ch = buf.floatChannelData?[0] else { return 0 }
        let win = max(1, Int(buf.format.sampleRate / 100))
        var i = 0
        var lastEnd = 0
        while i + win <= Int(buf.frameLength) {
            var sum: Float = 0
            for k in i..<(i + win) { sum += ch[k] * ch[k] }
            if sqrt(sum / Float(win)) > 0.006 { lastEnd = i + win }
            i += win
        }
        return Double(lastEnd) / buf.format.sampleRate * 1000
    }

    private static func chunkRMS(_ buf: AVAudioPCMBuffer) -> Float {
        guard let ch = buf.floatChannelData?[0], buf.frameLength > 0 else { return 0 }
        var sum: Float = 0
        let count = Int(buf.frameLength)
        for i in 0..<count {
            let s = ch[i]
            sum += s * s
        }
        return sqrt(sum / Float(count))
    }

    private func onsetMs(_ buf: AVAudioPCMBuffer) -> Double {
        guard let ch = buf.floatChannelData?[0] else { return 0 }
        let win = Int(buf.format.sampleRate / 100)
        var i = 0
        while i + win <= Int(buf.frameLength) {
            var sum: Float = 0
            for k in i..<(i + win) { sum += ch[k] * ch[k] }
            if sqrt(sum / Float(win)) > 0.01 { return Double(i) / buf.format.sampleRate * 1000 }
            i += win
        }
        return 0
    }

    private func sleepUntil(_ target: UInt64) {
        while true {
            let now = MachClock.nowNanos()
            if now >= target { return }
            let rem = target - now
            if rem > 2_000_000 { usleep(useconds_t((rem - 1_000_000) / 1000)) }
        }
    }

    private final class TrialState: @unchecked Sendable {
        let lock = NSLock()
        var firstPartialNs: UInt64?
        var triggerNs: UInt64?
        var finalNs: UInt64?
        var routedNs: UInt64?
        var correctIntentNs: UInt64?
        var transcript = ""
        var intent = ""
        var partials = 0
        var error: String?
        var done = false
    }

    private func runTrial(recognizer: SFSpeechRecognizer, spec: SpeechCommandSpec, buffer: AVAudioPCMBuffer, repeatIndex: Int) async -> SpeechTrial {
        var trial = SpeechTrial(commandId: spec.id, repeatIndex: repeatIndex)
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.requiresOnDeviceRecognition = true
        req.shouldReportPartialResults = true
        req.addsPunctuation = false
        let st = TrialState()
        let isInterrupt = spec.category == "interrupt"

        let task = recognizer.recognitionTask(with: req) { result, error in
            let now = MachClock.nowNanos()
            st.lock.lock(); defer { st.lock.unlock() }
            if let result {
                let text = result.bestTranscription.formattedString
                if !text.isEmpty {
                    st.partials += 1
                    if st.firstPartialNs == nil { st.firstPartialNs = now }
                    let w = Set(Self.words(text))
                    if isInterrupt, st.triggerNs == nil, !w.isDisjoint(with: ["stop", "wait", "cancel"]) { st.triggerNs = now }
                    if st.correctIntentNs == nil, Self.route(text) == spec.expectedIntent { st.correctIntentNs = now }
                    st.transcript = text
                }
                if result.isFinal {
                    st.finalNs = now
                    st.intent = Self.route(text)
                    st.routedNs = MachClock.nowNanos()
                    st.done = true
                }
            }
            if let error, !st.done {
                st.error = error.localizedDescription
                st.done = true
            }
        }

        // Real-time paced 20 ms chunks.
        let fmt = buffer.format
        let chunk = AVAudioFrameCount(fmt.sampleRate * 0.02)
        let total = buffer.frameLength
        let start = MachClock.nowNanos()
        var offset: AVAudioFrameCount = 0, k: UInt64 = 0
        while offset < total {
            let n = min(chunk, total - offset)
            guard let c = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: chunk) else { break }
            c.frameLength = n
            for ch in 0..<Int(fmt.channelCount) {
                memcpy(c.floatChannelData![ch], buffer.floatChannelData![ch].advanced(by: Int(offset)), Int(n) * MemoryLayout<Float>.size)
            }
            sleepUntil(start + (k + 1) * 20_000_000)
            req.append(c)
            offset += n; k += 1
        }
        let audioEndNs = MachClock.nowNanos()
        req.endAudio()
        let onsetNs = start + UInt64(spec.onsetMs * 1_000_000)

        let deadline = MachClock.nowNanos() + 10_000_000_000
        while MachClock.nowNanos() < deadline {
            if st.lock.withLock({ st.done }) { break }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        task.cancel()

        return st.lock.withLock { () -> SpeechTrial in
            trial.transcript = st.transcript
            trial.partials = st.partials
            trial.error = st.finalNs == nil ? (st.error ?? "no final result within 10 s") : nil
            if let p = st.firstPartialNs { trial.firstPartialMs = round3(msBetween(onsetNs, p)) }
            if let t = st.triggerNs { trial.interruptMs = round3(msBetween(onsetNs, t)) }
            if let f = st.finalNs {
                trial.finalAfterAudioEndMs = round3(msBetween(audioEndNs, f))
                if let r = st.routedNs {
                    trial.routeMs = round3(msBetween(f, r))
                    trial.finalPlusRouteMs = round3(msBetween(audioEndNs, r))
                }
            }
            if let c = st.correctIntentNs { trial.earliestCorrectIntentMs = round3(msBetween(audioEndNs, c)) }
            trial.intent = st.intent.isEmpty ? Self.route(st.transcript) : st.intent
            trial.intentCorrect = trial.intent == spec.expectedIntent
            trial.wordAccuracyPct = round3(Self.wordAccuracy(spec.text, st.transcript))
            return trial
        }
    }

    /// Production-path adaptive-endpointing replay trial.
    /// Does NOT manually call `endAudio()` when the utterance buffer ends; instead,
    /// continues streaming real-time 20 ms silence chunks while running the same
    /// adaptive VAD + transcript-stability endpointer as `SpeechEngine.swift`.
    private func runProductionPathTrial(
        recognizer: SFSpeechRecognizer,
        spec: SpeechCommandSpec,
        buffer: AVAudioPCMBuffer,
        repeatIndex: Int
    ) async -> SpeechTrial {
        var trial = SpeechTrial(commandId: spec.id, repeatIndex: repeatIndex)
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.requiresOnDeviceRecognition = true
        req.shouldReportPartialResults = true
        req.addsPunctuation = false

        final class ProdState: @unchecked Sendable {
            let lock = NSLock()
            var firstPartialNs: UInt64?
            var lastChangeNs: UInt64 = 0
            var triggerNs: UInt64?
            var correctIntentNs: UInt64?
            var finalNs: UInt64?
            var transcript = ""
            var finalTranscript = ""
            var partials = 0
            var error: String?
            var done = false
        }

        let st = ProdState()
        let isInterrupt = spec.category == "interrupt"

        let task = recognizer.recognitionTask(with: req) { result, error in
            let now = MachClock.nowNanos()
            st.lock.lock(); defer { st.lock.unlock() }
            if let result {
                let text = result.bestTranscription.formattedString
                if !text.isEmpty {
                    st.partials += 1
                    if st.firstPartialNs == nil { st.firstPartialNs = now }
                    if text != st.transcript {
                        st.lastChangeNs = now
                        st.transcript = text
                    }
                    let w = Set(Self.words(text))
                    if isInterrupt, st.triggerNs == nil, !w.isDisjoint(with: ["stop", "wait", "cancel"]) {
                        st.triggerNs = now
                    }
                    if st.correctIntentNs == nil, Self.route(text) == spec.expectedIntent {
                        st.correctIntentNs = now
                    }
                }
                if result.isFinal {
                    st.finalNs = now
                    st.finalTranscript = text.isEmpty ? st.transcript : text
                    st.done = true
                }
            }
            if let error, !st.done {
                st.error = error.localizedDescription
                st.done = true
            }
        }

        // Production adaptive endpointer constants (mirrors SpeechEngine.swift).
        let chunkMs = 20
        let endSilenceMs = 1150
        let settleMs = 350.0
        let stableFallbackMs = 2600.0
        let maxTrailingSilenceChunks = 250 // 5.0 s hard ceiling after audio buffer ends

        let fmt = buffer.format
        let chunkFrames = AVAudioFrameCount(fmt.sampleRate * Double(chunkMs) / 1000.0)
        let totalFrames = buffer.frameLength
        let start = MachClock.nowNanos()
        st.lock.withLock { st.lastChangeNs = start }

        var noiseFloor: Float = 0.004
        var silenceMs = 0
        var lastVoicedNs: UInt64? = nil
        var endpointCommitNs: UInt64? = nil
        var endpointReason: String? = nil
        var committedText = ""
        var audioEndNs: UInt64 = start

        func updateEndpointer(rms: Float, chunkDeliveredNs: UInt64) -> Bool {
            let voiced = rms > max(0.006, noiseFloor * 3)
            if voiced {
                silenceMs = 0
                lastVoicedNs = chunkDeliveredNs
                noiseFloor += (rms - noiseFloor) * 0.0005
            } else {
                silenceMs += chunkMs
                noiseFloor += (rms - noiseFloor) * (rms < noiseFloor ? 0.2 : 0.02)
            }
            noiseFloor = min(max(noiseFloor, 0.0005), 0.018)

            let (currentTranscript, lastChange, alreadyFinal) = st.lock.withLock {
                (st.transcript, st.lastChangeNs, st.finalNs != nil)
            }
            if alreadyFinal {
                endpointCommitNs = st.lock.withLock { st.finalNs } ?? chunkDeliveredNs
                endpointReason = "recognizer_final"
                committedText = st.lock.withLock { st.finalTranscript.isEmpty ? st.transcript : st.finalTranscript }
                return true
            }
            guard !currentTranscript.isEmpty else { return false }
            let stableMs = msBetween(lastChange, chunkDeliveredNs)
            if silenceMs >= endSilenceMs && stableMs >= settleMs {
                endpointCommitNs = chunkDeliveredNs
                endpointReason = "vad_silence_settled"
                committedText = currentTranscript
                return true
            }
            if stableMs >= stableFallbackMs && silenceMs >= 200 {
                endpointCommitNs = chunkDeliveredNs
                endpointReason = "stable_fallback"
                committedText = currentTranscript
                return true
            }
            return false
        }

        // Phase 1: Stream utterance audio at real-time 20 ms pacing (no endAudio() at EOF).
        var offset: AVAudioFrameCount = 0
        var k: UInt64 = 0
        while offset < totalFrames {
            let n = min(chunkFrames, totalFrames - offset)
            guard let c = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: chunkFrames) else { break }
            c.frameLength = n
            for ch in 0..<Int(fmt.channelCount) {
                memcpy(c.floatChannelData![ch], buffer.floatChannelData![ch].advanced(by: Int(offset)), Int(n) * MemoryLayout<Float>.size)
            }
            sleepUntil(start + (k + 1) * UInt64(chunkMs) * 1_000_000)
            let now = MachClock.nowNanos()
            req.append(c)
            let rms = Self.chunkRMS(c)
            if updateEndpointer(rms: rms, chunkDeliveredNs: now) {
                audioEndNs = now
                break
            }
            offset += n
            k += 1
        }
        if endpointCommitNs == nil {
            audioEndNs = MachClock.nowNanos()
        }

        // Phase 2: Continue streaming 20 ms silence chunks until the adaptive endpointer commits.
        if endpointCommitNs == nil, let silenceChunk = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: chunkFrames) {
            silenceChunk.frameLength = chunkFrames
            for ch in 0..<Int(fmt.channelCount) {
                memset(silenceChunk.floatChannelData![ch], 0, Int(chunkFrames) * MemoryLayout<Float>.size)
            }
            var trailing = 0
            while endpointCommitNs == nil && trailing < maxTrailingSilenceChunks {
                sleepUntil(start + (k + 1) * UInt64(chunkMs) * 1_000_000)
                let now = MachClock.nowNanos()
                req.append(silenceChunk)
                if updateEndpointer(rms: 0, chunkDeliveredNs: now) {
                    break
                }
                k += 1
                trailing += 1
            }
        }

        if endpointCommitNs == nil {
            endpointCommitNs = MachClock.nowNanos()
            endpointReason = "timeout"
            committedText = st.lock.withLock { st.transcript }
        }

        // Local command parse right at adaptive endpoint commitment.
        let parseStartNs = MachClock.nowNanos()
        let parsedIntent = Self.route(committedText)
        let parseEndNs = MachClock.nowNanos()

        // Only now notify recognizer to flush isFinal (mirrors SpeechSession.finishSegment()).
        req.endAudio()
        let flushDeadline = MachClock.nowNanos() + 2_500_000_000
        while MachClock.nowNanos() < flushDeadline {
            if st.lock.withLock({ st.done }) { break }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        task.cancel()

        let onsetNs = start + UInt64(spec.onsetMs * 1_000_000)
        let effectiveLastVoicedNs = lastVoicedNs ?? (start + UInt64((spec.lastVoicedMs ?? spec.durationMs) * 1_000_000))
        let commitNs = endpointCommitNs!

        return st.lock.withLock { () -> SpeechTrial in
            let bestText = !st.finalTranscript.isEmpty ? st.finalTranscript : (!committedText.isEmpty ? committedText : st.transcript)
            trial.transcript = bestText
            trial.partials = st.partials
            trial.error = (endpointReason == "timeout" && bestText.isEmpty) ? (st.error ?? "endpointer timed out with no transcript") : nil

            if let p = st.firstPartialNs { trial.firstPartialMs = round3(msBetween(onsetNs, p)) }
            if let t = st.triggerNs { trial.interruptMs = round3(msBetween(onsetNs, t)) }
            if let c = st.correctIntentNs { trial.earliestCorrectIntentMs = round3(msBetween(audioEndNs, c)) }

            trial.lastVoicedFromOnsetMs = round3(msBetween(onsetNs, effectiveLastVoicedNs))
            trial.endpointAfterLastVoicedMs = round3(msBetween(effectiveLastVoicedNs, commitNs))
            trial.onsetToEndpointMs = round3(msBetween(onsetNs, commitNs))
            trial.localParseMs = round3(msBetween(parseStartNs, parseEndNs))
            trial.lastVoicedToParseMs = round3(msBetween(effectiveLastVoicedNs, parseEndNs))
            trial.endpointReason = endpointReason

            if let f = st.finalNs {
                trial.endpointToFinalMs = round3(msBetween(commitNs, f))
                trial.finalAfterAudioEndMs = round3(msBetween(audioEndNs, f))
                trial.routeMs = trial.localParseMs
                trial.finalPlusRouteMs = round3(msBetween(audioEndNs, f) + (trial.localParseMs ?? 0))
            }

            trial.intent = parsedIntent.isEmpty ? Self.route(bestText) : parsedIntent
            trial.intentCorrect = trial.intent == spec.expectedIntent
            trial.wordAccuracyPct = round3(Self.wordAccuracy(spec.text, bestText))
            return trial
        }
    }

    private func printTable(_ r: SpeechReport, path: String?) {
        let line = " " + String(repeating: "─", count: 104) + "\n"
        let isProduction = r.benchmarkMode == "production-path"
        let title = isProduction
            ? "Project Mach — Benchmark E (production-path adaptive endpointing)"
            : "Project Mach — Benchmark E (on-device streaming speech)"
        var out = "\n \(title)   voice \(r.synthesis["voice"] ?? "?") · \(r.trials.count) trials · 20 ms chunks\n" + line
        out += " \(padCol("metric", 44)) \(padCol("n", 4))     mean      p50      p95   budget (primary/stretch)\n" + line
        func row(_ name: String, _ s: LatencyStats?, _ budget: String) {
            out += " \(padCol(name, 44)) \(padCol(s.map { "\($0.count)" } ?? "-", 4)) \(fmtMs(s?.meanMs)) \(fmtMs(s?.medianMs)) \(fmtMs(s?.p95Ms))   \(budget)\n"
        }
        if isProduction {
            row("speech onset → first partial", r.speechPartial, "100 / 50 ms")
            row("speech-interrupt (onset → stop/wait)", r.speechInterrupt, "100 / 50 ms")
            row("speech onset → last voiced sample", r.voicedDuration, "(utterance length)")
            row("last voiced → adaptive endpoint commit", r.endpointAfterLastVoiced, "VAD 1150ms + settle")
            row("endpoint commit → local command parse", r.localCommandParse, "< 1 ms")
            row("last voiced → local command parse (e2e)", r.lastVoicedToCommandParse, "honest live path")
        } else {
            row("speech-partial (onset → first partial)", r.speechPartial, "100 / 50 ms")
            row("speech-interrupt (onset → stop/wait trigger)", r.speechInterrupt, "100 / 50 ms")
            row("speech-simple (audio end → final + route)", r.speechSimple, "200 / 100 ms")
            row("all commands: audio end → final", r.finalAfterAudioEndAll, "")
            row("complex command: audio end → final + route", r.complexFinalPlusRoute, "")
        }
        out += line
        out += String(format: " word accuracy %.1f%%   intent accuracy %.1f%%\n", r.wordAccuracyPct, r.intentAccuracyPct)
        for c in r.commands {
            let ts = r.trials.filter { $0.commandId == c.id }
            let heard = Array(Set(ts.map { "\"\($0.transcript)\"" })).sorted().joined(separator: " / ")
            out += "   #\(c.id) \(padCol("\"\(c.text)\"", 50)) intent \(ts.filter(\.intentCorrect).count)/\(ts.count)  heard \(heard)\n"
        }
        out += line + " results → \(path ?? "(write failed)")\n"
        print(out)
    }

    private func push(_ r: SpeechReport) {
        let isProduction = r.benchmarkMode == "production-path"
        if isProduction {
            if let s = r.lastVoicedToCommandParse {
                DashboardClient.shared.recordBenchmark(
                    suite: "E", name: "E-speech-production-path", tag: r.runTag,
                    agent: "SFSpeechRecognizer(on-device+adaptive-VAD)", stats: s,
                    accuracyPct: r.intentAccuracyPct,
                    config: "mode=production-path voice=\(r.synthesis["voice"] ?? "?") rate=\(r.synthesis["rateWpm"] ?? "?") chunks=20ms trials=\(r.trials.count)",
                    notes: "partial p50 \(r.speechPartial?.medianMs ?? 0) ms · endpoint p50 \(r.endpointAfterLastVoiced?.medianMs ?? 0) ms · parse p50 \(r.localCommandParse?.medianMs ?? 0) ms · word acc \(r.wordAccuracyPct)%")
            }
            benchLog("speech-e", "pushed production-path suite E benchmark")
            return
        }
        if let s = r.speechSimple {
            DashboardClient.shared.recordBenchmark(
                suite: "E", name: "E-speech-ondevice", tag: r.runTag, agent: "SFSpeechRecognizer(on-device)", stats: s,
                accuracyPct: r.intentAccuracyPct,
                config: "voice=\(r.synthesis["voice"] ?? "?") rate=\(r.synthesis["rateWpm"] ?? "?") chunks=20ms trials=\(r.trials.count)",
                notes: "partial p50 \(r.speechPartial?.medianMs ?? 0) ms · interrupt p50 \(r.speechInterrupt?.medianMs ?? 0) ms · word acc \(r.wordAccuracyPct)%")
        }
        for (id, s, what) in [("speech-partial", r.speechPartial, "onset→first partial"),
                              ("speech-interrupt", r.speechInterrupt, "onset→stop/wait trigger"),
                              ("speech-simple", r.speechSimple, "audio end→final+route (Save, Scroll down)")] {
            if let s { DashboardClient.shared.recordPipelineStage(id: id, measuredMs: s.medianMs, note: "Benchmark E p50 \(what), n=\(s.count), on-device SFSpeech") }
        }
        benchLog("speech-e", "pushed suite E + speech pipeline stages")
    }
}
