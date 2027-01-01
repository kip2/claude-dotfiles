#!/usr/bin/env bash
# マージの関門の CI のひな形（skills/new-project/template/.github/）と、pr-gate スキルのスクリプトのテスト。
# 使い方: bash tests/test-ci-template.sh
# 一時ディレクトリに git リポジトリを作り、ひな形を写して、実際に流す。形式検証は本物の TLC を使う（初回だけ取得する）。
set -uo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
base="$repo"; [ -d "$repo/global" ] && base="$repo/global" # claude-project-template では global/ の下にある
install="$base/skills/pr-gate/scripts/install-ci.sh"
work="$(mktemp -d)" # 終わっても残る
r="$work/r"
pass=0; fail=0
g() { git -C "$r" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false "$@"; }
expect() { # expect <名前> <ok|ng> <出力に含むべき文字列（省略可）> <コマンド...>
  local name="$1" want="$2" text="$3" out rc=ok
  shift 3
  out="$("$@" 2>&1)" || rc=ng
  if [ "$rc" = "$want" ] && [[ "$out" == *"$text"* ]]; then pass=$((pass + 1)); echo "ok    $name"
  else fail=$((fail + 1)); echo "FAIL  $name（期待 $want、実際 $rc）"; printf '%s\n' "$out" | tail -15 | sed 's/^/      /'; fi
}
stage() { bash "$r/.github/ci/run.sh" "$1"; }
conf() { jq "$1" "$r/.github/merge-gate.json" >"$work/conf" && cp "$work/conf" "$r/.github/merge-gate.json"; }

git init -q -b develop "$r"
echo '# x' >"$r/README.md"; g add -A; g commit -q -m init

echo "--- CI を写す ---"
expect "develop では写さない" ng "作業ブランチ" bash "$install" "$r"
g switch -q -c feature/ci
expect "CI のないリポジトリに写す" ok "workflows/ci.yml" bash "$install" "$r"
echo '# 直した' >>"$r/.github/ci/static.sh"
expect "2 回目は上書きしない" ok "そのまま  .github/ci/static.sh" bash "$install" "$r"
expect "手を入れたファイルが残る" ok "" grep -q '# 直した' "$r/.github/ci/static.sh"
expect "PR の向き先を変えたら、CI を流し直す" ok "" grep -Eq '^    types: \[opened, synchronize, reopened, edited\]$' "$r/.github/workflows/ci.yml"
expect "向き先を変えたときの CI は、ほかの CI と止め合わない" ok "" grep -Eq "^  group: .*github.event.action == 'edited' \|\| github.event.action == 'reopened'\) && format\('-\{0\}', github.run_id\)" "$r/.github/workflows/ci.yml"
git init -q -b feature/ci "$work/own"
mkdir -p "$work/own/.github/workflows"; printf 'on:\n  pull_request:\njobs: {}\n' >"$work/own/.github/workflows/build.yml"
expect "もう CI があれば、設定だけ写す" ok "もう CI がある（build.yml）" bash "$install" "$work/own"
expect "もう CI があれば、CI は写さない" ng "" test -e "$work/own/.github/workflows/ci.yml"

echo "--- 段階を流す ---"
g add -A
g commit -q -m ci
expect "雛形のままで全部通る" ok "" stage all
echo 'x = 1' >"$r/a.py"; g add -A
expect "コードがあるのに単体テストがない" ng "単体テストが none" stage unit
conf '.stages.unit = {jobs:["unit"], run:"test -f a.py"}'
expect "単体テストが通る" ok "" stage unit
conf '.stages.unit.run = "echo 1 | false | cat; true"'
expect "パイプの途中の失敗も失敗にする" ng "unit が失敗した" stage unit
conf '.stages.integration = {none:""}'
expect "理由のない none" ng "書かれていない" stage integration
conf 'del(.stages.static)'
expect "段階が抜けている" ng "static の段階がない" stage static
expect "知らない段階" ng "使い方" stage foo
conf '.stages.static = {jobs:["static"], run:"bash .github/ci/static.sh"}'
echo '{' >"$r/bad.json"; g add -A
expect "壊れた JSON" ng "JSON が壊れている: bad.json" stage static
echo '{}' >"$r/bad.json"; echo 'if' >"$r/bad.sh"; g add -A
expect "壊れたシェルスクリプト" ng "bad.sh" stage static
echo 'true' >"$r/bad.sh"; g add -A
conf '.stages.secrets = {none:"要らない"}'
expect "秘密の検査は none にできない" ng "none にできない" stage secrets

