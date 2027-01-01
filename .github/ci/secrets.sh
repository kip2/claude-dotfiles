#!/usr/bin/env bash
# 秘密情報（トークン・鍵など）が、これまでの全部のコミットに入っていないかを gitleaks で調べる。
# gitleaks がなければ、版を固定し、SHA-256 を確かめて取得する（Linux の x64 だけ）。
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
VERSION=8.30.1
SHA256=551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb

bin="$(command -v gitleaks || true)"
if [ -z "$bin" ]; then
  dir="$(mktemp -d)"
  curl -fsSL --retry 3 -o "$dir/gitleaks.tar.gz" \
    "https://github.com/gitleaks/gitleaks/releases/download/v$VERSION/gitleaks_${VERSION}_linux_x64.tar.gz"
  echo "$SHA256  $dir/gitleaks.tar.gz" | sha256sum --check --quiet
  tar -xzf "$dir/gitleaks.tar.gz" -C "$dir" gitleaks
  bin="$dir/gitleaks"
fi
# --ignore-gitleaks-allow: コードの中の「見逃してよい」の印を無視する（誤検知は .gitleaksignore に書く。ユーザーがマージする）
# -m: マージコミットの中だけで足されたものも調べる。--text など: .gitattributes で差分を出さない指定にしたファイルや、NUL の入ったファイルも調べる
"$bin" git --redact --no-banner --ignore-gitleaks-allow --log-opts="--full-history --all -m --root --no-color --text --no-ext-diff --no-textconv" .
