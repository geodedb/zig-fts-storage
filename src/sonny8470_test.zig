// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! Regression tests for SONNY-8470: memory ownership on error paths, and
//! what the engine keeps when a write, a flush or a reopen fails.

const std = @import("std");
const engine = @import("engine.zig");
const limits = @import("limits.zig");
const manifest = @import("manifest.zig");
const search = @import("search.zig");
const segment = @import("segment.zig");
const utils = @import("utils.zig");
const wal = @import("wal.zig");

const testing = std.testing;
const alloc = testing.allocator;
const Engine = engine.Engine;
const TermPosting = engine.TermPosting;
const io = std.Io.Threaded.global_single_threaded.io();

const one = [_]u32{1};

pub fn doc(term: []const u8) [1]TermPosting {
    return .{.{ .term = term, .positions = &one }};
}

/// How often `term` matches `doc_id`.
pub fn hits(eng: *Engine, term: []const u8, doc_id: u64) !usize {
    var it = try search.TermIterator.init(alloc, eng, term);
    defer it.deinit();
    var n: usize = 0;
    while (try it.next()) |m| {
        if (m.doc_id == doc_id) n += 1;
    }
    return n;
}

/// Makes every write to the engine's log fail, until restored.
pub const ReadOnlyWal = struct {
    good: std.Io.File,

    pub fn install(eng: *Engine) !ReadOnlyWal {
        const good = eng.wal_file;
        const bad = try eng.wal_dir.openFile(io, "fts.wal", .{});
        eng.wal_file = bad;
        eng.wal_writer.file = bad;
        return .{ .good = good };
    }

    pub fn restore(self: ReadOnlyWal, eng: *Engine) void {
        eng.wal_file.close(io);
        eng.wal_file = self.good;
        eng.wal_writer.file = self.good;
    }
};

/// Makes every flush fail, until restored: its directory is gone.
const NoSegmentDir = struct {
    good: std.Io.Dir,

    fn install(eng: *Engine, dir: std.Io.Dir) !NoSegmentDir {
        try dir.createDir(io, "gone", .default_dir);
        const gone = try dir.openDir(io, "gone", .{});
        try dir.deleteDir(io, "gone");
        const good = eng.seg_dir;
        eng.seg_dir = gone;
        return .{ .good = good };
    }

    fn restore(self: NoSegmentDir, eng: *Engine) void {
        eng.seg_dir.close(io);
        eng.seg_dir = self.good;
    }
};

test "SONNY-8470: a delete is in memory and in the log what it returned, also when the automatic flush fails" {
    for ([_]bool{ false, true }) |recovers| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var left: usize = 1;
        {
            const eng = try Engine.init(io, alloc, tmp.dir);
            defer eng.deinit();
            try eng.indexDocument(1, &doc("t"));
            try eng.indexDocument(2, &doc("t"));
            eng.test_flush_docs = 2;
            const no_dir = try NoSegmentDir.install(eng, tmp.dir);
            {
                defer no_dir.restore(eng);
                if (eng.deleteDocument(1)) |_| {
                    left = 0;
                } else |_| {}
                try testing.expectEqual(left, try hits(eng, "t", 1));
            }
            if (recovers) {
                try eng.deleteDocument(1);
                left = 0;
                try testing.expectEqual(left, try hits(eng, "t", 1));
            }
        }
        const eng = try Engine.init(io, alloc, tmp.dir);
        defer eng.deinit();
        try testing.expectEqual(left, try hits(eng, "t", 1));
        try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 2));
    }
}

test "SONNY-8470: a logged delete stays when the flush after it fails" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const eng = try Engine.init(io, alloc, tmp.dir);
        defer eng.deinit();
        try eng.indexDocument(1, &doc("t"));
        try eng.indexDocument(2, &doc("t"));
        try eng.deleteDocument(1);
        const no_dir = try NoSegmentDir.install(eng, tmp.dir);
        defer no_dir.restore(eng);
        eng.test_flush_docs = 2;
        try testing.expect(std.meta.isError(eng.flush()));
        try testing.expect(std.meta.isError(eng.indexDocument(3, &doc("t"))));
    }
    const eng = try Engine.init(io, alloc, tmp.dir);
    defer eng.deinit();
    try testing.expectEqual(@as(usize, 0), try hits(eng, "t", 1));
    try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 2));
}

