const std = @import("std");
const TapePolicy = @import("../tape/engine.zig").TapePolicy;
const tape_format = @import("../tape/format.zig");
const test_support = @import("../test_support.zig");

const max_config_bytes: usize = 256 * 1024;

pub const BackendKind = enum { scsi, emulator };

pub const Paths = struct {
    mount_point: []const u8,
    state_dir: []const u8,
    staging_dir: []const u8,
    index_path: []const u8,
    control_socket: []const u8,
    log_file: []const u8,
};

pub const TapeConfig = struct {
    backend: BackendKind,
    library_serial: []const u8,
    library_path: []const u8,
    drive_serial: []const u8,
    drive_path: []const u8,
    timeout_ms: u32,
    erase_timeout_ms: u32,
    max_block_bytes: usize,
    max_record_bytes: usize,
    emulator_dir: []const u8,
    slots: []const []const u8,
    tape_capacity_bytes: u64,
};

pub const PolicyConfig = struct {
    chunk_target_bytes: u64,
    seal_idle_seconds: u64,
    staging_high_watermark_percent: u8,
    staging_low_watermark_percent: u8,
    reclaim_dead_percent: u8,
};

pub const FuseConfig = struct {
    allow_other: bool,
    max_read: u32,
    fsname: []const u8,
    subtype: []const u8,
};

pub const DaemonConfig = struct {
    maintenance_interval_ms: u32,
    workers: u32,
};

pub const SharesConfig = struct {
    nfs_enabled: bool,
    nfs_clients: []const []const u8,
    nfs_options: []const u8,
    samba_enabled: bool,
    samba_share_name: []const u8,
    samba_user: []const u8,
};

pub const WebConfig = struct {
    bind: []const u8,
    port: u16,
};

pub const Failure = struct {
    line: usize = 0,
    message: []const u8 = "",
};

pub const ParseError = error{
    ConfigTooLarge,
    Syntax,
    UnknownSection,
    UnknownKey,
    DuplicateKey,
    InvalidValue,
    InvalidRange,
    InvalidCombination,
};

pub const CheckError = error{
    StagingUnavailable,
    StateDirUnavailable,
    MountPointUnavailable,
};

const ParseInternalError = ParseError || error{OutOfMemory};

const Section = enum { paths, tape, policy, fuse, daemon, shares, web };

const KeyId = enum {
    paths_mount_point,
    paths_state_dir,
    paths_staging_dir,
    paths_index_path,
    paths_control_socket,
    paths_log_file,
    tape_backend,
    tape_library_serial,
    tape_library_path,
    tape_drive_serial,
    tape_drive_path,
    tape_timeout_ms,
    tape_erase_timeout_ms,
    tape_max_block_bytes,
    tape_max_record_bytes,
    tape_emulator_dir,
    tape_slots,
    tape_tape_capacity_bytes,
    policy_chunk_target_bytes,
    policy_seal_idle_seconds,
    policy_staging_high_watermark_percent,
    policy_staging_low_watermark_percent,
    policy_reclaim_dead_percent,
    fuse_allow_other,
    fuse_max_read,
    fuse_fsname,
    fuse_subtype,
    daemon_maintenance_interval_ms,
    daemon_workers,
    shares_nfs_enabled,
    shares_nfs_clients,
    shares_nfs_options,
    shares_samba_enabled,
    shares_samba_share_name,
    shares_samba_user,
    web_bind,
    web_port,
};

const ParseState = struct {
    seen: u64 = 0,
    staging_set: bool = false,
    index_set: bool = false,
    log_set: bool = false,
    emulator_dir_set: bool = false,
};

pub const Config = struct {
    arena: std.heap.ArenaAllocator,
    paths: Paths,
    tape: TapeConfig,
    policy: PolicyConfig,
    fuse: FuseConfig,
    daemon: DaemonConfig,
    shares: SharesConfig,
    web: WebConfig,

    pub fn parse(gpa: std.mem.Allocator, text: []const u8, failure: ?*Failure) ParseError!Config {
        return parseImpl(gpa, text, failure) catch |err| switch (err) {
            error.OutOfMemory => {
                setFailure(failure, 0, "out of memory");
                return error.InvalidValue;
            },
            else => |e| return e,
        };
    }

    pub fn load(io: std.Io, gpa: std.mem.Allocator, path: []const u8, failure: ?*Failure) !Config {
        setFailure(failure, 0, "");
        const data = std.Io.Dir.cwd().readFileAlloc(
            io,
            path,
            gpa,
            std.Io.Limit.limited(max_config_bytes + 1),
        ) catch |err| switch (err) {
            error.StreamTooLong => {
                setFailure(failure, 0, "configuration file exceeds 256 KiB");
                return error.ConfigTooLarge;
            },
            else => |e| return e,
        };
        defer gpa.free(data);
        if (data.len > max_config_bytes) {
            setFailure(failure, 0, "configuration file exceeds 256 KiB");
            return error.ConfigTooLarge;
        }
        return parse(gpa, data, failure);
    }

    pub fn deinit(self: *Config) void {
        self.arena.deinit();
    }

    pub fn policyBytes(self: *const Config, staging_total_bytes: u64) TapePolicy {
        const total: u128 = staging_total_bytes;
        const high: u64 = @intCast(total * @as(u128, self.policy.staging_high_watermark_percent) / 100);
        const low: u64 = @intCast(total * @as(u128, self.policy.staging_low_watermark_percent) / 100);
        const idle_ns: i64 = @intCast(self.policy.seal_idle_seconds * 1_000_000_000);
        return .{
            .chunk_target_bytes = self.policy.chunk_target_bytes,
            .seal_idle_ns = idle_ns,
            .staging_high_watermark_bytes = high,
            .staging_low_watermark_bytes = low,
            .reclaim_dead_percent = self.policy.reclaim_dead_percent,
        };
    }

    pub fn checkPaths(io: std.Io, cfg: *const Config) CheckError!void {
        {
            const dir = std.Io.Dir.cwd().openDir(io, cfg.paths.state_dir, .{}) catch
                return error.StateDirUnavailable;
            dir.close(io);
        }
        {
            const dir = std.Io.Dir.cwd().openDir(io, cfg.paths.staging_dir, .{}) catch
                return error.StagingUnavailable;
            dir.close(io);
        }
        {
            const dir = std.Io.Dir.cwd().openDir(io, cfg.paths.mount_point, .{}) catch
                return error.MountPointUnavailable;
            dir.close(io);
        }
    }
};

fn setFailure(failure: ?*Failure, line: usize, message: []const u8) void {
    if (failure) |f| {
        f.line = line;
        f.message = message;
    }
}

