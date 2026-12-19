// main.swift — mach-bench CLI router.

import Foundation
import AppKit

let helpText = """
mach-bench — Project Mach independent benchmark & M6 hardware validation suite

USAGE
  mach-bench grid-a [options]     Benchmark A: Skydive-equivalent 16×16 visual reaction grid
  mach-bench grid-b [options]     Benchmark B: generalised (colour/shape/size/grid/distractors)
  mach-bench micro  [options]     Phase-1 M6 micro-benchmarks
  mach-bench semantic-c [options] Benchmark C: held-out semantic GUI grounding (Holo / DeepSeek / OCR)
  mach-bench workflow-d [options] Benchmark D: real, reversible macOS workflows in /tmp/mach-workflow-bench
  mach-bench speech-e   [options] Benchmark E: on-device streaming speech + barge-in
  mach-bench real-apps  [options] Real macOS apps: Safari, Finder, TextEdit, Preview, Calculator (5 tasks)
  mach-bench ux-guard   [options] Takeover fence, overlay isolation, AX co-presence, clarification slot-fill
  mach-bench slipstream-real [opts] Autonomous real-app suite (6 tasks)
  mach-bench gauntlet   [options] Tier-4 Insane Hard Gauntlet (7 long-horizon objective tasks)
  mach-bench realworld  [options] 9-Domain Real-World Mastery & UX Smoothness suite (7 tasks)
  mach-bench --help

GRID OPTIONS (grid-a, grid-b)
  --seed <uint64>          SplitMix64 seed for target sequence (default 42)
  --duration <sec>         measured run length after warmup (default 60)
  --warmup <sec>           blank/static period before first target (default 1.0)
  --name <label>           run name (default <mode>-seed<seed>)
  --run-tag <measured|hypothesis>   (default measured)
  --agent <label>          agent credited on the dashboard (default mach-agent)
  --auto-close             exit 0.5 s after the run completes
  --push-dashboard         POST results to the dashboard (DashboardClient)
  --out <path>             JSON output (default benchmarks/benchA|benchB-<timestamp>.json)
  Esc / q in the window aborts (partial results are still written).

MICRO OPTIONS
  --iterations <n>         timed iterations for gpu-diff / input-disp / ax-resolve (default 200)
  --frames <n>             complete SCStream frames for frame-acq (default 60)
  --only <id,id,...>       subset of: gpu-diff,input-disp,ax-resolve,frame-acq,ocr-assist
  --synthetic-ocr          always OCR the synthetic UI render (reproducible input)
  --no-stimulus            don't show the 64 px flicker window during frame-acq
  --request-permissions    trigger Screen Recording / Accessibility permission prompts
  --push-dashboard         push p50 of each ok stage to /api/pipeline/<id>
  --out <path>             JSON output (default benchmarks/micro-<timestamp>.json)

SEMANTIC-C OPTIONS
  --trials <n>             held-out trials (default 12)
  --seed <uint64>          scene/target seed (default 42)
  --provider <list|all>    comma list of holo, holo-single, holo-foveated, deepseek, ocr (default all).
                           With ocr + holo-foveated / deepseek present, hybrid-local / hybrid-cloud routes
                           (OCR exact match → fallback) are composed from the same per-trial calls.
  --holo-mode <single|foveated|both>   what "holo" expands to (default both)
  --holo-max-side <int>    single-pass max_side sent to Holo (default 1280 = true 720p)
  --holo-crop-size <int>   foveated fine-pass crop side (default 384)
  --holo-url <url>         (default http://127.0.0.1:4790/ground)
  --deepseek-model <id>    (default deepseek-flash; key from env DEEPSEEK_API_KEY or Keychain ProjectMach/DEEPSEEK_API_KEY)
  --deepseek-coords <normalized|pixel>  ask DeepSeek for 0–1000 normalized (default) or 1280×720 pixel C x y
  --timeout <sec>          per-request timeout (default 30)
  --no-warmup              don't send the excluded warm-up request
  --save-images            also write the rendered JPEG scenes next to the report
  --run-tag <measured|hypothesis>  --push-dashboard  --out <path> (default benchmarks/benchC-<ts>.json)

WORKFLOW-D OPTIONS
  --driver <builtin|external>  builtin = mach-bench's scripted AX + CGEvent reference driver;
                           external = set up + verify only, an external agent performs each task
  --tasks <1,2,3,4,5>      subset of tasks (default all)
  --task-timeout <sec>     per-task timeout (default 30 builtin / 180 external)
  --run-tag <measured|hypothesis>  --push-dashboard  --out <path> (default benchmarks/benchD-<ts>.json)

REAL-APPS OPTIONS
  --tasks <1,2,3,4,5>      1 Safari web app search → detail → order POST · 2 Finder organise 12 files + zip
                           3 TextEdit report → PDF → Preview · 4 Calculator → clipboard → TextEdit
                           5 cross-app context switching with window relocation (default all)
  --driver <reference|external>  reference = scripted AX + CGEvent driver (primitives, not an agent score);
                           external = fixtures + instructions only, an agent performs the task
  --task-timeout <sec>     per task (default 90 reference / 300 external)
  --keep-fixtures          keep /tmp/slipstream-real-bench for inspection
  --run-tag <measured|hypothesis>  --push-dashboard  --out <path> (default benchmarks/realapps-<ts>.json)

UX-GUARD OPTIONS
  --trials <n>             M5 takeover trials (default 200)
  --overlay-updates <n>    M3 retained-overlay updates (default 100)
  --ax-trials <n>          background AX co-presence mutations (default 50)
  --slot-trials <n>        M7/M8 clarification slot-fill trials (default 20)
  --run-tag <measured|hypothesis>  --push-dashboard  --out <path> (default benchmarks/ux-guard-<ts>.json)
  Shows a click-through overlay and a background fixture window briefly; never moves the cursor.

SPEECH-E OPTIONS
  --repeats <n>            passes over the 6 canonical commands (default 3)
  --voice <name>           /usr/bin/say voice (default Samantha)
  --rate <wpm>             say rate (default 180)
  --production-path        run production adaptive-endpointing replay (alias: --replay-endpoint)
  --replay-endpoint        alias for --production-path
  --audio-dir <dir>        load recorded audio files (<id>.wav|aiff|aif|caf|m4a) instead of /usr/bin/say
  --no-wrapper             run in-process (only safe once Speech access is already granted)
  --run-tag <measured|hypothesis>  --push-dashboard  --out <path> (default benchmarks/benchE-<ts>.json)
  Speech access needs an app bundle: speech-e re-launches itself inside a generated, ad-hoc
  signed .build/<config>/MachBenchSpeech.app (first run shows the macOS permission prompt).

FAIRNESS: grid benchmarks expose targets as pixels only — no AX labels, IPC, files or
stdout lines carry target coordinates until the run has ended.
"""

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write("mach-bench: \(msg)\nRun `mach-bench --help` for usage.\n".data(using: .utf8)!)
    exit(2)
}

