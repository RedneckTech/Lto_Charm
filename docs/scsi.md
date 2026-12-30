# SCSI backend

`lto_charm` talks directly to SCSI medium changers and LTO drives through Linux `SG_IO`, with no libfuse, vendor tape tools, or external SCSI libraries. This document describes the Phase 1D implementation in `src/scsi/` and how it plugs into `Core` and the tape engine. It is a reference for the code, not an acceptance record; real-hardware validation is tracked in [hardware-checklist.md](hardware-checklist.md).

## Architecture

| File | Role |
|---|---|
| `src/scsi/transport.zig` | Transport-neutral SCSI interface: `Transport` vtable whose `execute` method has the signature `execute(cmd: *const Command, result: *Result) transport.Error!void` (the vtable adds `ctx: *anyopaque`) and fills `result` in place; `Status` constants (`good`, `check_condition`, `busy`, `reservation_conflict`, `task_set_full`), `Direction` (`none`, `to_device`, `from_device`), and errors `TransportFailed`/`Timeout`. `Command` carries a 16-byte CDB, CDB length, data direction, data buffer, and optional timeout. `Result` carries status, up to 32 bytes of sense data, and the residual transfer count (SG_IO convention: requested minus actual); `transferred(requested)` converts the residual to bytes moved. |
| `src/scsi/sense.zig` | Fixed (`0x70`/`0x71`) and descriptor (`0x72`/`0x73`) sense parsing into `Sense` (key, ASC/ASCQ, VALID, ILI, EOM, filemark, information), plus predicates `isMediumNotPresent`, `isEod`, and `isVolumeOverflow`. Malformed, short, or unknown response codes return `null`. |
| `src/scsi/cdb.zig` | CDB builders for `TEST UNIT READY`, `INQUIRY` (standard and EVPD), `REWIND`, `READ(6)` (variable-block, SILI=1/FIXED=0), `WRITE(6)`, `WRITE FILEMARKS(6)` (non-immediate zero-count sync), `SPACE(6)` EOD, `ERASE(6)`, `LOCATE(10)`, `READ POSITION` short, `LOG SENSE`, `MOVE MEDIUM`, and `READ ELEMENT STATUS`; parsers for standard INQUIRY, VPD page `0x80` serial, element-status pages (storage, import/export, data transfer), `READ POSITION` short, and LOG SENSE page `0x31`. |
| `src/scsi/linux_sg.zig` | `SgDevice`: opens a `/dev/sg*` node read-write, implements `Transport.execute` with the Linux `SG_IO` ioctl (`0x2285`, interface `'S'`), and maps the kernel SG_IO header into `Result` or transport errors. The `SgIoHdr` extern struct is hand-written to match the Linux x86-64 ABI (88 bytes; compile-time size/offset tests); Zig 0.17 has no `@cImport`, so no C headers are used. |
| `src/scsi/profile.zig` | `LibraryProfile` constants for the three supported changers, `DriveProfile`/`DriveGeneration` for LTO-3/LTO-4, and INQUIRY-string detection (`detectLibrary`, `detectDrive`). |
| `src/scsi/library.zig` | `Library`: medium-changer wrapper over a `Transport` for `init`, `inventory`, `load`, `unload`, and mail-slot `importCartridge`/`exportCartridge`. Owns the discovered storage, import/export (I/O station or mailslot), and drive element addresses. |
| `src/scsi/drive.zig` | `Drive`: LTO drive wrapper over a `Transport` for `init`, `erase`, `writeRecord`, `sync`, `readRecordAt`, `capacityBytes`, and `remainingBytes`. Owns the record framing and position cache. |
| `src/scsi/backend.zig` | `ScsiBackend`: adapts one `Library` plus one `Drive` to `TapeBackend` (`src/tape/backend.zig`), with `OpenOptions`, `open`, `create`, `destroy`, and `backend()`. |
| `src/scsi/discover.zig` | Device identity helpers: `DeviceSelector.path` / `.serial`, sysfs VPD page `0x80` serial resolution (`resolve`), and listing `/dev/sg*` nodes (`listGenericDevices`). |
| `src/scsi/fake.zig` | In-process `FakeLibrary` used only by tests. One instance serves both a changer `Transport` and a drive `Transport` with configurable model, slots, capacity, initial loaded slot, serial, and fault injection. |

Data flow: `Core` holds a `TapeBackend` (`ScsiBackend.backend()`); `TapeEngine` calls `inventory`/`load`/`unload`/`erase`/`writeRecord`/`readRecordAt`/`capacityBytes`/`remainingBytes`/`sync`; `ScsiBackend` routes changer operations to `Library` and drive operations to `Drive`; both emit CDBs through `cdb.zig` and execute them over `SgDevice` (`Transport`) using Linux `SG_IO`. `discover` is separate from `ScsiBackend` and resolves a configured device identity to a `/dev/sg*` path before opening.

