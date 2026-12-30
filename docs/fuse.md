# FUSE layer

`lto_charm` exposes the POSIX namespace and staged file contents through a
direct kernel FUSE filesystem (no libfuse dependency). This document describes
the Phase 1C implementation in `src/fuse/` and its integration with `Core`.

## Architecture

| File | Role |
|---|---|
| `src/fuse/abi.zig` | Linux FUSE kernel ABI mirror of `/usr/include/linux/fuse.h` (kernel protocol 7.45, negotiated minor 31). `extern struct` layouts match the x86_64 C ABI, with compile-time size/offset tests. |
| `src/fuse/errors.zig` | Linux errno constants and `errnoFromError`, mapping Zig error sets to reply error numbers (negated in `OutHeader.error`). |
| `src/fuse/mount.zig` | `Mount` and `Options`: direct `/dev/fuse` mount when euid is 0, otherwise `fusermount3` via `_FUSE_COMMFD` SCM_RIGHTS fd passing; unmount helper. |
| `src/fuse/fs.zig` | `Fs` request dispatcher: parses `InHeader`, negotiates `INIT`, maps supported opcodes to `Core` calls under `core_mutex`, builds replies, and owns the in-memory lock manager. |
| `src/fuse/locks.zig` | `Manager`: in-memory advisory POSIX (`fcntl`) and BSD `flock` locks with blocking `SETLKW`, wakeups, and interrupt cancellation. |
| `src/fuse/server.zig` | `Server`: reads `/dev/fuse` into a bounded request pool and dispatches requests to a worker thread pool, writing replies under a write mutex. |
| `src/fuse/integration_test.zig` | Mounted kernel-FUSE integration tests (env-gated). |

`Fs` owns a pointer to a `Core` (index, staging, optional tape engine). All
namespace, handle, staging, recall, and seal-related state lives in `Core`;
the FUSE layer adds protocol encoding, per-request locking, and advisory locks.
`Server` drives `Mount.file` and calls `Fs.handleRaw` for each request.

## Threading model

- The `Server` spawns a worker pool (default 4 workers; `Server.init` clamps
  the count to at least 1) and one reader loop on the calling thread.
- The reader allocates a buffer of `abi.MAX_REQUEST` bytes (`MAX_WRITE` +
  `InHeader` + `WriteIn` = 131152 bytes), reads requests from `/dev/fuse`,
  copies each request, and appends it to a FIFO queue. Workers pop requests
  under a queue mutex/condition and handle them concurrently.
- Replies are written to `/dev/fuse` under `write_mutex`, so reply bytes from
  different workers are never interleaved. A reply write that fails with
  `ENODEV`/`EBADF`/`ENOENT` (kernel aborted the connection or removed the
  request during unmount) is treated as a clean shutdown; other write failures
  stop the server.
- `Fs` uses Zig 0.17.1 `std.Io.Mutex`/`std.Io.Condition` (not
  `std.Thread.Mutex`/`Condition`). Every `Core` access is serialized by
  `Fs.core_mutex` (`lockCore`/`unlockCore`), acquired uncancelably via
  `std.Io.Threaded.mutexLockUncancelable`.
- Blocking `SETLKW` waits happen in `locks.Manager` on its own mutex and
  condition, **outside** `core_mutex`. A worker resolves the handle under the
  core lock, releases it, then blocks in the lock manager, so other workers can
  continue serving requests while a waiter sleeps. A blocked waiter still
  occupies one worker thread.
- Long operations such as tape recall run synchronously inside a worker while
  holding `core_mutex`. A recall on an archived file therefore stalls every
  other FUSE request until the recall completes (see Known limitations).
- `Fs.initialized` and `Fs.destroyed` are `std.atomic.Value(bool)` atomics.
  Non-`INIT` requests before `INIT` return `-EIO`; `DESTROY` sets `destroyed`
  and the server stops after replying.
- Phase 1C is a single-server design: one `Fs`/`Server` per mount, with no
  multi-server coordination. The Phase 1E daemon serializes maintenance and
  control-API operations with FUSE workers through `Fs.lockCore()` /
  `Fs.unlockCore()`; any other sealer/maintenance caller must do the same (or
  otherwise serialize with `core_mutex`).

## Protocol and INIT

