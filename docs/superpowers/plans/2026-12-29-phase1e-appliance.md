# Phase 1E: Appliance Implementation Plan (lto_charm)

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Complete Phase 1's appliance layer for `lto_charm`: TOML config, SCSI mail-slot import/export, FUSE export support plus NFS/Samba config generation, a daemon with Unix-socket control API, logging, maintenance loop, CLI, stdlib-only Python dashboard, installer/systemd packaging, end-to-end acceptance tests, and documentation.

**Architecture:** `src/appliance/` adds `config.zig` (TOML subset parser/validation), `shares.zig` (NFS/Samba fragments), `json.zig`/`status.zig` (snapshot + JSON/text), `log.zig` (bounded rotating logger), `api.zig` (command dispatcher over `Core`/`Fs`/`TapeBackend`/optional `AdminOps`), `control.zig` (Unix socket server), `daemon.zig` (tape setup, FUSE mount/server, maintenance loop, signals), and `acceptance_test.zig`. Binaries `src/ltocharmd.zig` and `src/ltocharm.zig` are built by `build.zig`. `web/ltocharm_web.py` is a stdlib-only Python HTTP dashboard over the control socket. `scripts/install.sh` + `packaging/systemd/` + `packaging/config.example.toml` install the appliance and emit share configs. FUSE gains `FUSE_EXPORT_SUPPORT` and `src/scsi/library.zig` gains mail-slot moves.

**Tech Stack:** Zig 0.17.1 (`std.Io`/`std.os.linux`), Python 3 standard library only (3.11+ features not required by the dashboard; `web/` parses the small config subset itself), bash/systemd units for the installer, existing vendored SQLite and core/FUSE/SCSI/tape modules, GPL-3.0.

**Spec:** `docs/superpowers/specs/2026-12-25-lto-charm-design.md`

## Global Constraints

- Zig **0.17.1** exactly. Use `std.Io` (`std.testing.io`), `std.Io.Dir`/`File`, `std.os.linux` syscalls, raw Unix sockets (`std.os.linux.socket/bind/listen/poll/accept4/read/write/connect`), `std.Thread.spawn`, `std.Io.sleep(io, duration, .awake)`, `pub fn main(init: std.process.Init) !void`. No `@cImport`, no libfuse, no third-party Zig/Python packages, no new system dependencies. Read `/home/jpfeiff/ai/references/zig/NOTES.md` before writing Zig (0.17 renames/APIs: `@splat(0)`, `std.mem.trimEnd`, no `**`, `std.os.linux.errno(rc)` instead of libc errno).
- Preserve all Plan 1A/1B/1C/1D behavior and tests; no schema changes (`SCHEMA_VERSION` stays 3); `src/tape/backend.zig` `Error` set stays unchanged; `src/fuse` changes are limited to adding `FUSE_EXPORT_SUPPORT` and its tests (plus docs in Task 12); existing 153 env-enabled tests and 146/7 plain tests stay green.
- Unix socket protocol: newline-terminated single-line requests and responses; requests are whitespace-separated ASCII tokens, max request line 1024 bytes; responses are either human text or a single-line JSON object. Command syntax `ltocharm [--config PATH] [--json] <command> [args...]`; daemon `ltocharmd [--config PATH]`. Default config path `/etc/lto_charm/config.toml`.
- Config TOML subset (exact schema in Task 1): `#` comments, `[section]` headers, `key = value` with double-quoted strings (escapes `\\`, `\"`, `\n`, `\t`; reject other escapes), decimal integers (no sign/underscores), booleans `true`/`false`, and arrays of strings on one line (`["a", "b"]`, empty `[]`, optional trailing comma). Unknown section/key, duplicate key, syntax errors, and invalid values are errors with line numbers. Config paths are absolute and contain no control characters; `mount_point` and share fields contain no whitespace/control characters. `control_socket` length `1..=107` bytes (Unix `sockaddr_un` path limit incl. NUL).
- Status JSON schema is fixed across daemon/CLI/web (Task 4): top-level keys `ok`, `now_ns`, `started_ns`, `paused`, `maintenance_interval_ms`, `staging`, `drive`, `capacity`, `slots`, `tapes`, `jobs`, `errors`; array/object shapes pinned in Task 4 and mirrored by the web fixture in Task 9. Text responses never start with `"error: "` on success; text errors are exactly one line `error: <message>`; JSON errors are `{"ok":false,"error":"<message>"}`. CLI exits 0 on success, 1 on daemon/config/runtime errors, 2 on usage errors.
- Hardware-free automated tests: emulator backend, fake SCSI devices, temp dirs, `std.testing.allocator` leak checks; mounted FUSE/daemon end-to-end tests are gated by `LTO_CHARM_FUSE_TESTS=1` and skip cleanly otherwise/`MountUnavailable`. Live kernel NFS/Samba and real SCSI hardware validation are manual/root acceptance items documented in `docs/acceptance.md` and `docs/hardware-checklist.md` (this box has no root/nfsd/Samba/SCSI hardware); automated tests still run full emulator acceptance on this box with `LTO_CHARM_FUSE_TESTS=1`.
- Every task starts with failing tests (RED), implements, runs `zig build test` and `zig fmt --check build.zig src`, and commits only its listed files with the exact message. Do not push. Python/shell files must not import/install third-party packages; shell scripts must pass `bash -n`.

## Review Focus

1. **Config parsing/validation safety** — malformed lines, unknown keys/sections, duplicate keys, relative paths, bad ranges, missing device identity, empty emulator slots, and newline/whitespace injection in share fields are rejected with line numbers; valid defaults and derived paths (`state_dir` → staging/index/log/emulator) are exact (Task 1).
2. **Control-plane serialization** — every API/daemon access to `Core`/`TapeBackend` locks `Fs.lockCore()`/`unlockCore()` (shared with FUSE workers), explicit seal/reclaim jobs run to completion or report job failure, and pause suppresses periodic maintenance only (Tasks 5, 7).
3. **Protocol/CLI/web contract** — text vs JSON responses, error prefix/`ok:false`, exit codes, socket framing (line termination, max length, single request per connection, socket cleanup), and Python dashboard handling of daemon-unavailable + HTML escaping match the fixed schema (Tasks 5, 6, 8, 9).
4. **Daemon lifecycle** — startup order (config, dirs, tape setup, Core, policy watermarks from staging statfs, FUSE mount/server, control socket, maintenance loop), clean shutdown (stop accepting, unmount, join server, close core/backend/logger, unlink socket), restart persistence, and fault-drill behavior (staging preserved, status errors) (Tasks 7, 11).
5. **Installer/share emission** — generated NFS/Samba fragments are valid and injection-safe, installer is idempotent, refuses missing config/required deps, validates staging mount on real root, and writes systemd units/paths consistent with binaries/config (Tasks 3, 10, 12).

## Phase 1 Plan Sequence

From `docs/superpowers/plans/2026-12-26-phase1a-core-foundation.md`:

1. 1A core foundation (complete)
2. 1B tape engine (complete)
3. 1C FUSE layer (complete)
4. 1D SCSI backend (complete)
5. **1E (this plan)** — TOML config, daemon Unix-socket API, CLI, Python dashboard, NFS/Samba export config, installer/systemd, end-to-end acceptance.

## Module Map (created by this plan)

| File | Responsibility |
|---|---|
| `src/appliance/config.zig` | TOML-subset parser, Config schema/defaults, validation with line numbers, policy conversion, path checks |
| `src/appliance/shares.zig` | NFS exports and Samba share fragment renderers |
| `src/appliance/json.zig` | JSON string escaping helper |
| `src/appliance/status.zig` | Status snapshot builder, JSON/text renderers, inventory/tapes sub-renderers |
| `src/appliance/log.zig` | Bounded rotating JSON-line logger |
| `src/appliance/api.zig` | Control command dispatcher (`status`/`inventory`/`tapes`/`tape-init`/`import`/`export`/`seal`/`reclaim`/`pause`/`resume`/`ping`), admin ops vtable, runtime state |
| `src/appliance/control.zig` | Unix-domain socket server (`serveOnce` poll/accept/read/respond/close) |
| `src/appliance/daemon.zig` | Tape setup (emulator/SCSI), directory prep, Core/Fs/Mount/Server orchestration, maintenance loop, signals, clean shutdown |
| `src/appliance/cli.zig` | CLI argument parser, offline config commands, socket client, output/exit codes |
| `src/appliance/acceptance_test.zig` | Env-gated daemon+FUSE+CLI acceptance tests |
| `src/ltocharmd.zig`, `src/ltocharm.zig` | Daemon and CLI binary entry points |
| `web/ltocharm_web.py`, `web/test_ltocharm_web.py` | Stdlib-only read-only dashboard + tests |
| `packaging/config.example.toml`, `packaging/systemd/*.service` | Example config and systemd units |
| `scripts/install.sh`, `scripts/test_install.sh`, `scripts/share-smoke.sh` | Installer, installer test harness, client share smoke test |
| `docs/appliance.md`, `docs/acceptance.md`, `docs/fuse.md`, `docs/scsi.md`, `README.md`, `.github/workflows/ci.yml` | Documentation and CI |

---

### Task 1: TOML config parser, schema, validation, and path checks

**Files:**
- Create: `src/appliance/config.zig`
- Modify: `src/root.zig` (test import)
- Test: `src/appliance/config.zig`

