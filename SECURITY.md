# Security & Privacy Policy

Slipstream is **100% Local-Only by default** (`localOnly = true`, `provider = .localMLX`) on Apple Silicon. Perception, input safety fencing, secure-field masking, Accessibility interaction, voice recognition, and local vision-language reasoning run natively on your Mac with **zero outbound network traffic** and **$0 API bills**. There are **no Slipstream cloud servers, no relay proxies, and no telemetry**.

---

## Default Local-Only Posture & Hard Non-Loopback Network Guard

Out of the box, Slipstream ships with:
- `AppSettings.localOnly = true`
- `AppSettings.provider = .localMLX` (`mlx-community/Qwen3.5-9B-4bit` via `services/local_brain_server.py` bound strictly to `127.0.0.1:4791`), with **Ollama (Local)** (`qwen3.5:9b` on `127.0.0.1:11434`) and optional **Holo-3.1-0.8B MLX** (`127.0.0.1:4790`) also strictly loopback.

### Hard Non-Loopback HTTP Guard (`DeepSeekCloudBrain` + `ProviderRegistry`)
Whenever **Local-Only Mode** is enabled (`enforceLocalOnly == true`), Slipstream enforces a hard transport-level guard inside `DeepSeekCloudBrain` (using `ProviderRegistry.isLoopbackURL(_:)`):
- Every outbound HTTP/HTTPS endpoint is validated before any request is created or sent.
- Only strict loopback hosts — `127.0.0.1`, `localhost`, or `::1` — are permitted.
- Any request targeting a non-loopback host (including cloud presets or remote custom base URLs) is **immediately rejected locally** before touching the network stack.
- `LocalGroundingClient` applies the same loopback enforcement for local grounding requests (`127.0.0.1:4790`).
- Cloud BYOK providers (DeepSeek, OpenRouter, OpenAI, Anthropic, or remote Custom endpoints) are **strictly opt-in** and remain unreachable unless the user explicitly disables Local-Only Mode in Settings (`⌘,`) or omits `--local-only` on explicit CLI commands.

---

## Default Screen-Share Privacy (`NSWindow.SharingType.none`)

All Slipstream HUD, capsule, settings, and overlay windows default to **`NSWindow.SharingType.none`** (`ScreenCapturePipeline.uiWindowSharingType`).
- Slipstream's own UI is invisible to Zoom, Google Meet, Slack huddles, QuickTime, OBS, and third-party screen recorders by default.
- Separate from window sharing type, `SCContentFilter(display:excludingApplications:)` also excludes Slipstream's own windows from its internal capture pipeline (`0` overlay pixels captured vs. `39,211` in control; see `benchmarks/ux-guard-v1.json`).
- **Explicit demo recording opt-in:** When you intentionally want to record Slipstream's UI in QuickTime, Screen Studio, or OBS, launch with `SLIPSTREAM_RECORDABLE_UI=1` (which switches `NSWindow.SharingType` from `.none` to `.readOnly` for that process only):
  ```bash
  SLIPSTREAM_RECORDABLE_UI=1 open -n /Applications/Slipstream.app
  ```

---

## What Leaves Your Mac

Your network egress depends strictly on the operating mode and model provider you select:

| Mode / Configuration | Network Destination | What Is Sent | What Never Leaves Your Mac |
|---|---|---|---|
| **Local-Only Default — Local MLX (`127.0.0.1:4791`), Ollama (`127.0.0.1:11434`), Observe, or Local Custom Loopback** | None (strictly loopback: `127.0.0.1`, `localhost`, `::1`; non-loopback hosts hard-blocked) | **Nothing leaves your Mac.** Perception (`ScreenCaptureKit`, Metal, Vision OCR, Accessibility), on-device Apple Speech, local MLX `Qwen3.5-9B-4bit`, Ollama `qwen3.5:9b`, and optional local Holo-3.1-0.8B (`127.0.0.1:4790`) stay strictly on-device — works with Wi-Fi OFF. | All screenshots, UI trees, transcripts, prompts, and Keychain credentials. |
| **Zero-Key Practice Sandbox** | None | Nothing. Practice flows exercise local overlays, voice controls, takeover fencing, and local grounding without an API key or network access. | All desktop data. |
| **Native MCP Server (`Slipstream mcp`)** | Stdio JSON-RPC 2.0 to your local MCP host (Claude Code, Codex, Cursor, Gemini CLI) | Structured observations (`desktop_observe`, `desktop_list_apps`) returned over stdout to the local parent process. | Slipstream makes no outbound network calls on behalf of MCP tool calls. |
| **Opt-in Cloud BYOK — `route` / `assist` / `voice`** *(only after disabling Local-Only Mode)* | Directly to your chosen provider (`api.deepseek.com`, `openrouter.ai`, `api.openai.com`, `api.anthropic.com`, or custom endpoint) | Prompt text only (unless `--share-screen` is explicitly passed). | Full-screen frames, raw password fields, and API keys for other providers. |
| **Opt-in Cloud BYOK — HUD / `complete-goal` / `--share-screen`** *(only after disabling Local-Only Mode)* | Directly from your Mac to your chosen provider using your own API key | Task objective, redacted visible UI labels/text, app/window metadata, and a JPEG of the active window (or main display for windowless apps) **after** secure-field redaction. | `AXSecureTextField` / `AXProtectedContent` pixels (masked opaque black before JPEG encoding), macOS Keychain secrets, and excluded Slipstream overlay windows. |

