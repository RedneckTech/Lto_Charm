#!/usr/bin/env bash
# Smoke-test a packaged release tarball: verify layout and run the bundled installer.
set -euo pipefail

if [[ $# -ne 1 ]]; then
    echo "usage: test_release_tarball.sh TARBALL" >&2
    exit 2
fi

TARBALL="$1"
[[ -f "$TARBALL" ]] || { echo "error: tarball not found: $TARBALL" >&2; exit 1; }
TARBALL="$(cd -- "$(dirname -- "$TARBALL")" && pwd)/$(basename -- "$TARBALL")"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

tar -xzf "$TARBALL" -C "$TMP"
PKGDIR="$(find "$TMP" -mindepth 1 -maxdepth 1 -type d -name 'lto_charm-*' -print | head -n 1)"
[[ -n "$PKGDIR" ]] || { echo "error: no lto_charm-* directory in tarball" >&2; exit 1; }

for rel in \
    zig-out/bin/ltocharmd \
    zig-out/bin/ltocharm \
    web/ltocharm_web.py \
    packaging/config.example.toml \
    packaging/systemd/ltocharmd.service \
    packaging/systemd/ltocharm-web.service \
    scripts/install.sh \
    docs/ci.md; do
    [[ -e "$PKGDIR/$rel" ]] || { echo "error: tarball missing $rel" >&2; exit 1; }
done
[[ -x "$PKGDIR/zig-out/bin/ltocharmd" && -x "$PKGDIR/zig-out/bin/ltocharm" ]] \
    || { echo "error: tarball binaries are not executable" >&2; exit 1; }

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
nfs_enabled = false
samba_enabled = false

[web]
port = 8080
EOF

# The bundled installer must work with its default --bin-dir from the extracted tarball.
bash "$PKGDIR/scripts/install.sh" \
    --root "$TMP/root" \
    --config "$TMP/config.toml" \
    --no-web >/dev/null

[[ -x "$TMP/root/usr/lib/lto_charm/bin/ltocharmd" ]] \
    || { echo "error: installer did not install ltocharmd" >&2; exit 1; }
[[ -x "$TMP/root/usr/lib/lto_charm/bin/ltocharm" ]] \
    || { echo "error: installer did not install ltocharm" >&2; exit 1; }

echo "release tarball smoke OK: $(basename -- "$TARBALL")"
