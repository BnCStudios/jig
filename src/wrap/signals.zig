//! Makes a wrapper invisible to signals: what is sent to it reaches the command
//! it runs, and it ends the way that command ended.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

const has_signals = builtin.os.tag != .windows and builtin.os.tag != .wasi;
/// They ask a command to end.
const ending = [_]posix.SIG{ .HUP, .INT, .QUIT, .TERM };
/// Ctrl-Z, and going on after it.
const pausing = [_]posix.SIG{ .TSTP, .CONT };

/// Where this process is, seen from the terminal.
pub const Place = enum(u8) {
    /// In one process group with the command, which gets the keys itself.
    beside,
    /// In the group that gets the keys, while the command is in another one. It has
    /// to pass them on, and it stops and goes on together with the command.
    front,
    /// Between such a process and the command, in a group of its own.
    between,
};

var place: std.atomic.Value(Place) = .init(.beside);
/// The running command, minus the number of its process group, 0, or `nobody`.
var target: std.atomic.Value(i32) = .init(0);
/// A signal that came before the command was running, or 0.
var early: std.atomic.Value(u32) = .init(0);
/// Whether one of `ending` was caught.
var is_ending: std.atomic.Value(bool) = .init(false);
/// Whether there was any signal, whoever it was for.
var seen: std.atomic.Value(bool) = .init(false);
/// In place of a command: signals are only written down, for `noted`.
const nobody: i32 = std.math.maxInt(i32);

/// Call this before the command is started.
pub fn catchAll() void {
    catchFrom(.beside);
}

/// The same for a process that is somewhere else than its command.
pub fn catchFrom(own_place: Place) void {
    if (!has_signals) return;
    place.store(own_place, .release);
    install(&ending);
    if (own_place != .beside) install(&pausing);
}

fn install(caught: []const posix.SIG) void {
    const action: posix.Sigaction = .{
        .handler = .{ .sigaction = handle },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.SIGINFO | posix.SA.RESTART,
    };
    for (caught) |signal| {
        var old: posix.Sigaction = undefined;
        posix.sigaction(signal, null, &old);
        // `nohup` ignores a signal, and the command inherits that.
        if (old.handler.handler == posix.SIG.IGN) continue;
        posix.sigaction(signal, &action, null);
    }
}

fn handle(signal: posix.SIG, info: *const posix.siginfo_t, _: ?*anyopaque) callconv(.c) void {
    const own_place = place.load(.acquire);
    const to = target.load(.acquire);
    if (signal != .CONT and signal != .TSTP) {
        seen.store(true, .release);
        is_ending.store(true, .release);
    }
    // A key such as Ctrl-C goes to the whole process group, so the command has
    // got it already. A second one can mean "stop at once".
    if (info.code > 0 and own_place == .beside and to != nobody) return;
    if (to != 0 and to != nobody) posix.kill(to, signal) catch {};
    switch (signal) {
        .CONT => {},
        .TSTP => if (own_place == .front and to != nobody) stopHere(),
        else => {
            if (to == 0) early.store(@backingInt(signal), .release);
        },
    }
}

/// Does what Ctrl-Z does to a program that does not catch it, so that a shell takes the
/// terminal back. Returns when it goes on.
fn stopHere() void {
    var caught: posix.Sigaction = undefined;
    posix.sigaction(.TSTP, &.{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = 0,
    }, &caught);
    posix.raise(.TSTP) catch {};
    // It is blocked while it is handled, and takes effect here.
    var set = posix.sigemptyset();
    posix.sigaddset(&set, .TSTP);
    var blocked: posix.sigset_t = undefined;
    posix.sigprocmask(posix.SIG.UNBLOCK, &set, &blocked);
    posix.sigprocmask(posix.SIG.SETMASK, &blocked, null);
    posix.sigaction(.TSTP, &caught, null);
    // Without a shell that could let it go on, the system did not stop it at all, and
    // then there is no SIGCONT to pass on either.
    const to = target.load(.acquire);
    if (to != 0 and to != nobody) posix.kill(to, .CONT) catch {};
}

/// Keeps signals from ending this process, for one that looks at `noted` instead.
pub fn note() void {
    if (!has_signals) return;
    target.store(nobody, .release);
    catchAll();
}

/// Whether there was a signal since `note` or `catchAll`.
pub fn noted() bool {
    return seen.load(.acquire);
}

/// Forwards signals to `child` from now on.
pub fn follow(child: *const std.process.Child) void {
    if (!has_signals) return;
    followId(child.id orelse return);
}

/// The same for all processes in the group of `child`, which it must lead.
pub fn followGroup(child: *const std.process.Child) void {
    if (!has_signals) return;
    followId(-(child.id orelse return));
}

fn followId(id: i32) void {
    target.store(id, .release);
    const signal = early.swap(0, .acq_rel);
    if (signal != 0) posix.kill(id, @fromBackingInt(@intCast(signal))) catch {};
}

/// Whether this process was asked to end, and has passed that on.
pub fn isEnding() bool {
    return is_ending.load(.acquire);
}

/// Call this once the command has ended, because its number can be used again.
pub fn unfollow() void {
    target.store(0, .release);
}

/// Ends this process by the signal that ended the command, so that a shell sees
/// no difference. Returns the exit code to use where that is not possible.
pub fn endBy(signal: posix.SIG) u8 {
    if (has_signals) {
        // The core of the command is the one worth keeping.
        posix.setrlimit(.CORE, .{ .cur = 0, .max = 0 }) catch {};
        posix.sigaction(signal, &.{
            .handler = .{ .handler = posix.SIG.DFL },
            .mask = posix.sigemptyset(),
            .flags = 0,
        }, null);
        posix.raise(signal) catch {};
    }
    return @truncate(128 +% @as(u32, @backingInt(signal)));
}
