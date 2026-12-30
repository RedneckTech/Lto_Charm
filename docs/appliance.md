# Appliance layer

Phase 1E adds the operational appliance around the core filesystem and tape
engine: a TOML configuration file, `ltocharmd` daemon, `ltocharm` CLI, a Unix
control socket, a read-only Python dashboard, NFS/Samba share configuration,
and an installer with systemd units. This document describes the implementation
in `src/appliance/`, `src/ltocharmd.zig`, `src/ltocharm.zig`, `web/`,
`packaging/`, and `scripts/`.

The appliance is Phase 1 scope: one server, one LTO drive/library, one root
share, Linux clients, and single-user/home-lab operation. See
[acceptance.md](acceptance.md) for verification status and the manual
NFS/Samba/real-hardware checklist, and [fuse.md](fuse.md) / [scsi.md](scsi.md)
for the lower layers.

## Files

| Path | Role |
|---|---|
| `src/appliance/config.zig` | TOML-subset parser, `Config` schema/defaults/validation, policy conversion, `checkPaths`. |
| `src/appliance/shares.zig` | Deterministic NFS exports and Samba share fragment renderers. |
| `src/appliance/json.zig` | JSON string escaping helper. |
| `src/appliance/status.zig` | Status snapshot and JSON/text renderers for status, inventory, and tapes. |
| `src/appliance/log.zig` | Bounded JSON-lines logger with single `.1` rotation. |
| `src/appliance/api.zig` | Control command dispatcher over `Core`/`Fs`/`TapeBackend` with optional SCSI admin ops. |
| `src/appliance/control.zig` | Unix-domain socket server/client framing. |
| `src/appliance/daemon.zig` | Tape setup, directory preparation, FUSE mount/server lifecycle, maintenance loop, signals. |
| `src/appliance/cli.zig` | CLI argument parser, offline config commands, socket client, output/exit codes. |
| `src/appliance/acceptance_test.zig` | Env-gated end-to-end daemon/FUSE/CLI acceptance tests. |
| `src/ltocharmd.zig`, `src/ltocharm.zig` | Binary entry points (`zig build` installs `zig-out/bin/ltocharmd` and `zig-out/bin/ltocharm`). |
| `web/ltocharm_web.py` | Stdlib-only read-only Python dashboard over the control socket. |
| `packaging/config.example.toml` | Annotated example configuration (`[tape]` SCSI placeholders with emulator example commented). |
| `packaging/systemd/ltocharmd.service`, `ltocharm-web.service` | systemd units installed by the installer. |
| `scripts/install.sh` | Installer: dependency checks, ZFS staging validation, file installation, share emission, service enablement. |
| `scripts/share-smoke.sh` | Client/share POSIX smoke script (`--mount DIR`). |
| `scripts/test_install.sh` | Installer/share-script test harness (temp `--root`, no root required). |

## Configuration

The default path is `/etc/lto_charm/config.toml`; both binaries accept
`--config PATH`. An annotated example is
[`packaging/config.example.toml`](../packaging/config.example.toml). Files are
limited to 256 KiB (`ConfigTooLarge` beyond that).

### TOML subset

The parser is intentionally small and strict:

- `#` starts a comment outside a double-quoted string; sections are `[name]`
  headers and keys are `key = value` lines inside a section.
- Values are double-quoted strings with only `\\`, `\"`, `\n`, and `\t`
  escapes, decimal unsigned integers (no sign, underscores, or hex), booleans
  `true`/`false`, and one-line arrays of strings (`["a", "b"]`, `[]`, optional
  trailing comma).
- Sections may repeat. A key may appear only once across the whole file
  (`DuplicateKey`); unknown sections/keys, malformed lines, unterminated
  strings/arrays, and trailing characters are errors.
- Errors carry a 1-based line number for line-local syntax/key/value errors
  and `0` for cross-field errors (for example watermark ordering or SCSI
  selector combinations). The CLI/daemon print
  `config error at line N: <message>` when a line is known, otherwise
  `config error: <message>` or `config error: <ErrorName>`.

### Schema, defaults, and validation

