#!/usr/bin/env bash
# レビュー役（bot）の記録を扱う。どの差分を、どの観点で見るかを決め、結果を残し、見終わっているかを答える。
# レビューそのものは、サブエージェント（agents/code-reviewer.md・security-reviewer.md）が行う。流れは skills/review-bots/SKILL.md、
# 設計は docs/review-bots.md。安全フック（guard-bash.sh）が、commit の前に code を、push の前に security を check する。
#
#   code     : コードレビュー役。1 つのコミットの差分を見る
#   security : セキュリティレビュー役。向き先のブランチから分かれたあとの、全部の差分を見る
#
# 使い方（どれも -C <フォルダ> を付けられる）:
#   review-bots.sh enabled                      このリポジトリでレビュー役を動かすなら 0、動かさないなら 1
#   review-bots.sh check  <役> [<対象>]         見終わっていれば 0。いなければ 1 と理由
#   review-bots.sh plan   <役> [<対象>] [--full]  まだ見ていないファイルの差分と、観点・モデルを出す（JSON）。--full は全部のファイルを全部の観点で
#   review-bots.sh record <実行の番号> <結果の JSON>  結果を残す。観点が欠ける・時間切れなら残さない
#   review-bots.sh resolve <実行の番号> <指摘の id> <rejected | accepted> <理由>
#   review-bots.sh resolve <実行の番号> <指摘の id> fixed <どう直したか> --by <直したあとを見た実行の番号>
#   review-bots.sh comment [--base <ブランチ>]    PR に書く結果（マージの関門が読む形）を出す
#   <対象>: --staged（code の既定）・--amend・--commit <SHA>・--pr [<リビジョン>]（security の既定）。--pr には --base <ブランチ> も付けられる
#
# 終了コード: 0 = よい / 1 = 足りない・記録しなかった / 2 = 確かめられない（安全フックは、1 でも 2 でも止める）
#
# 記録は、リポジトリの共通の .git の中（claude-review/）に置く。追跡されず、ワークツリーの間で共有され、サンドボックスの中からも書ける。
# 差分の指紋は、ファイルごとの「前の中身・後の中身・パス」。中身が同じなら、コミットし直しても見直さない。
set -euo pipefail

die() { echo "$*" >&2; exit 2; }
trap 'echo "レビュー役の道具が途中で失敗した（$LINENO 行目）" >&2; exit 2' ERR
set -E
command -v jq >/dev/null 2>&1 || die "jq が見つからない"
here="$(cd "$(dirname "$(realpath "${BASH_SOURCE[0]}")")" && pwd)"

cmd="${1:-}"; [ $# -eq 0 ] || shift
dir=.; mode=""; rev=""; full=0; base=""; by=""; args=()
while [ $# -gt 0 ]; do
  case "$1" in
    -C) dir="${2:?-C のフォルダがない}"; shift ;;
    --staged | --amend) mode="${1#--}" ;;
    --commit) mode=commit; rev="${2:?--commit の SHA がない}"; shift ;;
    --pr) mode=pr; case "${2:-}" in '' | -*) ;; *) rev="$2"; shift ;; esac ;;
    --base) base="${2:?--base のブランチがない}"; shift ;;
    --by) by="${2:?--by の番号がない}"; shift ;;
    --full) full=1 ;;
    *) args+=("$1") ;;
  esac
  shift
done

# 手元の git の設定で、差分の見え方が変わらないようにする
g() { git -C "$dir" -c core.quotepath=off -c diff.orderFile=/dev/null --literal-pathspecs "$@"; }
DIFF=(diff --no-renames --no-ext-diff --no-textconv --no-color --ignore-submodules=none)
top="$(g rev-parse --show-toplevel 2>/dev/null)" || die "git のリポジトリではない: $dir"
state="$(g rev-parse --path-format=absolute --git-common-dir)/claude-review"
EMPTY="$(g hash-object -t tree /dev/null)" # 空のツリー
tmp1="$(mktemp)"; tmp2="$(mktemp)"
trap 'rm -f -- "$tmp1" "$tmp2"' EXIT