test "SONNY-8470: a write succeeds when the automatic flush after it fails, and the next one waits for the flush" {
    for ([_]bool{ false, true }) |batch| for ([_]bool{ false, true }) |recovers| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        {
            const eng = try Engine.init(io, alloc, tmp.dir);
            defer eng.deinit();
            eng.test_flush_docs = 2;
            if (!batch) try eng.indexDocument(1, &doc("t"));
            const no_dir = try NoSegmentDir.install(eng, tmp.dir);
            {
                defer no_dir.restore(eng);
                if (batch) {
                    try eng.indexDocumentBatch(&.{ .{ .doc_id = 1, .terms = &doc("t") }, .{ .doc_id = 2, .terms = &doc("t") } });
                } else {
                    try eng.indexDocument(2, &doc("t"));
                }
                const logged = eng.wal_writer.offset;
                for (0..2) |_| {
                    try testing.expect(std.meta.isError(eng.indexDocument(3, &doc("t"))));
                    try testing.expect(std.meta.isError(eng.indexDocumentBatch(&.{.{ .doc_id = 3, .terms = &doc("t") }})));
                    try testing.expect(std.meta.isError(eng.deleteDocument(1)));
                    try testing.expect(std.meta.isError(eng.flush()));
                }
                try testing.expectEqual(logged, eng.wal_writer.offset);
                try testing.expectEqual(@as(u64, 2), eng.memtable.total_docs);
            }
            // The flush comes first; the write after it is only in the log.
            if (recovers) {
                try eng.indexDocument(3, &doc("t"));
                try testing.expectEqual(@as(u64, 2), eng.current_manifest.total_docs);
                try testing.expectEqual(@as(u64, 1), eng.memtable.total_docs);
            }
        }
        const eng = try Engine.init(io, alloc, tmp.dir);
        defer eng.deinit();
        try eng.flush();
        const docs: u64 = if (recovers) 3 else 2;
        try testing.expectEqual(docs, eng.current_manifest.total_docs);
        for (1..4) |id| try testing.expectEqual(@as(usize, if (id <= docs) 1 else 0), try hits(eng, "t", id));
    };
}

test "SONNY-8470: a write that runs out of memory after it was logged is not there after a reopen" {
    var fail_at: usize = 0;
    while (fail_at < 100) : (fail_at += 1) {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var fa = testing.FailingAllocator.init(alloc, .{});
        var failed = false;
        {
            const eng = try Engine.init(io, fa.allocator(), tmp.dir);
            defer eng.deinit();
            try eng.indexDocument(1, &doc("t"));
            fa.fail_index = fa.alloc_index + fail_at;
            eng.indexDocumentBatch(&.{ .{ .doc_id = 2, .terms = &doc("u") }, .{ .doc_id = 3, .terms = &doc("v") } }) catch {
                failed = true;
            };
            fa.fail_index = std.math.maxInt(usize);
        }
        const eng = try Engine.init(io, alloc, tmp.dir);
        defer eng.deinit();
        try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 1));
        const n: usize = if (failed) 0 else 1;
        try testing.expectEqual(n, try hits(eng, "u", 2));
        try testing.expectEqual(n, try hits(eng, "v", 3));
        if (!failed) break;
    }
    try testing.expect(fail_at > 2 and fail_at < 100);
}

test "SONNY-8470: documents indexed in any id order are flushed and read back" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const ids = [_]u64{ 9, 3, std.math.maxInt(u64), 0, 3, 7 };
    {
        const eng = try Engine.init(io, alloc, tmp.dir);
        defer eng.deinit();
        for (ids) |id| try eng.indexDocument(id, &doc("t"));
        try eng.flush();
        try eng.indexDocument(5, &doc("t"));
        try eng.flush();
        try eng.compact();
    }
    const eng = try Engine.init(io, alloc, tmp.dir);
    defer eng.deinit();
    for ([_]u64{ 0, 5, 7, 9, std.math.maxInt(u64) }) |id| try testing.expectEqual(@as(usize, 1), try hits(eng, "t", id));
    try testing.expect(try hits(eng, "t", 3) > 0);
}

