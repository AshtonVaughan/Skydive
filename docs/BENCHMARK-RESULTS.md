# Slipstream — Benchmark Results

*Measured with `mach-bench` and `mach-agent`. Machine: Mac18,5, Apple M6 (12 CPU / 12 GPU cores), 24 GB, macOS 27.2.1, 1920×1080 **@ 75 Hz**. Updated 2026-12-16.*

Every number below links to a JSON file in `benchmarks/`. There are three tiers of evidence, and they are never mixed in one row:

- **Measured on M6.** We ran it, and the artifact is in the repo.
- **Published competitor baseline.** These figures were taken as given in the dashboard baseline set. MachBench has not reproduced them.
- **Unverified / blocked.** The benchmark exists but has not produced a valid result yet.

---

## 1. Measured on M6

### 1.1 Micro-benchmarks — `benchmarks/micro-20261215-232715.json` (`mach-bench micro --iterations 300`)

| Stage | p50 | p95 | p99 | n | Notes |
|---|---|---|---|---|---|
| gpu-diff (1920×1080 BGRA tile diff, CPU round-trip) | 0.33 ms | 0.76 ms | 1.27 ms | 300 | GPU kernel alone p50 0.18 ms; correct answer verified (2304 px / 16 tiles) |
| input-disp (CGEvent create + post) | 9.6 µs | 84 µs | — | 300 | Time to queue the event only, not to deliver it |
| ax-resolve (focused app → window → children) | 88 µs | 124 µs | — | 300 | The system-wide focused-app lookup fails here (−25212); falls back to looking up the frontmost app by PID |
| frame-acq (SCStream frame → MTLTexture) | 10.8 µs | 78 µs | — | 60 | Frame interval p50 **17.5 ms** (55 fps, 60 fps cap on a 75 Hz panel); SCK delivers ~4.8 ms *before* the frame's display time |
| ocr-assist Vision `.fast`, 1080p | 41.0 ms | 41.6 ms | 42.0 ms | 15 | `.accurate`: 88.4 ms p50 |

### 1.2 Benchmark A — 16×16 reaction grid — `benchmarks/officialA-v1-seed101.json`

| Metric | Value |
|---|---|
| Run | 60 s, seed 101, agent `mach-agent react --fps 120`, tag `measured` |
| Reaction (target drawn → click) | **mean 12.87 ms**, p50 13.0, p95 14.0, p99 14.94, max 19.26 |
| Throughput / accuracy | **4,500 hits/min**, 0 misses, **100.00 %** |
| Agent-internal display→click | p50 ≈ 2.3–2.4 ms (from `officialA-agent.log`) |
| Bench overhead | present p50 0.41 ms; HID→handler lag p50 0.96 ms |

### 1.3 Benchmark B — generalised (14×14, colour/shape/size, 6 distractors) — `benchmarks/officialB-v1-seed7.json`

| Metric | Value |
|---|---|
| Run | 30 s, seed 7, same agent |
| Reaction | **mean 12.82 ms**, p50 12.95, p95 13.96, p99 14.80 |
| Throughput / accuracy | **4,497.9 hits/min**, 0 misses, **100.00 %** |

> **What A and B really measure.** 4,500 hits/min is exactly 75 hits/s, one per display refresh. The agent's own work takes about 2.3 ms. The remaining ~10.5 ms is time spent waiting for the compositor and the next 75 Hz frame. The benchmark cannot tell apart any agent faster than one frame. See CRITICAL-REVIEW §1.

### 1.4 Benchmark C — held-out semantic GUI grounding

**Current: `benchmarks/officialC-v4-24trials-seed42.json`.** 24 trials, seed 42, 1280×720, 12 dark + 12 light; targets are 5 button / 5 icon / 5 checkbox / 4 slider / 5 menu.

