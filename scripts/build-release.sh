#!/usr/bin/env bash
# Builds the release files that install.sh downloads, into dist/:
#   zuli-linux-{arm64,arm,amd64}.tar.gz and SHA256SUMS
# Needs Go, Node.js with npm, and pnpm. Usage: scripts/build-release.sh
set -euo pipefail
cd "$(dirname "$0")/.."

rm -rf dist
mkdir -p dist

(cd web && pnpm install --frozen-lockfile && pnpm build:go)
(cd matter && npm ci && npm run build)

for arch in arm64 arm amd64; do
  dir=dist/zuli-linux-$arch
  mkdir -p "$dir/bin" "$dir/matter"
  for cmd in zuliserver zulictl; do
    # GOARM only applies to arm; 6 covers every Raspberry Pi.
    CGO_ENABLED=0 GOOS=linux GOARCH=$arch GOARM=6 \
      go build -trimpath -ldflags '-s -w' -o "$dir/bin/$cmd" "./cmd/$cmd"
  done
  cp -R matter/dist matter/package.json matter/package-lock.json "$dir/matter/"
  cp LICENSE "$dir/"
  tar -C dist -czf "$dir.tar.gz" "zuli-linux-$arch"
  rm -rf "$dir"
done

cd dist
if command -v sha256sum >/dev/null; then sha256sum ./*.tar.gz; else shasum -a 256 ./*.tar.gz; fi |
  sed 's# \./# #' >SHA256SUMS
cat SHA256SUMS