**Interfaces:**
```zig
const TapePolicy = @import("../tape/engine.zig").TapePolicy;

pub const BackendKind = enum { scsi, emulator };
pub const Paths = struct { mount_point: []const u8, state_dir: []const u8, staging_dir: []const u8, index_path: []const u8, control_socket: []const u8, log_file: []const u8 };
pub const TapeConfig = struct {
    backend: BackendKind,
    library_serial: []const u8, library_path: []const u8, drive_serial: []const u8, drive_path: []const u8,
    timeout_ms: u32, erase_timeout_ms: u32, max_block_bytes: usize, max_record_bytes: usize,
    emulator_dir: []const u8, slots: []const []const u8, tape_capacity_bytes: u64,
};
pub const PolicyConfig = struct { chunk_target_bytes: u64, seal_idle_seconds: u64, staging_high_watermark_percent: u8, staging_low_watermark_percent: u8, reclaim_dead_percent: u8 };
pub const FuseConfig = struct { allow_other: bool, max_read: u32, fsname: []const u8, subtype: []const u8 };
pub const DaemonConfig = struct { maintenance_interval_ms: u32, workers: u32 };
pub const SharesConfig = struct { nfs_enabled: bool, nfs_clients: []const []const u8, nfs_options: []const u8, samba_enabled: bool, samba_share_name: []const u8, samba_user: []const u8 };
pub const WebConfig = struct { bind: []const u8, port: u16 };
pub const Config = struct {
    arena: std.heap.ArenaAllocator,
    paths: Paths, tape: TapeConfig, policy: PolicyConfig, fuse: FuseConfig, daemon: DaemonConfig, shares: SharesConfig, web: WebConfig,
    pub fn parse(gpa: std.mem.Allocator, text: []const u8, failure: ?*Failure) ParseError!Config;
    pub fn load(io: std.Io, gpa: std.mem.Allocator, path: []const u8, failure: ?*Failure) !Config;
    pub fn deinit(self: *Config) void;
    pub fn policyBytes(self: *const Config, staging_total_bytes: u64) TapePolicy;
    pub fn checkPaths(io: std.Io, cfg: *const Config) CheckError!void;
};
pub const Failure = struct { line: usize = 0, message: []const u8 = "" };
pub const ParseError = error{ ConfigTooLarge, Syntax, UnknownSection, UnknownKey, DuplicateKey, InvalidValue, InvalidRange, InvalidCombination };
pub const CheckError = error{ StagingUnavailable, StateDirUnavailable, MountPointUnavailable };
```
Schema/defaults (exact keys; `[section]` then `key = value`):
- `[paths]`: `mount_point="/srv/lto_charm"`, `state_dir="/var/lib/lto_charm"`, `staging_dir` (default `state_dir/staging`), `index_path` (default `state_dir/index.db`), `control_socket="/run/lto_charm/control.sock"`, `log_file` (default `state_dir/ltocharmd.log`). Defaults derived from the final `state_dir` when omitted.
- `[tape]`: `backend="scsi"` (`"scsi"`|`"emulator"`), `library_serial=""`, `library_path=""`, `drive_serial=""`, `drive_path=""`, `timeout_ms=60000`, `erase_timeout_ms=14400000`, `max_block_bytes=1048576`, `max_record_bytes=67112960`, `emulator_dir` (default `state_dir/emulator`), `slots=["T1"]`, `tape_capacity_bytes=800000000000`.
- `[policy]`: `chunk_target_bytes=67108864`, `seal_idle_seconds=900`, `staging_high_watermark_percent=80`, `staging_low_watermark_percent=60`, `reclaim_dead_percent=25`.
- `[fuse]`: `allow_other=true`, `max_read=131072`, `fsname="lto_charm"`, `subtype="lto_charm"`.
- `[daemon]`: `maintenance_interval_ms=5000`, `workers=4`.
- `[shares]`: `nfs_enabled=true`, `nfs_clients=["*"]`, `nfs_options="rw,sync,no_subtree_check,sec=sys,fsid=0"`, `samba_enabled=true`, `samba_share_name="lto_charm"`, `samba_user="ltocharm"`.
- `[web]`: `bind="127.0.0.1"`, `port=8080`.
Validation: all path fields absolute (`/` prefix), no ASCII control chars (`< 0x20` or `0x7F`); `mount_point`, share fields (`nfs_clients[*]`, `nfs_options`, `samba_share_name`, `samba_user`) and `web.bind` contain no whitespace/control; `control_socket.len` in `1..=107`; `tape.backend == .scsi` requires exactly one of `library_serial`/`library_path` non-empty and exactly one of `drive_serial`/`drive_path` non-empty (paths absolute); `.emulator` requires `slots.len` in `1..=256` and `tape_capacity_bytes > 0` (slot entries no control chars; `""`/`"-"`/barcode semantics handled by daemon); `timeout_ms >= 1`, `erase_timeout_ms >= 1`, `max_block_bytes` in `4..=0xFF_FFFF`, `max_record_bytes` in `4..=maxInt(u32)`, `chunk_target_bytes >= 1`, `seal_idle_seconds` in `1..=31_536_000`, percent fields `0..=100` with `low <= high`, `reclaim_dead_percent <= 100`, `daemon.workers` in `1..=64`, `maintenance_interval_ms >= 1`, `fuse.max_read` in `4096..=16_777_216`, `fuse.fsname` non-empty, `shares.samba_share_name` in `1..=64` chars and no `[`/`]`/whitespace, `samba_user` non-empty no whitespace, when `nfs_enabled` `nfs_clients` non-empty with each non-empty/whitespace-free and `nfs_options` non-empty/whitespace-free, `web.bind` non-empty, `web.port` in `1..=65535`. `Failure.line` is the 1-based offending line for syntax/key/value errors, 0 for cross-field errors; `message` is a static literal. `load` reads up to 256 KiB from the path (missing path propagates `error.FileNotFound`; oversized -> `ConfigTooLarge`). `policyBytes(total)` computes high/low bytes with u128 arithmetic as `total * percent / 100` and `seal_idle_ns = seal_idle_seconds * 1_000_000_000` (fits i64 by validated range), chunk/reclaim from config. `checkPaths`: open `state_dir`, `staging_dir`, `mount_point` as directories via `std.Io.Dir.cwd().openDir(io, path, .{})`; map any state failure -> `StateDirUnavailable`, staging -> `StagingUnavailable`, mount -> `MountPointUnavailable`.
Tests:
```zig
test "appliance config: parses full config and applies validated defaults" {
    // Full TOML text (comments, every section, escaped strings, arrays, bools, ints) -> assert every field.
    // Empty/minimal config -> assert defaults: paths.mount_point "/srv/lto_charm", state_dir "/var/lib/lto_charm",
    //   staging_dir "/var/lib/lto_charm/staging", index_path "/var/lib/lto_charm/index.db",
    //   control_socket "/run/lto_charm/control.sock", log_file "/var/lib/lto_charm/ltocharmd.log",
    //   tape.backend .scsi, timeout_ms 60000, erase_timeout_ms 14400000, max_block_bytes 1048576,
    //   max_record_bytes 67112960, emulator_dir "/var/lib/lto_charm/emulator", slots {"T1"},
    //   tape_capacity_bytes 800000000000; policy defaults 67108864/900/80/60/25; fuse defaults true/131072/"lto_charm"/"lto_charm";
    //   daemon 5000/4; shares defaults true/{"*"}/nfs options/samba true/"lto_charm"/"ltocharm"; web "127.0.0.1"/8080.
    // Config with [paths] state_dir="/data/state" and omitted derived paths -> staging/index/log/emulator derived under /data/state.
    // policyBytes(1000 * 1024 * 1024) -> high = 80% bytes, low = 60% bytes, seal_idle_ns = 900e9, chunk/reclaim match.
}
test "appliance config: rejects malformed and invalid configs with line numbers" {
    // Each case asserts the error member and failure.line where line-specific (e.g. line 2) and non-empty message:
    // unknown section "[bogus]", unknown key, duplicate key, malformed line "x =", unterminated string, bad array,
    // invalid backend, relative mount_point "srv", zero/negative int, empty control_socket/long socket path,
    // scsi both serial+path, scsi neither, emulator empty slots, low > high, reclaim 101, max_block_bytes 3 and 0x1000000,
    // max_record_bytes 3 and 0x1_0000_0000, seal_idle_seconds 0, max_read 4096-1, port 0/65536, share name "a b"/"a]b",
    // nfs_clients empty, nfs_options with newline, web.bind empty.
    // checkPaths: temp dirs for state/staging/mount -> ok; each missing -> StagingUnavailable/StateDirUnavailable/MountPointUnavailable.
}
```
Add `_ = @import("appliance/config.zig");` to `src/root.zig`.

- [ ] **Step 1: Write failing tests in `src/appliance/config.zig`**
- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors for missing module.

- [ ] **Step 3: Implement config parser, validation, policy, path checks**

Implement using `std.heap.ArenaAllocator` inside `Config` for all owned strings/slices; initialize defaults in the arena before applying keys; parse line-by-line tracking section; reject malformed syntax with line number. `deinit` calls `arena.deinit()`. `checkPaths` uses `std.Io.Dir.cwd().openDir`.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test` and `zig fmt --check build.zig src`
Expected: PASS (existing 153/7 tests plus 2 new).

- [ ] **Step 5: Commit**

```bash
git add src/appliance/config.zig src/root.zig
git commit -m "feat: add appliance TOML config parser and validation"
```

---

### Task 2: SCSI mail-slot import/export

**Files:**
- Modify: `src/scsi/library.zig`, `src/scsi/fake.zig`, `src/scsi/backend.zig`
- Test: `src/scsi/library.zig`, `src/scsi/backend.zig`

**Interfaces:**
```zig
// src/scsi/library.zig
pub const MoveError = error{ NoMailSlot, MailSlotEmpty, MailSlotFull, SlotEmpty, SlotOccupied, InvalidSlot, MoveFailed, ReadFailed };
// Library gains fields io_addresses: []u16 = &.{} (freed in deinit) and methods:
pub fn importCartridge(self: *Library, slot: u32) MoveError!void; // MOVE MEDIUM io -> storage slot
pub fn exportCartridge(self: *Library, slot: u32) MoveError!void; // MOVE MEDIUM storage slot -> io
// src/scsi/backend.zig
pub fn importCartridge(self: *ScsiBackend, slot: u32) Library.MoveError!void;
pub fn exportCartridge(self: *ScsiBackend, slot: u32) Library.MoveError!void;
// src/scsi/fake.zig
// FakeOptions gains: mail_slot: ?[]const u8 = null (null empty, "" present unlabelled, else barcode)
// FakeLibrary gains owned io_cartridge: ?[]u8 + io_present: bool state; READ ELEMENT STATUS type 3 reflects it.
```
Rules:
- `Library.inventory` additionally reads element type 3 (import/export) best-effort: on success replaces `io_addresses` with the descriptor addresses (gpa); on read/parse error clears it (empty) without failing inventory (existing libraries remain supported). `deinit` frees both slices.
- `importCartridge(slot)`: `inventory(self.gpa)` (defer deinit) to refresh storage map/state; if `slot == 0 or slot > inv.slots.len` -> `InvalidSlot`; read element type 3 fresh (failure -> `ReadFailed`); pick the lowest-address import/export element; none -> `NoMailSlot`; if `!element.full` -> `MailSlotEmpty`; if `inv.slots[slot-1].present` -> `SlotOccupied`; issue `MOVE MEDIUM(0, io_address, storage_addresses[slot-1])`; transport/check-condition/non-GOOD -> `MoveFailed`.
- `exportCartridge(slot)`: same inventory; slot bounds -> `InvalidSlot`; if `!inv.slots[slot-1].present` -> `SlotEmpty`; read element type 3 fresh (failure -> `ReadFailed`); none -> `NoMailSlot`; if element.full -> `MailSlotFull`; issue `MOVE MEDIUM(0, storage_addresses[slot-1], io_address)`; failure -> `MoveFailed`.
- `ScsiBackend.importCartridge`/`exportCartridge` forward to `library`.
- FakeLibrary: `mail_slot` option initializes io state (duplicate barcode if non-null; `io_present = entry != null`); deinit frees io barcode; READ ELEMENT STATUS type 3 descriptor `full = io_present`, `PVolTag = io_cartridge` when present and non-empty. MOVE MEDIUM additionally supports: import (`source == io_element`, destination storage address, `io_present`, target slot not present) -> move barcode ownership from io to slot (`slot.barcode = io_cartridge` or null, `slot.present = true`, `io_present = false`, `io_cartridge = null`; target slot was not present so its blocks remain empty); export (`source` storage address, `destination == io_element`, slot present, `!io_present`) -> move slot barcode to io (`io_present = true`, `io_cartridge = slot.barcode` or null, `slot.present = false`, `slot.barcode = null`; free slot blocks since cartridge left library). Existing load/unload moves unchanged.
- Tests:
```zig
test "scsi library: mail-slot import and export move cartridges and report state" {
    // Fake tl2000 slots .{ "T1", null }, mail_slot "M1".
    // importCartridge(2) -> ok; fake slot2 present barcode "M1"; inventory shows M1 at slot2; fake io empty.
    // exportCartridge(2) -> ok; slot2 empty; fake io_present && io_cartridge "M1"; inventory slot2 absent.
    // importCartridge(0)/importCartridge(99) -> InvalidSlot; exportCartridge(2) now SlotEmpty.
}
test "scsi library: mail-slot error mapping" {
    // Fake slots .{ "T1" }, mail_slot null: importCartridge(1) -> MailSlotEmpty; exportCartridge(1) -> ok (moves T1 to io).
    // Fake slots .{ "T1" }, mail_slot "M1": exportCartridge(1) -> MailSlotFull; importCartridge(1) -> SlotOccupied; fail_next_move=true -> MoveFailed.
}
test "scsi backend: mail-slot import and export delegate through ScsiBackend" {
    // Fake library + drive, ScsiBackend.create; importCartridge(2)/exportCartridge(2) delegate to Library state (check fake io/slot).
}
```
Add no root import changes (files already imported).

- [ ] **Step 1: Write failing tests (library/backend)** — RED expected compile errors for missing methods/fields.
- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors.

- [ ] **Step 3: Implement Library/FakeLibrary/ScsiBackend mail-slot moves**

Keep io barcode ownership clean on move (no double-free); preserve existing inventory/load/unload behavior and tests.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test` and `zig fmt --check build.zig src`
Expected: PASS (existing + 3 new).

- [ ] **Step 5: Commit**

```bash
git add src/scsi/library.zig src/scsi/fake.zig src/scsi/backend.zig
git commit -m "feat: add SCSI mail-slot import and export"
```

---

### Task 3: FUSE export support and NFS/Samba config renderers

**Files:**
- Modify: `src/fuse/abi.zig`, `src/fuse/fs.zig`
- Create: `src/appliance/shares.zig`
- Modify: `src/root.zig` (test import)
- Test: `src/fuse/abi.zig`, `src/fuse/fs.zig`, `src/appliance/shares.zig`

