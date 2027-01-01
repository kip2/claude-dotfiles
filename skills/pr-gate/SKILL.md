---
name: pr-gate
description: 自分のリポジトリの PR を、マージの関門（テスト・複数の AI レビュー・CI）に通してマージまで進める。関門の CI がないリポジトリに CI を入れる手順も含む。「PR をマージまで進めて」「関門を通して」「この PR をレビューしてマージして」「CI を入れて」と頼まれたとき、または /pr-gate で起動された時に使う。
---

# PR をマージの関門に通す

安全フック（`~/.claude/hooks/guard-bash.sh` の `merge_gate`）が、マージのコマンドの前に、下の全部を GitHub に問い合わせて確かめる。1 つでも足りなければ止まる。**止められたら、書かれた理由を直す。別の方法でマージしようとしない。**

| 関門 | フックが見るもの |
|---|---|
| テスト | 向き先のブランチの `.github/merge-gate.json` に書かれた、単体・結合・形式検証・静的な点検・秘密の検査のジョブが全部成功 |
| テストの結果 | 向き先の版より、通ったテストと網羅率が減っていない印（`results-kept`）が、この PR の CI で成功。`results` に「ない理由」が書いてあれば見ない |
| AI レビュー | PR のコメントに、今の先頭のコミットについての 2 つのレビュー役の結果があり、未対応の指摘がない |
| CI | そのコミットの GitHub Actions の実行が全部成功 |

ユーザーがマージするもの（関門を通っても、フックが止める）：

- `.github/`・`.claude/`・`.githooks/`・`CLAUDE.md`、テストと品質チェックの設定（`conftest.py`・`pyproject.toml`・`jest.config.*` など）、`merge-gate.json` の `protect` に書いた場所を変える PR
- テストか形式検証の仕様を消す PR、`package.json` の `scripts` か、テストと点検の欄（`jest`・`eslintConfig` など）を変える PR
- 上のファイルや `package.json` が、シンボリックリンクになっている PR（その PR で変えていなくても）、リンクを足す・変える PR、リンクかどうかを確かめられない PR
- テストか網羅率が減った PR、減っていないと確かめられない PR（印のジョブが飛ばされる。何が減ったかは、CI の `results-compare` のまとめに出る。テストの名前を変えただけなら回さない。`coverage` が `false` のリポジトリでは回す）
- リリース（既定のブランチが develop のリポジトリの main 向け）、`hold` のラベルが付いた PR

これに当たる PR も、レビューの結果まで書いてから、ユーザーにマージを頼む。

## 手順

1. **手元でテストする**: `bash .github/ci/run.sh all`（ひな形の CI の場合）か、そのプロジェクトのテストを全部流す。TLA+ などの仕様があれば、それも流す。
2. **push して PR を作る**: `git push -u origin <ブランチ>` のあと、`gh pr create --base <向き先> --title '…' --body-file <ファイル>`。1 つずつ単独のコマンドで流す（つなぐと、確認が出ることがある）。
3. **レビューの結果をまとめる**: commit と push の前に、2 つのレビュー役が見ている（review-bots スキル）。`bash ~/.claude/hooks/review-bots.sh comment > /tmp/<名前>.md` で、関門が読む形にする。足りない分があれば、何を見ればよいかが出る。
4. **直す**: 指摘を直したら、commit して push する。変えたファイルだけが、もう一度レビューされる。`critical`・`high` の指摘は、見直したあとに `resolve … fixed --by` で閉じる（review-bots スキルの手順 6）。
5. **結果を PR に書く**: `gh pr comment <番号> --body-file /tmp/<名前>.md`。push し直したら、結果も作り直して書く。フックは、先頭のコミットと違う結果を認めない。
6. **CI を待つ**: `gh pr checks <番号> --watch`。落ちたら直して 4 へ戻る。PR の向き先・題名・本文を変えると CI が流れ直すので、もう一度待つ。向き先を変えたのに流れ直さないリポジトリでは、コミットを足して push する（フックは、向き先を変える前の CI を数えない）。
7. **マージする**: 単独のコマンドで流す。`--squash` の代わりに `--merge` でもよい。

   ```
   gh pr merge <番号> --squash --match-head-commit <先頭のコミットの SHA>
   ```

