# lto_charm — Design Document

- **Date:** 2026-12-25
- **Status:** Draft — builder check complete; awaiting user approval
- **Repository:** `git@github.com:RedneckTech/Lto_Charm.git`
- **License:** GPL-3.0 (existing `LICENSE`)
- **Core toolchain:** Zig 0.17.1; Python 3 (standard library only) for the web UI

## 1. Intent and why

`lto_charm` turns a single Linux server with an LTO tape library into a cheap bulk-storage NAS.

- A **ZFS HDD pool is write staging only**. It is not used as a read cache.
- An **SSD** carries metadata, the index, and logs.
- **LTO tapes** are the long-term bulk store.
- Linux clients mount a share over TCP/IP via **NFS or Samba** (added to `/etc/fstab`, or reached through a file manager) and use it as if it were any other HDD-based NAS: open, view, edit,
	 create, rename, and remove files and directories with ordinary tools (`cd`, `mkdir`, `rm`, `touch`, editors, file managers).
- The core is Zig. The web interface is Python and deliberately simple until the core is trustworthy.

The work is staged so that something honest works first, then becomes dependable, then gets faster and broader:

1. **Working**
2. **Reliable**
3. **Features & speed**

## 2. Goals, non-goals, anti-goals

### Goals

- **G1 — Transparent POSIX namespace.** Clients see one filesystem with normal POSIX file and directory behavior, regardless of whether data is on HDD staging or tape.
- **G2 — Cheap tape-backed capacity.** Archive data on LTO-3/LTO-4 tapes in one of the supported libraries, driven through a single SAS drive in phase 1.
- **G3 — Clean storage roles.** ZFS HDD dataset = staging; SSD = index/metadata/logs; tape = archive. No HDD read caching.
- **G4 — No permanent tape waste.** Overwritten/deleted data is marked dead and reclaimed by a repack pass.
- **G5 — Distro portability.** A distro-independent Zig binary and installer, with no dependency on libfuse or vendor tape tools. Only standard Linux facilities are required (kernel FUSE,
	 kernel NFS server, Samba, Python 3, systemd). Kernel NFS export of the FUSE mount is the required path; a userspace NFS fallback (e.g. NFS-Ganesha) is permitted only as a last resort
	 after doing everything reasonable to make kernel `nfsd` work, and must be documented as an exception.
- **G6 — Integrated tracking.** The appliance inventories the library and knows which tape and position hold every live chunk.
- **G7 — Safety first.** Staging data is never discarded before the tape copy is committed; a source tape is never erased before every live chunk on it is safe elsewhere.

### Non-goals (phase 1)

- No LTFS, and no reading of foreign/unknown tape formats.
- No snapshots, version history, undelete, replication, or deduplication.
- No HDD read cache; recalled copies are temporary staging, not cache.
- No direct-from-tape `read()`/`lseek()` streaming (phase 3).
- No multi-drive operation (phase 3).
- No Windows or macOS client support (phase 3).
- No multi-user account administration (phase 1 is a single-user/home-lab appliance; POSIX ownership and modes are still stored).
- No ACLs, rich xattrs, device nodes, or FIFOs in phase 1.
- No software or LTO-4 hardware encryption in phase 1.
- No clustering / high availability.
- No guarantee that `fsync()` implies a copy on tape (see §5).

### Anti-goals (what would make this a failure even if it runs)

- Silent data loss or corruption: freeing staging before a tape commit, or erasing a tape holding the only live copy.
- Silently initialising or overwriting a tape that is not ours.
- Requiring a kernel module, vendor binaries, or distro-specific packages to function.
- Dead space that can never be reclaimed.
- Staging that fills up with no clear status or failure mode.
- Misleading durability promises about `fsync()`.

## 3. Decision record

