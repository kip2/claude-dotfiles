# 開発に参加する人へ

| 項目 | 内容 |
|---|---|
| 最終更新 | {{DATE}} |

{{PROJECT_NAME}} を開発するための入口。使う人向けの説明は [README.md](../README.md) と [03_usage.md](03_usage.md) にある。

## 開発に必要なツール

Claude Code で開発するための共通のツール:

| ソフト | 用途 | 確認コマンド |
|---|---|---|
| Claude Code | 開発支援 | `claude --version` |
| bubblewrap | サンドボックス | `bwrap --version` |
| socat | サンドボックスのネットワーク中継 | `socat -V` |
| jq | 安全フックの JSON 解析 | `jq --version` |
| gh | GitHub の操作 | `gh --version` |

アプリの開発に必要なもの: （実装したら書く）

<!-- 書き方の例:
- Node.js 22 以上
- pnpm 9 以上
-->

## セットアップとビルド

1. `env.example` を `.env` にコピーし、値を設定する（`.env` はコミットしない）。
2. （実装したら書く）

<!-- 書き方の例:
開発に必要なものを入れる:

```bash
pnpm install
```

ビルドと起動:

```bash
pnpm build
pnpm start
```
-->

## テスト

（実装したら書く）

<!-- テストの種類ごとに、流し方のコマンドを書く。CI があれば、いつ何が流れるかも書く。
書き方の例:
| 種類 | コマンド | 内容 |
|---|---|---|
| 単体テスト | `pnpm test` | 関数ごとの動き |
| E2E テスト | `pnpm test:e2e` | 画面の操作の流れ |

CI: PR を作ると、GitHub Actions で単体テストと E2E テストが流れる。
-->

## ドキュメント一覧

| ドキュメント | 内容 |
|---|---|
| [../README.md](../README.md) | 使う人向けの概要（機能・動作環境・インストール・使い方の要点・ライセンス） |
| [01_requirements.md](01_requirements.md) | 要件定義（何を作るか・なぜ作るか） |
| [02_design/basic_design.md](02_design/basic_design.md) | 基本設計（全体構成・技術選定） |
| [02_design/detailed_design.md](02_design/detailed_design.md) | 詳細設計（モジュール・データ・処理の流れ） |
| [03_usage.md](03_usage.md) | 使う人向けの詳しい使い方（起動・操作・設定・トラブル） |
| [04_qa_log.md](04_qa_log.md) | Q&A ログの一覧（`scripts/gen-qa-index.sh` で作る。手で編集しない） |
| [qa/](qa/) | Q&A ログの本体（相談内容と決定事項。1 件 1 ファイル） |
| [05_safety.md](05_safety.md) | 安全ルールとサンドボックス |
| [development.md](development.md) | 開発に参加する人へ（このファイル） |
| [../CHANGELOG.md](../CHANGELOG.md) | 変更履歴（リリースした版） |
| [../changes/](../changes/) | 未リリースの変更履歴（PR ごとに 1 ファイル。リリースのときに `scripts/collect-changes.sh` で CHANGELOG へまとめる） |
| [../CLAUDE.md](../CLAUDE.md) | Claude Code 向けの作業ルール |

## ブランチ運用

`main` と `develop` には直接変更せず、`develop` から作業ブランチ（`feature/〜`、`fix/〜`、`docs/〜`）を切って、`develop` への PR で取り込む。

```bash
git switch develop
git pull
git switch -c feature/<内容>   # 作業ブランチを切る
# … 作業・コミット …
git push -u origin feature/<内容>
gh pr create --base develop --fill
```

- PR のマージは GitHub の画面で人が行う。
- `main` / `develop` に直接 push・commit しようとすると、git のフック（`.githooks/`）が止める。

並行する作業が 2 つ以上あるときは、まとめ用ブランチ `batch/<名前>` を develop から切り、各作業の PR を batch へ向ける。CI が通り、レビューで直すべき指摘がない PR は Claude が batch へマージしてよい。最後に `batch/<名前>` → `develop` の PR を 1 つ作り、それを人がマージする（詳しくは [../CLAUDE.md](../CLAUDE.md) の「まとめ用ブランチ」）。

```bash
git switch -c batch/<名前> origin/develop
git push -u origin batch/<名前>
git switch -c feature/<内容> batch/<名前>   # 各作業
gh pr create --base batch/<名前> --fill
```

## 記録の書き方（Q&A ログ・変更履歴）

並行する PR が同じファイルに書き足してぶつからないように、記録は 1 件 1 ファイルにする。

| 記録 | 書く場所 | まとめ方 |
|---|---|---|
| Q&A ログ | `docs/qa/Q-XXX.md`（1 件 1 ファイル） | `bash scripts/gen-qa-index.sh` で一覧 `docs/04_qa_log.md` を作り直してコミットする。CI（`.github/workflows/docs.yml`）が `--check` で一覧が最新かを確かめる |
| 変更履歴 | `changes/<ブランチ名>.md`（PR ごとに 1 ファイル） | リリースのときに `bash scripts/collect-changes.sh <版>` で `CHANGELOG.md` へまとめる（かけらは消える）。`--preview` で未リリースの変更を見られる |

## Claude Code の起動方法（安全モード）

安全モードで起動する（推奨）:

```bash
./scripts/claude-safe.sh
```

`claude` をそのまま起動しても、`.claude/settings.json` の安全設定（サンドボックス・権限ルール）は効く。
`claude-safe.sh` はそれに加えて、起動前のチェックと、より厳しいネットワーク制限をかける。違いは [05_safety.md](05_safety.md) を参照。

## よくあるトラブル（開発環境）

| 症状 | 原因 | 対処 |
|---|---|---|
| 「安全フックによりブロック」と表示される | 危険と判定されるコマンドを実行しようとした | [05_safety.md](05_safety.md) の一覧を確認する。本当に必要なら自分のターミナルで実行する |
| フォルダを消してほしいのに Claude が消さない | フォルダの削除はユーザーが行うルール | Claude が示す候補と中身を確認し、自分のターミナルで消す |
| 起動時にサンドボックスのエラーで終了する | `bwrap` / `socat` がない | `sudo pacman -S bubblewrap socat`（自分で実行） |
| 新しいドメインへの通信で確認が出る（安全モードでは失敗する） | 許可リストにないドメイン | 必要なら safety-rules スキルで許可ドメインに追加する |
| `pre-push: develop への直接の push は禁止です` | ブランチ運用の保護 | 作業ブランチから PR を出す |
