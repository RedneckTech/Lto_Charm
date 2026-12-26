# Phase 1A: Core Foundation Implementation Plan (lto_charm)

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build the tested, hardware-free foundation of `lto_charm`: a Zig 0.17.1 library with a vendored SQLite WAL index, a POSIX metadata namespace, and ZFS-shaped staging blobs.

**Architecture:** `Core` owns an `Index` (SQLite database on the SSD path) and a `Staging` store (opaque blobs in a directory that production mounts from ZFS). `namespace.zig` holds POSIX metadata rules and SQL transitions; `core.zig` adds file data operations over staging blob files keyed by version id. No FUSE, SCSI, daemon, or networking in this plan.

**Tech Stack:** Zig 0.17.1 (`std.Io` APIs only), vendored SQLite 3.46.1 amalgamation compiled into the module, GPL-3.0.

**Spec:** `docs/superpowers/specs/2026-12-25-lto-charm-design.md`

## Global Constraints

- Zig **0.17.1** exactly. Use `std.Io` (`std.testing.io` in tests), `std.array_list.Managed`/unmanaged `std.ArrayList` correctly, `std.heap.DebugAllocator`; never pre-0.17 `std.io`/`std.fs.cwd()` examples. Reference: `/home/jpfeiff/ai/references/zig/NOTES.md`.
- Do not add libfuse, vendor tape tools, or any third-party Zig package. Only vendored SQLite 3.46.1.
- SQLite: `journal_mode=WAL`, `synchronous=FULL`, `foreign_keys=ON`, `busy_timeout=5000` on every connection.
- `mode` stores permission bits only (0..0o7777); file kind is the separate `kind` column. Timestamps are signed 64-bit nanoseconds supplied by the caller (`now_ns`) so tests are deterministic.
- Name rules: valid names are 1..255 bytes, no `/` or NUL, and not `.` or `..` for creation/unlink/link/rename targets. `lookup` accepts `.` and `..` as special names.
- Sizes/offsets must fit in `i64`; any offset + length or size exceeding `std.math.maxInt(i64)` returns `error.TooLarge` with no state change.
- Staging is opaque to `Core`: it must work on a plain directory for tests and a ZFS dataset path in production. Blob file name is the decimal version id under the staging root.
- When a file version becomes dead (last link removed, or overwritten by `rename`), set `versions.state = dead`, remove its staging blob, and leave the `versions` row in place with `inode_id = NULL` (Plan 1B needs dead rows for tape-space accounting). Never delete dead rows in this plan.
- Keep operations transactional: every multi-statement namespace mutation runs in one SQLite transaction and rolls back on error. Staging blob deletion happens only after the transaction commits.
- No `fixed`/`TBD` steps. Run `zig build test` after every task; commit after every task.
- Formatting is enforced with `zig fmt --check build.zig src`; CI also runs `zig build test` in Debug and ReleaseSafe. All Plan 1A tests use temp directories and need no hardware, root, or network.
- Commits use the messages given in each task's final step.

## Review Focus

These are the inputs/failure modes most likely to bite, and each has a test in the owning task:

1. **Sparse and boundary file I/O** — writes beyond EOF, truncate grow/shrink, holes reading as zeros, reads capped at inode size even if the blob has extra bytes, and offsets/sizes above `i64` range (Task 8).
2. **Name edge cases** — 255-byte valid name, 256 rejected, slash/NUL/empty/`.`/`..` rejected where they are ordinary names, while `lookup(".")`/`lookup("..")` resolve (Tasks 6, 7).
3. **Rename matrix** — overwrite file, file over dir / dir over file, empty vs non-empty target dir, moving a dir into its own subtree, same-file hard-link rename, and failed renames leaving all state and link counts unchanged (Task 11).
4. **Hard-link lifetime** — links share content/inode; unlinking one keeps the staging blob and data for the rest; last unlink marks the version dead and removes the blob (Task 9).
5. **Failed-operation rollback** — duplicate/invalid creates and failed renames leave no orphan inodes, dirents, versions, or metadata changes; SQLite constraint/rollback errors map cleanly (Tasks 3, 8, 11).

## Phase 1 Plan Sequence

This spec covers several subsystems, so Phase 1 is split into sequential plans. Each produces something testable on its own.

1. **1A (this plan)** — Zig scaffold, SQLite wrapper, index schema, staging blobs, POSIX namespace + staged file data in `Core`.
2. **1B** — Tape format, emulated tape/changer, inventory + tape states, sealer, recall, live/dead accounting, reclaim pass, persistent job queue. Extends `Core` so reads of archived versions recall and writes to archived files stage a new version.
3. **1C** — FUSE layer on `/dev/fuse`: path resolution, file handles, open flags, unlink-while-open, locking, mmap, mount helper.
4. **1D** — SCSI backend for Dell TL2000, IBM TS3100, HPE StoreEver 1/8 G2 and LTO-3/LTO-4 SAS drives, plus manual hardware checklist.
5. **1E** — TOML config, daemon Unix-socket API, CLI, Python dashboard, NFS/Samba export config, installer/systemd, end-to-end acceptance.

## Module Map (created by this plan)

| File | Responsibility |
|---|---|
| `build.zig`, `build.zig.zon` | Zig 0.17.1 module `lto_charm`, SQLite C source, `test` step |
| `src/root.zig` | Library root: re-exports, test discovery |
| `src/sqlite.zig` | SQLite C wrapper: `Db`, `Stmt`, pragmas, error mapping, transactions |
| `src/types.zig` | `Kind`, `VersionState`, `Inode`, `DirEntry`, constants |
| `src/index.zig` | `Index` open/close, migration to schema v1, root inode |
| `src/namespace.zig` | POSIX metadata operations, name validation, SQL transitions |
| `src/staging.zig` | Blob store: positional read/write, truncate, remove, size, sync |
| `src/core.zig` | `Core`: owns `Index` + `Staging`, public API |
| `src/test_support.zig` | Test-only helpers: `tmpPath`, `TestEnv` |
| `vendor/sqlite/` | Vendored SQLite 3.46.1 (`sqlite3.c`, `sqlite3.h`, `VERSION`) |
| `docs/format/index-v1.md` | Schema v1 reference |
| `README.md` | Dev setup and build/test commands |

Public error names (declared in `namespace.zig`; later FUSE layer maps them to errno): `NotFound`, `AlreadyExists`, `NotDir`, `IsDir`, `NotEmpty`, `NotSymlink`, `NotFile`, `InvalidName`, `NameTooLong`, `InvalidArgument`, `NotSupported`, `TooLarge`, `InvalidState`.

---

### Task 1: Project scaffold and test pipeline

**Files:**
- Create: `build.zig`, `build.zig.zon`, `.gitignore`, `src/root.zig`
- Test: `src/root.zig`

**Interfaces:**
- Produces: Zig module `lto_charm` (root `src/root.zig`), `zig build test` step.

- [ ] **Step 1: Write the initial test**

`src/root.zig`:
```zig
const std = @import("std");

test "scaffold: root module compiles" {
    try std.testing.expect(true);
}
```

- [ ] **Step 2: Verify it fails**

Run: `zig build test`
Expected: failure because `build.zig` does not exist.

- [ ] **Step 3: Add build files, `.gitignore`, and README**

`.gitignore`:
```
.zig-cache/
zig-out/
```

`build.zig`:
```zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("lto_charm", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const mod_tests = b.addTest(.{ .root_module = mod });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
}
```

`build.zig.zon`:
```zig
.{
    .name = .lto_charm,
    .version = "0.1.0",
    .fingerprint = 0x0000000000000000, // replace with the value the Zig compiler suggests for .lto_charm
    .minimum_zig_version = "0.17.1",
    .dependencies = .{},
    .paths = .{
        "build.zig",
        "build.zig.zon",
        "src",
        "LICENSE",
    },
}
```
If the compiler rejects the fingerprint, run `zig init` in a throwaway directory and copy a freshly generated 64-bit fingerprint value, or use the suggestion it prints.

`README.md` already exists at the repo root — do not overwrite it.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add .gitignore build.zig build.zig.zon src/root.zig
git commit -m "chore: scaffold Zig 0.17.1 project with test step"
```

---

### Task 2: Vendor SQLite 3.46.1 and compile it into the module

**Files:**
- Create: `vendor/sqlite/sqlite3.c`, `vendor/sqlite/sqlite3.h`, `vendor/sqlite/VERSION`, `src/sqlite.zig`
- Modify: `build.zig`, `build.zig.zon`, `src/root.zig`
- Test: `src/sqlite.zig`

**Interfaces:**
- Produces: build-time translated SQLite bindings importable as `@import("sqlite_c")` inside module `lto_charm` (Zig 0.17.1 has no `@cImport`); `vendor/sqlite/VERSION` = `3.46.1`.

- [ ] **Step 1: Write the failing smoke test**

`src/sqlite.zig`:
```zig
const std = @import("std");
const c = @import("sqlite_c");

