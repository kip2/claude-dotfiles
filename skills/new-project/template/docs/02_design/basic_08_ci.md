## 8. CI とマージの関門

人の手を要るものだけに絞り、ほかは Claude がマージまで進めるための仕組み。だれがマージするかの決まりは [CLAUDE.md](../../CLAUDE.md) 2 章にある（この章は仕組みの説明で、食い違ったら CLAUDE.md が正しい）。

### 8.1 ワークフロー

| ファイル | いつ動くか | 中身 |
|---|---|---|
| `ci.yml` | develop・main・まとめ用ブランチ `batch/〜` への PR、develop・main への push | 下の 8.2 のジョブ |
| `docs.yml` | 同じ | Q&A の一覧が最新か（`static` でも同じものを見る） |

### 8.2 ci.yml のジョブ

| ジョブ | 中身 | 落ちる条件 |
|---|---|---|
| unit・integration・formal・static・secrets | `.github/merge-gate.json` の `stages` に書いたコマンド（手元でも `bash .github/ci/run.sh all` で流せる） | コマンドの失敗。コードがあるのに `unit` が `none` |
| ci-ok | 上の全部が成功したかをまとめる | どれかが成功でない |
| results-base・results-head | PR のときだけ、向き先の版と PR の版でテストを流して測る。別の機械で、キャッシュを使わない | — |
| results-compare | 2 つの結果を比べ、減ったものを実行のまとめに書く。道具と設定は、向き先の版を使う | — |
| results-kept | 減っていないときだけ動く、印だけのジョブ | 落ちない。減ったか、確かめられなければ飛ばされる |

- テストが減っても CI は成功のままにする。正しい理由で減らす PR を、ユーザーがそのままマージできるようにするため。だから `results-*` は `ci-ok` に入れない。
- 何を測るかは `.github/merge-gate.json` の `results` に書く（書き方は `.github/ci/results.sh` の先頭）。`none` のあいだは比べないので、最初のテストと一緒に必ず書く。

### 8.3 CI の安全の決まり

- 権限は `contents: read` だけ。secrets は使わない。`pull_request` で動かす（`pull_request_target` は使わない）。
- 外部の Action はコミットの SHA で固定し、横に版を書く。checkout は `persist-credentials: false` にする。
- 外から来る値は `env:` で渡し、`run:` に `${{ }}` で直接埋め込まない。
- 外から取るバイナリは、版と SHA-256 を固定する。

### 8.4 GitHub の側の守り（ruleset）

`.github/rulesets/protect-main-develop.json` を develop・main にかける（登録と変更はユーザーが行う。Private の無料プランでは使えない）。

| 決まり | 中身 |
|---|---|
| 削除・強制 push の禁止、PR 必須 | 承認は 0 件（ひとりで進めるため） |
| 必須のチェック `ci-ok` | GitHub Actions が出した `ci-ok`（`integration_id` 15368）が成功するまで、だれもマージできない。ジョブが増えても、`ci-ok` の `needs` に足せば ruleset は直さずに済む |
| 最新のブランチであることは求めない（`strict` が `false`） | 1 つ入るたびに、残りの PR を全部取り込み直して CI を流し直すことになるため。Claude のマージでは、安全フックが向き先より遅れていないかを確かめる |

- 必須のチェックは、結果が出ないと PR がずっとマージできない。`ci-ok` がどの PR でも結果を出すための決まりは、`ci.yml` の先頭に書いてある。
- `ci-ok` が見るのは CI だけ。レビューと `results-kept` は、安全フックと CLAUDE.md の決まりで見る。

### 8.5 マージの関門

develop 向けの PR は、安全フックが、マージのコマンドの前に次の全部を GitHub に問い合わせる。1 つでも足りないか、確かめられなければ止める。

- `stages` に書いたジョブが、全部成功している。
- `results-kept` が成功している（`results` が `{"none": "理由"}` なら見ない）。
- 先頭のコミットについて、コードとセキュリティの 2 つのレビュー役の結果が PR のコメントにあり、未対応の指摘がない。
- そのコミットの GitHub Actions の実行が全部成功し、向き先より遅れていない。

関門を通っても、関門そのものやテストを緩めうる変更は、ユーザーがマージする。場所の一覧は、安全フックの共通の一覧と、`.github/merge-gate.json` の `protect`。

- 設計書（`docs/02_design/`）と Q&A の記録（`docs/04_qa_log.md`・`docs/qa/`）は守らない。関門を通れば Claude がマージしてよい。決まりそのものは `CLAUDE.md` と `.github/` にあり、そちらは守られている。
- `protect` はパスの先頭で比べる（`scripts/` はその下の全部、`package.json` はその名前で始まるもの）。下のフォルダの同じ名前には当たらないので、モノレポなら `packages/app/package.json` のように足す。
- CI・リリース・権限に効くファイルを新しく足すときは、`protect` にも足す。
- レビュー役の結果は、形と中身の条件だけを見る。レビューが本当に行われたかは、機械では確かめられない。
