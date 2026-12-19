## Summary
- What changed and why?

## Verification
- [ ] `swift build -c release` succeeds cleanly
- [ ] `.build/release/mach-agent self-test` passes
- [ ] `bash -n scripts/*.sh` and `python3 -m py_compile services/*.py` pass (if modified)
- [ ] No secrets, developer filesystem paths, or `dist/` binaries included
- [ ] Local-Only loopback guard and `InputLease` / `ActionSafetyPolicy` invariants preserved