test "sqlite: vendored library version is 3.46.1" {
    try std.testing.expectEqualStrings("3.46.1", std.mem.span(c.sqlite3_libversion()));
}
```
Add to `src/root.zig`:
```zig
test {
    _ = @import("sqlite.zig");
}
```
Run `zig build test`; expected: FAIL (module `sqlite_c` is not wired into the build yet; Zig 0.17.1 rejects `@cImport`, so bindings must come from build-time translate-c).

- [ ] **Step 2: Fetch and vendor the pinned amalgamation**

Run:
```bash
mkdir -p vendor/sqlite
curl -fsSL -o /home/jpfeiff/.hermes/cache/scratch/opencode/sqlite-amalgamation-3460100.zip \
  https://www.sqlite.org/2024/sqlite-amalgamation-3460100.zip
unzip -j -o /home/jpfeiff/.hermes/cache/scratch/opencode/sqlite-amalgamation-3460100.zip \
  sqlite-amalgamation-3460100/sqlite3.c sqlite-amalgamation-3460100/sqlite3.h -d vendor/sqlite
printf '3.46.1\n' > vendor/sqlite/VERSION
```
Check: `vendor/sqlite/sqlite3.c` and `sqlite3.h` exist; `VERSION` contains `3.46.1`.

- [ ] **Step 3: Wire SQLite into `build.zig`**

In the `b.addModule("lto_charm", ...)` options add `.link_libc = true,`. After the `addModule` call add:
```zig
mod.addIncludePath(b.path("vendor/sqlite"));
mod.addCSourceFile(.{
    .file = b.path("vendor/sqlite/sqlite3.c"),
    .flags = &.{
        "-DSQLITE_THREADSAFE=1",
        "-DSQLITE_OMIT_LOAD_EXTENSION=1",
        "-DSQLITE_DQS=0",
    },
});

const sqlite_c = b.addTranslateC(.{
    .root_source_file = b.path("vendor/sqlite/sqlite3.h"),
    .target = target,
    .optimize = optimize,
});
sqlite_c.addIncludePath(b.path("vendor/sqlite"));
sqlite_c.defineCMacroRaw("SQLITE_THREADSAFE=1");
sqlite_c.defineCMacroRaw("SQLITE_OMIT_LOAD_EXTENSION=1");
sqlite_c.defineCMacroRaw("SQLITE_DQS=0");
mod.addImport("sqlite_c", sqlite_c.createModule());
```
In `build.zig.zon` add `"vendor",` to `.paths`.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS (first compile of `sqlite3.c` is slow; later runs are cached).

- [ ] **Step 5: Commit**

```bash
git add build.zig build.zig.zon src/root.zig src/sqlite.zig vendor/sqlite
git commit -m "build: vendor SQLite 3.46.1 amalgamation"
```

---

### Task 3: SQLite wrapper (`Db`, `Stmt`)

**Files:**
- Modify: `src/sqlite.zig`
- Create: `src/test_support.zig`
- Test: `src/sqlite.zig`

**Interfaces:**
- `src/sqlite.zig` starts with `const c = @import("sqlite_c");` (the translated bindings module produced by Task 2; Zig 0.17.1 has no `@cImport`).
- Produces in `src/sqlite.zig`:
```zig
pub const Error = error{ Sqlite, Busy, Locked, Constraint, Full, Corrupt, CantOpen, ReadOnly, IoError };

pub const Db = struct {
    handle: *c.sqlite3,
    pub fn open(path: [:0]const u8) Error!Db;          // READWRITE|CREATE + sets WAL/FULL/foreign_keys/busy_timeout
    pub fn close(self: *Db) void;
    pub fn exec(self: *Db, sql: [:0]const u8) Error!void;
    pub fn prepare(self: *Db, sql: [:0]const u8) Error!Stmt;
    pub fn lastInsertRowid(self: *Db) i64;
    pub fn changes(self: *Db) i64;
    pub fn errmsg(self: *Db) []const u8;
    pub fn begin(self: *Db) Error!void;                // BEGIN IMMEDIATE
    pub fn commit(self: *Db) Error!void;
    pub fn rollback(self: *Db) void;                   // ignores if not in transaction
    pub fn inTransaction(self: *Db) bool;              // sqlite3_get_autocommit() == 0
};

