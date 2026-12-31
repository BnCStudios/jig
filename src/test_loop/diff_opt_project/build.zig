//! A project of one test, which `ztest diff-opt` runs through `zig build`.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("../agree_fixture.zig"),
        .target = b.graph.host,
        .optimize = b.standardOptimizeOption(.{}),
    }) });
    b.step("test", "Run the test").dependOn(&b.addRunArtifact(tests).step);
}
