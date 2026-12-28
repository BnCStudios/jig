# jig

Command line tools that give people and coding agents fast, trustworthy feedback
on Zig projects. Needs Zig 0.17.1 or newer. The one package it uses, `turret`, is
fetched by the first build that needs it.

| Tool | Does |
|---|---|
| `affected-tests` | runs only the test targets whose inputs changed since their last pass |
| `ztest` | skips test commands that already passed, runs one test, checks tests by mutation |
| `zloop` | answers "does it still compile?" from a resident incremental compiler |
| `static-check` | reports direct I/O, unbounded allocation, unused imports and more |
| `placement` | keeps code where the project wants it, from one contract file |
| `zbox` | builds without network or stray writes, and audits dependencies |
| `jig wrap` | runs `zig`, and says next to its errors what to write instead |
| `jig lane` | runs a command in a workspace of its own, and leaves a receipt |
| `jig govern` | lets builds on one host wait until there are jobs and memory for them |
| `non-zig` | fails for files of other languages that the repo does not list with a reason |
| `gate` | proves that a module cannot reach something, and that a build gives the same bytes twice |
| `jig exec`, `jig mcp` | runs one script that searches, edits and checks a repo |

A tool never reports a pass that it cannot vouch for. When in doubt it runs the
tests, or exits with an error.

## Install

    zig build --release=safe

builds all tools into `zig-out/bin/`. To use jig from a build script instead, add
it to `build.zig.zon`:

    zig fetch --save https://github.com/William-BnCRocks/jig/archive/refs/tags/v0.1.0.tar.gz

Only the program `jig` and the module `codemode` need `turret`. A project that uses
the other tools or the library does without that download:
`b.dependency("jig", .{ .codemode = false })`.

Besides the steps below, `jig.fast_check.addCheckStep` adds a `zig build check`
that only type-checks, for use with `--watch -fincremental`.
[`examples/consumer_smoke`](examples/consumer_smoke/build.zig) is a small project
that uses both.

## Platform support

All tools need Zig `0.17.1` or newer.

| Tool | Linux | macOS | Windows |
|---|---|---|---|
| `affected-tests`, `static-check`, `placement`, `non-zig`, `gate`, `jig` | yes | yes | yes |
| `ztest` | yes | yes | no |
| `zloop` | yes | without resident checks | no |
| `zbox build` | needs `bwrap` | no, exits `125` | no |
| `zbox audit-deps`, `zbox check-policy` | yes | yes | no |

`zloop` uses POSIX sockets, and `ztest` uses POSIX process control. On Windows,
`zig build` leaves out `ztest`, `zloop` and `zbox`. The full test suite runs on
Linux only.

## affected-tests

```zig
const jig = @import("jig");

_ = jig.addTestAffected(b, b.dependency("jig", .{}), .{
    .exec = "{zig} build test-{name}",
    .modules = &.{.{ .name = "framing", .path = "packages/wire/framing.zig" }},
    .leaf_externals = &.{"build_options"},
    // Each step runs the tests of one module, whose root file is the target.
    .granularity = .declaration,
});
```

- `zig build test-affected` - test what changed since the last pass
- `zig build test-affected -- --all` - test everything, for CI
- `zig build test-affected -- --help` - all options

A target is skipped when a digest of its sources matches its last recorded pass.
The digest also covers `build.zig`, `build.zig.zon`, the compiler, the platform,
the optimize mode and the test command. `--granularity`, or `.granularity`, says
which part of the sources counts:

- `declaration` - the declarations that the tests can reach through `@import`, and
  the files that these embed. An edit to anything else, even in a file that the
  target imports, leaves the pass valid
- `file` - every byte of every file that the target imports or embeds

`declaration` needs a target that is the root file of the one module whose tests
the command runs. It is the default for a plain `zig test` on that file. Any other `exec`
gets `file` unless you ask, because a build step can also test other modules, or
run programs that are built from the same files. Line numbers that a test reads
from a stack trace need `file` too.

Reach is found from source, without the compiler, and errs on the side of running:

- `x.name` reaches every `name` in the containers in use, whatever `x` is.
- A type or namespace that is used as a value, which includes nearly every type
  with instances, brings in all of its public declarations.
