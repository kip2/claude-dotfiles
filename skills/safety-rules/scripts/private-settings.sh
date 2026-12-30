#!/usr/bin/env bash
# AI に渡さないデータの一覧（~/.claude/private/ の paths.txt・guards.txt）から、権限ルールの deny と
# サンドボックスの denyRead を作り、同じフォルダの settings.json に書く。
# 使い方: bash ~/.claude/skills/safety-rules/scripts/private-settings.sh [--check] [一覧のフォルダ]
#   --check を付けると書かずに、管理用の設定の置き場所にあるものが最新かを確かめる（違えば終了コード 1）
#
# ~/.claude/settings.json は公開リポジトリに入っているので、場所の名前はそこに書かない。
# できた settings.json は、ユーザーが管理用の設定の置き場所に写すと、すべてのプロジェクトで効く。

set -euo pipefail
check=0
if [ "${1:-}" = --check ]; then check=1; shift; fi
dir="${1:-$HOME/.claude/private}"
installed=/etc/claude-code/managed-settings.d/50-private.json
[ -f "$dir/paths.txt" ] || { echo "一覧がありません: $dir/paths.txt" >&2; exit 1; }

lines() { [ ! -f "$1" ] || sed -E -e '/^[[:space:]]*#/d' -e 's/^[[:space:]]+//' -e 's/[[:space:]]+$//' -e '/^$/d' "$1"; }
deny=(); box=()
while IFS= read -r p; do
  p="${p#direct:}"; p="${p%/}"
  case "$p" in
    '~/'*) rule="$p/**"; box+=("$p") ;;
    /*) rule="/$p/**"; box+=("$p") ;; # 権限ルールの絶対パスは // で始める
    *'*'*) rule="//**/$p"; box+=("~/Downloads/$p") ;;
    *) rule="//**/$p/**" ;;
  esac
  deny+=("Read($rule)" "Edit($rule)")
done < <(lines "$dir/paths.txt")
while IFS= read -r p; do
  parent="${p%/*}"
  case "$p" in /*) deny+=("Edit(/$p)") ;; *) deny+=("Edit($p)") ;; esac
  deny+=("Edit(//**/${parent##*/}/${p##*/})") # 別の場所に取り出した写しも守る
done < <(lines "$dir/guards.txt")

list() { if [ $# -gt 0 ]; then printf '%s\n' "$@"; fi | jq -R . | jq -s .; }
new="$(jq -n --argjson d "$(list "${deny[@]}")" --argjson b "$(list "${box[@]}")" \
  '{permissions: {deny: $d}, sandbox: {filesystem: {denyRead: $b}}}')"

if [ "$check" = 1 ]; then
  if [ -r "$installed" ] && [ "$(jq -S . "$installed")" = "$(jq -S . <<<"$new")" ]; then
    echo "管理用の設定は最新です: $installed"
  else
    echo "管理用の設定が、ないか古くなっています: $installed"
    exit 1
  fi
else
  printf '%s\n' "$new" >"$dir/settings.json"
  echo "書きました: $dir/settings.json"
  echo "次に、ユーザーが自分のターミナルで動かす:"
  echo "  sudo install -Dm644 $dir/settings.json $installed"
fi