8. **報告する**: マージした PR と、直さなかった指摘を伝える。

## レビューの決まり

- 結果のファイルは道具が作る。手で書いたり、書き換えたりしない。人が読むための説明を足すときは、`json` のブロックの後ろに書く。
- Public のリポジトリでは誰でも読める。秘密の中身や、まだ直っていない弱点の詳しい攻め方は書かない。
- `critical` と `high` は、直すか、誤りだと示すしかない。どちらもできなければ、マージせずにユーザーに任せる。
- レビューを流せなかったら、マージせずにユーザーに伝える。

## CI を入れる（既にあるリポジトリを、自動で進める仕組みに乗せる）

`.github/merge-gate.json` が向き先のブランチにないと、フックは「先に入れること」と言って止める。新しいプロジェクトには、new-project スキルの雛形から初めから入る。

**順番を守る: CI を入れる → 既定のブランチに入る → `ci-ok` を必須のチェックにする。** 先に必須にすると、`ci-ok` の結果が出ないので、どの PR もマージできなくなる。

1. 作業ブランチで `bash ~/.claude/skills/pr-gate/scripts/install-ci.sh <作業ツリー>` を流す。今あるファイルは上書きしない。
2. `.github/merge-gate.json` を、そのリポジトリに合わせる。
   - ひな形の CI を使う: `unit`・`integration` に、テストのコマンド（`run`）とジョブの名前（`jobs`。`unit`・`integration`）を書く。lint・型チェック・ビルドは `static` の `run` に足す。言語ごとの例は `~/.claude/skills/new-project/ci-languages.md`。
   - 今の CI を使う: 各段階の `jobs` に、今のジョブの名前を書く。`run` は消す。足りない段階は、今の CI にジョブを足す。全部の結果をまとめる `ci-ok`（ひな形の `ci.yml` にある。`if: always()` と、`results-*` のほかの全部のジョブを並べた `needs`。`results-*` は、減ったときに飛ばされるので入れない）も足す。その CI の `pull_request` が `paths` などで絞られていたら外し、`branches` には develop と main の両方を入れる（当たらない PR で `ci-ok` の結果が出ないため）。
   - `results`（テストの結果の比べ）を書く。`run` は、テストを流して、JUnit の XML を `$OUT/tests.xml` に、網羅率（LCOV）を `$OUT/lcov.info` に書くコマンド。書き方は `.github/ci/results.sh` の先頭にある。vitest の例: `"run": "npm ci && cov=\"$(mktemp -d)\" && npx --no-install vitest run --reporter=junit --outputFile=\"$OUT/tests.xml\" --coverage --coverage.reporter=lcov --coverage.reportsDirectory=\"$cov\" && cp \"$cov/lcov.info\" \"$OUT/lcov.info\""`。網羅率の書き出し先に `$OUT` を直接渡さない（Vitest は、始めに書き出し先の中身を全部消すので、`measure` に渡したフォルダの中身が消える）。手元では `bash .github/ci/results.sh measure <リポジトリの外のフォルダ>` で、2 つのファイルができるかを確かめる。今の CI を使うなら、ひな形の `ci.yml` の `results-` で始まる 4 つのジョブも足す。測る仕組みがなければ `{"none": "理由"}`。何も書かないと、フックが止める。
   - 流すものがない段階は `{"none": "理由"}`。`secrets` と、仕様があるときの `formal` は `none` にできない。
   - `protect` には、ひな形の既定（依存の一覧と lock ファイル・CI が使うスクリプトなど）が入っている。前に入れた `merge-gate.json` が残っているときは、ひな形を見て足りないものを足す。ほかに AI だけで変えさせたくない場所があれば書く（パスの先頭。例: `"deploy/"`）。設計書と Q&A の記録は書かない（関門を通れば AI がマージしてよい。2027-01-01 に決めた）。