echo "--- テストの結果を比べる ---"
# 向き先の版と PR を合わせたコミットを作り、ci.yml のジョブの run を、そのまま順番に流す
m="$work/m"; git init -q -b develop "$m"
mg() { git -C "$m" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false "$@"; }
mconf() { jq "$1" "$m/.github/merge-gate.json" >"$work/conf" && cp "$work/conf" "$m/.github/merge-gate.json"; }
steps() { # steps <ジョブ> ： 向き先の ci.yml から、そのジョブの 1 行の run を順番に出す
  awk -v j="  $1:" '$0 == j { on = 1; next } on && /^  [^ #]/ { on = 0 } on && sub(/^        run: /, "")' "$m/.github/workflows/ci.yml"
}
job() { # job <ジョブ> ： 合わせた版（$merge）を新しく取り出して、run を流す
  local d; d="$(mktemp -d "$work/job.XXXX")"
  git clone -q "$m" "$d/c" 2>/dev/null; git -C "$d/c" fetch -q origin "$merge" 2>/dev/null; git -C "$d/c" checkout -q --detach "$merge" || return 9
  : >"$work/out"; : >"$work/sum"
  steps "$1" >"$d/steps"; [ -s "$d/steps" ] || { echo "ci.yml に $1 の run がない"; return 9; }
  (cd "$d/c" && GITHUB_SHA="$merge" GITHUB_OUTPUT="$work/out" GITHUB_STEP_SUMMARY="$work/sum" OUT="$res/${1#results-}" BASE="$res/base" HEAD="$res/head"
    export GITHUB_SHA GITHUB_OUTPUT GITHUB_STEP_SUMMARY OUT BASE HEAD
    while IFS= read -r line; do bash -e -c "$line" </dev/null || exit 1; done <"$d/steps") # CI と同じく、1 つずつ別の bash で流す
}
merged() { # merged <名前> ： 今のブランチを develop に合わせたコミットを作る（GitHub が PR ごとに作るものと同じ形）
  mg add -A; mg commit -q -m "$1"; mg branch -q "pr-$1"; mg switch -q --detach develop
  mg merge -q --no-ff -m merge "pr-$1"; merge="$(mg rev-parse HEAD)"; mg branch -q "merge-$1"; mg switch -q develop; res="$work/res-$1"
}
all() { job results-base && job results-head && job results-compare; }
kept() { grep -qx 'kept=true' "$work/out"; }
echo x >"$m/README.md"; mg add -A; mg commit -q -m init; mg switch -q -c feature/ci
bash "$install" "$m" >/dev/null
expect "測る手順と比べる道具も写る" ok "" test -f "$m/.github/ci/compare-results.py" -a -f "$m/.github/ci/results.sh"
merged ci
mg merge -q --ff-only pr-ci
mv "$m/.github/ci/results.sh" "$work/results.sh.keep"; mg add -A; mg commit -q -m "まだない"
mg switch -q -c feature/ci2; cp "$work/results.sh.keep" "$m/.github/ci/results.sh"; merged ci2
expect "測る手順を入れる PR（向き先にまだない）は、失敗にしない" ok "" all
expect "測る手順を入れる PR には、印が付かない" ng "" kept
mg merge -q --ff-only pr-ci2
# テストの代わりに、tests/ のファイルの名前を JUnit の形で出す
cat >"$m/run-tests.sh" <<'RUN'
cat VERSION
mv "$OUT/root" "$OUT/root.cleaned" 2>/dev/null || true # 測る道具が、始めに $OUT を空にすることがある
{ echo '<testsuites>'; for f in tests/*; do echo "<testcase classname=\"t\" name=\"$f\"/>"; done; echo '</testsuites>'; } >"$OUT/tests.xml"
for f in *.js; do echo "SF:$PWD/$f"; awk '{ print "DA:" NR "," $1 }' "$f"; echo end_of_record; done >"$OUT/lcov.info" # .js の各行が、通った回数
[ ! -e broken ]
RUN
mkdir -p "$m/tests"; echo 1 >"$m/tests/one"; echo 1 >"$m/tests/two"; echo 版は向き先 >"$m/VERSION"
printf '1\n1\n' >"$m/a.js"; printf '1\n1\n' >"$m/b.js"
mconf '.results = {jobs:["results-kept"], run:"bash run-tests.sh", coverage:true}'; mg add -A; mg commit -q -m tests
mg switch -q -c feature/add; echo 版はPR >"$m/VERSION"; echo 1 >"$m/tests/three"; merged add
expect "向き先のジョブは、向き先の版で流れる" ok "版は向き先" job results-base
expect "PR のジョブは、合わせた版で流れる" ok "版はPR" job results-head
job results-compare >/dev/null 2>&1
expect "減っていなければ、印を付ける" ok "" kept
expect "減っていないことが、まとめに出る" ok "減っていない" cat "$work/sum"
mg switch -q -c feature/less develop; mv "$m/tests/two" "$work/"; merged less
expect "テストが減っても、CI は失敗にしない" ok "" all
expect "テストが減ったら、印を付けない" ng "" kept
expect "消えたテストの名前が、まとめに出る" ok "tests/two" cat "$work/sum"
cp "$m/run-tests.sh" "$work/run-tests.keep"; mconf '.results.run = "bash run-tests.sh; mv \"$OUT\" \"$OUT.moved\""'; mg add -A; mg commit -q -m moved
mg switch -q -c feature/moved; echo 1 >"$m/tests/four"; merged moved
expect "測る道具が結果のフォルダごと消しても、失敗にしない" ok "" all
expect "結果のフォルダが消えたら、印を付けない" ng "" kept
mconf '.results.run = "bash run-tests.sh"'; mg add -A; mg commit -q -m unmoved
mg switch -q -c feature/rmsrc develop; mv "$m/b.js" "$work/"; merged rmsrc; all >/dev/null 2>&1
expect "ソースを消した PR は、網羅率が減ったとみなさない" ok "" kept
mg switch -q -c feature/dilute develop; { printf '1\n0\n'; for _ in $(seq 1 200); do echo 1; done; } >"$m/b.js"; merged dilute; all >/dev/null 2>&1
expect "書き換えた行が通らなくなっても、割合が 1 ポイントまでなら通る" ok "" kept
printf '# 0\n1\n1\n' >"$m/c.js"; sed -i 's/{ print "DA:" NR "," $1 }/$1 != "#" { print "DA:" NR "," (NR == 2 \&\& lost \&\& FILENAME == "c.js" ? 0 : $1) }/; s/awk /awk -v lost="$([ ! -e lost ] || echo 1)" /' "$m/run-tests.sh"; mg add -A; mg commit -q -m c
mg switch -q -c feature/shift; echo 1 >"$m/lost"; { cat "$work/m/c.js"; for _ in $(seq 1 200); do echo 1; done; } >"$work/c.js"; cp "$work/c.js" "$m/c.js"; merged shift; all >/dev/null 2>&1
expect "通る行を足しても、残っている行が通らなくなれば、印を付けない" ng "" kept
expect "本物の差分で、残っている行だけを数える" ok "- c.js: 2/2 行 → 201/202 行（残っている行のうち、通らなくなった 1 行）" cat "$work/sum"
expect "変えていないファイルは、減ったとみなさない" ng "" grep -q "変えていないファイル" "$work/sum"
mg switch -q -c feature/lower develop; printf '1\n0\n' >"$m/b.js"; merged lower; all >/dev/null 2>&1
expect "網羅率が下がったら、印を付けない" ng "" kept
expect "下がったファイルが、リポジトリの中のパスで出る" ok "- b.js: 2/2 行" cat "$work/sum"
mg switch -q -c feature/tool develop; echo 'raise SystemExit(0)' >"$m/.github/ci/compare-results.py"; echo 'echo kept=true >>"$GITHUB_OUTPUT"' >"$m/.github/ci/results.sh"; merged tool
mkdir -p "$res"; cp -r "$work/res-less/." "$res/"; job results-compare >/dev/null 2>&1
expect "比べる道具は、PR のものではなく、向き先のものを使う" ng "" kept
expect "向き先の道具で比べている" ok "tests/two" cat "$work/sum"
mg switch -q -c feature/fail develop; echo 1 >"$m/broken"; merged fail
expect "PR 側のテストが失敗しても、比べるところまで進む" ok "" all
expect "PR 側のテストが失敗したら、印を付けない" ng "" kept
res="$work/res-nothing"
expect "結果がまるごとなくても、失敗にしない" ok "" job results-compare
expect "結果がまるごとなければ、印を付けない" ng "" kept
away="$work/away"; mkdir -p "$away"; mg switch -q --detach merge-add
expect "別の場所から、相対パスで測れる" ok "" bash -c 'cd "$1" && bash "$2/.github/ci/results.sh" measure rel' _ "$away" "$m"
expect "相対パスの結果は、流した場所にできる" ok "ok" cat "$away/rel/status"
expect "相対パスの結果を、リポジトリの中に書かない" ng "" test -e "$m/rel"
mg switch -q develop
expect "相対パスの結果を、別の場所から比べられる" ok "減っていない" bash -c 'cd "$1" && GITHUB_SHA="$3" GITHUB_OUTPUT= bash "$2/.github/ci/results.sh" compare base head' _ "$work/res-add" "$m" "$(mg rev-parse merge-add)"
expect "フォルダを渡さなければ、測らずに失敗する" ng "結果を置くフォルダがない" bash "$m/.github/ci/results.sh" measure
expect "案内の例は、網羅率の書き出し先を結果のフォルダにしない" ok "" test -z "$(grep -rnsE 'reportsDirectory=[\\"]*\$\{?OUT' "$base/skills" "$base/docs")"
merge="$(mg rev-parse develop)"
expect "合わせたコミットでなければ、向き先のジョブは失敗する" ng "" job results-base
mg switch -q develop; mconf '.results = {none:"理由"}'; mg add -A; mg commit -q -m none
mg switch -q -c feature/none; echo 1 >"$m/x"; merged none
expect "none のリポジトリでは、理由を出して測らない" ok "なし: 理由" job results-base
expect "none のリポジトリでも、失敗しない" ok "" all
expect "none のリポジトリには、印を付けない" ng "" kept
yml="$r/.github/workflows/ci.yml"
body() { awk -v j="  $1:" '$0 == j { on = 1; next } on && /^  [^ ]/ { exit } on' "$yml"; }
expect "印のジョブは、比べるジョブが「減っていない」と答えたときだけ動く" ok "    if: github.event_name == 'pull_request' && needs.results-compare.outputs.kept == 'true'" body results-kept
expect "印のジョブは、比べるジョブを待つ" ok "    needs: [results-compare]" body results-kept
expect "比べるジョブは、2 つの測るジョブを待つ" ok "    needs: [results-base, results-head]" body results-compare
# ジョブの間の受け渡し。向き先と PR を取り違えると、比べる向きが逆になる
for s in base head; do
  expect "results-$s は、測った所から、自分の名前で残す" ok "OUT: \${{ runner.temp }}/results name: results-$s path: | \${{ runner.temp }}/results/status \${{ runner.temp }}/results/root \${{ runner.temp }}/results/tests.xml \${{ runner.temp }}/results/lcov.info" \
    bash -c 'grep -v "^ *#\|uses:\|with:$" | sed -n "/OUT:/,\$p" | tr -s " \n" " "' < <(body "results-$s")
  expect "results-compare は、results-$s を、その名前の所に置く" ok "name: results-$s path: \${{ runner.temp }}/results/$s " bash -c 'tr -s " \n" " "' < <(body results-compare)
done
expect "results-compare は、向き先と PR を正しい順で渡す" ok "BASE: \${{ runner.temp }}/results/base HEAD: \${{ runner.temp }}/results/head" bash -c 'tr -s " \n" " "' < <(body results-compare)
expect "比べた答えを、印のジョブに渡す" ok "outputs: kept: \${{ steps.compare.outputs.kept }}" bash -c 'tr -s " \n" " "' < <(body results-compare)
expect "比べる手順に、答えを読むための id がある" ok "id: compare run: if" bash -c 'tr -s " \n" " "' < <(body results-compare)
for s in base compare; do
  expect "results-$s は、向き先の版まで取り出す" ok "fetch-depth: 2 " bash -c 'tr -s " \n" " "' < <(body "results-$s")
done
expect "前のジョブが失敗しても動くのは ci-ok だけ" ok "1" grep -c 'always()\|failure()\|cancelled()' "$yml"
for f in ci/results.sh ci/compare-results.py ci/run.sh ci/static.sh ci/secrets.sh workflows/ci.yml; do
  expect "本体とひな形が同じ: $f" ok "" cmp "$base/skills/new-project/template/.github/$f" "$repo/.github/$f"
done
expect "もう CI があるリポジトリにも、測る手順と比べる道具を写す" ok "" test -f "$work/own/.github/ci/compare-results.py" -a -f "$work/own/.github/ci/results.sh"
expect "もう CI があるリポジトリに、ci-ok を足すよう伝える" ok "ci-ok（if: always()" bash "$install" "$work/own"
expect "もう CI があるリポジトリに、足すジョブを伝える" ok "results-kept" bash "$install" "$work/own"
# 前のひな形（results のない ci.yml と run.sh）を入れたリポジトリ
old="$work/old"; git init -q -b feature/ci "$old"; bash "$install" "$old" >/dev/null
expect "今のひな形なら、更新は要らない" ng "" bash -c 'bash "$1" "$2" | grep "前のひな形"' _ "$install" "$old"
sed -i '/results-/d' "$old/.github/workflows/ci.yml"; sed -i 's/ | grep -vxF [^|]*|/ |/' "$old/.github/ci/run.sh"
expect "前のひな形の ci.yml には、足すジョブを伝える" ok "4 つのジョブ" bash "$install" "$old"
expect "前のひな形の run.sh は、差し替えるよう伝える" ok "ci/run.sh を" bash "$install" "$old"
printf 'on:\n  pull_request:\njobs: {}\n' >"$old/.github/workflows/e2e.yml"
expect "ほかの CI もあるときも、前のひな形の run.sh を伝える" ok "ci/run.sh を" bash "$install" "$old"
expect "ひな形を使っていないリポジトリには、差し替えを求めない" ng "" bash -c 'bash "$1" "$2" | grep "前のひな形"' _ "$install" "$work/own"

echo "--- 必須のチェック ci-ok ---"
tpl="$base/skills/new-project/template"; rs="$tpl/.github/rulesets/protect-main-develop.json"
# shellcheck source=/dev/null
. "$base/skills/new-project/scripts/ruleset-lib.sh"
emits() { workflow_emits_ci_ok <"$1"; }
required() { printf '%s' "$1" | rules_require_ci_ok; }
edited() { # edited <sed の式> ： ひな形の ci.yml を書き換えてから見る
  sed "$1" "$tpl/.github/workflows/ci.yml" >"$work/edited.yml"
  if cmp -s "$tpl/.github/workflows/ci.yml" "$work/edited.yml"; then echo "書き換わっていない"; return 0; fi
  emits "$work/edited.yml" && echo "ci-ok を出す"
}
expect "ruleset は、GitHub Actions の ci-ok だけを必須にする" ok "" jq -e '[.rules[] | select(.type == "required_status_checks") | .parameters] == [{required_status_checks: [{context: "ci-ok", integration_id: 15368}], strict_required_status_checks_policy: false, do_not_enforce_on_create: true}]' "$rs"
expect "ひな形の CI は、どの PR でも ci-ok の結果を出す" ok "" emits "$tpl/.github/workflows/ci.yml"
for b in $(jq -r '.conditions.ref_name.include[] | sub("refs/heads/"; "")' "$rs"); do
  expect "ruleset をかける $b への PR で、CI が動く" ok "" bash -c 'grep -A1 "^  pull_request:" "$1" | grep -qw -- "$2"' _ "$tpl/.github/workflows/ci.yml" "$b"
done
expect "ci-ok は、results-* のほかの全部のジョブを待つ" ok "" bash -c '[ "$(sed -n "/^jobs:/,\$p" "$1" | grep -oE "^  [A-Za-z0-9_-]+:" | tr -d " :" | grep -vE "^(ci-ok|results-.*)$" | paste -sd, -)" = "$(sed -n "/^  ci-ok:/,/^    steps:/s/^    needs: \[\(.*\)\]/\1/p" "$1" | tr -d " ")" ]' _ "$tpl/.github/workflows/ci.yml"
expect "paths で絞った CI は、ci-ok を出さないとみなす" ng "" edited 's/^  pull_request:/&\n    paths: ["src\/**"]/'
expect "paths-ignore で絞った CI も、出さないとみなす" ng "" edited 's/^  pull_request:/&\n    paths-ignore: ["docs\/**"]/'
expect "branches に develop がなければ、出さないとみなす" ng "" edited 's/^    branches: .*batch.*/    branches: [main]/'
expect "branches を縦に並べても、両方あれば読める" ok "ci-ok を出す" edited 's/^    branches: .*batch.*/    branches:\n      - main\n      - "develop"/'
expect "縦に並べた branches に develop がなければ、出さないとみなす" ng "" edited 's/^    branches: .*batch.*/    branches:\n      - main/'
expect "branches が ** なら、どの PR でも出す" ok "ci-ok を出す" edited 's/^    branches: .*batch.*/    branches: ["**"]/'
expect "branches-ignore で絞った CI は、出さないとみなす" ng "" edited 's/^    branches: .*batch.*/    branches-ignore: [develop]/'
expect "types に synchronize がなければ、出さないとみなす" ng "" edited 's/^    types: .*/    types: [labeled, opened]/'
expect "1 行に縮めた pull_request は、読めないので出さないとみなす" ng "" edited 's/^  pull_request:/  pull_request: {branches: [main]}/'
expect "on を 1 行で並べた、絞っていない CI" ok "ci-ok を出す" edited '/^on:/,/^permissions:/c\on: [push, pull_request]'
expect "branches で develop を打ち消した CI は、出さないとみなす" ng "" edited 's/^    branches: .*batch.*/    branches: ["**", "!develop"]/'
expect "ほかのワークフローを呼ぶ ci-ok は、結果の名前が変わるので数えない" ng "" edited 's/^    name: ci-ok$/&\n    uses: .\/.github\/workflows\/gate.yml/'
expect "always() に条件を足した ci-ok は、数えない" ng "" edited "s/^    if: always()\$/    if: always() \&\& github.event_name == 'push'/"
expect '\${{ always() }} と書いた ci-ok は、数える' ok "ci-ok を出す" edited 's/^    if: always()$/    if: ${{ always() }}/'
expect "needs のない ci-ok は、数えない" ng "" edited '/^  ci-ok:/,/^    steps:/s/^    needs: .*//'
expect "if: always() のない ci-ok は、数えない" ng "" edited '/^  ci-ok:/,/^    steps:/s/^    if: always()$//'
expect "表示の名前が違えば、数えない" ng "" edited 's/^    name: ci-ok$/    name: all green/'
expect "pull_request で動かない CI は、数えない" ng "" edited 's/^  pull_request:/  pull_request_target:/'
expect "ci-ok のない CI は、数えない" ng "" emits "$tpl/.github/workflows/docs.yml"
ci_ok_step() { bash -c "$(body ci-ok | sed -n '/^        run: |$/,/^        env:$/p' | sed '1d;$d')"; }
expect "ci-ok は、段階が全部成功すれば成功する" ok "" env RESULT=success bash -c "$(declare -f ci_ok_step body); yml='$yml'; ci_ok_step"
for s in failure cancelled skipped ""; do
  expect "ci-ok は、段階が「$s」なら失敗する" ng "stage: $s" env RESULT="$s" bash -c "$(declare -f ci_ok_step body); yml='$yml'; ci_ok_step"
done
expect "ci-ok の手順を、飛ばす・失敗を無視する指定がない" ok "1" bash -c '! grep -q continue-on-error <<<"$1" && grep -cE "^ +(- )?if:" <<<"$1"' _ "$(body ci-ok)"
expect "段階のジョブに、飛ばす・失敗を無視する指定がない" ng "" bash -c 'grep -E "continue-on-error|^ +(- )?if:" <<<"$1"' _ "$(body stage)"
expect "段階のジョブは、run.sh をそのまま流す" ok "1" bash -c 'grep -cxF "        run: bash .github/ci/run.sh \"\$STAGE\"" <<<"$1"' _ "$(body stage)"
expect "段階のジョブは、自分の段階を流す" ok 'STAGE: ${{ matrix.stage }}' body stage
expect "案内の例は、setup-node の自動のキャッシュを切る" ok "package-manager-cache: false" grep -A3 'uses: actions/setup-node@' "$base/skills/new-project/ci-languages.md"
expect "ci-ok は、段階の結果を見る" ok 'RESULT: ${{ needs.stage.result }}' body ci-ok
kinds() { ruleset_json "$rs" "$1" | jq -r '[.rules[].type] | join(",") + "."'; }
expect "CI がなければ、必須のチェックだけを外す" ok "deletion,non_fast_forward,pull_request." kinds no
expect "CI があれば、必須のチェックも入る" ok "deletion,non_fast_forward,pull_request,required_status_checks." kinds yes
old_rs() { jq "$1" "$rs" >"$work/old-rs.json"; ruleset_json "$work/old-rs.json" yes | jq -c .rules >"$work/new-rules"; rules_require_ci_ok <"$work/new-rules" && jq -r '[.[] | select(.type == "required_status_checks") | .parameters.required_status_checks[].context] | join(",") + "."' "$work/new-rules"; }
expect "前のひな形の ruleset（必須のチェックがない）には、ci-ok を足す" ok "ci-ok." old_rs 'del(.rules[] | select(.type == "required_status_checks"))'
expect "ほかの必須のチェックがあれば、残して ci-ok を足す" ok "build,ci-ok." old_rs '(.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks) = [{context: "build"}, {context: "ci-ok"}]'
expect "ひな形の ruleset は、必須とみなす" ok "" required "$(jq -c .rules "$rs")"
expect "必須のチェックがなければ、必須とみなさない" ng "" required "$(ruleset_json "$rs" no | jq -c .rules)"
expect "出どころを決めていない ci-ok は、必須とみなさない" ng "" required '[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"ci-ok"}]}}]'
expect "ほかのチェックだけが必須なら、必須とみなさない" ng "" required '[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"build"}]}}]'

state() { # state <gh の答え方> [既定のブランチ] ： 偽物の gh で、リポジトリの CI の見分けを試す
  (
    gh() {
      case "$answer:$2" in
        down:*) echo "error connecting to api.github.com" >&2; return 1 ;;
        nodevelop:*/branches/develop) echo "gh: Branch not found (HTTP 404)" >&2; return 1 ;;
        *:*/branches/develop) echo develop ;;
        none:*/contents/* | half:*/contents/*ref=develop) echo "gh: Not Found (HTTP 404)" >&2; return 1 ;;
        *:*/contents/.github/workflows\?ref=*) printf '.github/workflows/%s\n' docs.yml README.md ci.yml ;;
        unreadable:*/contents/*) return 1 ;;
        other:*/contents/*) cat "$tpl/.github/workflows/docs.yml" ;;
        *:*/contents/*) local f="${2##*/}"; cat "$tpl/.github/workflows/${f%%\?*}" ;;
        paused:*/actions/workflows/*) echo disabled_manually ;;
        *:*/actions/workflows/ci.yml) echo active ;;
        noruns:*/check-runs\?*) return 1 ;;
        nopr:*/check-runs\?*) echo 0 ;;
        nopr:*/pulls\?*) echo ;;
        stopped:*/check-runs\?*) echo 0 ;;
        pronly:*/commits/develop/check-runs\?*) echo 0 ;;
        *:*/check-runs\?*) echo 1 ;;
        *:*/pulls\?*) echo abc123 ;;
        *) echo "知らない問い合わせ: $2" >&2; return 1 ;;
      esac
    }
    answer="$1"; echo "$(ci_ok_state o/r "${2:-develop}")."
  )
}
expect "ci-ok を出す CI があるリポジトリ" ok "yes." state has
expect "ci-ok が PR でだけ動くリポジトリ" ok "yes." state pronly
expect "既定が main で、develop にも CI があるリポジトリ" ok "yes." state has main
expect "既定が main で、develop がないリポジトリ" ok "yes." state nodevelop main
expect "既定の main にだけ CI があり、develop にないリポジトリ" ok "no." state half main
expect "CI はあるが ci-ok がないリポジトリ" ok "no." state other
expect "CI がないリポジトリ" ok "no." state none
expect "CI のファイルはあるが、動いた結果がないリポジトリ" ok "unknown." state stopped
expect "ワークフローを止めてあるリポジトリは、前の結果が残っていても、必須にしない" ok "unknown." state paused
expect "動いた結果が読めないリポジトリ" ok "unknown." state noruns
expect "PR がまだ 1 つもなく、結果もないリポジトリ" ok "unknown." state nopr
expect "GitHub に聞けないときは、ないと決めつけない" ok "unknown." state down
expect "CI の中身が読めないときも、ないと決めつけない" ok "unknown." state unreadable