test "SONNY-8470: compact keeps the deletes that are not flushed yet" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const eng = try Engine.init(io, alloc, tmp.dir);
    defer eng.deinit();
    for (1..3) |id| {
        try eng.indexDocument(id, &doc("t"));
        try eng.flush();
    }
    try eng.indexDocument(3, &doc("t"));
    try eng.deleteDocument(3);
    try eng.compact();
    try testing.expectEqual(@as(usize, 0), try hits(eng, "t", 3));
    try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 1));
}

test "SONNY-8470: a document larger than a log record may be is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const eng = try Engine.init(io, alloc, tmp.dir);
        defer eng.deinit();
        const term = try alloc.alloc(u8, limits.MAX_TERM_LEN);
        defer alloc.free(term);
        @memset(term, 'a');
        const big = try alloc.alloc(TermPosting, limits.MAX_WAL_PAYLOAD_BYTES / limits.MAX_TERM_LEN + 1);
        defer alloc.free(big);
        @memset(big, .{ .term = term, .positions = &one });
        try testing.expectError(error.PayloadTooLarge, eng.indexDocument(1, big));
        try eng.indexDocument(2, &doc("t"));
    }
    const eng = try Engine.init(io, alloc, tmp.dir);
    defer eng.deinit();
    try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 2));
}

test "SONNY-8470: a delete that could not be logged does not take effect" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const eng = try Engine.init(io, alloc, tmp.dir);
    defer eng.deinit();
    try eng.indexDocument(1, &doc("t"));
    const ro = try ReadOnlyWal.install(eng);
    const res = eng.deleteDocument(1);
    ro.restore(eng);
    try testing.expect(std.meta.isError(res));
    try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 1));
}

test "SONNY-8470: a batch that failed does not come back in part" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const eng = try Engine.init(io, alloc, tmp.dir);
        defer eng.deinit();
        // Passes the limit checks, does not fit the log's u16 count.
        const many = try alloc.alloc(u32, std.math.maxInt(u16) + 1);
        defer alloc.free(many);
        @memset(many, 1);
        try testing.expect(std.meta.isError(eng.indexDocumentBatch(&.{
            .{ .doc_id = 1, .terms = &doc("t") },
            .{ .doc_id = 2, .terms = &.{.{ .term = "t", .positions = many }} },
        })));
        try eng.indexDocument(3, &doc("t"));
    }
    const eng = try Engine.init(io, alloc, tmp.dir);
    defer eng.deinit();
    try testing.expectEqual(@as(usize, 0), try hits(eng, "t", 1));
    try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 3));
}

test "SONNY-8470: a flush whose log cannot be reset neither fails twice over nor repeats documents" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const eng = try Engine.init(io, alloc, tmp.dir);
        defer eng.deinit();
        try eng.indexDocument(1, &doc("t"));
        // The log can no longer be created again, nor truncated.
        const ro = try ReadOnlyWal.install(eng);
        try eng.wal_dir.deleteFile(io, "fts.wal");
        try eng.wal_dir.createDir(io, "fts.wal", .default_dir);
        const res = eng.flush();
        try eng.wal_dir.deleteDir(io, "fts.wal");
        ro.restore(eng);
        res catch {};
        try eng.flush();
        try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 1));
    }
    const eng = try Engine.init(io, alloc, tmp.dir);
    defer eng.deinit();
    try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 1));
    try testing.expectEqual(@as(u64, 1), eng.current_manifest.total_docs);
}

test "SONNY-8470: a flush that runs out of memory loses and repeats nothing" {
    var fail_at: usize = 0;
    while (fail_at < 400) : (fail_at += 1) {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var fa = testing.FailingAllocator.init(alloc, .{});
        var failed = false;
        {
            const eng = try Engine.init(io, fa.allocator(), tmp.dir);
            defer eng.deinit();
            try eng.indexDocument(1, &doc("t"));
            try eng.indexDocument(2, &doc("u"));
            fa.fail_index = fa.alloc_index + fail_at;
            eng.flush() catch {
                failed = true;
            };
            fa.fail_index = std.math.maxInt(usize);
            try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 1));
            try eng.flush();
            try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 1));
        }
        const eng = try Engine.init(io, alloc, tmp.dir);
        defer eng.deinit();
        try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 1));
        try testing.expectEqual(@as(usize, 1), try hits(eng, "u", 2));
        if (!failed) break;
    }
    try testing.expect(fail_at > 5 and fail_at < 400);
}

