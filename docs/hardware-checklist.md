# Real-hardware acceptance checklist

This is the manual acceptance checklist for the Phase 1D SCSI backend. The backend is implemented and tested against an in-process fake library/drive ([scsi.md](scsi.md)); this file tracks validation on physical libraries and LTO drives.

## Purpose and acceptance gate

Per the design spec (§13 Roadmap and acceptance, §14 Testing strategy):

- Phase 1 exit requires real-hardware acceptance to **pass on at least one supported library + LTO-3/LTO-4 drive combination actually on hand**.
- This checklist covers every supported library × generation combination (3 libraries × LTO-3/LTO-4). Combinations without hardware on hand remain tracked **open** below until a tester runs them.
- An open item is not a failure of the code; it is a pending acceptance gate. Any observed quirk, profile correction, or limitation must be recorded in the results/notes so it can be fixed or documented.

## Preconditions

Complete these before running a combination:

- [ ] Linux host (x86-64 target), tested kernel version recorded (`uname -a`).
- [ ] SAS HBA in initiator mode, library changer and LTO drive cabled and visible as `/dev/sg*` nodes (`lsscsi -g` shows one medium changer, type 8, and one tape drive, type 1).
- [ ] Root privileges, or device permissions that allow read-write access to both `/dev/sg*` nodes (the changer and the drive).
- [ ] Working tree builds and the hardware-free suite is green: `zig build test` and `zig fmt --check build.zig src`.
- [ ] Accurate serial numbers read from the library and the drive (from labels and/or VPD page `0x80` via `sg_inq --page=0x80 /dev/sgN` or `/sys/class/scsi_generic/sgN/device/vpd_pg80`).
- [ ] At least two barcode-labelled cartridges (ideally three: one active/recall tape, one blank for rotation, one to fill), plus cartridges that are safe to overwrite. All cartridges used here will be erased / overwritten during initialisation tests.
- [ ] Backup of any data on the cartridges; these are test tapes only.
- [ ] System details log captured: kernel version, HBA model/driver/firmware, library model/firmware, drive model/firmware, serials, and the INQUIRY vendor/product/revision strings for both devices.
- [ ] Stable device identity chosen for the library and drive (serial via sysfs VPD `0x80`, or a stable `/dev/disk/by-path/...` symlink). Do not rely on `/dev/sgN` numbering across reboots.

A local test harness using `ScsiBackend` + `Core` (or the Phase 1E CLI once it exists) can drive the steps below; Phase 1D itself ships only the backend library and no CLI/config/daemon. Record the exact commands or harness commit used in the notes.

## Support matrix

Status values are updated to `Pass (YYYY-MM-DD)` / `Fail (YYYY-MM-DD)` / `Open (no hardware)` after a run; link the results row below.

| Library | LTO-3 | LTO-4 |
|---|---|---|
| Dell PowerVault TL2000 | Open (no hardware) | Open (no hardware) |
| IBM TS3100 | Open (no hardware) | Open (no hardware) |
| HPE StoreEver 1/8 G2 | Open (no hardware) | Open (no hardware) |

## Procedure per combination

Run all steps for the selected library + drive combination and record pass/fail with evidence in the results table. Use fresh or disposable cartridges; never run this on archive tapes.

### 1. Inquiry and profile

- [ ] Changer INQUIRY reports device type 8 and the model string matches the expected profile: product contains `TL2000`/`PV-TL2000` (Dell TL2000), `3573-TL` (DELL vendor = TL2000, otherwise IBM TS3100), or HP/HPE vendor with `1X8 G2`/`1/8 G2` (StoreEver 1/8 G2). Record the exact vendor/product/revision strings.
- [ ] Drive INQUIRY reports device type 1 and the product string identifies LTO-4 (`TD4`, `LTO-4`, `LTO4`, `ULTRIUM 4`/`ULTRIUM-4`, `1760`) or LTO-3 (`TD3`, `LTO-3`, `LTO3`, `ULTRIUM 3`/`ULTRIUM-3`, `920`) as expected.
- [ ] Serial resolution: `discover.resolve` with the configured library/drive serials returns the `/dev/sg*` nodes whose sysfs `vpd_pg80` contains those serials (and the serials match physical labels). If `vpd_pg80` is unavailable, confirm stable `.path` symlinks work and record why serial resolution was skipped.
- [ ] Hardware-free `zig build test` passes on the test host.

### 2. Inventory

- [ ] Empty slots are reported as not present with no barcode.
- [ ] Labelled cartridges are reported present with the expected barcodes in the expected slots.
- [ ] At least one unlabelled cartridge is reported present with a null barcode (and is never auto-selected by the engine).
- [ ] Barcode trimming is correct: tags with trailing spaces/NULs from the changer PVolTag match the printed label exactly (no trailing blanks in the barcode).
- [ ] I/O station (TL2000/TS3100) or mailslot (StoreEver 1/8 G2) is **not** reported as a storage slot in `TapeBackend` slots; storage slot count matches the library's physical magazine slots.
- [ ] Loaded-cartridge attribution: load a cartridge manually or via `Library.load`, then run inventory again. The loaded cartridge's slot is still reported present with its barcode, and `loaded_slot` names that slot (verified via the DTE Full + SValid + source address overlay). Unload and re-inventory confirms `loaded_slot = null` and the cartridge back in its slot.
- [ ] `Core.scanInventory` records newly seen labeled cartridges as `unformatted` and ignores empty/unlabelled slots.

### 3. Load and unload

- [ ] Load each occupied slot in turn; the changer moves the cartridge to the drive and a subsequent inventory reports it as loaded.
- [ ] Unload returns the cartridge to its original source slot (not a different slot); re-inventory confirms the slot and barcode.
- [ ] Loading an occupied drive again fails with `DriveOccupied`.
- [ ] Loading an empty slot fails with `SlotEmpty`.
- [ ] Loading slot `0` or out-of-range slot fails with `InvalidSlot`.
- [ ] Unloading an empty drive fails with `DriveEmpty`.

