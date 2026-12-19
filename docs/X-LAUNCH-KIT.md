# Slipstream — X Launch Kit

Ready-to-publish launch thread, 30-second hero demo shot list, social card asset, and pre-flight publishing checklist for **Slipstream** (`https://github.com/AshtonVaughan/Slipstream`).

---

## 1. 4-Part X Launch Thread

> **Editorial rules baked into every post:** lead with the killer 100% Local-Only Apple Silicon hook (works with Wi-Fi OFF, $0 API bills, 5.35 MB native Swift + Metal 4 DMG), stay sharp and technical, zero hype filler, zero fabricated numbers, and keep reflex perception speed, real-app workflow latency, and held-out grounding accuracy strictly separated.

### Post 1/4 — The Hook + Hero 30s Demo Video
```text
I built Slipstream — a 100% Local-Only Apple Silicon computer-use app that works with Wi-Fi OFF and $0 API bills.

5.35 MB native Swift + Metal 4 DMG. Your Mac sees the screen, hears you, and acts — without hijacking your cursor or shipping a single byte to the cloud.

• Local-Only by default: Qwen3.5-9B via MLX (127.0.0.1:4791) or Ollama (127.0.0.1:11434), enforced by a hard non-loopback network guard
• 12.87 ms local visual reflex (zero-copy SCStream + Metal 4)
• Background AX mode: 0 px cursor theft, 0 focus steals
• Instant human takeover (0.57 ms p50 halt)
• Built-in stdio MCP server for Claude Code, Codex, Cursor & Gemini CLI
• Cloud BYOK (OpenAI / Anthropic / OpenRouter / DeepSeek) strictly opt-in

MIT licensed. Code + 5.35 MB DMG ↓
https://github.com/AshtonVaughan/Slipstream
```
*(Attach the 30-second uncut hero demo video from Section 2. `assets/slipstream-social-banner.png` (`1280×640`) is ready to upload as the GitHub Social Preview & X link card.)*

---

### Post 2/4 — Honest, Separated Benchmarks (No Blurred Metrics)
```text
Computer-use benchmarks get blurred all the time, so every Slipstream number is separated by layer and backed by raw JSON in benchmarks/ (measured on Apple M6, 24 GB, 75 Hz display):

1. Visual Reaction Grid (100% local reflex perception — no LLM):
   • 12.87 ms mean · 4,500 hits/min · 0 misses (frame-bound at 75 Hz; ~2.3 ms agent compute)

2. Real-App Workflows (end-to-end desktop tasks):
   • 2.98 s Finder → Calculator
   • 5.69 s 3-step Wizard
   • 8.69 s 6-step Webmail
   • 124 ms local overlay recolor

3. Held-Out Semantic Grounding (24 dark/light trials, 1280×720):
   • Local Holo-3.1-0.8B MLX (single pass, $0): 83.3% @ 329 ms p50
   • Opt-in DeepSeek V4.1 Flash BYOK: 91.7% @ 761 ms first action
```

---

### Post 3/4 — Local Privacy, Co-Presence & Safety Engineering
```text
The hardest part of a desktop agent isn't clicking a button — it's sharing a live Mac with a human without feeling terrifying.

What we built into Slipstream's core:
• Hard loopback guard: Local-Only Mode (on by default) rejects every non-loopback HTTP host before leaving your Mac.
• Screen-share stealth: HUD & overlays default to NSWindow.SharingType.none (invisible on Zoom/Meet/recordings unless you opt in with SLIPSTREAM_RECORDABLE_UI=1).
• InputLease + InputFence: touch your mouse or keyboard and synthetic input halts in 0.57 ms p50 (0 post-barrier commits, 0 stranded modifiers across 200 trials). Double-Esc hard-cancels.
• Background AX co-presence: 50/50 background window actions with 0 px cursor movement and 0 focus steals.
• Pre-JPEG redaction: AXSecureTextField & AXProtectedContent regions are painted opaque black before image encoding.
• TemporalConfirmationGuard: pre-existing speech can never approve a confirmation dialog; partial transcripts can only stop/pause (never .undo).
```

---

### Post 4/4 — Instant Local Setup + Native MCP + 1-Line Install
```text
Want your Mac — plus Claude Code, Codex, Cursor, or Gemini CLI — to see and act safely with $0 API bills?

1. Install the 5.35 MB Apple Silicon DMG:
curl -fsSL https://raw.githubusercontent.com/AshtonVaughan/Slipstream/main/scripts/install.sh | bash

2. Run local Qwen3.5-9B (MLX or Ollama):
python3 services/local_brain_server.py
# or: ollama pull qwen3.5:9b

3. Print your stdio MCP config (15s window-bound tokens; MCP clients can never self-approve destructive actions):
/Applications/Slipstream.app/Contents/MacOS/Slipstream mcp --print-config

Zero-key Practice Sandbox works out of the box. MIT licensed:
https://github.com/AshtonVaughan/Slipstream
```

---

## 2. 30-Second Uncut Hero Demo Video — Shot List

### One-line launch command for recording visible Slipstream UI
Because Slipstream defaults to `NSWindow.SharingType.none` so your HUD stays invisible during Zoom/Meet calls, launch Slipstream with `SLIPSTREAM_RECORDABLE_UI=1` before hitting record in **QuickTime Player** or **Screen Studio**:

```bash
SLIPSTREAM_RECORDABLE_UI=1 open -n /Applications/Slipstream.app
```

