//! Root of the tests of `fleet`, `edit` and `codemode`. Unlike the tests of the whole
//! library, they also run where there is no POSIX.

test {
    _ = @import("fleet/root.zig");
    _ = @import("edit/root.zig");
    _ = @import("codemode/root.zig");
}