## Device identity and discovery

A device is identified by `discover.DeviceSelector`:

```zig
pub const DeviceSelector = union(enum) {
    path: []const u8,
    serial: []const u8,
};
```

- **`.path`** is returned unchanged (duplicated). Use a stable symlink such as `/dev/disk/by-path/...` or a udev-generated `/dev/lto_charm/*` link; do **not** rely on `/dev/sgN` numbering, which can change across reboots and HBA re-enumeration.
- **`.serial`** scans `/sys/class/scsi_generic/`. Only entries whose names start with `sg` are considered. For each entry `sgN`, `resolve` reads `<sysfs_root>/class/scsi_generic/sgN/device/vpd_pg80` (up to 1024 bytes, positional read) and parses it as a SCSI VPD page `0x80` unit serial page: byte 1 must be `0x80`, byte 3 is the page length, and trailing spaces/NULs are trimmed. An exact string match returns `<dev_root>/sgN`. Entries whose `vpd_pg80` cannot be opened or parsed are skipped.
- `ResolveOptions` defaults to `sysfs_root = "/sys"`, `dev_root = "/dev"` (tests override these with temporary directories).
- `resolve` errors: `DeviceNotFound` (no `sg*` device matches; path selectors never return this), `SysfsUnavailable` (the `scsi_generic` class directory cannot be opened or iterated; a relative `sysfs_root` is resolved against the current working directory, so valid relative roots work while nonexistent or unopenable roots fail), and `OutOfMemory`.
- `listGenericDevices` enumerates all `sg*` entries under the same sysfs class and returns `/dev/sg*` paths sorted lexicographically (not numerically: `sg10` sorts before `sg2`). `freeDevicePaths` releases the result.

Serial resolution requires the kernel to expose sysfs `vpd_pg80` for the device; if a changer or HBA does not provide it, use `.path` with a stable symlink instead.