pub const Stmt = struct {
    handle: *c.sqlite3_stmt,
    pub fn finalize(self: *Stmt) void;
    pub fn reset(self: *Stmt) void;
    pub fn bindInt64(self: *Stmt, index: c_int, value: i64) Error!void;
    pub fn bindText(self: *Stmt, index: c_int, text: []const u8) Error!void;
    pub fn bindBlob(self: *Stmt, index: c_int, bytes: []const u8) Error!void;
    pub fn bindNull(self: *Stmt, index: c_int) Error!void;
    pub fn step(self: *Stmt) Error!bool;               // true = row, false = done
    pub fn columnInt64(self: *Stmt, index: c_int) i64;
    pub fn columnText(self: *Stmt, index: c_int) []const u8;
    pub fn columnBlob(self: *Stmt, index: c_int) []const u8;
    pub fn columnIsNull(self: *Stmt, index: c_int) bool;
};
```
- Produces in `src/test_support.zig`:
```zig
pub fn tmpPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir, name: []const u8) ![:0]u8;
```
`tmpPath` resolves `tmp.dir.realPath(std.testing.io, ...)` into a stack buffer and returns `std.fs.path.joinZ(allocator, &.{ base, name })`; callers free it with the allocator.

- [ ] **Step 1: Write failing tests**

In `src/sqlite.zig` add tests (use `var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();` and `const path = try test_support.tmpPath(std.testing.allocator, &tmp, "test.db"); defer std.testing.allocator.free(path);`):
```zig
test "sqlite: pragmas enable WAL, FULL sync, foreign keys" {
    // PRAGMA journal_mode -> "wal"; synchronous -> 2; foreign_keys -> 1
}
test "sqlite: prepared statements bind and read int, text, blob, null" {
    // CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, payload BLOB);
    // insert (7, "seven", "a\x00b") and (8, "empty", ""); select back exact values; empty blob len 0; null via bindNull
}
test "sqlite: unique violation maps to error.Constraint" {
    // CREATE TABLE u (k TEXT PRIMARY KEY); exec two inserts with same key -> error.Constraint
}
test "sqlite: rollback discards writes and commit keeps them" {
    // begin -> insert -> inTransaction true -> rollback -> count 0;
    // begin -> insert -> commit -> count 1 -> inTransaction false
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors because `Db`, `Stmt`, `tmpPath` are not defined.

- [ ] **Step 3: Implement wrapper and helper**

Implementation requirements:
- `Db.open`: `sqlite3_open_v2(path.ptr, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, null)`; on failure close any handle and map the code; then run via `exec`: `PRAGMA busy_timeout=5000`, `PRAGMA foreign_keys=ON`, `PRAGMA journal_mode=WAL`, `PRAGMA synchronous=FULL`. On error close before returning.
- Map primary SQLite result codes (`code & 0xff`): `SQLITE_BUSY`/`SQLITE_LOCKED` -> `Busy`/`Locked`, `SQLITE_CONSTRAINT` -> `Constraint`, `SQLITE_FULL` -> `Full`, `SQLITE_CORRUPT`/`SQLITE_NOTADB` -> `Corrupt`, `SQLITE_CANTOPEN` -> `CantOpen`, `SQLITE_READONLY` -> `ReadOnly`, `SQLITE_IOERR` -> `IoError`, everything else -> `Sqlite`.
- `str = []const u8` and decide whether to call `sqlite3_bind_blob64`/`sqlite3_bind_text`; use `SQLITE_TRANSIENT` so SQLite copies the bytes (define a Zig `transient` helper if the translated `sqlite_c` bindings do not expose the macro as a value). Lengths `@intCast` (SQLite uses `c_int`).
- `Stmt.prepare` uses `sqlite3_prepare_v2(handle, sql.ptr, @intCast(sql.len), &raw, null)`; null raw statement -> `error.Sqlite`.
- `columnText/Blob` return slices valid until the next `step`/`reset`/`finalize`; callers must copy before advancing.
- `rollback` only executes `ROLLBACK` when `inTransaction()`; `commit`/`rollback` use the same mapper.

- [ ] **Step 4: Run tests to verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/sqlite.zig src/test_support.zig
git commit -m "feat: add transactional SQLite wrapper"
```

---

### Task 4: Schema v1, `Index`, and root inode

**Files:**
- Create: `src/types.zig`, `src/index.zig`
- Modify: `src/root.zig`
- Test: `src/index.zig`

**Interfaces:**
- Produces in `src/types.zig`:
```zig
pub const Kind = enum(u8) { file = 1, dir = 2, symlink = 3 };
pub const VersionState = enum(u8) { staged = 1, archived = 2, dead = 3 };
pub const ROOT_ID: u64 = 1;
pub const MAX_NAME_BYTES: usize = 255;
pub const MAX_SYMLINK_BYTES: usize = 4096;
pub const PERM_MASK: u16 = 0o7777;

pub const Inode = struct {
    id: u64,
    generation: u32,
    kind: Kind,
    mode: u16,
    uid: u32,
    gid: u32,
    nlink: u32,
    size: u64,
    atime_ns: i64,
    mtime_ns: i64,
    ctime_ns: i64,
    current_version_id: ?u64,
};

pub const DirEntry = struct {
    inode_id: u64,
    kind: Kind,
    name: []u8, // owned by the caller of Core.readdir; free via Core.freeDirEntries
};
```
- Produces in `src/index.zig`:
```zig
pub const SCHEMA_VERSION: i64 = 1;
pub const Index = struct {
    gpa: std.mem.Allocator,
    db: Sqlite.Db,
    pub const OpenOptions = struct { path: []const u8, now_ns: i64 };
    pub fn open(gpa: std.mem.Allocator, options: OpenOptions) !Index; // error.SchemaTooNew if user_version > SCHEMA_VERSION
    pub fn close(self: *Index) void;
};
```
- Root inode on fresh DB: `id=1`, `generation=1`, `kind=2 (dir)`, `mode=0o755`, `uid=0`, `gid=0`, `nlink=2`, `size=0`, all three timestamps = `options.now_ns`, `symlink_target=NULL`, `current_version_id=NULL`. No `.`/`..` rows in `dirents`.
- `Index.open` duplicates `options.path` with `gpa.dupeZ`, passes it to `Sqlite.Db.open`, then frees it; it never stores the path.

Migration v1 SQL (execute inside one transaction; set `PRAGMA user_version = 1` in the same transaction):
```sql
CREATE TABLE meta (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
) STRICT;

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

CREATE TABLE dirents (
    parent_id INTEGER NOT NULL REFERENCES inodes(id) ON DELETE CASCADE,
    name BLOB NOT NULL,
    child_id INTEGER NOT NULL REFERENCES inodes(id) ON DELETE CASCADE,
    PRIMARY KEY (parent_id, name)
) STRICT, WITHOUT ROWID;

CREATE INDEX dirents_child ON dirents(child_id);

CREATE TABLE versions (
    id INTEGER PRIMARY KEY,
    inode_id INTEGER REFERENCES inodes(id) ON DELETE SET NULL,
    state INTEGER NOT NULL CHECK (state IN (1, 2, 3)),
    size INTEGER NOT NULL CHECK (size >= 0),
    created_ns INTEGER NOT NULL
) STRICT;

CREATE INDEX versions_inode ON versions(inode_id);
```

- [ ] **Step 1: Write failing tests in `src/index.zig`**

```zig
test "index: creates schema v1 and root inode at now_ns" {
    // user_version == 1; root row has kind dir, mode 0o755, uid/gid 0, nlink 2,
    // size 0, atime/mtime/ctime == 1_000, symlink_target NULL, current_version_id NULL
}
test "index: reopen preserves root and rejects newer schema" {
    // open at now=1_000, close; open again at now=9_999 -> root times still 1_000;
    // exec PRAGMA user_version=2, close; open -> expectError(error.SchemaTooNew)
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors for missing `Index` and types.

- [ ] **Step 3: Implement `types.zig`, `index.zig`, and re-exports**

In `src/root.zig` add:
```zig
pub const types = @import("types.zig");
pub const Index = @import("index.zig").Index;
```
and in its `test { ... }` block add `_ = @import("index.zig");`.

`Index.open` flow: open DB -> check `PRAGMA user_version` (`prepare` + `step` + `columnInt64(0)`): if `> SCHEMA_VERSION` return `error.SchemaTooNew` (close DB first); if `< SCHEMA_VERSION` run the migration in `begin`/`commit` with rollback on error; if `0`, run the v1 SQL, insert the root inode with `now_ns`, then `PRAGMA user_version = 1`. Use `defer`/`errdefer` so a failed open never leaks the SQLite handle.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/types.zig src/index.zig src/root.zig
git commit -m "feat: add SQLite index schema v1 and root inode"
```

---

### Task 5: Staging blob store

**Files:**
- Create: `src/staging.zig`
- Modify: `src/root.zig`
- Test: `src/staging.zig`

**Interfaces:**
- Produces in `src/staging.zig`:
```zig
pub const Staging = struct {
    io: std.Io,
    dir: std.Io.Dir,
    pub fn init(io: std.Io, root_path: []const u8) !Staging; // createDirPathOpen(root_path) + opens dir
    pub fn deinit(self: *Staging) void;
    pub fn readAt(self: *Staging, version_id: u64, offset: u64, buffer: []u8) !usize; // zero-fills buffer first; 0 if blob missing
    pub fn writeAt(self: *Staging, version_id: u64, offset: u64, bytes: []const u8) !void;
    pub fn truncate(self: *Staging, version_id: u64, size: u64) !void;
    pub fn remove(self: *Staging, version_id: u64) !void; // missing blob is success
    pub fn size(self: *Staging, version_id: u64) !u64;    // missing blob is 0
    pub fn sync(self: *Staging, version_id: u64) !void;   // missing blob is success
};
```
- Blob path is `std.fmt.bufPrint("{d}", .{version_id})` inside the staging root. Reads/writes use positional file APIs (`readPositionalAll` / `writePositionalAll`) and `createFile` with `.truncate = false, .read = true` so writes extend sparse files without truncating; missing blob on `readAt` returns 0 with `buffer` all zeroes.

- [ ] **Step 1: Write failing tests**

```zig
test "staging: positional round-trip, holes, and missing blobs" {
    // init Staging in tmp dir "stage"
    // writeAt(7, 0, "hello"); writeAt(7, 5, " world"); expect size(7) == 11
    // readAt(7, 6, buf[0..5]) == 5 and "world"; readAt(7, 100, buf[0..4]) == 0 and zeroes
    // readAt(99, 0, buf[0..4]) == 0 and zeroes
    // sync(7) succeeds
}
test "staging: truncate grows sparse and shrinks, remove deletes blob" {
    // writeAt(1, 0, "abcdef"); truncate(1, 3) -> size 3, read "abc";
    // truncate(1, 10) -> size 10, read -> "abc" followed by 7 zeroes
    // remove(1) -> size 0; readAt zeroes; remove(1) again succeeds; truncate(1, 0) succeeds
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors because `Staging` does not exist.

- [ ] **Step 3: Implement `src/staging.zig` and re-export**

In `src/root.zig` add `pub const Staging = @import("staging.zig").Staging;` and `_ = @import("staging.zig");` in its test block.
Implementation notes: `Staging.init` uses `std.Io.Dir.cwd().createDirPathOpen(io, root_path, .{})`. `readAt` starts with `@memset(buffer, 0)`, opens read-only, handles `error.FileNotFound` -> return 0, calls `readPositionalAll(io, buffer, offset)` and returns its count. `writeAt` opens/creates with `.truncate = false, .read = true`, calls `writePositionalAll(io, bytes, offset)`, closes. `truncate` creates the blob if missing (unless `size == 0`), calls `setLength(io, size)`. `size` uses `statFile` and maps `FileNotFound` to 0. `sync` opens read-write, maps `FileNotFound` to success, calls `File.sync(io)`.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/staging.zig src/root.zig
git commit -m "feat: add staging blob store"
```

---

### Task 6: `Core` open/close, lookups, readdir, and `TestEnv`

**Files:**
- Create: `src/namespace.zig`, `src/core.zig`
- Modify: `src/test_support.zig`, `src/root.zig`
- Test: `src/core.zig`

**Interfaces:**
- Produces in `src/namespace.zig`: `pub const Error = error{ NotFound, AlreadyExists, NotDir, IsDir, NotEmpty, NotSymlink, NotFile, InvalidName, NameTooLong, InvalidArgument, NotSupported, TooLarge, InvalidState };` plus metadata functions taking `idx: *Index` (internal to the library; Core wraps them).
- Produces in `src/core.zig`:
```zig
pub const Core = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    index: Index,
    staging: Staging,
    pub const Options = struct {
        index_path: []const u8,
        staging_root: []const u8,
        now_ns: i64,
    };
    pub fn open(io: std.Io, gpa: std.mem.Allocator, options: Options) !Core;
    pub fn close(self: *Core) void;
    pub fn getattr(self: *Core, inode_id: u64) !Inode;
    pub fn lookup(self: *Core, parent_id: u64, name: []const u8) !u64;
    pub fn readdir(self: *Core, allocator: std.mem.Allocator, dir_id: u64) ![]DirEntry;
    pub fn freeDirEntries(self: *Core, allocator: std.mem.Allocator, entries: []DirEntry) void; // self unused
};
```
- Produces in `src/test_support.zig`:
```zig
pub const TestEnv = struct {
    tmp: std.testing.TmpDir,
    core: Core,
    pub fn init(now_ns: i64) !TestEnv; // tmpDir + Core.open(std.testing.io, std.testing.allocator, paths "index.db"/"staging")
    pub fn deinit(self: *TestEnv) void; // core.close() then tmp.cleanup()
};
```
- `Core.open`: `Index.open(gpa, .{ .path = options.index_path, .now_ns = options.now_ns })`, then `Staging.init(io, options.staging_root)`; on staging failure close index. `Core.close`: `staging.deinit()` then `index.close()`.
- `lookup(parent_id, name)`: validate parent exists and is dir (`NotFound`/`NotDir`); `"."` -> parent; `".."` -> root if parent is root, else the unique parent of that directory (root has no dirent; a directory has at most one); any other name must not contain `/` or NUL and must be non-empty (`InvalidName`) and <= 255 bytes (`NameTooLong`), then look up the dirent (`NotFound`).
- `readdir(dir_id)`: `NotFound`/`NotDir` checks; returns children only (no `.`/`..`), ordered by `name` ascending (BLOB order), each `DirEntry.name` allocated with `allocator`. On error free any names already allocated. `freeDirEntries` frees every `name` then the slice. `Core.getattr` maps a missing row to `NotFound`.

- [ ] **Step 1: Write failing tests in `src/core.zig`**

```zig
test "core: root inode metadata and dot lookups" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();

    const root = try env.core.getattr(ROOT_ID);
    try std.testing.expectEqual(Kind.dir, root.kind);
    try std.testing.expectEqual(@as(u16, 0o755), root.mode);
    try std.testing.expectEqual(@as(u32, 0), root.uid);
    try std.testing.expectEqual(@as(u32, 0), root.gid);
    try std.testing.expectEqual(@as(u32, 2), root.nlink);
    try std.testing.expectEqual(@as(u64, 0), root.size);
    try std.testing.expectEqual(@as(i64, 1_000), root.mtime_ns);
    try std.testing.expectEqual(@as(?u64, null), root.current_version_id);

    try std.testing.expectEqual(ROOT_ID, try env.core.lookup(ROOT_ID, "."));
    try std.testing.expectEqual(ROOT_ID, try env.core.lookup(ROOT_ID, ".."));
}

test "core: lookup validates names and reports missing inodes" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();

    try std.testing.expectError(error.NotFound, env.core.lookup(ROOT_ID, "nope"));
    try std.testing.expectError(error.NotFound, env.core.getattr(999));
    try std.testing.expectError(error.InvalidName, env.core.lookup(ROOT_ID, ""));
    try std.testing.expectError(error.InvalidName, env.core.lookup(ROOT_ID, "a/b"));
    try std.testing.expectError(error.InvalidName, env.core.lookup(ROOT_ID, "a\x00b"));

    var long_name: [256]u8 = undefined;
    for (&long_name) |*c| c.* = 'a';
    try std.testing.expectError(error.NameTooLong, env.core.lookup(ROOT_ID, long_name[0..]));
    try std.testing.expectError(error.NotFound, env.core.lookup(ROOT_ID, long_name[0..255]));
}

