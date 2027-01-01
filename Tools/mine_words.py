#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""从清洗后的口语语料里挖掘「词库没有、但口语高频」的二字/三字组合（新词发现）。

背景：词典源（CC-CEDICT / jieba / phrase-pinyin / SUBTLEX）几乎不收语气词、代词+的、
应答词这类组合词（你的 / 好了 / 了吗 / 对的 / 对吧 / 什么的 / 可以吗 …），
解码时它们只能被拆成「你+的」「好+了」，多付一次分词惩罚，还拿不到 bigram（而且会被
解码器的 strong/weak 分层挤到后面）。这些组合在口语字幕里非常密，是整句排序的主要短板之一。

做法（两遍扫描，无监督新词发现）：
  第一遍：统计 2/3 字串出现次数 + 字频 → 用「凝聚度 PMI」粗筛候选：
           PMI(w) = log2( p(w) / Π p(ch) )，说明这几个字是绑在一起而不是自由组合；
  第二遍：只为候选统计左右邻字分布 → 计算左右邻字熵（自由度）：
           H = -Σ p(邻字) log2 p(邻字)，低熵意味着只能粘在固定上下文里（如「的东」右邻只有「西」），
           是某个长词/短语的碎片而不是独立词；
  最后：wordfreq zipf ≥ 3.5 过滤噪声与专名；词库已有的跳过。

