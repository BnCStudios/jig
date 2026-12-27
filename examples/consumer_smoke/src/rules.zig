const std = @import("std");
const jig = @import("jig");

test "a file is searched for a standard library path" {
    var matches: std.ArrayList(jig.static_check.StdPathMatch) = .empty;
    defer matches.deinit(std.testing.allocator);
    const text = "const Client = @import(\"std\").http.Client;";
    try std.testing.expectEqual(null, try jig.static_check.findStdPaths(std.testing.allocator, text, &.{"std.http.Client"}, &matches));
    try std.testing.expectEqual(1, matches.items.len);
}

test "a file name says whether placement reads the file" {
    try std.testing.expect(jig.placement.scan.needsText("src/a.zig"));
}
