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

    pub fn send(self: *Self, p: Packet) !void {
        const entry = try self.streams.getOrPutValue(p.stream_id, .{ .id = p.stream_id });
        var stream: *Stream = entry.value_ptr;

        const message_id = stream.next_message_id;
        stream.next_message_id += 1;

        // copy packet, keeping message_id if already set
        var copied: Packet = p;
        copied.message_id = if (p.message_id) |id| id else message_id;

        return copied.write(&self.connection.writer.interface);
    }

    pub fn send_raw(self: *Self, stream_id: u32, payload: []const u8) !void {
        const entry = try self.streams.getOrPutValue(stream_id, .{ .id = stream_id });
        var stream: *Stream = entry.value_ptr;

        const message_id = stream.next_message_id;
        stream.next_message_id += 1;

        const packet: Packet = .{
            .stream_id = stream_id,
            .message_id = message_id,
            .payload = payload,
        };

        return packet.write(&self.connection.writer.interface);
    }

    pub fn reply(self: *Self, p: Packet) !void {
        assert(p.message_id.? >= 0);
        return p.write(&self.connection.writer.interface);
    }

    /// Waits on given stream ID until the expected packet payload of type T arrives. This function is "cooperative",
    /// in the sense that if it sees a packet it does not expect (on a different stream or of the wrong type)
    /// it will store the packet in the client's stream queue. All calls to this function will first check
    /// if there's an expected packet of type T on the queue, before going into a blocking wait state.
    ///
    /// Because of this, we depend heavily on the server's "liveness". The server MUST be responding with
    /// packets we expect of the correct type, otherwise we'll sit in a blocking state forever and won't
    /// allow the test run to progress. Ideally, we'll introduce some kind of timeout mechanism here, but
    /// that's a problem for another day. This would also (have to) be alleviated in a multi-threaded context, which
    /// we don't yet support.
    ///
    /// The given read function must return `null` if the provided packet does not match the expected type/shape.
    pub fn receive(
        self: *Self,
        on_stream_id: u32,
        comptime T: type,
        comptime read: fn (Packet, std.mem.Allocator, *Self) anyerror!?T,
    ) !T {
        // Check if there's already a packet matching T on the stream's queue.
        const entry = try self.streams.getOrPutValue(on_stream_id, .{ .id = on_stream_id });
        var stream: *Stream = entry.value_ptr;

        if (stream.queue.first) |first| {
            var current: ?*std.DoublyLinkedList.Node = first;

            while (current) |node| {
                const item: *QueueItem = @fieldParentPtr("node", node);
                if (try read(item.packet, self.arena, self)) |value| {
                    // Packet matches expected type T.
                    // Remove from queue and return.
                    // NOTE(nickmonad): We currently don't destroy the removed QueueItem, since we're allocated
                    // into an arena. This might have to change on very long test runs.
                    stream.queue.remove(node);
                    return value;
                }

                current = item.node.next;
            }
        }

        while (true) {
            const packet: Packet = try .read(
                &self.connection.reader.interface,
                self.arena,
            );

            // Only check for matching packets on the given stream ID.
            // Packets arriving on a different stream should be saved for later processing.
            if (packet.stream_id == on_stream_id) {
                if (try read(packet, self.arena, self)) |value| {
                    return value;
                }
            }

            // Queue the non-matching packet and wait for another.
            var item: *QueueItem = try self.arena.create(QueueItem);
            item.* = .{
                .node = .{},
                .packet = packet,
            };

            stream.queue.append(&item.node);
        }
    }

    pub fn recv_raw(self: *Self, stream_id: u32) ![]const u8 {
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
            const save = try self.streams.getOrPutValue(packet.stream_id, .{ .id = packet.stream_id });
            stream = save.value_ptr;

            // Queue the non-matching packet and wait for another.
            var item: *QueueItem = try self.arena.create(QueueItem);
            item.* = .{
                .node = .{},
                .packet = packet,
            };

            stream.queue.append(&item.node);
        }
    }

    pub fn testRun(self: *Self, opts: TestRun.Options) !TestRun {
        const stream_test = s: {
            const id = self.next_stream_id;
            // keep the next client-generated stream ID odd
            self.next_stream_id += 2;
            break :s id;
        };

        const run_test: Packet = try .encode(
            self.arena,
            .{ .stream_id = STREAM_CONTROL },
            .{
                .command = "run_test",
                .stream_id = stream_test,
                .test_cases = opts.test_cases,
                .seed = opts.seed,
                .report_multiple_failures = opts.report_multiple_failures,
            },
        );

        try self.send(run_test);

        return .{
            .client = self,
            .stream_id = stream_test,
            .options = opts,
        };
    }

    pub fn streamClose(self: *Self, stream_id: u32) !void {
        // TODO: remove stream entry from queue map
        const stream_close: Packet = .{
            .stream_id = stream_id,
            .message_id = (1 << 31) - 1,
            .payload = &.{0xFE},
        };

        try self.send(stream_close);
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

        fn read(
            packet: Packet,
            arena: std.mem.Allocator,
            client: *Client,
        ) !?Event {
            var test_case: TestCase.Event = undefined;
            if (try cbor.match(packet.payload, cbor.extractAlloc(&test_case, arena))) {
                // Prepare and send test_case_reply!
                // NOTE(nickmonad): hegel-rust mentions this as critical step to "prevent deadlock".
                // It's not clear to me if this is a deadlock in hegel-rust, or the hegel-core server.
                const test_case_reply: Packet = try .encode(
                    arena,
                    .{
                        .stream_id = packet.stream_id,
                        .message_id = packet.message_id,
                        .is_reply = true,
                    },
                    .{ .result = null },
                );

                try client.send(test_case_reply);

                return .{
                    .case = .{
                        .client = client,
                        .stream_id = test_case.stream_id,
                        .is_final = test_case.is_final,
                        .arena = arena,
                    },
                };
            }

            var test_done: TestDone.Event = undefined;
            if (try cbor.match(packet.payload, cbor.extractAlloc(&test_done, arena))) {
                const test_done_reply: Packet = try .encode(
                    arena,
                    .{
                        .stream_id = packet.stream_id,
                        .message_id = packet.message_id,
                        .is_reply = true,
                    },
                    .{
                        .result = true,
                    },
                );

                try client.send(test_done_reply);

                return .{
                    .done = test_done.results,
                };
            }

            return null;
        }
    };

    pub fn event(self: TestRun) !Event {
        return self.client.receive(self.stream_id, Event, Event.read);
    }

    /// Receive an event from the run's stream.
    /// Asserts the returned event is a test_case. Anything else would be a protocol error from the server.
    pub fn replay(self: TestRun) !TestCase {
        const evt = try self.event();
        return evt.case;
    }
};

pub const TestCase = struct {
    client: *Client,
    stream_id: u32,
    is_final: bool,

    @"error": ?anyerror = null,
    error_origin: ?std.builtin.SourceLocation = null,

    arena: std.mem.Allocator,

    const Event = struct {
        event: []const u8,
        stream_id: u32,
        is_final: bool,
    };

    pub fn complete(self: TestCase, status: TestStatus) !void {
        const mark_complete: Packet = try .encode(
            self.client.arena,
            .{ .stream_id = self.stream_id },
            .{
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
            },
        );

        try self.client.send(mark_complete);

        // TODO(nickmonad): wait for mark_complete_reply?
        // Currently, for some our a test cases, we're not getting a mark_complete_reply
        // in a format documented in the protocol reference.
        // Instead of { 'result': null }, we get { 'error': 'N', 'type': 'StopTest' }.
        // Apparently, we can ignore these for now, but more investigation is needed!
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
