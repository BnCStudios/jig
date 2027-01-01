const std = @import("std");
const affected_tests = @import("src/affected_tests.zig");
const gate_steps = @import("src/gate/steps.zig");

const affected_tests_cli_name = "affected-tests";

pub const TestAffectedOptions = affected_tests.StepOptions;

/// Adds a `test-affected` step to a project that depends on jig.
/// `jig` is `b.dependency("jig", .{})`.
pub fn addTestAffected(
    b: *std.Build,
    jig: *std.Build.Dependency,
    options: TestAffectedOptions,
) *std.Build.Step.Run {
    return affected_tests.addTestAffectedStep(b, jig.artifact(affected_tests_cli_name), options);
}

const non_zig_cli_name = "non-zig";

pub const NonZigOptions = struct {
    step_name: []const u8 = "check-non-zig",
    /// Replaces the default list of banned extensions when it is not empty.
    extensions: []const []const u8 = &.{},
    /// Names or paths of directories to leave out, besides tool state.
    excluded: []const []const u8 = &.{},
    /// Path of the list from the build root. Null reads `non_zig_allow.zon` if it exists.
    allow_file: ?[]const u8 = null,
    allow_stale: bool = false,
    /// How many `legacy_remove` entries there have to be. Null takes the number
    /// from the list, which is where it usually belongs.
    max_legacy_remove: ?usize = null,
    /// Path of the list of the base branch from the build root, for CI. The
    /// step fails when `max_legacy_remove` is higher than there.
    base_list: ?[]const u8 = null,
};

/// Adds a `check-non-zig` step to a project that depends on jig. It fails for
/// files of other languages that `non_zig_allow.zon` does not list.
/// `jig` is `b.dependency("jig", .{})`.
pub fn addNonZigCheck(b: *std.Build, jig: *std.Build.Dependency, options: NonZigOptions) *std.Build.Step.Run {
    return addNonZigStep(b, jig.artifact(non_zig_cli_name), options);
}

fn addNonZigStep(b: *std.Build, cli: *std.Build.Step.Compile, options: NonZigOptions) *std.Build.Step.Run {
    const run = b.addRunArtifact(cli);
    run.setCwd(b.path("."));
    // It reads the whole tree, which the build system does not track.
    run.has_side_effects = true;
    run.addArg("--summary");
    for (options.extensions) |extension| run.addArgs(&.{ "--ext", extension });
    for (options.excluded) |dir| run.addArgs(&.{ "--exclude", dir });
    if (options.allow_file) |path| run.addArgs(&.{ "--allow-file", path });
    if (options.allow_stale) run.addArg("--allow-stale");
    if (options.max_legacy_remove) |max| run.addArgs(&.{ "--max-legacy-remove", b.fmt("{d}", .{max}) });
    if (options.base_list) |path| run.addArgs(&.{ "--base-list", path });
    b.step(options.step_name, "Check that every file of another language is listed with a reason").dependOn(&run.step);
    return run;
}

const repo_check_cli_name = "repo-check";

pub const RepoCheckOptions = struct {
    step_name: []const u8 = "repo-check",
    /// Read contents from the index, as a commit takes them. By default they come
    /// from the working tree, so text that is staged but no longer there is not
    /// seen. For a step that a pre-commit hook runs.
    staged: bool = false,
    /// Ask for `LICENSE`, `SECURITY.md`, `.gitattributes` and hooks.
    oss: bool = true,
    /// Allow `docs/` and `.ouroboros/`.
    allow_docs: bool = false,
    /// Allow en and em dashes.
    allow_dashes: bool = false,
    /// Allow spaces and tabs at the end of a line.
    allow_trailing_whitespace: bool = false,
    /// Null takes the default of the program.
    max_readme_bytes: ?usize = null,
    max_agents_bytes: ?usize = null,
    skip_zig: bool = false,
    /// Also run `zig fmt --check`, with the compiler of this build.
    check_zig_fmt: bool = false,
    /// Path of a file with terms that no text file may contain, from the build
    /// root or absolute. The step fails when it is missing or has no terms.
    denylist: ?[]const u8 = null,
    /// Never print a term of `denylist`, nor a line that has one.
    value_blind: bool = true,
    /// Enforce earned-comments rule (`.all`, `.added`, or `.off`).
    earned_comments: enum { all, added, off } = .all,
};

