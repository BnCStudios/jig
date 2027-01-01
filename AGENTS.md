# jig

Agent entry point. Keep changes minimal, LF-only, and free of em/en dashes.

## Sources of truth
- Build targets and audit wiring: `build.zig`
- Usage and tool reference: `README.md`
- Package metadata and Zig version: `build.zig.zon`
- Example placement contract and allowlist: `tools/placement_proof/placement.zon`, `placement.allow.zon`

## Commands
- Full check (Linux/POSIX): `zig build audit`
- Portable suite (Linux, macOS, Windows): `zig build test-portable`
- Format check: `zig fmt --check build.zig build.zig.zon src tools examples`
- Targeted tool tests: `zig build test-env`, `zig build test-repo-check`, `zig build test-lane`, `zig build test-govern`, `zig build test-diff-opt` (`test-root` and `test-diff-opt` are POSIX-only)
- Module map and boundary audit: `zig build audit-map`, `zig build audit-boundaries`

## Boundaries
- Keep language-agnostic tools (`repo-check`, `env`, `lane`, `govern`, `placement`, `non-zig`) free of Zig-only assumptions so non-Zig repositories can use them without Zig installed.
- `non_zig_allow.zon` categories include `.platform_shim`, `.embedded_shim`, `.fixture`, `.sdk`, and ratcheting `.legacy_remove`.
- Do not add `JIG_*` environment variables for new tools. The existing 8 variables (`JIG_REAL_ZIG`, `JIG_WRAP_CHAIN`, `JIG_WRAP_CONFIG`, `JIG_WRAP_QUIET`, `JIG_GOVERN_DIR`, `JIG_GOVERN_GRANT`, `JIG_GOVERN_JOBS`, `JIG_GOVERN_MEMORY`) are intentional transparent `PATH` and process-boundary shim interfaces where CLI flags would alter the wrapped command's argv.
- Keep private denylists, studio hooks, and internal hostnames out of this repository and `.github/workflows/`.
- Keep `zig-out/`, `.zig-cache/`, and `zig-pkg/` uncommitted.
