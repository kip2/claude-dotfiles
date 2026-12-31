#!/usr/bin/env bash
# レビュー役の記録の道具（hooks/review-bots.sh）と、関門の判定（hooks/review-gate.jq）のテスト。
# 使い方: bash tests/test-review-bots.sh
# 一時ディレクトリの git リポジトリで試す。サブエージェントは動かさず、結果の JSON を手で作る。
set -uo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)" # 終わっても残る
r="$work/r"
pass=0; fail=0
g() { git -C "$r" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false "$@"; }
rb() { bash "$repo/hooks/review-bots.sh" "$@" -C "$r"; }
expect() { # expect <名前> <ok|ng> <出力に含むべき文字列> <コマンド...>
  local name="$1" want="$2" text="$3" out rc=ok
  shift 3
  out="$("$@" 2>&1)" || rc=ng
  if [ "$rc" = "$want" ] && [[ "$out" == *"$text"* ]]; then pass=$((pass + 1)); echo "ok    $name"
  else fail=$((fail + 1)); echo "FAIL  $name（期待 $want「$text」、実際 $rc）"; printf '%s\n' "$out" | tail -8 | sed 's/^/      /'; fi
}
is() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok    $1"; else fail=$((fail + 1)); echo "FAIL  $1（期待 [$2]、実際 [$3]）"; fi; }
plan() { rb plan "$@" >"$work/plan.json"; id="$(jq -r '.id // empty' "$work/plan.json")"; }
result() { # result [指摘の JSON] ： 予定の観点を全部終えた結果を作る
  jq --argjson f "${1:-[]}" '{lenses: (.lenses | map({key: ., value: {verdict: "done", summary: "s"}}) | from_entries), findings: $f}' "$work/plan.json" >"$work/res.json"
}
lines() { seq 1 "$1" | sed "s/^/$2/"; }
gate() { # gate <ドキュメントだけか> <行数> [テストの行が消えたか] ： 出したコメントを、関門の判定にかける。通れば空
  jq -rRs --arg sha "$(g rev-parse HEAD)" --arg base "$(g merge-base HEAD refs/remotes/origin/develop)" --argjson docs_only "$1" --argjson lines "$2" --argjson tests_cut "${3:-false}" --argjson cfg "$(jq -c . "$repo/hooks/review-bots.json")" \
    -f "$repo/hooks/review-gate.jq" "$work/comment.md"
}

git init -q -b develop "$r"
mkdir -p "$r/src"; lines 3 a >"$r/src/a.sh"; echo '# x' >"$r/README.md"
g add -A; g commit -q -m init
g update-ref refs/remotes/origin/develop HEAD
g switch -q -c feature/x

echo "--- 何を見るか ---"
echo 'more' >>"$r/README.md"; g add -A
expect "ドキュメントだけなら見ない" ok '"needed":false' rb plan code
expect "ドキュメントだけなら通す" ok "" rb check code
mkdir -p "$r/skills/x"; echo 'do it' >"$r/skills/x/SKILL.md"; g add -A
expect "SKILL.md は、ドキュメントとして扱わない" ng "skills/x/SKILL.md" rb check code
echo 'b1' >"$r/src/b.sh"; echo 'c1' >"$r/src/c c.sh"; g add -A
expect "見ていないファイルがあれば止める" ng "3 件" rb check code
plan code
is "小さい変更は観点を減らす" "correctness,adversarial" "$(jq -r '.lenses | join(",")' "$work/plan.json")"
is "小さい変更は軽いモデル" sonnet "$(jq -r .model "$work/plan.json")"
is "差分には、見るファイルだけが入る" "0 1" "$(grep -c README "$(jq -r .diff "$work/plan.json")") $(grep -c '^+b1' "$(jq -r .diff "$work/plan.json")")"

echo "--- 記録する ---"
expect "plan だけでは見終わったことにならない" ng "まだ見ていない" rb check code
result; jq 'del(.lenses.adversarial)' "$work/res.json" >"$work/res2.json"
expect "観点が欠けたら記録しない" ng "adversarial" rb record "$id" "$work/res2.json"
jq '.lenses.adversarial.verdict = "failed"' "$work/res.json" >"$work/res2.json"
expect "失敗した観点があれば記録しない" ng "終わっていない観点" rb record "$id" "$work/res2.json"
echo 'not json' >"$work/res2.json"
expect "結果が読めなければ記録しない" ng "読めない" rb record "$id" "$work/res2.json"
state="$r/.git/claude-review/code/$id.json"
jq '.started -= 3600' "$state" >"$work/old" && cp "$state" "$work/keep" && cp "$work/old" "$state"
result
expect "時間切れなら記録しない" ng "時間切れ" rb record "$id" "$work/res.json"
cp "$work/keep" "$state"
expect "まだ止まる（失敗したら通さない）" ng "3 件" rb check code
result '[{"id":"ADV-1","lens":"adversarial","severity":"high","file":"src/b.sh","title":"壊れる"},{"id":"COR-1","lens":"correctness","severity":"low","file":"src/c c.sh","title":"細かい"}]'
expect "記録する" ok "重大な指摘が 1 件" rb record "$id" "$work/res.json"
expect "同じ実行を 2 回は記録しない" ng "もう記録してある" rb record "$id" "$work/res.json"
expect "重大な指摘のあるファイルだけが残る" ng "1 件ある: src/b.sh" rb check code

echo "--- 指摘に対応する ---"
expect "重大な指摘は「直さない」にできない" ng "accepted にできない" rb resolve "$id" ADV-1 accepted 理由
expect "理由が要る" ng "理由が空" rb resolve "$id" ADV-1 rejected " "
first="$id"
echo 'b2' >"$r/src/b.sh"; g add -A
plan code
is "直したファイルだけを見直す" "src/b.sh" "$(jq -r '.files | join(",")' "$work/plan.json")"
fixrun="$id"
result; rb record "$id" "$work/res.json" >/dev/null
expect "見終わったら通す" ok "" rb check code
g commit -q -m one
expect "コミットし直しても、中身が同じなら見直さない" ok '"needed":false' rb plan code --commit HEAD
expect "メッセージだけの amend も見直さない" ok "" rb check code --amend

echo "--- 大きい変更・設定 ---"
lines 80 z >"$r/src/big.sh"; g add -A
plan code
is "大きい変更は全部の観点" "correctness,adversarial,tests,scope null" "$(jq -r '(.lenses | join(",")) + " \(.model)"' "$work/plan.json")"
mkdir -p "$r/.github"; echo '{"review":{"small_lines":500,"light_model":"haiku"}}' >"$r/.github/merge-gate.json"
plan code
is "境目とモデルは設定で変えられる" "correctness,adversarial haiku" "$(jq -r '(.lenses | join(",")) + " " + .model' "$work/plan.json")"
echo '{' >"$r/.github/merge-gate.json"
expect "設定が壊れていれば止める" ng "読めない" rb check code
mv "$r/.github/merge-gate.json" "$work/"

