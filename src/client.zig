// TODO: const Client = @This();
// (make a flat module with nested types, Client.TestStatus, etc)

const std = @import("std");
const assert = std.debug.assert;
const cbor = @import("cbor");

const hegel = @import("hegel.zig");
const Packet = @import("packet.zig");

const STREAM_CONTROL: u32 = 0;

pub const Client = struct {
    io: std.Io,
    arena: std.mem.Allocator,

    server: std.process.Child,
    connection: Connection = undefined,
    next_stream_id: u32 = 1,
    streams: std.AutoHashMap(u32, Stream),

    log_test: std.Io.File,
    log_debug: ?std.Io.File = null,

    const Self = @This();

    const Options = struct {
        debug: bool = false,
    };

    const Stream = struct {
        id: u32,
        next_message_id: u31 = 1,
        queue: std.DoublyLinkedList = .{},
    };

    const QueueItem = struct {
        node: std.DoublyLinkedList.Node,
        packet: Packet,
    };

    /// Initialize Hegel client. The client spawns the server and opens a connection
    /// over stdin/stdout. The provided arena allocator is for the entire test session,
    /// so the client is not responsible for freeing any memory allocated in it.
    pub fn init(
        self: *Self,
        io: std.Io,
        arena: std.mem.Allocator,
        env: std.process.Environ,
        opts: Options,
    ) !void {
        var log_debug: ?std.Io.File = null;
        if (opts.debug) {
            // create log files for server and test run
            log_debug = try std.Io.Dir.cwd().createFile(io, "hegel.debug.log", .{ .truncate = true });
        }

        const server = try runServer(io, arena, env, .{ .log = log_debug });
        const log_test = try std.Io.Dir.cwd().createFile(io, "hegel.test.log", .{
            .truncate = true,
        });

        self.* = .{
            .io = io,
            .arena = arena,
            .server = server,
            .streams = .init(arena),
            .log_test = log_test,
            .log_debug = log_debug,
        };

        const buf_w = try arena.alloc(u8, 4096);
        const buf_r = try arena.alloc(u8, 4096);

        const w: std.Io.File.Writer = self.server.stdin.?.writer(io, buf_w);
        const r: std.Io.File.Reader = self.server.stdout.?.reader(io, buf_r);

        self.connection = try .init(w, r, arena);
    }

    pub fn deinit(self: *Self) void {
        self.streams.deinit();

        self.server.kill(self.io);
        self.log_test.close(self.io);

        if (self.log_debug) |file| {
            file.close(self.io);
        }
    }

    /// Format and write up to 1KB to the test log.
    pub fn log(self: *Self, comptime fmt: []const u8, args: anytype) !void {
        var buf: [1024]u8 = undefined;
        const out = try std.fmt.bufPrint(&buf, fmt, args);
        try self.log_test.writeStreamingAll(self.io, out);
    }

    pub const SendOptions = struct {
        is_reply: bool = false,
    };

    /// Send the payload on the given stream.
    /// The payload is expected to already be CBOR-encoded (if necessary).
    pub fn send(self: *Self, stream_id: u32, payload: []const u8, opts: SendOptions) !void {
        const entry = try self.streams.getOrPutValue(stream_id, .{ .id = stream_id });
        var stream: *Stream = entry.value_ptr;

        const message_id = stream.next_message_id;
        stream.next_message_id += 1;

        const packet: Packet = .{
            .stream_id = stream_id,
            .message_id = message_id,
            .payload = payload,
            .is_reply = opts.is_reply,
        };

        return packet.write(&self.connection.writer.interface);
    }

    /// Waits on given stream ID until a packet arrives. This function is "cooperative",
    /// in the sense that if it sees a packet it on a different stream it will store the packet
    /// in the client's stream queue. All calls to this function will first check
    /// if there's an expected packet on the queue, before going into a blocking wait state.
    pub fn recv(self: *Self, stream_id: u32) ![]const u8 {
        // Check if there's already a packet on the stream's queue.
        const check = try self.streams.getOrPutValue(stream_id, .{ .id = stream_id });
        var stream: *Stream = check.value_ptr;

        if (stream.queue.first) |node| {
            const ready: *QueueItem = @fieldParentPtr("node", node);
            stream.queue.remove(node);

            return ready.packet.payload;
        }

        // No packet available, cooperatively wait for the next one.
        while (true) {
            const packet: Packet = try .read(
                &self.connection.reader.interface,
                self.arena,
            );

            // Only check for packets on the given stream ID.
            // Packets arriving on a different stream should be saved for later processing.
            if (packet.stream_id == stream_id) {
                return packet.payload;
            }

            // Save the packet to the packet's stream.
            const save_entry = try self.streams.getOrPutValue(packet.stream_id, .{ .id = packet.stream_id });
            var save: *Stream = save_entry.value_ptr;

            // Queue the non-matching packet and wait for another.
            var item: *QueueItem = try self.arena.create(QueueItem);
            item.* = .{
                .node = .{},
                .packet = packet,
            };

            save.queue.append(&item.node);
        }
    }

    pub fn testRun(self: *Self, opts: TestRun.Options) !TestRun {
        const stream_test = s: {
            const id = self.next_stream_id;
            // keep the next client-generated stream ID odd
            self.next_stream_id += 2;
            break :s id;
        };

        var payload: std.Io.Writer.Allocating = .init(self.arena);
        defer payload.deinit();

        try cbor.writeValue(&payload.writer, .{
            .command = "run_test",
            .stream_id = stream_test,
            .test_cases = opts.test_cases,
            .seed = opts.seed,
            .report_multiple_failures = opts.report_multiple_failures,
        });

        try self.send(STREAM_CONTROL, payload.written(), .{});

        return .{
            .client = self,
            .stream_id = stream_test,
            .options = opts,
        };
    }

    pub fn streamClose(self: *Self, stream_id: u32) !void {
        // TODO: remove stream entry from queue map
        const close: Packet = .{
            .stream_id = stream_id,
            .message_id = (1 << 31) - 1,
            .payload = &.{0xFE},
        };

        return close.write(&self.connection.writer.interface);
    }
};

