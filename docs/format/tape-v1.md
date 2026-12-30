# Tape format v1

`lto_charm` writes its own self-describing, append-only tape format. It is not LTFS and does not read or write foreign formats. This document describes format version 1 as implemented by `src/tape/format.zig`, along with the engine rules from `src/tape/engine.zig`, `src/tape/jobs.zig`, and the file-backed emulator in `src/tape/emulator.zig`.

All multi-byte integers are **little-endian**. All SHA-256 values are unkeyed SHA-256 digests stored as 32 raw bytes. Record lengths and offsets are byte counts.

## Record layout overview

A tape is a stream of length-delimited records written through a `TapeBackend`:

- Record 0 is always a **header record** (`LTOCHARM`).
- The remaining records are **chunk records** (`CHNK`) appended in order.
- Every record is self-checking: its final 32 bytes are a SHA-256 digest over all preceding bytes of that same record.
- Backends frame records for storage; framing bytes are not part of the format or its capacity accounting.

Format constants:

| Constant | Value |
|---|---|
| `FORMAT_VERSION` | `1` |
| `HEADER_MAGIC` | `"LTOCHARM"` (8 bytes) |
| `CHUNK_MAGIC` | `"CHNK"` (4 bytes) |
| `CHECKSUM_BYTES` | `32` |
| `HEADER_FIXED_BYTES` | `46` (before barcode bytes and checksum) |
| `CHUNK_OVERHEAD` | `56` (24-byte header + 32-byte checksum) |
| `MAX_BARCODE_BYTES` | `1024` |

Record length helpers:

```zig
headerRecordLen(barcode_len) = 46 + barcode_len + 32   // 78 + barcode_len
chunkRecordLen(payload_len)  = 24 + payload_len + 32   // payload_len + 56
```

## Header record

The header is the first record on a formatted tape. Layout:

| Offset | Size | Field | Notes |
|---:|---:|---|---|
| `0` | 8 | magic | ASCII `"LTOCHARM"` |
| `8` | 2 | format version | `u16`, must be `1` |
| `10` | 2 | reserved | `u16`, must be `0` |
| `12` | 16 | tape UUID | 16 opaque bytes; generated with the system RNG on `initializeTape` |
| `28` | 8 | capacity | `u64`, tape capacity reported by the backend in payload bytes |
| `36` | 8 | created time | `i64`, Unix epoch nanoseconds |
| `44` | 2 | barcode length | `u16`, `1..1024` |
| `46` | `barcode_len` | barcode | length-delimited bytes, no NUL terminator or charset check |
| `46 + barcode_len` | 32 | checksum | SHA-256 over bytes `0 .. 46 + barcode_len` |

Total record size: `46 + barcode_len + 32 = headerRecordLen(barcode_len)`.

Encoding rejects an empty barcode or one longer than 1024 bytes with `error.InvalidBarcode`. Decoding validates in order: minimum length/magic (`Truncated`, `InvalidMagic`), version (`UnsupportedVersion`), barcode length (`InvalidRecord`), exact record length (`Truncated` or `InvalidRecord` for extra trailing bytes), SHA-256 (`ChecksumMismatch`), and the reserved field must be zero (`InvalidRecord`).

The barcode is the tape's primary identity in the index. The UUID is written to the physical tape and stored in `tapes.tape_uuid`; it stays the same across reclaim-erase and is replaced by explicit re-initialisation. `capacity_bytes` and `created_ns` are also preserved by reclaim.

## Chunk record

Chunk records carry packed file extents. Layout:

| Offset | Size | Field | Notes |
|---:|---:|---|---|
| `0` | 4 | magic | ASCII `"CHNK"` |
| `4` | 2 | format version | `u16`, must be `1` |
| `6` | 2 | reserved | `u16`, must be `0` |
| `8` | 8 | `seq` | `u64`, chunk sequence number, must be `>= 1` |
| `16` | 4 | `payload_len` | `u32`, payload byte count |
| `20` | 4 | reserved | `u32`, must be `0` |
| `24` | `payload_len` | payload | packed extent bytes |
| `24 + payload_len` | 32 | checksum | SHA-256 over bytes `0 .. 24 + payload_len` |

Total record size: `24 + payload_len + 32 = chunkRecordLen(payload_len) = payload_len + 56`.