Record at **1920×1080 (or 2560×1440 HiDPI) @ 60 fps**, clean desktop wallpaper, Do Not Disturb enabled, crisp lower-third text labels so every capability is legible even with sound muted. (Bonus visual punch: show Wi-Fi toggled OFF in Control Center at `0:00`!)

| Time | Visual Action | On-Screen Caption | What It Proves |
|---|---|---|---|
| **0:00–0:03** | Clean macOS desktop (Wi-Fi OFF badge visible). Press `Control+Space`; Slipstream's translucent cyan-blue top-center capsule animates in. | `Slipstream — 100% Local-Only on Apple Silicon ($0 · Wi-Fi OFF)` | Native macOS craft, non-activating HUD, true offline local-first default. |
| **0:03–0:09** | Trigger real-app workflow (`Finder → Calculator` computation, ~3 s). Glowing cursor glides smoothly with click ripples and completes the calculation cleanly. | `Real-App Control · Finder → Calculator (2.98 s)` | Real macOS app execution with crisp visual affordance. |
| **0:09–0:15** | Keep cursor actively moving/selecting text in an editor window on the left while Slipstream drives a background app window on the right via Background AX mode. | `Background AX Mode · 0 px Cursor Theft · 0 Focus Steals` | True co-presence: agent works without fighting the user's pointer. |
| **0:15–0:19** | Switch to `Teach` mode / `desktop_annotate`: click-through translucent highlight + callout card appears over a target button; user clicks straight through the overlay onto the underlying macOS control. | `Click-Through Teach Overlays · 0 Leaked Perception Pixels` | Guides the human without blocking clicks or polluting capture. |
| **0:19–0:23** | Start a multi-step action; user physically flicks the mouse mid-flight. Capsule instantly flips to yielding state (`Waiting for mouse to stop moving`), synthetic cursor freezes/releases cleanly. | `Instant Human Takeover · 0.57 ms p50 Halt` | Deterministic `InputLease` / `InputFence` safety in live action. |
| **0:23–0:26** | Quick 3-second cut of the 16×16 Visual Reaction Grid flashing targets and hitting every cell without a miss. | `Local Reflex Layer · 12.87 ms mean · 4,500 hits/min` | Shows Metal 4 zero-copy perception speed with explicit reflex label. |
| **0:26–0:30** | Split terminal / end card showing `Slipstream mcp --print-config` output (Claude Code / Codex / Cursor) + `5.35 MB` Apple Silicon DMG & GitHub URL. | `5.35 MB Native DMG · Local MLX/Ollama · MCP · MIT` | Immediate developer call-to-action. |

---

## 3. Pre-Flight X & GitHub Publishing Checklist

### Repository & Metadata
- [x] **GitHub repo slug & remote:** Repository is already live at `https://github.com/AshtonVaughan/Slipstream`.
- [ ] **Repository description (≤ 160 chars):**
  `100% Local-Only Apple Silicon computer-use app & MCP server — 5.35 MB native Swift + Metal 4 DMG, Qwen3.5-9B MLX/Ollama, $0 API bills.`
- [ ] **GitHub Topics:**
  `macos`, `apple-silicon`, `swift`, `metal`, `mlx`, `ollama`, `mcp`, `computer-use`, `local-llm`, `ai-agent`, `accessibility`, `screencapturekit`, `open-source`
- [ ] **Social Preview Card & X Card (`1280×640` PNG) — Ready to upload:**
  - File ready in repo: [`assets/slipstream-social-banner.png`](../assets/slipstream-social-banner.png) (`1280×640`).
  - Upload under GitHub **Settings → General → Social Preview** so both GitHub link previews and X summary cards render the crisp hero graphic automatically.

### Release Build & Verification
- [ ] Run `./scripts/build-dmg.sh --version 1.0.0` (with `SLIPSTREAM_CODESIGN_IDENTITY` + `SLIPSTREAM_NOTARY_PROFILE` set for Developer ID notarized distribution).
- [ ] Confirm release DMG size (**5.35 MB** Apple Silicon `arm64`) and verify `dist/Slipstream.app/Contents/Info.plist` contains **zero** developer paths and `CFBundleIdentifier == com.ashtonvaughan.slipstream`.
- [ ] Verify `codesign --verify --strict --verbose=2 dist/Slipstream.app` passes (and `spctl --assess` passes when notarized).
- [ ] Create GitHub Release `v1.0.0` and attach both:
  - `dist/Slipstream-1.0.0-arm64.dmg`
  - `dist/Slipstream-1.0.0-arm64.dmg.sha256`
- [ ] Smoke-test the 1-line installer on a clean path:
  `curl -fsSL https://raw.githubusercontent.com/AshtonVaughan/Slipstream/main/scripts/install.sh | bash`

### Security & Hygiene Final Sweep
- [ ] Confirm zero API keys, Keychain dumps, or personal paths in `git diff` / `git status` and tracked files.
- [ ] Confirm `LICENSE` (`MIT`, `Copyright (c) 2026 Ashton Vaughan`), `SECURITY.md`, `llms.txt`, and `README.md` render cleanly on GitHub (both Light and Dark themes) and that all 4 images in `assets/` display cleanly.
- [ ] Verify the 30-second hero demo video (recorded via `SLIPSTREAM_RECORDABLE_UI=1 open -n /Applications/Slipstream.app`) plays cleanly with auto-loop and readable captions on mobile X before posting Post 1/4.
