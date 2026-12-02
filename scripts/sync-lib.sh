#!/usr/bin/env bash
# Single source of truth for shad-norsa components: site/src/lib/shad-norsa
# Propagates to test/ and repacks asset/lib.tar.gz (which zig embeds).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/site/src/lib/shad-norsa"
TEST="$ROOT/test/src/lib/shad-norsa"
TAR="$ROOT/asset/lib.tar.gz"

if [ ! -d "$SRC" ]; then echo "source not found: $SRC" >&2; exit 1; fi

# Sync to test tree.
rm -rf "$TEST"
mkdir -p "$TEST"
cp -r "$SRC/"* "$TEST/"

# Repack tar: keep tabler-icons + README from existing tar, replace shad-norsa.
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
tar -xzf "$TAR" -C "$WORK"
rm -rf "$WORK/lib/shad-norsa"
mkdir -p "$WORK/lib/shad-norsa"
cp -r "$SRC/"* "$WORK/lib/shad-norsa/"
tar -czf "$TAR" -C "$WORK" lib

echo "synced: $SRC -> $TEST and $TAR"
