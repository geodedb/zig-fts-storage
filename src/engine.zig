// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const utils = @import("utils.zig");
const manifest = @import("manifest.zig");
const wal = @import("wal.zig");
const segment = @import("segment.zig");
const limits = @import("limits.zig");

pub const Error = @import("errors.zig").EngineError;

pub const TermPosting = struct {
    term: []const u8,
    positions: []const u32,
    /// Optional FLE-style field tag. When set, the caller may pass an
    /// `excluded_fields` list to `Engine.indexDocumentExcluding` so the
    /// engine refuses to ingest postings tagged with a sensitive field
    /// (GAP-0010). Default null preserves the prior un-tagged behavior.
    field: ?[]const u8 = null,
};

/// One unit of work for `Engine.indexDocumentBatch` — a doc_id and its
/// terms, identical in shape to a single `indexDocument` call.
///
/// PERF-0001 / Phase B3: `indexDocumentBatch` writes every record in the
/// batch to the WAL without intervening fsyncs and issues exactly ONE
/// fsync at the end. Throughput on an fsync-bound disk scales near-linearly
/// with batch size up to the disk's IO queue depth. Concrete numbers from
/// the bench-coverage-expansion baselines (2026-05-27): a 64-record batch
/// amortizes one ~5 ms fsync across 64 docs, giving an ~12 800 docs/s
/// ceiling vs the per-record 186 docs/s ceiling — a ~69x gain when the
/// caller is in a position to batch.
///
/// The batch is not atomic: it has one BEGIN record, and each entry its own
/// transaction id and COMMIT. Once `indexDocumentBatch` has returned, every
/// entry is durable. After a crash before that, the next open finds the
/// first entries of the batch: none, some or all of them, never an entry
/// without the ones before it (SONNY-8470).
pub const DocBatch = struct {
    doc_id: u64,
    terms: []const TermPosting,
};

/// Opt-in security knobs for `Engine.initWithConfig`. Every field defaults to
/// the pre-WRK-037 / WRK-038 behavior so existing callers, on-disk layouts,
/// and unit tests continue to work unchanged.
pub const EngineConfig = struct {
    /// If set, every WAL record and manifest carries a trailing 32-byte
    /// HMAC-SHA256 envelope computed over (existing bytes || crc).
    /// Reads verify the tag and return `error.HmacMismatch` on failure
    /// (SEC-02, SEC-EXT-0401, GAP-0027). Caller retains key ownership.
    hmac_key: ?[]const u8 = null,

    /// If set, segment data files (postings.bin, terms.hash, norms.bin,
    /// tombstones.bin) are encrypted with AES-256-GCM. Must be exactly 32
    /// bytes (the AES-256 key length). Each file gets a fresh random 12-byte
    /// nonce stored at the head, then ciphertext, then the 16-byte tag at
    /// the tail (GAP-0009, SEC-EXT-0402). Caller retains key ownership.
    aead_key: ?[]const u8 = null,

    /// When true (default), every mutating/teardown entry point asserts it
    /// runs on the same thread that called `init`/`initWithConfig` (strict
    /// single-writer thread-identity invariant, SEC-EXT-0701). Set false for
    /// embedders that serialize engine access externally (their own mutex)
    /// AND rely on the engine's `rw_lock`, so the engine may legitimately be
    /// driven from a worker-thread pool. Disabling this ONLY removes the
    /// thread-identity debug assert; it does NOT disable any lock -
    /// concurrency safety still comes from `rw_lock` (writers exclusive,
    /// readers shared) and, for `deinit`, the quiescence contract.
    single_writer_thread_check: bool = true,

    /// Open without the segments whose files are damaged or missing, to
    /// search what is left while the index is rebuilt. `Engine.left_out`
    /// lists them: their documents are not found, and documents that only
    /// they mark as deleted are found again. The engine is read-only then
    /// (`error.SalvageReadOnly`), and no file or directory of the index is
    /// created or changed. Plaintext postings are read in full. A segment
    /// that cannot be authenticated is never left out: the key may be wrong.
    /// Without a key, encrypted segments look damaged (SONNY-8470).
    salvage: bool = false,

    /// Open an index whose log is damaged (`error.WalCorrupted`, or
    /// `error.HmacMismatch` where the key is known to be right) without what
    /// follows the damage: acknowledged writes can be lost. First the log is
    /// copied to `wal/fts.wal.<random>.damaged`, unless `salvage` is set, which
    /// leaves the log as it is. For one open, after making sure that the damage
    /// is an interrupted batch of an earlier version, or that the documents
    /// can be indexed again (SONNY-8470).
    cut_damaged_log: bool = false,
};

/// A segment that `EngineConfig.salvage` left out, and why.
pub const LeftOutSegment = struct {
    id: u64,
    doc_count: u64,
    err: anyerror,
};

/// TEST-ONLY: the payload replay accepts, for engines opened from now on.
pub var test_replay_cap: if (builtin.is_test) u64 else void = if (builtin.is_test) limits.MAX_WAL_REPLAY_AGGREGATE_BYTES else {};

