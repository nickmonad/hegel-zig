const std = @import("std");
const assert = std.debug.assert;
const posix = std.posix.system;
const cbor = @import("cbor");
const Client = @import("client.zig").Client;

/// Represents a given test case from the Hegel server.
/// TODO: docs
pub const TestCase = struct {
    /// Tests can utilize this allocator as a replacement for
    /// the typical std.testing.allocator one might see in a Zig test.
    /// It will be checked for leaks after the test function returns.
    /// This way, memory leaks can be reported to Hegel and be a factor in
    /// how it determines which test cases to generate.
    /// (This assumes no leaks is an always desirable property!)
    allocator: std.mem.Allocator,

    /// Tests should not interact with this directly.
    /// When decoding relayed CBOR payloads, the results might
    /// contain slices and other types that point to allocated heap memory,
    /// and the test code needs a stable reference.
    /// Those allocations are made here and the entire arena
    /// is freed at the end of the test.
    arena: std.heap.ArenaAllocator,

    /// Tests should not interact with this directly.
    /// Reader is instantiated as part of the child process setup,
    /// and is used for reading messages from the parent process.
    reader: *std.Io.Reader,

    /// Tests should not interact with this directly.
    /// Writer is instantiated as part of the child process setup,
    /// and is used for writing messages back to the parent process.
    writer: *std.Io.Writer,

    /// Possible errors returned during TestCase operations.
    /// Test functions can inspect these but should ALWAYS return them immediately.
    pub const Error = error{
        /// Returned by assume().
        TestInvalid,

        /// Protocol level error. The server asked the client to stop the current test case.
        /// These are cleanly passed over by the test runner and new test case will be started,
        /// if available from the server.
        TestStopped,

        /// Protocol level error. The server returned an unexpected result type.
        UnexpectedResult,
    };

    /// Request a value from the current test case. The given generator
    /// conforms to a spec validated at compile-time, and custom generators aren't supported.
    pub fn draw(self: *TestCase, comptime G: type) !@FieldType(G, "generated") {
        const R: type = @FieldType(G, "generated");
        const generator: G = .{};

        // Prepare CBOR-encoded payload.
        // We need to allocate the entire payload before writing it out,
        // so we can write the size of it first.
        var generate: std.Io.Writer.Allocating = .init(self.arena.allocator());
        try cbor.writeValue(&generate.writer, .{
            .command = "generate",
            .schema = generator.schema(),
        });

        const payload = generate.written();

        // Send payload back to parent.
        _ = try self.writer.writeInt(u32, @intCast(payload.len), .native);
        _ = try self.writer.write(payload);
        _ = try self.writer.flush();

        // Wait for response.
        const length = try self.reader.takeInt(u32, .native);
        const response = try self.reader.readAlloc(self.arena.allocator(), length);

        // Decode response, storing result in arena (cleared at end of test)
        var result: struct { result: R } = undefined;
        if (try cbor.match(response, cbor.extractAlloc(&result, self.arena.allocator()))) {
            return result.result;
        }

        try checkError(response);
        return error.UnexpectedResult;
    }

    pub fn assume(_: TestCase, condition: bool) error{TestInvalid}!void {
        if (!condition) {
            return error.TestInvalid;
        }
    }

    fn checkError(payload: []const u8) !void {
        var err: struct { @"error": []const u8, type: []const u8 } = undefined;
        if (try cbor.match(payload, cbor.extract(&err))) {
            if (std.mem.eql(u8, err.type, "StopTest")) {
                return error.TestStopped;
            }
        }
    }
};

/// Child process exit codes.
pub const ExitStatus = enum(u3) {
    /// Test passed.
    success = 0,

    /// Test reported invalid test data.
    invalid = 1,

    /// Test asked to stop from Hegel server.
    stopped = 2,

    /// Test failed some expected condition.
    errored = 3,

    /// Test failed due to panic.
    aborted = 4,
};

fn exit(status: ExitStatus) noreturn {
    std.process.exit(@intFromEnum(status));
}

