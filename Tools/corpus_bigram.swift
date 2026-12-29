import Foundation

// 语料 → 词级 bigram 统计（开发期构建工具，不随 App 发布）
// 用法：swiftc -O Tools/corpus_bigram.swift -o .build/corpus_bigram
//       .build/corpus_bigram --lexicon data/lexicon.tsv --penalty 2.0 \
//           --corpus data/raw/new/corpus/opensubtitles_zh_cn.txt \
//           --out data/bigram_counts.bin [--max-lines N]
//
// 分词方式：用「本词库 + 与解码器一致的打分（log(freq) - wordPenalty）」做 Viterbi 切分，
// 保证语料切出来的词序列与输入法解码路径同分布；切出的每个词都是词库词条。
// 只统计相邻两个词都为词库词的 bigram；标点/数字/英文/未知字切断上下文。
//
// 输出二进制（小端）：
//   magic "PYXBGC01" (8)
//   u32 wordCount; [u16 len, utf8 bytes]...
//   u32 pairCount; [u32 prevId, u32 nextId, u32 count, u32 prevTotal]...
// prevTotal 为该前词在完整统计（含未输出低频对）里的总出现次数。

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write((msg + "\n").data(using: .utf8)!)
    exit(1)
}

var lexiconPath = "data/lexicon.tsv"
var corpusPaths: [String] = []
var outPath = "data/bigram_counts.bin"
var penalty = 2.0
var maxLines = Int.max
var minOutCount = 2

var ai = 1
let args = CommandLine.arguments
while ai < args.count {
    switch args[ai] {
    case "--lexicon": lexiconPath = args[ai + 1]; ai += 2
    case "--corpus": corpusPaths.append(args[ai + 1]); ai += 2
    case "--out": outPath = args[ai + 1]; ai += 2
    case "--penalty": penalty = Double(args[ai + 1]) ?? 2.0; ai += 2
    case "--max-lines": maxLines = Int(args[ai + 1]) ?? Int.max; ai += 2
    case "--min-count": minOutCount = Int(args[ai + 1]) ?? 2; ai += 2
    default: fail("unknown arg \(args[ai])")
    }
}

let t0 = Date()

// ---------- 1. 读取词库，建字符 trie ----------
let lexData = try Data(contentsOf: URL(fileURLWithPath: lexiconPath), options: .mappedIfSafe)
var edge: [UInt64: Int32] = [:]
edge.reserveCapacity(1_600_000)
var nodeFreq: [Double] = [0]
var nodeLog: [Double] = [-Double.infinity]
var nodeWordId: [Int32] = [-1]
var wordList: [String] = []
var wordFreq: [Double] = []
var wordToId: [String: Int32] = [:]

func isCJK(_ s: UInt32) -> Bool {
    (s >= 0x4E00 && s <= 0x9FFF) || (s >= 0x3400 && s <= 0x4DBF) || (s >= 0xF900 && s <= 0xFAFF)
}

var maxWordLen = 1
var totalFrequency = 0.0

func addWord(_ word: String, _ f: Double) {
    var sc: [UInt32] = []
    for u in word.unicodeScalars {
        guard isCJK(u.value) else { return }
        sc.append(u.value)
    }
    guard !sc.isEmpty, sc.count <= 12 else { return }
    maxWordLen = max(maxWordLen, sc.count)
    var node: Int32 = 0
    for s in sc {
        let key = (UInt64(UInt32(bitPattern: node)) << 24) | UInt64(s)
        if let child = edge[key] {
            node = child
        } else {
            let child = Int32(nodeFreq.count)
            nodeFreq.append(0)
            nodeLog.append(-Double.infinity)
            nodeWordId.append(-1)
            edge[key] = child
            node = child
        }
    }
    let ni = Int(node)
    if nodeWordId[ni] >= 0 {
        // 同词多读音（多行）：取最大词频
        if f > wordFreq[Int(nodeWordId[ni])] {
            wordFreq[Int(nodeWordId[ni])] = f
            nodeFreq[ni] = f
            nodeLog[ni] = log(f)
        }
    } else {
        let id = Int32(wordList.count)
        wordList.append(word)
        wordFreq.append(f)
        wordToId[word] = id
        nodeWordId[ni] = id
        nodeFreq[ni] = f
        nodeLog[ni] = log(f)
    }
}

