//! Gates that check a claim about a build with the real compiler.
//!
//! - `leak`: a module that must not reach an operating system really cannot.
//!   Negative fixtures have to fail with the error they name, and a control has
//!   to compile under the same settings.
//! - `repro`: two clean builds of a project give the same bytes, and a receipt
//!   says which.
//!
//! These files hold no I/O. `run.zig` and `rebuild.zig` start the compiler, and
//! `cli.zig` is the program `gate`. Build scripts use `steps.zig`.

pub const leak = @import("leak.zig");
pub const reply = @import("reply.zig");
pub const repro = @import("repro.zig");
pub const run = @import("run.zig");
pub const rebuild = @import("rebuild.zig");

test {
    _ = leak;
    _ = reply;
    _ = repro;
    _ = run;
    _ = rebuild;
}
