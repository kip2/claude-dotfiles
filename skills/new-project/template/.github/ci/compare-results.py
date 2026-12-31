#!/usr/bin/env python3
"""向き先の版と PR の、テストの結果を比べる。減っていなければ 0、減ったか確かめられなければ 1 で終わる。

results.sh compare から使う。読むのは、results.sh measure が残したフォルダ（status・root・tests.xml・lcov.info）。
  テストの名前: 向き先で通ったテストが、PR で消えた・飛ばされたら、減ったとみなす。
    消えた名前と増えた名前が同じ数で、新しく飛ばしたテストがなければ、名前を変えただけとみなし、網羅率だけで判断する。網羅率を取らないリポジトリでは、減ったとみなす
  変えていないファイルの網羅率: 向き先で通っていて PR で通らない行か、測られなくなった行が、全部のファイルの合計で slack_lines を超えたら、減ったとみなす
  変えたファイルの網羅率: 割合が 1 ポイントを超えて下がるか、PR でも残っている行のうち、向き先で通っていて PR で通らない行が、
    向き先で測った行の 1% を超えたら、減ったとみなす（割合だけだと、通る行を足したときに、減った分が薄まって隠れる）
"""

import argparse
import collections
import json
import os
import re
import sys
import xml.etree.ElementTree as ET


class Unmeasured(Exception):
    """確かめられない。ユーザーに回す"""


def read_config(path):
    try:
        with open(path, encoding="utf-8") as f:
            conf = json.load(f)["results"]
        coverage, slack = conf.get("coverage", True), conf.get("slack_lines", 0)
        ok = bool(conf["run"]) and type(coverage) is bool and type(slack) is int and slack >= 0
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        ok = False
    if not ok:
        raise Unmeasured("設定（merge-gate.json の results）に、測る手順がないか、形が正しくない")
    return coverage, slack


def read_text(folder, name):
    try:
        with open(os.path.join(folder, name), encoding="utf-8", errors="surrogateescape", newline="") as f:
            return f.read()
    except OSError:
        return ""


def read_tests(folder, side):
    """通ったテストと、そのほかのテストの名前を、数といっしょに出す"""
    passed, skipped, failed = collections.Counter(), collections.Counter(), 0
    try:
        for case in ET.parse(os.path.join(folder, "tests.xml")).iter("testcase"):
            if not case.get("name"):
                raise ValueError("name")
            name = (case.get("classname") or "", case.get("name"))
            kinds = {child.tag for child in case}
            if kinds & {"failure", "error"}:
                failed += 1
            # GoogleTest は、動かさなかったテストを、skipped を付けずに status と result で書く
            elif "skipped" in kinds or case.get("status") in ("notrun", "disabled") or case.get("result") in ("suppressed", "skipped"):
                skipped[name] += 1
            else:
                passed[name] += 1
    except (OSError, ET.ParseError, ValueError, LookupError):
        raise Unmeasured(f"{side}のテストの結果（tests.xml）がないか、読めない") from None
    if failed:
        raise Unmeasured(f"{side}で、失敗したテストが {failed} 件ある")
    return passed, skipped


def read_coverage(folder, side, files_path):
    """ファイルごとに、行の番号と、通ったかどうかを出す。files_path は、その版のファイルの一覧"""
    known = set(read_names(files_path))
    root = read_text(folder, "root").strip()
    files, lines = {}, None
    try:
        with open(os.path.join(folder, "lcov.info"), encoding="utf-8", errors="surrogateescape") as f:
            for row in f:
                row = row.rstrip("\r\n")
                if row.startswith("SF:"):
                    path = row[3:]
                    if root and path.startswith(root + "/"):
                        path = path[len(root) + 1 :]
                    lines = files.setdefault(os.path.normpath(path), {})
                elif row.startswith("DA:"):
                    number, hits = row[3:].split(",")[:2]
                    lines[int(number)] = lines.get(int(number), False) or int(hits) > 0
                elif row == "end_of_record":
                    lines = None
    except (OSError, ValueError, TypeError, AttributeError):
        raise Unmeasured(f"{side}の網羅率（lcov.info）がないか、読めない") from None
    if not any(files.values()):
        raise Unmeasured(f"{side}の網羅率（lcov.info）が空")
    # モノレポのパッケージからのパスなどは、変えたファイルと突き合わず、同じ名前の別のファイルとも混ざる
    unknown = sorted(set(files) - known)
    if unknown:
        raise Unmeasured(f"{side}の網羅率に、リポジトリの先頭からのパスでないか、git にないファイルがある（`{plain(unknown[0])}`）")
    return files


def read_names(path):
    """git の -z の出力を、名前ごとに分ける"""
    try:
        with open(path, "rb") as f:
            parts = f.read().decode("utf-8", "surrogateescape").split("\0")
    except OSError:
        raise Unmeasured("変えたファイルか、全部のファイルの一覧が読めない") from None
    if parts.pop() != "":
        raise Unmeasured("変えたファイルか、全部のファイルの一覧が途中で切れている")
    return parts


def read_changed(path):
    """git diff --name-status --no-renames -z の出力から、変えたファイルと消したファイルを出す"""
    parts = read_names(path)
    if len(parts) % 2:
        raise Unmeasured("変えたファイルの一覧が途中で切れている")
    status = dict(zip(parts[1::2], parts[0::2]))
    return list(status), {name for name, kind in status.items() if kind == "D"}


