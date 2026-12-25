// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! Regression tests for SONNY-8470: what an index with damaged or missing
//! files says, and what the ways to open it nevertheless change.

const std = @import("std");
const engine = @import("engine.zig");
const limits = @import("limits.zig");
const manifest = @import("manifest.zig");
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

fn flushed(dir: std.Io.Dir, count: u64) !void {
    const eng = try Engine.init(io, alloc, dir);
    defer eng.deinit();
    for (0..count) |i| {
        try eng.indexDocument(i + 1, &doc("t"));
        try eng.flush();
    }
}

/// The names and sizes of all files below `dir`, sorted. Owned.
fn listing(dir: std.Io.Dir) ![]u8 {
    var walked = try dir.openDir(io, ".", .{ .iterate = true });
    defer walked.close(io);
    var walker = try walked.walk(alloc);
    defer walker.deinit();
    var lines: std.ArrayList([]u8) = .empty;
    defer {
        for (lines.items) |l| alloc.free(l);
        lines.deinit(alloc);
    }
    while (try walker.next(io)) |e| {
        const size = if (e.kind == .file) (try walked.statFile(io, e.path, .{})).size else 0;
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "{s} {d}\n", .{ e.path, size }));
    }
    std.mem.sort([]u8, lines.items, {}, struct {
        fn less(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return std.mem.concat(alloc, u8, lines.items);
}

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

test "SONNY-8470: a damaged log is only cut on request, and a copy of it is kept" {
    for ([_]?[]const u8{ null, "test-hmac-key-32-bytes-padding!!" }) |key| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var ends: [3]u64 = undefined;
        {
            const eng = try Engine.initWithConfig(io, alloc, tmp.dir, .{ .hmac_key = key });
            defer eng.deinit();
            for (&ends, 1..) |*end, id| {
                try eng.indexDocument(id, &doc("t"));
                end.* = eng.wal_writer.offset;
            }
        }
        // The last byte of the second write.
        try helpers.flip(tmp.dir, log_path, ends[1] - 1);
        const damaged = try readLog(tmp.dir);
        defer alloc.free(damaged);
        try testing.expect(!(engine.EngineConfig{}).cut_damaged_log);
        try expectOpenError(if (key == null) error.WalCorrupted else error.HmacMismatch, tmp.dir, .{ .hmac_key = key });
        if (key != null) {
            const before = try listing(tmp.dir);
            defer alloc.free(before);
            // Nothing in the log fits: the key may be wrong.
            try expectOpenError(error.HmacMismatch, tmp.dir, .{ .hmac_key = "another-key-of-the-same-length!!", .cut_damaged_log = true });
            const after = try listing(tmp.dir);
            defer alloc.free(after);
            try testing.expectEqualStrings(before, after);
        }
        {
            const eng = try Engine.initWithConfig(io, alloc, tmp.dir, .{ .hmac_key = key, .cut_damaged_log = true });
            defer eng.deinit();
            try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 1));
            try testing.expectEqual(@as(usize, 0), try hits(eng, "t", 3));
            try eng.indexDocument(4, &doc("t"));
        }
        // With the option still set, a sound log makes no copy.
        for ([_]bool{ true, false }) |cut| {
            const eng = try Engine.initWithConfig(io, alloc, tmp.dir, .{ .hmac_key = key, .cut_damaged_log = cut });
            defer eng.deinit();
            for ([_]u64{ 1, 0, 0, 1 }, 1..) |n, id| try testing.expectEqual(n, try hits(eng, "t", id));
        }
        var dir = try tmp.dir.openDir(io, "wal", .{ .iterate = true });
        defer dir.close(io);
        var copies: usize = 0;
        var it = dir.iterate();
        while (try it.next(io)) |e| {
            if (std.mem.eql(u8, e.name, "fts.wal")) continue;
            copies += 1;
            try testing.expect(std.mem.startsWith(u8, e.name, "fts.wal.") and std.mem.endsWith(u8, e.name, ".damaged"));
            const copy = try dir.readFileAlloc(io, e.name, alloc, .unlimited);
            defer alloc.free(copy);
            try testing.expectEqualSlices(u8, damaged, copy);
        }
        try testing.expectEqual(@as(usize, 1), copies);
    }
}

test "SONNY-8470: salvage finds damaged postings when it opens" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try durability.twoSegments(tmp.dir, null);
    try helpers.flip(tmp.dir, "segments/seg_1/postings.bin", 9);
    const eng = try Engine.initWithConfig(io, alloc, tmp.dir, .{ .salvage = true });
    defer eng.deinit();
    try testing.expectEqual(@as(usize, 1), eng.left_out.items.len);
    try testing.expectEqual(@as(u64, 1), eng.left_out.items[0].id);
    try testing.expectEqual(error.ChecksumMismatch, eng.left_out.items[0].err);
    try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 2));
}

