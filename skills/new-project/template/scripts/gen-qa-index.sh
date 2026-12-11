#!/usr/bin/env bash
# Q&A の記録（docs/qa/Q-XXX.md、1 件 1 ファイル）から、一覧（docs/04_qa_log.md）を作る。
# 一覧は手で編集しない。記録を足したら、このスクリプトで作り直してコミットする。
#
# 使い方（プロジェクトのどこからでもよい）:
#   bash scripts/gen-qa-index.sh          # 一覧を作り直す
#   bash scripts/gen-qa-index.sh --check  # 一覧が最新かを確かめるだけ（CI 用。古ければ終了コード 1）
#
# 各ファイルの 1 行目は「# Q-XXX: 件名（YYYY-MM-DD）」の形にする（XXX はファイル名の番号と同じ）。

set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
qa_dir="$root/docs/qa"
out="$root/docs/04_qa_log.md"

check=false
case "${1:-}" in
  --check) check=true ;;
  "") ;;
  *) echo "使い方: bash scripts/gen-qa-index.sh [--check]" >&2; exit 2 ;;
esac

errors=()

generate() {
  cat <<'HEAD'
# Q&A ログ（一覧）

<!-- このファイルは scripts/gen-qa-index.sh が docs/qa/ から作る。手で編集しない。 -->

相談内容・質問・回答・決定事項は、1 件 1 ファイルで [docs/qa/](qa/) に置く。

- 新しい記録は、[docs/qa/](qa/) の一番大きい番号の次の番号で `docs/qa/Q-XXX.md` を作る。
- 書いたら `bash scripts/gen-qa-index.sh` でこの一覧を作り直し、記録と一緒にコミットする。
- 並行する作業で番号がぶつかったら、あとから入れる方が番号を付け直す。一覧がぶつかったら、手で直さずにスクリプトで作り直す。

記入形式（`docs/qa/Q-XXX.md`）:

```markdown
# Q-XXX: 件名（YYYY-MM-DD）

- **質問/相談**: …
- **回答/検討**: …
- **決定**: …（未決なら「未決」）
- **反映先**: 更新したドキュメントへのリンク
```

| 番号 | 件名 | 日付 |
|---|---|---|
HEAD
  local f base first title date
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    base="$(basename "$f" .md)"
    IFS= read -r first <"$f" || first=""
    first="${first%$'\r'}"
    if [[ ! "$first" =~ ^#\ (Q-[0-9]+):\ (.+)$ ]]; then
      errors+=("docs/qa/$base.md の 1 行目が「# Q-XXX: 件名（YYYY-MM-DD）」の形ではない")
      continue
    fi
    if [ "${BASH_REMATCH[1]}" != "$base" ]; then
      errors+=("docs/qa/$base.md の 1 行目の番号（${BASH_REMATCH[1]}）がファイル名と違う")
      continue
    fi
    title="${BASH_REMATCH[2]}"
    date=""
    if [[ "$title" =~ ^(.*)（([^（）]*)）$ ]]; then
      title="${BASH_REMATCH[1]}"
      date="${BASH_REMATCH[2]}"
    fi
    title="${title//|/\\|}"
    printf '| [%s](qa/%s.md) | %s | %s |\n' "$base" "$base" "$title" "$date"
  done < <(find "$qa_dir" -maxdepth 1 -type f -name 'Q-[0-9]*.md' 2>/dev/null | LC_ALL=C sort -V)
}

[ -d "$qa_dir" ] || { echo "docs/qa/ がありません: $qa_dir" >&2; exit 1; }

tmp="$(mktemp)"
trap 'command rm -f -- "$tmp"' EXIT
generate >"$tmp"

if [ ${#errors[@]} -gt 0 ]; then
  printf 'gen-qa-index: %s\n' "${errors[@]}" >&2
  exit 1
fi

if $check; then
  if [ -f "$out" ] && cmp -s "$tmp" "$out"; then
    echo "docs/04_qa_log.md は最新です。"
    exit 0
  fi
  echo "docs/04_qa_log.md が docs/qa/ の記録と合っていません。" >&2
  echo "直し方: bash scripts/gen-qa-index.sh を実行し、docs/04_qa_log.md をコミットする。" >&2
  [ -f "$out" ] && diff -u "$out" "$tmp" >&2 || true
  exit 1
fi

cat "$tmp" >"$out"
echo "docs/04_qa_log.md を作り直しました。"