fn fail(failure: ?*Failure, line: usize, message: []const u8, err: ParseError) ParseError {
    setFailure(failure, line, message);
    return err;
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isControl(c: u8) bool {
    return c < 0x20 or c == 0x7F;
}

fn hasControl(s: []const u8) bool {
    for (s) |c| {
        if (isControl(c)) return true;
    }
    return false;
}

fn hasWhitespaceOrControl(s: []const u8) bool {
    for (s) |c| {
        if (c == ' ' or isControl(c)) return true;
    }
    return false;
}

fn validatePath(
    value: []const u8,
    allow_empty: bool,
    line_no: usize,
    failure: ?*Failure,
    empty_message: []const u8,
) ParseInternalError!void {
    if (value.len == 0) {
        if (allow_empty) return;
        return fail(failure, line_no, empty_message, error.InvalidValue);
    }
    if (hasControl(value)) {
        return fail(failure, line_no, "path contains a control character", error.InvalidValue);
    }
    if (value[0] != '/') {
        return fail(failure, line_no, "path must be absolute", error.InvalidValue);
    }
}

fn checkRange(
    value: u64,
    min: u64,
    max: u64,
    line_no: usize,
    failure: ?*Failure,
    message: []const u8,
) ParseInternalError!void {
    if (value < min or value > max) {
        return fail(failure, line_no, message, error.InvalidRange);
    }
}

fn makeStringArray(
    alloc: std.mem.Allocator,
    items: []const []const u8,
) ParseInternalError![]const []const u8 {
    const out = try alloc.alloc([]const u8, items.len);
    for (items, 0..) |item, i| {
        out[i] = try alloc.dupe(u8, item);
    }
    return out;
}

fn parseSectionName(name: []const u8) ?Section {
    if (std.mem.eql(u8, name, "paths")) return .paths;
    if (std.mem.eql(u8, name, "tape")) return .tape;
    if (std.mem.eql(u8, name, "policy")) return .policy;
    if (std.mem.eql(u8, name, "fuse")) return .fuse;
    if (std.mem.eql(u8, name, "daemon")) return .daemon;
    if (std.mem.eql(u8, name, "shares")) return .shares;
    if (std.mem.eql(u8, name, "web")) return .web;
    return null;
}

fn lookupKey(section: Section, key: []const u8) ?KeyId {
    return switch (section) {
        .paths => if (std.mem.eql(u8, key, "mount_point"))
            .paths_mount_point
        else if (std.mem.eql(u8, key, "state_dir"))
            .paths_state_dir
        else if (std.mem.eql(u8, key, "staging_dir"))
            .paths_staging_dir
        else if (std.mem.eql(u8, key, "index_path"))
            .paths_index_path
        else if (std.mem.eql(u8, key, "control_socket"))
            .paths_control_socket
        else if (std.mem.eql(u8, key, "log_file"))
            .paths_log_file
        else
            null,
        .tape => if (std.mem.eql(u8, key, "backend"))
            .tape_backend
        else if (std.mem.eql(u8, key, "library_serial"))
            .tape_library_serial
        else if (std.mem.eql(u8, key, "library_path"))
            .tape_library_path
        else if (std.mem.eql(u8, key, "drive_serial"))
            .tape_drive_serial
        else if (std.mem.eql(u8, key, "drive_path"))
            .tape_drive_path
        else if (std.mem.eql(u8, key, "timeout_ms"))
            .tape_timeout_ms
        else if (std.mem.eql(u8, key, "erase_timeout_ms"))
            .tape_erase_timeout_ms
        else if (std.mem.eql(u8, key, "max_block_bytes"))
            .tape_max_block_bytes
        else if (std.mem.eql(u8, key, "max_record_bytes"))
            .tape_max_record_bytes
        else if (std.mem.eql(u8, key, "emulator_dir"))
            .tape_emulator_dir
        else if (std.mem.eql(u8, key, "slots"))
            .tape_slots
        else if (std.mem.eql(u8, key, "tape_capacity_bytes"))
            .tape_tape_capacity_bytes
        else
            null,
        .policy => if (std.mem.eql(u8, key, "chunk_target_bytes"))
            .policy_chunk_target_bytes
        else if (std.mem.eql(u8, key, "seal_idle_seconds"))
            .policy_seal_idle_seconds
        else if (std.mem.eql(u8, key, "staging_high_watermark_percent"))
            .policy_staging_high_watermark_percent
        else if (std.mem.eql(u8, key, "staging_low_watermark_percent"))
            .policy_staging_low_watermark_percent
        else if (std.mem.eql(u8, key, "reclaim_dead_percent"))
            .policy_reclaim_dead_percent
        else
            null,
        .fuse => if (std.mem.eql(u8, key, "allow_other"))
            .fuse_allow_other
        else if (std.mem.eql(u8, key, "max_read"))
            .fuse_max_read
        else if (std.mem.eql(u8, key, "fsname"))
            .fuse_fsname
        else if (std.mem.eql(u8, key, "subtype"))
            .fuse_subtype
        else
            null,
        .daemon => if (std.mem.eql(u8, key, "maintenance_interval_ms"))
            .daemon_maintenance_interval_ms
        else if (std.mem.eql(u8, key, "workers"))
            .daemon_workers
        else
            null,
        .shares => if (std.mem.eql(u8, key, "nfs_enabled"))
            .shares_nfs_enabled
        else if (std.mem.eql(u8, key, "nfs_clients"))
            .shares_nfs_clients
        else if (std.mem.eql(u8, key, "nfs_options"))
            .shares_nfs_options
        else if (std.mem.eql(u8, key, "samba_enabled"))
            .shares_samba_enabled
        else if (std.mem.eql(u8, key, "samba_share_name"))
            .shares_samba_share_name
        else if (std.mem.eql(u8, key, "samba_user"))
            .shares_samba_user
        else
            null,
        .web => if (std.mem.eql(u8, key, "bind"))
            .web_bind
        else if (std.mem.eql(u8, key, "port"))
            .web_port
        else
            null,
    };
}

fn stripComment(line: []const u8) []const u8 {
    var in_string = false;
    var escaped = false;
    for (line, 0..) |c, i| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_string = false;
            }
        } else if (c == '"') {
            in_string = true;
        } else if (c == '#') {
            return line[0..i];
        }
    }
    return line;
}

fn isValidKeyToken(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |c| {
        const ok = (c >= 'a' and c <= 'z') or
            (c >= 'A' and c <= 'Z') or
            isDigit(c) or c == '_';
        if (!ok) return false;
    }
    return true;
}

const StringParse = struct {
    value: []const u8,
    next: usize,
};

fn parseQuotedString(
    alloc: std.mem.Allocator,
    text: []const u8,
    start: usize,
    line_no: usize,
    failure: ?*Failure,
) ParseInternalError!StringParse {
    const out = try alloc.alloc(u8, text.len);
    var n: usize = 0;
    var i = start + 1;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '"') {
            return .{ .value = out[0..n], .next = i + 1 };
        }
        if (c == '\\') {
            if (i + 1 >= text.len) {
                return fail(failure, line_no, "unterminated string escape", error.Syntax);
            }
            const esc = text[i + 1];
            const decoded: u8 = switch (esc) {
                '\\' => '\\',
                '"' => '"',
                'n' => '\n',
                't' => '\t',
                else => return fail(failure, line_no, "unsupported string escape", error.Syntax),
            };
            out[n] = decoded;
            n += 1;
            i += 1;
        } else {
            out[n] = c;
            n += 1;
        }
    }
    return fail(failure, line_no, "unterminated string", error.Syntax);
}

fn parseStringValue(
    alloc: std.mem.Allocator,
    value: []const u8,
    line_no: usize,
    failure: ?*Failure,
) ParseInternalError![]const u8 {
    if (value.len == 0 or value[0] != '"') {
        return fail(failure, line_no, "expected string value", error.InvalidValue);
    }
    const parsed = try parseQuotedString(alloc, value, 0, line_no, failure);
    if (parsed.next != value.len) {
        return fail(failure, line_no, "trailing characters after string", error.Syntax);
    }
    return parsed.value;
}

fn parseBooleanValue(
    value: []const u8,
    line_no: usize,
    failure: ?*Failure,
) ParseInternalError!bool {
    if (std.mem.eql(u8, value, "true")) return true;
    if (std.mem.eql(u8, value, "false")) return false;
    return fail(failure, line_no, "expected boolean value", error.InvalidValue);
}

fn parseUnsignedValue(
    value: []const u8,
    line_no: usize,
    failure: ?*Failure,
) ParseInternalError!u64 {
    if (value.len == 0) {
        return fail(failure, line_no, "expected decimal unsigned integer", error.Syntax);
    }
    if (value[0] == '"') {
        return fail(failure, line_no, "expected integer value", error.InvalidValue);
    }
    if (value[0] == '-') {
        var all_digits = value.len > 1;
        for (value[1..]) |c| {
            if (!isDigit(c)) {
                all_digits = false;
                break;
            }
        }
        if (all_digits) {
            return fail(failure, line_no, "integer must not be negative", error.InvalidRange);
        }
        return fail(failure, line_no, "malformed integer literal", error.Syntax);
    }
    for (value) |c| {
        if (!isDigit(c)) {
            return fail(failure, line_no, "expected decimal unsigned integer", error.Syntax);
        }
    }
    return std.fmt.parseInt(u64, value, 10) catch
        return fail(failure, line_no, "integer out of range", error.InvalidRange);
}

