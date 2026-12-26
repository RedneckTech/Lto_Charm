# Phase 1B: Tape Engine Implementation Plan (lto_charm)

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build the hardware-free Phase 1B tape engine for `lto_charm`: a self-describing checksummed tape format, an emulated tape library/drive backend, schema v2 with tapes/chunks/extents/jobs, a persistent job queue, inventory and tape initialisation, sealing with packing and tape rotation, recall and edit promotion, live/dead accounting and reclaim, all integrated into `Core`.

**Architecture:** `TapeEngine` (`src/tape/engine.zig`) drives a hardware-agnostic `TapeBackend` vtable (`src/tape/backend.zig`); this plan ships the file-backed `Emulator` implementation (`src/tape/emulator.zig`), while Plan 1D later supplies the SCSI backend. SQLite schema v2 adds `tapes`, `chunks`, `extents`, `jobs` and `versions.staged_copy`; `TapeEngine` owns packing/sealing, recall, reclaim and job execution, using `Staging` as the recall buffer and single-drive scratch bridge. `Core` gains an optional `tape: ?TapeEngine` with `tape_backend`/`tape_policy` options; without a backend, existing Plan 1A behavior and tests are unchanged.

**Tech Stack:** Zig 0.17.1 (`std.Io` APIs, `std.crypto.hash.sha2.Sha256`), vendored SQLite 3.46.1 via the existing `sqlite_c` translate-c module, GPL-3.0.

**Spec:** `docs/superpowers/specs/2026-12-25-lto-charm-design.md`

## Global Constraints

- Zig **0.17.1** exactly; `std.Io` APIs (`std.testing.io` in tests); **no `@cImport`** (use the existing `sqlite_c` bindings / `src/sqlite.zig`); no third-party Zig packages, no new system dependencies.
- SQLite connections keep `journal_mode=WAL`, `synchronous=FULL`, `foreign_keys=ON`, `busy_timeout=5000`; all multi-statement mutations run in one transaction with rollback, and staging blobs are deleted only after the transaction commits.
- Preserve all Plan 1A behavior: `Core` with `tape_backend = null` keeps all existing tests passing; existing `Core` method signatures stay unchanged.
- Schema migration: `SCHEMA_VERSION` becomes **2**; opening a v1 database must migrate in place (v1 tables/data preserved; existing staged versions get `staged_copy=1`); `user_version > 2` still returns `error.SchemaTooNew`.
- Tape format v1 (exact layouts in Task 2): header record magic `"LTOCHARM"`, chunk record magic `"CHNK"`, format version `1`, SHA-256 checksum over each record's preceding bytes; barcode required; `lto_charm`-owned format only (no LTFS/foreign writes).
- Tape state values: `unformatted=1, blank=2, active=3, full=4, needs_reclaim=5, reclaiming=6, missing=7, foreign=8, bad=9`. Only `blank` is auto-selectable for a new active tape; `active` is appended to. `unformatted`, `foreign`, and `bad` are never auto-used; explicit `initializeTape` may erase/format any present cartridge. A known initialized tape absent from inventory becomes `missing` (prior state remembered) and never auto-used while missing.
- Capacity model: `TapeBackend.capacityBytes`/`remainingBytes` count stored record **payload** bytes (header record payload + chunk record payloads); backend framing (emulator file prefixes) is not counted. Tape stats are derived: `used = sum(chunks.payload_len)`, `live = sum(extents.length)` over extents whose version state is not `dead`, `dead = used - live`.
- Safety ordering: sealing writes records, then commits chunk/extent/version/tape metadata in one SQLite transaction, then deletes staging blobs. A failed tape write leaves staging and metadata untouched. Reclaim writes live bytes to the destination and commits new extent locations before erasing the source tape; the source is never erased while it is the only copy (single-drive same-tape reclaim first stages all live bytes into a scratch blob, then erases and rewrites).
- Version semantics: `versions.state` = `1 staged`, `2 archived`, `3 dead`; `versions.staged_copy` = 1 when a staging blob exists/is authoritative (staged versions always 1; archived versions only for a clean recall copy). Read of an archived-only version recalls into staging and sets `staged_copy=1`; `evictCleanRecall` removes that blob and clears the flag (no read cache). Writing/truncating an archived file first ensures a recalled copy, creates a new staged version, moves the staging blob to it (old archived version stays live until the new version seals), then modifies the new version. Sealing a version marks all other versions of that inode dead in the same transaction.
- Job queue is persistent in SQLite. Fixed kind priorities (lower number runs first): `recall=10`, `seal_pressure=20`, `seal_idle=30`, `reclaim=40`, `inventory=50`, `tape_init=50`; FIFO by job id within a priority. Dedup: enqueuing the same `(kind, target_id)` while a pending/running job exists returns the existing job id. Interrupted `running` jobs return to `pending` on open.
- Sealing policy defaults in `TapePolicy`: `chunk_target_bytes = 64 MiB`, `seal_idle_ns = 15 minutes`, `staging_high_watermark_bytes = maxInt(u64)` (disabled), `staging_low_watermark_bytes = 0`, `reclaim_dead_percent = 25`. Pressure sealing stops once staging usage `<= low`; idle sealing seals versions whose inode `mtime_ns <= now_ns - seal_idle_ns`.
- Tests use temp directories, the emulator backend, and `std.testing.allocator` leak checking; no root, hardware, or network. `Emulator` instances passed to `TapeBackend` must live at a stable address (heap-allocate in test environments) because `TapeBackend.ctx` points at them.
- Every task runs `zig build test` (and `zig fmt --check build.zig src` where code changed) and commits with the message given. Review Focus items each have a test in the owning task.

## Review Focus

1. **Multi-tape spanning and rotation** — sealing a file larger than the active tape's remaining capacity rotates through blank tapes (or fails `NoUsableTape`), extents can live on multiple tapes, and recall swaps tapes and returns the exact original bytes (Tasks 6, 7, 9).
2. **Missing/unformatted/foreign tapes** — recall/reclaim against a missing tape returns `error.TapeMissing` and leaves staging/metadata untouched; re-inserting + rescanning restores the prior state and recall succeeds; unformatted/foreign/bad tapes are never auto-selected for sealing (Tasks 5, 7, 8, 10).
3. **Clean recall and edit promotion** — archived read recalls a clean copy; `evictCleanRecall` removes it and a later read recalls again; write/truncate on archived files creates a new staged version with copied data, keeps the old archived version live until the new one seals, then marks it dead (Tasks 7, 10).
4. **Sparse files, packing, and integrity** — large zero holes are not stored as tape payload; small files pack into shared chunks with correct `chunk_offset`s; zero-length files seal with no chunks; corrupting a chunk record makes recall fail with a checksum error and leaves no staged copy (Tasks 2, 6, 7).
5. **Reclaim and failure ordering** — dead bytes are counted from version state; reclaim rewrites only live extents, erases the source tape only after target write + commit, returns the source as `blank` when another tape was used, supports single-tape staging-bridge rewrite, and a failed seal write leaves staging/versions unchanged with the failed job recorded (Tasks 6, 8, 9).

## Module Map

| File | Responsibility |
|---|---|
| `src/tape/types.zig` | `TapeState`, `JobKind`, `JobState`, `SealMode`, `TapeInfo`, `freeTapeInfos` |
| `src/tape/backend.zig` | `Error`, `SlotStatus`, `Inventory`, `TapeBackend` vtable + wrappers |
| `src/tape/emulator.zig` | File-backed emulated single-drive changer/library for tests |
| `src/tape/format.zig` | Tape header/chunk record encode/decode, SHA-256 checksums, record length helpers |
| `src/tape/jobs.zig` | Persistent job queue (enqueue/dedup/take/complete/fail/recover/query) |
| `src/tape/engine.zig` | `TapePolicy`, `TapeEngine`: inventory, init, seal/pack/rotate, recall, edit promotion, reclaim, job execution |
| `src/index.zig` | Schema v2 migration (tapes/chunks/extents/jobs, versions.staged_copy) |
| `src/namespace.zig` | `createFile` sets `staged_copy=1`; dead transitions clear it and mark all versions of an inode dead; `getVersionInfo`/`setStagedCopy` helpers |
| `src/staging.zig` | `moveBlob`, `SCRATCH_ID_BASE`, `usageBytes` additions |
| `src/core.zig` | Optional `TapeEngine`; recall-on-read, edit promotion, evict, job queue/maintenance/init/inventory APIs |
| `src/test_support.zig` | `TapeEnv` helper for Core integration tests |
| `src/root.zig` | Test discovery imports for new tape modules; re-exports if useful |
| `docs/format/tape-v1.md`, `docs/format/index-v2.md` | Tape format and schema v2 documentation |
| `README.md` | Phase 1B progress/docs links |

---

### Task 1: Tape backend interface and emulated library

**Files:**
- Create: `src/tape/types.zig`, `src/tape/backend.zig`, `src/tape/emulator.zig`
- Modify: `src/root.zig` (test imports)
- Test: `src/tape/emulator.zig` (plus type tests in `src/tape/types.zig`)

