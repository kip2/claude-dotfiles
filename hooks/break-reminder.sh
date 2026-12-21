#!/usr/bin/env bash
# Claude Code の Stop フック（ユーザー全体用）: 続けて作業した時間が 50 分の区切りを越えたら、
# 「区切りどき」と一言だけ出す。作業は止めない（ブロックしない。いつも終了コード 0）。
#
# 読み取りと表示だけを行う。状態のファイルは書かない。
# 会話の記録（transcript）の各行の時刻だけを読んで、次のように判定する。
#   - 「続けて作業した時間」: 記録の行と行の間が GAP 分（既定 15 分）以上あいたら、休んだとみなして数え直す。
#   - Stop（Claude が返答を終えた時）ごとに、前の返答の終わりから今までの間に
#     50 分・100 分・150 分…の区切りをまたいだかを見る。またいだときだけ一言出す。
#     区切りごとに 1 回だけ出る（前の返答の終わり〜今、の区間は重ならないため）。
# 出すときは JSON の systemMessage で、画面に一行出すだけ。Claude への指示にはしない。
#
# 間隔は環境変数で変えられる: CLAUDE_BREAK_MINUTES（既定 50）、CLAUDE_BREAK_GAP_MINUTES（既定 15）。
# 試すとき用: CLAUDE_BREAK_NOW に UNIX 時刻（秒）を入れると、それを「今」として判定する。

input="$(cat)"
command -v jq >/dev/null 2>&1 || exit 0

interval_min="${CLAUDE_BREAK_MINUTES:-50}"
gap_min="${CLAUDE_BREAK_GAP_MINUTES:-15}"
case "$interval_min" in ''|*[!0-9]*|0) interval_min=50 ;; esac
case "$gap_min" in ''|*[!0-9]*|0) gap_min=15 ;; esac
now="${CLAUDE_BREAK_NOW:-$(date +%s)}"
case "$now" in ''|*[!0-9]*) exit 0 ;; esac

transcript="$(printf '%s' "$input" | jq -r '.transcript_path // empty' 2>/dev/null)"
[ -n "$transcript" ] && [ -f "$transcript" ] && [ -r "$transcript" ] || exit 0

# 時刻のある行を「時刻<TAB>人の発言か(1/0)」にする。人の発言 = type が user で、
# isMeta でなく、中身がツールの結果ではないもの（そこから新しい返答が始まる）。
rows="$(jq -r '
  select(type == "object" and (.timestamp | type) == "string")
  | (.timestamp | sub("\\.[0-9]+"; "") | fromdateiso8601? // empty) as $t
  | ( if .type == "user" and (.isMeta != true) and (
          (.message.content | type) == "string"
          or ((.message.content | type) == "array" and all(.message.content[]; (.type? // "") != "tool_result"))
        ) then 1 else 0 end ) as $p
  | "\($t)\t\($p)"
' "$transcript" 2>/dev/null)"
[ -n "$rows" ] || exit 0

msg="$(printf '%s\n' "$rows" | awk -F '\t' -v now="$now" -v iv=$((interval_min * 60)) -v gap=$((gap_min * 60)) -v ivm="$interval_min" '
  {
    t = $1 + 0
    # 人の発言の行なら、その直前の行（= 前の返答の終わり）の時刻と、そのときの数え始めを覚える
    if (n > 0 && $2 == 1) { pt = last; ps = start; hp = 1 }
    if (n == 0 || t - last > gap) start = t        # 最初の行・休みのあとで数え直す
    last = t; n++
  }
  END {
    if (n == 0) exit
    # 今の時点での「続けて作業した時間」
    s_now = (now - last > gap) ? now : start
    el_now = now - s_now
    k_now = int(el_now / iv)
    if (k_now < 1) exit
    # 前の返答の終わりの時点での「続けて作業した時間」（別の続きなら 0）
    if (hp && ps == s_now) k_prev = int((pt - ps) / iv); else k_prev = 0
    if (k_now <= k_prev) exit
    h = int(el_now / 3600); m = int((el_now % 3600) / 60)
    if (h > 0) d = sprintf("%d時間%02d分", h, m); else d = sprintf("%d分", m)
    printf "⏸ 区切りどき: 続けて %s 作業している。水を飲む・立つなど、ひと息入れてもよいころ（作業はそのまま続けられる）", d
  }
')"

[ -n "$msg" ] || exit 0
jq -cn --arg m "$msg" '{systemMessage: $m}'
exit 0
