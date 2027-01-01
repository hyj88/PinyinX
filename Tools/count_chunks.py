#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""统计常见功能组合词（我的/你的/好的/好吗/对吧 …）在清洗后口语语料中的字面出现次数，
输出 data/raw/curated_chunks.tsv（word<TAB>per_billion_rate<TAB>count），供 build_lexicon.py 作为词频来源。

为什么需要：这批「代词+的」「形容词+的」「应答/疑问短语」PMI 偏低，被 mine_words.py 的凝聚度阈值滤掉，
但它们是口语里极高频的组合；缺词会让整句把它们拆成单字，多付分词惩罚、丢 bigram。
词频 = count / 语料汉字数 × 1e9（与 lexicon.tsv 的 per-billion 尺度一致）。"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CORPORA = ["opensubtitles.txt", "ted2020.txt", "tedtalks.txt", "cmn.txt"]
CORPUS_DIR = ROOT / ".build" / "corpus_clean"
OUT = ROOT / "data" / "raw" / "curated_chunks.tsv"

WORDS = """
我的 你的 他的 她的 它的 我们的 你们的 他们的 她们的 它们的 咱们的 您的 大家的 谁的
好的 好吧 对的 对啊 对吧 是啊 是吗 行吗 行吧 可以吗 要不要 是不是 有没有
那是 就是 也是 还是 只是 我觉得 我想 你要 他说 她说 我说 你说
来了 去了 好了 行了 算了 完了 没了 对了 来吧 走吧 去吧 睡吧 吃吧
知道吗 怎么了 怎么回事 怎么办 怎么样 什么时候 什么地方 为什么
谢谢你 对不起 没关系 没问题 不客气 再见
一下 一点 一些 一起 一直 一样 一定 一般 然后 但是 因为 所以 如果 虽然 不过 而且
其实 当然 可能 应该 需要 可以 知道 告诉 喜欢 觉得
""".split()


def main():
    text = b""
    for fn in CORPORA:
        p = CORPUS_DIR / fn
        if not p.exists():
            print(f"跳过 {p}", file=sys.stderr)
            continue
        text += p.read_bytes()
    # CJK 字符数（每字 3 字节）
    cjk_bytes = len(re.findall(rb"[\xe4-\xe9][\x80-\xbf][\x80-\xbf]", text))
    print(f"语料 {len(text) / 1e6:.0f} MB, 汉字 {cjk_bytes / 1e6:.1f}M")
    rows = []
    seen = set()
    for w in WORDS:
        if w in seen:
            continue
        seen.add(w)
        c = text.count(w.encode("utf-8"))
        if c > 0:
            rows.append((w, c / cjk_bytes * 1e9, c))
    rows.sort(key=lambda x: -x[1])
    OUT.parent.mkdir(parents=True, exist_ok=True)
    with open(OUT, "w", encoding="utf-8") as f:
        f.write("# 功能组合词词频：由 Tools/count_chunks.py 从清洗后口语语料统计\n")
        f.write("# word\tper_billion_rate\tcount\n")
        for w, rate, c in rows:
            f.write(f"{w}\t{rate:.1f}\t{c}\n")
    print(f"写出 {OUT}: {len(rows)} 词")
    for w, rate, c in rows[:40]:
        print(f"  {w}\t{rate:.0f}\t{c}")


if __name__ == "__main__":
    main()
