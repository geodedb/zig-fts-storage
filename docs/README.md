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
| `ManifestCorrupt` (open) | Both manifests are damaged, or the newest one is and the other lacks the last flush | Rebuild the index |
| `WalCorrupted` (open) | A damaged log record with a later write after it; the log was not changed | Rebuild the index |
| `ChecksumMismatch` (open, search, compact) | A segment file is damaged | Rebuild the index |

To rebuild, move the index directory away, open an engine on a new, empty one
and index every document again from its source. No option opens an index past
the damage: searches would silently miss documents.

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