var lineStart = lexData.startIndex
let lexEnd = lexData.endIndex
var nl = UInt8(10)
lexData.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
    let p = raw.bindMemory(to: UInt8.self)
    let n = raw.count
    var i = 0
    var lineBuf = [UInt8]()
    lineBuf.reserveCapacity(128)
    while i <= n {
        if i == n || p[i] == nl {
            if !lineBuf.isEmpty {
                // word \t pinyin \t freq
                var t1 = -1, t2 = -1
                for k in 0..<lineBuf.count {
                    if lineBuf[k] == 9 {
                        if t1 < 0 { t1 = k } else { t2 = k; break }
                    }
                }
                if t1 > 0 && t2 > t1 {
                    let word = String(decoding: lineBuf[0..<t1], as: UTF8.self)
                    let freqStr = String(decoding: lineBuf[(t2 + 1)...], as: UTF8.self)
                    if let f = Double(freqStr), f > 0 {
                        totalFrequency += f
                        addWord(word, f)
                    }
                }
                lineBuf.removeAll(keepingCapacity: true)
            }
            i += 1
            continue
        }
        lineBuf.append(p[i])
        i += 1
    }
    _ = lineStart
    _ = lexEnd
}

let logTotal = log(max(totalFrequency, 1))
FileHandle.standardError.write("词库: \(wordList.count) 词 / \(nodeFreq.count) trie 节点 / 最长 \(maxWordLen) 字 / 总词频 \(String(format: "%.3e", totalFrequency)), \(String(format: "%.1f", Date().timeIntervalSince(t0)))s\n".data(using: .utf8)!)

// ---------- 2. 扫描语料 ----------
var pairCounts: [UInt64: Int32] = [:]
pairCounts.reserveCapacity(4_000_000)

// 复用的 DP 缓冲
var best: [Double] = []
var prevPos: [Int32] = []
var prevWord: [Int32] = []
var run: [UInt32] = []
var runStartCap = 1024

var lineCount = 0
var tokenCount = 0
var wordTokenCount = 0
var unknownCharCount = 0

