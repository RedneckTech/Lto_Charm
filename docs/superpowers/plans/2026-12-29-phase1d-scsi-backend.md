# Phase 1D: SCSI Backend Implementation Plan (lto_charm)

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Implement the Phase 1D SCSI hardware backend for `lto_charm`: Linux SG_IO transport, SCSI medium-changer and LTO-3/LTO-4 drive command layers with per-library quirk profiles, a `TapeBackend` implementation, stable serial-based device resolution, a hardware-free fake SCSI library/drive for tests, and the manual hardware checklist.

**Architecture:** `src/scsi/` layers a pure SCSI wire layer (`transport.zig`, `cdb.zig`, `sense.zig`) under two device drivers (`library.zig` for the changer, `drive.zig` for the LTO drive), each driving a `Transport` vtable. `linux_sg.zig` implements `Transport` with Linux SG_IO; `fake.zig` implements a scripted in-process library+drive `Transport` for tests. `scsi/backend.zig` adapts `Library` + `Drive` to the existing `TapeBackend` vtable so `Core`/`TapeEngine` work unchanged. `discover.zig` resolves stable serial identities through sysfs VPD page 80. No schema changes.

**Tech Stack:** Zig 0.17.1 (`std.Io` / `std.os.linux`), hand-written Linux SG_IO structs/ioctl (no `@cImport`), vendored SQLite 3.46.1 and existing core/FUSE/tape modules, GPL-3.0.

**Spec:** `docs/superpowers/specs/2026-12-25-lto-charm-design.md`

## Global Constraints

- Zig **0.17.1** exactly. Use `std.Io` (`std.testing.io` in tests), `std.Io.Dir`/`std.Io.File`, `std.os.linux` syscalls/ioctl, and the existing `std.Io.Mutex` conventions. Never pre-0.17 `std.io`/`std.fs.cwd()` examples. Reference: `/home/jpfeiff/ai/references/zig/NOTES.md` (read before writing Zig).
- **No `@cImport`**, no libfuse, no vendor tape tools, no third-party Zig packages, no new system dependencies. `SG_IO` structs and constants are declared manually as `extern struct` matching `/usr/include/scsi/sg.h` (Linux x86-64). Existing `build.zig` already links libc and vendors SQLite; do not add dependencies.
- Preserve all Plan 1A/1B/1C behavior and tests: no schema changes (`SCHEMA_VERSION` stays 3), no changes to `src/tape/backend.zig`'s `Error` set, `src/fuse/` untouched, existing 133 env-enabled FUSE tests and 126/7 plain tests stay green.
- `TapeBackend` contract stays as documented in `docs/format/tape-v1.md`: `inventory` returns slots numbered `1..N` (stable storage order) and `loaded_slot`; `load`/`unload` move cartridges; `writeRecord` appends one logical record and returns its opaque start offset; `readRecordAt(offset)` returns the exact record; `erase()` discards all records; `capacityBytes`/`remainingBytes` report payload/remaining bytes in the engine's model. Backend framing bytes are not part of tape format v1 and are not counted in `chunks.payload_len`.
- SCSI protocol facts pinned by this plan: medium changer `READ ELEMENT STATUS` (0xB8), `MOVE MEDIUM` (0xA5) with 16-bit big-endian addresses, volume tags trimmed of trailing ASCII spaces/NULs; drive uses variable-length `READ(6)`/`WRITE(6)` (0x08/0x0A, 24-bit length, max logical block `0xFF_FFFF`), `LOCATE(10)` (0x2B, logical object identifier = zero-based physical block index; LTO-3/4 do not support `LOCATE(16)`), `SPACE(6)` EOD (0x11), `REWIND` (0x01), `ERASE(6)` LONG (0x19), `READ POSITION` short form (0x34), `LOG SENSE` page `0x31` (Tape Capacity, values in MiB), `INQUIRY` (0x12, standard and VPD page 0x80). No filemarks are written.
- Supported libraries/profiles: Dell PowerVault TL2000 (max 23 storage slots, I/O station), IBM TS3100 (max 22 storage slots, I/O station), HPE StoreEver 1/8 G2 (max 8 storage slots, mailslot). Supported drives: LTO-3 (≈400 GB native) and LTO-4 (≈800 GB native). Import/export/mailslot elements are never exposed as `TapeBackend` slots.
- Automated tests are **hardware-free**: use the in-process fake SCSI library/drive and temp directories with `std.testing.allocator` leak checks; no root, real SCSI device, network, or `/dev/sg*` dependency for passing tests. The real SG_IO hardware path is exercised only by the manual checklist in Task 8. (The Linux SG_IO unit test against `/dev/null` exercises the syscall failure path only.)
- Device identity: `discover.resolve` accepts a stable serial (matched against sysfs `/sys/class/scsi_generic/sg*/device/vpd_pg80`) or an explicit stable path (for example a udev symlink), never a hard-coded `/dev/sgN` number as the configured identity.
- Every task starts with failing tests (RED), implements the minimal modules, runs `zig build test` and `zig fmt --check build.zig src`, and commits only its listed files with the given commit message. Run `LTO_CHARM_FUSE_TESTS=1 zig build test` for docs/final verification on this box to confirm no FUSE regression. Do not push.

## Review Focus

1. **Changer inventory and loaded-cartridge attribution** — a tape loaded in the drive must still be reported at its storage slot with its barcode (DTE `Full` + `SValid` + source element address + `PVolTag`), unlabelled cartridges must be reported present with `null` barcode, and I/O-station/mailslot descriptors must not become slots (Tasks 1, 4).
2. **Record framing across physical blocks** — records larger than `max_block_bytes` split into multiple SCSI variable blocks and reassemble exactly; returned offsets stay valid across splits and reopen; truncated/corrupt length prefixes return `CorruptRecord`; append after reopen positions at EOD (Tasks 5, 6).
3. **Sense/error mapping** — EOD read -> `RecordNotFound`, EOM/VOLUME OVERFLOW write -> `TapeFull`, no-medium/NOT READY -> `DriveEmpty`, move failures -> `SlotEmpty`/`DriveOccupied`/`LoadFailed`/`UnloadFailed`, LOG SENSE fallback for capacity (Tasks 2, 4, 5, 6).
4. **Slot-space validity across load/unload/swap** — the engine's `ensureLoadedTape` contract (slot present with matching barcode, `loaded_slot` accurate, unload returns cartridge to its source slot, loading an occupied drive or empty/invalid slot fails) holds for the changer (Tasks 4, 6).
5. **Stable serial resolution** — serial matching via sysfs `device/vpd_pg80` selects the right `/dev/sg*` path, trims padding, skips unreadable/missing pages, and fails `DeviceNotFound` (Task 7).

## Phase 1 Plan Sequence

From `docs/superpowers/plans/2026-12-26-phase1a-core-foundation.md`:

1. 1A — core foundation (complete)
2. 1B — tape engine (complete)
3. 1C — FUSE layer (complete)
4. **1D (this plan)** — SCSI backend for Dell TL2000, IBM TS3100, HPE StoreEver 1/8 G2 and LTO-3/LTO-4 SAS drives, plus manual hardware checklist
5. 1E — TOML config, daemon Unix-socket API, CLI, Python dashboard, NFS/Samba export config, installer/systemd, end-to-end acceptance

## Module Map (created by this plan)

| File | Responsibility |
|---|---|
| `src/scsi/transport.zig` | `Transport` vtable, `Command`/`Result`/`Direction`/`Status`/`Error`, residual helper |
| `src/scsi/sense.zig` | Fixed/descriptor SCSI sense parsing and predicates (EOD, medium not present, overflow) |
| `src/scsi/cdb.zig` | CDB builders and response parsers (inquiry, unit serial, element status, read position, tape capacity log) |
| `src/scsi/linux_sg.zig` | Linux SG_IO `SgDevice` transport with manual `SgIoHdr` layout |
| `src/scsi/profile.zig` | Library and drive profiles, inquiry-string detection, native capacities |
| `src/scsi/fake.zig` | In-process fake library+drive `Transport` (changer + drive roles, tape storage, fault injection) |
| `src/scsi/library.zig` | Medium changer over `Transport`: inventory/load/unload with loaded-drive overlay |
| `src/scsi/drive.zig` | LTO drive over `Transport`: block-framed records, locate/read/write/erase/capacity/remaining |
| `src/scsi/backend.zig` | `ScsiBackend` `TapeBackend` adapter, `open`/`create`/`destroy`, Core integration tests |
| `src/scsi/discover.zig` | Serial/path device resolution via sysfs VPD page 80 |
| `docs/scsi.md`, `docs/hardware-checklist.md`, `docs/format/tape-v1.md`, `README.md` | Phase 1D documentation |

---

### Task 1: SCSI wire primitives — transport, CDB builders/parsers, sense parsing

**Files:**
- Create: `src/scsi/transport.zig`, `src/scsi/sense.zig`, `src/scsi/cdb.zig`
- Modify: `src/root.zig` (test imports)
- Test: `src/scsi/transport.zig`, `src/scsi/sense.zig`, `src/scsi/cdb.zig`

**Interfaces:**
- `src/scsi/transport.zig`:
```zig
pub const Status = struct { pub const good: u8 = 0x00; pub const check_condition: u8 = 0x02; pub const busy: u8 = 0x08; pub const reservation_conflict: u8 = 0x18; pub const task_set_full: u8 = 0x28; };
pub const Direction = enum { none, to_device, from_device };
pub const Error = error{ TransportFailed, Timeout };
pub const Command = struct { cdb: [16]u8 = [_]u8{0} ** 16, cdb_len: u8 = 0, direction: Direction = .none, data: []u8 = &.{}, timeout_ms: u32 = 0 };
pub const Result = struct { status: u8 = Status.good, sense: [32]u8 = [_]u8{0} ** 32, sense_len: u8 = 0, residual: i32 = 0, pub fn checkCondition(self: *const Result) bool; pub fn transferred(self: *const Result, requested: usize) usize };
pub const Transport = struct { ctx: *anyopaque, vtable: *const VTable, pub const VTable = struct { execute: *const fn (ctx: *anyopaque, cmd: *const Command, result: *Result) Error!void }, pub fn execute(self: Transport, cmd: *const Command, result: *Result) Error!void };
```
  `residual` follows SG_IO convention: `requested - actual_bytes` (0 on complete transfer); `transferred` returns `requested - residual` when `0 <= residual <= requested`, else `0`. Transport `execute` fills `result` entirely (no partial stale state).
