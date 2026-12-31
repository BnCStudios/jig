//! Root of the program `ztest`. It is here, and not next to the command line, because
//! a module cannot import files from above its root, such as the compiler probe.

pub const main = @import("test_loop/cli.zig").main;
