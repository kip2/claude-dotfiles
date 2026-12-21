#!/usr/bin/env bash
# Obsidian の Vault から、終わっていないタスクと今日の計画を一覧にする（読むだけ。何も書き換えない）。
# 使い方: bash ~/.claude/skills/next/scripts/list-tasks.sh [Vault のパス]
#   Vault のパスを省くと $OBSIDIAN_VAULT、それも無ければ ~/Documents/main_vault を使う。
#
# 出力:
#   == 今日の計画 ==   今日の日々のメモ（01_Daily/YYYY/YYYY-MM-DD.md）の「今日の計画」の見出しの中身
#   == メモ ==         ホーム.md の「メモ」の見出しの下に書かれた行の数
#   == タスク ==       02_Tasks/ の終わっていないタスク（`- [ ]` と `- [/]`）。1 行 1 件で
#                      「ファイル名:行番号:タスクの行」の形。字下げしたもの（手順）も含む
set -uo pipefail

vault="${1:-${OBSIDIAN_VAULT:-$HOME/Documents/main_vault}}"
if [ ! -d "$vault/02_Tasks" ]; then
  echo "Vault が見つからない: $vault（02_Tasks/ が無い）" >&2
  exit 1
fi

today="$(date +%Y-%m-%d)"
daily="$vault/01_Daily/$(date +%Y)/$today.md"

echo "== 今日の計画 ($today) =="
if [ -f "$daily" ]; then
  # 「今日の計画」の見出しから、次の同じかより上の見出しの手前まで
  awk '
    /^#+ / {
      level = length($1)
      if (in_plan && level <= plan_level) exit
      if ($0 ~ /今日の計画/) { in_plan = 1; plan_level = level; next }
    }
    in_plan && NF { print }
  ' "$daily"
else
  echo "（今日の日々のメモはまだ無い）"
fi

echo
echo "== メモ =="
home="$vault/ホーム.md"
if [ -f "$home" ]; then
  # 「## メモ」の下の、空でない行のうち、説明の 1 行（最初の段落）を除いた数
  count="$(awk '
    /^## メモ/ { in_memo = 1; next }
    in_memo && /^## / { exit }
    in_memo && NF { n++; if (n > 1) c++ }
    END { print c + 0 }
  ' "$home")"
  echo "メモの項目: ${count} 件"
else
  echo "（ホーム.md が無い）"
fi

echo
echo "== プロジェクトの着手（frontmatter の status） =="
( cd "$vault/02_Tasks" && grep -m1 -H -E '^status:' -- *.md | sed 's/:status:[[:space:]]*/: /' ) || echo "（status の書かれたノートは無い）"

echo
echo "== タスク =="
( cd "$vault/02_Tasks" && grep -n -E '^[[:space:]]*- \[[ /]\] ' -- *.md ) || echo "（終わっていないタスクは無い）"
