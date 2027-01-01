## 7. テスト方針

CI の段階（[8 章](basic_08_ci.md)）ごとに、何を確かめるかを書く。流すコマンドは `.github/merge-gate.json` に書く。

| 段階 | 確かめること | 道具 |
|---|---|---|
| unit（単体） | （未定） | |
| integration（結合・E2E） | （未定） | |
| formal（形式検証） | （未定。仕様がなければ、そのまま成功する） | TLA+（TLC） |
| static（静的な点検） | JSON・シェルスクリプトの書き間違い、Q&A の一覧が最新か。（言語ごとの lint・型の検査・ビルドを足す） | `.github/ci/static.sh` |
| secrets（秘密の検査） | 全部のコミットに秘密情報がないか | gitleaks |
