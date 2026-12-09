#!/bin/bash
set -e

echo "=== Building cross-platform binaries ==="
rm -rf zig-out
mkdir -p site/public/dist

for t in linux-x64:x86_64-linux-musl linux-arm64:aarch64-linux-musl darwin-x64:x86_64-macos darwin-arm64:aarch64-macos windows-x64:x86_64-windows; do
    name=$(echo $t | cut -d: -f1)
    target=$(echo $t | cut -d: -f2)
    echo "=== Building $name ($target) ==="
    zig build -Dtarget=$target -Doptimize=ReleaseSmall
    
    if [ "$name" = "windows-x64" ]; then
        python3 -m zipfile -c site/public/dist/ns-$name.zip zig-out/bin/ns.exe
    else
        tar -czf site/public/dist/ns-$name.tar.gz -C zig-out/bin ns
    fi
done

echo ""
echo "=== Cross-platform builds complete ==="
echo "Output in site/public/dist/:"
ls -la site/public/dist/
echo ""
echo "=== To build static site (ns build --static) ==="
echo "Run these commands manually:"
echo "  cd /home/sadik/Desktop/Programming/Norsa\ 🌿/site"
echo "  /home/sadik/Desktop/Programming/Norsa\ 🌿/zig-out/bin/ns build --static"
echo "This builds a static site into site/dist-static/ (verified: 67 routes + 8 assets)"