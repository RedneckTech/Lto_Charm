#!/usr/bin/env bash
# Extended nightly stress loop: repeated Debug/ReleaseSafe test runs, mounted FUSE, web, installer.
set -euo pipefail

cd "$(dirname "$0")/.."
iterations="${STRESS_ITERATIONS:-5}"
if ! [[ "$iterations" =~ ^[1-9][0-9]*$ ]]; then
    echo "STRESS_ITERATIONS must be a positive integer, got: $iterations" >&2
    exit 2
fi
out="${STRESS_LOG_DIR:-stress-logs}"
rm -rf "$out"
mkdir -p "$out"

bins="$(mktemp -d)"
trap 'rm -rf "$bins"' EXIT

zig build test-bin -Doptimize=Debug
cp zig-out/bin/ltocharm-tests "$bins/tests-debug"
zig build test-bin -Doptimize=ReleaseSafe
cp zig-out/bin/ltocharm-tests "$bins/tests-release-safe"
zig build

leaked_fuse_mounts() {
    local count
    count=$(grep -c 'fuse.lto_charm' /proc/self/mountinfo 2>/dev/null || true)
    echo "${count:-0}"
}

for i in $(seq 1 "$iterations"); do
    echo "== stress iteration $i/$iterations =="
    for mode in debug release-safe; do
        bin="$bins/tests-$mode"
        plain_log="$out/${mode}-plain-$i.log"
        fuse_log="$out/${mode}-fuse-$i.log"

        "$bin" >"$plain_log" 2>&1 || {
            tail -n 50 "$plain_log" >&2
            echo "plain $mode run failed (iteration $i)" >&2
            exit 1
        }

        LTO_CHARM_FUSE_TESTS=1 "$bin" >"$fuse_log" 2>&1 || {
            tail -n 50 "$fuse_log" >&2
            echo "FUSE $mode run failed (iteration $i)" >&2
            exit 1
        }
        if grep -q "SKIP" "$fuse_log"; then
            echo "FUSE tests skipped in $mode iteration $i" >&2
            exit 1
        fi
        if ! grep -qE "All [0-9]+ tests passed\\." "$fuse_log"; then
            tail -n 50 "$fuse_log" >&2
            echo "unexpected FUSE $mode test summary (iteration $i)" >&2
            exit 1
        fi
        if [ "$(leaked_fuse_mounts)" -ne 0 ]; then
            echo "leaked lto_charm FUSE mount after $mode iteration $i" >&2
            grep 'fuse.lto_charm' /proc/self/mountinfo >&2 || true
            exit 1
        fi
    done

    python3 -m unittest discover -s web -p 'test_*.py' >"$out/web-tests-$i.log" 2>&1
    bash scripts/test_install.sh >"$out/install-tests-$i.log" 2>&1
done

echo "stress OK: $iterations iterations"
