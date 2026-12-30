# マージの関門

自分のリポジトリで、AI（Claude Code）が PR をマージまで進めるための仕組み。2026-12-30 に決めた。

- 対象: `hooks/automation-repos.txt` に書いたリポジトリ（今は `kip2/*`）。
- AI が確認なしで行ってよいこと: main / develop のほかのブランチとタグへの push、PR の作成と PR へのコメント、**関門をすべて通った PR のマージ**。
- 今までどおり禁止: main / develop への直接の push、強制 push、リモートのブランチやタグの削除、リポジトリの削除と設定の変更、ブランチ保護・ruleset・secret の変更。

使い方は `skills/pr-gate/SKILL.md`（`/pr-gate`）にある。ここには、決めたことと理由を書く。

## 1. 関門の中身

`hooks/guard-bash.sh` の `merge_gate` が、`gh pr merge` の前に GitHub へ問い合わせる。1 つでも満たさない・読めないときは止める。

| 関門 | 確かめること |
|---|---|
| コマンドの形 | `gh pr merge <番号> --squash`（か `--merge`）`[--delete-branch] --match-head-commit <SHA>` だけ。`--admin`・`--auto`・`-R`、ほかのコマンドとのつなぎは不可 |
| PR | 対象のリポジトリ。向き先が develop か既定のブランチ。同じリポジトリの作業ブランチから。下書きでなく、`hold` のラベルがない。先頭のコミットが指定の SHA と同じ。向き先より遅れていない |
| テスト | 向き先のブランチの `.github/merge-gate.json` に書かれた、`unit`・`integration`・`formal`・`static`・`secrets` のジョブが、その SHA で全部成功（skipped は不可）。形式検証の仕様（`.tla` など）があるのに流すジョブがなければ止める |
| AI レビュー | リポジトリの持ち主が書いた最新の結果コメントが、その SHA のもので、2 つのレビュー役（[review-bots.md](review-bots.md)）の要る観点がそろっている。未対応の指摘がなく、critical・high は直したか誤りと示した。判定は `hooks/review-gate.jq` |
| CI | その SHA の GitHub Actions の実行が 1 つ以上あり、全部成功。テストに数えるのは、**いまの向き先になったあとに流れた、この PR の実行**だけ（push で流れた実行は、向き先と関係ないので数える） |

次の PR は、関門を通ってもユーザーがマージする。関門そのものを AI だけで緩められないようにするため。

- CI・安全設定・テストと品質チェックの設定（`conftest.py`・`setup.cfg`・`pyproject.toml`・`vitest.workspace.ts` など。一覧はフックの `REVIEW_PATHS_RE`）、`merge-gate.json` の `protect` に書いた場所を変えるもの
- テストか仕様を消すもの、`package.json` の `scripts` か、テストと点検の欄（`jest`・`mocha`・`eslintConfig` など。一覧はフックの `pkg_checks`）を変えるもの。依存だけを変えた `package.json` は、関門を通れば AI がマージできる
- リリース（既定のブランチが develop のリポジトリの main 向け）

ユーザーが特定の PR を止めたいときは、`hold` のラベルを付ける。AI がラベルを外そうとすると確認が出る。

まとめ用ブランチ（`batch/〜`）向けの小さな PR は、これまでの条件（CI が全部成功）のまま。`batch/〜` から develop への PR で、まとめて関門を通す。

### 向き先を変えたとき

`pull_request` の CI は、PR の中身を向き先と合わせたもので流れる。だから、向き先を変える前の CI の成功は、いまの向き先のテストを通った印にならない（2026-12-31 の再レビューで見つけた穴）。

- ひな形の `ci.yml` は `edited` でも動くので、向き先を変えると CI が流れ直す。題名や本文を変えたときも流れる。
- フックは、PR の `base_ref_changed`・`automatic_base_change_succeeded`・`base_ref_force_pushed` の記録を読み、最後の変更より後に始まった実行だけを数える。フォークの PR の実行は、ブランチの名前が同じでも数えない。前の実行を「Re-run」しても、始まりの時刻は変わらないので数えない。
- `edited` のない、前からの CI を使うリポジトリでは、向き先を変えたらコミットを足して push する。
- 同じコミットから出した PR がほかにあると、どちらの CI か見分けられないので止める。これも、コミットを足せば通る。

## 2. 決めたことと理由