pub const Engine = struct {
    allocator: Allocator,
    io: std.Io,
    dir: std.Io.Dir,

    wal_dir: std.Io.Dir,
    seg_dir: std.Io.Dir,

    current_manifest: manifest.Manifest,
    memtable: segment.Memtable,
    segments: std.ArrayListUnmanaged(segment.SegmentReader),

    /// Engine-wide aggregated tombstone set. Built at init from every segment's
    /// tombstones plus the memtable's tombstones; updated incrementally on
    /// deleteDocument. Lets TermIterator.isDeleted run in O(1) instead of
    /// scanning every segment per matched doc (PERF-0006, WRK-031).
    all_tombstones: std.AutoHashMapUnmanaged(u64, void) = .empty,

    /// Engine-wide aggregated per-doc length map. Built at init by walking
    /// every segment's `norms` map in segments-list order (oldest segment
    /// first); updated on flush by inserting the new segment's norms.
    /// Insertion uses `getOrPutValue`, so the first segment to record a norm
    /// for a given doc_id wins — matching the historical break-on-first-match
    /// loop in `TermIterator.computeScore` (`src/search.zig:208-214`).
    ///
    /// Lets `computeScore`'s per-doc length lookup run in O(1) instead of
    /// O(segments). At 16 segments the bench `bm25_score_norm_scan_16seg`
    /// reports ~19.5 MOPS vs ~2.2 GOPS for the single-segment formula —
    /// fundamentally the wrong shape for any non-toy query path.
    ///
    /// Memtable docs (between flushes) are intentionally absent here; the
    /// computeScore call site falls back to `limits.DEFAULT_DOC_LEN` in
    /// that case, preserving the prior behavior bit-for-bit.
    all_norms: std.AutoHashMapUnmanaged(u64, u32) = .empty,

    /// Undefined with `EngineConfig.salvage`, as is the writer's.
    wal_file: std.Io.File,
    wal_writer: wal.WalWriter,
    /// Atomic transaction counter. Phase B1 of the concurrency-model
    /// decision (PERF-0027, see `docs/concurrency-model-decision.md`).
    /// `fetchAdd(1, .monotonic)` is enough — every caller needs a unique
    /// id but no happens-before relationship with anything else; the WAL
    /// append that follows provides the durability boundary.
    next_txn_id: std.atomic.Value(u64) = .{ .raw = 1 },

    /// Engine-wide reader/writer lock. Phase B2 of the concurrency-model
    /// decision (PERF-0009, see `docs/concurrency-model-decision.md`).
    /// Mutating methods take `lockUncancelable`; query-side methods take
    /// `lockSharedUncancelable`. Allows any number of concurrent reader
    /// threads to call `TermIterator.init` / `next` while no writer is
    /// active. This is an interim contract — a future RCU-style snapshot
    /// publication will let readers proceed entirely lock-free; until
    /// then the rw-lock is the simplest sound primitive (Io.RwLock is
    /// stdlib).
    ///
    /// Held SHARED for the lifetime of an active TermIterator (so the
    /// underlying segments / memtable / norms / tombstones references the
    /// iterator captured at init() time remain valid). Writers block
    /// while a TermIterator is alive — this is the intended trade-off
    /// for v0.1 correctness; long-running queries should batch results.
    rw_lock: std.Io.RwLock = std.Io.RwLock.init,

    /// Optional bg-flush thread. Phase B5 (PERF-0010): `flushAsync` spawns
    /// a worker that calls `flush()` under the rw-lock. Caller can do
    /// non-engine CPU work in parallel; any concurrent engine call
    /// blocks on the rw-lock until the worker finishes. Joined in
    /// `flushWait` or `deinit`. Null when no async flush is in flight.
    pending_flush: ?std.Thread = null,
    /// Captures the bg-flush worker's error so the caller's `flushWait`
    /// can propagate it. Read after `pending_flush.?.join()` returns.
    pending_flush_err: ?anyerror = null,

    /// Optional HMAC-SHA256 key for WAL + manifest envelopes (SEC-02,
    /// SEC-EXT-0401, GAP-0027). Null = unchanged on-disk format. Caller owns
    /// the key memory; the engine merely borrows the slice.
    hmac_key: ?[]const u8 = null,

    /// Optional AES-256-GCM key for segment-at-rest encryption (GAP-0009,
    /// SEC-EXT-0402). Null = plaintext segments. Must be 32 bytes when set.
    aead_key: ?[]const u8 = null,

    /// Memory and the log disagree: a failed write is partly in the
    /// memtable, or could not be cut from the log. Writes and
    /// flushes are refused, so that no checkpoint covers it; the next open
    /// replays the log (SONNY-8470).
    reopen_required: bool = false,

    /// `EngineConfig.salvage`: nothing may be written.
    salvage: bool = false,
    /// The segments that were left out. Empty unless `salvage` is set.
    left_out: std.ArrayListUnmanaged(LeftOutSegment) = .empty,

    /// TEST-ONLY: documents in the memtable that start an automatic flush.
    test_flush_docs: if (builtin.is_test) u64 else void = if (builtin.is_test) limits.DEFAULT_MEMTABLE_FLUSH_THRESHOLD_DOCS else {},
    /// TEST-ONLY: bytes in the log that start an automatic flush.
    test_flush_bytes: if (builtin.is_test) u64 else void = if (builtin.is_test) limits.MAX_WAL_BYTES_BEFORE_FLUSH else {},

    /// Thread that owns this Engine instance. Captured in `init`; every
    /// mutating method asserts the caller is on the same thread in debug
    /// builds (SEC-EXT-0701). The Engine is single-threaded by contract —
    /// callers are responsible for serializing access. This assertion turns
    /// silent data races (which Zig's memory model leaves UB-shaped) into
    /// a loud test-time panic so the contract is auditable.
    owning_thread: std.Thread.Id = 0,

    /// Mirrors `EngineConfig.single_writer_thread_check`. When false,
    /// `assertOwnedByCurrentThread` is a no-op so the engine may be driven
    /// from a worker-thread pool by an embedder that serializes access with
    /// its own lock (and relies on `rw_lock` for concurrency). Defaults to
    /// true = strict thread-identity assertion (SEC-EXT-0701).
    owning_thread_check: bool = true,

    /// Initialize an Engine on the given directory.
    ///
    /// Ownership: the caller retains ownership of `base_dir`. Engine will open
    /// (and close on deinit) the `wal/` and `segments/` subdirs of `base_dir`,
    /// but will NOT close `base_dir` itself. The caller must `base_dir.close(io)`
    /// after `Engine.deinit`.
    ///
    /// SECURITY (SEC-EXT-0301): the caller MUST ensure `base_dir` and its
    /// `wal/` and `segments/` subtrees are not writable by adversaries.
    /// Reads pass `follow_symlinks = false` so a symlink swap on an existing
    /// file is rejected, but Zig 0.16's `std.Io.Dir.CreateFileOptions` does
    /// not expose an O_NOFOLLOW equivalent — so a pre-positioned symlink at
    /// a path the engine will *create* (`manifest.{a,b}.tmp`, `fts.wal`,
    /// `segments/seg_*/...`) would be followed. The owner-only `0o700` dir
    /// permissions on `wal/` and `segments/` mitigate the local-user case,
    /// but the parent `base_dir` is the caller's responsibility.
    ///
    /// THREAD CONTRACT (SEC-EXT-0701): the Engine is single-threaded by
    /// design. The owning thread is captured at `init` time and every
    /// mutating method (`indexDocument`, `deleteDocument`, `flush`,
    /// `compact`, `deinit`) asserts the caller is on that thread in debug
    /// builds. Callers that need multi-threaded read access must serialize
    /// behind their own mutex — search-time data structures
    /// (`SegmentReader.dictionary`, the engine-wide tombstone set) are
    /// otherwise not protected against concurrent mutation.
    pub fn init(io: std.Io, allocator: Allocator, base_dir: std.Io.Dir) !*Engine {
        return initWithConfig(io, allocator, base_dir, .{});
    }

    /// Initialize an Engine with optional opt-in security features
    /// (HMAC-SHA256 envelopes, AES-256-GCM segment-at-rest encryption).
    /// With a default-initialized config this is byte-for-byte equivalent to
    /// `init` (SEC-02, SEC-EXT-0401, SEC-EXT-0402, GAP-0009, GAP-0027).
    pub fn initWithConfig(
        io: std.Io,
        allocator: Allocator,
        base_dir: std.Io.Dir,
        config: EngineConfig,
    ) !*Engine {
        // Fail fast on misconfigured keys so the error surface stays close to
        // the caller. AES-256-GCM requires a 32-byte key; refusing other
        // lengths up front avoids a confusing failure deep in flush().
        if (config.aead_key) |k| {
            if (k.len != 32) return error.InvalidKey;
        }

        var engine = try allocator.create(Engine);
        errdefer allocator.destroy(engine);

        engine.allocator = allocator;
        engine.io = io;
        engine.dir = base_dir;
        engine.hmac_key = config.hmac_key;
        engine.aead_key = config.aead_key;
        // SEC-EXT-0701: capture the calling thread so every mutating method
        // can debug-assert it has not been smuggled to another thread.
        engine.owning_thread = std.Thread.getCurrentId();
        // Embedders that serialize access externally (own mutex + rw_lock) may
        // opt out of the thread-identity assert so they can drive the engine
        // from a worker-thread pool. Default true preserves strict behavior.
        engine.owning_thread_check = config.single_writer_thread_check;
        engine.memtable = segment.Memtable.init(allocator);
        errdefer engine.memtable.deinit();
        engine.segments = .empty;
        errdefer {
            for (engine.segments.items) |*seg_reader| seg_reader.deinit();
            engine.segments.deinit(allocator);
        }
        engine.all_tombstones = .empty;
        errdefer engine.all_tombstones.deinit(allocator);
        engine.all_norms = .empty;
        errdefer engine.all_norms.deinit(allocator);
        // Field-default initializers are NOT applied by allocator.create();
        // we must explicitly init every field, including atomics and locks.
        // Without this, rw_lock starts with garbage state and lockUncancelable
        // futex-waits forever on a fake "writer-active" bit (Phase B2).
        engine.next_txn_id = .{ .raw = 1 };
        engine.rw_lock = std.Io.RwLock.init;
        engine.pending_flush = null;
        engine.pending_flush_err = null;
        engine.reopen_required = false;
        engine.salvage = config.salvage;
        engine.left_out = .empty;
        errdefer engine.left_out.deinit(allocator);
        if (builtin.is_test) engine.test_flush_docs = limits.DEFAULT_MEMTABLE_FLUSH_THRESHOLD_DOCS;
        if (builtin.is_test) engine.test_flush_bytes = limits.MAX_WAL_BYTES_BEFORE_FLUSH;

        // Ensure subdirectories exist. Dir mode 0o700 (owner-only) keeps the
        // WAL and segment data unreadable to other local users on POSIX
        // systems (SEC-09, SEC-EXT-0302). On platforms where `Permissions` is
        // a zero-sized enum (Windows, WASI) this collapses to default_dir.
        if (!config.salvage) {
            base_dir.createDir(io, "wal", utils.dirMode(0o700)) catch |err| {
                if (err != error.PathAlreadyExists) return err;
            };
            base_dir.createDir(io, "segments", utils.dirMode(0o700)) catch |err| {
                if (err != error.PathAlreadyExists) return err;
            };
        }

        engine.wal_dir = try openSubDir(io, base_dir, "wal", config.salvage);
        errdefer engine.wal_dir.close(io);
        engine.seg_dir = try openSubDir(io, base_dir, "segments", config.salvage);
        errdefer engine.seg_dir.close(io);
        if (!config.salvage) try utils.syncDir(io, base_dir);

        // Load Manifest A/B. Distinguish between "absent" (FileNotFound) and
        // "corrupt" (any other deserialize failure). The A/B rotation is
        // designed so that one corrupt slot does not block recovery — fall
        // back to the still-valid copy. Only if BOTH are corrupt do we fail
        // closed, since silently starting fresh would drop every previously
        // flushed segment (WRK-023, GAP-0028, SEC-EXT-0304).
        const res_a = try loadManifestResult(io, allocator, base_dir, "manifest.a", config.hmac_key);
        const res_b = loadManifestResult(io, allocator, base_dir, "manifest.b", config.hmac_key) catch |err| {
            freeManifestResultIfOk(allocator, res_a);
            return err;
        };

        // HMAC mismatch on EITHER slot is treated as fail-loud: a tampered or
        // wrong-key manifest must not be silently masked by falling back to
        // the other slot (SEC-02, SEC-EXT-0401, GAP-0027). The A/B fallback
        // is explicitly designed to recover from bit rot, not tampering.
        //
        // Both fail-loud branches below may be reached while the OTHER slot
        // parsed successfully (`.ok`) — e.g. one healthy manifest next to one
        // tampered/future-version one. That surviving `.ok` Manifest owns a
        // heap-allocated segments list that nothing else will ever free once
        // we return early here, so it must be torn down explicitly first
        // (freeManifestResultIfOk) rather than silently leaked.
        if (res_a == .hmac_mismatch or res_b == .hmac_mismatch) {
            freeManifestResultIfOk(allocator, res_a);
            freeManifestResultIfOk(allocator, res_b);
            return error.HmacMismatch;
        }

        // GSP-6: a format_version this binary does not implement is a
        // deployment condition (upgrade/downgrade mismatch), not corruption.
        // It must never be masked by the A/B corrupt-slot fallback — fail
        // loud on either slot, just like HmacMismatch above.
        if (res_a == .unsupported_version or res_b == .unsupported_version) {
            freeManifestResultIfOk(allocator, res_a);
            freeManifestResultIfOk(allocator, res_b);
            return error.UnsupportedManifestVersion;
        }

        // One that is damaged and none beside it was written by a flush too.
        if (res_a != .ok and res_b != .ok and (res_a == .corrupt or res_b == .corrupt)) return error.ManifestCorrupt;

        const man_a: ?manifest.Manifest = if (res_a == .ok) res_a.ok else null;
        const man_b: ?manifest.Manifest = if (res_b == .ok) res_b.ok else null;

        if (man_a == null and man_b == null) {
            engine.current_manifest = manifest.Manifest{};
        } else {
            engine.current_manifest = try manifest.Manifest.selectManifest(man_a, man_b);
        }
        errdefer engine.current_manifest.deinit(allocator);

        // Whether the damaged slot was the older one is not known, but the
        // state after the one that is left wrote segment counter + 1: if
        // that exists, opening would silently drop it (its log records are
        // gone) and the next flush would overwrite it (SONNY-8470).
        // From the second flush on there are two, so a missing one is lost.
        // Before it, only the log can tell (`checkFirstFlushes`).
        const damaged = res_a == .corrupt or res_b == .corrupt;
        const one_missing = res_a == .absent or res_b == .absent;
        const second_flush = engine.current_manifest.counter >= 2;
        if (damaged or (one_missing and second_flush)) {
            if (try engine.hasSegment(engine.current_manifest.counter +| 1)) return error.ManifestCorrupt;
        }
        // No index gets there. Counting on from it would overflow.
        if (engine.current_manifest.counter > limits.MAX_COUNTER or
            engine.current_manifest.last_checkpoint_lsn > limits.MAX_COUNTER) return error.ManifestCorrupt;

        // Deinit whichever manifest was not selected
        if (man_a) |m| {
            if (m.counter != engine.current_manifest.counter) {
                var m_mut = m;
                m_mut.deinit(allocator);
            }
        }
        if (man_b) |m| {
            if (m.counter != engine.current_manifest.counter) {
                var m_mut = m;
                m_mut.deinit(allocator);
            }
        }

        // Load segments. Each successful SegmentReader is appended to
        // engine.segments before the next is attempted, so the errdefer
        // above will tear down whatever was loaded if a later segment
        // fails to open (WRK-022).
        //
        // Every segment the manifest names must open: without one, searches
        // would silently miss its documents and show the ones it deletes.
        // Nothing is renamed, so that after a wrong key or a repair the next
        // open finds everything where it was (SONNY-8470).
        try engine.refuseQuarantined();
        try engine.segments.ensureTotalCapacity(allocator, engine.current_manifest.segments.items.len);
        for (engine.current_manifest.segments.items) |seg_entry| {
            const seg_reader = engine.openSegment(seg_entry) catch |err| {
                std.log.warn("fts-storage: segment {d} ({d} documents) cannot be opened ({s})", .{ seg_entry.id, seg_entry.doc_count, @errorName(err) });
                if (!config.salvage or !isSegmentDamage(err)) return err;
                try engine.left_out.append(allocator, .{ .id = seg_entry.id, .doc_count = seg_entry.doc_count, .err = err });
                continue;
            };
            engine.segments.appendAssumeCapacity(seg_reader);
        }

        engine.next_txn_id.store(engine.current_manifest.last_checkpoint_lsn + 1, .monotonic);

        // Replay WAL. The returned offset is the end of the last valid
        // record; anything beyond it is a torn tail from the crash.
        var begin_tag: ?u64 = null;
        const wal_valid_bytes = try engine.replayWal(&begin_tag, config.cut_damaged_log);
        if (one_missing and !damaged and !second_flush) try engine.checkFirstFlushes();

        // Build the engine-wide aggregated tombstone set so isDeleted is O(1)
        // (PERF-0006, WRK-031). Walk every segment's tombstones plus the
        // memtable's tombstones (memtable may have been populated by WAL
        // replay above).
        for (engine.segments.items) |*seg_reader| {
            var ts_it = seg_reader.tombstones.iterator();
            while (ts_it.next()) |entry| {
                try engine.all_tombstones.put(allocator, entry.key_ptr.*, {});
            }
        }
        var mt_it = engine.memtable.tombstones.iterator();
        while (mt_it.next()) |entry| {
            try engine.all_tombstones.put(allocator, entry.key_ptr.*, {});
        }

        // Build the engine-wide aggregated norms map so BM25's per-doc length
        // lookup is O(1) instead of O(segments). Walk segments in
        // segments-list order (oldest first) using `getOrPutValue` so the
        // first segment to record a norm for a given doc_id wins — matching
        // the historical break-on-first-match semantics in
        // `TermIterator.computeScore`. Memtable docs are intentionally absent;
        // computeScore falls back to `limits.DEFAULT_DOC_LEN` for those.
        for (engine.segments.items) |*seg_reader| {
            var n_it = seg_reader.norms.iterator();
            while (n_it.next()) |entry| {
                _ = try engine.all_norms.getOrPutValue(allocator, entry.key_ptr.*, entry.value_ptr.*);
            }
        }

        if (config.salvage) {
            // Nothing is ever written to it.
            engine.wal_writer = .{ .io = io, .file = undefined, .allocator = allocator, .offset = 0 };
            return engine;
        }

        // Open WAL for appends and size queries. Windows stat requires read access.
        engine.wal_file = try engine.wal_dir.createFile(io, "fts.wal", .{
            .read = true,
            .truncate = false,
            .permissions = utils.fileMode(0o600),
        });
        errdefer engine.wal_file.close(io);
        // GSP-2: chop the torn tail BEFORE the writer computes its append
        // offset. Without this, post-recovery appends land after garbage
        // that replay breaks on — fsync-acknowledged yet unreachable. The
        // truncation is fsynced so a second crash cannot resurrect the tail.
        const wal_stat = try engine.wal_file.stat(io);
        if (wal_stat.size > wal_valid_bytes) {
            try engine.wal_file.setLength(io, wal_valid_bytes);
            try engine.wal_file.sync(io);
        }
        engine.wal_writer = try wal.WalWriter.initWithHmac(
            io,
            engine.wal_file,
            allocator,
            config.hmac_key,
        );
        // The rest of the log goes on with its tag; one without gets a tag.
        engine.wal_writer.begin_tag = if (begin_tag orelse 0 != 0) begin_tag.? else newBeginTag(io);
        // The log may be new: what is written to it is only durable if its
        // name is (SONNY-8470).
        try utils.syncDir(io, engine.wal_dir);

        return engine;
    }

    /// SEC-EXT-0701: debug-only assertion that the calling thread matches
    /// the one captured by `init`. Compiled out of release builds via
    /// `std.debug.runtime_safety`. A mismatch indicates a violation of the
    /// single-thread contract — almost certainly a bug — so panicking is
    /// the right response: the alternative is the silent data race that
    /// Zig's memory model leaves as undefined behavior.
    fn assertOwnedByCurrentThread(self: *Engine) void {
        // Embedders that serialize access externally (own mutex + rw_lock) and
        // drive the engine from a worker-thread pool opt out via
        // EngineConfig.single_writer_thread_check = false. This gates ONLY the
        // thread-identity assert; no lock is disabled, so concurrency safety
        // still holds (rw_lock for mutators, quiescence contract for deinit).
        if (!self.owning_thread_check) return;
        if (std.debug.runtime_safety) {
            std.debug.assert(self.owning_thread == std.Thread.getCurrentId());
        }
    }

    pub fn deinit(self: *Engine) void {
        self.assertOwnedByCurrentThread();
        // Phase B5 (PERF-0010): join any in-flight bg-flush worker so the
        // engine is quiescent before we tear state down. Errors are
        // swallowed here — deinit is best-effort cleanup and the worker's
        // error is also captured in pending_flush_err for callers that did
        // not flushWait().
        if (self.pending_flush) |thr| {
            thr.join();
            self.pending_flush = null;
        }
        self.wal_writer.deinit();
        if (!self.salvage) self.wal_file.close(self.io);
        self.wal_dir.close(self.io);

        for (self.segments.items) |*seg_reader| {
            seg_reader.deinit();
        }
        self.segments.deinit(self.allocator);
        self.left_out.deinit(self.allocator);
        self.seg_dir.close(self.io);

        self.current_manifest.deinit(self.allocator);
        self.memtable.deinit();
        self.all_tombstones.deinit(self.allocator);
        self.all_norms.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn openSegment(self: *Engine, entry: manifest.SegmentEntry) !segment.SegmentReader {
        var reader = try segment.SegmentReader.initWithAead(self.io, self.allocator, self.seg_dir, entry.id, self.aead_key);
        // The file is only written when there are some: without it their
        // documents would be back.
        if (entry.tombstone_count > 0 and reader.tombstones.count() == 0) {
            reader.deinit();
            return error.InvalidData;
        }
        // Otherwise the first search does it, and fails. Here the segment can
        // still be left out.
        if (self.salvage) reader.verifyPostings() catch |err| {
            reader.deinit();
            return err;
        };
        return reader;
    }

    /// With `missing_ok`, a directory without the files the engine looks for
    /// stands in for one that is not there.
    fn openSubDir(io: std.Io, base: std.Io.Dir, name: []const u8, missing_ok: bool) !std.Io.Dir {
        return base.openDir(io, name, .{}) catch |err| {
            if (err != error.FileNotFound or !missing_ok) return err;
            return base.openDir(io, ".", .{});
        };
    }

    fn hasSegment(self: *Engine, id: u64) !bool {
        var name_buf: [32]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "seg_{d}", .{id}) catch unreachable;
        self.seg_dir.access(self.io, name, .{}) catch |err| {
            if (err == error.FileNotFound) return false;
            return err;
        };
        return true;
    }

    /// The manifest of the first or of the second flush is not there. Either
    /// the flush was interrupted before it, and the log still holds all that
    /// is in its segment, or the manifest is lost: then opening would drop
    /// that segment and the next flush overwrite it (SONNY-8470).
    fn checkFirstFlushes(self: *Engine) !void {
        const counter = self.current_manifest.counter;
        // Later segments come from later flushes.
        var dir = try self.seg_dir.openDir(self.io, ".", .{ .iterate = true });
        defer dir.close(self.io);
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (!std.mem.startsWith(u8, entry.name, "seg_")) continue;
            const id = std.fmt.parseInt(u64, entry.name["seg_".len..], 10) catch continue;
            if (id > counter + 1) return error.ManifestCorrupt;
        }
        if (!try self.hasSegment(counter + 1)) return;
        if (self.memtable.total_docs == 0 and self.memtable.tombstones.count() == 0) return error.ManifestCorrupt;
        var reader = segment.SegmentReader.initWithAead(self.io, self.allocator, self.seg_dir, counter + 1, self.aead_key) catch |err| {
            // The interrupted flush had not finished it.
            if (isSegmentDamage(err) or err == error.AuthenticationFailed) return;
            return err;
        };
        defer reader.deinit();
        var docs = reader.norms.keyIterator();
        while (docs.next()) |id| if (!self.memtable.seen_docs.contains(id.*)) return error.ManifestCorrupt;
        var deleted = reader.tombstones.keyIterator();
        while (deleted.next()) |id| if (!self.memtable.tombstones.contains(id.*)) return error.ManifestCorrupt;
    }

    /// Whether `err` is about what the files of a segment hold. Out of memory
    /// or of file handles, or an I/O error, says nothing about them, and a
    /// tag that does not match may only mean that the key is wrong.
    fn isSegmentDamage(err: anyerror) bool {
        return switch (err) {
            error.InvalidData,
            error.Incomplete,
            error.ChecksumMismatch,
            error.TermCountTooLarge,
            error.TombstoneCountTooLarge,
            error.NormCountTooLarge,
            error.PostingsTooLarge,
            error.CiphertextTooShort,
            error.FileNotFound,
            => true,
            else => false,
        };
    }

    /// Earlier versions renamed a segment that did not open, also for a wrong
    /// key, to `seg_<id>.corrupt` and went on without it. Such an index is
    /// not complete (docs/README.md says how to go back).
    fn refuseQuarantined(self: *Engine) !void {
        var dir = try self.seg_dir.openDir(self.io, ".", .{ .iterate = true });
        defer dir.close(self.io);
        var found = false;
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (!std.mem.startsWith(u8, entry.name, "seg_") or !std.mem.endsWith(u8, entry.name, ".corrupt")) continue;
            found = true;
            const id = std.fmt.parseInt(u64, entry.name["seg_".len .. entry.name.len - ".corrupt".len], 10) catch null;
            const named = for (self.current_manifest.segments.items) |s| {
                if (s.id == id) break true;
            } else false;
            std.log.warn("fts-storage: segments/{s} was set aside by an earlier version; {s}", .{
                entry.name,
                if (named) "rename it back to open the index" else "a compaction has dropped its documents since: rebuild the index",
            });
        }
        if (found) return error.SegmentQuarantined;
    }

    /// Before anything is written.
    fn checkWritable(self: *const Engine) !void {
        if (self.salvage) return error.SalvageReadOnly;
        if (self.reopen_required) return error.ReopenRequired;
    }

    /// A delete hides every document of that id, whenever it was indexed, so
    /// a new one would be acknowledged and never found.
    fn checkNotDeleted(self: *const Engine, doc_id: u64) !void {
        if (self.all_tombstones.contains(doc_id)) return error.DocumentDeleted;
    }

    fn loadManifest(
        io: std.Io,
        allocator: Allocator,
        dir: std.Io.Dir,
        path: []const u8,
        hmac_key: ?[]const u8,
    ) !manifest.Manifest {
        // SEC-EXT-0301: refuse to follow symlinks so an adversary with
        // directory write access cannot redirect manifest reads at a sensitive
        // file (e.g. swap manifest.a for a symlink to /etc/passwd).
        const file = try utils.openFileNoFollow(io, dir, path);
        defer file.close(io);
        const stat = try file.stat(io);
        if (stat.size > limits.MAX_MANIFEST_BYTES) return error.ManifestTooLarge;
        const size_usize = std.math.cast(usize, stat.size) orelse return error.ManifestTooLarge;
        const data = try allocator.alloc(u8, size_usize);
        defer allocator.free(data);
        var index: usize = 0;
        while (index < size_usize) {
            const amt = try file.readPositional(io, &.{data[index..]}, index);
            if (amt == 0) return error.InvalidData; // file shrank under us
            index += amt;
        }
        return try manifest.Manifest.deserializeWithHmac(allocator, data, hmac_key);
    }

    /// Three-state result for a single manifest slot. Used by Engine.init to
    /// distinguish "absent" from "present but corrupt" so the A/B rotation
    /// can fall back to the surviving copy when only one slot is damaged
    /// (WRK-023, GAP-0028).
    const ManifestLoadResult = union(enum) {
        /// File opened, parsed, and CRC-validated successfully.
        ok: manifest.Manifest,
        /// File did not exist on disk (FileNotFound). Normal on first boot.
        absent,
        /// File existed but failed to parse (bad CRC, bad magic, truncated,
        /// or oversize). Caller decides whether to fail closed (both slots
        /// corrupt) or fall through (other slot still valid).
        corrupt,
        /// File existed and parsed, but the trailing HMAC tag did not verify
        /// against the engine's configured key. Distinct from `corrupt` so the
        /// caller can fail loud rather than silently fall back to the other
        /// slot — wrong key / tampering must not be hidden.
        hmac_mismatch,
        /// File parsed and CRC-validated but its format_version is not one
        /// this binary implements. Fail-loud like hmac_mismatch (GSP-6).
        unsupported_version,
    };

    /// Three-state result with a fourth out-of-band `hmac_mismatch`. HMAC
    /// failures get their own slot because — unlike a CRC mismatch which can
    /// be the result of bit rot — an HMAC mismatch with a correct key strongly
    /// implies tampering or a wrong key, and the caller must surface it
    /// rather than silently fall through to "this slot is unusable"
    /// (SEC-02, SEC-EXT-0401, GAP-0027).
    fn loadManifestResult(
        io: std.Io,
        allocator: Allocator,
        dir: std.Io.Dir,
        path: []const u8,
        hmac_key: ?[]const u8,
    ) !ManifestLoadResult {
        if (loadManifest(io, allocator, dir, path, hmac_key)) |m| {
            return .{ .ok = m };
        } else |err| switch (err) {
            error.FileNotFound => return .absent,
            // Surface HMAC mismatch separately so a wrong key fails loud
            // instead of being indistinguishable from generic corruption.
            error.HmacMismatch => return .hmac_mismatch,
            error.UnsupportedManifestVersion => return .unsupported_version,
            // Treat any parse / validation failure as "this slot is
            // unusable". The caller only fails closed when *both* slots
            // are unusable; one corrupt slot still allows recovery from
            // the other (WRK-023).
            error.InvalidData,
            error.InvalidMagic,
            error.ChecksumMismatch,
            error.ManifestTooLarge,
            error.SegmentCountTooLarge,
            => return .corrupt,
            // Out of memory or an I/O error is no damage: falling back would
            // open the state before the last flush, whose log records are
            // gone (SONNY-8470).
            else => return err,
        }
    }

    /// Frees the `Manifest` owned by `result` if it parsed successfully
    /// (`.ok`); a no-op for every other variant. Used by the fail-loud paths
    /// in `initWithConfig` (HmacMismatch, UnsupportedManifestVersion) so a
    /// healthy manifest slot sitting next to a bad one does not leak its
    /// segments list when we return before `selectManifest` ever takes
    /// ownership of it.
    fn freeManifestResultIfOk(allocator: Allocator, result: ManifestLoadResult) void {
        if (result == .ok) {
            var m = result.ok;
            m.deinit(allocator);
        }
    }

    /// Returns the number of validated WAL bytes (the safe truncation point):
    /// everything past it is a torn tail that future appends must overwrite,
    /// or replay will never reach them (GSP-2).
    /// `begin_tag` is set to the log's (`WalReader.begin_tag`).
    /// `accept_cut`: `EngineConfig.cut_damaged_log`.
    fn replayWal(self: *Engine, begin_tag: *?u64, accept_cut: bool) !u64 {
        // SEC-EXT-0301: O_NOFOLLOW on the WAL — an attacker with write access
        // to the wal/ directory must not be able to redirect replay through a
        // symlink.
        const file = utils.openFileNoFollow(self.io, self.wal_dir, "fts.wal") catch |err| {
            if (err == error.FileNotFound) return 0;
            return err;
        };
        defer file.close(self.io);

        var reader = wal.WalReader.initWithHmac(self.io, file, self.allocator, self.hmac_key);

        // WRK-025 (GAP-0012, GAP-0013): WAL replay groups records by txn_id
        // and applies payload records (index_doc / delete_doc) only if their
        // matching COMMIT was observed. A crash mid-indexDocument leaves the
        // BEGIN+payload on disk without a COMMIT — those records must be
        // dropped on recovery so the memtable never reflects partial state.
        //
        // First pass: drain the file into a flat list, tolerating a torn tail
        // exactly like the pre-bracketing replay did (PERF-0014, PERF-0019,
        // SEC-EXT-0211, SEC-EXT-0212). InvalidData (unknown record type) is
        // skipped for forward-compat so a newer record type doesn't brick
        // rollback to an older binary. HMAC mismatch (SEC-02, SEC-EXT-0401)
        // must NOT be swallowed: a wrong key or a tampered WAL has to surface,
        // not be silently dropped. The one exception is the last write.
        //
        // Memory note: this currently buffers every record. For v0.1 the
        // per-record cap (10 MiB) × bounded WAL length is acceptable;
        // streaming two-pass replay is deferred (WRK-025 follow-up).
        var all: std.ArrayListUnmanaged(wal.WalRecord) = .empty;
        defer {
            for (all.items) |*r| r.deinit(self.allocator);
            all.deinit(self.allocator);
        }

        // SEC-EXT-0203: aggregate-payload cap. Each individual record is
        // already bounded by `MAX_WAL_PAYLOAD_BYTES` (10 MiB) but a long WAL
        // with millions of small records could still exhaust memory because
        // every record is held in `all` until the second/third pass. Refuse
        // to grow the in-memory buffer past `MAX_WAL_REPLAY_AGGREGATE_BYTES`
        // — a WAL that large indicates either a runaway producer or
        // adversarial input, both of which deserve a loud failure rather
        // than an OOM.
        var total_payload_bytes: u64 = 0;

        // GSP-3 (graph-storage parity): track the max txn id across ALL
        // drained records — committed or not. An orphan (uncommitted)
        // bracket's id must never be re-issued: a later writer would append
        // its own COMMIT under the same id and retroactively bless the
        // orphan payload on the next replay. "Durable data does not imply
        // a durable counter."
        var max_seen_txn: u64 = 0;

        while (true) {
            const rec_opt = reader.next() catch |err| switch (err) {
                error.Incomplete,
                error.EndOfStream,
                error.ChecksumMismatch,
                // A corrupt payload_len means the record's extent cannot be
                // trusted (we don't know how many bytes to skip to reach the
                // next record), so treat it as a torn tail like the other
                // arms here — `consumed` stays at the last good record so
                // truncation preserves nothing bogus — rather than skipping
                // it like the InvalidData (unknown record type) arm below.
                error.PayloadTooLarge,
                => {
                    // Cutting here would drop acknowledged writes (SONNY-8470).
                    if (try reader.laterWriteFollows(@max(max_seen_txn, reader.max_skipped_txn))) {
                        if (!accept_cut) {
                            std.log.warn("fts-storage: the log is damaged at byte {d} ({s}) and a later write follows; it was not modified", .{ reader.consumed, @errorName(err) });
                            return error.WalCorrupted;
                        }
                        try self.keepDamagedLog(file, reader.consumed);
                    }
                    break;
                },
                // An interrupted write can leave a record without its tag. It
                // is the end of the log only if the key is known to be right
                // and no later write follows (SONNY-8470).
                error.HmacMismatch => {
                    const key_proven = reader.consumed > 0 or self.current_manifest.counter > 0;
                    if (!key_proven) return err;
                    if (try reader.laterWriteFollows(@max(max_seen_txn, reader.max_skipped_txn))) {
                        if (!accept_cut) return err;
                        try self.keepDamagedLog(file, reader.consumed);
                    }
                    break;
                },
                error.InvalidData => continue,
                else => return err,
            };
            const rec = rec_opt orelse break;
            if (rec.txn_id > max_seen_txn) max_seen_txn = rec.txn_id;
            // In a segment already. A log that could not be cut after its
            // flush may be longer than what replay accepts (SONNY-8470).
            if (rec.txn_id <= self.current_manifest.last_checkpoint_lsn) {
                var rec_mut = rec;
                rec_mut.deinit(self.allocator);
                continue;
            }
            total_payload_bytes += @as(u64, rec.payload.len);
            if (total_payload_bytes > replayCap()) {
                // `rec` is not yet appended to `all`, so it would otherwise
                // leak; defer-cleanup tears down `all` but not this orphan.
                var rec_mut = rec;
                rec_mut.deinit(self.allocator);
                return error.WalTooLarge;
            }
            try all.append(self.allocator, rec);
        }

        // Heal the txn-id allocator past everything the tail contains —
        // including uncommitted residue (GSP-3) and records that `next()`
        // skipped via error.InvalidData (unknown type). Those records' bytes
        // are preserved by truncation just like any other CRC-valid record, so
        // their txn_id must never be reissued either (GSP-3 follow-up). Replay runs single-threaded
        // inside init, so plain load+store is safe; atomics for consistency.
        const heal_txn = @max(max_seen_txn, reader.max_skipped_txn);
        // No index gets there. Counting on from it would overflow.
        if (heal_txn > limits.MAX_COUNTER) return error.WalCorrupted;
        if (heal_txn >= self.next_txn_id.load(.monotonic)) {
            self.next_txn_id.store(heal_txn + 1, .monotonic);
        }

        // Second pass: build the set of committed txn_ids.
        var committed: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer committed.deinit(self.allocator);
        for (all.items) |r| {
            if (r.record_type == .commit) {
                try committed.put(self.allocator, r.txn_id, {});
            }
        }

        // PERF-0015 / PERF-0029: hoist the per-position scratch buffer up to
        // replayWal so it is allocated once across every replayed index_doc
        // record. Pre-WRK-044 each `applyIndexDocPayload` call freshly
        // allocated this list and tore it down at function exit; with N
        // records that meant 2N allocations on the hot recovery path.
        // `clearRetainingCapacity()` inside the callee gives us the same
        // semantic guarantee (each record starts with a clean buffer) at zero
        // ongoing allocation cost after the first record's positions are
        // sized.
        var pos_buf: std.ArrayListUnmanaged(u32) = .empty;
        defer pos_buf.deinit(self.allocator);

        // Third pass: apply payload records whose txn was committed (only
        // those past the checkpoint are in the list). begin/commit
        // themselves contribute no
        // payload to apply.
        for (all.items) |r| {
            if (!committed.contains(r.txn_id)) continue;
            switch (r.record_type) {
                .index_doc => try self.applyIndexDocPayload(r.doc_id, r.payload, &pos_buf),
                .delete_doc => try self.memtable.addTombstone(r.doc_id),
                else => {},
            }
        }

        begin_tag.* = reader.begin_tag;
        return reader.consumed;
    }

    /// `EngineConfig.cut_damaged_log`: copy the log before it is cut at `at`.
    fn keepDamagedLog(self: *Engine, log: std.Io.File, at: u64) !void {
        if (self.salvage) {
            std.log.warn("fts-storage: the log is damaged at byte {d} and is read up to there; later writes follow", .{at});
            return;
        }
        var random: [8]u8 = undefined;
        // fips-exempt: non-security — a file name that is not in use.
        self.io.random(&random);
        var name_buf: [40]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "fts.wal.{x}.damaged", .{&random}) catch unreachable;
        const copy = try self.wal_dir.createFile(self.io, name, .{ .exclusive = true, .permissions = utils.fileMode(0o600) });
        defer copy.close(self.io);
        errdefer self.wal_dir.deleteFile(self.io, name) catch {};
        const buf = try self.allocator.alloc(u8, 64 * 1024);
        defer self.allocator.free(buf);
        var offset: u64 = 0;
        while (true) {
            const got = try log.readPositionalAll(self.io, buf, offset);
            try copy.writePositionalAll(self.io, buf[0..got], offset);
            offset += got;
            if (got < buf.len) break;
        }
        try copy.sync(self.io);
        try utils.syncDir(self.io, self.wal_dir);
        std.log.warn("fts-storage: the log is damaged at byte {d}; it is cut there, and wal/{s} keeps all of it", .{ at, name });
    }

    fn applyIndexDocPayload(
        self: *Engine,
        doc_id: u64,
        payload: []const u8,
        pos_buf: *std.ArrayListUnmanaged(u32),
    ) !void {
        var pos: usize = 0;

        while (pos < payload.len) {
            // Read term length
            if (pos + 2 > payload.len) return error.InvalidData;
            const term_len = std.mem.readInt(u16, payload[pos..][0..2], .little);
            pos += 2;

            if (pos + term_len > payload.len) return error.InvalidData;
            const term = payload[pos .. pos + term_len];
            pos += term_len;

            // Read num positions
            if (pos + 2 > payload.len) return error.InvalidData;
            const num_pos = std.mem.readInt(u16, payload[pos..][0..2], .little);
            pos += 2;

            if (num_pos > limits.MAX_POSITIONS_PER_TERM) return error.PositionCountTooLarge;

            pos_buf.clearRetainingCapacity();
            try pos_buf.ensureTotalCapacity(self.allocator, num_pos);

            var i: u16 = 0;
            while (i < num_pos) : (i += 1) {
                const res = try utils.readVarInt(payload[pos..]);
                const pos_value = std.math.cast(u32, res.val) orelse return error.PositionOutOfRange;
                pos_buf.appendAssumeCapacity(pos_value);
                pos += res.bytes_read;
            }

            try self.memtable.addPosting(term, doc_id, pos_buf.items);
        }
    }

    /// Field-Level Encryption (FLE) field-exclusion guard.
    ///
    /// Refuses to ingest a `TermPosting` whose `field` tag matches any entry
    /// in `excluded_fields`. The check runs before WAL append or memtable
    /// mutation so a rejected batch leaves the engine state unchanged
    /// (WRK-040, GAP-0010).
    ///
    /// We chose explicit `error.FieldExcluded` over silent skipping because
    /// silently dropping a sensitive field would let a misconfigured caller
    /// believe the field was indexed when it was not — the resulting search
    /// results would be incomplete in a way the caller could not detect.
    /// Returning the error forces the caller to handle the policy decision
    /// at the call site (filter, redact, or refuse) rather than rely on the
    /// engine's silence as documentation.
    pub fn indexDocumentExcluding(
        self: *Engine,
        doc_id: u64,
        terms: []const TermPosting,
        excluded_fields: []const []const u8,
    ) !void {
        self.assertOwnedByCurrentThread();
        for (terms) |t| {
            if (t.field) |f| {
                for (excluded_fields) |ef| {
                    if (std.mem.eql(u8, f, ef)) return error.FieldExcluded;
                }
            }
        }
        return self.indexDocument(doc_id, terms);
    }

    /// Index one document. After an error it is not in the index, unless
    /// later writes return `ReopenRequired`: then the next open decides. An
    /// automatic flush that fails after the write is logged, not returned;
    /// the next write tries it again first and returns its error if it
    /// fails again, without having written anything (SONNY-8470).
    ///
    /// A document id is used once: after `deleteDocument` it is refused with
    /// `error.DocumentDeleted`, before anything is written.
    pub fn indexDocument(self: *Engine, doc_id: u64, terms: []const TermPosting) !void {
        // Phase B2: acquire writer lock; multi-reader/single-writer guarantees
        // search-side iterators see consistent engine state for their full
        // lifetime. SEC-EXT-0701 thread-ownership assertion remains in place
        // — the lock allows multi-thread READS, but writes still flow through
        // the owning thread by contract.
        self.assertOwnedByCurrentThread();
        self.rw_lock.lockUncancelable(self.io);
        defer self.rw_lock.unlock(self.io);
        try self.checkWritable();
        // Validate inputs at the API boundary before any side effects
        // (SEC-EXT-0101, 0102, 0103, 0104, 0105, 0107, 0205, 0208).
        for (terms) |t| {
            if (t.term.len == 0) return error.EmptyTerm;
            if (t.term.len > limits.MAX_TERM_LEN) return error.TermTooLong;
            if (t.positions.len > limits.MAX_POSITIONS_PER_TERM) return error.PositionCountTooLarge;
            var i: usize = 1;
            while (i < t.positions.len) : (i += 1) {
                if (t.positions[i] < t.positions[i - 1]) return error.PositionsNotMonotonic;
            }
        }

        try self.checkNotDeleted(doc_id);

        // Before the claim: a flush covers every id claimed so far.
        try self.flushBeforeWrite();

        // Atomic claim of the next txn_id. fetchAdd returns the pre-add value,
        // which is the one this caller owns. .monotonic is sufficient: the
        // subsequent WAL append + sync provides the release boundary; no
        // other engine state ordering depends on this counter (Phase B1).
        const txn_id = self.next_txn_id.fetchAdd(1, .monotonic);

        // Serialize payload first; no memtable mutation yet.
        var payload_list: std.ArrayListUnmanaged(u8) = .empty;
        defer payload_list.deinit(self.allocator);

        // PERF-0011: pre-size the payload buffer with an upper-bound estimate
        // so the inner loop never reallocates. Each term contributes
        //   2 (term_len) + term.len + 2 (num_pos) + positions.len * 5
        // where 5 is the worst-case varint width for a u32 position. This is
        // an upper bound; the actual encoded size is typically smaller because
        // positions encode in 1-2 varint bytes.
        var estimated: usize = 0;
        for (terms) |t| {
            estimated += 4 + t.term.len + (t.positions.len * 5);
        }
        try payload_list.ensureTotalCapacity(self.allocator, estimated);

        var num_buf: [4]u8 = undefined;
        for (terms) |t| {
            const term_len_u16 = std.math.cast(u16, t.term.len) orelse return error.TermTooLong;
            std.mem.writeInt(u16, num_buf[0..2], term_len_u16, .little);
            try payload_list.appendSlice(self.allocator, num_buf[0..2]);
            try payload_list.appendSlice(self.allocator, t.term);

            const pos_len_u16 = std.math.cast(u16, t.positions.len) orelse return error.PositionCountTooLarge;
            std.mem.writeInt(u16, num_buf[0..2], pos_len_u16, .little);
            try payload_list.appendSlice(self.allocator, num_buf[0..2]);

            for (t.positions) |p| {
                var vbuf: [10]u8 = undefined;
                const written = try utils.writeVarInt(&vbuf, p);
                try payload_list.appendSlice(self.allocator, vbuf[0..written]);
            }
        }

        const rec = wal.WalRecord{
            .record_type = .index_doc,
            .txn_id = txn_id,
            .doc_id = doc_id,
            .payload = payload_list.items,
        };

        // WAL first — durable before in-memory mutation. If WAL append/sync
        // fails the memtable stays untouched and the next flush cannot diverge
        // from the durable log (QUAL-0007).
        //
        // WRK-025 (GAP-0012, GAP-0013): bracket the payload with BEGIN and
        // COMMIT records sharing the same txn_id. Replay applies the payload
        // only if it observes the matching COMMIT, so a crash between BEGIN
        // and COMMIT leaves no partial state on recovery. fsync once at the
        // end of the bracket — that is the durability boundary.
        const wal_start = self.wal_writer.offset;
        {
            errdefer self.rollbackWal(wal_start);
            try self.wal_writer.append(.{
                .record_type = .begin,
                .txn_id = txn_id,
                .doc_id = self.wal_writer.begin_tag,
                .payload = "",
            });
            try self.wal_writer.append(rec);
            try self.wal_writer.append(.{
                .record_type = .commit,
                .txn_id = txn_id,
                .doc_id = 0,
                .payload = "",
            });
            try self.wal_writer.sync();
        }

        // Only mutate memtable after WAL is durable. Note the txn_id was
        // already atomically claimed at the top of this function via
        // fetchAdd, so even though we now know the txn was durable, the
        // increment has already happened. A partial failure between
        // fetchAdd and the memtable mutation skips a txn id — this is
        // tolerated (WAL replay only applies records bracketed by a
        // matching COMMIT, so a gap in the txn_id sequence is harmless).
        {
            errdefer {
                self.rollbackWal(wal_start);
                self.reopen_required = true;
            }
            for (terms) |t| {
                try self.memtable.addPosting(t.term, doc_id, t.positions);
            }
        }

        // Auto-flush so memtable memory and the log are bounded regardless of
        // caller behavior (SEC-EXT-0702). The threshold is currently a compile-time
        // constant; configurable per-engine threshold is deferred.
        self.flushAfterWrite();
    }

    /// Index a batch of (doc_id, terms) pairs with a single trailing fsync.
    ///
    /// PERF-0001 / Phase B3: the dominant cost on the indexing hot path is
    /// the per-record `fsync` (the bench baseline at HEAD `9159059` shows
    /// 186 docs/s with one fsync per doc on znver2 / linux / ext4). This
    /// method amortizes a single fsync across every record in the batch,
    /// lifting the ceiling to roughly (batch_size * single-doc-throughput)
    /// up to the disk's IO queue depth.
    ///
    /// Each `DocBatch` entry gets its own transaction id and COMMIT, but only
    /// the first a BEGIN: one BEGIN per sync is what tells an interrupted
    /// write from later damage (`WalReader.laterWriteFollows`). Replay's
    /// "apply only if matching COMMIT observed" rule is preserved. A crash
    /// before the final `sync()` returns means none of the records in the
    /// batch are durable; after `sync()` returns, all of them are. The
    /// memtable is mutated only after `sync()` succeeds, so a sync failure
    /// leaves the engine state unchanged. Errors and automatic flushes as in
    /// `indexDocument`, for the batch as a whole.
    pub fn indexDocumentBatch(self: *Engine, docs: []const DocBatch) !void {
        self.assertOwnedByCurrentThread();
        self.rw_lock.lockUncancelable(self.io);
        defer self.rw_lock.unlock(self.io);
        if (docs.len == 0) return;
        try self.checkWritable();

        // Validate every doc's inputs up-front so a malformed entry deep in
        // the batch does not leave a partial WAL prefix on disk before the
        // final sync. Same checks as `indexDocument`.
        for (docs) |d| {
            for (d.terms) |t| {
                if (t.term.len == 0) return error.EmptyTerm;
                if (t.term.len > limits.MAX_TERM_LEN) return error.TermTooLong;
                if (t.positions.len > limits.MAX_POSITIONS_PER_TERM) return error.PositionCountTooLarge;
                var i: usize = 1;
                while (i < t.positions.len) : (i += 1) {
                    if (t.positions[i] < t.positions[i - 1]) return error.PositionsNotMonotonic;
                }
            }
            try self.checkNotDeleted(d.doc_id);
        }

        // The batch goes on top of a log that is just short of an automatic
        // flush, and replay has to accept both (SONNY-8470).
        const max_bytes = if (builtin.is_test) self.test_flush_bytes else limits.MAX_WAL_BYTES_BEFORE_FLUSH;
        var batch_bytes: u64 = 0;
        for (docs) |d| {
            for (d.terms) |t| batch_bytes += 4 + t.term.len + t.positions.len * 5;
        }
        if (batch_bytes > replayCap() - max_bytes) return error.BatchTooLarge;

        try self.flushBeforeWrite();

        // Reuse one payload buffer across the whole batch. Estimate
        // upper-bound capacity to avoid repeated reallocation on append.
        var payload_list: std.ArrayListUnmanaged(u8) = .empty;
        defer payload_list.deinit(self.allocator);
        var max_estimated: usize = 0;
        for (docs) |d| {
            var per_doc: usize = 0;
            for (d.terms) |t| per_doc += 4 + t.term.len + (t.positions.len * 5);
            if (per_doc > max_estimated) max_estimated = per_doc;
        }
        try payload_list.ensureTotalCapacity(self.allocator, max_estimated);

        // First pass: claim txn_ids and append every WAL record. No sync.
        // We claim ids in a tight loop up front so the WAL is densely
        // packed with the batch's records.
        var num_buf: [4]u8 = undefined;
        const wal_start = self.wal_writer.offset;
        var logged = false;
        errdefer if (!logged) self.rollbackWal(wal_start);
        for (docs, 0..) |d, i| {
            const txn_id = self.next_txn_id.fetchAdd(1, .monotonic);

            payload_list.clearRetainingCapacity();
            for (d.terms) |t| {
                const term_len_u16 = std.math.cast(u16, t.term.len) orelse return error.TermTooLong;
                std.mem.writeInt(u16, num_buf[0..2], term_len_u16, .little);
                try payload_list.appendSlice(self.allocator, num_buf[0..2]);
                try payload_list.appendSlice(self.allocator, t.term);

                const pos_len_u16 = std.math.cast(u16, t.positions.len) orelse return error.PositionCountTooLarge;
                std.mem.writeInt(u16, num_buf[0..2], pos_len_u16, .little);
                try payload_list.appendSlice(self.allocator, num_buf[0..2]);

                for (t.positions) |p| {
                    var vbuf: [10]u8 = undefined;
                    const written = try utils.writeVarInt(&vbuf, p);
                    try payload_list.appendSlice(self.allocator, vbuf[0..written]);
                }
            }

            if (i == 0) try self.wal_writer.append(.{
                .record_type = .begin,
                .txn_id = txn_id,
                .doc_id = self.wal_writer.begin_tag,
                .payload = "",
            });
            try self.wal_writer.append(.{
                .record_type = .index_doc,
                .txn_id = txn_id,
                .doc_id = d.doc_id,
                .payload = payload_list.items,
            });
            try self.wal_writer.append(.{
                .record_type = .commit,
                .txn_id = txn_id,
                .doc_id = 0,
                .payload = "",
            });
        }

        // ONE fsync covering the whole batch — the entire performance win.
        try self.wal_writer.sync();
        logged = true;

        // Now mutate the memtable for every doc. WAL is already durable;
        // failures here cannot diverge replay from on-disk state because
        // every doc's COMMIT was already written and synced.
        {
            errdefer {
                self.rollbackWal(wal_start);
                self.reopen_required = true;
            }
            for (docs) |d| {
                for (d.terms) |t| {
                    try self.memtable.addPosting(t.term, d.doc_id, t.positions);
                }
            }
        }

        // Auto-flush once if the batch pushed the memtable past the
        // threshold (SEC-EXT-0702). Single check at the end of the batch
        // matches the prior per-doc check semantics for any reasonable
        // batch size.
        self.flushAfterWrite();
    }

    /// Take a write that failed out of the log. Its records would otherwise
    /// be replayed although the caller was told it failed, and after a
    /// failed sync those behind them might not be reachable. The sync keeps a
    /// crash from bringing them back (SONNY-8470).
    fn rollbackWal(self: *Engine, offset: u64) void {
        self.wal_writer.rollback(offset) catch {
            self.reopen_required = true;
            return;
        };
        self.wal_writer.sync() catch {
            self.reopen_required = true;
        };
    }

    fn newBeginTag(io: std.Io) u64 {
        var bytes: [8]u8 = undefined;
        // fips-exempt: non-security — tells the log's own records from the
        // text of a document; it protects nothing (the HMAC does).
        io.random(&bytes);
        return @max(1, std.mem.readInt(u64, &bytes, .little));
    }

    /// Empty the log after a flush, once the manifest that covers it cannot
    /// be lost any more.
    fn resetWal(self: *Engine) !void {
        try utils.syncDir(self.io, self.dir);
        try self.wal_writer.rollback(0);
        self.wal_writer.begin_tag = newBeginTag(self.io);
    }

    /// Delete a document. Errors and a flush that is due as in
    /// `indexDocument`.
    pub fn deleteDocument(self: *Engine, doc_id: u64) !void {
        self.assertOwnedByCurrentThread();
        self.rw_lock.lockUncancelable(self.io);
        defer self.rw_lock.unlock(self.io);
        try self.checkWritable();
        try self.flushBeforeWrite();
        // Atomic claim (Phase B1).
        const txn_id = self.next_txn_id.fetchAdd(1, .monotonic);

        // Room first, so that nothing can fail once the delete is logged; it
        // takes effect only then (SONNY-8470).
        try self.memtable.tombstones.ensureUnusedCapacity(self.allocator, 1);
        try self.all_tombstones.ensureUnusedCapacity(self.allocator, 1);
        const wal_start = self.wal_writer.offset;

        const rec = wal.WalRecord{
            .record_type = .delete_doc,
            .txn_id = txn_id,
            .doc_id = doc_id,
        };

        // WRK-025 (GAP-0012, GAP-0013): bracket the delete with BEGIN/COMMIT
        // so a torn write between BEGIN and COMMIT is rolled back on replay.
        const begin_rec = wal.WalRecord{
            .record_type = .begin,
            .txn_id = txn_id,
            .doc_id = self.wal_writer.begin_tag,
            .payload = "",
        };
        const commit_rec = wal.WalRecord{
            .record_type = .commit,
            .txn_id = txn_id,
            .doc_id = 0,
            .payload = "",
        };
        {
            // Only up to the sync: from there on the delete stands.
            errdefer self.rollbackWal(wal_start);
            try self.wal_writer.append(begin_rec);
            try self.wal_writer.append(rec);
            try self.wal_writer.append(commit_rec);
            try self.wal_writer.sync();
        }
        self.memtable.tombstones.putAssumeCapacity(doc_id, {});
        // Mirror into the engine-wide aggregated set so isDeleted is O(1)
        // (PERF-0006, WRK-031).
        self.all_tombstones.putAssumeCapacity(doc_id, {});
        // No automatic flush here: a delete adds no document to the memtable,
        // so one that is due already ran at the top (SEC-EXT-0702).
    }

    fn replayCap() u64 {
        return if (builtin.is_test) test_replay_cap else limits.MAX_WAL_REPLAY_AGGREGATE_BYTES;
    }

    fn flushDue(self: *const Engine) bool {
        const limit = if (builtin.is_test) self.test_flush_docs else limits.DEFAULT_MEMTABLE_FLUSH_THRESHOLD_DOCS;
        const max_bytes = if (builtin.is_test) self.test_flush_bytes else limits.MAX_WAL_BYTES_BEFORE_FLUSH;
        return self.memtable.total_docs >= limit or self.wal_writer.offset >= max_bytes;
    }

    /// The automatic flush after a write. The write is durable and applied,
    /// so it succeeds even if this fails. The memtable then stays full,
    /// which makes the next write flush first (SONNY-8470).
    fn flushAfterWrite(self: *Engine) void {
        if (!self.flushDue()) return;
        // The writer lock is held; Io.RwLock is non-reentrant.
        self.flushLocked() catch |err| {
            std.log.warn("fts-storage: automatic flush failed ({s}); the next write tries it again first", .{@errorName(err)});
        };
    }

    /// Repeat an automatic flush that failed, before anything of the next
    /// write is logged: its error means that this write did not happen, and
    /// the memtable stays bounded (SONNY-8470).
    fn flushBeforeWrite(self: *Engine) !void {
        if (self.flushDue()) try self.flushLocked();
    }

    /// Write the memtable to a segment now. Returns its own error; nothing
    /// is lost then, and it can be called again.
    pub fn flush(self: *Engine) !void {
        self.assertOwnedByCurrentThread();
        self.rw_lock.lockUncancelable(self.io);
        defer self.rw_lock.unlock(self.io);
        return self.flushLocked();
    }

    /// `flush()` minus the lock — internal entry called by code paths that
    /// already hold `self.rw_lock` (indexDocument auto-flush, bg-flush
    /// worker). Io.RwLock does not support recursive acquisition, so callers
    /// MUST hold the writer lock; callers that don't go through `flush()`
    /// instead.
    fn flushLocked(self: *Engine) !void {
        try self.checkWritable();
        if (self.memtable.dictionary.count() == 0 and self.memtable.tombstones.count() == 0) return;

        const next_segment_id = self.current_manifest.counter + 1;

        // PHASES 1 and 2 are guarded by errdefers so a partial failure
        // (segment on disk but no manifest referencing it, or in-memory
        // manifest mutated but not durably persisted) is rolled back.
        // PHASE 3 runs after `phase2_done = true`, by which point the
        // manifest is durable and the segment is officially live — so the
        // unwinding errdefers must check the flag before firing (QUAL-0005).
        var phase2_done: bool = false;

        // Snapshot pre-flush manifest state so we can restore on failure.
        const old_total_docs = self.current_manifest.total_docs;
        const old_counter = self.current_manifest.counter;
        const old_last_checkpoint_lsn = self.current_manifest.last_checkpoint_lsn;

        // PHASE 1: write the segment to disk. Until the manifest pointing at
        // this segment is durable the segment is provisional — if anything
        // after this point fails we must remove it so it does not become an
        // orphan referenced by no manifest.
        //
        // Segment file data is fsynced inside SegmentWriter.writeFile (GSP-7)
        // so Phase 2's durable manifest never references volatile pages.
        //
        // Pre-format the segment directory name so the errdefer below cannot
        // itself fail — defer expressions cannot contain `return`/`try`.
        var seg_name_buf: [32]u8 = undefined;
        const seg_name = std.fmt.bufPrint(&seg_name_buf, "seg_{d}", .{next_segment_id}) catch unreachable;

        var writer = segment.SegmentWriter{
            .io = self.io,
            .dir = self.seg_dir,
            .allocator = self.allocator,
            .segment_id = next_segment_id,
            .aead_key = self.aead_key,
        };
        errdefer if (!phase2_done) {
            self.seg_dir.deleteTree(self.io, seg_name) catch {};
        };
        try writer.writeMemtable(&self.memtable);

        // Open it and make all the room PHASE 3 needs now: once the manifest
        // names the segment, nothing may fail that would leave its documents
        // in the memtable as well (SONNY-8470).
        var seg_reader = try segment.SegmentReader.initWithAead(
            self.io,
            self.allocator,
            self.seg_dir,
            next_segment_id,
            self.aead_key,
        );
        errdefer if (!phase2_done) seg_reader.deinit();
        try self.segments.ensureUnusedCapacity(self.allocator, 1);
        try self.all_norms.ensureUnusedCapacity(self.allocator, seg_reader.norms.count());
        if (self.current_manifest.segments.items.len >= limits.MAX_SEGMENTS_PER_MANIFEST) return error.SegmentCountTooLarge;

        // Add to manifest. created_lsn carries the last txn that contributed
        // to this segment so downstream consumers can order segments by
        // sealing LSN (QUAL-0014, WRK-018). level=0 marks a freshly flushed
        // memtable; non-zero levels are reserved for future tiered
        // compaction (WRK-041).
        try self.current_manifest.segments.append(self.allocator, .{
            .id = next_segment_id,
            .doc_count = self.memtable.total_docs,
            .tombstone_count = self.memtable.tombstones.count(),
            .created_lsn = self.next_txn_id.load(.monotonic) - 1,
            .level = 0,
        });
        errdefer if (!phase2_done) {
            _ = self.current_manifest.segments.pop();
        };

        // Plumb running totals up to the manifest (QUAL-0006, DC-2, DC-3,
        // GAP-0007). avg_doc_len is updated here using a length-weighted
        // rolling average across segments so BM25 length normalization has
        // a stable corpus statistic (WRK-035, GAP-0005, GAP-0006).
        //
        // Snapshot pre-update avg/total so the errdefer below can restore.
        const old_avg_doc_len = self.current_manifest.avg_doc_len;

        // Compute total token length of the memtable about to be sealed:
        // sum of tf across every (term, posting). This matches what
        // SegmentWriter.writeNorms persists per-doc.
        const total_doc_len_seg: u64 = blk: {
            var sum: u64 = 0;
            var it = self.memtable.dictionary.iterator();
            while (it.next()) |entry| {
                // PERF-0016 SoA: sum tfs directly off the parallel tfs array;
                // no need to materialize a MemPosting view per row.
                for (entry.value_ptr.tfs.items) |tf| sum += tf;
            }
            break :blk sum;
        };

        self.current_manifest.total_docs += self.memtable.total_docs;
        self.current_manifest.counter += 1;
        self.current_manifest.last_checkpoint_lsn = self.next_txn_id.load(.monotonic) - 1;

        // Rolling, length-weighted average: prev_total_len = old_avg * old_doc_count,
        // new_avg = (prev_total_len + this_seg_total_len) / new_doc_count.
        // Guard against div-by-zero when total_docs ends up zero (shouldn't
        // happen post-update, but cheap to be defensive).
        if (self.current_manifest.total_docs > 0) {
            const prev_total_len: u64 = @as(u64, old_avg_doc_len) * old_total_docs;
            const new_avg: u64 = @divTrunc(prev_total_len + total_doc_len_seg, self.current_manifest.total_docs);
            self.current_manifest.avg_doc_len = std.math.cast(u32, new_avg) orelse std.math.maxInt(u32);
        }
        errdefer if (!phase2_done) {
            self.current_manifest.total_docs = old_total_docs;
            self.current_manifest.counter = old_counter;
            self.current_manifest.last_checkpoint_lsn = old_last_checkpoint_lsn;
            self.current_manifest.avg_doc_len = old_avg_doc_len;
        };

        // PHASE 2: durably write the manifest. After this returns successfully
        // the segment is officially live and the errdefers above must NOT fire
        // for any subsequent failure.
        const man_file = if (self.current_manifest.counter % 2 == 0) "manifest.a" else "manifest.b";
        try self.current_manifest.writeToFileWithHmac(
            self.io,
            self.dir,
            man_file,
            self.allocator,
            self.hmac_key,
        );
        phase2_done = true;

        // PHASE 3: nothing here may fail.
        //
        // Truncate WAL. The records it contained are now redundant with the
        // segment + manifest pair; if they stay, replay skips them because
        // of the manifest's checkpoint.
        self.resetWal() catch |err| {
            std.log.warn("fts-storage: log not truncated after a flush ({s})", .{@errorName(err)});
        };

        self.segments.appendAssumeCapacity(seg_reader);

        // Fold the new segment's norms into the engine-wide aggregated map.
        // First-write-wins (`getOrPutValue`) preserves the historical
        // break-on-first-match semantics from the per-segment scan loop.
        var n_it = seg_reader.norms.iterator();
        while (n_it.next()) |entry| {
            const gop = self.all_norms.getOrPutAssumeCapacity(entry.key_ptr.*);
            if (!gop.found_existing) gop.value_ptr.* = entry.value_ptr.*;
        }

        // Clear memtable.
        self.memtable.deinit();
        self.memtable = segment.Memtable.init(self.allocator);
    }

    /// Background-flush entry point. Phase B5 (PERF-0010): kicks off a
    /// worker thread that runs `flush()` and returns immediately. The
    /// caller can continue with non-engine CPU work; any other engine
    /// call (read or write) blocks on the rw-lock until the worker
    /// finishes. Use `flushWait` to join the worker and surface its
    /// error, or `deinit` (which auto-joins).
    ///
    /// Errors are deferred to the join point. If a previous `flushAsync`
    /// is still in flight, the call blocks waiting for it (queue-of-one
    /// semantics — keeps the API simple at v0.1).
    pub fn flushAsync(self: *Engine) !void {
        self.assertOwnedByCurrentThread();
        // Drain any prior worker before starting a new one.
        try self.flushWait();
        const thread = try std.Thread.spawn(.{}, flushWorker, .{self});
        self.pending_flush = thread;
    }

    /// Join any in-flight `flushAsync` worker and propagate its error.
    /// Safe to call even if no worker is active (no-op in that case).
    pub fn flushWait(self: *Engine) !void {
        self.assertOwnedByCurrentThread();
        if (self.pending_flush) |thr| {
            thr.join();
            self.pending_flush = null;
            if (self.pending_flush_err) |err| {
                self.pending_flush_err = null;
                return err;
            }
        }
    }

    /// Worker entry-point for flushAsync. Runs on a spawned std.Thread —
    /// NOT the owning thread, so it must bypass `assertOwnedByCurrentThread`
    /// by going through the locked path directly. The rw-lock provides the
    /// happens-before guarantee for the engine state mutation.
    fn flushWorker(self: *Engine) void {
        // Take the writer lock so reader threads see a consistent
        // engine state for the duration of the flush.
        self.rw_lock.lockUncancelable(self.io);
        defer self.rw_lock.unlock(self.io);
        self.flushLocked() catch |err| {
            self.pending_flush_err = err;
        };
    }

    /// Manually merge every existing segment into one. Tombstoned docs are
    /// folded into the merged segment by exclusion (they simply don't appear
    /// in any posting list of the new segment), so the engine-wide tombstone
    /// set can be cleared afterwards.
    ///
    /// This is the minimum-viable form of WRK-041 (GAP-0003). Background
    /// scheduling, leveled compaction (L0 -> L1 -> ...), and concurrent
    /// query stability during compaction are explicitly deferred. The new
    /// merged segment is marked `level = 1` to distinguish it from raw
    /// flushed memtables; future tiered compaction can rely on this.
    ///
    /// No-op if fewer than 2 segments exist.
    pub fn compact(self: *Engine) !void {
        self.assertOwnedByCurrentThread();
        self.rw_lock.lockUncancelable(self.io);
        defer self.rw_lock.unlock(self.io);
        try self.checkWritable();
        if (self.segments.items.len <= 1) return;

        // Build a fresh in-memory memtable holding every (term, doc_id,
        // positions) tuple from the existing segments, skipping any doc_id
        // present in the engine-wide tombstone set.
        var merged_mt = segment.Memtable.init(self.allocator);
        defer merged_mt.deinit();

        for (self.segments.items) |*seg_reader| {
            var term_it = seg_reader.dictionary.iterator();
            while (term_it.next()) |entry| {
                const term = entry.key_ptr.*;
                if (try seg_reader.search(term)) |iter_val| {
                    var post_it = iter_val;
                    defer post_it.deinit();
                    while (try post_it.next()) |posting| {
                        if (self.all_tombstones.contains(posting.doc_id)) continue;
                        try merged_mt.addPosting(term, posting.doc_id, posting.positions);
                    }
                }
            }
        }

        // Write the merged memtable as a new segment. Use a counter-derived
        // segment id (matches `flush`'s naming scheme) so the on-disk path
        // never collides with a pre-existing seg_*.
        const new_segment_id = self.current_manifest.counter + 1;
        var writer = segment.SegmentWriter{
            .io = self.io,
            .dir = self.seg_dir,
            .allocator = self.allocator,
            .segment_id = new_segment_id,
            .aead_key = self.aead_key,
        };
        // As in `flushLocked`: all that can fail comes before the manifest.
        var committed = false;
        var new_name_buf: [32]u8 = undefined;
        const new_name = std.fmt.bufPrint(&new_name_buf, "seg_{d}", .{new_segment_id}) catch unreachable;
        errdefer if (!committed) {
            self.seg_dir.deleteTree(self.io, new_name) catch {};
        };
        try writer.writeMemtable(&merged_mt);
        var new_reader = try segment.SegmentReader.initWithAead(
            self.io,
            self.allocator,
            self.seg_dir,
            new_segment_id,
            self.aead_key,
        );
        errdefer if (!committed) new_reader.deinit();
        var new_norms = try new_reader.norms.clone(self.allocator);
        errdefer if (!committed) new_norms.deinit(self.allocator);
        // Deletes that are still in the memtable go on applying: their
        // documents may be there as well (SONNY-8470).
        var new_tombstones = try self.memtable.tombstones.clone(self.allocator);
        errdefer if (!committed) new_tombstones.deinit(self.allocator);

        // Snapshot old segment ids so we can delete their on-disk directories
        // after the manifest swap commits.
        const old_segments_to_delete = try self.allocator.alloc(u64, self.current_manifest.segments.items.len);
        defer self.allocator.free(old_segments_to_delete);
        for (self.current_manifest.segments.items, 0..) |s, i| old_segments_to_delete[i] = s.id;

        // Replace the manifest's segment list with just the merged entry.
        var next_manifest = self.current_manifest;
        next_manifest.segments = .empty;
        errdefer if (!committed) next_manifest.segments.deinit(self.allocator);
        try next_manifest.segments.append(self.allocator, .{
            .id = new_segment_id,
            .doc_count = merged_mt.total_docs,
            .tombstone_count = 0,
            .created_lsn = self.next_txn_id.load(.monotonic) - 1,
            .level = 1,
        });
        // GSP-8 (graph-storage parity): compaction is the one point where
        // the whole live corpus is materialized, so heal the checkpoint-
        // granular corpus stats here — deletes never decrement total_docs
        // and BM25 consumes both fields (search.zig computeScore). Re-index
        // double-counting across segments remains documented in
        // search.zig:134-138; after compact there is a single segment, so
        // the healed values are exact.
        const merged_token_len: u64 = blk: {
            var sum: u64 = 0;
            var stat_it = merged_mt.dictionary.iterator();
            while (stat_it.next()) |entry| {
                for (entry.value_ptr.tfs.items) |tf| sum += tf;
            }
            break :blk sum;
        };
        next_manifest.total_docs = merged_mt.total_docs;
        next_manifest.avg_doc_len = if (merged_mt.total_docs > 0)
            std.math.cast(u32, @divTrunc(merged_token_len, merged_mt.total_docs)) orelse std.math.maxInt(u32)
        else
            0;
        next_manifest.counter += 1;
        const man_file = if (next_manifest.counter % 2 == 0) "manifest.a" else "manifest.b";
        try next_manifest.writeToFileWithHmac(
            self.io,
            self.dir,
            man_file,
            self.allocator,
            self.hmac_key,
        );
        committed = true;
        self.current_manifest.deinit(self.allocator);
        self.current_manifest = next_manifest;

        // Close old SegmentReaders; there is room for the new one.
        for (self.segments.items) |*sr| sr.deinit();
        self.segments.clearRetainingCapacity();
        self.segments.appendAssumeCapacity(new_reader);

        // Delete old segment directories. Best-effort: failure to delete a
        // stale directory does not invalidate the merged segment, it just
        // leaks disk space until the next process boot can clean up.
        // They stay if the new manifest could still be lost.
        const durable = if (utils.syncDir(self.io, self.dir)) |_| true else |_| false;
        if (durable) for (old_segments_to_delete) |sid| {
            var name_buf: [32]u8 = undefined;
            const seg_name = std.fmt.bufPrint(&name_buf, "seg_{d}", .{sid}) catch continue;
            self.seg_dir.deleteTree(self.io, seg_name) catch {};
        };

        // Aggregated tombstones are now baked into the merged segment by
        // exclusion, so only the memtable's are left.
        self.all_tombstones.deinit(self.allocator);
        self.all_tombstones = new_tombstones;

        // The aggregated norms map is that of the merged segment. The
        // historical first-segment-wins semantics is trivially preserved
        // because there is only one segment left after compact.
        self.all_norms.deinit(self.allocator);
        self.all_norms = new_norms;
    }
};

