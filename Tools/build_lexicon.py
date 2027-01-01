#!/usr/bin/env python3
"""PinyinX 词库构建 v2：多源词频融合 + 字音证据加权。

数据源（全部在 data/raw/）：
  - pinyin-data/pinyin.txt        单字读音（MIT）        https://github.com/mozillazg/pinyin-data
  - phrase-pinyin-data/pinyin.txt 词组读音（MIT）        https://github.com/mozillazg/phrase-pinyin-data
  - cedict.txt                    CC-CEDICT（CC BY-SA 4.0）
  - jieba_dict.txt                词频（MIT，旧新闻语料）
  - new/SUBTLEX_CH_131210_CE.utf8 影视字幕词频 + 词级拼音（Cai & Brysbaert 2010，研究用途）
  - wordfreq（pip，zh）           现代网络/新闻/字幕/维基综合词频（Brysbaert et al.）
  - curated_words.tsv             领域补充词与权重（短剧/网文/电商/A股/办公）

核心改动（对比 v1）：
  1. 词频 = wordfreq + SUBTLEX 字幕 + jieba 三源对齐后加权融合，现代口语/网络词不再缺失或权重过低；
  2. 单字读音不再按 pinyin-data 顺序硬分配 0.7/0.2/...，而是按"该字在所有词里的实际读音证据"分配权重，
     没有语料证据的冷僻又音剔除（如 或 yù、王 yù、其 jī 不再污染 yu/ji 候选）；
  3. 单字排序用真实字频（wordfreq 字频 + 词内字频），不再依赖 Lexicon 运行时的"词内字频×0.5 + 人名×6"补丁；
  4. 词级多音按常用度衰减分配（1.0 / 0.5 / 0.25），避免次常用读音与常用读音同权；
  5. curated_words.tsv 为短剧、网文、电商、A股等领域词提供补充权重与显式拼音。

输出：data/lexicon.tsv，格式 word<TAB>pinyin<TAB>freq（freq 为相对词频，仅比值有意义）。
"""
import csv
import math
import os
import re
import sys
import time
import unicodedata
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RAW = ROOT / "data" / "raw"
NEW = RAW / "new"
OUT = ROOT / "data" / "lexicon.tsv"
CURATED_FILE = RAW / "curated_words.tsv"
# 口语语料新词挖掘得到的组合词（Tools/mine_words.py 生成）：word<TAB>rate<TAB>count<TAB>pmi<TAB>zipf
MINED_FILE = RAW / "mined_words.tsv"
# 功能组合词（我的/你的/好的/好吗/对吧…）语料词频：Tools/count_chunks.py 生成 word<TAB>rate<TAB>count
CHUNKS_FILE = RAW / "curated_chunks.tsv"

CJK_RE = re.compile(r"^[\u4e00-\u9fff]+$")
SYLLABLE_RE = re.compile(r"^[a-z]{1,6}$")
EXCLUDED_SYLLABLES = {"m", "n", "ng", "hm", "hng"}

# 融合权重：wordfreq 覆盖面广且现代，字幕贴近口语，jieba 补充书面词。可用环境变量覆盖以便调参。
W_WF = float(os.environ.get("PYX_W_WF", "0.50"))
W_ST = float(os.environ.get("PYX_W_ST", "0.25"))
W_JIEBA = float(os.environ.get("PYX_W_JIEBA", "0.25"))
# 仅在无任何语料词频时使用的兜底词频（per-billion 尺度）
FLOOR_RATE = float(os.environ.get("PYX_FLOOR_RATE", "5.0"))
# 多音词各读音权重：第 1 个 1.0，之后依次衰减
PRON_WEIGHTS = [1.0, 0.5, 0.25]
# 单字词频中"词内字频"所占对数比例（其余为单字真实字频）
CHAR_EMBED_WEIGHT = 0.30
# 常见人名用字在单字候选中的适度加权（原先在 Swift 运行时 ×6，这里改为离线 ×2.5）
NAME_BOOST_CHARS = set("宇轩涵梓浩晨阳欣怡悦睿泽一诺子豪俊杰佳琪思雨嘉文博涛诗梦瑶婉清昕玥昊煜霖瑞辰旭皓哲铭钧淑舒姝")
NAME_BOOST = 2.5
NAME_BOOST_FACTOR = float(os.environ.get("PYX_NAME_BOOST", str(NAME_BOOST)))
# 词长限制
MIN_WORD_LEN, MAX_WORD_LEN = 2, 8
# 每词最多保留的读音数
MAX_PRONS_PER_WORD = 3


