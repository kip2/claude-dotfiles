#!/usr/bin/env bash
# どのプロジェクトでも要る、静的な点検。JSON とシェルスクリプトの書き間違いと、古くなった Q&A の一覧を見つける。
# 言語ごとの lint・型チェック・ビルドは、.github/merge-gate.json の static の run に足す
#   例: "run": "bash .github/ci/static.sh && npm ci && npm run lint && npm run typecheck && npm run build"
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
rc=0
while IFS= read -r -d '' f; do
  [ -f "$f" ] || continue
  case "$f" in
    tsconfig*.json | */tsconfig*.json | .vscode/* | */.vscode/*) ;; # コメントを書ける JSON なので見ない
    *.json) jq empty "$f" || { echo "JSON が壊れている: $f"; rc=1; } ;;
    *.sh)
      bash -n "$f" || { echo "シェルスクリプトが読めない: $f"; rc=1; }
      if command -v shellcheck >/dev/null 2>&1; then shellcheck -S error "$f" || rc=1; fi ;;
  esac
done < <(git ls-files -z)
# Q&A の一覧（new-project の雛形の仕組み）が、記録と合っているか。ci-ok に含めるため、ここでも見る
if [ -f scripts/gen-qa-index.sh ]; then bash scripts/gen-qa-index.sh --check || rc=1; fi
if [ "$rc" = 0 ]; then echo "静的な点検: 問題なし"; fi
exit "$rc"