- `src/scsi/sense.zig`:
```zig
pub const SenseKey = struct { pub const no_sense: u8 = 0x00; pub const recovered_error: u8 = 0x01; pub const not_ready: u8 = 0x02; pub const medium_error: u8 = 0x03; pub const hardware_error: u8 = 0x04; pub const illegal_request: u8 = 0x05; pub const unit_attention: u8 = 0x06; pub const data_protect: u8 = 0x07; pub const blank_check: u8 = 0x08; pub const aborted_command: u8 = 0x0B; pub const volume_overflow: u8 = 0x0D; };
pub const Sense = struct { response_code: u8, valid: bool, sense_key: u8, ili: bool, eom: bool, filemark: bool, information: u32, asc: u8, ascq: u8, pub fn parse(raw: []const u8) ?Sense; pub fn isMediumNotPresent(self: Sense) bool; pub fn isEod(self: Sense) bool; pub fn isVolumeOverflow(self: Sense) bool; };
```
  `parse`: returns `null` for zero/unrecognized response codes; fixed format (`raw[0] & 0x7F` in `{0x70, 0x71}`) needs len >= 14: `valid = raw[0]&0x80 != 0`, flags FILEMARK/EOM/ILI = bit7/6/5 of `raw[2]`, `sense_key = raw[2] & 0x0F`, `information = u32 BE raw[3..7]`, `asc = raw[12]`, `ascq = raw[13]`. Descriptor format (`0x72`/`0x73`) needs len >= 4: `sense_key = raw[1] & 0x0F`, `asc = raw[2]`, `ascq = raw[3]`, `valid=false`, flags false, information 0. `isMediumNotPresent`: key `not_ready` && asc `0x3A`. `isEod`: key `blank_check` && asc `0x00` && ascq `0x05`. `isVolumeOverflow`: key `volume_overflow` && asc `0x00` && ascq `0x02` (EOM). All integers in SCSI data/CDBs are big-endian unless noted.
- `src/scsi/cdb.zig`:
```zig
pub const Cdb = struct { bytes: [16]u8 = [_]u8{0} ** 16, len: u8 = 0 };
pub const ElementType = struct { pub const all: u8 = 0x00; pub const transport: u8 = 0x01; pub const storage: u8 = 0x02; pub const import_export: u8 = 0x03; pub const data_transfer: u8 = 0x04; };
pub fn testUnitReady() Cdb;                  // 6 bytes: 00
pub fn inquiry(evpd: bool, page_code: u8, alloc_len: u16) Cdb; // 6: 12, EVPD bit0, page, alloc BE at 3..5
pub fn rewind() Cdb;                         // 6: 01
pub fn read6(transfer_len: u24) Cdb;         // 6: 08, byte1=0 (variable, no SILI), len BE at 2..5
pub fn write6(transfer_len: u24) Cdb;        // 6: 0A, byte1=0, len BE at 2..5
pub fn spaceEod() Cdb;                       // 6: 11, byte1=0x03 (code EOD), count 0
pub fn erase6(long: bool, immediate: bool) Cdb; // 6: 19, byte1 bit1=immediate, bit0=long
pub fn locate10(logical_object: u32, immediate: bool) Cdb; // 10: 2B, byte1 bit0=imm, object BE at 3..7, byte8=partition 0
pub fn readPositionShort() Cdb;              // 10: 34, byte1=0 service action 0, allocation length 0
pub fn logSense(page_code: u8, pc: u2, alloc_len: u16) Cdb; // 10: 4D, byte2=(pc<<6)|(page&0x3F), alloc BE at 7..9
pub fn moveMedium(transport_address: u16, source: u16, destination: u16) Cdb; // 12: A5, transport 2..4, source 4..6, dest 6..8 BE
pub fn readElementStatus(voltag: bool, element_type: u8, start_address: u16, num_elements: u16, alloc_len: u16) Cdb; // 12: B8, byte1 bit4=voltag|type, start 2..4, count 4..6, alloc 7..9 BE

pub const Inquiry = struct { device_type: u8, vendor: []const u8, product: []const u8, revision: []const u8 };
pub fn parseInquiry(bytes: []const u8) error{Truncated}!Inquiry;
pub fn parseUnitSerialPage(bytes: []const u8) error{Truncated, Malformed}![]const u8;

pub const Element = struct { element_type: u8, address: u16, full: bool, svalid: bool, source_address: u16, pvoltag: ?[]u8 }; // pvoltag owned copy
pub fn parseElementStatus(allocator: std.mem.Allocator, data: []const u8) error{Truncated, Malformed, OutOfMemory}![]Element;
pub fn freeElements(allocator: std.mem.Allocator, elements: []Element) void;

pub const ReadPosition = struct { bop: bool, eop: bool, logical_object_number: u32 };
pub fn parseReadPositionShort(bytes: []const u8) error{Truncated}!ReadPosition;

pub const TapeCapacity = struct { remaining_bytes: u64, capacity_bytes: u64 };
pub fn parseTapeCapacityLog(bytes: []const u8) error{Truncated, Malformed}!TapeCapacity;
```
  Parsing rules:
  - `parseInquiry`: require len >= 36; `device_type = bytes[0] & 0x1F`; vendor `bytes[8..16]`, product `bytes[16..32]`, revision `bytes[32..36]`, each trimmed of trailing ASCII spaces (0x20) and NULs.
  - `parseUnitSerialPage`: require len >= 4, byte1 == `0x80`, page length `bytes[3]`, require `len >= 4 + page_len`; return `bytes[4..4+page_len]` trimmed of trailing spaces/NUL.
  - `parseElementStatus`: outer header 8 bytes: bytes 0-1 first element address, 2-3 number elements, bytes 5-7 24-bit byte count of report available. Pages start at offset 8; each page header 8 bytes: byte0 element type, byte1 bit7 PVolTag / bit6 AVolTag, bytes2-3 descriptor length BE, bytes5-7 24-bit descriptor byte count. Require descriptor length >= 12 when descriptors exist; require `8 + byte_count <= data.len` (else `Truncated`) and `desc_len * count <= byte_count` (`Malformed`). Descriptor prefix: address u16 BE at 0..2, flags byte2 bit0 = Full, byte9 bit7 = SValid, source address u16 BE at 10..12. If page PVolTag bit set: require desc_len >= 48; volume ID is 32 bytes at descriptor offset 12..44; trim trailing spaces/NUL and duplicate into allocator (empty after trim -> `null`). If PVolTag not set -> `null`. Element `element_type` = page type. On error free any duplicates already allocated. `freeElements` frees each non-null pvoltag then the slice.
  - `parseReadPositionShort`: require len >= 20; `bop = bytes[0] & 0x80 != 0`, `eop = bytes[0] & 0x40 != 0`, `logical_object_number = u32 BE bytes[4..8]`.
  - `parseTapeCapacityLog`: require len >= 4, page code `bytes[0] & 0x3F == 0x31` (else `Malformed`); page length = u16 BE bytes[2..4]; end = `min(len, 4+page_len)`; iterate parameters: 2-byte code, flags byte, 1-byte length at pos+3; require `pos+4+plen <= end` (else `Truncated`); parameter code `0x0001` = remaining MiB, `0x0003` = maximum MiB; both must be present with plen >= 4; read first 4 bytes u32 BE MiB value; multiply by `1_048_576` with overflow check (`Malformed` on overflow). Unknown parameters are skipped dynamically; missing required parameter -> `Malformed`.

- [ ] **Step 1: Write failing tests**

