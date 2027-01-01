// 语料 → 字符级 bigram 模型（开发期构建工具，不随 App 发布）
// 用法：swiftc -O Tools/char_bigram.swift -o .build/char_bigram
//       .build/char_bigram --corpus .build/corpus_clean/opensubtitles.txt \
//           --corpus .build/corpus_clean/cmn.txt ... \
//           --out data/char_bigram.bin --topk 32 --lambda 0.7
//
// 目的：词级 bigram 对「正在|喝」「是|去」「比|你的」这类跨词/单字搭配覆盖有限
//      （尤其是单字动词、虚词），字符级 bigram 可以补足整句排序里的局部搭配信号。
// 做法：只统计 CJK 基本区（0x4E00–0x9FFF）相邻汉字；标点/换行/英文等非 CJK 切断上下文，
//      切断后的第一个汉字记入 BOS 行（句首分布）。
//      概率：P(c | prev) = λ · c(prev,c)/total(prev) + (1-λ) · P_uni(c)，每行只保留 top-K 后继。
//      缺省（不在 top-K）：log P = log((1-λ) · P_uni(c))  ← 即 backoffLog[c]。
// 输出（小端）data/char_bigram.bin：
//   magic "PYXCBG02" (8)
//   u32 V（字符数）, u32 K（每行槽位数）
//   u16 chars[V]（UTF-16 码元，即 BMP 汉字）
//   f32 backoffLog[V]（log((1-λ)·P_uni(c))）
//   rows: (V+1) 行 × K 槽；每槽 u16 nextId + f32 logP；nextId 0..V-1，空槽 0xFFFF；
//         行 0..V-1 对应 chars[i] 的后继分布，行 V 为 BOS（后续由 pack_lexicon.py 内嵌进 lexicon.bin）
import Foundation

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write((msg + "\n").data(using: .utf8)!)
    exit(1)
}

var corpora: [String] = []
var outPath = "data/char_bigram.bin"
var topK = 32
var lambda = 0.7
var ai = 1
let args = CommandLine.arguments
while ai < args.count {
    switch args[ai] {
    case "--corpus": corpora.append(args[ai + 1]); ai += 2
    case "--out": outPath = args[ai + 1]; ai += 2
    case "--topk": topK = Int(args[ai + 1]) ?? 32; ai += 2
    case "--lambda": lambda = Double(args[ai + 1]) ?? 0.7; ai += 2
    default: fail("unknown arg \(args[ai])")
    }
}
guard !corpora.isEmpty else { fail("no --corpus") }
let t0 = Date()

let BOS: UInt32 = 0xFFFF_FFFF
var prevScalar: UInt32 = BOS
var uni: [UInt32: UInt32] = [:]
var pairs: [UInt64: UInt32] = [:]
pairs.reserveCapacity(1 << 21)

@inline(__always)
func feed(_ scalar: UInt32) {
    if scalar >= 0x4E00 && scalar <= 0x9FFF {
        uni[scalar, default: 0] &+= 1
        let key = (UInt64(prevScalar) << 32) | UInt64(scalar)
        pairs[key, default: 0] &+= 1
        prevScalar = scalar
    } else {
        prevScalar = BOS
    }
}

// 按块读取 + 跨块残留字节
var pending: [UInt8] = []
pending.reserveCapacity(4)
let chunkSize = 8 << 20
var totalUnits: UInt64 = 0
for path in corpora {
    guard let fh = FileHandle(forReadingAtPath: path) else { fail("无法打开 \(path)") }
    let ct0 = Date()
    pending.removeAll(keepingCapacity: true)
    prevScalar = BOS
    while true {
        let data = fh.readData(ofLength: chunkSize)
        if data.isEmpty { break }
        var buf: [UInt8] = []
        if !pending.isEmpty { buf = pending; pending.removeAll(keepingCapacity: true) }
        buf.append(contentsOf: data)
        let n = buf.count
        var i = 0
        while i < n {
            let b = buf[i]
            if b < 0x80 {
                // ASCII / 换行：切断上下文
                prevScalar = BOS
                i += 1
                continue
            }
            if b & 0xE0 == 0xC0 {
                if i + 1 >= n { pending = Array(buf[i..<n]); break }
                // 2 字节字符（非 CJK 基本区）：切断
                prevScalar = BOS
                i += 2
                continue
            }
            if b & 0xF0 == 0xE0 {
                if i + 2 >= n { pending = Array(buf[i..<n]); break }
                let s = (UInt32(b & 0x0F) << 12) | (UInt32(buf[i + 1] & 0x3F) << 6) | UInt32(buf[i + 2] & 0x3F)
                feed(s)
                if s >= 0x4E00 && s <= 0x9FFF { totalUnits &+= 1 }
                i += 3
                continue
            }
            if b & 0xF8 == 0xF0 {
                if i + 3 >= n { pending = Array(buf[i..<n]); break }
                prevScalar = BOS
                i += 4
                continue
            }
            prevScalar = BOS
            i += 1
        }
    }
    fh.closeFile()
    FileHandle.standardError.write(String(format: "  %@: 累计 %lluM 汉字 / 字符 %d / 二元组 %d / %.1fs\n",
        URL(fileURLWithPath: path).lastPathComponent, totalUnits / 1_000_000, uni.count, pairs.count, Date().timeIntervalSince(ct0)).data(using: .utf8)!)
}