`abi.zig` mirrors kernel header 7.45 and negotiates `PROTOCOL_MINOR = 31`.

- `INIT` requires at least 8 body bytes (otherwise `-EINVAL`); the request is
  copied into a zero-filled `InitIn` (`min(body.len, 64)` bytes).
- `in.major` must be `7`; any other major version returns `-EIO`.
- Reply `InitOut` (zeroed first, then set):
  - `major = 7`
  - `minor = min(in.minor, 31)`
  - `max_readahead = min(in.max_readahead, 128 KiB)`
  - `flags = (FUSE_POSIX_LOCKS | FUSE_FLOCK_LOCKS | FUSE_EXPORT_SUPPORT) &
    in.flags` (`1 << 1`, `1 << 4`, and `1 << 10`; `(1<<1)|(1<<4)|(1<<10) =
    1042`; no writeback cache, `DONT_MASK`, `ATOMIC_O_TRUNC`, or other
    capability flags are enabled). `FUSE_EXPORT_SUPPORT` advertises that the
    filesystem can be NFS-exported by the kernel `nfsd` server; live export
    also requires the kernel `nfsd` export path and an `allow_other` mount so
    `nfsd`/Samba can access files as other users.
  - `max_background = 16`, `congestion_threshold = 12`
  - `max_write = 128 KiB` (`abi.MAX_WRITE = 131072`)
  - `time_gran = 1` (nanosecond granularity)
  - `max_pages`, `map_alignment`, `flags2`, `max_stack_depth`, and
    `request_timeout` remain zero.
- Maximum read/write payload is 128 KiB (`MAX_READ = MAX_WRITE = 131072`).
  `READ` and `READDIR` cap requested sizes at `MAX_READ`; `WRITE` rejects
  payloads larger than `MAX_WRITE` with `-EINVAL`.
- Attribute and entry validity timeouts are always **0** (`entry_valid`,
  `attr_valid`, and their `_nsec` fields). The kernel revalidates every
  lookup/getattr instead of caching attributes.
- Replies are `OutHeader{ len, error, unique }` plus payload. Success uses
  `error = 0`; failures use `error = -errno`. Requests shorter than
  `InHeader` return `error.BadRequest` from `handleRaw` (treated as a fatal
  server error); a header `len` smaller than `InHeader`/larger than the read
  bytes, or malformed bodies, return `-EINVAL`.
- `FORGET` and `BATCH_FORGET` are accepted with no reply bytes and no state
  change (the server does not track lookup counts). `DESTROY` replies with an
  empty success payload and marks the filesystem destroyed.

## Mounting and unmounting

`Mount.Options`:

| Field | Default | Meaning |
|---|---|---|
| `allow_other` | `false` | Adds `allow_other` mount option when true. |
| `default_permissions` | `true` | **Mandatory** in Phase 1C; `false` returns `error.UnsupportedOption` from both `Mount.mount` and `buildOptions`. |
| `max_read` | `128 * 1024` | Kernel `max_read` mount option. |
| `fsname` | `"lto_charm"` | Source/`fsname` string. |
| `subtype` | `"lto_charm"` | Filesystem subtype (`fuse.<subtype>` / `subtype=` option); `null` omits it. |

`Mount.mount` resolves the mount point with `realPathFileAlloc`, verifies it is
a directory (`error.NotDir` otherwise), then chooses a path based on
`linux.geteuid()`:

- **Root (euid 0) — direct mount:** opens `/dev/fuse` read/write with
  `CLOEXEC`. Open failures with `ENOENT`/`EACCES` return `error.MountUnavailable`;
  other failures return `error.MountFailed`. It calls `mount(2)` with source
  `fsname`, fstype `fuse` (or `fuse.<subtype>`), flags `MS_NOSUID | MS_NODEV`,
  and kernel data `fd=<fd>,rootmode=40000,user_id=<euid>,group_id=<egid>,default_permissions[,allow_other],max_read=<n>`.
- **Unprivileged — `fusermount3` helper:** locates `/usr/bin/fusermount3` then
  `/bin/fusermount3`; if neither exists returns `error.MountUnavailable`.
  It builds the `-o` string
  `subtype=<subtype>,fsname=<fsname>,default_permissions[,allow_other],max_read=<n>`,
  creates a Unix socketpair, forks, and execs
  `fusermount3 -o <opts> -- <mount_point>` with `_FUSE_COMMFD=<child_fd>` in
  the environment. The parent receives the `/dev/fuse` fd over `SCM_RIGHTS`
  with `recvmsg` and waits for the helper to exit 0.

