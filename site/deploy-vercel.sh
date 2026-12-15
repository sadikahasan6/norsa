#!/usr/bin/env bash
# deploy-vercel.sh - Kept for the old documented command; the real script is
# now the merged ../deploy.sh, which deploys Pages, Codeberg, and Vercel from
# one run. This file forwards to its Vercel target only.

exec "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/deploy.sh" --vercel "$@"
