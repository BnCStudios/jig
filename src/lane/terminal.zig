//! Lends the terminal of this process to a command that leads a process group of its
//! own. The system stops such a command when it reads from the terminal, and only then
//! does it get it: until that, the terminal can be in use by others, such as the pager
//! that shows the output.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;

const has_terminals = builtin.os.tag == .linux or builtin.os.tag.isDarwin();
/// How often a lane in the background looks whether it got the terminal.
const POLL_MS = 50;

pub const Terminal = struct {
    /// The process group of this process.
    own: posix.pid_t,
    /// Whether the command has the terminal, or had it when it ended. A key such as
    /// Ctrl-C reaches the command alone then.
    is_lent: bool = false,
    /// What `SIGTTOU` did before.
    old: posix.Sigaction = undefined,

    /// Null when stdin is not the terminal of this session.
    pub fn find(io: Io) ?Terminal {
        if (!has_terminals) return null;
        if (!(Io.File.stdin().isTty(io) catch false)) return null;
        _ = system.owner() orelse return null;
        return .{ .own = system.groupOf(0) };
    }

    /// Call this when `signal` has stopped the command that leads `group`.
    pub fn onStop(self: *Terminal, io: Io, group: posix.pid_t, signal: posix.SIG) Io.Cancelable!void {
        if (!has_terminals) return;
        const is_asking = signal == .TTIN or signal == .TTOU;
        if (self.is_lent) {
            self.takeBack();
            // Such as Ctrl-Z. The shell sees this process stop, and continues it later.
            if (!is_asking) posix.raise(.TSTP) catch {};
        } else if (!is_asking) return;
        while (system.owner() != self.own) {
            // It goes on in the background, until it asks for the terminal.
            if (!is_asking) break;
            // The command of a lane in the background waits like any other.
            posix.raise(signal) catch {};
            try io.sleep(.fromMilliseconds(POLL_MS), .awake);
        } else self.lend(group);
        posix.kill(-group, .CONT) catch {};
    }

    /// Whether the command that had the terminal at the end was ended by a key.
    pub fn isInterrupt(self: *const Terminal, signal: posix.SIG) bool {
        if (!has_terminals) return false;
        return self.is_lent and (signal == .INT or signal == .QUIT);
    }

    fn lend(self: *Terminal, group: posix.pid_t) void {
        // Otherwise it would stop this process to take the terminal back, or to write
        // to it.
        posix.sigaction(.TTOU, &.{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 }, &self.old);
        self.is_lent = true;
        system.setOwner(group);
    }

    fn takeBack(self: *Terminal) void {
        self.restore();
        self.is_lent = false;
    }

    /// Takes the terminal back from the command, and from what it handed it on to.
    pub fn restore(self: *const Terminal) void {
        if (!has_terminals or !self.is_lent) return;
        defer posix.sigaction(.TTOU, &self.old, null);
        const owner = system.owner() orelse return;
        // The shell has it when this process went to the background in between.
        if (owner == system.groupOf(system.parent())) return;
        system.setOwner(self.own);
    }
};

const stdin = posix.STDIN_FILENO;

const system = if (builtin.os.tag == .linux) struct {
    const linux = std.os.linux;

    fn owner() ?posix.pid_t {
        var group: posix.pid_t = undefined;
        return if (linux.errno(linux.tcgetpgrp(stdin, &group)) == .SUCCESS) group else null;
    }

    fn setOwner(group: posix.pid_t) void {
        _ = linux.tcsetpgrp(stdin, &group);
    }

    fn groupOf(id: posix.pid_t) posix.pid_t {
        return @bitCast(@as(u32, @truncate(linux.getpgid(id))));
    }

    fn parent() posix.pid_t {
        return linux.getppid();
    }
} else struct {
    extern "c" fn tcgetpgrp(file: c_int) posix.pid_t;
    extern "c" fn tcsetpgrp(file: c_int, group: posix.pid_t) c_int;
    extern "c" fn getpgid(id: posix.pid_t) posix.pid_t;
    extern "c" fn getppid() posix.pid_t;

    fn owner() ?posix.pid_t {
        const group = tcgetpgrp(stdin);
        return if (group < 0) null else group;
    }

    fn setOwner(group: posix.pid_t) void {
        _ = tcsetpgrp(stdin, group);
    }

    fn groupOf(id: posix.pid_t) posix.pid_t {
        return getpgid(id);
    }

    fn parent() posix.pid_t {
        return getppid();
    }
};
