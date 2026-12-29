#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 data/lexicon.tsv + data/bigram_counts.bin (+ 人工搭配表) 打成单文件 data/lexicon.bin。

运行：Tools/.venv/bin/python Tools/pack_lexicon.py
输出：data/lexicon.bin（v2 二进制，供 Sources/PinyinEngine/Lexicon.swift 直接 mmap 读取）

格式（统一小端）：
  Header 208 字节（见下方 HDR_* 常量，含 magic "PYLXLB02" 与各段 u64 偏移）
  EntryRec[entryCount]  20 字节: <IIHHfi> wordOff, pyOff, wordLen, pyLen, freq(f32), bigramId(i32)
  Blob                  word/py 的 UTF-8 字节
  BucketRec[bucketCount] 16 字节: <IHBBILH> keyOff, keyLen, flags(bit0=音节), pad, itemStart, itemCount, pad
  HashTable[hashSize]   u32（0=空，否则 bucketIndex+1；开放寻址线性探测，FNV-1a 64）
  BucketKeys            拼音键字节
  BucketItems[itemCount] u32 entryId（桶内按词频降序）
  AbbrRec[abbrBucketCount] 16 字节（同 BucketRec 版式）
  AbbrKeys, AbbrItems[abbrItemCount] u32 entryId（简拼桶，与 Lexicon.swift 的简拼规则一致）
  Bigram: rowOffsets[vocabCount+1] u32, nextIds[pairCount] u32, pairCounts[pairCount] u32, rowTotals[vocabCount] u32
"""
import math
import struct
import sys
import time
from collections import defaultdict

ROOT = __file__.rsplit("/Tools/", 1)[0]
TSV_PATH = ROOT + "/data/lexicon.tsv"
BIGRAM_COUNTS = ROOT + "/data/bigram_counts.bin"
CURATED_BIGRAMS = ROOT + "/data/raw/curated_bigrams.tsv"
OUT_PATH = ROOT + "/data/lexicon.bin"

MIN_PAIR_COUNT = 3        # 丢弃语料中出现次数 < 3 的搭配（只出现 1–2 次的搭配噪声大）
BUCKET_LIMIT = 48
ABBR_LIMIT = 64
ABBR_MAX_KEY = 8

# 与 Sources/PinyinEngine/Lexicon.swift 的 abbrSpokenBoost 保持一致（简拼排序加权）
ABBR_BOOST = {
    "谢谢": 200, "你好": 40, "哈哈": 8, "晚安": 80,
    "早上好": 200, "不客气": 500, "没关系": 20, "没问题": 500,
}

HDR_FMT = "<8s" + "I" * 14 + "dd" + "I" * 4 + "Q" * 14
HDR_SIZE = 208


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

    header = struct.pack(
        HDR_FMT,
        b"PYLXLB02",
        2,                 # version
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
    assert len(header) == HDR_SIZE, len(header)
    out = header + b"".join(sec)
    with open(OUT_PATH, "wb") as f:
        f.write(out)
    print(f"写出 {OUT_PATH}: {len(out) / 1048576:.2f} MB, 总耗时 {time.time() - t0:.1f}s")


if __name__ == "__main__":
    main()
