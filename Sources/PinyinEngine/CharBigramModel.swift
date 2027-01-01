import Foundation

/// 字符级 bigram 模型（随 lexicon.bin v4 内嵌）。
/// 用于整句候选的重排：词级 bigram 对「正在|喝」「是|去」「比|你的」这类跨词/单字搭配
/// 覆盖有限，字符级 bigram 补足局部搭配信号。
///
/// 存储格式（见 Tools/char_bigram.swift 与 Tools/pack_lexicon.py）：
///   magic "PYXCBG02" (8)
///   u32 V（字符数）, u32 K（每行槽位数）
///   u16 chars[V]（BMP 码元，升序）
///   f32 backoffLog[V]（log((1-λ)·P_uni(c))，未命中 top-K 时的回退）
///   rows: (V+1) 行 × K 槽；每槽 u16 nextId + f32 logP；nextId 0..V-1，空槽 0xFFFF；
///         行 0..V-1 对应 chars[i] 的后继分布，行 V 为 BOS（句首）。
/// 打分：score(text) = log P(c0 | BOS) + Σ log P(ci | c(i-1))，未命中回退 backoffLog。
public final class CharBigramModel: Sendable {
    public let charCount: Int
    public let topK: Int
    private let chars: [UInt16]
    private let backoff: [Float]
    private let nextIds: [UInt16]
    private let logPs: [Float]

    public init?(data: Data) {
        guard data.count >= 16 else { return nil }
        var ok = false
        var v = 0, k = 0
        var chars: [UInt16] = []
        var backoff: [Float] = []
        var nextIds: [UInt16] = []
        var logPs: [Float] = []
        data.withUnsafeBytes { raw in
            let base = raw.baseAddress!
            let magic = Array(UnsafeRawBufferPointer(start: base, count: 8))
            guard magic == Array("PYXCBG02".utf8) else { return }
            func u16(_ off: Int) -> UInt16 { UInt16(littleEndian: base.loadUnaligned(fromByteOffset: off, as: UInt16.self)) }
            func u32(_ off: Int) -> UInt32 { UInt32(littleEndian: base.loadUnaligned(fromByteOffset: off, as: UInt32.self)) }
            func f32(_ off: Int) -> Float { Float(bitPattern: UInt32(littleEndian: base.loadUnaligned(fromByteOffset: off, as: UInt32.self))) }
            v = Int(u32(8))
            k = Int(u32(12))
            guard v > 0, k > 0, v <= 65534 else { return }
            var off = 16
            let needChars = v * 2
            let needBackoff = v * 4
            let rowsBytes = (v + 1) * k * 6
            guard data.count >= off + needChars + needBackoff + rowsBytes else { return }
            chars.reserveCapacity(v)
            for i in 0..<v { chars.append(u16(off + i * 2)) }
            off += needChars
            backoff.reserveCapacity(v)
            for i in 0..<v { backoff.append(f32(off + i * 4)) }
            off += needBackoff
            let total = (v + 1) * k
            nextIds.reserveCapacity(total)
            logPs.reserveCapacity(total)
            for i in 0..<total {
                nextIds.append(u16(off + i * 6))
                logPs.append(f32(off + i * 6 + 2))
            }
            ok = true
        }
        guard ok else { return nil }
        self.charCount = v
        self.topK = k
        self.chars = chars
        self.backoff = backoff
        self.nextIds = nextIds
        self.logPs = logPs
    }

    /// 字符 → 行号（二分；不在表内返回 -1）
    @inline(__always)
    private func rowId(of scalar: UInt16) -> Int {
        var lo = 0
        var hi = charCount - 1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            let c = chars[mid]
            if c == scalar { return mid }
            if c < scalar { lo = mid + 1 } else { hi = mid - 1 }
        }
        return -1
    }

    /// 查 (prevRow, nextId) 的 logP；未命中返回 nil
    @inline(__always)
    private func lookup(prevRow: Int, nextId: Int) -> Float? {
        let start = prevRow * topK
        var lo = start
        var hi = start + topK - 1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            let nx = Int(nextIds[mid])
            if nx == nextId { return logPs[mid] }
            if nx < nextId { lo = mid + 1 } else { hi = mid - 1 }
        }
        return nil
    }

    /// 整段文本的字符 bigram 对数概率（不含句尾 EOS 项）。
    public func score(_ text: String) -> Double {
        var prevRow = charCount  // BOS 行
        var s = 0.0
        for u in text.unicodeScalars {
            guard u.value <= 0xFFFF else { continue }
            let nid = rowId(of: UInt16(u.value))
            if nid < 0 {
                // 未登录字：固定惩罚并切断上下文
                s += -20.0
                prevRow = charCount
                continue
            }
            if let lp = lookup(prevRow: prevRow, nextId: nid) {
                s += Double(lp)
            } else {
                s += Double(backoff[nid])
            }
            prevRow = nid
        }
        return s
    }
}