fn parseStringArrayValue(
    alloc: std.mem.Allocator,
    value: []const u8,
    line_no: usize,
    failure: ?*Failure,
) ParseInternalError![]const []const u8 {
    if (value.len == 0 or value[0] != '[') {
        return fail(failure, line_no, "expected string array", error.InvalidValue);
    }
    var items: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (true) {
        while (i < value.len and (value[i] == ' ' or value[i] == '\t')) i += 1;
        if (i >= value.len) {
            return fail(failure, line_no, "unterminated array", error.Syntax);
        }
        if (value[i] == ']') {
            i += 1;
            break;
        }
        if (value[i] != '"') {
            return fail(failure, line_no, "expected string in array", error.Syntax);
        }
        const parsed = try parseQuotedString(alloc, value, i, line_no, failure);
        try items.append(alloc, parsed.value);
        i = parsed.next;
        while (i < value.len and (value[i] == ' ' or value[i] == '\t')) i += 1;
        if (i >= value.len) {
            return fail(failure, line_no, "unterminated array", error.Syntax);
        }
        if (value[i] == ',') {
            i += 1;
            continue;
        }
        if (value[i] == ']') {
            i += 1;
            break;
        }
        return fail(failure, line_no, "expected ',' or ']' in array", error.Syntax);
    }
    if (i != value.len) {
        return fail(failure, line_no, "trailing characters after array", error.Syntax);
    }
    return try items.toOwnedSlice(alloc);
}

fn joinPath(
    alloc: std.mem.Allocator,
    base: []const u8,
    name: []const u8,
) ParseInternalError![]const u8 {
    return std.fs.path.join(alloc, &.{ base, name });
}