- `@src()` counts every byte of its file, and a computed `@field` or `@hasDecl`
  every declaration.
- A new import anywhere in the imported files changes the digest.
- If one of these files does not compile by itself, or the compiler is of another
  version than the one that built the tool, the target depends on whole files.

The plan shows this per target: `scope=declaration decls=65/206`, or `scope=file`
with the reason and the file.

A target gains little within its own module, whose tests reach nearly all of it.
The gain is in the modules that it imports.

The compiler is identified by the contents of the executable that `zig env`
names and by its library directory, not by its version. A pass from stock Zig
never counts for a patched build that reports the same version, or the other way
around, even behind a wrapper script. Edits inside the library directory are not
noticed.

Targets default to `packages/*/root.zig` and `src/root.zig`, and those packages
also resolve named imports (`core-io` matches `core_io`). Map any other named
import with `modules`, or list it in `externals` when `build.zig` or
`build.zig.zon` already covers it. List it in `leaf_externals` instead if it
imports no module of the project, as build options do: any other external could
call every public declaration of the modules. A target that reaches an unmapped
name always runs. Files that tests open at run time and C headers are not tracked
unless they are passed as `modules` or `inputs`.

## ztest

- `ztest cached [--input <path>]... [--output <path>]... [--force] -- <test-cmd...>` -
  run a test command, or skip it when it already passed with the same inputs
- `ztest list --runner <test-binary>` - list tests with their indexes
- `ztest run-one --index <n> --runner <test-binary>` - run one test without
  recompiling and print a compact record if it fails
- `ztest witness --range <file:start-end> --cmd <test-cmd>` - mutate the given
  lines one change at a time and report mutants the tests miss; use
  `--diff <file|->` for a unified diff, run from the directory it is relative to

`<test-binary>` is any compiled Zig test, such as the output of
`zig test --test-no-exec -femit-bin=<path> <file>`. `witness` edits files in
place and restores them, including on Ctrl-C; only a forced kill can leave a
mutation behind.

`cached` hashes every file in the project (the closest directory with a
`build.zig`), path dependencies, the command line, the environment, and the
identity of the executable and of the compiler behind `zig`. Only a pass during
which no input was touched is recorded, in `.jig-cache/`. A skipped command
produces no output files. Pass files that a test reads from elsewhere with
`--input`, and project files that the command writes with `--output`. A command
or `build.zig` that names an existing path in `.zig-cache/` or `zig-out/` is not
cached until that path is declared either way. System
libraries, the network, and edits inside the compiler's own `lib` directory are
not tracked.

## zloop

`zloop check` returns a verdict on the current sources, usually in well under a
second. Exit codes: `0` pass, `1` fail, `125` unsettled (no trustworthy answer,
never a pass).

Give the project a `check` step whose compile steps use the generated runner:

```zig
const check = b.addTest(.{
    .root_module = mod,
    .test_runner = .{ .path = b.path(".loop/runner.zig"), .mode = .simple },
});
b.step("check", "Compile check for zloop").dependOn(&check.step);
```

- `zloop check [--step <name>] [--target <triple>] [-D...] [--format compact|json] [--session <id>]`
- `zloop hook-post-edit` - same check, worded for editor and agent hooks; anything
  but a pass goes to stderr
- `--hook-exit-2`, for both - exit `2` on stderr for everything but a pass
- `zloop show <id>` - full diagnostics behind one cause of the last failure
- `zloop log on|off`, `zloop doctor` - local command log and its analyzer
- `zloop stop` - stop the daemon, which also exits after 15 idle minutes

Many agent hook runners show the output of a hook to the agent only when it exits
with `2`, and take `1` for a hook that is itself broken. Register such a hook as

    zloop hook-post-edit --hook-exit-2

`placement --hook-exit-2 check .` does the same for the placement rules.

Keep the step compile-only: a step that also runs programs needs a plain
`zig build` on every pass. State lives in `.loop/`, which ignores itself in git.
Resident checks need Linux; elsewhere `zloop` falls back to a plain `zig build`.