test "core: readdir on empty root returns empty slice" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const entries = try env.core.readdir(std.testing.allocator, ROOT_ID);
    defer env.core.freeDirEntries(std.testing.allocator, entries);
    try std.testing.expectEqual(@as(usize, 0), entries.len);
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors for missing `Core`, `TestEnv`, `namespace`.

- [ ] **Step 3: Implement `namespace.zig`, `core.zig`, `TestEnv`, re-exports**

In `src/root.zig` add:
```zig
pub const Core = @import("core.zig").Core;
pub const Inode = types.Inode;
pub const DirEntry = types.DirEntry;
pub const Kind = types.Kind;
pub const VersionState = types.VersionState;
```
and import `core.zig` and `namespace.zig` in its test block.
At the top of `src/core.zig`, alias the shared types for use in the file and its tests: `const types = @import("types.zig"); const Inode = types.Inode; const DirEntry = types.DirEntry; const Kind = types.Kind; const VersionState = types.VersionState; const ROOT_ID = types.ROOT_ID;`. Use `std.ArrayList(DirEntry).empty` (unmanaged 0.17 style) for `readdir`; append with the allocator; return `toOwnedSlice(allocator)`. Name validation helper shared by namespace operations: `validateName(name, allow_dots)` with the rules in Global Constraints. SQLite queries bind names as blobs (`bindBlob`/`columnBlob`).

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/namespace.zig src/core.zig src/test_support.zig src/root.zig
git commit -m "feat: add Core, namespace lookups, and test environment"
```

---

### Task 7: Directories (`mkdir`, `rmdir`) and name edge cases

**Files:**
- Modify: `src/namespace.zig`, `src/core.zig`
- Test: `src/core.zig`

**Interfaces:**
- Adds to `Core`:
```zig
pub fn mkdir(self: *Core, parent_id: u64, name: []const u8, mode: u16, uid: u32, gid: u32, now_ns: i64) !Inode;
pub fn rmdir(self: *Core, parent_id: u64, name: []const u8, now_ns: i64) !void;
```
- `mkdir`: validate name (ordinary name rules); parent must exist and be dir; existing entry -> `AlreadyExists`; create inode (`kind=dir`, `mode & PERM_MASK`, `nlink=2`, `size=0`, `current_version_id=NULL`, all times `now_ns`), insert dirent, increment parent `nlink`, set parent `mtime_ns = ctime_ns = now_ns`; single transaction. Returns created inode.
- `rmdir`: validate name; target must exist and be a dir (`NotFound`/`NotDir`); return `NotEmpty` if `dirents` has rows with `parent_id = target`; delete dirent and inode, decrement parent `nlink`, update parent `mtime_ns = ctime_ns = now_ns`; single transaction.

- [ ] **Step 1: Write failing tests in `src/core.zig`**

```zig
test "mkdir/rmdir: directory creation, link counts, readdir ordering" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();

    const docs = try env.core.mkdir(ROOT_ID, "docs", 0o755, 1000, 1000, 1_100);
    try std.testing.expectEqual(Kind.dir, docs.kind);
    try std.testing.expectEqual(@as(u32, 2), docs.nlink);
    try std.testing.expectEqual(@as(u16, 0o755), docs.mode);
    try std.testing.expectEqual(@as(i64, 1_100), docs.ctime_ns);

    const root = try env.core.getattr(ROOT_ID);
    try std.testing.expectEqual(@as(u32, 3), root.nlink);
    try std.testing.expectEqual(@as(i64, 1_100), root.mtime_ns);

    _ = try env.core.mkdir(docs.id, "b", 0o700, 1000, 1000, 1_200);
    _ = try env.core.mkdir(docs.id, "a", 0o700, 1000, 1000, 1_300);
    try std.testing.expectEqual(@as(u32, 4), (try env.core.getattr(docs.id)).nlink);

    const entries = try env.core.readdir(std.testing.allocator, docs.id);
    defer env.core.freeDirEntries(std.testing.allocator, entries);
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("a", entries[0].name);
    try std.testing.expectEqualStrings("b", entries[1].name);
    try std.testing.expectEqual(Kind.dir, entries[0].kind);

    try std.testing.expectEqual(docs.id, try env.core.lookup(ROOT_ID, "docs"));
    try std.testing.expectEqual(ROOT_ID, try env.core.lookup(docs.id, ".."));

    try env.core.rmdir(docs.id, "a", 1_400);
    try env.core.rmdir(docs.id, "b", 1_500);
    try std.testing.expectEqual(@as(u32, 2), (try env.core.getattr(docs.id)).nlink);
    try env.core.rmdir(ROOT_ID, "docs", 1_600);
    try std.testing.expectEqual(@as(u32, 2), (try env.core.getattr(ROOT_ID)).nlink);
    try std.testing.expectError(error.NotFound, env.core.getattr(docs.id));
}