In `src/scsi/transport.zig`:
```zig
test "scsi transport: residual transfer accounting" {
    // Result{ .residual = 0 }.transferred(512) == 512; residual 100 -> 412; residual -1 or > requested -> 0;
    // checkCondition true only for status 0x02.
}
```
In `src/scsi/sense.zig`:
```zig
test "scsi sense: fixed and descriptor formats parse key, asc, flags, and information" {
    // Fixed 0x70 | valid: raw[0]=0xF0, raw[2]=0x20|0x03 (ILI + medium error), info bytes 3..6 = 0x00000123,
    // raw[12]=0x11, raw[13]=0x00 -> valid true, key 0x03, ili true, eom/filemark false, information 0x123, asc 0x11, ascq 0.
    // Fixed EOD: raw[0]=0xF0, raw[2]=0x08, raw[12]=0x00, raw[13]=0x05 -> isEod() true.
    // Fixed NOT READY 0x3A: key 0x02 asc 0x3A -> isMediumNotPresent() true.
    // Fixed VOLUME OVERFLOW: key 0x0D asc 0x00 ascq 0x02 -> isVolumeOverflow() true.
    // Descriptor 0x72: raw[1]=0x05 raw[2]=0x24 raw[3]=0x00 -> key 0x05 asc 0x24 ascq 0.
    // All-zero raw -> parse returns null; unknown response code 0x40 -> null.
}
```
In `src/scsi/cdb.zig`:
```zig
test "scsi cdb: builders emit exact CDB bytes and lengths" {
    // testUnitReady: len 6 bytes[0]=0x00.
    // inquiry(false, 0, 64): len 6, [0]=0x12, [1]=0x00, [2]=0x00, [3]=0x00, [4]=0x40, [5]=0x00.
    // inquiry(true, 0x80, 255): [1]=0x01, [2]=0x80, [3]=0x00, [4]=0xFF.
    // rewind: len 6 [0]=0x01.
    // read6(0x010203): len 6, [0]=0x08, [1]=0x00, [2..5]=0x01,0x02,0x03.
    // write6(0xFFFFFF): len 6, [0]=0x0A, [1]=0x00, [2..4]=0xFF,0xFF,0xFF.
    // spaceEod: len 6, [0]=0x11, [1]=0x03, [2..4]=0.
    // erase6(true,false): len 6 [0]=0x19 [1]=0x01; erase6(true,true): [1]=0x03; erase6(false,false): [1]=0.
    // locate10(0x11223344, false): len 10, [0]=0x2B, [1]=0x00, [2]=0, [3..7]=0x11,0x22,0x33,0x44, [8]=0; immediate true -> [1]=0x01.
    // readPositionShort: len 10, [0]=0x34, [1]=0x00, [7..9]=0.
    // logSense(0x31, 1, 256): len 10, [0]=0x4D, [1]=0x00, [2]=0x71, [3..7]=0, [7]=0x01, [8]=0x00.
    // moveMedium(1, 4096, 256): len 12, [0]=0xA5, [2..4]=0x00,0x01, [4..6]=0x10,0x00, [6..8]=0x01,0x00.
    // readElementStatus(true, 2, 0, 0, 0xFFFF): len 12, [0]=0xB8, [1]=0x12, [2..6]=0, [7]=0xFF, [8]=0xFF.
}
test "scsi cdb: inquiry and unit serial parsing trim padding and validate lengths" {
    // 36-byte inquiry with device_type 8, vendor "IBM     ", product "3573-TL         ", rev "A123" -> trimmed fields.
    // 4+len unit serial page {0,0x80,0,6,'S','E','R','1',' ',' '} -> "SER1"; wrong page code -> Malformed; short -> Truncated.
    // parseInquiry of 35 bytes -> Truncated.
}
test "scsi cdb: element status parser reads pages, descriptors, and volume tags" {
    // Build 8-byte data header + storage page (type 2, PVolTag bit 0x80, desc_len 48, 2 descriptors):
    //   desc0 addr 4096, byte2=0x01 full, byte9=0, pvoltag "T1" padded with spaces + 4 sequence/reserved bytes;
    //   desc1 addr 4097, byte2=0x00, volatile spaces -> pvoltag null.
    // Build DTE page (type 4, PVolTag, desc_len 48, 1 descriptor): addr 256, full, byte9=0x80 SValid, source 4096, pvoltag "T1".
    // parseElementStatus -> 3 elements; check types/addresses/full/svalid/source/pvoltag ("T1", null, "T1");
    // pvoltag strings do not alias input (mutating input bytes afterwards leaves copies unchanged);
    // freeElements frees cleanly (testing.allocator).
    // Malformed cases: desc_len 10 -> Malformed; page byte count beyond input -> Truncated.
}
test "scsi cdb: read position and tape capacity log parsing" {
    // 20-byte read position: byte0=0x80 (BOP), bytes4..8=0x00000007 -> bop true, eop false, object 7.
    // LOG SENSE page 0x31: [0x31, 0, 0, 20] with params (0x0002 len 4 value 9), (0x0001 len 4 value 100), (0x0003 len 4 value 400)
    //   -> remaining_bytes = 100*1048576, capacity_bytes = 400*1048576.
    // Missing 0x0003 -> Malformed; truncated parameter (page length says 20 but bytes short) -> Truncated; overflow value 0xFFFFFFFF -> Malformed.
}
```
Add `_ = @import("scsi/transport.zig"); _ = @import("scsi/sense.zig"); _ = @import("scsi/cdb.zig");` to `src/root.zig` test block.

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors for missing modules.

- [ ] **Step 3: Implement transport, sense parsing, CDB builders/parsers**

Implement exactly as above. Keep `cdb.zig` pure (no transport dependency). `parseElementStatus` owns duplicated pvoltages; `freeElements` frees them. Use `std.mem.readInt`/`std.mem.writeInt` with `.big` for wire fields.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS (existing 1A/1B/1C tests plus new tests).

- [ ] **Step 5: Commit**

```bash
git add src/scsi/transport.zig src/scsi/sense.zig src/scsi/cdb.zig src/root.zig
git commit -m "feat: add SCSI transport types, CDB builders, and sense parsing"
```

---

### Task 2: Linux SG_IO transport

**Files:**
- Create: `src/scsi/linux_sg.zig`
- Modify: `src/root.zig` (test import)
- Test: `src/scsi/linux_sg.zig`

**Interfaces:**
```zig
pub const sg_io: u32 = 0x2285;
pub const interface_id: i32 = 'S'; // 0x53
pub const SgIoHdr = extern struct {
    interface_id: i32, dxfer_direction: i32, cmd_len: u8, mx_sb_len: u8, iovec_count: u16, dxfer_len: u32,
    dxferp: ?*anyopaque, cmdp: ?[*]u8, sbp: ?[*]u8, timeout: u32, flags: u32, pack_id: i32, usr_ptr: ?*anyopaque,
    status: u8, masked_status: u8, msg_status: u8, sb_len_wr: u8, host_status: u16, driver_status: u16,
    resid: i32, duration: u32, info: u32,
};
pub const SgDevice = struct {
    io: std.Io,
    file: std.Io.File,
    default_timeout_ms: u32,
    pub fn open(io: std.Io, path: []const u8, default_timeout_ms: u32) !SgDevice;
    pub fn close(self: *SgDevice) void;
    pub fn transport(self: *SgDevice) transport.Transport;
    pub fn execute(self: *SgDevice, cmd: *const transport.Command, result: *transport.Result) transport.Error!void;
};
pub fn mapResult(hdr: *const SgIoHdr, sense_buf: *const [32]u8) transport.Error!transport.Result;
```
Rules:
- `open`: `std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write })`; return `SgDevice` (propagate standard open errors such as `FileNotFound`/`AccessDenied`). `close` closes `file` with `io`.
- `execute`: validate `1 <= cmd.cdb_len <= 16` and `cmd.data.len <= maxInt(u32)` (else `error.TransportFailed`). Zero `SgIoHdr`; set `interface_id = 'S'`, `dxfer_direction` = `-1` none / `-2` to_device / `-3` from_device, `cmd_len`, `mx_sb_len = 32`, `dxfer_len = @intCast(cmd.data.len)`, `dxferp = cmd.data.ptr` when non-empty, `cmdp` pointing at a local copy of `cmd.cdb`, `sbp` pointing at a local `[32]u8` sense buffer, `timeout = if (cmd.timeout_ms != 0) cmd.timeout_ms else self.default_timeout_ms`, `flags = 0`. Issue `const rc = std.os.linux.ioctl(self.file.handle, sg_io, @intFromPtr(&hdr));` and inspect `std.os.linux.errno(rc)`: `.SUCCESS` -> `try mapResult(&hdr, &sense_buf)`; `.TIMEDOUT` -> `error.Timeout`; anything else -> `error.TransportFailed`.
- `mapResult`: if `hdr.host_status != 0`: `host_status == 3` (DID_TIME_OUT) -> `error.Timeout`, else `error.TransportFailed`. If `hdr.status == 0 and hdr.driver_status != 0` -> `error.TransportFailed`. Otherwise build `transport.Result{ .status = hdr.status, .residual = hdr.resid, .sense_len = @intCast(@min(hdr.sb_len_wr, 32)), .sense = zero-padded copy of sense_buf[0..sense_len] }`. CHECK CONDITION (`status == 2`) with `driver_status` having the sense bit returns the Result, not an error.
- Tests:
```zig
test "linux sg: SG_IO header layout and constants match Linux x86-64" {
    // @sizeOf(SgIoHdr) == 88; offsetOf interface_id 0, dxfer_direction 4, dxfer_len 12, dxferp 16,
    // cmdp 24, sbp 32, timeout 40, flags 44, status 64, host_status 68, driver_status 70, resid 72, info 80;
    // sg_io == 0x2285; interface_id == 'S' (0x53).
}
test "linux sg: mapResult maps status, sense, residual, and transport errors" {
    // zeroed hdr status 0 host 0 driver 0 resid 5, zero sense -> Result status 0 residual 5 sense_len 0.
    // status 2, driver 8, sb_len_wr 18, sense_buf bytes 0..18 set -> Result checkCondition true, sense_len 18, sense bytes copied.
    // status 2, driver 8, sb_len_wr 40 -> sense_len clamped 32.
    // host_status 3 -> error.Timeout; host_status 4 -> error.TransportFailed.
    // status 0 driver_status 8 -> error.TransportFailed.
}
test "linux sg: opening a non-SCSI device fails cleanly and rejects invalid commands" {
    // SgDevice.open(std.testing.io, "/dev/null", 1000) succeeds (close with defer);
    // execute(testUnitReady()) -> error.TransportFailed (ioctl SG_IO ENOTTY).
    // execute with cdb_len = 0 -> error.TransportFailed.
    // expectError(error.FileNotFound, SgDevice.open(io, "/nonexistent/lto-charm-sg", 1000)).
}
```
Add `_ = @import("scsi/linux_sg.zig");` to `src/root.zig`.

- [ ] **Step 1: Write failing tests in `src/scsi/linux_sg.zig`**
- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors.

- [ ] **Step 3: Implement SG_IO transport**

Implement as above; fields/offsets must match `/usr/include/scsi/sg.h` (`sg_io_hdr`). Use `std.os.linux.ioctl` and `std.os.linux.errno(rc)` (`errno(.SUCCESS)` pattern). Do not call libc ioctl; no `@cImport`.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/scsi/linux_sg.zig src/root.zig
git commit -m "feat: add Linux SG_IO transport"
```

---

### Task 3: SCSI library and drive profiles

**Files:**
- Create: `src/scsi/profile.zig`
- Modify: `src/root.zig` (test import)
- Test: `src/scsi/profile.zig`

**Interfaces:**
```zig
pub const LibraryModel = enum { tl2000, ts3100, storeever_1_8_g2 };
pub const IoElementKind = enum { io_station, mailslot };
pub const LibraryProfile = struct {
    model: LibraryModel,
    display_name: []const u8,
    max_storage_slots: u16,
    has_io_element: bool,
    io_element_kind: IoElementKind,
};
pub const tl2000: LibraryProfile = .{ .model = .tl2000, .display_name = "Dell PowerVault TL2000", .max_storage_slots = 23, .has_io_element = true, .io_element_kind = .io_station };
pub const ts3100: LibraryProfile = .{ .model = .ts3100, .display_name = "IBM TS3100", .max_storage_slots = 22, .has_io_element = true, .io_element_kind = .io_station };
pub const storeever_1_8_g2: LibraryProfile = .{ .model = .storeever_1_8_g2, .display_name = "HPE StoreEver 1/8 G2", .max_storage_slots = 8, .has_io_element = true, .io_element_kind = .mailslot };
pub fn detectLibrary(vendor: []const u8, product: []const u8) error{UnsupportedLibrary}!LibraryProfile;

