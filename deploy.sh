#!/usr/bin/env bash
# deploy.sh - Build the site and deploy it to every target from one command.
# Run from any folder: the script finds the project root by itself.
#
# Targets:
#   1. GitHub Pages  — builds site/dist-static/ and copies it into
#      site/deploy/ (the git worktree of the `pages` branch), then pushes
#      that branch. https://sadikahasan6.github.io/norsa/
#   2. Codeberg Pages — the same `pages` branch, mirrored to Codeberg
#      (kept live as an archive). https://sadikahasan6.codeberg.page/norsa/
#   3. Vercel        — builds site/dist-vercel/ and syncs it into
#      site/deploy-vercel/ (the github.com/sadikahasan6/norsa-web mirror),
#      then pushes its main branch. https://norsa-framework.vercel.app
#
# Pages and Vercel need different bundles (`--static --base /norsa` vs
# `--vercel`), so each is built for its target; one command runs them all.
# A target that fails or is unavailable is reported and skipped, the others
# still deploy, and the script exits non-zero at the end.
#
# Usage: bash deploy.sh [--all|--pages|--vercel]
#   --all     Deploy Pages, Codeberg, and Vercel (default).
#   --pages   Only GitHub Pages + Codeberg Pages.
#   --vercel  Only Vercel.
#   -h, --help  Show this help.
#
# The `main` branch is never changed, and no file is reset or deleted
# outside site/deploy/ and site/deploy-vercel/.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SITE="$ROOT/site"
DIST="$SITE/dist-static"
DEPLOY="$SITE/deploy"
BUNDLE="$SITE/dist-vercel"
VERCEL_DEPLOY="$SITE/deploy-vercel"
BRANCH="pages"
PAGES_URL="https://sadikahasan6.github.io/norsa/"
CODEBERG_URL="https://sadikahasan6.codeberg.page/norsa/"
VERCEL_URL="https://norsa-framework.vercel.app"
# GitHub Pages serves the site under /norsa/, not at the domain root.
BASE="/norsa"

usage() {
    cat <<'EOF'
Deploy the Norsa site to every target from one command.

Usage: bash deploy.sh [--all|--pages|--vercel]
  --all     Deploy Pages, Codeberg, and Vercel (default).
  --pages   Only GitHub Pages + Codeberg Pages.
  --vercel  Only Vercel.
  -h, --help  Show this help.

Targets:
  https://sadikahasan6.github.io/norsa/
  https://sadikahasan6.codeberg.page/norsa/
  https://norsa-framework.vercel.app
EOF
}

mode="all"
case "${1:-}" in
    ""|--all)  mode="all" ;;
    --pages)   mode="pages" ;;
    --vercel)  mode="vercel" ;;
    -h|--help) usage; exit 0 ;;
    *)
        echo "error: unknown option '$1' (try --help)" >&2
        exit 2
        ;;
esac
if [ "$#" -gt 1 ]; then
    echo "error: at most one option is accepted (try --help)" >&2
    exit 2
fi

# Prefer the local Zig build: it embeds the current asset templates, while a
# PATH-installed `ns` may be older and silently generate a stale bundle.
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

echo "========================================="
echo "  Norsa Deployment"
echo "========================================="
echo ""

# Refresh the client-side search index from the page sources once, before
# either bundle is built, so no target ever ships a stale search-index.json.
(cd "$ROOT" && python3 scripts/build-search-index.py)

pages_failed=0
vercel_failed=0

