# Slipstream

**Your Mac sees the screen, hears you, and acts — open-source native Apple Silicon alternative to OpenAI Skydive.**

<p>
  <img alt="macOS 15+ Apple Silicon" src="https://img.shields.io/badge/macOS-15%2B%20Apple%20Silicon-0A84FF?style=flat-square&logo=apple&logoColor=white" />
  <img alt="MIT License" src="https://img.shields.io/badge/License-MIT-30D158?style=flat-square" />
  <img alt="Native Swift + Metal 4" src="https://img.shields.io/badge/Native%20Swift-Metal%204%20(macOS%2026%2B)-FF9F0A?style=flat-square&logo=swift&logoColor=white" />
  <img alt="MCP Ready" src="https://img.shields.io/badge/MCP-Stdio%20Ready-BF5AF2?style=flat-square" />
</p>

[Install / Build DMG](#install--build-dmg) · [Connect Claude Code / Codex via MCP](#connect-claude-code-codex-cursor--gemini-cli-via-mcp) · [Verified Benchmarks](#verified-m6-benchmarks) · [Privacy Model](#privacy--safety-model)

---

Slipstream is a native macOS desktop agent and Model Context Protocol (MCP) server built for Apple Silicon by **Ashton Vaughan**. It combines zero-copy `ScreenCaptureKit` + Metal perception, background Accessibility co-presence, low-latency on-device voice steering, deterministic human takeover, and bring-your-own-key (or 100% local) reasoning inside a single signed `.app` bundle.

> **Platform note:** Built with the Swift 6 toolchain targeting **macOS 15+ on Apple Silicon (`arm64`)**. Metal 4 compute paths require **macOS 26+ on supported Apple Silicon**.

---

## Highlights

- **Zero-Copy SCStream + Metal 4 Perception** — Acquires `ScreenCaptureKit` frames directly as `MTLTexture` (`10.8 µs` p50) and computes GPU tile diffs (`0.33 ms` p50) with zero overlay feedback loops (`SCContentFilter` excludes Slipstream's own windows).
- **Work-in-Background AX Mode** — Executes `AXPress` and `AXValue` actions directly on background windows with **0 px cursor theft** and **0 focus steals** (`50/50` verified in `ux-guard`).
- **Adaptive Fast Voice** — On-device Apple Speech Recognition with command-aware endpointing (**280 ms** for short unambiguous commands, **480 ms** for complete utterances), instant non-mutating partial interrupts (`stop`, `pause`), finalized-only `.undo`, and `TemporalConfirmationGuard` so pre-existing mid-sentence speech can never accidentally approve a confirmation prompt.
- **Click-Through Teach Overlays** — Non-activating translucent capsule (`Control+Space`), voice orb (`Control+Option+D`), high-refresh glowing cursor + click ripples, and click-through guidance cards (`desktop_annotate`) that never intercept your clicks.
- **Deterministic Human Takeover (`InputLease`)** — Physical mouse movement or keypresses bump an atomic `InputFence` epoch, halting synthetic input in **0.57 ms p50** (0 post-barrier commits, 0 stranded modifiers). Double-Escape (`≤ 1.0 s`) hard-cancels immediately.
- **Multi-Provider BYOK + Local-Only** — Store your own key in macOS Keychain: **DeepSeek V4.1 Flash** (default), **OpenRouter**, **OpenAI**, **Anthropic**, **Ollama (Local, 0 egress)**, or any **Custom** OpenAI-compatible endpoint — plus optional local **Holo-3.1-0.8B MLX** visual grounding.
- **Zero-Key Interactive Practice Onboarding** — Launch `Slipstream.app` and try click-through overlays, takeover yield, voice controls, and local perception immediately without entering an API key.
- **Native Stdio MCP Server** — One command (`Slipstream mcp --print-config`) wires Claude Code, OpenAI Codex CLI, Cursor, or Gemini CLI directly into safe, window-bound macOS observation and action tools.

---

## Install / Build DMG

### One-line Apple Silicon install

```bash
curl -fsSL https://raw.githubusercontent.com/AshtonVaughan/Slipstream/main/scripts/install.sh | bash
```

Installs the latest verified GitHub Release `arm64` DMG (checking `.sha256` when available), or falls back cleanly to building from source if run before a release binary is published.

### Build & install `Slipstream.app` from source

```bash
git clone https://github.com/AshtonVaughan/Slipstream.git
cd Slipstream
./scripts/build-app.sh
open /Applications/Slipstream.app
```

Press `⌘,` inside Slipstream to configure macOS permissions (Screen Recording, Accessibility, Microphone, Speech Recognition), BYOK provider & Keychain credentials, operating mode (`Control` / `Collaborate` / `Teach` / `Observe` / `Execute`), and cursor speed.

### Build a signed release `.dmg` (+ SHA-256)

```bash
./scripts/build-dmg.sh --version 1.0.0
# Output:
#   dist/Slipstream-1.0.0-arm64.dmg
#   dist/Slipstream-1.0.0-arm64.dmg.sha256
```

To sign and notarize for public distribution, export `SLIPSTREAM_CODESIGN_IDENTITY="Developer ID Application: ..."` and `SLIPSTREAM_NOTARY_PROFILE="<keychain-profile>"` before running `./scripts/build-dmg.sh`.

### Verify your setup

```bash
/Applications/Slipstream.app/Contents/MacOS/Slipstream doctor
```

---

## Connect Claude Code, Codex, Cursor & Gemini CLI via MCP

Slipstream ships a native Swift stdio JSON-RPC 2.0 MCP server. Print copy-pasteable configs for all supported clients:

```bash
/Applications/Slipstream.app/Contents/MacOS/Slipstream mcp --print-config
```

**Claude Code** (`~/.claude.json` or `.mcp.json`), **Cursor** (`~/.cursor/mcp.json`), **Gemini CLI** (`~/.gemini/settings.json`):

```json
{
  "mcpServers": {
    "slipstream": {
      "command": "/Applications/Slipstream.app/Contents/MacOS/Slipstream",
      "args": ["mcp"]
    }
  }
}
```

**OpenAI Codex CLI** (`~/.codex/config.toml`):

```toml
[mcp_servers.slipstream]
command = "/Applications/Slipstream.app/Contents/MacOS/Slipstream"
args = ["mcp"]
```

### Exposed MCP tools

| Tool | Purpose | Safety boundary |
|---|---|---|
| `desktop_observe` | Captures active window context, AX controls, and OCR lines | Mints a 15-second window-bound `observation_token` (`obs_<uuid>`) |
| `desktop_click` | Clicks a grounded UI target | Requires valid `observation_token`; blocks destructive targets pending local user approval |
| `desktop_type` | Types text into the active observed window | Requires valid `observation_token`; enforces typed `ActionSafetyPolicy` |
| `desktop_annotate` | Draws click-through Teach overlays | Strictly read-only (zero synthetic input) |
| `desktop_list_apps` | Lists running GUI applications and windows | Read-only |
| `desktop_stop` | Immediately aborts in-flight calls and revokes tokens | Same-pipe fast-path preemption on dedicated stdin reader |

---

## Verified M6 Benchmarks

Measured on **Mac18,5 · Apple M6 (12 CPU / 12 GPU) · 24 GB · macOS 27.2.1 · 1920×1080 @ 75 Hz**. Every table below measures a distinct layer — **visual reflex latency is never conflated with multi-step conversational workflow latency**. Full methodology, caveats, and raw artifacts live in [`docs/BENCHMARK-RESULTS.md`](docs/BENCHMARK-RESULTS.md), [`docs/CRITICAL-REVIEW.md`](docs/CRITICAL-REVIEW.md), and [`benchmarks/`](benchmarks/).

### 1. Visual Reaction Grid (Reflex Perception Layer)

Measures pure frame-capture → Metal GPU diff → target hit loop (`mach-agent react`). Does **not** include LLM reasoning.

| Benchmark | Reaction Latency | Throughput & Accuracy | Notes | Artifact |
|---|---|---|---|---|
| **Benchmark A** — 16×16 reaction grid (60 s) | **12.87 ms mean** (p50 13.0 ms, p99 14.94 ms) | **4,500 hits/min** · **0 misses** (100%) | Frame-bound at 75 Hz (agent compute ≈ 2.3 ms; remainder compositor/vsync) | [`officialA-v1-seed101.json`](benchmarks/officialA-v1-seed101.json) |
| **Benchmark B** — 14×14 generalized grid + 6 distractors (30 s) | **12.82 ms mean** (p50 12.95 ms, p99 14.80 ms) | **4,498 hits/min** · **0 misses** (100%) | Color/shape/size variation with active distractors | [`officialB-v1-seed7.json`](benchmarks/officialB-v1-seed7.json) |

### 2. Real-App Workflows

Measures end-to-end multi-step desktop workflows and local interactive responses — separate from reaction-grid speed.

| Workload | Measured Result | Scope / Qualification |
|---|---|---|
| **Finder → Calculator** | **2.98 s** | Real-app speed workflow |
| **3-Step Wizard** | **5.69 s** | Real-app speed workflow |
| **6-Step Webmail** | **8.69 s** | Real-app speed workflow |
| **Local Overlay Recolor** | **124 ms** | Local voice/UI reflex without cloud round-trip |
| **Multi-App Reference Suite** (Safari, Finder, TextEdit, Preview, Calculator) | **5/5 tasks** · 10.5 s mean · **0 misclicks** | Scripted AX + CGEvent reference driver (`--driver reference`, not an autonomous OSWorld score) · [`realapps-reference-v1.json`](benchmarks/realapps-reference-v1.json) |
| **Reversible Workflows** (form→JSON, TextEdit `⌘S`, 3× window relocation) | **4/4 tasks pass** · 0 stray clicks | Reference driver; AX re-resolve p50 0.76–0.96 ms · [`officialD-v4-reference-run1.json`](benchmarks/officialD-v4-reference-run1.json) |

### 3. Held-Out Semantic Grounding (Benchmark C — 24 Trials, 1280×720)

Mixed dark/light scenes across buttons, icons, checkboxes, sliders, and menus ([`officialC-v4-24trials-seed42.json`](benchmarks/officialC-v4-24trials-seed42.json)).

| Grounder | Strict Hits | Latency | Notes |
|---|---|---|---|
| **DeepSeek V4.1 Flash** (0–1000 coords, thinking off) | **91.7%** (22/24) | **761 ms** first action (767 ms p50) | Default BYOK cloud planner/grounder |
| **Holo-3.1-0.8B MLX 8-bit** (`mode=single`, 1280×720) | **83.3%** (20/24) | **329 ms** p50 (233 ms TTFT) | Optional 100% local Apple Silicon grounder (`services/holo_server.py`) |
| **Hybrid OCR → DeepSeek** | **87.5%** (21/24) | **674 ms** p50 (506 ms mean) | Exact Vision OCR match fast-path + cloud fallback |
| **Vision OCR `.fast`** | **33.3%** (8/24) | **8.7 ms** p50 | Text-only controls; misses unlabeled icons/sliders |

> *Honesty note:* Experimental `foveated` Holo crop mode (`384×384`) scored 4.2% due to coordinate scaling on small crops; Slipstream defaults to `single` mode (`1280` max side). See [`docs/MODEL-COMPARISON.md`](docs/MODEL-COMPARISON.md).

### 4. UX Safety Guard (`mach-bench ux-guard`)

All **4/4 sections pass** ([`ux-guard-v1.json`](benchmarks/ux-guard-v1.json)):

| Guard | Measured Result |
|---|---|
| **Physical takeover → halt + held-input release** | **0.57 ms p50** / 4.5 ms p95 across 200 trials · **0** post-barrier commits · **0** stranded modifiers |
| **Double-Escape hard cancel** | `≤ 1.0 s` cancels ✓ · `1.05 s` ignored ✓ |
| **Retained overlay update** | **6.5 ms p95** |
| **`SCContentFilter` overlay isolation** | **0** overlay pixels captured (control: `39,211`) |
| **Background AX co-presence** | **50/50** actions with **0 px** cursor movement and **0** focus steals |
| **Clarification slot-fill context lock** | **0** stale commits after context change |

### Reproducing benchmarks locally

```bash
swift build -c release

# Hardware, permissions & credentials check
.build/release/mach-agent doctor

# Built-in synthetic unit/integration self-test (Metal 4 requires macOS 26+)
.build/release/mach-agent self-test

# UX safety guard suite (takeover fence, overlay isolation, Background AX, slot-fill)
.build/release/mach-bench ux-guard

# Visual reaction grid (run bench + react agent in separate terminals)
.build/release/mach-bench grid-a --duration 60 --seed 101 --auto-close
.build/release/mach-agent react --window-title "Benchmark A" --duration 60 --fps 120

# Held-out semantic grounding (24 trials; optionally start local Holo first)
# .venv-mlx/bin/python services/holo_server.py &
DEEPSEEK_API_KEY="$(security find-generic-password -s ProjectMach -a DEEPSEEK_API_KEY -w)" \
  .build/release/mach-bench semantic-c --trials 24 --seed 42 --provider all --holo-mode single

# Real-apps multi-step benchmark (reference driver vs. external agent driver)
.build/release/mach-bench real-apps --driver reference
.build/release/mach-bench real-apps --driver external
```

---

## Architecture & Privacy Model

Slipstream routes desktop actions through a **6-tier hybrid pipeline** to minimize latency and cloud egress:

1. **Shortcuts & Native Intents** → zero-latency app commands
2. **PastForward Experience Cache** → verified target replay (`0.26–0.34 ms` median)
3. **Tracked UI & Accessibility Tree** → live `AXUIElement` targeting & Background AX (`88 µs` p50)
4. **Apple Vision OCR** → local text detection (`8.7–41 ms`)
5. **Local Visual Grounding (Optional)** → Holo-3.1-0.8B MLX (`127.0.0.1:4790`, `329 ms` p50) or Ollama (`127.0.0.1:11434`)
6. **BYOK Cloud Reasoning** → DeepSeek V4.1 Flash (default), OpenRouter, OpenAI, Anthropic, or Custom endpoint

### Privacy guarantees (see [`SECURITY.md`](SECURITY.md) for the full egress table)

- **Local-Only / Ollama / Observe mode:** **0 bytes** leave your Mac.
- **No relay servers & no telemetry:** BYOK requests travel directly from your Mac to your configured provider using keys stored in the **macOS Keychain**.
- **Pre-JPEG secure-field redaction:** `AXSecureTextField` and `AXProtectedContent` regions are masked opaque black in `ObservationImage` **before** JPEG compression across both full frames and crops.
- **Typed safety & temporal voice guards:** `ActionSafetyPolicy` gates destructive/privileged targets and terminal/security prompts; `TemporalConfirmationGuard` rejects pre-existing speech approvals; MCP clients can **never** self-approve destructive actions.

---

## Repository Map

| Path | Contents |
|---|---|
| `Sources/MachShared` | `MachClock`, `LatencyStats`, telemetry types |
| `Sources/MachCore` | `ScreenCapturePipeline`, `MetalPerceptionEngine`, `InputLease`/`InputFence`, `ActionSafetyPolicy`, `VoiceSteeringEngine`, `SpeechEngine`, `ObservationImage`, `ProviderRegistry`, `AdaptiveRouter`, `ExperienceCache`, `UniversalAppObserver`, `SkydiveOverlayEngine` |
| `Sources/MachAgent` | `Slipstream` / `mach-agent` app & CLI (`hud`, `mcp`, `doctor`, `react`, `self-test`, `complete-goal`, `route`, `assist`, `voice`) |
| `Sources/MachBench` | `mach-bench` suite (Benchmarks A–D, `real-apps`, `ux-guard`, `micro`, `skydive-real`) |
| `scripts/` | [`build-app.sh`](scripts/build-app.sh) · [`build-dmg.sh`](scripts/build-dmg.sh) · [`install.sh`](scripts/install.sh) · [`generate_icon.swift`](scripts/generate_icon.swift) |
| `services/` | Optional local `holo_server.py` (Holo-3.1-0.8B MLX) & scaling benchmark |
| `benchmarks/` | Raw JSON artifacts & logs for every measured M6 result |
| `docs/` | [ARCHITECTURE](docs/ARCHITECTURE.md) · [BENCHMARK-RESULTS](docs/BENCHMARK-RESULTS.md) · [MODEL-COMPARISON](docs/MODEL-COMPARISON.md) · [LATENCY-BUDGET](docs/LATENCY-BUDGET.md) · [MEMORY-BUDGET](docs/MEMORY-BUDGET.md) · [CRITICAL-REVIEW](docs/CRITICAL-REVIEW.md) · [X-LAUNCH-KIT](docs/X-LAUNCH-KIT.md) |
| `SECURITY.md` | Privacy model, "What leaves your Mac", redaction & vulnerability disclosure |
| `llms.txt` | Machine-readable index for AI coding agents and crawlers |

---

## License

MIT License — Copyright (c) 2026 Ashton Vaughan. See [`LICENSE`](LICENSE).
