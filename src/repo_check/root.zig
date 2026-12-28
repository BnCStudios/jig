//! repo_check: the rules that hold for a git repo in any language.
//!
//! Only tracked files count, and nothing but `git` is needed. The rules about Zig
//! start by themselves when there is a `build.zig`. Terms that must not be
//! published come from a file outside the repo, and can be kept out of the output.

pub const check = @import("check.zig");
pub const repo = @import("repo.zig");

test {
    _ = check;
    _ = repo;
}