### 4. Initialise, erase, and capacity

- [ ] `initializeTape` on a labelled cartridge loads it, erases it, writes the `LTOCHARM` header, and marks it `blank` with a new UUID. Recall/re-init confirms the header and barcode.
- [ ] `ERASE(6)` LONG resets the cartridge (read back / re-inventory sees no old records); `erase_timeout_ms` is sufficient for the drive's long erase.
- [ ] Re-initialising the same cartridge works and produces a new UUID/timestamps; old records are gone.
- [ ] Capacity and remaining space from the backend (`LOG SENSE` page `0x31`) are sane for the media generation (LTO-3 vs LTO-4 capacity), and remaining decreases after writes and returns to full after erase. If LOG SENSE is rejected with ILLEGAL REQUEST, record whether `capacityBytes()` falls back to the LTO native capacity (400 GB / 800 GB) and whether `remainingBytes()` fails as documented.

### 5. Write, read, reopen, and rotation

- [ ] Seal a multi-chunk file (larger than the chunk target and staging watermark) and recall it; byte-for-byte comparison matches.
- [ ] Write a record larger than one physical block (large record spanning multiple `max_block_bytes` blocks, e.g. a chunk exceeding 1 MiB with configured blocks) and recall it intact.
- [ ] Reopen the index/backend (close and reopen `Core`/`ScsiBackend`), seal/append more data to the same active tape, and recall both old and new files. Append must find EOD via `SPACE EOD` + `READ POSITION` and land after existing records.
- [ ] Multi-tape rotation: fill/publish across at least two labelled cartridges; recall files whose chunks span tapes, verifying the engine swaps cartridges via load/unload and reads the correct block offsets.
- [ ] Reclaim (repack/erase) on real hardware preserves live files and returns the source tape to `blank`/`active` as expected.

### 6. Full tape and EOM

- [ ] Using a test cartridge with reduced usable space (or sufficient test data to fill it), write until the drive reports end-of-medium (`VOLUME OVERFLOW`/EOM) and the backend returns `TapeFull`.
- [ ] The engine marks the tape `full` and rotates to a blank labelled tape without data corruption or partial committed chunks; retry/recall still works.
- [ ] Status reports the tape as `full` with used/live/dead accounting consistent with what was written.
- [ ] Recall from the full tape still loads it and reads all records; no further appends are attempted to it.

### 7. Fault and error cases

- [ ] Remove/seek a tape during recall (or point recall at a missing barcode/slot): the operation fails cleanly as `TapeMissing` (or the expected `EIO` at the FUSE/CLI surface once available); no crash, no partial staging left committed.
- [ ] Drive operations with no cartridge loaded return `DriveEmpty` (read, write, erase, capacity, remaining).
- [ ] Write-protect a cartridge or induce a medium write error: the seal job fails with the mapped error and staging data is preserved (not deleted); reinserting/writing after clearing the fault recovers.
- [ ] Timeout handling: simulate or observe a command timeout; the backend returns the mapped timeout/transport failure rather than hanging, and the device recovers (re-open/reinventory) afterwards.
- [ ] Reinsert a removed cartridge and refresh inventory; the tape returns to its prior state (or `blank`/`active` as appropriate), recall works again, and no duplicate tape rows appear.
- [ ] Invalid/unexpected sense conditions are reported as `ReadFailed`/`WriteFailed`/`LoadFailed`/`UnloadFailed`/`EraseFailed` rather than being silently ignored.

### 8. Mailslot / import-export element

- [ ] Confirm the changer reports an import/export element (element type `3`): TL2000/TS3100 I/O station or StoreEver 1/8 G2 mailslot (address and element count recorded).
- [ ] Confirm it is excluded from `TapeBackend` storage slots and that loading from it is not attempted by the backend.
- [ ] Record the element type, address, and observed behavior (whether cartridges placed in the I/O station/mailslot appear in a type-3 query, any vendor-specific quirk) for the Phase 1E CLI import/export work.

## Results

Fill one row per executed combination (multiple rows per combination if different media/firmware are tested). Attach logs/serial strings in the notes.

| Date | Tester | Hardware (library / drive, serials) | Firmware | Kernel | Pass/Fail | Notes |
|---|---|---|---|---|---|---|
| | | | | | | |

## Open items

Update checkboxes and the matrix as hardware becomes available. Each unchecked combination remains open until executed; record observed quirks, limitations, and needed profile corrections here.

- [ ] Dell PowerVault TL2000 + LTO-3 — open (no hardware)
- [ ] Dell PowerVault TL2000 + LTO-4 — open (no hardware)
- [ ] IBM TS3100 + LTO-3 — open (no hardware)
- [ ] IBM TS3100 + LTO-4 — open (no hardware)
- [ ] HPE StoreEver 1/8 G2 + LTO-3 — open (no hardware)
- [ ] HPE StoreEver 1/8 G2 + LTO-4 — open (no hardware)
- [ ] Phase 1 exit gate: at least one combination above passes on real hardware.
- [ ] Record any real-hardware quirks/limitations found (e.g. INQUIRY strings, element addresses, barcode formatting, LOG SENSE behavior, erase timeout, element type 3 behavior) and update `docs/scsi.md`/the profile tables if a correction is needed.

## See also

- [SCSI backend documentation](scsi.md) — architecture, supported hardware/profiles, protocol semantics, framing, error mapping, and known limitations.
- [Tape format v1](format/tape-v1.md) — on-disk record format and SCSI backend framing/offset notes.
