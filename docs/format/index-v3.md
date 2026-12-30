# Index schema v3

`lto_charm` stores its POSIX namespace, inode metadata, file-version state,
tape metadata/job queue, and FUSE handle state in a single SQLite database
(the *index*). This document describes schema version 3 as created by
`src/index.zig`. It builds on [schema version 2](index-v2.md), which remains
the reference for all prior tables (`meta`, `inodes`, `dirents`, `versions`,
`tapes`, `chunks`, `extents`, `jobs`), their columns, and the SQLite pragmas.
Schema v3 preserves all v2 tables, indexes, and data; the only additions are
`inode_seq` and `open_handles`.

Schema version is tracked in `PRAGMA user_version`: a fresh index is migrated
through v1, v2, and v3 in one transaction and ends at `user_version = 3`.
Opening an index whose `user_version` is greater than `3` fails with
`error.SchemaTooNew` without modifying it. `docs/format/index-v1.md` and
`docs/format/index-v2.md` are retained as history.

## SQLite settings

Unchanged from v2 (see [index-v2.md](index-v2.md#sqlite-settings)): every
connection uses `busy_timeout = 5000`, `foreign_keys = ON`,
`journal_mode = WAL`, and `synchronous = FULL`, and all application tables use
`STRICT` mode. `AUTOINCREMENT` on the two v3 tables additionally creates
SQLite's internal `sqlite_sequence` table (not `STRICT`), which tracks the
high-water mark for each `AUTOINCREMENT` table.

## Tables

Schema v3 has **ten** user tables: the eight v2 tables (`meta`, `inodes`,
`dirents`, `versions`, `tapes`, `chunks`, `extents`, `jobs`) plus `inode_seq`
and `open_handles`. The tables and indexes from v1/v2 are unchanged; see
[index-v2.md](index-v2.md#tables) for their definitions. Schema v3 adds **one**
index, `open_handles_inode`, for **six** explicit indexes total
(`dirents_child`, `versions_inode`, `extents_chunk`, `extents_version`,
`jobs_state_priority`, `open_handles_inode`).

### `inode_seq` (v3)

```sql
CREATE TABLE inode_seq (
    id INTEGER PRIMARY KEY AUTOINCREMENT
) STRICT;
```

| Column | Meaning |
|---|---|
| `id` | Monotonic inode id source (rowid alias, never reused by SQLite). |

`inode_seq` is a pure allocator table paired with
`namespace.allocInodeId`: allocating an inode runs
`INSERT INTO inode_seq DEFAULT VALUES` and uses `lastInsertRowid()` as the new
inode id. One row is appended per allocated inode id (rows are never deleted),
so the table grows by one row per created inode. Because the primary key is
`AUTOINCREMENT`, SQLite maintains `sqlite_sequence` and will never hand out an
id that has been used before, even if the inode with that id was subsequently
deleted. This makes inode ids — and therefore FUSE node IDs — monotonically
increasing and non-reusable, so a stale kernel nodeid/generation pair cannot
alias a newly created file. (The `inodes.generation` column remains at its
default `1`; node identity reuse is prevented by the monotonic allocator
rather than by incrementing generations.)

The table is seeded at migration time from the highest existing inode id:

```sql
INSERT INTO inode_seq (id) SELECT MAX(id) FROM inodes;
```

On a fresh database the v1 root inode (`inodes.id = 1`) is inserted before
the v3 migration runs, so the seed row has `id = 1`, and the first allocated
inode gets id `2`. On a migrated v1/v2 database with existing inodes, the
seed row is `MAX(inodes.id)`, so future ids start at `MAX(id) + 1` and do not
collide with existing inodes. SQLite's `AUTOINCREMENT` bookkeeping is updated
to at least the seeded id by the explicit insert.

### `open_handles` (v3)

```sql
CREATE TABLE open_handles (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    inode_id INTEGER NOT NULL REFERENCES inodes(id) ON DELETE CASCADE,
    flags INTEGER NOT NULL
) STRICT;

CREATE INDEX open_handles_inode ON open_handles(inode_id);
```

| Column | Meaning |
|---|---|
| `id` | Open-handle id (rowid alias, `AUTOINCREMENT`), returned to the kernel as the FUSE file handle (`fh`). |
| `inode_id` | Opened inode; FK to `inodes(id)` with `ON DELETE CASCADE`. `Core.openHandle` validates that the inode exists and is a regular file before inserting. |
| `flags` | Raw Linux open flags from the FUSE `OPEN`/`CREATE` request (e.g. `O_APPEND`, `O_TRUNC`, `O_EXCL`), stored as an integer. No SQL `CHECK`; the FUSE server interprets the bits. |

`open_handles` records currently open regular-file handles. Rows are
**transient runtime state**, not durable metadata:

- Handles from a previous process cannot outlive it; every `Core.open` runs
  `DELETE FROM open_handles` after opening/migrating the index, so stale rows
  are cleared at startup. The open-handle id counter is not reset by that
  delete (`AUTOINCREMENT` keeps increasing). After clearing stale rows,
  `Core.open` reconciles restart state in one idempotent pass: zero-link
  regular-file inodes left by unlink/rename-while-open are finalized (all
  versions marked dead, inode deleted, staging blobs removed); archived
  versions with `staged_copy = 1` have their disposable clean recall copies
  evicted and the flag cleared; linked staged (dirty) versions and staging
  scratch blobs are preserved. Repeated reopens are no-ops for reconciled
  state.
- `Core.openHandle` inserts `(inode_id, flags)` and returns the new row id as
  the handle id; `Core.getHandle` selects `id, inode_id, flags`;
  `Core.closeHandle` deletes the row in a transaction and then performs
  last-close cleanup (finalizing an unlinked inode, or evicting a clean recall
  copy).
- `namespace.hasOpenHandles(inode_id)` queries the index
  (`SELECT 1 FROM open_handles WHERE inode_id = ?1 LIMIT 1`) to decide whether
  `unlink`/`rename` must defer deleting an inode with `nlink` dropping to 0;
  such an inode stays with `nlink = 0` until the last handle closes.
- `TapeEngine.querySealCandidates` excludes any inode with a row in
  `open_handles` (`NOT EXISTS (SELECT 1 FROM open_handles oh WHERE
  oh.inode_id = i.id)`), so open staged files are not sealed until closed.
- The `open_handles_inode` index supports the per-inode count
  (`SELECT COUNT(*) FROM open_handles WHERE inode_id = ?1`) in `closeHandle`
  and the `hasOpenHandles`/sealer exclusion checks.

The foreign key is declared `ON DELETE CASCADE`, so deleting an inode row
removes its handle rows. Normal unlink/rename-while-open keeps the inode row
with `nlink = 0` until the final handle closes, at which point the last
handle row is already deleted by `closeHandle` before `finalizeUnlinkedInode`
deletes the inode.

## Foreign keys and delete behavior

Schema v3 adds one foreign key on top of the v2 rules (see
[index-v2.md](index-v2.md#foreign-keys-and-delete-behavior)):

- `open_handles.inode_id` → `inodes(id)` `ON DELETE CASCADE`: deleting an
  inode cascades to its handle rows. In normal operation open handles defer
  inode deletion, so this cascade is a safety net; `inode_seq` has no foreign
  keys. `Core.open`'s blanket `DELETE FROM open_handles` clears stale rows
  independently.

All prior v2 foreign keys (`dirents`, `versions`, `extents`, `chunks`) are
unchanged.

## Migration v2 → v3

`Index.open` reads `PRAGMA user_version`:

- `version > 3` → `error.SchemaTooNew`.
- `version == 3` → no migration; database is used as-is.
- `version < 3` → one transaction (`BEGIN IMMEDIATE` / `COMMIT`, rolled back
  on error):
  1. If `version == 0` (fresh database), execute the v1 schema SQL and seed
     root inode `1` with `now_ns`.
  2. If `version <= 1`, execute the v2 migration SQL (add `staged_copy`, seed
     it for staged rows, create `tapes`, `chunks`, `extents`, `jobs` and their
     indexes).
  3. If `version <= 2`, execute the v3 migration SQL:
     ```sql
     CREATE TABLE inode_seq (
         id INTEGER PRIMARY KEY AUTOINCREMENT
     ) STRICT;
     INSERT INTO inode_seq (id) SELECT MAX(id) FROM inodes;

     CREATE TABLE open_handles (
         id INTEGER PRIMARY KEY AUTOINCREMENT,
         inode_id INTEGER NOT NULL REFERENCES inodes(id) ON DELETE CASCADE,
         flags INTEGER NOT NULL
     ) STRICT;
     CREATE INDEX open_handles_inode ON open_handles(inode_id);
     ```
  4. `PRAGMA user_version = 3`.
  5. Commit.

Migrating an existing v2 database preserves every table, row, index,
timestamp, and root inode. The migration creates `inode_seq` seeded with the
current `MAX(inodes.id)` and an empty `open_handles` table. Migrating a v1
database or creating a fresh database runs the v2 migration as well, then v3,
ending with the same v3 layout. In all cases the schema ends at
`user_version = 3` with ten STRICT user tables and six explicit user indexes.
