// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! Aggregated named error sets per module — re-exported by each module so
//! downstream consumers can `switch` exhaustively.

pub const WalError = error{
    InvalidData,
    InvalidMagic,
    ChecksumMismatch,
    Incomplete,
    PayloadTooLarge,
    Overflow,
};

pub const ManifestError = error{
    InvalidData,
    InvalidMagic,
    ChecksumMismatch,
    ManifestTooLarge,
    SegmentCountTooLarge,
    NoManifest,
    /// Manifest carries a format_version this binary does not implement.
    /// Fail-loud downgrade/upgrade gate (GSP-6): a version mismatch is a
    /// deployment condition, not corruption — it must never be masked by
    /// the A/B corrupt-slot fallback or misparsed at a guessed layout.
    UnsupportedManifestVersion,
};

pub const SegmentError = error{
    InvalidData,
    InvalidMagic,
    ChecksumMismatch,
    TermCountTooLarge,
    TombstoneCountTooLarge,
    NormCountTooLarge,
    PostingsTooLarge,
    PositionCountTooLarge,
    PositionOutOfRange,
    /// Segment file carries an envelope version this binary does not
    /// implement (GSP-9). Deployment condition, not corruption.
    UnsupportedSegmentVersion,
};

pub const EngineError = error{
    /// A write failed in a way only a reopen can put right (SONNY-8470).
    ReopenRequired,
    /// A log record is damaged and a later write follows it: not the end of
    /// an interrupted write. The log is left as it is (SONNY-8470).
    WalCorrupted,
    /// An earlier version set a segment aside (`seg_<id>.corrupt`): the index
    /// is not complete. The log names each one (SONNY-8470).
    SegmentQuarantined,
    /// The engine was opened with `EngineConfig.salvage` (SONNY-8470).
    SalvageReadOnly,
    /// The id was deleted and cannot be used again (SONNY-8470).
    DocumentDeleted,
    /// Replay might not accept the batch after a crash. Split it (SONNY-8470).
    BatchTooLarge,
    EmptyTerm,
    TermTooLong,
    PositionCountTooLarge,
    PositionsNotMonotonic,
    ManifestCorrupt,
    ManifestTooLarge,
    /// Trailing HMAC-SHA256 envelope did not match the recomputed tag.
    /// Surfaced by WAL replay and manifest load when `EngineConfig.hmac_key`
    /// is set (SEC-02, SEC-EXT-0401, GAP-0027).
    HmacMismatch,
    /// The HMAC could not be computed (a failure of the crypto module). It
    /// says nothing about the data; nothing was changed (SONNY-8470).
    HmacUnavailable,
    /// AES-256-GCM key must be exactly 32 bytes; SEC-EXT-0402.
    InvalidKey,
    /// AES-256-GCM segment ciphertext was shorter than the minimum
    /// `nonce(12) || ciphertext(0) || tag(16)` envelope (SEC-EXT-0402).
    CiphertextTooShort,
    /// Caller-supplied `excluded_fields` blocked an indexDocument batch
    /// because one of its TermPostings carries a matching `field` tag
    /// (GAP-0010).
    FieldExcluded,
    /// WAL replay accumulated more aggregate payload bytes than the
    /// configured cap (SEC-EXT-0203). Each individual record is already
    /// bounded by `MAX_WAL_PAYLOAD_BYTES`, but a sufficiently long WAL can
    /// still exhaust memory across many records — this aggregate bound is
    /// the second line of defense.
    WalTooLarge,
    /// Manifest carries a format_version this binary does not implement.
    /// Fail-loud downgrade/upgrade gate (GSP-6): a version mismatch is a
    /// deployment condition, not corruption — it must never be masked by
    /// the A/B corrupt-slot fallback or misparsed at a guessed layout.
    UnsupportedManifestVersion,
    /// Segment-file envelope carries a version this binary does not
    /// implement (GSP-9). Surfaced by `Engine.init`/`initWithConfig` on
    /// both the plaintext and AEAD-encrypted segment-load paths. Like
    /// `UnsupportedManifestVersion`, this is a deployment condition (a
    /// newer binary wrote the segment), not corruption — it must always
    /// fail loud, also with `EngineConfig.salvage`.
    UnsupportedSegmentVersion,
};