// ============================================================================
// Unit Tests
// ============================================================================

test "Engine index, flush, and recover" {
    const alloc = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const io = std.Io.Threaded.global_single_threaded.io();

    {
        var eng = try Engine.init(io, alloc, tmp_dir.dir);
        defer eng.deinit();

        const t1 = TermPosting{ .term = "hello", .positions = &[_]u32{ 1, 5 } };
        const t2 = TermPosting{ .term = "world", .positions = &[_]u32{2} };

        try eng.indexDocument(1, &[_]TermPosting{ t1, t2 });
        try eng.indexDocument(2, &[_]TermPosting{t1});
        try eng.deleteDocument(2);

        // Before flush: documents in memtable, 0 segments
        try std.testing.expectEqual(@as(usize, 2), eng.memtable.dictionary.count());
        try std.testing.expectEqual(@as(usize, 1), eng.memtable.tombstones.count());
        try std.testing.expectEqual(@as(usize, 0), eng.segments.items.len);

        try eng.flush();

        // After flush: 1 segment, memtable empty
        try std.testing.expectEqual(@as(usize, 0), eng.memtable.dictionary.count());
        try std.testing.expectEqual(@as(usize, 1), eng.segments.items.len);
        try std.testing.expectEqual(@as(usize, 1), eng.current_manifest.counter);
    }

    {
        // Re-open engine
        var eng2 = try Engine.init(io, alloc, tmp_dir.dir);
        defer eng2.deinit();

        // Manifest should have loaded the segment
        try std.testing.expectEqual(@as(usize, 1), eng2.current_manifest.counter);
        try std.testing.expectEqual(@as(usize, 1), eng2.segments.items.len);

        // Memtable should be empty (WAL was truncated on flush)
        try std.testing.expectEqual(@as(usize, 0), eng2.memtable.dictionary.count());
        try std.testing.expectEqual(@as(usize, 0), eng2.memtable.tombstones.count());

        // Index another document to test WAL recovery
        const t3 = TermPosting{ .term = "test", .positions = &[_]u32{10} };
        try eng2.indexDocument(3, &[_]TermPosting{t3});
    }

    {
        // Re-open engine again without flushing
        var eng3 = try Engine.init(io, alloc, tmp_dir.dir);
        defer eng3.deinit();

        // Manifest loaded 1 segment
        try std.testing.expectEqual(@as(usize, 1), eng3.current_manifest.counter);
        try std.testing.expectEqual(@as(usize, 1), eng3.segments.items.len);

        // WAL replayed doc 3
        try std.testing.expectEqual(@as(usize, 1), eng3.memtable.dictionary.count());
        try std.testing.expect(eng3.memtable.dictionary.contains("test"));
    }
}

