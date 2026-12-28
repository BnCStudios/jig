//! The remote shell sees only a constant launcher. The directory, argv and
//! review travel as data, never as shell source or command line options.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const wire = @import("transport.zig");

pub const transport: wire.Transport = .{ .execute = execute };

/// Keep the channel open after the length-delimited input. EOF means the
/// controller went away. A second timer also bounds work after a network
/// partition. No worker files, PTY or namespace setup are needed.
const supervisor =
    \\import json, os, platform, shutil, signal, subprocess, sys, threading
    \\src = sys.stdin.buffer
    \\req = json.loads(src.readline())
    \\system = platform.system().lower()
    \\if system == 'darwin':
    \\    system = 'macos'
    \\if not req['command']:
    \\    print(json.dumps(dict(os=system, zig=bool(shutil.which('zig')), git=bool(shutil.which('git')))))
    \\    sys.exit(0)
    \\data = src.read(req['size'])
    \\if len(data) != req['size'] or system != req['os']:
    \\    sys.exit('incomplete input or unexpected operating system')
    \\p = subprocess.Popen(req['command'], cwd=req['dir'], stdin=subprocess.PIPE, start_new_session=True)
    \\def stop(*args):
    \\    try:
    \\        if os.name == 'nt':
    \\            subprocess.run(['taskkill', '/T', '/F', '/PID', str(p.pid)], stdout=subprocess.DEVNULL, timeout=3)
    \\        else:
    \\            os.killpg(p.pid, signal.SIGKILL)
    \\    finally:
    \\        p.kill()
    \\        p.wait()
    \\        os._exit(124)
    \\def run():
    \\    try:
    \\        p.communicate(data)
    \\        os._exit(p.returncode if p.returncode >= 0 else 128 - p.returncode)
    \\    finally:
    \\        stop()
    \\if hasattr(signal, 'SIGHUP'):
    \\    signal.signal(signal.SIGHUP, stop)
    \\threading.Timer(req['timeout'], stop).start()
    \\threading.Thread(target=run).start()
    \\src.read(1)
    \\stop()
;

fn execute(_: ?*anyopaque, req: wire.Request, capture: *wire.Capture) !u8 {
    const gpa = capture.gpa;
    const io = capture.io;
    const encoder = std.base64.standard.Encoder;
    var encoded: [encoder.calcSize(supervisor.len)]u8 = undefined;
    const interpreter = if (req.target.os == .windows) "python" else "python3";
    const launcher = try gpa.print("{s} -I -u -c \"import base64;exec(base64.b64decode('{s}'))\"", .{
        interpreter, encoder.encode(&encoded, supervisor),
    });
    defer gpa.free(launcher);
    const header = try std.json.Stringify.valueAlloc(gpa, .{
        .dir = req.target.remote_dir,
        .os = req.target.os,
        .command = if (req.job) |job| job.command else &[_][]const u8{},
        .timeout = if (req.job) |job| job.timeout_s else 0,
        .size = req.stdin.len,
    }, .{});
    defer gpa.free(header);
    var child = try std.process.spawn(io, .{
        .argv = &.{ "ssh", "-T", "-oBatchMode=yes", "-oConnectTimeout=10", "-oClearAllForwardings=yes", "-oForwardAgent=no", "--", req.target.ssh_host, launcher },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer {
        if (builtin.os.tag != .windows) {
            if (child.id) |id| std.posix.kill(id, .KILL) catch {};
        }
        child.kill(io);
    }

    // An unresponsive peer can block any pipe, including the first write.
    const Event = union(enum) { sent: anyerror!void, drained: anyerror!void };
    var events: [3]Event = undefined;
    var select: Io.Select(Event) = .init(io, &events);
    defer select.cancelDiscard();
    try select.concurrent(.sent, send, .{ io, child.stdin.?, header, req.stdin });
    try select.concurrent(.drained, drain, .{ capture, child.stdout.?, .stdout });
    try select.concurrent(.drained, drain, .{ capture, child.stderr.?, .stderr });
    for (0..3) |_| switch (try select.await()) {
        .sent => |result| try result,
        .drained => |result| try result,
    };
    // A canceled POSIX wait closes the pipes and clears id without reaping.
    const id = child.id;
    const term = child.wait(io) catch |err| {
        if (err == error.Canceled) child.id = id;
        return err;
    };
    return switch (term) {
        .exited => |code| code,
        else => error.SshTerminated,
    };
}

fn send(io: Io, file: Io.File, header: []const u8, data: []const u8) anyerror!void {
    try file.writeStreamingAll(io, header);
    try file.writeStreamingAll(io, "\n");
    try file.writeStreamingAll(io, data);
}

fn drain(capture: *wire.Capture, file: Io.File, stream: wire.Stream) anyerror!void {
    var buffer: [16 * 1024]u8 = undefined;
    while (true) {
        const len = file.readStreaming(capture.io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        try capture.write(stream, buffer[0..len]);
    }
}
