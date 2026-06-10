const builtin = @import("builtin");
const std = @import("std");
const assert = std.debug.assert;
const cbor = @import("cbor");

const generators = @import("generators.zig");
const process = @import("process.zig");

const Client = @import("client.zig").Client;
const ExitStatus = process.ExitStatus;
const TestDone = @import("client.zig").TestDone;
const TestStatus = @import("client.zig").TestStatus;
const Packet = @import("packet.zig");

// Re-exports.
pub const TestCase = process.TestCase;
pub const Int = generators.Int;
pub const List = generators.List;

pub const TestOptions = struct {
    test_cases: u32,
    name: ?[]const u8 = null,
    seed: ?[]const u8 = null,
    skip: bool = false,
};

/// Runs a Hegel test case, using a shared session.
/// A `std.heap.DebugAllocator` is created, as well as a `std.Io.Threaded` IO instance.
/// Can only be used in the context of a Zig test.
pub fn Test(opts: TestOptions, comptime func: fn (*TestCase) anyerror!void) !void {
    try Session.init();
    defer Session.deinit();

    if (opts.skip) return;

    var io = Session.io.?;
    var client = Session.client.?;
    try client.log("--- starting test run ({s}) with {d} cases ---\n", .{
        if (opts.name) |name| name else "no_name",
        opts.test_cases,
    });

    var results: ?TestDone = null;
    var run = try client.testRun(.{ .test_cases = opts.test_cases, .seed = opts.seed });

    while (true) {
        switch (try run.event()) {
            .case => |case| {
                var tc = case;

                const exit: ExitStatus = process.run(func, io.io(), client, tc.stream_id);
                const status: TestStatus = switch (exit) {
                    .success => .valid,
                    .invalid, .stopped => .invalid,
                    .errored, .aborted => .interesting,
                };

                if (exit != .stopped) {
                    // Only send back complete if test was not stopped early.
                    try tc.complete(status);
                }

                try client.streamClose(tc.stream_id);
            },
            .done => |done| {
                results = done;
                try client.streamClose(run.stream_id);

                break;
            },
        }
    }

    try client.log("seed = \"{s}\"\n", .{results.?.seed});
    try client.log("passed = {any}, tests = {d}, invalid = {d}, interesting = {d}\n", .{
        results.?.passed,
        results.?.test_cases,
        results.?.invalid_test_cases,
        results.?.interesting_test_cases,
    });

    // Run each final replay of interesting test cases.
    var err: ?anyerror = null;
    for (0..(results.?.interesting_test_cases)) |_| {
        var tc = try run.replay();
        try client.log("\nfailing test case!\n", .{});

        const exit = process.run(func, io.io(), client, tc.stream_id);
        if (exit == .success) {
            @panic("previously failing test is now passing");
        }

        try tc.complete(.interesting);
        err = error.TestFailed;

        try client.streamClose(tc.stream_id);
    }

    try client.log("--- end test run ---\n", .{});
    if (err) |e| return e;
}

const Session = struct {
    // TODO: This implementation is not thread-safe!
    // We're currently assuming single-threaded test execution in Zig.
    // This may change in the future, or we'll want to use this in a more generic way,
    // so we'll need a thread-safe version.
    // This includes the Client, as well! We'll need a thread-safe way to increment
    // the "next" stream ID as we start test runs.
    var io: ?std.Io.Threaded = null;
    var gpa: ?std.heap.DebugAllocator(.{}) = null;
    var arena: ?std.heap.ArenaAllocator = null;
    var client: ?*Client = null;
    var initialized: bool = false;
    var test_count: u32 = 0;

    fn init() !void {
        if (Session.initialized) return;

        // Determine how many tests we'll run.
        // Test functions as seen via `builtin` must contain "hegel:" to be part of this count.
        for (builtin.test_functions) |test_fn| {
            if (std.mem.containsAtLeast(u8, test_fn.name, 1, "hegel:")) {
                Session.test_count += 1;
            }
        }

        Session.gpa = .init;
        Session.arena = .init(Session.gpa.?.allocator());
        errdefer Session.arena.?.deinit();
        const alloc = Session.arena.?.allocator();

        Session.io = std.Io.Threaded.init(alloc, .{});

        var c = try alloc.create(Client);
        try c.init(Session.io.?.io(), alloc, std.testing.environ, .{ .debug = true });

        Session.client = c;
        Session.initialized = true;
    }

    fn deinit() void {
        if (Session.test_count > 0) {
            Session.test_count -= 1;
        }

        if (Session.test_count == 0) {
            Session.client.?.deinit();
            Session.arena.?.deinit();

            _ = Session.gpa.?.detectLeaks();
            assert(Session.gpa.?.deinit() == .ok);
        }
    }
};

test {
    // NOTE(nickmonad)
    // As far as I can tell, `std.testing.refAllDecls(@This())` doesn't pick up on modules not marked as "pub".
    // So, any new modules added that aren't pub, need to be listed here so they get picked up on `zig build test`.
    _ = @import("client.zig");
    _ = @import("generators.zig");
    _ = @import("packet.zig");
    _ = @import("process.zig");
}
