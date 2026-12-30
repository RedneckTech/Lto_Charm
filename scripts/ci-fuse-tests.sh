#!/usr/bin/env bash
# Run the full test binary with mounted FUSE integration enabled and fail if any test skipped.
set -euo pipefail

cd "$(dirname "$0")/.."
log="${1:-fuse-tests.log}"
mkdir -p "$(dirname -- "$log")"
zig build test-bin -Doptimize=Debug

set +e
LTO_CHARM_FUSE_TESTS=1 ./zig-out/bin/ltocharm-tests >"$log" 2>&1
rc=$?
set -e
tail -n 25 "$log"

if [ "$rc" -ne 0 ]; then
    echo "FUSE test run failed with exit code $rc" >&2
    exit "$rc"
fi
if grep -q "SKIP" "$log"; then
    echo "ERROR: one or more FUSE-gated tests were skipped" >&2
    exit 1
fi
if ! grep -qE "All [0-9]+ tests passed\\." "$log"; then
    echo "ERROR: unexpected test summary (expected all tests passed)" >&2
    exit 1
fi
leaked="$(grep 'fuse.lto_charm' /proc/self/mountinfo || true)"
if [[ -n "$leaked" ]]; then
    echo "ERROR: leaked lto_charm FUSE mounts:" >&2
    printf '%s\n' "$leaked" >&2
    exit 1
fi
echo "FUSE integration tests passed with no skips and no leaked mounts"
