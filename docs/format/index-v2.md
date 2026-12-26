# Index schema v2

`lto_charm` stores its POSIX namespace, inode metadata, file-version state, and Phase 1B tape metadata/job queue in a single SQLite database (the *index*). This document describes schema version 2 as created by `src/index.zig`.

Schema version is tracked in `PRAGMA user_version`: a fresh index ends at `user_version = 2` (migrated through v1 and v2 in one transaction). Opening an index whose `user_version` is greater than `2` fails with `error.SchemaTooNew` without modifying it.

`docs/format/index-v1.md` documents schema version 1 and is retained as history. Schema v2 preserves all v1 tables and data; see [Migration v1 → v2](#migration-v1--v2) for the exact changes.

## SQLite settings

Every connection is opened with:

- `PRAGMA busy_timeout = 5000`
- `PRAGMA foreign_keys = ON`
- `PRAGMA journal_mode = WAL`
- `PRAGMA synchronous = FULL`

All tables use SQLite `STRICT` mode. WAL mode creates `-wal` and `-shm` sidecar files next to the index file while open.

## Tables

Schema v2 has eight tables: the four v1 tables (`meta`, `inodes`, `dirents`, `versions`) plus `tapes`, `chunks`, `extents`, and `jobs`.

### `meta` (unchanged from v1)

```sql
CREATE TABLE meta (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
) STRICT;
```

A key/value table reserved for index-level metadata. No rows are required; the schema version lives in `PRAGMA user_version`.

### `inodes` (unchanged from v1)

```sql
CREATE TABLE inodes (
    id INTEGER PRIMARY KEY,
    generation INTEGER NOT NULL DEFAULT 1,
    kind INTEGER NOT NULL CHECK (kind IN (1, 2, 3)),
    mode INTEGER NOT NULL CHECK (mode >= 0 AND mode <= 4095),
    uid INTEGER NOT NULL,
    gid INTEGER NOT NULL,
    nlink INTEGER NOT NULL CHECK (nlink >= 0),
    size INTEGER NOT NULL CHECK (size >= 0),
    atime_ns INTEGER NOT NULL,
    mtime_ns INTEGER NOT NULL,
    ctime_ns INTEGER NOT NULL,
    symlink_target BLOB,
    current_version_id INTEGER
) STRICT;
```

| Column | Meaning |
|---|---|
| `id` | Inode number (rowid alias). Root directory is always inode `1`. |
| `generation` | Inode generation counter, default `1` (reserved; not incremented in Phase 1). |
| `kind` | `1` = file, `2` = dir, `3` = symlink. |
| `mode` | Permission bits only, `0..0o7777`. |
| `uid` / `gid` | Numeric owner/group ids. |
| `nlink` | Link count (files = directory entries; dirs start at 2 plus subdirs). |
| `size` | Logical size in bytes (file: current size; dir: 0; symlink: target length). |
| `atime_ns`, `mtime_ns`, `ctime_ns` | Unix epoch nanosecond timestamps. |
| `symlink_target` | Symlink target bytes, `NULL` otherwise. |
| `current_version_id` | Application-enforced pointer to the current `versions` row for regular files; `NULL` otherwise. No SQLite FK is declared. |

The root row (id 1) is seeded only when a fresh database is created (`version 0`): kind dir, mode `0o755`, uid/gid 0, nlink 2, size 0, all timestamps = `open.now_ns`, no symlink target/version. Reopening preserves its timestamps.

### `dirents` (unchanged from v1)

```sql
CREATE TABLE dirents (
    parent_id INTEGER NOT NULL REFERENCES inodes(id) ON DELETE CASCADE,
    name BLOB NOT NULL,
    child_id INTEGER NOT NULL REFERENCES inodes(id) ON DELETE CASCADE,
    PRIMARY KEY (parent_id, name)
) STRICT, WITHOUT ROWID;

CREATE INDEX dirents_child ON dirents(child_id);
```

| Column | Meaning |
|---|---|
| `parent_id` | Containing directory inode. |
| `name` | Entry name as raw bytes, 1–255 bytes, no `/` or NUL, never `.` or `..`. |
| `child_id` | Target inode. |

`(parent_id, name)` is unique; `.` and `..` are synthesized and not stored. `dirents_child` supports reverse lookup.

### `versions` (v2)

Schema v1 created `versions` without `staged_copy`; the v2 migration appends the column:

```sql
ALTER TABLE versions ADD COLUMN staged_copy INTEGER NOT NULL DEFAULT 0 CHECK (staged_copy IN (0, 1));
```

The resulting logical layout is:

```sql
CREATE TABLE versions (
    id INTEGER PRIMARY KEY,
    inode_id INTEGER REFERENCES inodes(id) ON DELETE SET NULL,
    state INTEGER NOT NULL CHECK (state IN (1, 2, 3)),
    size INTEGER NOT NULL CHECK (size >= 0),
    created_ns INTEGER NOT NULL,
    staged_copy INTEGER NOT NULL DEFAULT 0 CHECK (staged_copy IN (0, 1))
) STRICT;

CREATE INDEX versions_inode ON versions(inode_id);
```

| Column | Meaning |
|---|---|
| `id` | Version id (rowid alias); also the decimal filename of its staging blob. |
| `inode_id` | Owning inode, or `NULL` after inode deletion (`ON DELETE SET NULL`). |
| `state` | `1` = staged, `2` = archived, `3` = dead. |
| `size` | Version size in bytes; kept in sync with inode size while current. |
| `created_ns` | Creation time, Unix epoch nanoseconds. |
| `staged_copy` | `1` iff a staging blob is present/authoritative for this version; `0` otherwise. |

#### Version states

| Value | State | Meaning |
|---:|---|---|
| 1 | `staged` | Data lives only in staging; current editable version. |
| 2 | `archived` | Data is sealed to tape (chunks/extents); may also have a clean recall copy in staging. |
| 3 | `dead` | Superseded or unlinked version. The row is **retained** as a tombstone for tape-space accounting; `inode_id` becomes `NULL` when the inode is deleted. |

#### `staged_copy` semantics

- A staged version (`state = 1`) always has `staged_copy = 1`; `createFile` inserts it that way, and the v2 migration sets existing `state = 1` rows to `1`.
- Sealing a version sets `state = 2, staged_copy = 0` and deletes its staging blob after commit.
- Recall of an archived version writes a clean staging blob and sets `staged_copy = 1` (leaving `state = 2`). This happens even for a zero-extent/zero-length archived version, where no blob file is created.
- `evictCleanRecall` deletes the blob (missing blob is a no-op) and sets `staged_copy = 0`.
- Editing (`writeFile`/`truncate`) an archived version first ensures a recall, then promotes it to a **new** staged version: the blob is renamed from the old version id to the new id, the new version is `state = 1, staged_copy = 1`, the old archived version becomes `staged_copy = 0` and remains `state = 2` (live) until the new version seals. Sealing the new version marks all other non-dead versions of that inode `state = 3, staged_copy = 0`.
- Unlink/rename-overwrite and dead transitions clear `staged_copy = 0`.
- The SQL check only restricts values to `0`/`1`; consistency with `state` and with the actual staging directory is maintained by application code.

### `tapes` (v2)

```sql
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
```

| Column | Meaning |
|---|---|
| `id` | Tape id (rowid alias). |
| `barcode` | Cartridge barcode; unique primary identity. |
| `tape_uuid` | 16-byte tape UUID written in the tape header, or `NULL` before initialisation. `UNIQUE` allows multiple `NULL`s. `listTapes` treats a non-16-byte blob as no UUID. No `CHECK` enforces length. |
| `state` | Tape state enum (see below). |
| `capacity_bytes` | Capacity reported by the backend at initialisation (stored record bytes, see tape-v1.md). Default 0 before initialisation. |
| `slot` | Last observed library slot (`1..N`) for non-missing tapes; `NULL` when the tape is marked `missing` or has no known slot. Present cartridges update `slot` on inventory scan. `unformatted`, `foreign`, and `bad` tapes are never marked missing, so they retain their last observed slot (if any) when absent. |
| `next_seq` | Next chunk sequence number to assign on this tape, `>= 1`. |
| `state_before_missing` | Prior state saved when a known tape disappears from inventory; `NULL` otherwise. No check constraint/FK on the value. |
| `created_ns` | Tape row creation/initialisation time (updated on explicit re-init; preserved by reclaim). |
| `updated_ns` | Last state/inventory/sequence update time. |

Tape state values (`TapeState`):

| Value | State |
|---:|---|
| 1 | `unformatted` |
| 2 | `blank` |
| 3 | `active` |
| 4 | `full` |
| 5 | `needs_reclaim` |
| 6 | `reclaiming` |
| 7 | `missing` |
| 8 | `foreign` |
| 9 | `bad` |

### `chunks` (v2)

```sql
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
```

| Column | Meaning |
|---|---|
| `id` | Chunk id (rowid alias). |
| `tape_id` | Owning tape; FK to `tapes(id)` with default `NO ACTION` (no cascade). |
| `seq` | Chunk sequence number on that tape, `>= 1` (see tape-v1.md). |
| `tape_offset` | Backend record-start offset returned by `writeRecord`, opaque to format/engine. Not constrained to be unique at the SQL level. |
| `payload_len` | Chunk payload length in bytes, strictly `> 0`; zero-length/all-zero files produce no chunks. Counts toward tape `used_bytes`. |
| `checksum` | 32-byte SHA-256 of the chunk payload (`payloadHash`). No SQL length `CHECK`; recall/reclaim require exactly 32 bytes or fail `ChecksumMismatch`. |
| `created_ns` | Chunk insertion time (seal or reclaim commit time). |

Constraints: `UNIQUE (tape_id, seq)` is the only uniqueness constraint beyond the primary key. There is **no** unique constraint on `(tape_id, tape_offset)` or any offset column; tape offsets are opaque backend coordinates and referential integrity between chunk metadata and records is verified when reading (record checksum, `seq`, `payload_len`, and payload hash are all checked).

### `extents` (v2)

```sql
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
```

| Column | Meaning |
|---|---|
| `id` | Extent id (rowid alias). |
| `version_id` | Owning version; FK to `versions(id)` `ON DELETE CASCADE`. |
| `logical_offset` | Byte offset in the file/version where this piece starts. Gaps correspond to sparse holes and are not stored. |
| `length` | Number of payload bytes contributed, `> 0`. |
| `chunk_id` | Chunk containing the bytes; FK to `chunks(id)` with default `NO ACTION` (no cascade). |
| `chunk_offset` | Offset inside that chunk's payload, `>= 0`. |

`(version_id, logical_offset)` is unique. Indexes support lookup by chunk (reclaim/live accounting) and by version (recall). Splitting a live extent across planned chunks during reclaim updates the original extent row to the first piece and inserts rows for subsequent pieces at their logical offsets.

### `jobs` (v2)

```sql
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

| Column | Meaning |
|---|---|
| `id` | Job id (rowid alias); also the FIFO tie-breaker within a priority. |
| `kind` | Job kind enum (see below). |
| `priority` | Numeric priority set at enqueue (`lower runs first`). Not constrained to match `kind`, but fixed by `priorityFor(kind)`: recall 10, seal_pressure 20, seal_idle 30, reclaim 40, inventory 50, tape_init 50. |
| `state` | `1` = pending, `2` = running, `3` = done, `4` = failed. |
| `target_id` | Kind-specific target with no FK: version id for recall, tape id for reclaim/tape_init, `NULL` for seal jobs, opaque/any for inventory. |
| `attempts` | Incremented each time `takeNext` moves the job to `running`; default 0, preserved across recovery. |
| `last_error` | `NULL` unless failed; set to the Zig error name by `jobs.fail` and cleared by `jobs.complete`. |
| `created_ns` | Enqueue time. |
| `updated_ns` | Last state transition time. |

Job kind values (`JobKind`):

| Value | Kind |
|---:|---|
| 1 | `recall` |
| 2 | `seal_pressure` |
| 3 | `seal_idle` |
| 4 | `reclaim` |
| 5 | `inventory` |
| 6 | `tape_init` |

Index `jobs_state_priority(state, priority, id)` supports taking the next pending job ordered by priority then id, and counting pending work.

## Foreign keys and delete behavior

`foreign_keys = ON` is set on every connection:

- `dirents.parent_id`, `dirents.child_id` → `inodes(id)` `ON DELETE CASCADE`: deleting an inode removes its directory entries.
- `versions.inode_id` → `inodes(id)` `ON DELETE SET NULL`: deleting an inode detaches version rows instead of deleting them; dead versions remain as tombstones with `inode_id = NULL`.
- `extents.version_id` → `versions(id)` `ON DELETE CASCADE`: deleting a version row would remove its extents, but Phase 1 lifecycle never deletes `versions` rows (dead rows are retained).
- `chunks.tape_id` → `tapes(id)` and `extents.chunk_id` → `chunks(id)` have **no** `ON DELETE` clause (effectively `NO ACTION`). Because of this, tape-erasing operations explicitly delete in dependency order:
  - **Explicit tape initialisation** deletes `extents` whose `chunk_id` belongs to the tape's chunks, then deletes those `chunks`, then resets the `tapes` row.
  - **Reclaim** deletes extents referencing old source chunks (after rewriting live extents to new chunks) and then deletes the old source chunks, updating/inserting new chunk rows and extent mappings in the same transaction.
  - **Unlink/rename overwrite** marks versions `state = 3 (dead)`, clears `staged_copy`, keeps the version and its extents until reclaim removes dead-space chunks; the staging blob is removed after the index transaction commits.
- `inodes.current_version_id` is not a foreign key; application code maintains it atomically with version changes.
- `jobs.target_id` is not a foreign key; it is not cascaded or validated by SQLite.

There is no SQL `DELETE` cascade from `tapes` to `chunks`; tape rows are currently never deleted by application code (re-initialisation and reclaim update them in place).

## Derived tape statistics

Tape usage is derived from `chunks` and `extents` by queries in `TapeEngine.listTapes` and `reclaimCandidates`:

- `used_bytes` = `SUM(chunks.payload_len)` for the tape (0 if no chunks).
- `live_bytes` = `SUM(extents.length)` over extents joined to `versions` where `versions.state != 3`, restricted to chunks belonging to the tape (0 if none).
- `dead_bytes = used_bytes - live_bytes`.
- Reclaim threshold: a tape in `full` (4) or `needs_reclaim` (5) with `used_bytes > 0` qualifies when `dead_bytes * 100 >= used_bytes * reclaim_dead_percent`.

These counters are never stored. `TapeInfo` also reports `barcode`, `tape_uuid`, `state`, `capacity_bytes`, `slot`, `next_seq`, `state_before_missing`, `created_ns`, and `updated_ns`.

## Migration v1 → v2

`Index.open` reads `PRAGMA user_version`:

- `version > 2` → `error.SchemaTooNew`.
- `version == 2` → no migration; database is used as-is.
- `version < 2` → one transaction (`BEGIN IMMEDIATE` / `COMMIT`, rolled back on error):
  1. If `version == 0` (fresh database), execute the v1 schema SQL (`meta`, `inodes`, `dirents`, `versions`, `dirents_child`, `versions_inode`) and seed root inode `1` with `now_ns`.
  2. Execute the v2 migration SQL:
     - `ALTER TABLE versions ADD COLUMN staged_copy INTEGER NOT NULL DEFAULT 0 CHECK (staged_copy IN (0, 1));`
     - `UPDATE versions SET staged_copy = 1 WHERE state = 1;`
     - Create `tapes`, `chunks`, `extents` (+ `extents_chunk`, `extents_version`), `jobs` (+ `jobs_state_priority`).
  3. `PRAGMA user_version = 2`.
  4. Commit.

For an existing v1 database (`user_version = 1`), the v1 schema and all rows, timestamps, dirents, and root inode are preserved. Existing staged versions (`state = 1`) get `staged_copy = 1`; existing archived (`state = 2`) and dead (`state = 3`) versions default to `staged_copy = 0`. No v1 data is rewritten or dropped. After migration the database has the same v2 layout as a fresh index.

## Staging blobs (unchanged file convention)

Staged/recall data lives outside SQLite under the staging root:

- Version `id` blob path is `<staging_root>/<id>` (decimal, no extension).
- Blobs are created lazily on first non-empty write or non-zero truncate; empty versions have no blob.
- Writes are positional; sparse holes read as zeroes; reads past EOF return zero bytes.
- Recall scratch for reclaim uses `<staging_root>/<(1 << 63) + tape_id>` (`SCRATCH_ID_BASE + tape_id`), which is never a real version id; it is removed on success or failure.
- Blob files are not uniformly removed after commit; the actual orderings are:
  - **Seal:** the index transaction commits, then the sealed versions' blobs and any obsolete staged-copy blobs are deleted.
  - **Unlink / rename-overwrite:** the namespace transaction commits, then `Core` deletes the dead version's staging blob.
  - **Recall:** extents are written into the staging blob first; the transaction setting `staged_copy = 1` runs afterward. On an error before that transaction, the partially written blob is removed and `staged_copy` stays `0`.
  - **Evict clean recall:** `Core.evictCleanRecall` deletes the blob **first**, then begins a transaction and clears `staged_copy = 0`. (If the blob removal fails, the transaction is not started and `staged_copy` remains `1`.)
  - **Edit promotion:** `promoteArchivedForEdit` renames the old archived blob to the new staged version id **before** committing the version switch; an `errdefer` attempts to rename it back if a later step fails before commit.
  - **Reclaim scratch:** the scratch blob is removed after the index commit on success, or by the error path before commit on failure.