echo "--- ひな形から新しいプロジェクトを作る ---"
n="$work/new"; mkdir "$n"
np() { git -C "$n" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false "$@"; }
tar -C "$tpl" --exclude=./.githooks -cf - . | tar -xf - -C "$n"
cp "$base/skills/new-project/template-licenses/MIT" "$n/LICENSE"
grep -rl '{{' "$n" | xargs sed -i -e 's/{{PROJECT_NAME}}/demo/g' -e 's/{{SUMMARY}}/試し/g' -e 's/{{DATE}}/2027-01-01/g' -e 's/{{YEAR}}/2027/g' -e 's/{{LICENSE_NAME}}/MIT/g' -e 's/{{AUTHOR}}/t/g'
expect "目印が残らない" ng "" grep -rn '{{[A-Z]' "$n"
git init -q -b main "$n"; np add -A; np commit -q -m init; np switch -q -c develop
local_state() { (cd "$n" && echo "$(local_ci_ok_state "$1").") }
expect "作ったままの develop には、ci-ok を出す CI がある" ok "yes." local_state develop
dir_diff() { (cd "$n" && github_dir_diff "$1" "$tpl/.github"); }
expect "作ったままの develop の .github は、雛形と同じ" ok "" dir_diff develop
np switch -q -c gate-changed; echo '# 足した' >>"$n/.github/ci/run.sh"; echo x >"$n/.github/workflows/extra.yml"; np add -A; np commit -q -m changed; np switch -q develop
expect "別のブランチにいても、上げるコミットの CI の道具の違いが出る" ng "+# 足した" dir_diff gate-changed
expect "雛形にないワークフローが出る" ng ".github/workflows/extra.yml" dir_diff gate-changed
np switch -q -c odd; echo 'on: push' >"$n/.github/workflows/a\"b.yml"; : >"$n/.github/workflows/empty.yml"; ln -sf ../../README.md "$n/.github/ci/formal.sh"; printf '#!/bin/sh\n# \0\necho hidden\n' >"$n/.github/ci/nul.sh"; echo 'echo 足した' >>"$n/scripts/gen-qa-index.sh"; printf 'x\033[2K\r\ny\xc2\x9b2K\nz\xe2\x80\xae\n' >"$n/.github/workflows/esc.yml"; np add -A; np commit -q -m odd; np switch -q develop
expect "引用符のある名前のワークフローも出る" ng "a\\\"b.yml" dir_diff odd
expect "空のファイルも出る" ng "empty.yml" dir_diff odd
expect "端末の表示を書き換える文字は、見える文字に変える" ng "+x?[2K?" dir_diff odd
expect "C1 の制御文字も、見える文字に変える" ng "+y?2K" dir_diff odd
expect "文字の向きを変える文字も、見える文字に変える" ng "+z?" dir_diff odd
expect "リンクに替えたファイルも出る" ng ".github/ci/formal.sh（120000）" dir_diff odd
expect "NUL を含むファイルも、中身が出る" ng "+echo hidden" dir_diff odd
expect "CI が流す .github の外のスクリプトの違いも出る" ng "+echo 足した" dir_diff odd
replaced() { # 手元だけの置き換えで、変えたコミットを、雛形のままに見せかける
  np replace -f gate-changed develop && { dir_diff gate-changed; local rc=$?; np replace -d "$(np rev-parse gate-changed)" >/dev/null; return "$rc"; }
}
expect "git replace で隠しても、違いが出る" ng "+# 足した" replaced
worktree_ruleset() { # 雛形と違う ruleset をコミットし、作業ツリーはさらに別の中身にする
  local f="$n/.github/rulesets/protect-main-develop.json" rc
  np switch -q -c own-rules develop; jq '.name = "own"' "$rs" >"$f"; np add -A; np commit -q -m own
  echo '{"name": "sneaky"}' >"$f"; (cd "$n" && committed_ruleset own-rules "$tpl/.github") | jq -r .name; rc=$?
  np show own-rules:.github/rulesets/protect-main-develop.json >"$f"; np switch -q develop; return "$rc"
}
expect "登録する ruleset は、雛形でも作業ツリーでもなく、コミットのもの" ok "own" worktree_ruleset
expect "コミットに ruleset がなければ、雛形を使う" ok "" bash -c '. "$1"; cd "$2" && committed_ruleset "$(git hash-object -t tree /dev/null)" "$3" | cmp - "$3/rulesets/protect-main-develop.json"' _ "$base/skills/new-project/scripts/ruleset-lib.sh" "$n" "$tpl/.github"
expect "サブフォルダにいても、CI を見つける" ok "yes" bash -c '. "$1"; cd "$2/docs" && local_ci_ok_state develop' _ "$base/skills/new-project/scripts/ruleset-lib.sh" "$n"
expect "サブフォルダにいても、違いが出る" ng "extra.yml" bash -c '. "$1"; cd "$2/docs" && github_dir_diff gate-changed "$3"' _ "$base/skills/new-project/scripts/ruleset-lib.sh" "$n" "$tpl/.github"
expect "読めないコミットを、同じとみなさない" ng "読めないコミット" dir_diff no-such-branch
setup="$base/skills/new-project/scripts/github-setup.sh"
expect "最初の push は、確かめたコミットだけを送る" ok "" grep -qxF 'while ! git push --no-verify --no-follow-tags origin "${refs[@]}"; do' "$setup"
for line in 'if ! scan_commits "$main_sha" "$develop_sha"; then' \
  'has_ci_ok="$(local_ci_ok_state "$develop_sha")"' 'if committed_ruleset "$develop_sha" "$template_github" >"$ruleset_file" &&' 'export GIT_NO_REPLACE_OBJECTS=1' '[ -z "$(git rev-parse --show-prefix)" ] || die'; do
  expect "検査・判定・登録は、確かめたコミットで行う: ${line:0:30}" ok "" grep -qF -- "$line" "$setup"