Optional compiler flags, such as `--error-format=json-compact`, are probed at
run time. A compiler without them works the same through its text diagnostics.

## static-check

- `static-check [--format text|json] [--exempt PATH]... [--allow-env NAME]... [PATH]...` -
  check Zig sources (default `src/`); exits `1` on any finding of error severity

Rules, exemptions, and limits are documented at the top of
`src/static_check.zig`, which is also usable as the library `jig.static_check`.

## placement

The project writes its rules into a `placement.zon`. The text that people and
agents read, and the scanner that enforces it, both come from that file. Nothing
is built in: which APIs, languages, file types and packages are banned, and what
to use instead, is up to the project.
[`tools/placement_proof/placement.zon`](tools/placement_proof/placement.zon) is a
complete example to copy from, and `src/placement/contract.zig` documents every
field.

```zig
.{
    .rules = .{
        .{
            .id = "http.client",
            .need = "An HTTP client",
            .owner = "my-http",
            .use = .{.{ .module = "my_http", .path = "client.request" }},
            .bans = .{.{ .zig_path = "std.http.Client" }},
            .planted = .{.{ .path = "src/a.zig", .text = "const C = @import(\"std\").http.Client;" }},
            .lookalike = .{.{ .path = "src/a.zig", .text = "const s = @import(\"std\").http.Status.ok;" }},
        },
    },
    .packages = .{.{ .name = "my-http", .owns = "Everything that talks HTTP" }},
}
```

| Ban | Finds |
|---|---|
| `.zig_path = "std.http.Client"` | a std path and all below it, through aliases |
| `.embedded = .{ .language, .marks }` | another language inside Zig strings, by phrases that give it away |
| `.extension = ".js"` | files by the end of their name |
| `.call = .{ .language, .name }` | reads and calls of a member such as `legacy.connect`, in `.zig` or `.luau` code |
| `.call = .{ .language, .name, .first_argument }` | in Zig only calls such as `address.connect(io, ..)`, for `connect` and `io` |
| `.assign = .{ .language, .name }` | a value given to a member, such as a callback |
| `.vendored_package = "my_http"` | a copy of a package below the root of the repo |

- `placement prove` - prove every rule
- `placement check <dir>` - find misplaced code in a repo; files that git
  ignores are left out
- `placement render <full|public>` - write the block for an `AGENTS.md`
- `placement render --check <file>` - exit `1` when the block in a file is not
  current, or when a public file holds a private name
- `placement brief <repo>` - write the header for a launch prompt

