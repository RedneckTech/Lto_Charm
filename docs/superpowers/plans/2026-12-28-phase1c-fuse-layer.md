# Phase 1C: FUSE Layer Implementation Plan (lto_charm)

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Put a real POSIX filesystem on top of `lto_charm` by talking directly to Linux `/dev/fuse`: raw FUSE protocol (no libfuse), mount helper, worker-pool server, file-handle lifecycle (open/unlink/rename/eviction), POSIX open flags, mmap via the FUSE page cache, advisory POSIX/flock locks, and mounted integration tests.

**Architecture:** `src/fuse/abi.zig` mirrors the Linux FUSE kernel ABI (7.x, header `/usr/include/linux/fuse.h`); `src/fuse/mount.zig` mounts `/dev/fuse` directly as root or through `fusermount3` SCM_RIGHTS for unprivileged/test use; `src/fuse/fs.zig` is the request dispatcher (`Fs`) mapping FUSE ops to `Core`; `src/fuse/server.zig` runs the device read loop and a worker pool with a `core_mutex` serializing Core access; `src/fuse/locks.zig` is an in-memory POSIX/flock lock manager for blocking `SETLKW`. `Core` gains open-handle rows (schema v3), deferred unlink/rename deletion for open inodes, clean-recall eviction on last close, sealer exclusion for open files, and staging `statfs`. FUSE node IDs are inode IDs (with generations), and inode IDs become monotonic via a sequence table.

**Tech Stack:** Zig 0.17.1 (`std.Io`, `std.os.linux` syscalls, `std.Thread`), Linux `/dev/fuse` + `mount(2)`/`fusermount3`, vendored SQLite 3.46.1, GPL-3.0.

**Spec:** `docs/superpowers/specs/2026-12-25-lto-charm-design.md`

## Global Constraints