// `Engine.flushAsync` is exercised only by integration tests that
// configure a multi-threaded `std.Io`. Unit tests use
// `std.Io.Threaded.global_single_threaded`, whose event loop services a
// single thread; a spawned flush worker would deadlock on the rw-lock's
// futex_wait against the same io. The flushAsync entry-point's
// correctness is covered by direct invocation of flushLocked() inside
// the synchronous flush() unit tests.

test "Engine.indexDocumentBatch — 64-doc batch matches per-doc semantics" {
    // Phase B3 group-commit gate. Pins three properties:
    //   1. After indexDocumentBatch, every doc in the batch is searchable.
    //   2. txn_id allocation is monotonic across the batch.
    //   3. A re-open replays the entire batch identically to N independent
    //      indexDocument calls — same memtable, same dictionary, same set of
    //      doc_ids visible to search.
    const alloc = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();

    const N: usize = 64;
    {
        var eng = try Engine.init(io, alloc, tmp_dir.dir);
        defer eng.deinit();

        const txn_before = eng.next_txn_id.load(.monotonic);

        var docs_buf: [N]DocBatch = undefined;
        const positions = [_]u32{ 0, 1 };
        // Per-doc TermPosting array — share `term` slice across docs because
        // the engine copies on insert.
        var term_buf: [N]TermPosting = undefined;
        var i: usize = 0;
        while (i < N) : (i += 1) {
            term_buf[i] = .{ .term = "batch", .positions = &positions };
            docs_buf[i] = .{ .doc_id = 100 + i, .terms = term_buf[i .. i + 1] };
        }
        try eng.indexDocumentBatch(&docs_buf);

        try std.testing.expectEqual(txn_before + N, eng.next_txn_id.load(.monotonic));

        // Every doc must be searchable in the memtable.
        try std.testing.expect(eng.memtable.dictionary.contains("batch"));
        const list = eng.memtable.dictionary.get("batch").?;
        try std.testing.expectEqual(@as(u64, N), list.df);
    }

    {
        // Re-open: WAL replay must yield the same memtable state.
        var eng2 = try Engine.init(io, alloc, tmp_dir.dir);
        defer eng2.deinit();
        try std.testing.expect(eng2.memtable.dictionary.contains("batch"));
        const list = eng2.memtable.dictionary.get("batch").?;
        try std.testing.expectEqual(@as(u64, N), list.df);
        // next_txn_id picks up where the batch left off (no gaps, all
        // bracketed by matching COMMIT records, so all were applied).
        try std.testing.expectEqual(@as(u64, N + 1), eng2.next_txn_id.load(.monotonic));
    }
}