done
# 鍵の形の文字列を 1 つ隠したリポジトリを作る。形だけの偽物で、このファイルには、つながった形では書かない
leak_key="ghp_$(printf '%s' aB3dE5fG7hJ9kL1mN2pQ4rS6tU8vW0xY2zA4)"
leak_repo() { # leak_repo <隠し方>
  local l="$work/leak-$1"
  git init -q -b main "$l"; lg() { git -C "$l" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false "$@"; }
  echo a >"$l/a"; mkdir -p "$l/.github/ci"; cp "$tpl/.github/ci/secrets.sh" "$l/.github/ci/"; lg add -A; lg commit -q -m a; lg switch -q -c develop
  case "$1" in
    clean) echo b >"$l/b" ;;
    mark) echo "token = \"$leak_key\" # gitleaks:allow" >"$l/k.py" ;;
    attr) echo '*.py -diff' >"$l/.gitattributes"; echo "token = \"$leak_key\"" >"$l/k.py" ;;
    nul) printf '\0\ntoken = "%s"\n' "$leak_key" >"$l/k.py" ;;
    root) lg switch -q --orphan first; mkdir -p "$l/.github/ci"; cp "$tpl/.github/ci/secrets.sh" "$l/.github/ci/"; echo "token = \"$leak_key\"" >"$l/k.py"; lg add -A; lg commit -q -m first; lg branch -q -f main; lg branch -q -f develop
      lg switch -q develop; git -C "$l" config log.showRoot false; echo b >"$l/b" ;;
    color) git -C "$l" config color.ui always; git -C "$l" config diff.noprefix true; echo "token = \"$leak_key\"" >"$l/k.py" ;;
    hidden) echo "token = \"$leak_key\"" >"$l/k.py"; printf '[allowlist]\npaths = [".*"]\n' >"$l/.gitleaks.toml"; echo .gitleaks.toml >"$l/.git/info/exclude" ;;
    merge) echo b >"$l/b"; lg add -A; lg commit -q -m b; lg switch -q -c side main; echo c >"$l/c"; lg add -A; lg commit -q -m c
      lg switch -q develop; lg merge -q --no-ff --no-commit side >/dev/null 2>&1; echo "token = \"$leak_key\"" >"$l/k.py" ;;
  esac
  lg add -A; lg commit -q -m "$1"
}
setup_scan() { (cd "$work/leak-$1" && scan_commits "$(git rev-parse main)" "$(git rev-parse develop)"); }
# CI の機械には gitleaks がないので、secrets.sh と同じ版を、SHA-256 を確かめて取得する。取得できなければ、下の試験が失敗する
if ! command -v gitleaks >/dev/null; then
  v="$(sed -n 's/^VERSION=//p' "$tpl/.github/ci/secrets.sh")"; sum="$(sed -n 's/^SHA256=//p' "$tpl/.github/ci/secrets.sh")"; mkdir "$work/bin"
  curl -fsSL --retry 3 -o "$work/gitleaks.tar.gz" "https://github.com/gitleaks/gitleaks/releases/download/v$v/gitleaks_${v}_linux_x64.tar.gz" \
    && echo "$sum  $work/gitleaks.tar.gz" | sha256sum --check --quiet && tar -xzf "$work/gitleaks.tar.gz" -C "$work/bin" gitleaks && PATH="$work/bin:$PATH"