**Interfaces:**
```zig
// src/fuse/abi.zig
pub const FUSE_EXPORT_SUPPORT: u32 = 1 << 4;
pub const INIT_FLAGS: u32 = FUSE_POSIX_LOCKS | FUSE_FLOCK_LOCKS | FUSE_EXPORT_SUPPORT; // 1042
// src/appliance/shares.zig
const config = @import("config.zig");
pub fn renderNfsExports(allocator: std.mem.Allocator, cfg: *const config.Config) ![]u8;
pub fn renderSambaShare(allocator: std.mem.Allocator, cfg: *const config.Config) ![]u8;
```
Rules:
- `FUSE_EXPORT_SUPPORT` enables kernel NFS export support (`.`/`..` lookups are already handled through `Core.lookup`); add it to `INIT_FLAGS` and update abi/fs tests that assert the flag value (now `(1<<1)|(1<<4)|(1<<10) = 1042`). Add an fs test that raw LOOKUP of `.` on root and `..` on a child directory return valid EntryOuts (root/child ids).
- `renderNfsExports`: if `cfg.shares.nfs_enabled == false`, return exactly `# NFS export disabled\n`. Otherwise return:
  ```
  # Generated by lto_charm; do not edit by hand.
  <mount_point> <clients joined by spaces>(<nfs_options>)
  ```
  i.e. each client is rendered as `<client>(<options>)` separated by single spaces on one line (e.g. `/srv/lto_charm *(rw,sync,no_subtree_check,sec=sys,fsid=0)\n`), trailing newline.
- `renderSambaShare`: if `samba_enabled == false`, return `# Samba share disabled\n`. Otherwise return exactly:
  ```
  # Generated by lto_charm; do not edit by hand.
  [<samba_share_name>]
     comment = lto_charm tape-backed NAS
     path = <mount_point>
     browseable = yes
     read only = no
     guest ok = no
     valid users = <samba_user>
  ```
  with trailing newline (three-space indentation before keys).
- Tests:
```zig
test "fuse abi: export support flag included in INIT_FLAGS" { /* abi.FUSE_EXPORT_SUPPORT == 16; abi.INIT_FLAGS == 1042 */ }
test "fuse export: lookup dot and dotdot return directory entries" {
    // TestEnv core; Fs.init; INIT; make dir "docs" (or via Core.mkdir); raw LOOKUP root "." -> EntryOut nodeid 1 mode dir;
    // create child dir and LOOKUP child ".." -> EntryOut root nodeid 1; LOOKUP root ".." -> root.
}
test "appliance shares: renders NFS exports and Samba share from config" {
    // Config with mount "/srv/lto_charm", nfs_clients {"192.168.1.0/24","10.0.0.5"}, custom options, share name "nas", user "alice":
    // assert exact output strings; default disabled flags return exact disabled comments.
}
```
`src/root.zig` adds `_ = @import("appliance/shares.zig");`.

- [ ] **Step 1: Write failing tests in abi/fs/shares** — RED expected compile/test failures.
- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL.

- [ ] **Step 3: Implement export flag and share renderers**

Update `abi.zig` constants/tests, add fs lookup export test, implement deterministic share renderers using `std.ArrayList(u8)`; no allocation leaks.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test` and `zig fmt --check build.zig src`
Expected: PASS (existing + 3 new).

- [ ] **Step 5: Commit**

```bash
git add src/fuse/abi.zig src/fuse/fs.zig src/appliance/shares.zig src/root.zig
git commit -m "feat: add FUSE export support and share config renderers"
```

---

### Task 4: JSON escaping helper and status snapshot/rendering

**Files:**
- Create: `src/appliance/json.zig`, `src/appliance/status.zig`
- Modify: `src/root.zig` (test imports)
- Test: `src/appliance/json.zig`, `src/appliance/status.zig`

**Interfaces:**
```zig
// src/appliance/json.zig
pub fn appendEscaped(list: *std.ArrayList(u8), allocator: std.mem.Allocator, input: []const u8) !void; // raw escaped content, no surrounding quotes
pub fn appendQuoted(list: *std.ArrayList(u8), allocator: std.mem.Allocator, input: []const u8) !void; // adds "..." with escapes
pub fn escape(allocator: std.mem.Allocator, input: []const u8) ![]u8;
// src/appliance/status.zig
const tape_types = @import("../tape/types.zig");
const backend_mod = @import("../tape/backend.zig");
const Core = @import("../core.zig").Core;
pub const SlotStatus = struct { slot: u32, present: bool, barcode: ?[]u8, tape_state: ?tape_types.TapeState };
pub const TapeStatus = struct { id: u64, barcode: []u8, state: tape_types.TapeState, slot: ?u32, capacity_bytes: u64, used_bytes: u64, live_bytes: u64, dead_bytes: u64, next_seq: u64 };
pub const JobStatus = struct { id: u64, kind: tape_types.JobKind, state: tape_types.JobState, target_id: ?u64, attempts: u32, last_error: ?[]u8 };
pub const ErrorStatus = struct { job_id: u64, kind: tape_types.JobKind, last_error: []u8, updated_ns: i64 };
pub const Status = struct {
    now_ns: i64, started_ns: i64, paused: bool, maintenance_interval_ms: u32,
    staging_used_bytes: u64, staging_capacity_bytes: u64, staging_high_watermark_bytes: u64, staging_low_watermark_bytes: u64, staging_used_percent: u32,
    loaded_slot: ?u32, loaded_barcode: ?[]u8,
    total_live_bytes: u64, total_dead_bytes: u64, total_used_bytes: u64, total_capacity_bytes: u64, usable_tapes: u32,
    slots: []SlotStatus, tapes: []TapeStatus, jobs_current: []JobStatus, errors: []ErrorStatus,
    pub fn deinit(self: *Status, allocator: std.mem.Allocator) void;
};
pub fn build(allocator: std.mem.Allocator, core: *Core, backend: backend_mod.TapeBackend, paused: bool, started_ns: i64, now_ns: i64, maintenance_interval_ms: u32, max_errors: usize) !Status;
pub fn renderJson(allocator: std.mem.Allocator, s: *const Status) ![]u8;
pub fn renderText(allocator: std.mem.Allocator, s: *const Status) ![]u8;
pub fn renderInventoryJson(allocator, s) ![]u8; pub fn renderTapesJson(allocator, s) ![]u8;
pub fn renderInventoryText(allocator, s) ![]u8; pub fn renderTapesText(allocator, s) ![]u8;
```
JSON escaping: `"` -> `\"`, `\` -> `\\`, `\n` -> `\n`, `\r` -> `\r`, `\t` -> `\t`, other bytes `< 0x20` -> `\u00XX`; bytes >= 0x20 pass through.
Status.build rules:
- Caller must hold the Core lock (daemon/API); build does not lock.
- Staging: `used = core.stagingUsageBytes()`, `statfs = core.statfs()`, `capacity = blocks * bsize`; watermarks from `core.tape.?.policy.staging_high_watermark_bytes` / low (0 if no tape engine); `used_percent = if capacity==0 then 0 else used*100/capacity` (u128 clamp to u32).
- Inventory: call `backend.inventory(allocator)` (defer deinit) -> slots copied with owned barcode duplicates; loaded_slot; loaded_barcode = barcode of slot matching loaded_slot (owned duplicate) if present.
- Tapes: `core.listTapes(allocator)` -> duplicate barcodes into Status; `usable_tapes` = count state `.blank` or `.active`; sum capacity/used/live/dead over tapes; free infos via `core.freeTapeInfos`.
- For each slot with a barcode, find tape with matching barcode in tapes and set `tape_state` (else null).
- Jobs: query `core.index.db` `jobs` table: current = `SELECT id, kind, state, target_id, attempts, last_error FROM jobs WHERE state IN (1,2) ORDER BY priority ASC, id ASC`; map kinds/states via explicit validated mapping (invalid rows skipped or error). Errors: failed jobs `SELECT id, kind, last_error, updated_ns FROM jobs WHERE state = 4 AND last_error IS NOT NULL ORDER BY updated_ns DESC, id DESC LIMIT ?` (bind max_errors). Owned last_error duplicates.
- If `core.tape == null`, slots/tapes/current/errors empty, watermarks 0, loaded null; do not error.
JSON schema (single line, no trailing newline, exact keys):
```
{"ok":true,"now_ns":N,"started_ns":N,"paused":false,"maintenance_interval_ms":N,
 "staging":{"used_bytes":N,"capacity_bytes":N,"high_watermark_bytes":N,"low_watermark_bytes":N,"used_percent":N},
 "drive":{"loaded_slot":N|null,"loaded_barcode":"..."|null},
 "capacity":{"live_bytes":N,"dead_bytes":N,"used_bytes":N,"capacity_bytes":N,"usable_tapes":N},
 "slots":[{"slot":N,"present":bool,"barcode":"..."|null,"tape_state":"blank"|null}],
 "tapes":[{"id":N,"barcode":"...","state":"blank","slot":N|null,"capacity_bytes":N,"used_bytes":N,"live_bytes":N,"dead_bytes":N,"next_seq":N}],
 "jobs":{"pending":N,"running":N,"current":[{"id":N,"kind":"seal_pressure","state":"pending","target_id":N|null,"attempts":N,"last_error":"..."|null}]},
 "errors":[{"job_id":N,"kind":"tape_init","last_error":"...","updated_ns":N}]}
```
Render compact single-line JSON (no whitespace outside string values, no trailing newline). Tests assert exact substrings like `"ok":true`, `"loaded_slot":1`, `"loaded_barcode":"T1"`, `"tape_state":"blank"`, `"usable_tapes":1`, `"pending":1`, `"last_error":"TapeNotFound"`; enum names via `@tagName`.
Text format (no trailing newline; lines separated by `\n`):
```
daemon: ok paused=<bool> uptime_seconds=<max(0, (now_ns - started_ns) / 1_000_000_000)> maintenance_interval_ms=<n>
staging: used_bytes=<n> capacity_bytes=<n> high_watermark_bytes=<n> low_watermark_bytes=<n> used_percent=<n>
drive: empty
| drive: slot=<slot> tape=<barcode or "-">
capacity: live_bytes=<n> dead_bytes=<n> used_bytes=<n> capacity_bytes=<n> usable_tapes=<n>
slots: <n>
  slot=<slot> present=<bool> barcode=<barcode or "-"> tape_state=<state or "-">
tapes: <n>
  id=<id> barcode=<barcode> state=<state> slot=<slot or "-"> capacity_bytes=<n> used_bytes=<n> live_bytes=<n> dead_bytes=<n> next_seq=<n>
jobs: pending=<n> running=<n>
  job id=<id> kind=<kind> state=<state> target=<id or "-"> attempts=<n> last_error=<err or "-">
errors: <n>
  job_id=<id> kind=<kind> last_error=<err> updated_ns=<n>
```
`renderInventoryJson` = `{"ok":true,"slots":[...]}`; `renderTapesJson` = `{"ok":true,"tapes":[...]}`; inventory text = `slots: <n>` + slot lines; tapes text = `tapes: <n>` + tape lines.
Tests:
```zig
test "appliance json: escapes quotes backslashes and control bytes" {
    // input "a\"b\\c\nd\te\x01f" -> `a\"b\\c\nd\te\u0001f`; appendQuoted wraps in quotes; UTF-8 "é" passes through.
}
test "appliance status: builds snapshot from emulator Core and renders JSON/text" {
    // TapeEnv slots .{"T1","T2"} capacity 8MiB with emulator heap; initializeTape("T1",1000);
    // create file/write 100 bytes so staging_used >0; enqueue recall job for target 99999 (pending, not run);
    // request tape_init for target 99999 + runPendingJobs -> failure; job marked failed last_error "TapeNotFound" (or actual error name).
    // build status paused=false started=1000 now=2000 maintenance=5000 max_errors=5:
    //   staging_used_bytes == usage, high/low watermarks from policy, loaded_slot 1, loaded_barcode "T1";
    //   slots len 2: slot1 present T1 tape_state .blank, slot2 present T2 tape_state .unformatted;
    //   tapes len 2 (T1 capacity 8MiB, T2 unformatted capacity 0), usable_tapes 1, total_capacity_bytes 8MiB;
    //   jobs_current contains pending recall target 99999; errors contains kind tape_init last_error matching failed job;
    // renderJson contains exact fragments above and no newline; renderText contains lines above; renderInventoryJson/Text and renderTapesJson/Text contain slots/tapes.
    // Deinit frees all (testing.allocator leak check).
}
```
Add both imports to `src/root.zig`.

- [ ] **Step 1: Write failing tests in `json.zig` and `status.zig`**
- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors.

- [ ] **Step 3: Implement json helper and status snapshot/rendering**

Use SQL queries through `core.index.db` (prepare/bind/step/finalize). Own all strings/slices; `Status.deinit` frees slots barcodes, loaded barcode, tapes barcodes, job last_errors, errors last_error, slices. Rendering allocates via `std.ArrayList(u8)`.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test` and `zig fmt --check build.zig src`
Expected: PASS (existing + 2 new).

