#!/usr/bin/env bash
# 自分の既存の Public リポジトリに、新しいプロジェクトと同じ設定を入れる。入れ済みのものは飛ばすので、何度実行してもよい。
#   - main / develop の保護（ruleset）がないものに、同じ ruleset（protect-main-develop）をかける
#     （どの PR でも ci-ok の結果を出す CI がないリポジトリでは、必須のチェックを外してかける。必須にすると、どの PR もマージできなくなるため）
#   - 保護はあるが、ci-ok が必須のチェックに入っていないものは、上書きせずに知らせる（GitHub の画面で足す）
#   - 「マージしたら元のブランチを自動で消す」（delete_branch_on_merge）がオフのものを、オンにする
# ユーザーが自分のターミナルで実行する（Claude には実行させない）。
#
# 使い方: bash ~/.claude/skills/new-project/scripts/protect-existing-repos.sh [--include-forks]
#   --include-forks: fork したリポジトリも対象にする（既定は対象外）
#
# Claude 用のトークンを「All repositories」にすると、保護のない古いリポジトリにも push できるようになる。
# その前に（または直後に）これを実行して、古いリポジトリにも GitHub 側の保護をかけておく。
# 管理用トークンは github-setup.sh と同じもの（キーリング）を使う。
# 設計は claude-project-template の docs/design.md の 6.10。

set -uo pipefail

if [ -n "${CLAUDECODE:-}" ]; then
  echo "このスクリプトは Claude Code の中からは実行できません。自分のターミナルで実行してください。" >&2
  exit 1
fi

# ---- 表示 ----
step() { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }
ok() { printf '  \033[32m✓\033[0m %s\n' "$*"; }
note() { printf '  \033[33m!\033[0m %s\n' "$*"; }
die() { printf '  \033[31m✗\033[0m %s\n' "$*" >&2; exit 1; }
pause() { read -r -p "  $1 [Enter で続ける / Ctrl+C で中止] " _ || die "入力がないため中止しました"; }

usage() {
  sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
}

include_forks=no
for a in "$@"; do
  case "$a" in
    --include-forks) include_forks=yes ;;
    -h|--help) usage ;;
    *) die "知らない引数です: $a（--include-forks / --help）" ;;
  esac
done

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ruleset_file="$script_dir/../template/.github/rulesets/protect-main-develop.json"
ruleset_name="protect-main-develop"
lib="$script_dir/ruleset-lib.sh"
[ -f "$lib" ] || die "$lib が見つかりません"
# shellcheck source=/dev/null
. "$lib"
REQUIRED=(pull_request non_fast_forward deletion)

# ---- 管理用トークン（キーリング）----
# admin_token は export しない。gh を呼ぶときだけ、その 1 回の呼び出しに渡す
admin_token=""
admin() { GH_TOKEN="$admin_token" gh "$@"; }
trap 'exit 130' INT TERM

# ============================================================
step "1. 前提の確認"
for c in gh jq secret-tool; do
  command -v "$c" >/dev/null 2>&1 || die "$c が見つかりません（sudo pacman -S で入れてください）"
done
[ -f "$ruleset_file" ] || die "ブランチ保護の設定（$ruleset_file）が見つかりません"
admin_token="$(secret-tool lookup service github-setup account admin 2>/dev/null)" || admin_token=""
[ -n "$admin_token" ] || die "管理用トークンがキーリングにありません。claude-project-template の README の「管理用のトークン」の手順で作って保存してください"
owner="$(admin api user --jq .login 2>/dev/null)" || owner=""
[ -n "$owner" ] || die "管理用トークンで GitHub に入れません（期限切れ・取り消し・オフラインなど）"
ok "$owner のリポジトリを調べます"

# ============================================================
step "2. リポジトリの一覧と保護の状態"
repos_json="$(admin api --paginate "user/repos?affiliation=owner&per_page=100" \
  --jq '.[] | {full_name, private, archived, fork, default_branch}')" || die "リポジトリの一覧が読めません"

# main / develop の両方に、必要なルールが全部「有効（active）」でかかっているか
protected() { # protected <owner/repo>
  local b rules r
  for b in main develop; do
    rules="$(admin api "repos/$1/rules/branches/$b" 2>/dev/null)" || return 2
    for r in "${REQUIRED[@]}"; do
      jq -e --arg t "$r" 'any(.[]; .type == $t)' <<<"$rules" >/dev/null || return 1
    done
  done
  return 0
}

# main / develop の両方で、ci-ok が必須のチェックになっているか（2 = 読めない）
requires_ci_ok() { # requires_ci_ok <owner/repo>
  local b rules
  for b in main develop; do
    rules="$(admin api "repos/$1/rules/branches/$b" 2>/dev/null)" || return 2
    rules_require_ci_ok <<<"$rules" || return 1
  done
}

# ci-ok を必須にしてよいか（yes / no / unknown）。Actions をまるごと止めてあるリポジトリは、前の結果が残っていても unknown にする
ci_state_of() { # ci_state_of <owner/repo> <既定のブランチ>
  local s
  s="$(ci_ok_state "$1" "$2")"
  if [ "$s" = yes ] && [ "$(admin api "repos/$1/actions/permissions" --jq .enabled 2>/dev/null)" != true ]; then s=unknown; fi
  echo "$s"
}

