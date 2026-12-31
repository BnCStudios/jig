//! effects: holds what each function can do to a lockfile, and prints other facts, if the
//! compiler can tell.
//!
//! The compiler finds the effects. Nothing here analyzes code.

/// Facts of the compiler as text or JSON.
pub const facts = @import("facts.zig");
/// The lockfile: its format, its canonical text, and what differs between two.
pub const lockfile = @import("lockfile.zig");
/// Whether a compiler can emit effects, mutants and facts.
pub const probe = @import("probe.zig");
/// Bounds ZON before the standard library parses it.
pub const zon = @import("zon.zig");

test {
    _ = facts;
    _ = lockfile;
    _ = probe;
    _ = zon;
}
