#!/usr/bin/env bash
# If you looked for the deploy script: it now lives in the project root.
# This file only calls ../deploy.sh so old habits still work.

exec "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/deploy.sh" "$@"