test "directories: name boundaries and error cases" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    var long_name: [256]u8 = undefined;
    for (&long_name) |*c| c.* = 'a';

    const d255 = try env.core.mkdir(ROOT_ID, long_name[0..255], 0o755, 1000, 1000, 1_100);
    try std.testing.expectEqual(@as(u64, d255.id), try env.core.lookup(ROOT_ID, long_name[0..255]));
    try std.testing.expectError(error.NameTooLong, env.core.mkdir(ROOT_ID, long_name[0..], 0o755, 1000, 1000, 1_200));
    try std.testing.expectError(error.InvalidName, env.core.mkdir(ROOT_ID, "a/b", 0o755, 1000, 1000, 1_200));
    try std.testing.expectError(error.InvalidName, env.core.mkdir(ROOT_ID, ".", 0o755, 1000, 1000, 1_200));
    try std.testing.expectError(error.InvalidName, env.core.mkdir(ROOT_ID, "..", 0o755, 1000, 1000, 1_200));
    try std.testing.expectError(error.InvalidName, env.core.mkdir(ROOT_ID, "", 0o755, 1000, 1000, 1_200));
    try std.testing.expectError(error.InvalidName, env.core.mkdir(ROOT_ID, "a\x00b", 0o755, 1000, 1000, 1_200));
    try std.testing.expectError(error.AlreadyExists, env.core.mkdir(ROOT_ID, long_name[0..255], 0o755, 1000, 1000, 1_200));
    try std.testing.expectError(error.NotFound, env.core.mkdir(999, "x", 0o755, 1000, 1000, 1_200));

    _ = try env.core.mkdir(d255.id, "child", 0o755, 1000, 1000, 1_500);
    try std.testing.expectError(error.NotEmpty, env.core.rmdir(ROOT_ID, long_name[0..255], 1_500));
    const nested = try env.core.mkdir(ROOT_ID, "parent", 0o755, 1000, 1000, 1_500);
    _ = try env.core.mkdir(nested.id, "child", 0o755, 1000, 1000, 1_600);
    try std.testing.expectError(error.NotEmpty, env.core.rmdir(ROOT_ID, "parent", 1_700));
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors because `mkdir`/`rmdir` are missing.

- [ ] **Step 3: Implement metadata operations**

Add namespace functions and Core wrappers. Run every mutation inside `index.db.begin()` / `commit()` with `errdefer index.db.rollback()`. Use `Sqlite.Db.changes()` or existence queries to detect missing rows. Mask modes with `PERM_MASK`.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/namespace.zig src/core.zig
git commit -m "feat: add mkdir, rmdir, and directory metadata operations"
```

---

### Task 8: Files and staged data (`createFile`, read/write, truncate, fsync)

**Files:**
- Modify: `src/namespace.zig`, `src/core.zig`
- Test: `src/core.zig`

**Interfaces:**
- Adds to `Core`:
```zig
pub fn createFile(self: *Core, parent_id: u64, name: []const u8, mode: u16, uid: u32, gid: u32, now_ns: i64) !Inode;
pub fn readFile(self: *Core, inode_id: u64, offset: u64, buffer: []u8, now_ns: i64) !usize;
pub fn writeFile(self: *Core, inode_id: u64, offset: u64, bytes: []const u8, now_ns: i64) !usize;
pub fn truncate(self: *Core, inode_id: u64, size: u64, now_ns: i64) !void;
pub fn fsyncFile(self: *Core, inode_id: u64) !void;
```
- `createFile`: validation like `mkdir`; create inode (`kind=file`, `mode & PERM_MASK`, `nlink=1`, `size=0`, times `now_ns`, `current_version_id` = new version id), insert dirent, update parent `mtime/ctime`; create version row `(state=staged, size=0, created_ns=now_ns)`; one transaction; return inode with `current_version_id` set. No staging blob is created until data is written.
- `writeFile`: target must be regular file (`NotFound`, `IsDir` for dirs, `NotFile` for symlinks, `InvalidState` if version missing); reject `offset + bytes.len > maxInt(i64)` with `TooLarge` before writing; write to staging via `staging.writeAt(version_id, offset, bytes)`; then one transaction updates inode/version `size = max(old_size, offset + len)`, `mtime_ns = ctime_ns = now_ns`; returns `bytes.len`. Empty write returns 0 without creating a blob.
- `readFile`: regular-file checks; if `offset >= size` return 0; `n = min(buffer.len, size - offset)`; call `staging.readAt(version_id, offset, buffer[0..n])` (it zero-fills), ignore short physical reads (holes), and update `atime_ns = now_ns` in the index; return `n`. Never return or expose bytes beyond inode `size`.
- `truncate`: regular-file checks; `size > maxInt(i64)` -> `TooLarge`; call `staging.truncate(version_id, size)`; update inode and version `size`, `mtime_ns = ctime_ns = now_ns` in a transaction.
- `fsyncFile`: regular-file check; if the blob exists call `staging.sync(version_id)`; SQLite commits are already synchronous.

- [ ] **Step 1: Write failing tests in `src/core.zig`**

```zig
test "createFile: creates a staged empty version and dirent" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const f = try env.core.createFile(ROOT_ID, "a.txt", 0o644, 1000, 1001, 1_100);
    try std.testing.expectEqual(Kind.file, f.kind);
    try std.testing.expectEqual(@as(u32, 1), f.nlink);
    try std.testing.expectEqual(@as(u16, 0o644), f.mode);
    try std.testing.expectEqual(@as(u64, 0), f.size);
    const vid = f.current_version_id.?;
    // query versions row: state == staged, size == 0, created_ns == 1_100, inode_id == f.id
    try std.testing.expectEqual(f.id, try env.core.lookup(ROOT_ID, "a.txt"));
    try std.testing.expectError(error.AlreadyExists, env.core.createFile(ROOT_ID, "a.txt", 0o644, 1000, 1001, 1_200));
    _ = vid;
}

test "file I/O: positional writes, sparse gaps, EOF, atime/mtime" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const f = try env.core.createFile(ROOT_ID, "a.txt", 0o644, 1000, 1001, 1_100);

    try std.testing.expectEqual(@as(usize, 5), try env.core.writeFile(f.id, 0, "hello", 2_000));
    const info = try env.core.getattr(f.id);
    try std.testing.expectEqual(@as(u64, 5), info.size);
    try std.testing.expectEqual(@as(i64, 2_000), info.mtime_ns);
    try std.testing.expectEqual(@as(i64, 2_000), info.ctime_ns);

    var buf: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 5), try env.core.readFile(f.id, 0, &buf, 2_100));
    try std.testing.expectEqualStrings("hello", buf[0..5]);
    try std.testing.expectEqual(@as(i64, 2_100), (try env.core.getattr(f.id)).atime_ns);

    // sparse gap: "hello" at 0, "xy" at 8 -> size 10, bytes 5..8 zero
    try std.testing.expectEqual(@as(usize, 2), try env.core.writeFile(f.id, 8, "xy", 2_200));
    try std.testing.expectEqual(@as(usize, 10), try env.core.readFile(f.id, 0, &buf, 2_300));
    try std.testing.expectEqualSlices(u8, "hello\x00\x00\x00xy", buf[0..10]);
    try std.testing.expectEqual(@as(usize, 0), try env.core.readFile(f.id, 20, &buf, 2_400));
    try std.testing.expectEqual(@as(usize, 4), try env.core.readFile(f.id, 0, buf[0..4], 2_400));

    // blob bytes beyond inode size are invisible
    try env.core.staging.writeAt(f.current_version_id.?, 100, "ZZ");
    try std.testing.expectEqual(@as(usize, 10), try env.core.readFile(f.id, 0, &buf, 2_500));
    try std.testing.expectEqualSlices(u8, "hello\x00\x00\x00xy", buf[0..10]);
}

