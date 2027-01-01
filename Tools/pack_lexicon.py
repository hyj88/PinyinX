#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 data/lexicon.tsv + data/bigram_counts.bin (+ 人工搭配表 + 符号表) 打成单文件 data/lexicon.bin。

运行：Tools/.venv/bin/python Tools/pack_lexicon.py
输出：data/lexicon.bin（v3 二进制，供 Sources/PinyinEngine/Lexicon.swift 直接 mmap 读取）

格式（统一小端）：
  Header 304 字节：
    0..208    v2 原有字段（magic "PYLXLB02"、version=3、各段 u64 偏移，布局不变，向后兼容）
    208..304  v3 扩展字段：前缀预测 / 符号表 / 单字默认拼音 的偏移与长度
  EntryRec[entryCount]  20 字节: <IIHHfi> wordOff, pyOff, wordLen, pyLen, freq(f32), bigramId(i32)
  Blob                  word/py 的 UTF-8 字节
  BucketRec[bucketCount] 16 字节: <IHBBIHH> keyOff, keyLen, flags(bit0=音节), pad, itemStart, itemCount, pad
  HashTable[hashSize]   u32（0=空，否则 bucketIndex+1；开放寻址线性探测，FNV-1a 64）
  BucketKeys            拼音键字节
  BucketItems[itemCount] u32 entryId（桶内按词频降序）
  AbbrRec[abbrBucketCount] 16 字节（同 BucketRec 版式）
  AbbrKeys, AbbrItems[abbrItemCount] u32 entryId（简拼桶，与 Lexicon.swift 的简拼规则一致）
  Bigram: rowOffsets[vocabCount+1] u32, nextIds[pairCount] u32, pairCounts[pairCount] u32, rowTotals[vocabCount] u32
  PrefixRec[prefixCount] 16 字节（同 BucketRec 版式）: 前缀预测桶（1–5 字母前缀 → 词 id 列表，按加权词频降序）
  PrefixKeys, PrefixItems[prefixItemCount] u32 entryId
  PrefixHash[prefixHashSize] u32
  Symbols   UTF-8 文本，每行「符号<TAB>别名(空格分隔)<TAB>分组」
  CharPinyin UTF-8 文本，每行「单字<TAB>默认拼音」（导入无拼音词库时的兜底注音）
