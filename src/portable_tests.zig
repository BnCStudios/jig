//! Root of the tests of `fixit`, `layout`, `lane`, `edit`, `codemode`, `govern` and
//! the verdict key.
//! Unlike the tests of the whole library, they also run where there is no POSIX.

test {
    _ = @import("fixit.zig");
    _ = @import("layout.zig");
    _ = @import("lane/root.zig");
    _ = @import("edit/root.zig");
    _ = @import("codemode/root.zig");
    _ = @import("govern/root.zig");
    _ = @import("test_loop/near_names.zig");
    _ = @import("test_loop/verdict_key.zig");
}
