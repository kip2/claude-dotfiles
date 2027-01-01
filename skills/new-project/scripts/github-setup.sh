#!/usr/bin/env bash
# 新しいプロジェクトを GitHub に上げ、ブランチ保護などの設定を 1 回で行う。
# ユーザーが自分のターミナルで、プロジェクトのフォルダで実行する（Claude には実行させない）。
#
# 使い方: bash ~/.claude/skills/new-project/scripts/github-setup.sh [--private] [リポジトリ名]
#   リポジトリ名を省くと、フォルダ名を使う。既定は Public。
#
# 管理用の操作（リポジトリの作成・設定の変更）は、キーリングに保存した管理用トークンで行う。
# トークンはこのスクリプトの関数の中で gh に渡すだけで、環境変数として外には出さない。
# 作り方と保存のしかたは claude-project-template の README の「管理用のトークン」。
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
# 入力が閉じている（ターミナルからの実行でない）ときは、確認を飛ばさずに中止する
pause() { read -r -p "  $1 [Enter で続ける / Ctrl+C で中止] " _ || die "入力がないため中止しました"; }

usage() {
  sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
}

# ---- 引数 ----
visibility=public
name=""
for a in "$@"; do
  case "$a" in
    --private) visibility=private ;;
    --public) visibility=public ;;
    -h|--help) usage ;;
    -*) die "知らないオプションです: $a（--private / --public / --help）" ;;
    *) name="$a" ;;
  esac
done
[ -n "$name" ] || name="$(basename "$PWD")"

problems=()
checker="$HOME/.claude/hooks/check-remote-protection.sh"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
lib="$script_dir/ruleset-lib.sh"
template_github="$script_dir/../template/.github"
[ -f "$lib" ] && [ -d "$template_github" ] || die "$lib か、雛形（$template_github）が見つかりません"
# shellcheck source=/dev/null
. "$lib"

# ---- 管理用トークン（キーリング）----
# admin_token は export しない。gh を呼ぶときだけ、その 1 回の呼び出しに渡す
admin_token=""
admin() { GH_TOKEN="$admin_token" gh "$@"; }
trap 'exit 130' INT TERM

admin_token_help() {
  cat <<'EOF'
  管理用トークンがキーリングにありません（初回だけの作業です）。

    1. GitHub の Settings → Developer settings → Personal access tokens → Fine-grained tokens
       → Generate new token
         - Token name       : github-setup（管理用）
         - Expiration       : 好きな長さ（切れたら同じ手順で作り直す）
         - Repository access: All repositories
         - Repository permissions: Administration（Read and write）。Metadata（Read-only）は自動で付く
    2. 自分のターミナルで、キーリングに保存する（トークンを貼り付けて Enter）
         secret-tool store --label="GitHub admin token (github-setup)" service github-setup account admin
    3. もう一度、このスクリプトを実行する

  詳しくは claude-project-template の README の「管理用のトークン」。
EOF
}

# ============================================================
step "1. 前提の確認"
for c in git gh jq gitleaks secret-tool; do
  command -v "$c" >/dev/null 2>&1 || die "$c が見つかりません（sudo pacman -S で入れてください）"
done
git rev-parse --git-dir >/dev/null 2>&1 || die "ここは git リポジトリではありません。プロジェクトのフォルダで実行してください"
[ -z "$(git rev-parse --show-prefix)" ] || die "リポジトリの一番上のフォルダで実行してください: $(git rev-parse --show-toplevel)"
export GIT_NO_REPLACE_OBJECTS=1 # 手元だけの置き換え（git replace）を通さず、実際に上がる中身を見る
for b in main develop; do
  git rev-parse --verify -q "refs/heads/$b" >/dev/null || die "$b ブランチがありません（/new-project の 3 章を先に済ませてください）"
done
git remote get-url origin >/dev/null 2>&1 && die "origin がすでにあります（GitHub に上げ済みかもしれません）: $(git remote get-url origin)"
[ -f "$checker" ] || die "$checker がありません（claude-project-template の README のとおりに ~/.claude に入れてください）"
gh auth status >/dev/null 2>&1 || die "gh に Claude 用のトークンでログインしていません（claude-project-template の README の「Claude 用のトークン」）"
admin_token="$(secret-tool lookup service github-setup account admin 2>/dev/null)" || admin_token=""
if [ -z "$admin_token" ]; then
  admin_token_help
  die "管理用トークンが見つからないため中止しました"