fn parseImpl(gpa: std.mem.Allocator, text: []const u8, failure: ?*Failure) ParseInternalError!Config {
    setFailure(failure, 0, "");
    var cfg = Config{
        .arena = std.heap.ArenaAllocator.init(gpa),
        .paths = undefined,
        .tape = undefined,
        .policy = undefined,
        .fuse = undefined,
        .daemon = undefined,
        .shares = undefined,
        .web = undefined,
    };
    errdefer cfg.arena.deinit();
    const alloc = cfg.arena.allocator();

    cfg.paths = .{
        .mount_point = try alloc.dupe(u8, "/srv/lto_charm"),
        .state_dir = try alloc.dupe(u8, "/var/lib/lto_charm"),
        .staging_dir = try alloc.dupe(u8, ""),
        .index_path = try alloc.dupe(u8, ""),
        .control_socket = try alloc.dupe(u8, "/run/lto_charm/control.sock"),
        .log_file = try alloc.dupe(u8, ""),
    };
    cfg.tape = .{
        .backend = .scsi,
        .library_serial = try alloc.dupe(u8, ""),
        .library_path = try alloc.dupe(u8, ""),
        .drive_serial = try alloc.dupe(u8, ""),
        .drive_path = try alloc.dupe(u8, ""),
        .timeout_ms = 60000,
        .erase_timeout_ms = 14400000,
        .max_block_bytes = 1048576,
        .max_record_bytes = 67112960,
        .emulator_dir = try alloc.dupe(u8, ""),
        .slots = try makeStringArray(alloc, &.{"T1"}),
        .tape_capacity_bytes = 800_000_000_000,
    };
    cfg.policy = .{
        .chunk_target_bytes = 67108864,
        .seal_idle_seconds = 900,
        .staging_high_watermark_percent = 80,
        .staging_low_watermark_percent = 60,
        .reclaim_dead_percent = 25,
    };
    cfg.fuse = .{
        .allow_other = true,
        .max_read = 131072,
        .fsname = try alloc.dupe(u8, "lto_charm"),
        .subtype = try alloc.dupe(u8, "lto_charm"),
    };
    cfg.daemon = .{
        .maintenance_interval_ms = 5000,
        .workers = 4,
    };
    cfg.shares = .{
        .nfs_enabled = true,
        .nfs_clients = try makeStringArray(alloc, &.{"*"}),
        .nfs_options = try alloc.dupe(u8, "rw,sync,no_subtree_check,sec=sys,fsid=0"),
        .samba_enabled = true,
        .samba_share_name = try alloc.dupe(u8, "lto_charm"),
        .samba_user = try alloc.dupe(u8, "ltocharm"),
    };
    cfg.web = .{
        .bind = try alloc.dupe(u8, "127.0.0.1"),
        .port = 8080,
    };

    var state = ParseState{};
    var section: ?Section = null;
    var line_no: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        line_no += 1;
        const line = std.mem.trim(u8, stripComment(raw_line), " \t\r");
        if (line.len == 0) continue;

        if (line[0] == '[') {
            if (line.len < 3 or line[line.len - 1] != ']') {
                return fail(failure, line_no, "malformed section header", error.Syntax);
            }
            const inner = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
            if (inner.len == 0 or std.mem.indexOfAny(u8, inner, "[]") != null) {
                return fail(failure, line_no, "malformed section header", error.Syntax);
            }
            const parsed_section = parseSectionName(inner) orelse
                return fail(failure, line_no, "unknown section", error.UnknownSection);
            section = parsed_section;
            continue;
        }

        const eq = std.mem.indexOfScalar(u8, line, '=') orelse
            return fail(failure, line_no, "expected key = value", error.Syntax);
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (key.len == 0 or value.len == 0) {
            return fail(failure, line_no, "malformed key/value line", error.Syntax);
        }
        if (!isValidKeyToken(key)) {
            return fail(failure, line_no, "malformed key", error.Syntax);
        }
        const active_section = section orelse
            return fail(failure, line_no, "key outside of a section", error.Syntax);
        const key_id = lookupKey(active_section, key) orelse
            return fail(failure, line_no, "unknown key", error.UnknownKey);
        const shift: u6 = @intCast(@backingInt(key_id));
        const mask = @as(u64, 1) << shift;
        if ((state.seen & mask) != 0) {
            return fail(failure, line_no, "duplicate key", error.DuplicateKey);
        }
        state.seen |= mask;

        switch (key_id) {
            .paths_mount_point => {
                const s = try parseStringValue(alloc, value, line_no, failure);
                try validatePath(s, false, line_no, failure, "mount_point must not be empty");
                if (hasWhitespaceOrControl(s)) {
                    return fail(failure, line_no, "mount_point must not contain whitespace or control characters", error.InvalidValue);
                }
                cfg.paths.mount_point = s;
            },
            .paths_state_dir => {
                const s = try parseStringValue(alloc, value, line_no, failure);
                try validatePath(s, false, line_no, failure, "state_dir must not be empty");
                cfg.paths.state_dir = s;
            },
            .paths_staging_dir => {
                const s = try parseStringValue(alloc, value, line_no, failure);
                try validatePath(s, false, line_no, failure, "staging_dir must not be empty");
                cfg.paths.staging_dir = s;
                state.staging_set = true;
            },
            .paths_index_path => {
                const s = try parseStringValue(alloc, value, line_no, failure);
                try validatePath(s, false, line_no, failure, "index_path must not be empty");
                cfg.paths.index_path = s;
                state.index_set = true;
            },
            .paths_control_socket => {
                const s = try parseStringValue(alloc, value, line_no, failure);
                if (s.len == 0 or s.len > 107) {
                    return fail(failure, line_no, "control_socket length must be 1..107", error.InvalidRange);
                }
                try validatePath(s, false, line_no, failure, "control_socket must not be empty");
                cfg.paths.control_socket = s;
            },
            .paths_log_file => {
                const s = try parseStringValue(alloc, value, line_no, failure);
                try validatePath(s, false, line_no, failure, "log_file must not be empty");
                cfg.paths.log_file = s;
                state.log_set = true;
            },
            .tape_backend => {
                const s = try parseStringValue(alloc, value, line_no, failure);
                if (std.mem.eql(u8, s, "scsi")) {
                    cfg.tape.backend = .scsi;
                } else if (std.mem.eql(u8, s, "emulator")) {
                    cfg.tape.backend = .emulator;
                } else {
                    return fail(failure, line_no, "invalid tape backend", error.InvalidValue);
                }
            },
            .tape_library_serial => {
                cfg.tape.library_serial = try parseStringValue(alloc, value, line_no, failure);
            },
            .tape_library_path => {
                const s = try parseStringValue(alloc, value, line_no, failure);
                try validatePath(s, true, line_no, failure, "library_path must not be empty");
                cfg.tape.library_path = s;
            },
            .tape_drive_serial => {
                cfg.tape.drive_serial = try parseStringValue(alloc, value, line_no, failure);
            },
            .tape_drive_path => {
                const s = try parseStringValue(alloc, value, line_no, failure);
                try validatePath(s, true, line_no, failure, "drive_path must not be empty");
                cfg.tape.drive_path = s;
            },
            .tape_timeout_ms => {
                const n = try parseUnsignedValue(value, line_no, failure);
                try checkRange(n, 1, std.math.maxInt(u32), line_no, failure, "timeout_ms out of range");
                cfg.tape.timeout_ms = @intCast(n);
            },
            .tape_erase_timeout_ms => {
                const n = try parseUnsignedValue(value, line_no, failure);
                try checkRange(n, 1, std.math.maxInt(u32), line_no, failure, "erase_timeout_ms out of range");
                cfg.tape.erase_timeout_ms = @intCast(n);
            },
            .tape_max_block_bytes => {
                const n = try parseUnsignedValue(value, line_no, failure);
                try checkRange(n, 4, 0xFF_FFFF, line_no, failure, "max_block_bytes out of range");
                cfg.tape.max_block_bytes = @intCast(n);
            },
            .tape_max_record_bytes => {
                const n = try parseUnsignedValue(value, line_no, failure);
                try checkRange(n, 4, std.math.maxInt(u32), line_no, failure, "max_record_bytes out of range");
                cfg.tape.max_record_bytes = @intCast(n);
            },
            .tape_emulator_dir => {
                const s = try parseStringValue(alloc, value, line_no, failure);
                try validatePath(s, false, line_no, failure, "emulator_dir must not be empty");
                cfg.tape.emulator_dir = s;
                state.emulator_dir_set = true;
            },
            .tape_slots => {
                const slots = try parseStringArrayValue(alloc, value, line_no, failure);
                for (slots) |slot| {
                    if (hasControl(slot)) {
                        return fail(failure, line_no, "slot entry contains a control character", error.InvalidValue);
                    }
                }
                cfg.tape.slots = slots;
            },
            .tape_tape_capacity_bytes => {
                cfg.tape.tape_capacity_bytes = try parseUnsignedValue(value, line_no, failure);
            },
            .policy_chunk_target_bytes => {
                const n = try parseUnsignedValue(value, line_no, failure);
                try checkRange(n, 1, std.math.maxInt(u64), line_no, failure, "chunk_target_bytes must be positive");
                cfg.policy.chunk_target_bytes = n;
            },
            .policy_seal_idle_seconds => {
                const n = try parseUnsignedValue(value, line_no, failure);
                try checkRange(n, 1, 31_536_000, line_no, failure, "seal_idle_seconds out of range");
                cfg.policy.seal_idle_seconds = n;
            },
            .policy_staging_high_watermark_percent => {
                const n = try parseUnsignedValue(value, line_no, failure);
                try checkRange(n, 0, 100, line_no, failure, "staging_high_watermark_percent out of range");
                cfg.policy.staging_high_watermark_percent = @intCast(n);
            },
            .policy_staging_low_watermark_percent => {
                const n = try parseUnsignedValue(value, line_no, failure);
                try checkRange(n, 0, 100, line_no, failure, "staging_low_watermark_percent out of range");
                cfg.policy.staging_low_watermark_percent = @intCast(n);
            },
            .policy_reclaim_dead_percent => {
                const n = try parseUnsignedValue(value, line_no, failure);
                try checkRange(n, 0, 100, line_no, failure, "reclaim_dead_percent out of range");
                cfg.policy.reclaim_dead_percent = @intCast(n);
            },
            .fuse_allow_other => {
                cfg.fuse.allow_other = try parseBooleanValue(value, line_no, failure);
            },
            .fuse_max_read => {
                const n = try parseUnsignedValue(value, line_no, failure);
                try checkRange(n, 4096, 16_777_216, line_no, failure, "max_read out of range");
                cfg.fuse.max_read = @intCast(n);
            },
            .fuse_fsname => {
                const s = try parseStringValue(alloc, value, line_no, failure);
                if (s.len == 0) {
                    return fail(failure, line_no, "fsname must not be empty", error.InvalidValue);
                }
                cfg.fuse.fsname = s;
            },
            .fuse_subtype => {
                cfg.fuse.subtype = try parseStringValue(alloc, value, line_no, failure);
            },
            .daemon_maintenance_interval_ms => {
                const n = try parseUnsignedValue(value, line_no, failure);
                try checkRange(n, 1, std.math.maxInt(u32), line_no, failure, "maintenance_interval_ms out of range");
                cfg.daemon.maintenance_interval_ms = @intCast(n);
            },
            .daemon_workers => {
                const n = try parseUnsignedValue(value, line_no, failure);
                try checkRange(n, 1, 64, line_no, failure, "workers out of range");
                cfg.daemon.workers = @intCast(n);
            },
            .shares_nfs_enabled => {
                cfg.shares.nfs_enabled = try parseBooleanValue(value, line_no, failure);
            },
            .shares_nfs_clients => {
                const clients = try parseStringArrayValue(alloc, value, line_no, failure);
                for (clients) |client| {
                    if (hasWhitespaceOrControl(client)) {
                        return fail(failure, line_no, "nfs_clients entries must not contain whitespace or control characters", error.InvalidValue);
                    }
                }
                cfg.shares.nfs_clients = clients;
            },
            .shares_nfs_options => {
                const s = try parseStringValue(alloc, value, line_no, failure);
                if (hasWhitespaceOrControl(s)) {
                    return fail(failure, line_no, "nfs_options must not contain whitespace or control characters", error.InvalidValue);
                }
                cfg.shares.nfs_options = s;
            },
            .shares_samba_enabled => {
                cfg.shares.samba_enabled = try parseBooleanValue(value, line_no, failure);
            },
            .shares_samba_share_name => {
                const s = try parseStringValue(alloc, value, line_no, failure);
                if (s.len == 0 or s.len > 64) {
                    return fail(failure, line_no, "samba_share_name length must be 1..64", error.InvalidRange);
                }
                if (hasWhitespaceOrControl(s) or std.mem.indexOfAny(u8, s, "[]") != null) {
                    return fail(failure, line_no, "samba_share_name contains invalid characters", error.InvalidValue);
                }
                cfg.shares.samba_share_name = s;
            },
            .shares_samba_user => {
                const s = try parseStringValue(alloc, value, line_no, failure);
                if (s.len == 0 or hasWhitespaceOrControl(s)) {
                    return fail(failure, line_no, "samba_user must be non-empty without whitespace or control characters", error.InvalidValue);
                }
                cfg.shares.samba_user = s;
            },
            .web_bind => {
                const s = try parseStringValue(alloc, value, line_no, failure);
                if (s.len == 0 or hasWhitespaceOrControl(s)) {
                    return fail(failure, line_no, "web.bind must be non-empty without whitespace or control characters", error.InvalidValue);
                }
                cfg.web.bind = s;
            },
            .web_port => {
                const n = try parseUnsignedValue(value, line_no, failure);
                try checkRange(n, 1, 65535, line_no, failure, "web.port out of range");
                cfg.web.port = @intCast(n);
            },
        }
    }

    if (!state.staging_set) {
        cfg.paths.staging_dir = try joinPath(alloc, cfg.paths.state_dir, "staging");
    }
    if (!state.index_set) {
        cfg.paths.index_path = try joinPath(alloc, cfg.paths.state_dir, "index.db");
    }
    if (!state.log_set) {
        cfg.paths.log_file = try joinPath(alloc, cfg.paths.state_dir, "ltocharmd.log");
    }
    if (!state.emulator_dir_set) {
        cfg.tape.emulator_dir = try joinPath(alloc, cfg.paths.state_dir, "emulator");
    }

    if (cfg.tape.backend == .scsi) {
        const lib_serial = cfg.tape.library_serial.len > 0;
        const lib_path = cfg.tape.library_path.len > 0;
        const drive_serial = cfg.tape.drive_serial.len > 0;
        const drive_path = cfg.tape.drive_path.len > 0;
        // An entirely unconfigured SCSI tape section is valid so that the
        // default/minimal configuration parses; once any selector is supplied
        // each device must be selected exactly one way.
        if (lib_serial or lib_path or drive_serial or drive_path) {
            if (lib_serial == lib_path) {
                return fail(failure, 0, "scsi backend requires exactly one of library_serial or library_path", error.InvalidCombination);
            }
            if (drive_serial == drive_path) {
                return fail(failure, 0, "scsi backend requires exactly one of drive_serial or drive_path", error.InvalidCombination);
            }
        }
        // SCSI logical records are bounded by max_record_bytes. The engine
        // clamps chunk payloads to maxInt(u32), and a formatted chunk record
        // adds CHUNK_OVERHEAD (56) bytes.
        const effective_chunk_payload = @min(
            cfg.policy.chunk_target_bytes,
            @as(u64, std.math.maxInt(u32)),
        );
        const chunk_record_len = std.math.add(
            u64,
            effective_chunk_payload,
            @as(u64, @intCast(tape_format.CHUNK_OVERHEAD)),
        ) catch {
            return fail(failure, 0, "formatted chunk record size overflows", error.InvalidCombination);
        };
        if (chunk_record_len > @as(u64, @intCast(cfg.tape.max_record_bytes))) {
            return fail(
                failure,
                0,
                "max_record_bytes must be at least chunk_target_bytes + 56 (formatted chunk record)",
                error.InvalidCombination,
            );
        }
    } else {
        if (cfg.tape.slots.len < 1 or cfg.tape.slots.len > 256) {
            return fail(failure, 0, "emulator requires 1..256 slots", error.InvalidRange);
        }
        if (cfg.tape.tape_capacity_bytes == 0) {
            return fail(failure, 0, "emulator tape_capacity_bytes must be positive", error.InvalidRange);
        }
        for (cfg.tape.slots) |slot| {
            if (slot.len == 0 or std.mem.eql(u8, slot, "-")) continue;
            if (slot.len > tape_format.MAX_BARCODE_BYTES) {
                return fail(failure, 0, "slot barcode exceeds 1024 bytes", error.InvalidRange);
            }
            const header_len: u64 = @intCast(tape_format.headerRecordLen(slot.len));
            if (header_len > cfg.tape.tape_capacity_bytes) {
                return fail(
                    failure,
                    0,
                    "tape_capacity_bytes is too small for the formatted header record (needs at least 78 + barcode length)",
                    error.InvalidCombination,
                );
            }
        }
    }
    if (cfg.policy.staging_low_watermark_percent > cfg.policy.staging_high_watermark_percent) {
        return fail(failure, 0, "staging low watermark must not exceed high watermark", error.InvalidCombination);
    }
    if (cfg.shares.nfs_enabled) {
        if (cfg.shares.nfs_clients.len == 0) {
            return fail(failure, 0, "nfs_clients must not be empty when nfs is enabled", error.InvalidCombination);
        }
        for (cfg.shares.nfs_clients) |client| {
            if (client.len == 0) {
                return fail(failure, 0, "nfs_clients entries must not be empty when nfs is enabled", error.InvalidCombination);
            }
        }
        if (cfg.shares.nfs_options.len == 0) {
            return fail(failure, 0, "nfs_options must not be empty when nfs is enabled", error.InvalidCombination);
        }
    }

    return cfg;
}

