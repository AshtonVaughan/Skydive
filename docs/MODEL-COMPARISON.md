# Model Comparison — GUI grounding on Apple M6

*Measured rows come from `mach-bench semantic-c` (Benchmark C: held-out 1280×720 scenes rendered from real AppKit controls, light + dark, strict hit = point inside the control's visible bezel). Published rows are vendor / paper figures. **They have not been reproduced here.** 2026-12-16.*

## 1. Head-to-head, 24 held-out trials (`benchmarks/officialC-v4-24trials-seed42.json`)

Identical 24 scenes for every provider: 5 button, 5 icon, 5 checkbox, 4 slider and 5 menu targets; 12 dark and 12 light.

| Provider | Strict hits | Wilson 95 % CI | p50 latency | p95 | TTFT p50 | Button · Icon · Checkbox · Slider · Menu | Dark / Light |
|---|---|---|---|---|---|---|---|
| **DeepSeek V4.1 Flash** (`deepseek-flash`, thinking off, 0–1000 coords) | **22/24 = 91.7 %** | 74–98 % | 767 ms (first action **761 ms**) | 975 ms | 677 ms | 100 · 60 · 100 · 100 · 100 | 92 / 92 |
| **Holo-3.1-0.8B MLX 8-bit, single pass @ 1280×720** | **20/24 = 83.3 %** | 64–93 % | **329 ms** | 508 ms | 233 ms | 60 · 60 · 100 · 100 · 100 | 92 / 75 |
| Holo-3.1-0.8B, **foveated** (768 px coarse → 384 / 512×256 native crop) | 1/24 = 4.2 % | 1–20 % | 347 ms (coarse 195 + fine 151) | 352 ms | 99 ms | 0 · 20 · 0 · 0 · 0 | 0 / 8 |
| Apple Vision OCR `.fast` (label match) | 8/24 = 33.3 % | 18–53 % | **9 ms** | 15 ms | — | 40 · 0 · 40 · 0 · 80 | 17 / 50 |
| *Composed* OCR exact-match → DeepSeek | 21/24 = 87.5 % | 69–96 % | 674 ms (mean 506) | 979 ms | — | 100 · 60 · 100 · 75 · 100 | 92 / 83 |
| *Composed* OCR exact-match → Holo foveated | 9/24 = 37.5 % | 21–57 % | 333 ms | 363 ms | — | — | — |
| *Derived* OCR exact-match → Holo single | **21/24 = 87.5 %** | 69–96 % | 321 ms (**mean 234 ms**) | — | — | — | — |

The composed and derived rows reuse the per-trial calls above. OCR is trusted only on an exact label match (9/24 trials, 8 of them correct; the miss was a slider prompt, where OCR finds the label beside the slider). Latency is OCR plus the fallback, run sequentially. The derived row was computed after the run from the same JSON.

**Reading it:** DeepSeek is the most accurate but about 2.3× slower than local Holo. The DeepSeek vs Holo-single gap (91.7 vs 83.3 %) is **not significant** at n = 24, because the intervals overlap. Icons are the shared weak spot (3/5 for both). Holo single is faster than the 300 ms `local-ai` budget only below p50; p50 329 ms is over it.

## 2. Holo-3.1-0.8B: single vs foveated, and why foveated fails

`services/holo_server.py` foveated mode runs a 768 px coarse pass, then a native-pixel crop pass around the coarse point.

| Evidence | Result |
|---|---|
| Coarse stage alone (768 px, 195 ms) | would hit **16/24 = 67 %** |
| After the fine crop pass | **1/24** |
| Crop probe (`benchmarks/holo-crop-probe.py` → `holo-crop-probe.txt`) | same crop sent as a plain single pass: **native 384×384 → 52 / 149 / 192 px error**; **upscaled 2× to 768×768 → 3 / 150 / 39 px** |

At native 384×384 input, Holo returns wrongly scaled normalized coordinates. For the Save button, x is correct (471) but y is compressed (137 vs the correct 271). With the same pixels upscaled to 768 px, the output is correct. This is a small-input preprocessing or model behaviour issue, not a bench or server mapping bug: the coarse stage and single mode use the identical mapping and are correct. **Fix options:** (a) upscale crops to ≥ 768 px before the fine pass (costs about 250 ms instead of 150 ms; total ≈ 445 ms, slower than single); (b) return the coarse point when the fine point moves it > ~40 px; (c) drop foveation and use single mode. Today, **single mode is strictly better** (83 % vs 4 % at lower latency), and `mach-agent`'s `--holo-mode foveated` default should change.

### Holo resolution scaling (`benchmarks/holo-m6-scaling.json`, 6 trials on one image: 3 large buttons × 2)

| Input | TTFT p50 | Total p50 | Hits |
|---|---|---|---|
| 512×288 | 54 ms | 131 ms | 0/6 |
| 768×432 | 96 ms | 173 ms | 6/6 |
| 1280×720 | 226 ms | 305 ms | 6/6 |
| 1920×1080 | 614 ms | 694 ms | 6/6 |

On held-out mixed targets (Benchmark C, `officialC-all-seed42.json`), inference at 728×392 scored only **6/12 = 50 %** at 161 ms, versus 75–83 % at 1280×720. The scaling table overstates accuracy at low resolution.

Memory: MLX active 0.93 GB, peak 1.38–2.16 GB, server RSS 1.3 GB. Warm load 1.4–1.5 s.

## 3. DeepSeek V4.1 Flash 1214

| Variant | Accuracy | Latency | Evidence |
|---|---|---|---|
| fast, **pixel**-coordinate prompt | 6/12 = 50 % (button 0 %, slider 0 %) | first action 613–722 ms | `officialC-all-seed42.json`, `benchC-20261216-000938.json` |
| fast, **0–1000** prompt, n = 12 | 10/12 = 83.3 % | first action 679 ms | `officialC-v3-normalized-seed42.json` |
| fast, **0–1000** prompt, n = 24 | **22/24 = 91.7 %** | first action **761 ms**, TTFT 677 ms | `officialC-v4-24trials-seed42.json` |
| **thinking** mode (structured `E <id>` element choice) | not measured on Benchmark C | 506 ms TTFT / 514 ms total, **single sample** | dashboard `cloud-complex` |

Under the pixel prompt the model mixed conventions: x in pixels (ratio 1.00), y scaled by 1000/720 for buttons and sliders and in pixels for checkboxes and menus. An explicit 0–1000 instruction fixes this. Production `DeepSeekCloudBrain` uses 0–1000. Measured TTFT (570–677 ms) is about 2× the published ~300 ms, which suggests network distance from this machine to the API.

## 4. Apple Vision OCR

| Level | Latency | Notes |
|---|---|---|
| `.fast` @ 1280×720 | 8.7–12 ms p50 | 33 % strict on C; **dark 17 % vs light 50 %**; cannot ground icons or sliders by design |
| `.fast` @ 1920×1080 | 41.0 ms p50 | `micro-20261215-232715.json` |
| `.accurate` @ 1920×1080 | 88.4 ms p50 | same |
| `.accurate`, window crop (D task 4) | 85 ms | read the dark-mode label `.fast` missed; within 3.2 px of AX |

## 5. Published reference numbers (not reproduced here)

| Model | Size | Published accuracy | Published latency | Source | Status in Mach |
|---|---|---|---|---|---|
| Holo-3.1-0.8B (MLX 8-bit / MXFP8) | 0.8B | 78.6 % WebClick (8-bit) vs 73.6 % (4-bit) | 38.9 ms vision encode, **92.3 ms TTFT @ 720p** on M5 Max with MLX-VLM PR #2822 | published | deployed; **we measure 233 ms TTFT @ 1280×720 on M6**, suggesting the PR #2822 path is not in our build |
| GoClick-Base | 0.2B | 75.2 % ScreenSpot-v2 | 37.7 ms TTFT, 4.1 ms/token (NVIDIA L20) | published | not integrated |
| GoClick-Large | 0.8B | 81.1 % ScreenSpot-v2 | — | published | not integrated |
| MobileCLIP2-S0 | 11.4M image encoder | (embeddings, not grounding) | ~1.5 ms (mobile) | published | **not shipped**: checkpoints are under Apple's ML research model licence (research / non-commercial). Production visual identity uses Apple Vision `VNFeaturePrintObservation` + Metal 4 template tracking (selected, not yet integrated) |
| Offstage macOS-Ground v2 4B MLX 8-bit | 4B, ~4.8 GB | 97.26 % native macOS 27 controls, 91.33 % ScreenSpot-v2 Desktop | — | published | not integrated; fits the memory budget (see MEMORY-BUDGET) |
| Dexter-1 0.8B (MLX) | 0.8B | — | ≥ 700 ms round-trip on Apple silicon | published | not integrated |
| Qwen3-VL 2B (Opensky) | 2B | — | 1,142 ms median local pointing, M3 Max (7 screenshots) | published | not integrated |
| DeepSeek V4.1 Flash 1214 | cloud | 83.3 % OSWorld (published) | ~300 ms TTFT, 477 tok/s | published | deployed; measured 91.7 % on Benchmark C, 677 ms TTFT |

Highest-value next experiments: Offstage macOS-Ground 4B (its published native-macOS accuracy targets our weakest category, icons), and the MLX-VLM PR #2822 path for Holo (it could bring single-pass 720p under the 300 ms budget).
