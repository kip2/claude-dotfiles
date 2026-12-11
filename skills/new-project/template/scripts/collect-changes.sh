#!/usr/bin/env bash
# 変更履歴のかけら（changes/*.md、PR ごとに 1 ファイル）を、リリースのときに CHANGELOG.md へまとめる。
# まとめたかけらのファイルは消す（changes/README.md は残す）。
#
# 使い方（プロジェクトのどこからでもよい）:
#   bash scripts/collect-changes.sh <版>            # 例: bash scripts/collect-changes.sh 1.2.0
#   bash scripts/collect-changes.sh <版> --dry-run  # CHANGELOG.md に足す内容を表示するだけ（何も変えない）
#   bash scripts/collect-changes.sh --preview       # 未リリースの変更（かけらをまとめたもの）を表示するだけ
#
# かけらの形（changes/<ブランチ名の / を - にしたもの>.md）:
#   ### 追加
#
#   - YYYY-MM-DD: …
#
#   ### 修正
#
#   - YYYY-MM-DD: …
#
# 見出しは CHANGELOG の区分（追加 / 変更 / 修正 / 削除 / セキュリティ）。この順に並べ、ほかの見出しはその後に続ける。

set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dir="$root/changes"
changelog="$root/CHANGELOG.md"

usage() { echo "使い方: bash scripts/collect-changes.sh <版> [--dry-run] | --preview" >&2; exit 2; }

version="" dry=false preview=false
for a in "$@"; do
  case "$a" in
    --dry-run) dry=true ;;
    --preview) preview=true ;;
    -*) usage ;;
    *) [ -z "$version" ] || usage; version="$a" ;;
  esac
done
if $preview; then [ -z "$version" ] || usage; else [ -n "$version" ] || usage; fi
if [ -n "$version" ] && [[ ! "$version" =~ ^[0-9A-Za-z][0-9A-Za-z.+-]*$ ]]; then
  echo "版の書き方が正しくありません: $version（例: 1.2.0）" >&2
  exit 2
fi

files=()
while IFS= read -r f; do
  [ -n "$f" ] && files+=("$f")
done < <(find "$dir" -maxdepth 1 -type f -name '*.md' ! -name 'README.md' 2>/dev/null | LC_ALL=C sort)

if [ ${#files[@]} -eq 0 ]; then
  echo "changes/ にまとめる変更がありません。" >&2
  exit 1
fi

# かけらを区分ごとにまとめる。見出しより前に本文があるかけらは、誤りとして止める
body="$(awk '
  BEGIN { n = split("追加 変更 修正 削除 セキュリティ", order, " "); for (i = 1; i <= n; i++) { cats[i] = order[i]; known[order[i]] = 1 }; ncat = n }
  FNR == 1 { cat = "" }
  /^###[[:space:]]+/ {
    cat = $0; sub(/^###[[:space:]]+/, "", cat); sub(/[[:space:]]+$/, "", cat)
    if (!(cat in known)) { known[cat] = 1; cats[++ncat] = cat }
    next
  }
  /^[[:space:]]*$/ { next }
  /^#/ { fn = FILENAME; sub(/.*\//, "", fn); printf "changes/%s: 見出しは「### 区分」の形にする（%s）\n", fn, $0 > "/dev/stderr"; bad = 1; next }
  {
    if (cat == "") { fn = FILENAME; sub(/.*\//, "", fn); printf "changes/%s: 「### 区分」の見出しより前に本文がある\n", fn > "/dev/stderr"; bad = 1; next }
    text[cat] = text[cat] $0 "\n"
  }
  END {
    if (bad) exit 1
    first = 1
    for (i = 1; i <= ncat; i++) {
      c = cats[i]
      if (text[c] == "") continue
      if (!first) printf "\n"
      printf "### %s\n\n%s", c, text[c]
      first = 0
    }
  }' "${files[@]}")"

if [ -z "$body" ]; then
  echo "changes/ のかけらに、まとめる項目がありません。" >&2
  exit 1
fi

if $preview; then
  printf '%s\n' "$body"
  exit 0
fi

block="## [$version] - $(date +%F)"$'\n\n'"$body"

if $dry; then
  printf '%s\n' "$block"
  echo
  echo "（--dry-run のため、CHANGELOG.md と changes/ は変えていません。まとめるかけら: ${#files[@]} 件）"
  exit 0
fi

[ -f "$changelog" ] || { echo "CHANGELOG.md がありません: $changelog" >&2; exit 1; }
if grep -Fq -- "## [$version]" "$changelog"; then
  echo "CHANGELOG.md にはすでに [$version] があります。" >&2
  exit 1
fi
grep -q '^## \[Unreleased\]' "$changelog" || { echo "CHANGELOG.md に「## [Unreleased]」の見出しがありません。" >&2; exit 1; }

# [Unreleased] の節のすぐ後（次の「## [」の前、なければ最後）に、新しい版の節を入れる
tmp="$(mktemp)"
trap 'command rm -f -- "$tmp"' EXIT
BLOCK="$block" awk '
  function put() { printf "%s\n\n", ENVIRON["BLOCK"]; done = 1 }
  /^## \[Unreleased\]/ { seen = 1; print; next }
  seen && !done && /^## \[/ { put() }
  { print }
  END { if (!done) { printf "\n%s\n", ENVIRON["BLOCK"] } }
' "$changelog" >"$tmp"
cat "$tmp" >"$changelog"

for f in "${files[@]}"; do
  command rm -f -- "$f"
done
echo "CHANGELOG.md に [$version] を足し、changes/ のかけら ${#files[@]} 件を消しました。"
