#!/usr/bin/env bash
# Build ReleaseSafe binaries and assemble the release tarball with checksum.
set -euo pipefail

cd "$(dirname "$0")/.."
version="${1:-${GITHUB_REF_NAME:-dev}}"
out="${2:-dist}"
name="lto_charm-${version}-linux-x86_64"

rm -rf "$out"
mkdir -p "$out/stage/${name}/zig-out/bin" "$out/stage/${name}/web" "$out/stage/${name}/packaging" "$out/stage/${name}/scripts" "$out/stage/${name}/docs"

zig build -Doptimize=ReleaseSafe
stage="$out/stage/${name}"
cp zig-out/bin/ltocharmd "$stage/zig-out/bin/"
cp zig-out/bin/ltocharm "$stage/zig-out/bin/"
cp web/ltocharm_web.py "$stage/web/"
cp packaging/config.example.toml "$stage/packaging/"
cp -R packaging/systemd "$stage/packaging/"
cp scripts/install.sh "$stage/scripts/"
cp scripts/share-smoke.sh "$stage/scripts/"
cp README.md LICENSE "$stage/"
cp docs/appliance.md docs/acceptance.md docs/ci.md docs/hardware-checklist.md docs/fuse.md docs/scsi.md "$stage/docs/"
cp -R docs/format "$stage/docs/"

tar -C "$out/stage" -czf "$out/${name}.tar.gz" "$name"
(
    cd "$out"
    sha256sum "${name}.tar.gz" >"${name}.tar.gz.sha256"
)
echo "Packaged $out/${name}.tar.gz"
