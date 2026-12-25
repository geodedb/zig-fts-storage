// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! Regression tests for SONNY-8470: an index opens with everything that was
//! acknowledged, or not at all.

const std = @import("std");
const engine = @import("engine.zig");
const limits = @import("limits.zig");
const wal = @import("wal.zig");
const utils = @import("utils.zig");
const helpers = @import("sonny8470_test.zig");

const testing = std.testing;
const alloc = testing.allocator;
const Engine = engine.Engine;
const doc = helpers.doc;
const hits = helpers.hits;
const io = std.Io.Threaded.global_single_threaded.io();

const aead_key = "32-bytes-of-aes-gcm-key-PLEASE!!";

/// Two segments, with document 1 and document 2.
pub fn twoSegments(dir: std.Io.Dir, key: ?[]const u8) !void {
    const eng = try Engine.initWithConfig(io, alloc, dir, .{ .aead_key = key });
    defer eng.deinit();
    for (1..3) |id| {
        try eng.indexDocument(id, &doc("t"));
        try eng.flush();
    }
}

pub fn expectBoth(dir: std.Io.Dir, key: ?[]const u8) !void {
    const eng = try Engine.initWithConfig(io, alloc, dir, .{ .aead_key = key });
    defer eng.deinit();
    for (1..3) |id| try testing.expectEqual(@as(usize, 1), try hits(eng, "t", id));
}

pub fn expectOpenError(expected: anyerror, dir: std.Io.Dir, config: engine.EngineConfig) !void {
    if (Engine.initWithConfig(io, alloc, dir, config)) |eng| {
        eng.deinit();
        return error.TestExpectedError;
    } else |err| try testing.expectEqual(expected, err);
}

test "SONNY-8470: a wrong key is an error and leaves the segments where they are" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try twoSegments(tmp.dir, aead_key);
    try expectOpenError(error.AuthenticationFailed, tmp.dir, .{ .aead_key = "another-key-of-the-same-length!!" });
    try expectBoth(tmp.dir, aead_key);
}

test "SONNY-8470: an encrypted segment that is damaged or missing is an error and is not renamed" {
    const terms = "segments/seg_1/terms.hash";
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try twoSegments(tmp.dir, aead_key);

    try helpers.flip(tmp.dir, terms, 20);
    try expectOpenError(error.AuthenticationFailed, tmp.dir, .{ .aead_key = aead_key });
    try helpers.flip(tmp.dir, terms, 20);
    try expectBoth(tmp.dir, aead_key);

    const good = try tmp.dir.readFileAlloc(io, terms, alloc, .unlimited);
    defer alloc.free(good);
    try tmp.dir.writeFile(io, .{ .sub_path = terms, .data = good[0..10] });
    try expectOpenError(error.CiphertextTooShort, tmp.dir, .{ .aead_key = aead_key });
    try tmp.dir.writeFile(io, .{ .sub_path = terms, .data = good });
    try expectBoth(tmp.dir, aead_key);

    try tmp.dir.rename("segments/seg_1", tmp.dir, "elsewhere", io);
    try expectOpenError(error.FileNotFound, tmp.dir, .{ .aead_key = aead_key });
    try tmp.dir.rename("elsewhere", tmp.dir, "segments/seg_1", io);
    try expectBoth(tmp.dir, aead_key);
}

test "SONNY-8470: an index with segments that were set aside does not open until they are back" {
    for ([_]?[]const u8{ null, aead_key }) |key| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try twoSegments(tmp.dir, key);
        try tmp.dir.rename("segments/seg_1", tmp.dir, "segments/seg_1.corrupt", io);
        try expectOpenError(error.SegmentQuarantined, tmp.dir, .{ .aead_key = key });
        try tmp.dir.rename("segments/seg_1.corrupt", tmp.dir, "segments/seg_1", io);
        try expectBoth(tmp.dir, key);
        // Also one the manifest does not name any more.
        try tmp.dir.createDir(io, "segments/seg_9.corrupt", .default_dir);
        try expectOpenError(error.SegmentQuarantined, tmp.dir, .{ .aead_key = key });
    }
}