`Mount.unmount` is idempotent and safe to call more than once. It records
whether the helper was used: if so it runs `fusermount3 -u <mount_point>`
(fork/exec, ignoring failure); otherwise it calls
`umount2(path, MNT_DETACH)`. It then closes the `/dev/fuse` fd, frees the
mount-point string, and resets the fields. Unmounting causes pending
`/dev/fuse` reads to return `ENODEV`, and in-flight reply writes that race
teardown fail with `ENODEV`/`EBADF`/`ENOENT` and are ignored.

## Node IDs, generations, and schema v3

FUSE node IDs are inode IDs (`nodeid = inode.id`), with root `ROOT_ID = 1`.
`EntryOut` carries `nodeid = inode.id` and `generation = inode.generation`
(the `inodes.generation` column, currently always `1`). `Attr.ino` is also the
inode ID.

Schema v3 (see [index-v3.md](format/index-v3.md)) guarantees node identity
stability across deletes:

- `inode_seq` is an `AUTOINCREMENT` allocator; new inode IDs are strictly
  monotonic and never reused, even after deletion. Combined with the
  generation field this prevents stale kernel node IDs from aliasing a new
  file.
- `open_handles` stores each open file handle as `(id AUTOINCREMENT,
  inode_id, flags)`. The AUTOINCREMENT `id` is returned as the FUSE `fh`.
  `flags` preserves the Linux open flags (notably `O_APPEND`) for later
  `WRITE`/`RELEASE` operations.
- Open handles are process-local state; `Core.open` runs
  `DELETE FROM open_handles` and reconciles stale handle state: zero-link
  inodes left by unlink/rename-while-open are finalized (all versions dead,
  inode deleted, staging blobs removed), and leftover disposable clean recall
  copies (`state = archived`, `staged_copy = 1`) are evicted. Linked staged
  (dirty) versions and recovery scratch blobs are preserved. Reconciliation is
  idempotent across repeated reopens.

## Supported opcodes and semantics

Supported opcodes (the dispatcher returns `-ENOSYS` for any other opcode):