fn expectParseError(text: []const u8, expected: ParseError, line: usize) !void {
    var failure = Failure{};
    if (Config.parse(std.testing.allocator, text, &failure)) |parsed| {
        var cfg = parsed;
        cfg.deinit();
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expectEqual(expected, err);
    }
    try std.testing.expectEqual(line, failure.line);
    try std.testing.expect(failure.message.len > 0);
}

fn parsePathsConfig(
    alloc: std.mem.Allocator,
    state_dir: []const u8,
    staging_dir: []const u8,
    mount_point: []const u8,
    failure: ?*Failure,
) !Config {
    const text = try std.fmt.allocPrint(
        alloc,
        "[paths]\nstate_dir = \"{s}\"\nstaging_dir = \"{s}\"\nmount_point = \"{s}\"\n",
        .{ state_dir, staging_dir, mount_point },
    );
    defer alloc.free(text);
    return Config.parse(alloc, text, failure);
}

fn expectLoadError(
    io: std.Io,
    alloc: std.mem.Allocator,
    path: []const u8,
    expected: anyerror,
) !void {
    var failure = Failure{};
    if (Config.load(io, alloc, path, &failure)) |loaded| {
        var cfg = loaded;
        cfg.deinit();
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expectEqual(expected, err);
    }
}

test "appliance config: parses full config and applies validated defaults" {
    const alloc = std.testing.allocator;
    const full_text =
        \\# full appliance configuration
        \\[paths]
        \\mount_point = "/mnt/lto"
        \\state_dir = "/var/lib/lto_charm_full"
        \\staging_dir = "/var/lib/lto_charm_full/staging2"
        \\index_path = "/var/lib/lto_charm_full/index2.db"
        \\control_socket = "/run/lto_charm/control2.sock"
        \\log_file = "/var/log/lto_charm.log"
        \\
        \\[tape]
        \\backend = "emulator"
        \\library_serial = "LIB\\A\"B"
        \\library_path = "/dev/sg0"
        \\drive_serial = "DRV-1"
        \\drive_path = "/dev/sg1"
        \\timeout_ms = 120000 # milliseconds
        \\erase_timeout_ms = 7200000
        \\max_block_bytes = 2097152
        \\max_record_bytes = 8388608
        \\emulator_dir = "/var/lib/lto_charm_full/emu"
        \\slots = ["T1", "T2", "T3",]
        \\tape_capacity_bytes = 1000000000000
        \\
        \\[policy]
        \\chunk_target_bytes = 134217728
        \\seal_idle_seconds = 1200
        \\staging_high_watermark_percent = 85
        \\staging_low_watermark_percent = 55
        \\reclaim_dead_percent = 30
        \\
        \\[fuse]
        \\allow_other = false
        \\max_read = 262144
        \\fsname = "lto_charm#full" # comment after a string containing '#'
        \\subtype = "line1\nline2\tend"
        \\
        \\[daemon]
        \\maintenance_interval_ms = 2500
        \\workers = 8
        \\
        \\[shares]
        \\nfs_enabled = false
        \\nfs_clients = ["10.0.0.0/8", "192.168.1.5"]
        \\nfs_options = "rw,sync"
        \\samba_enabled = false
        \\samba_share_name = "lto_full"
        \\samba_user = "tapeuser"
        \\
        \\[web]
        \\bind = "0.0.0.0"
        \\
        \\[web]
        \\port = 9090
    ;

    var failure = Failure{};
    var full = try Config.parse(alloc, full_text, &failure);
    defer full.deinit();

    try std.testing.expectEqualStrings("/mnt/lto", full.paths.mount_point);
    try std.testing.expectEqualStrings("/var/lib/lto_charm_full", full.paths.state_dir);
    try std.testing.expectEqualStrings("/var/lib/lto_charm_full/staging2", full.paths.staging_dir);
    try std.testing.expectEqualStrings("/var/lib/lto_charm_full/index2.db", full.paths.index_path);
    try std.testing.expectEqualStrings("/run/lto_charm/control2.sock", full.paths.control_socket);
    try std.testing.expectEqualStrings("/var/log/lto_charm.log", full.paths.log_file);

    try std.testing.expectEqual(BackendKind.emulator, full.tape.backend);
    try std.testing.expectEqualStrings("LIB\\A\"B", full.tape.library_serial);
    try std.testing.expectEqualStrings("/dev/sg0", full.tape.library_path);
    try std.testing.expectEqualStrings("DRV-1", full.tape.drive_serial);
    try std.testing.expectEqualStrings("/dev/sg1", full.tape.drive_path);
    try std.testing.expectEqual(@as(u32, 120000), full.tape.timeout_ms);
    try std.testing.expectEqual(@as(u32, 7200000), full.tape.erase_timeout_ms);
    try std.testing.expectEqual(@as(usize, 2097152), full.tape.max_block_bytes);
    try std.testing.expectEqual(@as(usize, 8388608), full.tape.max_record_bytes);
    try std.testing.expectEqualStrings("/var/lib/lto_charm_full/emu", full.tape.emulator_dir);
    try std.testing.expectEqual(@as(usize, 3), full.tape.slots.len);
    try std.testing.expectEqualStrings("T1", full.tape.slots[0]);
    try std.testing.expectEqualStrings("T2", full.tape.slots[1]);
    try std.testing.expectEqualStrings("T3", full.tape.slots[2]);
    try std.testing.expectEqual(@as(u64, 1000000000000), full.tape.tape_capacity_bytes);

    try std.testing.expectEqual(@as(u64, 134217728), full.policy.chunk_target_bytes);
    try std.testing.expectEqual(@as(u64, 1200), full.policy.seal_idle_seconds);
    try std.testing.expectEqual(@as(u8, 85), full.policy.staging_high_watermark_percent);
    try std.testing.expectEqual(@as(u8, 55), full.policy.staging_low_watermark_percent);
    try std.testing.expectEqual(@as(u8, 30), full.policy.reclaim_dead_percent);

    try std.testing.expectEqual(false, full.fuse.allow_other);
    try std.testing.expectEqual(@as(u32, 262144), full.fuse.max_read);
    try std.testing.expectEqualStrings("lto_charm#full", full.fuse.fsname);
    try std.testing.expectEqualStrings("line1\nline2\tend", full.fuse.subtype);

    try std.testing.expectEqual(@as(u32, 2500), full.daemon.maintenance_interval_ms);
    try std.testing.expectEqual(@as(u32, 8), full.daemon.workers);

    try std.testing.expectEqual(false, full.shares.nfs_enabled);
    try std.testing.expectEqual(@as(usize, 2), full.shares.nfs_clients.len);
    try std.testing.expectEqualStrings("10.0.0.0/8", full.shares.nfs_clients[0]);
    try std.testing.expectEqualStrings("192.168.1.5", full.shares.nfs_clients[1]);
    try std.testing.expectEqualStrings("rw,sync", full.shares.nfs_options);
    try std.testing.expectEqual(false, full.shares.samba_enabled);
    try std.testing.expectEqualStrings("lto_full", full.shares.samba_share_name);
    try std.testing.expectEqualStrings("tapeuser", full.shares.samba_user);

    try std.testing.expectEqualStrings("0.0.0.0", full.web.bind);
    try std.testing.expectEqual(@as(u16, 9090), full.web.port);

    // Empty config applies every default.
    var defaults = try Config.parse(alloc, "", &failure);
    defer defaults.deinit();

    try std.testing.expectEqualStrings("/srv/lto_charm", defaults.paths.mount_point);
    try std.testing.expectEqualStrings("/var/lib/lto_charm", defaults.paths.state_dir);
    try std.testing.expectEqualStrings("/var/lib/lto_charm/staging", defaults.paths.staging_dir);
    try std.testing.expectEqualStrings("/var/lib/lto_charm/index.db", defaults.paths.index_path);
    try std.testing.expectEqualStrings("/run/lto_charm/control.sock", defaults.paths.control_socket);
    try std.testing.expectEqualStrings("/var/lib/lto_charm/ltocharmd.log", defaults.paths.log_file);

    try std.testing.expectEqual(BackendKind.scsi, defaults.tape.backend);
    try std.testing.expectEqualStrings("", defaults.tape.library_serial);
    try std.testing.expectEqualStrings("", defaults.tape.library_path);
    try std.testing.expectEqualStrings("", defaults.tape.drive_serial);
    try std.testing.expectEqualStrings("", defaults.tape.drive_path);
    try std.testing.expectEqual(@as(u32, 60000), defaults.tape.timeout_ms);
    try std.testing.expectEqual(@as(u32, 14400000), defaults.tape.erase_timeout_ms);
    try std.testing.expectEqual(@as(usize, 1048576), defaults.tape.max_block_bytes);
    try std.testing.expectEqual(@as(usize, 67112960), defaults.tape.max_record_bytes);
    try std.testing.expectEqualStrings("/var/lib/lto_charm/emulator", defaults.tape.emulator_dir);
    try std.testing.expectEqual(@as(usize, 1), defaults.tape.slots.len);
    try std.testing.expectEqualStrings("T1", defaults.tape.slots[0]);
    try std.testing.expectEqual(@as(u64, 800000000000), defaults.tape.tape_capacity_bytes);

    try std.testing.expectEqual(@as(u64, 67108864), defaults.policy.chunk_target_bytes);
    try std.testing.expectEqual(@as(u64, 900), defaults.policy.seal_idle_seconds);
    try std.testing.expectEqual(@as(u8, 80), defaults.policy.staging_high_watermark_percent);
    try std.testing.expectEqual(@as(u8, 60), defaults.policy.staging_low_watermark_percent);
    try std.testing.expectEqual(@as(u8, 25), defaults.policy.reclaim_dead_percent);

    try std.testing.expectEqual(true, defaults.fuse.allow_other);
    try std.testing.expectEqual(@as(u32, 131072), defaults.fuse.max_read);
    try std.testing.expectEqualStrings("lto_charm", defaults.fuse.fsname);
    try std.testing.expectEqualStrings("lto_charm", defaults.fuse.subtype);

    try std.testing.expectEqual(@as(u32, 5000), defaults.daemon.maintenance_interval_ms);
    try std.testing.expectEqual(@as(u32, 4), defaults.daemon.workers);

    try std.testing.expectEqual(true, defaults.shares.nfs_enabled);
    try std.testing.expectEqual(@as(usize, 1), defaults.shares.nfs_clients.len);
    try std.testing.expectEqualStrings("*", defaults.shares.nfs_clients[0]);
    try std.testing.expectEqualStrings("rw,sync,no_subtree_check,sec=sys,fsid=0", defaults.shares.nfs_options);
    try std.testing.expectEqual(true, defaults.shares.samba_enabled);
    try std.testing.expectEqualStrings("lto_charm", defaults.shares.samba_share_name);
    try std.testing.expectEqualStrings("ltocharm", defaults.shares.samba_user);

    try std.testing.expectEqualStrings("127.0.0.1", defaults.web.bind);
    try std.testing.expectEqual(@as(u16, 8080), defaults.web.port);

    // policyBytes converts percentages with wide arithmetic and validated idle seconds.
    const total: u64 = 1000 * 1024 * 1024;
    const policy = defaults.policyBytes(total);
    try std.testing.expectEqual(@as(u64, 67108864), policy.chunk_target_bytes);
    try std.testing.expectEqual(@as(u64, total * 80 / 100), policy.staging_high_watermark_bytes);
    try std.testing.expectEqual(@as(u64, total * 60 / 100), policy.staging_low_watermark_bytes);
    try std.testing.expectEqual(@as(i64, 900_000_000_000), policy.seal_idle_ns);
    try std.testing.expectEqual(@as(u8, 25), policy.reclaim_dead_percent);

    const large_total: u64 = std.math.maxInt(u64);
    const large_policy = defaults.policyBytes(large_total);
    const expected_high: u64 = @intCast(@as(u128, large_total) * 80 / 100);
    const expected_low: u64 = @intCast(@as(u128, large_total) * 60 / 100);
    try std.testing.expectEqual(expected_high, large_policy.staging_high_watermark_bytes);
    try std.testing.expectEqual(expected_low, large_policy.staging_low_watermark_bytes);

    // Derived paths follow a custom state_dir when omitted.
    const derived_text =
        \\[paths]
        \\state_dir = "/data/state"
    ;
    var derived = try Config.parse(alloc, derived_text, &failure);
    defer derived.deinit();

    try std.testing.expectEqualStrings("/data/state", derived.paths.state_dir);
    try std.testing.expectEqualStrings("/data/state/staging", derived.paths.staging_dir);
    try std.testing.expectEqualStrings("/data/state/index.db", derived.paths.index_path);
    try std.testing.expectEqualStrings("/data/state/ltocharmd.log", derived.paths.log_file);
    try std.testing.expectEqualStrings("/data/state/emulator", derived.tape.emulator_dir);
    try std.testing.expectEqualStrings("/srv/lto_charm", derived.paths.mount_point);
    try std.testing.expectEqualStrings("/run/lto_charm/control.sock", derived.paths.control_socket);

    // load() reads a file up to 256 KiB and parses it.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config.toml", .data = derived_text });
    const cfg_path = try test_support.tmpPath(alloc, &tmp, "config.toml");
    defer alloc.free(cfg_path);

    var loaded = try Config.load(std.testing.io, alloc, cfg_path, &failure);
    defer loaded.deinit();
    try std.testing.expectEqualStrings("/data/state", loaded.paths.state_dir);
    try std.testing.expectEqualStrings("/data/state/staging", loaded.paths.staging_dir);
}

