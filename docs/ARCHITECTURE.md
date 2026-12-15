# Project Mach — Implemented Architecture on Apple M6

*Describes the code as it exists on 2026-12-16 (`Sources/MachCore`, `Sources/MachAgent`, `services/holo_server.py`, `Sources/MachBench`). This is not the target design. Latencies are measured on the M6 (see `docs/BENCHMARK-RESULTS.md`). "Unmeasured" means no artifact exists.*

## 1. Processes

| Process | Language | Role | Measured footprint |
|---|---|---|---|
| `mach-agent` (`Sources/MachAgent`) | Swift 6.4 CLI | `react` (reflex loop), `assist` / `route` / `voice` (semantic), `inspect`, `stability`, `check-perms`, `self-test` | < 100 MB (not running during measurement) |
| `holo_server.py` (`services/`) | Python + MLX-VLM | Warm local grounding: `POST 127.0.0.1:4790/ground`, `GET /health` | **1.3 GB RSS**; MLX active 0.93 GB, peak 1.92–2.16 GB; warm load 1.5 s (cold + download 209 s) |
| DeepSeek V4.1 Flash 1214 (`deepseek-flash`; non-thinking fast mode for simple actions, thinking mode for complex reasoning and recovery) | Cloud (api.deepseek.com, OpenRouter fallback) | Complex / unresolved actions via streaming SSE | network only |
| `mach-bench` (`Sources/MachBench`) | Swift CLI | Independent benchmarks A–E + micro; never imported by the agent | < 100 MB |
| `dashboard/server.mjs` | Node | Live state at `127.0.0.1:4789` | 64 MB |

Permissions: Screen Recording, Accessibility / post-event, Speech, Microphone. `mach-agent` embeds its Info.plist in a `__TEXT,__info_plist` Mach-O section (`PermissionMetadata.swift`). `mach-bench speech-e` instead re-launches itself inside a generated ad-hoc-signed `MachBenchSpeech.app`.

## 2. Reflex path (`mach-agent react`) — Benchmarks A/B

```
WindowServer frame (75 Hz panel)
  └─ ScreenCapturePipeline (SCStream, BGRA, 60–120 fps requested, queueDepth 3)   frame-acq   0.5 ms display→callback
       └─ IOSurface → MTLTexture (CVMetalTextureCache, zero-copy)                  ~11 µs
            └─ MetalPerceptionEngine / PerceptionShaders (runtime-compiled MSL)
                 tile diff vs previous frame                                       gpu-diff    0.33–0.36 ms
                 └─ TileComponents: dirty tiles → connected regions                dirty-roi   0.02 ms
                      └─ ReactionLoop: pick candidate, reclick throttle,
                         header mask                                               ctrl-loop   1.5–1.8 ms
                           └─ NativeInputController: CGEvent move/down/up
                              (.cghidEventTap), user-takeover listener aborts       input-disp  0.06 ms
                                                                     agent display→click p50 ≈ 2.3 ms
```
End-to-end as seen by the benchmark: **12.87 ms mean**. That is bounded by one 13.3 ms frame at 75 Hz, so 4,500 hits/min = one click per refresh. The detector is purely temporal (it clicks what changed) and has no semantic model.

## 3. Semantic path (`AdaptiveRouter`, 7 tiers)

`AdaptiveRouter.route(prompt:)` walks tiers in order and returns the first confident proposal. In code, `RouteTier` = `shortcut, experience, tracked, accessibility, ocr, holo, cloud` (+ `unresolved`).

| # | Tier | Implementation | Gate | Measured |
|---|---|---|---|---|
| 1 | **shortcut** | Static table (save → CMD+S, undo, find, new tab, …) + `press <chord>` | exact match | 0.013–0.019 ms (single sample) |
| 2 | **experience** ("PastForward") | `ExperienceCache` keyed by (context, prompt). Re-verified before reuse by a live AX control at the stored point **or** a visual patch fingerprint | verification must pass, else cache invalidated | unmeasured as a distribution |
| 3 | **tracked** | `PersistentDesktopState` label table from earlier AX/OCR observations; `GroundedTemplateTracker` (48 px patch, Metal SAD, ±32 px search) keeps grounded targets alive across frames | routingConfidence ≥ 0.72 | known-ui 0.33 ms (tracking only, after one Holo grounding) |
| 4 | **accessibility** | `DesktopStateEngine.accessibilityTargets(budgetMs: 100)` + label match | AX trusted | micro ax-resolve 88 µs; D task 4 re-resolve p50 0.96 ms |
| 5 | **ocr** | `SemanticCapture` opens a window SCStream (hard-coded 60 fps); Vision **`.fast`** on the window | confidence ≥ 0.72; still frontmost | 12 ms @ 720p, 41 ms @ 1080p; **dark-mode weak** |
| 6 | **holo** | `LocalGroundingClient` → `holo_server.py` (client `maxSide: 720`, which the **server rewrites to 1280**; timeouts 10 s request / 0.75 s health) | only for pointing verbs (`click, tap, press, select, open, choose, locate`) and no "then" | 326–352 ms p50 @1280×720 (75 %); 161 ms @728×392 (50 %) |
| 7 | **cloud** | `DeepSeekCloudBrain`: streaming SSE, `deepseek-flash` (OpenRouter `deepseek/deepseek-v4.1-flash-1214` fallback), JPEG crop of dirty rects + up to 120 structured visible elements; output DSL `C x y` (**0–1000 normalized**), `E <id>`, `K chord`, `T text`, `S dy`, `DONE`; thinking mode for complex prompts | key from env, then Keychain `ProjectMach/*` with `interactionNotAllowed` | cloud-simple first action **679 ms** p50 (C v3); cloud-complex 514 ms (single sample) |