test "SONNY-8470: salvage leaves out damaged segments, lists them and writes nothing" {
    const terms = "segments/seg_1/terms.hash";
    for ([_]?[]const u8{ null, aead_key }) |key| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try twoSegments(tmp.dir, key);
        try testing.expect(!(engine.EngineConfig{}).salvage);
        const good = try tmp.dir.readFileAlloc(io, terms, alloc, .unlimited);
        defer alloc.free(good);
        try tmp.dir.writeFile(io, .{ .sub_path = terms, .data = good[0..10] });
        {
            const eng = try Engine.initWithConfig(io, alloc, tmp.dir, .{ .aead_key = key, .salvage = true });
            defer eng.deinit();
            try testing.expectEqual(@as(usize, 1), eng.left_out.items.len);
            try testing.expectEqual(@as(u64, 1), eng.left_out.items[0].id);
            try testing.expectEqual(@as(u64, 1), eng.left_out.items[0].doc_count);
            try testing.expectEqual(@as(usize, 0), try hits(eng, "t", 1));
            try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 2));
            try testing.expectError(error.SalvageReadOnly, eng.indexDocument(3, &doc("t")));
            try testing.expectError(error.SalvageReadOnly, eng.indexDocumentBatch(&.{.{ .doc_id = 3, .terms = &doc("t") }}));
            try testing.expectError(error.SalvageReadOnly, eng.deleteDocument(2));
            try testing.expectError(error.SalvageReadOnly, eng.flush());
            try testing.expectError(error.SalvageReadOnly, eng.compact());
        }
        try testing.expect(std.meta.isError(Engine.initWithConfig(io, alloc, tmp.dir, .{ .aead_key = key })));
        try tmp.dir.writeFile(io, .{ .sub_path = terms, .data = good });
        try expectBoth(tmp.dir, key);
    }
}

test "SONNY-8470: salvage does not open with a wrong key or segments that were set aside" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try twoSegments(tmp.dir, aead_key);
    try expectOpenError(error.AuthenticationFailed, tmp.dir, .{ .aead_key = "another-key-of-the-same-length!!", .salvage = true });
    try tmp.dir.rename("segments/seg_1", tmp.dir, "segments/seg_1.corrupt", io);
    try expectOpenError(error.SegmentQuarantined, tmp.dir, .{ .aead_key = aead_key, .salvage = true });
}

const hmac_key = "test-hmac-key-32-bytes-padding!!";
const log_path = helpers.log_path;
/// Of a log record without payload, with its HMAC.
const tagged_len = 25 + tag_len;
const tag_len = 32;

pub fn zero(dir: std.Io.Dir, path: []const u8, at: u64, comptime len: usize) !void {
    const f = try dir.openFile(io, path, .{ .mode = .read_write });
    defer f.close(io);
    try f.writePositionalAll(io, &[_]u8{0} ** len, at);
}

pub fn readLog(dir: std.Io.Dir) ![]u8 {
    return dir.readFileAlloc(io, log_path, alloc, .unlimited);
}

test "SONNY-8470: an interrupted last write is dropped with an HMAC key too" {
    // The tag that did not reach the disk: of BEGIN, the document, COMMIT.
    for (0..3) |which| for ([_]bool{ false, true }) |flushed| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var start: u64 = 0;
        var end: u64 = 0;
        {
            const eng = try Engine.initWithConfig(io, alloc, tmp.dir, .{ .hmac_key = hmac_key });
            defer eng.deinit();
            try eng.indexDocument(1, &doc("t"));
            if (flushed) try eng.flush();
            start = eng.wal_writer.offset;
            try eng.indexDocument(2, &doc("t"));
            end = eng.wal_writer.offset;
        }
        try zero(tmp.dir, log_path, switch (which) {
            0 => start + tagged_len - tag_len,
            1 => end - tagged_len - tag_len,
            else => end - tag_len,
        }, tag_len);
        for (0..2) |round| {
            const eng = try Engine.initWithConfig(io, alloc, tmp.dir, .{ .hmac_key = hmac_key });
            defer eng.deinit();
            try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 1));
            try testing.expectEqual(round, try hits(eng, "t", 2));
            if (round == 0) try eng.indexDocument(2, &doc("t"));
        }
    };
}