@inline(__always)
func processRun() {
    let n = run.count
    if n == 0 { return }
    if best.count < n + 1 {
        best = [Double](repeating: 0, count: n + 1)
        prevPos = [Int32](repeating: 0, count: n + 1)
        prevWord = [Int32](repeating: -1, count: n + 1)
    }
    best.withUnsafeMutableBufferPointer { bp in
        prevPos.withUnsafeMutableBufferPointer { pp in
            prevWord.withUnsafeMutableBufferPointer { pw in
                bp[0] = 0
                pp[0] = -1
                pw[0] = -1
                for k in 1...n { bp[k] = -Double.infinity }
                run.withUnsafeBufferPointer { rp in
                    for i in 0..<n {
                        let bi = bp[i]
                        if bi == -Double.infinity { continue }
                        var node: Int32 = 0
                        let maxJ = min(n, i + maxWordLen)
                        var j = i
                        var matchedAny = false
                        while j < maxJ {
                            let key = (UInt64(UInt32(bitPattern: node)) << 24) | UInt64(rp[j])
                            guard let child = edge[key] else { break }
                            node = child
                            matchedAny = true
                            let lf = nodeLog[Int(node)]
                            if lf > -Double.infinity {
                                let score = bi + lf - logTotal - penalty
                                if score > bp[j + 1] {
                                    bp[j + 1] = score
                                    pp[j + 1] = Int32(i)
                                    pw[j + 1] = nodeWordId[Int(node)]
                                }
                            }
                            j += 1
                        }
                        if !matchedAny {
                            // 词库完全没有这个字：视为一个未知词（切断上下文）
                            let score = bi - 60
                            if score > bp[i + 1] {
                                bp[i + 1] = score
                                pp[i + 1] = Int32(i)
                                pw[i + 1] = -1
                            }
                        }
                    }
                }
                // 回溯
                var idx = n
                var ids: [Int32] = []
                ids.reserveCapacity(n / 2 + 1)
                while idx > 0 {
                    let w = pw[idx]
                    if w >= 0 { ids.append(w) } else { ids.append(-1) }
                    let p = Int(pp[idx])
                    if p == idx { break } // 保险
                    idx = p
                }
                ids.reverse()
                tokenCount += ids.count
                var prev: Int32 = -1
                for cur in ids {
                    if cur < 0 {
                        prev = -1
                        unknownCharCount += 1
                        continue
                    }
                    wordTokenCount += 1
                    if prev >= 0 {
                        let key = (UInt64(UInt32(bitPattern: prev)) << 32) | UInt64(UInt32(bitPattern: cur))
                        pairCounts[key, default: 0] += 1
                    }
                    prev = cur
                }
            }
        }
    }
    run.removeAll(keepingCapacity: true)
}

let chunkSize = 8 << 20
for cpath in corpusPaths {
    guard let fh = FileHandle(forReadingAtPath: cpath) else { fail("无法打开语料 \(cpath)") }
    let ct0 = Date()
    while true {
        let data = fh.readData(ofLength: chunkSize)
        if data.isEmpty { break }
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let p = raw.bindMemory(to: UInt8.self)
            let n = raw.count
            var i = 0
            while i < n {
                let b = p[i]
                if b == 10 { // '\n'
                    processRun()
                    lineCount += 1
                    i += 1
                    if lineCount >= maxLines { return }
                    continue
                }
                if b < 0x80 { // ASCII：边界
                    if !run.isEmpty { processRun() }
                    i += 1
                    continue
                }
                // 解码 UTF-8
                var scalar: UInt32 = 0
                var len = 1
                if b & 0xF0 == 0xE0 && i + 2 < n {
                    scalar = (UInt32(b & 0x0F) << 12) | (UInt32(p[i + 1] & 0x3F) << 6) | UInt32(p[i + 2] & 0x3F)
                    len = 3
                } else if b & 0xE0 == 0xC0 && i + 1 < n {
                    scalar = (UInt32(b & 0x1F) << 6) | UInt32(p[i + 1] & 0x3F)
                    len = 2
                } else if b & 0xF8 == 0xF0 && i + 3 < n {
                    scalar = (UInt32(b & 0x07) << 18) | (UInt32(p[i + 1] & 0x3F) << 12) | (UInt32(p[i + 2] & 0x3F) << 6) | UInt32(p[i + 3] & 0x3F)
                    len = 4
                } else {
                    if !run.isEmpty { processRun() }
                    i += 1
                    continue
                }
                if isCJK(scalar) {
                    run.append(scalar)
                } else {
                    if !run.isEmpty { processRun() }
                }
                i += len
            }
        }
        let el = Date().timeIntervalSince(ct0)
        FileHandle.standardError.write(String(format: "  已处理 %d 行 / 词对 %d 种 / %.0fs\n", lineCount, pairCounts.count, el).data(using: .utf8)!)
    }
    fh.closeFile()
}
processRun()

let scanEnd = Date()
FileHandle.standardError.write(String(format: "扫描完成: %d 行, 词 %d, 未知字 %d, 词对种类(含1次) %d, 耗时 %.1fs\n",
    lineCount, wordTokenCount, unknownCharCount, pairCounts.count, scanEnd.timeIntervalSince(t0)).data(using: .utf8)!)

