# Slipstream — Critical Review

*Internal engineering review of the implementation (`Sources/MachCore`, `Sources/MachAgent`, `services/holo_server.py`) against the measured artifacts in `benchmarks/`. 2026-12-16.*

**Bottom line.** Slipstream has a reflex layer: a pixel-change detector that clicks whatever just appeared, in 2.3 ms of compute. It beats OpenAI Skydive Fastest's reaction benchmark by about 14×. That is real, verified and reproducible. But it is a different task from what makes OpenAI Skydive useful. On semantic grounding, the best measured stack hits 75–83 % on 12 synthetic scenes at 350–700 ms. There is no OSWorld-style agent result at all yet. Claims of "beating OpenAI Skydive" today are only valid for the reaction benchmark.

---

## 1. What the 12.87 ms Benchmark A/B result proves, and what it does not

**Proves (measured):**
- The capture, GPU diff, changed-region and CGEvent path on M6 is fast and stable. Agent display→click p50 is 2.3 ms, and there were 0 misses in 6,749 clicks across A and B (`officialA/B-v1*.json`, `officialA-agent.log`).
- The change detector ignores static distractors and works regardless of colour, shape or size. B, with 6 hue-matched distractors and 14×14 cells, is as fast and as accurate as A.
- MachBench measurement overhead is small: target present p50 0.41 ms, HID→handler 0.96 ms.

**Does not prove:**
1. **Sub-frame speed.** 4,500 hits/min = 75/s = the panel refresh rate. 12.87 ms ≈ one 13.33 ms frame minus the click lead time. Any agent faster than one frame gets the same score. Below about 13 ms, A/B can no longer tell agents apart. To compare reflex agents, use a 120 Hz panel, or report agent-internal display→click (2.3 ms) as the figure of merit.
2. **Semantic understanding.** In A and B the target is, by construction, the only thing that changes. The agent never decides *what* to click, only *where* something changed. OpenAI Skydive's 178 ms includes a general perception model choosing a target. The latency comparison is apples-to-oranges, and every public statement must say so.
3. **Robustness to real desktops.** Real apps change constantly: cursors blink, animations play, notifications arrive, video plays. A change-only detector clicks all of that. A and B have no adversarial motion. `--min-reclick-ms` and `--header-mask-px` tune the agent to the benchmark's layout.
4. **Long-horizon tasks.** Nothing in A/B exercises planning, memory, recovery or verification.

## 2. Measured bottlenecks (ranked by impact on real tasks)