struct ArgCursor {
    private var args: [String]
    private var i = 0
    init(_ args: [String]) { self.args = args }
    mutating func next() -> String? {
        guard i < args.count else { return nil }
        defer { i += 1 }
        return args[i]
    }
    mutating func value(for flag: String) -> String {
        guard let v = next(), !v.hasPrefix("--") else { fail("\(flag) requires a value") }
        return v
    }
    mutating func double(for flag: String, min lo: Double = 0) -> Double {
        let s = value(for: flag)
        guard let d = Double(s), d.isFinite, d >= lo else { fail("\(flag) expects a number ≥ \(lo), got '\(s)'") }
        return d
    }
    mutating func int(for flag: String, min lo: Int = 1) -> Int {
        let s = value(for: flag)
        guard let n = Int(s), n >= lo else { fail("\(flag) expects an integer ≥ \(lo), got '\(s)'") }
        return n
    }
}

func parseGrid(_ mode: GridMode, _ args: [String]) -> GridOptions {
    var o = GridOptions(mode: mode)
    var c = ArgCursor(args)
    while let a = c.next() {
        switch a {
        case "--seed":
            let s = c.value(for: a)
            guard let v = UInt64(s) else { fail("--seed expects a uint64, got '\(s)'") }
            o.seed = v
        case "--duration": o.durationSec = c.double(for: a, min: 0.1)
        case "--warmup": o.warmupSec = c.double(for: a, min: 0)
        case "--name": o.name = c.value(for: a)
        case "--run-tag":
            let t = c.value(for: a)
            guard t == "measured" || t == "hypothesis" else { fail("--run-tag must be measured|hypothesis") }
            o.runTag = t
        case "--agent": o.agentLabel = c.value(for: a)
        case "--auto-close": o.autoClose = true
        case "--push-dashboard": o.pushDashboard = true
        case "--out": o.outPath = c.value(for: a)
        case "-h", "--help": print(helpText); exit(0)
        default: fail("unknown option for \(mode.rawValue): \(a)")
        }
    }
    return o
}