test "appliance config: rejects malformed and invalid configs with line numbers" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // Malformed syntax and unknown names.
    try expectParseError("[bogus]\n", error.UnknownSection, 1);
    try expectParseError("[paths]\nunknown = 1\n", error.UnknownKey, 2);
    try expectParseError("[paths]\nmount_point = \"/a\"\nmount_point = \"/b\"\n", error.DuplicateKey, 3);
    try expectParseError("[paths]\nx =\n", error.Syntax, 2);
    try expectParseError("[paths]\njust_a_line\n", error.Syntax, 2);
    try expectParseError("[paths]\nmount_point = \"/srv\n", error.Syntax, 2);
    try expectParseError("[paths]\nmount_point = \"/srv\\q\"\n", error.Syntax, 2);
    try expectParseError("[paths]\nmount_point = \"/a\" trailing\n", error.Syntax, 2);
    try expectParseError("[shares]\nnfs_clients = [\"a\" \"b\"]\n", error.Syntax, 2);
    try expectParseError("[shares]\nnfs_clients = [\"a\",,\"b\"]\n", error.Syntax, 2);
    try expectParseError("[shares]\nnfs_clients = [\"a\"\n", error.Syntax, 2);
    try expectParseError("[paths]\nmount_point = 5\n", error.InvalidValue, 2);
    try expectParseError("[web]\nport = \"80\"\n", error.InvalidValue, 2);

    // Type/enum and numeric parsing.
    try expectParseError("[tape]\nbackend = \"exa\"\n", error.InvalidValue, 2);
    try expectParseError("[tape]\ntimeout_ms = 0\n", error.InvalidRange, 2);
    try expectParseError("[tape]\ntimeout_ms = -1\n", error.InvalidRange, 2);
    try expectParseError("[tape]\ntimeout_ms = 1_000\n", error.Syntax, 2);

    // Path rules.
    try expectParseError("[paths]\nmount_point = \"srv\"\n", error.InvalidValue, 2);
    try expectParseError("[paths]\nmount_point = \"/srv lto\"\n", error.InvalidValue, 2);
    try expectParseError("[paths]\nmount_point = \"/srv\\n\"\n", error.InvalidValue, 2);
    try expectParseError("[paths]\nstate_dir = \"relative/state\"\n", error.InvalidValue, 2);
    try expectParseError("[paths]\ncontrol_socket = \"\"\n", error.InvalidRange, 2);
    {
        var long_socket: [108]u8 = undefined;
        long_socket[0] = '/';
        @memset(long_socket[1..], 'a');
        var long_buf: [160]u8 = undefined;
        const long_text = try std.fmt.bufPrint(
            &long_buf,
            "[paths]\ncontrol_socket = \"{s}\"\n",
            .{long_socket[0..]},
        );
        try expectParseError(long_text, error.InvalidRange, 2);
    }

    // SCSI device selection combinations.
    try expectParseError(
        "[tape]\nlibrary_serial = \"LIB\"\nlibrary_path = \"/dev/sg0\"\ndrive_serial = \"DRV\"\n",
        error.InvalidCombination,
        0,
    );
    try expectParseError("[tape]\nlibrary_serial = \"LIB\"\n", error.InvalidCombination, 0);

    // Emulator requirements.
    try expectParseError("[tape]\nbackend = \"emulator\"\nslots = []\n", error.InvalidRange, 0);
    try expectParseError("[tape]\nbackend = \"emulator\"\ntape_capacity_bytes = 0\n", error.InvalidRange, 0);
    try expectParseError("[tape]\nbackend = \"emulator\"\nslots = [\"T\\n1\"]\n", error.InvalidValue, 3);

    // Policy ranges and cross-field watermarks.
    try expectParseError(
        "[policy]\nstaging_high_watermark_percent = 50\nstaging_low_watermark_percent = 60\n",
        error.InvalidCombination,
        0,
    );
    try expectParseError("[policy]\nstaging_high_watermark_percent = 101\n", error.InvalidRange, 2);
    try expectParseError("[policy]\nreclaim_dead_percent = 101\n", error.InvalidRange, 2);
    try expectParseError("[policy]\nchunk_target_bytes = 0\n", error.InvalidRange, 2);
    try expectParseError("[policy]\nseal_idle_seconds = 0\n", error.InvalidRange, 2);
    try expectParseError("[policy]\nseal_idle_seconds = 31536001\n", error.InvalidRange, 2);

    // Tape numeric bounds.
    try expectParseError("[tape]\nerase_timeout_ms = 0\n", error.InvalidRange, 2);
    try expectParseError("[tape]\nmax_block_bytes = 3\n", error.InvalidRange, 2);
    try expectParseError("[tape]\nmax_block_bytes = 16777216\n", error.InvalidRange, 2);
    try expectParseError("[tape]\nmax_record_bytes = 3\n", error.InvalidRange, 2);
    try expectParseError("[tape]\nmax_record_bytes = 4294967296\n", error.InvalidRange, 2);

    // FUSE, daemon, and web ranges.
    try expectParseError("[fuse]\nmax_read = 4095\n", error.InvalidRange, 2);
    try expectParseError("[fuse]\nmax_read = 16777217\n", error.InvalidRange, 2);
    try expectParseError("[fuse]\nfsname = \"\"\n", error.InvalidValue, 2);
    try expectParseError("[daemon]\nmaintenance_interval_ms = 0\n", error.InvalidRange, 2);
    try expectParseError("[daemon]\nworkers = 0\n", error.InvalidRange, 2);
    try expectParseError("[daemon]\nworkers = 65\n", error.InvalidRange, 2);
    try expectParseError("[web]\nbind = \"\"\n", error.InvalidValue, 2);
    try expectParseError("[web]\nbind = \"127.0.0.1 \"\n", error.InvalidValue, 2);
    try expectParseError("[web]\nport = 0\n", error.InvalidRange, 2);
    try expectParseError("[web]\nport = 65536\n", error.InvalidRange, 2);

    // Share validation.
    try expectParseError("[shares]\nsamba_share_name = \"a b\"\n", error.InvalidValue, 2);
    try expectParseError("[shares]\nsamba_share_name = \"a]b\"\n", error.InvalidValue, 2);
    try expectParseError("[shares]\nsamba_user = \"\"\n", error.InvalidValue, 2);
    try expectParseError("[shares]\nnfs_clients = []\n", error.InvalidCombination, 0);
    try expectParseError("[shares]\nnfs_clients = [\"10.0.0.1 bad\"]\n", error.InvalidValue, 2);
    try expectParseError("[shares]\nnfs_options = \"rw\\nsync\"\n", error.InvalidValue, 2);
    try expectParseError("[shares]\nnfs_options = \"\"\n", error.InvalidCombination, 0);

    // checkPaths accepts existing directories and maps each failure distinctly.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "state_ok", .default_dir);
    try tmp.dir.createDir(io, "staging_ok", .default_dir);
    try tmp.dir.createDir(io, "mount_ok", .default_dir);
    const state_ok = try test_support.tmpPath(alloc, &tmp, "state_ok");
    defer alloc.free(state_ok);
    const staging_ok = try test_support.tmpPath(alloc, &tmp, "staging_ok");
    defer alloc.free(staging_ok);
    const mount_ok = try test_support.tmpPath(alloc, &tmp, "mount_ok");
    defer alloc.free(mount_ok);
    const state_missing = try test_support.tmpPath(alloc, &tmp, "state_missing");
    defer alloc.free(state_missing);
    const staging_missing = try test_support.tmpPath(alloc, &tmp, "staging_missing");
    defer alloc.free(staging_missing);
    const mount_missing = try test_support.tmpPath(alloc, &tmp, "mount_missing");
    defer alloc.free(mount_missing);

    {
        var failure = Failure{};
        var cfg = try parsePathsConfig(alloc, state_ok, staging_ok, mount_ok, &failure);
        defer cfg.deinit();
        try Config.checkPaths(io, &cfg);
    }
    {
        var failure = Failure{};
        var cfg = try parsePathsConfig(alloc, state_missing, staging_ok, mount_ok, &failure);
        defer cfg.deinit();
        try std.testing.expectError(error.StateDirUnavailable, Config.checkPaths(io, &cfg));
    }
    {
        var failure = Failure{};
        var cfg = try parsePathsConfig(alloc, state_ok, staging_missing, mount_ok, &failure);
        defer cfg.deinit();
        try std.testing.expectError(error.StagingUnavailable, Config.checkPaths(io, &cfg));
    }
    {
        var failure = Failure{};
        var cfg = try parsePathsConfig(alloc, state_ok, staging_ok, mount_missing, &failure);
        defer cfg.deinit();
        try std.testing.expectError(error.MountPointUnavailable, Config.checkPaths(io, &cfg));
    }

    // load() propagates missing files and rejects oversize files at the 256 KiB boundary.
    const missing_path = try test_support.tmpPath(alloc, &tmp, "does_not_exist.toml");
    defer alloc.free(missing_path);
    try expectLoadError(io, alloc, missing_path, error.FileNotFound);

    const max_buf = try alloc.alloc(u8, 256 * 1024);
    defer alloc.free(max_buf);
    @memset(max_buf, '#');
    try tmp.dir.writeFile(io, .{ .sub_path = "max.toml", .data = max_buf });
    const max_path = try test_support.tmpPath(alloc, &tmp, "max.toml");
    defer alloc.free(max_path);
    var max_cfg = try Config.load(io, alloc, max_path, null);
    defer max_cfg.deinit();
    try std.testing.expectEqualStrings("/srv/lto_charm", max_cfg.paths.mount_point);

    const big_buf = try alloc.alloc(u8, 256 * 1024 + 1);
    defer alloc.free(big_buf);
    @memset(big_buf, '#');
    try tmp.dir.writeFile(io, .{ .sub_path = "big.toml", .data = big_buf });
    const big_path = try test_support.tmpPath(alloc, &tmp, "big.toml");
    defer alloc.free(big_path);
    var failure = Failure{};
    if (Config.load(io, alloc, big_path, &failure)) |loaded| {
        var cfg = loaded;
        cfg.deinit();
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expectEqual(error.ConfigTooLarge, err);
    }
    try std.testing.expectEqual(@as(usize, 0), failure.line);
    try std.testing.expect(failure.message.len > 0);
}

