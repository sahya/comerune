#!/usr/bin/env bash
# Copies the hooks in scripts/git-hooks/ into this clone's hooks directory,
# which all of its worktrees share. Idempotent, and silent when up to date.
#
# Never replaces a hook that this script did not install, and never changes
# git config.

set -euo pipefail

readonly marker="managed-by: scripts/install-git-hooks.sh"

cd "$(dirname "$0")/.."

if ! git rev-parse --git-dir >/dev/null 2>&1; then
  echo "[git-hooks] Not a git checkout; skipped."
  exit 0
fi

# A custom hooks path may be shared with other repositories.
if [ -n "$(git config --get core.hooksPath || true)" ]; then
  echo "[git-hooks] core.hooksPath is set; skipped. Add scripts/git-hooks/* there by hand." >&2
  exit 0
fi

hooks_dir="$(git rev-parse --git-path hooks)"
mkdir -p "$hooks_dir"

for source in scripts/git-hooks/*; do
  name="$(basename "$source")"
  target="$hooks_dir/$name"

  if [ -e "$target" ]; then
    if cmp -s "$source" "$target" && [ -x "$target" ]; then
      continue
    fi
    if ! grep -qF "$marker" "$target"; then
      echo "[git-hooks] $target already exists; skipped. Merge $source by hand." >&2
      continue
    fi
  fi

  cp "$source" "$target"
  chmod +x "$target"
  echo "[git-hooks] Installed $name."
done
