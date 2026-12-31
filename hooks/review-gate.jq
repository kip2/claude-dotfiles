# AI レビューの結果コメントの中身を確かめる。問題があれば理由を 1 行で、なければ空文字を返す。
# 安全フック（guard-bash.sh の merge_gate）が使う。コメントは hooks/review-bots.sh comment が作る。
#
# 使い方: jq -rR -s --arg sha <先頭のコミット> --arg base <向き先との共通の祖先> --argjson docs_only <true|false> --argjson lines <変わった行の数> --argjson tests_cut <true|false> --argjson cfg <設定> -f review-gate.jq <本文>
#   tests_cut は、テストのファイルで行が消えたか。小さい変更でも、コードレビュー役の tests の観点を求める
#   docs_only・lines・tests_cut は、コメントの中身ではなく、GitHub から読んだ PR の変更したファイルから出したものを渡す
#
# コメントの形: 1 行目が <!-- ai-review-gate --> で、```json のブロックが 1 つだけある

def filled: type == "string" and test("[^[:space:]]");
def bot_name: if . == "code" then "コードレビュー役" else "セキュリティレビュー役" end;

def problem:
  if type != "object" then "結果が JSON のオブジェクトではない"
  elif .version != 2 then "version が 2 ではない"
  elif .head != $sha then "レビューしたコミット（\(.head // "なし")）が、PR の先頭のコミットと違う。最新のコミットで結果を作り直すこと"
  elif .base != $base then "レビューした範囲（\(.base // "なし") から）が、PR の向き先と違う。comment --base <向き先のブランチ> で作り直すこと"
  elif (.bots | type) != "object" then "bots がない"
  elif (.findings | type) != "array" then "findings がない（指摘がなければ空の配列）"
  else
    . as $r
    | (if $lines <= $cfg.small_lines then "small" else "full" end) as $size
    | [ (("code", "security") as $b
          | $r.bots[$b]
          | if type != "object" then "\($b | bot_name)の結果がない"
            elif $docs_only and .status == "skipped" then empty
            elif .status == "skipped" then "\($b | bot_name)を動かしていないが、ドキュメントだけの変更ではない"
            elif .status != "pass" then "\($b | bot_name)が pass ではない"
            elif (.lenses | type) != "array" then "\($b | bot_name)に lenses がない"
            else ((($cfg[$b][$size] | if $b == "code" and $tests_cut and index("tests") == null then . + ["tests"] else . end) - .lenses) as $lack
              | if ($lack | length) > 0 then "\($b | bot_name)の観点が足りない（\($lack | join("、"))）" else empty end) end),
        ($r.findings[]
          | if type != "object" then "findings の中に、オブジェクトでないものがある"
            else (.id // "?" | tostring) as $id
            | if (.id | filled | not) or (.title | filled | not) then "指摘「\($id)」に id か title がない"
              elif (.severity | IN("critical", "high", "medium", "low") | not) then "指摘「\($id)」の severity が正しくない"
              elif (.status | IN("fixed", "rejected", "accepted", "open") | not) then "指摘「\($id)」の status が正しくない"
              elif .status == "open" then "指摘「\($id)」（\(.severity)）が未対応"
              elif (.note | filled | not) then "指摘「\($id)」に note（どう直したか・直さない理由）がない"
              elif .status == "accepted" and (.severity | IN("critical", "high")) then "重大な指摘「\($id)」（\(.severity)）が残っている。直すか、ユーザーに任せること"
              else empty end
            end)
      ]
    | .[0] // ""
  end;

gsub("\r"; "")
| if test("^<!-- ai-review-gate -->[ \t]*\n") | not then "1 行目が <!-- ai-review-gate --> ではない"
  else [match("(^|\n)```json[ \t]*\n(?<body>.*?)\n```[ \t]*(\n|$)"; "gm") | .captures[] | select(.name == "body") | .string]
    | if length != 1 then "```json のブロックが 1 つではない（\(length) 個）"
      else (.[0] | try fromjson catch null) as $j
        | if $j == null then "JSON として読めない" else ($j | problem) end
      end
  end
