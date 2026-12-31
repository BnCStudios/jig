//! Root of the program `repo-check`. It is here, and not next to the command line,
//! because a module cannot import files from above its root.

pub const main = @import("repo_check/cli.zig").main;
pub const repo_check = @import("repo_check/root.zig");

test {
    _ = @import("repo_check/cli.zig");
    _ = repo_check;
}