echo "--- PR に書く結果と、関門の判定 ---"
g reset -q; mv "$r/src/big.sh" "$work/"
expect "セキュリティレビュー役は、まだ見ていない" ng "セキュリティレビュー役" rb check security
expect "足りなければ、結果を作らない" ng "まだ見ていない分がある: security の attack・privacy" rb comment
plan security
is "敵対的な観点と個人情報を必ず見る" "attack,privacy" "$(jq -r '.lenses | join(",")' "$work/plan.json")"
result; rb record "$id" "$work/res.json" >/dev/null
expect "見終わったら push を通す" ok "" rb check security
rb comment >"$work/comment.md"
is "直して見直しただけでは、重大な指摘は閉じない" "指摘「$first/ADV-1」（high）が未対応" "$(gate false 10)"
rb resolve "$first" ADV-1 fixed "b.sh を直した" --by "$fixrun" >/dev/null
rb comment >"$work/comment.md"
is "未対応の小さい指摘があれば、関門は止める" "指摘「$first/COR-1」（low）が未対応" "$(gate false 10)"
rb resolve "$first" COR-1 accepted "動きに影響しない" >/dev/null
rb comment >"$work/comment.md"
is "全部に対応すれば、関門を通る" "" "$(gate false 10)"
is "直した指摘は fixed になる" "fixed" "$(sed -n '/^```json$/,/^```$/p' "$work/comment.md" | sed '1d;$d' | jq -r '.findings[] | select(.id | endswith("ADV-1")) | .status')"
is "GitHub の側で大きい PR なら、関門は観点が足りないと止める" "コードレビュー役の観点が足りない（tests、scope）" "$(gate false 100)"
echo 'c2' >"$r/src/a.sh"; g add -A; g commit -q -m two
is "あとから push したコミットには使えない" 1 "$(gate false 10 | grep -c '先頭のコミットと違う')"
expect "見ていないコミットがあれば、結果を作らない" ng "まだ見ていない分がある: code の" rb comment
plan code --pr --full
is "PR 全体を、全部の観点で見直せる" "4 4" "$(jq -r '"\(.lenses | length) \(.files | length)"' "$work/plan.json")"
result; rb record "$id" "$work/res.json" >/dev/null
plan security; result; rb record "$id" "$work/res.json" >/dev/null
rb comment >"$work/comment.md"
is "PR 全体を見れば、関門を通る" "" "$(gate false 10)"

echo "--- すり抜けと行き止まり（2026-12-31 のレビューの指摘） ---"
seen() { plan "$@"; [ -z "$id" ] || { result; rb record "$id" "$work/res.json" >/dev/null; }; } # 指摘なしで見終わる
fresh() { # 前の場面のファイルを持ち越さないように、今のブランチに残してから移る
  g add -A; g commit -q --allow-empty -m leftover; g switch -q -C "$1" refs/remotes/origin/develop
}
fresh feature/names
mkdir -p "$r/docs"; echo 'x==1' >"$r/requirements.txt"; echo 'x' >"$r/GEMINI.md"; echo 'x' >"$r/run.png"; chmod +x "$r/run.png"; ln -s /etc/hostname "$r/link.md"; g add -A
expect "依存の一覧・AI 向けの文書・実行できる画像・リンクは、ドキュメントではない" ng "4 件" rb check code
fresh feature/bin
printf 'a\0b\n%s\n' "$(lines 200 q)" >"$r/bin.sh"; echo '*.dat -diff' >"$r/.gitattributes"; lines 90 w >"$r/x.dat"; g add -A
plan code
is "NUL や属性で隠しても、中身が差分に出る" "1 1 4" "$(grep -ac '^+q150' "$(jq -r .diff "$work/plan.json")") $(grep -ac '^+w50' "$(jq -r .diff "$work/plan.json")") $(jq '.lenses | length' "$work/plan.json")"
fresh feature/badname
echo x >"$r/$(printf 'e\xff.sh')"; g add -A
expect "読めない名前は止める" ng "UTF-8 でない" rb check code
g reset -q; mv "$r"/e*.sh "$work/"
echo x >"$r/$(printf 'n\no.sh')"; g add -A
expect "改行入りの名前は止める" ng "改行" rb check code
g reset -q; mv "$r"/n*o.sh "$work/"
fresh feature/order
echo x >"$r/o.sh"; g add -A; g config diff.orderFile .no-such
expect "差分の設定が変でも、見ていなければ止める" ng "o.sh" rb check code
g config --unset diff.orderFile
mv "$r/.git/claude-review/code" "$work/code-keep"; mkdir -p "$r/.git/claude-review/code"; echo '{' >"$r/.git/claude-review/code/code-1-1.json"
expect "記録が壊れていれば止める" ng "記録が読めない" rb check code
mv "$r/.git/claude-review/code" "$work/code-broken"; mv "$work/code-keep" "$r/.git/claude-review/code"

fresh feature/findings
echo 1 >"$r/f1.sh"; echo 1 >"$r/f2.sh"; g add -A; plan code; r1="$id"
result '[{"id":"M","lens":"correctness","severity":"medium","file":"f1.sh","title":"m"},{"id":"H","lens":"adversarial","severity":"high","file":"f2.sh","title":"h"},{"id":"N","lens":"adversarial","severity":"low","file":"README.md","title":"差分にないファイル"}]'
rb record "$id" "$work/res.json" >/dev/null
seen code
expect "同じ差分を見直しても、重大な指摘は消えない" ng "f2.sh" rb check code
expect "直した記録がなければ fixed にできない" ng "（--by）" rb resolve "$r1" H fixed "f3.sh で直した"
echo 1 >"$r/f3.sh"; g add -A; seen code; r2="$id"
expect "ほかのファイルで直した重大な指摘を閉じる" ok "fixed" rb resolve "$r1" H fixed "f3.sh で直した" --by "$r2"
expect "閉じたら commit を通す" ok "" rb check code
g commit -q -m f; seen security
g switch -q -c feature/other; echo 1 >"$r/f4.sh"; g add -A; seen code; g commit -q -m f4; seen security
rb comment >"$work/comment.md"
is "別のブランチに移っても、未対応の指摘は残る" 1 "$(gate false 10 | grep -c '/M」（medium）が未対応')"

fresh feature/del
rm "$r/src/a.sh"; g add -A; plan code; result '[{"id":"D","lens":"correctness","severity":"medium","file":"src/a.sh","title":"消してよいか"}]'; rb record "$id" "$work/res.json" >/dev/null
g commit -q -m del; seen security; rb comment >"$work/comment.md"
is "消したファイルの指摘も、勝手に fixed にしない" 1 "$(gate false 10 | grep -c '/D」（medium）が未対応')"

echo "--- 重大な指摘は、自動で閉じない ---"
status_of() { sed -n '/^```json$/,/^```$/p' "$work/comment.md" | sed '1d;$d' | jq -r --arg i "/$1" "[.findings[] | select(.id | endswith(\$i)) | ${2:-.status}] | join(\",\")"; }
found() { # found <ブランチ> <ファイル> <重大さ> <id> [中身] ： 新しいブランチで、指摘を 1 件記録してコミットする。番号は r1
  fresh "$1"; { echo "${5:-$4}"; lines 5 "$4"; } >"$r/$2"; g add -A; plan code; r1="$id"
  result "[{\"id\":\"$4\",\"lens\":\"correctness\",\"severity\":\"$3\",\"file\":\"$2\",\"title\":\"題名-$4\"}]"; rb record "$id" "$work/res.json" >/dev/null
}
finish() { g add -A; seen code; r2="$id"; g commit -q -m "$1"; seen security; rb comment >"$work/comment.md"; }
for sev in critical high; do
  found "feature/k-$sev" "k-$sev.sh" "$sev" "K$sev"; echo '# note' >>"$r/k-$sev.sh"; finish k
  is "$sev: コメントを 1 行足して見直しても、閉じない" "指摘「$r1/K$sev」（$sev）が未対応" "$(gate false 10)"
  rb resolve "$r1" "K$sev" fixed "k を直した" --by "$r2" >/dev/null; rb comment >"$work/comment.md"
  is "$sev: 直した記録を示して閉じれば、通る" " fixed" "$(gate false 10) $(status_of "K$sev")"