test "SONNY-8470: a wrong HMAC key, or a bad tag before a later write, is an error and leaves the log alone" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var first: u64 = 0;
    {
        const eng = try Engine.initWithConfig(io, alloc, tmp.dir, .{ .hmac_key = hmac_key });
        defer eng.deinit();
        try eng.indexDocument(1, &doc("t"));
        first = eng.wal_writer.offset;
    }
    // One write only: nothing in the log or a manifest proves the key.
    const single = try readLog(tmp.dir);
    defer alloc.free(single);
    try expectOpenError(error.HmacMismatch, tmp.dir, .{ .hmac_key = "another-key-of-the-same-length!!" });
    const after_single = try readLog(tmp.dir);
    defer alloc.free(after_single);
    try testing.expectEqualSlices(u8, single, after_single);
    {
        const eng = try Engine.initWithConfig(io, alloc, tmp.dir, .{ .hmac_key = hmac_key });
        defer eng.deinit();
        try eng.indexDocument(2, &doc("t"));
    }
    try zero(tmp.dir, log_path, first - tag_len, tag_len);
    const before = try readLog(tmp.dir);
    defer alloc.free(before);
    try expectOpenError(error.HmacMismatch, tmp.dir, .{ .hmac_key = hmac_key });
    const after = try readLog(tmp.dir);
    defer alloc.free(after);
    try testing.expectEqualSlices(u8, before, after);
}

test "SONNY-8470: the id of a deleted document is refused before anything is logged" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for (0..3) |round| {
        const eng = try Engine.init(io, alloc, tmp.dir);
        defer eng.deinit();
        if (round == 0) {
            try eng.indexDocument(1, &doc("t"));
            try eng.deleteDocument(1);
        }
        const offset = eng.wal_writer.offset;
        const txn = eng.next_txn_id.load(.monotonic);
        try testing.expectError(error.DocumentDeleted, eng.indexDocument(1, &doc("t")));
        try testing.expectError(error.DocumentDeleted, eng.indexDocumentBatch(&.{
            .{ .doc_id = 9, .terms = &doc("t") },
            .{ .doc_id = 1, .terms = &doc("t") },
        }));
        try testing.expectEqual(offset, eng.wal_writer.offset);
        try testing.expectEqual(txn, eng.next_txn_id.load(.monotonic));
        try testing.expectEqual(@as(usize, 0), try hits(eng, "t", 1));
        try testing.expectEqual(@as(usize, 0), try hits(eng, "t", 9));
        // The second round reads the delete from the log, the third from the segment.
        if (round == 1) {
            try eng.indexDocument(2, &doc("t"));
            try eng.flush();
        }
    }
}

test "SONNY-8470: a log of an earlier version that indexes a deleted document again opens as before" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const eng = try Engine.init(io, alloc, tmp.dir);
        defer eng.deinit();
        try eng.indexDocument(1, &doc("t"));
        try eng.deleteDocument(1);
        const txn = eng.next_txn_id.load(.monotonic);
        try eng.wal_writer.append(.{ .record_type = .begin, .txn_id = txn });
        // Term "t" at position 1.
        try eng.wal_writer.append(.{ .record_type = .index_doc, .txn_id = txn, .doc_id = 1, .payload = &.{ 1, 0, 't', 1, 0, 1 } });
        try eng.wal_writer.append(.{ .record_type = .commit, .txn_id = txn });
        try eng.indexDocument(2, &doc("t"));
    }
    for (0..2) |_| {
        const eng = try Engine.init(io, alloc, tmp.dir);
        defer eng.deinit();
        try testing.expectEqual(@as(usize, 0), try hits(eng, "t", 1));
        try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 2));
        try testing.expect(eng.all_tombstones.contains(1));
        try eng.flush();
    }
}

fn setReplayCap(cap: u64) void {
    engine.test_replay_cap = cap;
}

test "SONNY-8470: the log is flushed before it is longer than replay accepts" {
    defer setReplayCap(limits.MAX_WAL_REPLAY_AGGREGATE_BYTES);
    const term = "x" ** 100;
    for ([_]bool{ false, true }) |batch| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        setReplayCap(1000);
        {
            const eng = try Engine.init(io, alloc, tmp.dir);
            defer eng.deinit();
            eng.test_flush_bytes = 500;
            for (1..31) |id| {
                if (batch) {
                    try eng.indexDocumentBatch(&.{.{ .doc_id = id, .terms = &doc(term) }});
                } else try eng.indexDocument(id, &doc(term));
                try testing.expect(eng.wal_writer.offset < 1000);
            }
        }
        const eng = try Engine.init(io, alloc, tmp.dir);
        defer eng.deinit();
        for (1..31) |id| try testing.expectEqual(@as(usize, 1), try hits(eng, term, id));
    }
}