fi
owner="$(admin api user --jq .login 2>/dev/null)" || owner=""
[ -n "$owner" ] || die "管理用トークンで GitHub に入れません（期限切れ・取り消し・オフラインなど）。README の「管理用のトークン」の手順で作り直して、保存し直してください"
repo="$owner/$name"
[ -z "$(git status --porcelain)" ] || note "コミットしていない変更があります。上がるのはコミット済みのものだけです"
ok "前提は満たしています"

# ============================================================
step "2. 秘密情報の検査（全履歴）"
# 上げるコミットを、検査の前に決める。あとから足されたコミットは、検査も確認もしていないので push しない
main_sha="$(git rev-parse --verify refs/heads/main)" && develop_sha="$(git rev-parse --verify refs/heads/develop)" || die "main / develop のコミットが読めません"
# 最初の push は git のフックを飛ばす（--no-verify）ので、pre-push の検査の代わりにここで調べる
if git cat-file -e "$develop_sha:.gitleaksignore" 2>/dev/null; then
  note ".gitleaksignore に書いた分は見逃されます。中身に覚えがなければ、中止してください"
fi
if ! scan_commits "$main_sha" "$develop_sha"; then
  die "秘密情報らしきものが見つかったか、検査を流せませんでした（上の表示を見てください）。見つかったときは、コミットから取り除いてから、もう一度実行してください"
fi
ok "秘密情報は見つかりませんでした"

# ============================================================
step "3. 上げる内容の確認"
echo "  リポジトリ  : $repo"
echo "  公開範囲    : $visibility"
if [ "$visibility" = private ]; then
  note "Private（無料プラン）では、GitHub 側のブランチ保護とシークレットスキャンの push 保護が使えません。"
  note "守りはローカル（安全フック・git のフック）だけになり、Claude の push と PR 作成は毎回確認が出ます。"
else
  note "Public なので、コード・ドキュメント・Q&A ログは誰でも見られます。"
fi
echo "  上げるファイル（develop ブランチ）:"
git ls-tree -r --name-only "$develop_sha" | sed 's/^/    /'
for s in "$main_sha" "$develop_sha"; do
  if d="$(github_dir_diff "$s" "$template_github")"; then
    ok "CI と関門の設定（.github/）は、雛形のまま（${s:0:12}）"
  else
    note "CI と関門の設定（.github/）が、今の雛形と違います（${s:0:12}）。CI は push した時点で動き始めます。下の違いに覚えがなければ、中止してください"
    sed 's/^/    /' <<<"$d"
  fi
done
pause "この内容で GitHub に上げてよければ"

# ============================================================
step "4. リポジトリの作成"
if out="$(admin repo create "$repo" "--$visibility" 2>&1)"; then
  ok "作成しました: https://github.com/$repo"
else
  die "作成できませんでした: $out
      403 なら、管理用トークンの権限を確かめてください（Administration: Read and write。
      それでも断られるときは、トークンの画面に「Repository creation」があれば Read and write にする）"
fi
git remote add origin "https://github.com/$repo.git" || die "origin を足せませんでした"
ok "origin を足しました"

# ============================================================
step "5. 最初の push（Claude 用のトークンで）"
# main / develop の最初の push は git のフックが止めるので飛ばす（秘密情報は 2. で検査済み）
refs=("$main_sha:refs/heads/main" "$develop_sha:refs/heads/develop")
while ! git push --no-verify --no-follow-tags origin "${refs[@]}"; do
  note "push できませんでした。Claude 用のトークンの Repository access が「All repositories」になっているか確かめてください。"
  note "（GitHub の Settings → Developer settings → Fine-grained tokens → Claude 用のトークン → Edit）"
  note "「workflow」の権限がないと出たら、Claude 用のトークンには足さないでください（CI のファイルを書き換えられると、マージの関門を越えられるため）。"
  note "代わりに、別のターミナルの同じフォルダで、別のトークンで push してから Enter を押すと、続きから進みます（ふつうの git push では、同じ Claude 用のトークンが使われて、また断られます）。"
  note "  git -c credential.helper= -c credential.https://github.com.helper= push --no-verify --no-follow-tags https://github.com/$repo.git ${refs[*]}"
  note "  パスワードの欄に、このリポジトリだけ・期限 1 日・Contents と Workflows が Read and write の一時的なトークンを入れる。終わったら GitHub の画面で消す"
  pause "確かめたら（もう一度 push します）"