def toneless(syllable: str):
    """带声调拼音（含数字声调/大写）→ 不带声调小写拼音（ü → v）；失败返回 None。"""
    s = syllable.strip().lower().replace("u:", "v")
    out = []
    for ch in s:
        if ch == "'":
            continue
        if ch.isdigit():
            continue
        decomposed = unicodedata.normalize("NFD", ch)
        base, marks = decomposed[0], decomposed[1:]
        if base == "u" and "\u0308" in marks:  # ü
            out.append("v")
        elif base.isascii() and base.isalpha():
            out.append(base)
        else:
            return None
    result = "".join(out)
    return result or None


def load_pinyin_data():
    """返回 (char_readings, valid_syllables)，char_readings 保留 pinyin-data 原顺序（最常用在前）。"""
    char_readings = {}
    valid = set()
    for line in (RAW / "pinyin.txt").read_text(encoding="utf-8-sig").splitlines():
        m = re.match(r"^U\+([0-9A-Fa-f]+):\s*([^#]+)#", line)
        if not m:
            continue
        ch = chr(int(m.group(1), 16))
        readings = []
        for item in m.group(2).split(","):
            py = toneless(item)
            if py and SYLLABLE_RE.match(py) and py not in EXCLUDED_SYLLABLES:
                valid.add(py)
                if py not in readings:
                    readings.append(py)
        if readings and CJK_RE.match(ch):
            char_readings[ch] = readings
    return char_readings, valid


def _parse_pinyin_list(text, valid, length):
    """'ni3 hao3' / 'da4/dai4 huo3' → [tuple(syllables), ...]；不合法返回 []。

    每个音节只取第一个候选读音：SUBTLEX 用斜杠列出的次选读音混有方言/误标
    （如 大伙 → da4/dai4 huo3，会把 大伙 塞进 dai'huo 桶压过 带货），
    多音词的其他读音由 phrase/cedict 数据源补充。
    """
    tokens = text.split()
    if len(tokens) != length:
        return []
    combos = [()]
    for token in tokens:
        alts = []
        for alt in token.split("/"):
            py = toneless(alt)
            if py and py in valid and py not in alts:
                alts.append(py)
        if not alts:
            return []
        combos = [c + (alts[0],) for c in combos]
    return combos


def load_cedict(valid):
    words = {}
    for line in (RAW / "cedict.txt").read_text(encoding="utf-8-sig").splitlines():
        if not line or line.startswith("#"):
            continue
        m = re.match(r"^(\S+)\s+(\S+)\s+\[([^\]]+)\]", line)
        if not m:
            continue
        simp = m.group(2)
        if not CJK_RE.match(simp) or not (MIN_WORD_LEN <= len(simp) <= MAX_WORD_LEN):
            continue
        syllables = []
        ok = True
        for item in m.group(3).split():
            py = toneless(item)
            if not py or py not in valid:
                ok = False
                break
            syllables.append(py)
        if not ok or len(syllables) != len(simp):
            continue
        bucket = words.setdefault(simp, [])
        tup = tuple(syllables)
        if tup not in bucket:
            bucket.append(tup)
    return words