pub const DriveGeneration = enum { lto3, lto4 };
pub const DriveProfile = struct { generation: DriveGeneration, native_capacity_bytes: u64 };
pub fn detectDrive(vendor: []const u8, product: []const u8) error{UnsupportedDrive}!DriveProfile;
pub fn nativeCapacity(generation: DriveGeneration) u64;
```
Detection rules (ASCII case-insensitive substring matching; vendor/product already trimmed):
- Library: if product contains `"TL2000"` or `"PV-TL2000"` -> `tl2000`; else if product contains `"3573-TL"` and vendor contains `"DELL"` -> `tl2000`; else if product contains `"3573-TL"` -> `ts3100`; else if vendor contains `"HP"` or `"HPE"` and product contains `"1X8 G2"` or `"1/8 G2"` -> `storeever_1_8_g2`; else `error.UnsupportedLibrary`. (Product strings may be padded; detection works on trimmed input; HPE inquiry product is `"1x8 G2 AUTOLDR"`.)
- Drive: LTO-4 if product contains any of `"TD4"`, `"LTO-4"`, `"LTO4"`, `"ULTRIUM 4"`, `"ULTRIUM-4"`, `"1760"`; LTO-3 if product contains any of `"TD3"`, `"LTO-3"`, `"LTO3"`, `"ULTRIUM 3"`, `"ULTRIUM-3"`, `"920"`; else `error.UnsupportedDrive`. (IBM inquiry: `ULTRIUM-TD3`/`ULTRIUM-TD4`; HP: `Ultrium 920`/`Ultrium 1760`.) `nativeCapacity`: lto3 = `400_000_000_000`, lto4 = `800_000_000_000`.
- Tests:
```zig
test "scsi profile: detects supported libraries and drive generations" {
    // detectLibrary("IBM", "3573-TL").model == .ts3100, max_storage_slots 22, io_station;
    // detectLibrary("DELL", "PV-TL2000").model == .tl2000, max_storage_slots 23;
    // detectLibrary("DELL", "3573-TL").model == .tl2000;
    // detectLibrary("HP", "1x8 G2 AUTOLDR").model == .storeever_1_8_g2, max_storage_slots 8, mailslot;
    // detectLibrary("HPE", "1/8 G2").model == .storeever_1_8_g2;
    // detectDrive("IBM", "ULTRIUM-TD3") == lto3 / 400_000_000_000; ("IBM", "ULTRIUM-TD4") == lto4 / 800_000_000_000;
    // ("HP", "Ultrium 920") == lto3; ("HP", "Ultrium 1760") == lto4.
}
test "scsi profile: rejects unsupported library and drive models" {
    // detectLibrary("ACME", "BOX") -> error.UnsupportedLibrary;
    // detectLibrary("HPE", "MSL G3 Series") -> error.UnsupportedLibrary;
    // detectDrive("IBM", "ULTRIUM-TD2") -> error.UnsupportedDrive; detectDrive("ACME", "DRIVE") -> UnsupportedDrive.
}
```
Add `_ = @import("scsi/profile.zig");` to `src/root.zig`.

- [ ] **Step 1: Write failing tests in `src/scsi/profile.zig`**
- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors.

- [ ] **Step 3: Implement profiles and detection**

Write a small private `containsIgnoreCase(haystack, needle)` helper using `std.ascii.toLower`/`std.ascii.eqlIgnoreCase`; keep profile constants public and immutable. `max_storage_slots` is the nominal hardware maximum; library inventory discovers actual descriptors and ignores I/O elements.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/scsi/profile.zig src/root.zig
git commit -m "feat: add SCSI library and drive profiles"
```

---

### Task 4: Medium changer over Transport + fake library

**Files:**
- Create: `src/scsi/library.zig`, `src/scsi/fake.zig`
- Modify: `src/root.zig` (test imports)
- Test: `src/scsi/library.zig`

**Interfaces:**
```zig
// src/scsi/library.zig
const backend_mod = @import("../tape/backend.zig");
pub const Library = struct {
    gpa: std.mem.Allocator,
    transport: transport.Transport,
    profile: profile.LibraryProfile,
    storage_addresses: []u16 = &.{},
    drive_address: ?u16 = null,
    pub fn init(gpa: std.mem.Allocator, transport: transport.Transport) !Library;
    pub fn deinit(self: *Library) void;
    pub fn inventory(self: *Library, allocator: std.mem.Allocator) backend_mod.Error!backend_mod.Inventory;
    pub fn load(self: *Library, slot: u32) backend_mod.Error!void;
    pub fn unload(self: *Library) backend_mod.Error!void;
};
// src/scsi/fake.zig
pub const FakeModel = enum { tl2000, ts3100, storeever_1_8_g2 };
pub const FakeOptions = struct {
    model: FakeModel = .tl2000,
    slots: []const ?[]const u8 = &.{}, // index 0 = slot 1; null empty, "" present unlabelled, else barcode
    capacity_bytes: u64 = 8 * 1024 * 1024, // multiple of 1 MiB
    initial_loaded_slot: ?u32 = null,
    changer_vendor: ?[]const u8 = null,
    changer_product: ?[]const u8 = null,
    drive_vendor: []const u8 = "IBM",
    drive_product: []const u8 = "ULTRIUM-TD4",
    serial: []const u8 = "FAKE0001",
};
pub const FakeLibrary = struct {
    gpa: std.mem.Allocator,
    slots: []FakeSlot, // barcode/presence (+ blocks added in Task 5)
    loaded_slot: ?u32,
    position: usize,
    capacity_bytes: u64,
    fail_next_move: bool = false,
    fail_next_read_element: bool = false,
    fail_log_sense: bool = false,
    pub fn init(gpa: std.mem.Allocator, options: FakeOptions) !FakeLibrary;
    pub fn deinit(self: *FakeLibrary) void;
    pub fn changerTransport(self: *FakeLibrary) transport.Transport;
    // driveTransport/appendRawBlock added in Task 5
};
```
Library rules:
- `init`: issue standard INQUIRY (`cdb.inquiry(false, 0, 64)`; data buffer 64 bytes) via transport; transport error/CHECK CONDITION/non-GOOD -> `error.ReadFailed`; parse inquiry (failure -> `ReadFailed`); require `device_type == 8` (else `ReadFailed`); `profile.detectLibrary(vendor, product)` (unsupported -> `error.UnsupportedLibrary`). `deinit` frees `storage_addresses` with gpa.
- Internal `readElements(element_type)` helper: allocate 65_535-byte data buffer with `gpa`; send `cdb.readElementStatus(true, element_type, 0, 0, 0xFFFF)` direction `.from_device`; map transport/CHECK CONDITION/non-GOOD to `ReadFailed`; `len = result.transferred(buf.len)`; call `cdb.parseElementStatus(gpa, buf[0..len])` (parse errors -> `ReadFailed`), free buffer, return elements (caller frees with `cdb.freeElements`).
- `inventory(allocator)`:
  1. `storage = readElements(cdb.ElementType.storage)`; free with `defer`; if `storage.len == 0` or `storage.len > 64` -> `ReadFailed`.
  2. Replace `storage_addresses` with a new `gpa.alloc(u16, storage.len)` of descriptor addresses in order (on alloc failure -> `ReadFailed`); free old slice. Slot numbers are index+1 (stable physical order).
  3. Allocate `slots` with `allocator` (`SlotStatus` each): `slot = i+1`, `present = el.full`, `barcode = if (el.full) duplicate(el.pvoltag) if non-null non-empty else null`. Duplicate failure cleans up already-duplicated barcodes + slots -> `ReadFailed`.
  4. `dtes = readElements(cdb.ElementType.data_transfer)`; free with `defer`; find element with lowest `address`; if none -> clean up slots -> `ReadFailed`; set `drive_address = chosen.address`. `loaded_slot = null`.
  5. If `chosen.full`: require `chosen.svalid`; find storage slot index `i` with `storage_addresses[i] == chosen.source_address` (if missing -> clean up slots -> `ReadFailed`); force `slots[i].present = true`; if `chosen.pvoltag` is present and non-empty, free any existing barcode and duplicate it (on failure cleanup -> `ReadFailed`); set `loaded_slot = i+1`. (If DTE has no PVolTag, slot stays present with existing/null barcode; engine treats it safely.)
  6. Return `backend_mod.Inventory{ .slots = slots, .loaded_slot = loaded_slot }`. `inventory` does not read element type 3, so I/O stations/mailslots never appear as slots.