/// Adds a `repo-check` step to a project that depends on jig. It checks the files
/// that git tracks by rules that hold for any language, as they are in the working
/// tree unless `options.staged` is set.
/// `jig` is `b.dependency("jig", .{})`.
pub fn addRepoCheck(b: *std.Build, jig: *std.Build.Dependency, options: RepoCheckOptions) *std.Build.Step.Run {
    return addRepoCheckStep(b, jig.artifact(repo_check_cli_name), options);
}

fn addRepoCheckStep(b: *std.Build, cli: *std.Build.Step.Compile, options: RepoCheckOptions) *std.Build.Step.Run {
    const run = b.addRunArtifact(cli);
    run.setCwd(b.path("."));
    // It reads the whole repo, which the build system does not track.
    run.has_side_effects = true;
    if (options.staged) run.addArg("--staged");
    if (!options.oss) run.addArg("--no-oss");
    if (options.allow_docs) run.addArg("--allow-docs");
    if (options.allow_dashes) run.addArg("--allow-dashes");
    if (options.allow_trailing_whitespace) run.addArg("--allow-trailing-whitespace");
    if (options.max_readme_bytes) |max| run.addArgs(&.{ "--max-readme-bytes", b.fmt("{d}", .{max}) });
    if (options.max_agents_bytes) |max| run.addArgs(&.{ "--max-agents-bytes", b.fmt("{d}", .{max}) });
    if (options.skip_zig) run.addArg("--skip-zig");
    if (options.check_zig_fmt) run.addArgs(&.{ "--check-zig-fmt", "--zig", b.graph.zig_exe });
    if (options.denylist) |path| {
        run.addArgs(&.{ "--denylist", path });
        if (options.value_blind) run.addArg("--value-blind");
    }
    switch (options.earned_comments) {
        .all => {},
        .added => run.addArg("--earned-comments-added"),
        .off => run.addArg("--allow-unearned-comments"),
    }
    b.step(options.step_name, "Check the tracked files by rules for any language").dependOn(&run.step);
    return run;
}

/// Tells `audit-map` what this build installs, and which steps it has.
fn addMapArgs(b: *std.Build, run: *std.Build.Step.Run) void {
    for (b.getInstallStep().dependencies.items) |step| {
        const install = step.cast(std.Build.Step.InstallArtifact) orelse continue;
        run.addArgs(&.{ "--cli", install.artifact.name });
    }
    for (b.top_level_steps.values()) |top| run.addArgs(&.{ "--step", top.step.name, top.description });
}

pub const LeakControlOptions = gate_steps.LeakOptions;

/// Adds a `leak-control` step to a project that depends on jig. It compiles
/// fixtures that must fail, and checks that each fails with the expected error.
/// `jig` is `b.dependency("jig", .{})`.
pub fn addLeakControl(b: *std.Build, jig: *std.Build.Dependency, options: LeakControlOptions) *std.Build.Step.Run {
    return gate_steps.addLeakControl(b, jig.artifact(gate_steps.cli_name), options);
}

pub const ReproCheckOptions = gate_steps.ReproOptions;

/// Adds a `repro-check` step to a project that depends on jig. It builds the
/// project twice from nothing, compares every output, and writes a receipt.
/// `jig` is `b.dependency("jig", .{})`.
pub fn addReproCheck(b: *std.Build, jig: *std.Build.Dependency, options: ReproCheckOptions) *std.Build.Step.Run {
    return gate_steps.addReproCheck(b, jig.artifact(gate_steps.cli_name), options);
}