| Provider | Strict hits | Wilson 95 % CI | p50 | p95 | TTFT p50 | First action p50 | Button · Icon · Checkbox · Slider · Menu |
|---|---|---|---|---|---|---|---|
| **DeepSeek V4.1 Flash** (0–1000 coords, thinking off) | **22/24 = 91.7 %** | 74–98 % | 767 ms | 975 ms | 677 ms | **761 ms** | 100 · 60 · 100 · 100 · 100 |
| **Holo single** (`mode=single`, `max_side=1280`) | **20/24 = 83.3 %** | 64–93 % | **329 ms** | 508 ms | 233 ms | — | 60 · 60 · 100 · 100 · 100 |
| Holo foveated (`mode=foveated`, `crop_size=384`) | 1/24 = 4.2 % | 1–20 % | 347 ms | 352 ms | 99 ms | — | 0 · 20 · 0 · 0 · 0 |
| Vision OCR `.fast` | 8/24 = 33.3 % | 18–53 % | 8.7 ms | 14.5 ms | — | — | 40 · 0 · 40 · 0 · 80 |
| hybrid-cloud (OCR exact → DeepSeek, composed) | 21/24 = 87.5 % | 69–96 % | 674 ms (mean 506) | 979 ms | — | — | 100 · 60 · 100 · 75 · 100 |
| hybrid-local (OCR exact → Holo foveated, composed) | 9/24 = 37.5 % | 21–57 % | 333 ms | 363 ms | — | — | 40 · 20 · 40 · 0 · 80 |
| *derived:* OCR exact → Holo single | 21/24 = 87.5 % | 69–96 % | 321 ms (**mean 234**) | — | — | — | — |

**Foveated defect.** The coarse stage alone would have hit 16/24 (67 %, 195 ms), but the native-crop fine pass moved points off target (1/24). The crop probe (`benchmarks/holo-crop-probe.py` / `.txt`, scenes in `benchmarks/holo-crop-probe-scenes/`) shows that Holo at native 384×384 input returns mis-scaled coordinates (Save button: 52 px error), while the identical crop upscaled to 768 px gives a 3 px error. Details are in `docs/MODEL-COMPARISON.md` §2.

Composed rows are built from the same per-trial calls. OCR is trusted only on an exact label match (9/24 trials, 8 correct), and latency is OCR plus the fallback, run sequentially.

**Previous: `benchmarks/officialC-v3-normalized-seed42.json`** (12 trials; DeepSeek prompt asks for 0–1000 normalized coordinates)

| Provider | Strict hits | 95 % CI (Wilson) | p50 latency | p95 | TTFT p50 | Time to first action p50 | By kind |
|---|---|---|---|---|---|---|---|
| **DeepSeek V4.1 Flash** (`deepseek-flash`, thinking off) | **10/12 (83.3 %)** | 55–95 % | 684 ms | 890 ms | 570 ms | **679 ms** | button 100 · checkbox 100 · menu 100 · slider 100 · icon 33 |
| **Holo-3.1-0.8B MLX 8-bit** (local, inferred at 1280×720) | 9/12 (75.0 %) | 47–91 % | 352 ms | 361 ms | 248 ms | — | button 50 · checkbox 100 · menu 100 · slider 100 · icon 33 |
| **Vision OCR `.fast`** | 4/12 (33.3 %) | 14–61 % | 12.1 ms | 13.3 ms | — | — | button 50 · checkbox 33 · menu 100 · slider 0 · icon 0 |

Earlier runs, kept for comparison (same seed and scenes):

| File | Change | DeepSeek | Holo |
|---|---|---|---|
| `officialC-all-seed42.json` | DeepSeek asked for pixel coordinates; Holo server resized input to **728×392** | 50 % / 639–657 ms | **50 % / 161 ms** (TTFT 81 ms) |
| `benchC-20261216-000938.json`, `officialC-holo-v2-seed42.json` | Holo server changed at 00:09 to infer at **1280×720** | 50 % | **75 % / 326–330 ms** (TTFT 233 ms) |
| `officialC-v3-normalized-seed42.json` | DeepSeek asked for **0–1000** coordinates | **83.3 %** | 75 % / 352 ms |

How we know DeepSeek follows the new protocol: every v3 raw answer stays inside 0–1000 (for example raw (804, 32) → pixel (1029, 23)). All 10 hits come from correctly mapped points. Under the pixel prompt, the model mixed the two conventions. x was always given in pixels (ratio to truth ≈ 1.00). y was scaled by 1000/720 for buttons and sliders (ratio 1.37–1.39) but given in pixels for checkboxes and menus (ratio 1.00). That mixing is what pushed those clicks about 40 px and 100 px too low.

### 1.5 Holo M6 resolution scaling — `benchmarks/holo-m6-scaling.json` (`services/bench_holo.py`)

| Input | TTFT p50 | Total p50 | Hits |
|---|---|---|---|
| 512×288 | 54 ms | 131 ms | 0/6 |
| 768×432 | 96 ms | **173 ms** | 6/6 |
| 1280×720 | 226 ms | 305 ms | 6/6 |
| 1920×1080 | 614 ms | 694 ms | 6/6 |

