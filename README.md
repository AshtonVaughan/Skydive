# Skydive for macOS

*A native macOS computer-use app for Apple silicon, by Ashton Vaughan.*

A native macOS desktop app (`Skydive.app`) for Apple Silicon (M6 24 GB) featuring a top-center translucent cyan-blue floating capsule (`Control+Space`), six-lobed voice orb (`Cmd+D`), 120 Hz glowing cursor + click ripples, retained streaming overlays, deterministic epoch-fenced mouse takeover (`"Waiting for mouse to stop moving"` / double-Escape ≤1 s hard cancel), background-first AX co-presence, and a 6-tier hybrid router (shortcuts → PastForward experience cache → tracked UI → Accessibility → Vision OCR → local Holo-3.1-0.8B MLX 8-bit → DeepSeek V4.1 Flash).

## Build & Install `Skydive.app`

```bash
./scripts/build-app.sh
open /Applications/Skydive.app
```

This builds the native release binary, renders the 1024×1024 Retina `AppIcon.icns`, packages and ad-hoc signs `/Applications/Skydive.app`, and opens the floating desktop app in your Dock and Menu Bar. Press `⌘,` inside Skydive to configure Permissions (Screen Recording, Accessibility, Microphone, Speech Recognition), DeepSeek Flash Keychain credentials, Model Speed (Fast / Deep), Mouse Speed (Deliberate / Balanced / Fast / Instant), Operating Mode (`Control` / `Collaborate` / `Teach` / `Observe` / `Execute`), Custom Instructions, and Memory Reset.

> **Status, 2026-12-16.** The reflex layer is measured and beats Skydive's *reaction* benchmark. Semantic grounding is measured on synthetic held-out scenes (83–92 %, 0.33–0.76 s). **No end-to-end agent task score (OSWorld-style) exists yet.** Speech is built inside the signed app bundle; grant Speech Recognition in `Settings` (`⌘,`) to enable live voice benchmarking. See [`docs/CRITICAL-REVIEW.md`](docs/CRITICAL-REVIEW.md).

## Verified M6 results

Machine: Mac18,5 · Apple M6 (12 CPU / 12 GPU) · 24 GB · macOS 27.2.1 · 1920×1080 @ 75 Hz. All numbers are measured, and each links to its artifact in `benchmarks/`.

| Benchmark | Result | Artifact |
|---|---|---|
| **A** 16×16 reaction grid (60 s) | **12.87 ms mean**, p99 14.9 ms · **4,500 hits/min** · 100 % (0 misses) — frame-bound at 75 Hz; agent compute ≈ 2.3 ms | `officialA-v1-seed101.json` |
| **B** generalised grid + distractors (30 s) | **12.82 ms mean** · 4,498 hits/min · 100 % | `officialB-v1-seed7.json` |
| **C** held-out GUI grounding, 24 trials | DeepSeek **91.7 %** @ 761 ms first action · Holo single (1280×720) **83.3 %** @ 329 ms · Holo foveated **4.2 %** @ 347 ms (defect, see below) · OCR 33.3 % @ 9 ms · OCR→DeepSeek 87.5 % | `officialC-v4-24trials-seed42.json` |
| **D** reversible macOS workflows (reference driver) | Tasks 1–4 pass (form→JSON, TextEdit CMD+S, recovery after 3 window moves with 0 stray clicks); routing 19/20, local 75 %. Earlier keystroke loss traced to the driver's keycode handling and fixed | `officialD-v4-reference-run1.json` |
| **Real apps** (Safari, Finder, TextEdit, Preview, Calculator), reference driver | **5/5 tasks** in the official run: 10.5 s mean per task, 26 clicks, 488 keystrokes, **0 misclicks**; repeats 5/5 and 4/5 (Finder timing edge case, since fixed) | `realapps-reference-v1*.json` |
| **UX guard** (`mach-bench ux-guard`) | **4/4 sections pass**: takeover → halt + held-input release p50 **0.57 ms** / p95 4.5 ms (200 trials, 0 post-barrier commits, 0 stranded modifiers); double-Escape ≤ 1 s hard cancel ✓ / 1.05 s ✗; retained-overlay update p95 **6.5 ms**; `SCContentFilter` isolation **0** overlay pixels captured (control: 39,211); background AX co-presence 50/50 with **0 px** cursor movement and 0 focus steals; clarification slot-fill 0 stale commits | `ux-guard-v1.json` |
| **E** on-device speech + barge-in | **not measured**: blocked on Speech Recognition permission | — |
| **F** capture + GPU-diff stability (15 s) | 56 fps, 0 dropped, GPU diff p50 0.89–0.92 ms, drift 2–3.5 %, 53.5 MB flat, thermals nominal | `benchF-stability-*.json` |
| Micro | gpu-diff 0.33 ms · input post 9.6 µs · AX chain 88 µs · SCK→MTLTexture 10.8 µs · Vision fast 41 ms @1080p | `micro-20261215-232715.json` |
| PastForward experience cache | cached AX / OCR / Holo targets 0.26 / 0.33 / 0.34 ms median (256–841× faster than first resolution), 300/300 correct | `mach-agent route`, 300 repeated previews |