base_ref() { # 向き先のブランチを出す（指定、リモートの develop、既定のブランチの順）。なければ空
  local b h
  if [ -n "$base" ]; then
    for b in "$base" "refs/remotes/origin/$base"; do
      if g rev-parse -q --verify "$b^{commit}" >/dev/null 2>&1; then echo "$b"; return 0; fi
    done
    die "向き先のブランチが見つからない: $base"
  fi
  h="$(g symbolic-ref -q refs/remotes/origin/HEAD || true)"
  for b in refs/remotes/origin/develop "$h" refs/remotes/origin/main refs/remotes/origin/master; do
    if [ -n "$b" ] && g rev-parse -q --verify "$b^{commit}" >/dev/null 2>&1; then echo "$b"; return 0; fi
  done
}
bref="$(base_ref)"

# 設定: 既定（review-bots.json）に、リポジトリの .github/merge-gate.json の review を重ねる。
# 向き先のブランチに入っている版（ユーザーがマージしたもの）を使う。まだ入っていなければ、手元のファイルを使う
own=""
if [ -n "$bref" ] && g cat-file -e "$bref:.github/merge-gate.json" 2>/dev/null; then own="$(g show "$bref:.github/merge-gate.json")"
elif [ -f "$top/.github/merge-gate.json" ]; then own="$(cat "$top/.github/merge-gate.json")"; fi
if [ "$cmd" = enabled ]; then
  [ -n "$own" ] || exit 1
  on="$(jq -r '.review.enabled' <<<"$own" 2>/dev/null)" || die ".github/merge-gate.json が読めない"
  if [ "$on" = false ]; then exit 1; fi
  exit 0
fi
cfg="$(jq -c --argjson own "${own:-"{}"}" '. * ($own.review // {})' "$here/review-bots.json" 2>/dev/null)" || die ".github/merge-gate.json が読めない"

# 対象の差分の両端を A と B に入れる。B が空なら、ステージ
range() { # range <役>
  [ -n "$mode" ] || { if [ "$1" = code ]; then mode=staged; else mode=pr; fi; }
  case "$mode" in
    staged) A="$(g rev-parse -q --verify 'HEAD^{commit}' || echo "$EMPTY")"; B="" ;;
    amend) # 取り込みのコミットのやり直しは、足した分だけを見る
      if g rev-parse -q --verify 'HEAD^2' >/dev/null; then A="$(g rev-parse HEAD)"
      else A="$(g rev-parse -q --verify 'HEAD^^{commit}' || echo "$EMPTY")"; fi
      B="" ;;
    commit) B="$(g rev-parse -q --verify "$rev^{commit}")" || die "コミットが見つからない: $rev"; A="$(g rev-parse -q --verify "$B^^{commit}" || echo "$EMPTY")" ;;
    pr)
      B="$(g rev-parse -q --verify "${rev:-HEAD}^{commit}")" || die "リビジョンが見つからない: ${rev:-HEAD}"
      # 向き先がまだリモートにない（最初の push）なら、全部を見る
      if [ -n "$bref" ]; then A="$(g merge-base "$bref" "$B")" || die "$bref と共通の祖先がない"; else A="$EMPTY"; fi ;;
  esac
  if [ -n "$B" ]; then ENDS=("$A" "$B"); else ENDS=(--cached "$A"); fi
}

