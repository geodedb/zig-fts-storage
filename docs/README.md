# fts-storage Documentation

## Overview

An append-only, crash-recoverable inverted-index storage engine for
full-text search, written in pure Zig.

## Table of Contents

- [Project README](../README.md) — install, build, quick start
- [Requirements](REQUIREMENTS.md) — functional and non-functional requirements
- [Gap Analysis](GAP_ANALYSIS.md) — open gaps tracking
- [Security Gaps](SECURITY_GAP_ANALYSIS.md)
- [Quality Gaps](QUALITY_GAP_ANALYSIS.md)
- [Performance Gaps](PERF_GAP_ANALYSIS.md)
- [Resolved Gaps](GAP_ANALYSIS_RESOLVED.md)

## When the engine refuses to go on

| Error | Meaning | What to do |
|---|---|---|
| `ReopenRequired` (any write, flush, compact) | An earlier write failed in a way that only a reopen puts right. Searches keep working | Check the disk, `deinit`, `init` again |
| `ManifestCorrupt` (open) | Both manifests are damaged, or the newest one is damaged or missing and the other lacks the last flush | If the index was copied, copy it again in full. Otherwise rebuild it |
| `WalCorrupted` (open) | A damaged log record with a later write after it; the log was not changed | See below |
| `ChecksumMismatch` (open, search, compact) | A segment file is damaged | Rebuild the index |
| `HmacUnavailable` (open, write) | The crypto module could not compute an HMAC. That says nothing about the data. Nothing was changed | Check the crypto module, then try again |
| `HmacMismatch` (open) | The HMAC key is wrong, or a manifest or a log record with a later write after it is damaged. Nothing was changed | Open with the right key; if it was right, rebuild the index |
| `AuthenticationFailed` (open) | The encryption key is wrong, or a segment file is damaged. Nothing was changed | Open with the right key; if it was right, rebuild the index |
| `SegmentQuarantined` (open) | An earlier version renamed a segment to `segments/seg_<id>.corrupt` and went on without it. The log names each one | See below |
| `DocumentDeleted` (index) | The id was deleted. Nothing was written | Index the document under a new id. An id can be accepted again after `compact` has removed the deleted document, so do not rely on the error to find reused ids |
| `BatchTooLarge` (index a batch) | More than about 9.75 GiB in one batch. Nothing was written | Split the batch |

To rebuild, move the index directory away, open an engine on a new, empty one
and index every document again from its source.

`EngineConfig.salvage` opens an index without the segments that are damaged or
missing, to go on searching while it is rebuilt. `Engine.left_out` lists them.
Their documents are not found, and documents that were deleted can be found
again. Such an engine refuses every write (`SalvageReadOnly`) and changes
nothing on the disk. The option does not apply to a segment that fails
authentication.

### A damaged log

`WalCorrupted`, or `HmacMismatch` with the right key, means that a write was
damaged after it was acknowledged, or that power failed while a version up to
0.1.7 was writing a batch, which looks the same. In the second case nothing that
was acknowledged is damaged. To go on without a rebuild:

1. Open the index once with `EngineConfig.cut_damaged_log`. The log is copied to
   `wal/fts.wal.<random>.damaged`, then everything from the damage on is cut
   off. The message in the program's log names the copy.
2. Index every document again that was indexed, and delete every one again that
   was deleted, since the last flush, unless the damage is known to be an
   interrupted batch.
3. Open the index without the option from then on. Remove the copy when it is
   no longer needed.

Together with `salvage` the option changes nothing on the disk: the log is read
up to the damage.

### Changing versions

- Before an upgrade from version 0.1.7 or earlier, call `flush()` and close the
  index. The log is empty then, and an interrupted batch cannot be in it.
- Before going back to an earlier version, do the same. An earlier version can
  read the log, but its writes do not carry this log's number. If a record before
  them is damaged later in a way that makes it look longer, they are taken for a
  part of it and are cut off with it.

### Segments that were set aside

Up to version 0.1.7, an engine with an encryption key renamed a segment it
could not open, also when the key was wrong, and opened without it. To go back:

1. Close the engine and copy the index directory.
2. If the log says that a compaction has dropped the documents since, rebuild
   the index. Renaming does not bring them back.
3. Otherwise rename each `segments/seg_<id>.corrupt` to `segments/seg_<id>`.
4. Open the index with the right key. If that is an error for one of these
   segments, it is damaged; if it is `AuthenticationFailed` for another one,
   that one was written with the wrong key. Rebuild the index in both cases.

An interrupted write at the end of the log is not damage. It is cut off when
the engine opens.

## Quick Links

- [Installation](../README.md#installation)
- [Quick Start](../README.md#quick-start)
- [Examples](../examples/basic.zig)
- [Benchmarks](../benchmarks/README.md)
- [Contributing](../CONTRIBUTING.md)
- [Security Policy](../SECURITY.md)
- [Changelog](../CHANGELOG.md)
