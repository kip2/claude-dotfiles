# claude-dotfiles

Claude Code の個人設定（`~/.claude`）のうち、残しておきたいものをまとめたリポジトリ。

## 入っているもの

| ファイル | 内容 |
|---|---|
| `CLAUDE.md` | すべてのプロジェクトで読み込まれる全体の指示（作業の進め方・Orca での運用ルール） |
| `output-styles/` | 会話の口調（出力スタイル）。`noja.md`（のじゃ口調の老兵）、`yukari.md`（結月ゆかり風）、`hibiki.md`（艦これの響風）、`ump45.md`（ドルフロの UMP45 風）、`ninja.md`（忍殺語風）。使う口調は `settings.json` の `outputStyle` で決める |
| `settings.json` | 権限ルール・サンドボックス・フックなどの設定 |
| `keybindings.json` | キーボードショートカット |
| `hooks/` | 危険なコマンドを止める安全フック（`guard-bash.sh` ほか） |
| `skills/new-project/` | 新しいプロジェクトをドキュメント・安全設定付きで始めるスキル |
| `skills/safety-rules/` | 安全ルールを一覧・追加・点検するスキル |

## 入れていないもの

ログイン情報（`.credentials.json`）、会話の履歴（`history.jsonl`・`projects/`・`sessions/`）、
マシン固有の設定（`settings.local.json`）、アプリが入れたスキルは入れない。

## 使い方

```bash
git clone https://github.com/kip2/claude-dotfiles.git ~/claude-dotfiles
~/claude-dotfiles/install.sh
```

`install.sh` は `~/.claude` の各ファイルを、このリポジトリへのシンボリックリンクに置き換える。
元のファイルは `~/.claude/backups/dotfiles-<日時>/` に移す。

## 注意

- `settings.json` の hooks には、Orca が自動で書き足すコマンドが含まれる。Orca を入れ直すと書き換わることがある。
- `hooks/guard-bash.sh` は、main / develop での commit・merge・cherry-pick・revert・am・rebase を止める。
  ブランチは、セッションの作業フォルダ（`cwd`）に加えて、コマンドの中の `git -C <パス>` と `cd <パス>` の先でも確かめる。
  先のパスが存在しない・git のリポジトリでない・`~` や `$X` を含んで展開できないときも止める。
  `rebase` は権限ルールの確認（ask）を外しているので、この判定が守りになる。
- `hooks/automation-repos.txt` は自分のリポジトリ名を前提にしている。使い回すときは書き換えること。

## 口調の切り替え

- 全部の PC で使う口調は、`settings.json` の `"outputStyle"` に書く（今は `noja`）
- Claude Code の中では `/config` の Output style で選び直せる
- 一部だけ変えたいときは、リポジトリに入らないファイルで上書きする
  - そのプロジェクトだけ: プロジェクトの `.claude/settings.local.json` に `"outputStyle": "<名前>"`
  - その 1 回の起動だけ: `claude --settings '{"outputStyle":"<名前>"}'`
- 口調を足すときは `output-styles/<名前>.md` を置く。先頭に `name`・`description`・`keep-coding-instructions: true` を書く
