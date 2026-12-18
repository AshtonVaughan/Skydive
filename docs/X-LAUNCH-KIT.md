# Slipstream — X Launch Kit

Ready-to-publish launch thread, 30-second hero demo shot list, and pre-flight publishing checklist for **Slipstream** (`https://github.com/AshtonVaughan/Slipstream`).

---

## 1. 4-Part X Launch Thread

> **Editorial rules baked into every post:** sharp, technical, zero hype filler, zero fabricated numbers, and strict separation between reflex perception speed, real-app workflow latency, and held-out grounding accuracy.

### Post 1/4 — The Hook + Hero 30s Demo Video
```text
I built Slipstream — an open-source, native Apple Silicon alternative to OpenAI Skydive.

Your Mac sees the screen, hears you, and acts — without hijacking your cursor or locking you into a closed cloud.

• Native Swift + Metal 4 (macOS 15+ base; Metal 4 on macOS 26+)
• Zero-copy SCStream perception & Background AX mode (0 px cursor theft)
• Instant human takeover (0.57 ms p50 halt)
• BYOK (DeepSeek / OpenAI / Anthropic / OpenRouter) or 100% local Ollama
• Built-in stdio MCP server for Claude Code, Codex & Cursor

MIT licensed. Code + DMG builder in repo ↓
https://github.com/AshtonVaughan/Slipstream
```
*(Attach the 30-second uncut hero demo video from Section 2.)*

---

### Post 2/4 — Honest, Separated Benchmarks (No Blurred Metrics)
```text
Computer-use benchmarks get blurred all the time, so every Slipstream number is separated by layer and backed by raw JSON in benchmarks/ (measured on Apple M6, 24 GB, 75 Hz display):

1. Visual Reaction Grid (pure reflex perception — no LLM):
   • 12.87 ms mean · 4,500 hits/min · 0 misses (frame-bound at 75 Hz; ~2.3 ms agent compute)

2. Real-App Workflows (end-to-end desktop tasks):
   • 2.98 s Finder → Calculator
   • 5.69 s 3-step Wizard
   • 8.69 s 6-step Webmail
   • 124 ms local overlay recolor

3. Held-Out Semantic Grounding (24 dark/light trials, 1280×720):
   • DeepSeek V4.1 Flash: 91.7% @ 761 ms first action
   • Local Holo-3.1-0.8B MLX (single pass): 83.3% @ 329 ms p50
```

---

### Post 3/4 — Co-Presence & Safety Engineering
```text
The hardest part of a desktop agent isn't clicking a button — it's sharing a live Mac with a human without feeling terrifying.

What we built into Slipstream's core:
• InputLease + InputFence: touch your mouse or keyboard and synthetic input halts in 0.57 ms p50 (0 post-barrier commits, 0 stranded modifiers across 200 trials). Double-Esc hard-cancels.
• Background AX co-presence: 50/50 background window actions with 0 px cursor movement and 0 focus steals.
• Pre-JPEG redaction: AXSecureTextField & AXProtectedContent regions are painted opaque black before image encoding.
• TemporalConfirmationGuard: pre-existing speech can never approve a confirmation dialog; partial transcripts can only stop/pause (never .undo).
• SCContentFilter isolation: 0 overlay pixels leak back into perception.
```

---

### Post 4/4 — Instant MCP + 1-Line Install
```text
Want Claude Code, Codex, Cursor, or Gemini CLI to see and drive your Mac safely?

Slipstream ships a native Swift stdio MCP server with 15-second window-bound observation tokens — and MCP clients can never self-approve destructive actions.

Install on Apple Silicon:
curl -fsSL https://raw.githubusercontent.com/AshtonVaughan/Slipstream/main/scripts/install.sh | bash

Print your MCP config:
/Applications/Slipstream.app/Contents/MacOS/Slipstream mcp --print-config

Zero-key practice mode works out of the box. MIT licensed:
https://github.com/AshtonVaughan/Slipstream
```

---

## 2. 30-Second Uncut Hero Demo Video — Shot List

Record at **1920×1080 (or 2560×1440 HiDPI) @ 60 fps**, clean desktop wallpaper, Do Not Disturb enabled, crisp lower-third text labels so every capability is legible even with sound muted.