| Area | Decision | Origin |
|---|---|---|
| Purpose | Single-server NAS appliance; LTO library as bulk storage | User |
| Staging | ZFS HDD pool as write staging only; no read caching | User |
| Metadata | SSD holds metadata, index, logs | User |
| Index | Transactional index on the SSD (vendored SQLite, WAL) | Design call, accepted |
| POSIX layer | FUSE filesystem written in Zig | Design call, accepted |
| FUSE implementation | Talk to `/dev/fuse` directly; no libfuse dependency | Design call, accepted |
| Tape hardware (phase 1) | LTO-3 and LTO-4, one SAS drive; libraries: Dell PowerVault TL2000, IBM TS3100, HPE StoreEver 1/8 G2 | User |
| Tape write model | Append chunks; track live/dead; reclaim via repack pass; logical overwrite/delete immediate | User + design call, accepted |
| Recall model | Recall whole file to staging when read; temporary, evicted when no longer in use | User + design call, accepted |
| Later read path | Direct sequential streaming reader off tape, custom SCSI path | User (phase 3) |
| Clients | Linux first via NFS and Samba over TCP/IP; Windows/macOS later | User |
| NFS export path | Kernel `nfsd` preferred and pursued first; userspace NFS server only as a last-resort, documented exception | User |
| Hardware exit gate | Phase 1 real-hardware acceptance on at least one supported library + drive combo on hand; checklist for the rest delivered and left open | User |
| Users | Single-user/home-lab appliance first; multi-user later | User |
| Core language | Zig 0.17.1 | User (Zig) |
| Web UI | Python 3, stdlib only, read-only status page in phase 1 | User + design call, accepted |
| Phases | 1 Working, 2 Reliable, 3 Features & speed | User |
| License | GPL-3.0 | Existing repo `LICENSE` |

## 4. Glossary

- **Staging** — hidden files on the ZFS HDD dataset holding live writable data and in-flight recall copies.
- **Archived** — a file version whose data is committed on tape; it may still have a staging copy.
- **Seal** — write a file version's data to tape, commit the new tape location in the index, then free the staging copy.
- **Recall** — copy an archived file back into staging so it can be read or edited.
- **Chunk / pack** — unit of data written to tape. Many small files or file ranges may share one pack to avoid wasting tape.
- **Live chunk** — a chunk referenced by the current version of at least one inode.
- **Dead chunk** — a chunk belonging only to deleted or replaced versions; its tape space is reclaimable.
- **Reclaim / repack** — copy all live chunks off a tape, rewrite them compactly elsewhere, then erase the source tape and return it to service.
- **Active tape** — the one tape currently open for appending.

## 5. Architecture

```
Linux clients (NFSv4, SMB3 over TCP/IP; Linux only in phase 1)
        |                                 |
   kernel nfsd                         Samba
        \                                 /
          FUSE mount  /srv/lto_charm  (configurable)
                        |
                    ltocharmd  (Zig, single process)
        +---------------+---------------+----------------+
        |               |               |                |
   SQLite index    ZFS staging     tape scheduler    control API
   (SSD state)     dataset (HDD)   + SCSI layer     (Unix socket)
                                        |                |
                              library changer +     ltocharm CLI
                              LTO-3/4 SAS drive    Python web UI
```

### Components

- **`ltocharmd`** — the Zig daemon. It owns the FUSE mount, the namespace, staging, the index, the tape job queue, library/drive I/O, and the control socket. It is the only writer of the
	 index and staging.
- **FUSE filesystem** — implements POSIX operations and maps file data to staging or archived chunks.
- **SQLite index** — single authoritative catalog: inodes, directory entries, versions, chunk maps, tape inventory and locations, staging state, tape jobs. Lives on the SSD. Uses WAL and
	 full synchronous commits.
- **Staging backend** — a ZFS dataset on the HDD pool, mounted at a hidden path (default `/var/lib/lto_charm/staging`). `lto_charm` only needs ordinary filesystem calls plus free-space
	 reporting, which lets tests substitute a plain directory. The admin creates the ZFS pool/dataset; `lto_charm` does not manage pools in phase 1.
- **Tape scheduler + SCSI layer** — one serialized queue for load/unload, seal, recall, reclaim, inventory, and tape initialisation; SCSI commands issued through Linux generic SCSI/tape interfaces.
- **Exports** — the kernel NFS server and Samba export the FUSE mount point. `lto_charm` ships/manages its export and share configuration via the installer.
- **`ltocharm` CLI** — talks to the daemon over a local Unix socket.
- **Python web UI** — a separate stdlib-only process that reads status from the daemon over the same local socket. Phase 1 is read-only. Binds to loopback by default.

### Paths and state

