#!/usr/bin/env bash
# Claude Code PreToolUse フック（ユーザー全体用）: 危険な Bash コマンドを実行前に止める。
# 権限ルール（settings.json）はコマンドの先頭しか見ないため、
# && や | でつないだ途中に紛れた危険な操作をここで正規表現で検出する。
# あわせて、main / develop への直接の push・commit を止める（ブランチ運用の保護）。
# push / PR 作成の前には、GitHub 側の保護が有効かを check-remote-protection.sh で確かめる。
# push・PR 作成・PR のマージの最終判断もここで行う（権限ルールの ask / deny には入れていない）：
#   - 自動化の対象のリポジトリ（automation-repos.txt）では、作業ブランチの push と PR 作成を確認なしで通し、
#     条件を満たす develop 向けの PR だけ、Claude のマージを許す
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

# 判定の前にコマンドを正規化する（すり抜けへの備え。docs/design.md の 6.11）
#   flat: 引用符・バックスラッシュとコマンドのパスを取り除く  "gh" / g''h / /usr/bin/gh → gh
#   cmd : さらに git の全体オプションを取り除く  git -C dir / -c x=y / --no-pager push → git push
#   cmd2: 引用符の中・バックスラッシュの後の空白と ; & | を _ にしてから、cmd と同じ正規化をしたもの。
#         git -C "/a b" push -f や git -c "x=a b" push -f は、cmd だと「git b push -f」になり
#         push の判定をすり抜けるため、cmd2 でも判定する（has は cmd と cmd2 のどちらかに当たれば当たる）。
#         cmd は残すので、引用符の中に書いた危険な操作（bash -c "sudo …" など）はこれまでどおり止まる
strip_git_globals() {
  sed -E -e ':a' \
    -e 's/(^|[;&|(`[:space:]])git[[:space:]]+(-[Cc][[:space:]]*[^[:space:];&|]+|--(git-dir|work-tree|namespace|config-env)([[:space:]]+|=)[^[:space:];&|]+|--[a-z-]+(=[^[:space:];&|]*)?|-[pP])([[:space:]]|$)/\1git\6/' \
    -e 'ta'
}
strip_cmd_paths() { sed -E 's#(^|[;&|(`[:space:]])[^[:space:];&|(`]*/(gh|git)([[:space:];&|)`]|$)#\1\2\3#g'; }
glue_quoted() { # 引用符の中とバックスラッシュの後の空白・区切りを _ にして、引用符とバックスラッシュを取り除く
  local s="$1" n=${#1} i=0 c q="" out=""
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

has() { printf '%s' "$cmd" | grep -Eq -- "$1" || printf '%s' "$cmd2" | grep -Eq -- "$1"; }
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
check 'git[[:space:]][^;&|]*--no-verify' '--no-verify（git のフックを飛ばす）は禁止'
check 'git[[:space:]]+commit[[:space:]]([^;&|]*[[:space:]])?-n([[:space:]]|$)' 'git commit -n（git のフックを飛ばす）は禁止'

# git restore .（--staged だけなら取り消しではないので許可）
if has 'git[[:space:]]+restore[[:space:]]([^;&|]*[[:space:]])?\.(/)?([[:space:]]|$)'; then
  if ! has 'git[[:space:]]+restore[[:space:]][^;&|]*(--staged|-S)([[:space:]]|$)' \
     || has 'git[[:space:]]+restore[[:space:]][^;&|]*(--worktree|-W)([[:space:]]|$)'; then
    deny 'git restore .（作業中の変更をすべて捨てる）は禁止'
  fi
fi

# git のフックの場所（core.hooksPath）は .githooks 以外にさせない（git -c で渡すものも見るため、flat で調べる）
if printf '%s' "$flat" | grep -Eqi -- 'core\.hookspath'; then
  if ! printf '%s' "$flat" | grep -Eq -- '^git[[:space:]]+config[[:space:]]+(--local[[:space:]]+)?core\.hooksPath[[:space:]]+\.githooks[[:space:]]*$'; then
    deny 'core.hooksPath の変更は禁止（設定できるのは git config core.hooksPath .githooks だけ）'
  fi
fi

# ---- GitHub ----
# gh pr merge は、下の batch_merge_gate（向き先が batch/ の PR）か merge_gate（自動化の対象のリポジトリの develop 向け）で判断する。どちらにも当たらなければ止める
check '(^|[;&|(`[:space:]])gh[[:space:]]+repo[[:space:]]+(delete|edit)' 'リポジトリの削除・設定変更（公開範囲など）は禁止'
check '(^|[;&|(`[:space:]])gh[[:space:]]+api[[:space:]][^;&|]*(rulesets|protection)' 'ブランチ保護の設定変更はユーザーが行う'
check '(^|[;&|(`[:space:]])gh[[:space:]]+ruleset([[:space:]]|$)' 'ブランチ保護（ruleset）の操作はユーザーが行う'
check '(^|[;&|(`[:space:]])gh[[:space:]]+auth[[:space:]]+(token|login|logout|refresh|switch|setup-git)([^[:alnum:]_-]|$)' 'gh のログイン情報の表示・変更は禁止'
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
check 'git[[:space:]]+remote[[:space:]]+(add|set-url|rename)([[:space:]]|$)' 'push 先（リモート）の追加・変更はユーザーが行う'
check 'git[[:space:]]+config[[:space:]][^;&|]*(credential|[Ii]nstead[Oo]f|remote\.[^[:space:]]+\.(push)?url)' 'git の認証情報・push 先の URL の設定は禁止'
# git -c / --config-env で渡す設定は、正規化で消える前の flat で調べる
if printf '%s' "$flat" | grep -Eqi -- 'git[[:space:]]+([^;&|]*[[:space:]])?(-c|--config-env)([[:space:]]+|=)?[^[:space:];&|]*(credential|insteadof|\.(push)?url=)'; then
  deny 'git -c での認証情報・push 先の URL の指定は禁止'
fi
check '(^|[;&|(`[:space:]])([^[:space:];&|(`]*/)?secret-tool[[:space:]]+(lookup|search|store|clear|lock|unlock)([^[:alnum:]_-]|$)' 'キーリングの秘密の読み書き（secret-tool）はユーザーが行う'
check '(^|[;&|(`[:space:]])(GH_CONFIG_DIR|GH_TOKEN|GITHUB_TOKEN|GH_ENTERPRISE_TOKEN|GITHUB_ENTERPRISE_TOKEN)=' 'gh を別のログインやトークンで動かす指定は禁止'
check '(^|[;&|(`[:space:]])((ba|z|da)?sh|source|exec|\.)[[:space:]]+([^;&|]*[[:space:]])?[^[:space:];&|]*(github-setup|protect-existing-repos)\.sh' 'GitHub のセットアップスクリプトはユーザーが自分のターミナルで実行する'
check '(^|[;&|(`])[[:space:]]*[^[:space:];&|]*(github-setup|protect-existing-repos)\.sh' 'GitHub のセットアップスクリプトはユーザーが自分のターミナルで実行する'

# gh api の書き込み（GET / HEAD 以外）。-f / -F / --input で値を渡すと、gh は自動で POST にする
api_seg="$(printf '%s' "$cmd" | grep -Eo '(^|[;&|(`[:space:]])gh[[:space:]]+api([[:space:]][^;&|]*)?' || true)"
if [ -n "$api_seg" ]; then
  methods="$(printf '%s' "$api_seg" | grep -Eo -- '(-X|--method)([[:space:]]+|=)?[A-Za-z]+' | sed -E 's/^(-X|--method)([[:space:]]+|=)?//' | tr '[:lower:]' '[:upper:]' || true)"
  if printf '%s\n' "$methods" | grep -Evq '^(GET|HEAD|)$'; then
    deny 'gh api の書き込み（GET 以外）は禁止'
  fi
  if [ -z "$methods" ] && printf '%s' "$api_seg" | grep -Eq -- '[[:space:]](-[fF]|--field|--raw-field|--input)([[:space:]=]|[^[:space:]]|$)'; then
    deny 'gh api の書き込み（-f / -F / --input で値を渡すと POST になる）は禁止。読み取りなら -X GET を付ける'
  fi
fi

# ---- 秘密情報 ----
check '(cat|less|more|head|tail|bat|grep|cp|scp|curl|source|base64|xxd)[[:space:]].*\.env([[:space:]]|$|\.[a-z]+)' '.env の読み取り・送信は禁止'
check '(cat|less|more|head|tail|bat|grep|cp|scp|curl|base64|xxd|tar|zip)[[:space:]][^;&|]*(\.ssh/|\.gnupg/|\.aws/|\.azure/|\.kube/|\.git-credentials|\.config/gh/|\.claude/\.credentials|\.npmrc|\.pypirc|\.docker/config|\.local/share/keyrings)' '認証情報の読み取りは禁止'
check '(~|\$HOME)/\.ssh|/\.ssh/id_' 'SSH 鍵へのアクセスは禁止'

# ---- ブランチ運用: main / develop には直接 push・commit・取り込みをしない ----
PROTECT_MSG='main / develop には直接変更しない。develop から作業ブランチ（feature/〜, fix/〜, docs/〜）を切り、develop への PR を作ること。マージはユーザーが行う（自動化の対象のリポジトリで条件を満たす develop 向けの PR と、条件を満たす batch/ 向けの PR を除く）'

check 'git[[:space:]]+push[[:space:]]([^;&|]*)([[:space:]:]|refs/heads/)(main|develop)([[:space:]]|$)' "main / develop への push は禁止。$PROTECT_MSG"

# remote が 1 つもないリポジトリ（GitHub に上げない学習用など）では、main / develop への
# commit と取り込み（merge / cherry-pick / revert / am / rebase）を許す。push は許さない。
# git remote が失敗したときと、コマンドが別のリポジトリを指しうる形（--git-dir / --work-tree / GIT_DIR など、
# bash -c / eval / xargs / find -exec の中の git）では、対象を確かめられないので例外にしない（今までどおり止める）
OPAQUE_TARGET_RE='--git-dir|--work-tree|GIT_(DIR|WORK_TREE|COMMON_DIR)=|(^|[;&|(`])[[:space:]]*([^;&|]*[[:space:]/])?((ba|z|da|fi)?sh[[:space:]]+([^;&|]*[[:space:]])?-[a-z]*c|xargs)[[:space:]]|(^|[;&|(`])[[:space:]]*eval[[:space:]]|-exec(dir)?[[:space:]]'
no_remote() { # no_remote <フォルダ>
  local out
  if printf '%s' "$flat" | grep -Eq -- "$OPAQUE_TARGET_RE"; then return 1; fi
  out="$(git -C "$1" remote 2>/dev/null)" || return 1
  [ -z "$out" ]
}

branch=""
if git -C "$cwd" rev-parse --git-dir >/dev/null 2>&1; then
  branch="$(git -C "$cwd" symbolic-ref --short -q HEAD 2>/dev/null || true)"
fi
if [ "$branch" = "main" ] || [ "$branch" = "develop" ]; then
  if has 'git[[:space:]]+push([[:space:]]|$)'; then
    deny "いま $branch ブランチにいるため push は禁止。$PROTECT_MSG"
  fi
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

# raw_cmd を単語に分ける。TOKS に単語、TBAD に「展開できないもの（$ ` ~ を含む）か」を入れる。
# ; & | ( ) と改行は区切り（";"、TBAD は S）にする
tokenize() {
  local s="$1" n=${#1} i=0 c cur="" has=0 bad=0 q=""
  TOKS=(); TBAD=()
  while [ "$i" -lt "$n" ]; do
    c="${s:i:1}"
    if [ "$q" = "'" ]; then
      if [ "$c" = "'" ]; then q=""; else cur+="$c"; fi
    elif [ "$q" = '"' ]; then
      case "$c" in
        '"') q="" ;;
        '\') i=$((i + 1)); cur+="${s:i:1}" ;;
        '$' | '`') bad=1; cur+="$c" ;;
        *) cur+="$c" ;;
      esac
    else
      case "$c" in
        "'" | '"') q="$c"; has=1 ;;
        '\') i=$((i + 1)); [ "${s:i:1}" = $'\n' ] || { cur+="${s:i:1}"; has=1; } ;;
        ' ' | $'\t')
          if [ "$has" = 1 ]; then TOKS+=("$cur"); TBAD+=("$bad"); fi
          cur=""; has=0; bad=0 ;;
        $'\n' | ';' | '&' | '|' | '(' | ')')
          if [ "$has" = 1 ]; then TOKS+=("$cur"); TBAD+=("$bad"); fi
          cur=""; has=0; bad=0
          TOKS+=(";"); TBAD+=(S) ;;
        '$' | '`') bad=1; cur+="$c"; has=1 ;;
        '~') [ "$has" = 1 ] || bad=1; cur+="$c"; has=1 ;;
        *) cur+="$c"; has=1 ;;
      esac
    fi
    i=$((i + 1))
  done
  if [ "$has" = 1 ]; then TOKS+=("$cur"); TBAD+=("$bad"); fi
}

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
  b="$(git -C "$d" symbolic-ref --short -q HEAD 2>/dev/null || true)"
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
check_segment() {
  local -a w=("${SEG_W[@]}") f=("${SEG_F[@]}")
  local n=${#w[@]} k=0 base d u moved sub
  # 前に付く VAR=x や command / env などは読み飛ばす
  while [ "$k" -lt "$n" ]; do
    case "${w[k]}" in
      command | builtin | env | exec | nice | nohup | time | '{' | '}' | '!' | then | do | else | if | while | until) k=$((k + 1)) ;;
      *) if [[ "${w[k]}" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then k=$((k + 1)); else break; fi ;;
    esac
  done
  [ "$k" -lt "$n" ] || return 0
  base="${w[k]##*/}"
  case "$base" in
    cd | pushd)
      k=$((k + 1))
      while [ "$k" -lt "$n" ] && [[ "${w[k]}" =~ ^-[LPe@]+$ ]]; do k=$((k + 1)); done
      TGT_MOVED=1
      if [ "$k" -ge "$n" ]; then TGT_DIR="${HOME:-/}"; TGT_BAD=0; return 0; fi
      if [ "${f[k]}" = 1 ] || [ "${w[k]}" = "-" ]; then TGT_BAD=1; TGT_SHOWN="${w[k]}"; return 0; fi
      case "${w[k]}" in /*) TGT_BAD=0 ;; esac
      TGT_DIR="$(resolve_dir "$TGT_DIR" "${w[k]}")"; TGT_SHOWN="${w[k]}"
      ;;
    git)
      d="$TGT_DIR"; u="$TGT_BAD"; moved="$TGT_MOVED"; shown="${TGT_SHOWN:-$d}"; sub=""
      k=$((k + 1))
      while [ "$k" -lt "$n" ]; do
        case "${w[k]}" in
          -C)
            k=$((k + 1)); moved=1; shown="${w[k]:-}"
            if [ "${f[k]:-0}" = 1 ]; then u=1; else
              case "${w[k]:-}" in /*) u=0 ;; esac
              d="$(resolve_dir "$d" "${w[k]:-}")"
            fi ;;
          -C?*)
            moved=1; shown="${w[k]#-C}"
            if [ "${f[k]}" = 1 ]; then u=1; else
              case "$shown" in /*) u=0 ;; esac
              d="$(resolve_dir "$d" "$shown")"
            fi ;;
          -c | --git-dir | --work-tree | --namespace | --config-env | --super-prefix) k=$((k + 1)) ;;
          -*) ;;
          *) sub="${w[k]}"; break ;;
        esac
        k=$((k + 1))
      done
      if [ "$moved" = 1 ] && [[ "$sub" =~ $TARGET_SUB_RE ]]; then
        guard_target "$d" "$u" "$sub" "$shown"
      fi
      ;;
  esac
}

# 引用符で囲んだ空白入りのパス（git -C "/a b" commit）は正規化した cmd では読めないので、
# git を含むコマンドはすべて単語に分けて調べる
if printf '%s' "$flat" | grep -Eq '(^|[^[:alnum:]_.-])git([^[:alnum:]_.-]|$)'; then
  tokenize "$raw_cmd"
  SEG_W=(); SEG_F=(); TGT_SHOWN=""
  for idx in "${!TOKS[@]}"; do
    if [ "${TBAD[idx]}" = S ]; then
      [ "${#SEG_W[@]}" -eq 0 ] || check_segment
      SEG_W=(); SEG_F=()
    else
      SEG_W+=("${TOKS[idx]}"); SEG_F+=("${TBAD[idx]}")
    fi
  done
  [ "${#SEG_W[@]}" -eq 0 ] || check_segment
fi

# ---- GitHub 側の保護の確認: push / PR 作成の前に、main / develop の保護が有効かを確かめる ----
PROTECT_HOWTO='ユーザーに次を頼むこと：GitHub の Settings → Rules → Rulesets で、main と develop に「Restrict deletions」「Require a pull request before merging」「Block force pushes」をかけ、Enforcement を Active、Bypass list を空にする（.github/rulesets/protect-main-develop.json を「Import a ruleset」で読み込める）'
checker="$(dirname "${BASH_SOURCE[0]}")/check-remote-protection.sh"

protect_check() { # protect_check <push|pr> [リモート名 | URL | owner/repo] [auto]
  local out rc
  [ -f "$checker" ] || deny "GitHub 側の保護を確認できないため止めた（$checker がない）。ユーザーに状況を伝え、どうするか聞くこと"
  out="$(bash "$checker" "$cwd" "$1" "${2:-}")"
  rc=$?
  case $rc in
    0) ;;
    1) deny "GitHub 側の保護が足りないため止めた：$out。$PROTECT_HOWTO" ;;
    # 自動化の対象（auto）は、Private で GitHub 側の保護がないことを承知で一覧に入れているので、確認を出さない
    3) [ "${3:-}" = auto ] || ask "$out。GitHub 側では止まらないので、push 先・PR の向き先が main / develop でないことを確かめてから許可すること" ;;
    *) deny "GitHub 側の保護を確認できないため止めた：${out:-原因不明}。ユーザーに状況を伝え、どうするか聞くこと" ;;
  esac
}

# ---- 自動化の対象リポジトリ ----
# automation-repos.txt（このフックと同じフォルダ。1 行に owner/repo。# から後と空行は無視。大文字・小文字は区別しない）
# に書いたリポジトリだけが対象。一覧の編集は権限ルール（ask の Edit(~/.claude/hooks/**)）で確認が出るので、
# Claude が勝手に対象を増やせない。
AUTOMATION_LIST="$(dirname "${BASH_SOURCE[0]}")/automation-repos.txt"
WORK_BRANCH_RE='^(feature|fix|docs)/[A-Za-z0-9._/-]+$'
MERGE_MSG='PR のマージはユーザーが行う。Claude がマージできるのは、自動化の対象のリポジトリで条件を満たす develop 向けの PR と、条件を満たす batch/ 向けの PR だけ'
# マージにユーザーの確認が要るファイル：CI・安全設定と、品質チェックの設定（どれも CI を甘くできる）
REVIEW_PATHS_RE='^(\.github|\.claude|\.githooks)/|^CLAUDE\.md$|(^|/)(eslint\.config\.[^/]+|tsconfig[^/]*\.json|vitest\.config\.[^/]+|playwright\.config\.[^/]+|\.prettierrc[^/]*)$'
# ここにあるファイルを消す（外へ移す）PR も、ユーザーの確認が要る
TEST_DIRS_RE='^(test|tests|e2e)/'

in_automation_list() { # in_automation_list <owner/repo>
  [ -n "$1" ] && [ -f "$AUTOMATION_LIST" ] || return 1
  sed -e 's/#.*//' -e 's/[[:space:]]//g' "$AUTOMATION_LIST" | grep -v '^$' | grep -qixF -- "$1"
}

