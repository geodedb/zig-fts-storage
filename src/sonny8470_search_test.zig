// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! Regression tests for SONNY-8470: a search goes on while a write waits.

const std = @import("std");
const engine = @import("engine.zig");
const search = @import("search.zig");
const helpers = @import("sonny8470_test.zig");

const testing = std.testing;
const alloc = testing.allocator;
const Engine = engine.Engine;
const io = std.Io.Threaded.global_single_threaded.io();

/// Wait until `flag` is set. The threads that hang cannot be ended.
fn waitFor(flag: *std.atomic.Value(bool), what: []const u8) void {
    for (0..60_000) |_| {
        if (flag.load(.acquire)) return;
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    std.debug.panic("timeout: {s}", .{what});
}

const Search = struct {
    eng: *Engine,
    terms: []const []const u8,
    holding: std.atomic.Value(bool) = .init(false),
    go_on: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    found: ?u64 = null,
    err: ?anyerror = null,

    fn run(self: *Search) void {
        self.find() catch |err| {
            self.err = err;
        };
        self.done.store(true, .release);
    }

    fn find(self: *Search) !void {
        var it = try search.PhraseIterator.init(alloc, self.eng, self.terms, 0);
        defer it.deinit();
        self.holding.store(true, .release);
        waitFor(&self.go_on, "the write did not start");
        if (try it.next()) |m| self.found = m.doc_id;
    }
};

fn write(eng: *Engine, err: *?anyerror) void {
    eng.deleteDocument(2) catch |e| {
        err.* = e;
    };
}

test "SONNY-8470: a phrase search ends while a write waits for it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const eng = try Engine.initWithConfig(io, alloc, tmp.dir, .{ .single_writer_thread_check = false });
    defer eng.deinit();
    try eng.indexDocument(1, &.{
        .{ .term = "a", .positions = &.{1} },
        .{ .term = "b", .positions = &.{2} },
        .{ .term = "c", .positions = &.{3} },
    });
    try eng.indexDocument(2, &helpers.doc("t"));

    var s = Search{ .eng = eng, .terms = &.{ "a", "b", "c" } };
    const reader = try std.Thread.spawn(.{}, Search.run, .{&s});
    waitFor(&s.holding, "the search did not start");
    var write_err: ?anyerror = null;
    const writer = try std.Thread.spawn(.{}, write, .{ eng, &write_err });
    // The lowest bit: a writer has the mutex and waits for the readers.
    while (@atomicLoad(usize, &eng.rw_lock.state, .seq_cst) & 1 == 0) io.sleep(.fromMilliseconds(1), .awake) catch {};
    s.go_on.store(true, .release);
    waitFor(&s.done, "the search and the write wait for each other");
    reader.join();
    writer.join();
    try testing.expectEqual(null, s.err);
    try testing.expectEqual(null, write_err);
    try testing.expectEqual(@as(?u64, 1), s.found);
    try testing.expectEqual(@as(usize, 0), eng.rw_lock.state);
}

test "SONNY-8470: a phrase search that cannot start leaves no lock" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const eng = try Engine.init(io, alloc, tmp.dir);
    defer eng.deinit();
    try eng.indexDocument(1, &helpers.doc("t"));
    try eng.flush();
    try testing.expectError(error.EmptyTerm, search.PhraseIterator.init(alloc, eng, &.{ "t", "" }, 0));
    try testing.expectEqual(@as(usize, 0), eng.rw_lock.state);
    for (0..8) |n| {
        var failing = testing.FailingAllocator.init(alloc, .{ .fail_index = n });
        if (search.PhraseIterator.init(failing.allocator(), eng, &.{ "t", "t" }, 0)) |it| {
            var phrase = it;
            phrase.deinit();
        } else |err| try testing.expectEqual(error.OutOfMemory, err);
        try testing.expectEqual(@as(usize, 0), eng.rw_lock.state);
    }
}
