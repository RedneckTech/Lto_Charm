# Index schema v1

`lto_charm` stores its POSIX namespace, inode metadata, and file-version state in a single SQLite database (the *index*). This document describes schema version 1 as created by `src/index.zig`.

The current schema version is tracked in `PRAGMA user_version` and is `1` for a fresh index. Opening an index whose `user_version` is greater than the binary's supported version fails with `error.SchemaTooNew` instead of modifying it.

## SQLite settings

Every connection is opened with:

- `PRAGMA busy_timeout = 5000`
- `PRAGMA foreign_keys = ON`
- `PRAGMA journal_mode = WAL`
- `PRAGMA synchronous = FULL`

The database uses SQLite's `STRICT` table mode, so column types are enforced. WAL mode creates `-wal` and `-shm` sidecar files next to the index file while it is open.

## Tables

Schema v1 has four tables: `meta`, `inodes`, `dirents`, and `versions`.

### `meta`

```sql
CREATE TABLE meta (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
) STRICT;
```

A key/value table reserved for index-level metadata. Schema version 1 does not require any rows here; the schema version itself lives in `PRAGMA user_version`.

### `inodes`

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
| `id` | Inode number (SQLite rowid alias). The root directory is always inode `1`. |
| `generation` | Inode generation counter, default `1`. Reserved for inode reuse/generation tracking; Phase 1A does not increment it. |
| `kind` | Object kind: `1` = file, `2` = dir, `3` = symlink. |
| `mode` | Permission bits only, `0..0o7777` (includes setuid/setgid/sticky). The file type is **not** encoded here; it lives in `kind`. |
| `uid` / `gid` | Numeric owner and group IDs. |
| `nlink` | Link count. Regular files count directory entries; directories start at `2` (plus one per subdirectory). |
| `size` | Logical size in bytes. Regular file: current file size. Directory: `0`. Symlink: length of `symlink_target`. |
| `atime_ns` | Last access time, Unix epoch nanoseconds. |
| `mtime_ns` | Last data modification time, Unix epoch nanoseconds. |
| `ctime_ns` | Last metadata change time, Unix epoch nanoseconds. |
| `symlink_target` | Target path bytes for symlinks; `NULL` for files and directories. |
| `current_version_id` | Application-enforced pointer to the current row in `versions` for a regular file; `NULL` for directories, symlinks, and unlinked inodes. |

Notes:

- `mode` stores permissions only (for example `0o755`, `0o644`, `0o6755`); callers must combine `kind` with `mode` to produce a POSIX `st_mode`.
- The root directory is seeded as inode `1` when a fresh database is migrated: `kind = 2` (dir), `mode = 0o755`, `uid = gid = 0`, `nlink = 2`, `size = 0`, all timestamps set to the open time, `symlink_target = NULL`, and `current_version_id = NULL`.
- The root has no `dirents` row pointing to it (it has no parent name). `.` resolves to the directory itself and `..` resolves to the root's parent as the root itself in the namespace layer.
- `current_version_id` has no foreign-key constraint; the namespace layer enforces that, for regular files, it names an existing `versions` row whose `inode_id` matches.

### `dirents`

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
| `parent_id` | Directory inode that contains the entry. |
| `name` | Entry name as raw bytes in a `BLOB` column (binary collation, arbitrary non-NUL bytes preserved). Names are 1–255 bytes, cannot contain `/` or NUL, and are never `.` or `..`. |
| `child_id` | Inode the name refers to. |

`(parent_id, name)` is the primary key, so names are unique within a directory. Directory entries for `.` and `..` are synthesized by the namespace layer and are not stored. The index on `child_id` supports reverse lookups (hard-link resolution and `..`).

### `versions`

```sql
CREATE TABLE versions (
    id INTEGER PRIMARY KEY,
    inode_id INTEGER REFERENCES inodes(id) ON DELETE SET NULL,
    state INTEGER NOT NULL CHECK (state IN (1, 2, 3)),
    size INTEGER NOT NULL CHECK (size >= 0),
    created_ns INTEGER NOT NULL
) STRICT;

CREATE INDEX versions_inode ON versions(inode_id);
```

| Column | Meaning |
|---|---|
| `id` | Version ID (rowid alias). Also the decimal filename of the version's staging blob. |
| `inode_id` | Owning inode, or `NULL` once the inode has been deleted (see below). |
| `state` | Version lifecycle state: `1` = staged, `2` = archived, `3` = dead. |
| `size` | Version size in bytes. Kept in sync with the file inode's `size` while the version is current. |
| `created_ns` | Creation time, Unix epoch nanoseconds. |

Version states:

- `1` (`staged`) — data lives only in the staging area.
- `2` (`archived`) — reserved for versions sealed to tape (Plan 1B); not yet produced in Phase 1A.
- `3` (`dead`) — the version is no longer referenced by any directory entry. The row is **retained**, not deleted. When the owning inode is removed, the foreign key sets `inode_id` to `NULL`; the tombstone row keeps enough information (`id`, `size`, timestamps) for Plan 1B's tape-space reclaim accounting.

## Foreign-key semantics

`foreign_keys=ON` is set on every connection, so:

- `dirents.parent_id` and `dirents.child_id` reference `inodes(id)` with `ON DELETE CASCADE`. Deleting an inode automatically removes its directory entries.
- `versions.inode_id` references `inodes(id)` with `ON DELETE SET NULL`. Deleting an inode detaches its version rows rather than deleting them; dead versions remain as rows with `inode_id = NULL`.
- `inodes.current_version_id` is not a SQLite foreign key; it is maintained by application code in the same transaction as the corresponding `versions` changes.

## Staging blobs

File data that has not been sealed to tape is stored outside SQLite, under the staging root (a directory on the ZFS pool):

- The blob for version `id` lives at `<staging_root>/<version_id>`, where `<version_id>` is the decimal ID with no extension (for example `<staging_root>/42`).
- Blobs are created lazily on the first non-empty write (or non-zero truncate). Empty/zero-length files have no blob file at all.
- Writes are positional; sparse regions are represented as zero-filled holes in the blob, and reads past EOF return zero bytes without error.
- Deleting a file's last link or overwriting a file via `rename` marks its version `dead` in the index transaction; the corresponding staging blob is removed after the transaction commits.

## Recovery and transactions

- Namespace mutations, inode metadata changes, version updates, and the initial migration/root seed run inside SQLite transactions with `BEGIN IMMEDIATE` / `COMMIT`, rolling back on error.
- WAL plus `synchronous=FULL` ensures committed index transactions survive a crash/restart; reopening an existing database reuses the persisted schema and root inode without resetting timestamps.
- Staging blobs are plain files; their lifecycle is coordinated with the index by the order (commit index first, then remove a dead version's blob).
