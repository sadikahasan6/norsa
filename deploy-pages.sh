#!/bin/bash
# deploy-pages.sh - Deploy static site to Codeberg Pages
#
# This script copies the built dist-static/ site to the pages branch
# and pushes it to Codeberg for hosting.

set -e

SITE_DIR="/home/sadik/Desktop/Programming/Norsa 🌿/site"
PAGES_BRANCH="pages"

echo "=== Codeberg Pages Deployment ==="
echo ""

# 1. Navigate to site directory
echo "1. Changing to site directory..."
cd "$SITE_DIR" || {
    echo "ERROR: Could not change to $SITE_DIR"
    exit 1
}
echo "   ✓ In $SITE_DIR"

# 2. Save current git state
echo ""
echo "2. Saving current git state..."
CURRENT_BRANCH=$(git branch --show-current)
echo "   ✓ On branch: $CURRENT_BRANCH"

# 3. Clean and copy dist-static/ to pages branch
echo ""
echo "3. Deploying static site to pages branch..."
echo "   - Cleaning working directory..."
git reset --hard HEAD 2>/dev/null || true
git clean -fd 2>/dev/null || true

echo "   - Copying dist-static/* to root..."
cp -r dist-static/* .
# Copy hidden .norsa-base if it exists
if [ -f dist-static/.norsa-base ]; then
    cp dist-static/.norsa-base .
    echo "   ✓ Copied .norsa-base"
fi

# 4. Commit and push
echo ""
echo "4. Committing and pushing to Codeberg..."
git add -A
if git diff --cached --quiet; then
    echo "   ! No changes to commit (site already up to date)"
else
    git commit -m "Deploy static site: $(date +%Y-%m-%d %H:%M)"
    echo "   ✓ Committed changes"

    echo "   - Pushing to origin/$PAGES_BRANCH..."
    git push origin "$PAGES_BRANCH"
    echo "   ✓ Pushed to Codeberg Pages"
fi

# 5. Return to original branch
echo ""
echo "5. Returning to $CURRENT_BRANCH..."
git checkout "$CURRENT_BRANCH" 2>/dev/null || true

echo ""
echo "=== Deployment Complete ==="
echo "Your Codeberg Pages site is now updating at:"
echo "  https://sadikahasan6.codeberg.page/norsa/"
echo ""
echo "Note: It may take 1-2 minutes for changes to propagate."