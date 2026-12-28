//! govern: several builds on one host share one number of jobs and one amount of
//! memory, and wait for each other instead of running out of either.
//!
//! There is no server. Every `jig govern` takes a seat, which is a lock file in a
//! directory that all of them know:
//!
//!     <dir>/govern.zon       the limits, written by the user
//!     <dir>/admission.lock   held for a moment by whoever looks or changes
//!     <dir>/seat-000.lock    held for as long as its owner waits or runs
//!     <dir>/seat-000.json    what the owner of that lock said about itself
//!
//! The lock is the truth and the text next to it is a remark: it counts only while
//! the lock is held. The kernel drops a lock when its process ends in any way, so
//! nothing can be left behind that holds up the next one, and lock files are never
//! deleted, because a second file of that name could be locked a second time.
//!
//! `policy` decides who may start and reads no clock, file or meter. `store` is the
//! directory, `probe` measures memory, `child` runs the command, `run` puts them
//! together, and `cli` is the command line.
//!
//! What it does not do: it does not hold a command to its grant. A build that was
//! granted two jobs and starts twelve threads gets them.

pub const child = @import("child.zig");
pub const cli = @import("cli.zig");
pub const policy = @import("policy.zig");
pub const probe = @import("probe.zig");
pub const run = @import("run.zig");
pub const store = @import("store.zig");

test {
    _ = child;
    _ = cli;
    _ = policy;
    _ = probe;
    _ = run;
    _ = store;
}