# 「マージしたら元のブランチを自動で消す」の今の値（true / false。読めなければ空）
delete_branch_state() { # delete_branch_state <owner/repo>
  admin api "repos/$1" --jq '.delete_branch_on_merge' 2>/dev/null
}

targets=()
declare -A ci_state=() # かける相手に、ci-ok を出す CI があるか
nocheck_ci_list=() nocheck_noci_list=() nocheck_unknown_list=()
# ci-ok が必須でないリポジトリを、次にすることごとに分ける
note_nocheck() { # note_nocheck <owner/repo> <yes|no|unknown>
  case "$2" in
    yes) nocheck_ci_list+=("$1") ;;
    no) nocheck_noci_list+=("$1") ;;
    *) nocheck_unknown_list+=("$1") ;;
  esac
}
done_list=() private_list=() archived_list=() fork_list=() unknown_list=() samename_list=()
del_targets=() del_done_list=() del_unknown_list=()
while read -r row; do
  [ -n "$row" ] || continue
  r="$(jq -r .full_name <<<"$row")"
  if [ "$(jq -r .archived <<<"$row")" = true ]; then
    archived_list+=("$r"); continue
  fi
  if [ "$(jq -r .private <<<"$row")" = true ]; then
    private_list+=("$r"); continue
  fi
  if [ "$(jq -r .fork <<<"$row")" = true ] && [ "$include_forks" = no ]; then
    fork_list+=("$r"); continue
  fi
  case "$(delete_branch_state "$r")" in
    true) del_done_list+=("$r") ;;
    false) del_targets+=("$r") ;;
    *) del_unknown_list+=("$r") ;;
  esac
  default="$(jq -r .default_branch <<<"$row")"
  protected "$r"; rc=$?
  case $rc in
    0)
      done_list+=("$r")
      requires_ci_ok "$r"; rc=$?
      case $rc in
        1) note_nocheck "$r" "$(ci_state_of "$r" "$default")" ;;
        2) note_nocheck "$r" unknown ;;
      esac
      continue ;;
    2) unknown_list+=("$r"); continue ;;
  esac
  # 同じ名前の ruleset がすでにある（無効・試験モード・内容が違う）なら、上書きせずに知らせる
  if admin api "repos/$r/rulesets" --jq '.[].name' 2>/dev/null | grep -qx "$ruleset_name"; then
    samename_list+=("$r"); continue
  fi
  ci_state[$r]="$(ci_state_of "$r" "$default")"
  [ "${ci_state[$r]}" = yes ] || note_nocheck "$r" "${ci_state[$r]}"
  case "$default" in
    main|develop) targets+=("$r") ;;
    *) targets+=("$r（既定のブランチは $default。main / develop 以外は守られない）") ;;
  esac
done < <(jq -c . <<<"$repos_json")

