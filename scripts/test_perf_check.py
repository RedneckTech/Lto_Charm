import unittest

import perf_check

BASELINE = {
    "files": 200,
    "file_size_bytes": 4096,
    "baseline_total_ms": 406,
    "max_total_ms": 4000,
    "min_files_per_sec": 50,
}


def result(**overrides):
    data = {
        "files": 200,
        "file_size_bytes": 4096,
        "total_ms": 400,
        "files_per_sec": 500,
    }
    data.update(overrides)
    return data


class PerfCheckTests(unittest.TestCase):
    def test_accepts_run_within_budget(self):
        lines, errors = perf_check.check(result(), BASELINE)
        self.assertEqual(errors, [])
        self.assertEqual(len(lines), 1)
        self.assertIn("slowdown_ratio=0.99x", lines[0])

    def test_rejects_slow_run_below_rate_and_mismatched_shape(self):
        _, errors = perf_check.check(
            result(files=100, file_size_bytes=1024, total_ms=5000, files_per_sec=20),
            BASELINE,
        )
        joined = "\n".join(errors)
        self.assertIn("result files=100 does not match baseline 200", joined)
        self.assertIn("result file_size_bytes=1024 does not match baseline 4096", joined)
        self.assertIn("total_ms 5000 exceeds max_total_ms 4000", joined)
        self.assertIn("files_per_sec 20 below minimum 50", joined)

    def test_rejects_non_positive_or_missing_integers(self):
        lines, errors = perf_check.check(result(total_ms=0), BASELINE)
        self.assertEqual(lines, [])
        self.assertIn("missing positive integer", errors[0])


if __name__ == "__main__":
    unittest.main()