| Section | Key | Default | Validation |
|---|---|---|---|
| `[paths]` | `mount_point` | `"/srv/lto_charm"` | Absolute path; non-empty; no ASCII control characters or whitespace. Also the exported share path. |
| `[paths]` | `state_dir` | `"/var/lib/lto_charm"` | Absolute path, non-empty, no control characters. |
| `[paths]` | `staging_dir` | `<state_dir>/staging` | Absolute path, non-empty, no control characters. Derived from the final `state_dir` when omitted. |
| `[paths]` | `index_path` | `<state_dir>/index.db` | Absolute path, non-empty, no control characters. Derived when omitted. |
| `[paths]` | `control_socket` | `"/run/lto_charm/control.sock"` | Absolute path, length `1..=107` bytes (`sockaddr_un` limit including NUL), no control characters. |
| `[paths]` | `log_file` | `<state_dir>/ltocharmd.log` | Absolute path, non-empty, no control characters. Derived when omitted. |
| `[tape]` | `backend` | `"scsi"` | `"scsi"` or `"emulator"`. |
| `[tape]` | `library_serial` | `""` | SCSI device selector (see below). |
| `[tape]` | `library_path` | `""` | SCSI selector; when non-empty must be absolute with no control characters. |
| `[tape]` | `drive_serial` | `""` | SCSI device selector. |
| `[tape]` | `drive_path` | `""` | SCSI selector; absolute when non-empty, no control characters. |
| `[tape]` | `timeout_ms` | `60000` | `1..=maxInt(u32)`. |
| `[tape]` | `erase_timeout_ms` | `14400000` (4 h) | `1..=maxInt(u32)`. |
| `[tape]` | `max_block_bytes` | `1048576` (1 MiB) | `4..=0xFF_FFFF`. |
| `[tape]` | `max_record_bytes` | `67112960` (64 MiB + 4096) | `4..=maxInt(u32)`. For SCSI, must be at least the effective `chunk_target_bytes` (clamped to `maxInt(u32)`) plus `56` bytes of formatted chunk overhead (`InvalidCombination` otherwise). Emulator ignores this bound. |
| `[tape]` | `emulator_dir` | `<state_dir>/emulator` | Absolute path when set, non-empty, no control characters. Derived when omitted. |
| `[tape]` | `slots` | `["T1"]` | Array of strings with no control characters; emulator backend requires `1..=256` entries (`"-"`/`""`/barcode semantics below), labelled barcodes `<= 1024` bytes, and `tape_capacity_bytes` must fit each barcode-dependent header record (`78 + barcode_len`). |
| `[tape]` | `tape_capacity_bytes` | `800000000000` | Unsigned integer; emulator backend requires `> 0`. |
| `[policy]` | `chunk_target_bytes` | `67108864` (64 MiB) | `>= 1`. |
| `[policy]` | `seal_idle_seconds` | `900` | `1..=31_536_000` (one year); converted to `seal_idle_ns`. |
| `[policy]` | `staging_high_watermark_percent` | `80` | `0..=100`. |
| `[policy]` | `staging_low_watermark_percent` | `60` | `0..=100`, and `low <= high` (`InvalidCombination`). |
| `[policy]` | `reclaim_dead_percent` | `25` | `0..=100`. |
| `[fuse]` | `allow_other` | `true` | Boolean. |
| `[fuse]` | `max_read` | `131072` | `4096..=16_777_216`. |
| `[fuse]` | `fsname` | `"lto_charm"` | Non-empty string. |
| `[fuse]` | `subtype` | `"lto_charm"` | String; an empty value omits `subtype` from the mount. |
| `[daemon]` | `maintenance_interval_ms` | `5000` | `1..=maxInt(u32)`. |
| `[daemon]` | `workers` | `4` | `1..=64`. FUSE server worker threads. |
| `[shares]` | `nfs_enabled` | `true` | Boolean. |
| `[shares]` | `nfs_clients` | `["*"]` | String array; each entry non-empty and without whitespace/control characters. When NFS is enabled the array must be non-empty. |
| `[shares]` | `nfs_options` | `"rw,sync,no_subtree_check,sec=sys,fsid=0"` | No whitespace/control characters; non-empty when NFS is enabled. |
| `[shares]` | `samba_enabled` | `true` | Boolean. |
| `[shares]` | `samba_share_name` | `"lto_charm"` | Length `1..=64`, no whitespace/control characters, no `[` or `]`. |
| `[shares]` | `samba_user` | `"ltocharm"` | Non-empty, no whitespace/control characters. |
| `[web]` | `bind` | `"127.0.0.1"` | Non-empty, no whitespace/control characters. |
| `[web]` | `port` | `8080` | `1..=65535`. |

Derived paths are resolved after all sections are parsed, so a custom
`state_dir` changes the defaults for `staging_dir`, `index_path`, `log_file`,
and `emulator_dir` unless those keys are explicitly present.

#### Backend selection

- **`backend = "scsi"`**: at daemon startup the library and drive are each
  selected by exactly one of serial or path. If any of the four selectors
  (`library_serial`, `library_path`, `drive_serial`, `drive_path`) is set,
  exactly one library selector and exactly one drive selector must be non-empty
  (`InvalidCombination` otherwise). An entirely unconfigured SCSI section
  parses with the defaults so a minimal file is valid, but the daemon cannot
  resolve empty serials and fails startup. A configured path is used as-is
  (for example a stable `/dev/disk/by-path/...` symlink); a serial is resolved
  through sysfs VPD page `0x80` by `scsi.discover.resolve` (see
  [scsi.md](scsi.md)). The resolved device paths, timeout, erase timeout, and
  record/block limits are passed to `ScsiBackend.open`. SCSI `max_record_bytes`
  must fit a full formatted chunk (`min(chunk_target_bytes, maxInt(u32)) + 56`);
  impossible combinations are rejected with a clear `InvalidCombination`
  message using checked arithmetic before any tape operation. The SCSI backend
  wires `AdminOps` for mail-slot `import`/`export`.
- **`backend = "emulator"`**: simulated tapes live as files in `emulator_dir`;
  `slots` must contain `1..=256` entries and `tape_capacity_bytes` must be
  positive. Each slot string is mapped as:
  - `"-"` — an empty slot (no cartridge);
  - `""` — a present, unlabelled cartridge (`present = true`, `barcode = null`);
    the engine never auto-selects unlabelled cartridges;
  - any other string — a present cartridge with that barcode.

  The emulator has no mail-slot/import-export element, so `import`/`export`
  report `operation not supported by this backend`.

#### Policy percent-to-bytes conversion

`Config.policyBytes(staging_total_bytes)` computes the engine policy:

- `staging_high_watermark_bytes = total * staging_high_watermark_percent / 100`
- `staging_low_watermark_bytes = total * staging_low_watermark_percent / 100`

using `u128` intermediate arithmetic (safe for large filesystems);
`staging_total_bytes` is `statfs.blocks * statfs.bsize` from the staging
filesystem. `seal_idle_seconds` becomes `seal_idle_ns = seconds * 1_000_000_000`.
`chunk_target_bytes` and `reclaim_dead_percent` pass through. At startup the
daemon opens `Core` with `policyBytes(0)` and then replaces the engine policy
with `policyBytes(staging_total)` after `core.statfs()` succeeds; status
reports the resulting byte watermarks.

#### `config check` and path requirements