# push / PR の相手のリポジトリ（owner/repo）を、保護の確認と同じ決め方で出す。分からなければ空
target_repo() { # target_repo <push|pr> [リモート名 | URL | owner/repo]
  local out
  [ -f "$checker" ] || return 0
  if out="$(bash "$checker" "$cwd" "$1" "${2:-}" --repo-only 2>/dev/null)"; then printf '%s' "$out"; fi
}

# git push：自動化の対象で、今の作業ブランチを同じ名前で push する形だけ確認なしで通す
#   通す形: git push / git push [-u | --set-upstream] <リモート> [<今のブランチ名>]
is_auto_push() { # is_auto_push <owner/repo>
  local w remote_seen=0 ref_seen=0
  in_automation_list "$1" || return 1
  [[ "$branch" =~ $WORK_BRANCH_RE ]] || return 1
  # git push は 1 回だけ。git の全体オプション（-C など）を付けた形は対象外（どこで動くかを確かめられないため）
  [ "$(printf '%s' "$cmd" | grep -Eo 'git[[:space:]]+push([[:space:]]|$)' | wc -l)" -eq 1 ] || return 1
  printf '%s' "$flat" | grep -Eq '(^|[;&|(`[:space:]])git[[:space:]]+push([[:space:];&|)`]|$)' || return 1
  for w in "${words[@]:2}"; do
    case "$w" in
      -u | --set-upstream) ;;
      -*) return 1 ;;
      *)
        if [ "$remote_seen" -eq 0 ]; then
          remote_seen=1
        elif [ "$ref_seen" -eq 0 ] && [ "$w" = "$branch" ]; then
          ref_seen=1
        else
          return 1
        fi
        ;;
    esac
  done
}

