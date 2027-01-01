---
name: new-project
description: 新しいプロジェクトを、ドキュメント一式（使う人向けの README・要件定義・設計書・使い方・開発の手引き・Q&A ログ・変更履歴・安全ルール）、Claude Code の安全設定（サンドボックス・権限ルール）、git のブランチ運用（main / develop の保護、作業ブランチから PR）、ライセンスの選択（既定は MIT）付きで始める。「新しいプロジェクトを始めたい」「プロジェクトの雛形を作って」と頼まれたとき、または /new-project で起動された時に使う。
---

# 新しいプロジェクトを始める

雛形は `~/.claude/skills/new-project/template/`（プロジェクトのファイル一式）、`~/.claude/skills/new-project/template-claude/`（`.claude/` に入れる安全設定）、`~/.claude/skills/new-project/template-licenses/`（LICENSE の型：`MIT`・`Apache-2.0`・`GPL-3.0-only`）にある。言語ごとの CI の設定は `~/.claude/skills/new-project/ci-languages.md`。

雛形には、人の手を要るものだけに絞って Claude がマージまで進める仕組み（CI・マージの関門・まとめ用ブランチ）が入っている。上げたあとの進め方は 6 章。

## 0. 前提の確認

1. 今いるディレクトリが **空** であることを確認する（`ls -A`）。何かファイルがあれば、上書きせずに中止して、ユーザーに伝える。
2. git の名前とメールアドレスが設定されているか確認する（`git config user.name`、`git config user.email`）。
   - 未設定なら中止し、次をユーザーに伝える。Claude は設定しない。
     - GitHub の Settings → Emails で「Keep my email addresses private」をオンにし、表示される公開用のアドレス（`番号+ユーザー名@users.noreply.github.com`）を確認する。
     - 自分のターミナルで `git config --global user.name "名前"` と `git config --global user.email "公開用のアドレス"` を実行する。
     - Public リポジトリでは、コミットに記録されたメールアドレスを誰でも見られるため。
3. `command -v gitleaks` で gitleaks が入っているか確認する。入っていなければ、自分のターミナルで `sudo pacman -S gitleaks` を実行するよう伝える（git の pre-push フックが、秘密情報の検査に使う。ないと push が止まる）。

## 1. 質問する

AskUserQuestion などで、まとめて聞く。

- プロジェクト名（ディレクトリ名と同じでよいか）
- 何を作るかの一言説明（あとで要件定義で詳しくする。未定でもよい）
- 使う言語とテストの道具（未定でもよい。最初のコードを書くときに、6 章の 3 で CI に入れる）
- 通信を許可するドメインで、標準（npm・PyPI・GitHub）以外に必要なもの（例：LINE なら `api.line.me`、`api-data.line.me`）
- GitHub に上げるか。上げるなら Public か Private か
  - Public：GitHub のブランチ保護も使える。ただし、コード・ドキュメント・Q&A ログがすべて公開される
  - Private：無料プランでは GitHub のブランチ保護とシークレットスキャンの push 保護が使えない。守りはローカルだけになり、Claude の push と PR 作成のたびに確認が出る
- ライセンス。選択肢は次のとおりで、**既定は MIT**
  - MIT（既定）：短く、ほぼ何にでも使ってよい。著作権の表示だけ残してもらう
  - Apache-2.0：MIT に近いが、特許の扱いを明記している
  - MIT OR Apache-2.0：使う人がどちらかを選べる（Rust でよく使う）
  - GPL-3.0-only：改変して配るときは、同じ GPL-3.0 でソースを公開してもらう（「以降の版」は含めない）
  - 付けない：あとで決める（決まるまで、ほかの人は使ってよいか判断できない）

## 2. ファイルを作る

1. 雛形をコピーし、実行権限を付ける。`.githooks` は除く（Claude は作れない。3 章でユーザーが作る）。

   ```bash
   tar -C ~/.claude/skills/new-project/template --exclude=./.githooks -cf - . | tar -xf -
   chmod +x scripts/claude-safe.sh
   ```

