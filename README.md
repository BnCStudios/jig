# jig

Command line tools that give people and coding agents fast, trustworthy feedback on Zig projects. Requires Zig `0.17.1` or newer.

| Tool | Does |
| --- | --- |
| `affected-tests` | runs only the test targets whose inputs changed since their last pass |
| `ztest` | caches passing test commands, runs tests by name or index, mutates lines with `witness`, and compares optimization modes with `diff-opt` |
| `zloop` | answers "does it still compile?" from a resident incremental compiler |
| `static-check` | reports direct I/O, unbounded allocation, unused imports, and policy findings |
| `placement` | enforces module boundaries and API bans from a proved `placement.zon` contract |
| `zbox` | builds without network or stray writes, and audits dependencies |
| `jig wrap` | runs `zig` and prints actionable hints beside compiler errors |
| `jig lane` | runs a command in a local or remote isolated workspace and writes a receipt |
| `jig govern` | gates builds on one host by available jobs and memory |
| `jig-env` | hydrates SHA-256-pinned toolchain bundles into a user-space virtual environment |
| `jig-effects` | probes for `zig-bnc` (`--emit-effects`), diffs `effects.lock.zon` or falls back to `static-check`, and prints compiler `facts` |
| `repo-check` | language-agnostic repo hygiene checks (OSS files, hooks, LF, dashes, trailing whitespace, sizes, kernel headers, documented build steps, `--denylist --value-blind`) |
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
zig fetch --save "https://github.com/BnCStudios/jig/archive/refs/tags/v0.3.0.tar.gz"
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
repo-check --staged --denylist ../denylist.txt --value-blind .
repo-check --fix-dry-run .   # then --fix; --diagnostics-format=json for tools

# Static rules, boundary placement, and non-Zig allowlist
static-check src/
placement prove && placement check .
non-zig .

# Effect lockfile (update requires zig-bnc; check falls back to static-check on stock Zig)
jig-effects probe
jig-effects update --lockfile effects.lock.zon -- src/root.zig
jig-effects check --lockfile effects.lock.zon -- src/root.zig

# Compiler facts as text or JSON (requires a compiler with --emit-facts)
jig-effects facts --format json src/root.zig

# User-space toolchain environment
jig-env sync
jig-env run -- zig build test

# POSIX-only fast feedback and mutation checks
zloop check
ztest run --filter "adds numbers" --runner <test-binary>
ztest witness --range src/foo.zig:10-25 --cmd "zig test src/foo.zig"
ztest diff-opt -- zig test src/foo.zig
```

### Filters That Match Nothing (`ztest`)

`ztest run --filter` and `ztest list --filter` exit `2` when no test has the text in its name, and print the near names. `ztest cached` does the same for a `zig test --test-filter` that it starts directly and whose output does not show a test that ran with the filter in its name, since unnamed `test {}` blocks run whatever the filter is. A wrapper such as `env`, a script or a build exits `2` too when its output shows that no such test ran. When that is not clear, it keeps its exit status and its pass is not recorded. With or without a filter, a pass is not recorded when the output shows a failed test or test records that contradict each other. The `@<file>` of a `zig test` is read for filters too, and a pass of a script that gets an `@<file>` is not recorded. A filter that only `build.zig` sees is not checked. `affected-tests` with nothing affected is a success.

### Compiled Mutants (`ztest witness`)

With a compiler that has `--emit-mutants=`, `ztest witness` compiles a plain `zig test` command once, checks that the binary passes with `ZIG_MUTANT_ID=0`, and runs it again for each mutant on the changed lines. It prints a `file:line:kind` for each mutant and changes no file. With stock Zig, with any other command, or when the compiler made no mutants for a file with changed operators, it rewrites the source and runs the command for each mutant.

### Optimization Modes (`ztest diff-opt`)

`ztest diff-opt -- <cmd>` runs a `zig test`, `zig run` or `zig build` in `Debug`, `ReleaseSafe` and `ReleaseFast`, and exits `1` when a mode differs in exit status, stdout or stderr, or when all fail. Other commands take the mode at `{optimize}`, before the `--` of `zig`. Only cache hashes, seeds and the mode's own arguments are ignored, so output with times or addresses diverges.

### Diagnostics and Repairs (`repo-check`, `static-check`)

`--diagnostics-format=json` prints one object per line with `file`, `line`, `col`, `rule` and `message`, and where there is a safe repair, a `fixit` with `start`, `end` and `replacement` in bytes. `--fix` applies these to the working tree: en and em dashes to `-`, CRLF to LF, and no spaces at line ends. `--fix-dry-run` prints them and a diff, and writes nothing. `repo-check` fails for trailing whitespace unless `--allow-trailing-whitespace` is given; Markdown, CSV, TSV, patches and Zig string lines keep theirs. Files that are not UTF-8, have a binary extension or, for `repo-check`, the Git attribute `binary` are never repaired, and `static-check` refuses to repair through a symlink.

### Struct Layout (`jig.layout`)

```zig
comptime {
    jig.layout.assertFitsCacheLine(Slot); // at most 64 bytes
    jig.layout.assertFits(Slot, 16);
    jig.layout.assertTight(Slot); // no padding that another field order avoids
}
```

### Kernel Headers and Documented Steps (`repo-check`)

Three line comments in a row are an earned comment, in any language, while both names lead somewhere:

```zig
// Kernel: <description>
// Reference: <path#symbol>
// Test: <path#test name>
```

Paths start at the repo root. With a `build.zig`, a Zig symbol has to be a declaration, with its containers as in `Outer.inner`, and a Zig test has to be a test. Elsewhere a name has to be in the code as a whole word.

With a `build.zig`, the steps of `zig build <step>` commands in `README.md` and `AGENTS.md`, in inline code and in `sh` blocks, have to be in the build script or a file it imports. Nothing is run: names are followed through constants, options, arguments and loops, and a step that only a package or a run of the script could name is noted on stderr and does not fail.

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

`affected-tests` and `ztest` identify compilers by executable contents and library directory, never just by version string, so stock Zig and patched builds like `zig-bnc` never share cache hits. Optional compiler flags (`--error-format=json-compact`, `--emit-test-deps`, `--emit-effects`, `--check-constraints`, `--emit-mutants`, `--emit-facts`) are probed at runtime.

For security reporting, see [SECURITY.md](SECURITY.md). For contributor conventions and test commands, see [AGENTS.md](AGENTS.md).

## License

See [LICENSE](LICENSE).
