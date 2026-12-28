//! Build script helpers for the program `gate`. See `root.zig` for what the gates
//! prove, and `leak.zig` and `repro.zig` for what they do not.

const std = @import("std");
const LazyPath = std.Build.LazyPath;
const leak = @import("leak.zig");
const repro = @import("repro.zig");

pub const cli_name = "gate";

pub const LeakOptions = struct {
    step_name: []const u8 = "leak-control",
    boundaries: []const Boundary,
    /// For each file that is compiled.
    timeout_seconds: ?u32 = null,

    /// See `leak.Boundary`.
    pub const Boundary = struct {
        name: []const u8,
        /// `native` is the machine that runs the check.
        target: []const u8 = leak.pure_target,
        /// Each can import `std` alone.
        imports: []const Import = &.{},
        control: LazyPath,
        cases: []const Case,
    };
    pub const Import = struct { name: []const u8, path: LazyPath };
    pub const Case = struct { name: []const u8, path: LazyPath, expect: []const u8 };
};

/// `cli` is the program `gate`.
pub fn addLeakControl(b: *std.Build, cli: *std.Build.Step.Compile, options: LeakOptions) *std.Build.Step.Run {
    const run = start(b, cli, "leak-control", options.timeout_seconds);
    for (options.boundaries) |boundary| {
        run.addArgs(&.{ "--boundary", boundary.name, "--target", boundary.target });
        for (boundary.imports) |import| {
            run.addArgs(&.{ "--import", import.name });
            run.addFileArg(import.path);
        }
        run.addArg("--control");
        run.addFileArg(boundary.control);
        for (boundary.cases) |case| {
            run.addArgs(&.{ "--case", case.name });
            run.addFileArg(case.path);
            run.addArg(case.expect);
        }
    }
    b.step(options.step_name, "Check that code which must not compile fails for the right reason").dependOn(&run.step);
    return run;
}

pub const ReproOptions = struct {
    step_name: []const u8 = "repro-check",
    /// Path from the build root. Deleted at the start, and written after a pass.
    receipt: []const u8 = "zig-out/repro-receipt.json",
    /// Path from the build root of the package to build. Its step must not depend
    /// on this check, or the builds would start each other.
    project: []const u8 = ".",
    /// Passed on as `-Dtarget` and `-Doptimize`. Null for a package without them.
    target: ?[]const u8 = null,
    optimize: ?[]const u8 = null,
    /// Steps and options for `zig build`. Without a step, it is `install`.
    args: []const []const u8 = &.{},
    paths: repro.Paths = .same,
    global_cache: repro.GlobalCache = .shared,
    /// For each of the two builds.
    timeout_seconds: ?u32 = null,
};

/// `cli` is the program `gate`.
pub fn addReproCheck(b: *std.Build, cli: *std.Build.Step.Compile, options: ReproOptions) *std.Build.Step.Run {
    const run = start(b, cli, "repro-check", options.timeout_seconds);
    run.addArgs(&.{
        "--receipt",      options.receipt,
        "--project",      options.project,
        "--paths",        @tagName(options.paths),
        "--global-cache", @tagName(options.global_cache),
    });
    if (options.target) |target| run.addArgs(&.{ "--target", target });
    if (options.optimize) |optimize| run.addArgs(&.{ "--optimize", optimize });
    if (options.args.len > 0) {
        run.addArg("--");
        run.addArgs(options.args);
    }
    b.step(options.step_name, "Check that two clean builds give the same bytes").dependOn(&run.step);
    return run;
}

fn start(b: *std.Build, cli: *std.Build.Step.Compile, command: []const u8, timeout_seconds: ?u32) *std.Build.Step.Run {
    const run = b.addRunArtifact(cli);
    run.setCwd(b.path("."));
    // The build system does not know which files the compiler reads.
    run.has_side_effects = true;
    run.addArgs(&.{ command, "--zig" });
    run.addFileArg(.zig_exe);
    if (timeout_seconds) |seconds| run.addArgs(&.{ "--timeout", b.fmt("{d}", .{seconds}) });
    return run;
}
