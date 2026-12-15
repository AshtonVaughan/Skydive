# Memory Budget — 24 GB unified memory, M6

*Measured on 2026-12-16 with `ps` RSS, `/health` (MLX allocator), `vm_stat` / `memory_pressure`, and Benchmark F (`task_vm_info.phys_footprint`). Desktop numbers are a snapshot of this Mac with a normal developer workload (IDEs, browsers) running.*

## 1. Project Mach components

| Component | Measured | Planned budget | Evidence |
|---|---|---|---|
| Holo-3.1-0.8B MLX 8-bit server (`holo_server.py`) | **1.3 GB RSS**; MLX active **0.93 GB**, peak **1.38–2.16 GB** (peak grows with input size; 1080p and foveated passes push it up) | 3 GB | `/health`, `ps` |
| Capture + GPU diff pipeline (`mach-agent stability`, 1080p @ 60 fps) | **53.5 MB** phys footprint, drift **< 0.1 MB** over 15 s | 1 GB (buffers) | `benchF-stability-*.json` |
| SCStream buffers 1080p BGRA, queueDepth 3–5 | ≈ 25–40 MB (8.3 MB/frame, computed) | — | config |
| Metal textures (2 × 1080p + tile buffers) | ≈ 17 MB (computed) | — | `PerceptionShaders` / micro |
| `mach-bench` process | < 100 MB | — | `ps` |
| Dashboard (`node server.mjs`) | 64 MB | — | `ps` |
| On-device speech (`speechrecognitiond`, system) | **unmeasured** (Benchmark E blocked) | 1 GB | — |
| Visual identity: Apple Vision `VNFeaturePrintObservation` + Metal 4 tracking (MobileCLIP2 not shipped — research-only licence) | not integrated (Vision model is system-managed) | 0.5 GB | — |
| **Project Mach total (measured parts)** | **≈ 1.5 GB steady, ≈ 2.4 GB peak** | ≈ 6.5 GB | |

## 2. Whole-machine snapshot (same moment)

| Category | GB |
|---|---|
| Total | 24 |
| Active | 6.57 |
| Inactive (reclaimable) | 6.45 |
| Wired | 3.10 |
| Compressed | 4.73 |
| Free | 2.45 |
| `memory_pressure` system-wide free | **66 %** |

The machine already compresses 4.7 GB because of the rest of the desktop workload, not Project Mach. Mach's share is under 10 % of RAM.

## 3. Headroom for model upgrades

| Option | Extra memory | Fits? |
|---|---|---|
| Keep Holo 0.8B, add GoClick-Base 0.2B | ≈ +0.5 GB | yes |
| Add Offstage macOS-Ground v2 4B MLX 8-bit as icon/macOS fallback | ≈ +4.8 GB (published) | yes, total ≈ 7 GB peak; watch compression with heavy foreground apps |
| Replace Holo with a 7B 4-bit VLM | ≈ +3–4 GB | yes, but latency, not memory, is the limit |

**Conclusion:** memory is not the constraint on a 24 GB M6. Latency (Holo 329 ms, DeepSeek 761 ms) and accuracy on icons are. Open item: no concurrent soak test yet. Benchmark F ran 15 s of capture alone; it has not run with Holo inference, speech and a browser together. Recommended: 30 min soak of `stability` + repeated `semantic-c` + `speech-e`, logging `memory_pressure` and Holo p95.