test "Engine.indexDocumentBatch — empty batch is a no-op" {
    const alloc = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();

    var eng = try Engine.init(io, alloc, tmp_dir.dir);
    defer eng.deinit();
    const txn_before = eng.next_txn_id.load(.monotonic);
    try eng.indexDocumentBatch(&[_]DocBatch{});
    try std.testing.expectEqual(txn_before, eng.next_txn_id.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), eng.memtable.total_docs);
}

test "Engine.indexDocumentBatch — invalid doc rejects whole batch" {
    const alloc = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();

    var eng = try Engine.init(io, alloc, tmp_dir.dir);
    defer eng.deinit();
    const txn_before = eng.next_txn_id.load(.monotonic);

    const good_pos = [_]u32{0};
    const bad_pos = [_]u32{ 2, 1 }; // not monotonic
    const t_good = TermPosting{ .term = "good", .positions = &good_pos };
    const t_bad = TermPosting{ .term = "bad", .positions = &bad_pos };
    const docs = [_]DocBatch{
        .{ .doc_id = 1, .terms = &[_]TermPosting{t_good} },
        .{ .doc_id = 2, .terms = &[_]TermPosting{t_bad} }, // poisons whole batch
    };
    try std.testing.expectError(error.PositionsNotMonotonic, eng.indexDocumentBatch(&docs));

    // No txn_ids consumed, no memtable mutation, no WAL records appended.
    try std.testing.expectEqual(txn_before, eng.next_txn_id.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), eng.memtable.total_docs);
}

