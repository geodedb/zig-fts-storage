// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! Regression tests for SONNY-8470: an index opens with everything that was
//! acknowledged, or not at all.

const std = @import("std");
const engine = @import("engine.zig");
const helpers = @import("sonny8470_test.zig");

const testing = std.testing;
const alloc = testing.allocator;
const Engine = engine.Engine;
const doc = helpers.doc;
const hits = helpers.hits;
const io = std.Io.Threaded.global_single_threaded.io();

const aead_key = "32-bytes-of-aes-gcm-key-PLEASE!!";

/// Two segments, with document 1 and document 2.
fn twoSegments(dir: std.Io.Dir, key: ?[]const u8) !void {
    const eng = try Engine.initWithConfig(io, alloc, dir, .{ .aead_key = key });
    defer eng.deinit();
    for (1..3) |id| {
        try eng.indexDocument(id, &doc("t"));
        try eng.flush();
    }
}

fn expectBoth(dir: std.Io.Dir, key: ?[]const u8) !void {
    const eng = try Engine.initWithConfig(io, alloc, dir, .{ .aead_key = key });
    defer eng.deinit();
    for (1..3) |id| try testing.expectEqual(@as(usize, 1), try hits(eng, "t", id));
}

fn expectOpenError(expected: anyerror, dir: std.Io.Dir, config: engine.EngineConfig) !void {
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
