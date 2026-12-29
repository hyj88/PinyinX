#!/usr/bin/env python3
"""用 PinyinXCheck 对评测集跑分。

用法：
  Tools/.venv/bin/python Tools/eval_lexicon.py [--lexicon data/lexicon.bin] [--verbose]

输出：总通过数、top1 命中率、top5 命中率、逐条失败明细（--verbose 打印全部）。
"""
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CASES = ROOT / "Tools" / "eval_cases.tsv"
CHECK_BIN = ROOT / ".build" / "release" / "PinyinXCheck"
CAND_RE = re.compile(r"^\s+(\d+)\.\s(.+?)\s+\[([^\]]+)\]")


def load_cases():
    cases = []
    for line in CASES.read_text(encoding="utf-8-sig").splitlines():
        line = line.lstrip("\ufeff").strip("\n")
        if not line or line.lstrip().startswith("#"):
            continue
        parts = line.split("\t")
        raw, expected = parts[0], parts[1]
        mode = parts[2] if len(parts) > 2 else "top1"
        cases.append((raw, expected.split("|"), mode))
    return cases


def run_check(lexicon, inputs):
    env = dict(os.environ, PINYINX_LEXICON=str(lexicon))
    proc = subprocess.run(
        [str(CHECK_BIN), "--all", *inputs],
        cwd=ROOT, env=env, capture_output=True, text=True, check=True,
    )
    results = {}
    cur = None
    for line in proc.stdout.splitlines():
        m = re.match(r"^\[([a-z]+)\] ", line)
        if m:
            cur = m.group(1)
            results[cur] = []
            continue
        m = CAND_RE.match(line)
        if m and cur is not None:
            results[cur].append(m.group(2).strip())
    return proc.stdout.splitlines()[0] if proc.stdout else "", results


def main():
    verbose = "--verbose" in sys.argv
    lexicon = ROOT / "data" / "lexicon.bin"
    if "--lexicon" in sys.argv:
        lexicon = Path(sys.argv[sys.argv.index("--lexicon") + 1])
    cases = load_cases()
    # PinyinXCheck 会把参数 lowercased；保持 raw 唯一
    header, results = run_check(lexicon, [c[0] for c in cases])
    print(header)
    n = len(cases)
    ok = 0
    top1 = 0
    top5 = 0
    total_topn = 0
    failures = []
    for raw, expected, mode in cases:
        cands = results.get(raw, [])
        if mode == "top1":
            total_topn += 1
            hit1 = bool(cands) and cands[0] in expected
            hit5 = any(c in expected for c in cands[:5])
            top1 += hit1
            top5 += hit5
            passed = hit1
        elif mode == "top5":
            total_topn += 1
            hit1 = bool(cands) and cands[0] in expected
            hit5 = any(c in expected for c in cands[:5])
            top1 += hit1
            top5 += hit5
            passed = hit5
        elif mode == "any":
            passed = any(e in cands for e in expected)
            hit1 = passed
            hit5 = passed
        else:
            raise SystemExit(f"unknown mode {mode}")
        ok += passed
        if not passed or verbose:
            failures.append((raw, expected, mode, cands[:9], passed))
    for raw, expected, mode, cands, passed in failures:
        mark = "OK  " if passed else "FAIL"
        print(f"{mark} {raw:<28} 期望={'|'.join(expected):<10} [{mode}]  实际前9: {' / '.join(cands) if cands else '(无候选)'}")
    print()
    print(f"总计 {ok}/{n} 通过 | top1 命中 {top1}/{total_topn} ({top1/max(1,total_topn)*100:.1f}%) | top5 命中 {top5}/{total_topn} ({top5/max(1,total_topn)*100:.1f}%)")


if __name__ == "__main__":
    main()