| Opcode | Semantics |
|---|---|
| `LOOKUP` (1) | Looks up `name` in `header.nodeid` directory; returns `EntryOut` (zero validity timeouts). `.` resolves to the directory itself and `..` to its parent (root's parent is root) via `Core.lookup`; this supports kernel `nfsd` export lookups together with `FUSE_EXPORT_SUPPORT`. |
| `GETATTR` (3) | Body may be empty or a `GetattrIn`; uses `header.nodeid`, ignores `fh`; returns `AttrOut`. |
| `SETATTR` (4) | Requires `SetattrIn`. Applies `FATTR_MODE` (mode & `0o7777`), `FATTR_UID`/`FATTR_GID`, `FATTR_SIZE` (truncate), and `FATTR_ATIME`/`FATTR_MTIME` (including `*_NOW`); ignores `FATTR_FH`/`FATTR_CTIME`; returns fresh `AttrOut`. |
| `ACCESS` (34) | Optional `AccessIn` body; verifies the inode exists (`ENOENT` otherwise). Permission enforcement is done by the kernel via `default_permissions`; this handler does not evaluate mode bits. |
| `STATFS` (17) | Returns `StatfsOut` from `Core.statfs()` (staging filesystem capacity); `namelen = 255`. |
| `READLINK` (5) | Returns the symlink target bytes as payload. |
| `SYMLINK` (6) | Body `name\0target\0`; creates a symlink owned by `header.uid`/`header.gid` with mode `0o777`; returns `EntryOut`. |
| `MKNOD` (8) | `MknodIn` + `name\0`. Supports regular files only (`mode & S_IFMT` is `0` or `S_IFREG`); creates with `(mode & 0o7777) & ~umask`; other kinds (FIFO/socket/device) return `-EOPNOTSUPP`. Returns `EntryOut`; `rdev` ignored. |
| `MKDIR` (9) | `MkdirIn` + `name\0`; permissions `(mode & 0o7777) & ~umask`; owner from header; returns `EntryOut`. |
| `UNLINK` (10) | `name\0`; removes a non-directory entry; returns empty success. |
| `RMDIR` (11) | `name\0`; removes an empty directory; returns empty success. |
| `RENAME` (12) | `RenameIn` (`newdir`) + `oldname\0newname\0`; returns empty success. |
| `RENAME2` (45) | `Rename2In` + two NUL-terminated names; only flags `0` and `RENAME_NOREPLACE` are accepted (`NOREPLACE` checks the target does not exist under the core lock). Any other flags (`RENAME_EXCHANGE`, `RENAME_WHITEOUT`, unknown) return `-EINVAL`. |
| `LINK` (13) | `LinkIn` (`oldnodeid`) + new `name\0` in `header.nodeid` directory; returns `EntryOut` for the linked inode. |
| `OPEN` (14) | `OpenIn`. If `O_TRUNC` is set, truncates the inode to 0 before creating the handle (a failed truncate leaves no handle). `Core.openHandle` accepts regular files only (`IsDir` -> `-EISDIR`; symlink -> `-EINVAL`). Returns `OpenOut{ fh, open_flags=0, backing_id=0 }`. |
| `CREATE` (35) | `CreateIn` + `name\0`; permissions `(mode & 0o7777) & ~umask`; type bits in `mode` are ignored and this always creates a regular file. Creates the file and opens a handle, or opens an existing entry (details below). Returns `EntryOut` followed by `OpenOut`. |
| `READ` (15) | `ReadIn`. Resolves `fh` to its inode, clamps size to `MAX_READ`, reads up to EOF via `Core.readFile` (triggering recall of an archived version), returns bytes (empty at/past EOF). |
| `WRITE` (16) | `WriteIn` + data. Validates `size <= body_remaining` and `size <= MAX_WRITE` (`-EINVAL` otherwise). `O_APPEND` handles use the current inode size as offset, computed under the same `core_mutex` acquisition as the write. Returns `WriteOut{ size }`. |
| `FLUSH` (25) | `FlushIn`; validates `fh`; releases all POSIX locks held by `lock_owner` on that inode (flock namespace untouched); returns empty success. |
| `FSYNC` (20) | `FsyncIn`; validates `fh`; calls `Core.fsyncFile`. A staged version must have authoritative blob size >= logical size (`StagingDataMissing` otherwise), then the blob and staging directory are synced; archived clean recalls sync the existing blob if present; returns empty success. |
| `RELEASE` (18) | `ReleaseIn`. If `release_flags & FUSE_RELEASE_FLOCK_UNLOCK`, releases `lock_owner`'s BSD flock locks on that inode; then `Core.closeHandle` (eviction/finalization below). Returns empty success. If the handle no longer exists, `-ENOENT`. |
| `OPENDIR` (27) | Optional `OpenIn` body; verifies the inode is a directory (`-ENOTDIR` otherwise); returns `OpenOut{ fh=0, open_flags=0, backing_id=0 }` (directories have no handle rows). |
| `READDIR` (28) | `ReadIn`. Re-reads entries sorted by name, treats `offset` as the entry index, and emits 8-byte-aligned `fuse_dirent` records (`ino`, `off = index+1`, `namelen`, `type` = `DT_REG`/`DT_DIR`/`DT_LNK`) up to `min(size, MAX_READ)`. If entries remain but none fit, returns `-EINVAL`. Does not synthesize `.`/`..`. |
| `RELEASEDIR` (29) | No-op; returns empty success. |
| `FSYNCDIR` (30) | Optional `FsyncIn` body; no-op; returns empty success. |
| `GETLK` (31) | `LkIn`; returns conflicting lock (start/end/type/pid) from the selected namespace, or `F_UNLCK` with zeroed fields if none. |
| `SETLK` (32) | `LkIn`; non-blocking lock set/unlock; returns `-EAGAIN` on conflict. |
| `SETLKW` (33) | `LkIn`; blocking lock set (`unlock` is non-blocking); waits until acquired or interrupted (`-EINTR`). |
| `INTERRUPT` (36) | `InterruptIn{ unique }`; if request `unique` is a registered blocked `SETLKW`, marks it interrupted and wakes waiters (sends no reply bytes, like `FORGET`). If no pending request matches, replies `-EAGAIN`. |
| `FORGET` (2) / `BATCH_FORGET` (42) | Accepted with no reply bytes; no lookup-count state. |
| `INIT` (26) | Negotiation described above. |
| `DESTROY` (38) | Empty success reply; sets `destroyed`; server stops. |

Explicitly unsupported:

- **xattrs:** `SETXATTR` (21), `GETXATTR` (22), `LISTXATTR` (23), and
  `REMOVEXATTR` (24) return `-EOPNOTSUPP`.
- **Special file kinds:** `MKNOD` with a non-regular file type (FIFO, socket,
  character/block device, or any `S_IFMT` other than `S_IFREG`) returns
  `-EOPNOTSUPP`; the namespace only has file, dir, and symlink kinds. `CREATE`
  does not check `S_IFMT` and masks the mode to `0o7777`, so type bits (e.g. a
  FIFO bit pattern) are ignored and it creates a regular file.
- **Other opcodes** fall through to the dispatcher default and return
  `-ENOSYS`: `READDIRPLUS` (44), `IOCTL` (39), `BMAP` (37), `POLL` (40),
  `FALLOCATE` (43), `LSEEK` (46), `COPY_FILE_RANGE` (47), `SYNCFS` (50),
  `TMPFILE` (51), `STATX` (52), and any opcode not listed above.

Error mapping (`errors.errnoFromError`) converts Core/tape errors to errno:
`NotFound`/`JobNotFound` -> `ENOENT`; `AlreadyExists` -> `EEXIST`;
`NotDir`/`IsDir`/`NotEmpty` -> `ENOTDIR`/`EISDIR`/`ENOTEMPTY`; `NotSymlink`,
`NotFile`, `InvalidName`, `InvalidArgument` -> `EINVAL`; `NameTooLong` ->
`ENAMETOOLONG`; `NotSupported` -> `EOPNOTSUPP`; `TooLarge`/`FileTooBig` ->
`EFBIG`; `OutOfMemory` -> `ENOMEM`; `NoSpaceLeft`/`DiskQuota`/`Full` ->
`ENOSPC`; `ReadOnly` -> `EROFS`; `AccessDenied`/`PermissionDenied` ->
`EACCES`; `WouldBlock` -> `EAGAIN`; `Interrupted` -> `EINTR`; tape/checksum/
internal errors map to `EIO`. Caller uid/gid/pid from `InHeader` are used only
for ownership of newly created inodes (`CREATE`, `MKDIR`, `MKNOD`, `SYMLINK`).

## Open flags, CREATE races, and handle lifetime

- **`O_TRUNC`:** `OPEN` truncates via `Core.truncate` before inserting the
  handle row. `CREATE` on an existing file also truncates when `O_TRUNC` is
  set. Archived files are recalled and promoted to a new staged version by
  `Core.truncate`.
- **`O_APPEND`:** the flags are stored in `open_handles.flags`. On `WRITE`,
  the offset is `Core.getattr(inode).size` instead of `WriteIn.offset`, read
  under the same `core_mutex` critical section that performs the write, so
  concurrent appending writes on the server are atomic with respect to each
  other.
- **`O_CREAT | O_EXCL` / CREATE race:** `CREATE` runs `createFile` under
  `core_mutex`. If creation succeeds, a handle is opened for the new inode.
  If it fails with `AlreadyExists`, then under the same lock: with `O_EXCL`
  the error propagates as `EEXIST`; without `O_EXCL` the existing inode is
  looked up, truncated if `O_TRUNC` is set, and opened. Because the lookup and
  create are serialized by `core_mutex`, there is no create/open race between
  workers in the single server.
- **Umask:** `MKNOD`, `MKDIR`, and `CREATE` compute
  `(mode & 0o7777) & ~umask` from the FUSE request body (the kernel also
  applies umask through the request; `FUSE_DONT_MASK` is not negotiated).
  `SYMLINK` always uses mode `0o777`.
- **Mode flags / access:** `OPEN` does not reject `O_WRONLY` or `O_RDWR`
  based on inode mode; the kernel enforces read/write permission via
  `default_permissions` before sending requests. The FUSE layer itself does
  not track access modes on handles.

### Last-close cleanup: clean recall vs dirty staging

`Core.closeHandle` deletes the `open_handles` row in its own transaction,
then checks the remaining handle count for that inode. If handles remain, it
returns. On the **last close**:

- If the inode has `nlink = 0` (unlinked/overwritten while open), the inode
  is finalized: all its versions are marked `dead` (`staged_copy = 0`), the
  inode row is deleted, and all of its version staging blobs are removed
  after the transaction commits.
- Otherwise, if the inode is a regular file whose current version is
  `archived` with `staged_copy = 1` (a clean recall copy), the handler clears
  `staged_copy` in a transaction and removes the staging blob. This is a
  clean recall eviction: recalled data is not kept as a read cache.
- A **dirty** staged version (`state = staged`) is never evicted by close;
  its blob stays in staging for sealing. Sealing is done by the tape engine's
  seal jobs, not by the FUSE close path.

The handle deletion commits even if the follow-up eviction/finalization step
fails; stale handle rows are also cleared on the next `Core.open`.

### Unlink / rename-while-open, deferral and finalization

Unlink and rename-overwrite of a file that still has open handles do not
destroy its data immediately:

- In `namespace.unlink`, when the last directory link is removed and
  `hasOpenHandles(inode)` is true, the directory entry is removed and the
  inode is kept with `nlink = 0` (and `ctime` updated). Versions and staging
  remain intact; the existing open handle continues to read and write the
  data. The path is gone (`LOOKUP` returns `ENOENT`).
- The same deferral applies to the overwritten target of `namespace.rename`
  when the target loses its last link while open. The renamed source takes
  the path while the old target inode survives under `nlink = 0` until its
  handles close.
- When `nlink = 0` and the last handle closes, `Core.closeHandle` calls
  `namespace.finalizeUnlinkedInode` (marks all versions `dead`,
  `staged_copy = 0`, deletes the inode) and removes all of its version staging
  blobs after commit. If the process dies before the last close, the next
  `Core.open` performs the same finalization. Recreating the same path
  allocates a fresh monotonic inode ID.
- If no handles are open at unlink/rename time, the inode and its versions
  are marked dead/deleted immediately, and the staging blob is removed after
  the namespace transaction commits.

### Sealer exclusion

The tape engine's `querySealCandidates` excludes inodes with any row in
`open_handles`:

```sql
AND NOT EXISTS (SELECT 1 FROM open_handles oh WHERE oh.inode_id = i.id)
```

So a staged file that is open through FUSE is not selected for
pressure/idle sealing, and `hasIdleStaged` also ignores it, until the last
handle is closed. This keeps seal/recall from racing with an active writer.
The FUSE server does not run seal/maintenance jobs itself; callers must
serialize maintenance with FUSE operations (e.g. via the same core lock) in
addition to the open-handle filter.

## Advisory locks

`locks.Manager` is an in-memory lock table keyed by `inode_id`, with two
independent namespaces per inode:

- **POSIX (`fcntl`) locks:** requests without `FUSE_LK_FLOCK`
  (`lk_flags & 1 == 0`). Released on `FLUSH` for `lock_owner` in the POSIX
  namespace.
- **BSD `flock` locks:** requests with the `FUSE_LK_FLOCK` bit
  (`lk_flags & 1`). Released on `RELEASE` when
  `release_flags & FUSE_RELEASE_FLOCK_UNLOCK` is set.

(Note: `LkIn.owner` is the FUSE lock owner; `FileLock.pid` is reported back
in `GETLK` conflicts.)

- Ranges are **inclusive** `[start, end]`; `end = maxInt(u64)` represents
  EOF. Overlap uses `a.start <= b.end and b.start <= a.end`, so
  boundary-touching ranges conflict.
- Conflict rule: different owners conflict if ranges overlap and the new
  request is a write or the existing lock is a write. Read/read is compatible;
  same-owner locks never conflict.
- Replacing/splitting: any same-owner overlapping range is trimmed by
  `removeOverlap`; when a new lock or unlock cuts the middle out of an
  existing same-owner lock, the existing range splits into up to two pieces
  (`[start, cut_start-1]` and `[cut_end+1, end]`). Setting a new same-owner
  lock first removes the overlapping portion and then inserts the new range.
- `GETLK`: returns the first conflicting lock from the requested namespace
  (including its start/end/type/pid) or a cleared `LkOut` with type `F_UNLCK`
  (`F_RDLCK=0`, `F_WRLCK=1`, `F_UNLCK=2`).
- `SETLK` (non-blocking): on conflict returns `error.WouldBlock` ->
  `-EAGAIN`; never waits.
- `SETLKW` (blocking): `unlock` requests are treated non-blocking. For a lock
  request, `Fs.handleSetlk` registers a per-request atomic cancel token keyed
  by the request `unique` id in `Fs.pending` (under `pending_mutex`), then
  uses the lock manager's condition variable in the direct `Fs.handleRaw`
  path; the server uses `Fs.handleRawDeferred`, which registers a deferred
  `LockWaiter` and returns an empty reply without occupying a worker thread.
  `Fs.resolveLockWaiters` retries waiters after lock state changes or
  interrupt, granting at most one reply per request; cancelled waiters get one
  `-EINTR` reply. Deferred waiters never consume worker threads, so one or
  four workers can all be blocked on `SETLKW` while unrelated I/O, unlock,
  interrupt, flush, release, and shutdown still progress.
- `INTERRUPT`: looks up `InterruptIn.unique` in `Fs.pending`; if present,
  sets the cancel token, wakes direct waiters, and resolves deferred waiters
  (queuing exactly one `-EINTR` reply for the interrupted `SETLKW`); on
  success `INTERRUPT` itself sends no reply bytes. If nobody is pending for
  that request id, replies `-EAGAIN`.
- Locking is advisory only: it does not block `READ`/`WRITE` in the server.
  Blocking waits never hold `core_mutex`; server-side deferred waiters are
  bounded structures (no thread per waiter). On server shutdown,
  `Fs.cancelAllLockWaiters` marks all waiters cancelled and the server writes
  one `-EINTR` reply per waiter before joining workers.
- Lock state is in memory only, lost on unmount/restart; the kernel normally
  sends `FLUSH`/`RELEASE` (or owner cleanup) to remove locks when files are
  closed or processes exit.
- `SETLK`/`SETLKW`/`GETLK` resolve `fh` to `inode_id` first (under a short
  `core_mutex` acquisition); `Manager.releaseOwner` is called by `FLUSH`
  (POSIX) and `RELEASE` (flock).

## Memory mapping, sparse files, and I/O sizes

- Opening a file returns `open_flags = 0`: no `FOPEN_DIRECT_IO` and no
  `FOPEN_KEEP_CACHE`. The kernel therefore uses the normal FUSE page cache.
  `mmap(MAP_SHARED)` of an open file maps those cached pages; page faults are
  satisfied by FUSE `READ` requests, and dirty shared pages are written back
  as FUSE `WRITE` requests (on writeback pressure, `msync(MS_SYNC)`, or
  `munmap`/close). `fsync`/`msync` flows through FUSE `FSYNC`, which syncs the
  staging blob and staging directory. `MAP_PRIVATE` modifications stay
  private to the mapping. This is the kernel page cache of the FUSE file, not
  an HDD read cache.
- Sparse files: staging blobs are ordinary files written positionally;
  seeking past EOF and writing, or `truncate` to a larger size, leaves holes
  that read as zero bytes. `Core.readFile` zeroes the read buffer, returns 0
  past EOF, and clamps reads to the inode's logical size. Logical size is
  stored in the index; holes are not materialized as zero bytes in the
  staging blob.
- Large I/O: the kernel splits larger user reads/writes into requests capped
  at `MAX_READ`/`MAX_WRITE` (128 KiB). `READ` returns short payloads at EOF or
  when the server clamps the request; `WRITE` rejects requests above 128 KiB
  with `-EINVAL`; the server read buffer is `MAX_REQUEST` (131152 bytes).
- `READDIR` payloads are also capped at `min(request size, MAX_READ)` and emit
  8-byte-aligned directory entries.

## statfs

`STATFS` calls `Core.statfs`, which delegates to `Staging.statfs`. Staging
runs `fstatfs` on its open staging-root directory fd and reports the
underlying staging filesystem's `blocks`, `bfree`, `bavail`, `files`,
`ffree`, `bsize`, and `frsize` in `types.Statfs`. `Fs` fills `Kstatfs` with
those values, sets `namelen = 255`, and zeroes padding/spare fields. The
writable capacity reported is therefore the staging filesystem's capacity,
not the tape library's remaining capacity.

## Testing

Mounted integration tests are opt-in and gated by the environment variable
`LTO_CHARM_FUSE_TESTS`:

```sh
LTO_CHARM_FUSE_TESTS=1 zig build test
LTO_CHARM_FUSE_TESTS=1 zig build test -Doptimize=ReleaseSafe
```

- Gated tests (in `integration_test.zig`, plus the mount/unmount test in
  `mount.zig` and the server mount/stat/unmount test in `server.zig`) return
  `error.SkipZigTest` when `LTO_CHARM_FUSE_TESTS` is not exactly `"1"`.
- With the variable set, a mount attempt that fails with
  `error.MountUnavailable` (no usable `/dev/fuse` access and no
  `fusermount3` helper) also returns `error.SkipZigTest` cleanly. Tests mount
  temporary directories, spawn `Server` on a serve thread, exercise the real
  kernel FUSE client (POSIX operations, open flags/unlink-while-open/sparse/
  large I/O, mmap round-trip, archived recall/eviction, cross-process advisory
  locks), then unmount and join the server thread.
- Without the variable, the normal suite runs all unit tests and skips the
  mount-dependent tests.

## Known limitations

- Phase 1C is a single server/process design (`Fs` + `Server` per mount); the
  Phase 1E daemon (`ltocharmd`) adds the maintenance loop, control API, and
  CLI and serializes its Core/backend access with `Fs.lockCore()`; there is no
  multi-server coordination. Any other sealer/maintenance caller must not run
  concurrently with `Fs` without the same synchronization.
- `FUSE_EXPORT_SUPPORT` is negotiated and `.`/`..` LOOKUPS are supported, so
  the kernel NFS server can re-export the FUSE mount. Live kernel `nfsd`
  export on target kernels is a manual acceptance item (see
  [acceptance.md](acceptance.md)) and requires `allow_other`; a userspace NFS
  server is not included.
- No writeback cache, no `ATOMIC_O_TRUNC`, no `DONT_MASK`, no `POSIX_ACL`,
  no xattrs/ACLs. Attribute/entry caches have zero timeout, so every
  lookup/getattr goes to the server.
- `READ`/`WRITE` and namespace operations are serialized under one
  `core_mutex`. A tape recall (or a slow staging/tape operation) holds that
  mutex for its duration and blocks all other FUSE requests, including
  unrelated metadata operations. Recall is synchronous inside the request
  worker.
- A blocking `SETLKW` occupies one worker thread while waiting; with the
  default four workers, four blocked lock requests can tie up all workers.
  Every opcode — including unlock `SETLK`, `SETLKW`, and `INTERRUPT` — goes
  through the same FIFO worker queue with no out-of-band dispatch path, so
  once all four workers are blocked in `SETLKW`, neither unlock nor
  `INTERRUPT` can be processed and the mount wedges until unmount. Waiter
  wakeups on unlock/interrupt only happen if a worker is free to run those
  requests; there is no server-side request timeout.
- Lock state is in-memory only, advisory, and not shared across mounts or
  persisted across restarts; there is no deadlock detection.
- xattrs are rejected with `-EOPNOTSUPP`; unsupported opcodes
  (`READDIRPLUS`, `IOCTL`, `LSEEK`, `FALLOCATE`, `COPY_FILE_RANGE`, `STATX`,
  `SYNCFS`, `TMPFILE`, `BMAP`, `POLL`) return `-ENOSYS`; special file types
  are rejected by `MKNOD` with `-EOPNOTSUPP` (but `CREATE` ignores `S_IFMT`
  and creates a regular file). See the opcode and special-kind notes above.
- `READDIR` does not synthesize `.` and `..`; it returns stored directory
  entries sorted by name.
- Stale `open_handles` rows from a killed process are cleared on the next
  `Core.open`, which also finalizes zero-link inodes and evicts disposable
  clean recalls; in-flight handles cannot survive a restart and linked dirty
  staged data is preserved.
- `inodes.generation` is always `1`; node-id reuse is prevented by the
  monotonic `inode_seq` allocator rather than generation bumps. Handles are
  per-process and `open_handles` is transient state, not durable metadata.
