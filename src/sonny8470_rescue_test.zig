// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! Regression tests for SONNY-8470: what an index with damaged or missing
//! files says, and what the ways to open it nevertheless change.

const std = @import("std");
const engine = @import("engine.zig");
const limits = @import("limits.zig");
const wal = @import("wal.zig");
const helpers = @import("sonny8470_test.zig");
const durability = @import("sonny8470_durability_test.zig");

const testing = std.testing;
const alloc = testing.allocator;
const Engine = engine.Engine;
const doc = helpers.doc;
const hits = helpers.hits;
const log_path = helpers.log_path;
const expectOpenError = durability.expectOpenError;
const readLog = durability.readLog;
const io = std.Io.Threaded.global_single_threaded.io();

test "SONNY-8470: a log record with a damaged length does not hide later writes of an earlier version" {
    // The length of the first document's record: too long for any record, and
    // past the end of the file.
    for ([_]u32{ 0xFFFF_FFFF, limits.MAX_WAL_PAYLOAD_BYTES + 1, limits.MAX_WAL_PAYLOAD_BYTES, 4096 }) |len| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        {
            const eng = try Engine.init(io, alloc, tmp.dir);
            defer eng.deinit();
            try eng.indexDocument(1, &doc("t"));
            eng.wal_writer.begin_tag = 0;
            try eng.indexDocument(2, &doc("t"));
        }
        const log = try readLog(tmp.dir);
        defer alloc.free(log);
        std.mem.writeInt(u32, log[25 + 17 ..][0..4], len, .little);
        try tmp.dir.writeFile(io, .{ .sub_path = log_path, .data = log });
        try expectOpenError(error.WalCorrupted, tmp.dir, .{});
        const after = try readLog(tmp.dir);
        defer alloc.free(after);
        try testing.expectEqualSlices(u8, log, after);
    }
}

/// The log at each sync, as `WalWriter.test_on_sync` saw it.
var synced: std.ArrayList([]u8) = .empty;

fn keepLog(w: *wal.WalWriter) void {
    const size: usize = @intCast((w.file.stat(io) catch unreachable).size);
    const buf = alloc.alloc(u8, size) catch unreachable;
    _ = w.file.readPositionalAll(io, buf, 0) catch unreachable;
    synced.append(alloc, buf) catch unreachable;
}

test "SONNY-8470: a document whose text looks like a log record is never taken for one after a crash" {
    // Longer than what is lost, with a record of each kind of BEGIN in it.
    const text = "x" ** 40 ++ durability.beginRecord(0) ++ durability.beginRecord(7);
    // First in the log, after another write, and within a batch.
    for (0..3) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        defer {
            for (synced.items) |s| alloc.free(s);
            synced.clearAndFree(alloc);
        }
        {
            const eng = try Engine.init(io, alloc, tmp.dir);
            defer eng.deinit();
            if (case == 1) try eng.indexDocument(1, &doc("t"));
            keepLog(&eng.wal_writer);
            eng.wal_writer.test_on_sync = keepLog;
            if (case == 2) {
                try eng.indexDocumentBatch(&.{
                    .{ .doc_id = 3, .terms = &doc("t") },
                    .{ .doc_id = 2, .terms = &doc(text) },
                });
            } else try eng.indexDocument(2, &doc(text));
        }
        const full = synced.items[synced.items.len - 1];
        const durable = synced.items[synced.items.len - 2];
        // Of what was not synced, the part before `at` is lost.
        for (synced.items[0].len..full.len) |at| {
            const log = try alloc.dupe(u8, full);
            defer alloc.free(log);
            for (log[0..at], 0..) |*byte, i| byte.* = if (i < durable.len) durable[i] else 0;
            try tmp.dir.writeFile(io, .{ .sub_path = log_path, .data = log });
            const eng = try Engine.init(io, alloc, tmp.dir);
            defer eng.deinit();
            errdefer std.debug.print("case {d}, lost before {d}\n", .{ case, at });
            try testing.expectEqual(@as(usize, @intFromBool(case == 1)), try hits(eng, "t", 1));
        }
    }
}

var short_vtable: std.Io.VTable = undefined;

fn shortRead(userdata: ?*anyopaque, file: std.Io.File, data: []const []u8, offset: u64) std.Io.File.ReadPositionalError!usize {
    const buf = data[0];
    return io.vtable.fileReadPositional(userdata, file, &.{buf[0..@min(buf.len, 5)]}, offset);
}

test "SONNY-8470: a read that returns less than was asked for is not the end of the log" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const eng = try Engine.init(io, alloc, tmp.dir);
        defer eng.deinit();
        for (1..4) |id| {
            try eng.indexDocument(id, &doc("t"));
            if (id == 1) try eng.flush();
        }
    }
    short_vtable = io.vtable.*;
    short_vtable.fileReadPositional = shortRead;
    const eng = try Engine.init(.{ .userdata = io.userdata, .vtable = &short_vtable }, alloc, tmp.dir);
    defer eng.deinit();
    for (1..4) |id| try testing.expectEqual(@as(usize, 1), try hits(eng, "t", id));
}