- `load(slot)`: call `inventory(self.gpa)` (free with defer); map its errors directly. If `slot == 0 or slot > inv.slots.len` -> `error.InvalidSlot`; if `inv.loaded_slot != null` -> `error.DriveOccupied`; if `!inv.slots[slot-1].present` -> `error.SlotEmpty`; issue `cdb.moveMedium(0, storage_addresses[slot-1], drive_address.?)` (direction `.none`); transport error, CHECK CONDITION, or status != GOOD -> `error.LoadFailed`.
- `unload()`: call `inventory(self.gpa)` (free with defer); if `inv.loaded_slot == null` -> `error.DriveEmpty`; issue `cdb.moveMedium(0, drive_address.?, storage_addresses[inv.loaded_slot.? - 1])`; failures -> `error.UnloadFailed`.
- `FakeLibrary` (changer portion):
  - Owns copies of slot barcodes; element addresses by model: tl2000/ts3100: transport 1, I/O 16, drive 256, storage base 4096; storeever_1_8_g2: transport 0, mailslot 1000, drive 1, storage base 1001. Default inquiry strings: tl2000 `"DELL"`/`"TL2000"`; ts3100 `"IBM"`/`"3573-TL"`; storeever `"HP"`/`"1x8 G2 AUTOLDR"` (overridable via options). VPD page 0x80 returns `serial` for either role.
  - `changerTransport` implements `transport.VTable` for read-only `execute`: INQUIRY standard (device type 8, vendor/product, rev "0001") and VPD 0x80 (`[0,0x80,0, len, serial...]`); READ ELEMENT STATUS for types 2 (storage), 3 (I/O/mailslot, one empty descriptor), 4 (DTE): build response with outer 8-byte header (first element addr, element count, 24-bit byte count) + one page with page header (`type`, `0x80` if voltag else 0, desc_len 48 if voltag else 12, 24-bit desc byte count) and descriptors. Storage descriptor full = `slot present && loaded_slot != i+1`; PVolTag = barcode when full and barcode non-empty; DTE descriptor full = `loaded_slot != null`, SValid/source = loaded slot's storage address, PVolTag = loaded slot barcode when non-null non-empty; copy `min(response.len, alloc_len)` into `cmd.data`, set `result.status = GOOD`, `residual = data.len - copied`, zero sense. `fail_next_read_element` -> clear flag, return CHECK CONDITION status 2 with fixed sense key `0x05` ASC `0x24` ASCQ `0`. MOVE MEDIUM: parse addresses; `fail_next_move` -> clear flag + CHECK CONDITION key 0x05 ASC 0x21 ASCQ 0; validate load (source storage addr, dest drive addr, drive empty, slot present) -> `loaded_slot = slot`, `position = 0`; validate unload (source drive addr, dest storage addr of loaded slot, drive full) -> `loaded_slot = null`, `position = 0`; anything else -> CHECK CONDITION key 0x05 ASC 0x21 ASCQ 0. Other opcodes -> CHECK CONDITION key 0x05 ASC 0x20 ASCQ 0 (invalid command).
  - `FakeSlot`: barcode copy, present flag; Task 5 adds `blocks: std.ArrayList([]u8)`.
- Tests in `src/scsi/library.zig` (heap-allocate `FakeLibrary` for stable transport ctx; `std.testing.allocator`):
```zig
test "scsi library: inventory reports slots, barcodes, and loaded-drive overlay" {
    // FakeLibrary tl2000 slots .{ "T1", null, "", "T4" }; Library.init(alloc, fake.changerTransport()).
    // inventory: 4 slots; slot1 present "T1"; slot2 absent; slot3 present barcode null; slot4 present "T4"; loaded_slot null.
    // load(1) -> fake.loaded_slot == 1; inventory -> loaded_slot == 1, slot1 present "T1", 4 slots.
    // unload() -> fake.loaded_slot == null; inventory -> loaded_slot null, slot1 present "T1".
    // errors: load(0)/load(99) InvalidSlot; load(2) SlotEmpty; load(1) ok; load(4) DriveOccupied; unload ok; second unload DriveEmpty.
}
test "scsi library: profiles, io element exclusion, and changer error mapping" {
    // HPE fake storeever_1_8_g2 slots .{ "A", "B" } -> profile.model storeever_1_8_g2, inventory 2 slots (mailslot excluded), barcodes A/B.
    // TS3100 fake slots .{ "X" } -> profile.model ts3100, load(1)/unload() work.
    // unsupported changer_vendor "ACME"/product "BOX" -> Library.init error.UnsupportedLibrary.
    // fake.fail_next_move = true -> Library.load(1) error.LoadFailed (and flag cleared).
    // fake.fail_next_read_element = true -> Library.inventory(alloc) error.ReadFailed.
}
```
Add `_ = @import("scsi/library.zig"); _ = @import("scsi/fake.zig");` to `src/root.zig`.

- [ ] **Step 1: Write failing tests in `src/scsi/library.zig` (and `fake.zig` skeleton needed to compile them)**
- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors or assertion failures.

- [ ] **Step 3: Implement `FakeLibrary` changer role and `Library`**