- Zig **0.17.1** exactly; `std.Io` APIs; **no `@cImport`**; no libfuse, no new third-party packages, no new system dependencies. FUSE structs/constants are hand-written from `/usr/include/linux/fuse.h` (kernel ABI major 7, minor 45 on this box) and verified by `@sizeOf` tests.
- FUSE protocol version: reply `major = 7`, `minor = min(kernel_minor, 31)` (PROTOCOL_MINOR = 31); `max_read = max_write = 128 KiB`; `max_readahead = min(kernel_max_readahead, 128 KiB)`; `max_background = 16`, `congestion_threshold = 12`, `time_gran = 1`. `INIT` capability flags = `FUSE_POSIX_LOCKS | FUSE_FLOCK_LOCKS` (masked by the kernel's offered flags); do **not** enable writeback cache, direct I/O, readdirplus, `ATOMIC_O_TRUNC`, `DONT_MASK`, or `EXPORT_SUPPORT` in Plan 1C. Reply flags = 0 (no `FOPEN_DIRECT_IO`/`FOPEN_KEEP_CACHE`). Entry/attr validity timeouts = 0.
- Mount options: `default_permissions` is **mandatory** in Plan 1C (kernel enforces POSIX mode/owner permissions; `Fs` ACCESS replies 0 after checking the inode exists). `allow_other` optional (default false); `max_read` default 131072; subtype/fsname default `lto_charm`. Mount as root via `mount(2)`; unprivileged via `fusermount3` + socketpair `_FUSE_COMMFD` SCM_RIGHTS fd passing (the helper opens `/dev/fuse` and sends the fd). Unmount via `umount2(MNT_DETACH)`/`fusermount3 -u`, close fd. Missing `/dev/fuse` or missing helper -> `error.MountUnavailable`; helper failure -> `error.MountFailed`.
- FUSE node ID = `inode.id`; generation = `inode.generation`; root = 1. Inode IDs must never be reused (schema v3 `inode_seq` AUTOINCREMENT table); open-handle ids use AUTOINCREMENT.
- Schema v3 (`SCHEMA_VERSION = 3`): add `inode_seq` and `open_handles` tables (exact SQL in Task 1); migrations run sequentially v0->v1->v2->v3 in one transaction; existing v2 data preserved; `user_version > 3` -> `error.SchemaTooNew`.
- Open handle semantics: `open_handles(id AUTOINCREMENT, inode_id FK ON DELETE CASCADE, flags INTEGER)` are in-memory-equivalent rows; `Core.open` clears stale rows. Last-link `unlink`/`rename` on an inode with open handles removes the name and sets `nlink=0` but keeps the inode, versions, and staging blob alive; the last `closeHandle` finalizes deletion (all versions dead/staged_copy=0, inode deleted, staging blob removed). Last `closeHandle` on a still-linked archived file with a clean recall copy evicts that copy (blob removed, staged_copy=0); staged dirty files keep staging until sealed. Sealer candidate selection excludes inodes with open handles.
- File flags: FUSE `open_in.flags` are Linux open flags (x86_64 values: O_WRONLY=1, O_RDWR=2, O_CREAT=0o100, O_EXCL=0o200, O_TRUNC=0o1000, O_APPEND=0o2000). `O_APPEND` writes use the current inode size as offset (atomic under the Core lock); `O_TRUNC` is handled by `OPEN`/`CREATE` + kernel SETATTR (server truncates on `O_TRUNC` as well; idempotent). `CREATE` applies mode & ~umask & 0o7777; existing file with `O_EXCL` -> EEXIST; existing without O_EXCL opens existing. `MKNOD` supports regular files only; FIFOs/sockets/devices -> EOPNOTSUPP. xattrs (SETXATTR/GETXATTR/LISTXATTR/REMOVEXATTR) -> EOPNOTSUPP; unsupported ops (READDIRPLUS/IOCTL/BMAP/POLL/FALLOCATE/FALLOCATE/LSEEK/COPY_FILE_RANGE/SYNCFS/TMPFILE/STATX...) -> ENOSYS.
- Permission ownership: create/mkdir/mknod/symlink take `uid`/`gid` from the FUSE in-header; kernel applies umask (DONT_MASK not negotiated); default_permissions checks access using returned attrs. Unsupported file kinds remain rejected.
- Locking: in-memory `LockManager`; POSIX (fcntl) and flock namespaces are independent; ranges [start,end] inclusive, end=u64 max for EOF; read/read compatible, any write conflicts; same-owner overlapping locks replace/split; `GETLK` returns first conflicting lock or F_UNLCK; `SETLK` conflict -> EAGAIN; `SETLKW` blocks on condition without holding `core_mutex` until unlock/release or interrupt (`EINTR`); `FLUSH` releases POSIX locks for `lock_owner` on that inode; `RELEASE` releases flock locks when `FUSE_RELEASE_FLOCK_UNLOCK` is set; `Fs` tracks pending SETLKW requests by unique for `FUSE_INTERRUPT` (unknown unique -> EAGAIN reply; matched -> cancel + wake, no reply to interrupt).
- Threading model: Fs is not internally synchronized; all Core access is protected by `Fs.core_mutex` (exposed as `lockCore`/`unlockCore`); lock waits, sleeps, and device I/O happen outside `core_mutex`; reply writes are serialized by `Server`. Worker pool default 4; tape recall blocks one worker while holding `core_mutex` (phase 1 acceptable; phase 3 improves).
- Mounted integration tests are gated by environment variable `LTO_CHARM_FUSE_TESTS=1` (run `LTO_CHARM_FUSE_TESTS=1 zig build test` on a box with `/dev/fuse` + `fusermount3`); without it, or when `Mount.mount` returns `MountUnavailable`, integration tests return `error.SkipZigTest`. Non-mount unit/synthetic tests always run in `zig build test`.
- Every task runs `zig build test` (+ `zig fmt --check build.zig src`), keeps all existing tests passing, and commits with the given message. Units/sizes/constants come from `/usr/include/linux/fuse.h` and `@sizeOf` checks (sizes verified for ABI 7.45: InHeader 40, OutHeader 16, Attr 88, EntryOut 128, AttrOut 104, SetattrIn 88, ReadIn 40, WriteIn 40, OpenOut 16, StatfsOut 80, InitIn 64, InitOut 64, LkIn 48, LkOut 24, FileLock 24, Dirent header 24).

## Review Focus

1. **Open/unlink/rename handle lifecycle** — open file then unlink: name disappears, fd reads/writes continue, last close finalizes inode/version/blob; rename over an open target leaves the old handle reading old data; two handles keep the inode alive; recreating the same name yields a fresh inode id (Tasks 1, 2, 8, 10).
2. **Archive recall and clean-copy eviction through FUSE** — reading an archived file recalls bytes exactly; last close evicts the clean recall copy (staging empty, staged_copy 0); dirty staged files stay; missing tape returns EIO without losing staging; write/edit promotes a new staged version; tests Tasks 2, 8, 10.
3. **Open flags, mmap, and permissions** — O_CREAT/O_EXCL/O_TRUNC/O_APPEND semantics, sparse lseek/write holes, >128 KiB reads/writes, MAP_SHARED mmap write+msync round-trip, EACCES on write to a chmod-0444 file via default_permissions (Tasks 7, 8, 10).
4. **Advisory locks and concurrency** — POSIX vs flock independence, read/write conflict matrix, unlock range splitting, blocking SETLKW wakes on unlock/release, interrupt returns EINTR, FLUSH/RELEASE owner cleanup, worker pool handles concurrent requests without deadlock (Tasks 9, 10).
5. **Protocol/mount robustness and readdir edges** — malformed/truncated requests never crash (EINVAL/EIO), wrong INIT major/minor, ops before INIT -> EIO, unknown opcodes ENOSYS, xattrs EOPNOTSUPP, readdir cookie continuation + 8-byte alignment + too-small buffer EINVAL + dirent types, unprivileged fusermount3 mount/unmount cleanup (Tasks 3, 4, 5, 6).

## Module Map

| File | Responsibility |
|---|---|
| `src/index.zig` | Schema v3 migration (`inode_seq`, `open_handles`), sequential migrations |
| `src/namespace.zig` | Monotonic inode id allocation; open-handle-aware unlink/rename; `hasOpenHandles`, `finalizeUnlinkedInode` |
| `src/types.zig` | Add `Statfs` struct |
| `src/staging.zig` | `Staging.statfs` via `fstatfs` |
| `src/core.zig` | Open handle API, deferred finalization/eviction, stale handle cleanup, `statfs` |
| `src/tape/engine.zig` | Sealer excludes inodes with open handles |
| `src/fuse/abi.zig` | Linux FUSE ABI structs/constants/opcodes |
| `src/fuse/errors.zig` | `errnoFromError` mapping |
| `src/fuse/mount.zig` | `Mount` (direct root mount / fusermount3 helper), options, unmount |
| `src/fuse/fs.zig` | `Fs` dispatcher, `Reply`, INIT/GETATTR/ops, handles, locks wiring |
| `src/fuse/server.zig` | Device read loop, worker pool, reply writer, serve lifecycle |
| `src/fuse/locks.zig` | Advisory lock manager (POSIX/flock, blocking, cancel) |
| `src/fuse/integration_test.zig` | Mounted FUSE integration tests (env-gated) |
| `docs/fuse.md`, `docs/format/index-v3.md` | Design/format documentation |
| `README.md` | Phase 1C progress/docs links |

---

### Task 1: Schema v3 — monotonic inode IDs and open-handle table

**Files:**
- Modify: `src/index.zig`, `src/namespace.zig`
- Test: `src/index.zig`, `src/core.zig`

**Interfaces:**
- `src/index.zig`: `SCHEMA_VERSION = 3`. `Index.open` applies migrations in order inside one transaction: version 0 -> v1 (tables + root) -> v2 -> v3; version 1 -> v2 -> v3; version 2 -> v3; then `PRAGMA user_version = 3`; `user_version > 3` -> `error.SchemaTooNew` (close DB first); rollback all on error.
- `migration_v3_sql` (exact):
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
- `src/namespace.zig`: add private `fn allocInodeId(idx: *Index) !u64` (`INSERT INTO inode_seq DEFAULT VALUES`, then `idx.db.lastInsertRowid()`, reject <=0). Change the inode INSERTs in `mkdir`, `createFile`, and `symlink` to include an explicit `id` allocated via `allocInodeId` (root stays id 1; no implicit rowid for new inodes). Do not change other metadata behavior.
- Update existing `src/index.zig` tests: `PRAGMA user_version == 3`; 10 STRICT tables (`meta, inodes, dirents, versions, tapes, chunks, extents, jobs, inode_seq, open_handles`); 6 named indexes (`dirents_child, versions_inode, extents_chunk, extents_version, jobs_state_priority, open_handles_inode`); newer-schema test sets `PRAGMA user_version = 4`; existing v1 migration test expects final version 3 and new tables.

- [ ] **Step 1: Write failing tests**

In `src/index.zig`:
```zig
test "index: migrates v2 database to v3 preserving data and seeding inode_seq" {
    // Create a v2 DB directly: Sqlite.Db.open -> exec migration_v1_sql + insertRootInode(&db, 1000)
    // + exec migration_v2_sql + insert an inode id 5 with id explicit (or insert into inodes...)
    // + PRAGMA user_version = 2; close.
    // Index.open(...) -> user_version 3; inode 5 still exists; inode_seq has max rowid >= 5;
    // open_handles table exists and is empty.
}
```
Update the schema test expectations as listed above. In `src/core.zig`:
```zig
test "schema v3: inode ids are never reused after unlink" {
    // TestEnv.init(1000); create file "a"; id1 = inode.id; unlink "a"; create file "b"; id2 = inode.id;
    // expect(id2 > id1); root id still 1; creating dirs/symlinks also consumes unique ids.
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL (user_version/table/index counts and missing v3 tables; ids may be reused).

- [ ] **Step 3: Implement migration v3 and sequenced inode IDs**

Add `migration_v3_sql`, extend `Index.open` version loop (`if (version == 2) exec v3` etc.) and remove hardcoded `= 2`; implement `allocInodeId` and update the three inserts. Verify SQLite permits `AUTOINCREMENT` with `STRICT` (it does).

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/index.zig src/namespace.zig src/core.zig
git commit -m "feat: migrate index to schema v3 with open handles and inode sequence"
```

---

### Task 2: Core open handles, deferred unlink/rename, and sealer exclusion

**Files:**
- Modify: `src/core.zig`, `src/namespace.zig`, `src/tape/engine.zig`
- Test: `src/core.zig`, `src/tape/engine.zig`

**Interfaces:**
- `src/core.zig`:
```zig
pub const HandleInfo = struct { id: u64, inode_id: u64, flags: u32 };
pub fn openHandle(self: *Core, inode_id: u64, flags: u32) !u64;
pub fn getHandle(self: *Core, handle_id: u64) !HandleInfo;
pub fn closeHandle(self: *Core, handle_id: u64, now_ns: i64) !void;
```
Rules:
- `Core.open` runs `DELETE FROM open_handles` after opening/migrating (stale handles from a previous process do not persist).
- `openHandle`: load inode via `getInode`; require kind file (dir -> `error.IsDir`, symlink -> `error.NotFile`; missing -> `NotFound`); insert `(inode_id, flags)` into `open_handles`; return AUTOINCREMENT id. No recall/truncate here.
- `getHandle`: SELECT id, inode_id, flags; missing -> `error.NotFound`.
- `closeHandle`: `getHandle`; in a transaction delete the handle row; commit. Then count remaining handles for that inode. If > 0, return. If 0:
  - Load inode via `namespace.getInode`; if `error.NotFound` return (already gone).
  - If `inode.nlink == 0`: call `namespace.finalizeUnlinkedInode(&index, inode_id, now_ns) !?u64` (see below); if it returns a version id, `staging.remove(version_id)`.
  - Else if inode is a file with a current version whose `getVersionInfo` is `state == archived and staged_copy`: evict clean recall — transaction `namespace.setStagedCopy(&index, version_id, false)` then commit, then `staging.remove(version_id)` (flag first, blob second).
- `src/namespace.zig` helpers:
```zig
pub fn hasOpenHandles(idx: *Index, inode_id: u64) !bool;
pub fn finalizeUnlinkedInode(idx: *Index, inode_id: u64, now_ns: i64) !?u64;
```
  - `hasOpenHandles`: `SELECT 1 FROM open_handles WHERE inode_id = ?1 LIMIT 1`.
  - `finalizeUnlinkedInode`: transaction; load inode (`NotFound` ok? return error.NotFound if missing); require `nlink == 0` else `error.InvalidState`; `UPDATE versions SET state = 3, staged_copy = 0 WHERE inode_id = ?`; remember `current_version_id`; `DELETE FROM inodes WHERE id = ?1` (FK sets versions.inode_id NULL, cascades any handles if any); commit; return `current_version_id`.
- `namespace.unlink`: when child `nlink <= 1`, instead of immediately marking dead/deleting: if `hasOpenHandles(idx, child_id)`: keep inode/versions/staging, set `nlink = 0, ctime_ns = now_ns`; return null for dead version id; else existing path (mark all versions dead/staged_copy=0, delete inode, return `child.current_version_id`). Non-last-link unlink unchanged.
- `namespace.rename` overwritten-target file removal (last link): same deferral — if target's `nlink <= 1` and target has open handles: remove target dirent, set target `nlink = 0, ctime_ns = now_ns`, do not mark versions dead/delete, return null target version id; otherwise existing behavior (mark dead/delete/return current version id). Source rename/hard-link/counts unchanged.
- `src/tape/engine.zig`: `querySealCandidates` adds `AND NOT EXISTS (SELECT 1 FROM open_handles oh WHERE oh.inode_id = i.id)` so both `sealEligible` (pressure/idle) and `hasIdleStaged` skip inodes with open handles.

- [ ] **Step 1: Write failing tests**

In `src/core.zig`:
```zig
test "open handles: unlink defers deletion until the last close" {
    // TestEnv.init(1000); create file "a" write "data"; h1 = openHandle(id, 0o2); h2 = openHandle(id, 0o2);
    // getHandle(h1) => inode_id==id, flags==0o2; unlink "a" -> lookup NotFound; getattr(id): nlink==0 exists;
    // readFile(id,0,buf) == "data"; staging.size(version) == 4; version still staged;
    // closeHandle(h1, now); getattr(id) still exists; closeHandle(h2, now): getattr NotFound;
    // version rows all state==dead, staged_copy==0, inode_id IS NULL; staging.size(version)==0;
    // closeHandle(h1, now) again -> error.NotFound.
}
test "open handles: rename over an open target keeps old data until close" {
    // create src "new" and dst "old" (write each); open handle on dst; rename src->dst (Core.rename);
    // lookup dst == src id; old dst inode nlink==0, readFile(old id) == "old";
    // closeHandle(old dst handle): old inode NotFound, old version dead/blob gone; dst still reads "new".
}
test "open handles: last close evicts clean recall but keeps dirty staging" {
    // TapeEnv T1 initialized; file "hello" create/write; seal pressure/run; openHandle; readFile triggers recall
    // (staged_copy 1, staging size 5); closeHandle -> staged_copy 0, staging size 0, version archived.
    // Dirty: create file "dirty" write "x"; openHandle; closeHandle -> version still staged, staging size 1.
}
test "open handles: Core.open clears stale open_handles rows; statfs unaffected" {
    // Core/TestEnv; SQL INSERT INTO open_handles(inode_id,flags) SELECT 1,0; close and reopen Core on same paths;
    // SELECT count(*) FROM open_handles == 0. (Use shared tmp paths for reopen.)
}
```
In `src/tape/engine.zig`:
```zig
test "seal: skips inodes with open handles until closed" {
    // engine test env (Core without backend + heap emulator), initialize T1; create/write staged file;
    // h = core.openHandle(id, 0); sealEligible(.pressure) == 0; version still staged/blob present;
    // core.closeHandle(h, now); sealEligible(.pressure) == 1; archived; blob gone.
}
```
Keep all existing tests passing (existing unlink/rename tests have no open handles, so behavior is unchanged).

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors for missing handle APIs; existing sealer test for open handle fails.

- [ ] **Step 3: Implement handles, deferred deletion, sealer filter**

Implement as specified. Be careful with transaction scoping (finalize in one `begin`/`commit` with `errdefer rollback`; staging removal only after commit). `closeHandle` first deletes handle row then does follow-up; if follow-up errors, handle row is already gone (document acceptable phase-1 behavior; tests no failure injection).

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS (all Plan 1A/1B tests plus new ones).

- [ ] **Step 5: Commit**

```bash
git add src/core.zig src/namespace.zig src/tape/engine.zig
git commit -m "feat: add Core open handles with deferred unlink and eviction"
```

---

### Task 3: FUSE ABI definitions and errno mapping

**Files:**
- Create: `src/fuse/abi.zig`, `src/fuse/errors.zig`
- Modify: `src/root.zig` (test imports)
- Test: `src/fuse/abi.zig`, `src/fuse/errors.zig`

**Interfaces:**
- `src/fuse/abi.zig` (mirror `/usr/include/linux/fuse.h`; `extern struct` with exact field order/casing normalized to Zig names):
  - Constants: `KERNEL_MAJOR = 7`, `KERNEL_MINOR = 45`, `PROTOCOL_MINOR = 31`, `ROOT_ID = 1`, `MAX_READ = 128 * 1024`, `MAX_WRITE = 128 * 1024`, `MAX_REQUEST = MAX_WRITE + @sizeOf(InHeader) + @sizeOf(WriteIn)` (at least 128 KiB + 80), `MIN_READ_BUFFER = 8192`.
  - Opcode constants: `LOOKUP=1, FORGET=2, GETATTR=3, SETATTR=4, READLINK=5, SYMLINK=6, MKNOD=8, MKDIR=9, UNLINK=10, RMDIR=11, RENAME=12, LINK=13, OPEN=14, READ=15, WRITE=16, STATFS=17, RELEASE=18, FSYNC=20, SETXATTR=21, GETXATTR=22, LISTXATTR=23, REMOVEXATTR=24, FLUSH=25, INIT=26, OPENDIR=27, READDIR=28, RELEASEDIR=29, FSYNCDIR=30, GETLK=31, SETLK=32, SETLKW=33, ACCESS=34, CREATE=35, INTERRUPT=36, BMAP=37, DESTROY=38, IOCTL=39, POLL=40, FALLOCATE=43, READDIRPLUS=44, RENAME2=45, LSEEK=46, COPY_FILE_RANGE=47, SYNCFS=50, TMPFILE=51, STATX=52`.
  - Init/flag constants: `INIT_FLAGS: u32 = FUSE_POSIX_LOCKS | FUSE_FLOCK_LOCKS` (1<<1 | 1<<10); `FUSE_RELEASE_FLOCK_UNLOCK = 1 << 1`; `FUSE_LK_FLOCK = 1 << 0`; `FATTR_MODE=1<<0, FATTR_UID=1<<1, FATTR_GID=1<<2, FATTR_SIZE=1<<3, FATTR_ATIME=1<<4, FATTR_MTIME=1<<5, FATTR_FH=1<<6, FATTR_ATIME_NOW=1<<7, FATTR_MTIME_NOW=1<<8, FATTR_CTIME=1<<10`; `FOPEN_DIRECT_IO=1<<0, FOPEN_KEEP_CACHE=1<<1, FOPEN_NONSEEKABLE=1<<2`; `F_RDLCK=0, F_WRLCK=1, F_UNLCK=2`; `RENAME_NOREPLACE=1, RENAME_EXCHANGE=2, RENAME_WHITEOUT=4`; `S_IFMT=0o170000, S_IFREG=0o100000, S_IFDIR=0o040000, S_IFLNK=0o120000`; `DT_UNKNOWN=0, DT_FIFO=1, DT_CHR=2, DT_DIR=4, DT_BLK=6, DT_REG=8, DT_LNK=10, DT_SOCK=12`; open flag constants `O_WRONLY=1, O_RDWR=2, O_CREAT=0o100, O_EXCL=0o200, O_TRUNC=0o1000, O_APPEND=0o2000, O_DIRECTORY=0o200000`.
  - Structs (fields/types exactly matching fuse.h): `InHeader`, `OutHeader`, `Attr`, `EntryOut`, `AttrOut`, `GetattrIn`, `SetattrIn`, `MknodIn`, `MkdirIn`, `RenameIn`, `Rename2In`, `LinkIn`, `OpenIn`, `CreateIn`, `OpenOut`, `ReleaseIn`, `FlushIn`, `ReadIn`, `WriteIn`, `WriteOut`, `Kstatfs`, `StatfsOut`, `FsyncIn`, `SetxattrIn`, `GetxattrIn`, `GetxattrOut`, `FileLock`, `LkIn`, `LkOut`, `AccessIn`, `InitIn`, `InitOut`, `ForgetIn`, `BatchForgetIn`, `InterruptIn`, and a `DirentHeader` with `ino: u64, off: u64, namelen: u32, type: u32` (name follows at offset 24; records padded to 8-byte boundary). Structs are `extern struct` with native little-endian layout matching Linux x86_64.
- `src/fuse/errors.zig`:
```zig
pub const ENOENT: i32 = 2; ... (ACCESS=13, EEXIST=17, ENOTDIR=20, EISDIR=21, EINVAL=22, EFBIG=27, ENOSPC=28, EROFS=30, ENAMETOOLONG=36, ENOSYS=38, ENOTEMPTY=39, EAGAIN=11, EINTR=4, ENOMEM=12, EIO=5, EOPNOTSUPP=95, EFBIG=27, EBADF=9, EOVERFLOW=75 ...)
pub fn errnoFromError(err: anyerror) i32;
```
Mapping: `NotFound -> ENOENT`, `AlreadyExists -> EEXIST`, `NotDir -> ENOTDIR`, `IsDir -> EISDIR`, `NotEmpty -> ENOTEMPTY`, `NotSymlink -> EINVAL`, `NotFile -> EINVAL`, `InvalidName -> EINVAL`, `NameTooLong -> ENAMETOOLONG`, `InvalidArgument -> EINVAL`, `NotSupported -> EOPNOTSUPP`, `TooLarge -> EFBIG`, `InvalidState -> EIO`, `NoTapeBackend/TapeMissing/TapeUnavailable/TapeNotFound/NoUsableTape/LoadFailed/WriteFailed/ReadFailed/ChecksumMismatch/InvalidMagic/UnsupportedVersion/Truncated/InvalidRecord -> EIO`, `OutOfMemory -> ENOMEM`, `NoSpaceLeft/DiskQuota/Full -> ENOSPC`, `ReadOnly -> EROFS`, `AccessDenied/PermissionDenied -> EACCES`, `FileTooBig -> EFBIG`, `WouldBlock -> EAGAIN`, `Interrupted -> EINTR`, `JobNotFound -> ENOENT`, else `EIO`.

- [ ] **Step 1: Write failing tests**

In `src/fuse/abi.zig`:
```zig
test "fuse abi: struct sizes match Linux fuse.h (7.45)" {
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(abi.InHeader));
    // assert all sizes listed in Global Constraints: OutHeader 16, Attr 88, EntryOut 128, AttrOut 104,
    // SetattrIn 88, ReadIn 40, WriteIn 40, OpenOut 16, StatfsOut 80, InitIn 64, InitOut 64,
    // LkIn 48, LkOut 24, FileLock 24, DirentHeader 24; offsetOf(InHeader, "unique") == 8,
    // offsetOf(DirentHeader, "name"? not present; DirentHeader size 24).
}
test "fuse abi: key constants" {
    // LOOKUP 1, INIT 26, CREATE 35, DESTROY 38, RENAME2 45; INIT_FLAGS == (1<<1)|(1<<10);
    // S_IFREG==0o100000, S_IFDIR==0o040000, S_IFLNK==0o120000; F_RDLCK 0/F_WRLCK 1/F_UNLCK 2.
}
```
In `src/fuse/errors.zig`:
```zig
test "fuse errors: core errors map to errno" {
    // NotFound->2, AlreadyExists->17, NotDir->20, IsDir->21, NotEmpty->39, NotSymlink->22,
    // NotSupported->95, TooLarge->27, NameTooLong->36, InvalidState->5, TapeMissing->5,
    // NoTapeBackend->5, OutOfMemory->12, ReadOnly->30, Full->28, WouldBlock->11, Interrupted->4,
    // unknown error -> 5 (EIO).
}
```
Add `_ = @import("fuse/abi.zig"); _ = @import("fuse/errors.zig");` to `src/root.zig` test block.

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors for missing modules.

- [ ] **Step 3: Implement ABI structs/constants and errno mapping**

Mirror `/usr/include/linux/fuse.h` field order exactly; no packed structs (extern structs match C alignment/padding). Verify sizes with the tests. For `DirentHeader`, do not include flexible name; helper builders in later tasks write header + name + pad-to-8.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/fuse/abi.zig src/fuse/errors.zig src/root.zig
git commit -m "feat: add FUSE kernel ABI definitions and errno mapping"
```

---

### Task 4: Mount helper (`/dev/fuse` direct and `fusermount3` fallback)

**Files:**
- Create: `src/fuse/mount.zig`
- Modify: `src/root.zig` (test import)
- Test: `src/fuse/mount.zig`

**Interfaces:**
```zig
pub const Options = struct {
    allow_other: bool = false,
    default_permissions: bool = true, // must stay true in Phase 1C; false -> error.UnsupportedOption
    max_read: u32 = 128 * 1024,
    fsname: []const u8 = "lto_charm",
    subtype: ?[]const u8 = "lto_charm",
};
pub const Mount = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    file: std.Io.File,       // /dev/fuse connection fd (blocking)
    mount_point: []u8,       // owned absolute path
    helper_used: bool,
    pub fn mount(io: std.Io, gpa: std.mem.Allocator, mount_point: []const u8, options: Options) !Mount;
    pub fn unmount(self: *Mount) void;
};
```
Rules:
- Resolve `mount_point` to an absolute path (store duplicated); require it to be an existing directory (`openDir`/stat). If `options.default_permissions == false` return `error.UnsupportedOption`.
- Build the fusermount3 option string: `subtype=<subtype>` (if non-null), `fsname=<fsname>`, `default_permissions`, optional `allow_other`, `max_read=<max_read>` (comma-separated). Helper `buildOptions` pure function (testable; this is the `-o` argument for fusermount3, which handles `fsname`/`subtype` itself).
- Root path (`geteuid() == 0`): open `/dev/fuse` with read+write (`O_RDWR|O_CLOEXEC` via `std.os.linux.open`/Dir); if open fails `FileNotFound`/`PermissionDenied` -> `error.MountUnavailable`. Build the kernel mount data as `fd=<fd>,rootmode=40000,user_id=<euid>,group_id=<egid>,default_permissions[,allow_other],max_read=<max_read>` (do not put `fsname`/`subtype` in kernel data); mount source = `options.fsname`, fstype = `"fuse"` or `"fuse.<subtype>"` when subtype is set (matching libfuse/fusermount3 conventions — verify against `/proc/self/mountinfo` if root testing is available), flags `MS_NOSUID|MS_NODEV`, via `std.os.linux.mount`; on error close fd, return `error.MountFailed`; return `Mount{ .file = .{.handle=fd,.flags=.{.nonblocking=false}}, .helper_used=false, ... }`.
- Unprivileged path: locate `fusermount3` (`/usr/bin/fusermount3` or from PATH); if absent -> `error.MountUnavailable`. Create `socketpair(AF_UNIX, SOCK_STREAM)` (CLOEXEC off for child socketpass); fork+exec `fusermount3 -o <options> -- <mount_point>` with environment `_FUSE_COMMFD=<child socket fd>` (preserve other env); parent closes child socket end and receives the device fd via `recvmsg` SCM_RIGHTS (`SOL_SOCKET`, `SCM_RIGHTS`, one fd) on the parent socket; wait for child exit; if recv failed or child exit != 0 -> close fds, return `error.MountFailed`; return `Mount{ .file = fd, .helper_used = true, ... }`. Close parent socket. Use `std.os.linux` fork/execve/recvmsg or `std.Io` process APIs as appropriate; child must not run Zig allocator/thread code after fork (only execve).
- `unmount`: if `helper_used` run `fusermount3 -u <mount_point>` (best-effort, ignore failure) else `std.os.linux.umount2(mount_point, MNT_DETACH)`; then `self.file.close(self.io)`; free mount_point; set invalid state. Should be idempotent/safe if called once (no double-free). If direct root umount fails, still close file.
- Tests:
```zig
test "mount: option string includes defaults and optional flags" {
    // buildOptions(default) contains "subtype=lto_charm", "fsname=lto_charm", "default_permissions",
    // "max_read=131072", not "allow_other"; allow_other true adds it; default_permissions=false -> UnsupportedOption.
}
test "mount: unprivileged mount and unmount cleanup" {
    // if env LTO_CHARM_FUSE_TESTS != "1" return error.SkipZigTest;
    // tmp dir + mountpoint dir; Mount.mount(io, alloc, path, .{}) catch |err| switch(err){ error.MountUnavailable => return error.SkipZigTest, else => return err };
    // defer mount.unmount(); check mount succeeded (file.handle >= 0); after unmount mount point no longer in /proc/self/mountinfo (optional read) / remount not present.
}
```
Add test import to `src/root.zig`.

- [ ] **Step 1: Write failing tests in `src/fuse/mount.zig`**

As above; `buildOptions` pure helper plus env-gated live mount/unmount.

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors.

- [ ] **Step 3: Implement mount helper**

Implement direct + helper paths. Keep error categories: missing `/dev/fuse` or `fusermount3` -> `MountUnavailable`; actual syscall/helper failure -> `MountFailed`/`UnmountFailed` (unmount returns void, best-effort). Ensure no zombie child (waitpid) and fd cleanup on all error paths.

- [ ] **Step 4: Run tests and verify they pass**

Run: `LTO_CHARM_FUSE_TESTS=1 zig build test` (on a box with `/dev/fuse` + fusermount3) and `zig build test` (skips live mount cleanly).
Expected: PASS / skipped.

- [ ] **Step 5: Commit**

```bash
git add src/fuse/mount.zig src/root.zig
git commit -m "feat: add FUSE mount helper with fusermount3 fallback"
```

---

### Task 5: FUSE dispatcher (`Fs`) skeleton, attribute encoding, INIT/GETATTR, and worker-pool server

**Files:**
- Create: `src/fuse/fs.zig`, `src/fuse/server.zig`
- Modify: `src/root.zig` (test imports)
- Test: `src/fuse/fs.zig`, `src/fuse/server.zig`

**Interfaces:**
- `src/fuse/fs.zig`:
```zig
pub const Reply = struct {
    bytes: std.ArrayList(u8) = .empty,
    pub fn deinit(self: *Reply, allocator: std.mem.Allocator) void;
    pub fn slice(self: *const Reply) []const u8;
};
pub const Fs = struct {
    gpa: std.mem.Allocator,
    core: *Core,
    core_mutex: std.Thread.Mutex = .{},
    initialized: bool = false,
    // task 9 adds locks/pending fields
    pub fn init(gpa: std.mem.Allocator, core: *Core) Fs;
    pub fn deinit(self: *Fs) void;
    pub fn lockCore(self: *Fs) void;   // lock core_mutex for external callers (maintenance/daemon)
    pub fn unlockCore(self: *Fs) void;
    pub fn handleRaw(self: *Fs, allocator: std.mem.Allocator, request: []const u8) !Reply;
};
pub const PROTOCOL_MAJOR: u32 = 7; // read from abi
```
  - `handleRaw`: parse `InHeader` from request bytes. Validate `request.len >= @sizeOf(InHeader)`, `header.len >= @sizeOf(InHeader)`, `header.len <= request.len`; body = `request[@sizeOf(InHeader)..header.len]`. If malformed and a header/unique is readable, return a reply with `error = -EINVAL`; if fewer bytes than InHeader return `error.BadRequest` (only happens in synthetic tests; server read should always get full header). `unique = header.unique`.
  - `Reply` helpers (internal or pub): initialise `OutHeader` with unique/error and append payload; success `error=0`; failure `error = -errnoFromError(err)` with no payload. No-reply ops (`FORGET`, `BATCH_FORGET`, `INTERRUPT` handled later) produce empty `Reply`.
  - State: `initialized=false` initially. `INIT` allowed; other opcodes before INIT reply `-EIO` (no payload). `DESTROY` reply success and set `destroyed` flag (add `destroyed: bool = false` field).
  - `INIT`: body >= 4+4 bytes; require `in.major == 7` else reply `-EIO` (or InitOut major 7? Plan chooses reply `-EIO` for wrong major; kernel major is always 7). Reply `InitOut`: `.major = 7`, `.minor = @min(in.minor, abi.PROTOCOL_MINOR)`, `.max_readahead = @min(in.max_readahead, abi.MAX_READ)`, `.flags = abi.INIT_FLAGS & in.flags`, `.max_background=16`, `.congestion_threshold=12`, `.max_write=abi.MAX_WRITE`, `.time_gran=1`, rest zero. Set `initialized=true`. If called again, reply same shape.
  - `GETATTR`: body `GetattrIn` optional (accept empty body or >=16 bytes); `core_mutex` lock; `Core.getattr(nodeid)`; reply `AttrOut{ .attr_valid=0, .attr_valid_nsec=0, .dummy=0, .attr=attrFromInode(inode) }`. Missing -> -ENOENT.
  - `attrFromInode(inode)`: `.ino=inode.id`, `.size=inode.size`, `.blocks=(inode.size+511)/512`, `.atime=sec(inode.atime_ns), .atimensec=nsec(...)`, mtime/ctime same; `.mode = typeBits(inode.kind) | inode.mode` (S_IFREG/S_IFDIR/S_IFLNK); `.nlink`, `.uid`, `.gid`, `.rdev=0`, `.blksize=4096`, `.flags=0`. Time split: `sec = @intCast(@divFloor(ns, 1_000_000_000))` clamped to >=0, `nsec = @intCast(@mod(ns, 1_000_000_000))`.
  - `entryOut(inode)`: `nodeid=inode.id`, `generation=inode.generation`, `entry_valid=0`, `attr_valid=0`, nsecs 0, `attr=attrFromInode(inode)`.
  - Unknown opcodes + xattr ops not yet handled -> `-ENOSYS` (except xattr EOPNOTSUPP added Task 7).
  - `FORGET`/`BATCH_FORGET`: reply empty (no response); `DESTROY`: reply success empty reply buffer? FUSE_DESTROY expects a reply (error 0) then connection ends; return normal reply with error 0, set destroyed. `Fs.handleRaw` returns Reply containing OutHeader only for DESTROY success.
- `src/fuse/server.zig`:
```zig
pub const Server = struct {
    gpa: std.mem.Allocator,
    fs: *Fs,
    mount: *Mount,
    workers: usize = 4,
    pub fn init(gpa: std.mem.Allocator, fs: *Fs, mount: *Mount, workers: usize) !Server;
    pub fn deinit(self: *Server) void;
    pub fn serve(self: *Server) !void;
};
```
  - `serve`: device read loop reading one FUSE request per `read` (buffer `abi.MAX_REQUEST` bytes) using `mount.file`/`mount.io` (or `std.os.linux.read` on `mount.file.handle`); dispatch to a worker queue of `workers` threads; each worker calls `fs.handleRaw(self.gpa, request)` and writes the reply bytes (if non-empty) to the device under a write mutex; request buffers freed after handling. On read error/EOF/ENODEV after unmount, stop accepting, join workers, return success (treat expected connection-close errnos as clean shutdown). `DESTROY`/`fs.destroyed` should cause loop to stop once reply written. `Server` must not leak threads/memory; `deinit` joins if needed.
  - Worker pool: `std.Thread.Mutex`+`Condition` + queue; default 4 workers created in `serve`; if `workers == 0` use 1. Worker count used by lock blocking (Task 9).
  - Device read/write: `std.Io.File` or raw fd; ensure full reply written (loop on partial writes; FUSE write should return full reply length).
  - Integration test in `server.zig` (env-gated, skip if env !=1 or MountUnavailable): temp Core (`TestEnv`-like, root chown to euid/egid so default_permissions passes), tmp mountpoint, `Mount.mount`, `Fs.init`, `Server.init`, spawn thread `serve`, then `stat(mountpoint)` via `std.os.linux.stat`/`fstatat` expects directory and inode 1 (FUSE root nodeid 1 maps to inode 1; kernel may report st_ino=1), then `mount.unmount()`, join thread (serve returns cleanly), deinit. Use timeout? no; test fails if hang (cmd timeout externally).
- Synthetic tests in `src/fuse/fs.zig`:
```zig
test "fuse fs: INIT negotiation and flags" {
    // TestEnv core; Fs.init; raw INIT request header unique 42 opcode 26 + InitIn{major=7,minor=45,max_readahead=1<<20,flags=0xffffffff};
    // reply OutHeader unique 42 error 0; InitOut: major 7, minor 31, max_readahead 131072,
    // flags == INIT_FLAGS (FUSE_POSIX_LOCKS|FUSE_FLOCK_LOCKS), max_background 16, congestion_threshold 12,
    // max_write 131072, time_gran 1. Second INIT with minor 20 -> minor 20.
}
test "fuse fs: ops before INIT return EIO; unknown opcode ENOSYS; forget has no reply" {
    // GETATTR before INIT -> OutHeader.error == -5; INIT; IOCTL opcode 39 -> -38;
    // FORGET/BATCH_FORGET -> reply.bytes.len == 0; DESTROY -> error 0.
}
test "fuse fs: GETATTR encodes attr, times, mode, missing inode" {
    // Core now_ns=2_500_000_000 (root times sec 2 nsec 500_000_000); INIT; GETATTR nodeid 1:
    // AttrOut len 104, attr.ino 1, size 0, blocks 0, atime/mtime/ctime 2, nsec 500_000_000,
    // mode == 0o040755, nlink 2, uid 0, gid 0, blksize 4096;
    // create file via core.createFile root "f" mode 0o644 uid 1000 gid 1001; GETATTR file -> mode 0o100644, nlink1, uid/gid;
    // GETATTR nodeid 999 -> error -2 ENOENT, payload len 0.
}
```
Add test import `fuse/fs.zig`, `fuse/server.zig` to root.zig.

- [ ] **Step 1: Write failing tests** as above.
- [ ] **Step 2: Run tests to verify they fail** (`zig build test`).
- [ ] **Step 3: Implement `fs.zig` skeleton/INIT/GETATTR/attr encoding and `server.zig` serve/worker pool/mount integration.**
- [ ] **Step 4: Run tests** (`zig build test`; `LTO_CHARM_FUSE_TESTS=1 zig build test` for mount integration). Expected PASS/skip.
- [ ] **Step 5: Commit**

```bash
git add src/fuse/fs.zig src/fuse/server.zig src/root.zig
git commit -m "feat: add FUSE fs dispatcher, INIT/GETATTR, and worker server"
```

---

### Task 6: FUSE namespace operations

**Files:**
- Modify: `src/fuse/fs.zig`
- Test: `src/fuse/fs.zig`

**Interfaces:** add dispatch handlers (all under `core_mutex` as needed, all reply `OutHeader` with mapped errno; bodies per `abi`):
- `LOOKUP`: body NUL-terminated name (include trailing NUL; reject missing NUL -> EINVAL); `Core.lookup(header.nodeid, name)` -> `EntryOut`. `header.nodeid` must be dir (`Core.lookup` returns NotDir -> ENOTDIR).
- `MKNOD`: `body = MknodIn` (16 bytes) + NUL-terminated name; type = mode & S_IFMT; if type != 0 and type != S_IFREG -> error.NotSupported (EOPNOTSUPP); perms = (mode & 0o7777) & ~@as(u16, @intCast(umask)); `Core.createFile(parent, name, perms, header.uid, header.gid, now)` -> `EntryOut`.
- `MKDIR`: `MkdirIn` + name; perms=(mode & 0o7777)&~umask; `Core.mkdir(..., header.uid, header.gid, now)` -> `EntryOut`.
- `UNLINK`: name -> `Core.unlink(parent, name, now)`; empty success.
- `RMDIR`: name -> `Core.rmdir(parent, name, now)`; empty success.
- `RENAME`: `RenameIn{newdir}` + oldname\0 + newname\0 -> `Core.rename(parent, oldname, newdir, newname, now)`.
- `RENAME2`: `Rename2In{newdir, flags, padding}` + oldname\0 + newname\0; flags 0 -> rename; flags & RENAME_NOREPLACE (1) -> check target existence via `Core.lookup(newdir,newname)`: if found -> EEXIST, if NotFound proceed to rename; any other flag bits (EXCHANGE/WHITEOUT/unknown) -> EINVAL.
- `LINK`: `LinkIn{oldnodeid}` + newname\0; `Core.link(parent, newname, oldnodeid, now)`; reply `EntryOut` for `oldnodeid` via `Core.getattr(oldnodeid)`.
- `SYMLINK`: body `name\0target\0` (two consecutive NUL-terminated strings; name first); `Core.symlink(parent, name, target, header.uid, header.gid, now)` -> `EntryOut`.
- `READLINK`: `Core.readlink(allocator, header.nodeid)` -> raw target bytes payload (no NUL); free allocated target.
- `OPENDIR`: `OpenIn` optional; verify `Core.getattr(nodeid).kind == .dir` else ENOTDIR; reply `OpenOut{fh=0, open_flags=0, backing_id=0}`.
- `READDIR`: `ReadIn`; nodeid dir; `Core.readdir(allocator, nodeid)` -> sorted entries; start index = `@intCast(in.offset)` if offset <= entries.len else empty; for each entry from start: compose `DirentHeader{ino=entry.inode_id, off=index+1, namelen=@intCast(entry.name.len), type=dtType(entry.kind)}` + name bytes + zero padding to 8-byte boundary (`FUSE_REC_ALIGN`); append only if entry record fits in `in.size`; if next entry doesn't fit, stop; if no entries appended and start < entries.len -> reply `-EINVAL`; else reply payload (may be empty -> EOF). `dtType`: file->DT_REG(8), dir->DT_DIR(4), symlink->DT_LNK(10). `in.size` capped to MAX_READ? Kernel readdir buffer; allocate based on requested size.
- `RELEASEDIR`: reply success empty; `FSYNCDIR`: `FsyncIn`; reply success 0 (no-op).
- Xattr/etc handlers remain ENOSYS until Task 7 adds EOPNOTSUPP.
- Helper test-side: `sendInit` raw request; `makeRequest` builder appends OutHeader parse; `body()` extraction.

- [ ] **Step 1: Write failing tests in `src/fuse/fs.zig`**

```zig
test "fuse namespace: mkdir, lookup, readdir cookies, rmdir" {
    // TestEnv core; Fs; INIT; MKDIR root "docs" mode 0o750 -> EntryOut nodeid etc mode 0o040750 uid/gid header;
    // LOOKUP root "docs" -> same nodeid; LOOKUP root "nope" -> -2;
    // MKDIR docs "a" (file? use MKDIR), MKDIR root "b"; READDIR root offset 0 size 4096 -> entries "b","docs" sorted,
    // type DT_DIR, inos match, off cookies 1,2; second call offset 1 -> only "docs" with off 2; offset 99 -> empty;
    // size too small for first entry -> -22; rmdir non-empty docs -> -39; rmdir root "b" -> 0; lookup b -2.
}
test "fuse namespace: mknod regular only, symlink/readlink, link" {
    // MKNOD root "f" mode S_IFREG|0o644 umask 0o022 -> EntryOut file attr mode 0o100644, nlink1;
    // MKNOD root "fifo" mode S_IFIFO|0o644 -> -95 EOPNOTSUPP; MKNOD existing -> -17 EEXIST;
    // SYMLINK root "s" name "s", target "f" -> EntryOut symlink mode 0o120777, size1; READLINK s -> "f";
    // READLINK file f -> -22; LINK root "l" oldnodeid f -> EntryOut f attr nlink2;
    // UNLINK l -> 0, UNLINK missing -> -2; UNLINK dir -> -21.
}
test "fuse namespace: rename and rename2 semantics" {
    // create dirs a,b and files; RENAME a/x -> b/y; RENAME2 without flags; RENAME2 NOREPLACE existing target -> -17,
    // non-existing target -> ok; RENAME2 EXCHANGE(2) -> -22; source missing -> -2.
}
test "fuse namespace: readdir alignment, dirent types, and small-buffer pages" {
    // dir with file, dir, symlink; READDIR size large: total payload multiple of 8; each entry namelen/name/null padding,
    // header.off monotonically 1..n; types 8/4/10; small size (e.g. 40) returns one entry; offset=1 continues with second.
}
```
- [ ] **Step 2: Run tests to verify they fail.**
- [ ] **Step 3: Implement namespace handlers.**
- [ ] **Step 4: Run tests and verify pass.**
- [ ] **Step 5: Commit**

```bash
git add src/fuse/fs.zig
git commit -m "feat: implement FUSE namespace operations"
```

---

### Task 7: Staging statfs and FUSE SETATTR, ACCESS, STATFS, unsupported ops

**Files:**
- Modify: `src/types.zig`, `src/staging.zig`, `src/core.zig`, `src/fuse/fs.zig`, `src/fuse/errors.zig` (if missing mappings)
- Test: `src/staging.zig`, `src/core.zig`, `src/fuse/fs.zig`

**Interfaces:**
- `src/types.zig`:
```zig
pub const Statfs = struct {
    blocks: u64, bfree: u64, bavail: u64, files: u64, ffree: u64,
    bsize: u32, namelen: u32, frsize: u32,
};
```
- `src/staging.zig`: `pub fn statfs(self: *Staging) !types.Statfs` — `fstatfs` on `self.dir.handle` via `std.os.linux.syscall2(.fstatfs, @intCast(self.dir.handle), @intFromPtr(&linux_statfs))`; define local `extern struct` for Linux x86_64 `statfs` (f_type i64, f_bsize i64, f_blocks u64, f_bfree u64, f_bavail u64, f_files u64, f_ffree u64, f_fsid [2]i32, f_namelen i64, f_frsize i64, f_flags i64, f_spare [4]i64); check syscall error via `std.os.linux.E.init(rc)` convention; convert fields to `types.Statfs` (clamp negatives, fallback bsize/frsize 4096 if 0, namelen 255 if 0).
- `src/core.zig`: `pub fn statfs(self: *Core) !types.Statfs` delegates to staging.statfs.
- `src/fuse/fs.zig`:
  - `SETATTR`: body >= `@sizeOf(SetattrIn)`; take `now = nowNs(core.io)` (`@intCast(std.Io.Clock.real.now(core.io).nanoseconds)`), read current inode for unspecified fields once; under core lock:
      * if valid & FATTR_MODE: `Core.chmod(nodeid, @intCast(in.mode & 0o7777), now)`
      * if valid & (FATTR_UID|FATTR_GID): `Core.chown(nodeid, if FATTR_UID then in.uid else null, if FATTR_GID then in.gid else null, now)`
      * if valid & FATTR_SIZE: `Core.truncate(nodeid, in.size, now)`
      * times: `atime = if FATTR_ATIME_NOW then now else if FATTR_ATIME then sec*1e9+nsec else current.atime_ns`; `mtime` analogous; if any of FATTR_ATIME/FATTR_MTIME/FATTR_ATIME_NOW/FATTR_MTIME_NOW valid: `Core.utimens(nodeid, atime, mtime, now)`
      * (Ignore FATTR_FH/LOCKOWNER/CTIME; if only CTIME valid do nothing.)
      * reply `AttrOut` of `Core.getattr(nodeid)` (errors mapped; order as above).
  - `ACCESS`: body >= `@sizeOf(AccessIn)` (or empty); `Core.getattr(nodeid)` -> success empty reply (default_permissions handles the check).
  - `STATFS`: `Core.statfs()` -> `StatfsOut{ .st = .{ .blocks=..., .bfree=..., .bavail=..., .files=..., .ffree=..., .bsize=..., .namelen=255, .frsize=..., .padding=0, .spare=.{0}... } }`.
  - Unsupported op mapping in dispatcher: SETXATTR/GETXATTR/LISTXATTR/REMOVEXATTR -> `-EOPNOTSUPP` (95); FALLOCATE maybe EOPNOTSUPP? choose ENOSYS for FALLOCATE; ensure readdirplus/ioctl etc ENOSYS.
- Tests:
```zig
// staging.zig:
test "staging: statfs reports positive capacity and sane fields" { // create Staging; statfs: blocks > 0, bsize >= 512,
// bfree <= blocks, bavail <= bfree, files > 0? (depends FS; assert bsize>=512 and blocks>0 and namelen>0; frsize>0)
}
// core.zig:
test "core: statfs delegates and reports writable capacity" { // TestEnv; core.statfs(): blocks>0, bsize>=512, bavail<=blocks, namelen>0.
}
// fs.zig:
test "fuse attrs: SETATTR mode, owner, size, times preserves unspecified" {
    // TestEnv now 5_000_000_000; create file f uid1000 gid1001 mode0644 write "hello" at now 6e9;
    // Fs INIT; SETATTR nodeid f valid=MODE|UID|GID|SIZE|ATIME|MTIME with mode 0o600 uid 2000 gid 2001 size 3 atime=10.5s mtime=12.25s:
    // reply AttrOut attr mode 0o100600 uid2000 gid2001 size3 atime sec10 nsec500000000 mtime sec12 nsec250000000;
    // second SETATTR valid=ATIME with atime 7s: mtime preserved 12.25s; SETATTR ATIME_NOW|MTIME_NOW: mtime/atime > 5s; file size unchanged;
    // SETATTR missing inode -> -2; SETATTR size huge > maxInt(i64) -> -27 EFBIG.
}
test "fuse attrs: ACCESS and STATFS; xattrs EOPNOTSUPP, unsupported ENOSYS" {
    // INIT; ACCESS root mask R_OK|X_OK -> error 0; ACCESS missing -> -2;
    // STATFS -> StatfsOut len80, st.blocks>0, bsize>=512, namelen 255, bavail<=blocks, frsize>=512;
    // SETXATTR/GETXATTR/LISTXATTR/REMOVEXATTR -> error -95 (payload empty); IOCTL/FALLOCATE/READDIRPLUS -> -38.
}
```
- [ ] **Step 1: Write failing tests.**
- [ ] **Step 2: Run tests to verify fail.**
- [ ] **Step 3: Implement statfs and handlers.**
- [ ] **Step 4: Run tests and verify pass.**
- [ ] **Step 5: Commit**

```bash
git add src/types.zig src/staging.zig src/core.zig src/fuse/fs.zig src/fuse/errors.zig
git commit -m "feat: add Core statfs and FUSE setattr/access/statfs"
```

---

### Task 8: FUSE file operations, open flags, handle lifecycle

**Files:**
- Modify: `src/fuse/fs.zig`
- Test: `src/fuse/fs.zig`

**Interfaces:** add handlers:
- `OPEN`: `OpenIn` (8 bytes); `flags = in.flags`; `Core.openHandle(header.nodeid, flags)`; if `(flags & O_TRUNC) != 0` call `Core.truncate(header.nodeid, 0, now)` (idempotent with kernel SETATTR); reply `OpenOut{ .fh = handle_id, .open_flags = 0, .backing_id = 0 }`.
- `CREATE`: `CreateIn` (16) + name\0; perms = `(in.mode & 0o7777) & ~@as(u16, @intCast(in.umask))`; now; under core lock:
    * `Core.createFile(parent, name, perms, header.uid, header.gid, now)`:
       - success -> handle = `Core.openHandle(new.id, in.flags)`; reply payload = `EntryOut` for new inode followed by `OpenOut{fh=handle, open_flags=0, backing_id=0}`.
       - `AlreadyExists`: if `(in.flags & O_EXCL) != 0` return EEXIST; else `Core.lookup(parent,name)` -> id; `Core.openHandle(id, in.flags)`; if `(in.flags & O_TRUNC) != 0` `Core.truncate(id, 0, now)`; reply `EntryOut`(getattr id) + `OpenOut`.
    * Note: `O_CREAT` in flags is normal for CREATE; ignore.
- `READ`: `ReadIn` (40); `Core.getHandle(in.fh)` -> inode; requested = min(in.size, abi.MAX_READ); allocate `buf[requested]` (if 0 -> reply success empty); under core lock: `n = Core.readFile(inode, in.offset, buf, now_ns)`; reply payload `buf[0..n]`; if `n==0` success no payload (EOF).
- `WRITE`: body >= `@sizeOf(WriteIn)` + in.size; validate `in.size <= body.len - sizeof(WriteIn)` and `in.size <= MAX_WRITE` (else EINVAL); data slice; `Core.getHandle(in.fh)` -> handle/inode; offset = if (handle.flags & O_APPEND !=0) `Core.getattr(inode).size` else in.offset; under core lock: `n = Core.writeFile(inode, offset, data, now_ns)`; reply `WriteOut{ .size = @intCast(n), .padding=0 }`.
- `FLUSH`: `FlushIn`; validate fh handle exists (get inode); (Task 9 adds lock release); reply success empty.
- `FSYNC`: `FsyncIn`; handle -> inode; `Core.fsyncFile(inode)`; reply success empty.
- `RELEASE`: `ReleaseIn`; get handle info -> inode; (Task 9 adds flock release when release_flags & FUSE_RELEASE_FLOCK_UNLOCK); `Core.closeHandle(in.fh, now_ns)`; reply success empty.
- `Fs` helper `nowNs(io)` using `std.Io.Clock.real.now`.
- Tests in `src/fuse/fs.zig`:
```zig
test "fuse file ops: OPEN flags, O_APPEND, O_TRUNC, READ/WRITE offsets" {
    // TestEnv; create "f" write "hello"; Fs INIT; OPEN nodeid f O_WRONLY|O_APPEND -> fh;
    // WRITE fh offset 0 " world" -> WriteOut size6; Core file "hello world";
    // WRITE fh offset 0 "!" -> "hello world!"; READ on separate handle? open O_RDONLY handle;
    // READ offset 0 size 5 -> "hello"; READ offset 12 size5 -> "!"; READ offset 99 -> empty success;
    // OPEN same file O_RDWR|O_TRUNC -> file becomes empty; GETATTR size0.
}
test "fuse file ops: CREATE semantics and umask" {
    // CREATE "new" flags O_RDWR|O_CREAT mode 0o666 umask 0o022 -> perms 0o644; reply EntryOut + OpenOut;
    // file exists; CREATE existing without O_EXCL opens existing (returns handle; content unchanged);
    // CREATE existing with O_EXCL|O_CREAT -> -17 EEXIST; CREATE under missing parent -> -2.
}
test "fuse file ops: large writes/reads across many requests and MAX_WRITE cap" {
    // CREATE "big" O_RDWR; loop write 100 KiB chunks x3 (offset 0, 100k, 200k) -> total 300 KiB;
    // loop READ chunks 128 KiB (MAX_READ) until EOF; verify exact bytes/size; WRITE request with size > MAX_WRITE -> -22.
}
test "fuse file ops: unlink-while-open, rename-over-open, release finalization" {
    // create "x" write "abc"; OPEN handle; UNLINK "x" -> 0; LOOKUP "x" -> -2; READ handle -> "abc";
    // WRITE handle offset3 "def" -> file "abcdef"; OPEN second handle READ sees "abcdef"; RELEASE first handle -> inode alive;
    // RELEASE second -> Core.getattr inode NotFound; version dead; staging size 0; FLUSH/FSYNC success paths.
}
test "fuse file ops: archived read recall and clean-copy eviction on RELEASE" {
    // TapeEnv T1 initialized; create file "a" via Core write "hello"; seal pressure via Core/runPendingJobs while Fs exists
    // (use env.core directly, no server threads); Fs INIT; OPEN O_RDONLY fh; READ -> "hello" (recall; staged_copy1);
    // RELEASE -> Core stagingUsageBytes()==0, version archived staged_copy0; reopen/read again recalls again.
}
```
- [ ] **Step 1: Write failing tests.**
- [ ] **Step 2: Run tests to verify fail.**
- [ ] **Step 3: Implement file ops/helpers.**
- [ ] **Step 4: Run tests and verify pass.**
- [ ] **Step 5: Commit**

```bash
git add src/fuse/fs.zig
git commit -m "feat: implement FUSE file operations and handle flags"
```

---

### Task 9: Advisory POSIX/flock locks, blocking waits, and interrupts

**Files:**
- Create: `src/fuse/locks.zig`
- Modify: `src/fuse/fs.zig`, `src/fuse/server.zig` (worker concurrency), `src/root.zig` (test import)
- Test: `src/fuse/locks.zig`, `src/fuse/fs.zig`

**Interfaces:**
- `src/fuse/locks.zig`:
```zig
pub const LockType = enum(u32) { read = 0, write = 1, unlock = 2 };
pub const LockRange = struct { start: u64, end: u64, kind: LockType, pid: u32, owner: u64 };
pub const Error = error{ WouldBlock, Interrupted, OutOfMemory };
pub const Manager = struct {
    gpa: std.mem.Allocator,
    pub fn init(gpa: std.mem.Allocator) Manager;
    pub fn deinit(self: *Manager) void;
    pub fn get(self: *Manager, inode_id: u64, owner: u64, flock: bool, query: LockRange) !?LockRange;
    pub fn set(self: *Manager, inode_id: u64, flock: bool, want: LockRange, blocking: bool, cancel: ?*std.atomic.Value(bool)) Error!void;
    pub fn releaseOwner(self: *Manager, inode_id: u64, owner: u64, flock: bool) !void;
    pub fn wakeAll(self: *Manager) void;
};
```
Semantics: two independent namespaces per inode (`flock=false` POSIX fcntl locks, `flock=true` BSD flock); ranges inclusive `[start,end]`, EOF end = `std.math.maxInt(u64)`; conflict if ranges overlap and at least one is write and owners differ (owner = `lk_in.owner`; for same owner no conflict). `get`: return first conflicting lock from another owner matching namespace/overlap (with its start/end/kind/pid) or null; ignores query owner's locks. `set`: `want.kind == .unlock` removes/splits the owner's locks overlapping `[start,end]`, preserving non-overlapping pieces, wakes all waiters (cond broadcast), returns success. For read/write: first check conflicts with other owners:
  - if conflicts and `!blocking` -> `error.WouldBlock`.
  - if conflicts and blocking: loop waiting on `std.Thread.Condition` (mutex released during wait) until conflict clears or `cancel` flag is true (`std.atomic.Value(bool).load(.acquire)`); if canceled -> `error.Interrupted`; recheck conflicts. On success: trim/remove same-owner locks overlapping the requested range (split pieces outside), then insert new entry (merge adjacent same-owner same-type optional; tests shouldn't require merging but ranges semantics should hold). `releaseOwner`: remove all entries for `(inode, owner, namespace)` and broadcast. `wakeAll`: lock mutex, broadcast.
  Data structure: `std.AutoHashMapUnmanaged(u64, InodeLocks)` where `InodeLocks` has `posix: std.ArrayList(LockRange)` and `flock: std.ArrayList(LockRange)` (allocated with gpa); remove inode entry when both empty; `deinit` frees all lists/map.
- `src/fuse/fs.zig` additions:
  - Fields: `locks: locks.Manager`, `pending_mutex: std.Thread.Mutex = .{}`, `pending: std.AutoHashMapUnmanaged(u64, *std.atomic.Value(bool)) = .empty`, `destroyed: bool = false`. `Fs.init` initializes locks; `deinit` deinits locks/pending.
  - Helpers: resolve `fh` -> inode under core lock (getHandle) then release core lock; `nowNs`.
  - `GETLK`: `LkIn{fh, owner, lk, lk_flags, padding}`; inode = handle(fh); flock = (in.lk_flags & FUSE_LK_FLOCK)!=0; query `{start=lk.start,end=lk.end,kind=@enumFromInt(lk.type),pid=lk.pid,owner=in.owner}`; conflict = locks.get(...); reply `LkOut{ .lk = if conflict ... else FileLock{start=0,end=0,type=@intFromEnum(LockType.unlock),pid=0} }`; if input type unlock? GETLK query should be read/write; treat as given.
  - `SETLK` / `SETLKW`: resolve fh inode; flock flag; want from in.lk (type read/write/unlock); blocking = opcode == SETLKW and want.kind != unlock; if blocking register stack `std.atomic.Value(bool).init(false)` pointer in `pending` keyed `header.unique` under `pending_mutex` (`errdefer`/`defer` remove); call `locks.set(inode, flock, want, blocking, if blocking &token else null)`; map `WouldBlock -> -EAGAIN`, `Interrupted -> -EINTR`; reply success empty.
  - `INTERRUPT`: parse `InterruptIn{unique}`; lookup `pending` by in.unique; if found set token true and call `locks.wakeAll()`, return empty reply (no reply bytes); if not found reply `-EAGAIN` (OutHeader error=-11).
  - `FLUSH`: resolve fh inode (if getHandle fails use handle-lookup error? return 0 after? plan: if fh handle exists -> releaseOwner(inode, in.lock_owner, false); reply 0; if missing -> error.NotFound mapping ENOENT? FUSE FLUSH on revoked handle rare; use getHandle -> error); see Task 8.
  - `RELEASE`: before closeHandle, if `release_flags & FUSE_RELEASE_FLOCK_UNLOCK != 0` call `locks.releaseOwner(inode, in.lock_owner, true)` (inode from getHandle before close); then Core.closeHandle.
  - `DESTROY` / `Fs.deinit`: locks.deinit; pending should be empty; if destroyed, wakeAll? no.
  - `Fs` thread safety: pending map protected; lock manager internal mutex; `core_mutex` around Core calls; ensure no lock held while blocking wait.
  - `Server`: worker count default 4; ensure `serve` doesn't serialize workers on a global lock except reply writes; blocking SETLKW in one worker can be interrupted/released by another.
- Tests:
  - `src/fuse/locks.zig`:
```zig
test "locks: conflict matrix and range overlap" {
    // manager; inode 1 owner 10: set read [0,99] nonblocking -> ok; get(owner 20, write[50,60]) -> conflict read [0,99];
    // owner 20 set read[0,99] -> ok (read/read compatible); owner 20 set write[100,200] -> ok (no overlap);
    // owner 20 set write[99,100] nonblocking -> WouldBlock; owner 30 set write[100,200] -> WouldBlock;
    // owner 10 set write[0,99] blocking=false -> WouldBlock? same owner has read and other owner read [0,99] conflicts -> yes.
    // unlock owner 10 [0,99] -> get owner20 write[0,99] no conflict.
}
test "locks: unlock splits ranges and same-owner replace; flock separate namespace" {
    // owner10 write [0,99]; unlock [10,19] -> get owner20 read[0,9] conflict, [10,19] null, [20,99] conflict;
    // owner10 set read [0,50] replaces overlapping same-owner portion leaves [51,99] write? check get from owner20 for 55 -> conflict write,
    // for 25 -> conflict read, [10,19] still none; flock=true owner10 write[0,max] does not conflict with posix owner20 read[0,max].
    // releaseOwner(owner10, flock=false) clears posix locks & wakes; flock remains until releaseOwner flock=true.
}
test "locks: blocking SETLKW waits for unlock and supports cancel" {
    // owner10 write [0,99]; spawn thread owner20 set write[0,99] blocking=true, cancel=null; sleep briefly;
    // unlock owner10 [0,99]; join -> success (no error); then owner10 write [0,99]; spawn thread owner20 blocking with cancel token;
    // set token true + wakeAll(); join -> error.Interrupted. releaseOwner clears all.
}
```
  - `src/fuse/fs.zig`:
```zig
test "fuse locks: GETLK/SETLK/SETLKW through handles and FLUSH/RELEASE cleanup" {
    // TestEnv core; create file "f"; INIT; OPEN fh1 (owner 100 via LkIn), OPEN fh2;
    // SETLK fh1 owner100 write [0,9] -> 0; GETLK fh2 owner200 write[0,9] -> LkOut conflict type write owner? (FileLock type=1, start0,end9,pid);
    // SETLK fh2 owner200 write[0,9] nonblock -> -11 EAGAIN; GETLK query read -> conflict;
    // SETLK fh1 unlock [0,9] -> GETLK none (type=2);
    // SETLK fh1 owner100 write[0,9]; FLUSH fh1 lock_owner=100 -> releases POSIX lock -> GETLK fh2 none;
    // flock: SETLK fh1 owner100 flock write whole file (lk_flags=1, start0,end=max) -> 0; SETLK fh2 owner200 flock write -> EAGAIN;
    // RELEASE fh1 with release_flags=2 (FLOCK_UNLOCK), lock_owner=100 -> releases flock; SETLK fh2 flock write succeeds -> ok.
}
test "fuse locks: blocking SETLKW wakes when another handle unlocks; INTERRUPT cancels" {
    // Fs; file; handles fh1/fh2; fh1 owner100 SETLK write [0,9];
    // spawn thread raw SETLKW fh2 owner200 write[0,9] unique=77 -> should block; sleep tiny;
    // send SETLK unlock via fh1 -> thread gets error 0; join.
    // hold write fh1 again; spawn thread SETLKW fh2 unique=78; send INTERRUPT body unique=78 -> reply empty; thread returns -EINTR (error -4);
    // INTERRUPT unknown unique -> -11 EAGAIN.
}
```
- [ ] **Step 1: Write failing tests.**
- [ ] **Step 2: Run tests to verify fail.**
- [ ] **Step 3: Implement lock manager + Fs lock dispatch/interrupt + FLUSH/RELEASE hooks.**
- [ ] **Step 4: Run tests and verify pass.**
- [ ] **Step 5: Commit**

```bash
git add src/fuse/locks.zig src/fuse/fs.zig src/fuse/server.zig src/root.zig
git commit -m "feat: add FUSE advisory locks with blocking waits and interrupts"
```

---

### Task 10: Mounted FUSE integration tests

**Files:**
- Create: `src/fuse/integration_test.zig`
- Modify: `src/root.zig` (test import)
- Test: `src/fuse/integration_test.zig`

**Interfaces / harness:**
- Env gate: read `LTO_CHARM_FUSE_TESTS` (e.g. via `std.process.getPosix(std.testing.environ, "LTO_CHARM_FUSE_TESTS")` or libc `getenv`); if not `"1"` -> `return error.SkipZigTest`.
- `MountedEnv` helper (test-local): temp dir with `index.db`, `staging`, `library`, `mnt` paths (via `test_support.tmpPath`); optional heap `*Emulator` (always create with slots e.g. `["T1"]`, capacity large, policy default; Core opened with tape_backend if tape tests needed — simplest always with emulator, initialize T1 when needed); `core = Core.open(std.testing.io, alloc, .{...})`; chown root inode to `euid`/`egid` (`core.chown(ROOT_ID, euid, egid, now)`; maybe chmod root 0o755) so default_permissions allows current user; create mountpoint dir; `Mount.mount` -> on `error.MountUnavailable` skip; `fs = Fs.init(alloc, &core)`; `server = Server.init(alloc, &fs, &mount, 4)`; spawn `serve` thread; store serve result; teardown order: `mount.unmount()`, join serve thread, assert/capture serve result (normal shutdown), `server.deinit()`, `fs.deinit()`, `core.close()`, emulator deinit/destroy, tmp cleanup. If mount step returns MountUnavailable, cleanup and skip. Use `std.os.linux` syscalls for test ops: open/openat, read/write, pwrite/lseek, close, mkdirat, unlinkat, renameat2, symlinkat, linkat, readlinkat, fstat/newfstatat, fchmodat, getdents64, mmap/munmap/msync, fork/wait4, pipe2, fcntl/flock, ftruncate. Implement small helpers at top of test file (`openZ`, `readAll`, `writeAll`, `statPath`, `joinPath` with stack buffers; paths NUL-terminated).
- Tests:
```zig
test "fuse integration: POSIX file and directory operations through mounted FUSE" {
    // euid/egid: mkdir d (mode 0755); create d/f write "hello"; stat f: S_ISREG, size5, nlink1, uid==euid, gid==egid;
    // lseek 0/SEEK_END; rename d/f -> d/g; link d/g -> d/h (nlink2); symlink d/s -> "g"; readlink == "g";
    // readdir d contains g,h,s (and . ..? kernel synthesizes; check expected names present); chmod g 0444 -> open O_WRONLY returns EACCES;
    // chmod back 0644; unlink h/g/s; rmdir d; verify gone (ENOENT). Also mkdir existing -> EEXIST; rmdir nonempty -> ENOTEMPTY.
}
test "fuse integration: open flags, unlink-while-open, sparse files, large I/O" {
    // create o flags O_CREAT|O_RDWR|O_EXCL mode0644 -> write "abc"; close;
    // open O_CREAT|O_EXCL again -> EEXIST; open O_RDWR; write more; open O_TRUNC -> size0; close;
    // open O_RDWR|O_APPEND; write "x"; lseek 0; write "y" -> content "xy" (append after lseek);
    // open-unlink: open u O_RDWR|O_CREAT write "open"; unlink path; path lookup ENOENT; read fd "open"; write "!"; pread verify "open!";
    // close; recreate u gets new inode (fstat ino differs or works); large file: write 300 KiB via repeated write() (kernel splits <= max_write),
    // fsync, read back chunks verify content; sparse: lseek to 1 MiB, write "end", fstat size 1MiB+3, read start zeros, close.
}
test "fuse integration: mmap shared read/write and msync round-trip" {
    // create mmap.bin size 64 KiB, initialize with pattern via write; mmap(PROT_READ|PROT_WRITE, MAP_SHARED);
    // verify mapped pattern; modify bytes in map; msync(MS_SYNC); munmap; read file via read() verify modified bytes;
    // mmap PROT_READ again verify; unlink.
}
test "fuse integration: archived file recall and clean-copy eviction on close" {
    // Construct env manually (or harness pre-mount setup): tmp paths; heap emulator slots ["T1"]; Core.open with tape backend;
    // core.initializeTape("T1", now); createFile ROOT_ID "arch" + writeFile "archive me"; requestJob(.seal_pressure) +
    // runPendingJobs; assert stagingUsageBytes()==0 and version archived. THEN Mount.mount + Fs.init + Server.init +
    // spawn serve (fresh mount => empty kernel page cache).
    // open/read mounted path "arch" -> "archive me" (FUSE READ triggers tape recall); fs.lockCore():
    // stagingUsageBytes() > 0 and version staged_copy == 1; fs.unlockCore(); close fd.
    // Kernel sends FLUSH/RELEASE asynchronously after close: poll under fs.lockCore() (sleep 10ms, up to ~2s) until
    // stagingUsageBytes() == 0 and staged_copy == 0.
    // Edit: open mounted path O_RDWR, write "ARCHIVE" at offset 0, close; under fs.lockCore(): current version staged,
    // old archived version still present live; requestJob(.seal_pressure)+runPendingJobs -> new archived, old dead;
    // unlock; read mounted path returns "ARCHIVE me" (page cache may serve the edited bytes; content is the assertion).
}
test "fuse integration: advisory locks across processes (fcntl blocking and flock)" {
    // create lock file via mount; parent fd = open O_RDWR;
    // fcntl F_SETLK write [0,9] succeeds; pipe; fork child:
    //   child open same file O_RDWR; fcntl F_SETLK write [0,9] -> expect -1 EAGAIN; fcntl F_SETLKW write [0,9] blocks;
    //   parent reads byte from pipe? coordinate: child writes 't' to pipe before blocking, parent then fcntl F_UNLCK, child's F_SETLKW succeeds,
    //   child writes 'd' pipe and _exit(0); parent waitpid, reads both. Use fcntl struct flock layout (x86_64: l_type i16, l_whence i16, l_start i64, l_len i64, l_pid i32 with padding) via std.os.linux.fcntl(F_SETLK=6, F_SETLKW=7, F_UNLCK=2, F_WRLCK=1, F_RDLCK=0, F_GETLK=5).
    // flock: two separate opens in parent: flock(fd1, LOCK_EX|LOCK_NB) succeeds; flock(fd2, LOCK_EX|LOCK_NB) -> EWOULDBLOCK/EAGAIN;
    // unlock fd1; flock(fd2, LOCK_EX|LOCK_NB) succeeds. close fds.
}
```
- Test helper `skip` return `error.SkipZigTest` cleanly; cleanup defers run before skip? If `Mount.mount` returns MountUnavailable, `errdefer` cleanup tmp/core/emulator then return SkipZigTest; ensure no leaked mounts.
- [ ] **Step 1: Write failing integration tests** (with harness).
- [ ] **Step 2: Run with env var to see failures** (`LTO_CHARM_FUSE_TESTS=1 zig build test`); without env verify skip.
- [ ] **Step 3: Implement/fix discovered FUSE bugs in owning modules (do not weaken tests); adjust only protocol details as needed to match kernel behavior.**
- [ ] **Step 4: Run tests** (`zig build test` and `LTO_CHARM_FUSE_TESTS=1 zig build test`, and ReleaseSafe with env). Expected PASS; on a box without FUSE, integration tests skip cleanly.
- [ ] **Step 5: Commit**

```bash
git add src/fuse/integration_test.zig src/root.zig
git commit -m "test: add mounted FUSE integration tests"
```

---

### Task 11: FUSE/schema docs, README, and final verification

**Files:**
- Create: `docs/fuse.md`, `docs/format/index-v3.md`
- Modify: `README.md`
- Test: full suite (no new test required)

**Interfaces:** consumes all Phase 1C APIs; produces documentation.

- [ ] **Step 1: Write `docs/fuse.md`**

Document accurately against the code (read actual files before writing):
- Architecture (Fs/Server/Mount/ABI/locks/Core integration), threading model (`core_mutex`, worker pool default 4, blocking lock waits outside lock, recall holds core lock; single-server phase 1).
- FUSE protocol version/INIT negotiation values/flags, max read/write, timeouts, mount options (`default_permissions` mandatory, allow_other, max_read, fsname/subtype), root vs `fusermount3` fallback, unmount.
- Node IDs = inode IDs + generation, schema v3 monotonic inode IDs/open-handles table; stale handles cleared on open.
- Supported opcodes and semantics: lookup/getattr/setattr/access/readlink/symlink/mknod/mkdir/unlink/rmdir/rename/rename2/link/open/create/read/write/flush/fsync/release/opendir/readdir/releasedir/fsyncdir/statfs/getlk/setlk/setlkw/interrupt/forget/batch_forget/init/destroy; unsupported: xattrs EOPNOTSUPP, special file kinds EOPNOTSUPP, readdirplus/ioctl/bmap/fallocate/lseek/copy_file_range/syncfs/tmpfile/statx/poll ENOSYS.
- Open flags (`O_APPEND` size-offset atomic under core lock, `O_TRUNC`, `O_CREAT|O_EXCL`, umask, CREATE existing race), clean recall eviction on last close vs dirty staging, unlink/rename-while-open deferral/finalization, sealer exclusion.
- Locks: POSIX vs flock namespaces, inclusive ranges/EOF, conflicts, unlock splitting, SETLKW blocking/wake/interrupt EINTR, FLUSH/RELEASE cleanup, worker pool.
- mmap via page cache (no FOPEN_DIRECT_IO, MAP_SHARED writes flush via FUSE_WRITE, msync/close), sparse/hole behavior, large I/O capped by max_read/write.
- statfs reports staging filesystem capacity.
- Testing: `LTO_CHARM_FUSE_TESTS=1 zig build test` for mounted integration; skip/unavailable behavior; known limitations (phase 1 single server, no export_support, no writeback cache, recall blocks on core lock, etc.).

- [ ] **Step 2: Write `docs/format/index-v3.md`**

Document schema v3 additions: `inode_seq` (AUTOINCREMENT monotonic inode id source, seeded from max inode id; prevents nodeid/generation reuse), `open_handles` (id AUTOINCREMENT, inode_id FK ON DELETE CASCADE, flags; cleared on Core.open; transient), migration v2->v3, updated table/index/version counts, reference `docs/format/index-v2.md` for prior tables. Verify exact SQL against `src/index.zig`.

- [ ] **Step 3: Update `README.md`**

Tick a new Phase 1C progress line ("Phase 1C: FUSE layer — direct /dev/fuse, mount helper, handles, locks, mmap") and leave 1D–1E unchecked (replace the "Phase 1C–1E" line). Update Status line (Phase 1C FUSE layer implemented; SCSI/appliance remain 1D–1E). Update docs row with links to `docs/fuse.md` and `docs/format/index-v3.md` (keep other links). Add Development note: mounted FUSE integration tests run with `LTO_CHARM_FUSE_TESTS=1 zig build test` (skipped cleanly where mount unavailable). Do not rewrite unrelated sections.

- [ ] **Step 4: Final verification**

Run on this box (FUSE available):
```bash
zig fmt --check build.zig src
zig build test
zig build test -Doptimize=ReleaseSafe
LTO_CHARM_FUSE_TESTS=1 zig build test
LTO_CHARM_FUSE_TESTS=1 zig build test -Doptimize=ReleaseSafe
```
Expected: all exit 0; integration tests run (not skipped) with env set — confirm by test summary/count or report in commit notes. If any test skips due `MountUnavailable` on this box, investigate rather than assuming.

- [ ] **Step 5: Commit**

```bash
git add docs/fuse.md docs/format/index-v3.md README.md
git commit -m "docs: document FUSE layer and complete Phase 1C"
```

---

## Self-Review Notes

- Spec coverage for Plan 1C: POSIX surface §6 (ops, open flags, lseek, truncate, flush, fsync, release, mmap page cache, advisory locks), open-file behavior/unlink-while-open, clean recall eviction after last close, statfs writable staging, stable node identity (monotonic inode IDs/generation), permissions via default_permissions, direct `/dev/fuse` no libfuse, mount helper, unsupported kinds/xattrs; FUSE integration tests per §14. Export support (NFS re-export), Samba, SCSI, daemon/CLI/installer remain Plans 1D/1E (Plan 1E will validate kernel NFS export and enable `FUSE_EXPORT_SUPPORT` if needed).
- Type/signature consistency: `Core.HandleInfo/openHandle/getHandle/closeHandle`, `namespace.hasOpenHandles/finalizeUnlinkedInode`, `types.Statfs`, `Staging.statfs`, `Core.statfs`, `abi.*`, `errors.errnoFromError`, `Mount/Options`, `Fs/Reply/lockCore/handleRaw`, `Server`, `locks.Manager/LockRange/LockType` used consistently across tasks.
- Review Focus tests exist: handle lifecycle (Tasks 1, 2, 8, 10), recall/eviction (Tasks 2, 8, 10), flags/mmap/permissions (Tasks 7, 8, 10), locks/concurrency (Tasks 9, 10), protocol/mount/readdir (Tasks 3, 4, 5, 6).