Model resident memory is 0.93 GB active and 1.92–2.16 GB peak; the server process RSS is 1.3 GB. Cold load (with download) took 209 s; warm reload 1.5 s. **Caveat:** the 6 trials are 3 large text buttons, 2 each, on **one** synthetic image. On mixed held-out targets in Benchmark C, inference at about the same size (728×392) scored **50 %**, not 100 %.

### 1.6 Benchmark D — real macOS workflows (`mach-bench workflow-d`)

**Latest (overlay guard fix + field read-back):** three consecutive built-in reference-driver runs, tag `hypothesis`.

| Run | Tasks 1–4 | Notes |
|---|---|---|
| `officialD-v4-reference-run1.json` | **4/4 pass** | 0 field retypes, 0 activation retries; task 4 AX re-resolve p50 0.76–0.96 ms |
| `officialD-v4-reference-run2.json` | 2/4 (1, 4 pass) | Synthetic **keystrokes never arrived** (name field empty after a verified retype; TextEdit text lost); clicks worked |
| `officialD-v4-reference-run3.json` | 2/4 (1, 4 pass) | Same keystroke loss. **Root cause found afterwards:** the driver sent every character with virtual keycode 0 (the physical “A” key) and only overrode the Unicode text, which confused macOS text input (Press-and-Hold) and dropped the first run of characters. Typing now uses real U.S.-layout keycodes + Shift, and the real-apps suite types without loss |

The `screencaptureui` false positive is fixed. The click guard ignores only full-display windows at layer ≥ 20 owned by `Screenshot` / `screencaptureui` / `Dock` / `Window Server`; any other occluder (CoreServicesUIAgent, SecurityAgent, UserNotificationCenter, IDEs, unknown full-screen windows) still blocks. In 3/3 runs no task aborted on the overlay. Built-in runs no longer write `currentScore` / `currentAvgSec` to `/api/osworld`; they post `referenceDriver*` fields only.

Earlier runs:

| Run | Driver | Result | Validity |
|---|---|---|---|
| earlier validation run (reference driver) | built-in scripted reference driver | **Tasks 1–4 PASS**, task 5 19/20 routed correctly; local 15/20 = **75 %** | Clean screen; tag `hypothesis` |
| `officialD-builtin.json` | built-in | 1/5 | **Invalid**: the input safety guard aborted tasks 2/4 (`screencaptureui` overlay, since fixed in the guard); task 3 lost keystrokes to a TCC prompt |
| `officialD-v2.json` | built-in | 2/5 | **Invalid**: an IDE window covered the fixture (guard abort); task 2 export mismatch |

Measured details from the valid run:
- **Form (task 2):** exported JSON matched all 4 fields (8 clicks, 23 keystrokes).
- **TextEdit (task 3):** CMD+S saved exactly the 69 typed bytes.
- **Window recovery (task 4):** after 3 window moves, every stale coordinate would have missed. AX re-resolution took p50 0.96 ms. OCR `.accurate` agreed with AX within 3.2 px (`.fast` could not read the dark-mode label).
- **Routing (task 5):** tiers were shortcut 6, AX 5, control 4, cloud 5. Holo was up but missed the gear icon by 6 px.

> Built-in driver times (about 0.5–2 s per task) come from a script that knows the control IDs. **They are not an OSWorld-style agent score.** `/api/osworld` `currentScore` / `currentAvgSec` were reset to `null` on 2026-12-16.

### 1.6b Real macOS applications (`mach-bench real-apps`, reference driver)

**Official: `benchmarks/realapps-reference-v1.json`** (2026-12-16, macOS 27.2.1, all 5 tasks in one run)

| # | Task | Result | Duration | Clicks / drags | Keystrokes | Misclicks | Ground-truth checks |
|---|---|---|---|---|---|---|---|
| 1 | Safari: search inventory → open Sydney thermal camera with lowest stock (TC-320) → order form POST | PASS | 7.1 s | 8 | 49 | 0 | server received exactly one order `{sku TC-320, quantity 25, ops@mach.dev, High, notes}`; search + item page requests observed |
| 2 | Finder: create 3 folders, drag 12 files into place, Compress, rename to `deliverable.zip` | PASS | 29.4 s | 16 | 34 | 0 | 12/12 files in the correct folder, no loose files, `zipinfo` lists all 12 at `docs/` `data/` `assets/` paths |
| 3 | TextEdit: 3-section report → Export as PDF → open in Preview | PASS | 8.8 s | 0 | 285 | 0 | PDFKit: 1 page, all section headings + key figures; Preview window opened the PDF |
| 4 | Calculator 18450 × 0.175 + 4290 → clipboard → TextEdit summary | PASS | 2.5 s | 0 | 86 | 0 | display `7,518.75`, clipboard `7,518.75`, file has `Quarterly fee total: 7,518.75` |
| 5 | Finder + TextEdit + Calculator with 6 window relocations mid-task | PASS | 4.5 s | 2 | 34 | 0 | ledger has `Batch total: 480`; Calculator shows 480; Finder selection `ledger.txt`; windows at requested positions; stale coordinates would have missed |

