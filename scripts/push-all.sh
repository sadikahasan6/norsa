#!/usr/bin/env bash
# push-all.sh - Push main and tags to both remotes during the GitHub
# migration transition: origin (GitHub, canonical) and codeberg (mirror).
# Run from any folder: the script finds the project root by itself.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

git push origin main --tags
echo "  ✓ Pushed main + tags to origin (GitHub)"
git push codeberg main --tags
echo "  ✓ Pushed main + tags to codeberg (mirror)"
