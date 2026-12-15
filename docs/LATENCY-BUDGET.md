# Latency Budget — measured stage by stage on the M6

*Budgets (primary / stretch) are the dashboard pipeline targets. "Measured" cites a benchmark artifact. `n=1` marks single router samples pushed by `AdaptiveRouter.publish`; treat them as indicative only. 2026-12-16.*

## 1. Reflex path (known visual target: Benchmarks A/B)

| Stage | Budget P / S | Measured p50 | Source | Verdict |
|---|---|---|---|---|
| Wait for next frame | — | 0–13.3 ms (75 Hz) | panel | dominant term |
| Frame acquisition (display → SCK callback) | 3 / 1 ms | 0.54 ms | agent log, n=2348 | stretch ✓ |
| SCK buffer → MTLTexture | — | 0.011 ms | `micro-20261215-232715.json` | ✓ |
| GPU visual change detect (1080p diff) | 2 / 0.5 ms | 0.35–0.37 ms (agent); 0.33 ms (micro); 0.89–0.92 ms (Benchmark F, 60 fps sustained) | agent log, micro, `benchF-stability-*.json` | stretch ✓ (F: primary ✓) |
| Changed-region ID | 3 / 1 ms | 0.02 ms | agent log | stretch ✓ |
| Control-loop decision | 5 / 2 ms | 1.74–1.85 ms | agent log | stretch ✓ |
| Native input dispatch (move/down/up) | 2 / 1 ms | 0.06 ms (agent); 9.6 µs post-only (micro) | agent log, micro | stretch ✓ |
| HID event → app handler | — | 0.96 ms | `officialA-v1-seed101.json` (`eventDispatchLag`) | ✓ |
| **Agent display → click** | — | **≈ 2.3 ms** | agent log | ✓ |
| **Benchmark target present → click** | 50 / 25 ms | **12.87 ms mean, p99 14.9** | `officialA-v1-seed101.json` | stretch ✓ (frame-bound) |

The spec's illustrative 27.8 ms known-target budget assumes 60 Hz; on this 75 Hz panel the measured total is 12.9 ms. At 120 Hz the frame wait would fall to ≤ 8.3 ms. Note that the SCStream capture caps at 55–56 fps effective when 60 fps is requested (micro, Benchmark F).

## 2. Semantic path (`AdaptiveRouter` tiers)

| Tier / stage | Budget P / S | Measured | Source | Verdict |
|---|---|---|---|---|
| Keyboard shortcut | 20 / 10 ms | 0.002–0.019 ms | router, n=1 | stretch ✓ |
| Known position (PastForward experience hit) | 8 / 3 ms | **0.26 / 0.33 / 0.34 ms** median for AX / OCR / Holo targets (p95 0.44–0.82 ms); 291/300 < 2 ms, max 14.06 ms | `mach-agent route`, n=300 | stretch ✓ |
| Known UI / tracked object (template track) | 50 / 25 ms | 0.33 ms p50 / 0.53 ms p95 (tracking only, after one grounding) | `mach-agent`, 101 frames | stretch ✓ |
| AX resolution — focused-window chain | 75 / 30 ms | 0.088 ms | micro, n=300 | stretch ✓ |
| AX resolution — full route incl. target enumeration | 75 / 30 ms | **73.2 ms** | router, n=1 | primary ✓ (stretch ✗) |
| AX re-resolution after window move | — | 0.96 ms p50 | `officialD-v4-reference-run1.json` | ✓ |
| OCR `.fast` @720p (grounding only) | 150 / 75 ms | 8.7 ms p50 | `officialC-v4-24trials-seed42.json` | stretch ✓ |
| OCR `.fast` @1080p | 150 / 75 ms | 41.0 ms | micro | stretch ✓ |
| OCR tier — full route (capture + OCR + match) | 150 / 75 ms | **150.0 ms** | router, n=1 | at primary limit |
| **Local AI grounding** (Holo single @1280×720) | 300 / 150 ms | **329 ms p50**, p95 508 ms | `officialC-v4-24trials-seed42.json` | **over budget** |
| Local AI grounding (Holo @728×392) | 300 / 150 ms | 161 ms (but 50 % accuracy) | `officialC-all-seed42.json` | primary ✓ / accuracy ✗ |
| Complex local grounding | 600 / 300 ms | 304.6 ms | `holo-m6-scaling.json` 720p | primary ✓ |
| **Cloud simple → first action** (DeepSeek) | 750 / 350 ms | **761 ms p50**, p95 975 ms; TTFT 677 ms | `officialC-v4-24trials-seed42.json` | **over budget** (by 11 ms; was 679 ms at n=12) |
| Cloud complex → first action (thinking) | 1500 / 750 ms | 514 ms | router, n=1 | stretch ✓ (single sample) |
| Hybrid OCR → Holo single | — | **234 ms mean**, 321 ms p50, 87.5 % | derived from `officialC-v4` | — |

## 3. Speech path (Benchmark E)

| Stage | Budget P / S | Measured |
|---|---|---|
| Partial transcript delay | 100 / 50 ms | **unmeasured**: Speech Recognition permission not granted |
| Voice interruption detect | 100 / 50 ms | unmeasured |
| Simple spoken command | 200 / 100 ms | unmeasured |
| Familiar / complex voice → first action | 350 / 1000 ms | unmeasured |

`mach-bench speech-e` streams 20 ms chunks in real time and reports all three. The only blocker is the one-time permission prompt.

## 4. Unmeasured stages

`obj-track`, `state-age`, `takeover`, `cancel-pending`, and all `speech-*` stages.

## 5. Where the budget is lost

1. **Local AI is 10 % over budget** at the accuracy we need. The cheapest wins are the published MLX-VLM PR #2822 path (92 ms TTFT reported on M5 Max vs our 233 ms), or a ROI crop **upscaled to 768 px**: about 250 ms measured in the crop probe, with correct coordinates.
2. **Cloud first action ≈ TTFT + 85 ms.** TTFT (677 ms) is about 2× the published 300 ms, which points to network distance. Prefetching or keeping the connection warm, and sending smaller crops, are the levers.
3. **Full AX and OCR routes (73 ms / 150 ms, n=1)** cost far more than their primitives (0.09 ms / 9 ms), so the time goes to tree enumeration and capture setup. `SemanticCapture` opens a fresh SCStream per route; keeping it warm would remove most of the OCR-tier overhead.
