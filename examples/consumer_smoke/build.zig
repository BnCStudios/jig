//! A small project that depends on jig through its public build API.
//! Run it from the root of jig with `zig build test-consumer`.

const std = @import("std");
const jig = @import("jig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("consumer_smoke", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Without `codemode`, jig needs no package of its own.
    const tools = b.dependency("jig", .{ .codemode = false });
    if (tools.module("jig").import_table.contains("turret")) @panic("jig uses turret without codemode");

    // `zig build test-affected` finds `src/root.zig` by itself.
    _ = jig.addTestAffected(b, tools, .{ .optimize = optimize });

    // The rules are a library too.
    const rules = b.createModule(.{
        .root_source_file = b.path("src/rules.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "jig", .module = tools.module("jig") }},
    });

    // `zig build check` type-checks without emitting a binary.
    _ = jig.fast_check.addCheckStep(b, .{
        .roots = &.{
            .{ .name = "consumer-check", .root_module = mod },
            .{ .name = "consumer-rules", .root_module = rules },
        },
    });
}
