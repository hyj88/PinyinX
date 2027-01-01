#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把原始语料统一转成「纯简体、一行一句、只留中文行」的文本，供 corpus_bigram.swift 统计 bigram。

为什么要做：
  - 原始语料（OpenSubtitles / Tatoeba cmn）混有 1%~45% 的繁体行，分词时繁体字要么不在词库、
    要么被当成另一个词（勤奮/勤奋、嗎/吗、妳/你），既污染 bigram 又浪费词条。
  - 本输入法只面向简体输入，繁体一律用 OpenCC t2s 归一后合并计数。

输入（data/raw/new/corpus/）：
  opensubtitles_zh_cn.txt.gz  Tatoeba cmn_sentences.tsv.bz2
  ted2020_zh_cn.txt.gz        neulab_tedtalks_zh_cn.txt.gz
输出（.build/corpus_clean/，不入库）：
  opensubtitles.txt  ted2020.txt  tedtalks.txt  cmn.txt
"""
import bz2
import gzip
import re
import sys
import time
from pathlib import Path

import opencc

ROOT = Path(__file__).resolve().parent.parent
RAW = ROOT / "data" / "raw" / "new" / "corpus"
OUT = ROOT / ".build" / "corpus_clean"
CJK_RE = re.compile(r"[\u4e00-\u9fff]")
# 字幕里大量短音效行（[音乐] / ♪ ...）不含中文，直接跳过
MIN_CJK_CHARS = 2
MAX_LINE_CHARS = 400

SOURCES = [
    ("opensubtitles_zh_cn.txt.gz", "opensubtitles.txt", "gz", None),
    ("ted2020_zh_cn.txt.gz", "ted2020.txt", "gz", None),
    ("neulab_tedtalks_zh_cn.txt.gz", "tedtalks.txt", "gz", None),
    ("cmn_sentences.tsv.bz2", "cmn.txt", "bz2", 2),
]


def open_text(path: Path, kind: str):
    if kind == "gz":
        return gzip.open(path, "rt", encoding="utf-8", errors="ignore")
    return bz2.open(path, "rt", encoding="utf-8", errors="ignore")


def clean_stream(name: str, out_name: str, kind: str, col: int | None):
    cc = opencc.OpenCC("t2s")
    src = RAW / name
    dst = OUT / out_name
    if not src.exists():
        print(f"跳过（不存在）: {src}", file=sys.stderr)
        return
    t0 = time.time()
    n_in = n_out = n_trad = 0
    with open_text(src, kind) as fin, open(dst, "w", encoding="utf-8") as fout:
        for line in fin:
            n_in += 1
            s = line.rstrip("\n")
            if col is not None:
                parts = s.split("\t")
                if len(parts) <= col:
                    continue
                s = parts[col]
            s = s.strip()
            if not s or len(s) > MAX_LINE_CHARS:
                continue
            if len(CJK_RE.findall(s)) < MIN_CJK_CHARS:
                continue
            if cc.convert(s) != s:
                n_trad += 1
                s = cc.convert(s)
            fout.write(s + "\n")
            n_out += 1
            if n_in % 1_000_000 == 0:
                print(f"  {out_name}: 读 {n_in} 行 / 写 {n_out} 行, {time.time() - t0:.0f}s", file=sys.stderr)
    mb = dst.stat().st_size / 1048576
    print(f"{out_name}: {n_in} → {n_out} 行（繁体转换 {n_trad} 行）, {mb:.1f} MB, {time.time() - t0:.0f}s")


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    for name, out_name, kind, col in SOURCES:
        clean_stream(name, out_name, kind, col)


if __name__ == "__main__":
    main()