done
for b in main develop; do
  git branch -q --set-upstream-to="origin/$b" "$b" || note "$b の push 先（upstream）を覚えさせられませんでした"
done
ok "main と develop を push しました"

# ============================================================
step "6. GitHub の設定"

# 試して、Private（無料プラン）で断られたら飛ばす
try_setting() { # try_setting <説明> <Private で断られうるか: yes|no> <gh の引数...>
  local label="$1" may_fail_private="$2" out
  shift 2
  if out="$(admin "$@" 2>&1)"; then
    ok "$label"
  elif [ "$visibility" = private ] && [ "$may_fail_private" = yes ]; then
    note "$label: Private（無料プラン）では使えないため飛ばしました"
    return 1
  else
    note "$label: 失敗しました（$out）"
    problems+=("$label")
    return 1
  fi
}

# ci-ok を出す CI が develop にあるときだけ、ci-ok を必須のチェックにする（ないのに必須にすると、どの PR もマージできなくなる）
has_ci_ok="$(local_ci_ok_state "$develop_sha")"
ruleset_tmp="$(mktemp)"
ruleset_file="$(mktemp)"
# 作業ツリーのものは使わない（コミットしていない変更は、上の確認に出ないため）
if committed_ruleset "$develop_sha" "$template_github" >"$ruleset_file" && ruleset_json "$ruleset_file" "$has_ci_ok" >"$ruleset_tmp"; then
  if try_setting "ブランチ保護（ruleset）を登録" yes \
    api -X POST "repos/$repo/rulesets" --input "$ruleset_tmp" && [ "$has_ci_ok" != yes ]; then
    note "どの PR でも ci-ok の結果を出す CI がないので、ci-ok は必須のチェックに入れていません（CI が落ちていても、GitHub の画面ではマージできます）"
    problems+=("必須のチェック（ci-ok）。CI を入れてから、GitHub の画面で足す")
  fi
else
  note "ブランチ保護の設定（.github/rulesets/protect-main-develop.json）が読めません"
  problems+=("ブランチ保護（ruleset）を登録")
fi
command rm -f -- "$ruleset_tmp" "$ruleset_file"
try_setting "シークレットスキャンと push 保護を有効化" yes \
  api -X PATCH "repos/$repo" \
  -f 'security_and_analysis[secret_scanning][status]=enabled' \
  -f 'security_and_analysis[secret_scanning_push_protection][status]=enabled'
try_setting "Actions の権限を読み取りのみにし、PR の作成・承認を不可に" no \
  api -X PUT "repos/$repo/actions/permissions/workflow" \
  -f default_workflow_permissions=read -F can_approve_pull_request_reviews=false
try_setting "既定のブランチを develop に" no \
  api -X PATCH "repos/$repo" -f default_branch=develop
try_setting "自動マージをオフに" no \
  api -X PATCH "repos/$repo" -F allow_auto_merge=false
try_setting "マージしたら元のブランチを自動で消す" no \
  api -X PATCH "repos/$repo" -F delete_branch_on_merge=true

# ============================================================
step "7. 確認（Claude の push 前の確認と同じもの。Claude 用のトークンで行う）"
rc=0
out="$(bash "$checker" . push)" || rc=$?
case $rc in
  0) ok "GitHub 側の保護: 有効（Claude の push は、このまま通ります）" ;;
  3) note "GitHub 側の保護: なし（$out）"
     note "Claude の push と PR 作成のたびに、確認が出ます" ;;
  *) note "GitHub 側の保護: 問題あり（$out）"
     problems+=("GitHub 側の保護の確認") ;;
esac

# ============================================================
step "結果"
echo "  リポジトリ: https://github.com/$repo（$visibility）"
if [ ${#problems[@]} -eq 0 ]; then
  ok "すべて完了しました。Claude Code に戻って「GitHub に上げた」と伝えてください。"
else
  note "うまくいかなかったもの:"
  for p in "${problems[@]}"; do echo "      - $p"; done
  note "Claude Code に戻って、この画面の内容を伝えてください。"
  exit 1
fi
