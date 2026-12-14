#!/usr/bin/env bash
# deploy.sh - Build the static site and deploy it to GitHub Pages
# (mirrored to Codeberg Pages, which stays live as an archive).
# Run from any folder: the script finds the project root by itself.
#
# 1. Builds the site into site/dist-static/ with `ns build --static`.
# 2. Copies site/dist-static/ into site/deploy/.
#    site/deploy/ is the git worktree of the `pages` branch.
#    GitHub Pages serves that branch at https://sadikahasan6.github.io/norsa/
# 3. Commits and pushes the change on the `pages` branch, to both hosts.
#
# The `main` branch is never changed, and no file is reset or deleted outside
# site/deploy/.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SITE="$ROOT/site"
DIST="$SITE/dist-static"
DEPLOY="$SITE/deploy"
BRANCH="pages"
URL="https://sadikahasan6.github.io/norsa/"
# GitHub Pages serves the site under /norsa/, not at the domain root.
BASE="/norsa"

# Find the ns binary: PATH first, then the local Zig build.
NS="$(command -v ns || true)"
if [ -z "$NS" ] && [ -x "$ROOT/zig-out/bin/ns" ]; then
    NS="$ROOT/zig-out/bin/ns"
fi
if [ -z "$NS" ]; then
    echo "error: the 'ns' command was not found." >&2
    echo "       Build it first: zig build -Doptimize=ReleaseFast" >&2
    exit 1
fi

echo "========================================="
echo "  Norsa Deployment"
echo "========================================="
echo ""

# --- Step 1: build the static site -----------------------------------------
echo "--- Step 1/3: Building the static site ---"

# Refresh the client-side search index from the page sources first, so the
# bundle never ships a stale search-index.json.
(cd "$ROOT" && python3 scripts/build-search-index.py)

cd "$SITE"
"$NS" build --static --base "$BASE"
echo "  ✓ Built site/dist-static/"
echo ""

# --- Step 2: copy the build output into site/deploy/ ----------------------
echo "--- Step 2/3: Copying site/dist-static/ to site/deploy/ ---"

# Make sure the `pages` worktree is present at site/deploy/.
if ! git -C "$SITE" worktree list --porcelain | grep -qx "worktree $DEPLOY"; then
    git -C "$SITE" worktree prune
    git -C "$SITE" worktree add "$DEPLOY" "$BRANCH"
fi

# Remove the old deploy files. Keep .git, the worktree link.
find "$DEPLOY" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +

# Copy the new build into site/deploy/.
cp -a "$DIST"/. "$DEPLOY"/

echo "  ✓ Copied build output to site/deploy/"
echo ""

# --- Step 3: commit and push the pages branch ------------------------------
echo "--- Step 3/3: Pushing the pages branch ---"

cd "$DEPLOY"

# Safety check: only the pages branch gets the push.
DEPLOY_BRANCH="$(git branch --show-current)"
if [ "$DEPLOY_BRANCH" != "$BRANCH" ]; then
    echo "error: site/deploy is on branch '$DEPLOY_BRANCH', not '$BRANCH'." >&2
    echo "       Nothing was committed and nothing was pushed." >&2
    exit 1
fi

git add -A
if git diff --cached --quiet; then
    echo "  ! No changes: the live site is already up to date."
else
    git commit -m "Deploy static site: $(date +%Y-%m-%d)"
    echo "  ✓ Committed site/deploy/"
    git push origin "$BRANCH"
    echo "  ✓ Pushed to origin/$BRANCH"
    # Mirror the same pages branch to Codeberg Pages (archive since the
    # GitHub move). Pushed by URL: worktrees share this repo's remote
    # config, so a named remote here could silently retarget to GitHub
    # (origin) and skip Codeberg entirely.
    git push git@codeberg.org:sadikahasan6/Norsa.git "$BRANCH"
    echo "  ✓ Pushed to codeberg/$BRANCH"
fi

echo ""
echo "========================================="
echo "  Deployment complete"
echo "========================================="
echo "  Site: $URL"
echo "  It can take 1-2 minutes to show the new files."