- [ ] **Step 5: Commit**

```bash
git add src/appliance/json.zig src/appliance/status.zig src/root.zig
git commit -m "feat: add appliance status snapshot and JSON/text renderers"
```

---

### Task 5: Rotating logger and control API dispatcher

**Files:**
- Create: `src/appliance/log.zig`, `src/appliance/api.zig`
- Modify: `src/root.zig` (test imports)
- Test: `src/appliance/log.zig`, `src/appliance/api.zig`

**Interfaces:**
```zig
// src/appliance/log.zig
pub const Logger = struct {
    io: std.Io, gpa: std.mem.Allocator, path: []u8, max_bytes: usize, mutex: std.Io.Mutex = .init,
    pub fn init(io: std.Io, gpa: std.mem.Allocator, path: []const u8, max_bytes: usize) !Logger;
    pub fn deinit(self: *Logger) void;
    pub fn write(self: *Logger, event: []const u8, detail: []const u8, now_ns: i64) void; // best-effort, never fails caller
};
// src/appliance/api.zig
pub const AdminOps = struct {
    ctx: *anyopaque,
    vtable: *const VTable,
    pub const VTable = struct {
        importToSlot: *const fn (ctx: *anyopaque, slot: u32) anyerror!void,
        exportFromSlot: *const fn (ctx: *anyopaque, slot: u32) anyerror!void,
    };
    pub fn importToSlot(self: AdminOps, slot: u32) anyerror!void;
    pub fn exportFromSlot(self: AdminOps, slot: u32) anyerror!void;
};
pub const RuntimeState = struct {
    paused: std.atomic.Value(bool) = .init(false),
    started_ns: i64,
};
pub const Api = struct {
    gpa: std.mem.Allocator, io: std.Io, core: *Core, fs: *Fs, backend: TapeBackend,
    admin: ?AdminOps, state: *RuntimeState, logger: ?*Logger = null,
    pub fn handleLine(self: *Api, allocator: std.mem.Allocator, line: []const u8, now_ns: i64) ![]u8;
};
```
Logger: `init` returns `error.InvalidMaxBytes` when `max_bytes < 64`, otherwise duplicates `path` with `gpa`. `write` formats one JSON line: `{"ts_ns":<n>,"event":"<escaped>","detail":"<escaped>"}\n` using `json.appendQuoted`, truncating `event`/`detail` inputs as needed so the final formatted line length `<= max_bytes`; it opens the existing file (if any) to read its size via `std.Io.Dir.cwd().openFile`/`stat`, and if `size > 0 and size + line.len > max_bytes`, calls `std.Io.Dir.renameAbsolute(self.path, rotated_path, self.io)` with `rotated_path = "<path>.1"` (replacing any existing `.1`) and creates/truncates `self.path`; otherwise opens/creates `self.path` without truncating and appends the line with a full write loop; close file. All filesystem errors are ignored (best-effort, never fails caller). Lock `mutex` via `std.Io.Threaded.mutexLockUncancelable`/`mutexUnlock` around each write; `deinit` frees `path`.
Api rules:
- `handleLine(allocator, line, now_ns)`: trim `\r\n`, spaces/tabs; empty -> error response; split tokens on spaces/tabs via tokenize; max 1024 bytes line (if longer -> error). Last token `"json"` or `"text"` selects format and is removed; default text. Dispatch (exact command strings, arg counts):
  - `ping` (0 args): JSON `{"ok":true}`; text `pong`.
  - `status`, `inventory`, `tapes` (0 args): lock core via `fs.lockCore()`, call `status.build(allocator, core, backend, state.paused.load(.acquire), state.started_ns, now_ns, maintenance_interval_ms, 10)`, unlock; render JSON/text (all/status, inventory, tapes); free Status.
  - `tape-init <barcode>` (1 non-empty arg): lock; `core.initializeTape(barcode, now_ns)` result; unlock; success JSON `{"ok":true,"barcode":"..."}`, text `initialized <barcode>`; log event `"tape_init"` detail barcode; errors mapped by `errorMessage`.
  - `import <slot>` / `export <slot>` (1 arg decimal u32 >=1; parse failure -> InvalidSlot): require `admin != null` else error `Unsupported` ("operation not supported by this backend"); lock; call admin.importToSlot/exportFromSlot; then `core.refreshInventory(now_ns)` (if this fails return its error after move; log); unlock; success JSON `{"ok":true,"slot":N,"action":"import"|"export"}`, text `imported cartridge into slot N` / `exported cartridge from slot N`; log event `"import"`/`"export"` detail slot; errors mapped.
  - Job helper `runJob(job_id, now_ns)`: loop up to 4096 iterations: `jobs.getState(&core.index, job_id)`; `.done` -> success; `.failed` -> query `last_error` string, log event `"job_failed"` detail `<job id>: <last_error>` if logger set, return error.JobFailed; `.pending`/`.running` -> call `_ = core.runPendingJobs(now_ns, 1) catch |err| { /* if this failed another job, the target may still be pending; log api_error/job_failed detail and continue the loop; */ };` then loop. If limit exceeded -> error.JobFailed. Caller must hold core lock while running helper.
  - `seal [pressure|idle]` (0 or 1 arg; default pressure): lock; kind enum; `job_id = try core.requestJob(kind, null, now_ns)`; `try runJob(job_id, now_ns)`; unlock; success JSON `{"ok":true,"job_id":N,"mode":"pressure"|"idle"}`, text `seal <mode> job <id> done`; log event `"seal"` detail mode; errors logged/mapped.
  - `reclaim [<tape-id>]` (0 or 1 decimal u64): lock; if arg present enqueue `.reclaim` with target; else `const engine = if (core.tape) |*e| e else return error.NoTapeBackend; const cands = try engine.reclaimCandidates(&core.index, self.gpa, now_ns); defer self.gpa.free(cands);` enqueue reclaim for each; run each job via `runJob` to completion; collect ids (use allocator list); unlock; JSON `{"ok":true,"reclaimed":[ids...]}`; text `no reclaim candidates` if empty else `reclaimed tapes: <id> <id>`; log event `"reclaim"` detail ids; errors mapped.
  - `pause` / `resume` (0 args): `state.paused.store(true/false, .release)`; JSON `{"ok":true,"paused":bool}`, text `background jobs paused` / `background jobs resumed`; log event.
  - Unknown/arg count -> error response `"unknown command"` / `"invalid arguments"` (text `error: ...`).
- All error responses: JSON `{"ok":false,"error":"<message>"}`; text `error: <message>`; `errorMessage(err)`: `TapeNotFound` -> `"tape not found"`, `TapeMissing` -> `"tape missing"`, `TapeUnavailable` -> `"tape unavailable"`, `NoUsableTape` -> `"no usable tape"`, `NoTapeBackend` -> `"no tape backend"`, `JobFailed` -> `"job failed"`, `SlotEmpty` -> `"slot is empty"`, `SlotOccupied` -> `"slot is occupied"`, `MailSlotEmpty` -> `"mail slot is empty"`, `MailSlotFull` -> `"mail slot is full"`, `NoMailSlot` -> `"no mail slot"`, `InvalidSlot` -> `"invalid slot"`, `MoveFailed` -> `"move medium failed"`, `Unsupported` -> `"operation not supported by this backend"`, else `@errorName(err)`. Log each API error with event `"api_error"` detail `<command>: <message>` when logger set. `handleLine` appends no trailing newline; control server appends it.
- Tests:
```zig
test "appliance log: rotates at size bound and keeps recent entries" {
    // temp dir + log path; Logger.init(io, alloc, path, 160); write 5 events with long details; deinit;
    // read path and path.1: both sizes <= 160, current contains last event, rotated contains an earlier event;
    // init again appends/keeps bounded; deinit frees (testing.allocator).
}
test "appliance api: commands dispatch status, tape init, seal, reclaim, pause/resume, and errors" {
    // TestEnv (Core no backend?) -> use TapeEnv emulator slots .{"T1"} capacity 8MiB; create Fs over core; Fs.init;
    // backend = emulator.backend(); RuntimeState{started_ns=1000}; Api{...}.
    // ping text -> "pong"; ping json -> {"ok":true}.
    // status text contains "daemon: ok paused=false"; status json contains "\"ok\":true".
    // tape-init T1 -> JSON ok true barcode T1; status/tapes shows T1 blank; tape-init NOPE -> error "tape not found" (json ok false).
    // create the staged file through Core directly before exercising Api (single-threaded test):
    //   createFile/writeFile in core; seal text -> "seal pressure job ... done"; staging usage 0; version archived.
    // pause json -> {"ok":true,"paused":true}; status contains paused=true; resume -> false.
    // import 1 with admin null -> error "operation not supported by this backend"; export 1 same.
    // reclaim with no candidates -> "no reclaim candidates" text; invalid command -> error "unknown command"; bad args -> error.
    // Optional logger temp: open Logger and set api.logger; after tape-init check log file contains "tape_init".
    // Check Fs lock not left locked (call fs.lockCore(); fs.unlockCore() after commands).
}
```
Add both imports to `src/root.zig`.

- [ ] **Step 1: Write failing tests in `log.zig` and `api.zig`** — RED expected compile errors.
- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL.

- [ ] **Step 3: Implement logger and API dispatcher**