Afterwards, `AdaptiveRouter.execute` re-checks that the frontmost context is unchanged, then posts through `NativeInputController`. `publish` pushes **each** route's latency to the dashboard stage of its tier: last sample, not median.

## 4. Speech path (`SpeechEngine`, `mach-agent voice`)

SFSpeechRecognizer, on-device, partial results, 20 ms buffers from the mic or from file (`recognizeAudioFile(chunkMs: 20)`). Interruptions run on a separate serial queue from command recognition. **No latency has been measured.** Benchmark E is blocked on Speech Recognition approval.

## 5. Frequencies

| Loop | Rate |
|---|---|
| Display | 75 Hz (this panel) |
| Reflex capture | requested up to 120 fps; delivered ≤ 75 Hz by the panel; MachBench micro at 60 fps measured 55 fps effective |
| Semantic capture (`SemanticCapture`) | 60 fps, opened on demand per route, kept alive as a `VisualPreview` lease when a visual fingerprint is cached |
| Template tracking | every captured frame while a grounded target is live |
| Holo | on demand; one inference at a time (Python `LOCK` serialises; concurrent requests queue) |
| Cloud | on demand; streaming |
| Speech | 20 ms audio buffers (50 Hz) |

## 6. 24 GB unified-memory budget (measured where possible)

| Component | Measured | Note |
|---|---|---|
| Holo-3.1-0.8B 8-bit server | 1.3 GB RSS; MLX 0.93 GB active, 1.92–2.16 GB peak | measured via `/health` and `ps` |
| SCStream buffers 1920×1080 BGRA ×(queueDepth 3–5) | ≈ 25–40 MB | 8.3 MB per frame, computed |
| Metal textures (2× 1080p + tiles) | ≈ 17 MB | computed |
| `mach-agent` / `mach-bench` | < 100 MB each | |
| Speech (on-device model) | unmeasured | system-managed (`speechrecognitiond`) |
| **Project Mach total** | **≈ 2.5–3 GB peak** | |
| Rest of the system at measurement time | 6.6 GB active, 6.5 GB inactive, 3.1 GB wired, 4.7 GB compressed; 66 % free per `memory_pressure` | the user's IDEs and assistants are running |

Conclusion: the 24 GB budget is not the constraint for an 0.8B local model. A 3–7B local VLM (4-bit, ~2.5–5 GB) would also fit. Holo latency, not memory, limits the local tier. There has been no concurrent soak test.

## 7. Interaction layer, co-presence and overlay isolation

| Concern | Mechanism | Evidence |
|---|---|---|
| Agent cursor | `SkydiveCursorOverlay` + `CursorCanvas`: separate click-through cursor layer, glide + click ripple, `preferredFrameRateRange` capped at min(120, display max) | code; 75 Hz on the reference panel |
| HUD / modes | `FloatingHUD`: Guide, Assist, Execute, Local-Only (only Execute posts events) | code |
| No self-observation | Capture uses `SCContentFilter(display:excludingApplications:[agent]:exceptingWindows:)` instead of relying on `sharingType = .none` alone | `ux-guard` M3: 0 overlay pixels with exclusion vs 39,211 in the control capture |
| Background-first actions | Prefer `AXPress` / `AXValue` on the target element; no cursor travel, no activation | `ux-guard` CP: 50/50 verified, 0 px cursor displacement, 0 focus steals. `AXPress` on a non-key window can return `kAXErrorFailure` (−25200) after the action ran, so success must be judged on the verified effect |
| Takeover | Physical input → epoch bump → writer barrier closed → held synthetic keys released (ledger) → "Waiting for mouse" → reconcile | `ux-guard` M5 reference fence: p50 0.57 ms, p95 4.5 ms onset → verified release; 0 post-barrier commits |
| Hard cancel | Double-Escape within ≤ 1.0 s | `ux-guard` M5 classifier: 250 / 950 ms cancel, 1050 ms does not |
| Clarification | Missing slot → inline prompt anchored to the control → answer committed only if the context fingerprint is unchanged → AX readback | `ux-guard` M7/M8 reference: 0 stale commits |
| Visual identity (re-finding the same element) | **Apple Vision `VNGenerateImageFeaturePrintRequest` / `VNFeaturePrintObservation` + Metal 4 template tracking** is the production choice. Not yet integrated; tracking today is `GroundedTemplateTracker` (Metal SAD). MobileCLIP2-S0 is **not** shipped: its checkpoints are under Apple's ML research model licence (research, non-commercial) | — |
| Not yet in code | top-centre capsule, six-lobed voice orb, retained Teach cards, `Observe` mode | — |

## 8. Benchmark harness (`mach-bench`)

`grid-a`, `grid-b` (pixel-only reaction), `micro` (M6 primitives), `semantic-c` (held-out grounding, offscreen real AppKit scenes, DeepSeek `--deepseek-coords normalized|pixel`), `workflow-d` (reversible `/tmp/mach-workflow-bench` tasks; built-in or external driver; guarded input), `speech-e` (say → 20 ms real-time PCM → on-device SFSpeech), `ux-guard` (M5 takeover fence, M3 overlay update + `SCContentFilter` isolation, background AX co-presence, M7/M8 clarification slot-fill), `real-apps` (5 multi-step tasks in Safari, Finder, TextEdit, Preview and Calculator, verified via a local HTTP server, `zipinfo`, PDFKit and files on disk; reference or external driver). Results go to `benchmarks/*.json`; `--push-dashboard` posts medians.