done
found feature/k-own own.sh high OW; echo "# note" >>"$r/own.sh"; finish own
is "同じブランチの未対応の指摘の題名は、手元（標準エラー）にだけ出る" "1 0" "$(rb comment 2>&1 >/dev/null | grep -c '題名-OW') $(grep -c '題名-OW' "$work/comment.md")"
rb resolve "$r1" OW fixed "own.sh を直した" --by "$r2" >/dev/null; rb comment >"$work/comment.md"
is "同じブランチで閉じた指摘は、題名を PR に載せる" "題名-OW" "$(status_of OW .title)"
for sev in medium low; do
  found "feature/k-$sev" "k-$sev.sh" "$sev" "K$sev"; echo '# note' >>"$r/k-$sev.sh"; finish k
  is "$sev: 今までどおり、直して見直せば閉じる" " fixed" "$(gate false 10) $(status_of "K$sev")"
done
found feature/mv1 mv-old.sh high MV; g add -A; g mv mv-old.sh mv-new.sh; echo '# note' >>"$r/mv-new.sh"; finish mv
is "同じブランチで名前を変えて中身も変えても、残る" "指摘「$r1/MV」（high）が未対応" "$(gate false 10)"
rb resolve "$r1" MV fixed "mv-new.sh で直した" --by "$r2" >/dev/null; rb comment >"$work/comment.md"
is "名前を変えたあとの指摘も、閉じれば通り、結果に残る" " fixed" "$(gate false 10) $(status_of MV)"
found feature/br1 br.sh critical BR; g reset -q; mv "$r/br.sh" "$work/br.sh"
fresh feature/br2; mv "$work/br.sh" "$r/br.sh"; echo '# note' >>"$r/br.sh"; finish br
is "別のブランチへ移って 1 行足しても、同じファイルの指摘は残る" "指摘「$r1/BR」（critical）が未対応" "$(gate false 10)"
is "拾った指摘の題名とブランチの名前は、手元（標準エラー）にだけ出る" "1 1" "$(rb comment 2>&1 >/dev/null | grep -c '題名-BR。ブランチ: feature/br1') $(grep -c '題名-BR\|feature/br1' "$work/comment.md" | sed 's/^0$/1/;t;s/.*/0/')"
is "PR に書く題名は、決まった文になる" "未対応の指摘" "$(status_of BR .title)"
rb resolve "$r1" BR fixed "br.sh を直した" --by "$r2" >/dev/null; rb comment >"$work/comment.md"
is "別のブランチの指摘も、閉じれば通り、閉じたブランチの結果に残る" " fixed" "$(gate false 10) $(status_of BR)"
found feature/sm1 sm-old.sh high SM; g reset -q; mv "$r/sm-old.sh" "$work/sm.sh"
fresh feature/sm2; mv "$work/sm.sh" "$r/sm-new.sh"; finish sm
is "別のブランチで名前だけを変えても、同じ中身の指摘は残る" "指摘「$r1/SM」（high）が未対応" "$(gate false 10)"
fresh feature/nofile; : >"$r/empty1.sh"; echo 1 >"$r/nf.sh"; g add -A; plan code; r1n="$id" # 空のファイルを含む差分で、ファイルを決めない指摘を出す
result '[{"id":"NF","lens":"correctness","severity":"high","file":"README.md","title":"差分にないファイル"}]'; rb record "$id" "$work/res.json" >/dev/null
g reset -q; mv "$r/nf.sh" "$r/empty1.sh" "$work/"
fresh feature/unrelated; echo unrelated >"$r/unrelated.sh"; : >"$r/empty2.sh"; finish u
is "関係のないブランチには、未対応の重大な指摘があっても出ない（空のファイルどうしも同じとみなさない）" " 0" "$(gate false 10) $(sed -n '/^```json$/,/^```$/p' "$work/comment.md" | sed '1d;$d' | jq '.findings | length')"
rb resolve "$r1" SM rejected "誤り。根拠" >/dev/null
fresh feature/nofile2; echo 2 >"$r/nf.sh"; finish nf
is "ファイルを決めない重大な指摘も、別のブランチの同じファイルで拾う" "指摘「$r1n/NF」（high）が未対応" "$(gate false 10)"
rb resolve "$r1n" NF rejected "誤り。根拠" >/dev/null

g switch -q --detach
expect "ブランチの上にいなければ、結果を作らない" ng "ブランチの上にいない" rb comment
echo 1 >"$r/det.sh"; g add -A; plan code; r1="$id"
result '[{"id":"DT","lens":"correctness","severity":"high","file":"det.sh","title":"t"}]'; rb record "$id" "$work/res.json" >/dev/null
g reset -q; mv "$r/det.sh" "$work/"
fresh feature/det; echo 9 >"$r/det-new.sh"; finish det
is "ブランチのないときに出た重大な指摘は、どのブランチでも拾う" "指摘「$r1/DT」（high）が未対応" "$(gate false 10)"
rb resolve "$r1" DT rejected "誤り。根拠" >/dev/null