Encoding rejects `seq == 0` (`InvalidRecord`) and payloads larger than `maxInt(u32)` (`PayloadTooLarge`). Decoding validates magic/version/reserved fields, `seq >= 1`, the reserved `u32`, exact record length, and the record SHA-256. Errors are `Truncated`, `InvalidMagic`, `UnsupportedVersion`, `InvalidRecord`, and `ChecksumMismatch`. The codec itself permits a zero-length payload record with a valid `seq`; the engine never writes one, and schema v2 enforces `chunks.payload_len > 0`.

`payloadHash(payload)` computes SHA-256 over the payload bytes alone. This separate payload digest is stored in `chunks.checksum` and is verified on recall and reclaim in addition to the record-level SHA-256.

### Chunk sequence numbers (`seq`)

- In normal sealing, chunk `seq` starts at `1` on each tape and increases by one for every chunk appended to that tape. The header record is not a chunk and does not consume a sequence number.
- `tapes.next_seq` is the next sequence number to assign; it is `1` for a newly initialised tape and is committed together with the chunk metadata.
- When reclaim writes to another tape, it continues at that destination's `next_seq`.
- Live-data same-cartridge reclaim is intentionally disabled (no safe independent destination means `ReclaimDeferred`); reclaim no longer erases and rewrites a source cartridge while it is the only copy of live data.
- Reclaim with no live extents still erases the source, writes a fresh header, and resets `next_seq` to `1`.
- Explicit re-initialisation resets `next_seq` to `1`.

## Backend boundary

`TapeBackend` (`src/tape/backend.zig`) is a vtable over an opaque `ctx`: `inventory`, `load`, `unload`, `erase`, `writeRecord`, `readRecordAt`, `capacityBytes`, `remainingBytes`, and `sync`.

- `writeRecord(bytes)` appends one complete record and returns its **record-start offset** (the byte offset of the record, which for the emulator is the start of its length prefix). Offsets are opaque to the format and engine layers; `readRecordAt(offset)` must return the exact record written at that offset.
- Offsets remain valid until `erase()`; erase discards all records and resets the tape to empty. A fresh `writeRecord` after erase returns offset `0`.
- A single drive holds at most one loaded slot at a time. `load`/`unload` manage the ever-changing slot position; the engine calls `inventory` to find the current slot for a barcode and swaps cartridges as needed.
- Backend capacity accounting counts stored record **payload** bytes: for `lto_charm` tapes that is the complete header record (`headerRecordLen(barcode_len)`) plus each complete chunk record (`chunkRecordLen(payload_len)`). Backend framing bytes are not counted. A write that would exceed capacity must fail with `error.TapeFull` without modifying the tape. `remainingBytes()` reports capacity minus stored record bytes.
- `chunks.payload_len` (and therefore tape `used_bytes`/`live_bytes`) counts only chunk data payload, not chunk headers, checksums, or emulator framing.
- `sync()` flushes the currently loaded cartridge and makes its records durable. The emulator fsyncs the slot file and library directory; the SCSI backend issues non-immediate, zero-count `WRITE FILEMARKS(6)` (IMMED=0, count=0), which synchronizes buffered data without writing a filemark or changing logical position. The engine syncs before changing media, before committing a seal batch, during initialization, and throughout reclaim.

### SCSI backend framing

The SCSI backend (`ScsiBackend` in `src/scsi/backend.zig`, `Drive` in `src/scsi/drive.zig`) also implements `TapeBackend`, but stores records as variable-length SCSI physical blocks rather than emulator file framing:

- Each physical block is one variable-length `WRITE(6)`/`READ(6)` SCSI record of at most `max_block_bytes` (default 1 MiB = 1,048,576 bytes; valid `4..=0xFF_FFFF`, the 24-bit transfer-length limit). A logical record of `len` bytes is framed as `[u32 LE len][record bytes]`, total `4 + len`, split into `ceil((4 + len) / max_block_bytes)` physical blocks: block 0 holds the 4-byte length prefix plus leading record bytes, and continuation blocks hold raw record bytes only. `writeRecord` rejects empty records and records longer than `max_record_bytes` (default 64 MiB + 4096 = 67,112,960 bytes).
- **`TapeBackend` offsets are the starting physical block index for the SCSI backend**, not a byte offset (the emulator uses the byte offset of the `[u32 len]` prefix in the slot file; see below). The offset returned by `writeRecord` is the block index of block 0; `readRecordAt(offset)` locates that block with `LOCATE(10)`, so offsets are limited to 32-bit logical object identifiers (`maxInt(u32)` blocks; larger offsets are rejected as `RecordNotFound`).
- Appending after open or a load/unload (or after a failed write) uses `SPACE(6)` to EOD followed by short `READ POSITION` to find the current block index before `WRITE(6)`. `ERASE(6)` LONG (bracketed by `REWIND`) resets the tape to block 0. No SCSI filemarks are written or used.
- Drive capacity and remaining space come from `LOG SENSE` page `0x31` (remaining parameter `0x0001`, maximum capacity `0x0003`, reported in MiB and converted to bytes by ×1,048,576); `capacityBytes()` falls back to the LTO-3/LTO-4 native capacity when the drive rejects the page with ILLEGAL REQUEST. A write that reaches EOM/`VOLUME OVERFLOW` maps to `error.TapeFull`.
- The framing length prefix is a backend detail, not part of format v1: it is not included in `chunks.payload_len` (or tape `used_bytes`/`live_bytes`), and the records stored are unchanged v1 header/chunk records.

Engine ordering is generally write-first, sync, commit-second: records are written through the backend, destination records are verified and synced, then chunk/extent/version/tape metadata is committed in one SQLite transaction, then staging blobs are deleted. A failed seal write or sync leaves staging and version metadata unchanged (although physical records already appended earlier in the same failed operation may remain unreferenced). Cross-tape reclaim commits replacement mappings only after verifying and syncing the destination; the source tape remains in `reclaiming` (unavailable for reuse) until its erase, fresh header write, and sync succeed. Cleanup is resumable across restarts; a failed post-commit cleanup never loses live data because mappings already point at the synced destination.

## Emulated library and file layout

`Emulator` (`src/tape/emulator.zig`) implements `TapeBackend` using files under a library root directory:

- Each slot's tape is a file named `slot-<n>.tape`, where `<n>` is the 1-based slot number (for example `slot-1.tape`).
- A slot's file is absent until the first record is written. Erasing an absent file is a no-op; erasing an existing file truncates it to zero length.
- Framing is a repeating sequence: `[u32 LE record_len][record_len bytes of record]...`. Headers and chunks are stored exactly as encoded by `format.zig` inside the record payload.
- `tape_capacity_bytes` is the capacity of each tape. The emulator walks the framing from the start of the file and sums the `record_len` values; a write whose `len` would exceed capacity returns `error.TapeFull` and appends nothing. Both `remainingBytes()` and `writeRecord()` use this accounting.
- `readRecordAt(offset)` accepts only an exact record-start offset (the position of a `[u32 len]` prefix); any offset into the middle of a record returns `error.RecordNotFound`.
- Truncated or inconsistent framing returns `error.CorruptRecord`. `failNextWrites(n)` is a test-only fault-injection hook that fails the next `n` writes without appending.
- `init` options list slots: `null` = empty slot, `""` = present unlabelled cartridge, non-empty string = present cartridge with that barcode. Inventory reports slot numbers `1..N`, presence, barcode (or `null`), and the currently loaded slot. The emulator models a single drive: loading an empty/invalid slot fails (`SlotEmpty`/`InvalidSlot`), loading while occupied fails (`DriveOccupied`), and unload/read/write/erase/capacity on an empty drive fail (`DriveEmpty`).
- The emulator's contents persist across `Emulator.deinit()` / re-`init()` on the same library root, so tests can reopen a Core and rescan the same cartridges.

## Tape states

`schema v2` `tapes.state` / `TapeState` values:

| Value | Name | Meaning |
|---:|---|---|
| 1 | `unformatted` | Labelled cartridge first seen in inventory; not formatted by `lto_charm`. Never auto-used. |
| 2 | `blank` | Initialised and empty (or reclaimed/erased with only a header). Auto-selectable for new appends. |
| 3 | `active` | Current append target. Sealer appends to it; reclaim destination becomes active after verified/synced repack. |
| 4 | `full` | No longer appendable (ran out of room or marked full). Reclaim candidate if dead threshold met. |
| 5 | `needs_reclaim` | Qualified by `reclaimCandidates`; waiting for a reclaim job. |
| 6 | `reclaiming` | Transient state while `reclaimTape` runs. |
| 7 | `missing` | Known tape absent from inventory; `state_before_missing` holds prior state and `slot` is `NULL`. Never auto-used. |
| 8 | `foreign` | Foreign/wrong-format cartridge; never auto-used, recall refuses it. |
| 9 | `bad` | Bad/retired cartridge; never auto-used, recall refuses it. |