test "truncate: shrink, grow sparse, bounds, and fsync" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const f = try env.core.createFile(ROOT_ID, "a.txt", 0o644, 1000, 1001, 1_100);
    _ = try env.core.writeFile(f.id, 0, "hello", 2_000);

    try env.core.truncate(f.id, 3, 2_100);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), try env.core.readFile(f.id, 0, &buf, 2_200));
    try std.testing.expectEqualStrings("hel", buf[0..3]);
    try env.core.truncate(f.id, 6, 2_300);
    try std.testing.expectEqual(@as(usize, 6), try env.core.readFile(f.id, 0, &buf, 2_400));
    try std.testing.expectEqualSlices(u8, "hel\x00\x00\x00", buf[0..6]);
    try std.testing.expectEqual(@as(i64, 2_300), (try env.core.getattr(f.id)).mtime_ns);

    try std.testing.expectError(error.TooLarge, env.core.truncate(f.id, std.math.maxInt(i64) + 1, 2_500));
    try std.testing.expectError(error.TooLarge, env.core.writeFile(f.id, std.math.maxInt(i64) - 1, "ab", 2_500));
    try std.testing.expectError(error.TooLarge, env.core.writeFile(f.id, std.math.maxInt(i64), "x", 2_500));
    try std.testing.expectEqual(@as(u64, 6), (try env.core.getattr(f.id)).size); // unchanged

    try env.core.fsyncFile(f.id);
    try std.testing.expectError(error.IsDir, env.core.writeFile(ROOT_ID, 0, "x", 2_500));
    try std.testing.expectError(error.IsDir, env.core.truncate(ROOT_ID, 0, 2_500));
    try std.testing.expectError(error.NotFound, env.core.writeFile(999, 0, "x", 2_500));
    try std.testing.expectError(error.NotDir, env.core.lookup(f.id, "x"));
    try std.testing.expectError(error.NotDir, env.core.mkdir(f.id, "x", 0o755, 1000, 1001, 2_500));
    try std.testing.expectError(error.NotDir, env.core.rmdir(ROOT_ID, "a.txt", 2_500)); // file chosen in first test
}
```
Also add a test that a failed `createFile` (duplicate name or missing parent) leaves `inodes`, `dirents`, and `versions` row counts unchanged (query `SELECT count(*) FROM ...` before and after).

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors because the methods are missing.

- [ ] **Step 3: Implement file data operations**

Implement metadata parts in `namespace.zig` and data flow in `core.zig`. In `createFile`, insert inode, then version, then `UPDATE inodes SET current_version_id = ?`, then dirent, all in one transaction. In `writeFile`/`truncate`, write staging first and then commit metadata; on metadata error, return the error without claiming success (staging extras are invisible because reads are capped by inode size). `readFile` caps by inode size and updates `atime_ns` after a successful read.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/namespace.zig src/core.zig
git commit -m "feat: add staged file creation and positional data I/O"
```

---

### Task 9: Hard links, symlinks, and unlink

**Files:**
- Modify: `src/namespace.zig`, `src/core.zig`
- Test: `src/core.zig`

**Interfaces:**
- Adds to `Core`:
```zig
pub fn link(self: *Core, parent_id: u64, name: []const u8, target_id: u64, now_ns: i64) !void;
pub fn symlink(self: *Core, parent_id: u64, name: []const u8, target: []const u8, uid: u32, gid: u32, now_ns: i64) !Inode;
pub fn readlink(self: *Core, allocator: std.mem.Allocator, inode_id: u64) ![]u8; // caller frees
pub fn unlink(self: *Core, parent_id: u64, name: []const u8, now_ns: i64) !void;
```
- `link`: validate parent/name; parent dir; target exists; target must be file (`IsDir` for dirs, `NotSupported` for symlinks); name must not exist (`AlreadyExists`); add dirent, increment target `nlink`, set target `ctime_ns = now_ns`, set parent `mtime_ns = ctime_ns = now_ns`; txn.
- `symlink`: validate parent/name; target bytes must be <= `MAX_SYMLINK_BYTES` and contain no NUL (`InvalidArgument`); create inode (`kind=symlink`, `mode=0o777`, `nlink=1`, `size=target.len`, times `now_ns`, `symlink_target=target`, `current_version_id=NULL`), insert dirent, update parent times; txn. `readlink`: row must exist and kind symlink else `NotSymlink`; return allocated copy of stored target.
- `unlink`: validate parent/name; entry must exist; if child is dir -> `IsDir`; delete dirent, decrement child `nlink`, set child `ctime_ns = now_ns`, update parent times. If child `nlink` becomes 0: mark its current version `state=dead`, delete the inode row (FK sets `versions.inode_id=NULL`), and return the dead version id from the namespace helper. After the transaction commits, `Core.unlink` calls `staging.remove(dead_version_id)` if a version died. If other links remain, leave the version and blob untouched.

- [ ] **Step 1: Write failing tests in `src/core.zig`**

```zig
test "hard links: shared content survives unlinking one name" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const f = try env.core.createFile(ROOT_ID, "a", 0o644, 1000, 1001, 1_100);
    _ = try env.core.writeFile(f.id, 0, "abc", 1_200);
    try env.core.link(ROOT_ID, "b", f.id, 1_300);

    try std.testing.expectEqual(@as(u32, 2), (try env.core.getattr(f.id)).nlink);
    try std.testing.expectEqual(f.id, try env.core.lookup(ROOT_ID, "b"));
    var buf: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), try env.core.readFile(f.id, 0, &buf, 1_400));
    try std.testing.expectEqualStrings("abc", buf[0..3]);

    try env.core.unlink(ROOT_ID, "a", 1_500);
    try std.testing.expectEqual(@as(u32, 1), (try env.core.getattr(f.id)).nlink);
    try std.testing.expectEqual(@as(u64, 3), try env.core.staging.size(f.current_version_id.?));
    try std.testing.expectEqual(@as(usize, 3), try env.core.readFile(f.id, 0, &buf, 1_600));
    try std.testing.expectEqualStrings("abc", buf[0..3]);
}

test "unlink: last link marks version dead and removes staging blob" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const f = try env.core.createFile(ROOT_ID, "a", 0o644, 1000, 1001, 1_100);
    _ = try env.core.writeFile(f.id, 0, "abc", 1_200);
    const vid = f.current_version_id.?;
    try env.core.unlink(ROOT_ID, "a", 1_300);
    try std.testing.expectError(error.NotFound, env.core.lookup(ROOT_ID, "a"));
    try std.testing.expectError(error.NotFound, env.core.getattr(f.id));
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(vid));
    // SELECT state, inode_id FROM versions WHERE id = vid -> state == 3 (dead), inode_id IS NULL
}

test "symlink/readlink: target round-trip and kind checks" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const s = try env.core.symlink(ROOT_ID, "s", "target/path", 1000, 1001, 1_100);
    try std.testing.expectEqual(Kind.symlink, s.kind);
    try std.testing.expectEqual(@as(u16, 0o777), s.mode);
    try std.testing.expectEqual(@as(u64, 11), s.size);
    try std.testing.expectEqual(@as(?u64, null), s.current_version_id);

    const got = try env.core.readlink(std.testing.allocator, s.id);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("target/path", got);

    const f = try env.core.createFile(ROOT_ID, "f", 0o644, 1000, 1001, 1_200);
    try std.testing.expectError(error.NotSymlink, env.core.readlink(std.testing.allocator, f.id));
    var small_buf: [4]u8 = undefined;
    try std.testing.expectError(error.NotFile, env.core.readFile(s.id, 0, &small_buf, 1_300));
    try std.testing.expectError(error.InvalidArgument, env.core.symlink(ROOT_ID, "bad", "a\x00b", 1000, 1001, 1_300));
    var huge: [4097]u8 = undefined;
    for (&huge) |*c| c.* = 'x';
    try std.testing.expectError(error.InvalidArgument, env.core.symlink(ROOT_ID, "huge", &huge, 1000, 1001, 1_300));
}

test "link/unlink errors: wrong kinds, duplicates, missing names" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const f = try env.core.createFile(ROOT_ID, "f", 0o644, 1000, 1001, 1_100);
    const d = try env.core.mkdir(ROOT_ID, "d", 0o755, 1000, 1001, 1_100);
    const s = try env.core.symlink(ROOT_ID, "s", "f", 1000, 1001, 1_100);
    try env.core.link(ROOT_ID, "dup", f.id, 1_200);
    try std.testing.expectError(error.AlreadyExists, env.core.link(ROOT_ID, "dup", f.id, 1_300));
    try std.testing.expectError(error.IsDir, env.core.link(ROOT_ID, "ld", d.id, 1_300));
    try std.testing.expectError(error.NotSupported, env.core.link(ROOT_ID, "ls", s.id, 1_300));
    try std.testing.expectError(error.NotFound, env.core.link(ROOT_ID, "lm", 999, 1_300));
    try std.testing.expectError(error.IsDir, env.core.unlink(ROOT_ID, "d", 1_300));
    try std.testing.expectError(error.NotFound, env.core.unlink(ROOT_ID, "nope", 1_300));
    try std.testing.expectError(error.NotDir, env.core.rmdir(ROOT_ID, "f", 1_300));
    try std.testing.expectError(error.NotDir, env.core.rmdir(ROOT_ID, "s", 1_300));
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors for missing methods.

- [ ] **Step 3: Implement link, symlink, readlink, unlink**

Have the namespace unlink helper return `!?u64` (the dead version id) so `Core.unlink` removes the blob after `commit()`. Map errors exactly as listed in the interfaces. Remember `link`/`unlink` update parent times; `unlink` updates target `ctime_ns` when links remain.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/namespace.zig src/core.zig
git commit -m "feat: add hard links, symlinks, and unlink semantics"
```

