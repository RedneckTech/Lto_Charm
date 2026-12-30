#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$SCRIPT_DIR/.." && pwd)"
INSTALLER="$REPO/scripts/install.sh"
SMOKE="$REPO/scripts/share-smoke.sh"
BIN_DIR="$REPO/zig-out/bin"

if [[ ! -x "$BIN_DIR/ltocharmd" || ! -x "$BIN_DIR/ltocharm" ]]; then
    (cd "$REPO" && zig build)
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

assert_file() {
    [[ -f "$1" ]] || fail "expected file: $1"
}

assert_contains() {
    local file="$1" needle="$2"
    grep -Fq -- "$needle" "$file" || fail "expected '$needle' in $file"
}

run_expect_fail() {
    local rc=0
    "$@" >"$TMP/cmd.out" 2>"$TMP/cmd.err" || rc=$?
    [[ "$rc" -ne 0 ]] || fail "expected failure (rc=0): $*"
}

run_expect_ok() {
    local rc=0
    "$@" >"$TMP/cmd.out" 2>"$TMP/cmd.err" || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        cat "$TMP/cmd.err" >&2 || true
        fail "expected success (rc=$rc): $*"
    fi
}

# 1. Missing config: installer copies example and exits nonzero.
run_expect_fail bash "$INSTALLER" \
    --root "$TMP/root1" \
    --config "$TMP/root1/etc/lto_charm/config.toml" \
    --bin-dir "$BIN_DIR"
assert_file "$TMP/root1/etc/lto_charm/config.toml"
cmp -s "$REPO/packaging/config.example.toml" "$TMP/root1/etc/lto_charm/config.toml" \
    || fail "missing config was not copied from example"
assert_contains "$TMP/cmd.out" "Created $TMP/root1/etc/lto_charm/config.toml from example"
echo "PASS: missing config copies example and exits nonzero"

# 2. Valid emulator config installs files and emits shares idempotently.
mkdir -p "$TMP/state" "$TMP/staging" "$TMP/mount" "$TMP/emulator"
cat >"$TMP/config.toml" <<EOF
[paths]
mount_point = "$TMP/mount"
state_dir = "$TMP/state"
staging_dir = "$TMP/staging"
index_path = "$TMP/state/index.db"
control_socket = "$TMP/state/control.sock"
log_file = "$TMP/state/ltocharmd.log"

[tape]
backend = "emulator"
emulator_dir = "$TMP/emulator"
slots = ["T1"]

[policy]
chunk_target_bytes = 67108864
seal_idle_seconds = 900
staging_high_watermark_percent = 80
staging_low_watermark_percent = 60
reclaim_dead_percent = 25

[fuse]
allow_other = false

[shares]
nfs_enabled = true
nfs_clients = ["192.168.1.0/24"]
samba_enabled = true

[web]
port = 8080
EOF

run_expect_ok bash "$INSTALLER" \
    --root "$TMP/root" \
    --config "$TMP/config.toml" \
    --bin-dir "$BIN_DIR" \
    --no-web

ROOT="$TMP/root"
assert_file "$ROOT/usr/lib/lto_charm/bin/ltocharmd"
assert_file "$ROOT/usr/lib/lto_charm/bin/ltocharm"
assert_file "$ROOT/usr/lib/lto_charm/web/ltocharm_web.py"
assert_file "$ROOT/etc/systemd/system/ltocharmd.service"
assert_file "$ROOT/etc/systemd/system/ltocharm-web.service"
assert_file "$ROOT/etc/exports.d/lto_charm.exports"
assert_file "$ROOT/etc/samba/smb.d/lto_charm.conf"
assert_file "$ROOT/etc/samba/smb.conf"

[[ -x "$ROOT/usr/lib/lto_charm/bin/ltocharmd" ]] || fail "ltocharmd not executable"
[[ -x "$ROOT/usr/lib/lto_charm/bin/ltocharm" ]] || fail "ltocharm not executable"
[[ -x "$ROOT/usr/lib/lto_charm/web/ltocharm_web.py" ]] || fail "web script not executable"

assert_contains "$ROOT/etc/exports.d/lto_charm.exports" "$TMP/mount"
assert_contains "$ROOT/etc/exports.d/lto_charm.exports" "192.168.1.0/24("
assert_contains "$ROOT/etc/exports.d/lto_charm.exports" "rw,sync"

