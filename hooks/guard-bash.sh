#!/usr/bin/env bash
# Claude Code PreToolUse フック（ユーザー全体用）: 危険な Bash コマンドを実行前に止める。
# 権限ルール（settings.json）はコマンドの先頭しか見ないため、
# && や | でつないだ途中に紛れた危険な操作をここで正規表現で検出する。
# あわせて、main / develop への直接の push・commit を止める（ブランチ運用の保護）。
# push / PR 作成の前には、GitHub 側の保護が有効かを check-remote-protection.sh で確かめる。
# push・PR 作成・PR のマージの最終判断もここで行う（権限ルールの ask / deny には入れていない）：
#   - 自動化の対象のリポジトリ（automation-repos.txt）では、作業ブランチの push・PR 作成・PR へのコメントを確認なしで通し、
#     マージの関門（テスト・複数の AI レビュー・CI）をすべて通った PR だけ、Claude のマージを許す（merge_gate。docs/merge-gate.md）
#   - それ以外のリポジトリでは、push と PR 作成は確認を出し、マージは止める
#   - どのリポジトリでも、向き先が batch/（まとめ用ブランチ）で条件を満たす PR だけ、Claude のマージを許す
#     （batch_merge_gate。向き先が batch/ の PR は merge_gate より先にこちらで判断する）
#
# 入力: stdin に {"tool_input":{"command":"..."},"cwd":"..."} 形式の JSON
# 出力: 止めるときは permissionDecision=deny の JSON を出力する
#
# ルールを足すときは check / check_del の行を足し、
# ~/.claude/skills/safety-rules/scripts/test-guard.sh にテストを足すこと。

set -euo pipefail

input="$(cat)"
cmd="$(jq -r '.tool_input.command // ""' <<<"$input")"
raw_cmd="$cmd" # 正規化する前のコマンド（git -C / cd の先のパスを、引用符を考えて読むため）
cwd="$(jq -r '.cwd // ""' <<<"$input")"
[ -d "$cwd" ] || cwd="$PWD"

# コマンドを単語に分ける。TOKS に単語、TBAD に「展開できないもの（$ ` ~ を含む）か」、TSTART / TEND に位置（バイト）を入れる。
# ; & | ( ) と改行は区切り（TOKS はその文字、TBAD は S）にする
#   T_LIVE : シングルクォートの外に $ か ` がある / 引用符が閉じていない / コメント（#）かヒアドキュメント（<<）がある
#            （引用符の対応を、この簡単な読み方では確かめきれない印）
#   T_REDIR: リダイレクトがある / T_GLOB: 引用符の外に { } * ? [ ] がある（展開で別の単語になりうる）
#   T_R / T_U / T_B: 引用符の外に、リダイレクト / $ か ` / { がある単語の印（添え字は、その単語の始まりの位置）
#   $? は数字にしかならないので、変数とみなさない
T_LAST=""
tokenize() {
  if [ -n "$1" ] && [ "$1" = "$T_LAST" ]; then return 0; fi # 直前と同じものなら、結果がそのまま残っている
  T_LAST="$1"
  local LC_ALL=C # 1 バイトずつ見る（区切りはすべて ASCII なので結果は同じ。長いコマンドで文字の位置を数え直す遅さを避ける）
  local s="$1" i=0 c cur="" has=0 bad=0 q="" st=0
  local n=${#s}
  TOKS=(); TBAD=(); TSTART=(); TEND=(); T_LIVE=0; T_REDIR=0; T_GLOB=0; T_R=(); T_U=(); T_B=()
  while [ "$i" -lt "$n" ]; do
    c="${s:i:1}"
    if [ "$q" = "'" ]; then
      if [ "$c" = "'" ]; then q=""; else cur+="$c"; fi
    elif [ "$q" = '"' ]; then
      case "$c" in
        '"') q="" ;;
        '\') i=$((i + 1)); cur+="${s:i:1}" ;;
        '$' | '`') [ "${s:i:2}" = '$?' ] || { bad=1; T_LIVE=1; }; cur+="$c" ;;
        *) cur+="$c" ;;
      esac
    else
      [ "$has" = 1 ] || st=$i
      case "$c" in
        "'" | '"') q="$c"; has=1 ;;
        '\') i=$((i + 1)); [ "${s:i:1}" = $'\n' ] || { cur+="${s:i:1}"; has=1; } ;;
        ' ' | $'\t')
          if [ "$has" = 1 ]; then TOKS+=("$cur"); TBAD+=("$bad"); TSTART+=("$st"); TEND+=("$i"); fi
          cur=""; has=0; bad=0 ;;
        '&') # 2>&1 や &>x の & は、区切りではなくリダイレクトの一部
          if [ "${s:i+1:1}" = '>' ] || { [ "$i" -gt 0 ] && [[ "${s:i-1:1}" == [\<\>] ]]; }; then
            T_REDIR=1; T_R[st]=1; cur+="$c"; has=1
          else
            if [ "$has" = 1 ]; then TOKS+=("$cur"); TBAD+=("$bad"); TSTART+=("$st"); TEND+=("$i"); fi
            cur=""; has=0; bad=0
            TOKS+=("$c"); TBAD+=(S); TSTART+=("$i"); TEND+=("$((i + 1))")
          fi ;;
        $'\n' | ';' | '|' | '(' | ')')
          if [ "$has" = 1 ]; then TOKS+=("$cur"); TBAD+=("$bad"); TSTART+=("$st"); TEND+=("$i"); fi
          cur=""; has=0; bad=0
          TOKS+=("$c"); TBAD+=(S); TSTART+=("$i"); TEND+=("$((i + 1))") ;;
        '$' | '`') [ "${s:i:2}" = '$?' ] || { bad=1; T_LIVE=1; T_U[st]=1; }; cur+="$c"; has=1 ;;
        '~') [ "$has" = 1 ] || bad=1; cur+="$c"; has=1 ;;
        '#') # 単語の始まりの # から行末まではコメント。中の ' を引用符と読み違えないよう、読み飛ばす
          if [ "$has" = 1 ]; then cur+="$c"
          else
            T_LIVE=1
            while [ $((i + 1)) -lt "$n" ] && [ "${s:i+1:1}" != $'\n' ]; do i=$((i + 1)); done
          fi ;;
        '{' | '}' | '*' | '?' | '[' | ']') T_GLOB=1; [ "$c" != '{' ] || T_B[st]=1; cur+="$c"; has=1 ;;
        '<' | '>') T_REDIR=1; T_R[st]=1; [ "${s:i:2}" != '<<' ] || T_LIVE=1; cur+="$c"; has=1 ;;
        *) cur+="$c"; has=1 ;;
      esac
    fi
    i=$((i + 1))
  done
  [ -z "$q" ] || T_LIVE=1
  if [ "$has" = 1 ]; then TOKS+=("$cur"); TBAD+=("$bad"); TSTART+=("$st"); TEND+=("$n"); fi
}

# 本文・題名・コミットメッセージ・検索する文字列のように、コマンドとして動かない引数の中身を _TEXT_ に置き換える。
# 「本文に git push と書いただけ」で止まらないようにするため。結果は MASKED に入れる。
# 伏せるのは、次をすべて満たすときだけ。1 つでも外れたら何も伏せず、今までどおり全部を調べる：
#   - 変数・コマンド置換・コメント・ヒアドキュメント・かっこ・ワイルドカード・ブレースがなく、引用符が閉じている
#   - 区切りごとのコマンドが、全部 MASK_CMD_RE（渡された文字を、コマンドとして動かさないもの）にある
# そのうえで、本文を渡すオプションのすぐ後ろの、空白を含み - で始まらない単語だけを伏せる
MASK_CMD_RE='^((orca|orca-ide) orchestration|git (add|commit|tag|push|status|log|diff|fetch|-C)|gh (pr|issue|run)|(grep|egrep|fgrep|echo|printf|cd|head|tail|wc|cat|true|sort|uniq|jq)( .*)?)$'
mask_text() {
  local LC_ALL=C
  local i n w kind="" prev="" at_start=1 pos=0 out="" rep
  MASKED="$raw_cmd"
  case "$raw_cmd" in *[\'\"]*) ;; *) return 0 ;; esac
  tokenize "$raw_cmd"
  [ "$T_LIVE" = 0 ] && [ "$T_GLOB" = 0 ] || return 0
  n=${#TOKS[@]}
  for ((i = 0; i < n; i++)); do
    if [ "${TBAD[i]}" = S ]; then
      case "${TOKS[i]}" in '(' | ')') return 0 ;; esac
      at_start=1; continue
    fi
    if [ "$at_start" = 1 ]; then
      at_start=0
      w="${TOKS[i]}"
      if [ $((i + 1)) -lt "$n" ] && [ "${TBAD[i + 1]}" != S ]; then w+=" ${TOKS[i + 1]}"; fi
      [[ "$w" =~ $MASK_CMD_RE ]] || return 0
    fi
  done
  at_start=1
  for ((i = 0; i < n; i++)); do
    if [ "${TBAD[i]}" = S ]; then at_start=1; kind=""; continue; fi
    w="${TOKS[i]}"
    if [ "$at_start" = 1 ]; then
      at_start=0; prev=""
      # git -C <パス> commit の形も、git commit と同じに見る
      if [ "$w ${TOKS[i + 1]:-}" = 'git -C' ]; then w="git ${TOKS[i + 3]:-}"; else w+=" ${TOKS[i + 1]:-}"; fi
      case "$w" in
        'orca orchestration' | 'orca-ide orchestration') kind='^--(body|subject|question|note|spec|title)$' ;;
        'git commit' | 'git tag') kind='^(-[aqsv]*m|--message)$' ;;
        'gh pr' | 'gh issue') kind='^(--body|-b|--title|-t)$' ;;
        'grep '* | 'egrep '* | 'fgrep '*) kind=pattern ;;
        'echo '* | 'printf '*) kind=all; [ "$T_REDIR" = 0 ] || kind="" ;;
        *) kind="" ;;
      esac
      continue
    fi
    rep=""
    case "$kind" in
      '') ;;
      all) case "$w" in -* | */*) ;; *[[:space:]]*) rep=_TEXT_ ;; esac ;;
      pattern) # 最初の、オプションでない単語（探す文字列）だけ。ファイルの名前は伏せない
        if ! [[ "$w" =~ ^-[a-zA-Z]+$ ]]; then
          kind=""
          case "$w" in -* | */* | *.env*) ;; *[[:space:]]*) rep=_TEXT_ ;; esac
        elif [[ "$w" == *[efABCmdD]* ]]; then kind=""; fi ;;
      *)
        if [[ "$prev" =~ $kind ]]; then
          case "$w" in -*) ;; *[[:space:]]*) rep=_TEXT_ ;; esac
        elif [[ "$w" == --*=*[[:space:]]* ]] && [[ "${w%%=*}" =~ $kind ]]; then rep="${w%%=*}=_TEXT_"; fi ;;
    esac
    if [ -n "$rep" ]; then
      out+="${raw_cmd:pos:TSTART[i] - pos}$rep"; pos="${TEND[i]}"; prev=""
    else
      prev="$w"
    fi
  done
  MASKED="$out${raw_cmd:pos}"
}

mask_text
cmd="${MASKED//\\$'\n'/}" # 行の継続（行末の \ と改行）は、シェルと同じようにつなぐ。1 行ずつ調べて見落とさないため

# 判定の前にコマンドを正規化する（すり抜けへの備え。docs/design.md の 6.11）
#   flat: 引用符・バックスラッシュとコマンドのパスを取り除く  "gh" / g''h / /usr/bin/gh → gh
#   cmd : さらに git の全体オプションを取り除く  git -C dir / -c x=y / --no-pager push → git push
#   cmd2: 引用符の中・バックスラッシュの後の空白と ; & | を _ にしてから、cmd と同じ正規化をしたもの。
#         git -C "/a b" push -f や git -c "x=a b" push -f は、cmd だと「git b push -f」になり
#         push の判定をすり抜けるため、cmd2 でも判定する（has は cmd と cmd2 のどちらかに当たれば当たる）。
#         cmd は残すので、引用符の中に書いた危険な操作（bash -c "sudo …" など）はこれまでどおり止まる
strip_git_globals() {
  sed -E -e ':a' \
    -e 's/(^|[;&|(`[:space:]])git[[:space:]]+(-[Cc][[:space:]]*[^[:space:];&|]+|--(git-dir|work-tree|namespace|config-env|attr-source|shallow-file)([[:space:]]+|=)[^[:space:];&|]+|--[a-z-]+(=[^[:space:];&|]*)?|-[pP])([[:space:]]|$)/\1git\6/' \
    -e 'ta'
}
cur_branch() { # cur_branch <フォルダ> ： いまのブランチの名前。--short は、同じ名前のタグがあると heads/main になるので使わない
  local x; x="$(git -C "$1" symbolic-ref -q HEAD 2>/dev/null)" || return 0
  printf '%s' "${x#refs/heads/}"
}
strip_cmd_paths() { sed -E 's#(^|[;&|(`[:space:]])[^[:space:];&|(`]*/(gh|git)([[:space:];&|)`]|$)#\1\2\3#g'; }
glue_quoted() { # 引用符の中とバックスラッシュの後の空白・区切りを _ にして、引用符とバックスラッシュを取り除く
  local LC_ALL=C # tokenize と同じ理由（長いコマンドで遅くならないように）
  local s="$1" i=0 c q="" out=""
  local n=${#s}
  while [ "$i" -lt "$n" ]; do
    c="${s:i:1}"
    if [ -n "$q" ]; then
      if [ "$c" = "$q" ]; then q=""
      elif [ "$q" = '"' ] && [ "$c" = '\' ]; then i=$((i + 1)); c="${s:i:1}"; case "$c" in [[:space:]] | ';' | '&' | '|') out+="_" ;; *) out+="$c" ;; esac
      else case "$c" in [[:space:]] | ';' | '&' | '|') out+="_" ;; *) out+="$c" ;; esac
      fi
    else
      case "$c" in
        "'" | '"') q="$c" ;;
        '\') i=$((i + 1)); c="${s:i:1}"; case "$c" in [[:space:]] | ';' | '&' | '|') out+="_" ;; *) out+="$c" ;; esac ;;
        *) out+="$c" ;;
      esac
    fi
    i=$((i + 1))
  done
  printf '%s' "$out"
}
flat="$(printf '%s' "$cmd" | tr -d "\"'\\\\" | strip_cmd_paths)"
cmd2="$(glue_quoted "$cmd" | strip_cmd_paths | strip_git_globals)"
cmd="$(printf '%s' "$flat" | strip_git_globals)"
#   cmd3: gh の途中に挟んだ -R / --repo を取り除いたもの  gh pr -R a/b merge → gh pr merge
cmd3="$(printf '%s' "$cmd" | sed -E -e ':a' -e 's/(^|[;&|(`[:space:]])(gh([[:space:]]+[a-z-]+)?)[[:space:]]+(-R|--repo)([[:space:]]+|=)?[^[:space:];&|]+/\1\2/' -e 'ta')"

FOLDER_MSG='フォルダや複数ファイルの削除はユーザーが行う。消す候補ごとに、ファイル数・サイズ・git で管理しているか・コミットしていない変更があるかを示し、削除コマンドをユーザーに渡すこと'

deny() {
  jq -n --arg r "安全フックによりブロック: $1" '{
    hookSpecificOutput: {
      hookEventName: "PreToolUse",
      permissionDecision: "deny",
      permissionDecisionReason: $r
    }
  }'
  exit 0
}

# 止めずに、ユーザーに確認を出す（理由を表示する）
ask() {
  jq -n --arg r "安全フックからの確認: $1" '{
    hookSpecificOutput: {
      hookEventName: "PreToolUse",
      permissionDecision: "ask",
      permissionDecisionReason: $r
    }
  }'
  exit 0
}

# grep -q へはパイプで渡さない。grep が見つけてすぐ終わると、書き込む側が失敗し、pipefail で全体が「当たらない」になるため
ALL_CMDS="$cmd"$'\n'"$cmd2"$'\n'"$cmd3"
has() { grep -Eq -- "$1" <<<"$ALL_CMDS"; }
check() { if has "$1"; then deny "$2"; fi; }
check_del() { if has "$1"; then deny "$2。$FOLDER_MSG"; fi; }

# ---- 権限昇格・システム ----
check '(^|[;&|(`[:space:]])(sudo|su|doas)([[:space:]]|$)' '権限昇格（sudo / su / doas）は禁止'
check '(^|[;&|(`[:space:]])(mkfs(\.[a-z0-9]+)?|fdisk|parted|wipefs)([[:space:]]|$)' 'ディスク操作は禁止'
check '(^|[;&|(`[:space:]])dd[[:space:]].*of=/dev/' 'デバイスへの dd 書き込みは禁止'
check '>[[:space:]]*/dev/(sd|nvme|hd|mmcblk)' 'デバイスへの直接書き込みは禁止'
check ':\(\)[[:space:]]*\{' 'fork 爆弾は禁止'
check 'chmod[[:space:]]+(-[a-zA-Z]+[[:space:]]+)*0?777' 'chmod 777 は禁止'
check '(^|[;&|(`[:space:]])(shutdown|reboot|poweroff|halt)([[:space:]]|$)' '電源操作は禁止'
check 'systemctl[[:space:]]+([^;&|]*[[:space:]])?(reboot|poweroff|halt|suspend|hibernate)([[:space:]]|$)' 'systemctl による電源操作は禁止'
check '(curl|wget)[^|]*\|[[:space:]]*(sudo[[:space:]]+)?(ba|z|fi|da)?sh([[:space:]]|$)' 'ダウンロードしたスクリプトの即実行は禁止'

# ---- 削除（ファイルを 1 つずつ確認して消す。フォルダはユーザーが消す） ----
check_del '(^|[;&|(`[:space:]])rm[[:space:]]([^;&|]*[[:space:]])?(-[a-zA-Z]*[rR][a-zA-Z]*|--recursive)([[:space:]]|$)' '再帰的な削除（rm -r / -rf）は禁止'
check_del '(^|[;&|(`[:space:]])rm[[:space:]][^;&|]*[*?]' 'ワイルドカードを使った rm は禁止（1 ファイルずつ確認できないため）'
check_del '(^|[;&|(`[:space:]])rmdir([[:space:]]|$)' 'rmdir は禁止'
check_del '(^|[;&|(`[:space:]])find[[:space:]][^;&|]*(-delete|-exec(dir)?[[:space:]]+(rm|shred|unlink|rmdir))' 'find による一括削除は禁止'
check_del 'xargs[[:space:]]+([^;&|]*[[:space:]])?(rm|shred|unlink|rmdir)([[:space:]]|$)' 'xargs による一括削除は禁止'
check_del '(^|[;&|(`[:space:]])(gio[[:space:]]+(trash|remove)|trash|trash-put|trash-empty|trash-rm|shred|unlink)([[:space:]]|$)' 'ゴミ箱に入れる・完全に消すコマンドは禁止'
check_del 'git[[:space:]]+rm[[:space:]]([^;&|]*[[:space:]])?(-[a-zA-Z]*[rRf][a-zA-Z]*|--force)([[:space:]]|$)' 'git rm -r / -f は禁止'

