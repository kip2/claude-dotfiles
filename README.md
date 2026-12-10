# claude-dotfiles

Claude Code の個人設定（`~/.claude`）のうち、残しておきたいものをまとめたリポジトリ。

## 入っているもの

| ファイル | 内容 |
|---|---|
| `CLAUDE.md` | すべてのプロジェクトで読み込まれる全体の指示（作業の進め方）。Orca に依存することは書かない |
| `orca.md` | Orca で作業するときのルール。`CLAUDE.md` の指示で、Orca から起動されたセッションのときだけ読む（`@` では取り込まない） |
| `SOUL.md` | 会話の口調だけを決めるキャラクター設定（のじゃ口調の老兵）。`CLAUDE.md` から読み込む |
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