Implement all commands with explicit lock/unlock around Core/backend access; never return from inside a locked region without unlocking (store result error union, unlock after). Use `src/tape/jobs.zig` for job state queries and `src/appliance/status.zig` renderers. For `seal`/`reclaim`, return job failure errors after unlocking.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test` and `zig fmt --check build.zig src`
Expected: PASS (existing + 2 new).

- [ ] **Step 5: Commit**

```bash
git add src/appliance/log.zig src/appliance/api.zig src/root.zig
git commit -m "feat: add rotating logger and control API dispatcher"
```

---

### Task 6: Unix-socket control server

**Files:**
- Create: `src/appliance/control.zig`
- Modify: `src/root.zig` (test import)
- Test: `src/appliance/control.zig`

**Interfaces:**
```zig
const api_mod = @import("api.zig");
pub const ControlServer = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    socket_path: []u8, // owned copy
    fd: std.os.linux.fd_t,
    pub fn init(io: std.Io, gpa: std.mem.Allocator, socket_path: []const u8) !ControlServer;
    pub fn deinit(self: *ControlServer) void; // close fd and unlink socket_path (ignore errors); free path
    pub fn serveOnce(self: *ControlServer, api: *api_mod.Api, timeout_ms: i32, now_ns: i64) !bool;
};
```
Rules:
- Raw Linux Unix sockets: local `SockAddrUn = extern struct { family: u16, path: [108]u8 }` (zeroed; `family = std.os.linux.AF.UNIX`; copy path; require `1 <= socket_path.len <= 107` else `error.NameTooLong`). `init`: `std.os.linux.socket(std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM | std.os.linux.SOCK.CLOEXEC, 0)` (errno != SUCCESS -> `error.SocketFailed`); `bind(fd, @ptrCast(&addr), @intCast(2 + socket_path.len + 1))` (errno ADDRINUSE -> `error.AddressInUse`, other -> `error.BindFailed`); `listen(fd, 16)` (failure -> `error.ListenFailed`). Do NOT unlink a pre-existing socket path in `init` (stale paths fail `AddressInUse`; systemd RuntimeDirectory cleans on restart).
- `serveOnce`: `var pfd = [1]std.os.linux.pollfd{ .{ .fd = self.fd, .events = std.os.linux.POLL.IN, .revents = 0 } };` call `std.os.linux.poll(&pfd, 1, timeout_ms)`; errno INTR -> return false; other non-SUCCESS -> `error.PollFailed`; if `(pfd[0].revents & (std.os.linux.POLL.IN | std.os.linux.POLL.HUP | std.os.linux.POLL.ERR)) == 0` return false. Accept with `std.os.linux.accept4(self.fd, null, null, std.os.linux.SOCK.CLOEXEC)`: errno INTR/AGAIN -> return false; other error -> `error.AcceptFailed`. On connection: read into `[4096]u8` with `std.os.linux.read` loop (retry EINTR) until a `\n` is seen, EOF, or buffer full; take bytes before first `\n` (or all read on EOF). If request length > 1024 -> write text error `error: request too long\n`; otherwise call `api.handleLine(self.gpa, line, now_ns)` (on allocation failure reply `error: out of memory\n`), append `\n`, write all with `std.os.linux.write` loop (retry EINTR), free reply, close connection fd, return true. Close connection fd on every path; write/read errors are nonfatal (still return true).
- `deinit`: `std.os.linux.close(self.fd)`; `std.Io.Dir.cwd().deleteFileAbsolute(self.io, self.socket_path) catch {};` free `socket_path`.
- Tests:
```zig
test "appliance control: serves JSON and text requests and cleans up socket" {
    // Temp dir short socket path (use /tmp/lto-charm-test-<pid>-control.sock or temp path < 100 chars, cleanup in defer).
    // Build minimal Api with TestEnv/TapeEnv Core+Fs+emulator backend; RuntimeState started_ns=1000.
    // ControlServer.init; spawn thread running loop: while !stop.load: _ = server.serveOnce(&api, 50, 1000) catch ...;
    // Client raw Unix socket connect (test helper) sends "ping json\n", reads until EOF/newline -> {"ok":true};
    // sends "status text\n" -> contains "daemon: ok"; unknown command -> "error: unknown command"; then set stop, join thread;
    // deinit -> socket path no longer exists; init again on same path succeeds (proves cleanup).
    // Leak check via std.testing.allocator.
}
```
Add import to `src/root.zig`.

- [ ] **Step 1: Write failing control server test**
- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors.

- [ ] **Step 3: Implement ControlServer**

Use raw `std.os.linux` socket syscalls and `errno(rc)`; careful EINTR loops and close on all paths; request buffer 4097 bytes; response allocation freed after write. Avoid blocking accept beyond poll timeout (poll before accept).

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test` and `zig fmt --check build.zig src`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/appliance/control.zig src/root.zig
git commit -m "feat: add Unix-socket control server"
```

---

### Task 7: Daemon runtime, tape setup, `ltocharmd` binary, and build wiring

**Files:**
- Create: `src/appliance/daemon.zig`, `src/ltocharmd.zig`
- Modify: `build.zig`, `src/root.zig` (test import for daemon.zig)
- Test: `src/appliance/daemon.zig` (unit tests; end-to-end in Task 11)

**Interfaces:**
```zig
// src/appliance/daemon.zig
const TapeSetup = struct {
    gpa: std.mem.Allocator,
    backend: TapeBackend,
    admin: ?api.AdminOps = null,
    emulator: ?*Emulator = null,
    scsi: ?*ScsiBackend = null,
    pub fn init(io: std.Io, gpa: std.mem.Allocator, cfg: *const config.Config) !TapeSetup;
    pub fn deinit(self: *TapeSetup) void;
};
pub var stop_requested: std.atomic.Value(bool) = .init(false);
pub fn installSignalHandlers() void; // SIGTERM/SIGINT set stop_requested; best-effort
pub const RunOptions = struct { stop: ?*std.atomic.Value(bool) = null, install_signals: bool = true };
pub fn run(io: std.Io, gpa: std.mem.Allocator, cfg: *const config.Config, options: RunOptions) !void;
// src/ltocharmd.zig
pub fn main(init: std.process.Init) !void; // parses --config PATH (default /etc/lto_charm/config.toml), --help; loads config, installs signals, daemon.run; errors to stderr exit 1
// build.zig: add executable modules for src/ltocharmd.zig and src/ltocharm.zig sharing SQLite C source/translate-c import;
// b.installArtifact for both so `zig build` produces zig-out/bin/ltocharmd and zig-out/bin/ltocharm.
```
Rules:
- `TapeSetup.init`: `.emulator`: allocate `*Emulator` via gpa.create; build temporary `[]?[]const u8` slot option from cfg.tape.slots (`"-"` -> null/empty slot, `""` -> present unlabelled, other -> barcode), allocate via gpa and free after `Emulator.init(io, gpa, cfg.tape.emulator_dir, .{ .slots = ..., .tape_capacity_bytes = cfg.tape.tape_capacity_bytes })`; store `emulator`, `backend = emulator.backend()`, admin null. `.scsi`: resolve library path = `discover.resolve(io, gpa, if library_path non-empty then .{ .path = library_path } else .{ .serial = library_serial }, .{})` and drive similarly; free resolved after `ScsiBackend.open(io, gpa, .{ .library_path=lib_path, .drive_path=drive_path, .timeout_ms=cfg.tape.timeout_ms, .erase_timeout_ms=cfg.tape.erase_timeout_ms, .max_block_bytes=cfg.tape.max_block_bytes, .max_record_bytes=cfg.tape.max_record_bytes })`; store `scsi`, `backend = scsi.backend()`, `admin = .{ .ctx = scsi, .vtable = &scsi_admin_vtable }` where vtable calls `scsi.importCartridge`/`exportCartridge`. `deinit`: emulator -> deinit+destroy; scsi -> destroy; clear fields.
- `installSignalHandlers`: install SIGTERM and SIGINT via `std.os.linux.sigaction` with handler setting `stop_requested = true` (release); ignore failure. Handler must be async-signal-safe.
- Helper `shouldStop(options) bool`: checks `stop_requested.load(.acquire)` or `options.stop` if provided loaded.
- `run`:
  1. `stop_requested.store(false, .release)` if install_signals (caller-supplied stop not reset); if options.install_signals call installSignalHandlers.
  2. `prepareDirs(io, gpa, cfg)`: create `state_dir`, `emulator_dir` when backend is emulator, the parent directory of `control_socket`, and the parent directory of `log_file` using `std.Io.Dir.cwd().createDirPathOpen(io, path, .{})` (close the returned dir). It does not create `staging_dir` or `mount_point` (admin/installer supplies them); then call `config.checkPaths(io, cfg)` (missing staging/mount -> `StagingUnavailable`/`MountPointUnavailable`).
  3. `now = nowNs(io)` (`@intCast(std.Io.Clock.real.now(io).nanoseconds)`); `TapeSetup.init(io, gpa, cfg)`; defer deinit.
  4. Open Core with `index_path`, `staging_dir`, `now`, `backend`, `.tape_policy = cfg.policyBytes(0)`; then `sf = core.statfs()`, compute `total = @as(u64, sf.blocks) * sf.bsize`, and assign `core.tape.?.policy = cfg.policyBytes(total)` before serving; defer `core.close()`.
  5. `Logger.init(io, gpa, cfg.paths.log_file, 4 * 1024 * 1024)` — failure aborts startup (propagate error); defer deinit; log `"daemon_start"` detail `cfg.paths.mount_point`.
  6. `var fs = Fs.init(gpa, &core); defer fs.deinit();`
  7. `var mount = try Mount.mount(io, gpa, cfg.paths.mount_point, .{ .allow_other = cfg.fuse.allow_other, .default_permissions = true, .max_read = cfg.fuse.max_read, .fsname = cfg.fuse.fsname, .subtype = if (cfg.fuse.subtype.len > 0) cfg.fuse.subtype else null });` `var server = try Server.init(gpa, &fs, &mount, cfg.daemon.workers);` Spawn a server thread running `server.serve()` and recording its error (`?anyerror`). Use a local cleanup guard: on any later error or normal shutdown, unmount the filesystem first (`mount.unmount()`), then join the server thread (so its read unblocks), then `server.deinit()`; the guard ensures unmount -> join -> deinit runs exactly once even on failure. Log `"fuse_mount"` detail `mount_point`; after join, log `"fuse_error"` if the serve thread returned an error.
  8. `var state = api.RuntimeState{ .started_ns = now };` `var api = Api{ .gpa = gpa, .io = io, .core = &core, .fs = &fs, .backend = setup.backend, .admin = setup.admin, .state = &state, .logger = &logger };`
  9. `var control = try ControlServer.init(io, gpa, cfg.paths.control_socket); defer control.deinit();` log `"daemon_ready"` detail `control_socket`.
  10. Loop while `!shouldStop(options)`: `const poll_ms: i32 = 100;` call `control.serveOnce(&api, poll_ms, nowNs(io)) catch |err| { logger.write("control_error", @errorName(err), nowNs(io)); continue; };` refresh `now = nowNs(io)`; if `!state.paused.load(.acquire)` and `now - last_maint >= @as(i64, cfg.daemon.maintenance_interval_ms) * 1_000_000`: lock core, `core.runMaintenance(now)`, unlock; on error log `"maintenance_error"` detail `@errorName(err)`; update `last_maint = now`.
  11. Shutdown: log `"daemon_stop"`; run cleanup guard (unmount -> join server -> server.deinit), then defer cleanup handles control socket, logger, fs, core, setup, config (config owned by caller).
- `src/ltocharmd.zig`: `main(init)` collects arguments via `init.minimal.args` iterator (skip argv0); supports `--config PATH` only (plus `--help`/`-h`); unknown argument prints usage to stderr and exits 2; loads config (`config.load`, on error print `config error at line N: <message>` when line > 0 else `config error: <message>`, exit 1); calls `daemon.run(io, init.gpa, &cfg, .{ .install_signals = true })`; deinit config; on error write `error: <@errorName(err)>\n` to stderr via `std.Io.File.stderr().writeStreamingAll(io, ...)` and `std.process.exit(1)`; on success return normally.
- `build.zig`: refactor SQLite setup (include path, `addCSourceFile`, `addTranslateC`, `createModule` import) into a helper used to build the library module and executable modules. Task 7 adds executable `ltocharmd` from `src/ltocharmd.zig` and `b.installArtifact`; Task 8 adds executable `ltocharm` from `src/ltocharm.zig` and `b.installArtifact`; test step unchanged.
- Tests in `daemon.zig`:
```zig
test "appliance daemon: emulator tape setup from config initializes backend and cleans up" {
    // Temp dir state/emulator/mount/staging; config text with backend="emulator", slots=["T1","-",""], capacity small;
    // TapeSetup.init(std.testing.io, alloc, &cfg); inventory(alloc) -> 3 slots: T1 present, slot2 empty, slot3 present unlabelled;
    // deinit frees (testing.allocator). No FUSE mount needed.
}
```
(Full daemon lifecycle tested env-gated in Task 11.)

- [ ] **Step 1: Write failing test in `daemon.zig`**
- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors.

- [ ] **Step 3: Implement TapeSetup, daemon runtime, `ltocharmd`, build wiring**

Use flags/cleanup scopes so mount unmount and server-thread join always run in the right order even on errors; never leave a mount behind. Verify `zig build` builds `zig-out/bin/ltocharmd`, and `zig build test` passes.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`, `zig build`, `zig fmt --check build.zig src`
Expected: PASS and `zig-out/bin/ltocharmd` exists.

- [ ] **Step 5: Commit**

```bash
git add src/appliance/daemon.zig src/ltocharmd.zig build.zig src/root.zig
git commit -m "feat: add daemon runtime and ltocharmd binary"
```

---

### Task 8: CLI and `ltocharm` binary

**Files:**
- Create: `src/appliance/cli.zig`, `src/ltocharm.zig`
- Modify: `build.zig` (add `ltocharm` executable/install)
- Test: `src/appliance/cli.zig`