3. 決まりと記録の形も、ひな形（`~/.claude/skills/new-project/template/`）に合わせる。今ある文は消さず、足りないものだけを足す。
   - `CLAUDE.md` 2 章の「develop 向けの PR のマージ」と「まとめ用ブランチ（batch/〜）」。「Claude はマージしない」と書いてあれば、そこを直す。main をリリース用にするなら、既定のブランチが develop かも確かめる（main のままだと、main 向けの PR も、関門を通れば安全フックは止めない。変えるのはユーザー）。
   - Q&A の一覧を作っているリポジトリ: `scripts/gen-qa-index.sh` と、`.gitattributes` の `docs/04_qa_log.md merge=union`。
   - 1 つの大きな設計書に並行して書き足しているリポジトリ: 章ごとの `basic_〜.md` に分け、元のファイルは目次にする。文と章の番号は変えない。別の PR にする。
4. `bash .github/ci/run.sh all`（今の CI を使うなら、そのテスト）で確かめ、PR を作る。**この PR はユーザーがマージする。**
5. 次の PR を 1 つ出し、`gh pr checks <番号>` に `ci-ok` が出て成功することを確かめる。
6. ユーザーに、GitHub の側でも `ci-ok` を必須にしてもらう（Public か有料プランだけ。Claude は ruleset を変えない）。
   - ruleset がまだない: ユーザーが自分のターミナルで `bash ~/.claude/skills/new-project/scripts/protect-existing-repos.sh` を流す。既定のブランチと（あれば）develop に `ci-ok` を出す CI があり、動いた結果もあれば、必須のチェックも一緒にかかる。
   - ruleset がある: 同じスクリプトが、`ci-ok` が必須でないリポジトリを知らせる（今ある ruleset は書き換えない）。GitHub の Settings → Rules → Rulesets → `protect-main-develop` で「Require status checks to pass」をオンにし、「Add checks」で `ci-ok`（GitHub Actions）を選び、「Do not require status checks on creation」もオンにして保存する。「Require branches to be up to date before merging」はオフのまま（1 つ入るたびに、ほかの PR を全部流し直すことになるため）。
   - そのあと `gh pr checks <番号> --required` に `ci-ok` が出れば、効いている。

`.github/workflows/` を含む push は、gh のトークンに Workflows の権限がないと GitHub に断られる。断られたら、そのままユーザーに伝え、その push はユーザーにしてもらう。CI のファイルは、push した時点で、レビューやマージの前に動き始める。だから、次の順で頼む。

1. **先に、ユーザー自身に差分を読んでもらう**: `git diff origin/<向き先>...<先頭のコミットの SHA> -- .github/`。見るところは `on:`・`permissions:`（`write` がないか）・`secrets`・足した Action・`run`。何を変えたかの説明も添える。`run` や `uses: ./…` が `.github/` の外のファイルを呼ぶなら、その差分も読んでもらう。差分が空なら、比べる相手がずれているので、push せずに止める。
2. 読んで問題がなければ、確かめたコミットだけを push してもらう: `git -c credential.helper= -c credential.https://github.com.helper= push https://github.com/<owner>/<repo>.git <同じ SHA>:refs/heads/<ブランチ>`。パスワードの欄には、そのリポジトリだけ・期限 1 日・Contents と Workflows が Read and write の一時的なトークンを入れる（終わったら消す）。ふつうの `git push` では、ユーザーのターミナルでも Claude 用のトークンが使われて、また断られる。
3. 終わったら、Claude が `git fetch origin` してから続ける。

Claude 用のトークンに Workflows の書き込みを足すよう勧めない（CI のファイルを自由に書き換えられると、関門を越えられるため）。