test "SONNY-8470: a compaction that runs out of memory keeps every document" {
    var fail_at: usize = 0;
    while (fail_at < 400) : (fail_at += 1) {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var fa = testing.FailingAllocator.init(alloc, .{});
        const eng = try Engine.init(io, fa.allocator(), tmp.dir);
        defer eng.deinit();
        for (1..3) |id| {
            try eng.indexDocument(id, &doc("t"));
            try eng.flush();
        }
        fa.fail_index = fa.alloc_index + fail_at;
        const res = eng.compact();
        fa.fail_index = std.math.maxInt(usize);
        for (1..3) |id| try testing.expectEqual(@as(usize, 1), try hits(eng, "t", id));
        if (res) |_| break else |_| {}
    }
    try testing.expect(fail_at > 5 and fail_at < 400);
}

test "SONNY-8470: a document logged but not held in memory is not dropped by a flush" {
    var fail_at: usize = 0;
    var lost: usize = 0;
    while (fail_at < 100) : (fail_at += 1) {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var fa = testing.FailingAllocator.init(alloc, .{});
        var indexed = false;
        var logged = false;
        {
            const eng = try Engine.init(io, fa.allocator(), tmp.dir);
            defer eng.deinit();
            const before = eng.wal_writer.offset;
            fa.fail_index = fa.alloc_index + fail_at;
            if (eng.indexDocument(1, &.{ doc("t")[0], doc("u")[0] })) |_| {
                indexed = true;
            } else |_| {}
            fa.fail_index = std.math.maxInt(usize);
            logged = eng.wal_writer.offset > before;
            eng.flush() catch {};
        }
        const eng = try Engine.init(io, alloc, tmp.dir);
        defer eng.deinit();
        const n = try hits(eng, "t", 1) + try hits(eng, "u", 1);
        if (n != if (logged) @as(usize, 2) else 0) lost += 1;
        if (indexed) break;
    }
    try testing.expectEqual(@as(usize, 0), lost);
    try testing.expect(fail_at > 2 and fail_at < 100);
}

test "SONNY-8470: running out of memory at open neither drops a flush nor sets a segment aside" {
    const key = "32-bytes-of-aes-gcm-key-PLEASE!!";
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const eng = try Engine.initWithConfig(io, alloc, tmp.dir, .{ .aead_key = key });
        defer eng.deinit();
        for (1..3) |id| {
            try eng.indexDocument(id, &doc("t"));
            try eng.flush();
        }
    }
    var fail_at: usize = 0;
    while (fail_at < 400) : (fail_at += 1) {
        var fa = testing.FailingAllocator.init(alloc, .{ .fail_index = fail_at });
        const eng = Engine.initWithConfig(io, fa.allocator(), tmp.dir, .{ .aead_key = key }) catch continue;
        defer eng.deinit();
        fa.fail_index = std.math.maxInt(usize);
        try testing.expectEqual(@as(u64, 2), eng.current_manifest.counter);
        try testing.expectEqual(@as(usize, 2), eng.segments.items.len);
        break;
    }
    try testing.expect(fail_at > 5 and fail_at < 400);
}

test "SONNY-8470: a damaged newest manifest is an error, not the state before it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const eng = try Engine.init(io, alloc, tmp.dir);
        defer eng.deinit();
        for (1..3) |id| {
            try eng.indexDocument(id, &doc("t"));
            try eng.flush();
        }
    }
    {
        const f = try tmp.dir.openFile(io, "manifest.a", .{ .mode = .read_write });
        defer f.close(io);
        try f.writePositionalAll(io, &.{0xFF}, (try f.stat(io)).size - 1);
    }
    if (Engine.init(io, alloc, tmp.dir)) |eng| {
        defer eng.deinit();
        try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 2));
    } else |err| try testing.expectEqual(error.ManifestCorrupt, err);
}