| Time | Visual Action | On-Screen Caption | What It Proves |
|---|---|---|---|
| **0:00–0:03** | Clean macOS desktop. Press `Control+Space`; Slipstream's translucent top-center capsule animates in. | `Slipstream — Native Apple Silicon Computer Use` | Native macOS craft, non-activating HUD, instant invocation. |
| **0:03–0:09** | Trigger real-app workflow (`Finder → Calculator` computation, ~3 s). Glowing cursor glides smoothly with click ripples and completes the calculation cleanly. | `Real-App Control · Finder → Calculator (2.98 s)` | Real macOS app execution with crisp visual affordance. |
| **0:09–0:15** | Keep cursor actively moving/selecting text in an editor window on the left while Slipstream drives a background app window on the right via Background AX mode. | `Background AX Mode · 0 px Cursor Theft · 0 Focus Steals` | True co-presence: agent works without fighting the user's pointer. |
| **0:15–0:19** | Switch to `Teach` mode / `desktop_annotate`: click-through translucent highlight + callout card appears over a target button; user clicks straight through the overlay onto the underlying macOS control. | `Click-Through Teach Overlays · 0 Leaked Perception Pixels` | Guides the human without blocking clicks or polluting capture. |
| **0:19–0:23** | Start a multi-step action; user physically flicks the mouse mid-flight. Capsule instantly flips to yielding state (`Waiting for mouse to stop moving`), synthetic cursor freezes/releases cleanly. | `Instant Human Takeover · 0.57 ms p50 Halt` | Deterministic `InputLease` / `InputFence` safety in live action. |
| **0:23–0:26** | Quick 3-second cut of the 16×16 Visual Reaction Grid flashing targets and hitting every cell without a miss. | `Reflex Perception Layer · 12.87 ms mean · 4,500 hits/min` | Shows Metal 4 zero-copy perception speed with explicit reflex label. |
| **0:26–0:30** | Split terminal / end card showing `Slipstream mcp --print-config` output (Claude Code / Codex / Cursor) + `Slipstream-1.0.0-arm64.dmg` download badge & GitHub URL. | `Native MCP + Signed DMG · MIT Open Source · github.com/AshtonVaughan/Slipstream` | Immediate developer call-to-action. |

---

## 3. Pre-Flight X & GitHub Publishing Checklist

### Repository & Metadata
- [ ] **GitHub repo slug & remote:** Verify repository is live at `https://github.com/AshtonVaughan/Slipstream` (current local `origin` points to `AshtonVaughan/Skydive.git` — rename repo or update remote before publishing).
- [ ] **Repository description (≤ 160 chars):**
  `Your Mac sees the screen, hears you, and acts — open-source native Apple Silicon computer-use app & MCP server (Swift + Metal 4).`
- [ ] **GitHub Topics:**
  `macos`, `apple-silicon`, `swift`, `metal`, `mcp`, `computer-use`, `ai-agent`, `accessibility`, `screencapturekit`, `open-source`
- [ ] **Social Preview Card (`1280×640` PNG):**
  - Upload under **Settings → General → Social Preview** (exact GitHub OG dimensions: `1280×640`, safe margin ≥ 80 px).
  - Visuals: Slipstream squircle icon + translucent capsule HUD mockup on dark macOS backdrop + tagline + `Native Swift · Metal 4 · MCP · MIT`.

### Release Build & Verification
- [ ] Run `./scripts/build-dmg.sh --version 1.0.0` (with `SLIPSTREAM_CODESIGN_IDENTITY` + `SLIPSTREAM_NOTARY_PROFILE` set for Developer ID notarized distribution).
- [ ] Verify `dist/Slipstream.app/Contents/Info.plist` contains **zero** developer paths (no `SkydiveProjectRoot`) and `CFBundleIdentifier == com.ashtonvaughan.slipstream`.
- [ ] Verify `codesign --verify --strict --verbose=2 dist/Slipstream.app` passes (and `spctl --assess` passes when notarized).
- [ ] Create GitHub Release `v1.0.0` and attach both:
  - `dist/Slipstream-1.0.0-arm64.dmg`
  - `dist/Slipstream-1.0.0-arm64.dmg.sha256`
- [ ] Smoke-test the 1-line installer on a clean path:
  `curl -fsSL https://raw.githubusercontent.com/AshtonVaughan/Slipstream/main/scripts/install.sh | bash`

### Security & Hygiene Final Sweep
- [ ] Confirm zero API keys, Keychain dumps, or personal paths in `git diff` / `git status` and tracked files.
- [ ] Confirm `LICENSE` (`MIT`, `Copyright (c) 2026 Ashton Vaughan`), `SECURITY.md`, `llms.txt`, and `README.md` render cleanly on GitHub (both Light and Dark themes).
- [ ] Verify the 30-second hero demo video plays cleanly with auto-loop and readable captions on mobile X before posting Post 1/4.