test "SONNY-8470: salvage changes no file" {
    const Case = enum { torn, damaged, no_log, no_wal_dir, no_segments_dir };
    for (std.enums.values(Case)) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        {
            const eng = try Engine.init(io, alloc, tmp.dir);
            defer eng.deinit();
            try eng.indexDocument(1, &doc("t"));
            try eng.flush();
            for (2..4) |id| try eng.indexDocument(id, &doc("t"));
        }
        const log = try readLog(tmp.dir);
        defer alloc.free(log);
        switch (case) {
            .torn => try tmp.dir.writeFile(io, .{ .sub_path = log_path, .data = log[0 .. log.len - 1] }),
            .damaged => try helpers.flip(tmp.dir, log_path, 30),
            .no_log => try tmp.dir.deleteFile(io, log_path),
            .no_wal_dir => try tmp.dir.deleteTree(io, "wal"),
            .no_segments_dir => try tmp.dir.deleteTree(io, "segments"),
        }
        const before = try listing(tmp.dir);
        defer alloc.free(before);
        {
            const eng = try Engine.initWithConfig(io, alloc, tmp.dir, .{ .salvage = true, .cut_damaged_log = case == .damaged });
            defer eng.deinit();
            try testing.expectEqual(@as(usize, @intFromBool(case != .no_segments_dir)), try hits(eng, "t", 1));
            try testing.expectEqual(@as(usize, @intFromBool(case == .torn or case == .no_segments_dir)), try hits(eng, "t", 2));
            try testing.expectError(error.SalvageReadOnly, eng.indexDocument(9, &doc("t")));
        }
        const after = try listing(tmp.dir);
        defer alloc.free(after);
        try testing.expectEqualStrings(before, after);
    }
}

test "SONNY-8470: an index without its newest manifest does not open as an older or an empty one" {
    // The slots that are lost, after how many flushes, with a write after the
    // last one or without.
    const Case = struct { flushes: u64, lost: []const []const u8 };
    for ([_]Case{
        .{ .flushes = 1, .lost = &.{"manifest.b"} },
        .{ .flushes = 2, .lost = &.{"manifest.a"} },
        .{ .flushes = 3, .lost = &.{"manifest.b"} },
        .{ .flushes = 2, .lost = &.{ "manifest.a", "manifest.b" } },
        .{ .flushes = 3, .lost = &.{ "manifest.a", "manifest.b" } },
    }) |case| for ([_]bool{ false, true }) |write_after| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try flushed(tmp.dir, case.flushes);
        if (write_after) {
            const eng = try Engine.init(io, alloc, tmp.dir);
            defer eng.deinit();
            try eng.indexDocument(50, &doc("t"));
        }
        for (case.lost) |name| try tmp.dir.deleteFile(io, name);
        errdefer std.debug.print("{d} flushes, {d} lost, write after: {}\n", .{ case.flushes, case.lost.len, write_after });
        const before = try listing(tmp.dir);
        defer alloc.free(before);
        try expectOpenError(error.ManifestCorrupt, tmp.dir, .{});
        const after = try listing(tmp.dir);
        defer alloc.free(after);
        try testing.expectEqualStrings(before, after);
    };
}

test "SONNY-8470: one damaged manifest and none beside it is not an empty index" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const eng = try Engine.init(io, alloc, tmp.dir);
        defer eng.deinit();
        for (1..3) |id| {
            try eng.indexDocument(id, &doc("t"));
            try eng.flush();
        }
        // One segment, seg_3, and manifest.b.
        try eng.compact();
    }
    try tmp.dir.deleteFile(io, "manifest.a");
    try helpers.flip(tmp.dir, "manifest.b", 9);
    try expectOpenError(error.ManifestCorrupt, tmp.dir, .{});
}

test "SONNY-8470: an index opens after a crash before the manifest of a flush was in place" {
    // The first flush and the second one; the segment complete or not.
    for ([_]u64{ 0, 1 }) |flushes| for ([_]bool{ true, false }) |complete| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const slot = if (flushes == 0) "manifest.b" else "manifest.a";
        {
            const eng = try Engine.init(io, alloc, tmp.dir);
            defer eng.deinit();
            if (flushes == 1) {
                try eng.indexDocument(1, &doc("t"));
                try eng.flush();
            }
            try eng.indexDocument(2, &doc("t"));
            try eng.deleteDocument(3);
            const log = try readLog(tmp.dir);
            defer alloc.free(log);
            try eng.flush();
            try tmp.dir.writeFile(io, .{ .sub_path = log_path, .data = log });
        }
        try tmp.dir.deleteFile(io, slot);
        if (!complete) {
            var name: [64]u8 = undefined;
            try tmp.dir.deleteFile(io, try std.fmt.bufPrint(&name, "segments/seg_{d}/terms.hash", .{flushes + 1}));
        }
        for (0..2) |_| {
            const eng = try Engine.init(io, alloc, tmp.dir);
            defer eng.deinit();
            try testing.expectEqual(@as(usize, @intCast(flushes)), try hits(eng, "t", 1));
            try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 2));
            try eng.flush();
        }
    };
}

test "SONNY-8470: new, cleanly closed and never flushed indexes open" {
    for (0..5) |flushes| for ([_]bool{ false, true }) |write_after| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try flushed(tmp.dir, flushes);
        for (0..2) |_| {
            const eng = try Engine.init(io, alloc, tmp.dir);
            defer eng.deinit();
            for (0..flushes) |i| try testing.expectEqual(@as(usize, 1), try hits(eng, "t", i + 1));
            if (write_after and try hits(eng, "t", 50) == 0) try eng.indexDocument(50, &doc("t"));
        }
    };
}

test "SONNY-8470: a counter that cannot go on is damage" {
    const top = std.math.maxInt(u64);
    for ([_]manifest.Manifest{ .{ .counter = top }, .{ .counter = 1, .last_checkpoint_lsn = top } }) |m| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try m.writeToFile(io, tmp.dir, "manifest.b", alloc);
        try expectOpenError(error.ManifestCorrupt, tmp.dir, .{});
    }
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const eng = try Engine.init(io, alloc, tmp.dir);
        defer eng.deinit();
        try eng.wal_writer.append(.{ .record_type = .begin, .txn_id = top });
    }
    try expectOpenError(error.WalCorrupted, tmp.dir, .{});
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