- Public mount point: `/srv/lto_charm` (configurable).
- SSD state directory: `/var/lib/lto_charm` — SQLite database + WAL, logs, runtime state. Admin supplies an SSD filesystem here (ext4 or similar).
- Staging: ZFS dataset mounted at `/var/lib/lto_charm/staging` (configurable). Admin supplies it; `lto_charm` validates that it is a separate writable mount.
- Config: `/etc/lto_charm/config.toml`.

## 6. POSIX surface

The FUSE filesystem is the single POSIX namespace. All metadata is in the SSD index; file data is either in staging or on tape. Clients cannot tell where bytes live except by recall latency.

### Supported operations (phase 1)

- Path/directory: lookup, getattr, setattr, access, mkdir, rmdir, readdir, rename (atomic within the namespace), unlink, link (hard links), symlink, readlink, statfs.
- Files: create/open (with standard flags including `O_CREAT`, `O_EXCL`, `O_TRUNC`, `O_APPEND`, read/write modes), read, write, lseek, truncate, flush, fsync/fdatasync, release, mmap via
	 the FUSE page cache, advisory locks (POSIX record locks and `flock`).
- Metadata: POSIX mode, uid, gid, link count, size, atime/mtime/ctime (nanosecond precision), symlink targets.
- File kinds: regular files, directories, symbolic links. Unsupported kinds (FIFOs, sockets, device nodes) return `EOPNOTSUPP`/`EPERM`.
- Not supported in phase 1: ACLs, xattrs (return `EOPNOTSUPP`), quotas.

### Semantics

- **Stable identity:** inode numbers are stable across daemon restarts; generation counters guard reused IDs so NFS file handles can be validated.
- **Names and sizes:** 255-byte names, case-sensitive, standard `.`/`..`; 64-bit file sizes; files may span chunks and tapes; sparse holes store no tape data and read back as zeroes.
- **Open-file behavior:** unlink/rename-while-open keeps open handles working until closed; the name disappears immediately; `O_APPEND` and truncation follow POSIX rules.
- **Permissions:** ownership and mode are enforced for local, NFS, and Samba access. Phase 1 is a single-user/home-lab default, but the metadata model is fully POSIX so multi-user arrives
	 later without migration.
- **`fsync()`/`fdatasync()`:** guarantees that metadata and staged data are durable on SSD/ZFS. It does **not** force a tape seal. Tape durability is reached when the seal commits (see §7).
	 This distinction is documented for users.
- **`statfs()`:** reports writable capacity (staging), not total archive capacity.
- **Conformance target:** common file-manager/terminal operations must work in phase 1. Full edge-case conformance against `pjdfstest` is a phase 2 target, with any permanent exceptions (device
	nodes, ACLs, xattrs) listed in the docs.

## 7. Data path and lifecycle

### Write path

1. A client creates/writes a file through the FUSE mount.
2. Metadata changes go into SQLite; data goes into a staging file on the ZFS dataset. `fsync()` flushes both.
3. The file is **eligible to seal** when it has no open handles, is closed and idle for `seal_idle_minutes`, or when staging crosses its high watermark (oldest eligible
	 files first, configurable policy).
4. The sealer packs file data into chunk/pack records, writes them to the active tape, and confirms the drive reported the writes successful (drive-level write verification; checksums
	 are recorded for later reads).
5. Only after the write succeeds does a single SQLite transaction record the chunk locations and mark any previous version's chunks dead.
6. Only after that commit does the sealer delete the staging copy. A failed tape write leaves staging untouched and the file eligible for retry.

**Staging watermarks:** configurable high/low watermarks (estimate 80% / 60%) and a reserve for recalls. Above the high watermark, sealing runs until the low watermark is reached. Open
	 or dirty files cannot be sealed; if staging fills with such files, new writes fail with `ENOSPC` and the dashboard/CLI reports the cause. Actual free space is never silently overrun.

### Read path and recall

- A file with a staging copy is read directly from ZFS.
- A file that exists only on tape triggers a **recall**: the whole file is streamed from its tape chunks (swapping tapes via the library if it spans tapes), checksums are verified, and
	 it is staged. Reads block behind the recall job, then proceed normally.