# ---- git の破壊的な操作 ----
check 'git[[:space:]]+push([[:space:]][^;&|]*)?[[:space:]](--force(-with-lease)?(=[^[:space:]]*)?|-[a-zA-Z]*f[a-zA-Z]*|\+[^[:space:]]+)([[:space:]]|$)' '強制 push は禁止'
check 'git[[:space:]]+reset([[:space:]][^;&|]*)?[[:space:]]--hard' 'git reset --hard は禁止'
check 'git[[:space:]]+clean([[:space:]]|$)' 'git clean は禁止'
check 'git[[:space:]]+branch[[:space:]]([^;&|]*[[:space:]])?(-[a-zA-Z]*D[a-zA-Z]*([[:space:]]|$)|--delete[[:space:]]+([^;&|]*[[:space:]])?(--force|-f)([[:space:]]|$)|(--force|-f)[[:space:]]+([^;&|]*[[:space:]])?(--delete|-d)([[:space:]]|$))' 'git branch -D（強制削除）は禁止'
check 'git[[:space:]]+checkout[[:space:]]+(--[[:space:]]+)?\.(/)?([[:space:]]|$)' 'git checkout .（作業中の変更をすべて捨てる）は禁止'
check 'git[[:space:]]+checkout[[:space:]]([^;&|]*[[:space:]])?(-f|--force)([[:space:]]|$)' 'git checkout -f（作業中の変更を捨てる）は禁止'
check 'git[[:space:]][^;&|]*--no-veri' '--no-verify（git のフックを飛ばす）は禁止'
check 'git[[:space:]]+commit[[:space:]]([^;&|]*[[:space:]])?-n([[:space:]]|$)' 'git commit -n（git のフックを飛ばす）は禁止'

# git restore .（--staged だけなら取り消しではないので許可）
if has 'git[[:space:]]+restore[[:space:]]([^;&|]*[[:space:]])?\.(/)?([[:space:]]|$)'; then
  if ! has 'git[[:space:]]+restore[[:space:]][^;&|]*(--staged|-S)([[:space:]]|$)' \
     || has 'git[[:space:]]+restore[[:space:]][^;&|]*(--worktree|-W)([[:space:]]|$)'; then
    deny 'git restore .（作業中の変更をすべて捨てる）は禁止'
  fi
fi

# git のフックの場所（core.hooksPath）は .githooks 以外にさせない（git -c で渡すものも見るため、flat で調べる）
if grep -Eqi -- 'core\.hookspath' <<<"$flat"; then
  if ! grep -Eq -- '^git[[:space:]]+config[[:space:]]+(--local[[:space:]]+)?core\.hooksPath[[:space:]]+\.githooks[[:space:]]*$' <<<"$flat"; then
    deny 'core.hooksPath の変更は禁止（設定できるのは git config core.hooksPath .githooks だけ）'
  fi
fi

# 「git push」と書かずに push するコマンド。行き先を確かめられないので使わせない
check '(^|[;&|(`[:space:]/])git-(push|send-pack|http-push)([[:space:]]|$)' 'git-push などを直接動かす push は禁止。git push を使うこと'
check 'git[[:space:]]+(send-pack|http-push|for-each-repo)([^[:alnum:]_-]|$)' 'git send-pack / http-push / for-each-repo は禁止。git push を使うこと'
check 'git[[:space:]]+subtree[[:space:]]+([^;&|]*[[:space:]])?push([[:space:]]|$)' 'git subtree push は禁止（行き先のブランチを確かめられないため）'

# ---- GitHub ----
# gh pr merge は、下の batch_merge_gate（向き先が batch/ の PR）か merge_gate（自動化の対象のリポジトリの develop 向け）で判断する。どちらにも当たらなければ止める
GH_OPTS='(-[^[:space:]]+[[:space:]]+([^-[:space:]][^[:space:]]*[[:space:]]+)?)*' # 途中に挟んだオプション（と、その値）
check "(^|[;&|(\`[:space:]])gh[[:space:]]+${GH_OPTS}repo[[:space:]]+${GH_OPTS}(delete|edit)([^[:alnum:]_-]|\$)" 'リポジトリの削除・設定変更（公開範囲など）は禁止'
check '(^|[;&|(`[:space:]])gh[[:space:]]+api[[:space:]][^;&|]*(rulesets|protection)' 'ブランチ保護の設定変更はユーザーが行う'
check "(^|[;&|(\`[:space:]])gh[[:space:]]+${GH_OPTS}repo[[:space:]]+${GH_OPTS}sync([^[:alnum:]_-]|\$)" 'gh repo sync は禁止（リモートのブランチを直接書き換えるため）'
check '(^|[;&|(`[:space:]])gh[[:space:]]+ruleset([[:space:]]|$)' 'ブランチ保護（ruleset）の操作はユーザーが行う'
check '(^|[;&|(`[:space:]])gh[[:space:]]+auth[[:space:]]+(token|git-credential|login|logout|refresh|switch|setup-git)([^[:alnum:]_-]|$)' 'gh のログイン情報の表示・変更は禁止'
check '(^|[;&|(`[:space:]])gh[[:space:]]+auth[[:space:]]+status([[:space:]][^;&|]*)?[[:space:]](--show-token|-[a-zA-Z]*t[a-zA-Z]*)([^[:alnum:]_-]|$)' 'gh のトークンの表示（gh auth status --show-token）は禁止'
check 'git[[:space:]]+credential([^[:alnum:]_]|$)' 'git の認証情報の読み出し（git credential）は禁止'
check '(^|[;&|(`[:space:]])gh[[:space:]]+alias[[:space:]]+(set|import)([^[:alnum:]_-]|$)' 'gh の別名の登録は禁止（別名で安全ルールを逃れられるため）'
check '(^|[;&|(`[:space:]])gh[[:space:]]+(extension|extensions|ext)[[:space:]]+(install|upgrade|exec|create)([^[:alnum:]_-]|$)' 'gh の拡張機能の導入・実行は禁止'
check '(^|[;&|(`[:space:]])gh[[:space:]]+(secret|variable)([^[:alnum:]_-]|$)' 'GitHub の Secrets / Variables の操作は禁止'
check '(^|[;&|(`[:space:]])gh[[:space:]]+release[[:space:]]+(create|delete|delete-asset|edit|upload)([^[:alnum:]_-]|$)' 'リリースの作成・変更・削除はユーザーが行う'
check '(^|[;&|(`[:space:]])gh[[:space:]]+workflow[[:space:]]+(run|enable|disable)([^[:alnum:]_-]|$)' 'ワークフローの実行・有効化・無効化はユーザーが行う'
check '(^|[;&|(`[:space:]])gh[[:space:]]+repo[[:space:]]+set-default' 'gh の既定のリポジトリの変更は禁止'
# gh -R owner/repo のような前置きのオプションがあっても止める。本文の中の「delete-last」（-- なし）には当たらない
check '(^|[;&|(`[:space:]])gh[[:space:]]+([^;&|]*[[:space:]])?(issue|pr)[[:space:]]+comment([[:space:]][^;&|]*)?[[:space:]]--delete-last([^[:alnum:]_-]|$)' 'コメントの削除（gh issue / pr comment --delete-last）は禁止（消したコメントは戻せないため）'
check 'git[[:space:]]+remote[[:space:]]+(-[^[:space:]]+[[:space:]]+)*(add|set-url|rename)([[:space:]]|$)' 'push 先（リモート）の追加・変更はユーザーが行う'
check 'git[[:space:]]+config[[:space:]][^;&|]*(credential|[Ii]nstead[Oo]f|[Aa][Ll][Ii][Aa][Ss]\.|remote\.[^[:space:]]+\.(push)?url)' 'git の認証情報・push 先の URL・別名（alias）の設定は禁止'
# git -c / --config-env で渡す設定は、正規化で消える前の flat で調べる
if grep -Eqi -- 'git[[:space:]]+([^;&|]*[[:space:]])?(-c|--config-env)([[:space:]]+|=)?[^[:space:];&|]*(credential|insteadof|alias\.|\.(push)?url=)' <<<"$flat"; then
  deny 'git -c での認証情報・push 先の URL・別名（alias）の指定は禁止'
fi
check '(^|[;&|(`[:space:]])([^[:space:];&|(`]*/)?secret-tool[[:space:]]+(lookup|search|store|clear|lock|unlock)([^[:alnum:]_-]|$)' 'キーリングの秘密の読み書き（secret-tool）はユーザーが行う'
check '(^|[;&|(`[:space:]])(GH_CONFIG_DIR|GH_TOKEN|GITHUB_TOKEN|GH_ENTERPRISE_TOKEN|GITHUB_ENTERPRISE_TOKEN)=' 'gh を別のログインやトークンで動かす指定は禁止'
check '(^|[;&|(`[:space:]])((ba|z|da)?sh|source|exec|\.)[[:space:]]+([^;&|]*[[:space:]])?[^[:space:];&|]*(github-setup|protect-existing-repos)\.sh' 'GitHub のセットアップスクリプトはユーザーが自分のターミナルで実行する'
check '(^|[;&|(`])[[:space:]]*[^[:space:];&|]*(github-setup|protect-existing-repos)\.sh' 'GitHub のセットアップスクリプトはユーザーが自分のターミナルで実行する'

check '(^|[;&|(`[:space:]])GH_(REPO|HOST)=' 'gh の相手を環境変数（GH_REPO / GH_HOST）で変えるのは禁止（安全フックが相手を確かめられないため）。-R で書くこと'

check '(^|[;&|(`[:space:]])gh[[:space:]]+([^;&|]*[[:space:]])?pr[[:space:]]+close([[:space:]][^;&|]*)?[[:space:]](--delete-branch|-d)([^[:alnum:]_-]|$)' 'PR を閉じるついでのブランチの削除は禁止'

