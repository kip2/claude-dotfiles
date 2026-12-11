# CLAUDE.md — {{PROJECT_NAME}} の作業ルール

Claude Code はこのファイルを毎セッション読み込む。以下は **必ず守るルール** である。

## 1. 進め方（ドキュメント駆動）

1. 相談・要望を受けたら、まず内容を Q&A の記録に残す（質問・回答・決定事項）。
   - 1 件 1 ファイルで `docs/qa/Q-XXX.md` を作る（番号は `docs/qa/` の一番大きい番号の次。書き方は [docs/04_qa_log.md](docs/04_qa_log.md) の冒頭）。
   - 一覧の [docs/04_qa_log.md](docs/04_qa_log.md) は手で編集しない。`bash scripts/gen-qa-index.sh` で作り直し、記録と一緒にコミットする（CI が一覧が最新かを確かめる）。
   - 並行する PR と番号がぶつかったら、あとから入れる方が番号を付け直す。一覧がぶつかったら、手で直さずスクリプトで作り直す。
2. 実装の前に、関係するドキュメントを更新する。
   - 何を作るか・なぜ → [docs/01_requirements.md](docs/01_requirements.md)
   - どう作るか（全体） → [docs/02_design/basic_design.md](docs/02_design/basic_design.md)
   - どう作るか（詳細） → [docs/02_design/detailed_design.md](docs/02_design/detailed_design.md)
3. 実装する。
4. 使い方・機能が変わったら [README.md](README.md) と [docs/03_usage.md](docs/03_usage.md) を、開発の手順（開発に必要なツール・セットアップ・ビルド・テスト・CI）が変わったら [docs/development.md](docs/development.md) を更新する。
   - README（要点）と docs/03_usage.md（詳しい使い方）は使う人向け、docs/development.md は開発に参加する人向け。開発の手順を README や 03_usage.md に書かない。
5. 作業の最後に、変更内容を `changes/<ブランチ名の / を - にしたもの>.md` に書く（例: `feature/login` → `changes/feature-login.md`。書き方は [changes/README.md](changes/README.md)）。
   - [CHANGELOG.md](CHANGELOG.md) は直接編集しない。リリースのときに `bash scripts/collect-changes.sh <版>` でまとめる（まとめたかけらは消える）。
6. ドキュメントとコードが食い違ったまま作業を終えない。
   - 作業の終わりに、`grep -n '（実装したら書く）' README.md docs/03_usage.md docs/development.md` で、埋めていない節が残っていないかを見る。実装したのに残っていたら書く。要らない節（「あれば」の節など）は消す。
   - 埋めた節も、今の実装と合っているかを見る。

- 要件が曖昧なときは推測で進めず、質問する。質問と回答は Q&A ログに残す。
- ドキュメントは日本語で書く。日付は `YYYY-MM-DD` 形式。

## 2. git のブランチ運用

- `main`（リリース用）と `develop`（開発の本線）には **直接 push・commit しない**。
- 作業は必ず `develop` から個別のブランチを切って行う。名前は `feature/内容`、`fix/内容`、`docs/内容`。
- 作業ブランチは push してよい。終わったら `develop` に向けた PR を作る（`gh pr create --base develop`）。
- **develop・main への PR のマージはユーザーが行う。** Claude はマージしない（例外は下の「まとめ用ブランチ」の batch/〜 向けの PR だけ）。
- `develop` から `main` へも PR で取り込む。
- これらは安全フックと git のフック（`.githooks/`）でも強制されている。

### まとめ用ブランチ（batch/〜）

並行する作業が 2 つ以上あるときは、小さな PR を develop へ 1 つずつ出さず、まとめ用ブランチに集めて、develop への PR を 1 つにする（ユーザーがマージする PR を減らすため）。

1. **切る**: 並行する作業を始める前に、`develop` の最新から `batch/<名前>` を切って push する（`git switch -c batch/<名前> origin/develop`、`git push -u origin batch/<名前>`）。batch/〜 にはこの最初の push のほかは、直接 commit・push しない。
2. **小さな PR**: 各作業は `batch/<名前>` から作業ブランチ（`feature/〜` など）を切り、`batch/<名前>` に向けた PR を作る（`gh pr create --base batch/<名前>`）。
3. **Claude が batch へマージしてよい条件**（すべて満たすときだけ）:
   - PR の向き先（base）が `batch/` で始まる。元は同じリポジトリの作業ブランチ（`feature/`・`fix/`・`docs/`）で、下書きでない。
   - CI がすべて成功している（`gh pr checks <番号>` で確かめる。CI の結果が 1 つもないときはマージしない）。
   - レビューで「直すべき」指摘が 0（指摘があれば直して push し直し、CI とレビューをやり直す）。
   - マージは `gh pr merge <番号> --squash --delete-branch --match-head-commit <確かめたときの先頭のコミットの SHA>` の形で行う（`--admin`・`--auto` は使わない）。安全フックが向き先と CI を GitHub に問い合わせ、満たさなければ止める。
   - ほかの PR が先に batch へ入ってぶつかったら、作業ブランチに `batch/<名前>` を取り込み直して直す。Q&A の一覧がぶつかったら `bash scripts/gen-qa-index.sh` で作り直す。
4. **develop へ**: 全部入ったら、`batch/<名前>` → `develop` の PR を 1 つ作り、本文に入れた PR の一覧を書く。**このマージはユーザーが行う。**
5. **後片付け**: develop に入ったら、`batch/<名前>` のローカルのブランチとワークツリーを片付ける（リモートのブランチは、GitHub の「マージしたら元のブランチを消す」設定で消える。残っていればユーザーに消してもらう）。

- 作業が 1 つだけのときは、今までどおり develop へ直接 PR を出してよい。
- develop・main 向けの PR は、条件を満たしていても Claude はマージしない（安全フックが止める）。
- push と PR 作成の前に、安全フックが GitHub 側のブランチ保護を確かめる。止められたら、表示された内容（足りない設定、または確認できない理由）をそのままユーザーに伝え、指示を待つ。

## 3. 安全ルール（危険な操作をしない）

詳細は [docs/05_safety.md](docs/05_safety.md)。要点：

- **作業範囲はこのプロジェクトディレクトリ内のみ。** 外のファイルを変更しない。
- **禁止**: 権限昇格（`sudo` など）、システムパッケージの操作、git の破壊的な操作（強制 push、`reset --hard`、`clean`、`branch -D`、変更の一括破棄）、取得したスクリプトの即実行、ディスク操作、電源操作。
- **削除**:
  - ファイルは 1 つずつ `rm <ファイル名>` で消す（毎回確認が出る）。ワイルドカードは使わない。
  - **フォルダは Claude が消さない。** 消す候補ごとに、ファイル数・サイズ・git で管理しているか・コミットしていない変更があるかを示し、削除のコマンドをユーザーに渡す。
  - ゴミ箱に入れるコマンド（`gio trash` など）も使わない。
- **秘密情報**: `.env` や鍵ファイルは読まない・表示しない・コミットしない。設定例は `env.example` に書く。
- **事前確認が必要**: ファイル削除、依存パッケージの追加、外部サービスへの送信やデプロイ、git の push。
- 安全設定（`.claude/`、`.githooks/`、`~/.claude/`）を緩める変更は、ユーザーの明示的な指示がある場合のみ行う（safety-rules スキルの手順に従う）。
- サンドボックスを無効化してコマンドを実行しない。