- Clean recalled copies are **not read cache**: once the last handle closes, the staging copy is evicted and the next open recalls again.
- A recalled copy that is modified becomes an ordinary staged dirty version and stays until sealed.
- Concurrent readers share one recall and one staging copy.
- If a required tape is missing or unreadable, the I/O fails with `EIO` (or `ENOSPC` if staging cannot accept the recall), the error is logged, and the dashboard flags it. Re-inserting
	 the tape and retrying works.

### Edit / overwrite

- Opening an archived file for writing (or truncating it) recalls it to staging first, then behaves like any staged file.
- Editing never rewrites tape in place. When the modified version seals, its new chunks are committed and the previous version's chunks become dead in the same transaction.
- Until the new version commits, the old archived version remains intact and serves any open handles.
- The user-visible result is immediate overwrite semantics; physical reclamation happens later.

### Delete

- `unlink`/`rmdir` updates the namespace immediately from the index; tape is not touched.
- If the inode is open, it stays alive until the last handle closes and the last link is gone.
- Once unreferenced, its chunks are marked dead and become candidates for reclaim.

### Reclaim (repack) pass

- Every tape tracks live bytes and dead bytes. A tape becomes a reclaim candidate when its dead fraction crosses a threshold (configurable) or when free tape capacity is needed.
- Reclaim reads only live chunks, writes them compactly to a destination tape (or through staging back to the same tape when no other tape has room), and requires every write to be
	 reported successful by the drive (LTO drives verify data as they write via their read-while-write heads). On that successful-write guarantee it commits the updated chunk locations
	  in one transaction, and **only then** erases the source tape and returns it as `blank`/available. Independent host read-back scrubbing of committed chunks is a phase 2 addition, not
	  a phase 1 gate.
- With one drive, the library swaps source and destination tapes; staging acts as a bridge, whole-tape or batched. Reclaim preflights available staging and tape space and pauses
	 with a clear status if there is not enough.
- The source tape is never erased while it holds the only copy of any live chunk.
- Reclaim is throttled so it does not run needlessly when the dead fraction is small or plenty of space remains.

### Active tape and tape selection

- One tape is active for appends in phase 1. When it fills, it is sealed/returned to its slot and the next available empty tape is loaded automatically. An empty tape
	 is used automatically only if it has already been initialised by `lto_charm` — a previously initialised `blank` tape or a reclaimed/erased tape.
	  Factory-blank (`unformatted`) cartridges are never auto-initialised; they must be initialised explicitly with the CLI.
- If no usable tape is available (no `blank` or reclaimed tape in the library), sealing pauses (staging continues to absorb writes until the high watermark) and
	 the dashboard/CLI reports "no usable tape".
- Unreclaimable waste is bounded to the tail slack of the active tape.

## 8. Tape subsystem

### Hardware scope (phase 1)

- **Drives:** LTO-3 (≈400 GB native) and LTO-4 (≈800 GB native), SAS, one drive.
- **Libraries:** Dell PowerVault TL2000, IBM TS3100, HPE StoreEver 1/8 G2. All are SCSI media changers with the standard command set (inventory via READ ELEMENT STATUS,
	 load/unload via MOVE MEDIUM); small per-model quirk profiles cover slot count, mail/import-export slot, and drive element.
- **Host:** SAS HBA in initiator mode; devices accessed via Linux SCSI generic and tape interfaces. Devices are configured by stable identity (serial or `/dev/disk/by-path`), not
	 by changing `/dev/sgN` numbers.
- **Phase 3:** more LTO generations, more libraries, and multiple drives. The job and target abstractions must not assume a single drive, but phase 1 implements one.

### Inventory and tape identity

- On startup and on demand, the changer inventory is scanned: slot numbers, barcodes, and which tape is in the drive.
- A tape's primary identity is its barcode; the volume serial and a tape UUID are also written into the tape format header.
- Barcode labels are required in phase 1. Unlabelled cartridges are reported but never auto-used.
- Tape states: `unformatted` (factory-blank or never initialised), `blank` (initialised by `lto_charm`, empty, ready for appends), `active`, `full`, `needs_reclaim`, 
	`reclaiming`, `missing`, `foreign` (LTFS, another product, wrong format version), `bad/retired`.