pub const TestRun = struct {
    client: *Client,

    stream_id: u32,
    options: Options,

    pub const Options = struct {
        test_cases: u32,
        seed: ?[]const u8 = null,
        report_multiple_failures: bool = false,
    };

    const Reply = struct {
        result: bool,
    };

    const Event = union(enum) {
        case: TestCase,
        done: TestDone,
    };

    pub fn event(self: *TestRun) !Event {
        const payload = try self.client.recv(self.stream_id);

        var test_case: TestCase.Event = undefined;
        if (try cbor.match(payload, cbor.extractAlloc(&test_case, self.client.arena))) {
            // Prepare and send test_case_reply!
            // NOTE(nickmonad): hegel-rust mentions this as critical step to "prevent deadlock".
            // It's not clear to me if this is a deadlock in hegel-rust, or the hegel-core server.

            var reply: std.Io.Writer.Allocating = .init(self.client.arena);
            defer reply.deinit();

            try cbor.writeValue(&reply.writer, .{ .result = null });
            try self.client.send(self.stream_id, reply.written(), .{ .is_reply = true });

            return .{
                .case = .{
                    .client = self.client,
                    .stream_id = test_case.stream_id,
                    .is_final = test_case.is_final,
                },
            };
        }

        var test_done: TestDone.Event = undefined;
        if (try cbor.match(payload, cbor.extractAlloc(&test_done, self.client.arena))) {
            var reply: std.Io.Writer.Allocating = .init(self.client.arena);
            defer reply.deinit();

            try cbor.writeValue(&reply.writer, .{ .result = true });
            try self.client.send(self.stream_id, reply.written(), .{ .is_reply = true });

            return .{
                .done = test_done.results,
            };
        }

        return error.UnexpectedPayload;
    }

    /// Receive an event from the run's stream.
    /// Asserts the returned event is a test_case. Anything else would be a protocol error from the server.
    pub fn replay(self: *TestRun) !TestCase {
        const evt = try self.event();
        return evt.case;
    }
};