2. ライセンスのファイルを作る（1 章で選んだもの）。**どれも `template-licenses/` の型からコピーする。** Claude が本文を書いたり、ネットから取ってきたりはしない。

   | 選んだもの | 作るファイル |
   |---|---|
   | MIT | `cp ~/.claude/skills/new-project/template-licenses/MIT LICENSE` |
   | Apache-2.0 | `cp ~/.claude/skills/new-project/template-licenses/Apache-2.0 LICENSE` |
   | GPL-3.0-only | `cp ~/.claude/skills/new-project/template-licenses/GPL-3.0-only LICENSE` |
   | MIT OR Apache-2.0 | `cp ~/.claude/skills/new-project/template-licenses/MIT LICENSE-MIT` と `cp ~/.claude/skills/new-project/template-licenses/Apache-2.0 LICENSE-APACHE` |
   | 付けない | 作らない |

   - **MIT OR Apache-2.0**：README の「ライセンス」の節の本文を、Edit ツールで「MIT OR Apache-2.0 のデュアルライセンスで公開している。本文は [LICENSE-MIT](LICENSE-MIT) と [LICENSE-APACHE](LICENSE-APACHE) を参照。」に直す。
   - **付けない**：README の「ライセンス」の節の本文を、Edit ツールで「ライセンスは未定。」に直す（`{{LICENSE_NAME}}` と LICENSE へのリンクを消す）。`changes/project-start.md` の「ライセンス（`LICENSE`）」の行も Edit ツールで消す。
   - Rust・Node のプロジェクトなら、あとで `Cargo.toml` の `license` / `package.json` の `"license"` を作るときに、選んだもの（SPDX の書き方：`MIT`、`Apache-2.0`、`MIT OR Apache-2.0`、`GPL-3.0-only`）に合わせる。

3. 雛形の中の目印を置き換える。対象は次のとおり。

   | 目印 | 置き換える値 | 置き換え方 |
   |---|---|---|
   | `{{PROJECT_NAME}}` | プロジェクト名 | sed |
   | `{{SUMMARY}}` | 一言説明。未定なら「（未定）」 | sed |
   | `{{DATE}}` | 今日の日付 `YYYY-MM-DD` | sed |
   | `{{YEAR}}` | 今年（`date +%Y`） | sed |
   | `{{LICENSE_NAME}}` | 選んだライセンスの SPDX の表記（`MIT`・`Apache-2.0`・`MIT OR Apache-2.0`・`GPL-3.0-only`）。README では「`MIT` ライセンスで公開している。」のように続く | sed |
   | `{{AUTHOR}}` | `git config user.name` の値。**メールアドレスは使わない** | **Edit ツール**（下を参照） |

   ```bash
   grep -rl '{{' --exclude-dir=.git . | xargs sed -i -e "s/{{PROJECT_NAME}}/<名前>/g" -e "s/{{SUMMARY}}/<説明>/g" -e "s/{{DATE}}/$(date +%F)/g" -e "s/{{YEAR}}/$(date +%Y)/g" -e "s/{{LICENSE_NAME}}/<ライセンスの SPDX の表記>/g"
   ```

   - 名前や説明に `/`・`&`・`\`・`"`・`$`・`` ` `` が入るときは、sed に入れず Edit ツールで直す。
   - `{{AUTHOR}}` は MIT の型（`LICENSE` または `LICENSE-MIT`）にだけある。名前は自由な文字列で記号が入りうるので、sed に入れず、Edit ツールで `{{AUTHOR}}` を `git config user.name` の値に直す。
   - 置き換えたあと、`grep -rn '{{[A-Z]' --exclude-dir=.git .` で目印が残っていないことを確かめる。残っていたら Edit ツールで直す。
   - 「（実装したら書く）」の節（`README.md`・`docs/03_usage.md`・`docs/development.md`）は、そのまま残す。実装が進んだら、雛形の CLAUDE.md の「1. 進め方」の 4・6 に従って埋める。
   - `README.md`（要点）と `docs/03_usage.md`（詳しい使い方）は使う人向け、`docs/development.md` は開発に参加する人向け（開発に必要なツール・ビルド・テスト・ドキュメント一覧・ブランチ運用・起動方法）。

4. 安全設定をコピーする。

   ```bash
   cp -r ~/.claude/skills/new-project/template-claude .claude
   ```

   - **これ以降はサンドボックスが有効になる**。`.claude/settings.json` と `.claude/strict-settings.json` はサンドボックスの中から書き換えられないので、以後の編集は Edit ツールで行う（確認が出る）。

5. 追加のドメインがあれば、Edit ツールで `.claude/settings.json` と `.claude/strict-settings.json` の **両方** の `sandbox.network.allowedDomains` に足す。

6. `docs/05_safety.md` のルール一覧を作る。

   ```bash
   bash ~/.claude/skills/safety-rules/scripts/sync-safety-doc.sh
   ```

## 3. git を始める

1. Claude がリポジトリを作る。

   ```bash
   git init -b main
   ```