# 直して閉じたあとに、直す前の壊れた中身へ戻す
found feature/back back.sh high BK; cp "$r/back.sh" "$work/back.sh"
echo fixed >"$r/back.sh"; g add -A; seen code; rb resolve "$r1" BK fixed "直した" --by "$id" >/dev/null
expect "直したあとは、commit を通す" ok "" rb check code
cp "$work/back.sh" "$r/back.sh"; g add -A
expect "閉じたあとに、直す前の中身へ戻すと止まる" ng "back.sh" rb check code
seen code
expect "見直して指摘が出なくても、まだ止まる" ng "back.sh" rb check code
rb resolve "$r1" BK rejected "誤りだった。根拠" >/dev/null
expect "誤りだと示せば通る" ok "" rb check code
found feature/back2 back2.sh high BC; cp "$r/back2.sh" "$work/back2.sh"
echo fixed >"$r/back2.sh"; g add -A; seen code; fixrun="$id"; g commit -q -m fixed
cp "$work/back2.sh" "$r/back2.sh"; g add -A # 先に壊れた中身へ戻してから閉じる
expect "閉じるときに、直す前の中身に戻っていても、止めたままにする" ok "back2.sh" rb resolve "$r1" BC fixed "直した" --by "$fixrun"
seen code
expect "直しをコミットしたあとに戻し、見直して指摘が出なくても、止まる" ng "back2.sh" rb check code
g commit -q -m back; seen security
expect "コミットごとに見終わっていても、PR の結果を作らない" ng "code の" rb comment
found feature/back3 back3.sh high BD; cp "$r/back3.sh" "$work/back3.sh"
echo fixed >"$r/back3.sh"; g add -A; seen code; echo y >"$r/back3-other.sh"; g add -A; seen code # この記録には back3.sh が入らない
cp "$work/back3.sh" "$r/back3.sh"; g add -A
expect "そのファイルを含まない記録でも閉じられる" ok "直した証拠: back3-other.sh、back3.sh" rb resolve "$r1" BD fixed "直した" --by "$id"
expect "そのファイルを含まない記録で閉じても、直す前の中身では止まる" ng "back3.sh" rb check code
chmod +x "$r/back3.sh"; g add -A; seen code
expect "実行の権限だけを変えて戻しても止まる" ng "back3.sh" rb check code
found feature/else1 else1.sh high EL; echo e >"$r/else2.sh"; g add -A; seen code; r2="$id"; g commit -q -m else
g switch -q -C feature/elsewhere refs/remotes/origin/develop
expect "どのブランチで閉じても、直した証拠は記録どうしの差で決まる" ok "直した証拠: else2.sh。" rb resolve "$r1" EL fixed "else2.sh で直した" --by "$r2"
g switch -q feature/else1
expect "ほかのブランチで閉じても、直したブランチでは通る" ok "" rb check code --commit HEAD
mv "$r/else2.sh" "$work/else2.sh"; g add -A # ほかのファイルの直しを外す
g commit -q -m undo; expect "ほかのファイルの直しをコミットで外すと、未対応に戻る" ng "else1.sh" rb check code --pr
cp "$work/else2.sh" "$r/else2.sh"; g add -A
expect "直しをステージにだけ戻しても、コミットの中身で決める" ng "else1.sh" rb check code --pr
g reset -q; mv "$r/else2.sh" "$work/else2.sh"
fresh feature/elsewhere; echo ew >"$r/elsewhere.sh"; finish ew
is "resolve を流しただけのブランチの PR は止めない" " " "$(gate false 10) $(status_of EL)"
# 別のブランチに、違う前の中身から、同じ壊れた中身を直しなしで入れる
# 改行入りの名前のファイルで、直しのファイルがまだあるように見せる
fresh feature/nl0; blob="$(echo nlfix | g hash-object -w --stdin)"; echo base >"$r/$(printf 'zz\n100644 blob %s\tnl-fix.sh' "$blob")"; g add -A; g commit -q -m nl0
g update-ref refs/keep/dev refs/remotes/origin/develop; g update-ref refs/remotes/origin/develop HEAD
found feature/nl1 nl.sh high NL; echo nlfix >"$r/nl-fix.sh"; g add -A; seen code; rb resolve "$r1" NL fixed "nl-fix.sh で直した" --by "$id" >/dev/null
expect "改行入りの名前のファイルがあっても、閉じれば通る" ok "" rb check code
mv "$r/nl-fix.sh" "$work/nl-fix.sh"; g add -A
expect "改行入りの名前で、直しが残っているように見せても止まる" ng "nl.sh" rb check code
g update-ref refs/remotes/origin/develop refs/keep/dev
# まとめて見た記録のうち、片方のファイルだけを別のブランチに入れる
fresh feature/mix1; echo m1 >"$r/mix-a.sh"; echo m2 >"$r/mix-b.sh"; echo m3 >"$r/mix-c.sh"; g add -A; plan code; r1="$id"
result '[{"id":"MX","lens":"correctness","severity":"medium","file":"mix-b.sh","title":"題名-MX"},{"id":"MY","lens":"correctness","severity":"low","file":"mix-c.sh","title":"題名-MY"}]'; rb record "$id" "$work/res.json" >/dev/null
rb resolve "$r1" MY accepted "理由-MY" >/dev/null; g reset -q; mv "$r"/mix-*.sh "$work/"
fresh feature/mix2; cp "$work/mix-a.sh" "$r/"; finish mix
is "ほかのブランチの medium・low も、題名と理由を PR に載せない" "0 2" "$(grep -c '題名-M\|理由-M' "$work/comment.md") $(grep -c 'ほかのブランチで出た指摘' "$work/comment.md")"
is "伏せた指摘の題名と理由は、手元（標準エラー）で確かめられる" 1 "$(rb comment 2>&1 >/dev/null | grep -c '題名-MY.*理由-MY')"
is "題名を伏せても、閉じた指摘なら関門を通る" "" "$(gate false 10)"
fresh feature/sb1; echo v1 >"$r/src/a.sh"; g add -A; seen code; g commit -q -m v1; echo bad-sb >"$r/src/a.sh"; g add -A; plan code; r1="$id"
result '[{"id":"SB","lens":"correctness","severity":"high","file":"src/a.sh","title":"t"}]'; rb record "$id" "$work/res.json" >/dev/null
echo sbfix >"$r/sb-fix.sh"; g add -A; seen code; rb resolve "$r1" SB fixed "sb-fix.sh で直した" --by "$id" >/dev/null; g commit -q -m sb
fresh feature/sb2; echo bad-sb >"$r/src/a.sh"; finish sb2
is "同じ壊れた中身を、直しなしで別のブランチに入れると、未対応に戻る" "指摘「$r1/SB」（high）が未対応" "$(gate false 10)"
found feature/undo un1.sh high UN; echo u >"$r/un2.sh"; g add -A; seen code; rb resolve "$r1" UN fixed "un2.sh で直した" --by "$id" >/dev/null
expect "ほかのファイルで直して閉じれば通る" ok "" rb check code
mv "$r/un2.sh" "$work/un2.sh"; g add -A
expect "ほかのファイルの直しを外すと、また止まる" ng "un1.sh" rb check code
expect "下のフォルダから流しても、直しがなくなったと分かる" ng "un1.sh" bash "$repo/hooks/review-bots.sh" check code -C "$r/src"
g config diff.relative true
expect "diff.relative の設定があっても、直した証拠は全部のファイルから探す" ok "直した証拠: un2.sh。" bash "$repo/hooks/review-bots.sh" resolve "$r1" UN fixed "un2.sh で直した" --by "$id" -C "$r/src"
expect "diff.relative の設定があっても、下のフォルダの外を見る" ng "un1.sh" bash "$repo/hooks/review-bots.sh" check code -C "$r/src"
g config --unset diff.relative
cp "$work/un2.sh" "$r/un2.sh"; g add -N un2.sh
expect "名前だけ登録した（git add -N）ファイルは、直しに数えない" ng "un1.sh" rb check code
g add -A
expect "下のフォルダから流しても、直しがあれば通る" ok "" bash "$repo/hooks/review-bots.sh" check code -C "$r/src"
mv "$r/un2.sh" "$work/un2.sh"; g add -A
echo '# note' >>"$r/un1.sh"; finish undo
is "直しを外して、指摘のファイルを 1 行変えても、PR の結果では未対応に戻る" "指摘「$r1/UN」（high）が未対応" "$(gate false 10)"
found feature/both bo1.sh high BO; echo o >"$r/bo2.sh"; lines 3 b >"$r/src/a.sh"; echo '# note' >>"$r/bo1.sh"; finish both
rb resolve "$r1" BO fixed "3 つのファイルで直した" --by "$r2" >/dev/null; rb comment >"$work/comment.md"
is "いくつかのファイルで直して閉じれば通る" " fixed" "$(gate false 10) $(status_of BO)"
lines 3 a >"$r/src/a.sh"; finish both2
is "直しのうち、書き換えた 1 つだけを戻しても、未対応に戻る" "指摘「$r1/BO」（high）が未対応" "$(gate false 10)"
found feature/retry rt1.sh high RT; cp "$r/rt1.sh" "$work/rt1.sh"; echo try >"$r/rt1.sh"; g add -A; seen code
cp "$work/rt1.sh" "$r/rt1.sh"; echo real >"$r/rt2.sh"; g add -A; seen code; rb resolve "$r1" RT fixed "rt2.sh で直した" --by "$id" >/dev/null
expect "試した直しをやめて、ほかのファイルで直しても、閉じれば通る" ok "" rb check code
fresh feature/fake; echo x >"$r/fk1.sh"; g add -A; seen code; g commit -q -m fk1; echo bad-fk >"$r/fk2.sh"; g add -A; plan code; r1="$id"
result '[{"id":"FK","lens":"correctness","severity":"high","file":"fk2.sh","title":"t"}]'; rb record "$id" "$work/res.json" >/dev/null
plan code --commit HEAD --full; result; rb record "$id" "$work/res.json" >/dev/null
expect "そのファイルのないツリーを見た記録なら、そのファイルが変わったとみなす" ok "直した証拠: fk2.sh。" rb resolve "$r1" FK fixed "直した" --by "$id"
expect "直していないのに、ほかのファイルを見た記録で閉じても止まる" ng "fk2.sh" rb check code
found feature/medfix mf1.sh medium MF; echo m >"$r/mf2.sh"; g add -A; seen code
expect "medium は、ほかのファイルで直した記録で閉じられる" ok "fixed にした" rb resolve "$r1" MF fixed "mf2.sh で直した" --by "$id"
found feature/medfix2 mg.sh medium MG; plan code --full; result; rb record "$id" "$work/res.json" >/dev/null
expect "medium は、変わったファイルがなくても閉じられる（今までどおり）" ok "fixed にした" rb resolve "$r1" MG fixed "直した" --by "$id"
found feature/oldrec or.sh high OR; f="$r/.git/claude-review/code/$r1.json"; jq 'del(.tree)' "$f" >"$work/or.json" && cp "$work/or.json" "$f"
echo fixed >"$r/or.sh"; g add -A; seen code
expect "前の版の記録（ツリーがない）も閉じられる" ok "fixed にした" rb resolve "$r1" OR fixed "直した" --by "$id"
expect "前の版の記録も、閉じれば commit を通す" ok "" rb check code
found feature/gone1 gn.sh high GN; f="$r/.git/claude-review/code/$r1.json"; jq '.tree = "1111111111111111111111111111111111111111"' "$f" >"$work/gn.json" && cp "$work/gn.json" "$f"
echo fixed >"$r/gn.sh"; g add -A; seen code
expect "指摘のときのツリーが消えていれば、fixed にしない" ng "中身が残っていない" rb resolve "$r1" GN fixed "直した" --by "$id"
is "閉じられなかった指摘は、未対応のまま" open "$(jq -r '.findings[0].status' "$f")"
rb resolve "$r1" GN rejected "誤り。根拠" >/dev/null
found feature/again ag1.sh high AG; echo tmp >"$r/ag2.sh"; echo fixed >"$r/ag1.sh"; g add -A; seen code; rb resolve "$r1" AG fixed "直した" --by "$id" >/dev/null; g commit -q -m again
mv "$r/ag2.sh" "$work/ag2.sh"; echo more >"$r/ag3.sh"; finish again
is "直しと関係のないファイルでも、戻せば未対応に戻る" "指摘「$r1/AG」（high）が未対応" "$(gate false 10)"
rb resolve "$r1" AG fixed "直しは残っている" --by "$r2" >/dev/null; rb comment >"$work/comment.md"
is "そのあとを見た記録で閉じ直せば通る" " fixed" "$(gate false 10) $(status_of AG)"
# ほかのブランチの指摘を閉じたブランチで、直しを外す
found feature/cl1 cl.sh high CL; g reset -q; mv "$r/cl.sh" "$work/cl.sh"
fresh feature/cl2; cp "$work/cl.sh" "$r/cl.sh"; echo '# note' >>"$r/cl.sh"; echo y >"$r/cl-fix.sh"; finish cl
rb resolve "$r1" CL fixed "cl-fix.sh で直した" --by "$r2" >/dev/null; mv "$r/cl-fix.sh" "$work/cl-fix.sh"; echo '# more' >>"$r/cl.sh"; finish cl2
is "閉じたブランチで直しを外すと、未対応に戻る" "指摘「$r1/CL」（high）が未対応" "$(gate false 10)"
is "同じブランチの未対応の指摘も、題名を PR に載せない" "未対応の指摘" "$(status_of CL .title)"
is "未対応に戻った、ほかのブランチの指摘も、題名を PR に載せない" "0 1" "$(grep -c '題名-CL' "$work/comment.md") $(rb comment 2>&1 >/dev/null | grep -c '題名-CL')"
# 変更そのものをやめて直す
found feature/wd wd.sh high WD
expect "止めている指摘の番号が出る" ng "$r1 の WD" rb check code
g reset -q; mv "$r/wd.sh" "$work/wd.sh"; echo w2 >"$r/wd2.sh"; finish wd
is "変更をやめても、自動では閉じない" "指摘「$r1/WD」（high）が未対応" "$(gate false 10)"
expect "変更をやめたときも、--by が要る" ng "（--by）が要る" rb resolve "$r1" WD fixed "やめた"
expect "変更をやめたあとを見た記録で閉じられる" ok "直した証拠: wd.sh、wd2.sh" rb resolve "$r1" WD fixed "変更をやめた" --by "$r2"
rb comment >"$work/comment.md"
is "変更をやめて閉じれば、関門を通る" " fixed" "$(gate false 10) $(status_of WD)"
cp "$work/wd.sh" "$r/wd.sh"; g add -A
expect "やめた変更を元の中身で戻すと止まり、指摘の番号が出る" ng "$r1 の WD" rb check code
fresh feature/inject; echo ij >"$r/ij.sh"; g add -A; plan code; r1="$id"
result '[{"id":"IJ","lens":"correctness","severity":"low","file":"ij.sh","title":"t","keep":"x","undo":[{"path":"ij.sh"}],"closed_on":"z"}]'; rb record "$id" "$work/res.json" >/dev/null
is "結果に混ざった内部の欄は残さない" "file,id,lens,severity,status,title" "$(jq -r '.findings[0] | keys | join(",")' "$r/.git/claude-review/code/$r1.json")"
expect "そのあとの確認も動く" ok "" rb check code
fresh feature/badfile; echo bf >"$r/bf.sh"; g add -A; plan code; result '[{"id":"BF","lens":"correctness","severity":"high","file":["bf.sh"],"title":"t"}]'
expect "file が文字列でない指摘は記録しない" ng "形の正しくない指摘" rb record "$id" "$work/res.json"
# 直したブランチを取り込む前に、同じファイルを触る別のブランチ
found feature/par1 par.sh high PA; echo fixed >"$r/par.sh"; echo t >"$r/par-test.sh"; g add -A; seen code; rb resolve "$r1" PA fixed "直した" --by "$id" >/dev/null; g commit -q -m par
fresh feature/par2; echo other >"$r/par.sh"; finish par2
is "ほかのブランチで正しく閉じた指摘は、同じファイルを触るだけの PR を止めない" " " "$(gate false 10) $(status_of PA)"
g switch -q --detach refs/remotes/origin/develop; echo bad-dc >"$r/dc.sh"; g add -A; plan code; r1="$id"
result '[{"id":"DC","lens":"correctness","severity":"high","file":"dc.sh","title":"t"}]'; rb record "$id" "$work/res.json" >/dev/null; g reset -q; mv "$r/dc.sh" "$work/dc.sh"
fresh feature/dc1; echo fixed >"$r/dc.sh"; echo t >"$r/dc-fix.sh"; g add -A; seen code; rb resolve "$r1" DC fixed "直した" --by "$id" >/dev/null; g commit -q -m dc
fresh feature/dc2; echo zz >"$r/dc-unrelated.sh"; finish dc2
is "ブランチのないときの指摘も、閉じれば、関係のない PR を止めない" " " "$(gate false 10) $(status_of DC)"
fresh feature/kept; cp "$work/dc.sh" "$r/dc.sh"; g add -A; g commit -q -m base2; g update-ref refs/keep/dev refs/remotes/origin/develop; g update-ref refs/remotes/origin/develop HEAD
g switch -q -c feature/kept2; echo kk >"$r/kept-other.sh"; finish kept
is "直す前の中身が向き先に入っていれば、どのブランチでも未対応に戻る" "指摘「$r1/DC」（high）が未対応" "$(gate false 10)"
g update-ref refs/remotes/origin/develop refs/keep/dev
fresh feature/conf1; echo c1 >"$r/conf.sh"; g add -A; g commit -q -m c1; fresh feature/conf2; echo c2 >"$r/conf.sh"; g add -A; g commit -q -m c2
g merge -q feature/conf1 >/dev/null 2>&1; echo e >"$r/conf-extra.sh"; g add conf-extra.sh
expect "衝突の残った取り込みの途中では、plan を作らない" ng "ステージの中身を読めない" rb plan code
g merge --abort; mv "$r/conf-extra.sh" "$work/" 2>/dev/null
fresh feature/conf3; echo d1 >>"$r/README.md"; g add -A; g commit -q -m d1; fresh feature/conf4; echo d2 >>"$r/README.md"; g add -A; g commit -q -m d2
g merge -q feature/conf3 >/dev/null 2>&1; echo e >"$r/conf-extra2.sh"; g add conf-extra2.sh
expect "ドキュメントだけが衝突しているときも、plan を作らない" ng "ステージの中身を読めない" rb plan code
g merge --abort; mv "$r/conf-extra2.sh" "$work/" 2>/dev/null
fresh feature/redel; mv "$r/src/a.sh" "$work/a-redel.sh"; echo rd >"$r/rd.sh"; g add -A; plan code --full; r1="$id"
result '[{"id":"RD","lens":"correctness","severity":"high","file":"src/a.sh","title":"消してはいけない"}]'; rb record "$id" "$work/res.json" >/dev/null
echo back >"$r/src/a.sh"; g add -A; seen code; rb resolve "$r1" RD fixed "戻した" --by "$id" >/dev/null
expect "消したことへの指摘を、戻して閉じれば通る" ok "" rb check code
mv "$r/src/a.sh" "$work/a-redel2.sh"; g add -A
expect "もう一度消すと止まる" ng "src/a.sh" rb check code
found feature/nochange nc.sh high NC; plan code; result; rb record "$id" "$work/res.json" >/dev/null
expect "何も変えずに見直した記録では、fixed にできない" ng "変わったファイルがない" rb resolve "$r1" NC fixed "直した" --by "$id"
rb resolve "$r1" NC rejected "誤り。根拠" >/dev/null
found feature/mode md.sh high MO; chmod +x "$r/md.sh"; g add -A; seen code; rb resolve "$r1" MO fixed "実行できるようにした" --by "$id" >/dev/null
expect "実行の権限で直して閉じれば通る" ok "" rb check code
chmod -x "$r/md.sh"; g add -A
expect "実行の権限を戻すと止まる" ng "md.sh" rb check code
found feature/cross1 cr.sh high CR; g reset -q; cp "$r/cr.sh" "$work/cr-bad.sh"; mv "$r/cr.sh" "$work/cr.sh"
fresh feature/cross2; echo fixed >"$r/cr.sh"; g add -A; seen code; cp "$work/cr-bad.sh" "$r/cr.sh"; g add -A
expect "別のブランチの記録で直したと分かれば、戻してあっても止めたままにする" ok "cr.sh" rb resolve "$r1" CR fixed "直した" --by "$id"
expect "別のブランチでも、直す前の中身では止まる" ng "cr.sh" rb check code
found feature/many many0.sh high MN; for i in $(seq 1 1500); do echo "$i" >"$r/a-rather-long-file-name-for-the-many-files-test-$i.sh"; done
echo fixed >"$r/many0.sh"; g add -A; seen code
expect "ファイルの多い記録でも閉じられる" ok "fixed にした" rb resolve "$r1" MN fixed "直した" --by "$id"
found feature/med1 med-old.sh medium MD; g reset -q; mv "$r/med-old.sh" "$work/med.sh"
fresh feature/med2; mv "$work/med.sh" "$r/med-old.sh"; echo '# note' >>"$r/med-old.sh"; finish med
is "ほかのブランチの medium は、同じファイルでも拾わない" " " "$(gate false 10) $(status_of MD)"
found feature/rm1 rm1.sh high RM; cp "$r/rm1.sh" "$work/rm1.sh"; mv "$r/rm1.sh" "$work/rm1.old"; echo new >"$r/rm2.sh"; g add -A; seen code
expect "消して直したものを閉じられる" ok "直した証拠: rm1.sh、rm2.sh" rb resolve "$r1" RM fixed "消した" --by "$id"; cp "$work/rm1.sh" "$r/rm1.sh"; g add -A
expect "消して閉じたファイルを、元の中身で戻すと止まる" ng "1 件ある: rm1.sh" rb check code
fresh feature/rmfix; mv "$r/src/a.sh" "$work/a-del.sh"; g add -A; plan code --full; r1="$id"
result '[{"id":"RF","lens":"correctness","severity":"high","file":"src/a.sh","title":"t"}]'; rb record "$id" "$work/res.json" >/dev/null
fresh feature/delother; mv "$r/src/a.sh" "$work/a-del2.sh"; echo k >"$r/src/a.sh"; echo x >"$r/gone.sh"; g add -A; g commit -q -m base; g update-ref refs/keep/dev refs/remotes/origin/develop; g update-ref refs/remotes/origin/develop HEAD
mv "$r/gone.sh" "$work/gone.sh"; finish gone
is "消したファイルどうしは、同じ中身とみなさない" " " "$(gate false 10) $(status_of RF)"
g update-ref refs/remotes/origin/develop refs/keep/dev
g switch -q feature/rmfix; echo user >"$r/rmuser.sh"; g add -A; seen code
rb resolve "$r1" RF fixed "使う側を直した" --by "$id" >/dev/null
expect "消したことへの指摘を、ほかのファイルで直して閉じれば通る" ok "" rb check code
fresh feature/nfix; echo n1 >"$r/n1.sh"; echo n2 >"$r/n2.sh"; g add -A; plan code; r1="$id"
result '[{"id":"NX","lens":"correctness","severity":"high","title":"ファイルを決めない"}]'; rb record "$id" "$work/res.json" >/dev/null
echo n1b >"$r/n1.sh"; g add -A; seen code; rb resolve "$r1" NX fixed "n1.sh を直した" --by "$id" >/dev/null
expect "ファイルを決めない指摘を直して閉じれば、変えていないファイルも通る" ok "" rb check code
echo n1 >"$r/n1.sh"; g add -A
expect "ファイルを決めない指摘は、直したファイルを戻すと、全部のファイルで未対応に戻る" ng "2 件ある: n1.sh、n2.sh" rb check code
fresh feature/backsec; echo bad >"$r/bs.sh"; g add -A; seen code; g commit -q -m bad
plan security; r1="$id"; result '[{"id":"BS","lens":"attack","severity":"high","file":"bs.sh","title":"t"}]'; rb record "$id" "$work/res.json" >/dev/null
echo good >"$r/bs.sh"; g add -A; seen code; g commit -q -m good; seen security; rb resolve "$r1" BS fixed "直した" --by "$id" >/dev/null
rb comment >"$work/comment.md"
is "push の前の指摘も、直して閉じれば通る" "" "$(gate false 10)"
echo bad >"$r/bs.sh"; g add -A; seen code; g commit -q -m back
expect "直す前の中身へ戻したコミットは、push の前に止まる" ng "$r1 の BS" rb check security
expect "直す前の中身へ戻すと、PR の結果も作らない" ng "security の" rb comment

