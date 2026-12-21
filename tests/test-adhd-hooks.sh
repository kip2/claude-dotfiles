#!/usr/bin/env bash
# ステータスライン（hooks/statusline.sh）と区切りの合図（hooks/break-reminder.sh）のテスト。
# 使い方: bash tests/test-adhd-hooks.sh
# 一時ディレクトリに偽のタスクと会話の記録を作って試す。~/.claude と Orca には触れない。
set -uo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
sl="$repo/hooks/statusline.sh"
br="$repo/hooks/break-reminder.sh"

work="$(mktemp -d)"
trap 'command rm -r -f -- "$work"' EXIT

pass=0; fail=0
expect() { # 名前 期待 実際
  if [ "$2" = "$3" ]; then pass=$((pass + 1)); else fail=$((fail + 1)); printf 'NG  %s\n    期待: [%s]\n    実際: [%s]\n' "$1" "$2" "$3"; fi
}
expect_has() { # 名前 含むべき文字列 実際
  case "$3" in *"$2"*) pass=$((pass + 1)) ;; *) fail=$((fail + 1)); printf 'NG  %s\n    含むべき: [%s]\n    実際: [%s]\n' "$1" "$2" "$3" ;; esac
}

# Orca への受け渡しが動かないようにする
unset ORCA_PANE_KEY ORCA_AGENT_PANE CLAUDE_CODE_TASK_LIST_ID
export CLAUDE_CONFIG_DIR="$work/claude"

# ===== ステータスライン =====
run_sl() { printf '%s' "$1" | bash "$sl"; }
task() { # セッション ID 番号 状態 件名 [ゴール]
  mkdir -p "$CLAUDE_CONFIG_DIR/tasks/$1"
  jq -n --arg id "$2" --arg st "$3" --arg su "$4" --arg g "${5-}" \
    '{id: $id, subject: $su, status: $st, metadata: (if $g == "" then {} else {goal: $g} end)}' \
    >"$CLAUDE_CONFIG_DIR/tasks/$1/$2.json"
}

task s1 1 completed 前の作業 "前のゴール"
task s1 2 in_progress 今の作業 "ADHD の工夫を入れる"
task s1 3 pending 次の作業 "ADHD の工夫を入れる"
expect "ゴールと経過時間" "🎯 ADHD の工夫を入れる · ⏱ 1時間05分" \
  "$(run_sl '{"session_id":"s1","cost":{"total_duration_ms":3900000}}')"

expect "タスクが無いときは経過時間だけ" "⏱ 2分" \
  "$(run_sl '{"session_id":"none","cost":{"total_duration_ms":120000}}')"

expect "何も取れないときは何も出さない" "" "$(run_sl '{}')"

expect "壊れた入力でも何も出さない" "" "$(run_sl 'not json')"

task s2 1 in_progress 見出しを直す
expect "ゴールが無ければ進行中の件名" "🎯 ▶ 見出しを直す" "$(run_sl '{"session_id":"s2"}')"

task s3 1 completed 終わった作業 "終わったゴール"
expect "終わったタスクのゴールは出さない" "⏱ 0分" \
  "$(run_sl '{"session_id":"s3","cost":{"total_duration_ms":59999}}')"

task s4 1 in_progress 長い "あいうえおかきくけこさしすせそたちつてとなにぬねのはひふへほまみむめもやゆよらりるれろわをん"
expect "長いゴールは 40 文字で切る" "🎯 あいうえおかきくけこさしすせそたちつてとなにぬねのはひふへほまみむめもやゆよら…" \
  "$(run_sl '{"session_id":"s4"}')"

expect "パスを含むセッション ID は使わない" "" "$(run_sl '{"session_id":"../s1"}')"

# ===== 区切りの合図 =====
T0=1800000000   # 適当な基準の時刻
ts() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%S.000Z; }
# 記録の行を作る: row 分 種類（p = 人の発言, a = 返答, r = ツールの結果）
row() {
  local t=$((T0 + $1 * 60))
  case "$2" in
    p) jq -cn --arg ts "$(ts $t)" '{type:"user", timestamp:$ts, message:{role:"user", content:"やって"}}' ;;
    a) jq -cn --arg ts "$(ts $t)" '{type:"assistant", timestamp:$ts, message:{role:"assistant", content:[{type:"text", text:"はい"}]}}' ;;
    r) jq -cn --arg ts "$(ts $t)" '{type:"user", timestamp:$ts, message:{role:"user", content:[{type:"tool_result", content:"ok"}]}}' ;;
  esac
}
run_br() { # 記録のファイル 今（分）
  jq -cn --arg p "$1" '{hook_event_name:"Stop", transcript_path:$p}' \
    | CLAUDE_BREAK_NOW=$((T0 + $2 * 60)) bash "$br"
}
transcript() { # 名前 "分 種類" ...
  local f="$work/$1.jsonl"; shift
  : >"$f"
  printf '{"type":"session-owner"}\n' >>"$f"   # 時刻の無い行は読み飛ばす
  local x
  for x in "$@"; do row ${x% *} ${x#* } >>"$f"; done
  printf '%s' "$f"
}

f="$(transcript short "0 p" "1 a" "5 r" "10 a")"
expect "10 分では出さない" "" "$(run_br "$f" 10)"

f="$(transcript cross50 "0 p" "10 a" "20 r" "30 a" "40 r" "48 a" "49 p" "50 a")"
expect_has "前の返答の後に 50 分をまたいだら出す" '"systemMessage":"⏸ 区切りどき: 続けて 51分' "$(run_br "$f" 51)"

f="$(transcript after50 "0 p" "10 a" "20 r" "30 a" "40 r" "48 a" "49 p" "52 a" "53 p" "54 a")"
expect "前の区間でまたいだ区切りは、二度出さない" "" "$(run_br "$f" 55)"

f="$(transcript cross100 "0 p" "10 a" "20 r" "30 a" "40 r" "50 a" "60 r" "70 a" "80 r" "90 a" "95 a" "97 p" "99 a")"
expect_has "100 分の区切りでもう一度出す" "続けて 1時間42分" "$(run_br "$f" 102)"

f="$(transcript rest "0 p" "10 a" "20 r" "30 a" "40 r" "48 a" "80 p" "81 a")"
expect "15 分以上休んだら数え直す" "" "$(run_br "$f" 82)"

f="$(transcript longturn "0 p" "10 r" "20 r" "30 r" "40 r" "50 r" "60 r" "70 r" "80 r" "90 r" "100 a")"
expect_has "1 回の長い返答でも、終わったときに出す" "続けて 1時間41分" "$(run_br "$f" 101)"

f="$(transcript away "0 p" "10 a" "20 r" "30 a" "40 r" "48 a")"
expect "最後の記録から長くあいていたら出さない" "" "$(run_br "$f" 70)"

expect "記録が無いときは何も出さない" "" "$(run_br "$work/none.jsonl" 60)"

out="$(printf 'not json' | bash "$br")"; code=$?
expect "壊れた入力でも何も出さない" "" "$out"
expect "いつも終了コード 0" "0" "$code"

printf '%s\n' "$(run_br "$work/cross50.jsonl" 51)" | jq -e '.systemMessage and (has("decision") | not) and (has("continue") | not)' >/dev/null
expect "出力は systemMessage だけ（止めない）" "0" "$?"

echo "OK: $pass  NG: $fail"
[ "$fail" -eq 0 ]