# gh api の書き込み（GET / HEAD 以外）。-f / -F / --input で値を渡すと、gh は自動で POST にする。
# 1 つずつ、gh と同じ読み方（-iXPUT のような短いオプションのまとめ書き・api の前に置いたオプションも）で調べ、
# 読み取りだと言い切れなければ止める
# 知らないオプションは、gh 自身がエラーにして何も送らないので、見逃してよい
API_WHY=""; API_U=0; GH_MERGE=0
gh_api_check() { # gh_api_check <引用符を考えて分けた単語なら 1> <gh の後ろの単語...> ： 書き込みでありうるなら、理由を API_WHY に入れる
  local strict="$1" i j c v prev=0 at=-1 fields=0 method=0; shift
  local -a w=("$@") o=()
  # サブコマンドが api か。前に置いたオプションの値かもしれない単語は、読み飛ばして探す
  for ((i = 0; i < ${#w[@]}; i++)); do
    case "${w[i]}" in
      '') ;; # gh は空の単語を読み飛ばす
      api) at=$i; break ;;
      -*) prev=1 ;;
      *) [ "$prev" = 1 ] || return 0; prev=0 ;;
    esac
  done
  [ "$at" -ge 0 ] || return 0
  o=("${w[@]:0:at}" "${w[@]:at + 1}")
  api_method() { method=1; case "${1^^}" in GET | HEAD) ;; *) API_WHY="メソッドが ${1:-空}" ;; esac; }
  for ((i = 0; i < ${#o[@]}; i++)); do
    v="${o[i]}"
    case "$v" in
      --) break ;;
      --method) i=$((i + 1)); api_method "${o[i]:-}" ;;
      --method=*) api_method "${v#*=}" ;;
      --field | --raw-field | --input) fields=1; i=$((i + 1)) ;;
      --field=* | --raw-field=* | --input=*) fields=1 ;;
      --header | --jq | --template | --preview | --cache | --hostname) i=$((i + 1)) ;;
      --*) case "${v%%=*}" in *['{$`']*) [ "$strict" = 0 ] || API_WHY="展開で変わるオプション（$v）" ;; esac ;;
      -?*)
        for ((j = 1; j < ${#v}; j++)); do
          c="${v:j:1}"
          case "$c" in
            i | h) [ "${v:j+1:1}" != = ] || break ;;
            X | f | F | H | q | t | p)
              c="$c${v:j+1}"
              if [ "${#c}" = 1 ]; then i=$((i + 1)); c="$c${o[i]:-}"; fi
              case "$c" in X*) c="${c#X}"; api_method "${c#=}" ;; [fF]*) fields=1 ;; esac
              break ;;
            '{' | '$' | '`') [ "$strict" = 0 ] || API_WHY="展開で変わるオプション（$v）"; break ;;
            *) break ;;
          esac
        done ;;
      '$'* | '`'* | '{'*) [ "$strict" = 0 ] || API_WHY="オプションに化けうる単語（$v）" ;;
    esac
  done
  # 引用符の外の変数は、空白で分かれて別のオプションになりうる
  if [ "$strict" = 1 ] && [ "$API_U" = 1 ]; then API_WHY='引用符で囲んでいない変数がある'; fi
  case "${o[*]}" in *'[@]'*'}'* | *'$@'* | *'${@'*) [ "$strict" = 0 ] || API_WHY='配列（$@ や ${x[@]}）がある' ;; esac
  case "${o[*],,}" in *method-override*) API_WHY="メソッドを置き換えるヘッダー" ;; esac
  if [ "$method" = 0 ] && [ "$fields" = 1 ]; then API_WHY="-f / -F / --input で値を渡すと POST になる"; fi
}
api_deny() { [ -z "$API_WHY" ] || deny "gh api の書き込み（GET 以外）は禁止（$API_WHY）。読み取りだと分かる形で書くこと（パスは変数で始めず、変数を使うなら \"repos/\$R/pulls\" のように全体を引用符で囲む）"; }
# gh の途中にオプションを挟んだ pr merge か（gh pr --squash=true merge 7 など）。
# オプションの次の単語は、その値かもしれないし、サブコマンドかもしれないので、両方の読み方で追う
gh_is_merge() { # gh_is_merge <gh の後ろの単語...>
  local x prev=0 a=1 b=0 na nb # a: pr を探している読み方 / b: pr まで読んで merge を探している読み方
  for x in "$@"; do
    case "$x" in '') continue ;; -*) prev=1; continue ;; esac
    na=0; nb=0
    if [ "$prev" = 1 ]; then na=$a; nb=$b; fi
    if [ "$b" = 1 ] && [ "$x" = merge ]; then return 0; fi
    if [ "$a" = 1 ] && [ "$x" = pr ]; then nb=1; fi
    a=$na; b=$nb; prev=0
    [ "$a$b" != 00 ] || return 1
  done
  return 1
}
hidden_sub() { # hidden_sub <サブコマンドの単語> <git|gh> ： 変数・ブレース・ワイルドカードで書かれていたら止める
  case "$1" in *['${*?']*) deny "$2 のサブコマンドが変数や { }、ワイルドカードで書かれていて（$1）、何をするか確かめられない。そのまま書くこと" ;; esac
}
# コマンドを引用符を考えて単語に分け、どこにある gh も（timeout 9 gh …、bash -c "gh …"、"$(gh …)" の中も）調べる
gh_scan() { # gh_scan <コマンド> <深さ>
  local depth="$2" idx i j x; local -a t b st u=() seg=() su=() rest nested=()
  tokenize "$1"
  t=("${TOKS[@]}" ';'); b=("${TBAD[@]}" S); st=("${TSTART[@]}" 0)
  for idx in "${!TOKS[@]}"; do u+=("${T_U[TSTART[idx]]:-0}"); done
  u+=(0)
  for idx in "${!t[@]}"; do
    if [ "${b[idx]}" != S ]; then
      seg+=("${t[idx]}"); su+=("${u[idx]}")
      case "${t[idx]}" in
        *gh*[[:space:]\(]*api* | *gh*[[:space:]\(]*merge* | *git*[[:space:]]*[\$\{]* | *gh*[[:space:]]*[\$\{]*) [ "$depth" -ge 3 ] || nested+=("${t[idx]}") ;;
      esac
      continue
    fi
    for i in "${!seg[@]}"; do
      x="${seg[i]##*[/\`]}"
      if [ "$x" = git ]; then
        j=$((i + 1))
        while :; do case "${seg[j]:-}" in -C | -c) j=$((j + 2)) ;; -*) j=$((j + 1)) ;; *) break ;; esac; done
        hidden_sub "${seg[j]:-}" git
      fi
      [ "$x" = gh ] || continue
      if [ "${seg[i + 1]:-}" = pr ]; then hidden_sub "${seg[i + 2]:-}" gh; else hidden_sub "${seg[i + 1]:-}" gh; fi
      API_U=0
      for ((j = i + 1; j < ${#seg[@]}; j++)); do [ "${su[j]}" = 0 ] || API_U=1; done
      rest=("${seg[@]:i + 1}"); rest=("${rest[@]%\`}")
      gh_api_check 1 "${rest[@]}"
      if gh_is_merge "${rest[@]}"; then GH_MERGE=1; fi
    done
    seg=(); su=()
  done
  for x in "${nested[@]}"; do gh_scan "$x" $((depth + 1)); done
}
case "$flat" in
  *gh*api* | *gh*merge* | *git*[\$\{*?]* | *gh*[\$\{*?]*)
    gh_scan "$MASKED" 0
    # 引用符の対応を読み違えたとき（ヒアドキュメントの中の ' など）のために、引用符を消した文字の上でも探す
    while IFS= read -r line; do
      case "$line" in *gh*api* | *gh*merge*) ;; *) continue ;; esac
      IFS=$' \t' read -r -a aw <<<"$line"
      for i in "${!aw[@]}"; do
        [ "${aw[i]}" = gh ] || continue
        gh_api_check 0 "${aw[@]:i + 1}"
        if gh_is_merge "${aw[@]:i + 1}"; then GH_MERGE=1; fi
      done
    done < <(printf '%s\n' "$cmd" | tr ';&|()`' '\n\n\n   ')
    api_deny ;;
esac

# ---- 秘密情報 ----
check '(cat|less|more|head|tail|bat|grep|cp|scp|curl|source|base64|xxd)[[:space:]].*\.env([[:space:]]|$|\.[a-z]+)' '.env の読み取り・送信は禁止'
check '(cat|less|more|head|tail|bat|grep|cp|scp|curl|base64|xxd|tar|zip)[[:space:]][^;&|]*(\.ssh/|\.gnupg/|\.aws/|\.azure/|\.kube/|\.git-credentials|\.config/gh/|\.claude/\.credentials|\.npmrc|\.pypirc|\.docker/config|\.local/share/keyrings)' '認証情報の読み取りは禁止'
check '(~|\$HOME)/\.ssh|/\.ssh/id_' 'SSH 鍵へのアクセスは禁止'

# ---- ブランチ運用: main / develop には直接 push・commit・取り込みをしない ----
PROTECT_MSG='main / develop には直接変更しない。develop から作業ブランチ（feature/〜, fix/〜, docs/〜）を切り、develop への PR を作ること。マージはユーザーが行う（自動化の対象のリポジトリでマージの関門を通った PR と、条件を満たす batch/ 向けの PR を除く）'

check 'git[[:space:]]+push[[:space:]]([^;&|]*)([[:space:]:]|refs/heads/)(main|develop)([[:space:];&|)`]|$)' "main / develop への push は禁止。$PROTECT_MSG"

# remote が 1 つもないリポジトリ（GitHub に上げない学習用など）では、main / develop への
# commit と取り込み（merge / cherry-pick / revert / am / rebase）を許す。push は許さない。
# git remote が失敗したときと、コマンドが別のリポジトリを指しうる形（--git-dir / --work-tree / GIT_DIR など、
# bash -c / eval / xargs / find -exec の中の git）では、対象を確かめられないので例外にしない（今までどおり止める）
OPAQUE_TARGET_RE='--git-dir|--work-tree|GIT_(DIR|WORK_TREE|COMMON_DIR)=|(^|[;&|(`])[[:space:]]*([^;&|]*[[:space:]/])?((ba|z|da|fi)?sh[[:space:]]+([^;&|]*[[:space:]])?-[a-z]*c|xargs)[[:space:]]|(^|[;&|(`])[[:space:]]*eval[[:space:]]|-exec(dir)?[[:space:]]'
no_remote() { # no_remote <フォルダ>
  local out
  if grep -Eq -- "$OPAQUE_TARGET_RE" <<<"$flat"; then return 1; fi
  out="$(git -C "$1" remote 2>/dev/null)" || return 1
  [ -z "$out" ]
}

branch=""
if git -C "$cwd" rev-parse --git-dir >/dev/null 2>&1; then
  branch="$(cur_branch "$cwd")"
fi
if [ "$branch" = "main" ] || [ "$branch" = "develop" ]; then
  if ! no_remote "$cwd"; then
    if has 'git[[:space:]]+(merge|cherry-pick|revert|am|rebase)([[:space:]]|$)'; then
      deny "いま $branch ブランチにいるため、merge / cherry-pick / revert / am / rebase は禁止。$PROTECT_MSG"
    fi
    # コミットが 1 つもないリポジトリの最初のコミットだけは許可（develop を作るため）
    if has 'git[[:space:]]+commit([[:space:]]|$)' && git -C "$cwd" rev-parse --verify -q HEAD >/dev/null 2>&1; then
      deny "いま $branch ブランチにいるため commit は禁止。$PROTECT_MSG"
    fi
  fi
fi

# ---- git -C <パス> / cd <パス> の先が main / develop のときも、commit・取り込みを止める ----
# 上の判定は cwd（セッションの作業フォルダ）しか見ないため、
#   git -C <main のチェックアウト> rebase ... / cd <develop のチェックアウト> && git commit ...
# のように別の場所を指すと、すり抜けてしまう。ここではコマンドを引用符を考えて単語に分け、
# git -C と cd（pushd）で指した場所のブランチを、cwd を起点に解いて確かめる。
# パスが存在しない・ブランチが読めない・~ や $X が入っていて展開できないときは、安全側に倒して止める。
TARGET_SUB_RE='^(commit|merge|cherry-pick|revert|am|rebase)$'

# 相対パスを基準のフォルダから解く
resolve_dir() { case "$2" in /*) printf '%s' "$2" ;; *) printf '%s/%s' "$1" "$2" ;; esac; }

# guard_target <フォルダ> <展開できないなら 1> <サブコマンド> <コマンドに書かれたパス>
guard_target() {
  local d="$1" u="$2" sub="$3" shown="$4" b="" hn
  local why="git -C / cd の先（$shown）"
  [ "$u" = 1 ] && deny "$why は ~ や変数を含み展開できないため、ブランチを確かめられない。$sub を止めた。パスを展開して書くこと。$PROTECT_MSG"
  [ -d "$d" ] || deny "$why のフォルダがないため、ブランチを確かめられない。$sub を止めた。$PROTECT_MSG"
  git -C "$d" rev-parse --git-dir >/dev/null 2>&1 \
    || deny "$why が git のリポジトリでないため、ブランチを確かめられない。$sub を止めた。$PROTECT_MSG"
  b="$(cur_branch "$d")"
  if [ -z "$b" ]; then # HEAD が切り離されている：rebase の途中なら、rebase しているブランチを見る
    for hn in rebase-merge/head-name rebase-apply/head-name; do
      hn="$(git -C "$d" rev-parse --git-path "$hn" 2>/dev/null || true)"
      case "$hn" in /*) ;; *) hn="$d/$hn" ;; esac
      if [ -f "$hn" ]; then b="$(sed 's#^refs/heads/##' "$hn")"; break; fi
    done
  fi
  if [ "$b" = "main" ] || [ "$b" = "develop" ]; then
    # コミットが 1 つもないリポジトリの最初のコミットだけは許可（上の cwd の判定と同じ）
    if [ "$sub" = commit ] && ! git -C "$d" rev-parse --verify -q HEAD >/dev/null 2>&1; then return 0; fi
    # remote が 1 つもないリポジトリは許可（同上）
    if no_remote "$d"; then return 0; fi
    if [ "$sub" = commit ]; then
      deny "$why は $b ブランチのため commit は禁止。$PROTECT_MSG"
    fi
    deny "$why は $b ブランチのため、merge / cherry-pick / revert / am / rebase は禁止。$PROTECT_MSG"
  fi
}

# 1 つの区切り（; && など）の中の単語を見る。cd なら今いる場所を動かし、git なら行き先を確かめる
TGT_DIR="$cwd"; TGT_BAD=0; TGT_MOVED=0
TGT_SEEN=() # cd で通った場所の全部。かっこ・パイプ・|| の中の cd は外に効くとは限らないので、言い切れないときは全部を確かめる
# 見つけた git push と gh pr の行き先。CD_COUNT は cd の回数、SEP_LOOSE は && のほかの区切りが前にある印。
# 「cd <パス> && … && git push」のほかは、cd が効いたかどうかを言い切れないので EXACT=0 にし、cwd と cd の先の両方で判断する
CD_COUNT=0; CD_FIRST=0; SEG_NO=0; SEP_LOOSE=0
PU_DIR=(); PU_BAD=(); PU_EXACT=(); PU_ODD=(); PU_ARGS=(); PU_OTHERS=()
CM_DIR=(); CM_ARGS=(); CM_ODD=(); CM_EXACT=() # git commit（レビュー役の確認に使う）
GH_SUB=(); GH_DIR=(); GH_EXACT=()
# push と一緒に流すコマンド。このフックは、コマンドが動く前のブランチと設定で push の行き先を決めるので、
# 先に変えられると見誤る。変えない・外へ何もしないと分かっているもの（下の一覧）のほかは、push の前に流させない
#   MIX_DENY: ブランチか push 先の設定を変えうる git（止める。分けて流せば済む） / MIX_ASK: 何をするか言い切れないもの（確認を出す）
#   LATE_*  : 最後の push より後ろにあるもの。&& か ; だけでつながっていれば行き先に響かないので、数えない
#   MIX_CONC: 順番に動くとは限らない形（| と &、かっこ、繰り返し）がある
MIX_DENY=""; MIX_ASK=""; LATE_DENY=""; LATE_ASK=""; MIX_CONC=0
git_keeps_branch() { # git_keeps_branch <サブコマンド> <引数...>
  local sub="$1" a list=0 pos=0; shift
  case "$sub" in
    add | commit | status | diff | log | show | fetch | pull | merge | rev-parse | rev-list | show-ref | cat-file | blame | shortlog | for-each-ref \
      | ls-files | ls-remote | merge-base | describe | rm | mv | restore | reset | tag)
      # ファイルへ書く・別のプログラムを動かす・upstream を変えるオプション（省略形も）
      for a in "$@"; do
        case "$sub:$a" in
          *:--output-indicator-* | *:--exit-code | *:--unshallow | *:--update-*) ;;
          *:--ou* | fetch:--u* | pull:--u* | ls-remote:--u* | ls-remote:--e* | fetch:--se* | pull:--se*) return 1 ;;
        esac
      done ;;
    branch) # 一覧を出す形だけ。名前は、一覧の絞り込みに使うときだけ
      for a in "$@"; do
        case "$a" in
          --list | --contains | --contains=* | --no-contains | --merged | --merged=* | --no-merged) list=1 ;;
          --show-current | -v | -vv | -a | -r | --all | --remotes | --format=* | --sort=*) ;;
          -*) return 1 ;;
          *) pos=1 ;;
        esac
      done
      [ "$pos" = 0 ] || [ "$list" = 1 ] || return 1 ;;
    remote)
      while [ $# -gt 0 ]; do case "$1" in -v | --verbose) shift ;; *) break ;; esac; done
      case "${1:-}" in '' | get-url | show) ;; *) return 1 ;; esac ;;
    config) case "${1:-}" in --get | --get-all | --get-regexp | --list | -l | get | list) ;; -* | '') return 1 ;; *) [ $# -eq 1 ] || return 1 ;; esac ;;
    worktree) [ "${1:-}" = list ] || return 1 ;;
    stash) case "${1:-}" in list | show) ;; *) return 1 ;; esac ;;
    symbolic-ref) for a in "$@"; do case "$a" in --short | -q | --quiet) ;; -*) return 1 ;; *) pos=$((pos + 1)) ;; esac; done; [ "$pos" -le 1 ] || return 1 ;;
    *) return 1 ;;
  esac
}
mix_segment() { # mix_segment <単語...> ： git のほかのコマンド
  case "$1" in
    printf | test | '[') case " ${*:2} " in *' -v'*) LATE_ASK="$1 -v" ;; esac ;; # -v は、変数を書き換える・添字の中のコマンドを動かす
    cd | pushd | popd | echo | true | false | : | pwd | ls | cat | head | tail | wc | grep | date | sleep | fi | done) ;;
    gh)
      [[ "${2:-} ${3:-}" =~ ^(pr (create|view|list|status|checks|diff|comment|edit|ready|merge)|run (view|list|watch)|issue (view|list|create|comment)|api .*)$ ]] \
        || LATE_ASK="$1 ${2:-} ${3:-}" ;;
    *) LATE_ASK="$1" ;;
  esac
}
seg_exact() { [ "$CD_COUNT" -eq 0 ] || { [ "$CD_COUNT" -eq 1 ] && [ "$CD_FIRST" = 1 ] && [ "$SEP_LOOSE" = 0 ]; }; }
check_segment() {
  SEG_NO=$((SEG_NO + 1))
  local -a w=("${SEG_W[@]}") f=("${SEG_F[@]}") r=("${SEG_R[@]}") br=("${SEG_B[@]}")
  local n=${#w[@]} k=0 base d u moved sub odd=0 exact args x i
  # 前に付く VAR=x や command / env などは読み飛ばす
  while [ "$k" -lt "$n" ]; do
    case "${w[k]}" in
      do | while | until) MIX_CONC=1; k=$((k + 1)) ;;
      command | builtin | env | exec | nice | nohup | time | '{' | '}' | '!' | then | else | if) k=$((k + 1)) ;;
      *) if [[ "${w[k]}" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then k=$((k + 1)); else break; fi ;;
    esac
  done
  [ "$k" -lt "$n" ] || return 0
  base="${w[k]##*/}"
  [ "$base" = git ] || mix_segment "$base" "${w[@]:k + 1}"
  for ((x = 0; x < n; x++)); do # ファイルへ書くリダイレクト（.git/HEAD などへも書ける）
    [ "${r[x]}" = 1 ] || continue
    case "${w[x]}" in
      '2>&1' | '>&2' | '1>&2' | '>/dev/null' | '2>/dev/null' | '&>/dev/null') ;;
      '>' | '2>' | '&>') [ "${w[x + 1]:-}" = /dev/null ] || LATE_ASK="${w[x]} ${w[x + 1]:-}" ;;
      *) LATE_ASK="${w[x]}" ;;
    esac
  done
  case "$base" in
    popd) CD_COUNT=$((CD_COUNT + 1)); TGT_MOVED=1; TGT_BAD=1; TGT_SHOWN=popd ;;
    cd | pushd)
      CD_COUNT=$((CD_COUNT + 1)); [ "$SEG_NO" -ne 1 ] || CD_FIRST=1
      # 前に ! や env などがある・引数が 2 つ以上ある・.. を含む：cd の成否や先を言い切れない
      if [ "$k" -ne 0 ] || [ "$n" -gt 2 ]; then SEP_LOOSE=1; fi
      case "${w[k + 1]:-}" in *..*) SEP_LOOSE=1 ;; esac
      k=$((k + 1))
      while [ "$k" -lt "$n" ] && [[ "${w[k]}" =~ ^-[LPe@]+$ ]]; do k=$((k + 1)); done
      TGT_MOVED=1
      if [ "$k" -ge "$n" ]; then TGT_DIR="${HOME:-/}"; TGT_BAD=0; TGT_SEEN+=("$TGT_DIR"); return 0; fi
      if [ "${f[k]}" = 1 ] || [ "${w[k]}" = "-" ]; then TGT_BAD=1; TGT_SHOWN="${w[k]}"; return 0; fi
      case "${w[k]}" in /*) TGT_BAD=0 ;; esac
      # cd はリンクを解かずに .. をたどる（git -C は解いてからたどる）ので、文字の上で先に解いておく
      TGT_DIR="$(realpath -ms -- "$(resolve_dir "$TGT_DIR" "${w[k]}")")"; TGT_SHOWN="${w[k]}"
      TGT_SEEN+=("$TGT_DIR")
      ;;
    '{'*,*) deny "コマンドの名前が { } で書かれていて（$base）、何をするか確かめられない。そのまま書くこと" ;;
    git)
      d="$TGT_DIR"; u="$TGT_BAD"; moved="$TGT_MOVED"; shown="${TGT_SHOWN:-$d}"; sub=""
      local -a cs=() others=() # cs: -C のパス / others: ほかに行き先になりうるフォルダ
      if seg_exact; then exact=1; else exact=0; fi
      k=$((k + 1))
      while [ "$k" -lt "$n" ]; do
        case "${w[k]}" in
          -C)
            k=$((k + 1)); moved=1; shown="${w[k]:-}"; cs+=("$shown")
            if [ "${f[k]:-0}" = 1 ]; then u=1; else
              case "${w[k]:-}" in /*) u=0; exact=1 ;; esac
              d="$(resolve_dir "$d" "${w[k]:-}")"
            fi ;;
          -C?*)
            moved=1; shown="${w[k]#-C}"; cs+=("$shown")
            if [ "${f[k]}" = 1 ]; then u=1; else
              case "$shown" in /*) u=0; exact=1 ;; esac
              d="$(resolve_dir "$d" "$shown")"
            fi ;;
          -c | --git-dir | --work-tree | --namespace | --config-env | --super-prefix | --attr-source | --shallow-file) k=$((k + 1)); odd=1 ;;
          --no-pager | -P | -p | --paginate) ;;
          -*) odd=1 ;;
          *) sub="${w[k]%%[<>]*}"; break ;; # push>x のように、くっついたリダイレクトを除く
        esac
        k=$((k + 1))
      done
      if [ "$exact" = 0 ]; then
        for x in "${TGT_SEEN[@]}"; do
          for i in "${cs[@]}"; do x="$(resolve_dir "$x" "$i")"; done
          if [ "$x" != "$d" ] && [ -d "$x" ]; then others+=("$x"); fi
        done
      fi
      if [ "$moved" = 1 ] && [[ "$sub" =~ $TARGET_SUB_RE ]]; then
        guard_target "$d" "$u" "$sub" "$shown"
        for x in "${others[@]}"; do
          if git -C "$x" rev-parse --git-dir >/dev/null 2>&1; then guard_target "$x" 0 "$sub" "$x"; fi
        done
      fi
      case "$sub" in *['$`{']*) deny "git のサブコマンドが変数や { } で書かれていて（$sub）、何をするか確かめられない。そのまま書くこと" ;; esac
      if [ "$sub" != push ]; then
        x=0; for ((i = k + 1; i < n; i++)); do if [ "${br[i]}" = 1 ]; then x=1; fi; done
        if [ "$odd" = 1 ]; then LATE_ASK="git $sub（設定などの指定付き）"
        elif [ "$x" = 1 ] || ! git_keeps_branch "$sub" "${w[@]:k + 1}"; then LATE_DENY="git $sub"; fi
      fi
      if [ "$sub" = push ]; then
        # ここまでに流したものは、この push に響く
        MIX_DENY="${MIX_DENY:-$LATE_DENY}"; MIX_ASK="${MIX_ASK:-$LATE_ASK}"; LATE_DENY=""; LATE_ASK=""
        args=""
        for ((k = k + 1; k < n; k++)); do
          [ "${f[k]}" != 1 ] || odd=1
          args+="${w[k]}"$'\x1f'
        done
        PU_DIR+=("$d"); PU_BAD+=("$u"); PU_EXACT+=("$exact"); PU_ODD+=("$odd"); PU_ARGS+=("$args")
        PU_OTHERS+=("$(printf '%s\n' "${others[@]}")")
      elif [ "$sub" = commit ]; then
        args=""
        for ((k = k + 1; k < n; k++)); do args+="${w[k]}"$'\x1f'; done
        CM_DIR+=("$d"); CM_ARGS+=("$args"); CM_ODD+=("$odd"); CM_EXACT+=("$exact")
      fi
      ;;
    gh)
      x="${w[k + 1]:-}"; [ "$x" != pr ] || x="${w[k + 2]:-}"
      case "$x" in *['$`{']*) deny "gh のサブコマンドが変数や { } で書かれていて（$x）、何をするか確かめられない。そのまま書くこと" ;; esac
      if [ "${w[k + 1]:-}" = pr ]; then
        if seg_exact && [ "$TGT_BAD" = 0 ]; then exact=1; else exact=0; fi
        GH_SUB+=("${w[k + 2]:-}"); GH_DIR+=("$TGT_DIR"); GH_EXACT+=("$exact")
      fi
      ;;
  esac
}

# 引用符で囲んだ空白入りのパス（git -C "/a b" commit）は正規化した cmd では読めないので、
# git を含むコマンドはすべて単語に分けて調べる
if grep -Eq '(^|[^[:alnum:]_.-])(git|gh)([^[:alnum:]_.-]|$)' <<<"$flat"; then
  tokenize "$raw_cmd"
  SEG_W=(); SEG_F=(); SEG_R=(); SEG_B=(); TGT_SHOWN=""
  for idx in "${!TOKS[@]}"; do
    if [ "${TBAD[idx]}" = S ]; then
      [ "${#SEG_W[@]}" -eq 0 ] || check_segment
      SEG_W=(); SEG_F=(); SEG_R=(); SEG_B=()
      # && だけは「前が成功したら」。ほかの区切り（; | & || 改行 かっこ）は、cd が失敗しても・別のシェルでも、後ろが動く
      if ! { [ "${TOKS[idx]}" = '&' ] \
        && { { [ "${TOKS[idx + 1]:-}" = '&' ] && [ "${TSTART[idx + 1]:-}" = "${TEND[idx]}" ]; } \
          || { [ "$idx" -gt 0 ] && [ "${TOKS[idx - 1]}" = '&' ] && [ "${TBAD[idx - 1]}" = S ] && [ "${TEND[idx - 1]}" = "${TSTART[idx]}" ]; }; }; }; then
        SEP_LOOSE=1
        case "${TOKS[idx]}" in ';' | $'\n') ;; *) MIX_CONC=1 ;; esac
      fi
    else
      SEG_W+=("${TOKS[idx]}"); SEG_F+=("${TBAD[idx]}")
      SEG_R+=("${T_R[TSTART[idx]]:-0}")
      # 展開で単語が増えるブレース（{a,b} と {1..3}）か。HEAD@{1} などは含めない
      if [ "${T_B[TSTART[idx]]:-0}" = 1 ] && [[ "${TOKS[idx]}" =~ \{.*(,|\.\.) ]]; then SEG_B+=(1); else SEG_B+=(0); fi
    fi
  done
  [ "${#SEG_W[@]}" -eq 0 ] || check_segment
  if [ "$MIX_CONC" = 1 ] || [ "${#PU_DIR[@]}" -eq 0 ]; then MIX_DENY="${MIX_DENY:-$LATE_DENY}"; MIX_ASK="${MIX_ASK:-$LATE_ASK}"; fi
  if [ "$T_LIVE" = 1 ] && [ "$SEG_NO" -gt 1 ]; then MIX_ASK='変数・$(…)・ヒアドキュメント・コメント'; fi
fi

# ---- AI に渡さないデータ ----
# Claude に読ませてはいけないデータに触れる操作を止める。何を止めるかは、git に入れない一覧
# ~/.claude/private/ の paths.txt（場所）・tools.txt（道具とページ）・guards.txt（保護ファイル）で決める。
# 一覧がなければ何もしない。書き方の見本は、このリポジトリの private-example/ にある。
# 止めるもの：
#   1. 対象の場所を指すコマンド（相対パス・cd の先・ワイルドカード・シンボリックリンクも解いて確かめる）
#   2. 対象を含む親フォルダを、まるごと読む・写すコマンド（grep -r、tar、cp -r など）
#   3. サンドボックスを外して（dangerouslyDisableSandbox）、対象の近くで動かすコマンド（git・gh・orca を除く）
#   4. 対象のデータを開く道具とページ（tools.txt）の実行。nohup・systemd-run などで切り離す形も
#      （中身を読む・編集する・git で扱うのは止めない）
#   5. 保護ファイル（guards.txt）の書き換えと、保護のない古い版の取り出し
#   6. ファイル用のツール（Read・Edit・Write・Grep・Glob など）と MCP のツールで、対象を指すもの
# スクリプトが自分で開くファイルは、ここからは見えない。そこはサンドボックスの denyRead が守る。
PRIV_MSG='AI に渡さないデータ（~/.claude/private）の守り。このデータはユーザーが自分のターミナルで扱う。別の方法で読もうとせず、必要ならユーザーに頼むこと'

priv_list() { # 一覧ファイルから、コメント・空行・前後の空白を除いて出す
  [ -f "$1" ] || return 0
  sed -E -e '/^[[:space:]]*#/d' -e 's/^[[:space:]]+//' -e 's/[[:space:]]+$//' -e '/^$/d' "$1"
}
PRIV_PATHS=()  # 場所（親フォルダをまるごと読むコマンドも止める）
PRIV_DIRECT=() # 場所（direct: 付き。そこを直接指すコマンドだけ止める）
PRIV_NAMES=()  # フォルダの名前
PRIV_PATS=()   # ファイルの名前のパターン（* を含む）
PRIV_RES=()    # 同じものの正規表現
PRIV_TOOLS=(); PRIV_GUARDS=(); PRIV_RAW=()
while IFS= read -r line; do
  direct=0
  case "$line" in direct:*) direct=1; line="${line#direct:}" ;; esac
  case "$line" in
    '~/'* | /*)
      p="${line/#\~\//$HOME/}"; p="${p%/}"
      if [ "$direct" = 1 ]; then PRIV_DIRECT+=("$p"); else PRIV_PATHS+=("$p"); fi
      PRIV_RAW+=("$p")
      case "$p" in "$HOME"/*) PRIV_RAW+=("~/${p#"$HOME"/}" "\$HOME/${p#"$HOME"/}" "\${HOME}/${p#"$HOME"/}") ;; esac
      r="$(realpath -m -- "$p" 2>/dev/null || true)"
      if [ -n "$r" ] && [ "$r" != "$p" ]; then
        if [ "$direct" = 1 ]; then PRIV_DIRECT+=("$r"); else PRIV_PATHS+=("$r"); fi
        PRIV_RAW+=("$r")
      fi ;;
    *'*'*)
      PRIV_PATS+=("$line")
      p="${line//./\\.}"; PRIV_RES+=("${p//\*/[^/[:space:]\"\']*}") ;;
    *) PRIV_NAMES+=("${line%/}") ;;
  esac