assert_contains "$ROOT/etc/samba/smb.d/lto_charm.conf" "[lto_charm]"
assert_contains "$ROOT/etc/samba/smb.d/lto_charm.conf" "path = $TMP/mount"
assert_contains "$ROOT/etc/samba/smb.d/lto_charm.conf" "valid users = ltocharm"

assert_contains "$ROOT/etc/samba/smb.conf" "include = /etc/samba/smb.d/lto_charm.conf"

assert_contains "$ROOT/etc/systemd/system/ltocharmd.service" \
    "ExecStart=/usr/lib/lto_charm/bin/ltocharmd --config \"$TMP/config.toml\""
assert_contains "$ROOT/etc/systemd/system/ltocharm-web.service" \
    "ExecStart=/usr/bin/env python3 /usr/lib/lto_charm/web/ltocharm_web.py --config \"$TMP/config.toml\""

run_expect_ok bash "$INSTALLER" \
    --root "$TMP/root" \
    --config "$TMP/config.toml" \
    --bin-dir "$BIN_DIR" \
    --no-web
count="$(grep -Fc -- 'include = /etc/samba/smb.d/lto_charm.conf' "$ROOT/etc/samba/smb.conf")"
[[ "$count" -eq 1 ]] || fail "samba include duplicated: count=$count"
echo "PASS: valid config installs files, emits shares, and is idempotent"

# 3. Invalid config exits nonzero before installing binaries.
cat >"$TMP/bad.toml" <<EOF
[paths]
mount_point = "relative/path"
state_dir = "$TMP/state"
staging_dir = "$TMP/staging"

[tape]
backend = "emulator"
emulator_dir = "$TMP/emulator"
EOF
run_expect_fail bash "$INSTALLER" \
    --root "$TMP/root3" \
    --config "$TMP/bad.toml" \
    --bin-dir "$BIN_DIR" \
    --no-web
[[ ! -e "$TMP/root3/usr/lib/lto_charm/bin/ltocharmd" ]] \
    || fail "invalid config installed binaries"
echo "PASS: invalid config exits nonzero before installing"

# 4. Missing source binaries exit nonzero.
run_expect_fail bash "$INSTALLER" \
    --root "$TMP/root4" \
    --config "$TMP/config.toml" \
    --bin-dir "$TMP/nonexistent" \
    --no-web
echo "PASS: missing source binaries exit nonzero"

# 5. Default config path under --root: units use the target runtime path and
# repeat installation remains idempotent even with whitespace in --root.
ROOT_DEFAULT="$TMP/root default"
DEFAULT_STATE="$TMP/default state"
DEFAULT_STAGING="$TMP/default staging"
DEFAULT_MOUNT="$TMP/default_mount"
DEFAULT_EMU="$TMP/default_emulator"
mkdir -p "$ROOT_DEFAULT/etc/lto_charm" "$DEFAULT_STATE" "$DEFAULT_STAGING" "$DEFAULT_MOUNT" "$DEFAULT_EMU"
cat >"$ROOT_DEFAULT/etc/lto_charm/config.toml" <<EOF
[paths]
mount_point = "$DEFAULT_MOUNT"
state_dir = "$DEFAULT_STATE"
staging_dir = "$DEFAULT_STAGING"
[tape]
backend = "emulator"
emulator_dir = "$DEFAULT_EMU"
slots = ["T1"]
[shares]
nfs_enabled = true
nfs_clients = ["192.168.1.0/24"]
samba_enabled = true
samba_share_name = "lto_default"
EOF
run_expect_ok bash "$INSTALLER" \
    --root "$ROOT_DEFAULT" \
    --bin-dir "$BIN_DIR" \
    --no-web
assert_contains "$ROOT_DEFAULT/etc/systemd/system/ltocharmd.service" \
    "ExecStart=/usr/lib/lto_charm/bin/ltocharmd --config \"/etc/lto_charm/config.toml\""
assert_contains "$ROOT_DEFAULT/etc/systemd/system/ltocharm-web.service" \
    "ExecStart=/usr/bin/env python3 /usr/lib/lto_charm/web/ltocharm_web.py --config \"/etc/lto_charm/config.toml\""