/// Re-exported so dependents can call `@import("jig").fast_check` from
/// their own build script.
pub const fast_check = @import("src/fast_check.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const os = target.result.os.tag;
    // `ztest`, `zloop`, `zbox` and the full library tests need POSIX and do not
    // compile for Windows. The other tools do.
    const has_posix = os != .windows;

    const mod = b.addModule("jig", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const ztest = b.addExecutable(.{
        .name = "ztest",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ztest_main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    if (has_posix) b.installArtifact(ztest);

    const static_check = b.addExecutable(.{
        .name = "static-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/static_check_cli.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "jig", .module = mod }},
        }),
    });
    b.installArtifact(static_check);

    const run_static_check = b.addRunArtifact(static_check);
    run_static_check.setCwd(b.path("."));
    run_static_check.has_side_effects = true;
    // CLI entry points and OS-boundary wrappers legitimately perform direct I/O.
    run_static_check.addArgs(&.{
        "--exempt", "src/static_check_cli.zig",
        "--exempt", "src/gate/cli.zig",
        "--exempt", "src/gate/run.zig",
        "--exempt", "src/gate/rebuild.zig",
        // They reach for what a pure module must not have, and never run.
        "--exempt", "src/gate/fixtures",
        "--exempt", "src/non_zig/cli.zig",
        "--exempt", "src/non_zig/repo.zig",
        "--exempt", "src/repo_check/cli.zig",
        "--exempt", "src/repo_check/repo.zig",
        "--exempt", "src/env/cli.zig",
        "--exempt", "src/env/hydrate.zig",
        "--exempt", "src/env/unpack.zig",
        "--exempt", "src/effects/cli.zig",
        "--exempt", "src/placement/cli.zig",
        "--exempt", "src/placement/repo.zig",
        "--exempt", "src/affected_tests_cli.zig",
        "--exempt", "src/codemode/checks.zig",
        "--exempt", "src/codemode/cli.zig",
        "--exempt", "src/sandbox/cli.zig",
        "--exempt", "src/sandbox/runner.zig",
        "--exempt", "src/test_loop/cli.zig",
        "--exempt", "src/test_loop/compiled_mutants.zig",
        "--exempt", "src/test_loop/compiler.zig",
        "--exempt", "src/test_loop/diff_opt.zig",
        "--exempt", "src/test_loop/runner.zig",
        "--exempt", "src/test_loop/witness.zig",
        "--exempt", "src/zloop/cli.zig",
        "--exempt", "src/zloop/client.zig",
        "--exempt", "src/zloop/daemon.zig",
        "--exempt", "src/wrap/cli.zig",
        "--exempt", "src/wrap/e2e_test.zig",
        "--exempt", "src/wrap/locate.zig",
        "--exempt", "src/wrap/placement_check.zig",
        "--exempt", "src/wrap/run.zig",
        "--exempt", "src/wrap/signals.zig",
        "--exempt", "src/lane/batch.zig",
        "--exempt", "src/lane/cli.zig",
        "--exempt", "src/lane/driver.zig",
        "--exempt", "src/lane/git.zig",
        "--exempt", "src/lane/manage.zig",
        "--exempt", "src/lane/mock.zig",
        "--exempt", "src/lane/output.zig",
        "--exempt", "src/lane/place.zig",
        "--exempt", "src/lane/process.zig",
        "--exempt", "src/lane/receipt.zig",
        "--exempt", "src/lane/run.zig",
        "--exempt", "src/lane/shim.zig",
        "--exempt", "src/lane/stage.zig",
        "--exempt", "src/govern/child.zig",
        "--exempt", "src/govern/cli.zig",
        "--exempt", "src/govern/probe.zig",
        "--exempt", "src/govern/run.zig",
        "--exempt", "src/govern/store.zig",
        "--exempt", "src/lane/target.zig",
        "--exempt", "src/lane/terminal.zig",
        "--exempt", "src/lane/worker.zig",
    });
    // `jig wrap` takes the place of `zig`, so it has no options of its own. The file
    // of targets belongs to a user, and has an option as well.
    run_static_check.addArgs(&.{
        "--allow-env", "JIG_REAL_ZIG",
        "--allow-env", "JIG_TARGETS",
        "--allow-env", "JIG_WRAP_CHAIN",
        "--allow-env", "JIG_WRAP_CONFIG",
        "--allow-env", "JIG_WRAP_QUIET",
        // How `jig govern` finds the others, and tells its command what it got.
        "--allow-env", "JIG_GOVERN_DIR",
        "--allow-env", "JIG_GOVERN_GRANT",
        "--allow-env", "JIG_GOVERN_JOBS",
        "--allow-env", "JIG_GOVERN_MEMORY",
    });
    run_static_check.addPassthruArgs();

    const check_static_step = b.step("check-static", "Check Zig sources (-- [--format text|json] [paths...])");
    check_static_step.dependOn(&run_static_check.step);

    const zbox = b.addExecutable(.{
        .name = "zbox",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/sandbox/cli.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    if (has_posix) b.installArtifact(zbox);

    // Reads every source file of a repo, so it is always optimized.
    const placement = b.addExecutable(.{
        .name = "placement",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/placement/cli.zig"),
            .target = target,
            .optimize = .safe,
            .imports = &.{.{ .name = "jig", .module = mod }},
        }),
    });
    b.installArtifact(placement);

    // Runs on the build host, also when the project is built for another one.
    const non_zig = b.addExecutable(.{
        .name = non_zig_cli_name,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/non_zig/cli.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    b.installArtifact(non_zig);
    const run_non_zig = addNonZigStep(b, non_zig, .{});

    // Runs on the build host, and reads every tracked file, so it is always optimized.
    const repo_check = b.addExecutable(.{
        .name = repo_check_cli_name,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/repo_check_main.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    b.installArtifact(repo_check);
    const run_repo_check = addRepoCheckStep(b, repo_check, .{ .check_zig_fmt = true, .earned_comments = .added });

    // These run the built `repo-check` in git repos made for it.
    const repo_check_paths = b.addOptions();
    repo_check_paths.addOptionPath("repo_check", repo_check.getEmittedBin());
    repo_check_paths.addOption([]const u8, "zig", b.graph.zig_exe);
    const repo_check_e2e_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/repo_check/e2e_test.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    repo_check_e2e_tests.root_module.addOptions("paths", repo_check_paths);
    repo_check_e2e_tests.root_module.addImport("repo_check_main", repo_check.root_module);
    const run_repo_check_e2e_tests = b.addRunArtifact(repo_check_e2e_tests);
    run_repo_check_e2e_tests.setCwd(b.path("."));

    const audit_tool = b.addExecutable(.{
        .name = "audit-tool",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/audit.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const run_audit_map = b.addRunArtifact(audit_tool);
    run_audit_map.addArg("map");
    run_audit_map.setCwd(b.path("."));
    run_audit_map.has_side_effects = true;
    b.step("audit-map", "Print the public modules, programs and build steps of jig").dependOn(&run_audit_map.step);
    // Once all steps are there, however this function returns.
    defer addMapArgs(b, run_audit_map);

    const run_audit_boundaries = b.addRunArtifact(audit_tool);
    run_audit_boundaries.addArg("boundaries");
    run_audit_boundaries.setCwd(b.path("."));
    run_audit_boundaries.has_side_effects = true;
    b.step("audit-boundaries", "Check that the repo has what it needs, and no tool state").dependOn(&run_audit_boundaries.step);

    const repo_check_test_step = b.step("test-repo-check", "Run only the tests of `repo-check` and of the audit steps");
    repo_check_test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = repo_check.root_module,
        .filters = &.{"repo_check"},
    })).step);
    repo_check_test_step.dependOn(&run_repo_check_e2e_tests.step);
    repo_check_test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = audit_tool.root_module })).step);

    // Hashes and unpacks whole toolchains, so it is always optimized.
    const env = b.addExecutable(.{
        .name = "jig-env",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/env/cli.zig"),
            .target = target,
            .optimize = .safe,
        }),
    });
    b.installArtifact(env);

    // These run the built `jig-env` on a project with a local archive.
    const env_paths = b.addOptions();
    env_paths.addOptionPath("jig_env", env.getEmittedBin());
    const env_e2e_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/env/e2e_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    env_e2e_tests.root_module.addOptions("paths", env_paths);
    const run_env_e2e_tests = b.addRunArtifact(env_e2e_tests);
    run_env_e2e_tests.setCwd(b.path("."));
    const env_test_step = b.step("test-env", "Run only the tests of `jig-env`, without network");
    env_test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = env.root_module })).step);
    env_test_step.dependOn(&run_env_e2e_tests.step);

    // Without a compiler that emits effects, it runs `static-check` in its own process.
    const effects = b.addExecutable(.{
        .name = "jig-effects",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/effects/cli.zig"),
            .target = target,
            .optimize = .safe,
            .imports = &.{
                .{ .name = "jig", .module = mod },
                .{ .name = "static_check_cli", .module = static_check.root_module },
            },
        }),
    });
    b.installArtifact(effects);

    const effects_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/effects/root.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const effects_test_step = b.step("test-effects", "Run only the tests of `jig-effects`");
    effects_test_step.dependOn(&b.addRunArtifact(effects_tests).step);
    effects_test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = effects.root_module })).step);

    // Runs on the build host, and hashes every source file, so it is always
    // optimized.
    const cli = b.addExecutable(.{
        .name = affected_tests_cli_name,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/affected_tests_cli.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    b.installArtifact(cli);

    // Runs on the build host, and hashes the compiler and all outputs, so it is
    // always optimized.
    const gate_module = b.createModule(.{
        .root_source_file = b.path("src/gate/cli.zig"),
        .target = b.graph.host,
        .optimize = .safe,
    });
    gate_module.addAnonymousImport("compiler", .{ .root_source_file = b.path("src/test_loop/compiler.zig") });
    const gate = b.addExecutable(.{ .name = gate_steps.cli_name, .root_module = gate_module });
    b.installArtifact(gate);

    const gate_fixtures = "src/gate/fixtures/";
    const leak_control = gate_steps.addLeakControl(b, gate, .{ .boundaries = &.{ .{
        .name = "pure",
        .control = b.path(gate_fixtures ++ "control.zig"),
        .cases = &.{
            .{ .name = "file-system", .path = b.path(gate_fixtures ++ "file_system.zig"), .expect = "has no member named 'AT'" },
            .{ .name = "network", .path = b.path(gate_fixtures ++ "network.zig"), .expect = "has no member named 'getrandom'" },
            .{ .name = "socket", .path = b.path(gate_fixtures ++ "socket.zig"), .expect = "has no member named 'socket'" },
            .{ .name = "system-call", .path = b.path(gate_fixtures ++ "system_call.zig"), .expect = "has no member named 'syscall0'" },
            .{ .name = "environment", .path = b.path(gate_fixtures ++ "environment.zig"), .expect = "no field or member function named 'view'" },
            .{ .name = "withheld-import", .path = b.path(gate_fixtures ++ "withheld_import.zig"), .expect = "no module named 'host' available within module" },
        },
    }, .{
        .name = "layout",
        .imports = &.{.{ .name = "layout", .path = b.path("src/layout.zig") }},
        .control = b.path(gate_fixtures ++ "layout_control.zig"),
        .cases = &.{
            .{ .name = "cache-line", .path = b.path(gate_fixtures ++ "layout_cache_line.zig"), .expect = "is 65 bytes, which is 1 more than a cache line of 64 bytes" },
            .{ .name = "fits", .path = b.path(gate_fixtures ++ "layout_fits.zig"), .expect = "is 9 bytes, which is 1 more than the 8 that it may take" },
            .{ .name = "tight", .path = b.path(gate_fixtures ++ "layout_tight.zig"), .expect = "wastes 4 of its 12 bytes on padding" },
        },
    } } });

    // These run the built `gate` around the compiler of this build.
    const gate_paths = b.addOptions();
    gate_paths.addOptionPath("gate", gate.getEmittedBin());
    gate_paths.addOption([]const u8, "zig", b.graph.zig_exe);
    const gate_e2e_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/gate/e2e_test.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    gate_e2e_tests.root_module.addOptions("paths", gate_paths);
    const run_gate_e2e_tests = b.addRunArtifact(gate_e2e_tests);
    run_gate_e2e_tests.setCwd(b.path("."));
    const gate_cli_tests = b.addTest(.{ .root_module = gate_module });
    const gate_test_step = b.step("test-gate", "Run only the tests of `gate`, with real compiles");
    gate_test_step.dependOn(&b.addRunArtifact(gate_cli_tests).step);
    gate_test_step.dependOn(&run_gate_e2e_tests.step);
    gate_test_step.dependOn(&leak_control.step);

    const zloop = b.addExecutable(.{
        .name = "zloop",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zloop/cli.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    if (has_posix) b.installArtifact(zloop);

    // The script engine behind `jig exec` and `jig mcp`. Only they need it, so a
    // project that uses other parts of jig can do without the download.
    if (!(b.option(bool, "codemode", "Build `jig` and the module `codemode`, which need the package turret (default true)") orelse true)) return;
    const turret_package = b.lazyDependency("turret", .{ .target = target, .optimize = optimize }) orelse return;
    const turret = turret_package.module("turret");
    mod.addImport("turret", turret);

    // Runs around every compiler command, so it is always optimized.
    const jig = b.addExecutable(.{
        .name = "jig",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wrap/cli.zig"),
            .target = target,
            .optimize = .safe,
            .imports = &.{.{ .name = "jig", .module = mod }},
        }),
    });
    b.installArtifact(jig);

    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const static_check_cli_tests = b.addTest(.{
        .root_module = static_check.root_module,
    });
    const run_static_check_cli_tests = b.addRunArtifact(static_check_cli_tests);

    const placement_cli_tests = b.addTest(.{ .root_module = placement.root_module });
    const run_placement_cli_tests = b.addRunArtifact(placement_cli_tests);

    const non_zig_cli_tests = b.addTest(.{ .root_module = non_zig.root_module });
    const run_non_zig_cli_tests = b.addRunArtifact(non_zig_cli_tests);

    const jig_cli_tests = b.addTest(.{ .root_module = jig.root_module });
    const run_jig_cli_tests = b.addRunArtifact(jig_cli_tests);

    // These run the built `jig` around the compiler of this build.
    const wrap_paths = b.addOptions();
    wrap_paths.addOptionPath("jig", jig.getEmittedBin());
    wrap_paths.addOption([]const u8, "zig", b.graph.zig_exe);
    const wrap_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wrap/e2e_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    wrap_tests.root_module.addOptions("paths", wrap_paths);
    wrap_tests.root_module.addAnonymousImport("placement_fixture", .{ .root_source_file = b.path("src/placement/fixture.zon") });
    const run_wrap_tests = b.addRunArtifact(wrap_tests);
    run_wrap_tests.setCwd(b.path("."));

    const wrap_test_step = b.step("test-wrap", "Run only the tests of `jig wrap` around the real compiler");
    wrap_test_step.dependOn(&run_jig_cli_tests.step);
    wrap_test_step.dependOn(&run_wrap_tests.step);

    // These run the built `jig lane` around a program made for them.
    const lane_probe = b.addExecutable(.{
        .name = "lane-probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/lane/probe_fixture.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const lane_paths = b.addOptions();
    lane_paths.addOptionPath("jig", jig.getEmittedBin());
    lane_paths.addOptionPath("probe", lane_probe.getEmittedBin());
    lane_paths.addOption([]const u8, "zig", b.graph.zig_exe);
    const lane_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/lane/e2e_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "jig", .module = mod }},
        }),
    });
    lane_tests.root_module.addOptions("paths", lane_paths);
    const run_lane_tests = b.addRunArtifact(lane_tests);
    run_lane_tests.setCwd(b.path("."));
    // They make directories next to the checkout, which are gone at the end.
    run_lane_tests.has_side_effects = true;
    const lane_test_step = b.step("test-lane", "Run only the tests of `jig lane` in real git repositories");
    lane_test_step.dependOn(&run_lane_tests.step);

    // These run `jig govern` in many processes at once. Most go through a program
    // that is the same command line with a made-up amount of memory.
    const govern_probe = b.addExecutable(.{
        .name = "govern-probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/govern/probe_fixture.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "jig", .module = mod }},
        }),
    });
    const govern_paths = b.addOptions();
    govern_paths.addOptionPath("jig", jig.getEmittedBin());
    govern_paths.addOptionPath("probe", govern_probe.getEmittedBin());
    const govern_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/govern/e2e_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    govern_tests.root_module.addOptions("paths", govern_paths);
    const run_govern_tests = b.addRunArtifact(govern_tests);
    run_govern_tests.setCwd(b.path("."));
    // They are about timing, so a result of yesterday says little.
    run_govern_tests.has_side_effects = true;
    const govern_test_step = b.step("test-govern", "Run only the tests of `jig govern` in several processes");
    govern_test_step.dependOn(&run_govern_tests.step);

    // These run the built `jig` and `affected-tests` on small projects.
    const codemode_paths = b.addOptions();
    codemode_paths.addOptionPath("jig", jig.getEmittedBin());
    codemode_paths.addOptionPath("affected_tests", cli.getEmittedBin());
    codemode_paths.addOption([]const u8, "zig", b.graph.zig_exe);
    const codemode_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/codemode/e2e_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    codemode_tests.root_module.addOptions("paths", codemode_paths);
    const run_codemode_tests = b.addRunArtifact(codemode_tests);
    run_codemode_tests.setCwd(b.path("."));

    const codemode_eval = b.addExecutable(.{
        .name = "codemode-eval",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/codemode_eval/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "jig", .module = mod }},
        }),
    });
    const run_codemode_eval = b.addRunArtifact(codemode_eval);
    run_codemode_eval.setCwd(b.path("."));
    run_codemode_eval.has_side_effects = true;
    b.step("eval-codemode", "Measure what one script saves over single calls").dependOn(&run_codemode_eval.step);

    const codemode_test_step = b.step("test-codemode", "Run only the tests of `jig exec` and `jig mcp` as programs");
    codemode_test_step.dependOn(&run_codemode_tests.step);
    codemode_test_step.dependOn(&run_codemode_eval.step);

    const prove_hints = b.addRunArtifact(jig);
    prove_hints.addArgs(&.{ "wrap", "--prove" });
    prove_hints.setEnvironmentVariable("JIG_REAL_ZIG", b.graph.zig_exe);
    prove_hints.setCwd(b.path("."));
    prove_hints.has_side_effects = true;
    const prove_hints_step = b.step("prove-hints", "Prove every built-in hint of `jig wrap` with the compiler");
    prove_hints_step.dependOn(&prove_hints.step);

    // Most of these tests hash the compiler, so they are always optimized too.
    const cli_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/affected_tests_cli.zig"),
            .target = target,
            .optimize = .safe,
        }),
    });
    const run_cli_tests = b.addRunArtifact(cli_tests);

    const diff_opt_test_step = b.step("test-diff-opt", "Run the built `ztest diff-opt` on tests that agree and that diverge");
    const test_loop = "src/test_loop/";
    if (has_posix) for ([_]struct { []const []const u8, u8, []const u8 }{
        .{ &.{ "test", test_loop ++ "agree_fixture.zig" }, 0, "no mode diverges" },
        .{ &.{ "test", test_loop ++ "diverge_fixture.zig" }, 1, "DIVERGED ReleaseFast: stderr line" },
        .{ &.{ "build", "--build-file", test_loop ++ "diff_opt_project/build.zig", "test" }, 0, "no mode diverges" },
    }) |case| {
        const run = b.addRunArtifact(ztest);
        run.setCwd(b.path("."));
        run.has_side_effects = true;
        run.addArgs(&.{ "diff-opt", "--" });
        run.addFileArg(.zig_exe);
        run.addArgs(case[0]);
        run.expectExitCode(case[1]);
        run.expectStdOutMatch(case[2]);
        diff_opt_test_step.dependOn(&run.step);
    };

    const test_step = b.step("test", "Run jig unit tests");
    test_step.dependOn(diff_opt_test_step);
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_static_check_cli_tests.step);
    test_step.dependOn(&run_placement_cli_tests.step);
    test_step.dependOn(&run_cli_tests.step);
    test_step.dependOn(&run_non_zig_cli_tests.step);
    test_step.dependOn(&run_non_zig.step);
    test_step.dependOn(wrap_test_step);
    test_step.dependOn(lane_test_step);
    test_step.dependOn(govern_test_step);
    test_step.dependOn(codemode_test_step);
    test_step.dependOn(gate_test_step);
    test_step.dependOn(repo_check_test_step);
    test_step.dependOn(env_test_step);
    test_step.dependOn(effects_test_step);

    // The example is a package of its own, as a project with a contract would be.
    const prove_placement = std.Build.Step.Run.create(b, "prove the example contract");
    prove_placement.addFileArg(.zig_exe);
    prove_placement.addArgs(&.{ "build", "prove" });
    prove_placement.setCwd(b.path("tools/placement_proof"));
    prove_placement.has_side_effects = true;

    const prove_placement_step = b.step("prove-placement", "Prove the example placement contract, and hold jig to it");
    prove_placement_step.dependOn(&prove_placement.step);
    // The same through the command line, which reads the contract at run time.
    const example = "tools/placement_proof/";
    for ([_][]const []const u8{
        &.{"prove"},
        &.{ "render", "--check", example ++ "AGENTS.example.md" },
        &.{ "check", "." },
    }) |args| {
        const run = b.addRunArtifact(placement);
        run.addArgs(&.{ "--config", example ++ "placement.zon" });
        run.addArgs(args);
        run.setCwd(b.path("."));
        run.has_side_effects = true;
        prove_placement_step.dependOn(&run.step);
    }

    // Compile the library in a plain `zig build` too, without running tests.
    if (has_posix) b.getInstallStep().dependOn(&mod_tests.step);

    _ = fast_check.addCheckStep(b, .{
        .roots = &.{.{ .name = "jig-check", .root_module = mod }},
    });

    // `zloop` writes `.loop/runner.zig` before it requests this step; kept
    // separate from `check` so standalone `zig build check` needs no runner file.
    const zloop_check = b.addTest(.{
        .root_module = mod,
        .test_runner = .{ .path = b.path(".loop/runner.zig"), .mode = .simple },
    });
    const zloop_check_step = b.step("check-zloop", "Compile the unit tests for `zloop check --step check-zloop`");
    zloop_check_step.dependOn(&zloop_check.step);

    b.step("test-root", "Run only the tests of the library").dependOn(&run_mod_tests.step);
    b.step("test-affected-tests-cli", "Run only the tests of `affected-tests`").dependOn(&run_cli_tests.step);

    // The CLI is a second root file, which default discovery does not find.
    const affected_options: TestAffectedOptions = .{
        .optimize = optimize,
        // Only the build script knows where `turret` is.
        .exec = "{zig} build test-{name} -Doptimize={optimize}",
        .leaf_externals = &.{"turret"},
        // Each step runs the tests of one module, whose root file is the entry.
        .granularity = .declaration,
        .targets = &.{
            .{ .name = "root", .path = "src/root.zig" },
            .{ .name = "affected-tests-cli", .path = "src/affected_tests_cli.zig" },
        },
    };
    _ = affected_tests.addTestAffectedStep(b, cli, affected_options);

    // Fails when `test-affected` no longer covers both suites.
    const check_targets = affected_tests.addTestAffectedRun(b, cli, affected_options);
    check_targets.addArg("--dry-run");
    check_targets.expectStdOutMatch(" root ");
    check_targets.expectStdOutMatch(" affected-tests-cli ");
    test_step.dependOn(&check_targets.step);

    // On Linux, `test` runs these with the rest of the library.
    const portable_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/portable_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "turret", .module = turret }},
        }),
    });
    const run_portable_tests = b.addRunArtifact(portable_tests);

    const portable_test_step = b.step("test-portable", "Run the unit tests that do not need Linux");
    portable_test_step.dependOn(&run_static_check_cli_tests.step);
    portable_test_step.dependOn(&run_placement_cli_tests.step);
    portable_test_step.dependOn(&run_cli_tests.step);
    portable_test_step.dependOn(&run_jig_cli_tests.step);
    portable_test_step.dependOn(&run_non_zig_cli_tests.step);
    portable_test_step.dependOn(lane_test_step);
    portable_test_step.dependOn(govern_test_step);
    portable_test_step.dependOn(&run_portable_tests.step);
    portable_test_step.dependOn(codemode_test_step);
    portable_test_step.dependOn(gate_test_step);
    portable_test_step.dependOn(repo_check_test_step);
    portable_test_step.dependOn(env_test_step);
    portable_test_step.dependOn(effects_test_step);

    // A package of its own, which uses jig the way a dependent project does.
    const consumer_smoke = std.Build.Step.Run.create(b, "build the example consumer");
    consumer_smoke.addFileArg(.zig_exe);
    consumer_smoke.addArgs(&.{ "build", "check", "test-affected", "--", "--all" });
    consumer_smoke.setCwd(b.path("examples/consumer_smoke"));
    consumer_smoke.has_side_effects = true;
    const consumer_smoke_step = b.step("test-consumer", "Build the example project that depends on jig");
    consumer_smoke_step.dependOn(&consumer_smoke.step);

    const audit_step = b.step("audit", "Run every check of jig that this platform supports");
    audit_step.dependOn(check_static_step);
    audit_step.dependOn(&run_non_zig.step);
    audit_step.dependOn(&run_repo_check.step);
    audit_step.dependOn(&run_audit_boundaries.step);
    audit_step.dependOn(prove_hints_step);
    audit_step.dependOn(&leak_control.step);
    audit_step.dependOn(prove_placement_step);
    audit_step.dependOn(consumer_smoke_step);
    if (os == .linux) {
        audit_step.dependOn(test_step);
        audit_step.dependOn(wrap_test_step);
    } else {
        audit_step.dependOn(portable_test_step);
    }
}