func parseMicro(_ args: [String]) -> MicroOptions {
    let known: Set<String> = ["gpu-diff", "input-disp", "ax-resolve", "frame-acq", "ocr-assist"]
    var o = MicroOptions()
    var c = ArgCursor(args)
    while let a = c.next() {
        switch a {
        case "--iterations": o.iterations = c.int(for: a)
        case "--frames": o.frames = c.int(for: a, min: 10)
        case "--only":
            let ids = Set(c.value(for: a).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
            let bad = ids.subtracting(known)
            guard bad.isEmpty else { fail("unknown micro stage(s): \(bad.sorted().joined(separator: ","))") }
            o.only = ids
        case "--synthetic-ocr": o.syntheticOCR = true
        case "--no-stimulus": o.stimulus = false
        case "--request-permissions": o.requestPermissions = true
        case "--push-dashboard": o.pushDashboard = true
        case "--out": o.outPath = c.value(for: a)
        case "-h", "--help": print(helpText); exit(0)
        default: fail("unknown option for micro: \(a)")
        }
    }
    return o
}

func parseSemantic(_ args: [String]) -> SemanticOptions {
    var o = SemanticOptions()
    var c = ArgCursor(args)
    while let a = c.next() {
        switch a {
        case "--trials": o.trials = c.int(for: a)
        case "--seed":
            let s = c.value(for: a)
            guard let v = UInt64(s) else { fail("--seed expects a uint64, got '\(s)'") }
            o.seed = v
        case "--provider":
            let v = c.value(for: a)
            let list = v == "all" ? ["holo", "deepseek", "ocr"] : v.split(separator: ",").map(String.init)
            let valid = ["holo", "holo-single", "holo-foveated", "deepseek", "ocr"]
            guard !list.isEmpty, list.allSatisfy({ valid.contains($0) }) else { fail("--provider must be a comma list of holo|holo-single|holo-foveated|deepseek|ocr, or all") }
            o.providers = list
        case "--holo-mode":
            let v = c.value(for: a)
            guard ["single", "foveated", "both"].contains(v) else { fail("--holo-mode must be single|foveated|both") }
            o.holoMode = v
        case "--holo-max-side": o.holoMaxSide = c.int(for: a, min: 224)
        case "--holo-crop-size": o.holoCropSize = c.int(for: a, min: 224)
        case "--holo-url": o.holoURL = c.value(for: a)
        case "--deepseek-model": o.deepseekModel = c.value(for: a)
        case "--deepseek-coords":
            let v = c.value(for: a)
            guard v == "normalized" || v == "pixel" else { fail("--deepseek-coords must be normalized|pixel") }
            o.deepseekCoords = v
        case "--timeout": o.timeoutSec = c.double(for: a, min: 1)
        case "--no-warmup": o.warmup = false
        case "--save-images": o.saveImages = true
        case "--run-tag":
            let t = c.value(for: a)
            guard t == "measured" || t == "hypothesis" else { fail("--run-tag must be measured|hypothesis") }
            o.runTag = t
        case "--push-dashboard": o.pushDashboard = true
        case "--out": o.outPath = c.value(for: a)
        case "-h", "--help": print(helpText); exit(0)
        default: fail("unknown option for semantic-c: \(a)")
        }
    }
    // "holo" expands according to --holo-mode.
    o.providers = o.providers.flatMap { p -> [String] in
        guard p == "holo" else { return [p] }
        switch o.holoMode {
        case "single": return ["holo-single"]
        case "foveated": return ["holo-foveated"]
        default: return ["holo-single", "holo-foveated"]
        }
    }
    var seen = Set<String>()
    o.providers = o.providers.filter { seen.insert($0).inserted }
    return o
}

func parseWorkflow(_ args: [String]) -> WorkflowOptions {
    var o = WorkflowOptions()
    var c = ArgCursor(args)
    while let a = c.next() {
        switch a {
        case "--driver":
            let d = c.value(for: a)
            guard d == "builtin" || d == "external" else { fail("--driver must be builtin|external") }
            o.driver = d
        case "--tasks":
            let ids = c.value(for: a).split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard !ids.isEmpty, ids.allSatisfy({ (1...5).contains($0) }) else { fail("--tasks expects ids from 1-5, e.g. 1,2,4") }
            o.tasks = Set(ids)
        case "--task-timeout": o.taskTimeout = c.double(for: a, min: 1)
        case "--keep-fixtures": o.keepFixtures = true
        case "--holo-url": o.holoURL = c.value(for: a)
        case "--run-tag":
            let t = c.value(for: a)
            guard t == "measured" || t == "hypothesis" else { fail("--run-tag must be measured|hypothesis") }
            o.runTag = t
        case "--push-dashboard": o.pushDashboard = true
        case "--out": o.outPath = c.value(for: a)
        case "-h", "--help": print(helpText); exit(0)
        default: fail("unknown option for workflow-d: \(a)")
        }
    }
    return o
}

func parseRealApps(_ args: [String]) -> RealAppsOptions {
    var o = RealAppsOptions()
    var c = ArgCursor(args)
    while let a = c.next() {
        switch a {
        case "--tasks":
            let ids = c.value(for: a).split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard !ids.isEmpty, ids.allSatisfy({ (1...5).contains($0) }) else { fail("--tasks expects ids from 1-5, e.g. 1,3,4") }
            o.tasks = Set(ids)
        case "--driver":
            let d = c.value(for: a)
            guard d == "reference" || d == "external" else { fail("--driver must be reference|external") }
            o.driver = d
        case "--task-timeout": o.taskTimeout = c.double(for: a, min: 1)
        case "--keep-fixtures": o.keepFixtures = true
        case "--run-tag":
            let t = c.value(for: a)
            guard t == "measured" || t == "hypothesis" else { fail("--run-tag must be measured|hypothesis") }
            o.runTag = t
        case "--push-dashboard": o.pushDashboard = true
        case "--out": o.outPath = c.value(for: a)
        case "-h", "--help": print(helpText); exit(0)
        default: fail("unknown option for real-apps: \(a)")
        }
    }
    return o
}

func parseUXGuard(_ args: [String]) -> UXGuardOptions {
    var o = UXGuardOptions()
    var c = ArgCursor(args)
    while let a = c.next() {
        switch a {
        case "--trials": o.takeoverTrials = c.int(for: a)
        case "--overlay-updates": o.overlayUpdates = c.int(for: a)
        case "--ax-trials": o.coPresenceTrials = c.int(for: a)
        case "--slot-trials": o.slotFillTrials = c.int(for: a, min: 2)
        case "--run-tag":
            let t = c.value(for: a)
            guard t == "measured" || t == "hypothesis" else { fail("--run-tag must be measured|hypothesis") }
            o.runTag = t
        case "--push-dashboard": o.pushDashboard = true
        case "--out": o.outPath = c.value(for: a)
        case "-h", "--help": print(helpText); exit(0)
        default: fail("unknown option for ux-guard: \(a)")
        }
    }
    return o
}

func parseSpeech(_ args: [String]) -> SpeechOptions {
    var o = SpeechOptions()
    var c = ArgCursor(args)
    var pass: [String] = []
    while let a = c.next() {
        switch a {
        case "--repeats": o.repeats = c.int(for: a); pass += [a, "\(o.repeats)"]
        case "--voice": o.voice = c.value(for: a); pass += [a, o.voice]
        case "--rate": o.rate = c.int(for: a, min: 60); pass += [a, "\(o.rate)"]
        case "--no-wrapper": o.noWrapper = true
        case "--production-path", "--replay-endpoint":
            o.productionPath = true
            pass.append("--production-path")
        case "--audio-dir":
            let v = c.value(for: a)
            o.audioDir = v
            pass += [a, URL(fileURLWithPath: v).path]   // absolute: the wrapper starts in another cwd
        case "--cwd": o.cwd = c.value(for: a)
        case "--status-file": o.statusFile = c.value(for: a)
        case "--run-tag":
            let t = c.value(for: a)
            guard t == "measured" || t == "hypothesis" else { fail("--run-tag must be measured|hypothesis") }
            o.runTag = t; pass += [a, t]
        case "--push-dashboard": o.pushDashboard = true; pass.append(a)
        case "--out":
            let v = c.value(for: a)
            o.outPath = v
            pass += [a, URL(fileURLWithPath: v).path]   // absolute: the wrapper starts in another cwd
        case "-h", "--help": print(helpText); exit(0)
        default: fail("unknown option for speech-e: \(a)")
        }
    }
    o.passthrough = pass
    return o
}

setvbuf(stdout, nil, _IOLBF, 0)
let argv = Array(CommandLine.arguments.dropFirst())
guard let command = argv.first else { print(helpText); exit(0) }
let rest = Array(argv.dropFirst())

// Top-level code executes on the main thread; AppKit entry points are @MainActor.
switch command {
case "grid-a": let o = parseGrid(.a, rest); MainActor.assumeIsolated { runGridBenchmark(o) }
case "grid-b": let o = parseGrid(.b, rest); MainActor.assumeIsolated { runGridBenchmark(o) }
case "micro": let o = parseMicro(rest); MainActor.assumeIsolated { runMicroBenchmarks(o) }
case "semantic-c":
    let o = parseSemantic(rest)
    let runner = SemanticGroundingRunner(options: o)
    MainActor.assumeIsolated { runHeadlessAppTask { await runner.run() } }
case "workflow-d":
    let o = parseWorkflow(rest)
    let runner = WorkflowRunner(options: o)
    MainActor.assumeIsolated { runHeadlessAppTask(policy: .regular) { await runner.run() } }
case "real-apps":
    let o = parseRealApps(rest)
    let runner = RealAppsRunner(options: o)
    MainActor.assumeIsolated { runHeadlessAppTask { await runner.run() } }
case "ux-guard":
    let o = parseUXGuard(rest)
    let runner = UXGuardRunner(options: o)
    MainActor.assumeIsolated { runHeadlessAppTask { await runner.run() } }
case "speech-e":
    runSpeechBenchmark(parseSpeech(rest))
case "slipstream-real":
    MainActor.assumeIsolated {
        runHeadlessAppTask {
            do { try await runSlipstreamRealSuite(ArraySlice(rest)); return 0 }
            catch {
                FileHandle.standardError.write(Data("mach-bench: \(error.localizedDescription)\n".utf8))
                return 1
            }
        }
    }
case "gauntlet":
    MainActor.assumeIsolated {
        runHeadlessAppTask {
            do { try await GauntletBench.run(ArraySlice(rest)); return 0 }
            catch {
                FileHandle.standardError.write(Data("mach-bench: \(error.localizedDescription)\n".utf8))
                return 1
            }
        }
    }
case "realworld":
    MainActor.assumeIsolated {
        runHeadlessAppTask {
            do { try await RealWorldMasteryBench.run(ArraySlice(rest)); return 0 }
            catch {
                FileHandle.standardError.write(Data("mach-bench: \(error.localizedDescription)\n".utf8))
                return 1
            }
        }
    }
case "-h", "--help", "help": print(helpText); exit(0)
default: fail("unknown command '\(command)'")
}