---

### Task 10: Metadata mutations (`chmod`, `chown`, `utimens`)

**Files:**
- Modify: `src/namespace.zig`, `src/core.zig`
- Test: `src/core.zig`

**Interfaces:**
- Adds to `Core`:
```zig
pub fn chmod(self: *Core, inode_id: u64, mode: u16, now_ns: i64) !void;
pub fn chown(self: *Core, inode_id: u64, uid: ?u32, gid: ?u32, now_ns: i64) !void;
pub fn utimens(self: *Core, inode_id: u64, atime_ns: ?i64, mtime_ns: ?i64, now_ns: i64) !void;
```
- `chmod`: set `mode = mode & PERM_MASK`, `ctime_ns = now_ns`; missing inode -> `NotFound`.
- `chown`: set non-null `uid`/`gid`; clear setuid/setgid bits (`mode & ~0o6000`) on non-directory inodes; set `ctime_ns = now_ns`; missing -> `NotFound`. Both null still updates `ctime_ns`.
- `utimens`: for each of atime/mtime, `null` means use `now_ns`; set `ctime_ns = now_ns`; missing -> `NotFound`.

- [ ] **Step 1: Write failing tests in `src/core.zig`**

```zig
test "metadata: chmod, chown, and utimens update inode fields" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const f = try env.core.createFile(ROOT_ID, "f", 0o644, 1000, 1001, 1_100);
    try env.core.chmod(f.id, 0o6755, 1_200);
    var info = try env.core.getattr(f.id);
    try std.testing.expectEqual(@as(u16, 0o6755), info.mode);
    try std.testing.expectEqual(@as(i64, 1_200), info.ctime_ns);

    try env.core.chown(f.id, 2000, null, 1_300);
    info = try env.core.getattr(f.id);
    try std.testing.expectEqual(@as(u32, 2000), info.uid);
    try std.testing.expectEqual(@as(u32, 1001), info.gid);
    try std.testing.expectEqual(@as(u16, 0o755), info.mode); // setuid/setgid cleared on non-dir

    try env.core.utimens(f.id, 5_000, null, 1_400);
    info = try env.core.getattr(f.id);
    try std.testing.expectEqual(@as(i64, 5_000), info.atime_ns);
    try std.testing.expectEqual(@as(i64, 1_400), info.mtime_ns);
    try std.testing.expectEqual(@as(i64, 1_400), info.ctime_ns);

    const d = try env.core.mkdir(ROOT_ID, "d", 0o2775, 1000, 1001, 1_500);
    try env.core.chown(d.id, 3000, 3001, 1_600);
    try std.testing.expectEqual(@as(u16, 0o2775), (try env.core.getattr(d.id)).mode); // dir bits kept
    try std.testing.expectError(error.NotFound, env.core.chmod(999, 0o600, 1_700));
    try std.testing.expectError(error.NotFound, env.core.chown(999, 1, 1, 1_700));
    try std.testing.expectError(error.NotFound, env.core.utimens(999, null, null, 1_700));
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors for missing methods.

- [ ] **Step 3: Implement metadata mutations**

Implement as single-row SQL updates (transaction optional for one statement) and map zero changed rows to `NotFound`. For `chown`'s setuid/setgid clearing, inspect the inode kind first or use a `CASE` expression on `kind`.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/namespace.zig src/core.zig
git commit -m "feat: add chmod, chown, and utimens metadata operations"
```

---

### Task 11: `rename`

**Files:**
- Modify: `src/namespace.zig`, `src/core.zig`
- Test: `src/core.zig`

**Interfaces:**
- Adds to `Core`:
```zig
pub fn rename(self: *Core, old_parent: u64, old_name: []const u8, new_parent: u64, new_name: []const u8, now_ns: i64) !void;
```
Semantics to implement in one transaction:
- Validate both names as ordinary names (`InvalidName`/`NameTooLong`); both parents must exist and be dirs (`NotFound`/`NotDir`); source entry must exist (`NotFound`).
- If source and destination refer to the same existing file (`same inode` via hard links) or the same path, return success with no changes.
- If target exists and is a different inode:
  - source dir + target non-dir -> `NotDir`; source file + target dir -> `IsDir`;
  - source dir + target dir: target must have no children else `NotEmpty`; deleting target dir leaves link counts consistent;
  - target file: delete target dirent; decrement target `nlink`; if it reaches 0, mark its current version `dead`, delete target inode, and return that version id so `Core.rename` removes the staging blob after commit; if links remain, keep version/blob and only decrement `nlink`.
- Moving a directory into itself or its own descendant (`new_parent` walks up the parent chain to `source`) -> `InvalidArgument`, rollback everything.
- Update source dirent to the new parent/name; for directory moves across parents decrement old parent `nlink` and increment new parent `nlink` (when replacing a target dir these cancel via target removal + source add); update source `ctime_ns = now_ns`; update old and new parent `mtime_ns = ctime_ns = now_ns`.
- Any failure rolls back completely; no partial dirent/nlink/version changes.

- [ ] **Step 1: Write failing tests in `src/core.zig`**

```zig
test "rename: files move within and across directories" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const d = try env.core.mkdir(ROOT_ID, "d", 0o755, 1000, 1001, 1_100);
    const f = try env.core.createFile(ROOT_ID, "f", 0o644, 1000, 1001, 1_200);
    _ = try env.core.writeFile(f.id, 0, "data", 1_300);

    try env.core.rename(ROOT_ID, "f", d.id, "g", 1_400);
    try std.testing.expectError(error.NotFound, env.core.lookup(ROOT_ID, "f"));
    try std.testing.expectEqual(f.id, try env.core.lookup(d.id, "g"));
    try std.testing.expectEqual(@as(i64, 1_400), (try env.core.getattr(f.id)).ctime_ns);
    var buf: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 4), try env.core.readFile(f.id, 0, &buf, 1_500));
    try std.testing.expectEqualStrings("data", buf[0..4]);

    // same path is a no-op success
    try env.core.rename(d.id, "g", d.id, "g", 1_600);
}

test "rename: overwrites files and frees replaced versions" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const src = try env.core.createFile(ROOT_ID, "src", 0o644, 1000, 1001, 1_100);
    _ = try env.core.writeFile(src.id, 0, "new", 1_200);
    const dst = try env.core.createFile(ROOT_ID, "dst", 0o644, 1000, 1001, 1_100);
    _ = try env.core.writeFile(dst.id, 0, "old", 1_200);
    const dst_vid = dst.current_version_id.?;

    try env.core.rename(ROOT_ID, "src", ROOT_ID, "dst", 1_300);
    try std.testing.expectEqual(src.id, try env.core.lookup(ROOT_ID, "dst"));
    try std.testing.expectError(error.NotFound, env.core.getattr(dst.id));
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(dst_vid));
    // versions row for dst_vid: state == dead, inode_id IS NULL
}

test "rename: directory rules, link counts, and rollback" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const a = try env.core.mkdir(ROOT_ID, "a", 0o755, 1000, 1001, 1_100);
    const b = try env.core.mkdir(ROOT_ID, "b", 0o755, 1000, 1001, 1_100);
    _ = try env.core.mkdir(a.id, "child", 0o755, 1000, 1001, 1_200);

    // dir into its own descendant fails, state unchanged
    try std.testing.expectError(error.InvalidArgument, env.core.rename(ROOT_ID, "a", a.id, "a2", 1_300));
    try std.testing.expectEqual(a.id, try env.core.lookup(ROOT_ID, "a"));
    try std.testing.expectError(error.NotFound, env.core.lookup(a.id, "a2"));

    // move dir a into b: root nlink--, b nlink++
    try env.core.rename(ROOT_ID, "a", b.id, "a", 1_400);
    try std.testing.expectEqual(@as(u64, a.id), try env.core.lookup(b.id, "a"));
    try std.testing.expectEqual(@as(u32, 3), (try env.core.getattr(ROOT_ID)).nlink); // root: 2 + subdir b
    try std.testing.expectEqual(@as(u32, 3), (try env.core.getattr(b.id)).nlink);    // b: 2 + subdir a

    // non-empty target dir rejected with no changes
    const c = try env.core.mkdir(ROOT_ID, "c", 0o755, 1000, 1001, 1_500);
    _ = try env.core.mkdir(c.id, "stuff", 0o755, 1000, 1001, 1_500);
    try std.testing.expectError(error.NotEmpty, env.core.rename(b.id, "a", ROOT_ID, "c", 1_600));
    try std.testing.expectEqual(@as(u64, a.id), try env.core.lookup(b.id, "a"));
    try std.testing.expectEqual(@as(u64, c.id), try env.core.lookup(ROOT_ID, "c"));

    // dir over empty dir succeeds; file over dir / dir over file rejected
    const empty = try env.core.mkdir(ROOT_ID, "empty", 0o755, 1000, 1001, 1_700);
    try env.core.rename(ROOT_ID, "c", ROOT_ID, "empty", 1_800);
    try std.testing.expectError(error.NotFound, env.core.getattr(empty.id));
    try std.testing.expectEqual(c.id, try env.core.lookup(ROOT_ID, "empty"));

    const f = try env.core.createFile(ROOT_ID, "f", 0o644, 1000, 1001, 1_900);
    try std.testing.expectError(error.NotDir, env.core.rename(ROOT_ID, "empty", ROOT_ID, "f", 2_000));
    try std.testing.expectError(error.IsDir, env.core.rename(ROOT_ID, "f", ROOT_ID, "empty", 2_000));
}
```
Also add: rename over a hard-linked target leaves the other link and its content intact; and a failed rename leaves `nlink`, dirents, versions, and staging blobs unchanged.

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors for missing `rename`.