# gh pr create：自動化の対象で、向き先（--base / -B）に develop か main を明示した形だけ確認なしで通す
is_auto_pr_create() { # is_auto_pr_create <owner/repo>
  local seg
  in_automation_list "$1" || return 1
  seg="$(printf '%s' "$cmd" | grep -Eo '(^|[;&|(`[:space:]])gh[[:space:]]+pr[[:space:]]+create([^;&|]*)')" || return 1
  [ "$(printf '%s\n' "$seg" | wc -l)" -eq 1 ] || return 1
  printf '%s' "$seg" | grep -Eq -- '[[:space:]](--base|-B)([[:space:]]+|=)(develop|main)([[:space:]]|$)'
}

gh_get() { timeout 8 gh api "$@" 2>/dev/null; } # GitHub への問い合わせ（読み取りだけ）

# package.json の scripts（キーを並べ替えた JSON）。ref はコミットかブランチ
pkg_scripts() { # pkg_scripts <owner/repo> <ref>
  gh_get "repos/$1/contents/package.json?ref=$2" | jq -r '.content' | base64 -d | jq -cS '.scripts // {}'
}

# gh pr merge：自動化の対象で、次をすべて満たすときだけ通す。1 つでも満たさない・確かめられないときは止める
#   1. 形が「gh pr merge <番号> --squash --delete-branch --match-head-commit <40 桁の SHA>」だけ
#   2. 向き先が develop。元は同じリポジトリの作業ブランチ（feature/・fix/・docs/）。開いていて、下書きでない
#   3. PR の先頭のコミットが指定の SHA と同じ（確かめたあとの push を取り込まない）
#   4. その SHA の GitHub Actions の実行が 1 つ以上あり、全部が完了・成功（skipped と neutral は可）
#   5. develop より遅れていない（develop の最新を含む）
#   6. ユーザーが見るファイル（REVIEW_PATHS_RE、テストの削除、package.json の scripts）を変えていない
merge_gate() {
  local repo n sha pr runs cmp files reason bad head_scripts base_scripts
  local re='^[[:space:]]*gh[[:space:]]+pr[[:space:]]+merge[[:space:]]+([0-9]+)[[:space:]]+--squash[[:space:]]+--delete-branch[[:space:]]+--match-head-commit[[:space:]]+([0-9a-f]{40})[[:space:]]*$'

  repo="$(target_repo pr "")"
  in_automation_list "$repo" || deny "$MERGE_MSG（このリポジトリでは gh pr merge は禁止）"
  [[ "$flat" =~ $re ]] \
    || deny "gh pr merge は「gh pr merge <番号> --squash --delete-branch --match-head-commit <40 桁の SHA>」の形だけ使える（ほかのコマンドとつながない。--admin・--auto・-R は使わない）"
  n="${BASH_REMATCH[1]}"
  sha="${BASH_REMATCH[2]}"

  pr="$(gh_get "repos/$repo/pulls/$n")" || deny "PR #$n の情報を GitHub から読めないため止めた。$MERGE_MSG"
  reason="$(jq -r --arg repo "$repo" --arg sha "$sha" '
    if .state != "open" then "PR が開いていない"
    elif .draft then "PR が下書き"
    elif .base.ref != "develop" then "向き先が develop ではない（\(.base.ref)）"
    elif (.head.ref | test("^(feature|fix|docs)/") | not) then "元のブランチが feature/・fix/・docs/ ではない（\(.head.ref)）"
    elif ((.head.repo.full_name // "") | ascii_downcase) != ($repo | ascii_downcase) then "ほかのリポジトリ（フォーク）からの PR"
    elif .head.sha != $sha then "PR の先頭のコミットが指定の SHA と違う（先頭は \(.head.sha)）"
    else "" end' <<<"$pr" 2>/dev/null)" || deny "PR #$n の情報が読めないため止めた。$MERGE_MSG"
  [ -z "$reason" ] || deny "PR #$n はマージできない：$reason。$MERGE_MSG"

  runs="$(gh_get "repos/$repo/actions/runs?head_sha=$sha&per_page=100")" \
    || deny "PR #$n の CI の結果を GitHub から読めないため止めた（gh のトークンに Actions の読み取りがあるか確かめる）"
  reason="$(jq -r '
    (.workflow_runs // []) as $r
    | if ($r | length) == 0 then "この SHA の CI（GitHub Actions）の実行が見つからない"
      elif any($r[]; .status != "completed") then "CI がまだ終わっていない"
      elif any($r[]; (.conclusion // "") as $c | ($c == "success" or $c == "skipped" or $c == "neutral") | not) then "CI が成功していない"
      elif ([$r[] | select(.conclusion == "success")] | length) == 0 then "成功した CI がない"
      else "" end' <<<"$runs" 2>/dev/null)" || deny "PR #$n の CI の結果が読めないため止めた"
  [ -z "$reason" ] || deny "PR #$n はマージできない：$reason"

  cmp="$(gh_get "repos/$repo/compare/develop...$sha")" || deny "PR #$n と develop の比較を GitHub から読めないため止めた"
  reason="$(jq -r '.behind_by // "?"' <<<"$cmp" 2>/dev/null)" || deny "PR #$n と develop の比較が読めないため止めた"
  [ "$reason" = 0 ] || deny "PR #$n はマージできない：develop より遅れている（${reason} コミット）。develop を取り込んで push し直すこと"

  files="$(gh_get "repos/$repo/pulls/$n/files?per_page=100" --paginate)" || deny "PR #$n の変更したファイルを GitHub から読めないため止めた"
  bad="$(jq -rs --arg review "$REVIEW_PATHS_RE" --arg tests "$TEST_DIRS_RE" '
    (add // [])[]
    | select(
        ([.filename, (.previous_filename // empty)] | any(test($review)))
        or (.status == "removed" and (.filename | test($tests)))
        or (.status == "renamed" and ((.previous_filename // "") | test($tests)) and (.filename | test($tests) | not))
      )
    | .filename' <<<"$files" 2>/dev/null)" || deny "PR #$n の変更したファイルが読めないため止めた"
  [ -z "$bad" ] || deny "PR #$n はユーザーが見る PR（CI・安全設定・品質チェックの設定を変える、またはテストを消す）：$(printf '%s\n' "$bad" | paste -sd ' ' -)。マージはユーザーが行う"

  if jq -es '(add // []) | any(.[]; .filename == "package.json")' <<<"$files" >/dev/null 2>&1; then
    head_scripts="$(pkg_scripts "$repo" "$sha")" || deny "PR #$n の package.json を GitHub から読めないため止めた"
    base_scripts="$(pkg_scripts "$repo" develop)" || deny "develop の package.json を GitHub から読めないため止めた"
    [ "$head_scripts" = "$base_scripts" ] || deny "PR #$n は package.json の scripts を変えているので、ユーザーが見る PR。マージはユーザーが行う"
  fi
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
# （merge_gate は自動化の対象のリポジトリかと、向き先が develop であることを GitHub から読み直して確かめるので、ここで読めなくても緩まない）。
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

# 向き先が batch/ の PR は batch_merge_gate、それ以外は merge_gate（自動化の対象のリポジトリの develop 向け）で判断する
if has '(^|[;&|(`[:space:]])gh[[:space:]]+pr[[:space:]]+merge'; then
  if is_batch_merge; then
    batch_merge_gate
  else
    merge_gate
  fi
fi

if has 'git[[:space:]]+push([[:space:]]|$)'; then
  # git push [オプション] [リモート] … の、最初のオプションでない語をリモートとみなす
  push_target=""
  read -ra words <<<"$(printf '%s\n%s' "$cmd" "$cmd2" | grep -Eo 'git[[:space:]]+push([[:space:]][^;&|]*)?' | head -1)"
  for w in "${words[@]:2}"; do
    case "$w" in -*) ;; *) push_target="$w"; break ;; esac
  done
  set +e
  push_repo="$(target_repo push "$push_target")"
  if in_automation_list "$push_repo"; then
    protect_check push "$push_target" auto
    is_auto_push "$push_repo" \
      || ask "自動化の対象のリポジトリだが、確認なしで通すのは「今の作業ブランチ（feature/・fix/・docs/）を同じ名前で push する」形だけ。push 先とブランチが正しいかを確かめてから許可すること"
  else
    protect_check push "$push_target"
    ask "git push の前の確認（自動化の対象外のリポジトリ）。push 先とブランチが正しいかを確かめてから許可すること"
  fi
  set -e
fi

if has '(^|[;&|(`[:space:]])gh[[:space:]]+pr[[:space:]]+create([^[:alnum:]_-]|$)'; then
  pr_target="$(printf '%s' "$cmd" | grep -Eo -- '(-R|--repo)([[:space:]]+|=)[^[:space:];&|]+' | head -1 | sed -E 's/^(-R|--repo)([[:space:]]+|=)//' || true)"
  set +e
  pr_repo="$(target_repo pr "$pr_target")"
  if in_automation_list "$pr_repo"; then
    protect_check pr "$pr_target" auto
    is_auto_pr_create "$pr_repo" \
      || ask "自動化の対象のリポジトリだが、確認なしで通すのは、向き先（--base）に develop か main を明示した gh pr create を 1 つだけ実行する形。PR の向き先が正しいかを確かめてから許可すること"
  else
    protect_check pr "$pr_target"
    ask "gh pr create の前の確認（自動化の対象外のリポジトリ）。PR の向き先が正しいかを確かめてから許可すること"
  fi
  set -e
fi

exit 0