done < <(priv_list "$HOME/.claude/private/paths.txt")
while IFS= read -r line; do PRIV_TOOLS+=("$line"); done < <(priv_list "$HOME/.claude/private/tools.txt")
while IFS= read -r line; do PRIV_GUARDS+=("$(realpath -m -- "${line/#\~\//$HOME/}")"); done < <(priv_list "$HOME/.claude/private/guards.txt")

# 絶対パス（ワイルドカード入りでもよい）と対象の場所の関係を REL に入れる
#   under: 対象そのものか、その中 / above: 対象を含む親 / near: 対象と同じフォルダの中 / none: 関係なし
priv_rel() {
  local q i m n; local -a a b
  REL=none
  IFS=/ read -ra a <<<"${1#/}"
  for q in "${PRIV_DIRECT[@]}"; do
    IFS=/ read -ra b <<<"${q#/}"
    i=0
    while [ "$i" -lt "${#a[@]}" ] && [ "$i" -lt "${#b[@]}" ]; do
      # shellcheck disable=SC2053
      [[ "${b[i]}" == ${a[i]} ]] || break
      i=$((i + 1))
    done
    if [ "$i" -eq "${#b[@]}" ]; then REL=under; return 0; fi
  done
  for q in "${PRIV_PATHS[@]}"; do
    IFS=/ read -ra b <<<"${q#/}"
    i=0; m=1; n=${#b[@]}
    while [ "$i" -lt "${#a[@]}" ] && [ "$i" -lt "$n" ]; do
      if [ "${a[i]}" = '**' ]; then REL=under; return 0; fi
      # shellcheck disable=SC2053 # 右側はワイルドカードとして比べる
      if ! [[ "${b[i]}" == ${a[i]} ]]; then m=0; break; fi
      i=$((i + 1))
    done
    if [ "$m" = 1 ] && [ "${#a[@]}" -ge "$n" ]; then REL=under; return 0; fi
    if [ "$m" = 1 ]; then REL=above
    elif [ "$i" -eq $((n - 1)) ] && [ "$REL" = none ] && [ "${q%/*}" != "$HOME" ] && [ -n "${q%/*}" ]; then REL=near; fi
  done
}

priv_deny() { deny "$1 は止めた。$PRIV_MSG"; }

# 作業フォルダ・cd の先・git -C の先を覚える。どれを基準にした相対パスかは決めつけず、全部で確かめる
PRIV_DIRS=(); PRIV_DIR_REL=none
priv_add_dir() {
  local d
  d="$(realpath -m -- "$1" 2>/dev/null || true)"
  [ -n "$d" ] || return 0
  PRIV_DIRS+=("$d")
  priv_rel "$d"
  case "$REL" in
    under) priv_deny '対象の場所の中でのコマンド' ;;
    above | near) if [ "$d" != "$HOME" ] && [ "$d" != / ]; then PRIV_DIR_REL=near; fi ;;
  esac
}

# コマンドの単語を、パスとして PRIV_DIRS のそれぞれから解き、PATH_REL に一番近い関係を入れる。対象の中なら止める
priv_word_rel() {
  local w="$1" piece d r need=0; local -a pieces=() full=()
  PATH_REL=none
  case "$w" in *$'\n'*) return 0 ;; esac
  [ "${#w}" -le 1000 ] || return 0
  IFS='=<>@,:' read -ra pieces <<<"$w"
  pieces+=("$w")
  for piece in "${pieces[@]}"; do
    case "$piece" in
      '') continue ;;
      '~') piece="$HOME" ;;
      '~/'*) piece="$HOME/${piece#\~/}" ;;
      '$HOME'*) piece="$HOME${piece#\$HOME}" ;;
      '${HOME}'*) piece="$HOME${piece#\$\{HOME\}}" ;;
    esac
    case "$piece" in
      /*) full+=("$piece") ;;
      *) for d in "${PRIV_DIRS[@]}"; do full+=("$d/$piece"); done ;;
    esac
  done
  [ "${#full[@]}" -gt 0 ] || return 0
  # realpath を呼ぶのは、リンクや .. やワイルドカードを解く必要があるときだけ（長いコマンドで遅くならないように）
  for d in "${full[@]}"; do
    case "$d" in
      *./* | *. | *//* | *['*?[']*) need=1 ;;
      *) # まだないファイルでも、上のフォルダが（リンクの先に）あれば解く。基準のフォルダは解いた後なので除く
        if [ -e "$d" ] || [ -L "$d" ]; then need=1
        else case " ${PRIV_DIRS[*]} " in *" ${d%/*} "*) ;; *) if [ -d "${d%/*}" ] && [ -n "${d%/*}" ]; then need=1; fi ;; esac; fi ;;
    esac
  done
  if [ "$need" = 1 ]; then mapfile -t full < <(realpath -m -- "${full[@]}" 2>/dev/null || true); fi
  for r in "${full[@]}"; do
    for d in "${PRIV_GUARDS[@]}"; do
      # shellcheck disable=SC2053
      if [[ "$d" == $r ]]; then GUARD_HIT=1; elif [[ "$d" == "$r"/* ]] && [ "$r" != / ]; then GUARD_DIR_HIT=1; fi
    done
    # ワイルドカードは実際に広げて、対象の名前のファイルに当たらないかを見る（** と、2 つより多い * は広げない）
    case "$r" in
      *'**'* | *[*?[]*/*[*?[]*/*[*?[]*) ;;
      *[*?[]*) if [ "${#PRIV_PATS[@]}" -gt 0 ]; then while IFS= read -r d; do priv_check_name "$d"; done < <(compgen -G "$r" || true); fi ;;
    esac
    priv_rel "$r"
    case "$REL" in
      under) priv_deny "対象の場所を指すコマンド（$w）" ;;
      above) PATH_REL=above ;;
      near) if [ "$PATH_REL" = none ]; then PATH_REL=near; fi ;;
    esac
  done
}

priv_check_name() { # ファイルの名前が、一覧のパターンに当たるなら止める
  local n
  for n in "${PRIV_PATS[@]}"; do
    # shellcheck disable=SC2053
    if [[ "${1##*/}" == $n ]]; then priv_deny "対象の名前（$n）のファイルを含むコマンド"; fi
  done
}

# 保護ファイルと、保護のない古い版を守る（git の単語は w に入っている）
priv_git_guard() { # priv_git_guard <git の引数...>
  local g top common rel d dc x sub="" rev hit=0
  while [ $# -gt 0 ]; do
    case "$1" in
      -C | -c | --git-dir | --work-tree | --namespace) shift; [ $# -gt 0 ] && shift || true ;;
      -*) shift ;;
      *) sub="$1"; shift; break ;;
    esac
  done
  case "$sub" in checkout | switch | restore | show | archive | worktree | cat-file | read-tree | reset | revert | bisect) ;; *) return 0 ;; esac
  for g in "${PRIV_GUARDS[@]}"; do
    top="$(git -C "${g%/*}" rev-parse --show-toplevel 2>/dev/null)" || continue
    common="$(git -C "$top" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || continue
    rel="${g#"$top"/}"
    for d in "${PRIV_DIRS[@]}"; do
      dc="$(git -C "$d" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
      if [ "$dc" = "$common" ]; then hit=1; fi
    done
    [ "$hit" = 1 ] || continue
    for x in "$@"; do
      rev="${x#--source=}"; rev="${rev%%:*}"
      case "$rev" in '' | -*) continue ;; esac
      if [ "$sub" = show ] || [ "$sub" = cat-file ]; then case "$x" in *:*) ;; *) continue ;; esac; fi
      git -C "$top" rev-parse -q --verify "$rev^{commit}" >/dev/null 2>&1 || continue
      if [ "$sub" = revert ]; then
        if git -C "$top" diff-tree --no-commit-id --name-only -r -z "$rev" 2>/dev/null | tr '\0' '\n' | grep -xF -- "$rel" >/dev/null; then
          priv_deny "保護（$rel）を変えたコミットの取り消し"
        fi
      elif ! git -C "$top" cat-file -e "$rev:$rel" 2>/dev/null; then
        priv_deny "保護（$rel）が入る前の版（$rev）の取り出し（git $sub）"
      fi
    done
  done
}

PRIV_DETACH_RE='^(nohup|setsid|systemd-run|at|batch|crontab|tmux|screen|disown|daemonize|start-stop-daemon|dtach|abduco)$'
PRIV_GUARD_VIEW_RE='^(cat|head|tail|less|more|bat|grep|egrep|fgrep|ugrep|rg|ag|sed|awk|git|ls|wc|diff|cmp|stat|file|nl|echo|printf|gh|orca|orca-ide|node|prettier|eslint|cd|pushd|find)$'
PRIV_VIEW_RE='^(cat|head|tail|less|more|bat|sed|awk|grep|egrep|fgrep|ugrep|rg|ag|git|ls|wc|diff|cmp|cp|mv|echo|printf|stat|file|chmod|touch|jq|test|\[|sort|uniq|nl|tee|rm|cd|pushd|prettier|eslint|gh|orca|orca-ide)$'
PRIV_SH_RE='^((ba|z|da|fi|k)?sh|eval)$'

priv_segment() { # priv_segment <深さ> <単語...>
  local depth="$1"; shift
  local -a w=() o=("$@") rels=()
  local x n t k=0 i base esc excl=0 skip=0 sh=0 rec=0 implied=0 last seen=0 opts="" line_all viewer=0 GUARD_HIT=0 GUARD_DIR_HIT=0 g prev
  # 前に付く VAR=x・command・env などは読み飛ばす（中のパスは確かめる）
  while [ "$k" -lt "${#o[@]}" ]; do
    case "${o[k]}" in
      command | builtin | env | exec | nice | nohup | time | '{' | '}' | '!' | then | do | else | if | while | until) k=$((k + 1)) ;;
      *) if [[ "${o[k]}" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then priv_check_text "${o[k]}"; priv_word_rel "${o[k]}"; k=$((k + 1)); else break; fi ;;
    esac
  done
  [ "$k" -lt "${#o[@]}" ] || return 0
  base="${o[k]##*/}"
  # 対象を除く指定（--exclude-dir=private-data、-g '!private-data/**' など）は、触れない印なので判定から外す
  for x in "${o[@]:k}"; do
    if [ "$skip" = 1 ]; then
      skip=0
      case "$x" in '!'*) excl=1; continue ;; *) w+=("-g") ;; esac
    fi
    case "$x" in
      -g | --glob) skip=1 ;;
      --exclude=* | --exclude-dir=* | --glob='!'* | -g'!'* | ':!'* | ':(exclude)'*)
        for n in "${PRIV_NAMES[@]}"; do case "$x" in *"$n"*) excl=1 ;; esac; done
        for n in "${PRIV_PATHS[@]}"; do case "$x" in *"${n##*/}"*) excl=1 ;; esac; done ;;
      *) w+=("$x") ;;
    esac
  done
  [ "${#w[@]}" -gt 0 ] || return 0

  for x in "${w[@]}"; do
    priv_check_text "$x"
    if [[ "${x##*/}" =~ $PRIV_SH_RE ]]; then sh=1; fi
  done
  # cd・git -C・tar -C の先を、以後の基準に足す
  i=1
  while [ "$i" -lt "${#w[@]}" ]; do
    case "$base:${w[i]}" in
      cd:-* | pushd:-*) ;;
      cd:* | pushd:*) priv_dir_from "${w[i]}"; break ;;
      git:-C | tar:-C | tar:--directory | make:-C | npm:--prefix) i=$((i + 1)); priv_dir_from "${w[i]:-}" ;;
      git:-C?* | tar:-C?*) priv_dir_from "${w[i]#-C}" ;;
    esac
    i=$((i + 1))
  done

  # 道具の実行（見る・編集する・git などのコマンドの引数に出てくるだけなら止めない）
  line_all=" ${w[*]} "
  if [[ "$base" =~ $PRIV_VIEW_RE ]]; then viewer=1; fi
  # orca は、ほかの端末で動かす・ブラウザで開くことができるので、連絡などの命令だけを「見るだけ」とみなす
  case "$base" in orca | orca-ide) [[ "${w[1]:-}" =~ ^(orchestration|worktree|reference|search|status)$ ]] || viewer=0 ;; esac
  # 切り離して動かすコマンドがあれば、道具の名前がどこに出てきても止める（echo "node …" | at now など）
  if [ "$PRIV_DETACH" = 1 ]; then viewer=0; fi
  if [ "$viewer" = 0 ] && ! { [ "$base" = find ] && ! [[ "$line_all" =~ [[:space:]]-(exec|execdir|ok|okdir)[[:space:]] ]]; } \
     && ! [[ "$line_all" =~ ^" "node" "(--check|-c)" " ]]; then
    for t in "${PRIV_TOOLS[@]}"; do
      case "$line_all" in *"$t"*) ;; *) continue ;; esac
      esc="${t//./\\.}"
      if grep -Eq -- "(^|[]/[:space:]\"'\`(=[])${esc}([^[:alnum:]_.-]|\$)" <<<"$line_all"; then
        priv_deny "対象のデータを開く道具・ページ（$t）を動かす・開くコマンド"
      fi
    done
  fi

  # 引用符の中に別のコマンドを書く形（bash -c "..." / eval "..."）は、中も同じように調べる
  if [ "$sh" = 1 ] && [ "$depth" -lt 3 ]; then
    for x in "${w[@]:1}"; do case "$x" in *[[:space:]]*) priv_scan "$x" $((depth + 1)) ;; esac; done
  fi

  for x in "${w[@]}"; do priv_word_rel "$x"; rels+=("$PATH_REL"); done

  # 保護ファイル：見るだけのコマンドのほかは止める
  for g in "${PRIV_GUARDS[@]}"; do
    case "$line_all" in *"${g##*/}"*) if ! [[ "$base" =~ $PRIV_GUARD_VIEW_RE ]]; then priv_deny "保護ファイル（${g##*/}）を書き換えうるコマンド"; fi ;; esac
  done
  if [ "$GUARD_HIT" = 1 ]; then
    prev=""
    for x in "${w[@]}"; do
      case "$prev" in *'>' | *'>|') case "$x" in *"/"* | *.*) priv_deny '保護ファイルへの書き込み' ;; esac ;; esac
      case "$x" in *'>'?*) priv_deny '保護ファイルへの書き込み' ;; esac
      prev="$x"
    done
    if ! [[ "$base" =~ $PRIV_GUARD_VIEW_RE ]] \
      || { [[ "$base" =~ ^(sed|awk)$ ]] && [[ "$line_all" =~ " "(-[a-zA-Z]*i|--in-place) ]]; } \
      || { [ "$base" = git ] && [[ "$line_all" =~ " "(checkout|restore|rm|mv|update-index)" " ]]; }; then
      priv_deny '保護ファイルを書き換えうるコマンド'
    fi
  fi
  if [ "$GUARD_DIR_HIT" = 1 ] && [ "$base" = mv ]; then
    i=1; while [ "$i" -lt $((${#w[@]} - 1)) ]; do
      GUARD_DIR_HIT=0; priv_word_rel "${w[i]}"
      if [ "$GUARD_DIR_HIT" = 1 ]; then priv_deny '保護ファイルが入ったフォルダの移動'; fi
      i=$((i + 1))
    done
  fi
  if [ "$base" = git ] && [ "${#PRIV_GUARDS[@]}" -gt 0 ]; then priv_git_guard "${w[@]:1}"; fi

  # Claude と切り離して動かすコマンドは、対象の近くでは止める
  for x in "${o[@]}"; do
    if [[ "${x##*/}" =~ $PRIV_DETACH_RE ]] && { [ "$x" = "${o[0]}" ] || [ "$k" -gt 0 ]; }; then
      if [ "$PRIV_DIR_REL" = near ] || [[ " ${rels[*]} " =~ " "(near|above)" " ]]; then priv_deny "対象の近くで、切り離して動かすコマンド（${x##*/}）"; fi
    fi
    break
  done

  # サンドボックスを外す実行は、対象の近く（同じフォルダ・その親）では git・gh・orca だけにする
  if [ "$PRIV_UNSANDBOXED" = true ] && ! [[ "$base" =~ ^(git|gh|orca|orca-ide|cd|echo|printf)$ ]]; then
    if [ "$PRIV_DIR_REL" = near ]; then priv_deny '対象の近くで、サンドボックスを外して動かすコマンド'; fi
    for x in "${rels[@]}"; do
      if [ "$x" != none ]; then priv_deny '対象の近くを指して、サンドボックスを外して動かすコマンド'; fi
    done
  fi

  # 親フォルダをまるごと読む・写すコマンド
  [ "$excl" = 0 ] || return 0
  last=${#w[@]}
  for x in "${w[@]:1}"; do case "$x" in --*) opts+=" $x " ;; -*) opts+=" ${x} " ;; esac; done
  case "$base:${w[1]:-}" in git:clone) base=git-clone ;; esac
  case "$base" in
    grep | egrep | fgrep | ugrep) if [[ "$opts" =~ " "-[a-zA-Z]*[rR] || "$opts" == *-recursive* ]]; then rec=1; implied=1; fi ;;
    rg | ag | ack) rec=1; implied=1 ;;
    find) if [[ "$opts" =~ " "-(exec|execdir|ok|okdir|print0|fprint)" " ]] || [[ "$PRIV_CMD" == *xargs* ]]; then rec=1; implied=1; fi ;;
    fd) if [[ "$opts" =~ " "(-x|-X|--exec|--exec-batch)" " ]]; then rec=1; implied=1; fi ;;
    tar) if [[ "${w[1]:-}" =~ ^-?[a-zA-Z]*[cru] || "$opts" == *--create* ]]; then rec=1; fi ;;
    zip | 7z | 7za | docker | podman) rec=1 ;;
    diff) if [[ "$opts" =~ " "-[a-zA-Z]*r || "$opts" == *--recursive* ]]; then rec=1; fi ;;
    git-clone) rec=1 ;;
    mv | ln | rsync) rec=1; last=$((last - 1)) ;;
    cp | scp) if [[ "$opts" =~ " "-[a-zA-Z]*[rRa] || "$opts" == *--recursive* || "$opts" == *--archive* ]]; then rec=1; last=$((last - 1)); fi ;;
    python | python3) if [[ "$line_all" == *http.server* ]]; then rec=1; implied=1; fi ;;
    git) if [[ "$line_all" =~ " "add" ".*(-f|--force|-[a-zA-Z]*f)" " || "$line_all" == *--no-index* || "$line_all" == *--no-exclude-standard* ]]; then rec=1; implied=1; fi ;;
  esac
  [ "$rec" = 1 ] || return 0
  i=1
  while [ "$i" -lt "$last" ]; do
    case "${w[i]}" in -*) i=$((i + 1)); continue ;; esac
    if [ "${rels[i]}" = above ]; then priv_deny "対象を含むフォルダ（${w[i]}）をまるごと読む・写すコマンド（除くなら --exclude-dir などで外す）"; fi
    for x in "${PRIV_DIRS[@]}"; do
      case "${w[i]}" in /*) n="${w[i]}" ;; '~'*) n="${w[i]/#\~/$HOME}" ;; '$HOME'*) n="$HOME${w[i]#\$HOME}" ;; *) n="$x/${w[i]}" ;; esac
      priv_find_in "$n"
    done
    for x in "${PRIV_DIRS[@]}" /; do if [ -e "$x/${w[i]}" ] || [ -e "${w[i]/#\~/$HOME}" ]; then seen=1; fi; done
    i=$((i + 1))
  done
  # 場所を書かないときは、いまいるフォルダが対象になる
  if [ "$implied" = 1 ] && [ "$seen" = 0 ]; then
    for x in "${PRIV_DIRS[@]}"; do
      priv_rel "$x"
      if [ "$REL" = above ]; then priv_deny "対象を含むフォルダ（$x）をまるごと読むコマンド（除くなら --exclude-dir や -g '!…' で外す）"; fi
      priv_find_in "$x"
    done
  fi
}

PRIV_FOUND=" "
priv_find_in() { # まるごと読むフォルダの中に、一覧の名前のものがあれば止める（1 秒・深さ 5 まで探す）
  local n f; local -a e=()
  [ -d "$1" ] || return 0
  case "$PRIV_FOUND" in *" $1 "*) return 0 ;; esac
  PRIV_FOUND+="$1 "
  for n in "${PRIV_PATS[@]}"; do e+=(-o -name "$n"); done
  for n in "${PRIV_NAMES[@]}"; do e+=(-o -type d -name "$n"); done
  [ "${#e[@]}" -gt 0 ] || return 0
  f="$(timeout 1 find "$1" -maxdepth 5 \( -name node_modules -o -name .git \) -prune -o \( "${e[@]:1}" \) -print -quit 2>/dev/null || true)"
  if [ -n "$f" ]; then priv_deny "対象の名前（${f##*/}）を含むフォルダをまるごと読む・写すコマンド（除くなら --exclude-dir などで外す）"; fi
}