**Interfaces:**
```zig
// src/appliance/cli.zig
const config = @import("config.zig");
const shares = @import("shares.zig");
pub const Command = union(enum) {
    help,
    status, inventory, tapes,
    tape_init: []const u8,
    import_slot: u32, export_slot: u32,
    seal: []const u8, // "pressure"|"idle"
    reclaim: ?u64,
    pause, resume,
    config_check, config_shares: []const u8, // "nfs"|"samba"
    config_get: []const u8,
};
pub const Parsed = struct { command: Command, config_path: []const u8, json: bool };
pub fn parseArgs(allocator: std.mem.Allocator, args: []const []const u8) error{ InvalidArguments, UnknownCommand }!Parsed;
pub const Result = struct { exit_code: u8, stdout: []u8, stderr: []u8, pub fn deinit(self: *Result, allocator: std.mem.Allocator) void };
pub fn run(io: std.Io, gpa: std.mem.Allocator, args: []const []const u8) !Result;
pub fn sendCommand(io: std.Io, gpa: std.mem.Allocator, socket_path: []const u8, request_line: []const u8) ![]u8; // returns response without trailing newline
// src/ltocharm.zig main: collects args (skip argv0), cli.run(io, init.gpa, args), writes stdout/stderr via File.stdout()/File.stderr().writeStreamingAll,
// exits with exit_code (0 naturally; std.process.exit(code) when nonzero); errors print and exit 1.
```
Rules:
- Arg parsing: scan all args extracting `--config PATH` (missing value -> InvalidArguments), `--json`, `--help`/`-h` (maps to `.help`), and `--` is not supported; remaining positional tokens = command + args. Any token starting with `-` that is not one of those options -> InvalidArguments. Command map:
  - no command or `help` -> `.help` (prints usage, exit 0).
  - `status` | `inventory` | `tapes` (0 args).
  - `tape init <barcode>` / `tape erase <barcode>` (1 non-empty arg) -> `.tape_init`.
  - `import <slot>` / `export <slot>` (1 arg decimal >0 <= maxInt(u32)) -> `.import_slot`/`.export_slot`.
  - `seal` (0 args -> "pressure") or `seal pressure|idle` -> `.seal`.
  - `reclaim` (0 args -> null) or `reclaim <id>` (decimal >0 u64) -> `.reclaim`.
  - `pause`, `resume` (0 args).
  - `config check` (0 args) -> `.config_check`; `config shares <nfs|samba>` -> `.config_shares`; `config get <field>` (field one of `mount_point`, `state_dir`, `staging_dir`, `index_path`, `control_socket`, `log_file`, `emulator_dir`, `web_bind`, `web_port`, `backend`, `nfs_enabled`, `samba_enabled`) -> `.config_get`.
  - wrong arg counts/values -> usage error exit 2 with usage/error stderr.
- `run`: default config_path `/etc/lto_charm/config.toml`. `.help`: stdout usage text (list commands), exit 0. `.config_check`: `config.load(io,gpa,cfg_path,&failure)`; on error stderr `config error at line <line>: <message>` when `failure.line > 0` else `config error: <message>` (fall back to `<@errorName>` if message empty) exit 1; `config.checkPaths(io,&cfg)` on error stderr `config error: <path check message>` exit 1; success text `config ok: <path>\n`, JSON `{"ok":true,"config":"<path>"}` + newline; exit 0. `.config_shares`: load config (error -> stderr/exit1); render nfs/samba; text print fragment (already trailing newline); JSON `{"ok":true,"format":"nfs","content":"..."}` (escaped) + newline; exit 0. `.config_get`: load config; select value (backend tag name, paths, web bind/port string); text `<value>\n`; JSON `{"ok":true,"field":"...","value":"..."}` + newline; unknown field already usage error; exit 0.
- Socket commands: load config (`config.load`) for `paths.control_socket`; load errors -> stderr, exit 1. Build request line: `<daemon-cmd> [arg] <json|text>` (e.g. `status json`, `inventory json`, `tapes text`, `tape-init T1 text`, `import 2 json`, `export 2 text`, `seal pressure json`, `reclaim 3 text`, `reclaim text`, `pause json`, `resume text`). `sendCommand(io,gpa,socket_path,line)` raw Unix socket: create `socket(AF.UNIX, SOCK.STREAM,0)`, connect to `sockaddr_un`, write line + `\n`, read until EOF or newline (max 1 MiB; if exceeded -> `error.ResponseTooLarge`), close; strip trailing `\r\n`; return owned response; any socket create/connect/write/read failure maps to `error.DaemonUnavailable`; CLI prints `error: daemon unavailable: <@errorName>` to stderr and exits 1.
  - Response handling: text mode: if response starts with `"error: "` -> stderr response + `\n`, exit 1; else stdout response + `\n`, exit 0. JSON mode: stdout response + `\n`; exit 1 if response contains `"ok":false` (simple substring check), else 0.
- Usage text (text): first line `usage: ltocharm [--config PATH] [--json] <command> [args...]`; lines listing `status`, `inventory`, `tapes`, `tape init <barcode>`, `tape erase <barcode>`, `import <slot>`, `export <slot>`, `seal [pressure|idle]`, `reclaim [tape-id]`, `pause`, `resume`, `config check`, `config get <field>`, `config shares <nfs|samba>`, `help`.
- Tests:
```zig
test "appliance cli: parses commands, options, and usage errors" {
    // parse global --config/--json in various positions; status/inventory/tapes; tape init/erase; import/export slots;
    // seal default/pressure/idle; reclaim null/id; pause/resume; config check/get/shares; help.
    // no command -> help/exit 0; invalid cases: unknown command, tape init missing/extra, import 0/abc, seal bogus, reclaim 0/abc,
    // config shares other, config get unknown, unknown option, --config missing value -> InvalidArguments/UnknownCommand errors (exit 2 through run).
}
test "appliance cli: config check, get, and shares run offline" {
    // temp config with valid paths & temp dirs state/staging/mount; run config check text -> exit 0 stdout starts "config ok:";
    // --json config check -> JSON ok true; invalid config -> exit 1 stderr contains "config error at line";
    // missing staging dir -> exit 1 stderr "config error" (path check);
    // config get staging_dir text -> exact path newline; --json config get mount_point -> JSON value;
    // config get nfs_enabled/samba_enabled text -> "true"/"false"; config get web_port -> decimal;
    // config shares nfs text -> exports line; config shares samba --json -> JSON content escaped.
}
test "appliance cli: socket commands talk to the control server" {
    // temp config pointing control_socket to short /tmp socket; Core+Fs+emulator backend built from config tape (emulator slots T1),
    // Api+RuntimeState; ControlServer + thread serveOnce loop (stop flag); cli.run(io, alloc, {"--config", cfg_path, "--json", "status"})
    // -> exit 0 stdout contains "\"ok\":true"; "--json", "pause" -> ok true paused; status text -> exit 0 contains "paused=true";
    // "resume" text -> exit 0; "import", "1" text -> exit 1 stderr "error: operation not supported by this backend";
    // "--json", "import", "1" -> exit 1 stdout contains "\"ok\":false"; stop server/join/deinit; config deinit; cleanup.
    // sendCommand to nonexistent socket -> error.DaemonUnavailable (via run: exit 1 stderr "error: daemon unavailable").
}
```
Add `_ = @import("appliance/cli.zig");` to `src/root.zig`; modify build.zig to build/install `ltocharm` from `src/ltocharm.zig`.

- [ ] **Step 1: Write failing tests in `cli.zig`**
- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors.

- [ ] **Step 3: Implement CLI and `ltocharm` binary; add build.zig executable**

Raw Unix client socket (EINTR-safe loops, close on all paths, max response 1 MiB). `std.process.exit` in binary after writing outputs; tests call `cli.run` directly and inspect `Result`. `zig build` must produce `zig-out/bin/ltocharm`.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`, `zig build`, `zig fmt --check build.zig src`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/appliance/cli.zig src/ltocharm.zig build.zig src/root.zig
git commit -m "feat: add ltocharm CLI and binary"
```

---

### Task 9: Python read-only web dashboard

**Files:**
- Create: `web/ltocharm_web.py`, `web/test_ltocharm_web.py`
- Test: `web/test_ltocharm_web.py` (run `python3 -m unittest discover -s web -p 'test_*.py'`)

**Interfaces (Python, stdlib only):**
- Executable script `web/ltocharm_web.py` with:
  - CLI argparse: `--config PATH` (default `/etc/lto_charm/config.toml`; if default missing, use defaults; if explicitly given and missing/invalid -> error exit 2), `--socket PATH`, `--bind ADDR`, `--port INT` (explicit flags override config). Defaults: socket `/run/lto_charm/control.sock`, bind `127.0.0.1`, port `8080`.
  - Config reader `load_web_settings(path) -> dict` for the config TOML subset: lines/sections/comments, read `[paths] control_socket`, `[web] bind`, `[web] port` (parse quoted string / decimal int); ignore other keys/sections; raise ValueError on malformed relevant line; missing file raises FileNotFoundError.
  - `resolve_settings(args/config_path) -> Settings` with defaults/overrides (testable).
  - `fetch_status(socket_path, timeout=2.0) -> dict`: Unix socket connect, send `b"status json\n"`, read until `\n`/EOF (max 1 MiB), `json.loads`; on any exception return `{"ok": False, "error": "daemon unavailable: ..."}` (message sanitized).
  - `render_dashboard(status: dict, error: str | None = None) -> str`: full HTML document (doctype, `<meta charset="utf-8">`, `<meta http-equiv="refresh" content="10">`, inline CSS, title `lto_charm dashboard`). Sections: daemon health (`ok`/`unavailable`, paused, uptime if present), staging usage (used/capacity/high/low watermarks, used_percent; format bytes human-readable helper `format_bytes`), capacity (live/dead/used/capacity/usable tapes), drive (loaded slot/barcode or empty), slots table (slot, barcode, present, tape state), tapes table (id, barcode, state, slot, capacity/used/live/dead, next_seq), jobs (pending/running + current table id/kind/state/target/attempts/last_error), recent errors table (job_id, kind, last_error, updated_ns). All dynamic strings escaped with `html.escape(..., quote=True)`; missing/null values render as `-`; malformed status dict must not crash (use `.get` with defaults). If `error` or `status.get("ok") is False`, show an error banner with escaped message.
  - HTTP server: `create_server(settings) -> ThreadingHTTPServer` bound to `(settings.bind, settings.port)`; handler `GET /` -> 200 HTML with current status (or error banner), `Content-Type: text/html; charset=utf-8`; `GET /api/status` -> JSON body from `fetch_status` with `Content-Type: application/json`, HTTP 200 if `ok` true else 503; unknown path -> 404; non-GET/HEAD methods -> 405; no request logging to stdout (override log_message to stderr or no-op); `ThreadingHTTPServer` daemon_threads = True.
  - `main(argv=None)`: parse args, resolve settings, create server, `serve_forever()`, KeyboardInterrupt -> shutdown/exit 0.
- Tests in `web/test_ltocharm_web.py` (unittest):
```python
# Fixture status dict matching Task 4 schema: ok true, paused false, staging{used=1048576,capacity=10485760,high=8388608,low=6291456,used_percent=10},
# drive{loaded_slot=1,loaded_barcode="T1"}, capacity{live_bytes=...,dead_bytes=...,used_bytes=...,capacity_bytes=...,usable_tapes=1},
# slots=[{slot=1,present=True,barcode="<script>alert(1)</script>",tape_state="blank"}, ...],
# tapes=[{id=1,barcode="T1",state="blank",slot=1,...}], jobs{pending=1,running=0,current=[{id=7,kind="seal_pressure",state="pending",target_id=None,attempts=0,last_error=None}]},
# errors=[{job_id=6,kind="tape_init",last_error="TapeNotFound",updated_ns=123}].
# test_render_dashboard_contains_sections_and_escapes: HTML contains "lto_charm", "T1", "seal_pressure", "TapeNotFound",
#   "1.0 MiB" or formatted sizes, and escaped "&lt;script&gt;" not raw "<script>alert".
# test_http_endpoints_with_fake_daemon: start fake Unix-socket server thread (temp socket path short) returning JSON for "status json";
#   make_handler/resolve settings; start HTTP server on ("127.0.0.1", 0) thread; urllib request "/" -> 200 contains fixture text;
#   "/api/status" -> 200 JSON equals fixture; POST "/" -> 405; "/nope" -> 404.
# test_daemon_unavailable_renders_error: socket path nonexistent -> fetch_status dict ok false; "/api/status" -> 503 ok false;
#   "/" -> 200 contains "unavailable"; server shutdown.
# test_config_and_settings: temp config file with control_socket/bind/port -> load_web_settings values; explicit overrides win;
#   default bind 127.0.0.1 / port 8080; malformed port raises ValueError; explicit missing config raises FileNotFoundError.
# test_format_bytes: 0, 999, 1024 -> "1.0 KiB"/"1.0 MiB" etc (fixed expected outputs).
```
- [ ] **Step 1: Write failing Python tests in `web/test_ltocharm_web.py`** (will fail import/no module).
- [ ] **Step 2: Run tests to verify they fail**

Run: `python3 -m unittest discover -s web -p 'test_*.py'`
Expected: FAIL (module missing/functions missing).

- [ ] **Step 3: Implement `web/ltocharm_web.py`**

Stdlib only (`argparse`, `html`, `http.server`, `json`, `socket`, `sys`, `urllib.parse` not needed). Ensure `do_HEAD` or non-GET handling returns proper codes; ensure content-length headers; avoid blocking server on daemon timeout (2s socket timeout). No network exposure changes: default bind 127.0.0.1.

- [ ] **Step 4: Run tests and verify they pass**