- Initialising an `unformatted` cartridge is always explicit (CLI/action). A `blank` tape or a reclaimed/erased tape may be picked automatically
	 for appends. `foreign` tapes are refused and never modified. Erasing a non-blank tape only happens through reclaim or explicit initialisation.
- Mail-slot import/export is available from the CLI, with inventory refresh.

### Tape format

- A simple, documented, self-describing format written by `lto_charm` (not LTFS). Format documentation lives in the repo.
- The tape begins with a header (magic, format version, tape UUID, barcode, capacity metadata) and continues as an append-only stream of chunk/pack records ending at end-of-data.
- Each record includes a strong checksum and enough metadata (sequence, length, owning extents) to verify integrity and to scan/rebuild a catalog from tape alone in phase 2.
- Small files and small ranges are packed together into target-sized chunks so tape space is not wasted by tiny records.
- Files map logical byte ranges to chunk extents; extents can point across multiple tapes and include holes.
- Drive hardware compression stays at drive defaults in phase 1. No encryption in phase 1.

### Job queue

- Every tape operation runs through one persistent, serialized queue: recall, seal, reclaim, inventory, initialise/erase, and import/export.
- Priority: interactive recall first; then sealing needed to keep staging below its high watermark; then idle sealing; then reclaim and other background jobs. A job never starves and
	 never holds the drive across a blocking user wait if it can be helped.
- Queue state survives daemon restart (stored in SQLite); staging data is not discarded until its seal commits.
- Basic failure handling in phase 1: load/write errors mark the tape or job with an error, retry within reason, keep staging intact, and surface the problem in status/logs. Bad tapes
	 are quarantined. Phase 2 deepens error recovery and verification.

## 9. Index, SSD, and logging

- **Index:** vendored SQLite database with WAL on the SSD state directory. All namespace metadata, versions, chunk maps, tape inventory, staging bookkeeping, and job state live here.
	 Every state transition that frees data or changes tape ownership is a transaction. The browser/CLI never see half-committed state.
- **Recoverability:** phase 1 covers clean daemon restarts and transactional consistency. Phase 2 adds index snapshots written to tape, a catalog-rebuild scanner that walks
	 tape headers, and documented SSD-failure recovery.
- **Logs:** structured operational log on the SSD (plus stderr/systemd journal), with size-bounded rotation. Captures tape events, errors, recalls, seals, reclaims, and admin
	 actions. Logs never grow without bound.

## 10. Shares and clients

- **NFS:** NFSv4.2 over TCP, AUTH_SYS, kernel NFS server exporting the FUSE mount. Linux clients mount via `/etc/fstab` (`nas:/export /mnt/nas nfs defaults 0 0`). The kernel
	 server is the default and required path; a userspace NFS server is a last-resort fallback only (see §15.1).
- **Samba:** SMB3 over TCP 445, one share of the FUSE mount, authenticated against local appliance accounts (single-user default). Linux clients can mount via `cifs`/fstab or
	 browse via `smb://` in a file manager.
- One shared root in phase 1; sub-shares, per-user shares, and quota policies come later with multi-user.
- No Kerberos/LDAP in phase 1. NFS is LAN-trusted (`sec=sys`); Samba enforces its own password login.
- FUSE exposes stable inode identities and implements the operations NFS and Samba need. Export configuration is generated by the installer/tooling.
- After a daemon restart, open NFS/Samba handles may require client retry/remount; phase 1 acceptance requires remounting to recover cleanly, phase 2 improves seamless recovery where practical.

## 11. Management: config, CLI, web UI

- **Config:** `/etc/lto_charm/config.toml` — paths, device identities, mount point, share settings, watermarks, seal idle timer, reclaim thresholds, web bind address.
	 Schema and defaults are the builder's call; the config is validated at startup and by the CLI.
- **CLI (`ltocharm`):** status/capacity, library inventory and tape states, tape initialize/erase, import/export, trigger seal, trigger reclaim, pause/resume background
	 jobs, config check. Script-friendly output (JSON option); exact command syntax is the builder's call.
- **Daemon API:** local Unix domain socket (not network-exposed in phase 1) used by CLI and web UI.
- **Web UI (phase 1):** stdlib-only Python process serving one simple read-only dashboard: daemon health, staging usage and watermarks, drive state and loaded tape, library
	 slots with tape state/barcodes, capacity (live/dead, usable tapes), current/queued jobs, and recent errors. Listens on loopback only by default; no authentication because
	 it is read-only and local. All administration is via config and CLI until reliability is proven.