test "SONNY-8470: a segment file that is missing is an error" {
    for ([_][]const u8{ "terms.hash", "tombstones.bin" }) |name| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        {
            const eng = try Engine.init(io, alloc, tmp.dir);
            defer eng.deinit();
            try eng.indexDocument(1, &doc("t"));
            try eng.deleteDocument(2);
            try eng.flush();
        }
        var dir = try tmp.dir.openDir(io, "segments/seg_1", .{});
        defer dir.close(io);
        try dir.deleteFile(io, name);
        if (Engine.init(io, alloc, tmp.dir)) |eng| {
            eng.deinit();
            return error.TestExpectedError;
        } else |_| {}
    }
}

test "SONNY-8470: a segment that names something twice is an error" {
    const cases = [_]struct { name: []const u8, entry: usize }{
        .{ .name = "tombstones.bin", .entry = 8 },
        .{ .name = "norms.bin", .entry = 12 },
        .{ .name = "terms.hash", .entry = 2 + 1 + 24 },
    };
    for (cases) |c| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var mt = segment.Memtable.init(alloc);
        defer mt.deinit();
        for ([_][]const u8{ "a", "b" }, 1..) |t, id| {
            try mt.addPosting(t, id, &one);
            try mt.addTombstone(id);
        }
        var w = segment.SegmentWriter{ .io = io, .dir = tmp.dir, .allocator = alloc, .segment_id = 1 };
        try w.writeMemtable(&mt);
        var dir = try tmp.dir.openDir(io, "seg_1", .{});
        defer dir.close(io);
        const f = try dir.openFile(io, c.name, .{ .mode = .read_write });
        defer f.close(io);
        var buf: [256]u8 = undefined;
        const n = try f.readPositionalAll(io, &buf, 0);
        // Envelope 8, count 4, then the entries; the checksum is made valid.
        @memcpy(buf[12 + c.entry ..][0..c.entry], buf[12..][0..c.entry]);
        std.mem.writeInt(u32, buf[n - 4 ..][0..4], utils.hashCrc32c(buf[0 .. n - 4]), .little);
        try f.writePositionalAll(io, buf[0..n], 0);
        try testing.expectError(error.InvalidData, segment.SegmentReader.init(io, alloc, tmp.dir, 1));
    }
}

/// XOR one byte of a file.
pub fn flip(dir: std.Io.Dir, path: []const u8, at: u64) !void {
    const f = try dir.openFile(io, path, .{ .mode = .read_write });
    defer f.close(io);
    var b: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 1), try f.readPositionalAll(io, &b, at));
    b[0] ^= 0x10;
    try f.writePositionalAll(io, &b, at);
}

test "SONNY-8470: damaged postings are an error, not other results" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const eng = try Engine.init(io, alloc, tmp.dir);
        defer eng.deinit();
        for (1..4) |id| try eng.indexDocument(id, &doc("t"));
        try eng.flush();
        try eng.indexDocument(4, &doc("t"));
        try eng.flush();
    }
    const path = "segments/seg_1/postings.bin";
    const size = (try tmp.dir.statFile(io, path, .{})).size;
    // Payload and checksum; the header is checked at open.
    for (8..size) |at| {
        try flip(tmp.dir, path, at);
        {
            const eng = try Engine.init(io, alloc, tmp.dir);
            defer eng.deinit();
            for (0..2) |_| try testing.expectError(error.ChecksumMismatch, hits(eng, "t", 2));
            // Nor is it copied into a new segment.
            try testing.expect(std.meta.isError(eng.compact()));
        }
        try flip(tmp.dir, path, at);
    }
    const eng = try Engine.init(io, alloc, tmp.dir);
    defer eng.deinit();
    for (1..5) |id| try testing.expectEqual(@as(usize, 1), try hits(eng, "t", id));
}

pub const log_path = "wal/fts.wal";

/// Write `log` with the byte at `at` damaged.
fn putDamaged(dir: std.Io.Dir, log: []u8, at: usize) !void {
    log[at] ^= 0x10;
    defer log[at] ^= 0x10;
    try dir.writeFile(io, .{ .sub_path = log_path, .data = log });
}