Run: `python3 -m unittest discover -s web -p 'test_*.py'`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add web/ltocharm_web.py web/test_ltocharm_web.py
git commit -m "feat: add read-only Python web dashboard"
```

---

### Task 10: Installer, systemd units, example config, and share scripts

**Files:**
- Create: `packaging/config.example.toml`, `packaging/systemd/ltocharmd.service`, `packaging/systemd/ltocharm-web.service`, `scripts/install.sh`, `scripts/test_install.sh`, `scripts/share-smoke.sh`
- Test: `scripts/test_install.sh` (run `bash scripts/test_install.sh`), plus `bash -n scripts/*.sh`

**Interfaces/requirements:**
- `packaging/config.example.toml`: commented example matching Task 1 schema (defaults; `[tape] backend="scsi"` with `library_serial = "REPLACE-WITH-LIBRARY-SERIAL"` / `drive_serial = "REPLACE-WITH-DRIVE-SERIAL"`, emulator example commented; comments explaining ZFS staging, shares, web, policy; valid TOML subset that parses with Task 1 config).
- `packaging/systemd/ltocharmd.service`:
  ```
  [Unit]
  Description=lto_charm tape-backed NAS daemon
  After=local-fs.target network.target
  Wants=network.target
  [Service]
  Type=simple
  ExecStart=/usr/lib/lto_charm/bin/ltocharmd --config /etc/lto_charm/config.toml
  Restart=on-failure
  RuntimeDirectory=lto_charm
  RuntimeDirectoryMode=0755
  [Install]
  WantedBy=multi-user.target
  ```
- `packaging/systemd/ltocharm-web.service`:
  ```
  [Unit]
  Description=lto_charm read-only web dashboard
  After=ltocharmd.service
  Wants=ltocharmd.service
  [Service]
  Type=simple
  ExecStart=/usr/bin/env python3 /usr/lib/lto_charm/web/ltocharm_web.py --config /etc/lto_charm/config.toml
  Restart=on-failure
  [Install]
  WantedBy=multi-user.target
  ```
- `scripts/install.sh` (bash, `set -euo pipefail`):
  - Flags: `--root DIR` (default `/`; tests use temp dir; operations write under `$ROOT`), `--config PATH` (default `$ROOT/etc/lto_charm/config.toml`), `--bin-dir DIR` (default `zig-out/bin` relative repo root), `--no-web` (skip enabling/starting web service), `--help`.
  - Repo root = script dir/..; paths: binaries `$BIN_DIR/ltocharmd`, `$BIN_DIR/ltocharm`; web `$REPO/web/ltocharm_web.py`; units `$REPO/packaging/systemd/*.service`; example `$REPO/packaging/config.example.toml`.
  - Config: if `$CONFIG` is missing: `mkdir -p "$(dirname "$CONFIG")"`, copy `packaging/config.example.toml` to `$CONFIG`, print `Created $CONFIG from example; edit device serials/paths and re-run installer.`, exit 1. (Clean install flow: admin edits config then re-runs installer.)
  - `--root DIR` applies to installed system files (`$ROOT/etc/...`, `$ROOT/usr/lib/...`, `$ROOT/etc/systemd/system`); configured paths (state_dir, staging_dir, mount_point) are absolute paths read from config and used as-is (never prefixed with ROOT); tests place those paths inside their temp directory and pass that as `--root` for installed files.
  - Read paths via source CLI (`"$BIN_DIR/ltocharm" --config "$CONFIG" config get <field>`): read `state_dir`, `staging_dir`, `mount_point`; `mkdir -p "$STATE_DIR" "$MOUNT_POINT"`; staging_dir must already exist (admin/ZFS supplies it).
  - Dependency checks: always require `python3` and the source binaries `$BIN_DIR/ltocharmd`/`$BIN_DIR/ltocharm`; when `ROOT == "/"`, require `systemctl` and `findmnt`; read share flags via source CLI `config get nfs_enabled`/`config get samba_enabled` and if enabled require `exportfs` (NFS) / `smbd` (Samba). When `ROOT != "/"`, skip host tool, service, and mount-type checks (still run config check and file emission).
  - Staging ZFS validation (only when `ROOT == "/"`): `findmnt -n -o TARGET -T "$STAGING_DIR"` (trim trailing `/` except root) must equal `$STAGING_DIR`, `findmnt -n -o FSTYPE -T "$STAGING_DIR"` must equal `zfs`, and `test -w "$STAGING_DIR"` must pass; else print error and exit 1.
  - Validate config with source CLI: `"$BIN_DIR/ltocharm" --config "$CONFIG" config check` must exit 0 (it checks state_dir, staging_dir, mount_point exist as directories); if it fails, exit 1 before installing files.
  - Install: mkdir `$ROOT/usr/lib/lto_charm/bin`, `$ROOT/usr/lib/lto_charm/web`, `$ROOT/etc/systemd/system`, `$ROOT/etc/exports.d`, `$ROOT/etc/samba/smb.d`; copy binaries (chmod 755), `web/ltocharm_web.py` to `$ROOT/usr/lib/lto_charm/web/ltocharm_web.py` (chmod 755), units (chmod 644). Idempotent (overwrite).
  - Emit shares: run source CLI `config shares nfs` > `$ROOT/etc/exports.d/lto_charm.exports`; `config shares samba` > `$ROOT/etc/samba/smb.d/lto_charm.conf`; always write even if disabled (comments). Samba include: if `$ROOT/etc/samba/smb.conf` exists and doesn't contain `include = /etc/samba/smb.d/lto_charm.conf`, append newline+line; if absent create with `[global]\n   include = /etc/samba/smb.d/lto_charm.conf\n` (root install Samba should exist; test root fine). Idempotent: second run sees include and doesn't duplicate.
  - Services (only when `ROOT == "/"`): run `systemctl daemon-reload`; `systemctl enable --now ltocharmd.service`; unless `--no-web`, `systemctl enable --now ltocharm-web.service`; if `nfs_enabled == true`, run `exportfs -ra` and `systemctl try-restart nfs-server 2>/dev/null || true`; if `samba_enabled == true`, run `systemctl try-restart smbd 2>/dev/null || true`. When `ROOT != "/"`, print instructions and do not invoke `systemctl`/`exportfs`.
  - Print summary of installed paths and next steps (edit config, start services, create Samba password).
- `scripts/test_install.sh`: bash test harness: `set -euo pipefail`; determine repo root; ensure binaries exist (`zig build` if missing); create temp dir `mktemp -d`; trap cleanup; test cases:
  1. Missing config: run installer `--root "$tmp/root1" --config "$tmp/root1/etc/lto_charm/config.toml" --bin-dir "$repo/zig-out/bin"` expected exit 1 and config file copied from example.
  2. Valid config: create dirs `$tmp/state`, `$tmp/staging`, `$tmp/mount`, `$tmp/emulator`; write config with `backend="emulator"`, paths under tmp, slots ["T1"], shares enabled defaults nfs_clients ["192.168.1.0/24"], samba enabled, allow_other=false, web port; run installer `--root "$tmp/root" --config "$tmp/config.toml" --bin-dir ... --no-web` -> exit 0; assert installed files `$tmp/root/usr/lib/lto_charm/bin/ltocharmd`, `ltocharm`, `web/ltocharm_web.py`, units, `etc/exports.d/lto_charm.exports` contains mount path + client + options, `etc/samba/smb.d/lto_charm.conf` contains share + mount + valid users, `etc/samba/smb.conf` contains include line; run installer second time -> exit 0 and `grep -c include` == 1 (idempotent); verify units contain expected ExecStart lines.
  3. Invalid config: config with relative path or bad value -> installer exits nonzero and leaves no installed binaries (or exits before copy). Verify.
  4. Missing binaries: `--bin-dir "$tmp/none"` -> nonzero.
  5. Share smoke: create `$tmp/smoke-mount` dir and run `bash scripts/share-smoke.sh --mount "$tmp/smoke-mount"` -> exit 0 and output contains `share smoke OK`; verify no leftover smoke subdirectory.
- `scripts/share-smoke.sh`: bash; args `--mount DIR` required; verifies mount dir exists; creates `$MOUNT/.lto_charm_smoke_$$`; inside: `mkdir -p`, write file, `cat`/verify content, `cp`, `mv`, `chmod`, `ln` hard link, `ln -s` symlink + readlink, `touch`, directory rename, `rm` symlinks/files, `rmdir`; cleans up trap; prints `share smoke OK`; exit 0. (Client mount commands documented in docs/acceptance.md; script runs against a mounted share or a plain directory for self-test.)
- Tests in Task 10: implementer runs `bash -n scripts/install.sh scripts/test_install.sh scripts/share-smoke.sh` and `bash scripts/test_install.sh`; expected pass. No root needed.
- [ ] **Step 1: Create packaging files and scripts with tests (test_install.sh)** — run `bash scripts/test_install.sh` expected FAIL initially (missing script/implementation).
- [ ] **Step 2: Run tests to verify they fail**

Run: `bash scripts/test_install.sh`
Expected: FAIL (installer missing/assertions).

- [ ] **Step 3: Implement installer, units, example config, share smoke script**

Use the Task 8 CLI `config get` fields (`state_dir`, `staging_dir`, `mount_point`, `nfs_enabled`, `samba_enabled`) and `config shares`/`config check`. Quote all variable expansions; never `eval` config values. Ensure the samba include append is idempotent.

- [ ] **Step 4: Run tests and verify they pass**

Run: `bash -n scripts/install.sh scripts/test_install.sh scripts/share-smoke.sh`; `bash scripts/test_install.sh`; `zig fmt --check build.zig src`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add packaging/config.example.toml packaging/systemd/ltocharmd.service packaging/systemd/ltocharm-web.service scripts/install.sh scripts/test_install.sh scripts/share-smoke.sh
git commit -m "feat: add installer, systemd units, and share scripts"
```

---

### Task 11: End-to-end daemon/FUSE/CLI acceptance tests (emulated backend)

**Files:**
- Create: `src/appliance/acceptance_test.zig`
- Modify: `src/root.zig` (test import)
- Test: `src/appliance/acceptance_test.zig`

**Interfaces/fixture:** `LTO_CHARM_FUSE_TESTS == "1"` env gate (if unset -> `error.SkipZigTest`). Tests run in-process with `std.testing.io`/`std.testing.allocator`, temp dirs via `test_support.tmpPath`, short control socket path under `/tmp` (e.g. `std.fmt.allocPrint(alloc, "/tmp/lto-charm-test-{d}-{s}.sock", .{pid, name})`, unlink/cleanup) to stay under `sockaddr_un` limit. Each test creates temp dirs `state`, `staging`, `mount`, `emulator`, writes a config TOML file for emulator backend with `allow_other=false`, `staging_dir` temp, `mount_point` temp dir, `emulator_dir` temp, `log_file` temp, `control_socket` short `/tmp` path, `maintenance_interval_ms=50`, `workers=2`, `seal_idle_seconds=1`, `chunk_target_bytes=65536`, `staging_high_watermark_percent=0`, `staging_low_watermark_percent=0`, `fuse.max_read=131072`. Daemon runner helper struct: `start(io, gpa, cfg) !Running` spawns thread calling `daemon.run(io, gpa, cfg, .{ .stop = &stop, .install_signals = false })` capturing error; wait up to 5s for the control socket to answer a CLI `ping`/`status`; if the thread error is `error.MountUnavailable` -> join/cleanup then return `error.SkipZigTest`; `Running.stopAndJoin()` sets stop, joins, returns daemon error; deinit also stops/joins. Filesystem helper syscalls (reuse patterns from `src/fuse/integration_test.zig`: openat/read/write/close/mkdirat/unlinkat/renameat/linkat/symlinkat/chmodat/statx) and CLI helper `runCli(args)` calling `cli.run(io, alloc, args)` (assert exit codes, inspect stdout/stderr as needed). Wait helper polls with 10ms sleep up to 5s for a condition using CLI JSON substrings or file state.
Tests:
```zig
test "appliance acceptance: daemon lifecycle, sealing, recall, edit, reclaim, restart, pause/resume" {
    // 1. Start daemon with slots ["T1","T2"] capacity 2 MiB. Wait CLI `--json status` has "\"ok\":true" and loaded_slot null.
    // 2. CLI `tape init T1` -> text contains "initialized T1"; `--json tapes` contains T1 state "blank";
    //    initializeTape loads slot 1 -> status JSON has loaded_slot 1 and loaded_barcode "T1".
    // 3. Mounted FS: mkdir "docs"; create "docs/a.txt" 200_000-byte pattern; fsync/close; verify stat size.
    // 4. Wait until background maintenance seals it (poll CLI `--json status` until staging used_bytes == 0 and tapes T1 used_bytes > 0,
    //    timeout 5s); verify data readable via mount (recall read returns exact pattern); poll status until clean recall staging used_bytes == 0 again.
    // 5. Edit archived file: open O_RDWR, pwrite new bytes at 0 ("ZZZ..."), close; wait until sealed (staging 0, T1 used grows / dead_bytes > 0);
    //    read mounted file returns edited bytes; CLI status capacity dead_bytes > 0.
    // 6. Create a surviving "keep.txt" (sealed); delete docs/a.txt and docs; run CLI `reclaim` -> exit 0 (no candidates or reclaimed list);
    //    verify keep.txt content intact; status ok.
    // 7. Pause/resume: CLI pause -> status JSON paused true; write "p.txt" 1000 bytes; sleep ~300ms (5+ maintenance intervals);
    //    status staging used_bytes > 0 (still staged); CLI resume -> status paused false; wait until sealed (staging used_bytes 0); read p.txt ok.
    // 8. Restart: stopAndJoin daemon (clean unmount); start new daemon with same config; wait ready; CLI status ok; read kept files/contents
    //    intact after fresh mount (recall archived files as needed); clean shutdown.
    // Cleanup always via defers: stop daemon/join, config deinit, tmp cleanup, free paths, unlink socket.
}
test "appliance acceptance: fault drill no blank tape preserves staging and reports status" {
    // Config emulator slots ["T9"], tape_capacity_bytes=131072 (128 KiB), chunk_target 65536, high/low percent 0, maintenance 50ms, separate temp dirs/socket/mount.
    // Start daemon; tape init T9; write mounted file "big.bin" 300_000 bytes -> staging usage; wait maintenance tries seal:
    // sealing fails with NoUsableTape (first chunk fits, next needs a second blank tape); poll CLI `--json status` until `errors` contains an entry
    // with last_error "NoUsableTape"; file remains readable via mount (staged bytes intact), data matches; daemon still responds to CLI status;
    // status JSON ok true and staging used_bytes > 0. Clean shutdown; cleanup defers.
}
```
- [ ] **Step 1: Write failing acceptance test in `acceptance_test.zig`** — RED expected compile/test fail (module not wired).
- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors or new tests fail/skip.

- [ ] **Step 3: Ensure daemon/CLI/control behavior supports the acceptance flow**

If a real defect in Tasks 5-8 (daemon lifecycle, config, CLI, control locks) is found, fix it minimally in its owning file with a separate `fix: ...` commit before the test commit and report it; never weaken tests. The test must pass with `LTO_CHARM_FUSE_TESTS=1` on this box and skip cleanly without the env var.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test` (new acceptance tests skip), `LTO_CHARM_FUSE_TESTS=1 zig build test` (all pass, none of the new tests skipped), `zig fmt --check build.zig src`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/appliance/acceptance_test.zig src/root.zig
git commit -m "test: add end-to-end appliance acceptance tests"
```

---

### Task 12: Docs, README, CI, and final verification

**Files:**
- Create: `docs/appliance.md`, `docs/acceptance.md`
- Modify: `docs/fuse.md`, `docs/scsi.md`, `README.md`, `.github/workflows/ci.yml`
- Test: full suite (no new test required)

**Requirements:**
- `docs/appliance.md`: read code and document accurately:
  - Config schema/defaults/validation rules and example (`packaging/config.example.toml`), TOML subset, derived paths, backend selection (`scsi` serial vs path; `emulator` slots `"-"`/`""`/barcode semantics and capacity), policy watermark percent → bytes conversion, share config fields, web bind, error/line reporting, `config check` path requirements (state/staging/mount directories; installer ZFS/separate-mount check), ZFS staging admin notes (pool/dataset creation remains admin task; docs example `zfs create`, fstab/mount; installer does not create pools).
  - Daemon runtime: startup order, FUSE mount options/`FUSE_EXPORT_SUPPORT`, `allow_other` requirement for NFS/Samba/root vs unprivileged tests, maintenance loop/watermarks/reclaim, pause/resume semantics, clean shutdown/signals, logging file/rotation format, socket/protocol framing (`line\n`, max 1024, text vs JSON, error formats, exit codes), control commands and args/responses, status JSON schema and text format, mail-slot import/export via SCSI library/CLI, `ltocharmd` CLI (`--config`, `--help`), `ltocharm` CLI commands (`status`, `inventory`, `tapes`, `tape init|erase`, `import`, `export`, `seal`, `reclaim`, `pause`, `resume`, `config check|get|shares`, `help`, `--json`, `--config`), Python web UI (`web/ltocharm_web.py --config/--socket/--bind/--port`, endpoints `/`, `/api/status`, read-only, loopback default, no auth), installer (`scripts/install.sh` flags/dependency checks/config copy/ZFS staging validation via `findmnt`/share emission/systemd units/service enable), generated NFS/Samba fragments and admin setup (`/etc/exports.d`, `exportfs -ra`, `smbpasswd -a <user>`, smb.conf include, SMB3, NFSv4.2/AUTH_SYS, client fstab/cifs examples), install/build instructions (`zig build`, `zig build test`, `LTO_CHARM_FUSE_TESTS=1`, Python tests, installer tests).
  - Known limitations: phase 1 single server/single drive/single-user/Linux clients; no multi-user accounts/admin; kernel nfsd export path required (userspace NFS not included); live NFS/Samba/real-hardware acceptance manual; emulator has no mail slot (import/export requires SCSI library with I/O station/mailslot); web read-only/loopback default no auth; daemon runs as root in phase 1 (no privilege drop); foreign-media classification remains Phase 1B limitation; logs bounded single `.1` rotation; Unix socket path <=107 bytes; no Samba/NFS packages in repo/installer only config generation.
- `docs/acceptance.md`: map spec §13 acceptance scenario steps 1-10 to automated tests/manual procedures; `LTO_CHARM_FUSE_TESTS=1 zig build test` runs FUSE + emulator appliance acceptance (status on this box: automated emulator acceptance passes; live NFS/Samba client acceptance and real-hardware acceptance are open manual items because this host has no root/nfsd/Samba/SCSI; reference `docs/hardware-checklist.md`); emulator acceptance coverage list; manual install/hardware/NFS/Samba steps and `scripts/share-smoke.sh` client smoke usage (mount NFS/Samba, run script with `--mount`); systemd/service checks; restart/reboot and fault drill checklist; known open items matrix (real hardware library+LTO combo, NFSv4 export of FUSE on target kernels, Samba SMB3 client, installer on clean supported distro).
- `docs/fuse.md`: update INIT flags to include `FUSE_EXPORT_SUPPORT` (`(1<<1)|(1<<4)|(1<<10)=1042`), document `.`/`..` LOOKUP support for NFS export and that kernel NFS re-export requires kernel `nfsd` + `allow_other`; remove/adjust any stale "no export_support" known-limitation statement (verify against `docs/fuse.md` text; ensure other limitations remain accurate).
- `docs/scsi.md`: add mail-slot import/export (`Library.importCartridge`/`exportCartridge`, `ScsiBackend` delegation, element type 3 discovery, error set, CLI `import`/`export`, emulator unsupported note).
- `README.md`: tick Phase 1E progress line (`- [x] Phase 1E: appliance — config, daemon/CLI, Python dashboard, NFS/Samba config, installer/systemd, acceptance`), update Status line (all Phase 1A-1E plans implemented; automated emulator/FUSE acceptance; live hardware/NFS/Samba manual acceptance checklist open per docs/acceptance.md), docs row add `docs/appliance.md` and `docs/acceptance.md` (keep existing links), update Development/Commands section with `zig build` producing `zig-out/bin/ltocharmd`/`ltocharm`, `zig build test`, `LTO_CHARM_FUSE_TESTS=1 zig build test`, Python web tests command, installer test command, `scripts/install.sh` note; remove stale "(available once the Phase 1A scaffold lands)" wording if present; keep unrelated sections intact.
- `.github/workflows/ci.yml`: keep format/test Debug+ReleaseSafe steps; add `Build binaries` step (`zig build`) and ReleaseSafe build (`zig build -Doptimize=ReleaseSafe`); add Python web tests (`python3 -m unittest discover -s web -p 'test_*.py'`); add installer/share script tests (`bash scripts/test_install.sh`) after build step. Do not enable FUSE env in CI (no /dev/fuse guarantee).
- Final verification on this box (run all, report exact results/counts):
  ```bash
  zig fmt --check build.zig src
  zig build test
  zig build test -Doptimize=ReleaseSafe
  LTO_CHARM_FUSE_TESTS=1 zig build test
  LTO_CHARM_FUSE_TESTS=1 zig build test -Doptimize=ReleaseSafe
  zig build
  zig build -Doptimize=ReleaseSafe
  python3 -m unittest discover -s web -p 'test_*.py'
  bash scripts/test_install.sh
  test -x zig-out/bin/ltocharmd && test -x zig-out/bin/ltocharm
  ```
  All must exit 0; with env=1 all FUSE/appliance acceptance tests must run and pass (not skip); plain runs skip only env-gated FUSE tests. Source code untouched in this task (docs/CI only).
- [ ] **Step 1: Write/update docs and README and CI** (read code first; spot-check accuracy).
- [ ] **Step 2: Run final verification commands** (all listed); record outputs/counts; if a command fails for a real reason, report BLOCKED with output rather than changing source.
- [ ] **Step 3: Commit**

```bash
git add docs/appliance.md docs/acceptance.md docs/fuse.md docs/scsi.md README.md .github/workflows/ci.yml
git commit -m "docs: document appliance layer and complete Phase 1E"
```

---

## Self-Review Notes

- **Spec coverage for Plan 1E:** §10 shares (kernel NFS export config + FUSE_EXPORT_SUPPORT, Samba SMB3 share config, single root, NFS sec=sys, Samba auth, client docs/smoke script); §11 config (`/etc/lto_charm/config.toml` schema/defaults/validation, CLI status/capacity/inventory/tape init-erase/import-export/seal/reclaim/pause-resume/config check + JSON, daemon Unix socket API, Python stdlib read-only dashboard with health/staging/watermarks/drive/slots/capacity/jobs/errors, loopback default no auth); §12 installer script + systemd units (`ltocharmd.service`, optional `ltocharm-web.service`), dependency checks, binaries/web/units install, config/state dirs, SSD/staging validation, NFS/Samba emission, ZFS creation left admin, root execution documented; §13 acceptance scenario automated emulator/FUSE/daemon/CLI coverage + manual NFS/Samba/hardware checklist; §14 share smoke script + acceptance docs + existing unit/integration tests.
- **Type/signature consistency:** `config.Config` fields consumed by `shares.zig`, `daemon.zig` (TapeSetup/paths/policy/fuse/daemon settings), `cli.zig` (paths/web/shares/config get); `Api` uses `status`/`core`/`backend`/`state`/`logger` (not config); `status.Status`/renderers consumed by `api.zig`, web JSON schema; `api.AdminOps` produced by `daemon.TapeSetup` using `ScsiBackend.importCartridge/exportCartridge` (Task 2); `Logger` used by `Api`/`Daemon`; `ControlServer` used by `Daemon`/CLI tests; `cli.run` used by acceptance tests; `daemon.run`/`RunOptions` used by `ltocharmd` and acceptance tests; `shares` renderers used by CLI/installer; `build.zig` adds binaries used by installer tests.
- **Review Focus mapping:** (1) Task 1 tests; (2) Tasks 5, 7, 11 tests; (3) Tasks 5, 6, 8, 9 tests; (4) Tasks 7, 11 tests + docs; (5) Tasks 3, 10 tests + docs. Each line has tests in its owning task.
- **Known environment caveats:** live kernel NFS/Samba/SCSI hardware cannot be exercised on this host (no root/nfsd/Samba/SCSI); automated emulator/FUSE acceptance runs with `LTO_CHARM_FUSE_TESTS=1`, while live share/hardware validation is tracked open in `docs/acceptance.md`/`docs/hardware-checklist.md` as spec allows for hardware on hand; Python tests use stdlib only; Unix socket test paths stay under `/tmp` to respect `sockaddr_un` 108-byte limit.
