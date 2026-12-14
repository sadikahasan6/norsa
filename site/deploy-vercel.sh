#!/usr/bin/env bash
# deploy-vercel.sh - Build the site for Vercel and push it to the GitHub
# deployment mirror repo (site/deploy-vercel/), which Vercel deploys from.
#
# 1. Builds the Vercel bundle into site/dist-vercel/ with `ns build --vercel`.
# 2. Copies it into site/deploy-vercel/.
#    site/deploy-vercel/ is its own git repository
#    (github.com/sadikahasan6/norsa-web), independent of this repo:
#    the GitHub repo (sadikahasan6/norsa) is the source of truth; this
#    mirror exists only because Vercel watches it.
# 3. Commits and pushes the change on that repo's main branch.
#
# The main repo is never changed by this script. Local secrets
# stay out: site/deploy-vercel/.gitignore excludes .env*.
#
# Run from any folder: the script finds the project root by itself.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SITE="$ROOT/site"
BUNDLE="$SITE/dist-vercel"
DEPLOY="$SITE/deploy-vercel"

# Find the ns binary: the local Zig build first — it embeds the current
# asset/vercel template, while a PATH-installed ns may carry an older one
# and silently regenerate the bundle with stale files. Fall back to PATH.
NS=""
if [ -x "$ROOT/zig-out/bin/ns" ]; then
    NS="$ROOT/zig-out/bin/ns"
else
    NS="$(command -v ns || true)"
fi
if [ -z "$NS" ]; then
    echo "error: the 'ns' command was not found." >&2
    echo "       Build it first: zig build -Doptimize=ReleaseFast" >&2
    exit 1
fi

if [ ! -d "$DEPLOY/.git" ]; then
    echo "error: $DEPLOY is not a git checkout." >&2
    echo "       It is the GitHub mirror repo (github.com/sadikahasan6/norsa-web)." >&2
    exit 1
fi

echo "========================================="
echo "  Norsa -> Vercel (GitHub mirror)"
echo "========================================="
echo ""

echo "Building the Vercel bundle..."
# Refresh the client-side search index first (same step as deploy.sh).
(cd "$ROOT" && python3 scripts/build-search-index.py)
(cd "$SITE" && "$NS" build --vercel)

echo "Syncing into site/deploy-vercel/..."
rsync -a --delete --exclude ".git" --exclude "README.md" "$BUNDLE"/ "$DEPLOY"/

cd "$DEPLOY"
git add -A
if git diff --cached --quiet; then
    echo "No changes to deploy."
    exit 0
fi
git commit -q -m "Deploy site from $(git -C "$ROOT" rev-parse --short HEAD)"
echo "Pushing to GitHub (Vercel will deploy on push)..."
git push -q origin main
echo "Done: https://github.com/sadikahasan6/norsa-web"