`ltocharm config check` loads and validates the configuration offline (no
daemon contact) and then calls `Config.checkPaths`: it opens **existing
directories** at `state_dir`, `staging_dir`, and `mount_point`. It does not
create them, check writability, verify that staging is ZFS, or check the socket
and log paths. Missing directories report `StateDirUnavailable`,
`StagingUnavailable`, or `MountPointUnavailable` (exit 1).

The installer adds stricter checks on a live root install (`--root /`, see
below): `staging_dir` must already exist and be writable, `findmnt -T` must
report `staging_dir` itself as the mount target (a separate mount point, not a
directory on the root or parent filesystem), and its filesystem type must be
`zfs`. It creates `state_dir` and `mount_point` if needed before running
`config check`. `--root DIR` installs skip host/ZFS checks but still require
the configured directories to pass `config check` (so `staging_dir` must
exist).

#### ZFS staging administration

The installer never creates ZFS pools or datasets; that remains an admin task.
A typical setup on the target host:

```sh
# Admin creates the pool/dataset at the configured staging_dir.
zfs create -o mountpoint=/var/lib/lto_charm/staging tank/lto_charm_staging
# Ensure it mounts at boot (zfs-mount.service / fstab entry as appropriate),
# then confirm the installer's check:
findmnt -n -o TARGET,FSTYPE -T /var/lib/lto_charm/staging
# /var/lib/lto_charm/staging zfs
```

The dataset mount point must equal `paths.staging_dir` exactly (the installer
compares the `findmnt` target after trimming trailing slashes). Make it
writable by the daemon account; in Phase 1 the daemon normally runs as root.
The default `staging_dir` derived from `state_dir` is only a path default — it
is not automatically ZFS. Configure `staging_dir` to the dataset mount point
explicitly (the example config points it at
`/var/lib/lto_charm/staging`).

## Daemon runtime (`ltocharmd`)

`ltocharmd [--config PATH] [--help]` (`-h` also accepted) loads the config and
runs in the foreground (systemd `Type=simple`). Unknown arguments or a missing
`--config` value print usage and exit `2`; config errors exit `1`; runtime
errors (mount/backend/Core failure) exit `1`; a clean signal shutdown exits
`0`.

### Startup order

1. Install signal handlers (unless an in-process caller passes its own stop
   flag): `SIGTERM` and `SIGINT` set an atomic stop flag; `SIGPIPE` is ignored.
2. Prepare directories: create `state_dir`, `emulator_dir` (emulator backend
   only), and parent directories of `control_socket` and `log_file`; then run
   `Config.checkPaths` (staging and mount directories must already exist).
3. Initialize the tape backend (`TapeSetup.init`): emulator or SCSI discovery
   and `ScsiBackend.open` (plus `AdminOps` for SCSI).
4. Open `Core` with `index_path`, `staging_root = staging_dir`, the tape
   backend, and an initial policy. `Core.open` clears stale open handles,
   reconciles restart state (finalizes zero-link unlinked inodes and their
   blobs, evicts disposable clean recall copies, preserves linked dirty staged
   data and recovery scratch blobs), recovers interrupted jobs/reclaim state
   (destructive jobs fail closed, reclaim cleanup resumes), and scans inventory.
5. Chown the root inode (`ROOT_ID = 1`) to the daemon's effective uid/gid
   (`geteuid()`/`getegid()`). This matters because the FUSE mount uses
   `default_permissions`: a root inode owned by `0:0` prevents a non-root
   daemon from creating entries at the top level. A root daemon leaves it
   `0:0`.
6. Stat the staging filesystem (`core.statfs()`) and replace the engine policy
   with `policyBytes(blocks * bsize)`.
7. Initialize the log file (4 MiB bound), log `daemon_start`, create `Fs`, and
   mount FUSE at `mount_point` with `default_permissions = true`,
   `allow_other` from config, `max_read`, `fsname`, and `subtype` (if
   non-empty). `Mount.mount` uses direct `/dev/fuse` + `mount(2)` as euid 0 or
   `fusermount3` when unprivileged (see [fuse.md](fuse.md)).
8. Create the FUSE `Server` with `daemon.workers` worker threads; if setup
   fails, unmount and abort. Spawn the serve thread and log `fuse_mount`.
9. Create the control socket server (Unix stream socket at `control_socket`;
   the parent directory was created in step 2), log `daemon_ready`.
10. Enter the loop: poll the control socket (100 ms poll timeout) and serve
    one request per poll. Accepted control connections use a bounded 500 ms
    read deadline and 500 ms reply deadline; idle/slow/non-reading clients are
    rejected or closed without blocking the loop, incomplete requests never
    execute partial commands, and control errors do not skip the maintenance
    check. Then, unless paused and at least `maintenance_interval_ms` has
    elapsed since the last maintenance pass, acquire `Fs.lockCore()`, call
    `core.runMaintenance(now)`, and release it. The loop also monitors the
    FUSE server thread's completion flag and exits if the server dies
    unexpectedly.

### Maintenance, pause/resume, and shutdown

`Core.runMaintenance(now)`:

- if staging usage is `>= staging_high_watermark_bytes`, enqueue a
  `seal_pressure` job;
- if any staged file is older than `seal_idle_ns` and not open, enqueue a
  `seal_idle` job;
- drain pending jobs;
- find reclaim candidates meeting `reclaim_dead_percent` and enqueue/run them.

`ltocharm pause` sets the runtime paused flag (reported in status and logged);
the maintenance loop skips periodic maintenance while paused, so staged data
is not sealed by the timer. `ltocharm resume` clears it; the next loop
iteration checks elapsed time against the last maintenance timestamp, which
is not advanced while paused, so if the interval already elapsed during the
pause, maintenance runs on the first post-resume loop tick (within the 100 ms
control-socket poll) rather than waiting a fresh interval. Pause does not
disable explicit `seal`/`reclaim` commands or FUSE requests.