def load_phrase_pinyin(valid):
    words = {}
    for line in (RAW / "phrase_pinyin.txt").read_text(encoding="utf-8-sig").splitlines():
        if not line or line.startswith("#"):
            continue
        m = re.match(r"^([^:#]+):\s*(.+)$", line)
        if not m:
            continue
        phrase = m.group(1).strip()
        if not CJK_RE.match(phrase) or not (MIN_WORD_LEN <= len(phrase) <= MAX_WORD_LEN):
            continue
        syllables = []
        ok = True
        for item in re.split(r"[\s,]+", m.group(2).strip()):
            if not item:
                continue
            py = toneless(item)
            if not py or py not in valid:
                ok = False
                break
            syllables.append(py)
        if not ok or len(syllables) != len(phrase):
            continue
        bucket = words.setdefault(phrase, [])
        tup = tuple(syllables)
        if tup not in bucket:
            bucket.append(tup)
    return words


def load_subtlex(valid):
    """返回 (word → WCount, word → [pinyin tuples])。"""
    counts = {}
    prons = {}
    path = NEW / "SUBTLEX_CH_131210_CE.utf8"
    if not path.exists():
        print(f"警告：缺少 {path}，跳过字幕词频", file=sys.stderr)
        return counts, prons
    with open(path, encoding="utf-8-sig", newline="") as f:
        reader = csv.reader(f, delimiter="\t")
        header = next(reader, None)
        if not header:
            return counts, prons
        for row in reader:
            if len(row) < 5:
                continue
            word = row[0]
            if not CJK_RE.match(word) or not (1 <= len(word) <= MAX_WORD_LEN):
                continue
            try:
                count = int(row[4])
            except ValueError:
                continue
            if count <= 0:
                continue
            if count > counts.get(word, 0):
                counts[word] = count
            if word not in prons:
                tuples = _parse_pinyin_list(row[2], valid, len(word))
                if tuples:
                    prons[word] = tuples
    return counts, prons


def load_jieba():
    freq = {}
    for line in (RAW / "jieba_dict.txt").read_text(encoding="utf-8-sig").splitlines():
        parts = line.split()
        if len(parts) < 2:
            continue
        word, value = parts[0], parts[1]
        if not CJK_RE.match(word) or not (1 <= len(word) <= MAX_WORD_LEN):
            continue
        try:
            f = int(value)
        except ValueError:
            continue
        if f > 0:
            freq[word] = max(freq.get(word, 0), f)
    return freq


def load_wordfreq():
    """返回 (word → zipf, small 词表集合)。

    wordfreq 的 large 词表混入大量分词碎片（如 快地/没时/有会，来自"很快地/没时间/有没有机会"
    一类切分错误），它们在 small 高频词表里不存在，且不在任何词典里。
    """
    from wordfreq import iter_wordlist, zipf_frequency
    result = {}
    t0 = time.time()
    for word in iter_wordlist("zh"):
        if not CJK_RE.match(word) or not (1 <= len(word) <= MAX_WORD_LEN):
            continue
        z = zipf_frequency(word, "zh")
        if z > 0:
            result[word] = z
    small = set()
    for word in iter_wordlist("zh", wordlist="small"):
        if CJK_RE.match(word) and 1 <= len(word) <= MAX_WORD_LEN:
            small.add(word)
    print(f"wordfreq 中文词条: {len(result)}（其中 small 高频 {len(small)}，{time.time() - t0:.1f}s）")
    return result, small


def load_mined():
    """口语语料新词挖掘的组合词：word -> per-billion rate（无显式拼音，走 fallback 拼读音）。
    来源 Tools/mine_words.py（字幕语料 n-gram 凝聚度 + 邻字自由度 + wordfreq 校验）。
    覆盖「你的/好了/了吗/对的」这类词典不收、口语高频的功能组合，解决拆成单字多付惩罚的问题。"""
    mined = {}
    if not MINED_FILE.exists():
        return mined
    for lineno, line in enumerate(MINED_FILE.read_text(encoding="utf-8").splitlines(), 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) < 2:
            continue
        word = parts[0]
        if not CJK_RE.match(word) or not (MIN_WORD_LEN <= len(word) <= MAX_WORD_LEN):
            continue
        try:
            rate = float(parts[1])
        except ValueError:
            continue
        if rate > 0:
            mined[word] = rate
    return mined


