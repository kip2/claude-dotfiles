# claude-dotfiles

Claude Code の個人設定（`~/.claude`）のうち、残しておきたいものをまとめたリポジトリ。

## 入っているもの

| ファイル | 内容 |
|---|---|
| `CLAUDE.md` | すべてのプロジェクトで読み込まれる全体の指示（作業の進め方）。Orca に依存することは書かない |
| `orca.md` | Orca で作業するときのルール。Orca から起動されたセッションのときだけ、SessionStart フック（`hooks/orca-context.sh`）が中身を文脈に足す（`@` では取り込まない）。下の「Orca のときだけ orca.md を効かせる仕組み」を参照 |
| `output-styles/` | 会話の口調（出力スタイル）。`noja.md`（のじゃ口調の老兵）、`yukari.md`（結月ゆかり風）、`hibiki.md`（艦これの響風）、`ump45.md`（ドルフロの UMP45 風）、`ninja.md`（忍殺語風）。使う口調は `settings.json` の `outputStyle` で決める |
| `settings.json` | 権限ルール・サンドボックス・フックなどの設定 |
| `keybindings.json` | キーボードショートカット |
| `hooks/` | 危険なコマンドを止める安全フック（`guard-bash.sh` ほか）と、Orca のときだけ `orca.md` を足すフック（`orca-context.sh`） |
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

## Orca のときだけ orca.md を効かせる仕組み

二段構えにしている。

1. **本命: SessionStart フック**（`hooks/orca-context.sh`、`settings.json` の `hooks.SessionStart` に登録）
   - 環境変数 `ORCA_AGENT_SESSION_ID` が空でない、または `CLAUDE_CODE_ENTRYPOINT` が `orca` のときだけ、
     `[orca-context]` で始まる 1 行のあとに `~/.claude/orca.md` の中身を標準出力に出す。SessionStart フックの標準出力は、そのまま Claude の文脈に入る。
   - Orca 以外のとき・`orca.md` が無いときは何も出さない。
   - `matcher` を付けていないので、起動（startup）・再開（resume）・`/clear`・圧縮（compact）・fork のすべてで動き、文脈に足し直す。
2. **予備: `CLAUDE.md` の 1 行**
   - 「Orca から起動されたのに `[orca-context]` の部分が会話の頭に無いときだけ `~/.claude/orca.md` を読む」。
     フックが消えたり動かなかったりしたときの備え。モデルが従うかしだいなので、こちらは確実ではない。

`@orca.md` で取り込まないのは、`@` の取り込みは条件を付けられず、どの環境でも中身が文脈に入るため。

### 確かめ方

手元でスクリプトだけを試す:

```bash
# Orca のとき: [orca-context] の行と orca.md の中身が出る
ORCA_AGENT_SESSION_ID=test bash hooks/orca-context.sh </dev/null | head -3
# Orca 以外のとき: 何も出ない（終了コード 0）
env -u ORCA_AGENT_SESSION_ID -u CLAUDE_CODE_ENTRYPOINT bash hooks/orca-context.sh </dev/null; echo "exit=$?"
```

実際のセッションで試す:

- Orca から起動したチャットで「会話の頭に `[orca-context]` で始まる部分があるか」を聞く → あれば効いている。
- Orca 以外の端末で `claude` を起動して同じことを聞く → 無ければよい。`claude --debug` でフックの実行も確かめられる。

### 注意

- フックの出力は 1 万文字が上限。超えると先頭 2,000 文字だけが文脈に入る。`orca.md` は 1 万文字未満に保つ（`wc -m orca.md` で確かめる）。
- `settings.json` の hooks には Orca が自動で書く項目があり、Orca が書き直すときに、ほかのフック（`orca-context.sh` の登録）を残すかは確かめきれていない。
  - 確かめたこと: `orca agent hooks off --help` の説明は「Orca-managed agent status hooks を止めて local hook entries を消す」で、範囲が読み取れない。
    `orca agent hooks status` は `appliedBy: runtime`（Orca が起動時に書く）。Orca 以外のフック（`guard-bash.sh`）は、これまでの Orca の書き込みでも消えていない。
  - Orca の入れ直し・更新・`orca agent hooks off` / `on` のあとは、`settings.json` に `orca-context.sh` の登録が残っているかを確かめる（`grep orca-context ~/.claude/settings.json`）。消えていても、`CLAUDE.md` の予備の 1 行が効く。

### 出典

- CLAUDE.md の `@` 取り込み（起動時に展開・条件は付けられない）: https://code.claude.com/docs/en/memory#import-additional-files
- 「CLAUDE.md で読めと書くだけでは、Claude が開くと決めたときしか読まない」: https://code.claude.com/docs/en/memory#agents-md
- SessionStart の matcher・標準出力・`additionalContext`: https://code.claude.com/docs/en/hooks#sessionstart
- フックは親の環境変数を受け継ぐ・出力は 1 万文字まで: https://code.claude.com/docs/en/hooks#hook-input-and-output