show() { # show <見出し> <配列の中身...>
  local title="$1"; shift
  echo "  $title: $#"
  for x in "$@"; do echo "      - $x"; done
}
echo "  [ブランチ保護（ruleset）]"
show "保護をかけるもの" "${targets[@]}"
show "保護済み（何もしない）" "${done_list[@]}"
show "Private（無料プランでは保護できない。何もしない）" "${private_list[@]}"
show "アーカイブ済み（読み取り専用で push できない。何もしない）" "${archived_list[@]}"
[ "$include_forks" = no ] && show "fork（対象外。--include-forks で対象にできる）" "${fork_list[@]}"
show "同じ名前の ruleset があるが、有効になっていない（GitHub の画面で直す）" "${samename_list[@]}"
show "状態が読めない（何もしない）" "${unknown_list[@]}"
echo
echo "  [必須のチェック（ci-ok）が入っていない・入らないもの（CI が落ちていても、GitHub の画面でマージできる）]"
echo "  （このスクリプトは、今ある ruleset を書き換えない。下の手順は、自分で行う）"
show "CI はある。GitHub の画面で足す" "${nocheck_ci_list[@]}"
show "main・develop へのどの PR でも ci-ok を出す CI が、既定のブランチか develop にない。先に CI を入れる" "${nocheck_noci_list[@]}"
show "確かめられない（読めないか、ci-ok が動いた結果がない。Actions が止まっていないかを見て、PR を 1 つ出して ci-ok が出てから足す）" "${nocheck_unknown_list[@]}"
if [ ${#nocheck_ci_list[@]} -gt 0 ]; then
  echo "  足し方: Settings → Rules → Rulesets → $ruleset_name（名前が違えば、main / develop にかけているもの）"
  echo "          → Require status checks to pass をオン → Add checks で ci-ok を選ぶ（出どころは GitHub Actions。もう ci-ok があって出どころが違うときは、選び直す）"
  echo "          → Do not require status checks on creation をオン → Save changes"
  echo "          （候補に出ないときは、PR を 1 つ出して CI を流してから）"
fi
if [ ${#nocheck_noci_list[@]} -gt 0 ]; then
  echo "  CI の入れ方: Claude Code でそのリポジトリを開き、/pr-gate で「CI を入れて」と頼む。既定のブランチに入ってから、GitHub の画面で ci-ok を必須に足す"
  echo "          （先に必須にすると、結果が出ないので、どの PR もマージできなくなる）"
fi
echo
echo "  [マージしたら元のブランチを自動で消す（delete_branch_on_merge）]"
if [ "$include_forks" = yes ]; then
  echo "  （対象はブランチ保護と同じ。Private・アーカイブ済みは何もしない。fork は --include-forks なので対象）"
else
  echo "  （対象はブランチ保護と同じ。Private・アーカイブ済み・fork は何もしない）"
fi
show "オンにするもの" "${del_targets[@]}"
show "オン済み（何もしない）" "${del_done_list[@]}"
show "状態が読めない（何もしない）" "${del_unknown_list[@]}"

if [ ${#targets[@]} -eq 0 ] && [ ${#del_targets[@]} -eq 0 ]; then
  ok "保護をかけるもの・設定をオンにするものはありません"
  exit 0
fi
echo
if [ ${#targets[@]} -gt 0 ]; then
  echo "  かける ruleset: main / develop の削除禁止・強制 push 禁止・PR 必須（承認 0 件）。"
  echo "  既定のブランチと（あれば）develop に ci-ok を出す CI があり、動いた結果もあるリポジトリでは、ci-ok の成功も必須にする。"
  echo "  develop がないリポジトリにもかける（ブランチがなくても害はなく、あとで作った develop も守られる）。"
  echo "  あとで develop を push で作ろうとして断られたら、GitHub の画面（Branches → New branch）で作ってください。"
fi
if [ ${#del_targets[@]} -gt 0 ]; then
  echo "  オンにする設定: PR をマージしたら、元のブランチを GitHub 上で自動で消す（main / develop は消さない）。"
fi
if [ ${#targets[@]} -gt 0 ] && [ ${#del_targets[@]} -gt 0 ]; then
  pause "上の「保護をかけるもの」に ruleset をかけ、「オンにするもの」の設定をオンにしてよければ"
elif [ ${#targets[@]} -gt 0 ]; then
  pause "上の「保護をかけるもの」に ruleset をかけてよければ"
else
  pause "上の「オンにするもの」の設定をオンにしてよければ"
fi

# ============================================================
step "3. ruleset の登録"
failed=()
[ ${#targets[@]} -gt 0 ] || ok "保護をかけるものはありません"
for t in "${targets[@]}"; do
  r="${t%%（*}"
  if out="$(ruleset_json "$ruleset_file" "${ci_state[$r]}" | admin api -X POST "repos/$r/rulesets" --input - 2>&1)"; then
    if protected "$r" && { [ "${ci_state[$r]}" != yes ] || requires_ci_ok "$r"; }; then
      if [ "${ci_state[$r]}" = yes ]; then ok "$r（ci-ok も必須）"; else ok "$r（ci-ok は必須にしていない）"; fi
    else
      note "$r: 登録はできたが、確認で保護が見えません"
      failed+=("$r")
    fi
  else
    note "$r: 失敗しました（$out）"
    failed+=("$r")
  fi
done

# ============================================================
step "4. マージしたら元のブランチを自動で消す設定"
del_failed=()
[ ${#del_targets[@]} -gt 0 ] || ok "オンにするものはありません"
for r in "${del_targets[@]}"; do
  if out="$(admin api -X PATCH "repos/$r" -F delete_branch_on_merge=true 2>&1)"; then
    if [ "$(delete_branch_state "$r")" = true ]; then
      ok "$r"
    else
      note "$r: 変更はできたが、確認でオンになっていません"
      del_failed+=("$r")
    fi
  else
    note "$r: 失敗しました（$out）"
    del_failed+=("$r")
  fi
done

# ============================================================
step "結果"
ok "ブランチ保護: $(( ${#targets[@]} - ${#failed[@]} )) 件にかけた・${#done_list[@]} 件は保護済みで飛ばした・${#failed[@]} 件は失敗"
ok "ブランチの自動削除: $(( ${#del_targets[@]} - ${#del_failed[@]} )) 件をオンにした・${#del_done_list[@]} 件はオン済みで飛ばした・${#del_failed[@]} 件は失敗"
nocheck=$(( ${#nocheck_ci_list[@]} + ${#nocheck_noci_list[@]} + ${#nocheck_unknown_list[@]} ))
[ "$nocheck" -eq 0 ] || note "必須のチェック（ci-ok）が入っていない・確かめられないものが $nocheck 件あります。2. の一覧と手順を見てください"
if [ ${#failed[@]} -gt 0 ] || [ ${#del_failed[@]} -gt 0 ]; then
  note "うまくいかなかったもの:"
  for f in "${failed[@]}"; do echo "      - ブランチ保護: $f"; done
  for f in "${del_failed[@]}"; do echo "      - ブランチの自動削除: $f"; done
  exit 1
fi
