#!/bin/bash
# Dependency-free ZuliKit verification: compiles the library sources plus
# scripts/main.swift with plain swiftc (no SwiftPM — this machine's
# Command Line Tools ship a broken ManifestAPI) and runs the byte-exact
# checks. See scripts/main.swift header for context.
set -euo pipefail
cd "$(dirname "$0")/.."

OUT="$(mktemp -d)/zulikit-verify"
swiftc -O Sources/ZuliKit/*.swift scripts/main.swift -o "$OUT"
"$OUT"