test "SONNY-8470: damage in the log before a later write is an error and leaves the log alone" {
    for ([_]?[]const u8{ null, "test-hmac-key-32-bytes-padding!!" }) |key| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var synced: usize = 0;
        {
            const eng = try Engine.initWithConfig(io, alloc, tmp.dir, .{ .hmac_key = key });
            defer eng.deinit();
            try eng.indexDocument(1, &doc("t"));
            try eng.indexDocumentBatch(&.{ .{ .doc_id = 2, .terms = &doc("t") }, .{ .doc_id = 3, .terms = &doc("t") } });
            try eng.deleteDocument(1);
            synced = @intCast(eng.wal_writer.offset);
            try eng.indexDocument(4, &doc("t"));
        }
        const log = try tmp.dir.readFileAlloc(io, log_path, alloc, .unlimited);
        defer alloc.free(log);
        // Every byte of a document, a batch and a delete, lengths included.
        for (0..synced) |at| {
            try putDamaged(tmp.dir, log, at);
            const before = try tmp.dir.readFileAlloc(io, log_path, alloc, .unlimited);
            defer alloc.free(before);
            if (Engine.initWithConfig(io, alloc, tmp.dir, .{ .hmac_key = key })) |eng| {
                eng.deinit();
                return error.TestExpectedError;
            } else |err| {
                if (key == null) try testing.expectEqual(error.WalCorrupted, err);
            }
            const after = try tmp.dir.readFileAlloc(io, log_path, alloc, .unlimited);
            defer alloc.free(after);
            try testing.expectEqualSlices(u8, before, after);
        }
    }
}

test "SONNY-8470: an interrupted last write is cut off, whichever part of it is missing" {
    const Last = enum { document, batch, delete };
    for ([_]Last{ .document, .batch, .delete }) |last| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var synced: usize = 0;
        {
            const eng = try Engine.init(io, alloc, tmp.dir);
            defer eng.deinit();
            try eng.indexDocument(1, &doc("t"));
            synced = @intCast(eng.wal_writer.offset);
            switch (last) {
                .document => try eng.indexDocument(2, &doc("t")),
                .batch => try eng.indexDocumentBatch(&.{ .{ .doc_id = 2, .terms = &doc("t") }, .{ .doc_id = 3, .terms = &doc("t") } }),
                .delete => try eng.deleteDocument(1),
            }
        }
        const log = try tmp.dir.readFileAlloc(io, log_path, alloc, .unlimited);
        defer alloc.free(log);
        // Its begin, its record and its commit; what follows stays valid.
        for (synced..log.len) |at| {
            try putDamaged(tmp.dir, log, at);
            {
                const eng = try Engine.init(io, alloc, tmp.dir);
                defer eng.deinit();
                try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 1));
                switch (last) {
                    .document => try testing.expectEqual(@as(usize, 0), try hits(eng, "t", 2)),
                    // Documents before the damage may stay, never later ones.
                    .batch => try testing.expectEqual(@as(usize, 0), try hits(eng, "t", 3)),
                    .delete => {},
                }
                try eng.indexDocument(9, &doc("t"));
            }
            const eng = try Engine.init(io, alloc, tmp.dir);
            defer eng.deinit();
            try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 1));
            try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 9));
        }
        for (synced + 1..log.len) |len| {
            try tmp.dir.writeFile(io, .{ .sub_path = log_path, .data = log[0..len] });
            const eng = try Engine.init(io, alloc, tmp.dir);
            defer eng.deinit();
            try testing.expectEqual(@as(usize, 1), try hits(eng, "t", 1));
        }
    }
}

test "SONNY-8470: varints round-trip" {
    var prng = std.Random.DefaultPrng.init(8470);
    const r = prng.random();
    var buf: [10]u8 = undefined;
    for (0..20_000) |i| {
        const v: u64 = switch (i) {
            0 => 0,
            1 => std.math.maxInt(u64),
            2...65 => @as(u64, 1) << @intCast(i - 2),
            66...129 => (@as(u64, 1) << @intCast(i - 66)) - 1,
            else => r.int(u64) >> r.int(u6),
        };
        const n = try utils.writeVarInt(&buf, v);
        const got = try utils.readVarInt(buf[0..n]);
        try testing.expectEqual(v, got.val);
        try testing.expectEqual(n, got.bytes_read);
    }
}

