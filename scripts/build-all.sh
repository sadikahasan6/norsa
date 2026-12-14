#!/bin/bash
set -e

# Run from the project root, wherever this script is called from.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

echo "=== Building cross-platform binaries ==="
rm -rf zig-out
mkdir -p site/public/dist

for t in linux-x64:x86_64-linux-musl linux-arm64:aarch64-linux-musl darwin-x64:x86_64-macos darwin-arm64:aarch64-macos freebsd-x64:x86_64-freebsd freebsd-arm64:aarch64-freebsd windows-x64:x86_64-windows windows-arm64:aarch64-windows; do
    name=$(echo $t | cut -d: -f1)
    target=$(echo $t | cut -d: -f2)
    echo "=== Building $name ($target) ==="
    zig build -Dtarget=$target -Doptimize=ReleaseSmall
    
    case "$name" in
    windows-*)
        # Sign the Windows binary when a code-signing certificate is available.
        # This keeps Smart App Control from blocking ns.exe. Unsigned builds
        # still work, so CI without a certificate is unaffected.
        if [ -n "${SIGN_CERT:-${NORSA_SIGN_CERT:-}}" ]; then
            SIGN_CERT="${SIGN_CERT:-${NORSA_SIGN_CERT}}" \
            SIGN_PASSWORD="${SIGN_PASSWORD:-${NORSA_SIGN_PASSWORD:-}}" \
            "$(dirname "$0")/sign-windows.sh" zig-out/bin/ns.exe zig-out/bin/norsa-server.exe || true
        fi
        python3 -m zipfile -c site/public/dist/ns-$name.zip zig-out/bin/ns.exe
        ;;
    *)
        tar -czf site/public/dist/ns-$name.tar.gz -C zig-out/bin ns
        ;;
    esac
done

echo "=== Writing checksums.txt ==="
if command -v sha256sum >/dev/null 2>&1; then
    (cd site/public/dist && sha256sum ns-*.tar.gz ns-*.zip > checksums.txt)
else
    (cd site/public/dist && shasum -a 256 ns-*.tar.gz ns-*.zip > checksums.txt)
fi
cat site/public/dist/checksums.txt

echo ""
echo "=== Cross-platform builds complete ==="
echo "Output in site/public/dist/:"
ls -la site/public/dist/
echo ""
echo "=== To build static site (ns build --static) ==="
echo "  cd \"$ROOT/site\""
echo "  \"$ROOT/zig-out/bin/ns\" build --static"
echo "This builds a static site into site/dist-static/"