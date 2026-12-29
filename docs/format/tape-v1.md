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
- Same-tape reclaim (the staging bridge) erases and rewrites the source tape but starts its new chunks at the saved `next_seq` rather than resetting to `1`.
- Reclaim with no live extents erases the source, writes a fresh header, and resets `next_seq` to `1`.
- Explicit re-initialisation resets `next_seq` to `1`.

## Backend boundary

`TapeBackend` (`src/tape/backend.zig`) is a vtable over an opaque `ctx`: `inventory`, `load`, `unload`, `erase`, `writeRecord`, `readRecordAt`, `capacityBytes`, and `remainingBytes`.

- `writeRecord(bytes)` appends one complete record and returns its **record-start offset** (the byte offset of the record, which for the emulator is the start of its length prefix). Offsets are opaque to the format and engine layers; `readRecordAt(offset)` must return the exact record written at that offset.
- Offsets remain valid until `erase()`; erase discards all records and resets the tape to empty. A fresh `writeRecord` after erase returns offset `0`.
- A single drive holds at most one loaded slot at a time. `load`/`unload` manage the ever-changing slot position; the engine calls `inventory` to find the current slot for a barcode and swaps cartridges as needed.
- Backend capacity accounting counts stored record **payload** bytes: for `lto_charm` tapes that is the complete header record (`headerRecordLen(barcode_len)`) plus each complete chunk record (`chunkRecordLen(payload_len)`). Backend framing bytes are not counted. A write that would exceed capacity must fail with `error.TapeFull` without modifying the tape. `remainingBytes()` reports capacity minus stored record bytes.
- `chunks.payload_len` (and therefore tape `used_bytes`/`live_bytes`) counts only chunk data payload, not chunk headers, checksums, or emulator framing.

### SCSI backend framing

The SCSI backend (`ScsiBackend` in `src/scsi/backend.zig`, `Drive` in `src/scsi/drive.zig`) also implements `TapeBackend`, but stores records as variable-length SCSI physical blocks rather than emulator file framing:

- Each physical block is one variable-length `WRITE(6)`/`READ(6)` SCSI record of at most `max_block_bytes` (default 1 MiB = 1,048,576 bytes; valid `4..=0xFF_FFFF`, the 24-bit transfer-length limit). A logical record of `len` bytes is framed as `[u32 LE len][record bytes]`, total `4 + len`, split into `ceil((4 + len) / max_block_bytes)` physical blocks: block 0 holds the 4-byte length prefix plus leading record bytes, and continuation blocks hold raw record bytes only. `writeRecord` rejects empty records and records longer than `max_record_bytes` (default 64 MiB + 4096 = 67,112,960 bytes).
- **`TapeBackend` offsets are the starting physical block index for the SCSI backend**, not a byte offset (the emulator uses the byte offset of the `[u32 len]` prefix in the slot file; see below). The offset returned by `writeRecord` is the block index of block 0; `readRecordAt(offset)` locates that block with `LOCATE(10)`, so offsets are limited to 32-bit logical object identifiers (`maxInt(u32)` blocks; larger offsets are rejected as `RecordNotFound`).
- Appending after open or a load/unload (or after a failed write) uses `SPACE(6)` to EOD followed by short `READ POSITION` to find the current block index before `WRITE(6)`. `ERASE(6)` LONG (bracketed by `REWIND`) resets the tape to block 0. No SCSI filemarks are written or used.
- Drive capacity and remaining space come from `LOG SENSE` page `0x31` (remaining parameter `0x0001`, maximum capacity `0x0003`, reported in MiB and converted to bytes by ×1,048,576); `capacityBytes()` falls back to the LTO-3/LTO-4 native capacity when the drive rejects the page with ILLEGAL REQUEST. A write that reaches EOM/`VOLUME OVERFLOW` maps to `error.TapeFull`.
- The framing length prefix is a backend detail, not part of format v1: it is not included in `chunks.payload_len` (or tape `used_bytes`/`live_bytes`), and the records stored are unchanged v1 header/chunk records.

