import Foundation

/// 词级 bigram 语言模型（随 data/lexicon.bin 一起打包，由 Lexicon 解析后持有）。
/// 存储为 CSR：每个前词一行，行内按 nextId 升序；每对记录语料出现次数 count 与前词总次数 rowTotal。
///
/// 打分（与 PinyinDecoder 配合）：
///   λ_eff = λ · c / (c + κ)        —— 证据越少越依赖一元模型（c 为该搭配出现次数）
///   P(w|prev) = λ_eff · c/t + (1-λ_eff) · P_uni(w)
/// 未出现过的搭配直接退回一元概率 P_uni(w)，不额外惩罚（避免冷门词/新词被高频搭配挤掉）。
public final class BigramModel: Sendable {
    public let vocabCount: Int
    public let pairCount: Int
    private let rowOffsets: [UInt32]   // 长度 vocabCount + 1
    private let nextIds: [UInt32]      // 长度 pairCount
    private let counts: [UInt32]       // 长度 pairCount：c(prev, next)
    private let rowTotals: [UInt32]    // 长度 vocabCount：c(prev)

    /// 行内线性扫描阈值：短行直接扫，长行二分
    private static let linearScanLimit = 12

    public init(rowOffsets: [UInt32], nextIds: [UInt32], counts: [UInt32], rowTotals: [UInt32]) {
        self.vocabCount = max(0, rowOffsets.count - 1)
        self.pairCount = nextIds.count
        self.rowOffsets = rowOffsets
        self.nextIds = nextIds
        self.counts = counts
        self.rowTotals = rowTotals
    }

    /// 查询 (prev, next) 的搭配计数与前词总次数；没有该搭配（或 id 非法）返回 nil。
    @inline(__always)
    public func lookup(prev: Int32, next: Int32) -> (count: UInt32, total: UInt32)? {
        guard prev >= 0, next >= 0 else { return nil }
        let p = Int(prev)
        guard p < vocabCount else { return nil }
        let start = Int(rowOffsets[p])
        let end = Int(rowOffsets[p + 1])
        guard start < end else { return nil }
        let target = UInt32(next)
        if end - start <= Self.linearScanLimit {
            for k in start..<end {
                let v = nextIds[k]
                if v == target { return (counts[k], rowTotals[p]) }
                if v > target { return nil }
            }
            return nil
        }
        var lo = start
        var hi = end - 1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            let v = nextIds[mid]
            if v == target { return (counts[mid], rowTotals[p]) }
            if v < target { lo = mid + 1 } else { hi = mid - 1 }
        }
        return nil
    }
}