test "appliance config: validates SCSI record bounds and emulator header capacity" {
    const alloc = std.testing.allocator;
    // SCSI exact fit: chunk_target_bytes + 56 bytes CHUNK_OVERHEAD == max_record_bytes.
    {
        var failure = Failure{};
        const exact = "[tape]\nbackend = \"scsi\"\nmax_record_bytes = 1000\n[policy]\nchunk_target_bytes = 944\n";
        var cfg = try Config.parse(alloc, exact, &failure);
        cfg.deinit();
        try std.testing.expectEqual(@as(usize, 0), failure.line);
    }
    // One byte over is rejected with a clear message.
    {
        var failure = Failure{};
        const over = "[tape]\nbackend = \"scsi\"\nmax_record_bytes = 1000\n[policy]\nchunk_target_bytes = 945\n";
        try std.testing.expectError(error.InvalidCombination, Config.parse(alloc, over, &failure));
        try std.testing.expect(std.mem.indexOf(u8, failure.message, "56") != null);
        try std.testing.expect(std.mem.indexOf(u8, failure.message, "max_record_bytes") != null);
    }
    // Extreme chunk_target values are clamped to u32 and rejected safely without overflow.
    {
        var failure = Failure{};
        const extreme = "[tape]\nbackend = \"scsi\"\nmax_record_bytes = 4294967295\n[policy]\nchunk_target_bytes = 18446744073709551615\n";
        try std.testing.expectError(error.InvalidCombination, Config.parse(alloc, extreme, &failure));
        try std.testing.expect(failure.message.len > 0);
    }
    {
        var failure = Failure{};
        const tiny = "[tape]\nbackend = \"scsi\"\nmax_record_bytes = 4\n[policy]\nchunk_target_bytes = 1\n";
        try std.testing.expectError(error.InvalidCombination, Config.parse(alloc, tiny, &failure));
    }
    // Emulator ignores SCSI max_record_bytes bounds.
    {
        var failure = Failure{};
        const emu = "[tape]\nbackend = \"emulator\"\nslots = [\"T1\"]\nmax_record_bytes = 4\ntape_capacity_bytes = 1000\n[policy]\nchunk_target_bytes = 999999999999\n";
        var cfg = try Config.parse(alloc, emu, &failure);
        cfg.deinit();
    }
    // Emulator capacity must fit the actual barcode-dependent header record.
    {
        var failure = Failure{};
        // barcode "ABC" length 3 -> headerRecordLen = 78 + 3 = 81.
        const exact = "[tape]\nbackend = \"emulator\"\nslots = [\"ABC\"]\ntape_capacity_bytes = 81\n";
        var cfg = try Config.parse(alloc, exact, &failure);
        cfg.deinit();
    }
    {
        var failure = Failure{};
        const too_small = "[tape]\nbackend = \"emulator\"\nslots = [\"ABC\"]\ntape_capacity_bytes = 80\n";
        try std.testing.expectError(error.InvalidCombination, Config.parse(alloc, too_small, &failure));
        try std.testing.expect(std.mem.indexOf(u8, failure.message, "header record") != null);
    }
    {
        var long_slot: [1025]u8 = undefined;
        @memset(&long_slot, 'a');
        var long_buf: [1200]u8 = undefined;
        const text = try std.fmt.bufPrint(
            &long_buf,
            "[tape]\nbackend = \"emulator\"\nslots = [\"{s}\"]\ntape_capacity_bytes = 100000\n",
            .{long_slot[0..]},
        );
        var failure = Failure{};
        try std.testing.expectError(error.InvalidRange, Config.parse(alloc, text, &failure));
    }
}
