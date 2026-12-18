# Security & Privacy Policy

Slipstream is designed as a **local-first** macOS desktop automation app and Model Context Protocol (MCP) server for Apple Silicon. Perception, input safety fencing, secure-field masking, Accessibility interaction, and voice interruption run natively on your Mac. There are **no Slipstream cloud servers, no relay proxies, and no telemetry**.

---

## What Leaves Your Mac

Your network egress depends strictly on the operating mode and model provider you select:

| Mode / Configuration | Network Destination | What Is Sent | What Never Leaves Your Mac |
|---|---|---|---|
| **Local-Only / Observe / Ollama (`127.0.0.1:11434`)** | None (`localhost` only) | Nothing leaves your Mac. Perception (`ScreenCaptureKit`, Metal, Vision OCR, Accessibility), on-device Apple Speech, optional local Holo-3.1-0.8B (`127.0.0.1:4790`), and Ollama stay strictly on-device. | All screenshots, UI trees, transcripts, prompts, and Keychain credentials. |
| **Zero-Key Practice Onboarding** | None | Nothing. Practice flows exercise local overlays, voice controls, takeover fencing, and local grounding without an API key. | All desktop data. |
| **BYOK Cloud — `route` / `assist` / `voice` (default)** | Your chosen provider (`api.deepseek.com`, `openrouter.ai`, `api.openai.com`, `api.anthropic.com`, or custom endpoint) | Prompt text only (unless `--share-screen` is explicitly passed). | Full-screen frames, raw password fields, and API keys for other providers. |
| **BYOK Cloud — HUD / `complete-goal` / `--share-screen`** | Directly from your Mac to your chosen provider using your own API key | Task objective, redacted visible UI labels/text, app/window metadata, and a JPEG of the active window (or main display for windowless apps) **after** secure-field redaction. | `AXSecureTextField` / `AXProtectedContent` pixels (masked opaque black before JPEG encoding), macOS Keychain secrets, and excluded Slipstream overlay windows. |
| **Native MCP Server (`Slipstream mcp`)** | Stdio JSON-RPC 2.0 to your local MCP host (Claude Code, Codex, Cursor, Gemini CLI) | Structured observations (`desktop_observe`, `desktop_list_apps`) returned over stdout to the local parent process. | Slipstream makes no outbound network calls on behalf of MCP tool calls. |

### Credential Storage
- Provider API keys are stored in the **macOS Keychain** (or read from explicit environment variables such as `DEEPSEEK_API_KEY`, `OPENROUTER_API_KEY`, `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`).
- Keys are never written to plaintext preferences, git repositories, or diagnostic logs. `Slipstream doctor` checks credential presence without printing secret values.
- Public `.app` and `.dmg` builds contain zero developer filesystem paths or embedded secrets.

---

## Secure-Field Redaction

Before any screenshot or crop is encoded to JPEG for local or cloud grounding, Slipstream queries the macOS Accessibility tree for sensitive elements:
- Controls with role/subrole `AXSecureTextField` or attribute `AXProtectedContent == true` are collected into screen-space redaction rectangles.
- `ObservationImage` converts those rectangles into pixel masks (`ObservationImage.pixelMasks` / `maskedCrop`) and paints them **opaque black prior to JPEG compression**, across both full-frame snapshots and cropped regions.
- Session memory and action transcripts scrub typed text, clipboard mutations, file writes, and secret-like strings to `[redacted]`.
- `SCContentFilter(display:excludingApplications:)` excludes Slipstream's own HUD and Teach overlays from screen capture (`0` overlay pixels captured vs. `39,211` in control; see `benchmarks/ux-guard-v1.json`).

---

## Deterministic Human Takeover (`InputLease` & `InputFence`)

Human physical input always takes immediate priority over synthetic automation:
- **Epoch-fenced one-use leases (`InputLease`):** Every synthetic pointer, keyboard, or native action is minted with a single-use `InputLease` bound to the current atomic session `epoch`.
- **Instant physical preemption (`InputFence`):** Any physical mouse movement or keypress bumps the epoch, closes the Quartz event post barrier without waiting on Accessibility or network planners, and releases every preallocated held key or drag cleanly (verified in `benchmarks/ux-guard-v1.json`: **0.57 ms p50** / 4.5 ms p95 halt across 200 trials, **0** post-barrier commits, **0** stranded modifiers).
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

Please **do not** open a public GitHub issue for security vulnerabilities, permission bypasses, redaction leaks, or MCP safety boundary flaws.

1. Report privately via **GitHub Security Advisories**:
   [https://github.com/AshtonVaughan/Slipstream/security/advisories/new](https://github.com/AshtonVaughan/Slipstream/security/advisories/new)
2. Include:
   - macOS version, Apple Silicon chip, and Slipstream version/commit
   - Minimal reproduction steps (and whether HUD, CLI, or `Slipstream mcp` was used)
   - Expected vs. actual safety behavior (without including real API keys or sensitive personal data)
3. **Response targets:** Maintainer acknowledgment within 72 hours, triage and remediation plan for confirmed high/critical issues within 7 days, and coordinated disclosure credit (if desired) upon release of a fix.
