#!/usr/bin/env bash
# 既存のリポジトリの作業ツリーに、マージの関門の CI（new-project の雛形の .github/）を写す。今あるファイルは上書きしない。
# 使い方: bash ~/.claude/skills/pr-gate/scripts/install-ci.sh <リポジトリの作業ツリー>
# コミット・push・PR は行わない。main / develop にいるときは止まる。
set -euo pipefail

dest="$(git -C "${1:?使い方: install-ci.sh <リポジトリの作業ツリー>}" rev-parse --show-toplevel)"
here="$(cd "$(dirname "$(realpath "${BASH_SOURCE[0]}")")" && pwd)"
src="$here/../../new-project/template/.github"
[ -f "$src/merge-gate.json" ] || src="$HOME/.claude/skills/new-project/template/.github"
[ -f "$src/merge-gate.json" ] || { echo "雛形（new-project の template/.github）が見つからない" >&2; exit 1; }

case "$(git -C "$dest" symbolic-ref --short -q HEAD || true)" in
  main | master | develop | '') echo "作業ブランチに切り替えてから実行すること" >&2; exit 1 ;;
esac

copy() { # copy <.github からの相対パス>
  if [ -e "$dest/.github/$1" ]; then echo "そのまま  .github/$1（もうある）"; return 0; fi
  mkdir -p "$(dirname "$dest/.github/$1")"
  cp "$src/$1" "$dest/.github/$1"
  echo "写した    .github/$1"
}

# PR で動く CI がもうあるか（雛形の docs.yml は数えない）
own_ci=""
for f in "$dest"/.github/workflows/*.yml "$dest"/.github/workflows/*.yaml; do
  [ -f "$f" ] || continue
  case "${f##*/}" in docs.yml) continue ;; esac
  if grep -q 'pull_request' "$f" && ! grep -q '\.github/ci/run\.sh' "$f"; then own_ci+="${own_ci:+ }${f##*/}"; fi
done

if [ -n "$own_ci" ]; then
  for f in merge-gate.json ci/results.sh ci/compare-results.py; do copy "$f"; done
  echo
  echo "もう CI がある（$own_ci）ので、CI は写していない。"
  echo ".github/merge-gate.json の各段階の jobs に、今の CI のジョブの名前（GitHub の画面に出る名前。matrix は「名前 (値)」）を書き、run は消すこと。"
  echo "足りない段階（形式検証・秘密の検査など）は、今の CI にジョブを足す。"
  echo "全部のジョブの結果をまとめる ci-ok（if: always() を付け、needs に results-* のほかの全部のジョブを並べる）がなければ足す。GitHub の必須のチェックに使う。"
  echo "テストの結果を比べるには、雛形の ci.yml の results-base・results-head・results-compare・results-kept の 4 つのジョブを今の CI に足し、merge-gate.json の results を書くこと（雛形: $src/workflows/ci.yml）。"
else
  for f in merge-gate.json ci/run.sh ci/formal.sh ci/static.sh ci/secrets.sh ci/results.sh ci/compare-results.py workflows/ci.yml; do copy "$f"; done
  echo
  echo ".github/merge-gate.json の unit・integration に、テストのコマンド（run）とジョブの名前（jobs）を、results に、テストの結果を測るコマンドを書くこと。"
  echo "既定のブランチが develop・main でなければ、.github/workflows/ci.yml の branches も直すこと。"
  echo "手元の確認: bash .github/ci/run.sh all"
fi
# 前のひな形のファイルは上書きしないので、足りないものを伝える
ci="$dest/.github/workflows/ci.yml"; run="$dest/.github/ci/run.sh"
if [ -f "$ci" ] && grep -q '\.github/ci/run\.sh' "$ci" && ! grep -q '^  results-kept:' "$ci"; then
  echo "前のひな形の ci.yml が残っている。テストの結果を比べるには、$src/workflows/ci.yml の results- で始まる 4 つのジョブを足すこと（results を none にするなら要らない）。"
fi
if [ -f "$run" ] && ! grep -q 'compare-results' "$run"; then
  echo "前のひな形の ci/run.sh が残っている。.github/ci/run.sh を、$src/ci/run.sh に差し替えること（比べる道具をコードと数えて、unit が none のとき失敗する）。"
fi
echo "この PR（.github/ を変えるもの）は、ユーザーがマージする。"