test "Engine.all_norms aggregates across segments" {
    // BM25 norm lookup uses an engine-wide aggregated map (O(1)) instead of
    // a per-segment scan (O(segments)). This test pins three behaviors:
    //   1. On flush, the new segment's norms are folded into all_norms.
    //   2. First-segment-wins semantics is preserved across multi-segment
    //      writes — the oldest segment's value wins for shared doc_ids.
    //   3. On re-open, all_norms is rebuilt from disk.
    const alloc = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();

    {
        var eng = try Engine.init(io, alloc, tmp_dir.dir);
        defer eng.deinit();

        // Segment 0: doc 1 with 3 positions (norm=3), doc 2 with 1 position
        const t1a = TermPosting{ .term = "alpha", .positions = &[_]u32{ 0, 1, 2 } };
        const t1b = TermPosting{ .term = "beta", .positions = &[_]u32{0} };
        try eng.indexDocument(1, &[_]TermPosting{t1a});
        try eng.indexDocument(2, &[_]TermPosting{t1b});
        try eng.flush();

        // After first flush, all_norms must hold both doc lengths.
        try std.testing.expectEqual(@as(?u32, 3), eng.all_norms.get(1));
        try std.testing.expectEqual(@as(?u32, 1), eng.all_norms.get(2));

        // Segment 1: doc 3 (norm=2), and doc 1 re-indexed with 5 positions.
        const t2a = TermPosting{ .term = "alpha", .positions = &[_]u32{ 10, 11, 12, 13, 14 } };
        const t2b = TermPosting{ .term = "gamma", .positions = &[_]u32{ 0, 1 } };
        try eng.indexDocument(1, &[_]TermPosting{t2a});
        try eng.indexDocument(3, &[_]TermPosting{t2b});
        try eng.flush();

        // After second flush: doc 1 is in BOTH segments but the older
        // segment's value wins (3, not 5) — first-segment-wins semantics.
        try std.testing.expectEqual(@as(?u32, 3), eng.all_norms.get(1));
        try std.testing.expectEqual(@as(?u32, 1), eng.all_norms.get(2));
        try std.testing.expectEqual(@as(?u32, 2), eng.all_norms.get(3));

        // Memtable doc is intentionally absent from all_norms (norms are
        // computed at flush time only). DEFAULT_DOC_LEN fallback applies.
        const t3 = TermPosting{ .term = "delta", .positions = &[_]u32{ 0, 1, 2, 3 } };
        try eng.indexDocument(4, &[_]TermPosting{t3});
        try std.testing.expectEqual(@as(?u32, null), eng.all_norms.get(4));
    }

    {
        // Re-open: all_norms must rebuild from disk (init walks segments).
        var eng = try Engine.init(io, alloc, tmp_dir.dir);
        defer eng.deinit();
        try std.testing.expectEqual(@as(?u32, 3), eng.all_norms.get(1));
        try std.testing.expectEqual(@as(?u32, 1), eng.all_norms.get(2));
        try std.testing.expectEqual(@as(?u32, 2), eng.all_norms.get(3));
    }
}