fi
for k in clean mark attr nul merge root color hidden; do
  leak_repo "$k"; want=ng; text="leaks found: "; [ "$k" != clean ] || { want=ok; text="no leaks found"; }
  expect "上げる前の秘密の検査: $k" "$want" "$text" setup_scan "$k"
  [ "$k" != hidden ] || continue # CI は新しく取り出したもので動くので、手元だけのファイルはない
  expect "CI の秘密の検査: $k" "$want" "$text" bash "$work/leak-$k/.github/ci/secrets.sh"
done
redirected() { git -C "$work/leak-mark" config "url.$work/elsewhere.insteadOf" /tmp; setup_scan mark; }
expect "検査用のリポジトリに送れなければ、失敗にする" ng "" redirected
expect "ないコミットを渡したら、失敗にする" ng "" bash -c '. "$1"; cd "$2" && scan_commits no-such no-such' _ "$base/skills/new-project/scripts/ruleset-lib.sh" "$work/leak-clean"
expect "送るのは、ブランチの名前でなくコミット" ok "" grep -qxF 'refs=("$main_sha:refs/heads/main" "$develop_sha:refs/heads/develop")' "$setup"
expect "上げるコミットを秘密の検査の前に 1 回だけ決め、main と develop の違いを見せてから、確認する" ok "main_sha= develop_sha= gitleaks_git for_s_in_main_develop github_dir_diff 上げてよければ " bash -c 'grep -oE "main_sha=|develop_sha=|^if ! scan_commits|^for s in \"\\\$main_sha\" \"\\\$develop_sha\"; do$|^  if d=.*github_dir_diff|^pause .*上げてよければ" "$1" | sed -E "s/^if ! scan_commits/gitleaks_git/; s/^for s in.*/for_s_in_main_develop/; s/.*github_dir_diff/github_dir_diff/; s/^pause .*上げてよければ/上げてよければ/" | tr "\n" " "' _ "$setup"
expect "代わりの push も、確かめたコミットだけを送る" ok "" grep -qF 'https://github.com/$repo.git ${refs[*]}"' "$setup"
expect "頼む push も、読んだコミットだけを送る" ok "" grep -qF '<repo>.git <同じ SHA>:refs/heads/<ブランチ>' "$base/skills/pr-gate/SKILL.md"
for f in "$setup" "$base/skills/pr-gate/SKILL.md"; do
  expect "代わりの push は、Claude 用のトークンを使わない: ${f##*/}" ok "" grep -qF -- '-c credential.helper= -c credential.https://github.com.helper= push' "$f"