def load_chunks():
    """功能组合词：word -> per-billion rate。只用于补齐词典里原本没有的词（已有的不叠加）。"""
    chunks = {}
    if not CHUNKS_FILE.exists():
        return chunks
    for line in CHUNKS_FILE.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) < 2:
            continue
        word = parts[0]
        if not CJK_RE.match(word) or not (MIN_WORD_LEN <= len(word) <= MAX_WORD_LEN):
            continue
        try:
            rate = float(parts[1])
        except ValueError:
            continue
        if rate > 0:
            chunks[word] = rate
    return chunks


def load_curated(valid):
    """返回 word → (boost, tuple pinyin)。"""
    curated = {}
    if not CURATED_FILE.exists():
        return curated
    for lineno, line in enumerate(CURATED_FILE.read_text(encoding="utf-8-sig").splitlines(), 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) < 3:
            raise SystemExit(f"curated_words.tsv 第 {lineno} 行格式错误: {line!r}")
        word, boost_s, py = parts[0], parts[1], parts[2]
        if not CJK_RE.match(word) or not (MIN_WORD_LEN <= len(word) <= MAX_WORD_LEN):
            raise SystemExit(f"curated_words.tsv 第 {lineno} 行词不合法: {word!r}")
        syllables = py.split("'")
        if len(syllables) != len(word) or any(s not in valid for s in syllables):
            raise SystemExit(f"curated_words.tsv 第 {lineno} 行拼音不合法: {word} {py}")
        curated[word] = (float(boost_s), tuple(syllables))
    return curated


