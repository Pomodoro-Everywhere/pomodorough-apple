#!/usr/bin/env bash
# Configure this clone/worktree to use .githooks (chains GitGuardian + local tests).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
chmod +x "$ROOT/.githooks/pre-commit" "$ROOT/.githooks/pre-push" "$ROOT/scripts/pre_push_check.sh" "$ROOT/scripts/install_git_hooks.sh"
git -C "$ROOT" config --local core.hooksPath .githooks
echo "Installed local pre-push hook (.githooks/pre-push) for $ROOT"