## 12. Installation and runtime

- **Target platforms:** modern systemd-based Linux distributions on x86-64 in phase 1. The daemon binary itself is distro-independent (self-contained Zig binary with SQLite
	 compiled in, no libfuse, no vendor tools); dependencies are kernel FUSE, kernel NFS server, Samba, and Python 3 for the UI. A fallback userspace NFS server is not part of
	 the default install; it may only be added as a documented exception if the kernel export path cannot be made to work. Non-systemd systems can run the daemon manually but
	 are not part of phase 1 acceptance.
- **Installer:** a script plus systemd units that checks dependencies, installs binaries (`ltocharmd`, `ltocharm`, web UI) and units, creates config and state directories,
	 validates the configured SSD state path and ZFS staging mount, and emits the NFS/Samba configuration. ZFS pool/dataset creation stays with the admin and is documented.
- **Privilege:** phase 1 runs as root because FUSE mounting, SCSI devices, and export management need it. Dropping privileges is later hardening.
- **Runtime services:** `ltocharmd.service`, optional `ltocharm-web.service`, existing `nfs-server` and Samba services. No extra network ports are opened by the daemon itself.

## 13. Roadmap and acceptance

### Phase 1 — Working

**Scope:** everything in §5–§12 for a single server, one drive, supported hardware, Linux clients, single-user. Emulated tape/changer backend included so development and
	 automated tests do not need hardware.

**Acceptance scenario:**

1. Install on a clean supported Linux box; configure SSD state, ZFS staging dataset, library, and drive; start services.
2. On a Linux client, mount the NFS export listed in `/etc/fstab`; access the Samba share with a password. Use terminal and file manager.
3. Through both shares: `cd`, `ls`, `mkdir`, `rmdir`, `touch`, copy, `cat`, edit in an editor, `mv`, `chmod`, `rm`, symlinks and hard links.
4. Write more than staging's high watermark; sealing runs, files land on tape, staging drops below the low watermark, and status shows the tape locations.
5. Read an archived file: recall runs, the bytes match the original checksum, and the clean staging copy is gone after close.
6. Edit an archived file: recall, modify, close; the new version seals and the old version's chunks become dead; a fresh read returns the new bytes.
7. Delete files/dirs; dead space is accounted; trigger reclaim; the tape is repacked/erased and returned to service with all remaining contents intact.
8. Restart daemon (and cleanly reboot); after remounting, namespace and contents are intact.
9. Fault drill: remove a needed tape / provide no blank tape; reads fail with `EIO` or sealing pauses, status explains why, nothing crashes, staging is preserved.
10. The same functional suite passes against the emulated backend automatically. Real-hardware acceptance passes on at least one supported library + drive combination
	 actually on hand (one supported library with an LTO-3 or LTO-4 drive). The documented manual hardware checklist covers every library + LTO-3/LTO-4 combination; 
	 combinations without hardware on hand are recorded as open items.

**Exit criteria:** acceptance passes, including real-hardware acceptance on at least one library + drive combo on hand; unit/integration tests green; tape format and
	 operational docs written; checklist for untested combinations delivered and tracked as open; known limitations listed.

### Phase 2 — Reliable

- Crash and power-loss consistency: kill/power-cut tests at every seal/recall/reclaim step; transaction ordering proven; staged data and index recover without loss or duplication.
- Verification and repair: scheduled host read-back scrubbing of committed tape chunks, bad-chunk detection, quarantine of failing tapes, restore from remaining
	 copies where possible. (Phase 1 relies on drive-level write verification; phase 2 adds independent host verification.)
- Catalog protection: index snapshots written to tape, catalog rebuild/scan utility, SSD replacement procedure tested.
- Full POSIX conformance: `pjdfstest` and a documented, closed exception list; concurrent access, locks, rename/unlink-open, mmap, and NFS/Samba semantic tests.
- Robust error handling: drive failures, TapeAlert conditions, missing/returned tapes, retries/backoff, reclaim interrupted at any point, staging near-full backpressure.
- Monitoring: health checks, status alerts, log rotation verified, job/queue observability.
- Fault-injecting emulator tests for every failure mode above.