test "Engine.init tolerates truncated WAL tail" {
    const alloc = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();

    // Phase A: index 3 docs, then deliberately truncate the WAL mid-record.
    {
        var eng = try Engine.init(io, alloc, tmp_dir.dir);
        defer eng.deinit();
        const t = TermPosting{ .term = "x", .positions = &[_]u32{1} };
        try eng.indexDocument(1, &[_]TermPosting{t});
        try eng.indexDocument(2, &[_]TermPosting{t});
        try eng.indexDocument(3, &[_]TermPosting{t});
    }

    // Truncate the WAL by 3 bytes (well inside the last record's CRC region)
    // to simulate a crash mid-write.
    {
        var wal_dir = try tmp_dir.dir.openDir(io, "wal", .{});
        defer wal_dir.close(io);
        const f = try wal_dir.openFile(io, "fts.wal", .{ .mode = .read_write });
        defer f.close(io);
        const sz = (try f.stat(io)).size;
        try f.setLength(io, sz - 3);
    }

    // Phase B: reopen — must succeed; recovery should find at least the first
    // doc (the last record is torn, earlier ones must replay cleanly).
    {
        var eng = try Engine.init(io, alloc, tmp_dir.dir);
        defer eng.deinit();
        try std.testing.expect(eng.memtable.dictionary.contains("x"));
    }
}

