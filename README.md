# lto_charm

[![CI](https://github.com/RedneckTech/Lto_Charm/actions/workflows/ci.yml/badge.svg)](https://github.com/RedneckTech/Lto_Charm/actions/workflows/ci.yml)

**A cheap, tape-backed POSIX NAS for a single Linux server.**

`lto_charm` turns an LTO tape library into bulk storage you use like any other HDD-based NAS: mount it over NFS or Samba, then open, edit, create, rename, and delete files with normal tools and file managers.

> **Status:** Early development. Phase 1A (core foundation) is complete, the Phase 1B tape engine — tape format, emulator, sealing, recall, and reclaim — is implemented, the Phase 1C FUSE layer is implemented, and the Phase 1D SCSI backend — SG_IO changer/drive, LTO-3/4 profiles, and manual hardware checklist — is implemented with hardware-free fake tests (real-hardware checklist open). Appliance, shares, UI, and installer remain Plan 1E.

## How it works

- **ZFS HDD pool — write staging only.** New and modified files land here. No HDD read caching.
- **SSD — metadata, index, and logs.** A transactional SQLite index tracks the POSIX namespace, file versions, chunk locations, tape inventory, and jobs.
- **LTO tape library — the long-term archive.** Data is written in self-describing, checksummed, packed chunks; every tape is tracked by barcode.
- **FUSE + NFS/Samba.** A Zig FUSE filesystem provides the POSIX view; the kernel NFS server and Samba export it over TCP/IP.

### File lifecycle

- **Write:** data stages on ZFS; files are sealed to tape when closed/idle or when staging crosses its high watermark. Staging is freed only after the tape write and index commit succeed.
- **Read:** staged files are served directly. Archived files are recalled to staging first, verified, then read; the clean recall copy is evicted after the last close (not a read cache).
- **Edit:** an archived file is recalled, modified in staging, and sealed as a new version; the old version's chunks become dead.
- **Delete/overwrite:** immediate to the user. Dead tape space is reclaimed by a background repack pass that copies live chunks compactly, commits the new locations, and then erases the old tape.

## Hardware and client support (Phase 1)

| | |
|---|---|
| **Tape drives** | LTO-3 and LTO-4, SAS, one drive |
| **Libraries** | Dell PowerVault TL2000, IBM TS3100, HPE StoreEver 1/8 G2 |
| **Host** | Modern systemd-based Linux (x86-64), kernel FUSE, kernel NFS server, Samba, Python 3 |
| **Clients** | Linux via NFSv4.2 and Samba SMB3 over TCP/IP |
| **Media** | Barcode-labelled cartridges initialised by `lto_charm` |

Phase 3 broadens this to more hardware, multiple drives, and Windows/macOS clients.

## Roadmap

1. **Working** — single server, one drive, Linux/single-user, core FUSE POSIX filesystem, NFS and Samba, seal/recall/reclaim, simple read-only Python dashboard, installer.
2. **Reliable** — crash/power-loss consistency, tape scrubbing and verification, index backup/rebuild from tape, full POSIX conformance (`pjdfstest`), fault-injection tests.
3. **Features & speed** — direct sequential reads from tape, multi-drive scheduling, more LTO/library support, Windows/macOS clients, multi-user accounts, richer web UI, speed work.

### Current progress

- [x] Design spec approved: [docs/superpowers/specs/2026-12-25-lto-charm-design.md](docs/superpowers/specs/2026-12-25-lto-charm-design.md)
- [x] Phase 1A implementation plan ready: [docs/superpowers/plans/2026-12-26-phase1a-core-foundation.md](docs/superpowers/plans/2026-12-26-phase1a-core-foundation.md)
- [x] Phase 1A: core foundation (SQLite index, namespace, staging)
- [x] Phase 1B: tape engine, emulator, seal/recall/reclaim
- [x] Phase 1C: FUSE layer — direct /dev/fuse, mount helper, handles, locks, mmap
- [x] Phase 1D: SCSI backend — SG_IO changer/drive, LTO-3/4 profiles, manual hardware checklist
- [ ] Phase 1E: appliance — config, daemon/CLI, Python dashboard, NFS/Samba, installer

## Development

**Requirements:** Zig 0.17.1. SQLite 3.46.1 is vendored and compiled into the core; no libfuse or vendor tape tools.

Planned repository layout:

| Path | Purpose |
|---|---|
| `src/` | Zig core: index, namespace, staging, tape, FUSE, CLI/daemon |
| `vendor/sqlite/` | SQLite 3.46.1 amalgamation |
| `docs/superpowers/` | Design spec and implementation plans |
| `docs/` | Documentation: [FUSE layer](docs/fuse.md), [SCSI backend](docs/scsi.md), [real-hardware checklist](docs/hardware-checklist.md); on-disk formats: [index schema v3](docs/format/index-v3.md) ([v2](docs/format/index-v2.md), [v1](docs/format/index-v1.md)), [tape format v1](docs/format/tape-v1.md) |
| `web/` | Plain Python 3 dashboard (later phase) |

Commands (available once the Phase 1A scaffold lands):

```sh
zig build test
zig fmt --check build.zig src
```

Mounted FUSE integration tests are opt-in: run `LTO_CHARM_FUSE_TESTS=1 zig build test` on a host with `/dev/fuse` and `fusermount3` available. Without the variable, or where mounting is unavailable, those tests are skipped cleanly.

SCSI backend tests use the in-process fake SCSI library/drive (`src/scsi/fake.zig`) and need no hardware; real-hardware validation follows [docs/hardware-checklist.md](docs/hardware-checklist.md).

CI runs the format check and the test suite (Debug and ReleaseSafe) on every push and pull request. Tests use temporary directories and the emulated tape backend; real SCSI hardware acceptance is a separate manual checklist.

## Phase 1 scope and non-goals

- Single server, single drive, Linux clients only, single-user/home-lab first.
- No LTFS or foreign tape formats; no snapshots, version history, undelete, deduplication, or encryption yet.
- No HDD read cache; direct streaming reads from tape come in phase 3.
- Windows/macOS clients, multi-user administration, and multiple drives come in phase 3.

## License

GPL-3.0 — see [LICENSE](LICENSE).