fresh feature/lens
for i in 1 2 3; do lines 50 "l$i" >"$r/l$i.sh"; g add -A; seen code; g commit -q -m "l$i"; done
echo 1 >"$r/tiny.sh"; g add -A; plan code --staged --full; result; rb record "$id" "$work/res.json" >/dev/null; g commit -q -m tiny
plan security --pr --full; result; rb record "$id" "$work/res.json" >/dev/null
expect "小さいファイルを全部の観点で見ても、ほかのファイルの分にはならない" ng "code の scope・tests（l1.sh" rb comment

g branch -q -f onlydev refs/remotes/origin/develop; g switch -q onlydev; echo evil >"$r/evil.sh"; g add -A; g commit -q -m evil
g update-ref refs/remotes/origin/main refs/remotes/origin/develop; g update-ref refs/remotes/origin/develop HEAD
g switch -q -c feature/tomain; echo 1 >"$r/t.sh"; g add -A; seen code; g commit -q -m t; seen security
rb comment >"$work/comment.md"
base_main="$(g merge-base HEAD refs/remotes/origin/main)"
is "違う向き先で作った結果は、関門で止まる" 1 "$(jq -rRs --arg sha "$(g rev-parse HEAD)" --arg base "$base_main" --argjson docs_only false --argjson lines 5 --argjson tests_cut false --argjson cfg "$(jq -c . "$repo/hooks/review-bots.json")" -f "$repo/hooks/review-gate.jq" "$work/comment.md" | grep -c 'PR の向き先と違う')"
expect "本当の向き先で作ると、見ていない分が出る" ng "evil.sh" rb comment --base main
g update-ref refs/remotes/origin/develop refs/remotes/origin/main