词频（per-billion 尺度，与 lexicon.tsv 一致）= 语料出现次数 / 语料总字数 × 1e9。
输出：data/raw/mined_words.tsv（word \t rate \t count \t pmi \t l_ent \t r_ent \t zipf），按 rate 降序。
"""
import math
import re
import sys
import time
from collections import Counter, defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CORPORA = [
    ROOT / ".build" / "corpus_clean" / "opensubtitles.txt",
    ROOT / ".build" / "corpus_clean" / "cmn.txt",
]
LEXICON = ROOT / "data" / "lexicon.tsv"
OUT = ROOT / "data" / "raw" / "mined_words.tsv"

CJK = re.compile(r"^[\u4e00-\u9fff]+$")
# 出现次数门槛（语料总字数 ~1.2 亿）
MIN_COUNT_2 = 1200
MIN_COUNT_3 = 800
# 凝聚度阈值（比特）：二元 ≥ 3.0 表示组合概率是独立组合的 8 倍以上；三元 ≥ 6.0 表示 64 倍以上
MIN_PMI_2 = 3.0
MIN_PMI_3 = 7.0
# 左右邻字熵阈值（比特）：≥ 1.5 说明左右至少能各自搭配 ~3 个以上较均衡的不同字
MIN_ENTROPY = 1.5
# wordfreq zipf 下限：排除专名、错字、语料噪声
MIN_ZIPF = 3.5
# 单字必须都在常用字集合（语料中出现 ≥ 5000 次），排除生僻字组合
MIN_CHAR_COUNT = 5000

# 不挖的：含这些纯语气/拟声字的串噪声太大
STOP_CHARS = set("嗯呃哦噢耶嘿哼哈啊呀哇嘛啦咯喽呗嗷喔哎唉诶喂嗨嘻噗咔啪嗒吱嘎咚叮")


def read_lexicon_words():
    words = set()
    with open(LEXICON, encoding="utf-8") as f:
        for line in f:
            words.add(line.split("\t", 1)[0])
    return words


def iter_segments():
    for path in CORPORA:
        if not path.exists():
            print(f"跳过（不存在）: {path}", file=sys.stderr)
            continue
        with open(path, encoding="utf-8", errors="ignore") as f:
            for line in f:
                s = line.strip()
                if not s:
                    continue
                for seg in re.findall(r"[\u4e00-\u9fff]+", s):
                    if len(seg) >= 2:
                        yield seg


def pass1():
    """统计字频与 2/3-gram 次数。"""
    uni, bi, tri = Counter(), Counter(), Counter()
    total_chars = 0
    for seg in iter_segments():
        n = len(seg)
        total_chars += n
        uni.update(seg)
        for i in range(n - 1):
            bi[seg[i:i + 2]] += 1
        for i in range(n - 2):
            tri[seg[i:i + 3]] += 1
    print(f"第一遍: {total_chars/1e6:.1f}M 字, 单字 {len(uni)}, 2-gram {len(bi)}, 3-gram {len(tri)}", flush=True)
    return uni, bi, tri, total_chars


def pass2(candidates):
    """只为候选统计左右邻字分布。返回 word -> Counter(左邻字), Counter(右邻字)。"""
    cand2 = {w for w in candidates if len(w) == 2}
    cand3 = {w for w in candidates if len(w) == 3}
    left = defaultdict(Counter)
    right = defaultdict(Counter)
    maxlen = 3
    for seg in iter_segments():
        n = len(seg)
        for i in range(n):
            for L in (2, 3):
                if i + L > n:
                    break
                w = seg[i:i + L]
                cs = cand2 if L == 2 else cand3
                if w not in cs:
                    continue
                if i > 0:
                    left[w][seg[i - 1]] += 1
                else:
                    left[w]["^"] += 1
                if i + L < n:
                    right[w][seg[i + L]] += 1
                else:
                    right[w]["$"] += 1
    _ = maxlen
    return left, right


def entropy(counter):
    n = sum(counter.values())
    if n <= 0:
        return 0.0
    h = 0.0
    for c in counter.values():
        p = c / n
        h -= p * math.log2(p)
    return h


def main():
    t0 = time.time()
    existing = read_lexicon_words()
    uni, bi, tri, total_chars = pass1()
    print(f"pass1 用时 {time.time()-t0:.0f}s", flush=True)

    common_chars = {c for c, n in uni.items() if n >= MIN_CHAR_COUNT}
    print(f"常用字（≥{MIN_CHAR_COUNT} 次）: {len(common_chars)}")

    def coarse_ok(w):
        if w in existing or not CJK.match(w):
            return False
        if any(ch not in common_chars for ch in w):
            return False
        if any(ch in STOP_CHARS for ch in w):
            return False
        return True

    cands = {}  # word -> (count, pmi)
    for w, cnt in bi.items():
        if cnt < MIN_COUNT_2 or not coarse_ok(w):
            continue
        pmi = math.log2((cnt / total_chars) / ((uni[w[0]] / total_chars) * (uni[w[1]] / total_chars)))
        if pmi >= MIN_PMI_2:
            cands[w] = (cnt, pmi)
    for w, cnt in tri.items():
        if cnt < MIN_COUNT_3 or not coarse_ok(w):
            continue
        p_prod = (uni[w[0]] / total_chars) * (uni[w[1]] / total_chars) * (uni[w[2]] / total_chars)
        pmi = math.log2((cnt / total_chars) / p_prod)
        if pmi >= MIN_PMI_3:
            cands[w] = (cnt, pmi)
    print(f"第一遍粗筛候选: {len(cands)}（2字 {sum(1 for w in cands if len(w)==2)}, 3字 {sum(1 for w in cands if len(w)==3)}）", flush=True)

    left, right = pass2(set(cands))
    print(f"pass2 用时 {time.time()-t0:.0f}s", flush=True)

    from wordfreq import zipf_frequency
    results = []
    for w, (cnt, pmi) in cands.items():
        le = entropy(left.get(w, Counter()))
        re_ = entropy(right.get(w, Counter()))
        if le < MIN_ENTROPY or re_ < MIN_ENTROPY:
            continue
        z = zipf_frequency(w, "zh")
        if z < MIN_ZIPF:
            continue
        rate = cnt / total_chars * 1e9
        results.append((w, rate, cnt, pmi, le, re_, z))

    results.sort(key=lambda x: -x[1])
    print(f"最终候选 {len(results)} 个（2字 {sum(1 for r in results if len(r[0])==2)}, 3字 {sum(1 for r in results if len(r[0])==3)}）")

    OUT.parent.mkdir(parents=True, exist_ok=True)
    with open(OUT, "w", encoding="utf-8") as f:
        f.write("# 由 Tools/mine_words.py 从口语语料挖掘的新词：word\t rate(per-billion)\t count\t pmi\t l_ent\t r_ent\t wordfreq_zipf\n")
        f.write("# 供 Tools/build_lexicon.py 作为补充词表读取（与 curated_words.tsv 类似，但只有词频没有显式拼音）\n")
        for w, rate, cnt, pmi, le, re_, z in results:
            f.write(f"{w}\t{rate:.1f}\t{cnt}\t{pmi:.2f}\t{le:.2f}\t{re_:.2f}\t{z:.2f}\n")
    print(f"写出 {OUT}")

    # 抽样打印
    def show(ws, title):
        print(f"\n{title}（{len(ws)}）：")
        print(" ".join(f"{w}({int(r)})" for w, r, *_ in ws[:140]))
    show(results, "按词频前 140")
    show([r for r in results if len(r[0]) == 2], "二字候选前 100")
    show([r for r in results if len(r[0]) == 3], "三字候选前 100")


if __name__ == "__main__":
    main()
