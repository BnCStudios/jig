//! effects: holds what each function can do to a lockfile, if the compiler can tell.
//!
//! The compiler finds the effects. Nothing here analyzes code.

/// The lockfile: its format, its canonical text, and what differs between two.
pub const lockfile = @import("lockfile.zig");
/// Whether a compiler can emit effects.
pub const probe = @import("probe.zig");

test {
    _ = lockfile;
    _ = probe;
}
