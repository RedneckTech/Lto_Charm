#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: share-smoke.sh --mount DIR

Exercise basic file, directory, permission, hard-link, and symlink operations
on a mounted NFS/Samba share (or any writable directory for a self-test).
EOF
}

MOUNT=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --mount)
            [[ $# -ge 2 ]] || { echo "error: --mount requires a directory" >&2; exit 2; }
            MOUNT="$2"
            shift 2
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

if [[ -z "$MOUNT" ]]; then
    echo "error: --mount DIR is required" >&2
    usage >&2
    exit 2
fi
if [[ ! -d "$MOUNT" ]]; then
    echo "error: mount directory does not exist: $MOUNT" >&2
    exit 1
fi

BASE="$MOUNT/.lto_charm_smoke_$$"
cleanup() {
    rm -rf -- "$BASE"
}
trap cleanup EXIT

mkdir -p "$BASE/sub"

CONTENT="lto_charm share smoke $$"
printf '%s\n' "$CONTENT" > "$BASE/sub/file.txt"
grep -Fqx -- "$CONTENT" "$BASE/sub/file.txt"

cp -- "$BASE/sub/file.txt" "$BASE/sub/copy.txt"
mv -- "$BASE/sub/copy.txt" "$BASE/sub/moved.txt"
chmod 600 "$BASE/sub/moved.txt"

ln -- "$BASE/sub/moved.txt" "$BASE/sub/hardlink.txt"
[[ "$(cat "$BASE/sub/hardlink.txt")" == "$CONTENT" ]]

ln -s -- "moved.txt" "$BASE/sub/symlink.txt"
[[ "$(readlink "$BASE/sub/symlink.txt")" == "moved.txt" ]]
grep -Fqx -- "$CONTENT" "$BASE/sub/symlink.txt"

touch "$BASE/sub/touched.txt"

mv -- "$BASE/sub" "$BASE/sub-renamed"

rm -f -- "$BASE/sub-renamed/symlink.txt" "$BASE/sub-renamed/moved.txt" \
    "$BASE/sub-renamed/hardlink.txt" "$BASE/sub-renamed/file.txt" \
    "$BASE/sub-renamed/touched.txt"
rmdir -- "$BASE/sub-renamed"
rmdir -- "$BASE"

trap - EXIT
echo "share smoke OK"
