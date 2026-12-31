//! lane: runs one command in a local or remote workspace and writes a receipt.
//!
//! Layout under `<root>/<name>/`: `work`, `tmp`, `bin`, `hits`, `receipt.json`,
//! and `<root>/.keys/<name>.json` for staged files.
//!
//! Local and SSH execution are not sandboxes; external drivers speak `JIG1`
//! (`proto.zig`) and advertise what they enforce. See `jig lane --help`.

pub const batch = @import("batch.zig");
pub const cli = @import("cli.zig");
pub const config = @import("config.zig");
pub const contract = @import("contract.zig");
pub const driver = @import("driver.zig");
pub const git = @import("git.zig");
pub const hint_cache = @import("hint_cache.zig");
pub const manage = @import("manage.zig");
pub const output = @import("output.zig");
pub const place = @import("place.zig");
pub const process = @import("process.zig");
pub const proto = @import("proto.zig");
pub const receipt = @import("receipt.zig");
pub const run = @import("run.zig");
pub const shim = @import("shim.zig");
pub const stage = @import("stage.zig");
pub const target = @import("target.zig");
pub const terminal = @import("terminal.zig");
pub const worker = @import("worker.zig");

test {
    _ = batch;
    _ = cli;
    _ = config;
    _ = contract;
    _ = driver;
    _ = git;
    _ = hint_cache;
    _ = manage;
    _ = output;
    _ = place;
    _ = process;
    _ = proto;
    _ = receipt;
    _ = run;
    _ = shim;
    _ = stage;
    _ = target;
    _ = terminal;
    _ = worker;
}
