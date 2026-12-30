# Continuous integration

`lto_charm` runs its automated checks on GitHub Actions. Every push and pull request runs the main CI workflow; a nightly workflow runs extended stress loops, and version tags produce release artifacts.

## Main CI workflow

[`.github/workflows/ci.yml`](../.github/workflows/ci.yml) runs these jobs in parallel:

| Job | What it checks |
|---|---|
| `lint` | `zig fmt --check`, ShellCheck on `scripts/*.sh`, Ruff on Python sources, `compileall`, and `actionlint` over the workflows |
| `test-debug` | Full Debug test suite with `std.testing.allocator` leak checks |
| `test-release-safe` | Full ReleaseSafe test suite |
| `storage-integrity` | Filtered storage integrity and recovery tests (`zig build test-integrity`) |
| `fault-injection` | Filtered simulated tape/drive failure tests (`zig build test-fault`) |
| `migration` | Filtered database migration and compatibility tests (`zig build test-migration`) |
| `fuse` | Full test binary with `LTO_CHARM_FUSE_TESTS=1` on a runner configured for unprivileged `fusermount3` mounts; fails if any test is skipped |
| `python-bash` | Python dashboard and CI-helper unit tests plus `bash -n` and installer/share script tests |
| `security` | `zizmor` workflow audit, `gitleaks` secret scan, and PR-only dependency review |
| `coverage` | Debug test binary under `kcov`, uploaded as `coverage-report` |
| `performance` | ReleaseSafe benchmark (`ltocharm-bench`) compared against `perf/baseline.json` |
| `build-artifacts` | Debug binaries artifact plus the ReleaseSafe release tarball and SHA-256 checksum artifact; runs a tarball install smoke test |
| `ci-summary` | Job result table in the run summary; fails if any dependency did not succeed |

Jobs share a composite Zig setup action ([`.github/actions/setup-zig`](../.github/actions/setup-zig/action.yml)) that installs Zig 0.17.1 and caches `~/.cache/zig` and `.zig-cache`. The FUSE setup lives in [`.github/actions/setup-fuse`](../.github/actions/setup-fuse/action.yml). Test and scan logs are uploaded as artifacts (retained 14 days), including failed steps.

The FUSE job does not run tests as root: root bypasses the permission checks exercised by the `chmod 0444` integration test, and `scripts/ci-fuse-tests.sh` expects the full suite summary with no `SKIP` lines.

### Running the same checks locally

```sh
zig fmt --check build.zig src
zig build test
zig build test -Doptimize=ReleaseSafe
zig build test-integrity
zig build test-fault
zig build test-migration
bash scripts/ci-fuse-tests.sh /tmp/fuse-tests.log
python3 -m unittest discover -s web -p 'test_*.py'
python3 -m unittest discover -s scripts -p 'test_*.py'
bash -n scripts/*.sh && shellcheck scripts/*.sh
bash scripts/test_install.sh
bash scripts/perf-smoke.sh
```

The filtered build steps and `zig build test-bin` are defined in `build.zig`. `zig build test-bin` installs the test executable at `zig-out/bin/ltocharm-tests` so the FUSE and stress scripts can run it directly with `LTO_CHARM_FUSE_TESTS=1` (the cached `zig build test` run step does not key on that variable).

Tool versions used in CI are pinned in the workflow `env` block (Ruff, zizmor, actionlint, gitleaks) and in the action uses (commit SHAs). Locally, `uvx ruff check web scripts` and `uvx zizmor --persona=regular --offline .github` approximate the lint and security jobs. The repository's [`.gitleaks.toml`](../.gitleaks.toml) excludes vendored SQLite and build output.

Workflows refer to local composite actions with GitHub's `$/` self-repository syntax (required by zizmor's `self-repository` audit). The pinned actionlint 1.7.12 release predates that syntax, so the lint job passes an `-ignore` pattern for only that "ref is missing" parse error; zizmor still enforces the syntax itself.

`.github/dependabot.yml` checks for GitHub Actions updates weekly.

### Coverage limitation

Zig 0.17 does not provide built-in coverage instrumentation, so the coverage job builds `kcov` from source and runs the Debug test binary under it, reporting source-line coverage for `src/`. This job runs without `LTO_CHARM_FUSE_TESTS`; mounted FUSE paths contribute no coverage in CI. The report and log are attached as artifacts rather than enforced as a threshold.

## Nightly stress

[`.github/workflows/nightly.yml`](../.github/workflows/nightly.yml) runs daily (and on manual dispatch). After configuring FUSE, it runs `scripts/ci-stress.sh`: repeated Debug and ReleaseSafe test binaries with and without `LTO_CHARM_FUSE_TESTS=1`, asserting no skips and no leaked `fuse.lto_charm` mounts after each mounted run, plus repeated Python web and installer tests. `STRESS_ITERATIONS` controls the loop count (default 5).

## Releases

Pushing a `v*` tag triggers [`.github/workflows/release.yml`](../.github/workflows/release.yml). It runs the ReleaseSafe test suite, packages the ReleaseSafe `ltocharmd`/`ltocharm` binaries with the web dashboard, packaging files, scripts, and docs via `scripts/package-release.sh`, uploads the tarball and `.sha256` as artifacts, and creates a GitHub release with generated notes. The release job uses `contents: write`; all other workflows are read-only.

The tarball mirrors the repository layout (`zig-out/bin/`, `web/`, `packaging/`, `scripts/`, `docs/`), so `sudo scripts/install.sh` works from an extracted tarball with its default `--bin-dir`. Both the CI artifact job and the release workflow run `scripts/test_release_tarball.sh` against the tarball to verify that layout and the bundled installer. Locally:

```sh
bash scripts/package-release.sh v0.0.0-local dist
bash scripts/test_release_tarball.sh dist/lto_charm-v0.0.0-local-linux-x86_64.tar.gz
```

## Manual acceptance items

CI does not cover live NFS/Samba clients, real SCSI hardware, or clean-distro installer runs; those remain tracked in [acceptance.md](acceptance.md) and [hardware-checklist.md](hardware-checklist.md).