| # | Bottleneck | Evidence | Impact |
|---|---|---|---|
| 1 | **Local grounding is ~2× over budget, or loses accuracy** | Holo at 1280×720: 75 %, p50 326–352 ms (`local-ai` budget 300 ms). At 728×392: 161 ms but **50 %**. `holo_server.py` silently rewrites `max_side: 720` to 1280 (`effective_max_side = 1280 if max_side == 720`), so clients cannot choose the trade-off and the benchmark changed regime mid-day. | Every non-AX click costs 0.3 s or is a coin flip on icons and buttons |
| 2 | **Icons are unsolved by every provider** | Icon accuracy in C: Holo 33 %, DeepSeek 33 %, OCR 0 %. Router task 5: Holo missed the 36×27 gear by 6 px. | Toolbars are icon-heavy; this is the most common real-world miss |
| 3 | **Cloud first action ~680 ms at 720p** | DeepSeek TTFT p50 570 ms, first parseable `C x y` 679 ms, p95 890 ms (`officialC-v3`). | Inside the 750 ms primary budget but with no margin; p95 is over |
| 4 | **Coordinate-convention fragility** | Under the pixel prompt DeepSeek mixed conventions per element type: x in pixels, y in pixels for checkboxes/menus but 0–1000 for buttons/sliders. Accuracy went 50 % → 83 % when asked explicitly for 0–1000. Production `DeepSeekCloudBrain` already uses 0–1000. | A prompt regression silently halves accuracy; must be guarded by a test |
| 5 | **Dark-mode OCR collapse** | Vision `.fast`: dark 17 % vs light 50 % (C); could not read "Recover Target" on a dark fixture (D task 4); `.accurate` read it, within 3.2 px of AX, but costs 85 ms vs ~12 ms. `AdaptiveRouter` OCR tier uses `.fast` only. | The OCR tier silently fails on dark-mode Macs and escalates to Holo/cloud |
| 6 | **Capture quantisation** | SCK capped at 60 fps on a 75 Hz panel: frame interval p50 17.5 ms, p99 29 ms. `ScreenCapturePipeline` accepts 60–120; `SemanticCapture` hard-codes 60. | Adds ~8.8 ms average wait; a third of the 25 ms stretch |
| 7 | **macOS overlay and permission windows** | `screencaptureui` keeps a full-display window at layer 24 (alive since 14 Dec); a TCC prompt (UserNotificationCenter, layer 8) sat over the screen centre and **took keyboard focus without changing the frontmost app**, eating TextEdit keystrokes. | A naive agent types into a system dialog, and may answer a permission prompt |
| 8 | **TCC needs a bundle** | A bare SwiftPM CLI aborts (SIGABRT) on `SFSpeechRecognizer.requestAuthorization`. MachBench uses a generated ad-hoc-signed `.app`; mach-agent embeds `__TEXT,__info_plist` (present in the binary per `otool`, grant flow untested). TCC grants follow the code signature, so each rebuild can re-prompt. | Speech (Benchmark E) has **zero measurements**; voice is entirely unproven |
| 9 | **Keychain access from unsigned CLIs** | Keychain reads use `interactionNotAllowed`. MachBench reads `ProjectMach/DEEPSEEK_API_KEY` successfully today; official runs inject the key via env as a fallback. An ad-hoc binary not on the item's ACL gets `errSecInteractionNotAllowed` with no prompt. | Cloud tier can fail silently after rebuilds; needs a stable signing identity |

## 3. Unrealistic assumptions and gaps vs. beating OpenAI Skydive on OSWorld 2.1

1. **No agent loop has been benchmarked end-to-end.** D's built-in driver is a script that knows the control IDs. Its ~1 s/task proves the primitives (AX lookup 1 ms, CGEvent, verification), not task competence. The 120 s OpenAI Skydive OSWorld comparison has **no counterpart** yet.
2. **Local-resolution 75 % is on a curated set.** Task 5 has 20 commands, 16 of them designed to be locally resolvable. Real OSWorld instructions are mostly multi-step ("fill this form using…"), which the router correctly sends to cloud. The real-world local rate will be far below 75 %.
3. **Sample sizes are small.** C has n = 12, giving Wilson 95 % CIs of 55–95 % (DeepSeek) and 47–91 % (Holo). DeepSeek > Holo is **not** statistically established. The Holo scaling table is 6 trials on one image.
4. **Synthetic scenes are cleaner than real apps.** C uses real AppKit controls but no web content, no overlapping windows, no Retina 2× scale, no non-English text, no scrolling state.
5. **Dashboard numbers mix definitions.** Pipeline stages are last-writer-wins: the router pushes single samples, the bench pushes medians, and `frame-acq` has two meanings. The OSWorld card showed 40 % / 0.57 s from an obstructed scripted run until it was reset on 2026-12-16.
6. **Memory headroom is assumed, not stress-tested.** The stack itself is small (Holo 1.3 GB RSS / 1.9–2.2 GB peak MLX; Swift processes < 100 MB). But the 24 GB machine already shows 4.7 GB compressed and 3.1 GB wired from the user's other apps. No test has run Holo + capture + speech + a browser concurrently.
7. **Safety of synthetic input is not in the product.** MachBench gates every click and keystroke on window ownership and on foreign modal windows (layers 3–19). `NativeInputController` has good user-takeover detection (a real mouse move aborts posting) and a reclick throttle, but **no** window-ownership or foreign-modal check; `AdaptiveRouter` checks only that the frontmost context is unchanged. Point 7 of §2 shows why that is insufficient.

