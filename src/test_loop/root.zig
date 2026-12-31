//! Cached test commands, single-test execution, compact failure records, and changed-line mutation
//! checking for fast edit-and-verify loops.

pub const cache = @import("cache.zig");
pub const compiled_mutants = @import("compiled_mutants.zig");
pub const compiler = @import("compiler.zig");
pub const diff_opt = @import("diff_opt.zig");
pub const failure_record = @import("failure_record.zig");
pub const filter_evidence = @import("filter_evidence.zig");
pub const framed = @import("framed.zig");
pub const near_names = @import("near_names.zig");
pub const runner = @import("runner.zig");
/// The key under which the verdict of a check can be used again.
pub const verdict_key = @import("verdict_key.zig");
pub const witness = @import("witness.zig");
pub const cli = @import("cli.zig");

test {
    _ = cache;
    _ = compiled_mutants;
    _ = compiler;
    _ = diff_opt;
    _ = failure_record;
    _ = filter_evidence;
    _ = framed;
    _ = near_names;
    _ = runner;
    _ = verdict_key;
    _ = witness;
    _ = cli;
}
