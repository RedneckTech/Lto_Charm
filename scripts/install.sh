#!/usr/bin/env bash
set -euo pipefail
shopt -u patsub_replacement 2>/dev/null || true

usage() {
    cat <<'EOF'
Usage: install.sh [OPTIONS]

Install lto_charm binaries, systemd units, and generated share configuration.

Options:
  --root DIR      Destination root for installed system files (default: /)
  --config PATH   Configuration file path (default: <root>/etc/lto_charm/config.toml)
  --bin-dir DIR   Directory containing built ltocharmd and ltocharm
                  (default: <repo>/zig-out/bin)
  --no-web        Do not enable/start ltocharm-web.service
  --help          Show this help and exit

Configured paths (state_dir, staging_dir, mount_point) are read from the
configuration file and used as absolute paths regardless of --root.
EOF
}

die() {
    echo "error: $*" >&2
    exit 1
}

ROOT="/"
CONFIG=""
BIN_DIR=""
NO_WEB=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --root)
            [[ $# -ge 2 ]] || die "--root requires a directory"
            ROOT="$2"
            shift 2
            ;;
        --config)
            [[ $# -ge 2 ]] || die "--config requires a path"
            CONFIG="$2"
            shift 2
            ;;
        --bin-dir)
            [[ $# -ge 2 ]] || die "--bin-dir requires a directory"
            BIN_DIR="$2"
            shift 2
            ;;
        --no-web)
            NO_WEB=1
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            echo "error: unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

[[ -n "$ROOT" ]] || die "--root must not be empty"
if [[ "$ROOT" != "/" ]]; then
    while [[ "$ROOT" == */ ]]; do
        ROOT="${ROOT%/}"
    done
    [[ -n "$ROOT" ]] || ROOT="/"
fi

root_path() {
    if [[ "$ROOT" == "/" ]]; then
        printf '%s' "$1"
    else
        printf '%s%s' "$ROOT" "$1"
    fi
}

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$SCRIPT_DIR/.." && pwd)"

if [[ -z "$BIN_DIR" ]]; then
    BIN_DIR="$REPO/zig-out/bin"
fi
if [[ -z "$CONFIG" ]]; then
    CONFIG="$(root_path /etc/lto_charm/config.toml)"
fi

# Path used by installed systemd units. For an isolated --root install, strip
# the staging root so the unit runs against the target system's path.
if [[ "$ROOT" == "/" ]]; then
    RUNTIME_CONFIG="$CONFIG"
elif [[ "$CONFIG" == "$ROOT"/* ]]; then
    RUNTIME_CONFIG="${CONFIG#"$ROOT"}"
    [[ -n "$RUNTIME_CONFIG" ]] || RUNTIME_CONFIG="/"
else
    RUNTIME_CONFIG="$CONFIG"
fi

systemd_config_arg() {
    local path="$1"
    local escaped="${path//\\/\\\\}"
    escaped="${escaped//\"/\\\"}"
    escaped="${escaped//%/%%}"
    escaped="${escaped//\$/\$\$}"
    printf '"%s"' "$escaped"
}

install_unit_with_config() {
    local src="$1"
    local dest="$2"
    local content
    content="$(<"$src")"
    content="${content//\/etc\/lto_charm\/config.toml/$CONFIG_ARG}"
    printf '%s\n' "$content" > "$dest"
    chmod 644 "$dest"
}

EXAMPLE_CONFIG="$REPO/packaging/config.example.toml"
WEB_SOURCE="$REPO/web/ltocharm_web.py"
UNIT_DAEMON="$REPO/packaging/systemd/ltocharmd.service"
UNIT_WEB="$REPO/packaging/systemd/ltocharm-web.service"

# Missing config: copy the example and exit so the admin can edit it first.
if [[ ! -f "$CONFIG" ]]; then
    [[ -f "$EXAMPLE_CONFIG" ]] || die "example configuration not found: $EXAMPLE_CONFIG"
    mkdir -p "$(dirname -- "$CONFIG")"
    cp -- "$EXAMPLE_CONFIG" "$CONFIG"
    echo "Created $CONFIG from example; edit device serials/paths and re-run installer."
    exit 1
fi

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

# Always required, regardless of --root.
require_cmd python3
[[ -x "$BIN_DIR/ltocharmd" ]] || die "source binary not found or not executable: $BIN_DIR/ltocharmd"
[[ -x "$BIN_DIR/ltocharm" ]] || die "source binary not found or not executable: $BIN_DIR/ltocharm"
[[ -f "$WEB_SOURCE" ]] || die "web dashboard not found: $WEB_SOURCE"
[[ -f "$UNIT_DAEMON" ]] || die "systemd unit not found: $UNIT_DAEMON"
[[ -f "$UNIT_WEB" ]] || die "systemd unit not found: $UNIT_WEB"

get_config() {
    local field="$1" value
    if ! value="$("$BIN_DIR/ltocharm" --config "$CONFIG" config get "$field")"; then
        die "failed to read '$field' from configuration: $CONFIG"
    fi
    printf '%s\n' "$value"
}

STATE_DIR="$(get_config state_dir)"
STAGING_DIR="$(get_config staging_dir)"
MOUNT_POINT="$(get_config mount_point)"
NFS_ENABLED="$(get_config nfs_enabled)"
SAMBA_ENABLED="$(get_config samba_enabled)"

# Host dependency checks apply only to a live root install.
if [[ "$ROOT" == "/" ]]; then
    require_cmd systemctl
    require_cmd findmnt
    if [[ "$NFS_ENABLED" == "true" ]]; then
        require_cmd exportfs
    fi
    if [[ "$SAMBA_ENABLED" == "true" ]]; then
        require_cmd smbd
    fi
fi

mkdir -p "$STATE_DIR" "$MOUNT_POINT"

# Staging must be a writable ZFS dataset root on a live root install.
if [[ "$ROOT" == "/" ]]; then
    [[ -d "$STAGING_DIR" ]] || die "staging_dir does not exist: $STAGING_DIR"
    [[ -w "$STAGING_DIR" ]] || die "staging_dir is not writable: $STAGING_DIR"

    mount_target="$(findmnt -n -o TARGET -T "$STAGING_DIR")" \
        || die "could not determine mount point for staging_dir: $STAGING_DIR"
    while [[ "$mount_target" != "/" && "$mount_target" == */ ]]; do
        mount_target="${mount_target%/}"
    done
    staging_cmp="$STAGING_DIR"
    while [[ "$staging_cmp" != "/" && "$staging_cmp" == */ ]]; do
        staging_cmp="${staging_cmp%/}"
    done
    [[ "$mount_target" == "$staging_cmp" ]] \
        || die "staging_dir must be a mount point root (got mount '$mount_target' for '$STAGING_DIR')"

    fstype="$(findmnt -n -o FSTYPE -T "$STAGING_DIR")" \
        || die "could not determine filesystem type for staging_dir: $STAGING_DIR"
    fstype="${fstype//[[:space:]]/}"
    [[ "$fstype" == "zfs" ]] \
        || die "staging_dir must be on ZFS (found '$fstype' at $STAGING_DIR)"
fi

# Validate configuration before installing anything. This checks that
# state_dir, staging_dir, and mount_point exist as directories.
if ! "$BIN_DIR/ltocharm" --config "$CONFIG" config check >/dev/null; then
    die "configuration check failed for $CONFIG"
fi

BIN_DEST_DIR="$(root_path /usr/lib/lto_charm/bin)"
WEB_DEST_DIR="$(root_path /usr/lib/lto_charm/web)"
UNIT_DEST_DIR="$(root_path /etc/systemd/system)"
EXPORTS_DEST_DIR="$(root_path /etc/exports.d)"
SAMBA_DEST_DIR="$(root_path /etc/samba/smb.d)"
EXPORTS_FILE="$EXPORTS_DEST_DIR/lto_charm.exports"
SAMBA_FRAGMENT="$SAMBA_DEST_DIR/lto_charm.conf"
SMB_CONF="$(root_path /etc/samba/smb.conf)"

mkdir -p "$BIN_DEST_DIR" "$WEB_DEST_DIR" "$UNIT_DEST_DIR" \
    "$EXPORTS_DEST_DIR" "$SAMBA_DEST_DIR"

cp -- "$BIN_DIR/ltocharmd" "$BIN_DEST_DIR/ltocharmd"
cp -- "$BIN_DIR/ltocharm" "$BIN_DEST_DIR/ltocharm"
chmod 755 "$BIN_DEST_DIR/ltocharmd" "$BIN_DEST_DIR/ltocharm"

cp -- "$WEB_SOURCE" "$WEB_DEST_DIR/ltocharm_web.py"
chmod 755 "$WEB_DEST_DIR/ltocharm_web.py"

CONFIG_ARG="$(systemd_config_arg "$RUNTIME_CONFIG")"
install_unit_with_config "$UNIT_DAEMON" "$UNIT_DEST_DIR/ltocharmd.service"
install_unit_with_config "$UNIT_WEB" "$UNIT_DEST_DIR/ltocharm-web.service"

# Emit share configuration (comments only when a share is disabled).
"$BIN_DIR/ltocharm" --config "$CONFIG" config shares nfs > "$EXPORTS_FILE"
"$BIN_DIR/ltocharm" --config "$CONFIG" config shares samba > "$SAMBA_FRAGMENT"

SMB_INCLUDE='include = /etc/samba/smb.d/lto_charm.conf'
if [[ -f "$SMB_CONF" ]]; then
    if ! grep -Eq '^[[:space:]]*include = /etc/samba/smb\.d/lto_charm\.conf[[:space:]]*$' "$SMB_CONF"; then
        printf '\n%s\n' "$SMB_INCLUDE" >> "$SMB_CONF"
    fi
else
    printf '[global]\n   %s\n' "$SMB_INCLUDE" > "$SMB_CONF"
fi

if [[ "$ROOT" == "/" ]]; then
    systemctl daemon-reload
    systemctl enable --now ltocharmd.service
    if [[ "$NO_WEB" -eq 0 ]]; then
        systemctl enable --now ltocharm-web.service
    fi
    if [[ "$NFS_ENABLED" == "true" ]]; then
        exportfs -ra
        systemctl try-restart nfs-server 2>/dev/null || true
    fi
    if [[ "$SAMBA_ENABLED" == "true" ]]; then
        systemctl try-restart smbd 2>/dev/null || true
    fi
fi

echo
echo "lto_charm install summary (root: $ROOT)"
echo "  daemon:  $BIN_DEST_DIR/ltocharmd"
echo "  CLI:     $BIN_DEST_DIR/ltocharm"
echo "  web:     $WEB_DEST_DIR/ltocharm_web.py"
echo "  units:   $UNIT_DEST_DIR/ltocharmd.service, $UNIT_DEST_DIR/ltocharm-web.service"
echo "  config:  $CONFIG"
echo "  exports: $EXPORTS_FILE"
echo "  samba:   $SAMBA_FRAGMENT (include in $SMB_CONF)"
echo
echo "Next steps:"
echo "  1. Edit $CONFIG to set tape serials/paths (or the emulator backend)."
if [[ "$ROOT" == "/" ]]; then
    echo "  2. Services are enabled and started."
else
    echo "  2. On the target system, run:"
    echo "       systemctl daemon-reload"
    echo "       systemctl enable --now ltocharmd.service"
    if [[ "$NO_WEB" -eq 0 ]]; then
        echo "       systemctl enable --now ltocharm-web.service"
    fi
    if [[ "$NFS_ENABLED" == "true" ]]; then
        echo "       exportfs -ra"
        echo "       systemctl try-restart nfs-server || true"
    fi
    if [[ "$SAMBA_ENABLED" == "true" ]]; then
        echo "       systemctl try-restart smbd || true"
    fi
fi
echo "  3. Create a Samba password if needed: smbpasswd -a <samba_user>"
