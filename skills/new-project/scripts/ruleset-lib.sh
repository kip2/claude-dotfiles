#!/usr/bin/env bash
# ブランチ保護（ruleset）の中身を読む・作る関数。このフォルダのほかのスクリプトが読み込む。
# GitHub に問い合わせるのは ci_ok_state と ci_ok_seen だけ（読むだけ）。ほかは標準入力とファイルだけを見る。試験は tests/test-ci-template.sh。

# 必須のチェックにする CI のジョブ。段階のジョブの結果を、これ 1 つにまとめてある（雛形の .github/workflows/ci.yml）
CI_OK=ci-ok
ACTIONS_APP_ID=15368 # GitHub Actions。ほかのアプリやトークンが出した同じ名前の結果は認めない

# ブランチにかかっているルール（repos/<owner/repo>/rules/branches/<ブランチ> の答え）を標準入力で受け、GitHub Actions の ci-ok が必須のチェックに入っているか
rules_require_ci_ok() {
  jq -e --arg c "$CI_OK" --argjson app "$ACTIONS_APP_ID" \
    'any(.[]; .type == "required_status_checks" and any(.parameters.required_status_checks[]?; .context == $c and .integration_id == $app))' >/dev/null
}

# ワークフローのファイルを標準入力で受け、main・develop へのどの PR でも ci-ok の結果を出すものか。次の全部を満たすときだけ 0 を返す
#   - pull_request で動く。branches があれば main と develop の両方を、types があれば opened と synchronize を含む。
#     paths などのほかの絞り込みはない（当たらない PR では結果が出ず、ずっとマージできない）
#   - 表示の名前が ci-ok のジョブがあり、needs があり、if が always() そのもの（ほかの条件を足すと、飛ばされたときに成功と数えられる）
# YAML は、雛形と同じ字下げ（2 つずつ）だけを読む。読めない書き方は「出さない」に倒す
workflow_emits_ci_ok() {
  awk -v want="$CI_OK" '
    function close_job() { if (name == want && always && needs && !other) found = 1; name = ""; always = 0; needs = 0; other = 0 }
    function trim(s) { gsub(/^[[:space:]"\047]+|[[:space:]"\047]+$/, "", s); return s }
    function add(s) { s = trim(s); if (s ~ /^!/) bad = 1; if (s != "") has[key, s] = 1 }
    function any_branch(b) { return has["branches", b] || has["branches", "**"] || has["branches", "*"] }
    { sub(/\r$/, "") }
    /^[[:space:]]*(#|$)/ { next }
    { sub(/[[:space:]]+#.*$/, "") }
    /^[^[:space:]]/ {
      close_job(); in_pr = 0
      in_on = ($0 ~ /^["\047]?on["\047]?:/); in_jobs = ($0 ~ /^jobs:/)
      if (in_on && /(^|[^A-Za-z_])pull_request([^A-Za-z_]|$)/) { pr = 1; if (/\{/) bad = 1 } # on: [push, pull_request]
      next
    }
    in_on && /^  [^[:space:]]/ {
      in_pr = 0
      if (/^  - *pull_request$/) pr = 1
      if (/^  pull_request:/) { pr = 1; in_pr = 1; key = ""; if ($0 !~ /^  pull_request:[[:space:]]*$/) bad = 1 }
      next
    }
    in_pr && /^    [A-Za-z-]+:/ {
      key = $0; sub(/^    /, "", key); sub(/:.*/, "", key)
      val = $0; sub(/^[^:]*:[[:space:]]*/, "", val)
      if (key != "branches" && key != "types") bad = 1
      given[key] = 1
      if (val ~ /^\[.*\]$/) { n = split(substr(val, 2, length(val) - 2), item, ","); for (i = 1; i <= n; i++) add(item[i]) }
      else if (val != "") bad = 1
      next
    }
    in_pr && /^    +- / { val = $0; sub(/^ +- /, "", val); add(val); next }
    in_pr { bad = 1; next }
    in_jobs && /^  [A-Za-z0-9_-]+:/ { close_job(); name = $1; sub(/:.*/, "", name) }
    in_jobs && /^    name:/ { name = $0; sub(/^    name:/, "", name); name = trim(name) }
    in_jobs && /^    needs:/ { needs = 1 }
    in_jobs && /^    (uses|strategy):/ { other = 1 } # 結果の名前が「ci-ok / …」や「ci-ok (…)」になる
    in_jobs && /^    if:[[:space:]]*(always\(\)|\$\{\{[[:space:]]*always\(\)[[:space:]]*\}\})[[:space:]]*$/ { always = 1 }
    END {
      close_job()
      if (given["branches"] && !(any_branch("main") && any_branch("develop"))) bad = 1
      if (given["types"] && !(has["types", "opened"] && has["types", "synchronize"])) bad = 1
      exit !(pr && found && !bad)
    }'
}

# 上げる 2 つのコミットの全履歴に、秘密情報がないかを gitleaks で調べる（0 = ない）
# 新しい空のリポジトリに、その 2 つだけを送ってから調べる。手元の設定（git config・属性・置き換え・コミットしていない .gitleaksignore など）で、
# 検査から漏れないようにするため。見逃すのは、develop にコミットした .gitleaksignore に書いたものだけ。一時フォルダは残る
scan_commits() { # scan_commits <main のコミット> <develop のコミット>
  (
    d="$(mktemp -d)" || exit 2
    unset GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT
    export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_ATTR_NOSYSTEM=1 GIT_NO_REPLACE_OBJECTS=1
    mkdir "$d/ignore" && git init -q --bare "$d/repo" \
      && git push -q --no-verify --no-follow-tags "$d/repo" "$1:refs/heads/main" "$2:refs/heads/develop" || exit 2
    # 送り先を書き換える設定（url.*.insteadOf）で、空のリポジトリを調べて終わらないようにする
    [ "$(git -C "$d/repo" rev-parse refs/heads/main refs/heads/develop)" = "$1"$'\n'"$2" ] || { echo "検査用のリポジトリに送れなかった" >&2; exit 2; }
    if git cat-file -e "$2:.gitleaksignore" 2>/dev/null; then git cat-file blob "$2:.gitleaksignore" >"$d/ignore/.gitleaksignore" || exit 2; fi
    cd "$d/repo" && gitleaks git --no-banner --redact --ignore-gitleaks-allow --gitleaks-ignore-path "$d/ignore" \
      --log-opts="--full-history --all -m --root --no-color --text --no-ext-diff --no-textconv" .
  )
}

# 今いる git リポジトリの、あるコミットの .github/ と、そこから CI が流す scripts/gen-qa-index.sh を、雛形と比べ、違いを標準出力に出す（0 = 同じ）
# 作業ツリーは見ない。中身は git のオブジェクトの番号で比べる。ふつうのファイルでないもの・片方にしかないもの・読めないものは、どれも違いとして出す
# （実行権限の違いは見ない。CI は bash から呼ぶため）
github_dir_diff() { # github_dir_diff <コミット> <雛形の .github>
  # 端末の表示を書き換える文字（タブと改行のほかの制御文字、文字の向きを変える・幅のない文字）で、違いを隠せないようにする
  github_dir_diff_raw "$1" "$2" | LC_ALL=C tr '\000-\010\013-\037\177' '?' \
    | LC_ALL=C sed 's/\xc2[\x80-\x9f]/?/g; s/\xe2\x80[\x8b-\x8f\xaa-\xae]/?/g; s/\xe2\x81[\xa0-\xaf]/?/g; s/\xef\xbb\xbf/?/g'
  return "${PIPESTATUS[0]}"
}
github_dir_diff_raw() {
  local rec mode oid f t rc=0
  local -x GIT_NO_REPLACE_OBJECTS=1 # 手元だけの置き換え（git replace）を通さず、実際に上がる中身を見る
  local -A seen=()
  git rev-parse -q --verify "$1^{commit}" >/dev/null || { echo "読めないコミット: $1"; return 1; }
  while IFS= read -r -d '' rec; do
    f="${rec#*$'\t'}"; read -r mode _ oid <<<"${rec%%$'\t'*}"
    t="$2/../$f"; seen[$f]=1
    if [[ "$mode" == 100* ]] && [ -f "$t" ] && [ "$(git hash-object --no-filters -- "$t")" = "$oid" ]; then continue; fi
    rc=1
    printf '違う、または雛形にない: %q（%s）\n' "$f" "$mode"
    if [[ "$mode" == 100* ]]; then
      [ -f "$t" ] || t=/dev/null
      diff -a -u --label 雛形 --label 上げるもの "$t" <(git cat-file blob "$oid") || true
    fi
  done < <(git ls-tree -r -z --full-tree "$1" .github/ scripts/gen-qa-index.sh)
  while IFS= read -r -d '' t; do
    f="${t#"$2/../"}"
    [ -n "${seen[$f]:-}" ] || { rc=1; printf '雛形にあるのに、ない: %q\n' "$f"; }
  done < <(find "$2/../.github" "$2/../scripts/gen-qa-index.sh" -type f -print0)
  return "$rc"
}

# 今いる git リポジトリの、あるブランチに、どの PR でも ci-ok の結果を出す CI があるか（yes / no）
local_ci_ok_state() { # local_ci_ok_state <ブランチ>
  local f
  while IFS= read -r f; do
    case "$f" in *.yml | *.yaml) ;; *) continue ;; esac
    if git show "$1:$f" | workflow_emits_ci_ok; then echo yes; return 0; fi
  done < <(git ls-tree --full-tree --name-only "$1" .github/workflows/)
  echo no
}

# ci-ok の結果が、そのブランチの先頭か、最後に動いた PR に、実際に出ているか（0 = ある、1 = ない、2 = 読めない）
# ワークフローのファイルがあっても、Actions が止まっている・fork で有効にしていないと、結果は出ない
ci_ok_seen() { # ci_ok_seen <owner/repo> <ブランチ>
  local n sha
  n="$(gh api "repos/$1/commits/$2/check-runs?check_name=$CI_OK&app_id=$ACTIONS_APP_ID" --jq .total_count 2>/dev/null)" || return 2
  [ "$n" = 0 ] || return 0
  sha="$(gh api "repos/$1/pulls?state=all&sort=updated&direction=desc&per_page=1" --jq '.[0].head.sha // ""' 2>/dev/null)" || return 2
  [ -n "$sha" ] || return 1
  n="$(gh api "repos/$1/commits/$sha/check-runs?check_name=$CI_OK&app_id=$ACTIONS_APP_ID" --jq .total_count 2>/dev/null)" || return 2
  [ "$n" != 0 ]
}

# GitHub のリポジトリで、ci-ok を必須のチェックにしてよいか。gh のログイン（Claude 用のトークン）で読むだけ
#   yes = どの PR でも ci-ok を出す CI があり、動いた結果もある / no = CI がない / unknown = 読めないか、止めてあるか、動いた結果がない
# リポジトリの設定で Actions をまるごと止めてあるかは、管理の権限がないと読めないので見ない（呼ぶ側で見る）
# 見るのは既定のブランチと、あれば develop（ここから切ったブランチの PR が、そこの CI で動くため）
ci_ok_state() { # ci_ok_state <owner/repo> <既定のブランチ>
  local branches=("$2") b files f body found err
  if [ "$2" != develop ]; then
    if err="$(gh api "repos/$1/branches/develop" --jq .name 2>&1)"; then branches+=(develop)
    else case "$err" in *"HTTP 404"*) ;; *) echo unknown; return 0 ;; esac; fi
  fi
  for b in "${branches[@]}"; do
    files="$(gh api "repos/$1/contents/.github/workflows?ref=$b" --jq '.[] | select(.type == "file") | .path' 2>&1)" || {
      case "$files" in *"HTTP 404"*) echo no ;; *) echo unknown ;; esac
      return 0
    }
    found=no
    while IFS= read -r f; do
      case "$f" in *.yml | *.yaml) ;; *) continue ;; esac
      body="$(gh api "repos/$1/contents/$f?ref=$b" -H 'Accept: application/vnd.github.raw+json' 2>/dev/null)" || { echo unknown; return 0; }
      if workflow_emits_ci_ok <<<"$body"; then found="$f"; break; fi
    done <<<"$files"
    [ "$found" != no ] || { echo no; return 0; }
    # 止めてあるワークフローは、前の結果が残っていても、もう動かない
    [ "$(gh api "repos/$1/actions/workflows/${found##*/}" --jq .state 2>/dev/null)" = active ] || { echo unknown; return 0; }
  done
  if ci_ok_seen "$1" "$2"; then echo yes; else echo unknown; fi
}

# 登録のもとにする ruleset を標準出力に出す。コミットにあるもの、なければ雛形のもの
committed_ruleset() { # committed_ruleset <コミット> <雛形の .github>
  local f=rulesets/protect-main-develop.json
  GIT_NO_REPLACE_OBJECTS=1 git cat-file blob "$1:.github/$f" 2>/dev/null || cat "$2/$f"
}

# 登録する ruleset を標準出力に出す。ci-ok を必須にしてよいときは、元のファイルになければ（前のひな形など）足す。
# ci-ok を出す CI がないリポジトリで必須にすると、どの PR も結果を待ち続けてマージできなくなるので、そのときは必須のチェックを外す
ruleset_json() { # ruleset_json <ruleset のファイル> <ci-ok を必須にしてよいか: yes|それ以外>
  jq -c --arg ok "$2" --arg c "$CI_OK" --argjson app "$ACTIONS_APP_ID" '
    {context: $c, integration_id: $app} as $check
    | def is_checks: .type == "required_status_checks";
    if $ok != "yes" then del(.rules[] | select(is_checks))
    elif any(.rules[]; is_checks and any(.parameters.required_status_checks[]?; .context == $c and .integration_id == $app)) then .
    elif any(.rules[]; is_checks) then (.rules[] | select(is_checks) | .parameters.required_status_checks) |= (map(select(.context != $c)) + [$check])
    else .rules += [{type: "required_status_checks", parameters: {required_status_checks: [$check], strict_required_status_checks_policy: false, do_not_enforce_on_create: true}}]
    end' "$1"
}
