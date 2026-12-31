#!/usr/bin/env python3
"""用 PinyinXCheck 对评测集跑分。

用法：
  Tools/.venv/bin/python Tools/eval_lexicon.py [--lexicon data/lexicon.bin]
      [--cases Tools/eval_cases.tsv] [--cat 分类关键词] [--failures 30] [--verbose]

输出：
  - 词典加载信息（首行）
  - 按分类汇总：通过数、top1 命中率、top5 命中率
  - 失败明细（默认最多打印 30 条，--verbose 打印全部，--failures N 自定义条数）
  - 总通过数、top1 / top5 命中率

评测集格式（TSV，4 列）：
  pinyin<TAB>期望(可用 | 分隔多个可接受答案)<TAB>判定方式(top1|top5|any)<TAB>分类
"""
import argparse
import os
import re
import subprocess
import sys
import unicodedata
from collections import OrderedDict
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CASES = ROOT / "Tools" / "eval_cases.tsv"
CHECK_BIN = ROOT / ".build" / "release" / "PinyinXCheck"
CAND_RE = re.compile(r"^\s+(\d+)\.\s(.+?)\s+\[([^\]]+)\]")
HEAD_RE = re.compile(r"^\[([a-z]+)\] ")


def disp_width(s: str) -> int:
    return sum(2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1 for ch in s)


def pad(s: str, width: int) -> str:
    return s + " " * max(0, width - disp_width(s))


def load_cases(path: Path):
    cases = []
    for line in path.read_text(encoding="utf-8-sig").splitlines():
        line = line.lstrip("\ufeff").strip("\n")
        if not line or line.lstrip().startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) < 3:
            continue
        raw, expected = parts[0], parts[1].split("|")
        mode = parts[2]
        cat = parts[3] if len(parts) >= 4 and parts[3] else "未分类"
        cases.append((raw, expected, mode, cat))
    return cases


def parse_output(text: str):
    """把 PinyinXCheck --all 的输出按输入顺序拆成候选列表。"""
    results = []
    cur = None
    for line in text.splitlines():
        if HEAD_RE.match(line):
            cur = []
            results.append(cur)
            continue
        m = CAND_RE.match(line)
        if m and cur is not None:
            cur.append(m.group(2).strip())
    return results


def run_check(lexicon: Path, inputs, chunk: int = 100):
    env = dict(os.environ, PINYINX_LEXICON=str(lexicon))
    header = None
    all_results = []
    for start in range(0, len(inputs), chunk):
        part = inputs[start:start + chunk]
        proc = subprocess.run(
            [str(CHECK_BIN), "--all", *part],
            cwd=ROOT, env=env, capture_output=True, text=True,
        )
        if proc.returncode != 0:
            raise SystemExit(f"PinyinXCheck 退出码 {proc.returncode}: {proc.stderr.strip()}")
        lines = proc.stdout.splitlines()
        if header is None:
            header = lines[0] if lines else ""
        results = parse_output(proc.stdout)
        if len(results) != len(part):
            raise SystemExit(
                f"解析候选失败：输入 {len(part)} 个，得到 {len(results)} 组"
                f"（首个不一致输入：{part[len(results)] if len(results) < len(part) else '?'}）"
            )
        all_results.extend(results)
    return header or "", all_results


def main():
    ap = argparse.ArgumentParser(description="PinyinX 评测集跑分")
    ap.add_argument("--lexicon", default=str(ROOT / "data" / "lexicon.bin"))
    ap.add_argument("--cases", default=str(CASES))
    ap.add_argument("--cat", default=None, help="只评测分类名包含该关键词的用例")
    ap.add_argument("--failures", type=int, default=30, help="最多打印多少条失败明细")
    ap.add_argument("--verbose", action="store_true", help="打印全部用例（含通过）")
    ap.add_argument("--chunk", type=int, default=100, help="每次调用 PinyinXCheck 的输入条数")
    args = ap.parse_args()

    cases = load_cases(Path(args.cases))
    if args.cat:
        cases = [c for c in cases if args.cat in c[3]]
    if not cases:
        raise SystemExit("没有可评测的用例")

    header, results = run_check(Path(args.lexicon), [c[0] for c in cases], args.chunk)
    print(header)

    cat_stats = OrderedDict()
    overall = {"ok": 0, "n": 0, "top1": 0, "top5": 0, "topn": 0}
    failures = []
    passed_cases = []

    for (raw, expected, mode, cat), cands in zip(cases, results):
        st = cat_stats.setdefault(cat, {"ok": 0, "n": 0, "top1": 0, "top5": 0, "topn": 0})
        st["n"] += 1
        overall["n"] += 1
        if mode in ("top1", "top5"):
            st["topn"] += 1
            overall["topn"] += 1
            hit1 = bool(cands) and cands[0] in expected
            hit5 = any(c in expected for c in cands[:5])
            st["top1"] += hit1
            st["top5"] += hit5
            overall["top1"] += hit1
            overall["top5"] += hit5
            passed = hit1 if mode == "top1" else hit5
        elif mode == "any":
            hit1 = hit5 = passed = any(e in cands for e in expected)
        else:
            raise SystemExit(f"未知判定方式 {mode}（{raw}）")
        st["ok"] += passed
        overall["ok"] += passed
        item = (raw, expected, mode, cat, cands[:9], passed)
        if passed:
            passed_cases.append(item)
        else:
            failures.append(item)

    def fmt_rate(a, b):
        return f"{a}/{b} ({a / b * 100:.1f}%)" if b else f"{a}/{b} (-)"

    # 按分类汇总
    print("\n按分类汇总：")
    w_cat = max(disp_width(c) for c in cat_stats) + 2
    print(f"  {pad('分类', w_cat)}{pad('通过', 19)}{pad('top1', 20)}top5")
    for cat, st in cat_stats.items():
        print(f"  {pad(cat, w_cat)}{pad(fmt_rate(st['ok'], st['n']), 19)}"
              f"{pad(fmt_rate(st['top1'], st['topn']), 20)}{fmt_rate(st['top5'], st['topn'])}")

    # 失败明细
    to_show = passed_cases + failures if args.verbose else failures
    if args.verbose:
        to_show = sorted(to_show, key=lambda x: (not x[5],))  # 失败在前
    limit = len(to_show) if args.verbose or args.failures <= 0 else args.failures
    if to_show:
        print()
        for raw, expected, mode, cat, cands, passed in to_show[:limit]:
            mark = "OK  " if passed else "FAIL"
            print(f"{mark} {raw:<30} 期望={'|'.join(expected):<12} [{mode}] ({cat})  "
                  f"实际前9: {' / '.join(cands) if cands else '(无候选)'}")
        hidden = len(to_show) - limit
        if hidden > 0:
            print(f"\n... 其余 {hidden} 条未显示（--verbose 或 --failures 0 查看全部）")

    print()
    print(f"总计 {overall['ok']}/{overall['n']} 通过 | "
          f"top1 命中 {fmt_rate(overall['top1'], overall['topn'])} | "
          f"top5 命中 {fmt_rate(overall['top5'], overall['topn'])}")
    sys.exit(0 if not failures else 1)


if __name__ == "__main__":
    main()