test "SONNY-8470: a batch that replay might not accept is refused before anything is logged" {
    defer setReplayCap(limits.MAX_WAL_REPLAY_AGGREGATE_BYTES);
    const term = "x" ** 100;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    setReplayCap(1000);
    const eng = try Engine.init(io, alloc, tmp.dir);
    defer eng.deinit();
    eng.test_flush_bytes = 500;
    var docs: [5]engine.DocBatch = undefined;
    for (&docs, 1..) |*d, id| d.* = .{ .doc_id = id, .terms = &doc(term) };
    try testing.expectError(error.BatchTooLarge, eng.indexDocumentBatch(&docs));
    try testing.expectEqual(@as(u64, 0), eng.wal_writer.offset);
    try eng.indexDocumentBatch(docs[0..4]);
}

test "SONNY-8470: records a manifest covers do not count towards the replay limit" {
    defer setReplayCap(limits.MAX_WAL_REPLAY_AGGREGATE_BYTES);
    const term = "x" ** 100;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const eng = try Engine.init(io, alloc, tmp.dir);
        defer eng.deinit();
        for (1..21) |id| try eng.indexDocument(id, &doc(term));
        const log = try readLog(tmp.dir);
        defer alloc.free(log);
        try eng.flush();
        // As if the log could not be cut after the flush.
        try eng.wal_file.writePositionalAll(io, log, 0);
        eng.wal_writer.offset = log.len;
        try eng.indexDocument(21, &doc(term));
    }
    setReplayCap(1000);
    const eng = try Engine.init(io, alloc, tmp.dir);
    defer eng.deinit();
    for (1..22) |id| try testing.expectEqual(@as(usize, 1), try hits(eng, term, id));
    try eng.indexDocument(22, &doc(term));
}

test "SONNY-8470: a failed write that cannot be taken back durably stops further writes" {
    const Write = enum { index, batch, delete };
    for ([_]Write{ .index, .batch, .delete }) |kind| for (1..3) |failures| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        {
            const eng = try Engine.init(io, alloc, tmp.dir);
            defer eng.deinit();
            try eng.indexDocument(1, &doc("t"));
            const before = eng.wal_writer.offset;
            eng.wal_writer.test_fail_syncs = failures;
            try testing.expectError(error.InputOutput, switch (kind) {
                .index => eng.indexDocument(2, &doc("t")),
                .batch => eng.indexDocumentBatch(&.{.{ .doc_id = 2, .terms = &doc("t") }}),
                .delete => eng.deleteDocument(1),
            });
            // The write's own sync, and the one that takes it back.
            try testing.expectEqual(@as(usize, 0), eng.wal_writer.test_fail_syncs);
            try testing.expectEqual(before, eng.wal_writer.offset);
            if (failures == 2) {
                try testing.expectError(error.ReopenRequired, eng.indexDocument(3, &doc("t")));
            } else try eng.indexDocument(3, &doc("t"));
        }
        const eng = try Engine.init(io, alloc, tmp.dir);
        defer eng.deinit();
        try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 1));
        try testing.expectEqual(@as(usize, 0), try hits(eng, "t", 2));
        try testing.expectEqual(2 - failures, try hits(eng, "t", 3));
    };
}

/// A BEGIN record as text of a document could contain it.
pub fn beginRecord(tag: u64) [25]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(alloc);
    const rec = wal.WalRecord{ .record_type = .begin, .txn_id = std.math.maxInt(u64), .doc_id = tag };
    rec.serializeInto(alloc, &buf) catch unreachable;
    return buf.items[0..25].*;
}