## 4. Prioritised engineering fixes

| P | Fix | Area | Expected effect | Verify with |
|---|---|---|---|---|
| **P0** | Remove the silent `max_side 720→1280` override in `holo_server.py`; make the client pick the size. Default to **ROI crops**: AX/OCR candidate region or the dirty region, ≤768 px, rather than full frames. | core | Holo 160–175 ms at ≥ 75 % (crop keeps detail where it matters) | `semantic-c --provider holo` at 728 / 1280 / crop |
| **P0** | Port MachBench's input guard (topmost-window owner at the click point; abort when any foreign layer-3–19 window exists) into `NativeInputController`. | core | Prevents typing into TCC prompts or other apps | `workflow-d` task 3 with a prompt on screen must abort |
| **P0** | Run a real agent: `workflow-d --driver external` with `mach-agent`, then a 10–20 task OSWorld 2.1 subset with recorded success and seconds/task. | evaluation | First honest comparison with OpenAI Skydive's 120 s | `/api/osworld` populated by an agent run |
| **P1** | OCR tier: try `.fast` first, then `.accurate` on the **ROI only** when nothing matches or the region is dark (low luma); whole-word matching only (fixes `Save` matching inside `auto-save`). | core | Dark-mode OCR ~17 % → ~light parity; ~25–40 ms on ROIs | `semantic-c --provider ocr` dark vs light |
| **P1** | Icon grounding: send cloud and Holo a ~256 px crop around the toolbar; snap the model's point to the nearest AX control box (toolbar buttons are AX-visible in real apps). | core | Icons 33 % → AX-snapped | C icon subset, n ≥ 30 |
| **P1** | Grow Benchmark C to ≥ 60 trials (n = 12 per kind), add Retina 2× and real-app screenshots; keep a regression test that fails if DeepSeek raw coordinates leave 0–1000. | bench | CIs ±10 pp; catches prompt regressions | `semantic-c --trials 60` |
| **P1** | Get Benchmark E data: approve TCC once; sign MachBench and mach-agent with a stable identity so grants survive rebuilds. | release | First speech-partial / interrupt numbers | `speech-e --push-dashboard` |
| **P2** | Capture at panel rate (75/120 fps) in `SemanticCapture`; expose fps instead of hard-coding 60. | core | −3 to −4 ms mean frame wait | `micro --only frame-acq` |
| **P2** | Dashboard hygiene: the router should push rolling p50 over N≥20, not last sample; split `frame-acq` into `frame-delivery` and `frame-to-texture`. | router + bench | Comparable pipeline numbers | dashboard state diff |
| **P2** | Concurrency soak: Holo + 60 fps capture + speech + Safari for 30 min; record memory pressure, Holo p95 and thermal behaviour. | bench | Validates the 24 GB budget | `stability` + `micro` during soak |

---

## Update — 2026-12-16 (second pass)

**Resolved since the first review:** the silent `max_side 720→1280` override is gone from `holo_server.py`. DeepSeek now runs with an explicit 0–1000 protocol, giving 91.7 % on 24 trials (`officialC-v4-24trials-seed42.json`). The MachBench click guard now distinguishes click-through system overlays from real occluders.

**New findings (evidence in `docs/BENCHMARK-RESULTS.md` §1.4 / §1.6):**

