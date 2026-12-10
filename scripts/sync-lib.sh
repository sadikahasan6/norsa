#!/usr/bin/env bash
# Single source of truth for shad-norsa components: site/src/lib/shad-norsa
# Propagates to test/ and repacks asset/lib.tar.gz (which zig embeds).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/site/src/lib"
TEST="$ROOT/test/src/lib"
TAR="$ROOT/asset/lib.tar.gz"

if [ ! -d "$SRC" ]; then echo "source not found: $SRC" >&2; exit 1; fi

# Sync shad-norsa to test tree.
SRC_SHAD="$SRC/shad-norsa"
TEST_SHAD="$TEST/shad-norsa"
if [ -d "$SRC_SHAD" ]; then
    rm -rf "$TEST_SHAD"
    mkdir -p "$TEST_SHAD"
    cp -r "$SRC_SHAD/"* "$TEST_SHAD/"
fi

# Repack tar from the whole lib directory.
rm -f "$TAR"
tar -czf "$TAR" -C "$(dirname "$SRC")" lib

echo "synced: $SRC -> $TEST and $TAR"