### Credential Storage
- No API key is required for the default Local-Only setup (`Local MLX` or `Ollama`).
- Optional BYOK provider API keys are stored in the **macOS Keychain** (or read from explicit environment variables such as `DEEPSEEK_API_KEY`, `OPENROUTER_API_KEY`, `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`).
- Keys are never written to plaintext preferences, git repositories, or diagnostic logs. `Slipstream doctor` checks credential presence without printing secret values.
- Public `.app` and `.dmg` builds contain zero developer filesystem paths or embedded secrets.

---

## Secure-Field Redaction

Before any screenshot or crop is encoded to JPEG for local or opt-in cloud grounding, Slipstream queries the macOS Accessibility tree for sensitive elements:
- Controls with role/subrole `AXSecureTextField` or attribute `AXProtectedContent == true` are collected into screen-space redaction rectangles.
- `ObservationImage` converts those rectangles into pixel masks (`ObservationImage.pixelMasks` / `maskedCrop`) and paints them **opaque black prior to JPEG compression**, across both full-frame snapshots and cropped regions.
- Session memory and action transcripts scrub typed text, clipboard mutations, file writes, and secret-like strings to `[redacted]`.
- `SCContentFilter(display:excludingApplications:)` excludes Slipstream's own HUD and Teach overlays from screen capture (`0` overlay pixels captured vs. `39,211` in control; see `benchmarks/ux-guard-v1.json`).

---

## Deterministic Human Takeover (`InputLease` & `InputFence`)

Human physical input always takes immediate priority over synthetic automation:
- **Epoch-fenced one-use leases (`InputLease`):** Every synthetic pointer, keyboard, or native action is minted with a single-use `InputLease` bound to the current atomic session `epoch`.
- **Instant physical preemption (`InputFence`):** Any physical mouse movement or keypress bumps the epoch, closes the Quartz event post barrier without waiting on Accessibility or planners, and releases every preallocated held key or drag cleanly (verified in `benchmarks/ux-guard-v1.json`: **0.57 ms p50** / 4.5 ms p95 halt across 200 trials, **0** post-barrier commits, **0** stranded modifiers).
- **Double-Escape hard cancel:** Pressing `Escape` twice within `<= 1.0 s` triggers an unconditional hard cancel of the active workflow.

---

## Typed Action Safety & Voice Confirmation Guards

- **`ActionSafetyPolicy`:** Rather than matching fragile display strings, Slipstream evaluates typed `DesktopAction` and `HybridCommand` payloads, normalized key chords, target Accessibility roles/labels, terminal apps (`Terminal`, `iTerm2`, `Ghostty`, `Warp`, `Alacritty`, `Kitty`, `WezTerm`, `Hyper`), security prompts (`SecurityAgent`, `Keychain Access`, `Passwords`, password managers), and `AXSecureTextField` focus across four ordered `ActionRiskTier` levels:
  1. `readOnly`
  2. `standardInteractive`
  3. `mutatingNavigation`
  4. `destructiveOrPrivileged`
- **Bound `ConfirmationTicket`:** Sensitive/destructive approvals are bound to an action digest, target `CGWindowID`, `InputLease` epoch, and short expiration TTL.
- **`TemporalConfirmationGuard`:** Spoken approvals must come from a **finalized** speech transcript whose onset occurred **at or after** the confirmation prompt was displayed (`utteranceStartedAt >= confirmationPresentedAt`). Pre-existing mid-sentence speech can never accidentally approve a newly presented dialog.
- **Partial-transcript safety:** Partial speech transcripts may trigger only strictly non-mutating interrupts (`hardStop`, `pause`). Mutating commands such as `.undo` never execute from partial transcripts and always require finalization.

---

## MCP Server Safety Boundary

When running `Slipstream mcp` over stdio:
- **Short-lived window-bound observation tokens:** `desktop_click` and `desktop_type` require a fresh `observation_token` (`obs_<uuid>`, 15-second TTL) returned by `desktop_observe`.
- **Automatic invalidation:** If the frontmost window changes, the token expires, the `InputLease` epoch advances from user takeover, or `desktop_stop` is called, the token is immediately rejected and the client must re-observe.
- **No self-approval of destructive actions:** Targets classified as `destructiveOrPrivileged` always require local user confirmation on the Mac and **can never be self-approved by an MCP client**.
- **Same-pipe preemption:** `desktop_stop` runs on a fast-path reader thread so it cancels in-flight tool calls immediately even while another call is executing.
- **Read-only annotations:** `desktop_annotate` draws click-through visual guidance overlays without posting synthetic input.

---

## Supported Versions

| Version | Supported | Notes |
|---|---|---|
| `1.x` | Yes | Apple Silicon (`arm64`), macOS 15+ base deployment target (Metal 4 compute paths require macOS 26+ on supported Apple Silicon) |

---

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities, permission bypasses, redaction leaks, loopback-guard bypasses, or MCP safety boundary flaws.

1. Report privately via **GitHub Security Advisories**:
   [https://github.com/AshtonVaughan/Slipstream/security/advisories/new](https://github.com/AshtonVaughan/Slipstream/security/advisories/new)
2. Include:
   - macOS version, Apple Silicon chip, and Slipstream version/commit
   - Minimal reproduction steps (and whether HUD, CLI, or `Slipstream mcp` was used)
   - Expected vs. actual safety behavior (without including real API keys or sensitive personal data)
3. **Response targets:** Maintainer acknowledgment within 72 hours, triage and remediation plan for confirmed high/critical issues within 7 days, and coordinated disclosure credit (if desired) upon release of a fix.