Engine ordering is generally write-first, commit-second: records are written through the backend, then chunk/extent/version/tape metadata is committed in one SQLite transaction, then staging blobs are deleted. A failed seal write leaves staging and version metadata unchanged (although physical records already appended earlier in the same failed operation may remain unreferenced). One exception is cross-tape reclaim: the index transaction commits the new chunk/extent/tape rows before the source tape is physically erased and rewritten with a fresh header. If that post-commit erase or header write fails, the job is still marked failed even though the index already committed (the source row is already `blank` and the target `active`).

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
| 3 | `active` | Current append target. Sealer appends to it; also the result of same-tape reclaim. |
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
2. Loads the slot, erases the backend tape, generates a new random 16-byte UUID, reads `capacityBytes()`, and writes a fresh header with that UUID, the barcode, capacity, and `created_ns = now`.
3. In one index transaction, deletes all extents referencing chunks on this tape and then all chunks on this tape, and updates the tape row to `state = blank`, new `tape_uuid`, `capacity_bytes`, `slot`, `next_seq = 1`, `state_before_missing = NULL`, `created_ns = updated_ns = now`.

Any present cartridge can be explicitly initialised and erased, including `unformatted`, `foreign`, `bad`, `blank`, `active`, `full`, `needs_reclaim`, or `reclaiming`; only `missing`/slot-less tapes are refused. Explicit initialisation always creates a new identity (new UUID and timestamps).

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

Reading an archived file goes through `Core.readFile`, which enqueues and waits for a `recall` job unless `versions.staged_copy = 1`. `recallVersion`:

- Returns immediately for a staged version or an archived version that already has `staged_copy = 1`; a dead version fails with `InvalidState`.
- Iterates the version's extents ordered by `logical_offset`, `id`, joining chunk and tape rows. For each extent:
  - Checks `chunks.checksum` is a 32-byte blob, else `ChecksumMismatch`.
  - Rejects a missing tape or `slot IS NULL` with `TapeMissing`.
  - Rejects `foreign`, `unformatted`, `bad`, and `blank` tape states with `TapeUnavailable`; `active`, `full`, `needs_reclaim`, and `reclaiming` are readable.
  - Loads the tape's slot (verifying the barcode is still present in inventory; otherwise `TapeMissing`), then reads the record at `chunks.tape_offset`.
  - Decodes the chunk record: the record-level SHA-256 must match (`ChecksumMismatch`), as must magic/version/structure (`InvalidMagic`, `UnsupportedVersion`, `Truncated`, `InvalidRecord`).
  - Verifies `decoded.seq == chunks.seq`, `decoded.payload.len == chunks.payload_len`, and `SHA-256(decoded.payload) == chunks.checksum`; any mismatch is `ChecksumMismatch` (the seq and length mismatches deliberately surface as checksum errors).
  - Verifies `chunk_offset` and `length` lie within the decoded payload, else `InvalidRecord`.
  - Writes the verified slice into the version's staging blob at `logical_offset` (sparse holes are never written and read back as zeroes).
- After all extents verify, a transaction sets `versions.staged_copy = 1` for the archived version (it does not change `state`). A zero-extent archived file also gets `staged_copy = 1` with no blob file.
- On any error, any partially written staging blob is removed and `staged_copy` remains `0`. Backend errors (`DriveEmpty`, `ReadFailed`, `RecordNotFound`, `CorruptRecord`, etc.) propagate.

`evictCleanRecall(inode_id)` deletes the staging blob and clears `staged_copy` for an archived version; the archived data remains on tape and a later read recalls again. It is not a read cache.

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

`reclaimTape(tape_id, now_ns)` repacks the live extents of a `full` or `needs_reclaim` tape and erases the old copy. Steps:

1. Read the tape row; preflight checks run in this order:
   - unknown tape id → `TapeNotFound`;
   - state is `missing` **or** `slot IS NULL` → `TapeMissing`;
   - state is neither `full` nor `needs_reclaim` → `TapeNotReclaimable`;
   - `tape_uuid` is `NULL` or not exactly 16 bytes → `InvalidState` (row parsing treats a non-16-byte UUID blob as no UUID, like `NULL`).

   For example, a `blank` tape with `tape_uuid IS NULL` returns `TapeNotReclaimable`, not `InvalidState`, because the state check precedes the UUID check. Remember the previous state.