### Inventory scanning and missing/restored transitions

`scanInventory` runs when `Core.open` is given a tape backend and on `Core.refreshInventory` / `inventory` jobs:

- For each present slot with a barcode: if the barcode is new to `tapes`, insert it as `unformatted` with `capacity_bytes = 0`, `tape_uuid = NULL`, `next_seq = 1`, `slot = slot`, and `created_ns = updated_ns = now`.
- If the barcode is already known and currently `missing`, move it back to `state_before_missing` (or `unformatted` if that is `NULL`), clear `state_before_missing`, set `slot` to the current slot, and update `updated_ns`.
- If known and present in another state, update `slot` (and `updated_ns`) without changing its state.
- Unlabelled or empty slots are ignored.
- Any known tape in states `2..7` (blank, active, full, needs_reclaim, reclaiming, missing) whose barcode is no longer present is set to `missing`, with `state_before_missing` = its previous state, `slot = NULL`, and `updated_ns = now`; a tape already `missing` is left unchanged. States `unformatted`, `foreign`, and `bad` are not marked missing.

### Explicit initialisation / erase

Initialisation is always explicit: `Core.initializeTape(barcode, now)` refreshes inventory, looks up the barcode (`TapeNotFound` if unknown), enqueues a `tape_init` job for that tape id, and waits for it. The engine may also execute a queued `tape_init` job by tape id.

`initializeTapeById`:

1. Fails with `TapeMissing` if the tape is `missing` or has no slot.
2. Loads the slot (verifying inventory barcode) and validates identity: an indexed cartridge with a UUID must have an on-media `LTOCHARM` header with the same barcode and UUID (`TapeIdentityMismatch` on missing/unreadable/mismatch). An indexed cartridge with no UUID (`unformatted`) is accepted only if the media is truly blank; unknown prewritten records fail with `TapeUnknownMedia`.
3. Refuses to erase if any extent on the tape belongs to a non-dead version (`TapeHasLiveData`), including open unlinked files and versions spanning cartridges. Dead-only extents are safe to erase. The guard runs before capacity/header work and again immediately before `erase()`.
4. Reads `capacityBytes()`, checks that the actual barcode-dependent `headerRecordLen(barcode_len)` fits (`TapeTooSmall`), generates a new UUID, and encodes the full header record **before** erasing, so encoding/capacity failures never authorize an erase.
5. Erases the backend tape, writes the header, syncs, and only then commits the index transaction that deletes extents/chunks on this tape and updates the row to `state = blank`, new `tape_uuid`, `capacity_bytes`, `slot`, `next_seq = 1`, `state_before_missing = NULL`, `created_ns = updated_ns = now`.

Before erasing, initialization persists the intended UUID in `meta` (`tape_init_pending_<tape_id>`) and removes it in the same index transaction that commits the new tape row. If sync or the index commit fails after the header reaches media, a retry recognizes that pending UUID/barcode on media (or a missing header after a failed erase) and can safely reinitialize; the pending key is removed on success. Destructive jobs are fail-closed on restart: `jobs.recoverInterrupted` marks pending/running `tape_init` and `reclaim` jobs failed (`Interrupted`) instead of replaying them; `Core.initializeTape` cancels its queued `tape_init` job if the command reports failure (for example because a higher-priority job failed first), so nothing erases a cartridge later behind the operator's back.

### Automatic selection

- Sealing appends to the existing `active` tape if there is one (lowest tape id). If that active row has `slot IS NULL`, sealing fails with `TapeMissing` rather than falling back to a blank tape. Only when there is no active row does it pick the lowest-id `blank` tape with a slot. `unformatted`, `foreign`, `bad`, `missing`, `full`, `needs_reclaim`, and `reclaiming` tapes are never auto-selected as new tapes.
- While acquiring a `blank` candidate, blanks already acquired earlier in the same seal batch are skipped (`findPendingTape`); a backend load/inventory failure for the chosen candidate aborts the seal instead of trying the next blank. If no unacquired `blank` tape with a slot remains, the seal fails with `NoUsableTape`.
- When a chunk record does not fit in the active tape's remaining bytes (`remaining < encoded_len`) or the backend write returns `TapeFull`, the sealer marks that tape `full` and rotates to the next `blank` tape via the same acquisition rules. Backend errors from `remainingBytes()` other than insufficient space, and write errors other than `TapeFull`, propagate and abort the seal.
- Reclaim destinations are chosen from `active` tapes first, then `blank` tapes, both by ascending id, excluding the source tape.