2. **ユーザーが自分のターミナルで** git のフックを入れる。次のコマンドを渡して、実行してもらう。

   ```bash
   cd <プロジェクトのディレクトリ>
   cp -r ~/.claude/skills/new-project/template/.githooks .
   chmod +x .githooks/pre-push .githooks/pre-commit
   git config core.hooksPath .githooks
   ```

   - Claude が行えない理由：ユーザー全体の設定で `.githooks/` の編集を禁止している（Claude が git のフックを外せないようにするため）。また、サンドボックスが `.git/config` への書き込みを保護している。

3. `bash ~/.claude/skills/safety-rules/scripts/show-rules.sh` で「git のフック: 有効」になっていることを確認してから、Claude が続ける。

   ```bash
   git add -A
   git commit -m "chore: プロジェクトの雛形を作成"
   git switch -c develop
   git switch -c docs/requirements
   ```

   - 最初のコミットだけは main に直接行う（コミットが 1 つもないリポジトリでは、安全フックも git のフックも許可する）。
   - `git add -A` が「can only add regular files」で失敗したら、サンドボックスの目印のファイル（`.bashrc` などの空の特殊ファイル）が原因。`.gitignore` の「サンドボックスの目印」の欄に、そのファイル名を足す。

## 4. GitHub に上げる（上げる場合だけ）

この PC の gh は、Claude 用の権限を絞ったトークン（All repositories、Contents・Pull requests の読み書き、Metadata の読み取りだけ）でログインしている前提。リポジトリの作成や設定の変更はこのトークンではできないので、**ユーザーがセットアップスクリプトを自分のターミナルで実行する**。スクリプトはキーリングに保存した管理用のトークンを使う。Claude はこのスクリプトを実行せず、管理用のトークンにも触らない（安全フックが止める）。

1. `gh auth status` でログインしているか確認する。未ログインなら、README の「Claude 用のトークン」の手順で入れるよう伝えて待つ。
2. **上げる前に**、上げるファイルの一覧（`git ls-files`）を示し、個人情報（メールアドレス、ホームディレクトリのパス、秘密情報）が入っていないか点検した結果を伝える。ユーザーの OK をもらう。
3. ユーザーに、自分のターミナルで次を実行してもらう（Private なら `--private` を付ける）。

   ```
   cd <プロジェクトのディレクトリ>
   bash ~/.claude/skills/new-project/scripts/github-setup.sh            # Public
   bash ~/.claude/skills/new-project/scripts/github-setup.sh --private  # Private
   ```

   スクリプトが行うこと（ユーザーの操作は、上げる内容の確認の Enter と、CI のファイルの push が断られたときの代わりの push）：
   - 全履歴の秘密情報の検査（gitleaks）と、上げる内容の確認（CI と関門の設定が雛形のままかも比べて見せる）
   - リポジトリの作成と origin の追加（管理用のトークンで）
   - main / develop の最初の push（Claude 用のトークンで。雛形には CI のファイルがあるので、そのトークンに Workflows の権限がなければ断られる。**頼む前に、そのときは一時的なトークンで push してもらうことを伝える**）
   - ブランチ保護（ruleset。削除と強制 push の禁止・PR 必須・CI の `ci-ok` の成功が必須）、シークレットスキャンの push 保護、Actions の権限、既定のブランチ（develop）、自動マージのオフ、マージしたら元のブランチを自動で消す設定。Private（無料プラン）では、ruleset と push 保護は飛ばして続ける
   - 最後に、Claude の push 前の確認と同じものを実行して結果を表示する
   - 管理用のトークンがキーリングにないときは、作り方と保存のコマンドを表示して止まる。README の「管理用のトークン」の手順で 1 回だけ作ってもらい、もう一度実行してもらう。
   - push で止まったときは、Claude 用のトークンの Repository access が「All repositories」になっているかを確かめてもらう（README の「Claude 用のトークン」）。Workflows の権限がないと断られたときは、その push だけ、ユーザーが Claude 用とは別の一時的なトークンで行う。push のコマンドはスクリプトの画面に出る（上げるコミットの CI が雛形のままかも、その前にスクリプトが比べて見せる）。**Claude 用のトークンに Workflows の書き込みを足すよう勧めない**（CI のファイルを自由に書き換えられると、マージの関門を越えられるため）。
4. ユーザーが「終わった」と言ったら、`bash ~/.claude/skills/safety-rules/scripts/show-rules.sh` の「GitHub」欄で、push 先の保護を確かめる。Public なら「有効」、Private なら「なし」になっていればよい。サンドボックスの中で「確認できない」と出たら、ユーザーに自分のターミナルで同じコマンドを実行してもらう。スクリプトが「うまくいかなかったもの」を表示していたら、その内容を聞いて対処する。
5. 作業ブランチは Claude が push してよい（`git push -u origin docs/requirements`。確認が出る）。push の前に、安全フックが GitHub 側の保護を確かめる。足りなければ止まるので、表示された内容をユーザーに伝える。Private で保護がない場合は、毎回確認が出る。

