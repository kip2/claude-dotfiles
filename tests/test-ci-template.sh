#!/usr/bin/env bash
# マージの関門の CI のひな形（skills/new-project/template/.github/）と、pr-gate スキルのスクリプトのテスト。
# 使い方: bash tests/test-ci-template.sh
# 一時ディレクトリに git リポジトリを作り、ひな形を写して、実際に流す。形式検証は本物の TLC を使う（初回だけ取得する）。
set -uo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
base="$repo"; [ -d "$repo/global" ] && base="$repo/global" # claude-project-template では global/ の下にある
install="$base/skills/pr-gate/scripts/install-ci.sh"
review="$base/skills/pr-gate/scripts/check-review.sh"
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

echo "--- レビューの結果の確認 ---"
S=0123456789abcdef0123456789abcdef01234567
sed -n '/^<!-- ai-review-gate -->$/,/^````$/p' "$base/skills/pr-gate/SKILL.md" | sed '$d' | sed "s/<先頭のコミットの SHA（40 桁）>/$S/" >"$work/review.md"
expect "SKILL.md の例が、そのまま関門を通る形になっている" ok "問題なし" bash "$review" "$work/review.md" "$S"
expect "違うコミットのレビュー" ng "先頭のコミットと違う" bash "$review" "$work/review.md" "${S/0/1}"
sed 's/"status": "fixed"/"status": "open"/' "$work/review.md" >"$work/review2.md"
expect "未対応の指摘" ng "未対応" bash "$review" "$work/review2.md" "$S"

echo
if [ "$fail" = 0 ]; then echo "すべて成功（$pass 件）"; else echo "失敗 $fail 件 / 成功 $pass 件（$work）"; exit 1; fi