/// Run the given test function in a forked child process.
/// Communication back to the parent process is done via the constructed
/// pipes and associated reader / writer instances.
///
/// Test status is reported back to the parent via exiting.
/// ExitStatus enum maps exit code to test state for a normal exit.
///
/// A failing assertion in the test function call stack will exit abnormally
/// with a reported error trace on stderr.
pub fn run(
    comptime func: fn (*TestCase) anyerror!void,
    io: std.Io,
    client: *Client,
    on_stream_id: u32,
) ExitStatus {
    errdefer comptime unreachable;

    // Create a pair of pipes for communcation to and from the child process.
    const to_child: Pipe = .init();
    defer to_child.close(io);

    const to_parent: Pipe = .init();
    defer to_parent.close(io);

    const pid = posix.fork();
    if (pid == 0) {
        // Child process.
        // Run function under test to completion or error.
        //
        // From this point, we should not return normally.
        // (exit() must be called)
        defer comptime unreachable;

        var rb: [1024]u8 = undefined;
        var wb: [1024]u8 = undefined;

        var gpa: std.heap.DebugAllocator(.{}) = .init;
        var arena: std.heap.ArenaAllocator = .init(gpa.allocator());

        var recv: std.Io.File.Reader = .init(to_child.recv, io, &rb);
        var send: std.Io.File.Writer = .init(to_parent.send, io, &wb);

        var tc: TestCase = .{
            .allocator = gpa.allocator(),
            .arena = arena,
            .reader = &recv.interface,
            .writer = &send.interface,
        };

        var test_error: ?anyerror = null;
        func(&tc) catch |err| {
            test_error = err;
        };

        arena.deinit();

        // NOTE(nickmonad): I wanted to have this leak detection in place,
        // but as far as I can tell, there is some weird interaction happening
        // with the underlying allocator state post-fork, still showing a memory
        // leak, even if very simple test cases that use an arena and deinit() it
        // afterwards.
        // It's technically not a huge problem, since the OS will clean up any
        // allocation after the child process exits, but it would be nice to get this
        // working for testing purposes.
        //
        // assert(gpa.deinit() == .ok);

        if (test_error) |err| {
            switch (err) {
                error.TestInvalid => exit(.invalid),
                error.TestStopped => exit(.stopped),
                // TODO: how to report specific error origin back to parent?
                // Do we write one last message?
                else => exit(.errored),
            }
        }

        exit(.success);
    }

    // Parent process.
    assert(pid > 0);

    var rb: [1024]u8 = undefined;
    var wb: [1024]u8 = undefined;

    var recv: std.Io.File.Reader = .init(to_parent.recv, io, &rb);
    var send: std.Io.File.Writer = .init(to_child.send, io, &wb);

    // Start the concurrent relay process.
    // Currently, we assert that concurrency is always available!
    // In theory, we can probably handle it via async(). Can be adjusted in a later relase.
    var relay_: std.Io.Future(anyerror!void) = io.concurrent(relay, .{
        client,
        on_stream_id,
        &recv.interface,
        &send.interface,
    }) catch unreachable;

    // Wait for child process to exit.
    var exit_code: u32 = 0;
    _ = posix.waitpid(@intCast(pid), &exit_code, 0);

    // Canceling the relay future is the right thing to do at this point.
    // We can't know ahead of time how many messages the child / test process
    // will need relayed through the client, so we need to stop it from waiting indefinitely!
    _ = relay_.cancel(io) catch {};

    if (posix.W.IFEXITED(exit_code)) {
        // Exit was clean, map exit code back to status.
        return @enumFromInt(posix.W.EXITSTATUS(exit_code));
    }

    // Exit was not clean, signal the test failed abnormally.
    return .aborted;
}

/// Relay messages from child to the Hegel server and back, via the given client.
/// Loops indefinitely until an Io cancelation or read / write error occurs.
fn relay(client: *Client, on_stream_id: u32, reader: *std.Io.Reader, writer: *std.Io.Writer) anyerror!void {
    var buf: [1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);

    while (true) {
        // Read payload from child process.
        const length = try reader.takeInt(u32, .native);
        const payload = try reader.readAlloc(fba.allocator(), length);

        // Relay payload back to server through the client.
        try client.send(on_stream_id, payload, .{});
        const reply = try client.recv(on_stream_id);

        // Send server response back to child process.
        _ = try writer.writeInt(u32, @intCast(reply.len), .native);
        _ = try writer.write(reply);
        _ = try writer.flush();

        fba.reset();
    }
}

const Pipe = struct {
    recv: std.Io.File,
    send: std.Io.File,

    fn init() Pipe {
        var fds: [2]posix.fd_t = undefined;
        const err = posix.pipe(&fds);
        assert(err == 0);

        // [0] refers to read side of pipe
        // [1] refers to write side of pipe
        // Since we are not setting O_NONBLOCK or any other flags when constructing the
        // pipe, I believe we can set nonblocking false here.
        const recv: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
        const send: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };

        return .{ .recv = recv, .send = send };
    }

    fn close(self: Pipe, io: std.Io) void {
        self.recv.close(io);
        self.send.close(io);
    }
};

test "TestCase.draw" {
    const Int = @import("generators.zig").Int;

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    // CBOR expected fixed response
    var cbor_buf: [256]u8 = undefined;
    const cbor_json =
        \\{"result": 10}
    ;

    const cbor_result = try cbor.fromJson(cbor_json, &cbor_buf);
    const cbor_len: u32 = @intCast(cbor_result.len);

    const rb = try arena.allocator().alloc(u8, 1024);

    var w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer w.deinit();

    var r: std.testing.Reader = .init(rb, &.{
        .{ .buffer = std.mem.asBytes(&cbor_len) },
        .{ .buffer = cbor_result },
    });

    var tc: TestCase = .{
        .arena = arena,
        .allocator = std.testing.allocator,
        .writer = &w.writer,
        .reader = &r.interface,
    };

    const n: u32 = try tc.draw(Int(u32, .{ .min = 10, .max = 10 }));
    try std.testing.expectEqual(10, n);
}