| 決めたこと | 理由 |
|---|---|
| AI レビューは手元の Claude Code で流し、結果を PR のコメントに残す | API キーの費用も、secret の登録も要らない。直した理由が PR に残る |
| レビューは 2 つの役に分ける（コードは commit の前、セキュリティは push の前） | 見る人の役割を決め、ドキュメントだけの変更・小さい変更・もう見た差分ではトークンを使わないようにする。詳しくは [review-bots.md](review-bots.md) |
| レビューは先頭のコミットの SHA に結び付ける | レビューのあとに push した変更が、見られないまま入るのを防ぐ |
| 関門の設定は、PR の中身ではなく向き先のブランチから読む | PR の中で設定を書き換えて通すのを防ぐ |
| どのジョブが何のテストかを、リポジトリごとの設定に書く | 今ある CI を作り直さずに使える。ジョブが消えたり飛ばされたりしても気付ける |
| 確かめる場所は安全フック | マージするのは手元の Claude Code なので、必ず通る。GitHub の無料プランの非公開リポジトリは ruleset が使えず、GitHub の側だけでは守れない |

### GitHub Actions で AI レビューを流す案（今は入れない）

`anthropics/claude-code-action` を使えば、GitHub の側でレビューを流せる。API キーか OAuth トークンを secret に入れる必要があり、使うたびに費用か利用枠がかかる。入れるなら、ユーザーが次を行う。

1. 手元の端末で `claude setup-token` を流し、出たトークンを控える（API キーを使うなら Claude の管理画面で作る）。
2. GitHub のリポジトリの Settings → Secrets and variables → Actions → New repository secret で、`CLAUDE_CODE_OAUTH_TOKEN`（API キーなら `ANTHROPIC_API_KEY`）として登録する。
3. レビューのワークフローを足す PR を AI に頼む。

## 3. push の判断

コマンドを単語に分け、`git push` ごとに「どのフォルダの、どのリポジトリの、どのブランチへ」を決めてから判断する（`judge_push`）。2026-12-30 に、次の 3 つの誤りを直した。

| 起きていたこと | 直し方 |
|---|---|
| 無料プランの非公開リポジトリは GitHub 側の保護がないので、push のたびに確認が出た | 対象のリポジトリなら、main / develop のほかのブランチとタグへのふつうの push は確認なし。main / develop・強制・削除は、対象でも止める |
| git でないフォルダから `git -C <パス> push` とすると、今いるフォルダで origin を探して止まった | `git -C` と `cd <パス> && …` の先のリポジトリで判断する。`cd x; …` や `cd x \|\| …` や、かっこ・パイプの中の cd のように、効いたと言い切れない形は、今いるフォルダと、途中で通ったフォルダの全部で確かめる |
| メッセージの本文に「git push」と書いただけで、push とみなして止まった | `orca orchestration` の `--body`、`git commit -m`、`gh pr`・`gh issue` の本文と題名、`grep`・`echo` の文字列は、調べる前に伏せる |

文字列を伏せるのは、中身がコマンドとして動かないと言い切れるときだけ。区切りごとのコマンドが全部、決まった一覧（`MASK_CMD_RE`）にあり、変数・`$(…)`・コメント・ヒアドキュメント・ブレースやワイルドカードがないときに限る。1 つでも外れたら、今までどおり全部を調べる。

ほかに次も止める。どれも、AI による敵対的なレビューで見つけて直したもの。

