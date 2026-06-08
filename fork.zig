const std = @import("std");
const assert = std.debug.assert;
const posix = std.posix.system;

const MSG_SIZE: usize = 5;

const Pipe = struct {
    recv: std.Io.File,
    send: std.Io.File,

    fn init() Pipe {
        // NOTE: We are not setting any flags such as O_NONBLOCK,
        // so we can set that to false when manually constructuing our std.Io.File instances.
        // [0] refers to read side
        // [1] refers to write side
        var fds: [2]posix.fd_t = undefined;
        assert(posix.pipe(&fds) == 0);

        const recv: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
        const send: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };

        return .{ .recv = recv, .send = send };
    }
};

pub fn main(init: std.process.Init) !void {
    // Create a pair of pipes for protocol communication.
    // to_child, to_parent
    //
    // We should NOT use stdin/stdout of the child process for protocol communication.
    // It's overly restrictive on code under test. It wouldn't be able to write to stdout, even accidentally,
    // as that would interleave with protocol messages the parent would somehow have to sort out.
    //
    // We can create another pair of pipes for the child process' stdout/stderr, to collect for later display
    // to the user, after the test has completed.

    const to_child: Pipe = .init();
    const to_parent: Pipe = .init();

    // NOTE: We could figure out how to cleanly handle closing these.
    // Probably not a huge deal since the OS will clean them up for us on exit, but the parent process
    // might not exit for a while, and accumulate a bunch of open FDs...
    // In Hegel, each test run can create new pipes and close on each test case (i.e. on each child process fork())

    const pid = posix.fork();
    if (pid == 0) {
        // Child process is single-threaded.
        // It waits for messages on to_child.recv, and echos back to to_parent.send.
        //
        // Two control messages are available:
        // "exit!" -> exit cleanly
        // "panic" -> @panic() and abort

        var rb: [MSG_SIZE]u8 = undefined;
        var wb: [MSG_SIZE]u8 = undefined;

        var recv: std.Io.File.Reader = .init(to_child.recv, init.io, &rb);
        var send: std.Io.File.Writer = .init(to_parent.send, init.io, &wb);

        while (true) {
            var msg: [MSG_SIZE]u8 = undefined;
            _ = try recv.interface.readSliceShort(&msg);

            if (std.mem.eql(u8, &msg, "exit!")) {
                return;
            }

            if (std.mem.eql(u8, &msg, "panic")) {
                @panic("lol, lmao");
            }

            _ = try send.interface.write(&msg);
            try send.interface.flush();
        }
    } else {
        // Parent process.
        // Start a concurrent task that writes messages to the child, and reads them back.
        // Block on waiting for child's PID status.

        var rb: [MSG_SIZE]u8 = undefined;
        var wb: [MSG_SIZE]u8 = undefined;

        const recv: std.Io.File.Reader = .init(to_parent.recv, init.io, &rb);
        const send: std.Io.File.Writer = .init(to_child.send, init.io, &wb);

        const Echo = struct {
            const Error = error{ WriteFailed, ReadFailed, Canceled };

            fn loop(io: std.Io, recv_: std.Io.File.Reader, send_: std.Io.File.Writer) Error!void {
                const messages: []const []const u8 = &.{
                    "hello",
                    "world",
                    "test!",
                    "hello",
                    "world",
                    "test!",
                    //
                    "exit!",
                    // "panic",
                };

                var reader = recv_;
                var writer = send_;

                var response: [MSG_SIZE]u8 = undefined;
                for (messages) |msg| {
                    _ = try writer.interface.write(msg);
                    try writer.interface.flush();

                    _ = try reader.interface.readSliceShort(&response);
                    std.debug.print("msg = {s}, response = {s}\n", .{ msg, response });

                    try io.sleep(.fromSeconds(1), .real);
                }
            }
        };

        var echo: std.Io.Future(Echo.Error!void) = try init.io.concurrent(Echo.loop, .{ init.io, recv, send });

        // wait on child PID
        std.debug.print("in parent, waiting on child PID...\n", .{});
        var status: u32 = 0;
        const waitpid = posix.waitpid(@intCast(pid), &status, 0);
        const exited = posix.W.IFEXITED(status);

        // In practice, the Hegel parent process will be responsible for
        // proxying messages to and from the server on behalf of the child process.
        // If the child process exits (normally or abnormally), the right
        // thing to do here is cancel the future, not "await". Since we're using
        // pipes for interprocess communication, the read from an exited child process
        // will not "fail" or show any kind of "file closed" (as we may experience in a client/server network setup)
        // We must cancel so that read is cancelled and allows the parent process to continue processing.
        // We'll know the result of child process via the exit code.
        const result = echo.cancel(init.io);

        std.debug.print("echo result = {any}\n", .{result});
        std.debug.print("child with pid = {d} ({d}) exited ({any}) with status {d}\n", .{
            pid,
            waitpid,
            exited,
            if (exited) posix.W.EXITSTATUS(status) else status,
        });
    }
}