priv_dir_from() { # cd などの先を、覚えているフォルダのそれぞれから解いて足す
  local p="$1" d; local -a base=("${PRIV_DIRS[@]}")
  case "$p" in
    '' | -) return 0 ;;
    '~') p="$HOME" ;;
    '~/'*) p="$HOME/${p#\~/}" ;;
    '$HOME'*) p="$HOME${p#\$HOME}" ;;
  esac
  case "$p" in
    /*) priv_add_dir "$p" ;;
    *) for d in "${base[@]}"; do priv_add_dir "$d/$p"; done ;;
  esac
}

priv_check_text() { # 書かれた文字のまま、対象の名前・パスを探す（python -c "open('private-data/…')" のような中も見る）
  local n
  for n in "${PRIV_RAW[@]}"; do
    case "$1" in *"$n" | *"$n"[!A-Za-z0-9_.-]*) priv_deny "対象の場所（$n）を含むコマンド" ;; esac
  done
  for n in "${PRIV_NAMES[@]}"; do
    case "$1" in
      "$n" | *"/$n" | *"/$n"[\ \"\'\`]* | *"$n/"* | *[\"\'\`]"$n"[\"\'\`]* | *[{,]"$n"[,}]*) priv_deny "対象のフォルダの名前（$n/）を含むコマンド（文章の中に書いただけなら、文章をファイルに書いて渡す）" ;;
    esac
  done
  for n in "${PRIV_RES[@]}"; do
    if [[ "$1" =~ $n ]]; then priv_deny "対象の名前のファイル（${BASH_REMATCH[0]}）を含むコマンド"; fi
  done
}

# %E6%9C%AC のように書かれた URL を、元の文字に戻す
priv_decode() {
  if [[ "$1" =~ %[0-9A-Fa-f]{2} ]]; then printf '%b' "$(printf '%s' "$1" | sed -E -e 's/\\/\\\\/g' -e 's/%([0-9A-Fa-f]{2})/\\x\1/g')"; else printf '%s' "$1"; fi
}

priv_scan() { # priv_scan <コマンド> <深さ>
  local idx; local -a t b seg=()
  tokenize "$1"
  t=("${TOKS[@]}"); b=("${TBAD[@]}")
  for idx in "${!t[@]}"; do
    if [ "${b[idx]}" = S ]; then
      if [ "${#seg[@]}" -gt 0 ]; then priv_segment "$2" "${seg[@]}"; fi
      seg=()
    else
      seg+=("${t[idx]}")
    fi
  done
  if [ "${#seg[@]}" -gt 0 ]; then priv_segment "$2" "${seg[@]}"; fi
}

priv_tool() { # priv_tool <ツールの名前> ： Bash のほかのツールの入力を調べる
  local tool="$1" p g t line GUARD_HIT=0 GUARD_DIR_HIT=0 PATH_REL=none
  case "$tool" in
    Read | Edit | MultiEdit | Write | NotebookEdit | Grep | Glob)
      # 書き込む文章の中身は見ない（場所の名前が出てくるだけの文書やコードは直せるようにする）
      p="$(jq -r '.tool_input | .file_path // .notebook_path // .path // ""' <<<"$input")"
      priv_add_dir "$cwd"
      if [ -n "$p" ]; then
        priv_check_text "$p"
        priv_word_rel "$p"
        priv_check_name "$(realpath -m -- "$p" 2>/dev/null || true)"
      fi
      case "$tool" in Edit | MultiEdit | Write | NotebookEdit)
        if [ "$GUARD_HIT" = 1 ]; then priv_deny '保護ファイルの書き換え'; fi
        return 0 ;;
      esac
      [ "$tool" != Read ] || return 0
      g="$(jq -r 'if .tool_name == "Glob" then .tool_input.pattern // "" else .tool_input.glob // "" end' <<<"$input")"
      case "$g" in
        '!'*) return 0 ;; # 除く指定
        ?*) priv_check_text "$g" ;;
      esac
      if [ "$tool" = Grep ]; then
        priv_word_rel "${p:-$cwd}"
        if [ "$PATH_REL" = above ]; then priv_deny '対象を含むフォルダをまるごと探す Grep（path で範囲を絞るか、glob に ! で除く指定を書く）'; fi
        priv_find_in "${p:-$cwd}"
      fi ;;
    *)
      # MCP など：渡す値の文字の中に、対象の場所・名前・ページが出てくれば止める
      while IFS= read -r line; do
        line="$(priv_decode "$line")"
        priv_check_text "$line"
        for t in "${PRIV_TOOLS[@]}"; do case "$t:$line" in *.html:*"$t"*) priv_deny "対象のデータを開くページ（$t）を開く操作" ;; esac; done
      done < <(jq -r '.tool_input // {} | .. | strings' <<<"$input") ;;
  esac
}

if [ "${#PRIV_PATHS[@]}" -gt 0 ] || [ "${#PRIV_NAMES[@]}" -gt 0 ] || [ "${#PRIV_TOOLS[@]}" -gt 0 ] \
  || [ "${#PRIV_DIRECT[@]}" -gt 0 ] || [ "${#PRIV_PATS[@]}" -gt 0 ] || [ "${#PRIV_GUARDS[@]}" -gt 0 ]; then
  PRIV_UNSANDBOXED="$(jq -r '.tool_input.dangerouslyDisableSandbox // false' <<<"$input")"
  PRIV_CMD="$(priv_decode "$raw_cmd")"
  PRIV_DETACH=0
  if grep -Eq '(^|[;&|(`[:space:]/"'"'"'])(nohup|setsid|systemd-run|crontab|tmux|screen|disown|daemonize|start-stop-daemon|dtach|abduco)([[:space:]"'"'"';)]|$)|(^|[;&|(`])[[:space:]]*(at|batch)([[:space:]]|$)' <<<"$raw_cmd"; then PRIV_DETACH=1; fi
  if [ -n "$raw_cmd" ]; then
    priv_add_dir "$cwd"
    priv_scan "$PRIV_CMD" 0
  else
    priv_tool "$(jq -r '.tool_name // ""' <<<"$input")"
  fi
fi

# ---- GitHub 側の保護の確認: push / PR 作成の前に、main / develop の保護が有効かを確かめる ----
PROTECT_HOWTO='ユーザーに次を頼むこと：GitHub の Settings → Rules → Rulesets で、main と develop に「Restrict deletions」「Require a pull request before merging」「Block force pushes」をかけ、Enforcement を Active、Bypass list を空にする（.github/rulesets/protect-main-develop.json を「Import a ruleset」で読み込める）'
checker="$(dirname "${BASH_SOURCE[0]}")/check-remote-protection.sh"

JD="$cwd"    # push・PR の行き先のフォルダ（git -C / cd の先）
ASK_LATER="" # 確認を出す理由。止めるべきものが後ろにないかを全部見てから出す
ask_later() { [ -n "$ASK_LATER" ] || ASK_LATER="$1"; }
protect_check() { # protect_check <push|pr> [リモート名 | URL | owner/repo] [auto]
  local out rc
  [ -f "$checker" ] || deny "GitHub 側の保護を確認できないため止めた（$checker がない）。ユーザーに状況を伝え、どうするか聞くこと"
  out="$(bash "$checker" "$JD" "$1" "${2:-}")"
  rc=$?
  case $rc in
    0) ;;
    1) deny "GitHub 側の保護が足りないため止めた：$out。$PROTECT_HOWTO" ;;
    # 自動化の対象（auto）は、Private で GitHub 側の保護がないことを承知で一覧に入れているので、確認を出さない
    3) [ "${3:-}" = auto ] || ask_later "$out。GitHub 側では止まらないので、push 先・PR の向き先が main / develop でないことを確かめてから許可すること" ;;
    *) deny "GitHub 側の保護を確認できないため止めた：${out:-原因不明}。ユーザーに状況を伝え、どうするか聞くこと" ;;
  esac
}

# ---- 自動化の対象リポジトリ ----
# automation-repos.txt（このフックと同じフォルダ。1 行に owner/repo か owner/*。# から後と空行は無視。大文字・小文字は区別しない）
# に書いたリポジトリだけが対象。一覧の編集は権限ルール（ask の Edit(~/.claude/hooks/**)）で確認が出るので、
# Claude が勝手に対象を増やせない。
AUTOMATION_LIST="$(dirname "${BASH_SOURCE[0]}")/automation-repos.txt"
REVIEW_GATE_JQ="$(dirname "${BASH_SOURCE[0]}")/review-gate.jq"
WORK_BRANCH_RE='^(feature|fix|docs|chore|refactor|test|ci|batch)/[A-Za-z0-9._/-]+$'
MERGE_MSG='Claude が PR をマージできるのは、自動化の対象のリポジトリで、マージの関門（テスト・複数の AI レビュー・CI）をすべて通ったときだけ（docs/merge-gate.md）。通らないものはユーザーがマージする'
# マージにユーザーの確認が要るファイル：CI・安全設定と、品質チェックの設定（どれも CI を甘くできる）
# リポジトリごとの追加は、.github/merge-gate.json の protect に書く。Cargo.toml は、依存を足す変更と見分けられないので入れない
# フォルダの名前は、リンクやサブモジュールに置き換えたもの（後ろに / が付かない）も拾う
REVIEW_PATHS_RE='^(\.github|\.githooks)(/|$)|(^|/)(\.claude|\.husky|\.yarn|\.?mise|\.?mise-tasks|_?pytest|sitecustomize|usercustomize)(/|$)|(^|/)(CLAUDE\.md|AGENTS\.md|\.mcp\.json|\.npmrc|[Mm]akefile|\.?[Jj]ustfile|[Tt]askfile(\.dist)?\.ya?ml|(vite|vitest|jest|playwright|cypress)([._-][^/]+)?\.config\.[^/]+|jest[._-][^/]+\.json|\.eslintrc[^/]*|biome\.jsonc?|pytest\.ini|tox\.(ini|toml)|\.?shellcheckrc|eslint\.config\.[^/]+|tsconfig[^/]*\.json|\.prettierrc[^/]*|\.gitleaks\.toml|\.gitleaksignore|\.gitattributes|GNUmakefile|\.pre-commit-config\.yaml|(conftest|setup|_?pytest|sitecustomize|usercustomize)(\.[^/]+)?\.(py|pyc|pyw|so|pyd)|\.pytest\.ini|\.?pytest\.toml|setup\.cfg|pyproject\.toml|noxfile\.py|\.coveragerc|\.?ruff\.toml|\.?mypy\.ini|\.flake8|\.?pylintrc(\.toml)?|pyrightconfig\.json|vitest\.(workspace|setup)\.[^/]+|jest\.setup\.[^/]+|\.mocharc\.[^/]+|karma\.conf\.[^/]+|babel\.config\.[^/]+|\.babelrc[^/]*|\.eslintignore|prettier\.config\.[^/]+|\.prettierignore|\.nycrc[^/]*|nyc\.config\.[^/]+|\.c8rc[^/]*|ava\.config\.[^/]+|\.taprc|\.stylelint(rc[^/]*|ignore)|stylelint\.config\.[^/]+|\.xo-config[^/]*|xo\.config\.[^/]+|\.lintstagedrc[^/]*|lint-staged\.config\.[^/]+|nx\.json|project\.json|turbo\.jsonc?|\.?lefthook[^/]*\.(ya?ml|toml|json)|bunfig\.toml|pnpm-workspace\.yaml|\.pnpmfile\.[^/]+|\.yarnrc(\.ya?ml)?|\.pnp\.[^/]+|\.tool-versions|deno\.jsonc?|\.golangci\.(ya?ml|toml|json)|\.oxlintrc\.jsonc?|\.?mise(\.[^/]+)?\.toml)$'
# 形式検証の仕様のファイル。あるのに、流すジョブが書かれていなければマージさせない
SPEC_FILES_RE='\.(tla|als|dfy|qnt|pml|smv|prism|fizz)$'
# ここにあるファイルを消す（外へ移す）PR も、ユーザーの確認が要る（仕様を消せば、流さずに済んでしまうため、仕様も含める）
TEST_DIRS_RE='(^|/)(test|tests|e2e|spec|specs|__tests__)/|[._-](test|spec)\.[^/]+$|(^|/)test_[^/]+$|Tests?\.[a-z]+$|\.(tla|als|dfy|qnt|pml|smv|prism|fizz|cfg)$'

in_automation_list() { # in_automation_list <owner/repo>
  [ -n "$1" ] && [ -f "$AUTOMATION_LIST" ] || return 1
  sed -e 's/#.*//' -e 's/[[:space:]]//g' "$AUTOMATION_LIST" | grep -v '^$' | grep -ixF -e "$1" -e "${1%%/*}/*" >/dev/null
}

# 作業ブランチの名前か。決まった接頭辞のほかに、「リポジトリの持ち主の名前/〜」（Orca が付ける名前）も作業ブランチとみなす
is_work_branch() { # is_work_branch <ブランチ> <owner/repo>
  [[ "$1" =~ $WORK_BRANCH_RE ]] && return 0
  [[ "$1" =~ ^[A-Za-z0-9._/-]+$ ]] || return 1
  local owner="${2%%/*}"
  case "${1,,}" in "${owner,,}"/?*) return 0 ;; esac
  return 1
}