// ---------- 3. 统计 & 输出 ----------
// 每个前词的总次数（完整统计）
var prevTotal: [UInt32: UInt64] = [:]
prevTotal.reserveCapacity(400_000)
for (k, c) in pairCounts {
    let prev = UInt32(k >> 32)
    prevTotal[prev, default: 0] += UInt64(c)
}

// 直方图
var h2 = 0, h3 = 0, h5 = 0, h10 = 0, h50 = 0
for (_, c) in pairCounts {
    if c >= 2 { h2 += 1 }
    if c >= 3 { h3 += 1 }
    if c >= 5 { h5 += 1 }
    if c >= 10 { h10 += 1 }
    if c >= 50 { h50 += 1 }
}
FileHandle.standardError.write("词对分布: >=2: \(h2), >=3: \(h3), >=5: \(h5), >=10: \(h10), >=50: \(h50)\n".data(using: .utf8)!)

// 收集要输出的词对
var rows: [(UInt64, UInt32, UInt32)] = [] // (key, count, prevTotal)
rows.reserveCapacity(h2)
var usedPrev = [Bool](repeating: false, count: wordList.count)
for (k, c) in pairCounts where Int(c) >= minOutCount {
    let prev = UInt32(k >> 32)
    let next = UInt32(k & 0xFFFF_FFFF)
    rows.append((k, UInt32(c), UInt32(truncatingIfNeeded: prevTotal[prev] ?? 0)))
    usedPrev[Int(prev)] = true
    _ = next
}
// 仅保留实际出现在词对里的词做词表，重映射 id
var remap = [Int32](repeating: -1, count: wordList.count)
var outWords: [String] = []
for id in 0..<wordList.count where usedPrev[id] {
    remap[id] = Int32(outWords.count)
    outWords.append(wordList[id])
}
// 注意：next 词也需要入词表
for (k, _, _) in rows {
    let next = Int(UInt32(k & 0xFFFF_FFFF))
    if remap[next] < 0 {
        remap[next] = Int32(outWords.count)
        outWords.append(wordList[next])
    }
}
for (k, _, _) in rows {
    let prev = Int(UInt32(k >> 32))
    if remap[prev] < 0 {
        remap[prev] = Int32(outWords.count)
        outWords.append(wordList[prev])
    }
}

// 排序（按 prevId, nextId 便于检查）——直接按 key 排序
rows.sort { $0.0 < $1.0 }

var out = Data()
out.reserveCapacity(outWords.count * 8 + rows.count * 16 + 16)
out.append(contentsOf: Array("PYXBGC01".utf8))
func appendU32(_ v: UInt32) {
    var x = v.littleEndian
    withUnsafeBytes(of: &x) { out.append(contentsOf: $0) }
}
func appendU16(_ v: UInt16) {
    var x = v.littleEndian
    withUnsafeBytes(of: &x) { out.append(contentsOf: $0) }
}
appendU32(UInt32(outWords.count))
for w in outWords {
    let b = Array(w.utf8)
    appendU16(UInt16(b.count))
    out.append(contentsOf: b)
}
appendU32(UInt32(rows.count))
for (k, c, pt) in rows {
    let prev = UInt32(k >> 32)
    let next = UInt32(k & 0xFFFF_FFFF)
    appendU32(UInt32(bitPattern: remap[Int(prev)]))
    appendU32(UInt32(bitPattern: remap[Int(next)]))
    appendU32(c)
    appendU32(pt)
}
try out.write(to: URL(fileURLWithPath: outPath), options: .atomic)

// 打印一个样例
FileHandle.standardError.write(String(format: "写出 %@: %d 词, %d 词对, %.1f MB, 总耗时 %.1fs\n",
    outPath, outWords.count, rows.count, Double(out.count) / 1_048_576.0, Date().timeIntervalSince(t0)).data(using: .utf8)!)