- `HEAD:heads/main` のような main / develop の別の書き方と、`push.default` の設定で main / develop へ行く push
- リモートのブランチ・タグを消す push（`--delete`・`-d`・`:名前`・`--mirror`・`--prune`）、全部のブランチの push（`--all`）
- `GIT_DIR=` などの環境変数で行き先を変える push（ほかの環境変数が付いた push は確認を出す）
- 行の継続（`\` と改行）や、`gh pr -R … merge`・`gh pr --squash=true merge` のように途中に挟んだオプションで、検査を抜ける書き方
- `git push origin tag v1:heads/main` のように、`tag` の後ろの名前に宛先を書く push と、main / develop を指す別名（symbolic-ref）の push
- push と同じコマンドの中で、ブランチや設定を変えうる git（`switch`・`checkout`・`branch`・`symbolic-ref`・`config`・`rebase`・`stash` など）。フックは、コマンドが動く前の状態で行き先を決めるため。別のコマンドに分ければ通る。一覧を見るだけの形と、`git push && git switch develop` のように push の後ろに順番につないだものは通る
- 「git push」と書かない push（`git send-pack`・`git-push`・`git subtree push`・`git for-each-repo`）、`gh repo sync`、git / gh のサブコマンドを変数やブレースで書いたもの、その場で作る git の別名（`-c alias.…`・`git config alias.…`）
- `gh api` の書き込み。`-iXPUT` のような短いオプションのまとめ書きも読み、読み取りだと言い切れないもの（変数で始まる単語や、引用符で囲んでいない変数があるもの）は止める。変数を使うなら `gh api "repos/$R/pulls"` のように書く

push と一緒に流すと確認が出るもの: 上のほかで、ブランチや設定を変えないと言い切れないコマンド（`npm test && git push` など）、変数・`$(…)`・ヒアドキュメント・コメント・ファイルへのリダイレクト。変えないと分かっている一覧は `git_keeps_branch` と `mix_segment` にある。**push だけを単独で流せば、確認は出ない。**

## 4. 許可の画面を減らす方法と、危なくなること

**この変更は、守りを緩める。** 何が緩み、何で補うかは次のとおり。

| 緩むこと | 補い |
|---|---|
| フックが「許可」を返すと、確認の画面も auto mode の判定も出ない | 決まった形の 1 つだけのコマンドで、対象のリポジトリのときに限る。変数・つなぎ・サンドボックスを外す指定があれば返さない。権限ルールの deny は、フックの許可より優先される |
| `gh pr comment`・`edit`・`ready` を、権限ルールの ask から外した | 判断をフックに移した。対象外のリポジトリ、`-R` や URL で相手を指定したもの、ラベルを外す・消すものは、確認が出る |
| 本文のファイルが、確認なしで PR に載る | `.md` か `.txt` で、リポジトリの中（git が無視するものを除く）か `/tmp` にあるときだけ。ほかは、ふつうの許可の判断に任せる |

### サンドボックスと gh の認証

プロジェクトのサンドボックスは `~/.config/gh` を隠すので、中で動く `gh` は GitHub に入れない。方法は 3 つある。

| 方法 | 評価 |
|---|---|
| 決まった `gh` のコマンドだけを `sandbox.excludedCommands` に書く（**採用**。前からの形） | 認証を読めるのは、書いたコマンドだけ。今回足したのは、読むだけの `gh pr diff` と `gh run list` |
| `gh *` を `excludedCommands` に書く | 採らない。`gh api`・`gh gist`・拡張機能まで、サンドボックスの外で動く |
| `~/.config/gh` を `denyRead` から外す | 採らない。サンドボックスの中のどのプログラム（テストや依存パッケージの処理）からも、トークンが読める |

フックはサンドボックスの外で動くので、関門の確認のために認証を広げる必要はない。

## 5. 限界

- **レビューを本当に流したかは、機械では確かめられない。** フックが見るのは、結果のコメントの形と中身だけ。AI がうその結果を書けば通る。SKILL.md で禁じているが、強制ではない。
- `REVIEW_PATHS_RE` にない品質の設定は、変えても止まらない。気になるものは、リポジトリごとに `protect` に書く。`Cargo.toml` と `.cargo/config.toml` は見張らない（`Cargo.toml` は、依存を足す変更と見分けられないため）。Rust のリポジトリでは `protect` に書く。
- `pyproject.toml` は見張る。pytest などの設定をここに書けるため。そのかわり、Python の依存を足すだけの PR も、ユーザーがマージする（2026-12-31 に決めた）。
- テストの中身を緩める変更（確かめる値を変えるなど）は、名前では見分けられない。`protect` に `tests/` などを書けば、ユーザーに回る（このリポジトリには書いてある）。
- `package.json` の依存の差し替えは見分けない。テストの道具の版や入手元を変えて（`file:` や `overrides` など）、テストを効かなくする変更は、AI レビューで気付くしかない。気になるリポジトリでは `protect` に `package.json` を書く。
- どの観点も、同じ AI が見る。同じ見落としをすることがある。
- フックが見るのは、Claude Code の Bash のコマンド。スクリプトの中に書かれた `gh` は見えない（前からの限界）。コマンドの名前そのものを隠す書き方（`git $'push'`、`G=git; $G push`、シェルの関数、先に登録してある git の alias）も、全部は見つけられない。main / develop を本当に守るのは、GitHub 側の保護（ruleset）。
- 関門は、確かめた直後に向き先を変えられると気付けない。`--match-head-commit` が守るのは、先頭のコミットだけ。
- `batch/` 向けのマージは、向き先を変える前の CI でも止めない（`batch/` から develop への PR で、全部の関門を通す）。
- 本物の守りを GitHub の側にも置きたいときは、公開のリポジトリの ruleset で `ci-ok` を必須のチェックにする（CI だけ。AI レビューは対象外）。
- 関門の問い合わせは 1 回のマージで 10 回ほど。フックの制限時間（30 秒）を超えると、マージは止まる。

## 6. 既存のリポジトリに配る

`.github/merge-gate.json` がないリポジトリでは、push と PR の作成は確認なしで動き、マージは止まる。急いで全部に配らず、AI にマージさせたいリポジトリから入れる。手順は `skills/pr-gate/SKILL.md` の「CI を入れる」。新しいプロジェクトには、`/new-project` のひな形から初めから入る。