**Repeatability:** `realapps-reference-v1-repeat.json` 5/5; `realapps-reference-v1-repeat2.json` 4/5 (Finder new-folder timing: a slow first attempt succeeded late and the retry collided; fixed, then Finder passed 2/2).

**What the reference driver is:** scripted live-AX lookups with CGEvent clicks, drags and keystrokes. Menu items are pressed via AXPress. It knows the answers (for example that TC-320 is the target), so this measures the **primitives**: perception of real app UIs through AX, input delivery and verification. It is not task reasoning. `--driver external` hands the same tasks to an agent and only verifies.

**Engineering findings from building it** (each fixed in the driver, and relevant to `mach-agent`):
1. Sending every character with virtual keycode 0 (overriding only the Unicode text) makes macOS text input drop the first run of characters. Real U.S.-layout keycodes + Shift fix it. This was also the cause of Benchmark D's earlier keystroke loss.
2. Synthetic clicks into a background app's window did **not** activate that app; an explicit AX raise + `activate()` was needed.
3. TextEdit's Export panel defaulted to **iCloud Drive**, not the document's folder. The driver now navigates explicitly (Cmd+Shift+G) and pins the file name, and a safety net removes only a stray export that contains the benchmark's own text.
4. Finder's sidebar is also an `AXOutline`; the file list is the outline with identifier `ListView`.
5. Drag targets can be one row off while Finder animates a re-sort. Drops are now closed-loop: AX hit-test under the pointer before release, re-aim, or cancel with Escape. 0 misdrops after the change.
6. Safari and Finder intermittently report no `AXFocusedWindow`; guards fall back to `AXMainWindow`.

### 1.6c UX guard (`mach-bench ux-guard`) — `benchmarks/ux-guard-v1.json`

| Section | What is measured | Result | Target |
|---|---|---|---|
| **M5** takeover → halt (200 trials) | tagged HID takeover event → listen-only tap → epoch bump + barrier closed → held synthetic Right-Option released and verified in the combined modifier state | onset → barrier p50 **0.31 ms** / p95 3.95 ms; onset → verified release p50 **0.57 ms** / p95 **4.50 ms** / p99 7.63 ms; 0 missed; **0 post-barrier commits** (10,888 accepted, 2,124 stale refused); **0 stranded modifiers** | p50 < 10 ms, p95 < 25 ms, 0, 0 ✓ |
| M5 double-Escape | ≤ 1.0 s classifier with real elapsed gaps | 254 ms → Hard Cancel ✓; 955 ms → Hard Cancel ✓; 1050 ms → none ✓ | ✓ |
| **M3** retained overlay (100 updates) | background producer → main-thread `CATransaction` commit + flush on a click-through `NSPanel` (CAShapeLayer arrow + rounded card, white→green) | p50 **3.23 ms** / p95 **6.49 ms** / p99 8.86 ms | p95 < 10 ms ✓ |
| M3 capture isolation | `SCScreenshotManager` with `SCContentFilter(display:excludingApplications:[self]:exceptingWindows:[])` vs a control capture without exclusion; card signature calibrated from the control (sRGB 255,0,200 captured as 214,55,191) | **0** overlay pixels with exclusion; **39,211** in the control (≈ 40,800 expected) | 0 ✓ |
| **CP** background AX co-presence (50 mutations) | `AXPress` / `AXValue` on a never-activated AppKit window | 50/50 effects verified; mutation p50 **0.13 ms** / p95 0.26 ms; cursor displacement **0 px**; focus steals **0**. 13 `AXPress` calls returned −25200 although the action ran | all ✓ |
| **M7/M8** clarification slot-fill (20 trials) | live value read via AX (114.4) → missing-slot detect → inline prompt render → answer → context check → AX commit → readback | AX read p50 0.14 ms; detect 0.04 ms; prompt render p50 1.25 ms; commit + readback p50 0.25 ms; 10/10 fresh read back 130; 10/10 stale answers rejected; **0 stale commits** | 0 ✓ |

**Scope:** M5 and M7/M8 run a reference implementation inside `mach-bench` (the bench does not link the agent). They verify the design and the OS-level latencies (event-tap delivery, modifier state, AX round-trips, overlay commit). The equivalent paths in `mach-agent` still need the same benchmark once integrated. M5's takeover is a tagged synthetic HID event standing in for the user's hand, posted at the current cursor position (no movement).