test "Engine.init fails closed when both manifests corrupt" {
    const alloc = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();

    // Bootstrap a valid engine and flush twice so both manifest.a and
    // manifest.b exist on disk (the manifest A/B rotation alternates by
    // counter parity, so two flushes guarantees both slots are populated).
    {
        var eng = try Engine.init(io, alloc, tmp_dir.dir);
        defer eng.deinit();
        const t = TermPosting{ .term = "x", .positions = &[_]u32{1} };
        try eng.indexDocument(1, &[_]TermPosting{t});
        try eng.flush();
        try eng.indexDocument(2, &[_]TermPosting{t});
        try eng.flush();
    }

    // Corrupt both manifest files in place. Flipping the trailing byte
    // breaks the CRC suffix that loadManifest validates.
    const corrupt_byte = [_]u8{0xFF};
    for ([_][]const u8{ "manifest.a", "manifest.b" }) |name| {
        const f = tmp_dir.dir.openFile(io, name, .{ .mode = .read_write }) catch continue;
        defer f.close(io);
        const sz = (try f.stat(io)).size;
        try f.writePositionalAll(io, &corrupt_byte, sz - 1);
    }

    // Reopen — must fail loud, not silently start fresh. Silent fail-open
    // here would drop every previously flushed segment from view, masking
    // tampering or storage corruption (SEC-EXT-0304, GAP-0028).
    try std.testing.expectError(error.ManifestCorrupt, Engine.init(io, alloc, tmp_dir.dir));
}

test "HMAC: WAL roundtrip with key" {
    // SEC-02, SEC-EXT-0401, GAP-0027: opt-in HMAC-SHA256 envelopes on WAL
    // and manifest. Same key roundtrips cleanly; wrong key must fail loud
    // with error.HmacMismatch rather than silently falling through.
    const alloc = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();

    const key = "test-hmac-key-32-bytes-padding!!";
    {
        var eng = try Engine.initWithConfig(io, alloc, tmp_dir.dir, .{ .hmac_key = key });
        defer eng.deinit();
        const t = TermPosting{ .term = "secret", .positions = &[_]u32{1} };
        try eng.indexDocument(1, &[_]TermPosting{t});
        try eng.flush();
    }

    // Reopen with same key — succeeds.
    {
        var eng = try Engine.initWithConfig(io, alloc, tmp_dir.dir, .{ .hmac_key = key });
        defer eng.deinit();
        try std.testing.expectEqual(@as(usize, 1), eng.segments.items.len);
    }

    // Reopen with WRONG key — must fail loud.
    {
        const result = Engine.initWithConfig(
            io,
            alloc,
            tmp_dir.dir,
            .{ .hmac_key = "different-key-32-bytes-padding!!" },
        );
        try std.testing.expectError(error.HmacMismatch, result);
    }
}

test "AES-GCM: segment encryption roundtrip" {
    // WRK-038, GAP-0009, SEC-EXT-0402: opt-in AES-256-GCM segment-at-rest
    // encryption. Same key roundtrips cleanly; absent key must fail to
    // open a previously-encrypted segment.
    const alloc = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();

    // Exactly 32 bytes = Aes256Gcm key length.
    const key = "32-bytes-of-aes-gcm-key-PLEASE!!";
    try std.testing.expectEqual(@as(usize, 32), key.len);

    {
        var eng = try Engine.initWithConfig(io, alloc, tmp_dir.dir, .{ .aead_key = key });
        defer eng.deinit();
        const t = TermPosting{ .term = "ciphertext", .positions = &[_]u32{1} };
        try eng.indexDocument(1, &[_]TermPosting{t});
        try eng.flush();
    }

    // Reopen with same key — succeeds, segment loads and search works.
    {
        var eng = try Engine.initWithConfig(io, alloc, tmp_dir.dir, .{ .aead_key = key });
        defer eng.deinit();
        try std.testing.expectEqual(@as(usize, 1), eng.segments.items.len);

        // Confirm the encrypted postings are actually queryable.
        const search = @import("search.zig");
        var iter = try search.TermIterator.init(alloc, eng, "ciphertext");
        defer iter.deinit();
        const m = (try iter.next()).?;
        try std.testing.expectEqual(@as(u64, 1), m.doc_id);
    }

    // Reopen with NO key — must fail. The exact error depends on which
    // path detects the mismatch first: AEAD tag verification fails with
    // AuthenticationFailed, but the size/count check in the dictionary
    // parser may trip first with InvalidData or Incomplete.
    {
        const result = Engine.initWithConfig(io, alloc, tmp_dir.dir, .{});
        try std.testing.expect(std.meta.isError(result));
    }
}

test "FLE: indexDocumentExcluding rejects excluded field" {
    // WRK-040, GAP-0010: field-exclusion guard refuses to ingest a posting
    // whose `field` tag matches any entry in `excluded_fields`. The error
    // is explicit (`error.FieldExcluded`) rather than a silent skip — a
    // silently dropped sensitive field would mask a policy misconfiguration.
    const alloc = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();

    var eng = try Engine.init(io, alloc, tmp_dir.dir);
    defer eng.deinit();

    const ssn_post = TermPosting{ .term = "ssn", .positions = &[_]u32{1}, .field = "ssn" };
    const excluded = [_][]const u8{"ssn"};
    try std.testing.expectError(
        error.FieldExcluded,
        eng.indexDocumentExcluding(1, &[_]TermPosting{ssn_post}, &excluded),
    );

    // A non-excluded field is ingested normally.
    const name_post = TermPosting{ .term = "alice", .positions = &[_]u32{2}, .field = "name" };
    try eng.indexDocumentExcluding(2, &[_]TermPosting{name_post}, &excluded);
    try std.testing.expect(eng.memtable.dictionary.contains("alice"));

    // A null-field posting bypasses the field check (the caller did not
    // opt into field tagging for this term).
    const untagged = TermPosting{ .term = "untagged", .positions = &[_]u32{3} };
    try eng.indexDocumentExcluding(3, &[_]TermPosting{untagged}, &excluded);
    try std.testing.expect(eng.memtable.dictionary.contains("untagged"));
}

test "WAL replay drops uncommitted (no COMMIT) records" {
    // WRK-025 (GAP-0012, GAP-0013): a BEGIN + payload pair on disk without
    // its matching COMMIT must not be applied on replay. Simulate a crash
    // between BEGIN and COMMIT by manually appending a BEGIN + INDEX_DOC
    // pair for a "ghost" doc, with no COMMIT to seal them.
    const alloc = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();

    // Bootstrap with one real, committed indexDocument.
    {
        var eng = try Engine.init(io, alloc, tmp_dir.dir);
        defer eng.deinit();
        const t = TermPosting{ .term = "real", .positions = &[_]u32{1} };
        try eng.indexDocument(1, &[_]TermPosting{t});
    }

    // Manually append BEGIN(txn=999) + INDEX_DOC(txn=999, doc=42, term="ghost")
    // with NO COMMIT to the WAL.
    {
        var wal_dir = try tmp_dir.dir.openDir(io, "wal", .{});
        defer wal_dir.close(io);
        const f = try wal_dir.openFile(io, "fts.wal", .{ .mode = .read_write });
        defer f.close(io);
        const sz = (try f.stat(io)).size;

        const begin = wal.WalRecord{
            .record_type = .begin,
            .txn_id = 999,
            .doc_id = 0,
            .payload = "",
        };

        // Build the index_doc payload by hand: term_len(u16=5) | "ghost" |
        // num_pos(u16=1) | varint(1).
        var pbuf: std.ArrayListUnmanaged(u8) = .empty;
        defer pbuf.deinit(alloc);
        var len_buf: [2]u8 = undefined;
        std.mem.writeInt(u16, &len_buf, 5, .little);
        try pbuf.appendSlice(alloc, &len_buf);
        try pbuf.appendSlice(alloc, "ghost");
        std.mem.writeInt(u16, &len_buf, 1, .little);
        try pbuf.appendSlice(alloc, &len_buf);
        var vbuf: [10]u8 = undefined;
        const written = try utils.writeVarInt(&vbuf, 1);
        try pbuf.appendSlice(alloc, vbuf[0..written]);

        const idx = wal.WalRecord{
            .record_type = .index_doc,
            .txn_id = 999,
            .doc_id = 42,
            .payload = pbuf.items,
        };

        const begin_bytes = try begin.serialize(alloc);
        defer alloc.free(begin_bytes);
        const idx_bytes = try idx.serialize(alloc);
        defer alloc.free(idx_bytes);

        try f.writePositionalAll(io, begin_bytes, sz);
        try f.writePositionalAll(io, idx_bytes, sz + begin_bytes.len);
    }

    // Reopen — "real" must be present (its txn was committed); "ghost" must
    // be absent (its txn never committed, so it was dropped on replay).
    {
        var eng = try Engine.init(io, alloc, tmp_dir.dir);
        defer eng.deinit();
        try std.testing.expect(eng.memtable.dictionary.contains("real"));
        try std.testing.expect(!eng.memtable.dictionary.contains("ghost"));
    }
}