# push / PR の相手のリポジトリ（owner/repo）を、保護の確認と同じ決め方で出す。分からなければ空
target_repo() { # target_repo <push|pr> [リモート名 | URL | owner/repo]
  local out
  [ -f "$checker" ] || return 0
  if out="$(bash "$checker" "$JD" "$1" "${2:-}" --repo-only 2>/dev/null)"; then printf '%s' "$out"; fi
}

# 確認なしで通す（permissionDecision=allow）。確認の画面も auto mode の判定も飛ばすので、
# コマンド全体が決まった形 1 つだけのとき（simple_cmd）にしか使わない。deny / ask の権限ルールは、これより優先される
allow() {
  jq -n --arg r "安全フックが確認済み: $1" '{
    hookSpecificOutput: {
      hookEventName: "PreToolUse",
      permissionDecision: "allow",
      permissionDecisionReason: $r
    }
  }'
  exit 0
}
# つなぎ・置き換え・リダイレクト・変数・改行・サンドボックスを外す指定のない、1 つのコマンドか
simple_cmd() {
  case "$raw_cmd" in *[$'\n\r;&|<>`$(){}\\']*) return 1 ;; esac
  [ "$(jq -r '.tool_input.dangerouslyDisableSandbox // false' <<<"$input")" = false ]
}

# gh pr create / comment / edit / ready の引数が、決まったものだけか。
# 本文をファイルから渡すときは、そのファイルがこのリポジトリか一時フォルダの中で、秘密のファイルの名前でないことも見る
# （Public の PR に、手元のファイルの中身を確認なしで載せてしまわないため）
pr_args_ok() { # pr_args_ok <create|comment|edit|ready>
  local i=3 w v f top; local -a t
  tokenize "$raw_cmd"
  t=("${TOKS[@]}")
  [ "${t[0]:-} ${t[1]:-} ${t[2]:-}" = "gh pr $1" ] || return 1
  top="$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null)" || return 1
  while [ "$i" -lt "${#t[@]}" ]; do
    w="${t[i]}"; v="${t[i + 1]:-}"
    case "$1:$w" in
      *:--body-file | *:-F | *:--body-file=*)
        case "$w" in *=*) v="${w#*=}" ;; *) i=$((i + 1)) ;; esac
        case "$v" in /*) f="$v" ;; *) f="$cwd/$v" ;; esac
        f="$(realpath -e -- "$f" 2>/dev/null)" && [ -f "$f" ] || return 1
        case "$f" in *.md | *.txt) ;; *) return 1 ;; esac
        case "$f" in
          */.git/*) return 1 ;;
          "$top"/*) if git -C "$top" check-ignore -q -- "$f"; then return 1; fi ;;
          /tmp/*) ;;
          *) return 1 ;;
        esac ;;
      create:--base | create:-B | create:--head | create:-H | create:--title | create:-t | create:--body | create:-b) i=$((i + 1)) ;;
      create:--base=* | create:--head=* | create:--title=* | create:--body=*) ;;
      create:--fill | create:--fill-first | create:--fill-verbose | create:--draft | create:-d) ;;
      comment:--body | comment:-b | edit:--body | edit:-b | edit:--title | edit:-t) i=$((i + 1)) ;;
      comment:--body=* | edit:--body=* | edit:--title=*) ;;
      ready:--undo) ;;
      comment:* | edit:* | ready:*) [[ "$w" =~ ^[0-9]+$ ]] || return 1 ;;
      *) return 1 ;;
    esac
    i=$((i + 1))
  done
}

# git push の判断。行き先のフォルダ（$1）・コマンドに変わった形があるか（$2）・引数（PA）で決める
#   - どのリポジトリでも: main / develop へ入る push と、リモートのブランチ・タグを消す push は止める
#   - 自動化の対象: main / develop のほかのブランチとタグへの、ふつうの push は確認なし（GitHub 側の保護がない非公開リポジトリでも）
#   - 対象外: 保護を確かめて、確認を出す
# ---- レビュー役（bot）の確認。設計は docs/review-bots.md ----
# 対象は、自動化の対象のリポジトリのうち、.github/merge-gate.json を入れたもの（review.enabled が false なら動かさない）
REVIEW_BOTS="$(dirname "${BASH_SOURCE[0]}")/review-bots.sh"
review_repo() { # review_repo <フォルダ> ： レビュー役の対象のリポジトリか。設定が読めないときは止める
  local rc=0 out
  git -C "$1" rev-parse --show-toplevel >/dev/null 2>&1 || return 1
  out="$(timeout 10 bash "$REVIEW_BOTS" enabled -C "$1" 2>&1)" || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
    *) deny "レビュー役を動かすかを確かめられないため止めた：${out:-原因不明}" ;;
  esac
}
review_check() { # review_check <役> <フォルダ> <対象...> ： 見終わっていなければ止める。道具が動かない・時間切れも止める
  local bot="$1" d="$2" out rc=0; shift 2
  out="$(timeout 10 bash "$REVIEW_BOTS" check "$bot" -C "$d" "$@" 2>&1)" || rc=$?
  [ "$rc" = 0 ] || deny "${out:-レビュー役の記録を確かめられない（終了コード $rc）}。review-bots スキルの手順で、足りない分だけレビューしてから、もう一度流すこと"
}
# : のない名前が、main / develop を指す別名（symbolic-ref）なら、git は指している先へ送る。git が名前を探す場所を全部見る
push_alias() { # push_alias <フォルダ> <ref...> ： main / develop への別名なら止める。ほかの別名なら odd にする（judge_push の変数）
  local dir="$1" r x; shift
  for r in "$@"; do
    x="$(git -C "$dir" symbolic-ref -q "$r" 2>/dev/null)" || continue
    case "$x" in
      '') ;;
      refs/heads/main | refs/heads/develop) deny "$r は ${x#refs/heads/} を指す別名なので、push は禁止。$PROTECT_MSG" ;;
      *) odd=1 ;;
    esac
  done
}
PUSH_NOW_MSG='確認なしで通すのは、main / develop のほかのブランチかタグを、名前を書いて（または今の作業ブランチのまま）ふつうに push する形だけ。push 先とブランチが正しいかを確かめてから許可すること'
judge_push() {
  local d="$1" odd="$2" remote="" pd br repo auto=0 tags=0 tagword=0 w i dst def x; local -a refs=()
  JD="$d"
  br="$(cur_branch "$d")"
  for ((i = 0; i < ${#PA[@]}; i++)); do
    w="${PA[i]}"
    case "$w ${PA[i + 1]:-}" in '> /dev/null' | '2> /dev/null' | '&> /dev/null') i=$((i + 1)); continue ;; esac
    case "$w" in
      --tags) tags=1 ;;
      -u | --set-upstream | --follow-tags | --atomic | --porcelain | --progress | --no-progress | -v | --verbose | -q | --quiet | -n | --dry-run) ;;
      --d* | --m* | --pru* | -d* | -[!-]*d*) [ "$w" = --dry-run ] || deny "リモートのブランチ・タグの削除（git push $w）は禁止。$FOLDER_MSG" ;;
      --f*) deny "強制 push（git push $w）は禁止" ;;
      --a* | --b*) deny "全部のブランチの push（git push $w）は、main / develop を含むので禁止。$PROTECT_MSG" ;;
      -*) odd=1 ;;
      '2>&1' | '>&2' | '>/dev/null' | '2>/dev/null' | '&>/dev/null') ;;
      *[\<\>]*) odd=1 ;; # ほかのリダイレクト。行き先のファイルまでは見ない
      *) if [ -z "$remote" ]; then remote="$w"; else refs+=("$w"); fi ;;
    esac
  done
  repo="$(target_repo push "$remote")"
  if in_automation_list "$repo"; then auto=1; fi
  if [ "$br" = main ] || [ "$br" = develop ]; then
    if [ "$auto" = 0 ] || { [ "${#refs[@]}" -eq 0 ] && [ "$tags" = 0 ]; }; then
      deny "$d は $br ブランチのため push は禁止。$PROTECT_MSG"
    fi
  fi
  def="$(git -C "$d" symbolic-ref -q "refs/remotes/${remote:-origin}/HEAD" 2>/dev/null || true)"; def="${def#"refs/remotes/${remote:-origin}/"}"
  pd="$(git -C "$d" config --get push.default 2>/dev/null || true)"
  case "$pd" in '' | simple | current | upstream | tracking | nothing) ;; *) odd=1 ;; esac
  # 相手のリポジトリを変える設定（pushRemote・pushDefault）と、2 つ以上ある push 先は、$repo を決めるときに見ていない
  if [ -z "$remote" ] && { [ -n "$(git -C "$d" config --get "branch.$br.pushRemote" 2>/dev/null)" ] || [ -n "$(git -C "$d" config --get remote.pushDefault 2>/dev/null)" ]; }; then odd=1; fi
  # サブモジュールも一緒に送る設定。サブモジュールの行き先は見ていない
  case "$(git -C "$d" config --get push.recurseSubmodules 2>/dev/null)" in on-demand | only) odd=1 ;; esac
  if [ "$(git -C "$d" config --type=bool --get submodule.recurse 2>/dev/null)" = true ]; then odd=1; fi
  [ "$(git -C "$d" remote get-url --push --all "${remote:-origin}" 2>/dev/null | wc -l)" -le 1 ] || odd=1
  # 決まった文字だけの名前のほかは、展開や git の特別な書き方で別の意味になりうるので、確認に回す
  [ -z "$remote" ] || [[ "$remote" =~ ^[A-Za-z0-9._/:@-]+$ ]] || odd=1
  for w in "${refs[@]}"; do
    if [ "$tagword" = 1 ]; then # git は「tag <名前>」を refs/tags/<名前> と読む。名前の中の : から後ろは、そのまま宛先になる
      tagword=0
      case "$w" in *[:+]*) deny "git push の tag の後ろに書けるのは、タグの名前だけ（$w は宛先や強制の指定になる）。$PROTECT_MSG" ;; esac
      [[ "$w" =~ ^[A-Za-z0-9._/@-]+$ ]] || odd=1
      push_alias "$d" "refs/tags/$w"
      continue
    fi
    case "$w" in
      tag) tagword=1; continue ;;
      +*) deny "強制 push（$w）は禁止" ;;
      :*) deny "リモートのブランチ・タグの削除（git push … $w）は禁止。$FOLDER_MSG" ;;
    esac
    if ! [[ "$w" =~ ^[A-Za-z0-9._/@-]+(:[A-Za-z0-9._/@-]+)?$ ]] || [[ "$w" == *..* ]]; then odd=1; continue; fi
    dst="${w##*:}"
    case "$w" in *:* | HEAD | @) ;; *) push_alias "$d" "$w" "refs/$w" "refs/tags/$w" "refs/heads/$w" "refs/remotes/$w" ;; esac
    if [ "$dst" = HEAD ] || [ "$dst" = @ ]; then
      case "$w" in *:*) odd=1 ;; esac # 「:HEAD」は、今のブランチではなく HEAD という名前へ行く
      dst="$br"; [ -n "$br" ] || odd=1
    fi
    case "$dst" in
      refs/heads/*) dst="${dst#refs/heads/}" ;;
      heads/*) dst="${dst#heads/}" ;;
      refs/tags/* | tags/*) continue ;;
      refs/* | remotes/*) odd=1 ;;
    esac
    case "$w" in
      *:*) ;;
      *) # push.default が upstream なら、: のない名前も、設定された upstream の名前へ行く
        case "$pd" in upstream | tracking)
          x="$(git -C "$d" config --get "branch.$dst.merge" 2>/dev/null || true)"; x="${x#refs/heads/}"
          if [ -n "$x" ] && [ "$x" != "$dst" ]; then odd=1; dst="$x"; fi ;;
        esac ;;
    esac
    case "$dst" in
      main | develop) deny "main / develop への push は禁止。$PROTECT_MSG" ;;
      master | "$def") [ -z "$dst" ] || odd=1 ;; # 既定のブランチ
    esac
  done
  [ "$tagword" = 0 ] || odd=1
  # 名前を書かない push は、git の設定しだいで別の名前へ行く。行き先を git に聞く
  if [ "${#refs[@]}" -eq 0 ] && [ "$tags" = 0 ]; then
    x="$(git -C "$d" rev-parse --abbrev-ref '@{push}' 2>/dev/null || true)"; x="${x#*/}"
    case "$x" in main | develop) deny "いまの設定では、名前を書かない push が $x へ行くため止めた。$PROTECT_MSG" ;; esac
    case "$pd" in upstream | tracking)
      x="$(git -C "$d" config --get "branch.$br.merge" 2>/dev/null || true)"; x="${x#refs/heads/}"
      case "$x" in main | develop) deny "いまの設定では、名前を書かない push が $x へ行くため止めた。$PROTECT_MSG" ;; "$br") ;; *) odd=1 ;; esac ;;
    esac
    if [ -z "$br" ] || [ "$br" = master ] || [ "$br" = "$def" ]; then odd=1; fi
  fi
  if [ -n "$(git -C "$d" config --get-regexp '^remote\..*\.(push|mirror)$' 2>/dev/null || true)" ]; then odd=1; fi

  if [ "$auto" = 1 ]; then
    protect_check push "$remote" auto
    if review_repo "$d"; then
      [ "${#refs[@]}" -gt 0 ] || refs=(HEAD)
      for w in "${refs[@]}"; do
        [ "$w" != tag ] || continue
        x="${w%%:*}"; [ "$x" != @ ] || x=HEAD
        review_check security "$d" --pr "$x"
      done
    fi
    [ "$odd" = 0 ] || ask_later "自動化の対象のリポジトリ（$repo）だが、$PUSH_NOW_MSG"
  else
    protect_check push "$remote"
    ask_later "git push の前の確認（自動化の対象外のリポジトリ）。push 先とブランチが正しいかを確かめてから許可すること"
  fi
}

# gh pr create：自動化の対象で、向き先（--base / -B）に develop・main・batch/〜 を明示した形だけ確認なしで通す
is_auto_pr_create() { # is_auto_pr_create <owner/repo>
  local seg
  # 向き先が 2 つ書かれていると、後ろが効く
  [ "$(printf '%s' "$cmd" | grep -Eo -- '[[:space:]](--base|-B)' | wc -l)" -eq 1 ] || return 1
  in_automation_list "$1" || return 1
  seg="$(printf '%s' "$cmd" | grep -Eo '(^|[;&|(`[:space:]])gh[[:space:]]+pr[[:space:]]+create([^;&|]*)')" || return 1
  [ "$(printf '%s\n' "$seg" | wc -l)" -eq 1 ] || return 1
  grep -Eq -- '[[:space:]](--base|-B)([[:space:]]+|=)(develop|main|batch/[A-Za-z0-9._/-]+)([[:space:]]|$)' <<<"$seg"
}

gh_get() { timeout 8 gh api "$@" 2>/dev/null; } # GitHub への問い合わせ（読み取りだけ）

# package.json の、テストと点検を緩められる欄（キーを並べ替えた JSON）。空の scripts は、ないものとみなす（ほかの欄は、空でも別の設定ファイルを無効にできるので比べる）。ref はコミットかブランチ
pkg_checks() { # pkg_checks <owner/repo> <ref> <パス>
  gh_get "repos/$1/contents/$3?ref=$2" | jq -r 'if .encoding == "base64" and .content != "" then .content else error("content") end' | base64 -d | jq -cS '
    {scripts, workspaces, packageManager, devEngines, volta, pnpm, config, wireit, nx, jest, vitest, mocha, ava, tap, nyc, c8, babel, eslintConfig, eslintIgnore, prettier, stylelint, xo, standard,
      "lint-staged", husky, "simple-git-hooks", "pre-commit"} | with_entries(select(.value != null and (.key != "scripts" or .value != {})))'
}