Implement as above. Map every transport error to the operation's backend error (`ReadFailed`/`LoadFailed`/`UnloadFailed`). Ensure `Inventory.deinit(allocator)` is called with the same allocator passed to `inventory`.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/scsi/library.zig src/scsi/fake.zig src/root.zig
git commit -m "feat: add SCSI medium changer backend and fake changer"
```

---

### Task 5: LTO drive over Transport (block-framed records) + fake drive

**Files:**
- Create: `src/scsi/drive.zig`
- Modify: `src/scsi/fake.zig` (drive role, tape blocks, test helpers)
- Modify: `src/root.zig` (test import)
- Test: `src/scsi/drive.zig`

**Interfaces:**
```zig
// src/scsi/drive.zig
const backend_mod = @import("../tape/backend.zig");
pub const Options = struct {
    max_block_bytes: usize = 1024 * 1024,             // 4..=0xFF_FFFF (SCSI READ/WRITE(6) 24-bit length limit)
    max_record_bytes: usize = 64 * 1024 * 1024 + 4096, // <= maxInt(u32)
    timeout_ms: u32 = 60_000,
    erase_timeout_ms: u32 = 4 * 60 * 60 * 1000,
};
pub const Drive = struct {
    gpa: std.mem.Allocator,
    transport: transport.Transport,
    profile: profile.DriveProfile,
    options: Options,
    position_valid: bool = false,
    next_block: u64 = 0,
    pub fn init(gpa: std.mem.Allocator, transport: transport.Transport, options: Options) !Drive;
    pub fn deinit(self: *Drive) void;
    pub fn invalidatePosition(self: *Drive) void;
    pub fn erase(self: *Drive) backend_mod.Error!void;
    pub fn writeRecord(self: *Drive, bytes: []const u8) backend_mod.Error!u64;
    pub fn readRecordAt(self: *Drive, allocator: std.mem.Allocator, offset: u64) backend_mod.Error![]u8;
    pub fn capacityBytes(self: *Drive) backend_mod.Error!u64;
    pub fn remainingBytes(self: *Drive) backend_mod.Error!u64;
};
```
`src/scsi/fake.zig` additions:
```zig
// FakeSlot gains: blocks: std.ArrayList([]u8) (unmanaged, allocated with gpa; each block owned copy)
// FakeLibrary gains:
pub fn driveTransport(self: *FakeLibrary) transport.Transport;
pub fn appendRawBlock(self: *FakeLibrary, slot: u32, bytes: []const u8) !void; // appends a physical block to slot tape
// FakeLibrary public fields loaded_slot and position remain directly settable by tests.
```
Drive rules:
- `init`: validate options first (`max_block_bytes` in `4..=0xFF_FFFF`, `max_record_bytes` in `4..=maxInt(u32)`, else `error.InvalidOptions`). Issue standard INQUIRY (64-byte buffer; transport/CHECK CONDITION/non-GOOD/parse failure -> `error.ReadFailed`; device_type must be 1 else `error.ReadFailed`); `profile.detectDrive(vendor, product)` (unsupported -> `error.UnsupportedDrive`). `deinit` no-op (no heap fields); `invalidatePosition` sets `position_valid = false` (called by `ScsiBackend` on load/unload and after reads).
- `writeRecord(bytes)`:
  1. If `bytes.len == 0` or `bytes.len > options.max_record_bytes` -> `error.WriteFailed`.
  2. If `!position_valid`: issue `SPACE(6)` EOD (code 3) (maps NOT READY -> `DriveEmpty`, other failure -> `WriteFailed`), then `READ POSITION` short form into 20-byte buffer; on GOOD parse `logical_object_number`; set `next_block = obj`, `position_valid = true` (errors: NOT READY -> DriveEmpty; other -> WriteFailed).
  3. Framing: block size `B = options.max_block_bytes`. Framed byte stream = `[u32 LE bytes.len]` followed by `bytes` (total `4 + bytes.len`). Split into `K = (4 + bytes.len + B - 1) / B` SCSI physical blocks: block 0 = first `min(B, 4+len)` bytes (prefix included), subsequent blocks = next `min(B, remaining)` bytes. Each block length `<= B <= 0xFFFFFF`.
  4. For each block: `WRITE(6)` with `@intCast(block.len)`, direction `.to_device`, data = block slice; check: transport error -> `WriteFailed`; CHECK CONDITION -> parse sense: `isMediumNotPresent()` -> `DriveEmpty`; `isVolumeOverflow()` or ASC/ASCQ `0x0002` with key `no_sense`/`volume_overflow` -> `TapeFull`; else `WriteFailed`; non-GOOD status -> `WriteFailed`; GOOD requires `residual == 0` else `WriteFailed`.
  5. If any block fails, set `position_valid = false` and return the mapped error. On success: `offset = next_block; next_block += K; position_valid = true; return offset;` (offset = zero-based SCSI physical block index of the record's first block).
- `readRecordAt(allocator, offset)`:
  1. If `offset > maxInt(u32)` -> `error.RecordNotFound`.
  2. `LOCATE(10)` logical object = `@intCast(offset)` (immediate false); transport error -> `ReadFailed`; NOT READY -> `DriveEmpty`; CHECK CONDITION: `isMediumNotPresent()` -> `DriveEmpty`, `isEod()` -> `RecordNotFound`, else `ReadFailed`; non-GOOD -> `ReadFailed`. Set `position_valid = false`.
  3. Read first block: allocate scratch `B` bytes via `allocator` (alloc failure -> `ReadFailed`), `READ(6)` transfer len `@intCast(B)`, direction `.from_device`. Handle status: transport -> `ReadFailed`; NOT READY -> `DriveEmpty`; CHECK CONDITION `isEod()` -> `RecordNotFound`, else `ReadFailed`; GOOD: `got = result.transferred(B)` (validate `got > 0`, else `ReadFailed`/`CorruptRecord`; if `got < 4` -> `CorruptRecord`).
  4. `total_len = std.mem.readInt(u32, scratch[0..4], .little)`; require `total_len >= 1 and total_len <= options.max_record_bytes` else `CorruptRecord`. Allocate result `out = allocator.alloc(u8, total_len)` (failure -> `ReadFailed`; on any later error free out). Copy `min(got - 4, total_len)` bytes from `scratch[4..got]` to `out[0..]`; `copied` count; `expected_first_total = 4 + total_len`; expected block count `K = (expected_first_total + B - 1)/B`; expected first block len `min(B, expected_first_total)`; if `got != expected first block len` -> `CorruptRecord` (truncated/extra first block). For remaining blocks while `copied < total_len`: `READ(6)` `B` bytes; on GOOD `got = result.transferred(B)`; expected len for this block = `min(B, total_len - copied)`? Wait continuation blocks contain raw record bytes; expected block len = `min(B, total_len - copied)` (since each continuation block carries at most B record bytes). If `got != expected` -> `CorruptRecord`; copy `got` bytes; on CHECK CONDITION `isEod()` or other -> free out, return `CorruptRecord` (truncated) or DriveEmpty? Choose: a truncated multi-block record (EOD early) -> `CorruptRecord`; NOT READY -> `DriveEmpty`; other check condition -> `ReadFailed`. Transport error -> free out, `ReadFailed`.
  5. On success return `out` (caller frees). `position_valid` stays false (subsequent write re-seeks EOD).
  Note: framing block 0 holds 4-byte prefix + data; continuation blocks hold raw data. This is equivalent to splitting the `[u32 len][record]` byte stream into `B`-byte blocks, so record start block offsets and `K` match `writeRecord`.
- `erase()`: issue `REWIND` (NOT READY -> DriveEmpty; other failure -> EraseFailed); `ERASE(6)` with `long=true, immediate=false` and `timeout_ms = options.erase_timeout_ms` (NOT READY -> DriveEmpty; other failure -> EraseFailed); `REWIND` again (failure -> EraseFailed). On success set `position_valid = true; next_block = 0;` (tape is at BOP object 0 with no records).
- `capacityBytes()`: buffer 256 bytes; `LOG SENSE` page `0x31`, `pc = 1`, `alloc_len = 256`, direction `.from_device`; transport -> `ReadFailed`; NOT READY -> `DriveEmpty`; CHECK CONDITION with sense key `illegal_request` -> return `profile.native_capacity_bytes`; other CHECK CONDITION/non-GOOD -> `ReadFailed`; GOOD: `len = result.transferred(256)`, parse `cdb.parseTapeCapacityLog(buf[0..len])` (failure -> `ReadFailed`), return `capacity_bytes`.
- `remainingBytes()`: same `LOG SENSE` command; NOT READY -> `DriveEmpty`; any CHECK CONDITION/transport/parse failure -> `ReadFailed`; GOOD -> parsed `remaining_bytes`.
- Fake drive role additions (`fake.zig`):
  - Each `FakeSlot` owns `blocks: std.ArrayList([]u8)`. `position` is current logical block index in the loaded tape (0 at BOP). `initial_loaded_slot` if set must be a valid present slot (init sets `loaded_slot` and `position = 0`; loaded slot's storage descriptor reports empty and DTE reports full).
  - `driveTransport` INQUIRY returns device type 1 with configured drive vendor/product, VPD 0x80 serial page. All drive commands require `loaded_slot != null`; otherwise return CHECK CONDITION status 2 with fixed sense key `not_ready` (0x02), ASC `0x3A`, ASCQ `0` (medium not present); set result residual appropriately for data-in commands (0 or requested? Drive maps on status first, residual ignored).
  - `WRITE(6)` (opcode 0x0A): length = 24-bit BE CDB bytes 2..5; data must be `length` bytes; if `cmd.data.len < length` -> TransportFailed? (fake assert; tests pass exact). Used bytes = sum of existing block lengths in loaded slot + length; if `used + length > capacity_bytes` -> CHECK CONDITION key 0x0D (volume_overflow), ASC `0x00`, ASCQ `0x02`; position unchanged. Otherwise append copy of `data[0..length]` as next block: truncate slot blocks to `position` first (if position < blocks.len discard tail), append block, `position++`, result GOOD residual 0.
  - `READ(6)` (0x08): length = 24-bit BE CDB bytes 2..5 = buffer size; if `position >= blocks.len` -> CHECK CONDITION key 0x08 (blank_check), ASC 0x00, ASCQ 0x05 (EOD); else block = blocks[position]; if `block.len > cmd.data.len` -> CHECK CONDITION sense with ILI (key 0x00, fixed sense byte0 valid 0xF0/byte2 0x20, info = requested - block.len), residual = requested - block.len (negative allowed? keep simple; not exercised); else copy block to `cmd.data[0..block.len]`, set `result.residual = @intCast(cmd.data.len - block.len)`, `position++`, status GOOD.
  - `LOCATE(10)` (0x2B): object = u32 BE bytes3..7; if object > blocks.len -> CHECK CONDITION key 0x08 blank_check ASC 0x00 ASCQ 0x05; else `position = object`, status GOOD.
  - `SPACE(6)` (0x11): code = cdb byte1 & 0x07; if code == 3 (EOD) `position = blocks.len`, status GOOD; if code == 0 blocks: count signed 24-bit BE bytes2..5; clamp position +/- count into `[0, blocks.len]` (saturating), status GOOD; other codes -> CHECK CONDITION key 0x05 ASC 0x24 ASCQ 0x00.
  - `REWIND` (0x01): `position = 0`, GOOD.
  - `READ POSITION` short (0x34, service action byte1 low 5 bits == 0): 20-byte response: byte0 = 0x80 if `position == 0` else 0, byte1 = 0, bytes4..8 = u32 BE `position`, bytes8..12 = same, rest 0; copy to data buffer, residual = data.len - 20, GOOD.
  - `ERASE(6)` (0x19): if `long` bit (cdb[1] & 1) == 0 -> CHECK CONDITION key 0x05 ASC 0x24 ASCQ 0x00; else free all blocks of loaded slot, clear list, `position = 0`, GOOD.
  - `LOG SENSE` (0x4D): validate page code (`cdb[2] & 0x3F == 0x31`); if `fail_log_sense` -> CHECK CONDITION key 0x05 ASC 0x24 ASCQ 0x00; else max_mib = capacity_bytes / 1_048_576; used = sum(blocks lengths); remaining = capacity_bytes > used ? capacity_bytes - used : 0; remaining_mib = remaining / 1_048_576; response = page header `[0x31, 0, page_len_hi, page_len_lo]` + params: (code 0x0002, flags 0, len 4, value 0), (code 0x0001, flags 0, len 4, remaining_mib u32 BE), (code 0x0003, flags 0, len 4, max_mib u32 BE); copy min(response.len, cmd.data.len), residual = data.len - copied, GOOD.
  - `appendRawBlock(slot, bytes)`: append copy to `slots[slot-1].blocks` (error if slot invalid) without touching `position`; tests use it to inject corrupt physical blocks after clearing/rewinding (`fake.position = 0`).
- Tests in `src/scsi/drive.zig`:
```zig
test "scsi drive: framing splits large records across SCSI blocks and reads them back" {
    // FakeLibrary model tl2000, slots .{"T1"}, capacity 16 MiB, initial_loaded_slot 1;
    // Drive.init(alloc, fake.driveTransport(), .{ .max_block_bytes = 256, .max_record_bytes = 4096 });
    // writeRecord("short") == 0; writeRecord(600-byte pattern where byte i = i % 251 + 1) == 1 (4+600=604 -> 3 blocks: 256,256,92);
    // writeRecord("tail") == 4; readRecordAt(0) == "short"; readRecordAt(1) == 600 pattern; readRecordAt(4) == "tail";
    // readRecordAt(5) and readRecordAt(999) -> RecordNotFound.
    // New Drive over same fake (simulating reopen; fake.position = 0): readRecordAt(1) still returns pattern;
    // writeRecord("more") seeks EOD and returns offset 5.
    // erase(): remainingBytes resets; writeRecord("x") == 0; readRecordAt(0) == "x".
}
test "scsi drive: capacity, remaining capacity, and log-sense fallback" {
    // Fake capacity 8 MiB, max_block_bytes 1 MiB, max_record_bytes 2 MiB, loaded slot 1:
    // capacityBytes() == 8*1048576; remainingBytes() == 8*1048576;
    // writeRecord(record of 1048576 - 4 bytes) => framed 1048576 => 1 block; remainingBytes() == 7*1048576;
    // fake.fail_log_sense = true -> capacityBytes() == 800_000_000_000 (LTO-4 native fallback), remainingBytes() -> ReadFailed.
    // Empty drive (no loaded slot): Drive.init succeeds; capacityBytes/remainingBytes/erase/writeRecord/readRecordAt -> DriveEmpty.
}
test "scsi drive: full tape, corrupt framing, and option validation" {
    // Options validation: max_block_bytes 0, 3, 0x1000000 -> error.InvalidOptions; max_record_bytes 0 or 0x1_0000_0000 -> InvalidOptions.
    // Capacity 1 MiB, max_block_bytes 256 KiB, max_record_bytes 2 MiB, loaded slot:
    // Drive writes a 0.5 MiB record ok; remainingBytes() == 0 (floor MiB);
    // second 0.5 MiB write -> error.TapeFull (fake VOLUME OVERFLOW); readRecordAt(0) still returns the first record.
    // Record > max_record_bytes -> WriteFailed.
    // Corrupt framing (max_block_bytes 256, max_record_bytes 4096, fresh fake slot1, fake.position = 0):
    // appendRawBlock(1, &[_]u8{1,2}) (short block <4) -> readRecordAt(0) -> CorruptRecord.
    // appendRawBlock(1, 256-byte block whose first 4 bytes are LE 300) -> first block ok, continuation READ hits EOD -> CorruptRecord.
    // appendRawBlock(1, 4-byte block with LE 0x7FFFFFFF, followed by no data) -> CorruptRecord (prefix exceeds max_record_bytes / block mismatch).
    // appendRawBlock(1, 4-byte block with LE 2) -> CorruptRecord (first block length 4 != expected 6).
}
```
Add `_ = @import("scsi/drive.zig");` to `src/root.zig` (fake already imported).

- [ ] **Step 1: Write failing tests in `src/scsi/drive.zig`, extend `fake.zig` drive role**
- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors or assertion failures.

- [ ] **Step 3: Implement Drive and fake drive role**

Implement as above. Note `WRITE(6)`/`READ(6)` transfer length is a 24-bit BE field; use `@intCast` after validation. `LOCATE(10)` logical object is a 32-bit BE field. `LOG SENSE` is 10 bytes with page/PC in byte 2 and allocation length at bytes 7-8 BE. Map transport errors per operation; never leak buffers on error/alloc failure.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/scsi/drive.zig src/scsi/fake.zig src/root.zig
git commit -m "feat: add SCSI LTO drive backend with block-framed records"
```

