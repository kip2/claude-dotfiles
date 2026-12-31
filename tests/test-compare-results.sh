#!/usr/bin/env bash
# テストの結果を比べる道具（.github/ci/compare-results.py）のテスト。本体のものと、new-project のひな形のものは同じ中身。
# 使い方: bash tests/test-compare-results.sh
# JUnit の XML と LCOV を手で作り、「減っていない（通る）」「ユーザーに回す（回る）」の判断を確かめる。
set -uo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
base="$repo"; [ -d "$repo/global" ] && base="$repo/global" # claude-project-template では global/ の下にある
tool="$base/skills/new-project/template/.github/ci/compare-results.py"
work="$(mktemp -d)" # 終わっても残る
i=0; pass=0; fail=0

# 結果のファイルを作る。名前の頭の - は飛ばした、! は失敗した、~ はエラーのテスト
xml() { # xml <フォルダ> <名前...>
  local d="$1" n; shift
  { echo '<?xml version="1.0" encoding="UTF-8" ?><testsuites><testsuite name="s">'
    for n in "$@"; do
      case "$n" in
        -*) echo "<testcase classname=\"t.js\" name=\"${n#-}\"><skipped/></testcase>" ;;
        !*) echo "<testcase classname=\"t.js\" name=\"${n#!}\"><failure message=\"x\"/></testcase>" ;;
        '~'*) echo "<testcase classname=\"t.js\" name=\"${n#\~}\"><error message=\"x\"/></testcase>" ;;
        *) echo "<testcase classname=\"t.js\" name=\"$n\"></testcase>" ;;
      esac
    done
    echo '</testsuite></testsuites>'; } >"$d/tests.xml"
}
lcov() { # lcov <フォルダ> <ファイル:通った行の数/測った行の数...>
  local d="$1" s n k; shift
  for s in "$@"; do
    n="${s##*:}"; echo "TN:"; echo "SF:${s%:*}"
    for ((k = 1; k <= ${n#*/}; k++)); do echo "DA:$k,$((k <= ${n%/*} ? 3 : 0))"; done
    echo end_of_record
  done >"$d/lcov.info"
}
conf() { printf '{"version":1,"results":%s}\n' "$1" >"$work/$i/conf.json"; }
changed() { # changed <状態 ファイル...> ： git diff --name-status -z の形。差分は、どのファイルも、残っている行がない形にする
  : >"$work/$i/changed"; : >"$work/$i/diff"
  while [ $# -gt 0 ]; do printf '%s\0%s\0' "$1" "$2" >>"$work/$i/changed"; printf 'diff --git a/%s b/%s\n@@ -1,900 +1,900 @@\n' "$2" "$2" >>"$work/$i/diff"; shift 2; done
}
hunk() { # hunk <@@ の行...> ： src/b.js だけを、この形で変えたことにする
  changed M src/b.js; { echo "diff --git a/src/b.js b/src/b.js"; printf '%s\n' "$@"; } >"$work/$i/diff"
}
gone() { mv "$1" "$1.gone"; }
reset() { # 新しいフォルダに、向き先と PR が同じ状態を作る。src/a.js は変えていない、src/b.js は変えた
  local d
  i=$((i + 1)); b="$work/$i/base"; h="$work/$i/head"; mkdir -p "$b" "$h"
  for d in "$b" "$h"; do xml "$d" one two three; lcov "$d" src/a.js:10/10 src/b.js:90/100; echo ok >"$d/status"; echo /repo >"$d/root"; done
  conf '{"jobs":["results-kept"],"run":"x","coverage":true,"slack_lines":0}'
  changed M src/b.js M t.js
  printf '%s\0' src/a.js src/b.js src/c.js t.js >"$work/$i/base-files"; printf '%s\0' src/a.js src/b.js src/c.js src/new.js t.js >"$work/$i/head-files"
}
compare() { python3 -I "$tool" --config "$work/$i/conf.json" --base "$b" --head "$h" --changed "$work/$i/changed" --diff "$work/$i/diff" --base-files "$work/$i/base-files" --head-files "$work/$i/head-files" 2>&1; }
t() { # t <名前> <通る|回る> <出力に含むべき文字列>
  local out rc=通る code=0
  out="$(compare)" || { code=$?; rc=回る; }
  # 判断して回したとき（1）と、道具が落ちたとき（ほか）を取り違えない
  if [ "$rc" = "$2" ] && [ "$code" -le 1 ] && [[ "$out" != *Traceback* ]] && [[ "$out" == *"$3"* ]]; then pass=$((pass + 1)); echo "ok    $1"
  else fail=$((fail + 1)); echo "FAIL  $1（期待 $2「$3」、実際 $rc、終了コード $code）"; printf '%s\n' "$out" | tail -8 | sed 's/^/      /'; fi
  reset
}
reset

echo "--- 設計の表の例 ---"
t "何も変わらない" 通る "減っていない"
xml "$h" one two three four; t "テストを足す" 通る ""
xml "$h" one two -three; t "skip を付ける" 回る "three"
xml "$h" one; t "設定でテストを外す" 回る "two"
xml "$h" one two dummy; lcov "$h" src/a.js:7/10 src/b.js:90/100; t "1 件消し、無意味な 1 件を足す（網羅率が下がる）" 回る "src/a.js"
lcov "$h" src/a.js:7/10 src/b.js:90/100; t "テストの中身を空にする" 回る "src/a.js"
lcov "$h" src/b.js:90/100; t "網羅率の対象からファイルを外す" 回る "src/a.js"
xml "$h" one two renamed; t "名前だけ変える（消えた数と増えた数が同じ）" 通る "renamed"
lcov "$h" src/a.js:10/10 src/b.js:90/100 src/new.js:0/50; changed A src/new.js; t "新しいソースにテストがない" 通る ""

echo "--- テストの名前 ---"
xml "$h" one two r1 r2; t "消えた数より増えた数が多いのは、名前を変えただけではない" 回る "three"
xml "$h" one r1; t "消えた数より増えた数が少ない" 回る "three"
xml "$h" one two -three renamed; t "飛ばして 1 件足しても、名前を変えたとはみなさない" 回る "three"
xml "$h" one two '-three（あとで）' dummy; t "名前を変えて飛ばしても、名前を変えただけとはみなさない" 回る "three"
xml "$b" one two three -off; xml "$h" one two renamed -off; t "前から飛ばしていたテストがあっても、名前の変更は通る" 通る "renamed"
echo '<testsuites><testcase classname="t.js" name="one"/><testcase classname="t.js" name="two"/><testcase classname="t.js" name="DISABLED_three" status="notrun" result="suppressed"/></testsuites>' >"$h/tests.xml"; t "動かしていない（notrun）テストは、通ったと数えない" 回る "three"
for a in 'status="notrun"' 'status="disabled"' 'result="suppressed"' 'result="skipped"'; do
  echo "<testsuites><testcase classname=\"t.js\" name=\"one\"/><testcase classname=\"t.js\" name=\"two\"/><testcase classname=\"t.js\" name=\"three\" $a/></testsuites>" >"$h/tests.xml"
  t "動かしていないテストは、通ったと数えない（$a）" 回る "飛ばされたテスト"
done
seq 1 200 | sed 's/^/old/' >"$work/old"; seq 1 200 | sed 's/^/new/' >"$work/new"
mapfile -t many <"$work/old"; xml "$b" "${many[@]}"; mapfile -t many <"$work/new"; xml "$h" "${many[@]}"; t "名前の変更が多くても、名前を全部出す" 通る "new99"
xml "$h" one two '!three' renamed; t "失敗したテストがあれば回す" 回る "失敗"
xml "$h" one two three '~four'; t "エラーのテストがあれば回す" 回る "失敗"
xml "$b" one two three -off; xml "$h" one two off; t "飛ばしていたテストを動かしても、増えた名前に数えない" 回る "three"
xml "$b" one two two; xml "$h" one two; t "同じ名前のテストが減る" 回る "two"
xml "$b" one two two; xml "$h" one two uno; t "同じ名前のテストの 1 つを変える" 通る "uno"
xml "$h" one two renamed; conf '{"jobs":["k"],"run":"x","coverage":false}'; t "網羅率を取らないリポジトリでは、名前の変更も回す" 回る "three"
conf '{"jobs":["k"],"run":"x","coverage":false}'; gone "$b/lcov.info"; gone "$h/lcov.info"; t "網羅率を取らないリポジトリは、名前だけで比べる" 通る ""

echo "--- 網羅率 ---"
lcov "$h" src/a.js:9/10 src/b.js:90/100; t "変えていないファイルで、通った行が 1 行減る" 回る "src/a.js"
lcov "$b" src/a.js:9/10 src/b.js:90/100; lcov "$h" src/a.js:9/9 src/b.js:90/100; t "変えていないファイルで、測った行が 1 行減る" 回る "src/a.js"
xml "$h" one two dummy; lcov "$b" src/a.js:5/10; { echo SF:src/a.js; for k in 1 2 3 4 5; do echo "DA:$k,0"; done; for k in 6 7 8 9 10; do echo "DA:$k,1"; done; echo end_of_record; } >"$h/lcov.info"
t "変えていないファイルで、数は同じでも、通っていた行が通らなくなる" 回る "5 行"
lcov "$b" src/a.js:5/10; { echo SF:src/a.js; for k in 1 2 3 4 5; do echo "DA:$k,1"; done; for k in 21 22 23 24 25; do echo "DA:$k,0"; done; echo end_of_record; } >"$h/lcov.info"
t "変えていないファイルで、数は同じでも、測っていた行が測られなくなる" 回る "src/a.js"
lcov "$b" src/a.js:5/10; lcov "$h" src/a.js:8/12; t "変えていないファイルで、通る行と測る行が増えるだけなら通る" 通る ""
lcov "$h" src/a.js:9/10 src/b.js:90/100; conf '{"jobs":["k"],"run":"x","coverage":true,"slack_lines":1}'; t "slack_lines の幅の中なら通る" 通る ""
for k in 1:通る 2:回る; do
  lcov "$b" src/a.js:5/10; lcov "$h" "src/a.js:5/$((10 - ${k%:*}))"; conf '{"jobs":["k"],"run":"x","coverage":true,"slack_lines":1}'
  t "slack_lines が 1 で、測られなくなった行が ${k%:*} 行なら${k#*:}" "${k#*:}" ""
done
lcov "$b" src/a.js:10/10 src/c.js:10/10; lcov "$h" src/a.js:9/10 src/c.js:9/10; conf '{"jobs":["k"],"run":"x","coverage":true,"slack_lines":1}'; t "slack_lines は、全部のファイルの合計で数える" 回る "src/c.js"
lcov "$h" src/a.js:10/10 src/b.js:89/100; t "変えたファイルの割合が、ちょうど 1 ポイント下がる" 通る ""
lcov "$h" src/a.js:10/10 src/b.js:88/100; t "変えたファイルの割合が、1 ポイントを超えて下がる" 回る "src/b.js"
lcov "$h" src/a.js:10/10 src/b.js:45/50; t "変えたファイルが短くなっても、割合が同じなら通る" 通る ""
lcov "$h" src/a.js:10/10 src/b.js:0/0; t "変えたファイルに、測れる行がなくなる" 回る "src/b.js"
lcov "$h" src/a.js:10/10; t "変えたファイルが、網羅率の対象から外れる" 回る "src/b.js"
lcov "$h" src/a.js:10/10; changed D src/b.js; t "消したソースは比べない" 通る ""
lcov "$b" /repo/src/a.js:10/10 /repo/src/b.js:90/100; lcov "$h" /repo/src/a.js:10/10 /repo/src/b.js:89/100; t "絶対パスの網羅率も、変えたファイルと突き合わせる" 通る ""
cp "$h/lcov.info" "$work/twice"; cat "$work/twice" >>"$h/lcov.info"; t "同じファイルが 2 回出ても、行は 1 回だけ数える" 通る ""
lcov "$h" src/a.js:0/10; cp "$h/lcov.info" "$work/twice"; lcov "$h" src/a.js:10/10 src/b.js:90/100; cat "$work/twice" >>"$h/lcov.info"; t "同じファイルが 2 回出たら、どちらかで通った行は通ったと数える" 通る ""

# 変えたファイルに残っている行は、書き換えた所の分だけ番号をずらして突き合わせる
lcov "$b" src/b.js:90/100; { echo SF:src/b.js; for ((k = 1; k <= 300; k++)); do echo "DA:$k,$((k <= 70 || k > 100))"; done; echo end_of_record; } >"$h/lcov.info"
xml "$h" one two dummy; hunk '@@ -100,0 +101,200 @@'; t "通る行を足して割合を保っても、残っている行が通らなくなれば回す" 回る "20 行"
lcov "$b" src/b.js:100/100; { echo SF:src/b.js; for ((k = 6; k <= 100; k++)); do echo "DA:$k,1"; done; echo end_of_record; } >"$h/lcov.info"
hunk '@@ -0,0 +1,5 @@' '@@ -96,5 +100,0 @@'; t "前に 5 行足し、後ろの 5 行を消しただけなら通る" 通る ""
lcov "$b" src/b.js:100/100; { echo SF:src/b.js; for ((k = 1; k <= 100; k++)); do echo "DA:$k,$((k != 50 && k != 51))"; done; echo end_of_record; } >"$h/lcov.info"
hunk '@@ -51 +51 @@'; t "割合が下がったときは、残っている行の数も出す" 回る "1 行"
lcov "$b" src/b.js:100/100; { echo SF:src/b.js; for ((k = 1; k <= 200; k++)); do echo "DA:$k,$((k != 50))"; done; echo end_of_record; } >"$h/lcov.info"
hunk '@@ -100,0 +101,100 @@'; t "残っている行が通らなくなるのが、測った行の 1% までなら通る" 通る ""
lcov "$b" src/b.js:100/100; { echo SF:src/b.js; for ((k = 1; k <= 200; k++)); do echo "DA:$k,$((k != 49 && k != 50))"; done; echo end_of_record; } >"$h/lcov.info"
hunk '@@ -100,0 +101,100 @@'; t "割合が 1 ポイントしか下がらなくても、残っている行が測った行の 1% を超えて通らなくなれば回す" 回る "2 行"
printf 'diff --git a/x b/x\n' >"$work/$i/diff"; t "差分と、変えたファイルの一覧の数が合わない" 回る "差分"
{ echo SF:src/b.js; for ((k = 1; k <= 300; k++)); do echo "DA:$k,$((k <= 70 || k > 100))"; done; echo end_of_record; } >"$h/lcov.info"
lcov "$b" src/b.js:90/100; hunk '@@ -100,0 +101,200 @@' $'+x\r@@ -1,100 +1,100 @@'; t "差分の中身の行を、書き換えた所の印と取り違えない" 回る "20 行"

echo "--- 測れていないものは、通さない ---"
xml "$b"; t "main 側が 0 件" 回る "0 件"
xml "$b" -one; t "main 側が、飛ばしたテストだけ" 回る "0 件"
echo failed >"$b/status"; t "main 側のテストが失敗した" 回る "向き先"
echo failed >"$h/status"; t "PR 側のテストが失敗した" 回る "PR"
gone "$b/status"; t "main 側の状態がない" 回る "向き先"
gone "$b"; t "main 側の結果がまるごとない" 回る "向き先"
gone "$b/tests.xml"; t "main 側の結果のファイルがない" 回る "tests.xml"
gone "$h/tests.xml"; t "PR 側の結果のファイルがない" 回る "tests.xml"
echo '<testsuites><testcase' >"$b/tests.xml"; t "main 側の XML が壊れている" 回る "tests.xml"
echo '<testsuites><testcase' >"$h/tests.xml"; t "PR 側の XML が壊れている" 回る "tests.xml"
echo '<testsuites><testcase classname="t.js"/></testsuites>' >"$h/tests.xml"; t "名前のないテスト" 回る "tests.xml"
gone "$b/lcov.info"; t "main 側の網羅率がない" 回る "lcov.info"
gone "$h/lcov.info"; t "PR 側の網羅率がない" 回る "lcov.info"
: >"$b/lcov.info"; t "main 側の網羅率が空" 回る "lcov.info"
printf 'SF:src/a.js\nDA:x,1\nend_of_record\n' >"$b/lcov.info"; t "網羅率の行が壊れている" 回る "lcov.info"
printf 'DA:1,1\n' >"$b/lcov.info"; t "ファイルの名前のない網羅率" 回る "lcov.info"
lcov "$b" a.js:10/10; lcov "$h" a.js:10/10; t "リポジトリの先頭からのパスでない網羅率は、確かめられない" 回る '`a.js`'
gone "$work/$i/head-files"; t "ファイルの一覧がない" 回る "一覧"
gone "$work/$i/changed"; t "変えたファイルの一覧がない" 回る "変えたファイル"
printf 'M\0' >"$work/$i/changed"; t "変えたファイルの一覧が途中で切れている" 回る "変えたファイル"
conf '{"none":"理由"}'; t "設定が none なら、減っていないとは言わない" 回る "設定"
conf 'null'; t "設定に results がない" 回る "設定"
conf '{"jobs":["k"],"run":"x","coverage":"yes"}'; t "coverage の型が違う" 回る "設定"
conf '{"jobs":["k"],"run":"x","slack_lines":-1}'; t "slack_lines が負" 回る "設定"
conf '{"jobs":["k"],"run":"x"}'; gone "$b/lcov.info"; gone "$h/lcov.info"; t "coverage を書かなければ、網羅率も要る" 回る "lcov.info"

echo "--- まとめの書き方 ---"
# テストの名前は PR が決められる。CI のログの命令や、まとめの見た目を変える形で出さない
xml "$b" one two three '&#10;::warning::x ##[add-mask]y ```'
out="$(compare)"
if grep -q 'warning' <<<"$out" && ! grep -Eq '^[[:space:]]*::|##\[|[^`]```|```[^`]' <<<"$out"; then pass=$((pass + 1)); echo "ok    命令の形の名前を、そのまま出さない"
else fail=$((fail + 1)); echo "FAIL  命令の形の名前を、そのまま出さない"; printf '%s\n' "$out" | sed 's/^/      /'; fi

echo
if [ "$fail" = 0 ]; then echo "すべて成功（$pass 件）"; else echo "失敗 $fail 件 / 成功 $pass 件（$work）"; exit 1; fi
