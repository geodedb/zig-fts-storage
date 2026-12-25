# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Fixed

- Posting order, memory ownership and durability on error paths of the log, flush, compaction and reopen (SONNY-8470).

- `indexDocumentBatch` writes one BEGIN record for the whole batch instead of one per document; the record format is unchanged and older versions read it. A damaged log record that a later write follows is now an error (`WalCorrupted`) instead of the end of the log. A batch interrupted while an older version wrote it can be refused the same way after the upgrade (SONNY-8470).
- `indexDocument` and `indexDocumentBatch` succeed once the write is durable, also when the automatic flush after it fails. That failure is logged; the next write or delete tries the flush again before it logs anything, and returns the error if it fails again. `flush()` still returns its error directly (SONNY-8470).

- A segment that cannot be opened is always an error, and no file is renamed. The new option `EngineConfig.salvage` (off by default) opens read-only without damaged or missing segments and lists them in `Engine.left_out`; it never leaves out one that fails authentication. An index in which an earlier version set segments aside (`seg_<id>.corrupt`) opens with `SegmentQuarantined`; docs/README.md says how to go back (SONNY-8470).
- An interrupted last write no longer keeps an index with an HMAC key from opening (SONNY-8470).
- `indexDocument` and `indexDocumentBatch` refuse the id of a deleted document with `DocumentDeleted`, before anything is written; until now the call succeeded and the document was never found. Logs of earlier versions open as before (SONNY-8470).
- The automatic flush also starts once the log is 256 MiB long, so that the next open always accepts it; until now only the number of documents counted. A batch of more than about 9.75 GiB is refused with `BatchTooLarge` (SONNY-8470).
- What a failed write left in the log is removed durably; if that fails, later writes return `ReopenRequired` (SONNY-8470).
- The BEGIN records of a log carry a random number in the field for the document id, which earlier versions write as 0 and ignore, so that the text of a document is not taken for a log record. Earlier versions read such logs (SONNY-8470).
- An HMAC that cannot be computed is `HmacUnavailable`: replay no longer skips the record, and a manifest no longer counts as damaged (SONNY-8470).
- A phrase search takes the engine's lock once, so that it ends also while a write waits for it. A thread must not hold two iterators, nor write while it holds one (SONNY-8470).
- A log record whose length cannot be right no longer hides later writes of an earlier version; the open returns `WalCorrupted`. Before going back to an earlier version, flush and close the index; see docs/README.md (SONNY-8470).
- A document whose text looks like a log record is never taken for one after an interrupted write (SONNY-8470).
- A short read of the log is not taken for its end (SONNY-8470).
- `EngineConfig.salvage` also leaves out segments with damaged postings, and changes no file (SONNY-8470).
- A missing manifest is `ManifestCorrupt` when the index has a segment that the other one does not name. Counters that cannot be right are an error as well (SONNY-8470).
- The new option `EngineConfig.cut_damaged_log` (off by default) opens an index with a damaged log without what follows the damage. It keeps a copy of the log; see docs/README.md (SONNY-8470).

## [0.1.7] - 2026-12-14

### Changed

- Release the FIPS v0.1.4 dependency pin for SONNY-6477 convergence.

## [0.1.5] - 2026-09-12

### Changed

- Converge thread_pool v0.2.7, fips v0.1.1, protobuf v0.1.5 (GAP-0838 diamond sync).

## [0.1.3] - 2026-07-10

### Added

- Initial project structure
- Core library implementation
- Unit and integration tests
- CI/CD pipeline
- Documentation

### Changed

- Segment files (terms.hash, postings.bin, tombstones.bin, norms.bin) are now
  written with a versioned, CRC32C-checksummed envelope (v2). Legacy naked
  segments remain readable forever (read-both). Older binaries opening v2
  segments fail loudly at their count guards rather than misparsing.

### Fixed

- WAL: unknown record types now skip with the stream aligned (forward-compat
  skip actually works); torn tails are truncated before re-append so
  post-recovery writes stay replayable across a second crash.
- WAL forward-compat skip stays stream-aligned, and a corrupt payload-length
  field now terminates replay as a torn tail rather than desyncing the
  reader.
- WAL replay heals the txn-id allocator past uncommitted orphan brackets,
  preventing ghost-document resurrection via txn-id reuse. The heal also
  covers records skipped as unknown-type or due to an HMAC-backend failure,
  not just committed/aborted brackets.
- Posting decoding uses checked arithmetic on all disk-derived deltas —
  corrupt segments surface errors instead of panics/wraps in every build mode.
- Segment dictionary entries (df/offset/len) are validated against
  postings.bin extents at load, symmetrically for plaintext and AEAD paths.
- Manifest format_version is now enforced (fail-loud upgrade/downgrade gate).
- Segment files are fsynced before the manifest referencing them is published.
- compact() recomputes total_docs/avg_doc_len from the merged corpus,
  unskewing BM25 after deletes.
- `zig build test-all` now actually runs the fault-injection suite, which
  was previously wired only into `test-integration` and silently skipped.

## [0.1.0] - 2026-05-26

### Added

- Initial release
- Core FTS storage engine: WAL + memtable + immutable segments + manifest
- BM25 ranking; phrase and proximity queries via positional postings
- AES-256-GCM segment-at-rest encryption (opt-in) and HMAC-SHA256 WAL envelope
- Field-level exclusion (FLE) and RLS/ABAC post-filter hook
- Adversarial deserializer fuzz harness and ASan CI job
- Benchmark framework with track-allocations + RSS sampling (Linux)
- Documentation and examples

[Unreleased]: https://gitlab.com/devnw/zig/fts_storage/-/compare/v0.1.0...HEAD
[0.1.0]: https://gitlab.com/devnw/zig/fts_storage/-/releases/v0.1.0