1. **Foveated Holo is broken. It is also the default in `mach-agent`.** 1/24 (4.2 %) vs 20/24 (83.3 %) for single mode, and no faster (347 vs 329 ms). Its own coarse stage would score 16/24. The crop probe shows native 384×384 inputs make Holo return mis-scaled coordinates, while upscaling the same crop to 768 px restores 3 px accuracy. `complete-goal`, `route`, `assist` and `hud` default to `--holo-mode foveated` (`GoalCheck.swift` asserts `defaults.holoMode == .foveated`). **Severity: high. Change the default to `single` now**; re-enable foveation only after the fine pass upscales to ≥ 768 px and falls back to the coarse point when they disagree by more than ~40 px.
2. **Best measured local route:** OCR exact-match → Holo single gives 21/24 (87.5 %) at 234 ms mean with zero cloud calls. It is about as accurate as DeepSeek alone (91.7 %, not significantly different) at about a third of the latency. Do not trust OCR for slider prompts: the only exact-match miss was "Zoom level", where OCR finds the label next to the slider.
3. **Synthetic keystrokes were being dropped.** Benchmark D: 1/3 runs clean. In 2/3 runs typed text never reached the focused fixture or TextEdit while clicks still worked, with no foreign window, no Secure Event Input and no consuming event tap. **Root cause found later:** the driver sent every character with virtual keycode 0 (the physical “A” key) and only overrode the Unicode text; macOS text input (Press-and-Hold) then dropped the first run of characters. Real U.S.-layout keycodes + Shift fixed it. Typed fields are still read back via AX as a guard. `NativeInputController.typeText` should be checked for the same pattern.
4. **Two budget misses remain:** `local-ai` 329 ms (> 300 ms) and `cloud-simple` 761 ms (> 750 ms, up from 679 ms at n = 12). Published Holo TTFT with MLX-VLM PR #2822 is 92 ms at 720p on M5 Max vs our 233 ms, so that path is the most promising local fix.
5. **Benchmark F is too short to back the memory or stability claims.** 15 s of capture only. A 30 min concurrent soak (capture + Holo + speech + browser) is still outstanding.

## Update — real-application benchmark (2026-12-16)

- **Primitives now hold up on real apps.** With the reference driver, all 5 multi-step tasks across Safari, Finder, TextEdit, Preview and Calculator passed in one run with 0 misclicks (`realapps-reference-v1.json`); repeats were 5/5 and 4/5. That is evidence the AX + CGEvent layer works on real software. **It is still not an agent result:** the reference driver knows the answers. The next milestone is `real-apps --driver external` with `mach-agent complete-goal` performing the tasks.
- **Port these driver fixes into `NativeInputController` / `AdaptiveRouter.execute`:** real keycodes when typing; explicit activation after clicking into a background app; read-back of typed text; closed-loop drag confirmation; `AXMainWindow` fallback. Without them, an agent will see the same silent failures the driver hit.
- **Never trust save-panel defaults.** On this Mac TextEdit's Export panel defaulted to iCloud Drive. An agent that "saves a file" can write into the user's cloud storage without noticing.
- **Probing protected folders (Downloads/Documents/Desktop) raises macOS privacy prompts** under the parent app's identity. Benchmarks and the agent should never enumerate those folders speculatively.


## Update — UX guard benchmark (2026-12-16)

- `ux-guard` passes 4/4 (`benchmarks/ux-guard-v1.json`). M5 and M7/M8 validate a **reference** fence and slot-fill pipeline inside `mach-bench`. The OS-level numbers are real: event-tap delivery 0.31 ms p50, verified modifier release 0.57 ms p50, AX round-trips ≈ 0.13 ms, overlay commit 6.5 ms p95. The agent's own takeover and clarification paths still have to be benchmarked once integrated; until then the dashboard `takeover` / `cancel-pending` stages describe the reference, and their notes say so.
- **AX return codes are not ground truth.** `AXPress` on a button in a non-key window returned `kAXErrorFailure` (−25200) on 13 of 25 calls *after* the action ran. An agent that retries on that error will double-click; one that trusts it will report false failures. Verify the effect instead.
- **Capture isolation needs a positive control.** The overlay's sRGB colour arrives colour-converted in captures (255,0,200 → 214,55,191), so a naive "0 overlay pixels" test passes trivially. `ux-guard` calibrates the signature from an unexcluded control capture (39,211 pixels found) before asserting 0 with `SCContentFilter` exclusion.
- The OpenAI Skydive-style visual shell (top-centre capsule, six-lobed voice orb, retained Teach cards, `Observe` mode) is **not yet in code**; the README marks it as such.
