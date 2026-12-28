# jig

Command line tools that give people and coding agents fast, trustworthy feedback on Zig projects. Requires Zig `0.17.1` or newer.

| Tool | Does |
| --- | --- |
| `affected-tests` | runs only the test targets whose inputs changed since their last pass |
| `ztest` | caches passing test commands, runs one test, and mutates lines with `witness` |
| `zloop` | answers "does it still compile?" from a resident incremental compiler |
| `static-check` | reports direct I/O, unbounded allocation, unused imports, and policy findings |
| `placement` | enforces module boundaries and API bans from a proved `placement.zon` contract |
| `zbox` | builds without network or stray writes, and audits dependencies |
| `jig wrap` | runs `zig` and prints actionable hints beside compiler errors |
| `jig lane` | runs a command in a local or remote isolated workspace and writes a receipt |
| `jig govern` | gates builds on one host by available jobs and memory |
| `jig-env` | hydrates SHA-256-pinned toolchain bundles into a user-space virtual environment |
| `jig-effects` | probes for `zig-bnc` (`--emit-effects`), diffs `effects.lock.zon`, or falls back to `static-check` |
| `repo-check` | language-agnostic repo hygiene checks (OSS files, hooks, LF, dashes, sizes, `--denylist --value-blind`) |
| `non-zig` | fails on unlisted non-Zig files without a reason in `non_zig_allow.zon` |
| `gate` | proves module reachability invariants and reproducible builds |
| `jig exec`, `jig mcp` | runs a script backed by [turret](https://github.com/BnCStudios/turret) to search, edit, and check a repo |

A tool never reports a pass it cannot vouch for. When in doubt, it runs the tests or exits non-zero. Run `<tool> --help` for the complete flag reference.

## Install

```sh
zig build --release=safe
```

Builds all tools supported on the current OS into `zig-out/bin/`. To use `jig` from a `build.zig`, add it to `build.zig.zon`:

```sh
zig fetch --save "https://github.com/BnCStudios/jig/archive/refs/tags/v0.1.0.tar.gz"
```

Only `jig` and the `codemode` module depend on `turret`. Pass `.codemode = false` in `b.dependency("jig", .{ .codemode = false })` to skip that fetch. See [`examples/consumer_smoke`](examples/consumer_smoke/build.zig) for a minimal integration with `jig.addTestAffected` and `jig.fast_check.addCheckStep`.

## Platform Support

| Tool | Linux | macOS | Windows |
| --- | --- | --- | --- |
| `affected-tests`, `static-check`, `placement`, `non-zig`, `gate`, `repo-check`, `jig-env`, `jig-effects`, `jig` | yes | yes | yes |
| `ztest` | yes | yes | no |
| `zloop` | yes | without resident checks | no |
| `zbox build` | needs `bwrap` | no (exits `125`) | no |
| `zbox audit-deps`, `zbox check-policy` | yes | yes | no |

## Quick Start

```sh
# Run only affected test targets (use --all in CI)
zig build test-affected
zig build test-affected -- --all

# Check repo hygiene (Tier A public, Tier B private denylist)
repo-check --check-zig-fmt .
repo-check --staged --denylist "$BNC_NAME_GUARD_LIST" --value-blind .

# Static rules, boundary placement, and non-Zig allowlist
static-check src/
placement prove && placement check .
non-zig .

# Effect lockfile (uses zig-bnc post-Sema/AIR when present, static-check otherwise)
jig-effects probe
jig-effects update --lockfile effects.lock.zon -- src/root.zig
jig-effects check --lockfile effects.lock.zon -- src/root.zig

# User-space toolchain environment
jig-env sync
jig-env run -- zig build test

# POSIX-only fast feedback and mutation checks
zloop check
ztest witness --range src/foo.zig:10-25 --cmd "zig test src/foo.zig"
```

### External Lane Targets (`jig lane`)

Repo `jig.zon` declares portable lane requirements (`runs_on`, `needs`, timeouts); user target bindings live outside the repo in `~/.config/jig/targets.zon` (or `$JIG_TARGETS` / `--targets <file>`). External drivers speak the `JIG1` framed protocol, and `.ssh` runs `jig lane _worker` over `ssh -T -o BatchMode=yes`.

- `jig lane run [--target T | --driver ARGV... | --ssh HOST] [options] -- <cmd...>`
- `jig lane check [--profile P] [--target T] [--targets F | --driver ARGV... | --ssh HOST]`
- `jig lane reap <run id> [--lease ID] [--target T] [--targets F | --driver ARGV... | --ssh HOST]` (updates the local receipt only when the lane lives in the current project's lane root; keep the JSON output if the run used a custom `--root` or `batch`)
- `jig lane batch --batch <file> --out <dir>`

Local and `.ssh` execution are not sandboxes and refuse lanes that request isolation, resource, or egress limits. On Linux and macOS, time limits stop the whole process group; on Windows, a time limit ends only the command process and its descendants end when `jig` exits. On a Windows `.ssh` worker, a dropped connection is not seen while the command leaves more input unread than the worker queue holds, so set `deadline_s` for those runs. Run `jig lane --help` for full options.

### Adding `affected-tests` in `build.zig`

```zig
const jig = @import("jig");

_ = jig.addTestAffected(b, b.dependency("jig", .{}), .{
    .exec = "{zig} build test-{name}",
    .modules = &.{.{ .name = "framing", .path = "packages/wire/framing.zig" }},
    .leaf_externals = &.{"build_options"},
    // Each command must test only the corresponding root module for .declaration.
    .granularity = .declaration,
});
```

### Compiler Identity & Optional Flags

`affected-tests` and `ztest` identify compilers by executable contents and library directory, never just by version string, so stock Zig and patched builds like `zig-bnc` never share cache hits. Optional compiler flags (`--error-format=json-compact`, `--emit-test-deps`, `--emit-effects`, `--check-constraints`) are probed at runtime.

For security reporting, see [SECURITY.md](SECURITY.md). For contributor conventions and test commands, see [AGENTS.md](AGENTS.md).

## License

See [LICENSE](LICENSE).