# ── GitHub Pages + Codeberg Pages ─────────────────────────────────────────
deploy_pages() {
    echo "--- GitHub Pages: building site/dist-static/ ---"
    (cd "$SITE" && "$NS" build --static --base "$BASE") || return 1
    echo "  ✓ Built site/dist-static/"
    echo ""

    echo "--- GitHub Pages: copying to site/deploy/ ---"
    # Make sure the `pages` worktree is present at site/deploy/.
    if ! git -C "$SITE" worktree list --porcelain | grep -qx "worktree $DEPLOY"; then
        git -C "$SITE" worktree prune
        git -C "$SITE" worktree add "$DEPLOY" "$BRANCH" || return 1
    fi

    # Remove the old deploy files. Keep .git, the worktree link.
    find "$DEPLOY" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +
    cp -a "$DIST"/. "$DEPLOY"/ || return 1
    echo "  ✓ Copied build output to site/deploy/"
    echo ""

    echo "--- GitHub Pages: committing and pushing ---"
    cd "$DEPLOY"
    # Safety check: only the pages branch gets the push.
    local deployed_branch
    deployed_branch="$(git branch --show-current)"
    if [ "$deployed_branch" != "$BRANCH" ]; then
        echo "error: site/deploy is on branch '$deployed_branch', not '$BRANCH'." >&2
        echo "       Nothing was committed and nothing was pushed." >&2
        return 1
    fi

    git add -A
    if git diff --cached --quiet; then
        echo "  ! No changes: the live site is already up to date."
    else
        git commit -q -m "Deploy static site: $(date +%Y-%m-%d)" || return 1
        echo "  ✓ Committed site/deploy/"
        git push -q origin "$BRANCH" || return 1
        echo "  ✓ Pushed to origin/$BRANCH"
        # Mirror the same branch to Codeberg Pages (archive since the GitHub
        # move). Pushed by URL: worktrees share this repo's remote config, so
        # a named remote here could silently retarget to GitHub and skip
        # Codeberg entirely.
        git push -q git@codeberg.org:sadikahasan6/Norsa.git "$BRANCH" || return 1
        echo "  ✓ Pushed to codeberg/$BRANCH"
    fi
}

# ── Vercel (GitHub mirror repo norsa-web) ─────────────────────────────────
deploy_vercel() {
    if [ ! -d "$VERCEL_DEPLOY/.git" ]; then
        echo "  ! Vercel skipped: $VERCEL_DEPLOY is not a git checkout." >&2
        echo "    It is the GitHub mirror (github.com/sadikahasan6/norsa-web)." >&2
        return 1
    fi
    if ! command -v rsync >/dev/null 2>&1; then
        echo "  ! Vercel skipped: rsync is required to sync the mirror." >&2
        return 1
    fi

    echo "--- Vercel: building site/dist-vercel/ ---"
    (cd "$SITE" && "$NS" build --vercel) || return 1
    echo "  ✓ Built site/dist-vercel/"
    echo ""

    echo "--- Vercel: syncing into site/deploy-vercel/ ---"
    rsync -a --delete --exclude ".git" --exclude "README.md" "$BUNDLE"/ "$VERCEL_DEPLOY"/ || return 1
    echo "  ✓ Synced the mirror checkout"
    echo ""

    echo "--- Vercel: committing and pushing ---"
    cd "$VERCEL_DEPLOY"
    git add -A
    if git diff --cached --quiet; then
        echo "  ! No changes: Vercel is already up to date."
    else
        git commit -q -m "Deploy site from $(git -C "$ROOT" rev-parse --short HEAD)" || return 1
        echo "  ✓ Committed site/deploy-vercel/"
        git push -q origin main || return 1
        echo "  ✓ Pushed to origin/main (Vercel deploys on push)"
    fi
}

if [ "$mode" = "all" ] || [ "$mode" = "pages" ]; then
    if ! deploy_pages; then
        pages_failed=1
        echo "  ✗ GitHub Pages / Codeberg deploy failed." >&2
    fi
    echo ""
fi

if [ "$mode" = "all" ] || [ "$mode" = "vercel" ]; then
    if ! deploy_vercel; then
        vercel_failed=1
        echo "  ✗ Vercel deploy failed (or was skipped)." >&2
    fi
    echo ""
fi

echo "========================================="
echo "  Deployment summary"
echo "========================================="
if [ "$mode" = "all" ] || [ "$mode" = "pages" ]; then
    if [ "$pages_failed" -eq 0 ]; then
        echo "  GitHub Pages:  $PAGES_URL"
        echo "  Codeberg Pages: $CODEBERG_URL"
    else
        echo "  GitHub Pages:  failed"
    fi
fi
if [ "$mode" = "all" ] || [ "$mode" = "vercel" ]; then
    if [ "$vercel_failed" -eq 0 ]; then
        echo "  Vercel:        $VERCEL_URL"
    else
        echo "  Vercel:        failed or skipped"
    fi
fi
echo ""
echo "  Pushes can take 1-2 minutes to show the new files."

if [ "$pages_failed" -ne 0 ] || [ "$vercel_failed" -ne 0 ]; then
    exit 1
fi