echo "--- テストの行が消える、小さい変更 ---"
fresh feature/cut0; mkdir -p "$r/tests"; lines 9 t >"$r/tests/a.sh"; lines 9 t >"$r/tests/b.sh"; lines 9 u >"$r/src/u.sh"; g add -A; seen code; g commit -q -m tests
g update-ref refs/keep/dev refs/remotes/origin/develop; g update-ref refs/remotes/origin/develop HEAD
lens() { jq -r '.lenses | join(",")' "$work/plan.json"; }
g switch -q -c feature/cut1; lines 8 t >"$r/tests/a.sh"; echo x >"$r/src/n.sh"; g add -A; plan code
is "60 行以下でも、テストの行が消えたら tests の観点が要る" "correctness,adversarial,tests sonnet" "$(lens) $(jq -r .model "$work/plan.json")"
result; jq 'del(.lenses.tests)' "$work/res.json" >"$work/res2.json"
expect "tests の観点が欠けたら記録しない" ng "終わっていない観点がある: tests" rb record "$id" "$work/res2.json"
expect "記録に失敗したら、commit を通さない" ng "tests/a.sh" rb check code
rb record "$id" "$work/res.json" >/dev/null; g commit -q -m cut; plan security
is "セキュリティレビュー役の観点は変わらない" "attack,privacy" "$(lens)"
result; rb record "$id" "$work/res.json" >/dev/null; rb comment >"$work/comment.md"
is "結果に tests の観点が出て、関門を通る" " correctness・adversarial・tests" "$(gate false 3 true) $(sed -n 's/^- コードレビュー役: //p' "$work/comment.md")"
lines 12 t >"$r/tests/a.sh"; g add -A; plan code
is "消したあとのコミットで、行を足すだけなら観点は増えない" "correctness,adversarial" "$(lens)"
result; rb record "$id" "$work/res.json" >/dev/null; g commit -q -m more; lines 8 t >"$r/tests/a.sh"; echo t9b >>"$r/tests/a.sh"; g add -A; seen code; g commit -q -m again; seen security
expect "同じテストのファイルを変えたコミットのどれかを tests で見ていなければ、結果を作らない" ng "code の tests（tests/a.sh）" rb comment
plan code --pr --full; result; rb record "$id" "$work/res.json" >/dev/null; rb comment >"$work/comment.md"
is "PR 全体を見直せば、通る" "" "$(gate false 5 true)"
fresh feature/cut2; lines 12 t >"$r/tests/a.sh"; lines 3 u >"$r/src/u.sh"; g add -A; plan code
is "テストの行が増えるだけ・ソースの行が消えるだけなら、観点は増えない" "correctness,adversarial" "$(lens)"
result; rb record "$id" "$work/res.json" >/dev/null; g commit -q -m grow; seen security; rb comment >"$work/comment.md"
is "GitHub の側でテストの行が消えていれば、関門は tests を求める" " コードレビュー役の観点が足りない（tests）" "$(gate false 9) $(gate false 9 true)"
is "大きい変更では、足りない観点を 1 回だけ言う" "コードレビュー役の観点が足りない（tests、scope）" "$(gate false 100 true)"
fresh feature/cut3; mv "$r/tests/b.sh" "$work/cut-b.sh"; g add -A; plan code
is "テストのファイルを消しても、tests の観点が要る" "correctness,adversarial,tests" "$(lens)"
fresh feature/cut5; { lines 8 u; echo u9b; } >"$r/tests/u.sh"; mv "$r/src/u.sh" "$work/cut-u.sh"; g add -A; plan code
is "テストでないファイルをテストの場所へ移して直しても、観点は増えない（関門と同じ数え方）" "correctness,adversarial" "$(lens)"
fresh feature/cut4; lines 7 t >"$r/tests/a.sh"; g add -A; plan code
f="$r/.git/claude-review/code/$id.json"; jq '.lenses -= ["tests"]' "$f" >"$work/cut4.json" && cp "$work/cut4.json" "$f" # tests を見ない版の記録
jq '.lenses -= ["tests"]' "$work/plan.json" >"$work/plan4.json" && cp "$work/plan4.json" "$work/plan.json"
result; rb record "$id" "$work/res.json" >/dev/null
expect "commit の前の確認は、観点の中身までは見ない（PR の結果で止める）" ok "" rb check code
g commit -q -m cut4; seen security
expect "tests を見ていなければ、PR の結果を作らない" ng "code の tests（tests/a.sh）" rb comment
fresh feature/cut6; : >"$r/tests/empty.sh"; g add -A; seen code; g commit -q -m empty; g update-ref refs/remotes/origin/develop HEAD
g switch -q -c feature/cut7; g mv tests/empty.sh tests/moved.sh; plan code
is "空のテストのファイルでも、消えれば tests の観点が要る（関門の名前の変更の数え方と同じ）" "correctness,adversarial,tests" "$(lens)"
# 向き先が足したテストの行を、取り込みのときに捨てる
fresh feature/own1; { echo changed; lines 8 t; } >"$r/tests/b.sh"; echo o >"$r/src/own.sh"; g add -A; seen code; g commit -q -m own1; seen security
g switch -q -c feature/up refs/remotes/origin/develop; { lines 9 t; echo added; } >"$r/tests/b.sh"; g add -A; g commit -q -m up; g update-ref refs/remotes/origin/develop HEAD
g switch -q feature/own1; g merge -q -s ours -m ours feature/up; seen security
expect "取り込みで向き先のテストの行を捨てたら、コミットごとの記録だけでは結果を作らない" ng "tests/b.sh" rb comment
plan code --pr --full; result; rb record "$id" "$work/res.json" >/dev/null; rb comment >"$work/comment.md"
is "取り込んだあとの差分を見れば、結果を作れる" "" "$(gate false 5 true)"
g switch -q -c feature/up2 refs/remotes/origin/develop; echo z >"$r/src/up2.sh"; g add -A; g commit -q -m up2; g update-ref refs/keep/up2 HEAD
g switch -q -c feature/own2 refs/remotes/origin/develop; echo o2 >"$r/src/own2.sh"; lines 7 u >"$r/src/u.sh"; g add -A; seen code; g commit -q -m own2; echo o3 >"$r/src/own2.sh"; g add -A; seen code; g commit -q -m own3
g update-ref refs/remotes/origin/develop refs/keep/up2; g merge -q -m merge refs/remotes/origin/develop; seen security; rb comment >"$work/comment.md"
is "関係のない変更を取り込んだだけなら、見直さずに通る" "" "$(gate false 5)"
# 別の枝を挟んで取り込み、向き先の変更を捨てる。どのコミットも見てあっても、向き先の中身から今の中身へはたどれない
fresh feature/side1; echo side1 >"$r/src/u.sh"; g add -A; seen code; g commit -q -m side1
g switch -q -c feature/side0 refs/remotes/origin/develop; { lines 9 u; echo added; } >"$r/src/u.sh"; g add -A; g commit -q -m side0; g update-ref refs/remotes/origin/develop HEAD
g switch -q -c feature/side2; { lines 9 u; echo added2; } >"$r/src/u.sh"; g add -A; seen code; g commit -q -m side2
g switch -q feature/side1; g merge -q -s ours -m ours feature/side2; seen security
expect "別の枝を挟んで向き先の変更を捨てても、結果を作らない" ng "code の adversarial・correctness（src/u.sh）" rb comment
# 同じファイルを 2 回に分けて変え、どちらも見てあれば、つながる
fresh feature/chain; echo c1 >"$r/src/u.sh"; g add -A; seen code; g commit -q -m c1; echo c2 >"$r/src/u.sh"; g add -A; seen code; g commit -q -m c2; seen security
rb comment >"$work/comment.md"
is "見た差分が、向き先の中身から今の中身までつながれば通る" "" "$(gate false 5)"
echo c3 >"$r/src/u.sh"; g add -A; g commit -q -m c3; echo c4 >"$r/src/u.sh"; g add -A; seen code; g commit -q -m c4; seen security
expect "途中に見ていない差分があれば、つながらない" ng "src/u.sh" rb comment
chmod +x "$r/src/u.sh"; echo c2 >"$r/src/u.sh"; g add -A; g commit -q -m mode; seen security
expect "実行の権限だけが違う中身も、つながっているとみなさない" ng "src/u.sh" rb comment
q='tests/q"\t.sh' # 名前に、git が引用符で囲んで出す文字が入っている
fresh feature/quote0; lines 9 t >"$r/$q"; g add -A; seen code; g commit -q -m q0; g update-ref refs/remotes/origin/develop HEAD
g switch -q -c feature/up3; echo z >"$r/src/up3.sh"; g add -A; g commit -q -m up3
g switch -q -c feature/quote1 refs/remotes/origin/develop; lines 8 t >"$r/$q"; g add -A; seen code; g commit -q -m q1; g update-ref refs/remotes/origin/develop feature/up3
g merge -q --no-commit --no-ff feature/up3 >/dev/null 2>&1; lines 5 t >"$r/$q"; g add -A; g commit -q -m "merge and cut"; seen security
expect "取り込みのコミットの中で消したテストの行は、名前に引用符があっても見直しになる" ng "まだ見ていない分がある: code の" rb comment
fresh feature/cut8; lines 6 t >"$r/tests/a.sh"; lines 80 w >"$r/src/w.sh"; g add -A; plan code
is "大きい変更でテストの行も消えたとき、tests は 1 回だけ" "correctness,adversarial,tests,scope" "$(lens)"
result; rb record "$id" "$work/res.json" >/dev/null; g commit -q -m cut8; seen security; rb comment >"$work/comment.md"
is "大きい変更の結果にも、tests は 1 回だけ" "correctness・adversarial・tests・scope" "$(sed -n 's/^- コードレビュー役: //p' "$work/comment.md")"
is "テストの見分け方が、関門のものと同じ" "$(sed -n "s/^TEST_DIRS_RE='\(.*\)'\$/\1/p" "$repo/hooks/guard-bash.sh")" "$(jq -r .tests "$repo/hooks/review-bots.json")"
g update-ref refs/remotes/origin/develop refs/keep/dev

echo "--- ドキュメントだけの PR ---"
g switch -q -c docs/only refs/remotes/origin/develop; echo 'y' >>"$r/README.md"; g add -A; g commit -q -m docs
rb comment >"$work/comment.md"
is "ドキュメントだけの PR は、動かさずに通る" "" "$(gate true 1)"
is "ドキュメントだけでないのに skipped なら止める" 1 "$(gate false 1 | grep -c 'ドキュメントだけの変更ではない')"

echo
if [ "$fail" = 0 ]; then echo "すべて成功（$pass 件）"; else echo "失敗 $fail 件 / 成功 $pass 件（$work）"; exit 1; fi