- [ ] **Step 3: Implement rename**

Have the namespace helper return `!?u64` (dead version id of an overwritten target file whose `nlink` reached zero). Perform the existence, type, emptiness, and subtree checks before any writes; wrap all mutations in `begin`/`commit` with `errdefer rollback`. After commit, `Core.rename` removes the staging blob if a version id was returned. For directory subtree checks, walk `new_parent` upward via its dirent parent until root; if the walk reaches the source inode, return `InvalidArgument`. For source/target being the same inode, return success without changes. Use `old_parent == new_parent && old_name == new_name` fast path too.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/namespace.zig src/core.zig
git commit -m "feat: add atomic rename with overwrite and directory rules"
```

---

### Task 12: Restart persistence test, schema docs, and final verification

**Files:**
- Modify: `src/core.zig` (tests), `README.md`
- Create: `docs/format/index-v1.md`
- Test: `src/core.zig`

**Interfaces:**
- Consumes all `Core` APIs above; produces docs only.

- [ ] **Step 1: Write the failing persistence test in `src/core.zig`**

```zig
test "core: namespace and staged data survive close and reopen" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const index_path = try test_support.tmpPath(std.testing.allocator, &tmp, "index.db");
    defer std.testing.allocator.free(index_path);
    const staging_root = try test_support.tmpPath(std.testing.allocator, &tmp, "staging");
    defer std.testing.allocator.free(staging_root);

    var file_id: u64 = 0;
    {
        var core = try Core.open(std.testing.io, std.testing.allocator, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = 1_000,
        });
        defer core.close();
        const d = try core.mkdir(ROOT_ID, "docs", 0o755, 1000, 1000, 1_100);
        const f = try core.createFile(d.id, "a.txt", 0o644, 1000, 1000, 1_200);
        file_id = f.id;
        _ = try core.writeFile(f.id, 0, "hello", 1_300);
        _ = try core.writeFile(f.id, 8, "xy", 1_400);
        const s = try core.symlink(d.id, "s", "a.txt", 1000, 1000, 1_500);
        _ = s;
    }
    {
        var core = try Core.open(std.testing.io, std.testing.allocator, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = 9_999,
        });
        defer core.close();
        try std.testing.expectEqual(@as(i64, 1_100), (try core.getattr(ROOT_ID)).mtime_ns); // mkdir updated it
        const d_id = try core.lookup(ROOT_ID, "docs");
        try std.testing.expectEqual(file_id, try core.lookup(d_id, "a.txt"));
        const entries = try core.readdir(std.testing.allocator, d_id);
        defer core.freeDirEntries(std.testing.allocator, entries);
        try std.testing.expectEqual(@as(usize, 2), entries.len);
        var buf: [10]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 10), try core.readFile(file_id, 0, &buf, 10_000));
        try std.testing.expectEqualSlices(u8, "hello\x00\x00\x00xy", buf[0..10]);
    }
}
```

- [ ] **Step 2: Run the persistence test**

Run: `zig build test`
Expected: PASS if Tasks 1–11 are correct; if it fails, fix the persistence bug in the owning component (do not adjust the test).

- [ ] **Step 3: Write docs**

`docs/format/index-v1.md`: document schema v1 tables (`meta`, `inodes`, `dirents`, `versions`), column meanings, `kind` and `state` enum values, that `mode` holds permission bits only, that root is inode 1 with no dirent, that dead version rows are retained with `inode_id=NULL` for Plan 1B reclaim accounting, and that staging blobs live at `<staging_root>/<version_id>` (decimal) and are absent for empty/zero-length files. Update `README.md`: tick the Phase 1A progress item and link `docs/format/index-v1.md` in the docs row; it already has the module layout and `zig build test` / `zig fmt --check build.zig src` commands.

- [ ] **Step 4: Final verification**

Run:
```bash
zig fmt --check build.zig src
zig build test
```
Expected: formatting check exits 0 with no diff; all tests pass.

- [ ] **Step 5: Commit**

```bash
git add src/core.zig README.md docs/format/index-v1.md
git commit -m "docs: document index schema and add restart persistence test"
```

---

### Task 13: GitHub Actions CI workflow

**Files:**
- Create: `.github/workflows/ci.yml`
- Modify: `README.md` (add a CI badge or short CI note in the dev section)

**Interfaces:**
- Produces: CI job named `test` on every push and pull request.

- [ ] **Step 1: Run the checks locally to confirm the baseline**

```bash
zig fmt --check build.zig src
zig build test
zig build test -Doptimize=ReleaseSafe
```
Expected: all three exit 0 (Debug and ReleaseSafe tests both pass).

- [ ] **Step 2: Write `.github/workflows/ci.yml`**

```yaml
name: CI

on:
  push:
  pull_request:

jobs:
  test:
    runs-on: ubuntu-24.04
    steps:
      - uses: actions/checkout@v4
      - uses: mlugg/setup-zig@v2
        with:
          version: 0.17.1
      - name: Format check
        run: zig fmt --check build.zig src
      - name: Test (Debug)
        run: zig build test
      - name: Test (ReleaseSafe)
        run: zig build test -Doptimize=ReleaseSafe
```
If `mlugg/setup-zig@v2` does not yet offer 0.17.1, replace that step with downloading the official Zig 0.17.1 x86_64 Linux tarball from `ziglang.org/download` and adding its directory to `GITHUB_PATH`.

- [ ] **Step 3: Verify local equivalents and commit**

Re-run the three commands from Step 1; expected: exit 0. (The workflow itself runs on the next push/PR.)

```bash
git add .github/workflows/ci.yml README.md
git commit -m "ci: add GitHub Actions format and test workflow"
```

---

## Self-Review Notes

- Spec coverage for Plan 1A: POSIX metadata and staged data operations (§5–§7), SSD transactional index (§9), storage-role separation via staging path (§5/§7), name/error/rollback edges. Everything else (tape, FUSE, SCSI, daemon, shares, installer) belongs to Plans 1B–1E above.
- Types/signatures checked across tasks: `Core.open/close`, `Core` metadata + data methods, `Staging` methods, `Sqlite.Db/Stmt`, `Inode`/`DirEntry`/`Kind`/`VersionState`, `TestEnv`, `tmpPath` are named identically in every Interfaces block and test.
- Review Focus tests exist: sparse/bounds (Task 8), name edges (Tasks 6–7), rename matrix/rollback (Task 11), hard-link lifetime (Task 9), failed-operation rollback (Tasks 3, 8, 11).

## What CI Does Not Cover (and where later plans handle it)

- Plan 1B adds emulator-backed tape lifecycle tests to `zig build test`, so CI covers them automatically with no hardware.
- Plan 1C's FUSE mount tests and Plan 1E's NFS/Samba smoke tests need extra kernel/root facilities; they are run locally/self-hosted and documented, while CI keeps the hardware-free suite green.
- Real SCSI hardware acceptance stays manual (Plan 1D checklist); phase 2 adds fault-injection/crash tests to the automated suite.