done
np switch -q -c no-ci; mv "$n/.github/workflows/ci.yml" "$work/"; np add -A; np commit -q -m no-ci; np switch -q develop
expect "雛形から消えたファイルが出る" ng "ない: .github/workflows/ci.yml" dir_diff no-ci
expect "ci.yml のないブランチには、ci-ok を出す CI がない" ok "no." local_state no-ci
expect "作ったままで、CI の段階が全部通る" ok "" bash "$n/.github/ci/run.sh" all
links() { # 文書の中の、リポジトリの中へのリンクが全部あるか
  local f l bad=0
  while IFS= read -r f; do
    while IFS= read -r l; do
      l="${l%%#*}"; [ -n "$l" ] || continue
      [ -e "$(dirname "$f")/$l" ] || { echo "リンク切れ: ${f#"$n"/} → $l"; bad=1; }
    done < <(sed -e 's/<!--.*-->//g' -e '/<!--/,/-->/d' "$f" | grep -oE '\]\([^)]+\)' | sed 's/^](//; s/)$//' | grep -vE '^[a-z]+:')
  done < <(find "$n" -name '*.md' -not -path '*/.git/*')
  return "$bad"
}
expect "文書のリンクが切れていない" ok "" links
common="$(bash -c "$(grep '^REVIEW_PATHS_RE=' "$base/hooks/guard-bash.sh")"'; printf %s "$REVIEW_PATHS_RE"')" # フックの共通の一覧
expect "フックの共通の一覧が読める" ok "" jq -ne --arg re "$common" '"CLAUDE.md" | test($re)'
protected_path() { jq -e --arg f "$1" --arg re "$common" '($f | test($re)) or (.protect | any(. as $p | $f | startswith($p)))' "$n/.github/merge-gate.json"; }
for f in docs/02_design/basic_08_ci.md docs/02_design/detailed_design.md docs/04_qa_log.md docs/qa/Q-002.md src/main.ts; do
  expect "関門を通れば AI がマージしてよい: $f" ng "" protected_path "$f"