### Phase 3 — Features and speed

Candidates, to be prioritised then:

- Direct sequential streaming reader off tape (custom SCSI read path, memory window, `lseek()` repositioning, fallback to staging), reducing recall latency and staging churn.
- Multiple drives with parallel jobs; more LTO generations and library models; broader hardware support.
- Windows and macOS clients; multi-user accounts, permissions administration, authenticated web UI; web actions and richer status.
- Speed work: chunk/pack tuning, batching, metadata caching in memory, filesystem latency improvements.
- Optional features to evaluate later: encryption (LTO-4 hardware or software), compression tuning, deduplication, replication.
- Distro packaging (deb/rpm/Arch) and broader architecture support.

## 14. Testing strategy

- **Emulated backend:** an in-process library/drive emulator backed by files, implementing the same SCSI-facing interface as real hardware, with configurable capacity,
	 tape swaps, and fault injection. All core, FUSE, and acceptance suites run against it without hardware.
- **Zig unit tests** for index, chunk/extent accounting, sealing/recall/reclaim state machines, staging policy, and tape format encode/decode.
- **FUSE integration tests:** POSIX operations against the mounted filesystem, including open-unlink, rename, links, sparse files, mmap, locks, and restart.
- **`pjdfstest`:** core subset in phase 1; full run (with documented exceptions) in phase 2.
- **Share smoke tests:** NFS and SMB mount/read/write/rename/delete scripts; Linux clients only in phase 1.
- **Crash/fault tests (phase 2):** inject failures between every durable step of seal, recall, and reclaim.
- **Manual hardware checklist:** per library model and LTO generation: inventory, load/unload, write/read, full-tape handling, mail slot, and error cases. Phase 1 exit
	 requires executing it on at least one library + drive combination on hand; the remaining combinations stay open until hardware is available.

## 15. Risks and validation spikes

1. **NFS export of a FUSE filesystem (highest risk).** Kernel `nfsd` may need FUSE export capability and stable file handles depending on kernel version. Validate exporting
	 the FUSE mount with NFSv4 on target kernels *first*, before building around it, and exhaust every reasonable kernel-`nfsd` approach (FUSE export capability, mount/export
	 options, stable handles) before considering anything else. Only as a last resort is a userspace NFS server (e.g. NFS-Ganesha) allowed, as a documented exception 
	 to G5 — extra package/service, not a default dependency. Record the decision and why kernel export failed.
2. **Samba over FUSE.** Validate permission/mount options (`allow_other`, lock callbacks) early.
3. **SCSI/library compatibility.** The three library models and LTO-3/4 drives may have quirks. Validate basic inventory/load/unload/read/write on real hardware as
	 early as possible; do not let hardware access block core work thanks to the emulator. Phase 1 exit requires this real-hardware acceptance on at least one supported 
	 library + drive combo actually on hand; the other combinations remain documented open items.
4. **Staging under pressure.** Open/dirty files cannot be sealed; define observable, non-corrupting `ENOSPC` and recall behavior and test it.
5. **Single-drive reclaim.** Repacking with one drive needs staging as a bridge or batched swaps; test interruption and insufficient-space cases.
6. **Single SSD.** Loss of the SSD loses the index in phase 1; accepted temporarily, mitigated in phase 2 by tape snapshots/rebuild.
7. **Kernel/distro variance.** FUSE export behavior and kernel features vary; phase 1 documents a tested kernel baseline and validates on multiple distros.

## 16. Left to the builder

These are implementation choices the design deliberately does not fix:

- Repository/module layout and internal Zig interfaces; build files and dependency vendoring (SQLite).
- SQLite schema, migrations, and transaction boundaries.
- Exact config keys, paths' defaults, watermark values, seal idle timer, reclaim thresholds, chunk/pack target sizes, and record format details (documented).
- FUSE implementation details and mount options; NFS/Samba configuration specifics.
- SCSI command sequences, timing, and per-library quirk profiles.
- Job queue schema, retry/backoff policy, and state machine details.
- Installer script, systemd units, export/share file layout.
- CLI command syntax, Unix-socket API, and web dashboard markup.
- Test harness structure, pjdfstest invocation, emulator format, and manual hardware checklists.