### Real-world application benchmarks (`mach-bench real-apps`)

Five multi-step tasks in real macOS apps. Each is verified from ground truth the driver cannot fake. Fixtures are disposable, under `/tmp/skydive-real-bench`, and the clipboard is restored afterwards.

| # | Task | Apps | Verified by |
|---|---|---|---|
| 1 | Search a local inventory web app, pick the Sydney thermal camera with the lowest stock, open it and submit an order form | Safari | JSON body received by the local HTTP server |
| 2 | Organise 12 mixed files into `docs/`, `data/`, `assets/` by drag-and-drop, then Compress to `deliverable.zip` | Finder | `zipinfo` entries + files on disk |
| 3 | Write a 3-section report, Export as PDF, open it in Preview | TextEdit, Preview | PDFKit page count + text |
| 4 | Compute 18450 × 0.175 + 4290, copy, paste into a summary and save | Calculator, TextEdit | `Quarterly fee total: 7518.75` on disk |
| 5 | Context-switch across three apps while every window is relocated mid-task | Finder, TextEdit, Calculator | ledger file on disk, app AX state, 0 misclicks (AX hit-test) |

`--driver reference` is a scripted Accessibility + CGEvent driver that measures the primitives. `--driver external` hands each task to your agent and only verifies; only external runs are agent scores.

Full tables, competitor baselines and caveats: [`docs/BENCHMARK-RESULTS.md`](docs/BENCHMARK-RESULTS.md).

## Interaction design

The interaction model follows the Skydive-style experience: the agent works alongside the user on the same desktop, shows what it is about to do, and yields immediately when the user takes the mouse. Status reflects the code as of 2026-12-16.

| Element | Behaviour | Status |
|---|---|---|
| Agent cursor + click ripples | Separate on-screen cursor glides to targets; ripple on click; animates at the display's maximum rate (up to 120 Hz; 75 Hz on the reference panel) | **Implemented** (`SkydiveCursorOverlay`, `CursorCanvas`) |
| Floating HUD | Guide / Assist / Execute / Local-Only modes; only Execute posts input | **Implemented** (`mach-agent hud`) |
| Overlay capture isolation | Agent overlays never feed back into its own perception: `SCContentFilter(display:excludingApplications:…)` excludes the agent process | **Implemented** in capture (`ScreenCapturePipeline`); verified by `ux-guard` M3 |
| Background-first AX co-presence | Prefer `AXPress` / `AXValue` on background windows: no cursor movement, no focus steal | **Measured** (`ux-guard` CP); router integration in progress |
| User takeover → halt | Physical input bumps an epoch, closes the writer barrier and releases held synthetic keys ("Waiting for mouse" yield, then reconcile) | Design **verified** in the `ux-guard` M5 reference fence; agent integration in progress |
| Double-Escape hard cancel | Two Escapes within ≤ 1.0 s cancel everything; slower presses do not | Classifier verified (`ux-guard` M5); agent integration in progress |
| Inline contextual clarification | Missing parameters are asked for inline at the control and committed only if the context is unchanged | Design **verified** (`ux-guard` M7/M8 reference); agent integration in progress |
| Top-centre translucent capsule, six-lobed voice orb, retained Teach cards, `Observe` mode ($0 cloud) | Visual shell and fifth operating mode | **Not yet in code** |