Example serial discovery flow (the Phase 1E daemon does this from `config.toml`'s `library_serial`/`drive_serial`, or uses the configured paths unchanged):

1. Enumerate the generic devices: `lsscsi -g` or `discover.listGenericDevices`. This shows which `/dev/sgN` nodes are medium changers (type 8) and which are tape drives (type 1).
2. Identify each device's serial from its sysfs page: `sg_inq --page=0x80 /dev/sgN` or read `/sys/class/scsi_generic/sgN/device/vpd_pg80` and decode the ASCII serial after the 4-byte header.
3. Record the changer and drive serials (or stable `/dev/disk/by-path/...` paths) as the two device identities for the library and the drive.
4. At startup, call `discover.resolve(io, allocator, .{ .serial = "..." }, .{})` for each device and pass the resolved paths to `ScsiBackend.open`. The same serial keeps resolving to the correct device even if `/dev/sgN` numbers change.

## Supported hardware and profiles

### Libraries

| Model enum | Display name | `max_storage_slots` | Import/export kind |
|---|---|---:|---|
| `tl2000` | Dell PowerVault TL2000 | 23 | I/O station (`io_station`) |
| `ts3100` | IBM TS3100 | 22 | I/O station (`io_station`) |
| `storeever_1_8_g2` | HPE StoreEver 1/8 G2 | 8 | Mailslot (`mailslot`) |

All three profiles set `has_io_element = true`. `max_storage_slots` is nominal profile metadata; actual inventory comes from the changer's `READ ELEMENT STATUS` storage descriptors, which must contain between 1 and 64 elements (otherwise `ReadFailed`). The profile's `io_element_kind` records whether the import/export element is an I/O station or a mailslot. Inventory discovers import/export elements separately (element type `3`, see below) and reads storage (type `2`) and data-transfer (type `4`) pages for `TapeBackend` slots; I/O-station and mailslot elements are never exposed as `TapeBackend` slots.

Library detection (`profile.detectLibrary`) matches the standard INQUIRY vendor/product strings case-insensitively, in this order:

1. Product contains `TL2000` or `PV-TL2000` → `tl2000`.
2. Product contains `3573-TL` → `tl2000` if vendor contains `DELL`, otherwise `ts3100`.
3. Vendor contains `HP` or `HPE`, and product contains `1X8 G2` or `1/8 G2` → `storeever_1_8_g2`.
4. Otherwise `error.UnsupportedLibrary`, which `Library.init` propagates.

`Library.init` also issues a standard `INQUIRY` and requires device type `8` (medium changer); any transport/status/parse failure or wrong device type returns `ReadFailed`.

### Drives

| Generation | Native capacity | Product-string markers (case-insensitive) |
|---|---:|---|
| `lto4` | 800,000,000,000 bytes | `TD4`, `LTO-4`, `LTO4`, `ULTRIUM 4`, `ULTRIUM-4`, `1760` |
| `lto3` | 400,000,000,000 bytes | `TD3`, `LTO-3`, `LTO3`, `ULTRIUM 3`, `ULTRIUM-3`, `920` |

`profile.detectDrive` ignores the vendor and checks the LTO-4 markers before the LTO-3 markers. Unmatched products return `error.UnsupportedDrive`, which `Drive.init` maps to `UnsupportedDrive`. `Drive.init` also requires INQUIRY device type `1` (sequential access); transport/status/parse failures or the wrong device type return `ReadFailed`. Native capacity is used only as the `capacityBytes()` fallback when `LOG SENSE` page `0x31` is rejected with ILLEGAL REQUEST.

Unknown library or drive models are never guessed at: they are rejected at init time.

## Changer protocol and semantics

`Library` issues only the standard SCSI medium-changer commands over its `Transport`. Every command requires GOOD status; a check condition or any non-GOOD status is treated as a failure (the changer layer does not map individual sense codes).

### INQUIRY

`Library.init` sends standard `INQUIRY` (`alloc_len = 64`, no EVPD), parses vendor/product/revision from the 36-byte response, requires device type `8`, and runs `detectLibrary`. Failure to execute, check condition, non-GOOD status, truncated response, or unsupported product returns `ReadFailed` / `UnsupportedLibrary`.

### READ ELEMENT STATUS

Each `inventory` call issues `READ ELEMENT STATUS` (`0xB8`) with the VolTag bit set (`byte 1 |= 0x10`), start address `0`, number of elements `0` (all), and allocation length `0xFFFF`; the buffer is 65,535 bytes and the response is parsed by `cdb.parseElementStatus`.

- **Storage page (element type `2`)**: element descriptors are returned in the order the changer reports them, and become `TapeBackend` slots numbered `1..N` in that order. `Library` saves the discovered storage element addresses (`storage_addresses`) so later load/unload commands address the same elements; the numbering is stable storage order as long as the changer reports the same order.
- **Presence and barcode**: a slot is `present` when the descriptor's Full bit is set. With PVolTag (page header byte 1 bit `0x80`; `desc_len` must be at least 48, and the parser reads the 32-byte PVolTag field `desc[12..44]`), the PVolTag field is trimmed of trailing spaces and NULs; a non-empty tag becomes the slot barcode. A present cartridge with no tag is reported as `present = true`, `barcode = null` (unlabelled) and is never auto-used by `Core`.
- **Data-transfer page (element type `4`)**: `Library` reads the DTE page and chooses the lowest-address drive element, which becomes `drive_address`. If the DTE reports Full, the drive holds a cartridge: `SValid` must also be set and the drive's `source_address` must match one of the storage addresses just read (otherwise `ReadFailed`). The matching slot is overlaid as `present = true` with the DTE's PVolTag barcode when non-empty (replacing any storage-page barcode), and `loaded_slot` is that slot's 1-based number. This reconstructs the loaded cartridge when the changer's storage page omits it (a loaded cartridge is no longer in its slot). If the DTE is not Full, `loaded_slot` is `null`. A missing DTE page, zero or more than 64 storage elements, malformed data, or any command failure yields `ReadFailed`.

Slot barcodes and `present` flags are allocated in the caller's allocator and freed by `Inventory.deinit`; `storage_addresses` and `drive_address` are owned by `Library` and refreshed on every inventory.

### MOVE MEDIUM

Both `load` and `unload` call `inventory` first, then send `MOVE MEDIUM` (`0xA5`) with transport address `0`, the source element address, and the destination element address. A non-GOOD status, check condition, or transport error is a move failure.

- `load(slot)`:
  - `slot == 0` or `slot > slots.len` → `InvalidSlot`.
  - `loaded_slot != null` → `DriveOccupied`.
  - target slot not `present` → `SlotEmpty`.
  - missing `drive_address` or failed `MOVE MEDIUM` → `LoadFailed`.
  - otherwise moves storage address of `slot` → drive address.
- `unload()`:
  - `loaded_slot == null` → `DriveEmpty`.
  - missing `drive_address` or failed `MOVE MEDIUM` → `UnloadFailed`.
  - otherwise moves the drive address → the loaded slot's storage address (returning the cartridge to its source slot).

Because `load`/`unload` re-inventory first, they see cartridges moved manually and fail with the errors above rather than issuing blind moves. `Library.deinit` frees `storage_addresses` and `io_addresses` and clears `drive_address`.

### Import/export element (type `3`) discovery

`Library` reads `READ ELEMENT STATUS` for import/export elements (`ElementType.import_export = 0x03`) in two places:

- `inventory()` refreshes `io_addresses` best-effort after reading storage. A missing, failed, or malformed type-3 page simply clears `io_addresses` (empty) and never fails inventory, so libraries without an I/O element remain usable.
- `importCartridge()` and `exportCartridge()` read the type-3 page fresh for each move and choose the **lowest-address** import/export element returned. If no element exists, the operation returns `NoMailSlot`; a failed/check-condition/parse error reading the page returns `ReadFailed`.

I/O-station (TL2000/TS3100) and mailslot (StoreEver 1/8 G2) elements are not exposed as storage slots or moved by `load`/`unload`.

### Mail-slot import and export

Both operations re-inventory first to refresh the storage map and presence state, then issue `MOVE MEDIUM` (`0xA5`) with transport address `0`:

- `importCartridge(slot)` (I/O element → storage slot):
  - `slot == 0` or `slot > slots.len` → `InvalidSlot`;
  - type-3 read failure → `ReadFailed`; missing type-3 element → `NoMailSlot`;
    type-3 element not full → `MailSlotEmpty`;
  - storage slot already present → `SlotOccupied`;
  - `MOVE MEDIUM(io_address → storage_addresses[slot-1])` failure/check condition/non-GOOD status → `MoveFailed`;
  - success moves the cartridge (and its barcode) from the I/O element into the storage slot; a subsequent `inventory` reports it present at that slot.
- `exportCartridge(slot)` (storage slot → I/O element):
  - invalid/out-of-range slot → `InvalidSlot`;
  - storage slot not present → `SlotEmpty`;
  - missing type-3 element → `NoMailSlot`; type-3 element already full → `MailSlotFull`;
  - `MOVE MEDIUM(storage_addresses[slot-1] → io_address)` failure → `MoveFailed`;
  - success leaves the storage slot empty and puts the cartridge in the I/O element.

Callers should **unload the drive before exporting** a slot that may be loaded: `inventory()` overlays the drive-loaded cartridge back into its source storage slot (`present = true`, DTE barcode/source address), so `exportCartridge` would address the empty storage element while the cartridge is actually in the drive. The engine's drive swaps unload before other moves; the CLI/API surface does not enforce this beyond the underlying move result.

Mail-slot error set (`Library.MoveError`, also re-exported as `scsi.library.MoveError`):

| Error | Meaning |
|---|---|
| `NoMailSlot` | No import/export element (type `3`) was reported. |
| `MailSlotEmpty` | Import attempted when the I/O element/mailslot has no cartridge. |
| `MailSlotFull` | Export attempted when the I/O element/mailslot is already full. |
| `SlotEmpty` | Export attempted from a storage slot with no cartridge. |
| `SlotOccupied` | Import targeted a storage slot that already has a cartridge. |
| `InvalidSlot` | Slot is `0` or beyond the discovered storage slots. |
| `MoveFailed` | `MOVE MEDIUM` failed (transport, check condition, or non-GOOD status). |
| `ReadFailed` | Inventory or the fresh `READ ELEMENT STATUS` for the move failed. |

`load`/`unload` continue to return `TapeBackend.Error` values (`InvalidSlot`, `SlotEmpty`, `DriveOccupied`, `DriveEmpty`, `LoadFailed`, `UnloadFailed`, `ReadFailed`); the mail-slot methods use `MoveError`. `Library.importCartridge`/`exportCartridge` are exposed through `ScsiBackend.importCartridge`/`exportCartridge` and wired into the daemon's `AdminOps`: the control API `import <slot>`/`export <slot>` and CLI `ltocharm import <slot>`/`ltocharm export <slot>` call them and then `Core.refreshInventory`. The emulator backend has no `AdminOps` and returns `operation not supported by this backend`.

Changer error summary:

| Error | Meaning |
|---|---|
| `InvalidSlot` | Requested slot is `0` or greater than the number of discovered storage slots. |
| `SlotEmpty` | Requested slot has no cartridge (`present == false`). |
| `DriveOccupied` | `load` attempted while another cartridge is already loaded. |
| `DriveEmpty` | `unload` attempted while no cartridge is loaded. |
| `LoadFailed` | `MOVE MEDIUM` to the drive failed, or no drive element address is known. |
| `UnloadFailed` | `MOVE MEDIUM` back to the slot failed, or no drive element address is known. |
| `ReadFailed` | `INQUIRY`/`READ ELEMENT STATUS` failed or returned an unsupported device, malformed data, or unusable element layout. |

## Drive protocol and semantics

`Drive` wraps a `Transport` and a `DriveProfile`. `Drive.init` validates `Options` (`InvalidOptions` if `max_block_bytes` is outside `4..=0xFF_FFFF` or `max_record_bytes` is outside `4..=maxInt(u32)`), issues standard `INQUIRY` (`alloc_len = 64`), requires device type `1`, and runs `detectDrive`.

### Commands used

| Command | CDB | Use |
|---|---|---|
| `INQUIRY` | `0x12` | Identify sequential-access device and drive generation. |
| `READ(6)` | `0x08` | Read one variable-length physical block; transfer length is the 24-bit CDB field. |
| `WRITE(6)` | `0x0A` | Write one variable-length physical block; transfer length is the 24-bit CDB field and the call requires a zero residual. |
| `LOCATE(10)` | `0x2B` | Position to a 32-bit logical object identifier (physical block index); `readRecordAt` rejects offsets above `maxInt(u32)` before sending it. |
| `SPACE(6)` | `0x11`, code `0x03` | Space to EOD; used to seek the append point when the cached position is invalid. |
| `READ POSITION` (short) | `0x34` | Read the 20-byte short response; the big-endian logical object number (bytes 4..8) becomes the current block index after `SPACE EOD`. The BOP/EOP flags are parsed but not used. |
| `REWIND` | `0x01` | Rewind before and after `ERASE(6)`. |
| `ERASE(6)` LONG | `0x19`, byte 1 = `0x01` | Long erase (reuses the erase timeout, default 4 hours). |
| `WRITE FILEMARKS(6)` | `0x10`, byte 1 `IMMED=0`, count 0 | Buffer sync flush: no filemark is written and logical position/offsets are unchanged. The fake rejects immediate or non-zero-count commands with CHECK CONDITION 5/2400. |
| `READ(6)` | `0x08`, byte 1 `0x02` (SILI=1, FIXED=0) | Variable-block read. Underlength and (with mode block length 0) overlength blocks complete GOOD with actual length reported via residual; negative residual or residual > requested is rejected. EOD/medium errors remain CHECK CONDITIONs. |
| `LOG SENSE` page `0x31` | `0x4D`, page control 1 (`byte 2 = 0x71`), alloc 256 | Return remaining (`0x0001`) and maximum capacity (`0x0003`) in MiB. |

No block-size setup command is sent: blocks are variable-length and read/written in the drive's variable-block mode. No filemarks are ever written or relied on; records live at known physical block indices. Hardware compression stays at drive defaults (no MODE SELECT).

### Record framing

The drive backend stores each `TapeBackend` record as a sequence of variable-length SCSI physical blocks of at most `max_block_bytes` (`B`):

- Default `B = 1 MiB` (1,048,576 bytes); valid range is `4..=0xFF_FFFF` (the upper bound is the 24-bit `WRITE(6)`/`READ(6)` transfer-length limit).
- A logical record of `len` bytes is framed as `[u32 LE len][record bytes]`. The framed size is `total = 4 + len`, split into `ceil(total / B) = (total + B - 1) / B` physical blocks.
- **Block 0** contains the 4-byte little-endian length prefix followed by the first `min(B, total) - 4` record bytes. When `B == 4`, block 0 is only the length prefix.
- **Continuation blocks** contain raw record bytes, each up to `B` bytes.
- A record may be `1..=max_record_bytes` bytes long (the length prefix is a non-zero `u32`); `writeRecord` rejects empty records and records longer than `max_record_bytes` (default `64 MiB + 4096 = 67,112,960`; valid up to `maxInt(u32)`) with `WriteFailed`.
- `writeRecord` returns the **starting physical block index** of block 0 (the drive position before writing the first block), not a byte offset. `next_block` advances by the block count. The value is stored in `chunks.tape_offset` and is opaque to the format/engine layers.
- `readRecordAt(offset)` requires `offset <= maxInt(u32)` (else `RecordNotFound`), issues `LOCATE(10)` to that block index, reads with variable-block `READ(6)` (SILI=1, FIXED=0, transfer length `B`), validates actual transferred length from the residual (negative/over-request residuals and medium errors return `ReadFailed`), validates `1 <= len <= max_record_bytes` and that block 0 length is exactly `min(B, 4 + len)`, then reads continuation blocks, each exactly `min(B, remaining)` bytes, until `len` bytes are collected. Short blocks, short final blocks, exact blocks, and short headers are handled; framing mismatches, truncated continuations, or premature EOD inside a record return `CorruptRecord`; EOD at the first block returns `RecordNotFound`.
- Offset `0` is the first physical block of the tape (the first record after erase). `ERASE(6)` LONG resets the drive and returns the next write offset to `0`.

### Append and position handling

`Drive` caches `position_valid` and `next_block`:

- On init, `position_valid = false`. `ScsiBackend.load` and `ScsiBackend.unload` call `invalidatePosition()` because swapping cartridges changes what is under the head.
- `erase()` sets `position_valid = false`, then REWIND → ERASE(6) LONG → REWIND; on success `next_block = 0` and `position_valid = true`.
- `writeRecord()` with an invalid position first issues `SPACE(6)` EOD, then `READ POSITION` short, and sets `next_block` from the returned logical object number. This lands the next write at the end of existing data (append) without scanning records.
- Any failed block write resets `position_valid = false` so the next attempt re-seeks EOD. `readRecordAt()` always invalidates the cached position (LOCATE moves the head), so a following write re-seeks EOD.
- A successfully written record updates `next_block += block_count` and keeps `position_valid = true`.

### Capacity and remaining space

`capacityBytes()` and `remainingBytes()` issue `LOG SENSE` page `0x31` and parse parameters `0x0001` (remaining) and `0x0003` (maximum capacity), each a big-endian `u32` count of MiB multiplied by 1,048,576. The `0xFFFFFFFF` sentinel ("not available") and a missing parameter are parse failures. Granularity is therefore 1 MiB.

- `capacityBytes()`: NOT READY / medium not present (`ASC 0x3A`) → `DriveEmpty`; check condition with ILLEGAL REQUEST sense key (`0x05`) → the profile's `native_capacity_bytes` (400,000,000,000 for LTO-3, 800,000,000,000 for LTO-4); any other check condition, transport error, non-GOOD status, or parse failure → `ReadFailed`.
- `remainingBytes()`: NOT READY / medium not present → `DriveEmpty`; any other failure (including ILLEGAL REQUEST, no native fallback) → `ReadFailed`.
- The drive reports capacity from LOG SENSE; it does not sum stored records itself. The engine compares `remainingBytes()` with the encoded record length before sealing a chunk and maps write-time `TapeFull` to tape rotation.
- On an empty drive, all drive operations fail with `DriveEmpty` via the NOT READY / medium-not-present sense condition (`sense_key = 0x02`, `ASC = 0x3A`).

### Sense mapping

`Drive` maps check-condition sense using `sense.zig`; non-check-condition non-GOOD statuses and transport failures are plain failures. Only `Status.good` is success.

| Operation | Sense / failure | Mapped `TapeBackend.Error` |
|---|---|---|
| `erase` initial REWIND | NOT READY, ASC `0x3A` (medium not present) | `DriveEmpty` |
| `erase` initial REWIND | other check condition, non-GOOD status, transport error | `EraseFailed` |
| `erase` ERASE(6) LONG | NOT READY, ASC `0x3A` | `DriveEmpty` |
| `erase` ERASE(6) LONG | other check condition, non-GOOD status, transport error | `EraseFailed` |
| `erase` final REWIND | any check condition (including NOT READY, ASC `0x3A`), non-GOOD status, transport error | `EraseFailed` |
| `writeRecord` (SPACE EOD / READ POSITION setup) | NOT READY, ASC `0x3A` | `DriveEmpty` |
| `writeRecord` / `WRITE(6)` | NOT READY, ASC `0x3A` | `DriveEmpty` |
| `writeRecord` / `WRITE(6)` | `isVolumeOverflow()` (VOLUME OVERFLOW key `0x0D`, ASC `0x00`, ASCQ `0x02`) or any sense with ASC `0x00`, ASCQ `0x02` (EOM; mapped regardless of sense key) | `TapeFull` |
| `writeRecord` (any step) | other check condition, non-GOOD status, transport error, non-zero residual, empty or oversized record | `WriteFailed` |
| `readRecordAt` `LOCATE(10)` | NOT READY, ASC `0x3A` | `DriveEmpty` |
| `readRecordAt` `LOCATE(10)` | EOD: BLANK CHECK `0x08`, ASC `0x00`, ASCQ `0x05` | `RecordNotFound` |
| `readRecordAt` `LOCATE(10)` | other check condition, non-GOOD status, transport error | `ReadFailed` |
| `readRecordAt` first block `READ(6)` | NOT READY, ASC `0x3A` | `DriveEmpty` |
| `readRecordAt` first block `READ(6)` | EOD (blank check / ASC `0x00` / ASCQ `0x05`) | `RecordNotFound` |
| `readRecordAt` first block `READ(6)` | other check condition, non-GOOD status, transport error | `ReadFailed` |
| `readRecordAt` continuation block `READ(6)` | NOT READY, ASC `0x3A` | `DriveEmpty` |
| `readRecordAt` continuation block `READ(6)` | EOD (blank check / ASC `0x00` / ASCQ `0x05`) | `CorruptRecord` |
| `readRecordAt` continuation block `READ(6)` | other check condition, non-GOOD status, transport error | `ReadFailed` |
| `readRecordAt` framing | first block `< 4` bytes, length `< 1` or `> max_record_bytes`, wrong block lengths, truncated continuation | `CorruptRecord` |
| `readBlockInto` residual | negative (overlength) or `> requested` inconsistent residual, medium error CHECK CONDITION | `ReadFailed` |
| `readBlockInto` sense | NOT READY ASC `0x3A` / EOD 8/0005 | `DriveEmpty` / RecordNotFound or CorruptRecord |
| `capacityBytes` `LOG SENSE` | NOT READY, ASC `0x3A` | `DriveEmpty` |
| `capacityBytes` `LOG SENSE` | ILLEGAL REQUEST (`0x05`) | native capacity (`profile.native_capacity_bytes`) |
| `capacityBytes` `LOG SENSE` | other check condition, non-GOOD status, transport error, parse failure | `ReadFailed` |
| `remainingBytes` `LOG SENSE` | NOT READY, ASC `0x3A` | `DriveEmpty` |
| `remainingBytes` `LOG SENSE` | other check condition, non-GOOD status, transport error, parse failure | `ReadFailed` |
| `Drive.init` INQUIRY | transport/status/parse failure or wrong device type | `ReadFailed` |
| `Drive.init` | unsupported product string | `UnsupportedDrive` |

## `ScsiBackend` adapter

`ScsiBackend` binds one changer and one drive into a `TapeBackend`. Phase 1 is single-drive: one library path and one drive path are opened at startup, and there is no automatic pairing of a drive node from the changer or hot-plug re-discovery.

`OpenOptions` (`backend.zig`):

| Field | Default | Meaning |
|---|---|---|
| `library_path` | required | `/dev/sg*` path (or stable symlink) of the medium changer. |
| `drive_path` | required | `/dev/sg*` path (or stable symlink) of the LTO drive. |
| `timeout_ms` | `60_000` | Per-command SCSI timeout for normal changer/drive commands (passed to `SgDevice` and `Drive`). |
| `erase_timeout_ms` | `14_400_000` (4 h) | Timeout for `ERASE(6)` LONG. |
| `max_block_bytes` | `1,048,576` (1 MiB) | Maximum physical SCSI block size; `4..=0xFF_FFFF`. |
| `max_record_bytes` | `67,112,960` (64 MiB + 4096) | Maximum logical record size; `4..=maxInt(u32)`. |

Lifecycle:

- `ScsiBackend.open(io, gpa, options)` opens two `SgDevice` handles read-write (`library_path`, `drive_path`, initial timeout `timeout_ms`), wraps the changer in `Library.init`, wraps the drive in `Drive.init` with `max_block_bytes`/`max_record_bytes`/`timeout_ms`/`erase_timeout_ms`, and allocates the `ScsiBackend`. On any failure, `errdefer` closes opened handles and frees allocated state. A missing path surfaces as `FileNotFound`; an unknown model as `UnsupportedLibrary`/`UnsupportedDrive`.
- `ScsiBackend.create(gpa, library, drive)` wraps already-constructed `Library` and `Drive` values (used by tests with `FakeLibrary`); it owns no `SgDevice` handles (`library_sg`/`drive_sg` are `null`).
- `ScsiBackend.destroy()` deinitializes the library and drive, closes and destroys any owned `SgDevice` handles, and frees the `ScsiBackend`.
- `ScsiBackend.backend()` returns the `TapeBackend` value whose vtable delegates `inventory`/`load`/`unload` to `Library`, `erase`/`writeRecord`/`readRecordAt`/`capacityBytes`/`remainingBytes`/`sync` to `Drive`, and calls `Drive.invalidatePosition()` after every `load` and `unload`. Separately, `ScsiBackend.importCartridge(slot)` and `ScsiBackend.exportCartridge(slot)` delegate directly to the `Library` mail-slot methods (used by the daemon's `AdminOps`).

## `Core` and `TapeEngine` integration

`Core` has no SCSI-specific code; it consumes the adapter through `TapeBackend` (see [tape format v1](format/tape-v1.md)):

- `Core.open(..., .tape_backend = scsi.backend())` runs `scanInventory`: every present labelled slot becomes an `unformatted` tape keyed by barcode; unlabelled cartridges (`present` with `barcode = null`) are ignored. Label scanning does not read tape headers, so a previously written `lto_charm` tape seen for the first time is still recorded as `unformatted` until explicitly initialised in that index (Phase 1B limitation).
- `Core.initializeTape(barcode, now)` enqueues a `tape_init` job; after pre-erase identity/live-data checks and capacity/header encoding, the engine loads the tape's slot (`Library.load`), erases (`Drive.erase`), writes a fresh header through `writeRecord` at block 0, syncs via `WRITE FILEMARKS(6)` count 0, and commits `blank` state with the new UUID/capacity. Prewritten unknown media and live extents are refused before erase.
- Sealing appends chunk records via `writeRecord`; the returned block-index offsets are stored in `chunks.tape_offset`. When `remainingBytes()` is less than the encoded record length or `writeRecord` returns `TapeFull`, the engine marks the tape `full` and rotates to the next `blank` tape, using `unload`/`load` as needed.
- Recall verifies the barcode is still present, loads the slot, calls `readRecordAt(chunks.tape_offset)`, verifies checksums, and stages the bytes. Reclaim reads/erases/rewrites through the same backend.
- The engine never calls `readRecordAt` with an offset it did not receive from the same backend; for the SCSI backend that offset is a physical block index, while for the emulator it is a byte offset in the slot file.

## Testing

Automated tests are hardware-free: `zig build test` runs the unit tests in `src/scsi/` plus the rest of the suite. `FakeLibrary` (`src/scsi/fake.zig`) serves both a changer transport and a drive transport from one in-process object, implementing the same CDBs as the real code (`INQUIRY`, `READ ELEMENT STATUS`, `MOVE MEDIUM`, variable `READ(6)` with SILI/ILI/residual modelling, `WRITE(6)`, `WRITE FILEMARKS(6)`, `LOCATE(10)`, `SPACE(6)`, `READ POSITION`, `REWIND`, `ERASE(6)`, `LOG SENSE`). It supports TL2000/TS3100/StoreEver address maps, configurable slots/barcodes/capacity/initial loaded slot/serial, and fault hooks (`fail_next_move`, `fail_next_read_element`, `fail_log_sense`, `fail_next_read_medium`, `appendRawBlock`).

Coverage includes CDB byte encoding and parsers, fixed/descriptor sense parsing, profile detection/rejection, SG_IO header layout and result mapping (including a failure-path ioctl against `/dev/null`), library inventory/loaded-drive overlay/load/unload/errors, mail-slot import/export and error mapping (`MailSlotEmpty`, `MailSlotFull`, `SlotOccupied`, `MoveFailed`), drive framing across blocks (short/exact/final/truncated, overlength residual, ILI, EOD, medium error), mark sync without moving position, append/reopen/erase, capacity and LOG SENSE fallback, tape-full/corrupt-framing/option validation, `ScsiBackend` through `Core` (seal, tape swap, recall) and mail-slot delegation, device open failure, and sysfs serial discovery. No live SCSI hardware is exercised by automated tests; real-device acceptance is manual and tracked in [hardware-checklist.md](hardware-checklist.md).

## Known limitations (Phase 1D)

- **Single drive:** one library and one drive per `ScsiBackend`; one loaded slot at a time. Multi-drive scheduling is later work.
- **LTO-3/LTO-4 only:** other LTO generations and library models are rejected at init (`UnsupportedDrive`/`UnsupportedLibrary`).
- **`LOCATE(10)` 32-bit limit:** record offsets are physical block indices addressed by `LOCATE(10)`; offsets above `maxInt(u32)` blocks cannot be read and are rejected as `RecordNotFound`. Block size bounds (`max_block_bytes <= 0xFFFFFF`) and record-size limits apply as above.
- **No runtime device re-discovery/hot-plug:** Phase 1E config/daemon/CLI resolve and open devices once at daemon startup; there is no re-scan loop or hot-plug handling, and a changed `/dev/sg*` topology needs a daemon restart. SCSI remains single-library, single-drive.
- **Linux `SG_IO` only:** device access uses `/dev/sg*` and the `SG_IO` ioctl; no Windows/macOS, `/dev/st`, or vendor-tool backends, and no retry/backoff or TapeAlert handling beyond the sense mapping above.
- **Serial discovery depends on sysfs `vpd_pg80`:** `DeviceSelector.serial` only works when the kernel exposes `/sys/class/scsi_generic/sg*/device/vpd_pg80`; otherwise use `.path` with a stable symlink.
- **I/O station/mailslot handling:** type-3 import/export elements are not `TapeBackend` slots; `importCartridge`/`exportCartridge` use the lowest-address type-3 element reported (one I/O station or mailslot in the supported profiles). There is no door/operator-panel control or media-label printing, and `export` requires the cartridge not to be loaded in the drive. The emulator backend has no mail slot, so CLI/API `import`/`export` return `operation not supported by this backend`; live I/O-station/mailslot behavior on physical libraries remains part of the manual hardware checklist.
- **No header inspection for foreign media:** inventory does not inspect cartridge headers to classify foreign media (a Phase 1B limitation). All newly seen labelled cartridges enter `unformatted`; explicit `initializeTape` refuses unknown prewritten media and only initializes truly blank unformatted cartridges (or indexed cartridges whose on-media barcode/UUID header matches). `foreign`/`bad` states exist in the index but are not detected during inventory.
- **Label metadata and capacity:** barcodes come from the changer PVolTag (trimmed; up to 32 bytes in the PVolTag descriptor, whose length must be at least 48) and are required by the engine; capacity/remaining come from LOG SENSE in whole MiB, with the LTO native capacity fallback used only for `capacityBytes()`.