---

### Task 6: `ScsiBackend` TapeBackend adapter and Core integration

**Files:**
- Create: `src/scsi/backend.zig`
- Modify: `src/root.zig` (test import)
- Test: `src/scsi/backend.zig`

**Interfaces:**
```zig
pub const OpenOptions = struct {
    library_path: []const u8,
    drive_path: []const u8,
    timeout_ms: u32 = 60_000,
    erase_timeout_ms: u32 = 4 * 60 * 60 * 1000,
    max_block_bytes: usize = 1024 * 1024,
    max_record_bytes: usize = 64 * 1024 * 1024 + 4096,
};
pub const ScsiBackend = struct {
    gpa: std.mem.Allocator,
    library: Library,
    drive: Drive,
    library_sg: ?*linux_sg.SgDevice = null,
    drive_sg: ?*linux_sg.SgDevice = null,
    pub fn open(io: std.Io, gpa: std.mem.Allocator, options: OpenOptions) !*ScsiBackend;
    pub fn create(gpa: std.mem.Allocator, library: Library, drive: Drive) !*ScsiBackend;
    pub fn destroy(self: *ScsiBackend) void;
    pub fn backend(self: *ScsiBackend) TapeBackend;
};
```
Rules:
- `create(gpa, library, drive)`: heap-allocates `ScsiBackend` via `gpa.create`, stores `gpa`, `library`, `drive`, owned SG pointers null, returns pointer. `destroy`: `library.deinit()`, `drive.deinit()`, close+destroy owned `library_sg`/`drive_sg` (if non-null), then `gpa.destroy(self)`.
- `open(io, gpa, options)`: allocate `SgDevice` pointers with `gpa.create`, `SgDevice.open(io, path, options.timeout_ms)` for library then drive; `Library.init(gpa, library_sg.transport())`; `Drive.init(gpa, drive_sg.transport(), .{ .max_block_bytes = options.max_block_bytes, .max_record_bytes = options.max_record_bytes, .timeout_ms = options.timeout_ms, .erase_timeout_ms = options.erase_timeout_ms })`; allocate `ScsiBackend` with owned device pointers; on any error close/destroy devices, deinit library/drive, free allocations (testing.allocator leak check covers error paths). Invalid drive options surface as `error.InvalidOptions` (from `Drive.init`); open failures propagate std errors (`error.FileNotFound`, etc.).
- `backend()` returns `TapeBackend{ .ctx = self, .vtable = &vtable }` where vtable delegates:
  - `inventory(ctx, allocator)` -> `self.library.inventory(allocator)`
  - `load(ctx, slot)` -> `try self.library.load(slot); self.drive.invalidatePosition();`
  - `unload(ctx)` -> `try self.library.unload(); self.drive.invalidatePosition();`
  - `erase`, `writeRecord`, `readRecordAt`, `capacityBytes`, `remainingBytes` -> corresponding `self.drive` methods.
- Tests:
```zig
test "scsi backend: Core seal, tape swap, and recall round-trip through fake SCSI library" {
    // temp index.db + staging via test_support.tmpPath; FakeLibrary tl2000 slots .{"T1","T2"}, capacity 8 MiB;
    // heap fake; Library.init(alloc, fake.changerTransport()); Drive.init(alloc, fake.driveTransport(), .{ .max_block_bytes = 64*1024, .max_record_bytes = 1024*1024 });
    // scsi = try ScsiBackend.create(alloc, library, drive); defer scsi.destroy();
    // Core.open(io, alloc, .{ .index_path, .staging_root, .now_ns = 1000, .tape_backend = scsi.backend(), .tape_policy = .{ .chunk_target_bytes = 64*1024, .seal_idle_ns = 100 } });
    // core.initializeTape("T1", 1001); listTapes: T1 blank, capacity_bytes == 8 MiB; fake.loaded_slot == 1.
    // createFile(ROOT_ID, "a", 0o644, 1000, 1000, 1100); write 200_000 bytes pattern (byte i = i % 251 + 1) at offset 0;
    // requestJob(.seal_pressure, null, 2000); runPendingJobs(2000, 10) == 1; stagingUsageBytes() == 0;
    // version state archived; listTapes T1 used_bytes > 0.
    // core.initializeTape("T2", 3000): T2 blank; fake.loaded_slot == 2 (T1 unloaded).
    // readFile(id, 0, out[200_000], 4000) == 200_000 and bytes match pattern (recall swaps back to T1).
    // cleanup: core.close(); scsi.destroy(); fake.deinit(); alloc.destroy(fake); tmp.cleanup(); free paths.
}
test "scsi backend: open fails cleanly for missing device paths" {
    // ScsiBackend.open(std.testing.io, alloc, .{ .library_path = "/nonexistent/lto-charm-sg0", .drive_path = "/nonexistent/lto-charm-sg1" })
    // -> error.FileNotFound (no leaks under std.testing.allocator).
}
```
Add `_ = @import("scsi/backend.zig");` to `src/root.zig`.

- [ ] **Step 1: Write failing tests in `src/scsi/backend.zig`**
- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors.

- [ ] **Step 3: Implement `ScsiBackend`**

Implement as above; use existing `src/tape/backend.zig` vtable. Use `@ptrCast(@alignCast(ctx))` in vtable wrappers. Ensure `TapeEngine`/Core tests interact through the real vtable and `Core` triggers library load/unload on tape swap.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS (all existing + new; no leaks).

- [ ] **Step 5: Commit**

```bash
git add src/scsi/backend.zig src/root.zig
git commit -m "feat: add ScsiBackend TapeBackend adapter with Core integration"
```

---

### Task 7: Stable serial-based device discovery

**Files:**
- Create: `src/scsi/discover.zig`
- Modify: `src/root.zig` (test import)
- Test: `src/scsi/discover.zig`

**Interfaces:**
```zig
pub const DeviceSelector = union(enum) { path: []const u8, serial: []const u8 };
pub const ResolveOptions = struct { sysfs_root: []const u8 = "/sys", dev_root: []const u8 = "/dev" };
pub fn resolve(io: std.Io, allocator: std.mem.Allocator, selector: DeviceSelector, options: ResolveOptions) error{ DeviceNotFound, SysfsUnavailable, OutOfMemory }![]u8;
pub fn listGenericDevices(io: std.Io, allocator: std.mem.Allocator, options: ResolveOptions) error{ SysfsUnavailable, OutOfMemory }![][]u8;
pub fn freeDevicePaths(allocator: std.mem.Allocator, paths: [][]u8) void;
```
Rules:
- `listGenericDevices`: open directory `<sysfs_root>/class/scsi_generic` (any open/iterate failure -> `error.SysfsUnavailable`); collect entry names beginning with `"sg"`; build each path with `std.fs.path.join(allocator, &.{ options.dev_root, name })`; sort paths lexicographically ascending; return owned slice of owned path strings. Free on error/`freeDevicePaths` frees each path then slice.
- `resolve`: `.path => return allocator.dupe(u8, path)`. `.serial =>` iterate entries of `<sysfs_root>/class/scsi_generic` (same error mapping `SysfsUnavailable`): for each entry name starting with `"sg"`, build sysfs page path `<sysfs_root>/class/scsi_generic/<name>/device/vpd_pg80` (use `std.fs.path.join` with allocator; free per iteration), open/read the file (read up to 1024 bytes; any open/read error -> skip candidate); `cdb.parseUnitSerialPage(bytes)` (failure -> skip); compare trimmed serial with `selector.serial` using exact `std.mem.eql`; on match return `std.fs.path.join(allocator, &.{ options.dev_root, name })`. No match -> `error.DeviceNotFound`.
- Tests (create a fake sysfs tree in a temp dir using `std.Io.Dir` createDirPath/openFile/read APIs; use `test_support.tmpPath` for absolute root):
```zig
test "scsi discover: resolves serial through sysfs vpd page 80 and handles paths" {
    // fake sysfs: class/scsi_generic/sg0/device/vpd_pg80 = {0,0x80,0,4,'S','E','R','0'};
    //            class/scsi_generic/sg1/device/vpd_pg80 = {0,0x80,0,4,'S','E','R','1'};
    //            class/scsi_generic/sg2/ (no device/vpd_pg80 file); class/scsi_generic/notsg/ ignored.
    // resolve(.serial = "SER1", .{ .sysfs_root = root, .dev_root = "/dev" }) -> "/dev/sg1"; free with allocator.
    // resolve(.serial = "MISSING") -> error.DeviceNotFound.
    // resolve(.path = "/dev/disk/by-path/pci-0000:00:1f.2-scsi-0:0:0:0") -> duplicate of that string.
}
test "scsi discover: lists generic devices sorted and reports missing sysfs" {
    // listGenericDevices(fake root, dev_root "/dev") -> {"/dev/sg0", "/dev/sg1", "/dev/sg2"} sorted; freeDevicePaths frees.
    // options sysfs_root = "/nonexistent/lto-charm-sysfs" -> error.SysfsUnavailable for resolve and list.
}
```
Add `_ = @import("scsi/discover.zig");` to `src/root.zig`.

- [ ] **Step 1: Write failing tests in `src/scsi/discover.zig`**
- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test`
Expected: FAIL / compile errors.

- [ ] **Step 3: Implement discovery**

Use `std.Io.Dir` iteration (`openDir`, `iterate`) and `std.Io.File` read APIs (read docs in `/home/jpfeiff/ai/references/zig` if unsure); avoid deprecated `std.fs.cwd()`. Ensure directory iterator is deinit'ed and every allocated path freed on all paths.

- [ ] **Step 4: Run tests and verify they pass**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/scsi/discover.zig src/root.zig
git commit -m "feat: add serial-based SCSI device discovery"
```