test "SONNY-8470: log records and manifests round-trip" {
    var prng = std.Random.DefaultPrng.init(8471);
    const r = prng.random();
    var payload: [300]u8 = undefined;
    const extremes = [_]u64{ 0, 1, std.math.maxInt(u32), std.math.maxInt(i64), std.math.maxInt(u64) };
    for (0..500) |i| {
        r.bytes(&payload);
        const rec = wal.WalRecord{
            .record_type = r.enumValue(wal.WalRecordType),
            .txn_id = if (i < 5) extremes[i] else r.int(u64),
            .doc_id = if (i < 5) extremes[4 - i] else r.int(u64),
            .payload = payload[0..r.uintAtMost(usize, payload.len)],
        };
        const bytes = try rec.serialize(alloc);
        defer alloc.free(bytes);
        var got = try wal.WalRecord.deserialize(alloc, bytes);
        defer got.rec.deinit(alloc);
        try testing.expectEqualDeep(rec, got.rec);

        var m = manifest.Manifest{
            .counter = r.int(u64),
            .last_checkpoint_lsn = extremes[i % 5],
            .total_docs = r.int(u64),
            .avg_doc_len = r.int(u32),
        };
        defer m.deinit(alloc);
        for (0..r.uintLessThan(usize, 5)) |_| try m.segments.append(alloc, .{
            .id = r.int(u64),
            .doc_count = r.int(u64),
            .tombstone_count = extremes[i % 5],
            .created_lsn = r.int(u64),
            .level = r.int(u8),
        });
        const mbytes = try m.serialize(alloc);
        defer alloc.free(mbytes);
        var mgot = try manifest.Manifest.deserialize(alloc, mbytes);
        defer mgot.deinit(alloc);
        try testing.expectEqualDeep(m.segments.items, mgot.segments.items);
        try testing.expectEqual(m.counter, mgot.counter);
        try testing.expectEqual(m.last_checkpoint_lsn, mgot.last_checkpoint_lsn);
        try testing.expectEqual(m.total_docs, mgot.total_docs);
        try testing.expectEqual(m.avg_doc_len, mgot.avg_doc_len);
    }
}

test "SONNY-8470: segments round-trip" {
    var prng = std.Random.DefaultPrng.init(8472);
    const r = prng.random();
    for (0..40) |_| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var mt = segment.Memtable.init(alloc);
        defer mt.deinit();
        var ids: [20]u64 = undefined;
        for (&ids) |*id| {
            id.* = switch (r.uintLessThan(u8, 4)) {
                0 => std.math.maxInt(u64) - r.uintLessThan(u64, 3),
                1 => r.uintLessThan(u64, 3),
                else => r.int(u64),
            };
            var pos: [4]u32 = undefined;
            for (&pos) |*p| p.* = if (r.boolean()) r.int(u32) else std.math.maxInt(u32);
            std.mem.sort(u32, &pos, {}, std.sort.asc(u32));
            try mt.addPosting("t", id.*, pos[0..r.uintAtMost(usize, 4)]);
            try mt.addTombstone(id.*);
        }
        var w = segment.SegmentWriter{ .io = io, .dir = tmp.dir, .allocator = alloc, .segment_id = 1 };
        try w.writeMemtable(&mt);
        var rd = try segment.SegmentReader.init(io, alloc, tmp.dir, 1);
        defer rd.deinit();
        try testing.expectEqual(mt.tombstones.count(), rd.tombstones.count());
        // Every posting comes back once, in id order.
        var left: usize = ids.len;
        var used: [ids.len]bool = @splat(false);
        var last: u64 = 0;
        const pl = mt.dictionary.getPtr("t").?;
        var it = (try rd.search("t")).?;
        defer it.deinit();
        while (try it.next()) |p| {
            try testing.expect(p.doc_id >= last);
            last = p.doc_id;
            const at = for (0..ids.len) |i| {
                if (!used[i] and pl.get(i).doc_id == p.doc_id and std.mem.eql(u32, pl.get(i).positions, p.positions)) break i;
            } else return error.TestUnexpectedResult;
            used[at] = true;
            left -= 1;
        }
        try testing.expectEqual(@as(usize, 0), left);
    }
}
