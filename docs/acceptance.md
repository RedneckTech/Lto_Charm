# Phase 1 acceptance

This document maps the design-spec §13 acceptance scenario to automated tests
and manual procedures. It records the Phase 1E verification status and the
manual items that remain open until run on the target hardware and client
machines.

## Status on the Phase 1E development host

- **Automated emulator appliance acceptance: PASS.** With
  `LTO_CHARM_FUSE_TESTS=1`, the mounted-FUSE integration tests and the
  end-to-end daemon/FUSE/CLI acceptance tests run against the emulated tape
  backend and pass (no skips). Plain `zig build test` skips only the
  env-gated FUSE/acceptance tests and passes the rest.
- **Python dashboard tests: PASS** (`python3 -m unittest discover -s web -p
  'test_*.py'`).
- **Installer/share script tests: PASS** (`bash scripts/test_install.sh`,
  which uses temporary `--root` directories and needs no root).
- **Live NFS/Samba client acceptance: OPEN (manual).** This host has no root
  exports setup, kernel `nfsd`/`exportfs`, or Samba install, and cannot mount
  client shares in the automated environment; see the manual procedures below.
- **Real-hardware acceptance: OPEN (manual).** This host has no SCSI library,
  LTO drive, or `/dev/sg*` hardware. The full per-library/LTO-generation
  checklist is [hardware-checklist.md](hardware-checklist.md).
- **Clean-distro installer acceptance: OPEN (manual).** The installer is
  exercised with `--root` in tests; a live root install with real ZFS staging,
  systemd, NFS and Samba is a manual item on a clean supported Linux box.

The commands used for final Phase 1E verification are:

```sh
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

`zig build test` caches its run step without keying on
`LTO_CHARM_FUSE_TESTS`; when switching between plain and env=1 runs, ensure
the env=1 build actually executes the gated tests (for example use
`--summary all` and/or run the test binary from `.zig-cache` directly). With
`LTO_CHARM_FUSE_TESTS=1`, a host with no usable `/dev/fuse` still skips the
gated tests cleanly via `MountUnavailable`; this development box has working
FUSE, so they run and pass.

## Spec §13 acceptance scenario mapping

| # | Spec acceptance step | Automated coverage | Manual / open item |
|---|---|---|---|
| 1 | Install on a clean supported Linux box; configure SSD state, ZFS staging dataset, library and drive; start services. | `scripts/test_install.sh`: missing config copies the example and exits 1; valid emulator config installs binaries/web/units and emits share fragments idempotently; invalid config fails before installing; missing binaries fail; `scripts/share-smoke.sh` self-test on a plain directory. The test asserts the installed unit copies under `/etc/systemd/system/` contain the expected `ExecStart` lines (the source `packaging/systemd/*` files are copied by the installer). | Clean-distro root install: create ZFS staging dataset (admin), edit `/etc/lto_charm/config.toml` (SCSI serials/paths or emulator), run `sudo scripts/install.sh`, check `systemctl status ltocharmd ltocharm-web`, `ltocharm config check`, `ltocharm status`. **Open** until run on a clean target box. |
| 2 | Linux client mounts NFS export from `/etc/fstab`; accesses Samba share with a password; terminal and file manager. | No live NFS/Samba daemon in automated tests; generated fragments are unit-tested (`shares.zig`, installer tests). | Manual on server + Linux client: configure `nfs_clients`/`samba_user`, install NFS/Samba packages, `exportfs -ra`, `smbpasswd -a <user>`, restart services; add NFS/Samba fstab entries on client, `mount -a`, verify via terminal and file manager. **Open**. |
| 3 | Through both shares: `cd`, `ls`, `mkdir`, `rmdir`, `touch`, copy, `cat`, edit, `mv`, `chmod`, `rm`, symlinks, hard links. | `scripts/share-smoke.sh` (run by `test_install.sh` against a local directory) exercises mkdir, write/read, cp, mv, chmod, hard link, symlink/readlink, touch, directory rename, rm/rmdir. Mounted FUSE integration tests (`src/fuse/integration_test.zig`) cover POSIX namespace operations, open flags, unlink-while-open, sparse/large I/O, mmap, recall eviction, and cross-process locks via a real kernel mount. | Run `scripts/share-smoke.sh --mount /mnt/lto` from a client on both the mounted NFS share and the mounted Samba share, plus equivalent manual terminal/file-manager operations. **Open** (live shares). |
| 4 | Write more than staging's high watermark; sealing runs, files land on tape, staging drops below low watermark, status shows tape locations. | `Core.runMaintenance` unit test (`core.zig`) with high/low watermarks and seal idle; tape engine tests for seal pressure stopping at low watermark, chunk splitting, multi-tape spanning, pack/commit/free staging. Appliance acceptance test starts a daemon with `staging_high/low_percent = 0` and 64 KiB chunk targets, writes a 200 KiB file through the mount, waits for background maintenance to seal (staging `used_bytes` returns to 0, T1 `used_bytes` > 0), and checks status JSON shows the tape usage. | Manual live run with a configured staging dataset: write > high watermark, watch `ltocharm status` staging drop toward low and tape `used_bytes` grow; confirm tape locations in status. On real hardware this is part of the checklist. **Open** for live hardware; emulator path automated PASS. |
| 5 | Read archived file: recall runs, bytes match original checksum, clean staging copy gone after close. | Appliance acceptance: writes pattern, seals, reads through mount and compares all 200 000 bytes, polls status until clean recall staging is 0 again. FUSE integration test `archived file recall and clean-copy eviction on close`. Tape engine recall tests (bytes, checksum failure, missing tape, multi-tape, idempotence, one read per chunk, full-size sparse/all-zero/empty reconstruction, old-short clean recall compatibility, restore evicts clean copies, missing/short staged data fails closed). | Manual live check: read a sealed file, verify contents, see staging not retain a read cache, check status. **Open** on hardware; emulator path automated PASS. |
| 6 | Edit archived file: recall, modify, close; new version seals and old chunks dead; fresh read returns new bytes. | Appliance acceptance: overwrites first 10 bytes of sealed file via mounted `pwrite`, waits for reseal, checks `dead_bytes > 0`, reads back edited bytes and staging returns to 0. Tape engine `promoteArchivedForEdit` and version tests. | Manual live check on real hardware/tape. **Open** on hardware; emulator path automated PASS. |
| 7 | Delete files/dirs; dead space accounted; trigger reclaim; tape repacked/erased and returned to service with remaining contents intact. | Appliance acceptance creates `keep.txt`, seals, deletes `docs/a.txt` and `docs`, runs `ltocharm reclaim` (exit 0), verifies `keep.txt` content via mount and status still `ok`. Tape engine reclaim tests cover candidate threshold, another-tape repack, disabled live-data same-tape fallback (`ReclaimDeferred`, zero erases), no-live-extents erase, packing preference, destination write/sync and SQL commit failures, post-commit cleanup failure/resume across restarts, and state restoration; `Core` maintenance test covers reclaim threshold and deferred continuation. | Manual live check: delete data, observe `dead_bytes`, run `ltocharm reclaim` (or wait for threshold), verify remaining files and tape returned to service. **Open** on hardware; emulator path automated PASS. |
| 8 | Restart daemon (and cleanly reboot); after remounting, namespace and contents intact. | Appliance acceptance stops the daemon cleanly (unmount + join), starts a new daemon on the same state, reads archived `keep.txt` and `p.txt` after fresh mount; FUSE integration tests cover unmount cleanly. | Manual server restart and full reboot on a target system: `systemctl restart ltocharmd`, remount/reconnect NFS and Samba clients (Phase 1 clients may require remount after daemon restart), verify namespace/contents; reboot and verify ZFS staging, unit start, mount, status. **Open** manual. |
| 9 | Fault drill: remove a needed tape / provide no blank tape; reads fail with `EIO` or sealing pauses, status explains why, nothing crashes, staging preserved. | Appliance acceptance fault test: emulator with one small tape (`T9`, 128 KiB) and 300 KiB file; maintenance seal fails with `last_error: "NoUsableTape"`, staging remains > 0, file still reads with exact bytes/size through mount, daemon responds `ok: true` with failed-job error, clean shutdown. Tape engine tests cover missing tape recall (`TapeMissing`), no usable tape, write failure preserving staging, corrupt record/checksum errors; FUSE maps tape/checksum/internal errors to `EIO`. | Manual hardware fault drill: unload/remove a needed tape or fill/remove blank tapes, write/read from client, observe sealing pause/`EIO`, status `errors`, staging preserved; reinsert tape and recover. Include write-protect/medium-error and drive-empty cases from [hardware-checklist.md](hardware-checklist.md) §7. **Open** on hardware; emulator no-blank-tape drill automated PASS. |
| 10 | Same functional suite passes on emulated backend automatically; real-hardware acceptance passes on at least one supported library + LTO-3/4 drive on hand; manual checklist covers every library + LTO-3/4 combination, untested ones tracked open. | `LTO_CHARM_FUSE_TESTS=1 zig build test` (Debug and ReleaseSafe) runs mounted FUSE integration tests plus the emulator appliance acceptance suite; plain tests cover core/tape/SCSI fake/daemon/CLI/status/log/config/shares/web installer scripts. On this host: automated emulator acceptance **PASS**. | Real-hardware acceptance **OPEN**: complete [hardware-checklist.md](hardware-checklist.md) for at least one supported library + LTO-3/LTO-4 drive actually on hand; track the other combinations as open in that checklist. Live NFS/Samba client acceptance **OPEN** as above. |

## Automated coverage details

### Emulator / FUSE / daemon acceptance

`LTO_CHARM_FUSE_TESTS=1 zig build test` enables:

- **Mounted FUSE integration tests** (`src/fuse/integration_test.zig` plus gated
  mount/server tests): POSIX file/directory operations, open flags,
  unlink/rename-while-open, sparse files, large I/O, shared `mmap` round-trip,
  archived recall and clean-copy eviction, and cross-process `fcntl`/`flock`
  advisory locks.
- **Appliance acceptance tests** (`src/appliance/acceptance_test.zig`):
  1. `daemon lifecycle, sealing, recall, edit, reclaim, restart,
     pause/resume`: real `daemon.run` thread with emulator backend (slots
     `T1,T2`, 2 MiB tapes, isolated temp state/staging/mount/emulator and
     `/tmp` control socket), CLI over the socket, raw filesystem operations
     through the mounted FUSE filesystem. Checks initial status; `tape init
     T1` -> blank/loaded; 200 000-byte `docs/a.txt` write/stat; background
     seal and status tape usage; recall readback and clean staging eviction;
     in-place edit -> reseal -> `dead_bytes > 0` and new bytes; `keep.txt`
     surviving delete + `reclaim`; `pause` keeps staged data across
     maintenance, `resume` seals it; clean stop/restart and fresh readback
     after remount.
  2. `fault drill no blank tape preserves staging and reports status`: single
     128 KiB `T9` tape, 300 000-byte `big.bin`; seal fails `NoUsableTape`,
     staging remains positive, exact readback/size via mount, status `ok:true`
     with failed-job `last_error`, clean shutdown.

Both acceptance tests skip with `SkipZigTest` unless
`LTO_CHARM_FUSE_TESTS` is exactly `1`; they also skip cleanly on
`MountUnavailable` if FUSE mounting is unavailable. The daemon tests assert
successful clean unmount and their fixtures clean up temp dirs/sockets; no
mounts should remain in `/proc/self/mountinfo` after the suite.

### Non-mounted automated suites

- **Core/tape engine**: index/namespace/staging, tape format, seal pressure/idle,
  watermark policy, multi-tape chunk splitting, grouped one-read-per-chunk
  recall and full-size sparse reconstruction, version promotion, safe reclaim
  (independent destination verification/sync, `ReclaimDeferred` without a
  destination, resumable post-commit cleanup, error recovery), job
  priorities, inventory/initialize/erase/state transitions (identity/unknown
  media/live-extent refusal, interrupted destructive jobs fail closed, failed
  queued init cancellation), staging integrity/sparse recall, LTO-aware
  variable-block SCSI reads and sync, FUSE deferred lock waiters, control I/O
  deadlines, restart reconciliation of stale handles/clean recalls, and
  config record-bound validation.
- **SCSI backend**: in-process fake changer/drive (`src/scsi/fake.zig`) for
  CDB/INQUIRY/element-status parsing, profiles, load/unload, mail-slot
  import/export and errors, drive framing/capacity/sense mapping, serial
  discovery, `ScsiBackend` through `Core`.
- **FUSE layer unit tests** (ungated; also run in plain `zig build test`):
  ABI layouts, protocol handlers, flags/handles (including INIT
  `FUSE_EXPORT_SUPPORT`/`1042`), `.`/`..` LOOKUP via `Core.lookup`, advisory
  locks (including deferred SETLKW with one/four workers, unrelated I/O,
  unlock/interrupt/shutdown cancellation and exactly one reply), errors, mount
  option construction, server error/EOF exit propagation.
- **Appliance units**: config parser/defaults/validation (SCSI `chunk_target_bytes + 56 <= max_record_bytes`, barcode-dependent emulator header capacity) and derived paths;
  status JSON/text schema; logger rotation; JSON escaping; share renderers;
  API command dispatch and error mapping; bounded control socket framing
  (idle/slow/non-reading/incomplete rejection); CLI parsing/config
  commands/socket client; daemon early startup failure, serve outcome
  propagation, emulator tape setup.
- **Web dashboard** (`python3 -m unittest discover -s web -p 'test_*.py'`):
  config/settings resolution and validation, CLI parser errors, byte
  formatting, HTML escaping/error banner, malformed status tolerance,
  `/api/status` and `/` endpoints, 503/daemon-unavailable behavior, read-only
  405 responses, and clean shutdown.
- **Installer/share scripts** (`bash scripts/test_install.sh`): missing config
  copy/exit 1, valid `--root` install and share fragment/include emission,
  idempotent re-run, invalid config abort before install, missing binaries
  error, default/custom whitespace config unit path generation and repeat
  installs, and `share-smoke.sh --mount <dir>` self-test/cleanup.

## Manual procedures (open items)

Run the following on a clean supported systemd Linux (x86-64) target with the
chosen real SCSI library/drive (or first with the emulator) and a Linux client.

### 1. Host prerequisites and build

1. Install the distro packages needed for the live features you will test:
   Zig 0.17.1 (build host), Python 3, kernel FUSE, `util-linux` (`findmnt`),
   systemd, the kernel NFS server (for example `nfs-kernel-server` on
   Debian/Ubuntu or `nfs-utils` on RHEL-family), `exportfs`, Samba (`smbd`,
   `smbpasswd`, `testparm`), and `cifs-utils`/`nfs-common` on the client.
   The lto_charm repo/installer installs none of these and no users/pools.
2. On the build host: `zig build`, `zig build test`,
   `LTO_CHARM_FUSE_TESTS=1 zig build test`, `python3 -m unittest discover -s
   web -p 'test_*.py'`, `bash scripts/test_install.sh`.
3. Create the state filesystem (SSD) and the ZFS staging dataset as admin, for
   example `zfs create -o mountpoint=/var/lib/lto_charm/staging
   tank/lto_charm_staging`, and make it mount at boot. Confirm
   `findmnt -n -o TARGET,FSTYPE -T /var/lib/lto_charm/staging` reports that
   exact path and `zfs`.
4. Edit `/etc/lto_charm/config.toml`: set absolute `mount_point`, `state_dir`,
   `staging_dir` (the ZFS mount root), `control_socket` (<= 107 bytes),
   `[tape]` SCSI serials or stable `/dev/disk/by-path/...` paths (or
   `backend = "emulator"` with `emulator_dir`, `slots`,
   `tape_capacity_bytes`), policy/watermarks, `[fuse] allow_other = true`,
   `[shares]` client subnets and `samba_user`, and loopback `[web]` settings.
   See [appliance.md](appliance.md) and
   [packaging/config.example.toml](../packaging/config.example.toml).
5. Run the installer:

   ```sh
   sudo scripts/install.sh            # first run may only copy the example config and exit 1
   # edit /etc/lto_charm/config.toml, ensure staging ZFS dataset exists
   sudo scripts/install.sh            # validates ZFS staging, installs and enables services
   ```

   For a live run, confirm `staging_dir` is a separate ZFS mount point and
   writable, and that NFS/Samba dependencies are present when those shares are
   enabled. The installer copies binaries/web/units to `/usr/lib/lto_charm/`,
   units to `/etc/systemd/system/`, fragments to `/etc/exports.d/` and
   `/etc/samba/smb.d/`, and appends the Samba include once. It creates
   `state_dir` and `mount_point`, but not `staging_dir`, ZFS pools, packages,
   Samba users, or passwords.

### 2. Service checks (systemd)

```sh
systemctl daemon-reload
systemctl enable --now ltocharmd.service
systemctl enable --now ltocharm-web.service   # optional; omit if installed with --no-web
systemctl status ltocharmd.service ltocharm-web.service --no-pager
journalctl -u ltocharmd.service -u ltocharm-web.service -n 100 --no-pager
ltocharm --config /etc/lto_charm/config.toml config check
ltocharm --config /etc/lto_charm/config.toml status
ltocharm --config /etc/lto_charm/config.toml --json status
curl -fsS http://127.0.0.1:8080/api/status
curl -fsS http://127.0.0.1:8080/ >/dev/null
```

Verify:

- `ltocharmd` mounts `mount_point` (`findmnt` shows `fuse.lto_charm` or
  `fuse`), creates `/run/lto_charm/control.sock`, and answers CLI commands.
- The web dashboard listens on the configured loopback address/port and shows
  daemon health, staging, capacity, drive, slots, tapes, jobs, and errors. It
  has no auth and is read-only; do not bind it publicly without a reverse
  proxy.
- `/var/lib/lto_charm/ltocharmd.log` contains JSON lines (`daemon_start`,
  `fuse_mount`, `daemon_ready`, etc.) and is bounded/rotated to `.1`.
- If the daemon fails: check config line errors (`ltocharm config check`),
  `/dev/sg*` permissions/device serials, staging existence, FUSE
  `allow_other` (`/etc/fuse.conf` when using unprivileged `fusermount3`), and
  `journalctl`.

### 3. NFS and Samba setup and client smoke

On the server:

- **NFS:** ensure `nfs-server`/`nfs-kernel-server` is installed/enabled and
  the kernel `nfsd` server runs; reload exports with `exportfs -ra` after
  changes (`exportfs -v` should list `mount_point` with the configured clients
  and options). `allow_other` must be true on the FUSE mount and
  `FUSE_EXPORT_SUPPORT` is advertised by the daemon. NFSv4.2 over TCP with
  AUTH_SYS (`sec=sys`) is the supported path; no userspace NFS server is
  configured.
- **Samba:** ensure Samba is installed; create or choose the local account
  named by `samba_user`, set its Samba password with
  `smbpasswd -a <samba_user>`, confirm the include line in
  `/etc/samba/smb.conf` and `testparm -s` shows the `[<samba_share_name>]`
  share, then `systemctl restart smbd`. SMB3 over TCP 445 is the supported
  path.

On the Linux client:

```sh
# NFS (example; adjust server/export name for your pseudo-root/fsid=0 setup)
sudo mount -t nfs4 -o rw,vers=4.2,proto=tcp nas:/srv/lto_charm /mnt/lto
# or add to /etc/fstab:
# nas:/srv/lto_charm  /mnt/lto  nfs4  rw,vers=4.2,proto=tcp  0  0
# (when fsid=0 is the NFSv4 pseudo-root, use nas:/ /mnt/lto)

# Samba/CIFS (credentials file mode 0600, contains username= and password=)
sudo mount -t cifs //nas/lto_charm /mnt/lto \
  -o credentials=/etc/lto-charm.cred,vers=3.0,uid=$(id -u),gid=$(id -g)
# or /etc/fstab:
# //nas/lto_charm  /mnt/lto  cifs  credentials=/etc/lto-charm.cred,vers=3.0,uid=1000,gid=1000  0  0

# Smoke test either mounted share:
bash scripts/share-smoke.sh --mount /mnt/lto
```

The smoke script creates `.lto_charm_smoke_<pid>` under the mount, exercises
directories/files/copy/move/chmod/hard link/symlink/readlink/touch/rename/
remove, cleans up, and prints `share smoke OK`. Also test terminal operations
(`cd`, `ls`, `cat`, editor edit) and file-manager browse on both shares.
Remember the Phase 1 root directory is owned by the daemon's user with mode
`0755` (default root `0:0`); for a non-root client writer adjust ownership or
permissions on the mounted root (or run the daemon as the intended single
user), and for Samba ensure the Linux account/Samba password match.

### 4. Real-hardware acceptance

Follow [hardware-checklist.md](hardware-checklist.md) step by step using the
Phase 1E appliance (config + daemon + CLI + NFS/Samba) on the target host:

1. Record kernel/HBA/library/drive/firmware/serials and use stable device
   identities (serial via VPD `0x80` or `/dev/disk/by-path`).
2. Verify inventory, barcode trimming, unlabelled/unloaded handling, and
   load/unload error behavior.
3. Initialize/erase cartridges, check LOG SENSE capacity/remaining, write
   multi-block records and multi-tape chunks, seal/recall/edit/reclaim through
   the mounted filesystem, and verify EOM/tape-full rotation.
4. Check I/O station / mailslot (element type 3): `ltocharm import <slot>` and
   `ltocharm export <slot>` (unload the drive before exporting a loaded slot),
   and verify `inventory` after each move. On the emulator these commands
   correctly report `operation not supported by this backend`.
5. Run the fault/error cases (missing tape, no blank tape, write-protect,
   medium error, timeout/recovery, reinsertion) and record results.
6. Record each executed library × LTO-3/LTO-4 combination and pass/fail with
   evidence in the checklist; leave untested combinations tracked **open**.
   Phase 1 exit requires at least one supported library + drive combination
   actually on hand to pass.

### 5. Restart / reboot / fault drill checklist

- [ ] `ltocharm status --json` before shutdown shows expected tapes/staging.
- [ ] `systemctl restart ltocharmd.service`: service returns active; FUSE is
      mounted; `ltocharm status` is ok; archived files read back correctly;
      NFS/Samba clients remount or reconnect cleanly (Phase 1 may require
      remount after daemon restart).
- [ ] Clean reboot: ZFS staging dataset mounts at `staging_dir`; `ltocharmd`
      starts, mounts FUSE, recreates `/run/lto_charm/control.sock`; web service
      starts; `config check` passes; namespace/contents intact after client
      remount.
- [ ] Confirm no stale socket or leaked FUSE mount after stop/restart
      (`findmnt | grep lto_charm`, `ls /run/lto_charm`).
- [ ] Fault drill no blank tape: fill/remove blank tapes so sealing cannot
      continue; staging data stays readable, daemon stays responsive, status
      shows `errors` with a reason (`no usable tape`/job `last_error`), logs
      record the failure; restore a blank tape and confirm sealing resumes.
- [ ] Fault drill missing/needed tape: remove/unload a tape needed for recall;
      read fails cleanly (`EIO` at FUSE/client), no crash, no corrupted data;
      reinsert tape, refresh/restart as needed, and confirm recall succeeds.
- [ ] Fault drill write-protect/medium error: seal job fails, staging is
      preserved; after clearing the fault, the next seal succeeds.
- [ ] Web dashboard shows unavailable banner/503 when `ltocharmd` is stopped
      and recovers when it restarts; logs rotate to `.1` without unbounded
      growth.

## Known open items matrix

| Item | Status on this host | How to close |
|---|---|---|
| Automated emulator/FUSE/daemon acceptance (Debug + ReleaseSafe) | **Pass** (`LTO_CHARM_FUSE_TESTS=1`) | Re-run in CI/manual with FUSE available. |
| Python web tests (12 tests) | **Pass** | Run command above. |
| Installer/share tests (5 cases) | **Pass** (temp `--root`) | Run `bash scripts/test_install.sh`. |
| Clean supported distro installer acceptance (root, systemd, ZFS staging, packages) | **Open** (no root/ZFS on build host) | Run live `scripts/install.sh` on a clean target box per manual steps. |
| Live NFSv4.2/AUTH_SYS export of the FUSE mount on target kernels | **Open** (no root/`nfsd` here) | Verify `FUSE_EXPORT_SUPPORT`, `allow_other`, kernel `nfsd` export, client NFSv4.2 mount, and share smoke. Record tested kernel versions; if kernel export cannot work, document the exception before considering any userspace fallback (not included). |
| Samba SMB3 client access with authenticated local account | **Open** (no Samba here) | Install Samba, create `samba_user` + `smbpasswd -a`, verify generated share/include, SMB3 mount/browse and share smoke. |
| Real hardware library + LTO-3/LTO-4 combination (at least one on hand required for Phase 1 exit) | **Open** (no SCSI hardware here) | Complete [hardware-checklist.md](hardware-checklist.md) on hardware actually on hand. |
| Other hardware combinations (TL2000/TS3100/StoreEver 1/8 G2 × LTO-3/LTO-4) | **Open — no hardware** (6 combinations tracked in checklist) | Record when hardware becomes available; track quirks/fixes. |
| Real hardware mail-slot import/export (`import`/`export`) | **Open** (fake SCSI tests pass; no real type-3 element here) | Test I/O station/mailslot move, error cases, and CLI/status behavior on hardware. |
| Reboot/power-failure and fault drills on real hardware/clients | **Open** (emulator fault drill passes) | Execute manual restart/reboot/fault checklist above. |
| Non-root/privilege-drop operation | **Deferred** (Phase 1 runs daemon as root) | Future hardening; see known limitations in [appliance.md](appliance.md). |