def calibrate_scale(src_rates, wf_zipf, src_counts=None):
    """求源词频（per-billion）相对 wordfreq zipf 的中位偏移（zipf 空间）；返回对齐乘数。"""
    diffs = []
    for word, rate in src_rates.items():
        if rate <= 0 or word not in wf_zipf:
            continue
        if not (2 <= len(word) <= 4):
            continue
        if src_counts is not None and src_counts.get(word, 0) < 20:
            continue
        diffs.append(math.log10(rate) - wf_zipf[word])
    if not diffs:
        return 1.0
    diffs.sort()
    offset = diffs[len(diffs) // 2]
    return 10.0 ** (-offset)


def main():
    t_start = time.time()
    char_readings, valid = load_pinyin_data()
    cedict = load_cedict(valid)
    phrase = load_phrase_pinyin(valid)
    st_counts, st_prons = load_subtlex(valid)
    jieba = load_jieba()
    wf_zipf, wf_small = load_wordfreq()
    curated = load_curated(valid)
    mined = load_mined()
    chunks_all = load_chunks()
    known_sources = set(wf_zipf) | set(jieba) | set(st_counts) | set(cedict) | set(phrase) | set(curated)
    chunks = {w: r for w, r in chunks_all.items() if w not in known_sources}
    print(f"功能组合词 {len(chunks_all)} 个，其中补缺 {len(chunks)} 个")

    jieba_total = sum(jieba.values())
    st_total = 33_546_516  # SUBTLEX-CH 语料词数（文件头注明）

    # 1) 各源对齐到 wordfreq 的 zipf 尺度（per-billion）
    jieba_rates_raw = {w: f / jieba_total * 1e9 for w, f in jieba.items() if f > 0}
    st_rates_raw = {w: c / st_total * 1e9 for w, c in st_counts.items()}
    jieba_scale = calibrate_scale(jieba_rates_raw, wf_zipf, src_counts=jieba)
    st_scale = calibrate_scale(st_rates_raw, wf_zipf, src_counts=st_counts)
    print(f"对齐乘数: jieba ×{jieba_scale:.3f}, SUBTLEX ×{st_scale:.3f}")

    # 2) 候选词集合（多字词）
    multi = set()
    for src in (wf_zipf, jieba, st_counts, cedict, phrase, curated, mined, chunks):
        for w in src:
            if len(w) >= MIN_WORD_LEN:
                multi.add(w)

    # 3) 融合词频
    #    wordfreq 独有、不在 small 高频表、其他词源也几乎没有支撑的词，视为分词碎片/噪音：
    #    只保留极低权重，避免 快地/没时/有会/开给 这类伪词压过 快递/没事/优惠/开机。
    #    （jieba 里有大量 freq 1–3 的碎片，CEDICT/phrase 没有收录，因此不能用"是否在 jieba 里"做判断。）
    WF_NOISE_DEMOTE = 0.05
    noise_words = 0
    rates = {}
    for w in multi:
        r = 0.0
        z = wf_zipf.get(w, 0.0)
        if z > 0:
            supported = (
                w in wf_small
                or w in curated
                or w in cedict
                or w in phrase
                or st_counts.get(w, 0) >= 5
                or jieba.get(w, 0) >= 20
            )
            wf_factor = 1.0 if supported else WF_NOISE_DEMOTE
            if not supported:
                noise_words += 1
            r += W_WF * (10.0 ** z) * wf_factor
        if w in st_rates_raw:
            r += W_ST * st_rates_raw[w] * st_scale
        if w in jieba_rates_raw:
            r += W_JIEBA * jieba_rates_raw[w] * jieba_scale
        if w in curated:
            r += curated[w][0]
        if w in chunks:
            # 功能组合词：补缺（已有词源的词不叠加），与 mined 重合时取较大值
            r += max(chunks[w], mined.get(w, 0.0))
        elif w in mined:
            # 挖掘词无显式拼音，也不在其它词源里；直接用语料校准过的 per-billion 词频
            r += mined[w]
        rates[w] = r if r > 0 else FLOOR_RATE
    print(f"wordfreq 疑似噪音词（降权 {WF_NOISE_DEMOTE}x）: {noise_words}")

    # 4) 汇总每个词的显式读音：SUBTLEX（语料实证优先）→ phrase → cedict；curated 显式拼音置顶
    prons_cache = {}

    def collect_prons(word):
        if word in prons_cache:
            return prons_cache[word]
        out = []
        if word in curated:
            out.append(curated[word][1])
        for source in (st_prons, phrase, cedict):
            for tup in source.get(word, []):
                if len(tup) == len(word) and tup not in out:
                    out.append(tup)
        prons_cache[word] = out
        return out

    for w in multi:
        collect_prons(w)

    # 5) 第一遍：用显式读音的词统计"字 → 读音"证据
    reading_ev = defaultdict(float)
    for w, rate in rates.items():
        prons = prons_cache.get(w, [])
        for idx, tup in enumerate(prons[:MAX_PRONS_PER_WORD]):
            pw = PRON_WEIGHTS[min(idx, len(PRON_WEIGHTS) - 1)]
            for ch, syl in zip(w, tup):
                reading_ev[(ch, syl)] += rate * pw

    # 6) 主读音 + 各字可选读音（供无显式拼音的词组合多音）
    dominant = {}
    char_options = {}
    for ch, readings in char_readings.items():
        evs = [(r, reading_ev.get((ch, r), 0.0)) for r in readings]
        kept = [(r, e) for r, e in evs if e > 0]
        if not kept:
            dominant[ch] = readings[0]
            char_options[ch] = [(readings[0], 1.0)]
            continue
        total_ev = sum(e for _, e in kept)
        kept.sort(key=lambda x: -x[1])
        dominant[ch] = kept[0][0]
        opts = [(r, e / total_ev) for r, e in kept if e / total_ev >= 0.08]
        char_options[ch] = opts[:2] if opts else [(kept[0][0], kept[0][1] / total_ev)]

    # 7) 无显式读音的词，用各字读音拼出；含常见又音的字（如 重 zhong/chong）时同时生成次选读音组合，
    #    避免"重装/重游"这类词只以主读音入桶、正确拼音打不出来。
    #    仅对常用度达到阈值的词展开，避免词库膨胀；次选读音权重由 PRON_WEIGHTS 衰减。
    ALT_MIN_RATE = 150.0
    alt_expanded = 0
    fallback_count = 0
    for w in multi:
        if prons_cache.get(w):
            continue
        if not all(ch in dominant for ch in w):
            continue
        fallback_count += 1
        if rates[w] >= ALT_MIN_RATE:
            combos = [((), 1.0)]
            for ch in w:
                opts = char_options.get(ch, [(dominant[ch], 1.0)])
                combos = [(prefix + (r,), prob * share) for prefix, prob in combos for r, share in opts]
            combos.sort(key=lambda x: -x[1])
            prons = []
            seen = set()
            for tup, _ in combos:
                if tup not in seen:
                    prons.append(tup)
                    seen.add(tup)
                if len(prons) >= MAX_PRONS_PER_WORD:
                    break
            if len(prons) > 1:
                prons_cache[w] = prons
                alt_expanded += 1
                continue
        prons_cache[w] = [tuple(dominant[ch] for ch in w)]

    # 8) 多字词条目（多音按常用度衰减）
    entries = {}

    def add_entry(word, pinyin, freq):
        if freq <= 0:
            return
        key = (word, pinyin)
        if freq > entries.get(key, 0.0):
            entries[key] = freq

    dropped_words = 0
    for w, rate in rates.items():
        prons = prons_cache.get(w, [])
        if not prons:
            dropped_words += 1
            continue
        for idx, tup in enumerate(prons[:MAX_PRONS_PER_WORD]):
            pw = PRON_WEIGHTS[min(idx, len(PRON_WEIGHTS) - 1)]
            add_entry(w, "'".join(tup), rate * pw)

    # 9) 单字词频：真实字频（wordfreq）+ 词内字频（对数加权）；读音权重来自语料证据
    embed_rate = defaultdict(float)
    for w, rate in rates.items():
        if not prons_cache.get(w):
            continue
        for ch in set(w):
            embed_rate[ch] += rate

    char_entries = 0
    dropped_readings = 0
    for ch, readings in char_readings.items():
        evs = [(r, reading_ev.get((ch, r), 0.0)) for r in readings]
        kept = [(r, e) for r, e in evs if e > 0]
        if not kept:
            kept = [(r, 1.0 / (i + 1)) for i, r in enumerate(readings[:4])]
        total_ev = sum(e for _, e in kept)
        z_wf = wf_zipf.get(ch, 0.0)
        emb = embed_rate.get(ch, 0.0)
        if z_wf > 0 and emb > 0:
            z_char = (1 - CHAR_EMBED_WEIGHT) * z_wf + CHAR_EMBED_WEIGHT * math.log10(max(emb, 1.0))
        elif z_wf > 0:
            z_char = z_wf
        elif emb > 0:
            z_char = math.log10(max(emb, 1.0)) - 0.3
        else:
            z_char = 1.0
        if ch in NAME_BOOST_CHARS:
            z_char += math.log10(NAME_BOOST_FACTOR)
        char_rate = 10.0 ** z_char
        # 主读音保持原权重；又音按占该字总读音证据的比例做非线性压低：
        # 常见又音（占比 ≥30%，如 重 chong、给 ji）按 share² 折减，冷僻又音（如 的 di、万 mo）按 share³ 折减，
        # 避免这些又音仅凭字频本身挤占该音节的前排（如 di 的 排第一、mo 的 万 排第一）。
        primary_r = max(kept, key=lambda x: x[1])[0]
        for r, e in kept:
            share = e / total_ev
            if r == primary_r:
                weight = char_rate * share
            else:
                gamma = 3.0 if share < 0.30 else 2.0
                weight = char_rate * (share ** gamma)
            add_entry(ch, r, weight)
            char_entries += 1
        dropped_readings += len(readings) - len(kept)

    # 9b) 繁体/异体条目归一：本输入法面向简体用户，繁体词条会与简体词条抢同一个拼音桶
    #     （如 勤奮/勤奋、嗎/吗、妳/你）。用 OpenCC t2s 把繁体词映射到简体：
    #       - 简体形式已在词库（同拼音）→ 丢弃繁体条目（合并）；
    #       - 否则重命名为简体（词频不变）。
    #     仅当转换后字数不变时才替换，避免「一乾二净」这类多字映射把拼音对错位。
    try:
        import opencc
    except ImportError:
        opencc = None
    trad_dropped = trad_renamed = 0
    if opencc is not None:
        cc = opencc.OpenCC("t2s")
        for (w, p) in list(entries.keys()):
            if len(w) == 1:
                pass  # 单字同样处理
            simp = cc.convert(w)
            if simp == w:
                continue
            if len(simp) != len(w):
                continue
            freq = entries.pop((w, p))
            if (simp, p) in entries:
                trad_dropped += 1
            else:
                entries[(simp, p)] = freq
                trad_renamed += 1
        print(f"繁体归一: 丢弃重复 {trad_dropped} 条, 改名为简体 {trad_renamed} 条")

    # 10) 写文件
    rows = sorted(entries.items(), key=lambda kv: (kv[0][0], kv[0][1]))

    def fmt(freq):
        if freq >= 100:
            return str(int(round(freq)))
        if freq >= 1:
            return f"{freq:.2f}".rstrip("0").rstrip(".")
        return f"{freq:.5f}".rstrip("0").rstrip(".")

    lines = []
    total_freq = 0.0
    max_freq = 0.0
    for (word, pinyin), freq in rows:
        total_freq += freq
        max_freq = max(max_freq, freq)
        lines.append(f"{word}\t{pinyin}\t{fmt(freq)}")
    OUT.write_text("\n".join(lines) + "\n", encoding="utf-8")

    # 11) 统计与自检
    words = {w for (w, _), _ in rows}
    size_mb = OUT.stat().st_size / 1024 / 1024
    print(f"\n数据源: 单字 {len(char_readings)}, CEDICT 词 {len(cedict)}, phrase 词 {len(phrase)}, "
          f"jieba 词 {len(jieba)}, SUBTLEX 词 {len(st_counts)}, wordfreq 词 {len(wf_zipf)}, curated {len(curated)}, mined {len(mined)}")
    print(f"候选多字词: {len(multi)}（其中 fallback 拼读音 {fallback_count}，无读音丢弃 {dropped_words}）")
    print(f"词典条目: {len(rows)} 条（单字读音 {char_entries}，剔除冷僻无证据又音 {dropped_readings}），"
          f"去重词数: {len(words)}")
    print(f"总词频: {total_freq:.3e}, 最大单条词频: {max_freq:.3e}, 体积: {size_mb:.2f} MB, 耗时: {time.time() - t_start:.1f}s")

    print("\n自检:")
    must = [
        ("你好", "ni'hao"), ("重庆", "chong'qing"), ("银行", "yin'hang"), ("长大", "zhang'da"),
        ("便宜", "pian'yi"), ("这是", "zhe'shi"), ("微信", "wei'xin"), ("微短剧", "wei'duan'ju"),
        ("打工人", "da'gong'ren"), ("女主", "nv'zhu"), ("止损", "zhi'sun"), ("填权", "tian'quan"),
        ("弹幕", "dan'mu"), ("订单", "ding'dan"), ("公众号", "gong'zhong'hao"),
        ("的", "de"), ("长", "chang"), ("长", "zhang"), ("世界", "shi'jie"), ("中国", "zhong'guo"),
    ]
    bad = 0
    for word, py in must:
        ok = (word, py) in entries
        if not ok:
            bad += 1
        print(f"  {'OK ' if ok else 'MISS'} {word} {py} freq={entries.get((word, py), 0):.1f}")
    for word, (boost, tup) in curated.items():
        py = "'".join(tup)
        if (word, py) not in entries:
            bad += 1
            print(f"  MISS curated {word} {py}")
    if bad:
        raise SystemExit(f"自检失败：{bad} 项缺失")

    # 单字候选抽查：同音按词频排序（与 Swift 桶内排序一致）
    print("\n单字候选抽查（同音按词频）：")
    for syl in ("yu", "ji", "shi", "yi", "zai"):
        items = [(w, f) for (w, p), f in entries.items() if len(w) == 1 and p == syl]
        items.sort(key=lambda x: -x[1])
        print(f"  {syl}: " + " ".join(w for w, _ in items[:14]))


if __name__ == "__main__":
    main()
