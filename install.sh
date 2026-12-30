#!/usr/bin/env bash
# ~/.claude に、このリポジトリのファイルへのシンボリックリンクを張る。
# 既にある本物のファイル・フォルダは ~/.claude/backups/dotfiles-<日時>/ に移してから張る。
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
BACKUP="$DEST/backups/dotfiles-$(date +%Y%m%d-%H%M%S)"

TARGETS=(
  CLAUDE.md
  output-styles
  orca.md
  settings.json
  keybindings.json
  hooks
  agents
  skills/new-project
  skills/safety-rules
  skills/pr-gate
  skills/review-bots
  skills/next
  skills/bunkai
  skills/oku
)

mkdir -p "$DEST/skills"

for t in "${TARGETS[@]}"; do
  src="$REPO/$t"
  dst="$DEST/$t"
  if [ -L "$dst" ] && [ "$(readlink "$dst")" = "$src" ]; then
    echo "ok      $t"
    continue
  fi
  if [ -e "$dst" ] || [ -L "$dst" ]; then
    mkdir -p "$BACKUP/$(dirname "$t")"
    mv "$dst" "$BACKUP/$t"
    echo "backup  $t -> $BACKUP/$t"
  fi
  ln -s "$src" "$dst"
  echo "link    $t"
done