def read_hunks(path, changed):
    """git diff -U0 の出力から、ファイルごとに、書き換えた所（前の行の番号・数、後の行の数）を出す"""
    hunks = []
    for row in read_text(*os.path.split(path)).split("\n"):
        if row.startswith("diff --git "):  # 中身の行は + か - で始まるので、取り違えない
            hunks.append([])
        elif match := re.match(r"@@ -(\d+)(?:,(\d+))? \+\d+(?:,(\d+))? @@", row):
            hunks[-1].append((int(match[1]), int(match[2] or 1), int(match[3] or 1)))
    # 名前は引用符が付くことがあるので読まず、順番で突き合わせる
    if len(hunks) != len(changed):
        raise Unmeasured("変えたファイルの差分が読めない")
    return dict(zip(changed, hunks))


def new_number(number, hunks):
    """前の版の行の番号を、後の版の番号にする。書き換えた・消した行なら None"""
    shift = 0
    for start, old, new in hunks:
        if old == 0:  # start 行目の後ろに足した
            start += 1
        if number < start:
            break
        if number < start + old:
            return None
        shift += new - old
    return number + shift


def compare_tests(base, head, coverage):
    """減った理由と、名前を変えただけとみなしたもの（消えた名前・増えた名前）を出す"""
    base_passed, base_skipped = base
    head_passed, head_skipped = head
    if not base_passed:
        raise Unmeasured("向き先で通ったテストが 0 件")
    lost = base_passed - head_passed
    newly_skipped = head_skipped - base_skipped
    skipped = lost & newly_skipped
    gone = lost - skipped
    # 向き先で飛ばしていたテストを動かしただけのものは、増えた名前に数えない
    added = head_passed - base_passed - base_skipped
    # 新しく飛ばしたテストがあれば、名前を変えて飛ばしたのかもしれないので、名前を変えただけとはみなさない
    if gone and not newly_skipped and coverage and gone.total() == added.total():
        return [], (gone, added)
    return [("飛ばされたテスト", skipped), ("消えたテスト", gone)], None


def compare_coverage(base, head, changed, deleted, hunks, slack):
    """変えていないファイルで減った行と、変えたファイルで下がった割合を出す"""
    fewer, lower, hit_loss, line_loss = [], [], 0, 0
    for path, lines in sorted(base.items()):
        if path in deleted:
            continue
        after = head.get(path, {})
        hit, total, new_hit, new_total = sum(lines.values()), len(lines), sum(after.values()), len(after)
        text = f"{path}: {hit}/{total} 行 → {new_hit}/{new_total} 行"
        if path not in changed:
            # 中身が同じなので、行の番号がそろう。数だけだと、代わりに別の行を通したとき、通らなくなった行が隠れる
            hits = sum(1 for number, was_hit in lines.items() if was_hit and not after.get(number))
            gone = len(lines.keys() - after.keys())
            hit_loss += hits
            line_loss += gone
            if hits or gone:
                fewer.append(f"{text}（通らなくなった {hits} 行、測られなくなった {gone} 行）")
        else:
            kept = [new_number(number, hunks[path]) for number, was_hit in lines.items() if was_hit]
            hits = sum(1 for number in kept if number is not None and not after.get(number))
            # 割合の差が 1 ポイントを超えるか（小数の誤差を避けるため、整数のまま比べる）。測れる行がなくなったら、0 とみなす
            down = 100 * (hit * max(new_total, 1) - new_hit * total) > total * max(new_total, 1)
            if down or 100 * hits > total:
                lower.append(f"{text}（残っている行のうち、通らなくなった {hits} 行）")
    if max(hit_loss, line_loss) <= slack:
        fewer = []
    return [("変えていないファイルの網羅率", fewer), ("変えたファイルの網羅率", lower)]


def plain(text):
    """名前は PR が決められるので、CI のログの命令や、まとめの囲みの終わりに見えない形にする"""
    text = "".join(c if c.isprintable() else "?" for c in text)
    return text.replace("`", "'").replace("##[", "## [")


def show(title, items):
    if isinstance(items, collections.Counter):
        items = [f"{where} > {name}" if where else name for where, name in sorted(items.elements())]
    print(f"\n{title}（{len(items)} 件）\n\n```")
    for item in items:  # 省くと、名前の変更に混ぜて差し替えたテストが見えなくなる
        print("- " + plain(item))
    print("```")


def main():
    parser = argparse.ArgumentParser()
    for name in ("--config", "--base", "--head", "--changed", "--diff", "--base-files", "--head-files"):
        parser.add_argument(name, required=True)
    args = parser.parse_args()
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")

    print("## テストの結果の比べ\n")
    try:
        coverage, slack = read_config(args.config)
        sides = [(args.base, "向き先"), (args.head, "PR ")]
        for folder, side in sides:
            if read_text(folder, "status").strip() != "ok":
                raise Unmeasured(f"{side}のテストが失敗したか、測れていない")
        base, head = [read_tests(*side) for side in sides]
        reasons, renamed = compare_tests(base, head, coverage)
        if coverage:
            changed, deleted = read_changed(args.changed)
            files = (args.base_files, args.head_files)
            reasons += compare_coverage(*[read_coverage(*side, names) for side, names in zip(sides, files)], changed, deleted, read_hunks(args.diff, changed), slack)
    except Unmeasured as error:
        print(f"確かめられない: {error}。ユーザーが見る PR。")
        return 1

    print(f"通ったテスト: 向き先 {base[0].total()} 件、PR {head[0].total()} 件。")
    reasons = [(title, items) for title, items in reasons if items]
    if reasons:
        print("テストか網羅率が減った。ユーザーが見る PR。")
        for title, items in reasons:
            show(title, items)
    else:
        print("減っていない。")
    if renamed:
        show("名前を変えたとみなしたテスト（前の名前）", renamed[0])
        show("名前を変えたとみなしたテスト（後の名前）", renamed[1])
    return 1 if reasons else 0


if __name__ == "__main__":
    sys.exit(main())