test "SONNY-8470: the text of a document does not turn an interrupted write into damage" {
    // With one document in the log before it, or none.
    for (0..2) |before| for ([_]u64{ 0, 7 }) |tag| {
        const text = beginRecord(tag);
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var end: u64 = 0;
        {
            const eng = try Engine.init(io, alloc, tmp.dir);
            defer eng.deinit();
            if (before == 1) try eng.indexDocument(1, &doc("t"));
            try eng.indexDocument(2, &doc(&text));
            end = eng.wal_writer.offset;
        }
        // The checksum of the document's record.
        try zero(tmp.dir, log_path, end - 25 - 4, 4);
        const eng = try Engine.init(io, alloc, tmp.dir);
        defer eng.deinit();
        try testing.expectEqual(before, try hits(eng, "t", 1));
        try testing.expectEqual(@as(usize, 0), try hits(eng, &text, 2));
    };
}

test "SONNY-8470: damage before a later write is found in logs of earlier versions and mixed ones" {
    // Which of three writes carry the 0 of earlier versions.
    for (0..8) |old| for (0..2) |damaged| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var ends: [3]u64 = undefined;
        {
            const eng = try Engine.init(io, alloc, tmp.dir);
            defer eng.deinit();
            const tag = eng.wal_writer.begin_tag;
            for (&ends, 0..) |*end, i| {
                eng.wal_writer.begin_tag = if (old >> @intCast(i) & 1 == 1) 0 else tag;
                try eng.indexDocument(i + 1, &doc("t"));
                end.* = eng.wal_writer.offset;
            }
        }
        // The checksum of the document's record.
        try zero(tmp.dir, log_path, ends[damaged] - 25 - 4, 4);
        try expectOpenError(error.WalCorrupted, tmp.dir, .{});
    };
}

test "SONNY-8470: one log keeps one tag, and an emptied one gets another" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var tag: u64 = 0;
    {
        const eng = try Engine.init(io, alloc, tmp.dir);
        defer eng.deinit();
        tag = eng.wal_writer.begin_tag;
        try testing.expect(tag != 0);
        try eng.indexDocument(1, &doc("t"));
    }
    const eng = try Engine.init(io, alloc, tmp.dir);
    defer eng.deinit();
    try testing.expectEqual(tag, eng.wal_writer.begin_tag);
    try eng.flush();
    try testing.expect(eng.wal_writer.begin_tag != tag);
    try testing.expect(eng.wal_writer.begin_tag != 0);
}

test "SONNY-8470: an HMAC that cannot be computed fails the open and changes nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    defer utils.test_fail_hmac = null;
    {
        const eng = try Engine.initWithConfig(io, alloc, tmp.dir, .{ .hmac_key = hmac_key });
        defer eng.deinit();
        // Two manifests, and two documents in the log.
        for (1..5) |id| {
            try eng.indexDocument(id, &doc("t"));
            if (id < 3) try eng.flush();
        }
    }
    const before = try readLog(tmp.dir);
    defer alloc.free(before);
    // Each call an open makes: two manifests, then six records.
    for (0..8) |call| {
        utils.test_fail_hmac = call;
        try expectOpenError(error.HmacUnavailable, tmp.dir, .{ .hmac_key = hmac_key });
        try testing.expectEqual(null, utils.test_fail_hmac);
        const after = try readLog(tmp.dir);
        defer alloc.free(after);
        try testing.expectEqualSlices(u8, before, after);
    }
    const eng = try Engine.initWithConfig(io, alloc, tmp.dir, .{ .hmac_key = hmac_key });
    defer eng.deinit();
    for (1..5) |id| try testing.expectEqual(@as(usize, 1), try hits(eng, "t", id));
}

test "SONNY-8470: an HMAC that cannot be computed does not make damage an interrupted write" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    defer utils.test_fail_hmac = null;
    var first: u64 = 0;
    {
        const eng = try Engine.initWithConfig(io, alloc, tmp.dir, .{ .hmac_key = hmac_key });
        defer eng.deinit();
        try eng.indexDocument(1, &doc("t"));
        first = eng.wal_writer.offset;
        try eng.indexDocument(2, &doc("t"));
    }
    // The tag of the first COMMIT; the search for a later write needs an HMAC.
    try zero(tmp.dir, log_path, first - tag_len, tag_len);
    const before = try readLog(tmp.dir);
    defer alloc.free(before);
    utils.test_fail_hmac = 3;
    try expectOpenError(error.HmacUnavailable, tmp.dir, .{ .hmac_key = hmac_key });
    const after = try readLog(tmp.dir);
    defer alloc.free(after);
    try testing.expectEqualSlices(u8, before, after);
}
