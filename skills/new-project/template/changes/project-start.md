### 追加

- {{DATE}}: プロジェクトの雛形を作成（claude-project-template の new-project スキル）。
  - ドキュメント: README（使う人向け）・要件定義・基本設計・詳細設計・使い方・開発の手引き（`docs/development.md`）・Q&A ログ（`docs/qa/`、一覧は `docs/04_qa_log.md`）・安全ルール・変更履歴（`changes/`）
  - ライセンス（`LICENSE`）: {{LICENSE_NAME}}
  - Claude Code の作業ルール（`CLAUDE.md`）
  - git のブランチ運用（main / develop の保護、まとめ用ブランチ `batch/〜`、`.githooks/`）
  - Q&A の一覧を作るスクリプト（`scripts/gen-qa-index.sh`）と、変更履歴をまとめるスクリプト（`scripts/collect-changes.sh`）
  - CI（`.github/workflows/`）: テスト・静的な点検・秘密の検査・Q&A の一覧の点検を流し、`ci-ok` にまとめる。テストの結果を向き先の版と比べる
  - マージの関門（`.github/merge-gate.json`）: 条件を満たす develop 向けの PR は Claude がマージし、CI・安全設定・依存などを変える PR はユーザーがマージする

### セキュリティ

- {{DATE}}: プロジェクト用の安全設定を追加。
  - サンドボックス（書き込みはプロジェクト内のみ、通信は許可したドメインのみ）
  - 権限ルール（パッケージ操作の禁止、通信・依存追加・commit の事前確認）
  - GitHub のブランチ保護（`.github/rulesets/`。main / develop は PR 必須・`ci-ok` の成功が必須）
  - git のフック（main / develop への直接の push・commit を拒否）
