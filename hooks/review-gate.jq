# AI レビューの結果コメントの中身を確かめる。問題があれば理由を 1 行で、なければ空文字を返す。
# 安全フック（guard-bash.sh の merge_gate）と、投稿の前の確認（skills/pr-gate/scripts/check-review.sh）が使う。
#
# 使い方: jq -rR -s --arg sha <PR の先頭のコミット> -f review-gate.jq <コメントの本文>
#
# コメントの形（書き方は skills/pr-gate/SKILL.md）:
#   1 行目が <!-- ai-review-gate --> で、```json のブロックが 1 つだけある

def LENSES: ["correctness", "adversarial", "security", "tests", "scope", "privacy"];
def filled: type == "string" and test("[^[:space:]]");

def problem($sha):
  if type != "object" then "結果が JSON のオブジェクトではない"
  elif .version != 1 then "version が 1 ではない"
  elif .head != $sha then "レビューしたコミット（\(.head // "なし")）が、PR の先頭のコミットと違う。最新のコミットでレビューし直すこと"
  elif (.lenses | type) != "object" then "lenses がない"
  elif (.findings | type) != "array" then "findings がない（指摘がなければ空の配列を書く）"
  else
    . as $r
    | [ (LENSES[] | . as $l | $r.lenses[$l]
          | if type != "object" then "観点「\($l)」のレビューがない"
            elif .verdict != "pass" then "観点「\($l)」が pass ではない"
            elif (.by | filled | not) or (.summary | filled | not) then "観点「\($l)」に by（何でレビューしたか）か summary（見たこと）がない"
            else empty end),
        ($r.findings[]
          | if type != "object" then "findings の中に、オブジェクトでないものがある"
            else (.id // "?" | tostring) as $id
            | if (.id | filled | not) or (.title | filled | not) then "指摘「\($id)」に id か title がない"
              elif (.lens | IN(LENSES[]) | not) then "指摘「\($id)」の lens が正しくない"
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
        | if $j == null then "JSON として読めない" else ($j | problem($sha)) end
      end
  end