**Interfaces:**
- `src/tape/types.zig`:
```zig
pub const TapeState = enum(u8) {
    unformatted = 1, blank = 2, active = 3, full = 4, needs_reclaim = 5,
    reclaiming = 6, missing = 7, foreign = 8, bad = 9,
};
pub const JobKind = enum(u8) {
    recall = 1, seal_pressure = 2, seal_idle = 3, reclaim = 4, inventory = 5, tape_init = 6,
};
pub const JobState = enum(u8) { pending = 1, running = 2, done = 3, failed = 4 };
pub const SealMode = enum { pressure, idle };

pub const TapeInfo = struct {
    id: u64,
    barcode: []u8, // owned by the slice; free with freeTapeInfos
    tape_uuid: ?[16]u8,
    state: TapeState,
    capacity_bytes: u64,
    used_bytes: u64,
    live_bytes: u64,
    dead_bytes: u64,
    slot: ?u32,
    next_seq: u64,
    state_before_missing: ?TapeState,
    created_ns: i64,
    updated_ns: i64,
};
pub fn freeTapeInfos(allocator: std.mem.Allocator, infos: []TapeInfo) void;
```
- `src/tape/backend.zig`:
```zig
pub const Error = error{
    InvalidSlot, SlotEmpty, DriveOccupied, DriveEmpty, TapeFull,
    RecordNotFound, CorruptRecord, LoadFailed, UnloadFailed, EraseFailed,
    WriteFailed, ReadFailed,
};
pub const SlotStatus = struct { slot: u32, present: bool, barcode: ?[]u8 };
pub const Inventory = struct {
    slots: []SlotStatus,
    loaded_slot: ?u32,
    pub fn deinit(self: *Inventory, allocator: std.mem.Allocator) void;
};
pub const TapeBackend = struct {
    ctx: *anyopaque,
    vtable: *const VTable,
    pub const VTable = struct {
        inventory: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error!Inventory,
        load: *const fn (ctx: *anyopaque, slot: u32) Error!void,
        unload: *const fn (ctx: *anyopaque) Error!void,
        erase: *const fn (ctx: *anyopaque) Error!void,
        writeRecord: *const fn (ctx: *anyopaque, bytes: []const u8) Error!u64,
        readRecordAt: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, offset: u64) Error![]u8,
        capacityBytes: *const fn (ctx: *anyopaque) Error!u64,
        remainingBytes: *const fn (ctx: *anyopaque) Error!u64,
    };
    pub fn inventory(self: TapeBackend, allocator: std.mem.Allocator) Error!Inventory;
    pub fn load(self: TapeBackend, slot: u32) Error!void;
    pub fn unload(self: TapeBackend) Error!void;
    pub fn erase(self: TapeBackend) Error!void;
    pub fn writeRecord(self: TapeBackend, bytes: []const u8) Error!u64; // returns record-start offset
    pub fn readRecordAt(self: TapeBackend, allocator: std.mem.Allocator, offset: u64) Error![]u8; // caller frees
    pub fn capacityBytes(self: TapeBackend) Error!u64;
    pub fn remainingBytes(self: TapeBackend) Error!u64;
};
```
- `src/tape/emulator.zig`:
```zig
pub const Options = struct {
    slots: []const ?[]const u8 = &.{}, // index 0 = slot 1; null empty, "" present unlabelled, non-empty barcode
    tape_capacity_bytes: u64 = 800 * 1024 * 1024 * 1024,
};
pub const Emulator = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    dir: std.Io.Dir,
    slots: []?[]u8, // owned copies; null empty, empty string unlabelled
    loaded_slot: ?u32,
    tape_capacity_bytes: u64,
    fail_writes_remaining: u32 = 0,
    pub fn init(io: std.Io, gpa: std.mem.Allocator, root_path: []const u8, options: Options) !Emulator;
    pub fn deinit(self: *Emulator) void;
    pub fn backend(self: *Emulator) TapeBackend; // ctx = self; keep Emulator at a stable address
    pub fn failNextWrites(self: *Emulator, count: u32) void;
};
```
Emulator rules: tape files live at `<root_path>/slot-<slot>.tape`, each containing `[u32 little-endian record_len][record bytes]...`. `writeRecord` appends and returns the byte offset of the record's length prefix; capacity counts record bytes only (not prefixes); `readRecordAt` accepts a record-start offset (prefix position), returns owned record bytes, `RecordNotFound` for offsets not at a record start/end, `CorruptRecord` for truncated framing. `capacityBytes`/`remainingBytes` require a loaded tape (`DriveEmpty` otherwise). `inventory` copies barcodes (`present=true, barcode=null` for present-unlabelled); `load` rejects out-of-range (`InvalidSlot`), empty slot (`SlotEmpty`), or occupied drive (`DriveOccupied`); `unload` with no loaded tape is `DriveEmpty`; `erase` truncates loaded tape data to empty (still loaded); file is created lazily on first write. `failNextWrites(n)` makes the next n `writeRecord` calls return `WriteFailed` without appending.

- [ ] **Step 1: Write failing tests**

In `src/tape/types.zig`:
```zig
test "tape types: enum backing values match schema" {
    try std.testing.expectEqual(@as(u8, 2), @intFromEnum(TapeState.blank));
    try std.testing.expectEqual(@as(u8, 9), @intFromEnum(TapeState.bad));
    try std.testing.expectEqual(@as(u8, 1), @intFromEnum(JobKind.recall));
    try std.testing.expectEqual(@as(u8, 4), @intFromEnum(JobState.failed));
}
```
In `src/tape/emulator.zig` (setup helper creates tmp dir root + `Emulator.init`):
```zig
test "emulator: inventory reports empty, unlabelled, and labelled slots" {
    // slots = .{ null, "", "BA001" }; inventory: slots len 3, present false/null, present true/barcode null,
    // present true/barcode "BA001"; loaded_slot null; deinit frees no leaks.
}
test "emulator: load, unload, and error cases" {
    // load(0)/load(99) -> InvalidSlot; load(1) empty -> SlotEmpty; load(2) unlabelled succeeds;
    // second load -> DriveOccupied; unload; unload again -> DriveEmpty; load(3) labelled succeeds; loaded_slot 3.
}
test "emulator: records round-trip, append offsets, and per-slot isolation" {
    // load 1 (labelled); writeRecord("hello") -> off0 == 0; writeRecord("wor\x00ld") -> off1 > 0;
    // readRecordAt(off0) == "hello"; readRecordAt(off1) == "wor\x00ld"; readRecordAt(off0+1) -> RecordNotFound;
    // unload; load 2; readRecordAt(0) -> RecordNotFound (empty tape); erase succeeds; writeRecord("x") offset 0.
}
test "emulator: capacity counts payload, TapeFull leaves tape unchanged, erase resets" {
    // capacity 8; write "12345" ok; remainingBytes 3; write "6789" -> TapeFull; remainingBytes still 3;
    // write "678" ok; remainingBytes 0; erase -> remainingBytes 8; capacityBytes 8.
}
test "emulator: persistence across deinit/reopen" {
    // write "persist" on slot 1, deinit; re-init same root/options; load(1); readRecordAt(0) == "persist".
}
test "emulator: injected write failures consume without appending" {
    // failNextWrites(1); writeRecord("no") -> WriteFailed; remainingBytes unchanged; next writeRecord succeeds at offset 0.
}
```
Add test discovery imports in `src/root.zig` (`types`, `emulator`; `backend` if it has tests).

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors for missing modules.

- [ ] **Step 3: Implement types, backend, emulator**

Implement the interfaces above. Emulator duplicates `options.slots` barcode strings into its allocator and frees them in `deinit`; `backend()` returns a `TapeBackend` whose vtable entries cast `ctx` back to `*Emulator`. `writeRecord`/`readRecordAt` use `std.Io.File` positional I/O; `remainingBytes` scans record payload lengths (or tracks used payload after reading the file). Emulator file paths per slot are 1-based.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/tape/types.zig src/tape/backend.zig src/tape/emulator.zig src/root.zig
git commit -m "feat: add tape backend interface and emulator"
```

---

### Task 2: Tape format (header and chunk records)

**Files:**
- Create: `src/tape/format.zig`
- Modify: `src/root.zig` (test import)
- Test: `src/tape/format.zig`

**Interfaces (exact v1 layouts, all integers little-endian):**
```zig
pub const FORMAT_VERSION: u16 = 1;
pub const HEADER_MAGIC: [8]u8 = "LTOCHARM".*;
pub const CHUNK_MAGIC: [4]u8 = "CHNK".*;
pub const CHECKSUM_BYTES: usize = 32;
pub const HEADER_FIXED_BYTES: usize = 46; // before barcode bytes and checksum
pub const CHUNK_OVERHEAD: usize = 56;     // 24-byte header + 32-byte checksum
pub const MAX_BARCODE_BYTES: usize = 1024;

pub const Error = error{
    InvalidMagic, UnsupportedVersion, Truncated, ChecksumMismatch,
    InvalidBarcode, PayloadTooLarge, InvalidRecord,
};

pub const TapeHeader = struct {
    tape_uuid: [16]u8,
    barcode: []const u8,
    capacity_bytes: u64,
    created_ns: i64,
};
pub const DecodedHeader = struct {
    tape_uuid: [16]u8,
    barcode: []const u8, // aliases the decoded bytes slice
    capacity_bytes: u64,
    created_ns: i64,
};
pub const DecodedChunk = struct { seq: u64, payload: []const u8 }; // payload aliases input