# gh pr merge：マージの関門。自動化の対象で、次をすべて満たすときだけ通す。1 つでも満たさない・確かめられないときは止める
#   1. 形が「gh pr merge <番号> (--squash|--merge) [--delete-branch] --match-head-commit <40 桁の SHA>」だけ
#   2. 向き先が develop か、リポジトリの既定のブランチ。元は同じリポジトリの作業ブランチ。開いていて、下書きでなく、hold のラベルがない
#      （develop が既定のリポジトリの main 向け = リリースは、ユーザーがマージする）
#   3. PR の先頭のコミットが指定の SHA と同じ（確かめたあとの push を取り込まない）
#   4. CI: その SHA の GitHub Actions の実行が 1 つ以上あり、全部が完了・成功（skipped と neutral は可）。
#      テスト（7）に数えるのは、いまの向き先になったあとの、この PR の実行（と push の実行）だけ
#   5. 向き先より遅れていない（向き先の最新を含む）
#   6. ユーザーが見るファイル（REVIEW_PATHS_RE、merge-gate.json の protect、テストと仕様の削除、package.json の scripts とテスト・点検の欄）を変えていない。
#      見張るファイルがシンボリックリンクになっていない。リンクを足していない・変えていない
#   7. テスト: 向き先のブランチの .github/merge-gate.json に書かれた、単体・結合・形式検証・静的な点検・秘密の検査の
#      ジョブが、全部成功している（skipped は不可）。仕様のファイルがあるのに、形式検証を「なし」にはできない
#   8. テストの結果: 設定の results に書かれた、向き先より減っていない印のジョブが、この PR の CI で成功している（「なし」と理由があれば見ない）
#   9. AI レビュー: リポジトリの持ち主が書いた、その SHA のレビュー結果のコメントがあり、2 つのレビュー役の観点がそろい、重大な指摘が残っていない（review-gate.jq）
merge_gate() {
  local repo n sha pr base runs cmp files reason bad head_checks base_checks manifest jobs id tree specs review rcfg docs_only lines mbase hb events changed siblings counted event one pr_jobs tests_cut
  local re='^[[:blank:]]*gh[[:blank:]]+pr[[:blank:]]+merge[[:blank:]]+([0-9]+)[[:blank:]]+--(squash|merge)([[:blank:]]+--delete-branch)?[[:blank:]]+--match-head-commit[[:blank:]]+([0-9a-f]{40})[[:blank:]]*$'

  repo="$(target_repo pr "")"
  in_automation_list "$repo" || deny "$MERGE_MSG（このリポジトリでは gh pr merge は禁止）"
  [[ "${raw_cmd#/usr/bin/}" =~ $re ]] \
    || deny "gh pr merge は「gh pr merge <番号> --squash（か --merge） [--delete-branch] --match-head-commit <40 桁の SHA>」の形だけ使える（ほかのコマンドとつながない。--admin・--auto・-R は使わない）"
  n="${BASH_REMATCH[1]}"
  sha="${BASH_REMATCH[4]}"

  pr="$(gh_get "repos/$repo/pulls/$n")" || deny "PR #$n の情報を GitHub から読めないため止めた。$MERGE_MSG"
  reason="$(jq -r --arg repo "$repo" --arg sha "$sha" '
    if (.draft | type) != "boolean" or (.changed_files | type) != "number" or ((.labels // []) | type) != "array" then error("shape")
    elif .state != "open" then "PR が開いていない"
    elif .draft then "PR が下書き"
    elif any(.labels[]?; (.name // "" | ascii_downcase) == "hold") then "hold のラベルが付いている（ユーザーが止めている）"
    elif (.base.ref | type) != "string" or (.base.ref | test("^[A-Za-z0-9._/-]+$") | not) then "向き先が読めない"
    elif .base.ref != "develop" and .base.ref != .base.repo.default_branch then "向き先が develop でも、既定のブランチでもない（\(.base.ref)）"
    elif ((.head.repo.full_name // "") | ascii_downcase) != ($repo | ascii_downcase) then "ほかのリポジトリ（フォーク）からの PR"
    elif .head.sha != $sha then "PR の先頭のコミットが指定の SHA と違う（先頭は \(.head.sha)）"
    else "" end' <<<"$pr" 2>/dev/null)" || deny "PR #$n の情報が読めないため止めた。$MERGE_MSG"
  [ -z "$reason" ] || deny "PR #$n はマージできない：$reason。$MERGE_MSG"
  base="$(jq -r '.base.ref' <<<"$pr")"
  hb="$(jq -r '.head.ref // ""' <<<"$pr")"
  is_work_branch "$hb" "$repo" \
    || deny "PR #$n はマージできない：元が作業ブランチ（feature/・fix/・docs/ など）ではない。$MERGE_MSG"

  runs="$(gh_get "repos/$repo/actions/runs?head_sha=$sha&per_page=100")" \
    || deny "PR #$n の CI の結果を GitHub から読めないため止めた（gh のトークンに Actions の読み取りがあるか確かめる）"
  reason="$(jq -r '
    (.workflow_runs // []) as $r
    | if ($r | length) == 0 then "この SHA の CI（GitHub Actions）の実行が見つからない"
      elif (.total_count // ($r | length)) != ($r | length) then "CI の実行が多すぎて、全部は確かめられない"
      elif any($r[]; .status != "completed") then "CI がまだ終わっていない"
      elif any($r[]; (.conclusion // "") as $c | ($c == "success" or $c == "skipped" or $c == "neutral") | not) then "CI が成功していない"
      elif ([$r[] | select(.conclusion == "success")] | length) == 0 then "成功した CI がない"
      else "" end' <<<"$runs" 2>/dev/null)" || deny "PR #$n の CI の結果が読めないため止めた"
  [ -z "$reason" ] || deny "PR #$n はマージできない：$reason"

  # CI は、いまの向き先で流したものだけを数える。pull_request の CI は「向き先と合わせた中身」で流れるので、
  # 向き先を変える前の成功や、同じコミットから別の向き先へ出した PR の成功は、いまの向き先のテストを通った印にならない
  events="$(gh_get "repos/$repo/issues/$n/events?per_page=100" --paginate)" || deny "PR #$n の向き先の変更の記録を GitHub から読めないため止めた"
  # 向き先が強制 push されたときも、前の CI は、もうない中身と合わせて流れたものなので数えない
  changed="$(jq -rs 'if length == 0 or any(.[]; type != "array") then error("shape") else
    [add[] | if type != "object" then error("shape") else . end
      | select(.event | IN("base_ref_changed", "automatic_base_change_succeeded", "base_ref_force_pushed")) | .created_at
      | if (type == "string") and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$") then . else error("date") end] | max // "" end' <<<"$events" 2>/dev/null)" \
    || deny "PR #$n の向き先の変更の記録が読めないため止めた"
  siblings="$(gh_get "repos/$repo/pulls?state=all&head=${repo%%/*}:$hb&per_page=100" --paginate)" || deny "PR #$n と同じブランチの PR を GitHub から読めないため止めた"
  reason="$(jq -rs --argjson n "$n" --arg sha "$sha" '(add // []) as $p
    | if any($p[]; .number == $n) | not then error("self")
      else [$p[] | select(.number != $n and .head.sha == $sha) | "#\(.number)"] | join(" ") end' <<<"$siblings" 2>/dev/null)" || deny "PR #$n と同じブランチの PR が読めないため止めた"
  [ -z "$reason" ] || deny "PR #$n はマージできない：同じコミットの PR がほかにもあり（$reason）、CI がどちらの向き先のものか見分けられない。コミットを足して push し、CI を流し直すこと"
  # push の CI は、向き先と関係なく、そのコミットの中身だけで流れるので、いつのものでもよい
  # フォークの PR は、ブランチの名前が同じでも別のもの（head_repository で見分ける）
  counted="$(jq -c --arg hb "$hb" --arg repo "$repo" --arg changed "$changed" '[.workflow_runs[] | select(.conclusion == "success")
    | select(.event == "push" or (.event == "pull_request" and .head_branch == $hb
      and ((.head_repository.full_name // "") | ascii_downcase) == ($repo | ascii_downcase) and ((.created_at // "") | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$")) and .created_at > $changed))]' <<<"$runs" 2>/dev/null)" \
    || deny "PR #$n の CI の結果が読めないため止めた"
  [ "$counted" != '[]' ] || deny "PR #$n はマージできない：いまの向き先（$base）で流した CI の成功がない（向き先を変える前の CI は数えない）。CI が流れ直すのを待つか、コミットを足して push すること"

  # develop という名前のタグと取り違えないよう、refs/heads/ を付けて読む
  cmp="$(gh_get "repos/$repo/compare/refs/heads/$base...$sha")" || deny "PR #$n と $base の比較を GitHub から読めないため止めた"
  reason="$(jq -r '.behind_by // "?"' <<<"$cmp" 2>/dev/null)" || deny "PR #$n と $base の比較が読めないため止めた"
  [ "$reason" = 0 ] || deny "PR #$n はマージできない：$base より遅れている（${reason} コミット）。$base を取り込んで push し直すこと"

  # 関門の設定は、PR の中身ではなく、向き先のブランチ（ユーザーがマージしたもの）から読む
  manifest="$(gh_get "repos/$repo/contents/.github/merge-gate.json?ref=refs/heads/$base" | jq -r '.content' | base64 -d 2>/dev/null | jq -c 'select(type == "object" and .version == 1 and (.stages | type) == "object" and ((.protect // []) | type) == "array")' 2>/dev/null)" || manifest=""
  [ -n "$manifest" ] || deny "PR #$n はマージできない：$base に .github/merge-gate.json がないか、読めない。先に pr-gate スキルの「CI を入れる」の手順で入れ、その PR をユーザーにマージしてもらうこと"

  files="$(gh_get "repos/$repo/pulls/$n/files?per_page=100" --paginate)" || deny "PR #$n の変更したファイルを GitHub から読めないため止めた"
  # GitHub が返すファイルは 3000 件まで。返ってきた数が PR の件数と違えば、見落としがあるので止める
  reason="$(jq -rs --argjson pr "$pr" '(add // [] | length) as $got | ($pr.changed_files // $got) | if . == $got then "" else "変更したファイル（\(.) 件）を全部は読めない（\($got) 件）" end' <<<"$files" 2>/dev/null)" || deny "PR #$n の変更したファイルが読めないため止めた"
  [ -z "$reason" ] || deny "PR #$n はマージできない：$reason"
  # protect の場所の上のフォルダと同じ名前が出るのは、リンクかサブモジュール（ふつうのフォルダは、中のファイルの名前で出る）
  bad="$(jq -rs --arg review "$REVIEW_PATHS_RE" --arg tests "$TEST_DIRS_RE" --arg specs "$SPEC_FILES_RE" --argjson m "$manifest" '
    (add // [])[]
    | select(
        ([.filename, (.previous_filename // empty)] | any(. as $f | test($review) or any(($m.protect // [])[]; . as $p | ($f | startswith($p)) or ($p | startswith($f + "/")))))
        or (.status == "removed" and (.filename | test($tests)))
        or (.status == "renamed" and ((.previous_filename // "") | test($specs) or test("(^|/)package\\.json$")))
        or (.status == "removed" and (.filename | test("(^|/)package\\.json$")))
        or (.status == "renamed" and ((.previous_filename // "") | test($tests)) and (.filename | test($tests) | not))
      )
    | .filename' <<<"$files" 2>/dev/null)" || deny "PR #$n の変更したファイルが読めないため止めた"
  [ -z "$bad" ] || deny "PR #$n はユーザーが見る PR（CI・安全設定・品質チェックの設定を変える、またはテストか仕様を消す）：$(printf '%s\n' "$bad" | paste -sd ' ' -)。マージはユーザーが行う"

  # 見張るファイルか、protect の場所の上のフォルダがシンボリックリンクなら、この PR で変えていなくても止める（中身の変更が、見張る名前では見えないため）。
  # リンク先は調べず、この PR が足した・変えたリンクは全部止める。一覧が途中まで・種類（mode）が分からない・変えたファイルが一覧にないときも止める
  tree="$(gh_get "repos/$repo/git/trees/$sha?recursive=1")" || deny "PR #$n のファイルの一覧を GitHub から読めないため止めた"
  [ -n "$tree" ] || deny "PR #$n のファイルの一覧が空なので止めた"
  bad="$(jq -r --arg review "$REVIEW_PATHS_RE" --argjson m "$manifest" --slurpfile files <(printf '%s' "$files") '
    if (.tree | type) != "array" or .truncated != false then error("tree") else . end
    | (.tree | map(if (.path | type) == "string" and ((.mode // "") | IN("100644", "100755", "100664", "040000", "160000", "120000")) then {key: .path, value: .mode} else error("mode") end) | from_entries) as $mode
    | ([$files[][] | select(.status != "removed") | .filename] | map(if $mode[.] then {key: ., value: true} else error("missing") end) | from_entries) as $changed
    | $mode | to_entries[] | select(.value == "120000") | .key
    | select($changed[.] or test("(^|/)package\\.json$") or test($review)
        or (. as $f | any(($m.protect // [])[]; . as $p | ($f | startswith($p)) or ($p | startswith($f + "/")))))
    | @json' <<<"$tree" 2>/dev/null)" \
    || deny "PR #$n のファイルの種類（シンボリックリンクかどうか）を確かめられないため止めた。マージはユーザーが行う"
  [ -z "$bad" ] || deny "PR #$n はユーザーが見る PR（見張るファイルがシンボリックリンクになっているか、この PR がリンクを足した・変えた）：$(printf '%s\n' "$bad" | paste -sd ' ' -)。マージはユーザーが行う"

  # package.json の scripts と、テスト・点検の欄。足したものは、どの欄もないときだけ通す
  local pkg st
  while IFS=$'\t' read -r st pkg; do
    [ -n "$pkg" ] || continue
    [[ "$pkg" =~ ^[A-Za-z0-9._/@-]+$ ]] || deny "PR #$n の $pkg の中身を確かめられないため止めた。マージはユーザーが行う"
    head_checks="$(pkg_checks "$repo" "$sha" "$pkg")" || deny "PR #$n の $pkg を GitHub から読めないため止めた"
    base_checks='{}'
    [ "$st" = added ] || base_checks="$(pkg_checks "$repo" "refs/heads/$base" "$pkg")" || deny "$base の $pkg を GitHub から読めないため止めた"
    [ "$head_checks" = "$base_checks" ] || deny "PR #$n は $pkg の scripts か、テスト・点検の設定の欄を変えているので、ユーザーが見る PR。マージはユーザーが行う"
  done < <(jq -rs '(add // [])[] | select(.filename | test("(^|/)package\\.json$")) | [.status, .filename] | @tsv' <<<"$files")

  # テスト: 段階ごとのジョブの結果
  jobs=""; pr_jobs=""
  while read -r id event; do
    [[ "$id" =~ ^[0-9]+$ ]] || continue
    one="$(gh_get "repos/$repo/actions/runs/$id/jobs?per_page=100" --paginate)" || deny "PR #$n の CI のジョブを GitHub から読めないため止めた"
    jobs+="$one"
    [ "$event" != pull_request ] || pr_jobs+="$one"
  done < <(jq -r '.[] | "\(.id // "") \(.event)"' <<<"$counted")
  specs="$(jq -r --arg re "$SPEC_FILES_RE" 'if (.tree | type) != "array" then error("tree") elif .truncated then "（ファイルが多すぎて、仕様の有無を確かめられない）" else ([.tree[].path | select(test($re)) | select(test("(^|/)(node_modules|vendor)/") | not)] | .[0] // "") end' <<<"$tree" 2>/dev/null)" \
    || deny "PR #$n のファイルの一覧が読めないため止めた"
  reason="$(jq -rs --argjson m "$manifest" --arg specs "$specs" '
    [.[].jobs[]?] as $jobs
    | [ ("unit", "integration", "formal", "static", "secrets") as $s
        | $m.stages[$s]
        | if type != "object" then "merge-gate.json に \($s) の段階がない"
          elif (.jobs | type) == "array" and (.jobs | length) > 0 then
            .jobs[] as $name
            | [$jobs[] | select(.name == $name)]
            | if length == 0 then "\($s) のジョブ「\($name)」が、この SHA の CI にない"
              elif any(.[]; .conclusion != "success") then "\($s) のジョブ「\($name)」が成功していない"
              else empty end
          elif $s == "secrets" then "秘密の検査（secrets）は「なし」にできない"
          elif ((.none // "") | tostring | test("[^[:space:]]") | not) then "\($s) に、ジョブの名前（jobs）も、ない理由（none）も書かれていない"
          elif $s == "formal" and $specs != "" then "形式検証の仕様（\($specs)）があるのに、流すジョブが書かれていない"
          else empty end
      ] | .[0] // ""' <<<"$jobs" 2>/dev/null)" || deny "PR #$n の CI のジョブが読めないため止めた"
  [ -z "$reason" ] || deny "PR #$n はマージできない：$reason"

  # テストの結果: 向き先より減っていない印のジョブ（.github/ci/compare-results.py が決める）が成功しているか。
  # push の CI では、このジョブがいつも飛ばされるので、この PR の CI だけを数える
  reason="$(jq -rs --argjson m "$manifest" '
    [.[].jobs[]?] as $jobs
    | $m.results
    | if type != "object" then "向き先の merge-gate.json に results がない。テストの結果を比べる設定か、ない理由（none）を書く PR を、先にユーザーにマージしてもらうこと"
      elif has("jobs") then
        if (.jobs | type) != "array" or (.jobs | length) == 0 or any(.jobs[]; type != "string") then "merge-gate.json の results の jobs が正しくない"
        else [ .jobs[] as $name
          | [$jobs[] | select(.name == $name)]
          | if length == 0 then "テストの結果を比べるジョブ「\($name)」が、この PR の CI にない"
            elif any(.[]; .conclusion == "skipped") then "テストか網羅率が減った（または、減っていないと確かめられない。ジョブ「\($name)」が飛ばされた）。ユーザーが見る PR。減ったものは、CI の results-compare のまとめに出る"
            elif any(.[]; .conclusion != "success") then "テストの結果を比べるジョブ「\($name)」が成功していない"
            else empty end
        ] | .[0] // "" end
      elif ((.none // "") | tostring | test("[^[:space:]]") | not) then "merge-gate.json の results に、ジョブの名前（jobs）も、ない理由（none）も書かれていない"
      else "" end' <<<"$pr_jobs" 2>/dev/null)" || deny "PR #$n の CI のジョブが読めないため止めた"
  [ -z "$reason" ] || deny "PR #$n はマージできない：$reason"

  # AI レビュー: リポジトリの持ち主のアカウントが書いた、いちばん新しい結果のコメントだけを見る（ほかの人のコメントは信用しない）
  # どの観点が要るかは、コメントの言い分ではなく、GitHub から読んだ変更したファイルで決める
  rcfg="$(jq -c --argjson m "$manifest" '. * ($m.review // {})' "$(dirname "$REVIEW_GATE_JQ")/review-bots.json" 2>/dev/null)" || deny "レビュー役の設定（review-bots.json）が読めないため止めた"
  docs_only="$(jq -rs --argjson c "$rcfg" '(add // []) | length > 0 and all(.[]; [.filename, (.previous_filename // empty)] | all((test($c.docs)) and (test($c.not_docs) | not)))' <<<"$files" 2>/dev/null)" || docs_only=""
  lines="$(jq -rs --argjson c "$rcfg" '[(add // [])[] | select([.filename, (.previous_filename // empty)] | all((test($c.docs)) and (test($c.not_docs) | not)) | not) | (.additions + .deletions)] | add // 0' <<<"$files" 2>/dev/null)" || lines=""
  # テストのファイルで行が消えたか。確かめる値を緩める変更はテストの結果に出ないので、小さい変更でも tests の観点を求める
  # 名前を変えたファイルは、消えた行のあった前の名前で見る（review-bots.sh は「消した」と「足した」に分けて数えるので、それに合わせる。行が消えていなくても数える）
  tests_cut="$(jq -rs --argjson c "$rcfg" 'any((add // [])[]; (.previous_filename // .filename) as $p
    | ($p | test($c.tests) and ((test($c.docs) and (test($c.not_docs) | not)) | not)) and (.status == "renamed" or (.deletions // 0) > 0))' <<<"$files" 2>/dev/null)" || tests_cut=""
  mbase="$(jq -r '.merge_base_commit.sha // ""' <<<"$cmp" 2>/dev/null)" || mbase=""
  [[ "$mbase" =~ ^[0-9a-f]{40}$ ]] || deny "PR #$n と $base の共通の祖先が読めないため止めた"
  [ -n "$docs_only" ] && [ -n "$lines" ] && [ -n "$tests_cut" ] || deny "PR #$n の変更の大きさが読めないため止めた"
  [ -f "$REVIEW_GATE_JQ" ] || deny "AI レビューの確認に使う $REVIEW_GATE_JQ がないため止めた"
  review="$(gh_get "repos/$repo/issues/$n/comments?per_page=100" --paginate)" || deny "PR #$n のコメントを GitHub から読めないため止めた"
  review="$(jq -rs --arg owner "${repo%%/*}" '
    [(add // [])[] | select(((.user.login // "") | ascii_downcase) == ($owner | ascii_downcase)) | select((.body // "") | startswith("<!-- ai-review-gate -->"))]
    | sort_by(.id) | last | .body // ""' <<<"$review" 2>/dev/null)" || deny "PR #$n のコメントが読めないため止めた"
  [ -n "$review" ] || deny "PR #$n はマージできない：AI レビューの結果のコメントがない。pr-gate スキルの手順で、レビュー役の結果を PR に書くこと"
  reason="$(printf '%s' "$review" | jq -rRs --arg sha "$sha" --arg base "$mbase" --argjson docs_only "$docs_only" --argjson lines "$lines" --argjson tests_cut "$tests_cut" --argjson cfg "$rcfg" -f "$REVIEW_GATE_JQ" 2>/dev/null)" || deny "PR #$n の AI レビューの結果が読めないため止めた"
  [ -z "$reason" ] || deny "PR #$n はマージできない（AI レビュー）：$reason"

  if simple_cmd; then allow "PR #$n は、マージの関門（テスト・AI レビュー・CI）をすべて通った"; fi
}

# ---- gh pr merge：まとめ用ブランチ（batch/〜）向けの PR だけ、条件を満たせば Claude がマージしてよい ----
# 並行する作業の小さな PR を batch/〜 に集め、batch/〜 → develop の PR だけをユーザーがマージする運用のため。
# 自動化の対象のリポジトリかどうかに関わらず使える。次をすべて満たすときだけ通す（develop・main 向けは merge_gate の条件による）
#   1. 形が「gh pr merge <番号> (--squash|--merge|--rebase) [--delete-branch] --match-head-commit <40 桁の SHA>」だけ
#      （正規化する前のコマンドで見る。ほかのコマンドとつながない。--admin・--auto・-R などのオプションは付けない）
#   2. gh pr view <番号> --json で読んだ向き先（baseRefName）が batch/ で始まる
#   3. 元は同じリポジトリの作業ブランチ（feature/・fix/・docs/）。開いていて、下書きでない
#   4. PR の先頭のコミットが指定の SHA と同じ（確かめたあとの push を取り込まない）
#   5. CI の結果（statusCheckRollup）が 1 つ以上あり、全部が完了・成功（skipped と neutral は可。成功が 1 つ以上）
# 「レビューで直すべき指摘が 0」は、フックでは確かめられないので CLAUDE.md のルールで守る。
# 1 の形でない、2 の向き先が batch/ でない、または PR が読めないときは、batch/ 向けとはみなさず merge_gate で判断する
# （merge_gate は自動化の対象のリポジトリかと、向き先を GitHub から読み直して確かめるので、ここで読めなくても緩まない）。
BATCH_MERGE_MSG='PR のマージはユーザーが行う。Claude がマージできるのは、向き先が batch/ で始まり、CI がすべて成功した作業ブランチの PR だけ（develop・main 向けは、自動化の対象のリポジトリで条件を満たすものを除き、ユーザーがマージする）'
BATCH_MERGE_RE='^[[:blank:]]*gh[[:blank:]]+pr[[:blank:]]+merge[[:blank:]]+([0-9]+)[[:blank:]]+--(squash|merge|rebase)([[:blank:]]+--delete-branch)?[[:blank:]]+--match-head-commit[[:blank:]]+([0-9a-f]{40})[[:blank:]]*$'

# 向き先が batch/ の PR へのマージか。そうなら 0 を返し、batch_n・batch_sha・batch_pr に PR の番号・SHA・情報を入れる
is_batch_merge() {
  [[ "$raw_cmd" =~ $BATCH_MERGE_RE ]] || return 1
  batch_n="${BASH_REMATCH[1]}"
  batch_sha="${BASH_REMATCH[4]}"
  batch_pr="$(cd "$cwd" && timeout 8 gh pr view "$batch_n" --json baseRefName,headRefName,headRefOid,state,isDraft,isCrossRepository,statusCheckRollup 2>/dev/null)" || return 1
  jq -e '(.baseRefName | type) == "string" and (.baseRefName | startswith("batch/"))' <<<"$batch_pr" >/dev/null 2>&1
}

batch_merge_gate() {
  local reason
  reason="$(jq -r --arg sha "$batch_sha" '
    def ok_check:
      if (.__typename // "") == "StatusContext" then (.state // "") == "SUCCESS"
      else (.status // "") == "COMPLETED" and ((.conclusion // "") | IN("SUCCESS", "SKIPPED", "NEUTRAL")) end;
    def success_check:
      if (.__typename // "") == "StatusContext" then (.state // "") == "SUCCESS" else (.conclusion // "") == "SUCCESS" end;
    (.statusCheckRollup // []) as $c
    | if ((.baseRefName // "") | type) != "string" or (.baseRefName // "") == "" then "向き先が読めない"
      elif (.baseRefName | startswith("batch/") | not) then "向き先が batch/ ではない（\(.baseRefName)）"
      elif .state != "OPEN" then "PR が開いていない"
      elif .isDraft then "PR が下書き"
      elif ((.headRefName // "") | test("^(feature|fix|docs)/") | not) then "元のブランチが feature/・fix/・docs/ ではない（\(.headRefName // "")）"
      elif .isCrossRepository != false then "ほかのリポジトリ（フォーク）からの PR"
      elif .headRefOid != $sha then "PR の先頭のコミットが指定の SHA と違う（先頭は \(.headRefOid)）"
      elif ($c | length) == 0 then "CI の結果がない"
      elif any($c[]; ok_check | not) then "CI がまだ終わっていないか、成功していない"
      elif any($c[]; success_check) | not then "成功した CI がない"
      else "" end' <<<"$batch_pr" 2>/dev/null)" || deny "PR #$batch_n の情報が読めないため止めた。$BATCH_MERGE_MSG"
  [ -z "$reason" ] || deny "PR #$batch_n はマージできない：$reason。$BATCH_MERGE_MSG"
}

# 向き先が batch/ の PR は batch_merge_gate、それ以外は merge_gate（マージの関門）で判断する
if [ "$GH_MERGE" = 1 ] || has '(^|[;&|(`[:space:]])gh[[:space:]]+pr[[:space:]]+merge'; then
  if is_batch_merge; then
    batch_merge_gate
  else
    merge_gate
  fi
fi

# ---- git commit：コードレビュー役が見終わった差分だけを commit させる ----
# 何が commit されるかを、動かす前に言い切れる形（git add を済ませてから、commit だけを単独で）に限る
commit_form() { # commit_form ： PA（commit の引数）を見て、FORM に --staged か --amend を入れる。言い切れない形なら失敗
  local i j w c
  FORM=--staged
  for ((i = 0; i < ${#PA[@]}; i++)); do
    w="${PA[i]}"
    case "$w" in
      --amend) FORM=--amend ;;
      --message | --file | --author | --date | --template | --reuse-message | --reedit-message | --fixup | --squash | --trailer | --cleanup) i=$((i + 1)) ;;
      --message=* | --file=* | --author=* | --date=* | --template=* | --reuse-message=* | --reedit-message=* | --fixup=* | --squash=* | --trailer=* | --cleanup=*) ;;
      --edit | --no-edit | --signoff | --no-signoff | --allow-empty | --allow-empty-message | --quiet | --verbose | --dry-run | --short | --status | --no-status | --reset-author | --gpg-sign | --gpg-sign=* | --no-gpg-sign) ;;
      --*) return 1 ;; # --all・--patch・--only など（省略形も）、何が入るかを変えるもの
      -*)
        for ((j = 1; j < ${#w}; j++)); do
          c="${w:j:1}"
          case "$c" in
            a | p | i | o) return 1 ;;
            m | F | C | c | t) [ $((j + 1)) -lt "${#w}" ] || i=$((i + 1)); break ;;
            S | u) break ;;
          esac
        done ;;
      *) return 1 ;; # ファイルの名前・リダイレクト
    esac
  done
}
COMMIT_MSG='このリポジトリでは、commit の前にコードレビュー役が差分を見る。先に git add を済ませ、git commit だけを単独で流すこと（-a・ファイルの名前・リダイレクト・変数・環境変数・ほかのコマンドとのつなぎは使わない。長いメッセージは、ファイルに書いて -F で渡す）'
# 展開で別のことが動く形がないか。"$(cat <<'EOF' … EOF)" でメッセージを渡す形だけは、中が動かないので認める
# COMMIT_TEXT に、その本文を除いたコマンドを入れる
commit_static() {
  local s="$raw_cmd" pre tag body
  COMMIT_TEXT="$cmd"
  if [[ "$s" == *"\$(cat <<'"* ]]; then
    pre="${s%%\$(cat <<\'*}"; body="${s#"$pre"\$(cat <<\'}"
    tag="${body%%\'*}"
    [[ "$tag" =~ ^[A-Za-z_]+$ ]] || return 1
    body="${body#*$'\n'}"
    # 目印だけの行が最初に出た所で終わる。その後ろは ) から始まる
    [[ $'\n'"$body" == *$'\n'"$tag"$'\n'* ]] || return 1
    body=$'\n'"$body"; body="${body#*$'\n'"$tag"$'\n'}"
    s="$pre$body"
    COMMIT_TEXT="$(printf '%s' "$s" | tr -d "\"'\\\\" | strip_cmd_paths | strip_git_globals)"
  fi
  case "$s" in *[\$\`]*) return 1 ;; esac
  tokenize "$raw_cmd"; [ "$T_GLOB" = 0 ]
}
commit_dirs() { # commit の行き先になりうるフォルダ
  printf '%s\n' "${CM_DIR[@]}"
  for i in "${!CM_EXACT[@]}"; do if [ "${CM_EXACT[i]}" = 0 ]; then printf '%s\n' "$cwd" "${TGT_SEEN[@]}"; fi; done
}
cm_static=1; commit_static || cm_static=0
n1="$(printf '%s' "$COMMIT_TEXT" | grep -Eo 'git[[:space:]]+commit([[:space:];&|()<>]|$)' | wc -l || true)"
if [ "${#CM_DIR[@]}" -gt 0 ] || [ "$n1" -gt 0 ]; then
  while IFS= read -r d; do
    [ -n "$d" ] && [ -d "$d" ] && review_repo "$d" || continue
    JD="$d"
    in_automation_list "$(target_repo push "")" || continue
    if [ -e "$(git -C "$d" rev-parse --path-format=absolute --git-path MERGE_HEAD)" ]; then continue; fi # 取り込みの結果は、push の前と PR で見る
    # 見つけた commit が 1 つで、それだけのコマンドか（timeout・bash -c などの中の commit は、単語に分けても見つからない）
    if [ "${#CM_DIR[@]}" -ne 1 ] || [ "$n1" -gt 1 ] || [ "${CM_ODD[0]}" = 1 ] || [ "${CM_EXACT[0]}" = 0 ] || [ $((SEG_NO - CD_COUNT)) -ne 1 ] \
      || has '(^|[;&|(`[:space:]])GIT_[A-Z_0-9]+=' || [ "$cm_static" = 0 ]; then
      deny "$COMMIT_MSG"
    fi
    PA=(); IFS=$'\x1f' read -r -d '' -a PA <<<"${CM_ARGS[0]}" || true
    [ "${#PA[@]}" -eq 0 ] || [ "${PA[-1]}" != $'\n' ] || unset 'PA[-1]'
    commit_form || deny "$COMMIT_MSG"
    review_check code "$d" "$FORM"
  done < <({ commit_dirs; [ "$n1" -le "${#CM_DIR[@]}" ] || printf '%s\n' "$cwd"; } | sort -u)
fi

# ---- git push ----
WORD='[A-Za-z0-9._/:@=-]+'
# 文字として出てくる push を数える。後ろを空白だけにすると、git push>/dev/null のようにくっついた形を数え落とす。
# 「cat … <<'EOF'」の本文は動かないので、そこに書いた `git push`（Markdown の書き方）は数えない
doc_push_count() { # 引用符付きの目印で cat に渡すヒアドキュメントの本文にある `git push` の数
  local line tag="" c=0 re='(^|[[:space:];&(])cat([[:space:]][^|;&<]*)?<<-?[[:space:]]*(["'"'"'])([A-Za-z_]+)["'"'"']([^|<]*)$'
  while IFS= read -r line; do
    if [ -n "$tag" ]; then
      if [ "${line//$'\t'/}" = "$tag" ]; then tag=""; continue; fi
      while [[ "$line" == *'`git push`'* ]]; do c=$((c + 1)); line="${line#*\`git push\`}"; done
    elif [[ "$line" =~ $re ]]; then tag="${BASH_REMATCH[4]}"; fi
  done <<<"$raw_cmd"
  printf '%s' "$c"
}
push_count() { # push_count <コマンド>
  grep -Eo 'git[[:space:]]+push([][:space:];&|()<>`]|$)' <<<"$1" | wc -l || true
}
n1=0; n2=0
case "$flat" in *git*push*)
  x="$(doc_push_count)"
  n1=$(($(push_count "$cmd") - x)); n2=$(($(push_count "$cmd2") - x)) ;;
esac
PLAIN_PUSH_RE="^(cd $WORD && )?git( -C $WORD)? push( $WORD)*\$"
if [ "${#PU_DIR[@]}" -gt 0 ] || { [ "$n1" -gt 0 ] || [ "$n2" -gt 0 ]; }; then
  set +e
  if [ "${#PU_DIR[@]}" -gt 0 ] && [ -n "$MIX_DENY" ]; then
    deny "git push と同じコマンドの中で、ブランチや push 先の設定を変えうる操作（$MIX_DENY）をしているため止めた。push の行き先を確かめられない。先にそれだけを流し、git push は別のコマンドで流すこと"
  fi
  [ -z "$MIX_DENY$MIX_ASK" ] || ask_later "git push と一緒に、ブランチや設定を変えないと言い切れないもの（${MIX_DENY:-$MIX_ASK}）を流している。push 先とブランチが正しいかを確かめてから許可すること（git push だけを別に流せば、この確認は出ない）"
  # git は環境変数でも、リポジトリ・設定・push 先を変えられる
  if has '(^|[;&|(`[:space:]])GIT_(DIR|WORK_TREE|COMMON_DIR|CONFIG[A-Z0-9_]*)='; then
    deny "git push の行き先を環境変数（GIT_DIR / GIT_CONFIG など）で変えるのは禁止。git -C <パス> を使うこと"
  fi
  if has '(^|[;&|(`[:space:]])[A-Za-z_][A-Za-z0-9_]*='; then
    ask_later "git push と一緒に環境変数を変えている。push 先とブランチが正しいかを確かめてから許可すること"
  fi
  for i in "${!PU_DIR[@]}"; do
    PA=(); IFS=$'\x1f' read -r -d '' -a PA <<<"${PU_ARGS[i]}"
    # <<< が末尾に足す改行だけの単語を除く
    [ "${#PA[@]}" -eq 0 ] || [ "${PA[-1]}" != $'\n' ] || unset 'PA[-1]'
    [ "${PU_BAD[i]}" = 0 ] || deny "git -C / cd の先が ~ や変数を含み展開できないため、push の行き先を確かめられない。パスを展開して書くこと。$PROTECT_MSG"
    if [ "${PU_EXACT[i]}" != 1 ]; then
      judge_push "$cwd" "${PU_ODD[i]}"
      while IFS= read -r x; do
        if [ -n "$x" ] && git -C "$x" rev-parse --git-dir >/dev/null 2>&1; then judge_push "$x" "${PU_ODD[i]}"; fi
      done <<<"${PU_OTHERS[i]}"
    fi
    judge_push "${PU_DIR[i]}" "${PU_ODD[i]}"
  done
  # 単語に分けて見つけた数より、文字として出てくる数が多い：bash -c "…"・$(…)・xargs などの中にある push。
  # どこで何を push するかを読めないので、今いるフォルダで確かめたうえで、必ず確認を出す
  if [ "$n1" -gt "${#PU_DIR[@]}" ] || [ "$n2" -gt "${#PU_DIR[@]}" ] || grep -Eq -- "$OPAQUE_TARGET_RE" <<<"$flat"; then
    PA=()
    judge_push "$cwd" 1
  fi
  set -e
fi

# gh pr の行き先のフォルダを決める。cd の先を言い切れないときは確認を出す
pr_dir() { # pr_dir <サブコマンド>...
  local i s
  JD="$cwd"
  for i in "${!GH_SUB[@]}"; do
    for s in "$@"; do
      if [ "${GH_SUB[i]}" = "$s" ]; then
        JD="${GH_DIR[i]}"
        [ "${GH_EXACT[i]}" = 1 ] || ask_later "gh pr $s の行き先のフォルダを、cd のあとで言い切れない。相手のリポジトリが正しいかを確かめてから許可すること"
      fi
    done
  done
}

if has '(^|[;&|(`[:space:]])gh[[:space:]]+pr[[:space:]]+(create|new)([^[:alnum:]_-]|$)'; then
  pr_target="$(printf '%s' "$cmd" | grep -Eo -- '(-R|--repo)([[:space:]]+|=)[^[:space:];&|]+' | head -1 | sed -E 's/^(-R|--repo)([[:space:]]+|=)//' || true)"
  set +e
  pr_dir create new
  pr_repo="$(target_repo pr "$pr_target")"
  if in_automation_list "$pr_repo"; then
    protect_check pr "$pr_target" auto
    if ! is_auto_pr_create "$pr_repo"; then
      ask_later "自動化の対象のリポジトリだが、確認なしで通すのは、向き先（--base）に develop・main・batch/〜 を明示した gh pr create を 1 つだけ実行する形。PR の向き先が正しいかを確かめてから許可すること"
    elif [ -z "$ASK_LATER" ] && simple_cmd && pr_args_ok create; then
      allow "自動化の対象のリポジトリ（$pr_repo）の PR 作成"
    fi
  else
    protect_check pr "$pr_target"
    ask_later "gh pr create の前の確認（自動化の対象外のリポジトリ）。PR の向き先が正しいかを確かめてから許可すること"
  fi
  set -e
fi

# PR へのコメント・PR の説明の変更・下書きの解除：自動化の対象のリポジトリでは確認なし、ほかは確認を出す（権限ルールの ask の代わり）
if has '(^|[;&|(`[:space:]])gh[[:space:]]+([^;&|]*[[:space:]])?((issue|pr)[[:space:]]+edit([[:space:]][^;&|]*)?[[:space:]]--remove-label|label[[:space:]]+(delete|edit|clone))([^[:alnum:]_-]|$)'; then
  ask_later "ラベルを外す・消す前の確認。hold のラベルは、ユーザーが Claude のマージを止める印なので、外してよいかを確かめること"
fi
if has '(^|[;&|(`[:space:]])gh[[:space:]]+([^;&|]*[[:space:]])?pr[[:space:]]+(comment|edit|ready)([^[:alnum:]_-]|$)'; then
  pr_sub="$(printf '%s' "$raw_cmd" | sed -nE 's/^gh pr (comment|edit|ready) .*/\1/p')"
  set +e
  pr_dir comment edit ready
  pr_repo="$(target_repo pr "")"
  if has 'https?://|[[:space:]](-R|--repo)'; then
    ask_later "PR へのコメント・変更の前の確認（相手のリポジトリを指定している）。書き込む先が正しいかを確かめてから許可すること"
  elif ! in_automation_list "$pr_repo"; then
    ask_later "PR へのコメント・変更の前の確認（自動化の対象外のリポジトリ）。書き込む先と中身が正しいかを確かめてから許可すること"
  elif [ -z "$ASK_LATER" ] && simple_cmd && [ -n "$pr_sub" ] && pr_args_ok "$pr_sub"; then
    allow "自動化の対象のリポジトリ（$pr_repo）の PR への書き込み"
  fi
  set -e
fi

if has 'xargs[[:space:]]([^;&|]*[[:space:]])?gh[[:space:]]+(api([[:space:]]|$)|pr[[:space:]]+[^[:alpha:][:space:]])' || has 'xargs[[:space:]]([^;&|]*[[:space:]])?(git|gh([[:space:]]+(pr|api))?)[[:space:]]*($|[;&|)`])'; then
  ask_later "xargs で git / gh のサブコマンドや引数を渡していて、何をするか確かめられない。中身を確かめてから許可すること"
fi
if has '(^|[;&|(`[:space:]])gh[[:space:]]+pr[[:space:]]+update-branch([^[:alnum:]_-]|$)'; then
  ask_later "gh pr update-branch は、PR の元のブランチをリモートで書き換える。元が main / develop でないことを確かめてから許可すること"
fi

[ -z "$ASK_LATER" ] || ask "$ASK_LATER"
# push だけの決まった形なら、確認の画面も出さない
if [ "${#PU_DIR[@]}" -eq 1 ] && [[ "$raw_cmd" =~ $PLAIN_PUSH_RE ]] \
  && [ "$(jq -r '.tool_input.dangerouslyDisableSandbox // false' <<<"$input")" = false ]; then
  allow "自動化の対象のリポジトリの、main / develop のほかへの push"
fi

exit 0
