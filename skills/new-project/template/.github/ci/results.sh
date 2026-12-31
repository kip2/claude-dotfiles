#!/usr/bin/env bash
# テストの結果を測る・向き先の版と比べる。CI（.github/workflows/ci.yml の results-*）が使う。
# 使い方: bash .github/ci/results.sh measure <結果を置くフォルダ>
#         bash .github/ci/results.sh compare <向き先の結果> <PR の結果>   （向き先の版を取り出した状態で流す）
# フォルダの相対パスは、流した場所から数える。
#
# 何を流すかは .github/merge-gate.json の results に書く。
#   {"jobs": ["results-kept"], "run": "…", "coverage": true, "slack_lines": 0}
#     run は、テストを流し、JUnit の XML を $OUT/tests.xml に、網羅率（LCOV）を $OUT/lcov.info に書くコマンド。
#     $OUT には、手元で渡したフォルダがそのまま入る。始めに書き出し先を空にする道具（Vitest の reportsDirectory など）には、
#     $OUT を直接渡さず、一時フォルダに出してから写す
#     網羅率のファイルの名前は、リポジトリの先頭からのパスか絶対パスで、git にあるものだけにする（合わなければ、確かめられないとして回す）
#     coverage を false にすると、テストの名前だけで比べる。slack_lines は、網羅率が毎回揺れるリポジトリで許す行の数
#   {"none": "理由"}  … 測る仕組みがない
#
# テストが失敗しても、ここでは失敗にしない（失敗は unit などのジョブが知らせる）。測れなかったことを残し、比べるときにユーザーへ回す。
set -euo pipefail

from="$PWD"
abs() { case "$1" in /*) printf '%s\n' "$1" ;; *) printf '%s\n' "$from/$1" ;; esac; } # 下で移る前の場所から数える
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
conf=.github/merge-gate.json
die() { echo "results: $*" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || die "jq が見つからない"
run="$(jq -r '.results.run // ""' "$conf")" || die "$conf が読めない"
none="$(jq -r '.results.none // ""' "$conf")"

case "${1:-}" in
  measure)
    OUT="$(abs "${2:?結果を置くフォルダがない}")"
    mkdir -p "$OUT"
    OUT="$(cd "$OUT" && pwd)"; export OUT
    echo none >"$OUT/status"
    if [ -z "$run" ]; then echo "なし: ${none:-results が書かれていない}"; exit 0; fi
    status=failed
    if bash -euo pipefail -c "$run"; then status=ok; else echo "::warning::テストが失敗したか、測れなかった。この PR はユーザーが見る"; fi
    # 測る道具が $OUT を空にすることがあるので、終わってから書く
    mkdir -p "$OUT"
    pwd >"$OUT/root" # 絶対パスで書かれた網羅率を、リポジトリの中のパスに直すため
    echo "$status" >"$OUT/status" ;;

  compare)
    base="$(abs "${2:?向き先の結果がない}")"; head="$(abs "${3:?PR の結果がない}")"
    if [ -z "$run" ]; then echo "なし: ${none:-results が書かれていない}"; exit 0; fi
    tmp="$(mktemp -d)"
    merge="${GITHUB_SHA:?合わせたコミットの SHA がない}"
    git diff --name-status --no-renames --no-ext-diff --ignore-submodules=none -z HEAD "$merge" >"$tmp/changed"
    git diff -U0 --no-renames --no-ext-diff --no-textconv --no-color --text --ignore-submodules=none HEAD "$merge" >"$tmp/diff"
    git ls-tree -r -z --name-only --full-tree HEAD >"$tmp/base-files"
    git ls-tree -r -z --name-only --full-tree "$merge" >"$tmp/head-files"
    kept=false
    if python3 -I .github/ci/compare-results.py --config "$conf" --base "$base" --head "$head" --changed "$tmp/changed" --diff "$tmp/diff" \
      --base-files "$tmp/base-files" --head-files "$tmp/head-files" >"$tmp/summary"; then kept=true; fi
    cat "$tmp/summary"
    cat "$tmp/summary" >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
    echo "kept=$kept" >>"${GITHUB_OUTPUT:-/dev/null}" ;;

  *) die "使い方: bash .github/ci/results.sh <measure <フォルダ> | compare <向き先の結果> <PR の結果>>" ;;
esac