pub fn headerRecordLen(barcode_len: usize) usize; // HEADER_FIXED_BYTES + barcode_len + CHECKSUM_BYTES
pub fn chunkRecordLen(payload_len: usize) usize;  // payload_len + CHUNK_OVERHEAD
pub fn encodeHeader(allocator: std.mem.Allocator, header: TapeHeader) ![]u8;
pub fn decodeHeader(bytes: []const u8) Error!DecodedHeader;
pub fn encodeChunkRecord(allocator: std.mem.Allocator, seq: u64, payload: []const u8) ![]u8;
pub fn decodeChunkRecord(bytes: []const u8) Error!DecodedChunk;
pub fn payloadHash(payload: []const u8) [32]u8; // SHA-256 via std.crypto.hash.sha2.Sha256
```
Header record bytes: `"LTOCHARM"` (8) | version u16 | reserved u16 = 0 | tape_uuid [16] | capacity_bytes u64 | created_ns i64 | barcode_len u16 | barcode bytes | SHA-256 of all preceding bytes (32). Total `46 + barcode_len + 32`. `encodeHeader`: barcode length 1..1024 else `InvalidBarcode`. `decodeHeader`: require exact length `headerRecordLen(barcode_len)` (short/extra -> `Truncated`/`InvalidRecord`), magic, version==1, valid barcode length, checksum.

Chunk record bytes: `"CHNK"` (4) | version u16 | reserved u16 = 0 | seq u64 | payload_len u32 | reserved u32 = 0 | payload | SHA-256 of all preceding bytes (32). Total `payload_len + 56`. `encodeChunkRecord` rejects `seq == 0` (`InvalidRecord`) and `payload.len > maxInt(u32)` (`PayloadTooLarge`). `decodeChunkRecord` validates exact length, magic, version, `seq >= 1`, and checksum; returns `InvalidRecord` for bad reserved/seq/length mismatch, `Truncated` for short input, `InvalidMagic`, `UnsupportedVersion`, `ChecksumMismatch`.

- [ ] **Step 1: Write failing tests in `src/tape/format.zig`**

```zig
test "format: header round-trip, layout, and checksum" {
    // barcode "BA001"; uuid = 0..15; capacity 123456; created_ns -5000.
    // encoded.len == format.headerRecordLen(5); starts with "LTOCHARM"; decode returns all fields equal.
    // sha256 of encoded[0..encoded.len-32] equals trailing 32 bytes.
}
test "format: header rejects invalid barcodes and corrupted bytes" {
    // empty or 1025-byte barcode -> error.InvalidBarcode on encode.
    // flip a payload byte -> ChecksumMismatch; flip magic byte -> InvalidMagic;
    // set version bytes to 2 -> UnsupportedVersion; truncate -> Truncated; append byte -> InvalidRecord.
}
test "format: chunk round-trip, layout, checksum, and payloadHash" {
    // payload = "abc" + "\x00\xff" (5 bytes), seq 7; len == chunkRecordLen(5); starts "CHNK";
    // decode seq 7, payload equal; payloadHash("abc") == hex ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad.
}
test "format: chunk rejects invalid seq, oversized payload, and corruption" {
    // encode seq 0 -> InvalidRecord; decode version 2 -> UnsupportedVersion; flip byte -> ChecksumMismatch;
    // truncate -> Truncated; seq field zero -> InvalidRecord; append extra byte -> InvalidRecord.
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors for missing `src/tape/format.zig`.

- [ ] **Step 3: Implement `src/tape/format.zig`**

Use `std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{})`; helpers to read/write little-endian integers via `std.mem.readInt`/`writeInt`. Keep decoded slices aliasing the input buffer (no allocation in decode). `decodeHeader`/`decodeChunkRecord` verify checksum with `std.mem.eql`.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/tape/format.zig src/root.zig
git commit -m "feat: add tape header and chunk record format"
```

---

### Task 3: Schema v2 migration and version staging flags

**Files:**
- Modify: `src/index.zig`, `src/namespace.zig`
- Test: `src/index.zig`, `src/core.zig`

**Interfaces:**
- `src/index.zig`: `SCHEMA_VERSION: i64 = 2`. `Index.open` applies migrations sequentially inside one transaction: v0 -> run `migration_v1_sql` + `insertRootInode`, then v1 -> run `migration_v2_sql`; set `PRAGMA user_version = 2`; rollback all on error. `user_version > 2` -> `error.SchemaTooNew`.
- `migration_v2_sql` (exact):
```sql
ALTER TABLE versions ADD COLUMN staged_copy INTEGER NOT NULL DEFAULT 0 CHECK (staged_copy IN (0, 1));
UPDATE versions SET staged_copy = 1 WHERE state = 1;

CREATE TABLE tapes (
    id INTEGER PRIMARY KEY,
    barcode TEXT NOT NULL UNIQUE,
    tape_uuid BLOB UNIQUE,
    state INTEGER NOT NULL CHECK (state IN (1, 2, 3, 4, 5, 6, 7, 8, 9)),
    capacity_bytes INTEGER NOT NULL DEFAULT 0 CHECK (capacity_bytes >= 0),
    slot INTEGER,
    next_seq INTEGER NOT NULL DEFAULT 1 CHECK (next_seq >= 1),
    state_before_missing INTEGER,
    created_ns INTEGER NOT NULL,
    updated_ns INTEGER NOT NULL
) STRICT;

CREATE TABLE chunks (
    id INTEGER PRIMARY KEY,
    tape_id INTEGER NOT NULL REFERENCES tapes(id),
    seq INTEGER NOT NULL CHECK (seq >= 1),
    tape_offset INTEGER NOT NULL CHECK (tape_offset >= 0),
    payload_len INTEGER NOT NULL CHECK (payload_len > 0),
    checksum BLOB NOT NULL,
    created_ns INTEGER NOT NULL,
    UNIQUE (tape_id, seq)
) STRICT;

CREATE TABLE extents (
    id INTEGER PRIMARY KEY,
    version_id INTEGER NOT NULL REFERENCES versions(id) ON DELETE CASCADE,
    logical_offset INTEGER NOT NULL CHECK (logical_offset >= 0),
    length INTEGER NOT NULL CHECK (length > 0),
    chunk_id INTEGER NOT NULL REFERENCES chunks(id),
    chunk_offset INTEGER NOT NULL CHECK (chunk_offset >= 0),
    UNIQUE (version_id, logical_offset)
) STRICT;

CREATE INDEX extents_chunk ON extents(chunk_id);
CREATE INDEX extents_version ON extents(version_id);

CREATE TABLE jobs (
    id INTEGER PRIMARY KEY,
    kind INTEGER NOT NULL CHECK (kind IN (1, 2, 3, 4, 5, 6)),
    priority INTEGER NOT NULL,
    state INTEGER NOT NULL CHECK (state IN (1, 2, 3, 4)),
    target_id INTEGER,
    attempts INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    last_error TEXT,
    created_ns INTEGER NOT NULL,
    updated_ns INTEGER NOT NULL
) STRICT;

CREATE INDEX jobs_state_priority ON jobs(state, priority, id);
```
- `src/namespace.zig` additions:
```zig
pub const VersionInfo = struct { state: types.VersionState, staged_copy: bool, size: u64 };
pub fn getVersionInfo(idx: *Index, version_id: u64) !VersionInfo; // NotFound if missing
pub fn setStagedCopy(idx: *Index, version_id: u64, staged_copy: bool) !void; // NotFound if missing
```
- `namespace.createFile`: version INSERT sets `staged_copy = 1`.
- `namespace.unlink` and the target-file removal path in `namespace.rename`: when the last link of an inode is removed, update **all** versions of that inode: `UPDATE versions SET state = 3 (dead), staged_copy = 0 WHERE inode_id = ?`; return the inode's `current_version_id` (if any) to `Core` for post-commit staging blob removal as before. (Non-last-link unlink keeps versions untouched; symlinks have no versions.)
- Update existing v1 tests in `src/index.zig` to expect schema v2: `PRAGMA user_version == 2`; 8 STRICT tables (`meta, inodes, dirents, versions, tapes, chunks, extents, jobs`); 5 named indexes (`dirents_child, versions_inode, extents_chunk, extents_version, jobs_state_priority`); the "rejects newer schema" test sets `PRAGMA user_version = 3`.

- [ ] **Step 1: Write failing tests**

In `src/index.zig`:
```zig
test "index: migrates v1 database to v2 preserving data" {
    // Open Sqlite.Db directly at temp path; exec migration_v1_sql; insertRootInode(&db, 1000);
    // insert version rows: (state=1 staged,size=5,created=1000) and (state=3 dead,size=7,created=1000);
    // PRAGMA user_version=1; close.
    // Index.open(alloc, .{ .path = path, .now_ns = 2000 }) succeeds; PRAGMA user_version == 2;
    // staged version has staged_copy == 1; dead version has staged_copy == 0; root row preserved.
}
```
Update schema test expectations (user_version 2, 8 tables, 5 indexes, set newer version 3). In `src/core.zig`:
```zig
test "schema v2: createFile marks staged_copy and unlink clears it" {
    // TestEnv.init(1000); createFile "a"; query versions: staged_copy == 1, state == 1;
    // unlink "a"; query versions row by original version id: state == 3, staged_copy == 0, inode_id IS NULL.
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL on new user_version/staged_copy expectations and missing tables.

- [ ] **Step 3: Implement migration and namespace changes**

Update `Index.open` migration loop; add `migration_v2_sql`; add namespace helpers and SQL changes. In `unlink`/`rename`, update all versions for the inode and return `child.current_version_id`/`target.current_version_id` (nullable) as before; `Core` still removes only that staging blob (invariant: only current version can hold a staging blob; all other versions have `staged_copy=0` and no blob).

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/index.zig src/namespace.zig src/core.zig
git commit -m "feat: migrate index to schema v2 with tape tables and version flags"
```

---

### Task 4: Persistent job queue

**Files:**
- Create: `src/tape/jobs.zig`
- Modify: `src/root.zig` (test import)
- Test: `src/tape/jobs.zig`

**Interfaces:**
```zig
pub const Job = struct {
    id: u64,
    kind: types.JobKind,
    priority: i64,
    state: types.JobState,
    target_id: ?u64,
    attempts: u32,
};
pub const Error = error{ JobNotFound, InvalidState };

pub fn priorityFor(kind: types.JobKind) i64; // recall=10, seal_pressure=20, seal_idle=30, reclaim=40, inventory=50, tape_init=50
pub fn enqueue(idx: *Index, kind: types.JobKind, target_id: ?u64, now_ns: i64) !u64;
pub fn takeNext(idx: *Index, now_ns: i64) !?Job;
pub fn complete(idx: *Index, job_id: u64, now_ns: i64) !void;
pub fn fail(idx: *Index, job_id: u64, now_ns: i64, message: []const u8) !void;
pub fn getState(idx: *Index, job_id: u64) !types.JobState;
pub fn pendingCount(idx: *Index) !usize; // state == pending
pub fn recoverInterrupted(idx: *Index, now_ns: i64) !usize; // running -> pending, returns count
```
Rules: `enqueue` inserts `state=pending`, `priority=priorityFor(kind)`, `attempts=0`; if a pending or running row exists with the same `kind` and same `target_id` (NULL-safe comparison), return that row's id instead of inserting. `takeNext` runs a transaction: select pending ordered by `priority ASC, id ASC` limit 1, update `state=running, attempts=attempts+1, updated_ns`, commit, return `Job`; returns null when none. `complete` sets `state=done, last_error=NULL`; `fail` sets `state=failed, last_error=message`; both update `updated_ns`, error `JobNotFound` if id missing. `recoverInterrupted` sets all `running` rows to `pending` and updates `updated_ns`.

- [ ] **Step 1: Write failing tests in `src/tape/jobs.zig`**

```zig
test "jobs: priorities order recall, seal_pressure, seal_idle, reclaim, inventory/tape_init" {
    // enqueue in reverse order with distinct targets; takeNext yields kinds in priority order;
    // inventory vs tape_init (both 50) FIFO by id; returns null when empty.
}
test "jobs: dedup pending/running same kind and target, new job after completion/failure" {
    // enqueue(.recall, 5) twice -> same id; enqueue(.recall, 6) -> different id; enqueue(.recall, null) twice dedup;
    // takeNext marks running and attempts=1; enqueue(.recall,5) while running -> same id.
    // complete(id); enqueue(.recall,5) -> new id. fail another; enqueue same -> new id.
}
test "jobs: takeNext, complete, fail, getState, pendingCount" {
    // pendingCount tracks pending only; missing getState/complete/fail -> error.JobNotFound.
}
test "jobs: persistence and interrupted-job recovery across reopen" {
    // enqueue two, takeNext one (running); close Index; reopen same path; getState still running;
    // recoverInterrupted -> returns 1; state pending again and attempts preserved; takeNext returns it.
}
```
Use temp dirs and `test_support.tmpPath`; `Index.open(alloc, .{ .path, .now_ns })`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors for missing module.

- [ ] **Step 3: Implement `src/tape/jobs.zig`**

Use prepared statements with `begin`/`commit` for takeNext and recoverInterrupted; `INSERT INTO jobs (...) VALUES (...)` with `bindNull` for null target. Map missing row changes to `error.JobNotFound`.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/tape/jobs.zig src/root.zig
git commit -m "feat: add persistent tape job queue"
```

---

### Task 5: TapeEngine inventory, tape initialisation, and tape views

**Files:**
- Create: `src/tape/engine.zig`
- Modify: `src/root.zig` (test import)
- Test: `src/tape/engine.zig`

**Interfaces:**
```zig
pub const TapePolicy = struct {
    chunk_target_bytes: u64 = 64 * 1024 * 1024,
    seal_idle_ns: i64 = 15 * 60 * 1_000_000_000,
    staging_high_watermark_bytes: u64 = std.math.maxInt(u64),
    staging_low_watermark_bytes: u64 = 0,
    reclaim_dead_percent: u8 = 25,
};

pub const TapeEngine = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    backend: TapeBackend,
    policy: TapePolicy,
    pub fn init(io: std.Io, gpa: std.mem.Allocator, backend: TapeBackend, policy: TapePolicy) TapeEngine;
    pub fn scanInventory(self: *TapeEngine, idx: *Index, now_ns: i64) !void;
    pub fn initializeTape(self: *TapeEngine, idx: *Index, barcode: []const u8, now_ns: i64) !void;
    pub fn initializeTapeById(self: *TapeEngine, idx: *Index, tape_id: u64, now_ns: i64) !void;
    pub fn tapeIdByBarcode(self: *TapeEngine, idx: *Index, barcode: []const u8) !?u64;
    pub fn listTapes(self: *TapeEngine, idx: *Index, allocator: std.mem.Allocator) ![]types.TapeInfo;
};
```
Rules:
- `scanInventory` calls `backend.inventory(self.gpa)`, then:
  - For each `SlotStatus` with `present == true` and `barcode != null`: try find tape row by barcode. If absent: insert row `state=unformatted, slot=slot, capacity_bytes=0, tape_uuid=NULL, next_seq=1, created_ns=now_ns, updated_ns=now_ns`. If present: update `slot`; if row `state == missing`: restore `state = state_before_missing orelse unformatted`, clear `state_before_missing`; update `updated_ns`.
  - For every tape row whose `state` is one of `{blank, active, full, needs_reclaim, reclaiming, missing}` and whose barcode was not present in the inventory: if not already `missing`, set `state_before_missing = state`, `state = missing`, `slot = NULL`, update `updated_ns`. (Rows already `unformatted`/`foreign`/`bad` absent are left as-is; newly unlabelled/empty slots are ignored.)
  - Free the inventory.
- `initializeTape(barcode, now_ns)`: find tape id by barcode in DB (must exist and have `slot != null`; otherwise `error.TapeNotFound` if no row, `error.TapeMissing` if slot null/state missing). Call `initializeTapeById`.
- `initializeTapeById(tape_id, now_ns)`: load row; slot must be non-null (`TapeMissing` otherwise). Unload whatever is loaded if needed (`backend.inventory` to check `loaded_slot`; unload then load), load the tape's slot (`backend.load`), `backend.erase()`, generate a random 16-byte `tape_uuid` with `self.io.random(&uuid)`, build `TapeHeader{ .tape_uuid, .barcode, .capacity_bytes = try backend.capacityBytes(), .created_ns = now_ns }`, encode with `format.encodeHeader(self.gpa, ...)`, write as the first record (`backend.writeRecord`), then update the row: `tape_uuid`, `state=blank`, `capacity_bytes`, `next_seq=1`, `state_before_missing=NULL`, `created_ns = now_ns` (on first init; keep or reset on re-init), `updated_ns=now_ns`. Explicit re-initialisation of any present tape (unformatted, foreign, full, active…) is allowed and erases it.
- `listTapes(idx, allocator)`: rows ordered by `id`, returning `TapeInfo` with barcode duplicated; derive `used_bytes = coalesce(sum(chunks.payload_len),0)`, `live_bytes = coalesce(sum(extents.length) where versions.state != 3), 0`, `dead_bytes = used_bytes - live_bytes`; `tape_uuid` null unless 16-byte blob; `state_before_missing` mapped when non-null.
- `tapeIdByBarcode`: SQL lookup `SELECT id FROM tapes WHERE barcode = ?`.

- [ ] **Step 1: Write failing tests in `src/tape/engine.zig`**

Add a local test helper in `src/tape/engine.zig` that creates a temp dir, opens `Index` (v2) and `Staging`, heap/stack-allocates an `Emulator` at a stable address, and returns a struct with `engine`, `emulator`, temp paths, plus optional `Core` for file tests; tests below use it.
```zig
test "engine: scanInventory records unformatted barcodes and ignores unlabelled slots" {
    // slots = .{ null, "", "BA001", "BA002" }; scanInventory(now 1000);
    // listTapes -> 2 rows: BA001 slot 3, BA002 slot 4, state unformatted, uuid null, used/live/dead 0, next_seq 1.
}
test "engine: initializeTape writes header and makes tape blank; explicit reinit erases" {
    // scan; initializeTape("BA001", 2000); row: state blank, slot 3, capacity == emulator capacity,
    // uuid non-null, next_seq 1, created/updated 2000; backend load slot 3 + readRecordAt(0) decodes
    // header matching barcode/uuid/capacity/created_ns; initializeTape("BA001", 3000) -> state blank,
    // uuid changes and first record decodes new header; initializeTape("NOPE") -> error.TapeNotFound.
}
test "engine: missing tape state is remembered and restored" {
    // initial emulator slots ["BA001"]; scan; initializeTape BA001 -> blank.
    // New emulator on same root with slots [null] (reopen Index): scan -> BA001 state missing,
    // state_before_missing blank, slot null. New emulator on same root slots ["BA001"]: scan ->
    // state blank, state_before_missing null, slot 1. Re-init data files persist across emulator reopen.
}
```
Note for re-open tests: use `Index.open` on the same DB path after closing the previous Index (emulator can be reconstructed on the same library root; slot files are slot-indexed).

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors for missing `TapeEngine`.

- [ ] **Step 3: Implement inventory and tape init**

Use the existing `Sqlite.Db` helpers (`prepare`, `bindText`/`bindBlob`, `step`, `column*`, `changes`) and transactions where multiple rows change. For `backend.inventory` loaded-slot checks, helper `ensureLoaded(slot)` (unload if another slot loaded, no-op if already loaded) and `unloadIfLoaded()` are useful; add private helpers now.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/tape/engine.zig src/root.zig
git commit -m "feat: add tape inventory and initialization engine"
```

---

### Task 6: Staging helpers and the sealer (packing, rotation, commit)

**Files:**
- Modify: `src/staging.zig`, `src/tape/engine.zig`
- Test: `src/staging.zig`, `src/tape/engine.zig`

**Interfaces:**
- `src/staging.zig` additions:
```zig
pub const SCRATCH_ID_BASE: u64 = 1 << 63; // never a SQLite version id (max i64)

/// Renames blob `from_version_id` to `to_version_id`. If the source blob is absent
/// (e.g. a zero-length recall) this is a no-op. The destination is replaced if present;
/// the staging directory is synced after the rename.
pub fn moveBlob(self: *Staging, from_version_id: u64, to_version_id: u64) !void;

/// Sum of sizes of all blob files currently in the staging root (including scratch ids).
pub fn usageBytes(self: *Staging) !u64;
```
`Staging.init` must open the directory with `.open_options = .{ .iterate = true }` so `usageBytes` can iterate entries. `usageBytes` sums `statFile(...).size` for regular files in the staging root, ignoring missing/non-files; tests cover multiple blobs + scratch id.
- `src/tape/engine.zig` additions:
```zig
pub fn sealEligible(
    self: *TapeEngine,
    idx: *Index,
    staging: *Staging,
    now_ns: i64,
    mode: types.SealMode,
) !usize; // returns number of versions sealed

pub fn hasIdleStaged(self: *TapeEngine, idx: *Index, now_ns: i64) !bool;
```
Behaviors (exact):
- **Candidates**: `versions v JOIN inodes i ON i.current_version_id = v.id WHERE v.state = 1 AND i.kind = 1 AND i.nlink > 0`, ordered by `i.mtime_ns ASC, i.id ASC`.
  - `mode == .pressure`: if `staging.usageBytes() <= policy.staging_low_watermark_bytes` return 0. Otherwise seal candidates in order, after each sealed version recompute usage and stop once `usage <= low` or no candidates.
  - `mode == .idle`: seal all candidates with `i.mtime_ns <= now_ns - policy.seal_idle_ns` (all matching; ignore low watermark).
  - `hasIdleStaged` returns whether at least one `.idle` candidate exists.
- **Packing** (per batch; all selected versions in one seal invocation):
  - Read each staged version in 4096-byte blocks (`SCAN_BLOCK_BYTES = 4096`): for block at logical offset `pos` with `len = min(4096, version.size - pos)`, call `staging.readAt(version_id, pos, buf[0..len])` (zero-fills); if all `len` bytes are zero, skip the block (hole); otherwise append the whole block to the current chunk buffer, splitting across chunks when `chunk_target_bytes` is reached. No extent is created for skipped blocks; all-zero/zero-length files produce no extents/chunks. Extents record `{version_id, logical_offset, length, chunk_offset}`; logical_offset is the block start; length is bytes stored in the chunk; chunk_offset is offset within that chunk's payload.
  - Each chunk is at most `policy.chunk_target_bytes` bytes (clamp to `maxInt(u32)` for format; policy tests use small values). Only non-empty chunks are encoded/written (format `encodeChunkRecord(seq, payload)`).
- **Active tape / rotation**:
  - Acquire active tape when the first non-empty chunk is ready: query tape row with `state = active` (if more than one, lowest id) — if present, ensure loaded (`backend.inventory` loaded_slot; unload if another slot loaded; load its slot; missing slot -> `error.TapeMissing`). If none: pick lowest-id tape row with `state = blank` and `slot != null`; if none -> `error.NoUsableTape`; load it and mark it active in the pending tape updates. If active tape's row has `slot == null` -> `error.TapeMissing`.
  - For each encoded chunk: if `backend.remainingBytes() < encoded.len` OR `backend.writeRecord` returns `TapeFull`: mark current tape final state `full` (in pending updates), choose another `blank` tape (lowest id, slot non-null, not already tried); if none -> `error.NoUsableTape`; load it, mark active, retry writing the chunk on it. Each successful write yields `tape_offset`; chunk `seq` starts at that tape's `next_seq` (from DB) and increments per record on that tape. Continue until all chunks written.
  - All records for the batch are written before the SQLite transaction commits. If any write/encode fails, no chunk/extent/version/tape changes are committed and no staging blob is removed (`write failure` leaves physical orphan records only if earlier chunks in the batch already wrote; harmless/unreferenced in Phase 1B).
- **Commit transaction**: insert `chunks` rows `(tape_id, seq, tape_offset, payload_len, checksum=format.payloadHash(payload), created_ns=now_ns)`; insert `extents` rows; for each sealed version: `UPDATE versions SET state = 2 (archived), staged_copy = 0 WHERE id = ?`; for each sealed version's inode: select other versions (`id != sealed_id AND state != 3`) that have `staged_copy = 1` (collect ids for blob cleanup), then `UPDATE versions SET state = 3, staged_copy = 0 WHERE inode_id = ? AND id != ? AND state != 3`; update affected tape rows: `next_seq`, `state` (final active or full), `updated_ns = now_ns`. Commit. After commit remove staging blobs for every sealed version id and any collected previous-version ids (ignore missing). If the transaction fails, rollback; staging untouched.
  - Sealing a batch containing only zero-length/all-zero files requires no active tape and changes no tape state.
- Zero-length/all-zero versions still become `state=archived, staged_copy=0` with size preserved and no extents.

- [ ] **Step 1: Write failing tests**

In `src/staging.zig`:
```zig
test "staging: moveBlob renames blobs, missing source is a no-op, usageBytes sums files" {
    // writeAt(1,0,"abc"); writeAt(2,0,"de"); usageBytes == 5; moveBlob(1,3) -> size(3)==3, size(1)==0, read "abc";
    // moveBlob(99,4) -> size(4)==0; usageBytes now 5; write scratch id SCRATCH_ID_BASE+1 "xyz" -> usageBytes 8.
}
```
In `src/tape/engine.zig` (engine test helper creates temp Index/Staging/Emulator; use Core without backend to create/write files, then `engine.scanInventory`, `engine.initializeTape`, call `sealEligible`):
```zig
test "seal pressure: packs small files into one chunk, commits extents, frees staging" {
    // policy chunk_target_bytes=64, low=0; initialize tape "T1";
    // create files "a" "abc" and "b" "def" (via Core without backend), now=2000;
    // count = sealEligible(.pressure) == 2; staging usage 0; versions archived/staged_copy 0;
    // one chunk row payload_len 6, checksum == payloadHash("abcdef"), seq 1, tape state active, next_seq 2;
    // two extents: a (logical 0,len 3,chunk_offset 0), b (logical 0,len 3,chunk_offset 3);
    // backend readRecordAt(tape_offset) decodes seq 1 payload "abcdef".
}
test "seal idle: only files older than seal_idle_ns and all matching" {
    // policy seal_idle_ns=1000; file old mtime 1000, file new mtime 5500; now=6000;
    // sealEligible(.idle) == 1; old archived + staging removed; new still state staged + blob 3 bytes.
}
test "seal pressure: stops at low watermark oldest first" {
    // policy low=4; files old(3 bytes, mtime 1000), new(3 bytes, mtime 2000); usage 6;
    // sealEligible(.pressure) == 1; old archived, new staged; usage 3 <= 4.
}
test "seal: skips sparse holes and archives zero-length files with no chunks" {
    // file sparse size 1 MiB+3 with "abc" at offset 1 MiB; empty file "z" size 0; chunk_target 64 KiB;
    // seal both -> 2 sealed; chunks count 1 with payload_len 3; extent sparse logical_offset 1 MiB len 3;
    // empty file archived with no extents; tape used_bytes 3; staging removed.
}
test "seal: splits chunks at chunk_target_bytes and spans multiple tapes" {
    // file "abcdefghij" (10 bytes), chunk_target 4 -> chunks payloads 4,4,2; extents logical 0/4/8; seq 1..3.
    // With small tape capacity so header + first chunk fits on T1 but not all: extents on two tapes;
    // T1 state full, T2 active; recall in Task 7 will validate content.
}
test "seal: no usable tape fails cleanly and a write failure keeps staging untouched" {
    // No tapes: sealEligible -> error.NoUsableTape; version staged, blob present, chunks/extents 0.
    // Initialize T1; emulator.failNextWrites(1); sealEligible -> error.WriteFailed; version staged,
    // blob present, chunks/extents 0, tapes unchanged; retry sealEligible succeeds.
}
```
Setup note: allocate emulator at a stable address; initialize T1/T2 before sealing so `blank` rows exist; header record consumes payload capacity (use `format.headerRecordLen(barcode.len)` when computing test capacity).

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors for missing `sealEligible`, `Staging` additions.

- [ ] **Step 3: Implement staging helpers and sealer**

Implement `moveBlob` via `dir.rename` (or delete destination + rename) and `syncDir`; `usageBytes` via `dir.iterate()` (file entries stat size). Implement sealer with bounded chunk buffer targeted at `chunk_target_bytes` (allocate `min(chunk_target, some reasonable max)`; tests use small targets; for default 64 MiB allocate lazily/capacity cap, e.g. `std.ArrayList(u8)` grown to payload). Keep pending chunk metadata in memory until commit. Use `format.encodeChunkRecord` / `format.chunkRecordLen`; update pending tape states/next_seq and commit together.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/staging.zig src/tape/engine.zig
git commit -m "feat: add sealer with packing, tape rotation, and staging cleanup"
```

---

### Task 7: Recall and edit promotion

**Files:**
- Modify: `src/tape/engine.zig`
- Test: `src/tape/engine.zig`

**Interfaces:**
```zig
pub fn recallVersion(
    self: *TapeEngine,
    idx: *Index,
    staging: *Staging,
    version_id: u64,
    now_ns: i64,
) !void;

pub fn promoteArchivedForEdit(
    self: *TapeEngine,
    idx: *Index,
    staging: *Staging,
    inode_id: u64,
    now_ns: i64,
) !u64; // returns the staged current version id
```
Recall rules:
- Look up version: missing -> `error.NotFound`; `state == staged` or (`state == archived` and `staged_copy == 1`) -> return success no-op; `state == dead` -> `error.InvalidState`.
- For archived-only version: iterate `extents WHERE version_id = ? ORDER BY logical_offset, id`. If none, update `staged_copy = 1` in a transaction and return (zero-length/all-hole archived file needs no blob).
- For each extent: load chunk row (`chunks`) and its tape row. Validate tape: `state == missing` or `slot == null` -> `error.TapeMissing`; `state` in `{foreign, unformatted, bad}` -> `error.TapeUnavailable`; allowed states for reading archived chunks: `active`, `full`, `needs_reclaim`, `reclaiming` (if `reclaiming` and `slot` present, allow read; reclaim is single-threaded so normally not concurrent). Use `ensureLoaded(slot)` (inventory loaded_slot; unload other; load slot; if inventory does not contain that barcode/slot or backend returns `SlotEmpty`/`InvalidSlot`, return `error.TapeMissing`; propagate `LoadFailed`).
- Read full record with `backend.readRecordAt(self.gpa, chunk.tape_offset)`; free after use. `format.decodeChunkRecord(record)` (propagates `ChecksumMismatch`, `InvalidMagic`, `UnsupportedVersion`, `Truncated`, `InvalidRecord`); require `decoded.seq == chunk.seq`, `decoded.payload.len == chunk.payload_len`, and `std.mem.eql(u8, &format.payloadHash(decoded.payload), &chunk.checksum)` (fail `error.ChecksumMismatch`). Validate `chunk.chunk_offset + extent.length <= payload.len` (fail `error.InvalidRecord`).
- Write `payload[chunk_offset .. chunk_offset+length]` into staging at `extent.logical_offset` via `staging.writeAt(version_id, extent.logical_offset, slice)`.
- On any error: `staging.remove(version_id)` (partial blob cleanup), do not change `staged_copy`; return the error. After all extents succeed: transaction `UPDATE versions SET staged_copy = 1 WHERE id = ? AND state = 2`; commit.
- Multi-tape recall loads/swaps as extents require; the staging blob keeps all logical offsets; holes are absent extents (and reads zero-fill). The final blob need not be truncated to `version.size` (reads are capped by inode size), but recall writes all extents.

Promotion rules (`promoteArchivedForEdit`):
- Resolve inode (`NotFound`/`IsDir`/`NotFile` checks as `requireFileTarget` does; directory -> `IsDir`, symlink -> `NotFile`, missing -> `NotFound`). Read current version and info.
- If current version `state == staged`: return its id unchanged (no new version).
- If current version `state == archived`:
  1. If `staged_copy == 0`: call `staging` recall itself? Promotion must use the recall path; call `try self.recallVersion(idx, staging, old_version_id, now_ns)` directly (Core wraps this in a recall job before calling promotion in Task 10). If `staged_copy == 1`, skip recall.
  2. In one SQLite transaction: `INSERT INTO versions (inode_id, state, size, created_ns, staged_copy) VALUES (?1, 1, ?2, ?3, 1)` capturing `new_id = lastInsertRowid`; `UPDATE versions SET staged_copy = 0 WHERE id = old_version_id AND state = 2`; `UPDATE inodes SET current_version_id = new_id WHERE id = inode_id`; commit. Move the staging blob from `old_version_id` to `new_id` via `staging.moveBlob(old_version_id, new_id)` before committing (register errdefer to move it back if the transaction fails) or after with rollback compensation — on success old blob name is gone, new blob holds the data. Old version remains `state=archived, staged_copy=0` with its extents live; new version is `state=staged, staged_copy=1` with `size = old.size`.
  3. Return `new_id`. Dead/other states -> `error.InvalidState`.
- Invariant: only the current version can have `staged_copy=1` for staged versions; old archived versions keep `staged_copy=0`.

- [ ] **Step 1: Write failing tests in `src/tape/engine.zig`**

```zig
test "recall: restores archived bytes, sets staged_copy, and is idempotent" {
    // seal file "hello" onto T1; staging size 0 and staged_copy 0 after seal;
    // recallVersion -> staged_copy 1, state archived, staging blob == "hello";
    // recallVersion again succeeds unchanged; evicting (manually remove + set flag) not here.
}
test "recall: corrupt record fails with ChecksumMismatch and leaves no staged copy" {
    // seal file; open emulator slot file at chunk.tape_offset prefix + 4 + payload byte and flip one byte;
    // recallVersion -> error.ChecksumMismatch; staged_copy remains 0; staging.size(version) == 0.
}
test "recall: missing tape fails TapeMissing without staging; restored state recalls" {
    // seal file on T1; UPDATE tapes SET state=7 (missing), slot=NULL; recallVersion -> error.TapeMissing;
    // staged_copy 0, staging size 0; UPDATE tapes SET state=4 (full), slot=1; recallVersion succeeds "hello".
}
test "recall: spans tapes when extents live on multiple tapes" {
    // seal a file split across T1 and T2 (small capacity/chunk target); recall -> staging content exact.
}
test "promoteArchivedForEdit: creates new staged version, moves blob, keeps old archived live" {
    // seal file "hello"; old version id v1; promoteArchivedForEdit(inode) -> v2 != v1;
    // getattr current_version_id == v2; v1 state archived/staged_copy 0; v2 state staged/staged_copy 1/size 5;
    // staging size(v1)==0, size(v2)==5 and content "hello"; promote again returns v2 unchanged.
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors for missing recall/promote methods.

- [ ] **Step 3: Implement recall and promotion**

Use prepared statements; read chunk records with `format.decodeChunkRecord`; free decoded record buffers. Implement `ensureLoaded` mapping inventory/load errors as specified. Promotion transaction order as described; ensure blob move is rolled back if the transaction fails.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/tape/engine.zig
git commit -m "feat: add tape recall and archived edit promotion"
```

---

### Task 8: Reclaim, candidates, and live/dead accounting

**Files:**
- Modify: `src/tape/engine.zig`
- Test: `src/tape/engine.zig`

**Interfaces:**
```zig
pub fn reclaimCandidates(
    self: *TapeEngine,
    idx: *Index,
    allocator: std.mem.Allocator,
    now_ns: i64,
) ![]u64; // tape ids, caller frees; marks matching `full` tapes as `needs_reclaim`

pub fn reclaimTape(
    self: *TapeEngine,
    idx: *Index,
    staging: *Staging,
    tape_id: u64,
    now_ns: i64,
) !void;
```
Rules:
- **Candidates**: compute stats for each tape from SQL (same derivation as `listTapes`: `used=sum(chunk.payload_len)`, `live=sum(extent.length) for versions.state != 3`, `dead=used-live`). A tape qualifies when `state IN (full, needs_reclaim)`, `used > 0`, and `dead * 100 >= used * policy.reclaim_dead_percent`. For qualifying tapes currently `full`, update to `needs_reclaim`, `updated_ns=now_ns`. Return sorted ids.
- **reclaimTape**:
  1. Load tape row; missing -> `error.TapeNotFound`. If `state` not in `{full, needs_reclaim}` -> `error.TapeNotReclaimable`. If `state == missing` (or slot null) -> `error.TapeMissing`. Set row `state = reclaiming`, `updated_ns = now_ns` (remember previous state to restore on failure).
  2. Collect live extents on this tape: `extents e JOIN chunks c ON c.id=e.chunk_id JOIN versions v ON v.id=e.version_id WHERE c.tape_id = tape_id AND v.state != 3 ORDER BY c.id, e.chunk_offset, e.id`. Record each `{extent_id, version_id, logical_offset, length, chunk_id, chunk_offset, tape_offset, chunk_seq, payload_len, checksum}`. All live data must be read with tape loaded; ensure loaded (`TapeMissing`/`TapeUnavailable` handling as recall).
  3. If live extents exist: allocate staging scratch blob id `scratch_id = Staging.SCRATCH_ID_BASE + tape_id`. Group extents by chunk: for each chunk read record once via `backend.readRecordAt`, decode/verify (`ChecksumMismatch` etc.; also DB checksum/seq), then for each extent on that chunk append its slice to the scratch blob sequentially (`scratch_offset` starts 0; record each staged item with its `scratch_offset` and length). On any failure: remove scratch blob, restore tape state, return error. After all live bytes staged, unload source tape if needed? Keep/ensure load later as needed.
  4. Build a packing plan over the staged items in their collected order: concatenate item bytes sequentially into planned chunks, splitting items at `chunk_target_bytes` boundaries, each planned chunk stores `{payload_len, parts: []{extent_id, logical_offset, chunk_offset, length, scratch_offset}}`; compute `required_record_bytes = sum(format.chunkRecordLen(payload_len))` (56 overhead each). (Use `chunk_target_bytes` clamped to `maxInt(u32)`.) Keep payload buffers/staged offsets in memory metadata; actual payload bytes are read from scratch when writing.
  5. Destination selection:
     - If no live extents: skip staging/plan; ensure source loaded; `backend.erase()`; encode and write a fresh header for source (same `tape_uuid` as row or if null? tape must have uuid; use row uuid, barcode, capacity_bytes = backend.capacityBytes(), created_ns = original created_ns); then in one transaction delete all extents referencing source chunks and delete all source chunks, set source row `state=blank, next_seq=1, state_before_missing=NULL, updated_ns=now_ns`; commit. (No live copy exists, so erase is safe; if backend fails, DB unchanged and restore state.)
     - Otherwise choose destination tape among rows `id != tape_id AND state IN (active, blank) AND slot IS NOT NULL`, preferring `active` first, then `blank` by lowest id. For each candidate: `ensureLoaded(slot)` and check `backend.remainingBytes() >= required_record_bytes`; if it fits choose it (unload/reload as needed); if not, try next. If a candidate is chosen (target != source): write all planned chunks to target starting at `seq = target.next_seq`, encoding chunks and writing records; record new chunk metadata (target tape id, seq, offset, payload_len, checksum). Payload bytes come from staging scratch via `staging.readAt(scratch_id, scratch_offset, buf)` (zero-fill; copy exact part lengths). On write failure: remove scratch, restore source state, return error (target may hold orphan records; no metadata committed).
     - If no other tape fits: same-tape bridge. Compute header payload len for source (`format.headerRecordLen(barcode.len)`) and verify `capacity_bytes - header_payload_len >= required_record_bytes`; if not -> cleanup scratch, restore state, `error.TapeTooSmall`. Save `start_seq = source.next_seq` (the pre-reclaim value). `ensureLoaded(source)`; `backend.erase()`; encode and write a fresh source header (same uuid/barcode/capacity/created_ns) as the first record; write all planned chunks to source starting at `seq = start_seq` (not 1) so the new chunk rows do not collide with the still-present old `UNIQUE (tape_id, seq)` rows inside the commit transaction; record new chunk metadata with `tape_id = source`. (Live bytes exist only in scratch while the tape is erased/rewritten; scratch is safety copy until commit.)
  6. Commit transaction:
     - Insert each new `chunks` row; get new `chunk_id`s.
     - For each part, `UPDATE extents SET chunk_id = ?, chunk_offset = ? WHERE id = ?`.
     - Delete extents that still reference old source chunks (`DELETE FROM extents WHERE id IN (old dead extent ids)` or by old chunk ids) — the live extents were just updated to new chunk ids; only dead/old extents remain with old chunk ids.
     - Delete old source chunk rows by their collected ids (safe even when target == source and new chunks were just inserted on the same tape).
     - Update target row: `next_seq = target_next_seq_after`, `state = active` (if it was active stay active; if blank set active), `updated_ns = now_ns`. If target != source, update source row: `state = blank`, `next_seq = 1`, `state_before_missing = NULL`, `updated_ns = now_ns`. If same-tape target == source: update source row `state = active`, `next_seq = start_seq + number_of_new_chunks`, `updated_ns = now_ns`.
     - Commit; then remove scratch blob (ignore missing if no live extents). If target != source: now erase source physically: ensure loaded source (unloading target), `backend.erase()`, encode/write fresh source header with same uuid/barcode/capacity/created_ns; unload if desired. (Source row is already blank; if this physical step fails return the error — data is safe on target; Phase 2 hardens retry.)
  7. On any failure before commit: restore source tape row `state = previous_state`, `updated_ns = now_ns`; remove scratch blob; commit/rollback appropriately; return error.
- Live/dead stats after reclaim are derived from remaining chunks/extents/versions; status transitions as above.

- [ ] **Step 1: Write failing tests in `src/tape/engine.zig`**

Use the engine helper; create files through Core without backend, seal via `sealEligible`, mutate namespace via Core (`unlink`) or SQL where needed. To make a tape a reclaim candidate, tests may set `UPDATE tapes SET state = 4 (full) WHERE id = ?` after sealing (sealer has already populated real chunk/extent rows).
```zig
test "reclaimCandidates: threshold, needs_reclaim transition, and ordering" {
    // seal files A,B on T1; delete B; T1 used 80 live 40 dead 40 (50%); policy reclaim_dead_percent 25;
    // set T1 state full; reclaimCandidates -> [T1]; T1 state now needs_reclaim.
    // policy 60% -> reclaimCandidates returns empty and T1 stays full.
}
test "reclaim with another tape rewrites live extents, frees source, returns blank" {
    // T1,T2 initialized; seal A(40) + B(40) on T1; unlink B; set T1 full; free T2 active.
    // reclaimTape(T1): T1 state blank used/live/dead 0, next_seq 1, chunks on T1 deleted, backend T1 erased+header;
    // T2 state active used 40 live 40 dead 0, one chunk with payload A and seq 1, A extents point T2;
    // B version dead has no extents; staging scratch blob removed; recall A -> bytes match.
}
test "same-tape reclaim bridges live data through staging and returns tape active" {
    // one tape T1; seal A,B (one chunk => next_seq 2); delete B; set T1 full; reclaimTape(T1):
    // T1 state active, used == live == len(A), dead 0, new chunk seq == 2 (started at old next_seq; no
    // collision with old rows), T1.next_seq == 3, old chunks gone, scratch blob gone;
    // recall A -> bytes match; B dead, no extents.
}
test "reclaim errors restore state and clean scratch" {
    // reclaimTape on blank tape -> error.TapeNotReclaimable;
    // missing tape (state missing) -> error.TapeMissing; state unchanged; no scratch blob remains.
}
```
- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors for missing reclaim methods.

- [ ] **Step 3: Implement candidates, reclaim, staging bridge**

Use `self.gpa` for in-memory lists and `scratch_id` with staging read/write; allocate per-chunk payload buffers as needed (tests small; default chunk target caps memory; for large chunks read/write in pieces if needed). Use transactions for metadata; keep `old_chunk_ids` and `old_extent_ids` lists in memory. For encoding new chunks, use `format.encodeChunkRecord` and `format.chunkRecordLen`; read scratch slices via `staging.readAt` into zero-filled buffers of part length and copy. Ensure source header encoding uses original uuid/barcode/capacity/created_ns from the row.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/tape/engine.zig
git commit -m "feat: add tape reclaim and live/dead accounting"
```

---

### Task 9: Job executor, Core tape plumbing, and queue integration

**Files:**
- Modify: `src/tape/engine.zig`, `src/core.zig`, `src/test_support.zig`, `src/root.zig` (if re-exports needed)
- Test: `src/core.zig`

**Interfaces:**
- `src/tape/engine.zig`:
```zig
pub fn executeJob(
    self: *TapeEngine,
    idx: *Index,
    staging: *Staging,
    job: jobs.Job,
    now_ns: i64,
) !void;
```
Mapping: `.recall` -> target_id required (`error.InvalidState` if null) -> `recallVersion`; `.seal_pressure` -> `sealEligible(..., .pressure)`; `.seal_idle` -> `sealEligible(..., .idle)`; `.reclaim` -> target_id required -> `reclaimTape`; `.inventory` -> `scanInventory`; `.tape_init` -> target_id required -> `initializeTapeById`. (Batch seal jobs have `target_id = null`.)
- `src/core.zig`:
  - `Core` gains `tape: ?TapeEngine`.
  - `Options` gains `tape_backend: ?TapeBackend = null` and `tape_policy: TapePolicy = .{}`.
  - `Core.open`: after index/staging open, if `options.tape_backend` is non-null: construct `TapeEngine.init(io, gpa, backend, options.tape_policy)`, call `jobs.recoverInterrupted(&index, options.now_ns)`, then `engine.scanInventory(&index, options.now_ns)`; on error close staging/index and fail. With null backend, `tape = null` and behavior unchanged.
  - `Core.close`: unchanged (staging/index); tape engine has no owned handles.
  - New methods:
```zig
pub fn refreshInventory(self: *Core, now_ns: i64) !void; // error.NoTapeBackend if null
pub fn initializeTape(self: *Core, barcode: []const u8, now_ns: i64) !void;
pub fn listTapes(self: *Core, allocator: std.mem.Allocator) ![]TapeInfo;
pub fn freeTapeInfos(allocator: std.mem.Allocator, infos: []TapeInfo) void;
pub fn requestJob(self: *Core, kind: types.JobKind, target_id: ?u64, now_ns: i64) !u64;
pub fn runPendingJobs(self: *Core, now_ns: i64, limit: usize) !usize;
pub fn stagingUsageBytes(self: *Core) !u64;
```
  - `initializeTape`: require backend; call `refreshInventory(now_ns)` first (so inventory is current); find tape id via `tapeIdByBarcode` (`error.TapeNotFound` if absent); enqueue `.tape_init` job target=id; wait until that job completes (running pending jobs one at a time in priority order; if the job execution fails, `runPendingJobs` returns the error after marking the job failed).
  - `requestJob`: require backend; `jobs.enqueue(&self.index, kind, target_id, now_ns)`.
  - `runPendingJobs`: require backend when a job exists / always require backend? If no backend, return `error.NoTapeBackend`; loop up to `limit`: `takeNext`; if none break; execute job; on error `jobs.fail(&self.index, job.id, now_ns, @errorName(err))` and return err; else `jobs.complete` and count++; return count. Define `limit == 0` executes none.
  - `stagingUsageBytes`: `self.staging.usageBytes()`.
  - `refreshInventory`: `self.tape.?.scanInventory(&self.index, now_ns)`.
  - `listTapes`/`freeTapeInfos`: delegate to engine/types `freeTapeInfos`.
- `src/test_support.zig`: add
```zig
pub const TapeEnv = struct {
    tmp: std.testing.TmpDir,
    emulator: *Emulator, // heap-allocated: backend.ctx must stay stable
    core: Core,
    pub fn init(now_ns: i64, slots: []const ?[]const u8, capacity_bytes: u64, policy: TapePolicy) !TapeEnv;
    pub fn deinit(self: *TapeEnv) void;
};
```
`TapeEnv.init`: temp dir; paths `"index.db"`, `"staging"`, `"library"`; `emulator = try alloc.create(Emulator)` then init with `.slots = slots, .tape_capacity_bytes = capacity_bytes`; `core = try Core.open(std.testing.io, alloc, .{ ..., .tape_backend = emulator.backend(), .tape_policy = policy })`; free path slices; cleanup on error. `deinit`: `core.close(); emulator.deinit(); alloc.destroy(emulator); tmp.cleanup();`. Note `Core.open` scans inventory, so barcoded slots become `unformatted` rows.

- [ ] **Step 1: Write failing tests in `src/core.zig`**

```zig
test "core tape plumbing: open scans inventory, initializeTape, listTapes, request/run jobs" {
    // TapeEnv.init(1000, .{null, "T1"}, 10_000, .{});
    // listTapes -> 1 row T1 unformatted slot 2; core.initializeTape("T1", 1100) -> T1 blank, uuid non-null;
    // listTapes fields updated; initializeTape("MISSING") -> error.TapeNotFound.
    // create file, write 3 bytes; requestJob(.seal_pressure, null, 2000) -> id; runPendingJobs(now, 10) == 1;
    // version archived, staging size 0, T1 active used 3; jobs.getState(id) done.
}
test "core tape queue: failure marks job failed and keeps staging; dedup/priority via requestJob" {
    // TapeEnv T1 initialized; file written; emulator.failNextWrites(1);
    // job = requestJob(.seal_pressure, null, now); runPendingJobs -> error.WriteFailed; jobs.getState(job) failed;
    // version staged, staging blob intact; requestJob(.seal_pressure, null, now) -> new id; runPendingJobs -> ok.
    // requestJob(.seal_idle, null, now) twice -> same id (dedup); runPendingJobs(now, 0) == 0.
}
test "core tape no usable tape: uninitialized/foreign tapes not auto-used, seal job fails cleanly" {
    // TapeEnv slots ["U1"]; Core.open makes U1 unformatted (not blank).
    // file written; requestJob(.seal_pressure,null,now); runPendingJobs -> error.NoUsableTape;
    // version staged + blob intact; tape U1 remains unformatted; jobs.getState failed.
    // initializeTape("U1", now); requestJob+run -> seals successfully on U1.
    // (And with a second slot row manually set state=foreign (8) via SQL, sealing never selects it.)
}
```
Also import `jobs` in core.zig tests for `jobs.getState`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors for missing Core tape APIs/engine executeJob/TapeEnv.

- [ ] **Step 3: Implement executor, Core plumbing, and TapeEnv**

Add `tape: ?TapeEngine = null` initializer; ensure existing `Core.open` with default options compiles/tests. In `Core.open`, construct `TapeEngine` only after `Staging.init` succeeds; use `errdefer` cleanup. Implement `waitForJob(job_id, now_ns)` loop: while state is pending/running: `const n = try self.runPendingJobs(now_ns, 1); if (n == 0) break;` then verify state done (error otherwise; failed already returned error from runPendingJobs when it ran). Note a job failure is surfaced by `runPendingJobs` returning the job's error after marking failed; `waitForJob` propagates it.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS (including all Plan 1A tests).

- [ ] **Step 5: Commit**

```bash
git add src/tape/engine.zig src/core.zig src/test_support.zig src/root.zig
git commit -m "feat: integrate tape engine, job execution, and Core plumbing"
```

---

### Task 10: Core archived read/write lifecycle, eviction, and maintenance

**Files:**
- Modify: `src/core.zig`
- Test: `src/core.zig`

**Interfaces:**
- Existing `Core.readFile`, `writeFile`, `truncate` gain archived semantics; new methods:
```zig
pub fn evictCleanRecall(self: *Core, inode_id: u64) !void;
pub fn runMaintenance(self: *Core, now_ns: i64) !void;
```
- **readFile** (keep signature): after `requireFileTarget` and getting version id, query `versions` info (`state`, `staged_copy`). If `state == archived and staged_copy == 0`: require backend (`error.NoTapeBackend` if none); enqueue a `.recall` job for that version id and wait for it to complete (`waitForJob`). Then proceed exactly as Plan 1A (offset>=size -> 0; cap buffer; staging.readAt zero-fills; touchAccessTime; return n). Archived zero-length files with recall still set staged_copy=1 and return 0.
- **writeFile** (keep signature): keep bounds/`TooLarge` check and empty-write return 0. Resolve target; if current version `state == archived`: require backend; ensure recalled copy (if `staged_copy == 0`: enqueue `.recall` job and wait; if `staged_copy == 1` skip), then `new_version = try tape.promoteArchivedForEdit(&self.index, &self.staging, inode_id, now_ns)`; use `new_version` for `staging.writeAt` and `namespace.setFileSize`. (Promotion requires blob move; if recall job failed, return its error; no metadata changed.) If current state `staged`, use current version as before. `dead`/missing -> `InvalidState`/`NotFound` as before.
- **truncate** (keep signature): same promotion path for archived current versions (recall job if staged_copy=0, promote, then `staging.truncate(new_version, size)` and setFileSize). `size > maxInt(i64)` -> TooLarge unchanged.
- **fsyncFile**: unchanged; `staging.sync` on missing blob is success; staged/recalled copies sync, archived-only file is a no-op (metadata commits are synchronous).
- **evictCleanRecall(inode_id)**: resolve current version; if missing/not file behavior as `requireFileTarget`; if version `state == archived and staged_copy == 1`: `staging.remove(version_id)` then transaction `versions.staged_copy = 0`; if `state == staged` or archived with staged_copy 0 -> no-op. Do not evict dirty staged versions. If tape missing, eviction still works (clean copy can be dropped safely).
- **runMaintenance(now_ns)** (require backend; else `error.NoTapeBackend`):
  1. `usage = try self.staging.usageBytes()`. If `usage >= tape.policy.staging_high_watermark_bytes`: `_ = try self.requestJob(.seal_pressure, null, now_ns)`.
  2. If `try tape.hasIdleStaged(&self.index, now_ns)`: `_ = try self.requestJob(.seal_idle, null, now_ns)`.
  3. Drain all pending jobs (`while (try runPendingJobs(now_ns, 64)) > 0` loop; 64 per call).
  4. `candidates = try tape.reclaimCandidates(&self.index, self.gpa, now_ns)` (frees list after); for each tape id: `_ = try self.requestJob(.reclaim, tape_id, now_ns)`; drain again.
  5. Any job failure propagates the error after the job is marked failed; staging/metadata remain consistent per prior tasks. Re-evaluate candidates only once after seals; reclaim jobs run in priority/FIFO order.
- `unlink`/`rename`: existing Core code removes the dead current version's staging blob; namespace now marks all versions dead/staged_copy=0; no change needed. Archived versions' extents/chunks remain and become dead by version state (stats).

- [ ] **Step 1: Write failing tests in `src/core.zig`**

Use `TestEnv` for no-backend tests and `TapeEnv` with initialized tapes for archived lifecycle.
```zig
test "core: read archived file recalls clean copy; evict removes it and reread recalls" {
    // TapeEnv(1000, .{"T1"}, 100_000, .{}); initializeTape("T1", 1000);
    // create "a", write "hello"; requestJob(.seal_pressure,null,2000); runPendingJobs -> 1;
    // staging size 0; readFile -> "hello" (offset 0) and version staged_copy 1; staging size 5;
    // evictCleanRecall(inode): staging size 0, staged_copy 0; readFile again -> "hello", staged_copy 1.
}
test "core: write and truncate of archived file promote to staged version, old live until seal" {
    // TapeEnv with T1; create file "hello"; seal -> v1 archived; staging 0;
    // writeFile(id, 1, "XY", 3000) -> returns 2; getattr current_version_id != v1; read -> "hXYlo";
    // v1 state archived staged_copy 0 (staged copy moved to v2); v2 staged_copy 1 size 5; staging size 5;
    // seal via requestJob+run -> v2 archived, v1 dead, extents v1 remain with dead version, staging 0;
    // readFile -> "hXYlo" (recall v2); evict;
    // truncate(id, 3, 4000) -> promotes v3; read -> "hXY"; seal v3; v2 dead; read -> "hXY".
}
test "core: read archived file with missing tape fails TapeMissing, staging untouched; reinsert works" {
    // Shared tmp paths: open Core with emulator slots ["T1"], init tape, create/write "hello", seal; close Core/emulator.
    // Reopen with emulator slots [null] on same paths/library root: Core.open scans -> T1 missing;
    // readFile -> error.TapeMissing; version staged_copy 0; staging size 0.
    // Close; reopen with emulator slots ["T1"]: scan restores T1 (full/active); readFile -> "hello".
}
test "core: runMaintenance seals idle and pressure files and reclaims dead tapes" {
    // TapeEnv with T1,T2, generous capacity; policy chunk_target 100, low 0, high 10 (bytes), idle_ns 100,
    // reclaim_dead_percent 25; initialize tapes T1,T2.
    // create file "a" 40 bytes mtime 1000; now 2000 -> runMaintenance seals idle a on T1;
    // create file "b" 40 bytes mtime 2000; seal via request/run or maintenance;
    // delete b -> dead; mark T1 full via SQL? (maintenance candidate requires full/needs_reclaim) -> set T1 state full;
    // runMaintenance: reclaims T1 onto T2/blank, T1 blank, a still readable after evict/recall.
    // Watermark pressure: with staging_high_watermark_bytes small (e.g. 5) and low 0,
    // create file "c" 10 bytes, runMaintenance -> seals c even though not idle.
}
test "core: runMaintenance with no usable tape returns NoUsableTape and keeps staging" {
    // TapeEnv slots ["U1"] (unformatted) with policy seal_idle_ns = 0 (or now far past mtime) so a seal job is enqueued;
    // create/write file; runMaintenance -> error.NoUsableTape; version staged, blob intact, U1 still unformatted.
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL on archived read returning zeros/errors and missing methods.

- [ ] **Step 3: Implement Core lifecycle and maintenance**

Factor common helpers in `core.zig`: `ensureRecalled(version_id, now_ns)` (backend check, enqueue recall job, wait), `requireTapeBackend()`, `drainPendingJobs(now_ns)` (loop calling `runPendingJobs(now_ns, 64)` until 0), and a small `getVersionInfo` call to `namespace.getVersionInfo`. In `writeFile`/`truncate`, after bounds checks and empty-write handling, resolve version state; if archived, ensure recalled then promote; ensure errors propagate without partial metadata (staging extra writes invisible as before). In `readFile`, ensure recall before checking offset? For any archived-only version with readable size > 0, recall first; offset>=size after recall returns 0 (for size 0, recall sets flag and returns 0). In `runMaintenance`, use policy from `self.tape.?.policy`.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test` and `zig build test -Doptimize=ReleaseSafe`
Expected: PASS both.

- [ ] **Step 5: Commit**

```bash
git add src/core.zig
git commit -m "feat: add archived file read/write lifecycle and maintenance"
```

---

### Task 11: Format docs, README, end-to-end acceptance test, and final verification

**Files:**
- Create: `docs/format/tape-v1.md`, `docs/format/index-v2.md`
- Modify: `README.md`, `src/core.zig` (integration test)
- Test: `src/core.zig`

**Interfaces:** consumes all Phase 1B APIs; produces docs and one end-to-end integration test.

- [ ] **Step 1: Write the failing end-to-end acceptance test in `src/core.zig`**

```zig
test "core: Phase 1B lifecycle write, seal, recall, edit, delete, reclaim across reopen" {
    // Manual shared tmp paths (index.db/staging/library) with stable heap-allocated emulators.
    // Phase A: Core.open with emulator slots ["T1","T2"], capacity e.g. 100_000, policy idle_ns=100,
    //   high disabled, low 0, reclaim_dead_percent 25, chunk_target 64;
    //   initializeTape T1, T2; create "docs"/"a.txt" write "hello world"; runMaintenance at now+500 -> a archived;
    //   readFile "a.txt" -> exact bytes (recall); evictCleanRecall -> staging gone;
    //   edit writeFile offset 0 "HELLO" -> new staged version; request seal + run -> sealed (a v2 archived, v1 dead);
    //   create "b.txt" write 40 bytes; seal; unlink b.txt -> dead; mark T1 full via SQL;
    //   runMaintenance -> reclaims T1 (source blank on another tape or active same-tape);
    //   close Core/emulator; deinit.
    // Phase B: reopen Core on same index/staging/library with same emulator slots/capacity; Core.open scans;
    //   listTapes shows expected states (at least T1/T2 present, no chunks on erased source, stats consistent);
    //   read "a.txt" (recall if evicted) == "HELLO world"; getattr size 11; b.txt gone; staging clean after evict.
}
```
Adjust exact bytes/offsets in assertions to the actual data written (e.g. "HELLO world" length 11 for "hello world" with first 5 bytes replaced). Ensure the test exercises a real reclaim path; if the planned fixture cannot mark T1 full through normal sealing in reasonable space, the test may use the same SQL state transition used in Task 10 tests after real seal data exists (documented in report). Keep it deterministic.

- [ ] **Step 2: Run test to verify it fails only if a lifecycle bug exists**

Run: `zig build test`
Expected: PASS if Tasks 1–10 are correct; if it fails, fix the owning component (do not adjust the test).

- [ ] **Step 3: Write documentation and update README**

`docs/format/tape-v1.md`: exact header/chunk layouts with byte offsets, magic strings, endianness, SHA-256 checksum coverage, barcode limits, record length formulas (`headerRecordLen`, `chunkRecordLen`), chunk `seq` semantics (starts at 1 per tape; header not counted), backend offsets (record-start, opaque to format), tape states and allowed transitions (including missing/state_before_missing and explicit init), backend capacity accounting (payload bytes), chunk packing/hole skipping behavior, recall checksum verification, live/dead derivation, reclaim steps/target selection/same-tape bridge, job kinds/priorities/dedup/recovery, and emulator file layout (`slot-<n>.tape`, `[u32 LE len][record]...` framing, capacity model).

`docs/format/index-v2.md`: schema v2 tables (`tapes`, `chunks`, `extents`, `jobs`) with DDL/column meanings, `versions.staged_copy` semantics, state/job enums, migration v1→v2 behavior, FK/delete behavior on reclaim/unlink, and note that `docs/format/index-v1.md` documents schema v1 history. Update `README.md`: tick a new "Phase 1B: tape engine" progress item and keep 1C–1E unchecked; update the Status line to note Phase 1A complete / Phase 1B tape engine; update docs row to link `index-v2.md` and `tape-v1.md`; keep the existing CI note. Do not change unrelated sections.

- [ ] **Step 4: Final verification**

Run:
```bash
zig fmt --check build.zig src
zig build test
zig build test -Doptimize=ReleaseSafe
```
Expected: all exit 0; all tests pass.

- [ ] **Step 5: Commit**

```bash
git add docs/format/tape-v1.md docs/format/index-v2.md README.md src/core.zig
git commit -m "docs: document tape format and add Phase 1B lifecycle test"
```

---

## Self-Review Notes

- Spec coverage for Plan 1B: tape format §8 (Task 2), emulated library/inventory/tape states/init §8 (Tasks 1, 5), persistent job queue §7/§8 (Tasks 4, 9), sealer/packing/active tape rotation §7 (Task 6), recall/clean-copy/edit promotion §7 (Tasks 7, 10), live/dead accounting/reclaim/same-tape bridge §7 (Task 8), schema v2 index §9 (Task 3), Core integration and maintenance §7 (Tasks 9, 10), docs/acceptance (Task 11). FUSE, real SCSI, daemon/shares/installer remain Plans 1C–1E.
- Type/signature consistency: `TapeBackend`, `Emulator`, `TapeEngine`, `TapeInfo`, `TapePolicy`, `Job`/jobs functions, `Core` options/methods, `Staging` additions, `namespace.getVersionInfo/setStagedCopy` are used with identical names and types across tasks.
- Review Focus tests exist: multi-tape rotation/recall (Tasks 6, 7, 10), missing/unformatted/foreign (Tasks 5, 7, 9, 10), clean recall/edit promotion (Tasks 7, 10), sparse/packing/corruption (Tasks 2, 6, 7), reclaim/failure ordering (Tasks 6, 8, 9, 10).