assert_contains "$ROOT_DEFAULT/etc/exports.d/lto_charm.exports" "$DEFAULT_MOUNT"
assert_contains "$ROOT_DEFAULT/etc/samba/smb.d/lto_charm.conf" "[lto_default]"
run_expect_ok bash "$INSTALLER" \
    --root "$ROOT_DEFAULT" \
    --bin-dir "$BIN_DIR" \
    --no-web
count="$(grep -Fc -- 'include = /etc/samba/smb.d/lto_charm.conf' "$ROOT_DEFAULT/etc/samba/smb.conf")"
[[ "$count" -eq 1 ]] || fail "default-path samba include duplicated: count=$count"
echo "PASS: default config path uses runtime path and repeats idempotently"

# 6. Custom config path with whitespace under --root: units quote the same
# runtime config and generated shares come from that config.
ROOT_WS="$TMP/root with space"
WS_CONFIG="$ROOT_WS/etc/lto_charm/custom configs/daemon config.toml"
WS_STATE="$TMP/ws state"
WS_STAGING="$TMP/ws staging"
WS_MOUNT="$TMP/ws_mount"
WS_EMU="$TMP/ws emulator"
mkdir -p "$(dirname -- "$WS_CONFIG")" "$WS_STATE" "$WS_STAGING" "$WS_MOUNT" "$WS_EMU"
cat >"$WS_CONFIG" <<EOF
[paths]
mount_point = "$WS_MOUNT"
state_dir = "$WS_STATE"
staging_dir = "$WS_STAGING"
[tape]
backend = "emulator"
emulator_dir = "$WS_EMU"
slots = ["T1"]
[shares]
nfs_enabled = true
nfs_clients = ["10.0.0.0/8"]
samba_enabled = true
samba_share_name = "lto_ws"
EOF
run_expect_ok bash "$INSTALLER" \
    --root "$ROOT_WS" \
    --config "$WS_CONFIG" \
    --bin-dir "$BIN_DIR" \
    --no-web
assert_contains "$ROOT_WS/etc/systemd/system/ltocharmd.service" \
    "ExecStart=/usr/lib/lto_charm/bin/ltocharmd --config \"/etc/lto_charm/custom configs/daemon config.toml\""
assert_contains "$ROOT_WS/etc/systemd/system/ltocharm-web.service" \
    "ExecStart=/usr/bin/env python3 /usr/lib/lto_charm/web/ltocharm_web.py --config \"/etc/lto_charm/custom configs/daemon config.toml\""
assert_contains "$ROOT_WS/etc/exports.d/lto_charm.exports" "$WS_MOUNT"
assert_contains "$ROOT_WS/etc/exports.d/lto_charm.exports" "10.0.0.0/8("
assert_contains "$ROOT_WS/etc/samba/smb.d/lto_charm.conf" "[lto_ws]"
assert_contains "$ROOT_WS/etc/samba/smb.d/lto_charm.conf" "path = $WS_MOUNT"
run_expect_ok bash "$INSTALLER" \
    --root "$ROOT_WS" \
    --config "$WS_CONFIG" \
    --bin-dir "$BIN_DIR" \
    --no-web
count="$(grep -Fc -- 'include = /etc/samba/smb.d/lto_charm.conf' "$ROOT_WS/etc/samba/smb.conf")"
[[ "$count" -eq 1 ]] || fail "custom-path samba include duplicated: count=$count"
units="$(grep -Fc -- "/etc/lto_charm/custom configs/daemon config.toml" "$ROOT_WS/etc/systemd/system/ltocharmd.service")"
[[ "$units" -eq 1 ]] || fail "custom config appeared $units times in daemon unit"
echo "PASS: custom whitespace config path is consistent and repeats idempotently"

# 7. Share smoke test on a plain directory.
mkdir -p "$TMP/smoke-mount"
run_expect_ok bash "$SMOKE" --mount "$TMP/smoke-mount"
assert_contains "$TMP/cmd.out" "share smoke OK"
leftovers="$(find "$TMP/smoke-mount" -mindepth 1 -name '.lto_charm_smoke_*' -print)"
[[ -z "$leftovers" ]] || fail "share smoke left behind: $leftovers"
echo "PASS: share smoke test"

echo "All install tests passed"