---

### Task 8: SCSI docs, hardware checklist, README, and final verification

**Files:**
- Create: `docs/scsi.md`, `docs/hardware-checklist.md`
- Modify: `docs/format/tape-v1.md`, `README.md`
- Test: full suite (no new tests required)

**Interfaces:** consumes all Phase 1D code; produces documentation.

- [ ] **Step 1: Write `docs/scsi.md`**

Read the actual code before writing; document accurately:
- Architecture: `Transport`/`Command`/`Result`, `cdb`/`sense`, `linux_sg.SgDevice` SG_IO, `Library` (changer), `Drive` (LTO), `ScsiBackend` (`TapeBackend` adapter), `Core`/`TapeEngine` integration, `discover`.
- Device identity: `DeviceSelector.path` vs `.serial`; serial resolution via `/sys/class/scsi_generic/sg*/device/vpd_pg80`; direct paths should be stable symlinks; no reliance on `/dev/sgN` numbering; example serial discovery flow.
- Supported hardware: LTO-3/LTO-4 drives; Dell PowerVault TL2000, IBM TS3100, HPE StoreEver 1/8 G2; per-model profiles (max storage slots, I/O station vs mailslot, I/O/mailslot elements excluded from `TapeBackend` slots); inquiry string matching rules; unknown models rejected.
- Changer protocol/semantics: `INQUIRY`, `READ ELEMENT STATUS` (VolTag, storage/DTE pages, allocation 65535, PVolTag trimming, loaded-drive overlay using DTE Full + SValid + source address, unlabelled cartridges present/null barcode), `MOVE MEDIUM` load/unload, slot numbering 1..N stable storage order, errors `InvalidSlot`/`SlotEmpty`/`DriveOccupied`/`DriveEmpty`/`LoadFailed`/`UnloadFailed`/`ReadFailed`.
- Drive protocol/semantics: variable `READ(6)`/`WRITE(6)`, `LOCATE(10)` (u32 limit), `SPACE(6)` EOD, `READ POSITION` short, `REWIND`, `ERASE(6)` LONG, `LOG SENSE` page 0x31 capacity/remaining in MiB and native-capacity fallback, `INQUIRY` device type 1; framing format (B-byte physical blocks: block 0 starts with `[u32 LE record_len]` + record bytes, continuation blocks raw record bytes; split into `ceil((4+len)/B)` blocks; offset returned = starting physical block index; B default 1 MiB, max 0xFFFFFF; max record default 64 MiB + 4096); append seeks EOD via SPACE EOD + READ POSITION; records never use filemarks; capacity/remaining accounting and `TapeFull`/`DriveEmpty` mapping; sense mapping table (EOD -> RecordNotFound, VOLUME OVERFLOW/EOM -> TapeFull, NOT READY medium not present -> DriveEmpty, other failures).
- `ScsiBackend` options (`timeout_ms`, `erase_timeout_ms`, `max_block_bytes`, `max_record_bytes`), open/create/destroy lifecycle, single-drive phase 1.
- Testing: `zig build test` (hardware-free fake SCSI library/drive); no live hardware automated tests; link to manual checklist; known limitations (single drive, LTO-3/4 only, `LOCATE(10)` 32-bit block limit, 1D no CLI/config/daemon, Linux SG_IO only, `vpd_pg80` sysfs requirement for serial discovery, I/O/mailslot excluded, inventory does not inspect cartridge headers to classify foreign media — Phase 1B limitation; labelled cartridges start `unformatted` and are only written after explicit `initializeTape`).

- [ ] **Step 2: Write `docs/hardware-checklist.md`**

Include:
- Purpose and real-hardware acceptance gate from spec §13/§14: at least one library + LTO-3/LTO-4 combo must pass; others remain tracked open items.
- Preconditions: Linux host, SAS HBA initiator, root or device permissions for `/dev/sg*`, `zig build`, accurate serials from library/drive, labelled cartridges, backup tape data, system details log (kernel, firmware, library/drive serials, model strings).
- Per-model matrix: rows for Dell PowerVault TL2000, IBM TS3100, HPE StoreEver 1/8 G2 × LTO-3, LTO-4; status cells `Open (no hardware)` initially.
- Procedure per combination (checklist checkboxes):
  1. Inquiry/profile: confirm detected library profile and drive generation from inquiry strings; serial resolution via sysfs VPD 80 matches device.
  2. Inventory: empty slots, labelled slots, unlabelled cartridge; barcode trimming; I/O station/mailslot not reported as slots; loaded cartridge attribution (load manually or via test, re-inventory shows slot present with barcode and `loaded_slot`).
  3. Load/unload: load each slot, unload returns to source slot; loading occupied drive/empty/invalid slot yields expected errors.
  4. Initialize/erase: `initializeTape` writes header; erase LONG resets tape; re-initialize works; capacity/remaining match LOG SENSE.
  5. Write/read: seal multi-chunk file(s), recall, verify bytes; large record spanning multiple physical blocks; reopen/append; multi-tape rotation and recall across tapes.
  6. Full tape/EOM: small/full tape write until `TapeFull`, rotation to blank tape, no data corruption; status shows full; recall still works.
  7. Fault/error cases: remove tape during recall -> `TapeMissing`/`EIO` behavior; drive empty operations -> `DriveEmpty`; write protect/medium error -> job failure with staging preserved; timeout handling; reinsert/recover.
  8. Mail slot/import-export: verify element type 3 reported by changer and excluded from slots; record address/behavior for Phase 1E CLI.
- Record results table (date, tester, hardware, firmware, kernel, pass/fail, notes) and open items list (each unchecked combination stays open until hardware available; document observed quirks/limitations and profile corrections).
- Cross-link to `docs/scsi.md`.

- [ ] **Step 3: Update `docs/format/tape-v1.md`**

Add a concise "SCSI backend framing" subsection under backend boundary/emulator layout explaining: physical blocks are variable-length SCSI records capped at `max_block_bytes` (default 1 MiB); logical record framing `[u32 LE len][record bytes]` is split at block boundaries (block 0 holds prefix + leading bytes; continuation blocks raw bytes); `TapeBackend` offsets are the starting physical block index (NOT a byte offset) for the SCSI backend; `LOCATE(10)` logical object identifiers (u32), `SPACE` EOD + `READ POSITION` to find EOD for appends, `ERASE(6)` LONG to reset, LOG SENSE page 0x31 capacity/remaining in MiB; no filemarks; framing bytes not part of format v1 and not counted in `chunks.payload_len`. Keep existing emulator docs intact and note the difference in offset meaning between emulator (byte offset in file) and SCSI (block index). Verify against `src/scsi/drive.zig`.

- [ ] **Step 4: Update `README.md`**

- Add/tick a Phase 1D progress line: `- [x] Phase 1D: SCSI backend — SG_IO changer/drive, LTO-3/4 profiles, manual hardware checklist` and replace the unchecked `Phase 1D–1E` line with `- [ ] Phase 1E: appliance — config, daemon/CLI, Python dashboard, NFS/Samba, installer`.
- Update Status line: Phase 1D SCSI backend implemented (hardware-free fake tests; real-hardware checklist open); appliance/shares/UI/installer remain Plan 1E.
- Update docs row (or add row) with links to `docs/scsi.md` and `docs/hardware-checklist.md`, keeping existing links.
- Add Development note: SCSI backend tests use the in-process fake library/drive; real hardware validation follows `docs/hardware-checklist.md`. Keep FUSE env-gate note and all unrelated sections untouched.

- [ ] **Step 5: Final verification**

Run on this box:
```bash
zig fmt --check build.zig src
zig build test
zig build test -Doptimize=ReleaseSafe
LTO_CHARM_FUSE_TESTS=1 zig build test
LTO_CHARM_FUSE_TESTS=1 zig build test -Doptimize=ReleaseSafe
```
Expected: all exit 0. Plain runs skip the 7 env-gated FUSE tests and pass all other tests (including new SCSI tests); env-enabled runs pass all tests with FUSE integration running. Report exact counts in the implementation report; source code unchanged in this task.

- [ ] **Step 6: Commit**

```bash
git add docs/scsi.md docs/hardware-checklist.md docs/format/tape-v1.md README.md
git commit -m "docs: document SCSI backend and complete Phase 1D"
```

---

## Self-Review Notes

- **Spec coverage for Plan 1D:** design §8 hardware scope (LTO-3/LTO-4 drives; TL2000/TS3100/HPE StoreEver 1/8 G2 libraries; per-model quirk profiles for slot counts, I/O/mail slot, drive element; stable serial/device identity; SCSI generic/tape commands via Linux SG_IO), §8 inventory/load/unload/erase/read/write/initialize/capacity state needs, §14 manual hardware checklist, tape format documentation update. Plan 1E remains TOML config, daemon Unix socket, CLI, Python dashboard, NFS/Samba export config, installer/systemd, and end-to-end acceptance.
- **Type/signature consistency:** `Transport`/`Command`/`Result`/`Error` (Task 1) used by `SgDevice` (Task 2), `Library` (Task 4), `Drive` (Task 5), `ScsiBackend` (Task 6); `cdb.Cdb` builders/parsers used by Library/Drive/discover; `profile.LibraryProfile`/`DriveProfile` produced in Task 3 consumed in Tasks 4-6; `FakeLibrary` grown in Tasks 4→5 consumed in Task 6; `TapeBackend` from `src/tape/backend.zig` implemented in Task 6; `discover.resolve` independent in Task 7; docs match code.
- **Review Focus mapping:** (1) Tasks 1/4 tests; (2) Tasks 5/6 tests; (3) Tasks 2/4/5/6 tests; (4) Tasks 4/6 tests; (5) Task 7 tests. Each Review Focus line has a test in its owning task.
- **Hardware caveat:** real SCSI hardware paths cannot be exercised in automated tests on this build host; the fake SCSI library/drive covers command parsing, framing, state, errors, and Core integration, while `docs/hardware-checklist.md` covers real-device validation per library/LTO combination.
