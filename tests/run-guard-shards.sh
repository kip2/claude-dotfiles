#!/usr/bin/env bash
# 安全フックのテスト（skills/safety-rules/scripts/test-guard.sh）を、分けて同時に流す。全部で流すより速い。
# 使い方: bash tests/run-guard-shards.sh [分ける数（既定 8）]
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
n="${1:-8}"
out="$(mktemp -d)" # 詳しい結果はここに残る
pids=()
for ((i = 0; i < n; i++)); do
  SHARD="$i/$n" bash "$repo/skills/safety-rules/scripts/test-guard.sh" "$repo/hooks/guard-bash.sh" >"$out/$i" 2>&1 &
  pids+=($!)
done
rc=0
for ((i = 0; i < n; i++)); do
  wait "${pids[i]}" || rc=1
  grep '^FAIL\|^すべて成功\|^失敗あり' "$out/$i" || { echo "結果が出ていない（$i/$n）"; rc=1; }
done
if [ "$rc" = 0 ]; then echo "安全フックのテスト: すべて成功"; else echo "安全フックのテスト: 失敗あり（詳しくは $out）"; fi
exit "$rc"