pub const TestStatus = enum {
    /// Test case passed.
    valid,

    /// Test case rejected, for example via assume(false)
    invalid,

    /// Test case failed.
    interesting,
};

pub const TestCase = struct {
    client: *Client,

    stream_id: u32,
    is_final: bool,

    const Event = struct {
        event: []const u8,
        stream_id: u32,
        is_final: bool,
    };

    pub fn complete(self: *TestCase, status: TestStatus) !void {
        var mark_complete: std.Io.Writer.Allocating = .init(self.client.arena);
        defer mark_complete.deinit();

        try cbor.writeValue(&mark_complete.writer, .{
            .command = "mark_complete",
            .status = switch (status) {
                .valid => "VALID",
                .invalid => "INVALID",
                .interesting => "INTERESTING",
            },
            .origin = switch (status) {
                .interesting => "todo",
                else => null,
            },
        });

        try self.client.send(self.stream_id, mark_complete.written(), .{});

        // TODO(nickmonad): wait for mark_complete_reply?
        // Currently, for some of our test cases, we're not getting a mark_complete_reply
        // in a format documented in the protocol reference.
        // Instead of { 'result': null }, we get { 'error': 'N', 'type': 'StopTest' }.
        // Apparently, we can ignore these for now, but more investigation is needed!
    }
};

pub const TestDone = struct {
    passed: bool,
    test_cases: u32,
    valid_test_cases: u32,
    invalid_test_cases: u32,
    interesting_test_cases: u32,
    seed: []const u8,
    failure_blobs: []const []const u8,

    const Event = struct {
        event: []const u8,
        results: TestDone,
    };
};

const Connection = struct {
    writer: std.Io.File.Writer,
    reader: std.Io.File.Reader,
    initialized: bool = false,

    const Self = @This();

    fn init(writer: std.Io.File.Writer, reader: std.Io.File.Reader, arena: std.mem.Allocator) !Self {
        // initialize with a (synchronous) handshake to the server
        const handshake: Packet = .{
            .stream_id = STREAM_CONTROL,
            .message_id = 0,
            .payload = "hegel_handshake_start",
        };

        var w = writer;
        var r = reader;

        try handshake.write(&w.interface);
        const reply: Packet = try .read(&r.interface, arena);
        defer arena.free(reply.payload);

        assert(reply.stream_id == handshake.stream_id);
        assert(reply.message_id == handshake.message_id);
        assert(reply.is_reply);

        return .{ .writer = w, .reader = r, .initialized = true };
    }
};

const ServerOptions = struct {
    log: ?std.Io.File = null,
};

fn runServer(
    io: std.Io,
    arena: std.mem.Allocator,
    env: std.process.Environ,
    opts: ServerOptions,
) !std.process.Child {
    const cmd: []const []const u8 = cmd: {
        if (env.getAlloc(arena, "HEGEL_SERVER_COMMAND")) |cmd| {
            break :cmd &.{
                cmd,
                "--verbosity",
                if (opts.log) |_| "debug" else "normal",
            };
        } else |_| {
            break :cmd &.{
                "uv",
                "tool",
                "run",
                "--from",
                "hegel-core==0.9.1",
                "hegel",
                "--verbosity",
                if (opts.log) |_| "debug" else "normal",
            };
        }
    };

    var env_map: std.process.Environ.Map = .init(arena);
    try env_map.put("PYTHONUNBUFFERED", "1");

    return std.process.spawn(io, .{
        .argv = cmd,
        .environ_map = &env_map,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = if (opts.log) |file| .{ .file = file } else .ignore,
    });
}
