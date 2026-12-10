#!/usr/bin/env bash
# Claude Code SessionStart フック（ユーザー全体用）: Orca から起動されたセッションのときだけ、
# ~/.claude/orca.md（Orca で作業するときのルール）を Claude の文脈に足す。
#
# SessionStart フックが標準出力に出したテキストは、そのまま Claude の文脈に入る。
# フックは Claude Code の環境変数を受け継ぐので、Orca の環境変数で判定できる。
# Orca 以外のとき・orca.md が無いときは何も出さずに終わる（文脈には何も足されない）。
# 出力は 1 万文字までに収めること（超えると先頭 2,000 文字だけになる）。

# フックの入力（JSON）は使わないので読み捨てる。
cat >/dev/null 2>&1 || true

if [ -z "${ORCA_AGENT_SESSION_ID-}" ] && [ "${CLAUDE_CODE_ENTRYPOINT-}" != "orca" ]; then
  exit 0
fi

ORCA_MD="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/orca.md"
if [ ! -r "$ORCA_MD" ]; then
  exit 0
fi

echo "[orca-context] Orca から起動されたセッションなので、~/.claude/orca.md の内容を以下に読み込んだ"
cat "$ORCA_MD"
exit 0