## Sealing, chunk packing, and hole skipping

`sealEligible(mode)` selects seal candidates: current versions (`versions.state = 1`, referenced by an inode's `current_version_id`) of regular files with `nlink > 0`, ordered by inode `mtime_ns` ascending then inode id.

- **Idle mode:** candidates with `mtime_ns <= now_ns -| seal_idle_ns` (saturating subtraction).
- **Pressure mode:** returns `0` if staging usage `<= staging_low_watermark_bytes`; otherwise selects oldest candidates until the estimated remaining usage drops to `<= low`, subtracting each selected candidate's staging blob size.

Packing rules (`sealBatch`):

- `chunk_target_bytes` is clamped to `min(policy.chunk_target_bytes, maxInt(u32))` and at least `1`.
- Each file is scanned in 4096-byte blocks from offset `0` to `size`.
- A block that is entirely zero is skipped: no payload bytes and no extent are stored for it (sparse hole).
- A block with any non-zero byte contributes all its bytes (including internal zero bytes) as extents. Extents record `logical_offset`, `length`, and `chunk_offset`.
- Selected files are packed in selection order into shared chunks, filling a chunk up to the target before opening the next. Extents split across chunk boundaries when needed.
- Zero-length files and files containing only zero blocks still become `archived`, but produce zero chunks and zero extents.
- Chunks are flushed when the buffer reaches capacity and at the end of the batch; chunks are never zero-length.

On completion, one SQLite transaction inserts `chunks` and `extents`, marks each sealed version `state = 2 (archived)`, `staged_copy = 0`, marks all other non-dead versions of the same inode `state = 3 (dead)`, `staged_copy = 0`, and updates each involved tape's `next_seq` and `state`. Only after commit are the sealed staging blobs (and any obsolete staged copies) deleted. If a write fails mid-batch, the transaction is not committed, so staging and version metadata stay untouched and the job is marked failed.

## Recall verification

Reading an archived file goes through `Core.readFile`. Clean recall copies are disposable: if an archived version has `staged_copy = 1`, the engine validates that the blob covers the data range of its extents; a missing/short copy is invalidated and recalled again from tape. Older short clean recalls that cover all extents (and zero-extent all-zero/empty versions) remain readable with implied zero-filled trailing sparse regions. Staged (`state = 1`) blobs are authoritative: short or missing staged data is `StagingDataMissing` before reads, edits, fsync, promotion, or sealing, and a damaged version is never marked archived.

`recallVersion`:

- Validates `versions.staged_copy` as above; a dead version fails with `InvalidState`; a valid clean copy is idempotent.
- Reconstructs into fresh storage, grouped by `chunk_id` (ordered by chunk then logical offset), so each chunk record is read and verified exactly once even when the version has many extents from the same 64 KiB chunk. Extents from multiple cartridges and interleaved logical offsets are supported.
- For each chunk: rejects missing tape or `slot IS NULL` with `TapeMissing`; rejects `foreign`, `unformatted`, `bad`, `blank` with `TapeUnavailable`; loads the slot; reads the record at `chunks.tape_offset`; decodes the record-level SHA-256 (`ChecksumMismatch`, magic/version/structure errors); verifies `decoded.seq`, `decoded.payload.len`, and `SHA-256(decoded.payload) == chunks.checksum`; verifies each extent's logical bounds within `versions.size` and `chunk_offset`/`length` within the decoded payload.
- Writes verified slices at their logical offsets, then truncates the fresh blob to the full logical `versions.size` so zero-only, trailing sparse, and empty files reconstruct at full size. It verifies the final blob size and only then commits `versions.staged_copy = 1` (without changing `state`). On any error the partial blob is removed and `staged_copy` stays `0`.

`evictCleanRecall(inode_id)` deletes the staging blob and clears `staged_copy` for an archived version; a later read recalls again. It is not a read cache. `Core.open` also evicts leftover clean recall copies on restart (all handles are gone), while preserving linked staged (dirty) versions and recovery scratch blobs.

## Live/dead accounting and tape statistics

For each tape:

- `used_bytes = SUM(chunks.payload_len)` over all chunks on the tape.
- `live_bytes = SUM(extents.length)` over extents on chunks of that tape joined to versions with `versions.state != 3` (i.e. not dead).
- `dead_bytes = used_bytes - live_bytes`.

`TapeInfo` returned by `listTapes` reports `id`, `barcode`, `tape_uuid` (`NULL` if absent or not 16 bytes), `state`, `capacity_bytes`, `used_bytes`, `live_bytes`, `dead_bytes`, `slot`, `next_seq`, `state_before_missing`, `created_ns`, and `updated_ns`, ordered by tape id.

`reclaimCandidates(now_ns)` considers tapes in `full` or `needs_reclaim` with `used_bytes > 0`. A tape qualifies when

```text
dead_bytes * 100 >= used_bytes * reclaim_dead_percent
```

(integer arithmetic; for example 50% dead qualifies at threshold 50). Qualifying tape ids are returned ascending; in the same transaction any qualifying `full` (state 4) tape is moved to `needs_reclaim` (state 5) with `updated_ns = now`. Tapes already in `needs_reclaim` remain there and are returned again if they still qualify.

## Reclaim

`reclaimTape(tape_id, now_ns)` repacks live extents of a `full`/`needs_reclaim` tape onto an independent destination and cleans up the source. It never uses the source cartridge as the live-data destination.

1. Read the tape row; unknown → `TapeNotFound`, `missing`/slotless → `TapeMissing`, other than `full`/`needs_reclaim` (except committed `reclaiming` cleanup) → `TapeNotReclaimable`, missing UUID → `InvalidState`. A `reclaiming` tape with no chunks can finish resumable cleanup.
2. Set the source to `reclaiming` (state 6), `updated_ns = now`. Use scratch blob `SCRATCH_ID_BASE + tape_id`. On any error before commit, restore the previous state and delete scratch.
3. Collect old chunk ids and live extents (`versions.state != 3`), ordered by chunk id, offset, extent id.
4. **No live extents:** in one transaction delete extents/chunks referencing the source while leaving the source `reclaiming`; commit, remove scratch, then erase the source, write its fresh header (same UUID/barcode/capacity/created time after checking `capacity_bytes >= headerRecordLen(barcode_len)`), sync, and set it `blank` with `next_seq = 1`. Cleanup is resumable.
5. **Live extents:** load the source, validate its on-media header UUID/barcode, stream each live extent into scratch, reading each source chunk record once and verifying record checksum/seq/payload length/payload hash and extent bounds; stage bytes contiguously.
6. Pack staged bytes into planned chunks of at most the clamped `chunk_target_bytes`, splitting extents as needed; `required_record_bytes` sums `chunkRecordLen(planned_payload_len)`.
7. Choose an independent destination (`id != source`, state `active` preferred then `blank`, with a slot). A candidate must load, match its indexed on-media barcode/UUID, and report `remainingBytes() >= required_record_bytes`. Failed loads/identity/capacity queries reject the candidate. If no independent destination is safe, return `ReclaimDeferred` (retryable), restore the source state, remove scratch, and perform **zero** erase/write operations; other maintenance jobs continue.
8. Write planned chunks to the destination starting at its `next_seq`. Verify every written destination record (seq, payload length, payload checksum) by reading it back, then `sync()` the destination. Only after verification and sync commit the replacement mappings.
9. In one transaction insert new chunk rows, update/insert extent rows for the new locations, delete extents and chunks referencing the old source chunks, and set the destination `active` with its new `next_seq`. The source row stays `reclaiming`; commit. Remove scratch.
10. Finish source cleanup (also resumable): load source, validate its header if present (a missing header is allowed if an earlier attempt erased before header rewrite; a present header must match indexed barcode/UUID), verify no non-dead extents reference the source, erase source, write fresh header, sync, and only then set source `blank`, `next_seq = 1`, `state_before_missing = NULL`, `updated_ns = now`. Until this succeeds the source is unavailable for reuse.
11. `recoverReclaiming` on startup: tapes with chunks reset to `needs_reclaim` (uncommitted reclaim); tapes with zero chunks run the resumable cleanup (erase/header/sync/blank). Cleanup failures leave the tape `reclaiming` for a later retry/restart.

Safety invariant: a failure at any stage leaves at least one recoverable copy of every live file; source data is never erased while it is the only copy, and index mappings only switch to a verified, synced destination. Reclaim never updates/deletes `versions` rows; dead versions lose extents when old chunks are removed.

## Persistent job queue

Jobs live in `jobs` (schema v2). `JobKind` values, priorities, and `target_id` meanings:

| Value | Kind | Priority (lower runs first) | `target_id` |
|---:|---|---:|---|
| 1 | `recall` | 10 | version id |
| 2 | `seal_pressure` | 20 | `NULL` |
| 3 | `seal_idle` | 30 | `NULL` |
| 4 | `reclaim` | 40 | tape id |
| 5 | `inventory` | 50 | any (opaque) |
| 6 | `tape_init` | 50 | tape id |

`JobState` values: `1 = pending`, `2 = running`, `3 = done`, `4 = failed`.

- **Enqueue (`requestJob` / `jobs.enqueue`):** deduplicates by `(kind, target_id)` (NULL-safe for `NULL` targets) among jobs in `pending` or `running`; if one exists its id is returned. Otherwise inserts a `pending` job with `priority = priorityFor(kind)`, `attempts = 0`, `last_error = NULL`, `created_ns = updated_ns = now`.
- **Take (`jobs.takeNext`):** in a transaction, selects the lowest `priority`, breaking ties by lowest `id` (FIFO), sets it to `running`, increments `attempts`, updates `updated_ns`, commits, and returns it.
- **Execute (`Core.runPendingJobs`):** takes up to `limit` jobs and dispatches via `TapeEngine.executeJob`: recall -> `recallVersion`; seal_pressure/seal_idle -> `sealEligible`; reclaim -> `reclaimTape`; inventory -> `scanInventory`; tape_init -> `initializeTapeById`. On success the job is marked `done` with `last_error = NULL`. On error the job is marked `failed` with `last_error = @errorName(err)` and the error is returned immediately; failed jobs are not retried automatically (a new request enqueues a fresh job).
- **Recovery:** `Core.open` with a tape backend calls `jobs.recoverInterrupted`: pending/running `tape_init` and `reclaim` jobs are marked failed with `last_error = "Interrupted"` (never blindly replayed); other running jobs reset to `pending` (`updated_ns = now`, `attempts` preserved). `Core.open` also reconciles stale handles (see schema/handle notes), then `recoverReclaiming` resumes reclaim cleanup.
- `Core.initializeTape` and `Core.ensureRecalled` enqueue a job and wait for it (`waitForJob` runs pending jobs one at a time; a failed job's `last_error` is mapped back to the matching `Core` error name, or `JobFailed` if unknown). If `initializeTape` returns an error (for example a higher-priority job failed first), it cancels its pending `tape_init` job (`last_error = "Cancelled"`) so maintenance/restart cannot erase later.
- `Core.runMaintenance(now_ns)` enqueues `seal_pressure` if staging usage `>= staging_high_watermark_bytes` (default `maxInt(u64)`, effectively disabled), enqueues `seal_idle` if any staged version is idle, drains pending jobs, computes `reclaimCandidates`, enqueues one `reclaim` job per candidate, and drains again. `ReclaimDeferred` failures are deferred so other eligible maintenance work continues.

## Current limitations and notes

- Format v1 has no end-of-data marker: end of data is the end of the record stream. Appending after a reopen simply continues after the last record; `next_seq` is tracked in the index.
- The engine does not currently inspect the physical header to classify a cartridge as `foreign` or `bad` during inventory scanning; those states are represented in the schema and honored by recall/sealing/reclaim, and can only be entered by administrative/index actions in Phase 1B.
- A reclaim interrupted hard (process death) leaves the source `reclaiming`; on restart `recoverReclaiming` resets uncommitted reclaims to `needs_reclaim` and resumes post-commit erase/header/sync cleanup. Interrupted `tape_init`/`reclaim` jobs are failed rather than replayed.
- Header/barcode identity is validated for indexed cartridges before destructive operations; unformatted indexed cartridges with unknown prewritten media are refused rather than erased.
