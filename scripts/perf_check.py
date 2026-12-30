#!/usr/bin/env python3
"""Compare a ltocharm-bench JSON result against the regression budget."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

DEFAULTS = {
    "files": 200,
    "file_size_bytes": 4096,
    "baseline_total_ms": 406,
    "max_total_ms": 4000,
    "min_files_per_sec": 50,
}


def load_json(path: Path) -> dict:
    with path.open(encoding="utf-8") as handle:
        data = json.load(handle)
    if not isinstance(data, dict):
        raise ValueError(f"{path}: expected a JSON object")
    return data


def check(results: dict, baseline: dict) -> tuple[list[str], list[str]]:
    lines: list[str] = []
    errors: list[str] = []
    files = results.get("files")
    size = results.get("file_size_bytes")
    total_ms = results.get("total_ms")
    files_per_sec = results.get("files_per_sec")
    if not all(isinstance(v, int) and v > 0 for v in (files, total_ms, files_per_sec)):
        return lines, ["result is missing positive integer values"]

    expected_files = baseline.get("files", DEFAULTS["files"])
    if files != expected_files:
        errors.append(f"result files={files} does not match baseline {expected_files}")
    expected_size = baseline.get("file_size_bytes", DEFAULTS["file_size_bytes"])
    if size != expected_size:
        errors.append(f"result file_size_bytes={size} does not match baseline {expected_size}")
    baseline_total = baseline.get("baseline_total_ms", DEFAULTS["baseline_total_ms"])
    max_total = baseline.get("max_total_ms", DEFAULTS["max_total_ms"])
    min_rate = baseline.get("min_files_per_sec", DEFAULTS["min_files_per_sec"])
    ratio = total_ms / baseline_total if baseline_total else 0.0
    lines.append(
        f"files={files} size={size} total_ms={total_ms} "
        f"files_per_sec={files_per_sec} baseline_ms={baseline_total} "
        f"slowdown_ratio={ratio:.2f}x"
    )
    if total_ms > max_total:
        errors.append(f"total_ms {total_ms} exceeds max_total_ms {max_total}")
    if files_per_sec < min_rate:
        errors.append(f"files_per_sec {files_per_sec} below minimum {min_rate}")
    return lines, errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("results", type=Path, help="JSON file from ltocharm-bench --json")
    parser.add_argument(
        "--baseline",
        type=Path,
        default=Path("perf/baseline.json"),
        help="Regression budget JSON (default: perf/baseline.json)",
    )
    parser.add_argument("--report", type=Path, help="Optional Markdown report path")
    args = parser.parse_args(argv)

    try:
        results = load_json(args.results)
        baseline = load_json(args.baseline)
    except (OSError, ValueError) as exc:
        print(f"perf check error: {exc}", file=sys.stderr)
        return 2

    lines, errors = check(results, baseline)
    report_lines = ["# lto_charm performance smoke", ""]
    report_lines.extend(f"- {line}" for line in lines)
    if errors:
        report_lines.append("")
        report_lines.append("## Failures")
        report_lines.extend(f"- {err}" for err in errors)
    else:
        report_lines.append("")
        report_lines.append("Result: PASS")
    report = "\n".join(report_lines) + "\n"
    print(report, end="")
    if args.report:
        args.report.write_text(report, encoding="utf-8")
    return 0 if not errors else 1


if __name__ == "__main__":
    sys.exit(main())