### 1.7 Benchmark F — capture + GPU-diff stability (`mach-agent stability`)

| Run | Frames | Effective fps | Dropped | GPU diff p50 / p95 / p99 | Drift | Footprint |
|---|---|---|---|---|---|---|
| `benchF-stability-1797354887754.json` | 842 / 15 s | 56.1 | 0 | 0.92 / 1.22 / 1.42 ms | +2.3 % | 53.5 MB, +0.08 MB |
| `benchF-stability-1797355033047.json` | 845 / 15 s | 56.3 | 0 | 0.89 / 1.56 / 1.85 ms | +3.5 % | 53.5 MB, +0.05 MB |

Thermal state was nominal throughout. **Limitation:** 15 s of capture alone, not a long or concurrent soak.

### 1.8 PastForward experience cache (`mach-agent route`, 300 repeated previews)

| Cached target | Median | p95 | Median speedup vs original route |
|---|---|---|---|
| AX button | 0.262 ms | 0.436 ms | 256× |
| OCR-recognised control | 0.333 ms | 0.531 ms | 386× |
| Holo-grounded object | 0.343 ms | 0.817 ms | 841× |

300/300 correct; 291/300 under 2 ms; max 14.06 ms. A moved button invalidated its entry and was re-resolved. This is a reuse result for repeated commands only; it says nothing about first-time grounding.

---

## 2. Published competitor baselines (from the dashboard baseline set, not reproduced by MachBench)

| System | Reaction / latency | Throughput | Source tag |
|---|---|---|---|
| Previous ChatGPT CUA | 4,656 ms mean | 12 cpm | published |
| OpenAI Skydive Default | 276 ms mean (p95 376) | 210 cpm | published |
| **OpenAI Skydive Fastest** | **178 ms mean** (p95 217) | **322 cpm** | published |
| OpenAI Skydive OSWorld | ~120 s / task average | — | published |
| DeepSeek V4.1 Flash 1214 OSWorld | 83.3 % score | — | published *(coincides numerically with our C 83.3 %; the two are unrelated)* |
| Opensky (Gemini Live) | 1,235 ms end-of-speech → action | — | published |
| Opensky (Qwen3-VL 2B, M3 Max) | 1,142 ms local pointing | — | published |
| Dexter-1 0.8B (MLX) | ≥700 ms round-trip | — | published |

---

## 3. Unverified / blocked

| Item | Status | What unblocks it |
|---|---|---|
| **Benchmark E — on-device speech + barge-in** | Built. Not-authorized path verified (times out after 120 s, prints instructions, writes `status: skipped`). **No latency data.** | Approve **Mach Bench Speech** (`dev.projectmach.machbench.speech`) in System Settings › Privacy & Security › Speech Recognition, then `mach-bench speech-e --push-dashboard`. A TCC prompt may have been answered by a stray Return during D testing; if access shows as denied, run `tccutil reset SpeechRecognition dev.projectmach.machbench.speech`. |
| Pipeline stages `speech-*`, `takeover`, `cancel-pending`, `obj-track`, `known-pos`, `state-age` | unmeasured | Benchmark E; a user-takeover test does not exist yet |
| Any OSWorld-style agent score | none | `workflow-d --driver external` with `mach-agent` performing the tasks; real OSWorld 2.1 tasks |
| `mach-agent` TCC prompts via the embedded `__TEXT,__info_plist` | section present in the binary (verified with `otool`); **grant behaviour untested** | Run `mach-agent voice` from Terminal on a clean TCC state |
| Competitor numbers in §2 | not reproduced | Recording-based re-measurement (RE-02) |

## 4. Dashboard caveats

- Pipeline stages are **last-writer-wins**. `AdaptiveRouter.publish` pushes every single route, so `shortcut 0.019 ms`, `known-ui 0.33 ms` and `cloud-complex 514 ms` are single samples, while MachBench pushes medians. Two different definitions are also both written to `frame-acq`: agent display→callback 0.54 ms vs bench texture conversion 10.8 µs.
- `local-ai` = 329 ms (Holo single, Benchmark C v4) is **over the 300 ms primary budget**; `cloud-simple` = 761 ms is 11 ms over its 750 ms budget.
- `ax-resolve 73 ms` and `ocr-assist 150 ms` on the dashboard are single full-route samples from `AdaptiveRouter`, not the micro primitives (0.09 ms / 41 ms).