2. Set the tape to `reclaiming` (state 6), `updated_ns = now`.
3. Use a staging scratch blob named `SCRATCH_ID_BASE + tape_id` (`SCRATCH_ID_BASE = 1 << 63`, never a real version id). On any error before commit, restore the previous state and delete the scratch blob.
4. Collect all old chunk ids for the source tape, and all **live** extents on it (`versions.state != 3`), ordered by chunk id, `chunk_offset`, extent id.
5. **No live extents:** load the source, erase it, rewrite a fresh header with the same UUID/barcode/capacity/created time; in one transaction delete extents referencing the old chunks, delete the old chunks, and set the tape to `blank` with `next_seq = 1`, `state_before_missing = NULL`, `updated_ns = now`; commit and remove scratch.
6. **Live extents exist:** load the source and stream each live extent into scratch, reading each source chunk record once, verifying its record checksum, `seq`, `payload_len`, and payload hash exactly as recall does; bounds errors are `InvalidRecord`. Scratch offsets are contiguous.
7. Pack the staged bytes sequentially into planned chunks of at most the clamped `chunk_target_bytes`, splitting extents across chunk boundaries when necessary. `required_record_bytes` is the sum of `chunkRecordLen(planned_payload_len)`.
8. Choose a destination: a tape other than the source, in state `active` (preferred) or `blank`, with a slot, ordered active first then blank, both by ascending id; skip candidates that cannot be loaded or whose `remainingBytes() < required_record_bytes`. If none fits, use the same-tape bridge.
9. Write the new chunks:
   - **Another tape destination:** stream planned chunks from scratch to the destination (which is loaded), starting at `destination.next_seq`. The destination becomes `active` with `next_seq = old_next_seq + chunk_count`.
   - **Same-tape bridge:** require stored `capacity_bytes >= headerRecordLen(barcode_len)` and `capacity_bytes - headerRecordLen(barcode_len) >= required_record_bytes`, else `TapeTooSmall`. Load the source, erase it, rewrite its header (same UUID/barcode/capacity/created time), then write planned chunks starting at the source's saved `next_seq`. The tape becomes `active` with `next_seq = saved_next_seq + chunk_count`.
10. In one transaction: insert new chunk rows; for each original live extent update its row to its first piece (new `chunk_id`, `chunk_offset`, `length`) and insert extra extent rows for split pieces; delete all extents referencing the old source chunks; delete the old source chunks; update the target tape to `active` with the new `next_seq`; if another tape was used, update the source tape to `blank` with `next_seq = 1`, `state_before_missing = NULL`, `updated_ns = now`. Commit.
11. Remove scratch. If another tape was the destination, load the source, erase it, and write a fresh header with its original UUID/barcode/capacity/created time (the source is now physically header-only and `blank`).

Safety invariant: the source tape is never erased until live bytes have been written to the destination and new extent locations committed; for same-tape reclaim, all live bytes are staged in scratch before erase, so the source is never the only copy while being erased. Reclaim never updates or deletes `versions` rows; dead versions simply lose their extents when old chunks are removed.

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
- **Recovery:** `Core.open` with a tape backend calls `jobs.recoverInterrupted`, which resets any `running` jobs back to `pending` (`updated_ns = now`, `attempts` preserved). `pending`, `done`, and `failed` jobs are unchanged.
- `Core.initializeTape` and `Core.ensureRecalled` enqueue a job and wait for it (`waitForJob` runs pending jobs one at a time; a failed job's `last_error` is mapped back to the matching `Core` error name, or `JobFailed` if unknown).
- `Core.runMaintenance(now_ns)` enqueues `seal_pressure` if staging usage `>= staging_high_watermark_bytes` (default `maxInt(u64)`, effectively disabled), enqueues `seal_idle` if any staged version is idle, drains pending jobs, computes `reclaimCandidates`, enqueues one `reclaim` job per candidate, and drains again.

## Current limitations and notes

- Format v1 has no end-of-data marker: end of data is the end of the record stream. Appending after a reopen simply continues after the last record; `next_seq` is tracked in the index.
- The engine does not currently inspect the physical header to classify a cartridge as `foreign` or `bad` during inventory scanning; those states are represented in the schema and honored by recall/sealing/reclaim, and can only be entered by administrative/index actions in Phase 1B.
- A reclaim interrupted hard (process death) can leave a tape in `reclaiming`; the pending job is recovered as described above, but Phase 1B does not add a separate automatic reclaiming-state reset path.