On intentional stop (signal or the in-process test stop flag), the loop logs
`daemon_stop`; the serve guard unmounts FUSE, joins the server thread once, and
deinits the server; deferred cleanup closes the control server and unlinks its
socket, deinits `Fs`/logger, closes `Core`, and destroys the tape backend.
Unexpected FUSE worker errors (failed atomic flag/error) or an unexpected
normal server exit (for example an external unmount/EOF) are propagated: the
daemon unmounts/joins once and `daemon.run` returns the serve error or
`FuseServerExited`, so systemd `Restart=on-failure` can restart it. Pending
deferred lock waiters are cancelled with one `-EINTR` reply each on shutdown.
A restarted daemon reopens the same index/staging and remounts the filesystem;
client NFS/Samba handles may need remounting after a daemon restart (Phase 1
behavior).

### Signals and exit codes

- `SIGTERM`/`SIGINT`: request clean stop (unmount, socket cleanup, exit 0).
- `SIGPIPE`: ignored.
- `ltocharmd` exit codes: `0` help/clean shutdown, `1` config/runtime error,
  `2` invalid command-line arguments.

### FUSE mount options and export support

The daemon always sets `default_permissions = true` (mandatory in the FUSE
layer) and passes `allow_other = true` by default. NFS (`nfsd`) and Samba need
to reach the FUSE files via other user identities, so turn `allow_other` off
only for single-user tests. As root, direct `mount(2)` accepts `allow_other`
without extra configuration; with the unprivileged `fusermount3` helper,
`user_allow_other` must be enabled in `/etc/fuse.conf` or the mount fails.

