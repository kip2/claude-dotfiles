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
gate() { # gate <ドキュメントだけか> <行数> ： 出したコメントを、関門の判定にかける。通れば空
  jq -rRs --arg sha "$(g rev-parse HEAD)" --arg base "$(g merge-base HEAD refs/remotes/origin/develop)" --argjson docs_only "$1" --argjson lines "$2" --argjson cfg "$(jq -c . "$repo/hooks/review-bots.json")" \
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
is "違う向き先で作った結果は、関門で止まる" 1 "$(jq -rRs --arg sha "$(g rev-parse HEAD)" --arg base "$base_main" --argjson docs_only false --argjson lines 5 --argjson cfg "$(jq -c . "$repo/hooks/review-bots.json")" -f "$repo/hooks/review-gate.jq" "$work/comment.md" | grep -c 'PR の向き先と違う')"
expect "本当の向き先で作ると、見ていない分が出る" ng "evil.sh" rb comment --base main
g update-ref refs/remotes/origin/develop refs/remotes/origin/main

echo "--- ドキュメントだけの PR ---"
g switch -q -c docs/only refs/remotes/origin/develop; echo 'y' >>"$r/README.md"; g add -A; g commit -q -m docs
rb comment >"$work/comment.md"
is "ドキュメントだけの PR は、動かさずに通る" "" "$(gate true 1)"
is "ドキュメントだけでないのに skipped なら止める" 1 "$(gate false 1 | grep -c 'ドキュメントだけの変更ではない')"

echo
if [ "$fail" = 0 ]; then echo "すべて成功（$pass 件）"; else echo "失敗 $fail 件 / 成功 $pass 件（$work）"; exit 1; fi