"""
import math
import os
import struct
import sys
import time
from collections import defaultdict

ROOT = __file__.rsplit("/Tools/", 1)[0]
TSV_PATH = ROOT + "/data/lexicon.tsv"
BIGRAM_COUNTS = ROOT + "/data/bigram_counts.bin"
CURATED_BIGRAMS = ROOT + "/data/raw/curated_bigrams.tsv"
CURATED_SYMBOLS = ROOT + "/data/raw/curated_symbols.tsv"
CHAR_BIGRAM_BIN = ROOT + "/data/char_bigram.bin"   # Tools/char_bigram.swift 生成（字符级 bigram，v4 内嵌）
OUT_PATH = ROOT + "/data/lexicon.bin"

MIN_PAIR_COUNT = int(os.environ.get("PYX_MIN_PAIR", "3"))  # 丢弃语料中出现次数 < N 的搭配（默认 3）
BUCKET_LIMIT = 48
ABBR_LIMIT = 64
ABBR_MAX_KEY = 8
PREFIX_MAX_LEN = 5        # 前缀预测：1–5 个字母的未完成拼音
PREFIX_LIMIT = 24         # 每个前缀最多保留的预测词数

# 与 Sources/PinyinEngine/Lexicon.swift 的 abbrSpokenBoost 保持一致（简拼排序加权）
ABBR_BOOST = {
    "谢谢": 200, "你好": 40, "哈哈": 8, "晚安": 80,
    "早上好": 200, "不客气": 500, "没关系": 20, "没问题": 500,
}

HDR_FMT = "<8s" + "I" * 14 + "dd" + "I" * 4 + "Q" * 14
HDR_SIZE = 400


def fnv1a64(data: bytes) -> int:
    h = 0xCBF29CE484222325
    for b in data:
        h ^= b
        h = (h * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return h


def main():
    t0 = time.time()

    # ---------- 1. 读词库 ----------
    entries = []  # (word, pinyin, freq)
    with open(TSV_PATH, encoding="utf-8") as f:
        for line in f:
            parts = line.rstrip("\n").split("\t")
            if len(parts) != 3:
                continue
            w, py, fs = parts
            try:
                fr = float(fs)
            except ValueError:
                continue
            if not (fr > 0):
                continue
            if not py.replace("'", ""):
                continue
            entries.append((w, py, fr))
    total_freq = sum(fr for _, _, fr in entries)
    max_freq = max(fr for _, _, fr in entries)
    word_set = set(w for w, _, _ in entries)
    print(f"词库: {len(entries)} 条, 总词频 {total_freq:.0f}, 最大 {max_freq:.0f}")

    # ---------- 2. bigram ----------
    pairs = {}       # (w1,w2) -> count
    prev_total = {}  # w1 -> count
    n_skip_oov = 0
    with open(BIGRAM_COUNTS, "rb") as f:
        blob = f.read()
    assert blob[:8] == b"PYXBGC01", "bad bigram_counts magic"
    off = 8
    (nw,) = struct.unpack_from("<I", blob, off); off += 4
    bg_words = []
    for _ in range(nw):
        (l,) = struct.unpack_from("<H", blob, off); off += 2
        bg_words.append(blob[off:off + l].decode("utf-8")); off += l
    (np_,) = struct.unpack_from("<I", blob, off); off += 4
    for _ in range(np_):
        a, b, c, pt = struct.unpack_from("<IIII", blob, off); off += 16
        w1 = bg_words[a]; w2 = bg_words[b]
        if w1 not in word_set or w2 not in word_set:
            n_skip_oov += 1
            continue
        pairs[(w1, w2)] = c
        prev_total[w1] = pt
    print(f"语料 bigram: 词 {nw}, 词对 {np_}, 词库外跳过 {n_skip_oov}")

    n_cur = 0
    try:
        with open(CURATED_BIGRAMS, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#"):
                    continue
                parts = line.split("\t")
                if len(parts) < 3:
                    continue
                w1, w2, ws = parts[0], parts[1], parts[2]
                try:
                    wt = int(float(ws))
                except ValueError:
                    continue
                if w1 not in word_set or w2 not in word_set:
                    print(f"  [curated] 跳过词库外搭配: {w1}+{w2}")
                    continue
                if wt <= 0:
                    continue
                pairs[(w1, w2)] = pairs.get((w1, w2), 0) + wt
                prev_total[w1] = prev_total.get(w1, 0) + wt
                n_cur += 1
    except FileNotFoundError:
        pass
    print(f"人工搭配: {n_cur} 条")

    kept = {k: v for k, v in pairs.items() if v >= MIN_PAIR_COUNT}
    del pairs
    print(f"保留 bigram 词对: {len(kept)} (阈值 >= {MIN_PAIR_COUNT})")

    bg_vocab = sorted(set(w for k in kept for w in k))
    wid = {w: i for i, w in enumerate(bg_vocab)}
    V = len(bg_vocab)
    P = len(kept)
    by_prev = [[] for _ in range(V)]
    for (w1, w2), c in kept.items():
        p = wid[w1]; n = wid[w2]
        by_prev[p].append((n, c))
    row_off = [0] * (V + 1)
    next_ids = []
    pair_counts_out = []
    row_totals = [0] * V
    miss = 0
    for p in range(V):
        row_off[p] = len(next_ids)
        row = by_prev[p]
        row.sort()
        tot = prev_total.get(bg_vocab[p], 0)
        if tot <= 0 or tot > 0xFFFFFFFF:
            tot = max(1, sum(c for _, c in row))
            miss += 1
        row_totals[p] = tot
        for n, c in row:
            next_ids.append(n)
            pair_counts_out.append(min(c, 0xFFFFFFFF))
    row_off[V] = len(next_ids)
    del by_prev, kept
    print(f"bigram 词表 {V}, 词对 {P}, 行偏移 {len(row_off)}, 行总计修正 {miss}, {time.time() - t0:.1f}s")

    # ---------- 3. 条目 + blob ----------
    entry_recs = bytearray()
    blob_parts = []
    blob_len = 0
    word_off = {}
    py_off_cache = {}
    word_off_cache = {}
    for (w, py, fr) in entries:
        wb = w.encode("utf-8")
        pb = py.encode("utf-8")
        wo = word_off_cache.get(w)
        if wo is None:
            wo = blob_len
            word_off_cache[w] = wo
            blob_parts.append(wb)
            blob_len += len(wb)
        po = py_off_cache.get(py)
        if po is None:
            po = blob_len
            py_off_cache[py] = po
            blob_parts.append(pb)
            blob_len += len(pb)
        entry_recs += struct.pack("<IIHHfi", wo, po, len(wb), len(pb), fr, wid.get(w, -1))
    blob_bytes = b"".join(blob_parts)
    assert blob_len == len(blob_bytes)

    # ---------- 4. 拼音桶 ----------
    bucket_map = defaultdict(list)  # key -> [(freq, entryId)]
    for i, (w, py, fr) in enumerate(entries):
        bucket_map[py.replace("'", "")].append((fr, i))

    bucket_keys = bytearray()
    bucket_key_off = {}
    bucket_recs = bytearray()
    bucket_items = []
    syllables = set()
    max_key_len = 0
    max_chars = 0
    max_syl_len = 0
    for key, lst in bucket_map.items():
        kb = key.encode("utf-8")
        lst.sort(key=lambda t: (-t[0], t[1]))
        limited = lst[:BUCKET_LIMIT]
        is_syl = any(len(entries[i][0]) == 1 for _, i in lst)
        if is_syl:
            if key not in syllables:
                syllables.add(key)
                max_syl_len = max(max_syl_len, len(key))
        off_key = bucket_key_off.get(key)
        if off_key is None:
            off_key = len(bucket_keys)
            bucket_key_off[key] = off_key
            bucket_keys += kb
        start = len(bucket_items)
        for _, i in limited:
            bucket_items.append(i)
            max_chars = max(max_chars, len(entries[i][0]))
        if is_syl:
            pass
        max_key_len = max(max_key_len, len(key))
        flags = 1 if is_syl else 0
        bucket_recs += struct.pack("<IHBBIHH", off_key, len(kb), flags, 0, start, len(limited), 0)
    bucket_count = len(bucket_map)
    print(f"拼音桶 {bucket_count}, 桶内条目 {len(bucket_items)}, 音节 {len(syllables)}, key blob {len(bucket_keys)}")

    # 哈希表
    hash_size = 1
    while hash_size < bucket_count * 2:
        hash_size <<= 1
    table = [0] * hash_size
    mask = hash_size - 1
    for bi, key in enumerate(bucket_map.keys()):
        # 插入顺序须与 bucket_recs 一致：dict 保序
        slot = fnv1a64(key.encode("utf-8")) & mask
        while table[slot] != 0:
            slot = (slot + 1) & mask
        table[slot] = bi + 1
    hash_bytes = struct.pack("<%dI" % hash_size, *table)

    # ---------- 5. 简拼桶 ----------
    abbr_map = defaultdict(list)
    for i, (w, py, fr) in enumerate(entries):
        if len(w) < 2:
            continue
        syl = py.split("'")
        if len(syl) != len(w) or len(syl) < 2:
            continue
        ok = True
        key_chars = []
        for s in syl:
            if not s or not s[0].isascii() or not s[0].isalpha():
                ok = False
                break
            key_chars.append(s[0])
        if not ok:
            continue
        key = "".join(key_chars)
        if len(key) > ABBR_MAX_KEY:
            continue
        abbr_map[key].append((fr * ABBR_BOOST.get(w, 1), i))
    abbr_keys = bytearray()
    abbr_key_off = {}
    abbr_recs = bytearray()
    abbr_items = []
    max_abbr_len = 0
    for key, lst in abbr_map.items():
        lst.sort(key=lambda t: (-t[0], t[1]))
        seen = set()
        chosen = []
        for _, i in lst:
            w = entries[i][0]
            if w in seen:
                continue
            seen.add(w)
            chosen.append(i)
            if len(chosen) >= ABBR_LIMIT:
                break
        kb = key.encode("utf-8")
        off_key = abbr_key_off.get(key)
        if off_key is None:
            off_key = len(abbr_keys)
            abbr_key_off[key] = off_key
            abbr_keys += kb
        start = len(abbr_items)
        abbr_items.extend(chosen)
        max_abbr_len = max(max_abbr_len, len(key))
        abbr_recs += struct.pack("<IHBBIHH", off_key, len(kb), 0, 0, start, len(chosen), 0)
    abbr_count = len(abbr_map)
    # 简拼哈希表（与全拼桶分开）
    abbr_hash_size = 1
    while abbr_hash_size < abbr_count * 2:
        abbr_hash_size <<= 1
    abbr_table = [0] * abbr_hash_size
    amask = abbr_hash_size - 1
    for bi, key in enumerate(abbr_map.keys()):
        slot = fnv1a64(key.encode("utf-8")) & amask
        while abbr_table[slot] != 0:
            slot = (slot + 1) & amask
        abbr_table[slot] = bi + 1
    abbr_hash_bytes = struct.pack("<%dI" % abbr_hash_size, *abbr_table)
    print(f"简拼桶 {abbr_count}, 条目 {len(abbr_items)}, 最长 {max_abbr_len}, {time.time() - t0:.1f}s")

    # ---------- 5b. 前缀预测桶（未完成拼音：n → 你好/你/年…，nih → 你好） ----------
    # 每个前缀收集所有以它开头的词，按"词频 × 口语加权（与简拼一致）"取前 PREFIX_LIMIT 个。
    prefix_map = defaultdict(dict)  # key -> {word: (score, entryId)}
    for i, (w, py, fr) in enumerate(entries):
        key = py.replace("'", "")
        score = fr * ABBR_BOOST.get(w, 1)
        for L in range(1, min(PREFIX_MAX_LEN, len(key)) + 1):
            p = key[:L]
            d = prefix_map[p]
            old = d.get(w)
            if old is None or score > old[0]:
                d[w] = (score, i)
    prefix_keys = bytearray()
    prefix_key_off = {}
    prefix_recs = bytearray()
    prefix_items = []
    prefix_keys_order = []
    for key, d in prefix_map.items():
        ranked = sorted(d.values(), key=lambda t: (-t[0], t[1]))[:PREFIX_LIMIT]
        kb = key.encode("utf-8")
        off_key = prefix_key_off.get(key)
        if off_key is None:
            off_key = len(prefix_keys)
            prefix_key_off[key] = off_key
            prefix_keys += kb
        start = len(prefix_items)
        prefix_items.extend(t[1] for t in ranked)
        prefix_keys_order.append(key)
        prefix_recs += struct.pack("<IHBBIHH", off_key, len(kb), 0, 0, start, len(ranked), 0)
    prefix_count = len(prefix_keys_order)
    prefix_hash_size = 1
    while prefix_hash_size < prefix_count * 2:
        prefix_hash_size <<= 1
    prefix_table = [0] * prefix_hash_size
    pmask = prefix_hash_size - 1
    for bi, key in enumerate(prefix_keys_order):
        slot = fnv1a64(key.encode("utf-8")) & pmask
        while prefix_table[slot] != 0:
            slot = (slot + 1) & pmask
        prefix_table[slot] = bi + 1
    prefix_hash_bytes = struct.pack("<%dI" % prefix_hash_size, *prefix_table)
    print(f"前缀预测桶 {prefix_count}, 条目 {len(prefix_items)}, {time.time() - t0:.1f}s")

    # ---------- 5c. 符号表（v 模式） ----------
    sym_lines = []
    sym_seen = set()
    try:
        with open(CURATED_SYMBOLS, encoding="utf-8") as f:
            for line in f:
                line = line.rstrip("\n")
                if not line.strip() or line.lstrip().startswith("#"):
                    continue
                parts = line.split("\t")
                if len(parts) != 3 or not parts[0] or not parts[1].strip():
                    continue
                if parts[0] in sym_seen:  # 同一个符号只保留首次出现（常用分组里的）
                    continue
                sym_seen.add(parts[0])
                sym_lines.append("\t".join([parts[0], " ".join(parts[1].split()), parts[2].strip()]))
    except FileNotFoundError:
        pass
    symbols_bytes = ("\n".join(sym_lines) + ("\n" if sym_lines else "")).encode("utf-8")
    print(f"符号表 {len(sym_lines)} 个, {len(symbols_bytes)} 字节")

    # ---------- 5d. 单字默认拼音（导入无拼音词库时兜底注音） ----------
    char_best = {}
    for (w, py, fr) in entries:
        if len(w) != 1:
            continue
        if not (0x4E00 <= ord(w) <= 0x9FFF):
            continue
        old = char_best.get(w)
        if old is None or fr > old[0]:
            char_best[w] = (fr, py.replace("'", ""))
    cp_lines = [f"{w}\t{p}" for w, (_, p) in sorted(char_best.items(), key=lambda kv: kv[0])]
    char_py_bytes = ("\n".join(cp_lines) + ("\n" if cp_lines else "")).encode("utf-8")
    print(f"单字默认拼音 {len(cp_lines)} 字, {len(char_py_bytes)} 字节")

    # ---------- 6. 拼装 ----------
    sec = []

    def add(data: bytes) -> int:
        # 8 字节对齐
        pad = (-len(data)) % 8
        pos_cur = HDR_SIZE + sum(len(x) for x in sec)
        sec.append(data)
        if pad:
            sec.append(b"\x00" * pad)
        return pos_cur

    off_entry_recs = add(bytes(entry_recs))
    off_blob = add(blob_bytes)
    off_bucket_recs = add(bytes(bucket_recs))
    off_hash = add(hash_bytes)
    off_bucket_keys = add(bytes(bucket_keys))
    off_bucket_items = add(struct.pack("<%dI" % len(bucket_items), *bucket_items))
    off_abbr_recs = add(bytes(abbr_recs))
    off_abbr_keys = add(bytes(abbr_keys))
    off_abbr_items = add(struct.pack("<%dI" % len(abbr_items), *abbr_items))
    off_row_off = add(struct.pack("<%dI" % len(row_off), *row_off))
    off_next_ids = add(struct.pack("<%dI" % len(next_ids), *next_ids))
    off_pair_counts = add(struct.pack("<%dI" % len(pair_counts_out), *pair_counts_out))
    off_row_totals = add(struct.pack("<%dI" % len(row_totals), *row_totals))
    off_abbr_hash = add(abbr_hash_bytes)
    # ---- v3 扩展段 ----
    off_prefix_recs = add(bytes(prefix_recs))
    off_prefix_keys = add(bytes(prefix_keys))
    off_prefix_items = add(struct.pack("<%dI" % len(prefix_items), *prefix_items))
    off_prefix_hash = add(prefix_hash_bytes)
    off_symbols = add(symbols_bytes)
    off_char_py = add(char_py_bytes)
    # ---- v4 扩展段：字符级 bigram blob ----
    char_blob = b""
    char_k = 0
    char_v = 0
    if os.path.exists(CHAR_BIGRAM_BIN):
        with open(CHAR_BIGRAM_BIN, "rb") as f:
            char_blob = f.read()
        if char_blob[:8] != b"PYXCBG02":
            raise SystemExit("data/char_bigram.bin magic 不对，先跑 Tools/char_bigram.swift")
        char_v, char_k = struct.unpack_from("<II", char_blob, 8)
        print(f"字符 bigram: V={char_v}, K={char_k}, {len(char_blob) / 1048576:.2f} MB")
    off_char_blob = add(char_blob) if char_blob else 0

    header = struct.pack(
        HDR_FMT,
        b"PYLXLB02",
        4,                 # version（4 = v3 + 内嵌字符级 bigram blob；布局向后兼容）
        1,                 # flags: hasBigram
        len(entries),
        len(blob_bytes),
        bucket_count,
        len(bucket_items),
        hash_size,
        len(syllables),
        abbr_count,
        len(abbr_items),
        max_key_len,
        max_chars,
        max_syl_len,
        max_abbr_len,
        total_freq,
        max_freq,
        V,
        P,
        abbr_hash_size,
        0,
        off_entry_recs,
        off_blob,
        off_bucket_recs,
        off_hash,
        off_bucket_keys,
        off_bucket_items,
        off_abbr_recs,
        off_abbr_keys,
        off_abbr_items,
        off_row_off,
        off_next_ids,
        off_pair_counts,
        off_row_totals,
        off_abbr_hash,
    )
    assert len(header) == 208, len(header)
    # v3 扩展头：208..304 共 96 字节，其余补零
    ext = bytearray(96)
    struct.pack_into(
        "<QQQQQQIIIIII",
        ext, 0,
        off_prefix_recs, off_prefix_keys, off_prefix_items, off_prefix_hash,
        off_symbols, off_char_py,
        prefix_count, prefix_hash_size, len(prefix_items), 0,
        len(symbols_bytes), len(char_py_bytes),
    )
    header += bytes(ext)
    # v4 扩展头：304..400 共 96 字节，前 24 字节放字符 bigram blob 的偏移/长度/K/V
    ext2 = bytearray(96)
    struct.pack_into("<QQII", ext2, 0, off_char_blob, len(char_blob), char_k, char_v)
    header += bytes(ext2)
    assert len(header) == HDR_SIZE, len(header)
    out = header + b"".join(sec)
    with open(OUT_PATH, "wb") as f:
        f.write(out)
    print(f"写出 {OUT_PATH}: {len(out) / 1048576:.2f} MB, 总耗时 {time.time() - t0:.1f}s")


if __name__ == "__main__":
    main()