`placement --config <file> ..` names a contract elsewhere, so that many repos can
share one. With `--hook-exit-2`, a failed check exits `2` instead of `1` and is
reported on stderr, see [zloop](#zloop).

A rule counts only when it is proved: every ban must catch a planted mistake,
and code that only looks like the mistake must pass. Every command proves the
contract first and exits `2` when that fails. The compiler can also check that
the recommended names exist:

```zig
const placement = @import("jig").placement;
const config: placement.contract.Config = @import("placement.zon");

test "the contract recommends what exists" {
    _ = comptime placement.prove.resolveNames(config, struct {
        pub const std = @import("std");
        pub const my_http = @import("my_http");
    });
}
```

Rules, packages and notes are public unless they say `.visibility = .private`.
The public text leaves private ones out, and a contract whose public text would
still leak a private name is not proved. The contract itself holds those names,
so keep it out of public repos and pass it with `--config`.

A repo lists the violations it still has in `placement.allow.zon`:

    .{
        .allow = .{
            .{ .rule = "http.client", .path = "src/http.zig", .count = 4, .reason = "waits for HTTPS in one call" },
        },
    }

The count is exact, so it can only shrink. The scanner follows std aliases within
one file. It does not see a banned name that another file hands on, a name built
at run time, a member behind an alias, or a copied package without its
`build.zig.zon`.

## zbox

Runs builds inside `bwrap`, with no network and only the project and a private
cache writable:

- `zbox build [--policy deps.policy.zon] [--cache-dir <dir>] [--memory <size>] -- <zig build args...>`
- `zbox audit-deps [--policy deps.policy.zon] <dep-dir...>`
- `zbox check-policy <deps.policy.zon>`

`--memory 6G` holds the whole build, with everything it starts, below that much
memory and off the swap. It needs `systemd-run` and a systemd user session with the
memory controller. A build that reaches the limit is killed, and `zbox` exits `125`.

There is no unsandboxed fallback: without a working `bwrap`, or without the limit
that was asked for, `zbox build` exits `125`. Dependencies get no extra permissions unless `deps.policy.zon` lists
their exact package hash, as printed by `zbox audit-deps`:

    .{
        .version = 1,
        .packages = .{
            .{ .hash = "<full package hash>", .native = true, .std = .{"Io"} },
        },
    }

## jig wrap

Everyone who writes Zig runs `zig` and reads what it prints, so that is where a
hint is seen. `jig wrap` runs the real `zig` and leaves its exit code, stdout and
stderr as they are. When a command fails, it adds up to five lines to the end of
stderr:

    src/main.zig:4:13: error: root source file struct 'std' has no member named 'io'
    ...
    jig hint: src/main.zig:4:13: std.io.getStdOut() is gone: `var w = std.Io.File.stdout().writer(io, &buffer);`, ...

- `jig wrap [--config <file>] -- <zig args...>` - run one command
- `ln -s <path of jig> <dir>/zig` - stand in for `zig`, with `<dir>` early in
  `PATH`; the next `zig` in `PATH` that is not `jig` is the real one
- `jig wrap [--config <file>] --prove` - compile the examples of every hint

| Variable | Does |
|---|---|
| `JIG_REAL_ZIG` | names the real `zig` instead of searching `PATH` |
| `JIG_WRAP_CONFIG` | same as `--config`, for the stand-in |
| `JIG_WRAP_QUIET=1` | turns the hints off |

The built-in hints map names that the standard library had before Zig 0.17.1 to
the current ones. Each comes with code that fails with exactly that error and
code that compiles, both proved with the real compiler. Add your own, which are
tried first:

```zig
.{
    .hints = .{
        .{
            .id = "log.scope",
            .any = .{"has no member named 'debugLog'"},
            .near = .{"src/log.zig"},
            .say = "use log.scoped(.name).debug(...)",
        },
    },
    .placement = "placement.zon",
}
```

`any` lists phrases of the message, of which one must occur. All phrases in `near`
must occur in the whole error with its excerpt and notes. `.defaults = false`
drops the built-in hints. `src/wrap/hints.zig` documents every field.

With a [placement](#placement) contract, files that the compiler names or that git
sees as changed are also checked against it. After `zig build` and `zig test` that
happens even when they pass. The contract is the closest `placement.zon` in or
above the working directory, up to the top of the repo, or the one that the config
names. A command that passes in a repo without misplaced code gets no extra line.

These are left alone entirely: commands that compile nothing, `--watch`,
`--webui`, `--fuzz`, `--listen`, `--error-format=json*`, a `zig` started by
another watched one, and the stand-in on a terminal, which would lose its
progress display. Hints take 500 ms at most, and a few milliseconds usually. A
broken config costs a line, never the command.

Stderr of a watched command passes through a pipe. When it goes to the same file
as stdout, lines of the two can change places. `zloop` and `zbox` pass over the
stand-in and need the real `zig` in `PATH`.

## jig lane

Runs one command in a workspace of its own, with its own temp directory and `PATH`,
and leaves a receipt. For work that must not touch the checkout, and for commands
that should see only some files.

- `jig lane run [--profile P] [--config F] [--root DIR] [--name N] [workspace] -- <cmd...>`
- `jig lane list` - name, state, mode, profile and workspace of each lane
- `jig lane remove <name> [--force]` - refuses while the lane runs, and without
  `--force` when changes, or commits that no other branch, tag or remote has, would
  be lost. Files that git ignores do not count, because most are build output
- `jig lane reveal --key <file>` - print which staged file is which

| Mode | Option | Workspace |
|---|---|---|
| `.git_worktree` | `--base REF` | a new worktree on the branch `lane/<name>`, from `HEAD` or `REF` |
| `.in_place` | `--in-place DIR` | a directory that exists, for a caller with a sandbox of its own |
| `.staged_files` | `--stage FILE...`, `--pair A B...` | copies of these files, in a directory that no git repository holds |

Profiles come from the closest `jig.zon` in or above the working directory, up to
the top of the repo. Without one, `jig lane run -- <cmd...>` makes a worktree:

```zig
.{
    .lane = .{
        .default = "work",
        .profiles = .{
            .{
                .name = "work",
                .mode = .git_worktree,
                .base = "origin/main",
                .env = .{.{ .name = "CI", .value = "1" }},
                .unset = .{"DISPLAY"},
                .shims = .{
                    .{ .name = "zig", .action = .wrap_zig },
                    .{ .name = "npm", .action = .{ .deny = .{ .message = "use zig build" } } },
                    .{ .name = "cc", .action = .{ .exec = .{ .argv = .{ "zig", "cc" } } } },
                },
                .before = .{.{ .argv = .{ "zig", "build", "--fetch" } }},
                .after = .{.{ .argv = .{ "git", "status", "--short" } }},
            },
            .{
                .name = "blind",
                .mode = .staged_files,
                .neutral_names = true,
                .shuffle_pairs = true,
            },
        },
    },
}
```

- **Directories.** Lanes are kept in `.jig-lanes/<repo>` next to the main checkout,
  or in `.root` or `--root`, and never inside of a git repository. `TMPDIR`, `TEMP`
  and `TMP` name a directory in the lane. That is next to the workspace, except with
  `.in_place`, where the two can be on different file systems.
- **Shims** come first in `PATH`. `.wrap_zig` is [`jig wrap`](#jig-wrap), `.deny`
  prints its message and exits `126`, and `.exec` runs another program with the
  arguments added. Each is a copy of `jig`, so they work on Windows too. A program
  that is started by its full path is not caught.
- **Hooks** are a program and its arguments, never a line for a shell. They run in
  the workspace. When one in `.before` fails, the command does not start. Those in
  `.after` always run. Their output goes to stderr.
- **Exit code** is the one of the command. `125` means that the lane could not be
  made or that a hook failed.
- **Staged files** keep their path below the working directory. With
  `.neutral_names`, they are called `file-01.zig` and `pair-01/A.zig`, and with
  `.shuffle_pairs`, the system's random numbers decide which file of a pair is A.
  All have the same date. Links are refused, also as a directory in the path. The
  key that tells them apart is outside of the lane, in `.keys` of the lanes
  directory. It has a digest of each, by which `remove` notices a changed file.

`receipt.json` in the lane has the profile, the base and head commit, whether
there were changes left, how the command and each hook ended, and how often each
shim was started. Of variables it has the names, and of commands the program and
the number of arguments, never a value or an argument.

A lane keeps things apart, and is no sandbox: the command has your permissions, and
could look for the key. Git 2.31 or newer is needed.

## jig govern

Several agents on one host start builds that know nothing of each other. Under
`jig govern`, they wait until there are jobs and memory for them:

    jig govern --jobs 2 --memory 4G -- jig lane run -- zig build -j2

- `jig govern [--jobs N] [--memory SIZE] [--wait TIME] [--max-jobs N] [--keep-free SIZE] [--dir DIR] -- <cmd...>`
- `jig govern status [--dir DIR]` - the limits, the available memory, and the pid,
  jobs, memory and start of each command that runs or waits, but not what it is

- **Limits** for everybody are in `govern.zon` in the directory below, such as
  `.{ .jobs = 8, .keep_free = "4G" }`. Options can only make them stricter. Without
  the file, `--max-jobs` is the number of processors and `--keep-free` is 1G for
  commands with `--memory`. Where commands differ, the strictest limits of those that
  run count.
- **Jobs.** Without `--jobs`, a command gets all of them. It finds its number in
  `JIG_GOVERN_JOBS` and has to keep to it: `-j` is never added, but a `zig build`
  that lacks it gets a line on stderr.
- **Memory.** A build has not allocated anything when it starts, so it counts with
  what it reserved: `available - reserved and not used yet - request` has to stay
  above the limit. What a build uses is measured on Linux only, where limits of
  control groups count too, and memory that its processes share counts once. On macOS
  and Windows its whole reservation counts for as long as it runs, which can let others
  wait longer than needed. When the available memory is unknown, the command does not
  start.
- **Order.** First come, first served. Nobody overtakes, so a large request is not
  starved by small ones, and jobs can be idle while it waits.
- **Exit code** is the one of the command. `125` means that it was not started: it
  waited for longer than `--wait` (30 minutes unless you say otherwise), or asked for
  more than there can ever be.
- **Seats** are file locks, which the system releases however a process ends. Do not
  delete the lock files while something runs. A daemon that a build leaves behind does
  not keep the seat. When `jig govern` itself is killed, its command is ended with
  everything it started, such as compilers: on Windows at once, elsewhere by SIGTERM,
  and SIGKILL five seconds later. The seat is free after that. For this, a command has a
  process group of its own on Linux and macOS. Ctrl-C and Ctrl-Z reach it there, and it
  can read from the terminal. A program that leaves the group is not ended.
- **Inside of another one**, `jig govern` runs at once on the grant of the outer one,
  and fails when it asks for more. Several inside of one grant share it unchecked.
- **Directory.** `--dir`, `JIG_GOVERN_DIR`, or `jig/govern/<host>` in the cache
  directory of the user. It must not be shared between hosts. Other users of the host
  are only noticed through the memory they use.

It holds no command to its grant. `zbox build --memory` does that for memory.

## non-zig

Keeps a repo in Zig. A file of another language fails the check unless
`non_zig_allow.zon` lists it with a reason:

```zig
.{
    .max_legacy_remove = 1,
    .entries = .{
        .{ .path = "web/loader.js", .reason = "a browser starts WebAssembly only from JavaScript" },
        .{ .path = "tools/bake.py", .category = .legacy_remove, .reason = "waits for the port" },
        .{ .path = "src/page.zig", .embeds = .javascript, .reason = "asks the page where a button is" },
    },
}
```

- `non-zig [DIR]` - exit `1` for an unlisted file, a listed file that is gone, a
  path listed twice, or an empty reason
- `--summary` - count the listed files by category, to watch `legacy_remove` fall
- `--ext .EXT`, repeatable - ban these extensions instead of `.py`, `.js`, `.mjs`,
  `.cjs`, `.ts`, `.html`, `.htm`, `.css`, `.sh`, `.bat`, `.ps1`, `.pl` and `.rb`
- `--exclude DIR`, repeatable - leave out directories of this name, or at this path
  when it contains a `/`; `.git`, `.zig-cache`, `zig-out`, `zig-pkg`, `.jig-cache`
  and `.loop` always are
- `--allow-file PATH`, `--allow-stale` - another list, and no failure for listed
  files that are gone

With `.max_legacy_remove = N` next to `.entries`, the check also fails unless
exactly `N` entries are `legacy_remove`. One more is a new file that should be
Zig. One less asks for the lower number, so that nothing takes the free place.
Listed files that are gone count too, with `--allow-stale` as well.

- `--base-list PATH` - the list of the branch that a change goes to; exit `1` when
  the number is higher than there, or gone. In CI:

      git show origin/main:non_zig_allow.zon > base.zon
      non-zig --base-list base.zon

- `--max-legacy-remove N` - use this number instead of the one in the list

`NonZigOptions` has both as `base_list` and `max_legacy_remove`.

A category is `platform_shim`, `legacy_remove`, `embedded_shim` or `fixture`.
Without one, an entry with `.embeds` counts as `embedded_shim` and any other as
`platform_shim`. The check goes by file names: it does not look for other languages
inside Zig files, which [placement](#placement) can do, and it does not read
`.gitignore`.

In `build.zig`, this adds a `check-non-zig` step:

```zig
_ = jig.addNonZigCheck(b, b.dependency("jig", .{}), .{ .excluded = &.{"vendor"} });
```

As a library it is `jig.non_zig.check.check` for lists of paths, and
`jig.non_zig.repo.checkRepo` for a directory.

## gate

Checks two claims about a build with the real compiler. Exits `1` when a claim is
not proved, and `2` when the compiler gave no answer.

**`gate leak-control`** compiles fixtures that must fail, each with the error it
names. In `build.zig`, this adds a `leak-control` step:

```zig
_ = jig.addLeakControl(b, b.dependency("jig", .{}), .{ .boundaries = &.{.{
    .name = "pure",
    .control = b.path("test/pure/control.zig"),
    .cases = &.{
        .{ .name = "files", .path = b.path("test/pure/files.zig"), .expect = "has no member named 'AT'" },
        .{ .name = "host", .path = b.path("test/pure/host.zig"), .expect = "no module named 'host'" },
    },
}} });
```

Zig lets every module import `std`, so what makes a module pure is the target. The
default is `wasm32-freestanding`, where `std` has no current directory, no `Io` that
talks to the system, no environment and no system calls. `x86_64-freestanding` is
weaker: `std.os.linux` still works there. Modules that `.imports` leaves out cannot
be imported either.

- The control is the same module without the forbidden use, and must compile under
  the same settings. Otherwise a broken setup would prove everything
- `LEAK` is a case that compiles, `WRONG` one that fails with another error, and
  `ERROR` a compiler that crashed, took too long, did not start, or gave an answer and
  then failed
- Only messages of errors count, not notes or quoted source lines
- Not caught: code that nothing uses, because Zig does not analyze it; a `std.Io`
  that the caller passes in; `extern` functions and inline assembly

[`src/gate/fixtures`](src/gate/fixtures) has examples to copy from.

**`gate repro-check`** runs `zig build` twice, each time with a new output directory
and a new local cache, and compares every installed file. After a pass it writes a
receipt, one line of JSON with the compiler, the target, and the size and SHA-256
of each file. A receipt of an earlier run is deleted first.

```zig
_ = jig.addReproCheck(b, b.dependency("jig", .{}), .{ .target = "x86_64-linux", .optimize = "safe" });
```

- `.paths = .different` - build in two places, which also finds output that holds a
  path of the cache. With `.same`, the default, both use one path after the other
- `.global_cache = .fresh` - share nothing, so `compiler_rt` is built and packages
  are fetched twice, each time into an empty directory. With `.shared`, the default,
  both builds use the cache of the user, and packages in `zig-pkg` of the project
- `.args` - steps and options for `zig build`, but not `--pkg-dir` and others that would
  undo the check
- `--work DIR` of the command line - the builds are in `DIR/jig-repro`. When that exists
  and no check has made it, or when the project is in it, the check exits `2` and deletes
  nothing. While one check runs there, another one exits `2` and leaves its receipt alone

A pass is about this machine and this source directory. The receipt says what the two
builds had in common. The `debug` mode of Zig 0.17.1 fails for `x86_64-linux` even
with an empty program, unless `.use_llvm = true`.

## Scripts for agents

An agent that looks for a declaration, edits it and checks the result usually makes
one tool call for each step, and reads every result on the way. `jig exec` runs all
of it as one script, in the small language of
[turret](https://github.com/William-BnCRocks/turret), and returns only what the
script returns:

```
let found = jig.symbols({ path: "src", name: "isBanned", kind: "fn" })
if found.total != 1 { fail("expected one declaration") }
let edited = jig.edit({ dry_run: false, ops: [
    { kind: "rename_ident", path: "src", old: "isBanned", new: "hasBannedExtension" },
] })
if !edited.ok { return edited.problems }
return jig.check({ kind: "zig" }).findings
```

- `jig exec [--allow-mutate] <file|->`, or `-e <script>` - run a script; exits `0`
  when it is done, `1` when it failed, `2` for wrong usage, `3` when it is paused
- `jig resume [--allow-mutate] <snapshot> <wait-key> [<json>|--error <text>]` - go on
  with a paused one; `--` ends the options, for a key such as `--help`
- `jig discover [<words>...]` - show the signatures
- `jig mcp [--allow-mutate]` - serve `exec`, `resume` and `discover` over MCP on stdio

| Call | Does |
|---|---|
| `jig.find` | finds lines with a text, or lists files |
| `jig.symbols` | lists functions, types, constants and tests with their lines |
| `jig.read` | reads a range of lines |
| `jig.edit` | edits several files at once, see [below](#edits) |
| `jig.check` | runs `non_zig`, `placement`, `static_check`, `affected_tests` or `zig`, with findings of one shape |
| `jig.pause` | stops until `resume` brings a value |

Without `--allow-mutate`, `jig.edit` only does dry runs, and `jig.check` runs no
build steps but `check` and `test-affected`. These two still run the build script
and the tests of the project, with your permissions. Paths that leave the repo, go
through a link or lead into `.git`, caches and fetched packages are refused.

Every answer has a receipt with the SHA-256 of each file that the script changed.
It is recorded outside of the script, so it is there also when the script fails
later, runs out of time or returns too much. `zig` and `affected_tests` never pass
when the build step fails, whatever it prints. `affected_tests` also needs a report in
which every target passed, or was skipped because its last pass still counts.

A paused script is kept in `.jig-cache/codemode/`, which ignores itself in git, with
all its variables. It can go on in another process, and only once. It does not keep
`--allow-mutate`: when the rest of it writes, `resume` needs the option too. Without
it, the edit is refused and the paused script is used up, so start it again.

`zig build eval-codemode` measures the example above, with `static_check` as the
check, on a copy of four files of jig, over MCP:

| | Requests | Bytes sent | Bytes received |
|---|---|---|---|
| one call at a time | 3 | 587 | 11089 |
| one script | 1 | 696 | 343 |

Most of that comes from the list of declarations and the diff, which the script
looks at and does not hand on. A script that returns everything saves requests only.

### Edits

| `kind` | Does |
|---|---|
| `exact` | replaces `old` with `new` in one file, where it must occur `count` times, or once |
| `rename_ident` | renames every identifier `old`, never in strings or comments |
| `strip_comments` | removes all comments, doc comments included |
| `replace_all` | replaces every `old`, in strings and comments too; `count` is checked when given |

All but `exact` also take a directory or a glob such as `src/**/*.zig`. Every
operation looks at the files as they were, so the order does not matter, and two
that touch the same text are refused. The result is worked out in memory first.
When an operation does not fit, or a `.zig` or `.zon` file would no longer parse,
nothing is written. Changed Zig files are formatted like `zig fmt` does.

- A rename goes by name and does not know scopes. It also renames an unrelated
  field or local of the same name, and does not notice when `new` is taken. Follow
  it with `jig.check({ kind: "zig" })`.
- Files are replaced one by one, each from a finished temporary file. When one
  cannot be replaced, the ones before it get their old text back. If that fails too,
  the receipt has `applied: true` and lists the files that are still changed. A crash
  or a kill between two of them leaves some files new and the rest old.

As a library, these are `jig.edit` and `jig.codemode`.

## Developing jig

- `zig build audit` - run the tests, the static checks, the proofs and the
  example project; macOS and Windows run `test-portable` in place of `test`
- `zig build test` - unit tests
- `zig build test-portable` - only the unit tests that do not need Linux
- `zig build test-consumer` - build the example project that depends on jig
- `zig build test-wrap` - only the tests of `jig wrap` around the real compiler
- `zig build test-lane` - only the tests of `jig lane` in real git repositories
- `zig build test-govern` - only the tests of `jig govern` in several processes
- `zig build test-codemode` - only the tests of `jig exec` and `jig mcp` as programs
- `zig build eval-codemode` - measure what one script saves over single calls
- `zig build repo-check` - hold the tracked files to rules for any language. It
  reads them from the working tree; `repo-check --staged` reads what is staged
- `zig build check-non-zig` - hold jig to Zig
- `zig build prove-hints` - prove every built-in hint with the real compiler
- `zig build check-static` - hold jig to its own static checks
- `zig build prove-placement` - prove the example contract, and hold jig to it
- `zig build check --watch -fincremental` - keep the compiler resident between edits
- `zloop check --step check-zloop` - the same through `zloop`

`git config core.hooksPath .githooks` turns on the hooks, which check each commit
and run the audit before each push.

## Security

See [SECURITY.md](SECURITY.md) for how to report a vulnerability.

## License

MIT, see [LICENSE](LICENSE).
