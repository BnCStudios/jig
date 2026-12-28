//! Root of the tests of `lane`, `edit`, `codemode` and `govern`. Unlike the tests of
//! the whole library, they also run where there is no POSIX.

test {
    _ = @import("lane/root.zig");
    _ = @import("edit/root.zig");
    _ = @import("codemode/root.zig");
    _ = @import("govern/root.zig");
}