# 対象のファイルの一覧（JSON）を FILES に入れる
#   fp が指紋、now が後の中身、docs がドキュメントか、lines が増えた行と減った行の合計（バイナリは数えられないので、大きい変更とみなして 1000）
load_files() {
  g "${DIFF[@]}" --raw --no-abbrev -z "${ENDS[@]}" >"$tmp1" || die "差分が読めない"
  g "${DIFF[@]}" --text --numstat -z "${ENDS[@]}" >"$tmp2" || die "差分が読めない"
  [ -z "$(tr -cd '\n' <"$tmp1" | tr '\n' x)" ] || die "名前に改行の入ったファイルがある。確かめられないので、名前を変えること"
  iconv -f UTF-8 -t UTF-8 "$tmp1" >/dev/null 2>&1 || die "名前が UTF-8 でないファイルがある。確かめられないので、名前を変えること"
  FILES="$(jq -nc --slurpfile raw <(tr '\0' '\n' <"$tmp1" | jq -Rnc '[inputs] | [range(0; length; 2) as $i | {k: .[$i], p: .[$i + 1]}]') \
    --slurpfile num <(tr '\0' '\n' <"$tmp2" | jq -Rnc '[inputs | capture("^(?<a>[0-9-]+)\t(?<d>[0-9-]+)\t(?<p>.*)$") | {key: .p, value: (if .a == "-" then 1000 else (.a | tonumber) + (.d | tonumber) end)}] | from_entries') \
    --argjson c "$cfg" '
    $raw[0] | map((.k | split(" ")) as $k | ($k[0][1:]) as $om | {
      path: .p, fp: "\($om) \($k[1]) \($k[2]) \($k[3]) \(.p)", now: "\($k[1]) \($k[3])",
      # 実行できるファイル・リンク・サブモジュールは、名前がドキュメントでも、ドキュメントとして扱わない
      docs: ((.p | test($c.docs)) and (.p | test($c.not_docs) | not) and ([$om, $k[1]] | all(IN("100644", "000000")))),
      lines: ($num[0][.p] // 1)})')" || die "差分の一覧が読めない"
  [ -n "$FILES" ] || die "差分の一覧が読めない"
}

runs_json() { # runs_json <役> ： 残した記録の全部。壊れた記録があれば失敗する
  local -a f=("$state/$1"/*.json)
  if [ -e "${f[0]}" ]; then jq -sc 'map(select(.recorded))' "${f[@]}"; else echo '[]'; fi
}
load_runs() {
  runs_json code >"$tmp1" || die "レビューの記録が読めない（$state/code）"; CODE="$(cat "$tmp1")"
  runs_json security >"$tmp1" || die "レビューの記録が読めない（$state/security）"; SEC="$(cat "$tmp1")"
}

# 記録の数え方（jq の関数）
#   blocked: 未対応の重大な指摘がある指紋。どの記録の指摘でも効く（見直して指摘が出なくても、消えない）。file のない指摘は、その実行のファイル全部にかかる
#   seen   : 指紋ごとの、見終わった観点
JQ_LIB='
  def serious: .status == "open" and (.severity | IN("critical", "high"));
  def blocked: [.[] | . as $r | .findings[] | select(serious) | (.file // "") as $p | $r.files[] | select($p == "" or .path == $p) | .fp] | map({key: ., value: true}) | from_entries;
  def seen: blocked as $b | reduce (.[] | .lenses as $l | .files[] | {fp, l: $l}) as $x ({}; if $b[$x.fp] then . else .[$x.fp] += $x.l end) | map_values(unique);'

pending() { # pending <役> ： まだ見ていないファイル（ドキュメントを除く）を PENDING に入れる
  local r; load_files; load_runs
  if [ "$1" = code ]; then r="$CODE"; else r="$SEC"; fi
  PENDING="$(jq -nc --slurpfile f <(printf '%s' "$FILES") --slurpfile r <(printf '%s' "$r") "$JQ_LIB"'
    ($r[0] | seen) as $s | [$f[0][] | select(.docs | not) | select($s[.fp] | not)]')" || die "レビューの記録と比べられない"
}

role() { case "${args[0]:-}" in code | security) BOT="${args[0]}" ;; *) die "役は code か security" ;; esac; }
run_file() { # run_file <実行の番号> ： 記録のファイルを F に入れる
  [[ "$1" =~ ^(code|security)-[0-9]+-[0-9]+$ ]] || die "実行の番号が正しくない: $1"
  F="$state/${1%%-*}/$1.json"
  [ -f "$F" ] || die "記録がない: $1"
}

case "$cmd" in
  check)
    role; range "$BOT"; pending "$BOT"
    [ "$PENDING" != '[]' ] || exit 0
    jq -r --arg b "$BOT" '"\(if $b == "code" then "コードレビュー役" else "セキュリティレビュー役" end)がまだ見ていない（または重大な指摘が残っている）ファイルが \(length) 件ある: \(map(.path) | .[0:5] | join("、"))"' <<<"$PENDING"
    exit 1 ;;

  plan)
    role; range "$BOT"; pending "$BOT"
    if [ "$full" = 1 ]; then PENDING="$(jq -c 'map(select(.docs | not))' <<<"$FILES")"; fi
    if [ "$PENDING" = '[]' ]; then echo '{"needed":false,"reason":"見るものがない（ドキュメントだけか、もう見た差分）"}'; exit 0; fi
    mkdir -p "$state/$BOT"
    id="$BOT-$(date +%Y%m%d%H%M%S)-$RANDOM"
    diff="$state/$BOT/$id.diff"
    mapfile -t paths < <(jq -r '.[].path' <<<"$PENDING")
    git -C "$top" -c core.quotepath=off -c diff.orderFile=/dev/null --literal-pathspecs "${DIFF[@]}" --text "${ENDS[@]}" -- "${paths[@]}" >"$diff" || die "差分が作れない"
    [ "$(grep -ac '^diff --git ' "$diff" || true)" -eq "${#paths[@]}" ] || die "差分に出てこないファイルがある。レビューできないので止めた"
    jq -n --arg id "$id" --arg bot "$BOT" --arg diff "$diff" --arg top "$top" --arg branch "$(g symbolic-ref --short -q HEAD || true)" \
      --argjson now "$(date +%s)" --argjson full "$full" --slurpfile ff <(printf '%s' "$PENDING") --argjson c "$cfg" '
      $ff[0] as $f | ([$f[].lines] | add) as $n | ($full == 0 and $n <= $c.small_lines) as $small
      | {id: $id, bot: $bot, recorded: false, started: $now, branch: $branch, lines: $n,
         lenses: $c[$bot][if $small then "small" else "full" end], files: $f, findings: [], diff: $diff,
         model: (if $small then $c.light_model else null end), root: $top}' >"$state/$BOT/$id.json"
    jq '{needed: true, id, lenses, model, lines, diff, root, files: [.files[].path]}' "$state/$BOT/$id.json" ;;

  record)
    run_file "${args[0]:-}"; in="${args[1]:-}"
    [ -f "$in" ] || die "結果のファイルがない: $in"
    out="$(jq -n --slurpfile run "$F" --slurpfile res "$in" --argjson now "$(date +%s)" --argjson c "$cfg" '
      def filled: type == "string" and test("[^[:space:]]");
      $run[0] as $run | $res[0] as $res
      | if $run.recorded then {error: "もう記録してある"}
        elif $now - $run.started > $c.timeout_minutes * 60 then {error: "時間切れ（\($c.timeout_minutes) 分）。plan からやり直すこと"}
        elif ($res | type) != "object" or ($res.lenses | type) != "object" or ($res.findings | type) != "array" then {error: "結果の形が正しくない（lenses と findings が要る）"}
        else
          ([$run.lenses[] | select($res.lenses[.] as $l | ($l | type) != "object" or $l.verdict != "done" or ($l.summary | filled | not))]) as $miss
          | ([$res.findings[] | select((type != "object") or (.id | filled | not) or (.title | filled | not)
              or (.severity | IN("critical", "high", "medium", "low") | not) or (.status // "open") != "open"
              or ((.lens as $l | $run.lenses | index($l)) | not))]) as $bad
          | if ($miss | length) > 0 then {error: "終わっていない観点がある: \($miss | join("、"))"}
            elif ($bad | length) > 0 then {error: "形の正しくない指摘がある: \($bad[0] | tostring)"}
            elif ([$res.findings[].id] | length != (unique | length)) then {error: "指摘の id が重なっている"}
            else {ok: ($run + {recorded: true, summaries: ($res.lenses | map_values(.summary)),
              # 差分にないファイルへの指摘は、ファイルを決めない指摘として残す
              findings: ($res.findings | map(. + {status: "open"} | (.file // "") as $p
                | if $p == "" or ([$run.files[].path] | index($p)) then . else del(.file) + {where: $p} end))})} end
        end' 2>/dev/null)" || { echo "記録しなかった: 結果の JSON が読めない: $in" >&2; exit 1; }
    if [ "$(jq 'has("error")' <<<"$out")" = true ]; then jq -r '"記録しなかった: " + .error' <<<"$out" >&2; exit 1; fi
    jq .ok <<<"$out" >"$F.tmp" && mv "$F.tmp" "$F"
    jq -r '[.findings[] | select(.severity | IN("critical", "high"))] | if length == 0 then "記録した。重大な指摘はない" else "記録した。重大な指摘が \(length) 件ある。直して plan からやり直すか、誤りなら resolve で理由を残すこと" end' "$F" ;;

  resolve)
    [ "${#args[@]}" -eq 4 ] || die "使い方: resolve <実行の番号> <指摘の id> <rejected | accepted | fixed> <理由> [--by <番号>]"
    byrun=null
    if [ -n "$by" ]; then run_file "$by"; byrun="$(jq -c '{id, bot, recorded, started}' "$F")"; fi
    run_file "${args[0]}"
    out="$(jq --arg i "${args[1]}" --arg s "${args[2]}" --arg n "${args[3]}" --argjson by "$byrun" '
      . as $r | [.findings[] | select(.id == $i)] as $hit
      | if ($s | IN("rejected", "accepted", "fixed") | not) then {error: "status は rejected・accepted・fixed のどれか"}
      elif ($n | test("[^[:space:]]") | not) then {error: "理由が空"}
      elif ($hit | length) == 0 then {error: "その id の指摘がない"}
      elif $s == "accepted" and ($hit[0].severity | IN("critical", "high")) then {error: "重大な指摘は accepted にできない。直すか、誤りなら rejected、判断できなければユーザーに任せること"}
      elif $s == "fixed" and ($by == null or $by.recorded != true or $by.bot != $r.bot or $by.id == $r.id or $by.started < $r.started)
        then {error: "fixed には、直したあとの差分を同じ役が見た記録の番号（--by）が要る"}
      else {ok: ($r | .findings |= map(if .id == $i then . + {status: $s, note: $n} + (if $s == "fixed" then {by: $by.id} else {} end) else . end))} end' "$F")" || die "記録が読めない"
    if [ "$(jq 'has("error")' <<<"$out")" = true ]; then jq -r .error <<<"$out" >&2; exit 1; fi
    jq .ok <<<"$out" >"$F.tmp" && mv "$F.tmp" "$F"
    echo "指摘 ${args[1]} を ${args[2]} にした" ;;

  comment)
    head="$(g rev-parse HEAD)"; mode=pr; rev="$head"; range code; load_files; load_runs
    pr="$FILES"; mbase="$A"
    # コードレビュー役は、コミットごとに見た記録も使う。取り込みのコミットの中で変えたファイルは、PR 全体（--pr）で見たものだけを数える
    commits='[]'; merged='[]'
    if [ "$mbase" = "$EMPTY" ]; then revs="$(g rev-list "$head")"; else revs="$(g rev-list "$mbase..$head")"; fi
    for c in $revs; do
      if g rev-parse -q --verify "$c^2" >/dev/null; then
        g diff-tree --cc --name-only --no-commit-id -r "$c" >"$tmp2"
        merged="$(jq -Rnc --argjson m "$merged" '$m + [inputs]' <"$tmp2")"
      else
        mode=commit; rev="$c"; range code; load_files
        commits="$(jq -nc --slurpfile a <(printf '%s' "$commits") --slurpfile b <(printf '%s' "$FILES") '$a[0] + $b[0]')"
      fi
    done
    g ls-tree -r "$head" >"$tmp2"
    out="$(jq -n --arg head "$head" --arg base "$mbase" --arg branch "$(g symbolic-ref --short -q HEAD || true)" --argjson c "$cfg" \
      --slurpfile prf <(printf '%s' "$pr") --slurpfile cf <(printf '%s' "$commits") --argjson merged "$merged" \
      --slurpfile codef <(printf '%s' "$CODE") --slurpfile secf <(printf '%s' "$SEC") \
      --slurpfile treef <(jq -Rnc '[inputs | capture("^(?<m>[0-9]+) [a-z]+ (?<s>[0-9a-f]+)\t(?<p>.*)$") | {key: .p, value: "\(.m) \(.s)"}] | from_entries' <"$tmp2") "$JQ_LIB"'
      $prf[0] as $pr | $cf[0] as $commits | $codef[0] as $code | $secf[0] as $sec | $treef[0] as $tree
      | [$pr[] | select(.docs | not)] as $src
      | ([$src[].lines] | add // 0) as $n
      | (if $n <= $c.small_lines then "small" else "full" end) as $size
      | ($code | seen) as $cs | ($sec | seen) as $ss
      | ($commits | group_by(.path) | map({key: .[0].path, value: map(.fp)}) | from_entries) as $by_path
      # あるファイルを、ある観点で見終わっているか
      | def ok_code($f; $l): (($cs[$f.fp] // []) | index($l)) != null
          or (($merged | index($f.path)) == null and (($by_path[$f.path] // []) | length > 0 and all(.[]; ($cs[.] // []) | index($l) != null)));
        def ok_sec($f; $l): (($ss[$f.fp] // []) | index($l)) != null;
        [("code", "security") as $b | $c[$b][$size][] as $l | $src[] | . as $f
          | select((if $b == "code" then ok_code($f; $l) else ok_sec($f; $l) end) | not) | {b: $b, l: $l, p: .path}] as $lack
      | if ($lack | length) > 0 then
          {error: ("まだ見ていない分がある: " + ($lack | group_by(.b) | map("\(.[0].b) の \(map(.l) | unique | join("・"))（\(map(.p) | unique | .[0:5] | join("、"))）") | join(" / "))
            + "。plan <役> --pr --full で、PR 全体を見ること")}
        else
          ([$pr[].fp] + [$commits[].fp] | map({key: ., value: true}) | from_entries) as $fps
          | ([$pr[].path] | map({key: ., value: true}) | from_entries) as $paths
          | def bot($b): if ($src | length) == 0 then {status: "skipped", reason: "ドキュメントだけの変更"} else {status: "pass", lenses: $c[$b][$size]} end;
          {ok: {version: 2, head: $head, base: $base, bots: {code: bot("code"), security: bot("security")},
            findings: [($code + $sec)[] | . as $r
              # この PR の差分を見た記録か、同じブランチで、この PR のファイルを見た記録
              | select(any(.files[]; $fps[.fp]) or ($branch != "" and .branch == $branch and any(.files[]; $paths[.path])))
              | .findings[] | (.file // "") as $p
              | ([$r.files[] | select(.path == $p) | .now] | .[0]) as $then
              | ($tree[$p] // ("000000 " + ("0" * ($head | length)))) as $now
              | . + {bot: $r.bot, id: "\($r.id)/\(.id)"}
              | if .status == "open" and $p != "" and $now != $then then . + {status: "fixed", note: "指摘のあとに直し、もう一度レビューした"}
                elif .status == "open" and $p != "" and ($paths[$p] | not) then empty # もう PR の差分にないファイル
                else . end
              | {id, bot, lens, severity, title, status, note: (.note // "")}]}} end')" || die "結果をまとめられない"
    if [ "$(jq 'has("error")' <<<"$out")" = true ]; then jq -r .error <<<"$out" >&2; exit 1; fi
    json="$(jq .ok <<<"$out")"
    printf '<!-- ai-review-gate -->\n## AI レビューの結果\n\n'
    jq -r 'def line: if .status == "skipped" then "動かしていない（\(.reason)）" else .lenses | join("・") end;
      "- コードレビュー役: \(.bots.code | line)", "- セキュリティレビュー役: \(.bots.security | line)",
      "- 指摘: \(.findings | length) 件（直した \([.findings[] | select(.status == "fixed")] | length)、誤り \([.findings[] | select(.status == "rejected")] | length)、直さない \([.findings[] | select(.status == "accepted")] | length)、未対応 \([.findings[] | select(.status == "open")] | length)）"' <<<"$json"
    printf '\n```json\n%s\n```\n' "$json" ;;

  *) die "使い方: review-bots.sh <enabled | check | plan | record | resolve | comment>（詳しくはファイルの先頭）" ;;
esac