## Quickstart

```bash
# 0. Build (Swift 6.4, macOS 15+ deployment)
swift build -c release

# 1. Live dashboard → http://127.0.0.1:4789
node dashboard/server.mjs &
./dashboard/dashctl --help

# 2. Local grounding server (Holo-3.1-0.8B MLX 8-bit) → http://127.0.0.1:4790
.venv-mlx/bin/python services/holo_server.py &
curl -s http://127.0.0.1:4790/health

# 3. Agent (route/assist/voice/complete-goal preview unless --execute)
.build/release/mach-agent check-perms
.build/release/mach-agent react --window-title "Benchmark A" --duration 60 --fps 120 --push-dashboard
.build/release/mach-agent route --prompt "Click the Export PDF button" --holo-mode single
.build/release/mach-agent complete-goal --goal "Click Name, then type Ada" --holo-mode single
.build/release/mach-agent stability --duration 30 --push-dashboard
.build/release/mach-agent hud --holo-mode single   # floating HUD (Guide mode; only Execute posts events)

# 4. Benchmarks
.build/release/mach-bench --help
.build/release/mach-bench grid-a --duration 60 --seed 42 --auto-close     # run mach-agent react against it
.build/release/mach-bench grid-b --duration 30 --seed 7 --auto-close
.build/release/mach-bench micro --iterations 300 --push-dashboard
DEEPSEEK_API_KEY=$(security find-generic-password -s ProjectMach -a DEEPSEEK_API_KEY -w) \
  .build/release/mach-bench semantic-c --trials 24 --seed 42 --provider all --holo-mode both
.build/release/mach-bench workflow-d --driver builtin   # reference driver; use --driver external for agent scores
.build/release/mach-bench speech-e --repeats 3          # first run asks for Speech Recognition access
.build/release/mach-bench real-apps --driver reference  # Safari, Finder, TextEdit, Preview, Calculator (5 tasks)
.build/release/mach-bench real-apps --driver external   # fixtures + instructions; your agent performs the tasks
.build/release/mach-bench ux-guard --push-dashboard     # takeover fence, overlay isolation, AX co-presence, slot-fill
```

Use `--holo-mode single` until the foveated defect is fixed. The `mach-agent` default is currently `foveated`.

Required permissions: Screen & System Audio Recording, Accessibility (post events), Speech Recognition (for `speech-e` / `voice`), and Microphone (for `voice`).

## Repository map

| Path | Contents |
|---|---|
| `Sources/MachShared` | `MachClock`, `LatencyStats`, `DashboardClient` |
| `Sources/MachCore` | capture, Metal perception, tracking, input, AX/OCR state, `AdaptiveRouter`, `ExperienceCache`, Holo client, `DeepSeekCloudBrain`, `SpeechEngine` |
| `Sources/MachAgent` | `mach-agent` CLI |
| `Sources/MachBench` | `mach-bench` — benchmarks A–E, real-apps and micro |
| `services/` | `holo_server.py`, `bench_holo.py` |
| `benchmarks/` | every measured artifact (JSON / logs) |
| `docs/` | [ARCHITECTURE](docs/ARCHITECTURE.md) · [BENCHMARK-RESULTS](docs/BENCHMARK-RESULTS.md) · [MODEL-COMPARISON](docs/MODEL-COMPARISON.md) · [LATENCY-BUDGET](docs/LATENCY-BUDGET.md) · [MEMORY-BUDGET](docs/MEMORY-BUDGET.md) · [CRITICAL-REVIEW](docs/CRITICAL-REVIEW.md) |
| `dashboard/` | live dashboard server + `dashctl` |
