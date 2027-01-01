#!/usr/bin/env python3
"""从 Tools/eval_cases.tsv 生成误输入评测集 Tools/eval_typo_cases.tsv。

对原评测集的拼音按真实误击方式注入 1 处错误（确定性随机，可复现）：
  邻键·左右（S 按成 A / D 这类） / 邻键·斜上下（S 按成 W / E / Z / X） /
  重复键（多按一记） / 漏键 / 换位 / 模糊音（zh↔z、in↔ing …）

输出同样是 4 列 TSV（拼音 / 期望 / 判定 / 分类），可直接用 eval_lexicon.py 跑：
  Tools/.venv/bin/python Tools/build_typo_cases.py
  Tools/.venv/bin/python Tools/eval_lexicon.py --cases Tools/eval_typo_cases.tsv --failures 20
"""
import random
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SRC = ROOT / "Tools" / "eval_cases.tsv"
OUT = ROOT / "Tools" / "eval_typo_cases.tsv"
PER_TYPE = 80
SEED = 20270101

ROWS = ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
ROW_OFFSET = [0.0, 0.25, 0.75]


def key_positions():
    pos = {}
    for r, row in enumerate(ROWS):
        for c, ch in enumerate(row):
            pos[ch] = (c + ROW_OFFSET[r], float(r))
    return pos


POS = key_positions()


def neighbors(ch, max_dist):
    if ch not in POS:
        return []
    x, y = POS[ch]
    out = []
    for other, (ox, oy) in POS.items():
        if other == ch:
            continue
        d = ((x - ox) ** 2 + (y - oy) ** 2) ** 0.5
        if d <= max_dist + 1e-6:
            out.append(other)
    return sorted(out)


def mutate_horizontal(rng, py):
    idxs = [i for i, ch in enumerate(py) if any(
        o in ROWS[ROWS.index(next(r for r in ROWS if ch in r))] and abs(POS[o][0] - POS[ch][0] - (1 if POS[o][0] > POS[ch][0] else -1)) < 0.01
        for o in POS if o != ch and POS[o][1] == POS[ch][1])]
    # 简化：直接找同一行左右相邻的键
    cands = []
    for i, ch in enumerate(py):
        if ch not in POS:
            continue
        row = next(r for r in ROWS if ch in r)
        col = row.index(ch)
        for dc in (-1, 1):
            if 0 <= col + dc < len(row):
                cands.append((i, row[col + dc]))
    if not cands:
        return None
    i, repl = rng.choice(cands)
    return py[:i] + repl + py[i + 1:]


def mutate_other_neighbor(rng, py):
    cands = []
    for i, ch in enumerate(py):
        if ch not in POS:
            continue
        x, y = POS[ch]
        row = next(r for r in ROWS if ch in r)
        col = row.index(ch)
        for dc in (-1, 1):
            if 0 <= col + dc < len(row):
                continue  # 左右邻键单独归一类
        for o in POS:
            if o == ch:
                continue
            ox, oy = POS[o]
            if oy == y:
                continue  # 只取上下/斜邻
            if ((x - ox) ** 2 + (y - oy) ** 2) ** 0.5 <= 1.3:
                cands.append((i, o))
    if not cands:
        return None
    i, repl = rng.choice(cands)
    return py[:i] + repl + py[i + 1:]


def mutate_duplicate(rng, py):
    i = rng.randrange(len(py))
    return py[: i + 1] + py[i] + py[i + 1:]


def mutate_omission(rng, py):
    if len(py) <= 2:
        return None
    i = rng.randrange(len(py))
    out = py[:i] + py[i + 1:]
    return out if out != py else None


def mutate_transpose(rng, py):
    cands = [i for i in range(len(py) - 1) if py[i] != py[i + 1]]
    if not cands:
        return None
    i = rng.choice(cands)
    return py[:i] + py[i + 1] + py[i] + py[i + 2:]


FUZZY_RULES = [
    ("zh", "z"), ("ch", "c"), ("sh", "s"),
    ("iang", "ian"), ("ian", "iang"), ("uang", "uan"), ("uan", "uang"),
    ("ing", "in"), ("in", "ing"), ("eng", "en"), ("en", "eng"),
    ("ang", "an"), ("an", "ang"),
]


def mutate_fuzzy(rng, py):
    cands = []
    for a, b in FUZZY_RULES:
        start = 0
        while True:
            i = py.find(a, start)
            if i < 0:
                break
            # 声母规则只替换音节开头（前一个字符不是字母或元音/辅音边界不严格，这里只要不是 a-z 即可）
            if a in ("zh", "ch", "sh") and i > 0 and py[i - 1].isalpha():
                start = i + 1
                continue
            # 韵尾规则只替换词尾或后接辅音（近似音节末尾）
            if a not in ("zh", "ch", "sh") and i + len(a) < len(py) and py[i + len(a)] in "aeiouv":
                # 只有当后面不是继续组成更长的同一韵母时才替换，简单跳过
                if not any(py.startswith(x, i) for x in ("iang", "iang", "uang", "ing", "eng", "ang") if len(x) > len(a) and x.startswith(a)):
                    start = i + 1
                    continue
            cands.append((i, a, b))
            start = i + 1
    if not cands:
        return None
    i, a, b = rng.choice(cands)
    out = py[:i] + b + py[i + len(a):]
    return out if out != py else None


def main():
    base = []
    for line in SRC.read_text(encoding="utf-8-sig").splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) < 4:
            continue
        base.append(parts)

    rng = random.Random(SEED)
    rows = []
    # 只取拼音长度 >= 3 的用例做变异（单字母没什么可误击的）
    pool = [p for p in base if len(p[0]) >= 4 and p[0].isalpha()]
    types = [
        ("误输入·邻键左右", mutate_horizontal),
        ("误输入·邻键斜上下", mutate_other_neighbor),
        ("误输入·重复键", mutate_duplicate),
        ("误输入·漏键", mutate_omission),
        ("误输入·换位", mutate_transpose),
        ("误输入·模糊音", mutate_fuzzy),
    ]
    for name, fn in types:
        picked = 0
        tries = 0
        seen = set()
        while picked < PER_TYPE and tries < PER_TYPE * 20:
            tries += 1
            p = rng.choice(pool)
            mutated = fn(rng, p[0])
            if not mutated or mutated == p[0] or mutated in seen:
                continue
            seen.add(mutated)
            rows.append((mutated, p[1], p[2], name))
            picked += 1
        print(f"{name}: {picked} 条")

    lines = [
        "# PinyinX 误输入评测集（由 Tools/build_typo_cases.py 从 eval_cases.tsv 确定性生成）",
        "# 格式：误输入的拼音<TAB>期望<TAB>判定(top1|top5|any)<TAB>分类",
        "# 生成：Tools/.venv/bin/python Tools/build_typo_cases.py",
        "# 评测：Tools/.venv/bin/python Tools/eval_lexicon.py --cases Tools/eval_typo_cases.tsv",
    ]
    for r in rows:
        lines.append("\t".join(r))
    OUT.write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"写入 {OUT.relative_to(ROOT)}：{len(rows)} 条")


if __name__ == "__main__":
    main()
