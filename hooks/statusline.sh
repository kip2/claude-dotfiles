#!/usr/bin/env bash
# Claude Code のステータスライン（ユーザー全体用）: 今のゴールと、始めてからの経過時間を 1 行で出す。
#   例: 🎯 claude-dotfiles に ADHD の工夫を入れる · ⏱ 1時間05分
#
# 読み取りと表示だけを行う。ファイルは書かない。
# - ゴール: このセッションの TaskCreate のタスク（~/.claude/tasks/<セッション ID>/*.json）のうち、
#   終わっていないもの（in_progress を優先）の metadata.goal。無ければ進行中のタスクの件名（▶ を付ける）。
# - 経過時間: Claude Code が渡す JSON の cost.total_duration_ms（セッションを始めてからの時間）。
# 取れない値は出さない。どちらも取れなければ何も出さない。jq が無いときも何も出さない。
#
# Orca から起動されたときは、Orca が statusLine に入れていたスクリプト
# （~/.orca/agent-hooks/claude-statusline.sh。使用量を Orca に送るだけで、表示は出さない）にも
# 同じ入力を渡す。表示を待たせないよう、裏で動かして出力は捨てる。

input="$(cat)"

# --- Orca への受け渡し（もともとの statusLine の役目を引き継ぐ） ---
if [ -n "${HOME-}" ] && [ -n "${ORCA_PANE_KEY-}${ORCA_AGENT_PANE-}" ]; then
  orca_sl="$HOME/.orca/agent-hooks/claude-statusline.sh"
  orca_cmd="$HOME/.orca/agent-hooks/claude-statusline.cmd"
  case "${OSTYPE-}" in
    msys*|cygwin*|win32*)
      # Windows（Git Bash）では、Orca は .cmd のほうを置く
      if [ -f "$orca_cmd" ]; then
        ( printf '%s' "$input" | "$orca_cmd" >/dev/null 2>&1 & ) >/dev/null 2>&1
      fi
      ;;
    *)
      if [ -f "$orca_sl" ] && [ -r "$orca_sl" ] && [ -x "$orca_sl" ]; then
        ( printf '%s' "$input" | /bin/sh "$orca_sl" >/dev/null 2>&1 & ) >/dev/null 2>&1
      fi
      ;;
  esac
fi

command -v jq >/dev/null 2>&1 || exit 0

session_id="$(printf '%s' "$input" | jq -r '.session_id // empty' 2>/dev/null)"
duration_ms="$(printf '%s' "$input" | jq -r '.cost.total_duration_ms // empty | floor' 2>/dev/null)"

# --- ゴール ---
goal=""
list_id="${CLAUDE_CODE_TASK_LIST_ID:-$session_id}"
case "$list_id" in
  ''|*/*|.*) list_id="" ;;   # 空・パスを含むものは使わない
esac
if [ -n "$list_id" ]; then
  tasks_dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/tasks/$list_id"
  if [ -d "$tasks_dir" ]; then
    goal="$(find "$tasks_dir" -maxdepth 1 -name '*.json' -type f -print0 2>/dev/null \
      | xargs -0 -r cat 2>/dev/null \
      | jq -rs '
          [ .[] | objects | select(.status == "in_progress" or .status == "pending") ]
          | sort_by([(if .status == "in_progress" then 0 else 1 end), -((.id // "0") | tonumber? // 0)])
          | ( (map(select((.metadata.goal // "") | type == "string" and . != "")) | first | .metadata.goal)
              // (map(select(.status == "in_progress" and ((.subject // "") | type == "string" and . != ""))) | if length > 0 then "▶ " + .[0].subject else empty end)
              // empty )
          | gsub("[\\n\\r\\t]"; " ")
          | if length > 40 then .[0:39] + "…" else . end
        ' 2>/dev/null)"
  fi
fi

# --- 経過時間 ---
elapsed=""
case "$duration_ms" in
  ''|*[!0-9]*) ;;
  *)
    mins=$((duration_ms / 60000))
    if [ "$mins" -ge 60 ]; then
      elapsed="$(printf '%d時間%02d分' $((mins / 60)) $((mins % 60)))"
    else
      elapsed="${mins}分"
    fi
    ;;
esac

out=""
[ -n "$goal" ] && out="🎯 $goal"
if [ -n "$elapsed" ]; then
  [ -n "$out" ] && out="$out · "
  out="${out}⏱ $elapsed"
fi
[ -n "$out" ] && printf '%s\n' "$out"
exit 0
