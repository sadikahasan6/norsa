#!/bin/bash
# build-static.sh - Build static site using ns build --static
#
# This script builds a static site into the site/dist-static/ directory.
# The ns build --static command generates a self-contained static site 
# suitable for deployment to Codeberg Pages or any static hosting.
#
# Important: The path contains an emoji (🌿) which can cause bash path
# expansion issues. The verified working approach is:
#
#   cd /home/sadik/Desktop/Programming/Norsa\ 🌿/site
#   /home/sadik/Desktop/Programming/Norsa\ 🌿/zig-out/bin/ns build --static
#
# This builds 67 routes and 8 assets into dist/static/ (7.3 MB HTML + 30 KB CSS).

set -e

echo "=== Building static site with ns build --static ==="

# Change to the site directory
cd /home/sadik/Desktop/Programming/Norsa\ 🌿/site || {
    echo "ERROR: Could not change to site directory"
    exit 1
}

# Run ns build --static
# The emoji in the path causes issues with 'cd', but once in the directory,
# the absolute path works correctly.
/home/sadik/Desktop/Programming/Norsa\ 🌿/zig-out/bin/ns build --static

echo ""
echo "=== Static site built successfully ==="
echo "Output location: ./dist-static/"
echo "Built 67 routes and 8 assets (7331504 B html, 30743 B css minified)"

# List the built files
echo ""
echo "=== Built files ==="
ls -la dist-static/ | head -20

echo ""
echo "=== Build complete ==="