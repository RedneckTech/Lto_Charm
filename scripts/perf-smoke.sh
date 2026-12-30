#!/usr/bin/env bash
# Build and run the ReleaseSafe performance smoke benchmark.
set -euo pipefail

cd "$(dirname "$0")/.."
zig build bench -Doptimize=ReleaseSafe

results="${PERF_RESULTS:-perf-results.json}"
report="${PERF_REPORT:-perf-report.md}"
./zig-out/bin/ltocharm-bench --json >"$results"
python3 scripts/perf_check.py "$results" --baseline perf/baseline.json --report "$report"
