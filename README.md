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
| `hooks/` | 危険なコマンドを止める安全フック（`guard-bash.sh` ほか）、Orca のときだけ `orca.md` を足すフック（`orca-context.sh`）、ステータスライン（`statusline.sh`）、区切りの合図（`break-reminder.sh`） |
| `skills/new-project/` | 新しいプロジェクトをドキュメント・安全設定付きで始めるスキル |
| `skills/safety-rules/` | 安全ルールを一覧・追加・点検するスキル |
| `skills/next/` | `/next`: Obsidian の Vault から「今やる 1 つ」を選び、2 分でできる最初の一歩を出す |
| `skills/bunkai/` | `/bunkai`: 1 つのタスクを小さな手順に分け、Vault のタスクのノートに `- [ ]` で書く |
| `skills/oku/` | `/oku`: 思いつきを Vault のホーム.md の「メモ」に 1 行置いて、すぐ作業に戻る |
| `tests/` | `statusline.sh` と `break-reminder.sh` のテスト（`bash tests/test-adhd-hooks.sh`） |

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
  例外として、remote が 1 つもない（`git remote` が空の）リポジトリでは、これらを許す（GitHub に上げない学習用のリポジトリのため）。
  push と remote の追加は、このときも止める。`--git-dir` や `bash -c` など、対象のリポジトリを確かめられない形は例外にしない。
  `rebase` は権限ルールの確認（ask）を外しているので、この判定が守りになる。
- AI に渡さないデータは、git に入れない一覧（`~/.claude/private/`）で決める。書き方の見本は `private-example/` にある。
  - `paths.txt`: データの場所と、ファイルの名前のパターン。
  - `tools.txt`: そのデータを開く道具とページ。実行する・ブラウザで開くのを止める。
  - `guards.txt`: 保護ファイル（道具の側で AI からの実行を断るファイル）。書き換えと、それがない古い版の取り出しを止める。
  - 安全フックは、一覧をその場で読む。Bash のほか、Read・Edit・Write・Grep・Glob などと MCP のツールも見る。
  - 権限ルールの deny とサンドボックスの `denyRead` は、`skills/safety-rules/scripts/private-settings.sh` が一覧から作る。
    できた `~/.claude/private/settings.json` を、表示されるコマンドで管理用の設定の置き場所（`/etc/claude-code/managed-settings.d/`）に
    ユーザーが写すと、すべてのプロジェクトで効く。一覧を変えたら作り直し、`--check` で最新か確かめる。
  - `denyRead` が効くのは、サンドボックスを有効にしたプロジェクトだけ。スクリプトが自分で開くファイルは、フックからは見えない。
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

## ADHD の取りかかりを助ける工夫

ADHD があってもタスクをこなしやすくするための工夫（2026-12-21 に入れた）。
考え方は「頭に置いておかず、外に出して、その場に置く」。医療の助言ではなく、道具と使い方の話だけ。

| | 中身 | 置き場所 |
|---|---|---|
| A | 返答の最後に「次の一歩」を 1 つだけ書き、かかりそうな時間を添える。選択肢は 2〜3 個までで、おすすめを 1 つ示す | `CLAUDE.md` |
| B | `/next`: Vault のホーム.md と `02_Tasks/` から今やる 1 つを選び、2 分でできる最初の一歩を出す（読むだけ） | `skills/next/` |
| C | `/bunkai`: 1 つのタスクを 3〜7 個の手順に分け、タスクの行の下に字下げした `- [ ]` で書く | `skills/bunkai/` |
| D | `/oku`: 思いつきをホーム.md の一番下の「メモ」に 1 行置いて、すぐ元の作業に戻る | `skills/oku/` |
| E | ステータスラインに、今のゴールと、セッションを始めてからの経過時間を出す（例: `🎯 README を直す · ⏱ 1時間05分`） | `hooks/statusline.sh`、`settings.json` の `statusLine` |
| F | 続けて 50 分ほど作業したら、返答の終わりに「⏸ 区切りどき」と一言出す。作業は止めない | `hooks/break-reminder.sh`、`settings.json` の `hooks.Stop` |

外した案: 決まった時間で止めるタイマー（過集中を切られて嫌がる声が多い）、連続記録・点数（途切れたときに責める気持ちを生みやすい）。

### Vault の場所

B〜D は Obsidian の Vault を読み書きする。Vault の場所は環境変数 `OBSIDIAN_VAULT`、無ければ `~/Documents/main_vault`。
タスクの書き方は Vault の `90_Rules/タスク管理のルール.md` に従う。

### ステータスライン（E）

- ゴール: そのセッションの TaskCreate のタスク（`~/.claude/tasks/<セッション ID>/`）のうち、終わっていないものの `metadata.goal`。無ければ進行中のタスクの件名（`▶` 付き）。
- 経過時間: Claude Code がステータスラインに渡す `cost.total_duration_ms`。
- 取れない値は出さない。読み取りと表示だけで、ファイルは書かない。
- もともとの `statusLine` は Orca が書いたもの（表示は出さず、使用量を Orca に送るだけ）。`statusline.sh` は、Orca から起動されたときに同じ入力を Orca のスクリプト（`~/.orca/agent-hooks/claude-statusline.sh`、Windows では `.cmd`）にも渡すので、その役目は残る。
- **注意**: Orca は起動時に `settings.json` を書き直すことがある（`appliedBy: runtime`）。Orca が `statusLine` を自分のものに戻すかは確かめきれていない。Orca の更新や `orca agent hooks off` / `on` のあとは `grep statusline.sh ~/.claude/settings.json` で残っているかを確かめる。

### 区切りの合図（F）

- Stop フック（Claude が返答を終えたとき）で、会話の記録（transcript）の時刻だけを読んで判定する。状態のファイルは書かない。
- 記録の行と行の間が 15 分以上あいたら、休んだとみなして数え直す。50 分・100 分…の区切りごとに 1 回だけ出る。
- 出すのは `systemMessage`（画面に一行出るだけ）。Claude への指示にはならず、作業も止めない。
- 間隔は環境変数で変えられる: `CLAUDE_BREAK_MINUTES`（既定 50）、`CLAUDE_BREAK_GAP_MINUTES`（既定 15）。`settings.local.json` の `env` に書けば、その PC だけ変わる。

### 確かめ方

```bash
bash tests/test-adhd-hooks.sh                       # E と F のテスト（一時ディレクトリだけを使う）
bash skills/next/scripts/list-tasks.sh              # B が読むタスクの一覧
```