// ---------- 组装模型 ----------
let chars = uni.keys.sorted()
let V = chars.count
var charToId: [UInt32: Int] = Dictionary(minimumCapacity: V * 2)
for (i, c) in chars.enumerated() { charToId[c] = i }
let bosRow = V

// 按 prev 分桶（用数组 of arrays 省得排序全部 pairs）
var rows: [[(next: Int, count: UInt32)]] = [[(next: Int, count: UInt32)]](repeating: [], count: V + 1)
var rowTotals = [UInt64](repeating: 0, count: V + 1)
for (key, cnt) in pairs {
    let prevScalar = UInt32(truncatingIfNeeded: key >> 32)
    let nextScalar = UInt32(truncatingIfNeeded: key & 0xFFFF_FFFF)
    guard let nextId = charToId[nextScalar] else { continue }
    let prevId = prevScalar == BOS ? bosRow : (charToId[prevScalar] ?? -1)
    if prevId < 0 { continue }
    rows[prevId].append((nextId, cnt))
    rowTotals[prevId] += UInt64(cnt)
}

var totalUni: UInt64 = 0
for (_, c) in uni { totalUni += UInt64(c) }
let uniDenom = Double(totalUni) + 0.5 * Double(V)
var pUni = [Double](repeating: 0, count: V)
for i in 0..<V {
    pUni[i] = (Double(uni[chars[i]] ?? 0) + 0.5) / uniDenom
}
let oneMinusLambda = 1.0 - lambda

// 写 blob
var out = Data()
func appendU16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { out.append(contentsOf: $0) } }
func appendU32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { out.append(contentsOf: $0) } }
func appendF32(_ v: Float) { var x = v.bitPattern.littleEndian; withUnsafeBytes(of: &x) { out.append(contentsOf: $0) } }

out.append(contentsOf: Array("PYXCBG02".utf8))
appendU32(UInt32(V))
appendU32(UInt32(topK))
for c in chars { appendU16(UInt16(c)) }
for i in 0..<V {
    appendF32(Float(log(oneMinusLambda * pUni[i])))
}
var nonEmptyRows = 0
var keptEntries = 0
for r in 0...V {
    var row = rows[r]
    let total = Double(rowTotals[r])
    var entries: [(next: Int, logP: Float)] = []
    if !row.isEmpty && total > 0 {
        nonEmptyRows += 1
        row.sort { $0.count > $1.count }
        let take = min(topK, row.count)
        for k in 0..<take {
            let (nextId, cnt) = row[k]
            let p = lambda * (Double(cnt) / total) + oneMinusLambda * pUni[nextId]
            entries.append((nextId, Float(log(p))))
        }
        keptEntries += take
        entries.sort { $0.next < $1.next }
    }
    for k in 0..<topK {
        if k < entries.count {
            appendU16(UInt16(entries[k].next))
            appendF32(entries[k].logP)
        } else {
            appendU16(0xFFFF)
            appendF32(0)
        }
    }
}
try out.write(to: URL(fileURLWithPath: outPath), options: .atomic)
FileHandle.standardError.write(String(format: "字符 bigram: V=%d, K=%d, 非空行 %d, 保留条目 %d, 字节 %d (%.2f MB), 总耗时 %.1fs\n",
    V, topK, nonEmptyRows, keptEntries, out.count, Double(out.count) / 1_048_576.0, Date().timeIntervalSince(t0)).data(using: .utf8)!)

// 抽样校验
if let rowId = charToId[UInt32("喝".unicodeScalars.first!.value)] {
    let row = rows[rowId].sorted { $0.count > $1.count }.prefix(12)
    let desc = row.map { "\(Character(UnicodeScalar(chars[$0.next])!)):\($0.count)" }.joined(separator: " ")
    print("P(*|喝): \(desc)")
}
if let rowId = charToId[UInt32("在".unicodeScalars.first!.value)] {
    let row = rows[rowId].sorted { $0.count > $1.count }.prefix(12)
    let desc = row.map { "\(Character(UnicodeScalar(chars[$0.next])!)):\($0.count)" }.joined(separator: " ")
    print("P(*|在): \(desc)")
}
if let rowId = charToId[UInt32("比".unicodeScalars.first!.value)] {
    let row = rows[rowId].sorted { $0.count > $1.count }.prefix(12)
    let desc = row.map { "\(Character(UnicodeScalar(chars[$0.next])!)):\($0.count)" }.joined(separator: " ")
    print("P(*|比): \(desc)")
}
let bosTop = rows[bosRow].sorted { $0.count > $1.count }.prefix(12)
print("P(*|BOS): " + bosTop.map { "\(Character(UnicodeScalar(chars[$0.next])!)):\($0.count)" }.joined(separator: " "))
