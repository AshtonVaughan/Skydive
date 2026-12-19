# Contributing to Slipstream

Thanks for helping make **Slipstream** faster, safer, and more capable on Apple Silicon!

## Prerequisites

- **Apple Silicon Mac** (`arm64`)
- **macOS 15+** (macOS 26+ recommended for Metal 4 compute pipelines and native `SpeechAnalyzer`)
- **Xcode 26+ / Swift 6 toolchain**
- *(Optional, for local MLX vision brain)* Python 3.11+ with `mlx-vlm` (`services/local_brain_server.py`) or [Ollama](https://ollama.com) (`ollama pull qwen3.5:9b`)

## Development Workflow

```bash
# Build all release targets (MachShared, MachCore, MachAgent, MachBench)
swift build -c release

# Run the offline deterministic test suite (37 checks)
.build/release/mach-agent self-test

# Inspect permissions, Metal 4 support, and local loopback readiness
.build/release/mach-agent doctor --json

# Build and install /Applications/Slipstream.app locally
./scripts/build-app.sh

# Package a release Apple Silicon DMG + SHA-256
./scripts/build-dmg.sh
```

## Engineering Guidelines

1. **Local-first by default:** Never introduce telemetry, hidden network calls, or anything that bypasses the loopback guard when `localOnly == true`.
2. **Preserve safety invariants:**
   - Every live desktop action must remain gated by `InputLease` / `InputFence` and typed `ActionSafetyPolicy` (never string-prefix matching).
   - Partial voice transcripts may only trigger non-mutating interrupts (`stop`, `pause`, `wait`, `cancel`) — never mutating actions like `undo`.
   - MCP clients must never be able to self-approve destructive targets.
   - All outbound screenshots and crops must pass through `ObservationImage`'s pre-JPEG secure-field redaction masks.
3. **Zero secrets & clean diffs:** Never commit API keys, local `.venv-mlx` environments, `dist/` artifacts, or hardcoded developer paths.
4. **Honest benchmarks:** Keep reaction-grid latency, real-app workflow timings, semantic grounding, and voice latency strictly separated and attach reproducible commands when reporting performance changes.

## Submitting a Pull Request

1. Fork the repository and create a focused feature/fix branch.
2. Run `swift build -c release` and `.build/release/mach-agent self-test` (all checks must pass).
3. Verify shell and Python syntax if you touched scripts or services (`bash -n scripts/*.sh`, `python3 -m py_compile services/*.py`).
4. Open a PR using the template with a clear summary and verification output.