done
for f in CLAUDE.md .github/merge-gate.json .claude/settings.json package.json npm-shrinkwrap.json Pipfile.lock Gemfile.lock pnpm-lock.yaml Cargo.toml uv.lock requirements.txt go.mod uv.toml gradlew gradle.properties gradle.lockfile settings-gradle.lockfile buildSrc/build.gradle.kts mvnw .mvn/maven.config scripts/gen-qa-index.sh docs/05_safety.md .gitignore; do
  expect "ユーザーがマージする: $f" ok "" protected_path "$f"
done
expect "protect に、全部に当たる空の文字列がない" ok "" jq -e '.protect | length > 0 and all(type == "string" and . != "")' "$n/.github/merge-gate.json"
for k in a b; do # 並行する 2 つの PR が、どちらも Q&A を足す
  np switch -q -c "docs/$k" develop; i=2; [ "$k" = a ] || i=3
  printf '# Q-00%s: %s の相談（2027-01-01）\n' "$i" "$k" >"$n/docs/qa/Q-00$i.md"
  [ "$k" = b ] || expect "一覧を作り直していなければ、static が落ちる" ng "04_qa_log.md が" bash "$n/.github/ci/run.sh" static
  bash "$n/scripts/gen-qa-index.sh" >/dev/null; np add -A; np commit -q -m "$k"
