# 言語ごとの CI とマージの関門の設定

雛形の CI は、どの言語でも同じ部品（`.github/ci/`・`ci-ok`・`results-*`）と、言語ごとに変える設定に分かれている。最初のコードと一緒に、使う言語の欄を `.github/merge-gate.json` と `.github/workflows/ci.yml` に写す。コードがないうちに写すと、流すものがなくて CI が落ちる。

## 変える場所

| 場所 | 変えること |
|---|---|
| `merge-gate.json` の `stages.unit` | `none` を消し、`"jobs": ["unit"]` と `run` を書く |
| `merge-gate.json` の `stages.integration` | 結合テストか E2E があれば、`none` を消し、`"jobs": ["integration"]` と `run` を書く。なければ `none` に理由を書く |
| `merge-gate.json` の `stages.static` | `run` の `bash .github/ci/static.sh` の後ろに、`&&` で足す |
| `merge-gate.json` の `results` | `none` を消し、`"jobs": ["results-kept"]`・`run`・`coverage` を書く。**書き忘れると、テストが減っても気付けない** |
| `merge-gate.json` の `protect` | 下の「守る場所」を足す。依存の一覧と lock ファイルは、よく使うものが初めから入っている。パスの先頭で比べるので、下のフォルダに置くものは、そのパスで足す。**`run` から呼ぶスクリプトは、`package.json` の `scripts` などを通して間接に呼ぶものも、必ず足す**（中身を空にすれば、テストを流さずに成功させられるため） |
| `ci.yml` の `stage`・`results-base`・`results-head` | 「用意」の Action を、3 つのジョブの checkout の後ろに同じ版で足す（`results-base` は「向き先の版にする」の後ろ）。`results-*` ではキャッシュを使わない |

ジョブの名前は、`ci.yml` の `name` と同じにする。ジョブを足したら、`ci-ok` の `needs` にも足す。

書いたら手元で確かめる。

```bash
bash .github/ci/run.sh all
bash .github/ci/results.sh measure <リポジトリの外の新しいフォルダ>   # 中の status が ok なら測れている
```

## TypeScript / JavaScript（pnpm・Vitest）

| 欄 | 値 |
|---|---|
| unit の run | `pnpm install --frozen-lockfile && pnpm vitest run` |
| static に足す | `pnpm install --frozen-lockfile && pnpm lint && pnpm typecheck && pnpm build`（`package.json` にある `scripts` だけ） |
| 守る場所 | 共通の一覧（`vite.config.*`・`tsconfig*.json`・`eslint.config.*`・`biome.json` など）にないもの。`stryker.config.json` など |

```json
"results": {
  "jobs": ["results-kept"],
  "run": "pnpm install --frozen-lockfile && cov=\"$(mktemp -d)\" && pnpm vitest run --reporter=junit --outputFile=\"$OUT/tests.xml\" --coverage --coverage.reporter=lcov --coverage.reportsDirectory=\"$cov\" && cp \"$cov/lcov.info\" \"$OUT/lcov.info\"",
  "coverage": true
}
```

- 網羅率には `@vitest/coverage-v8` が要る。網羅率の書き出し先に `$OUT` を直接渡さない（Vitest は、始めに中身を全部消す）。
- 用意（pnpm の版は `package.json` の `packageManager` に書く）。最初のコードの PR では、向き先にまだ `package.json` がない。`results-base` が落ちないように、`results-base` の pnpm の行にだけ `if: hashFiles('package.json') != ''` を足す:

```yaml
      - uses: pnpm/action-setup@ea17c68df8912ef543352723c149a84f56e3d413 # v6.1.0
      - uses: actions/setup-node@949feb2413d6458794dcd2491c4babbbce0c15c1 # v7.1.0
        with:
          node-version: "24"
          package-manager-cache: false
```

## Python（uv・pytest）

| 欄 | 値 |
|---|---|
| unit の run | `uv sync --locked && uv run pytest` |
| static に足す | `uv sync --locked && uv run ruff check . && uv run ruff format --check .`（型の検査があれば足す） |
| 守る場所 | 共通の一覧（`pyproject.toml`・`conftest.py`・`ruff.toml` など）にないもの |

```json
"results": {
  "jobs": ["results-kept"],
  "run": "uv sync --locked && uv run pytest --junitxml=\"$OUT/tests.xml\" --cov=src --cov-report=lcov:\"$OUT/lcov.info\"",
  "coverage": true
}
```

- 網羅率には `pytest-cov` が要る。`--cov` には、ソースのフォルダを書く。
- 用意:

```yaml
      - uses: astral-sh/setup-uv@36300bab3f61b84e19f32b6bd26b7897f3c7e951 # v10.4.2
        with:
          enable-cache: false
```

## Rust（cargo）

| 欄 | 値 |
|---|---|
| unit の run | `cargo test --workspace --locked` |
| static に足す | `cargo fmt --all --check && cargo clippy --workspace --all-targets --locked -- -D warnings` |
| 守る場所 | `Cargo.toml`・`.cargo/`・`clippy.toml`・`deny.toml` などは初めから入っている。ワークスペースなら、crate のフォルダの分（`crates/<名前>/Cargo.toml`・`crates/<名前>/build.rs` など）を足す |

```json
"results": { "none": "cargo test は結果を JUnit で出せない。テストを減らす PR は、レビューと CLAUDE.md 2 章の決まりで見る" }
```

- 比べたいときは、`cargo-nextest`（JUnit）と `cargo-llvm-cov`（LCOV）を足す。道具の追加と、2 回の組み立てが要る。
- 用意: GitHub の ubuntu の機械に、安定版の Rust が初めから入っている。版をそろえるなら `rust-toolchain.toml` を置く（`protect` に入っている）。

## ほかの言語

`unit`・`static` には、その言語のテストと点検のコマンドを書く。`results` は、JUnit の XML と LCOV を出せる道具があれば書き、なければ `{"none": "理由"}` にする。書き方は `.github/ci/results.sh` の先頭にある。