## 5. 仕上げ

1. `docs/qa/Q-001.md` に、質問の答え（プロジェクト名、説明、ドメイン、公開範囲、ライセンス）を書き足す。件名（1 行目）を変えたときは `bash scripts/gen-qa-index.sh` で一覧（`docs/04_qa_log.md`）を作り直す。
2. 変更履歴は `changes/project-start.md` の記述のままでよい（`CHANGELOG.md` は直接編集しない。リリースのときに `scripts/collect-changes.sh` でまとめる）。ドメインを足した場合は、`changes/project-start.md` の「セキュリティ」に追記する。
   - `bash scripts/gen-qa-index.sh --check` で、一覧が最新かを確かめる（CI と同じ点検）。
3. 作業ブランチでコミットする。
4. ユーザーに報告する。
   - 作ったもの
   - ブランチの状態（main / develop / 作業ブランチ）
   - 次にやること（要件定義の相談から始める。GitHub に上げたなら、6 章の流れで最初の PR を出す）
   - Claude Code を再起動するか `/hooks` を開くと、プロジェクトの設定が確実に読み込まれること

## 6. 最初の PR から自動で回す（GitHub に上げた場合）

雛形のまま上げれば、マージの関門・`ci-ok`・まとめ用ブランチの決まりは、最初の PR から効く。

1. **下地を確かめる**
   - `~/.claude/hooks/automation-repos.txt` に、そのリポジトリ（か `<持ち主>/*`）がある。なければ、develop 向けのマージは全部ユーザーが行う。足すかはユーザーが決める。
   - 既定のブランチが develop（`gh repo view --json defaultBranchRef`）。main のままだと、main 向けの PR も関門を通れば安全フックが止めない。違っていたら、ユーザーに直してもらう。
2. **最初の PR（要件定義・設計書・Q&A）**: `docs/requirements` から develop へ PR を出し、pr-gate スキルの手順で進める。`unit`・`integration`・`results` は `none` のままで通る。
   - CI が終わったら `gh pr checks <番号> --required` を流し、`ci-ok` が出ることを確かめる（GitHub の側で必須になっている印）。出なければ、Public ではユーザーに ruleset を確かめてもらう。Private の無料プランでは出ない（守りは安全フックだけ）。
   - 設計書と Q&A の記録だけの PR は、関門を通れば Claude がマージしてよい。
3. **最初のコードの PR**: 小さなコードとテストを 1 つずつ書き、同じ PR で、`~/.claude/skills/new-project/ci-languages.md` の使う言語の欄を `.github/merge-gate.json` と `.github/workflows/ci.yml` に写す。
   - コードがあるのに `unit` が `none` のままだと、CI が落ちる（書き忘れに気付くため）。`results` の書き忘れは道具が気付かないので、必ず一緒に書く。
   - `docs/02_design/basic_07_testing.md` と `docs/development.md` の「テスト」も埋める。
   - **この PR は `.github/` と依存を変えるので、ユーザーがマージする。** 本文の最初にそう書く。push が Workflows の権限で断られたら、push もユーザーに頼む（頼み方は pr-gate スキルの最後。先に CI の差分を読んでもらう）。
4. **そのあと**: 決まりはプロジェクトの `CLAUDE.md` 2 章にある。

   | PR | マージする人 |
   |---|---|
   | 機能・修正・設計書・Q&A（develop 向け） | 関門を全部通れば Claude |
   | `.github/`・`.claude/`・`.githooks/`・`CLAUDE.md`・依存・テストや点検の設定を変えるもの、テストが減ったもの | ユーザー |
   | main 向け（リリース） | ユーザー |
   | `batch/〜` 向けの小さな PR | CI が全部成功し、`results-kept` が成功し（飛ばされたときの扱いは `CLAUDE.md`）、`hold` のラベルがなく、レビューで直すべき指摘がなければ Claude（フックが止めない条件もある。全部は `CLAUDE.md` 2 章の「まとめ用ブランチ」） |

既にあるリポジトリをこの仕組みに乗せるときは、pr-gate スキルの「CI を入れる」に従う。

## 注意

- 雛形のファイルを削除したいと言われても、フォルダは Claude が消さない（安全フックが止める）。消す候補を示して、ユーザーに消してもらう。
- 安全設定を緩めたいと言われたら、safety-rules スキルの手順に従う。
