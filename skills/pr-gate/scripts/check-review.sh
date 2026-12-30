#!/usr/bin/env bash
# AI レビューの結果コメントを、PR に書く前に確かめる。安全フックがマージの前に見るのと同じ判定（review-gate.jq）を使う。
# 使い方: bash ~/.claude/skills/pr-gate/scripts/check-review.sh <コメントのファイル> [コミットの SHA（省くと HEAD）]
set -euo pipefail

file="${1:?使い方: check-review.sh <コメントのファイル> [SHA]}"
sha="${2:-$(git rev-parse HEAD)}"
here="$(cd "$(dirname "$(realpath "${BASH_SOURCE[0]}")")" && pwd)"
gate="$here/../../../hooks/review-gate.jq"
[ -f "$gate" ] || gate="$HOME/.claude/hooks/review-gate.jq"
[ -f "$gate" ] || { echo "review-gate.jq が見つからない" >&2; exit 1; }

reason="$(jq -rRs --arg sha "$sha" -f "$gate" "$file")" || { echo "読めない: $file" >&2; exit 1; }
if [ -n "$reason" ]; then echo "このままではマージできない: $reason"; exit 1; fi
echo "問題なし（$sha のレビューとして、関門を通る形）"
