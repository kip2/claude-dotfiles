#!/usr/bin/env bash
# 形式検証の仕様を探して流す。仕様がなければ成功で終わる。あるのに流せないときは失敗する。
# 使い方: bash .github/ci/formal.sh [--list-only]
#   --list-only: 流さずに、仕様があるかだけを見る（あれば 1、なければ 0 で終わる）
#
# 自動で流せるのは TLA+（X.tla と、同じフォルダの同じ名前の X.cfg）。ほかの道具（Alloy・Dafny・Quint・Promela・SMV など）と、
# 名前の違う .cfg は、流し方が決まらないので失敗にする。.github/merge-gate.json の formal の run に、流すコマンドを書くこと。
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
# 版を固定し、SHA-256 を確かめて取得する
TLA_VERSION=1.7.4
TLA_SHA256=936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88

die() { echo "$*" >&2; exit 1; }
list() { # list <正規表現> ： git で管理しているファイルから、仕様を探す
  git ls-files -z | tr '\0' '\n' | grep -Ev '(^|/)(node_modules|vendor)/' | grep -E "$1" || true
}
tla="$(list '\.tla$')"
other="$(list '\.(als|dfy|qnt|pml|smv|prism|fizz)$')"

if [ -z "$tla$other" ]; then echo "形式検証の仕様はない"; exit 0; fi
printf '%s\n' "$tla" "$other" | sed '/^$/d; s/^/仕様: /'
[ "${1:-}" != --list-only ] || exit 1
[ -z "$other" ] || die "TLA+ のほかの仕様がある。.github/merge-gate.json の formal の run に、流すコマンドを書くこと"

# 流すのは、同じ名前の .cfg がある .tla。.cfg のない .tla は、ほかから読み込まれる部品とみなす
models=()
while IFS= read -r t; do
  if [ -f "${t%.tla}.cfg" ]; then models+=("$t"); fi
  for c in "$(dirname "$t")"/*.cfg; do
    [ ! -f "$c" ] || [ -f "${c%.cfg}.tla" ] \
      || die "$c に対応する、同じ名前の .tla がない。formal の run に、流すコマンドを書くこと"
  done
done <<<"$tla"
[ "${#models[@]}" -gt 0 ] || die ".tla があるのに、流すための .cfg が 1 つもない"

command -v java >/dev/null 2>&1 || die "java が見つからない"
cache="${XDG_CACHE_HOME:-$HOME/.cache}/merge-gate"
mkdir -p "$cache"
jar="${TLA2TOOLS_JAR:-$cache/tla2tools-$TLA_VERSION.jar}"
if [ ! -f "$jar" ]; then
  # 途中で切れたファイルが残らないように、別の名前で取得してから移す
  part="$(mktemp -p "$cache")"
  curl -fsSL --retry 3 -o "$part" "https://github.com/tlaplus/tlaplus/releases/download/v$TLA_VERSION/tla2tools.jar"
  mv "$part" "$jar"
fi
echo "$TLA_SHA256  $jar" | sha256sum --check --quiet || die "$jar の SHA-256 が合わない"

for t in "${models[@]}"; do
  echo "-- TLC: $t"
  meta="$(mktemp -d)"
  (
    cd "$(dirname "$t")"
    name="$(basename "${t%.tla}")"
    java -XX:+UseParallelGC -cp "$jar" tlc2.TLC -workers auto -metadir "$meta" -config "$name.cfg" "$name.tla"
  )
done
echo "形式検証: ${#models[@]} 件すべて成功"