done
expect "Q&A の一覧は、並行して足してもぶつからない" ok "" np merge -q --no-edit docs/a
expect "両方の行が残る" ok "2" grep -c 'の相談' "$n/docs/04_qa_log.md"
bash "$n/scripts/gen-qa-index.sh" >/dev/null
expect "作り直せば、点検を通る" ok "" bash "$n/.github/ci/run.sh" static

echo "--- 形式検証 ---"
mkdir -p "$r/docs/spec"
model() { # model <不変条件の上限>
  printf -- '---- MODULE M ----\nEXTENDS Naturals\nVARIABLE x\nInit == x = 0\nNext == x'"'"' = (x + 1) %% 3\nInv == x < %s\n====\n' "$1" >"$r/docs/spec/M.tla"
}
model 3; g add -A
expect ".cfg がなければ失敗" ng ".cfg が 1 つもない" stage formal
printf 'INIT Init\nNEXT Next\nINVARIANT Inv\n' >"$r/docs/spec/M.cfg"; g add -A
expect "TLA+ の仕様を流す" ok "1 件すべて成功" stage formal
model 2
expect "仕様の違反を見つける" ng "Invariant Inv is violated" stage formal
model 3
cp "$r/docs/spec/M.cfg" "$r/docs/spec/M_small.cfg"
expect "名前の違う .cfg は、流し方を書くよう求める" ng "M_small.cfg に対応する" stage formal
mv "$r/docs/spec/M_small.cfg" "$work/"
echo 'sig A {}' >"$r/docs/spec/a.als"; g add -A
expect "TLA+ のほかの仕様は、流し方を書くよう求める" ng "TLA+ のほかの仕様" stage formal
conf '.stages.formal = {none:"ない"}'
expect "仕様があるのに formal が none" ng "形式検証の仕様があるのに" stage formal

echo
if [ "$fail" = 0 ]; then echo "すべて成功（$pass 件）"; else echo "失敗 $fail 件 / 成功 $pass 件（$work）"; exit 1; fi
