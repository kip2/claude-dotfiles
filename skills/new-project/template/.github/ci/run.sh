#!/usr/bin/env bash
# マージの関門の 1 段階を流す。CI（.github/workflows/ci.yml）と手元の両方で、同じものを使う。
# 使い方: bash .github/ci/run.sh <unit | integration | formal | static | secrets | all>
#
# 何を流すかは .github/merge-gate.json の stages に書く。
#   {"jobs": ["unit"], "run": "npm ci && npm test"}  … run を流す。jobs は CI のジョブの名前（安全フックが、成功したかを確かめる）
#   {"none": "理由"}                                 … 流すものがない。コードがあるのに unit を none のままにすると失敗する
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
conf=.github/merge-gate.json
STAGES=(unit integration formal static secrets)
CODE_RE='\.(js|jsx|ts|tsx|mjs|cjs|vue|svelte|py|rb|go|rs|php|java|kt|c|cc|cpp|cs|swift|ex|exs|hs|scala|clj|lua|dart)$'

die() { echo "merge-gate: $*" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || die "jq が見つからない"
jq -e '.version == 1 and (.stages | type) == "object"' "$conf" >/dev/null 2>&1 || die "$conf が読めない"

run_stage() {
  local s="$1" run none code
  jq -e --arg s "$s" '.stages[$s] | type == "object"' "$conf" >/dev/null || die "$conf に $s の段階がない"
  run="$(jq -r --arg s "$s" '.stages[$s].run // ""' "$conf")"
  none="$(jq -r --arg s "$s" '.stages[$s].none // ""' "$conf")"
  echo "== $s =="
  if [ -n "$run" ]; then
    bash -euo pipefail -c "$run" || die "$s が失敗した"
    return 0
  fi
  [ -n "$none" ] || die "$s に run も none（ない理由）も書かれていない"
  [ "$s" != secrets ] || die "秘密の検査（secrets）は none にできない"
  if [ "$s" = unit ]; then
    code="$(git ls-files | grep -vxF .github/ci/compare-results.py | grep -E "$CODE_RE" | sed -n 1p || true)" # 関門の道具は数えない
    [ -z "$code" ] || die "コード（$code など）があるのに、単体テストが none になっている（$none）"
  fi
  if [ "$s" = formal ]; then
    bash .github/ci/formal.sh --list-only || die "形式検証の仕様があるのに、formal が none になっている"
  fi
  echo "なし: $none"
}

case "${1:-}" in
  all) for s in "${STAGES[@]}"; do run_stage "$s"; done ;;
  unit | integration | formal | static | secrets) run_stage "$1" ;;
  *) die "使い方: bash .github/ci/run.sh <unit | integration | formal | static | secrets | all>" ;;
esac
