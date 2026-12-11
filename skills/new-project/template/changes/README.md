# 変更履歴のかけら

PR ごとに、このフォルダへ 1 ファイルで変更内容を書く。`CHANGELOG.md` は直接編集しない（並行する PR が同じ場所に書いてぶつかるのを避けるため）。

- ファイル名: 作業ブランチの名前の `/` を `-` にしたもの（例: `feature/login` → `changes/feature-login.md`）。同じ PR で足すことがあれば、同じファイルに書き足す。
- 見出しは CHANGELOG の区分（`### 追加` / `### 変更` / `### 修正` / `### 削除` / `### セキュリティ`）。使う区分だけ書く。
- 項目は `- YYYY-MM-DD: …` の形。

```markdown
### 追加

- 2026-01-01: ログイン画面を追加した。

### 修正

- 2026-01-01: 保存のときに日付がずれる不具合を直した。
```

リリースのとき:

```bash
bash scripts/collect-changes.sh --preview          # 未リリースの変更をまとめて見る
bash scripts/collect-changes.sh 1.0.0 --dry-run    # CHANGELOG.md に足す内容を見る（何も変えない）
bash scripts/collect-changes.sh 1.0.0              # CHANGELOG.md に [1.0.0] を足し、このフォルダのかけらを消す
```
