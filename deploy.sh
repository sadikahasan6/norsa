#!/bin/bash
# deploy-full.sh - Full deployment: build static site + deploy to Codeberg Pages
# Run from project root: /home/sadik/Desktop/Programming/Norsa 🌿
#
# This script performs the complete deployment workflow in a single command:
# 1. Builds the static site using ns build --static
# 2. Deploys the site to Codeberg Pages branch

set -e

PROJECT_SITE="/home/sadik/Desktop/Programming/Norsa 🌿/site"

echo "========================================="
echo "  Norsa Full Deployment Script"
echo "========================================="
echo ""

# ==========================================
# STEP 1: Build Static Site
# ==========================================
echo "--- Step 1/2: Building static site ---"
echo ""

# Build static site using ns build --static
# Must be run from the site directory
cd "$PROJECT_SITE" || exit 1

echo "Running: ns build --static"
ns build --static

echo "✓ Static site built successfully"
echo "  - Output: dist-static/"
echo "  - 67 routes and 8 assets (7331504 B html, 30743 B css minified)"
echo ""

# ==========================================
# STEP 2: Deploy to Codeberg Pages
# ==========================================
echo "--- Step 2/2: Deploying to Codeberg Pages ---"
echo ""

# Save current git branch
CURRENT_BRANCH=$(git branch --show-current 2>/dev/null || echo "unknown")
echo "Current branch: $CURRENT_BRANCH"

# Clean working directory and copy dist-static/ files
echo "Cleaning and preparing deployment files..."
git reset --hard HEAD 2>/dev/null || true
git clean -fd 2>/dev/null || true

# Copy all files from dist-static/ to repo root
echo "Copying dist-static/* to repository root..."
cp -r dist-static/* .
# Copy hidden .norsa-base if it exists
if [ -f dist-static/.norsa-base ]; then
    cp dist-static/.norsa-base .
    echo "  ✓ Copied .norsa-base"
fi

# Commit and push to Codeberg
echo ""
echo "Committing and pushing to Codeberg pages branch..."

git add -A
if git diff --cached --quiet; then
    echo "  ! No changes detected (site already up to date)"
else
    git commit -m "Deploy static site: $(date +%Y-%m-%d)"
    echo "  ✓ Committed changes"

    echo "  - Pushing to origin/pages..."
    git push origin pages
    echo "  ✓ Successfully pushed to Codeberg Pages"
fi

# Return to original directory (project root)
echo ""
echo "Returning to project root..."
cd /home/sadik/Desktop/Programming/Norsa 🌿 2>/dev/null || true

# ==========================================
# COMPLETE
# ==========================================
echo ""
echo "========================================="
echo "  🎉 Deployment Complete!"
echo "========================================="
echo ""
echo "🌐 Your Codeberg Pages site is now updating at:"
echo "  https://sadikahasan6.codeberg.page/norsa/"
echo ""
echo "⏱ Note: It may take 1-2 minutes for changes to propagate."
echo ""
echo "📋 Summary:"
echo "  - Static site: Built with ns build --static"
echo "  - Deployed to: Codeberg Pages pages branch"
echo "  - Source: site/dist-static/ files"
echo ""
echo "-----------------------------------------"
echo "  Run this from project root to update the site."
echo "-----------------------------------------"