The FUSE `INIT` reply advertises `FUSE_EXPORT_SUPPORT` in addition to
`FUSE_POSIX_LOCKS` and `FUSE_FLOCK_LOCKS` (`(1<<1)|(1<<4)|(1<<10) = 1042`,
masked with the kernel's offered flags), and `LOOKUP` of `.`/`..` is supported
through `Core.lookup`. This is what allows the **kernel** `nfsd` server to
export the FUSE mount. Kernel NFS export of FUSE requires a compatible kernel
`nfsd` plus the `allow_other` mount option; live export is validated manually
(see [acceptance.md](acceptance.md)). Userspace NFS is not included.

### Logging

`Logger` writes one JSON object per line to `paths.log_file`:
`{"ts_ns":<i64>,"event":"<name>","detail":"<text>"}` followed by `\n`.
Event/detail strings are JSON-escaped and truncated to keep a single line
within the configured bound. Rotation is bounded and single-generation: when
appending a line would exceed 4 MiB (`4 * 1024 * 1024` bytes), the current file
is atomically renamed over `<log_file>.1` (replacing any previous `.1`) and a
new current file is started. Some events are daemon lifecycle (`daemon_start`,
`fuse_mount`, `daemon_ready`, `daemon_stop`, `fuse_error`, `control_error`,
`maintenance_error`), admin actions (`tape_init`, `import`, `export`, `seal`,
`reclaim`, `pause`, `resume`, `job_failed`), and API errors (`api_error`).
Logging is best-effort and never fails a request.

## Control socket and protocol

The daemon listens on a Unix-domain stream socket at `paths.control_socket`
(absolute, at most 107 bytes; `ControlServer.init` rejects longer paths with
`NameTooLong` and existing path collisions with `AddressInUse`). It is local
only, not network-exposed, and has no authentication; file-system permissions
on the socket directory/path protect it. The socket file is removed on clean
shutdown.

Framing and formats:

- Client sends a single request line terminated by `\n`; server reads up to
  4 KiB or the first newline and serves one request per connection.
- Requests are ASCII tokens separated by spaces/tabs; leading/trailing
  whitespace is trimmed. An empty line or a line longer than 1024 bytes is an
  error (`invalid arguments` / `request too long`).
- An optional final token `json` or `text` selects the response format;
  default is `text`. The server writes the complete reply followed by one
  terminating `\n`, then closes the connection after each response. Text
  replies may span multiple lines: `status`, `inventory`, and `tapes` embed
  `\n` between lines, while single-line text commands such as `ping` return
  one line. JSON replies are always one single-line object. Clients read the
  full reply until EOF (the CLI does so with a 1 MiB cap).
- Text success is plain text that never starts with `error: `; text errors
  are one line `error: <message>`. JSON success is a single-line object with
  `"ok":true`; JSON errors are `{"ok":false,"error":"<message>"}`.
- Error messages map common errors to prose (`tape not found`, `tape missing`,
  `tape unavailable`, `no usable tape`, `no tape backend`, `job failed`,
  `slot is empty`, `slot is occupied`, `mail slot is empty`, `mail slot is
  full`, `no mail slot`, `invalid slot`, `move medium failed`, `operation not
  supported by this backend`, `invalid arguments`, `unknown command`), and
  fall back to the Zig error name. API errors are logged as `api_error`.

### Commands

| Request | Args | Success (text / JSON) | Notes |
|---|---|---|---|
| `ping` | none | `pong` / `{"ok":true}` | Liveness check used by acceptance tests. |
| `status [text\|json]` | none | Multi-line text / full status JSON | Locks the core; see schema below. |
| `inventory` | none | `slots: N` + slot lines / `{"ok":true,"slots":[...]}` | Slot presence, barcode, linked tape state. |
| `tapes` | none | `tapes: N` + tape lines / `{"ok":true,"tapes":[...]}` | Catalog with capacity/usage/state. |
| `tape-init <barcode>` | 1 non-empty | `initialized <barcode>` / `{"ok":true,"barcode":"..."}` | Enqueues and runs the `tape_init` job (loads, erases, writes `LTOCHARM` header); logs `tape_init`. |
| `import <slot>` | slot `>= 1` decimal u32 | `imported cartridge into slot N` / `{"ok":true,"slot":N,"action":"import"}` | Requires SCSI `AdminOps`; moves lowest-address type-3 element into storage slot, then refreshes inventory; emulator returns `operation not supported by this backend` (`ok:false`, exit 1). |
| `export <slot>` | slot `>= 1` | `exported cartridge from slot N` / `{"ok":true,"slot":N,"action":"export"}` | Requires SCSI `AdminOps`; moves storage slot to type-3 element, then refreshes inventory; ensure the drive is unloaded first. |
| `seal [pressure\|idle]` | optional mode (default `pressure`) | `seal <mode> job <id> done` / `{"ok":true,"job_id":N,"mode":"..."}` | Creates and synchronously runs the job under the core lock; logs `seal`/`job_failed`. |
| `reclaim [<tape-id>]` | optional tape id `>= 1` | `no reclaim candidates` or `reclaimed tapes: 1 2` / `{"ok":true,"reclaimed":[ids]}` | Without an id uses `engine.reclaimCandidates` (threshold-based); with an id reclaims that tape; runs jobs to completion. |
| `pause` | none | `background jobs paused` / `{"ok":true,"paused":true}` | Pauses periodic maintenance only; logged. |
| `resume` | none | `background jobs resumed` / `{"ok":true,"paused":false}` | Resumes periodic maintenance; logged. |

`<slot>` for import/export is parsed as unsigned decimal; `0` or a non-number
is `invalid slot`. The API holds the core lock around every `Core`/backend
access, including explicit job runs, so it cannot race FUSE workers or
maintenance. For `import`/`export` the daemon's SCSI `AdminOps` delegates to
`ScsiBackend.importCartridge`/`exportCartridge` and then calls
`Core.refreshInventory`.

### Status schema

`status --json` (and the web `/api/status` endpoint) returns one compact JSON
object with the exact top-level keys `ok`, `now_ns`, `started_ns`, `paused`,
`maintenance_interval_ms`, `staging`, `drive`, `capacity`, `slots`, `tapes`,
`jobs`, `errors`:

```json
{"ok":true,"now_ns":0,"started_ns":0,"paused":false,"maintenance_interval_ms":5000,
 "staging":{"used_bytes":0,"capacity_bytes":0,"high_watermark_bytes":0,"low_watermark_bytes":0,"used_percent":0},
 "drive":{"loaded_slot":null,"loaded_barcode":null},
 "capacity":{"live_bytes":0,"dead_bytes":0,"used_bytes":0,"capacity_bytes":0,"usable_tapes":0},
 "slots":[{"slot":1,"present":true,"barcode":"T1","tape_state":"blank"}],
 "tapes":[{"id":1,"barcode":"T1","state":"blank","slot":1,"capacity_bytes":0,"used_bytes":0,"live_bytes":0,"dead_bytes":0,"next_seq":0}],
 "jobs":{"pending":0,"running":0,"current":[{"id":1,"kind":"seal_pressure","state":"pending","target_id":null,"attempts":0,"last_error":null}]},
 "errors":[{"job_id":2,"kind":"tape_init","last_error":"NoUsableTape","updated_ns":0}]}
```

(Formatting above is wrapped for readability; the actual response has no
newlines.) Details:

- `staging.capacity_bytes` is the staging filesystem's `statfs.blocks *
  bsize`; `high_watermark_bytes`/`low_watermark_bytes` are the byte policy;
  `used_percent` is `used * 100 / capacity` (0 when capacity is 0).
- `slots` comes straight from the backend inventory; `tape_state` links a
  slot's barcode to the tape catalog (`null` if unknown/unlabelled).
- `tapes` lists catalog tapes with `state` (`unformatted`, `blank`, `active`,
  `full`, `needs_reclaim`, `reclaiming`, `missing`, `foreign`, `bad` as
  applicable),
  optional `slot`, and capacity/usage/next sequence. `usable_tapes` counts
  `blank` + `active` tapes; `capacity.*` and `staging.*` usage are byte totals.
- `jobs.current` lists pending/running jobs ordered by priority then id;
  `jobs.pending`/`running` are counts. `errors` lists up to 10 failed jobs
  (newest first) with their `last_error` and `updated_ns`.

`status` text is line-oriented: the renderer joins its lines with `\n` and has
no trailing newline, and the control server appends the terminating `\n` on
the socket:

```text
daemon: ok paused=<bool> uptime_seconds=<n> maintenance_interval_ms=<n>
staging: used_bytes=<n> capacity_bytes=<n> high_watermark_bytes=<n> low_watermark_bytes=<n> used_percent=<n>
drive: empty
# or, when a cartridge is loaded:
drive: slot=<n> tape=<barcode or ->
capacity: live_bytes=<n> dead_bytes=<n> used_bytes=<n> capacity_bytes=<n> usable_tapes=<n>
slots: <n>
  slot=<n> present=<bool> barcode=<barcode or -> tape_state=<state or ->
tapes: <n>
  id=<n> barcode=<barcode> state=<state> slot=<n or -> capacity_bytes=<n> used_bytes=<n> live_bytes=<n> dead_bytes=<n> next_seq=<n>
jobs: pending=<n> running=<n>
  job id=<n> kind=<kind> state=<state> target=<id or -> attempts=<n> last_error=<err or ->
errors: <n>
  job_id=<n> kind=<kind> last_error=<err> updated_ns=<n>
```

`inventory` and `tapes` are the corresponding subset renderers (slot/tape
lines in the same format).

## `ltocharm` CLI

```text
ltocharm [--config PATH] [--json] <command> [args...]
```

Options may appear before or after the command. `--config PATH` defaults to
`/etc/lto_charm/config.toml`; `--json` selects JSON output; `-h`/`--help` or
no arguments print usage and exit 0. Exit codes: `0` success, `1` config,
daemon, runtime, or JSON `ok:false` errors, `2` invalid arguments/unknown
commands (usage is printed to stderr).

| Command | Behavior |
|---|---|
| `status` | Control socket `status`; full multi-line status text (or single-line JSON). |
| `inventory` | Control socket `inventory`; full multi-line slot listing (or JSON). |
| `tapes` | Control socket `tapes`; full multi-line tape catalog (or JSON). |
| `tape init <barcode>` | Control socket `tape-init <barcode>`; initializes/erases the cartridge and writes a new header. |
| `tape erase <barcode>` | Accepted as an alias of `tape init` and sends `tape-init` (there is no separate erase-only protocol command; `Core.initializeTape` erases then writes a fresh header). |
| `import <slot>` | Control socket `import <slot>`; SCSI mail-slot import. |
| `export <slot>` | Control socket `export <slot>`; SCSI mail-slot export (unload the drive first if that slot is loaded). |
| `seal [pressure\|idle]` | Control socket `seal [mode]`; default `pressure`. |
| `reclaim [<tape-id>]` | Control socket `reclaim [id]`. |
| `pause` / `resume` | Pause/resume periodic maintenance. |
| `config check` | Offline: load/validate config and check `state_dir`/`staging_dir`/`mount_point` exist as directories. Text `config ok: <path>` or JSON `{"ok":true,"config":"..."}`. |
| `config get <field>` | Offline: print one config value. Fields: `mount_point`, `state_dir`, `staging_dir`, `index_path`, `control_socket`, `log_file`, `emulator_dir`, `web_bind`, `web_port`, `backend`, `nfs_enabled`, `samba_enabled`. JSON `{"ok":true,"field":"...","value":"..."}`. |
| `config shares <nfs\|samba>` | Offline: print the rendered share fragment; JSON `{"ok":true,"format":"...","content":"..."}` with escaped content. |
| `help` | Print usage. |

The CLI reads the daemon's reply until EOF (capped at 1 MiB), so text
`status`, `inventory`, and `tapes` print the complete multi-line response
followed by a newline. In text mode the CLI converts a response starting with
`error: ` to stderr with exit 1. In `--json` mode it prints the daemon's
single-line JSON response to stdout and exits 1 when it contains
`"ok":false`. Connection failures (missing socket, daemon down, response > 1
MiB) report `error: daemon unavailable: ...` or `error: ResponseTooLarge` on
stderr with exit 1. Config load errors are reported as `config error...` with
exit 1. Offline config commands never contact the daemon.

## Python web dashboard

`web/ltocharm_web.py` is a standard-library-only, read-only HTTP server:

```sh
python3 web/ltocharm_web.py [--config PATH] [--socket PATH] [--bind ADDR] [--port N]
```

Defaults: config `/etc/lto_charm/config.toml` (if the default file is missing,
built-in defaults are used; an explicit `--config` that is missing or invalid
is an argparse error, exit 2), socket `/run/lto_charm/control.sock`, bind
`127.0.0.1`, port `8080`. It parses only `[paths] control_socket` and
`[web] bind`/`port` from the config (ignoring other keys/sections); CLI
`--socket`, `--bind`, and `--port` override the config. IPv6 binds are
detected by `:` in the address.

Endpoints:

- `GET`/`HEAD /` — HTML dashboard (auto-refresh every 10 seconds) with daemon
  health, staging usage/watermarks, capacity, drive state/loaded tape, slots,
  tapes, current jobs, and recent errors. Output is HTML-escaped. If the
  daemon is unavailable, the page renders with an error banner.
- `GET`/`HEAD /api/status` — JSON status fetched from the daemon
  (`status json\n`), returned as `application/json`; HTTP `200` when
  `ok: true`, `503` when the daemon is unavailable (`{"ok":false,"error":
  "daemon unavailable: ..."}`). Responses are capped at 1 MiB and errors are
  sanitized.
- Other paths return `404`; methods other than `GET`/`HEAD` return `405` with
  `Allow: GET, HEAD`.

The dashboard is read-only by design (no POST/write actions), has no
authentication, and binds to loopback by default. Keep the bind on loopback
or place it behind an authenticating reverse proxy. Administration is via the
CLI/config only.

## Shares: generated fragments and admin setup

`ltocharm config shares nfs` renders:

```text
# Generated by lto_charm; do not edit by hand.
<srv/lto_charm> <client1>(<nfs_options>) <client2>(<nfs_options>)
```

(or `# NFS export disabled\n` when `nfs_enabled = false`).
`config shares samba` renders:

```ini
# Generated by lto_charm; do not edit by hand.
[<samba_share_name>]
   comment = lto_charm tape-backed NAS
   path = <mount_point>
   browseable = yes
   read only = no
   guest ok = no
   valid users = <samba_user>
```

(or `# Samba share disabled\n`). All values come from the validated config;
clients and options are rendered on one line with no whitespace injection.

The installer writes these to `$ROOT/etc/exports.d/lto_charm.exports` and
`$ROOT/etc/samba/smb.d/lto_charm.conf`, and ensures
`$ROOT/etc/samba/smb.conf` contains exactly one include line:

```ini
include = /etc/samba/smb.d/lto_charm.conf
```

(creating `smb.conf` with `[global]` if it does not exist; re-runs do not
duplicate the include). The repository and installer do not install NFS or
Samba packages, create Linux/Samba users, or create pools.

Admin follow-up on a real host:

- **NFS:** install the distro kernel NFS server package (`nfs-kernel-server` on
  Debian/Ubuntu, `nfs-utils` on Fedora/RHEL; this is the required kernel
  `nfsd` path, no userspace NFS fallback is included), ensure `nfs-server` (or
  `nfs-server.service`) runs, and reload exports after config changes with
  `exportfs -ra` (the installer does this on live root installs when NFS is
  enabled and tries to restart `nfs-server`). The generated export uses the
  kernel export format; default options include `sec=sys` and `fsid=0`.
  NFSv4.2 over TCP with AUTH_SYS is the Phase 1 client path. Example client
  `/etc/fstab` entry:

  ```fstab
  nas:/srv/lto_charm  /mnt/lto  nfs4  rw,vers=4.2,proto=tcp  0  0
  ```

  (if `fsid=0` is used as the NFSv4 pseudo-root, mount `nas:/ /mnt/lto`
  instead; `mount -a` then test). The FUSE mount must be up (`allow_other` and
  `FUSE_EXPORT_SUPPORT` as above).
- **Samba:** install Samba, create or choose the local account named by
  `shares.samba_user` (the installer does not create users), set its Samba
  password with `smbpasswd -a <samba_user>`, ensure `smb.conf` includes the
  fragment (the installer appends it), and restart `smbd`. SMB3 over TCP 445
  is the Phase 1 client path. Example Linux client mount (cifs-utils
  installed; credentials file with `username=`/`password=`, mode 0600):

  ```fstab
  //nas/lto_charm  /mnt/lto  cifs  credentials=/etc/lto-charm.cred,vers=3.0,uid=1000,gid=1000,file_mode=0644,dir_mode=0755  0  0
  ```

  or browse `smb://nas/lto_charm` in a file manager. Share access is still
  subject to the FUSE root directory mode/ownership (`default_permissions`);
  for non-root client writers, set appropriate ownership or permissions on
  the mounted root (for example a shared group or sticky world-writable root)
  or run the daemon as the intended single user. Phase 1 has no multi-user
  account/ownership administration.
- **Smoke test:** after mounting either share, run
  `scripts/share-smoke.sh --mount /mnt/lto` from a client (or on the server
  against a mounted client view); it exercises directory create/remove, file
  create/read/copy/move, chmod, hard links, symlinks, touch, and directory
  rename, prints `share smoke OK`, and cleans up its temporary subtree.

## Installer and systemd units

`scripts/install.sh` (`bash`, `set -euo pipefail`, must be run as root for a
live install):

| Option | Meaning |
|---|---|
| `--root DIR` | Destination root for installed system files (default `/`). Configured absolute paths (`state_dir`, `staging_dir`, `mount_point`) are used as-is and are **not** prefixed with `DIR`; tests put them under a temp dir. |
| `--config PATH` | Config path (default `<root>/etc/lto_charm/config.toml`). |
| `--bin-dir DIR` | Directory containing built `ltocharmd`/`ltocharm` (default `<repo>/zig-out/bin`). |
| `--no-web` | Do not enable/start `ltocharm-web.service`. |
| `--help`, `-h` | Show usage. Unknown options exit 2. |

Installer sequence:

1. If the config file does not exist, create its parent, copy
   `packaging/config.example.toml` to it, print
   `Created <path> from example; edit device serials/paths and re-run installer.`
   and exit 1 so the admin can edit it first.
2. Require `python3`, the source binaries in `--bin-dir`, the web script, and
   both unit files. Read `state_dir`, `staging_dir`, `mount_point`,
   `nfs_enabled`, and `samba_enabled` via the source CLI `config get` (the
   config must parse).
3. On a live root install (`--root /`) only, require `systemctl` and `findmnt`;
   require `exportfs` when NFS is enabled and `smbd` when Samba is enabled.
4. `mkdir -p "$STATE_DIR" "$MOUNT_POINT"` (staging is never created by the
   installer). Then, on `--root /` only, require `staging_dir` to exist and be
   writable, `findmnt -n -o TARGET -T "$STAGING_DIR"` (trailing slashes
   trimmed) to equal `staging_dir`, and `findmnt -n -o FSTYPE -T
   "$STAGING_DIR"` to be `zfs`. `--root DIR` skips these host/ZFS checks.
5. Run `ltocharm --config "$CONFIG" config check` and abort before installing
   anything if it fails.
6. Install files under `$ROOT`: `/usr/lib/lto_charm/bin/ltocharmd` and
   `/usr/lib/lto_charm/bin/ltocharm` (0755),
   `/usr/lib/lto_charm/web/ltocharm_web.py` (0755), and generated
   `/etc/systemd/system/ltocharmd.service` / `ltocharm-web.service` (0644).
   Installed units reference the same runtime config path as `--config`
   (for isolated `--root` installs, the root prefix is stripped so the unit
   uses the target path); paths with whitespace/special characters are
   systemd-quoted. Share fragments are generated from the same config.
7. Emit `/etc/exports.d/lto_charm.exports` and
   `/etc/samba/smb.d/lto_charm.conf`, and ensure the single Samba include line
   in `/etc/samba/smb.conf` (idempotent).
8. On `--root /`: `systemctl daemon-reload`; `systemctl enable --now
   ltocharmd.service`; unless `--no-web`, `systemctl enable --now
   ltocharm-web.service`; if NFS enabled, `exportfs -ra` and
   `systemctl try-restart nfs-server 2>/dev/null || true`; if Samba enabled,
   `systemctl try-restart smbd 2>/dev/null || true`. With `--root DIR`, print
   the equivalent commands instead of running them.
9. Print an install summary and next steps (edit config, services, create a
   Samba password). Re-running the installer overwrites binaries/units/fragments
   and does not duplicate the Samba include.

Systemd units (installed from `packaging/systemd/*` with `--config` substituted
and quoted):

- `ltocharmd.service`: `After=local-fs.target network.target`,
  `Wants=network.target`, `Type=simple`,
  `ExecStart=/usr/lib/lto_charm/bin/ltocharmd --config "<runtime config path>"`,
  `Restart=on-failure`, `RuntimeDirectory=lto_charm`,
  `RuntimeDirectoryMode=0755`, `WantedBy=multi-user.target`. Runs as root in
  Phase 1 (no `User=`/privilege drop). The runtime directory provides
  `/run/lto_charm` for the control socket; ensure the configured staging
  dataset is mounted before it starts (fstab/`zfs-mount` ordering).
- `ltocharm-web.service`: `After=ltocharmd.service`,
  `Wants=ltocharmd.service`, `Type=simple`,
  `ExecStart=/usr/bin/env python3 /usr/lib/lto_charm/web/ltocharm_web.py --config "<runtime config path>"`,
  `Restart=on-failure`, `WantedBy=multi-user.target`.

## Build and test commands

Requirements: Zig 0.17.1, Python 3 (standard library only), Bash. SQLite is
vendored. Live NFS/Samba/hardware acceptance needs a Linux host with root,
kernel `nfsd`, Samba, and supported SCSI hardware (manual checklist in
[acceptance.md](acceptance.md) and [hardware-checklist.md](hardware-checklist.md)).

```sh
zig build                         # installs zig-out/bin/ltocharmd and zig-out/bin/ltocharm
zig build -Doptimize=ReleaseSafe  # optimized binaries
zig fmt --check build.zig src
zig build test                    # Debug unit tests; FUSE/acceptance tests skip
zig build test -Doptimize=ReleaseSafe
LTO_CHARM_FUSE_TESTS=1 zig build test              # mounts real FUSE + runs emulator acceptance
LTO_CHARM_FUSE_TESTS=1 zig build test -Doptimize=ReleaseSafe
python3 -m unittest discover -s web -p 'test_*.py'
bash scripts/test_install.sh      # uses zig-out/bin; runs zig build itself if the binaries are missing
scripts/share-smoke.sh --mount /some/writable/dir   # share smoke self-test
```

Note: `zig build test` caches its run step without including
`LTO_CHARM_FUSE_TESTS` in the key; when switching between plain and env=1
runs on the same checkout, force the env=1 run (for example by changing the
build/cache or running the cached test binary directly) so the gated tests
actually execute. `LTO_CHARM_FUSE_TESTS=1` requires a usable `/dev/fuse`; on a
host without FUSE access the gated tests skip cleanly via
`MountUnavailable`.

CI runs formatting/linting, Debug and ReleaseSafe test suites, filtered
storage-integrity, fault-injection, and migration gates, mounted FUSE
integration, Python/Bash tests, security scanning, coverage, performance checks,
and artifact builds; see [ci.md](ci.md) for the job list and local commands.
Live hardware, NFS, and Samba checks remain manual.

## Known limitations (Phase 1E / Phase 1 appliance)

- **Single server, single drive, single shared root, Linux clients only.**
  No multi-drive scheduling, sub-shares, per-user shares, or quotas.
- **Single-user / no account administration.** Users and Samba passwords are
  managed by the admin with OS/Samba tools; the daemon and generated shares do
  not create accounts or map multiple users. The root inode is owned by the
  daemon's euid/egid (0:0 for the usual root service) with mode 0755; with
  `default_permissions`, non-root share writers need ownership/mode changes
  on the mounted root. Phase 1 has no privilege dropping; `ltocharmd.service`
  runs as root.
- **No multi-user web/auth.** The dashboard is read-only, has no
  authentication, and defaults to loopback; do not expose it without a
  reverse proxy/auth layer.
- **Kernel NFS export path required.** The kernel `nfsd` server must be able
  to export the FUSE mount (`FUSE_EXPORT_SUPPORT` + `.`/`..` lookups +
  `allow_other`). No userspace NFS server is included or configured. Live
  NFSv4.2/Samba SMB3 client acceptance and FUSE re-export on target kernels
  are manual open items tracked in [acceptance.md](acceptance.md); this build
  host has no root/nfsd/Samba/SCSI hardware.
- **Real hardware acceptance is manual/open.** Automated SCSI tests use the
  in-process fake library; see [hardware-checklist.md](hardware-checklist.md)
  for the open library × LTO-3/4 matrix. Phase 1 exit requires at least one
  real supported library+drive combination to pass.
- **Emulator has no mail slot.** `import`/`export` require a SCSI library with
  an I/O station or mailslot (element type 3); on the emulator they return
  `operation not supported by this backend`. Even on SCSI, export the slot
  only when its cartridge is not loaded in the drive (unload first).
- **USB/foreign media classification remains a Phase 1B limitation.** A
  previously written `lto_charm` tape newly seen by an index is recorded as
  `unformatted` until explicitly initialized; `foreign`/`bad` states are not
  detected by inventory. Explicit initialization refuses unknown prewritten
  media and validates indexed on-media barcode/UUID headers and live extents
  before erasing.
- **Bounded logs, single rotation.** Logs rotate only to one `.1` file (about
  8 MiB total across current + `.1`); there is no multi-generation history or
  external logrotate integration.
- **Socket path limit.** `paths.control_socket` is capped at 107 bytes
  (`sockaddr_un`). Keep it under a short runtime directory such as
  `/run/lto_charm/`.
- **Packaging scope.** The repo/installer installs only `lto_charm` binaries,
  web script, units, and generated NFS/Samba fragments. It does not install
  NFS/Samba/Python packages, create ZFS pools/datasets, create users, or set
  Samba passwords; these are admin steps. Non-systemd hosts can run the
  daemon manually but are outside Phase 1 acceptance. Installer live-root
  acceptance on a clean supported distro remains a manual open item.
- **No privileges/integration for crash consistency.** Phase 1 is single
  server/process; FUSE recall is synchronous under the core lock and NFS/Samba
  handles may need remounting after a daemon restart (see [fuse.md](fuse.md)
  for FUSE-level limitations).
