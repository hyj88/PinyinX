import Foundation

/// 一个候选（整句/整词/分段前缀），text 为中文结果，pinyin 为对应音节切分（带单引号）。
/// consumed 表示该候选消耗了输入串前多少个字母：
/// - consumed == raw.count：完整候选，选中后结束本次组合；
/// - consumed < raw.count：分段候选（如 yushu → 宇），选中后只上屏该段，剩余拼音继续组合。
public struct Candidate: Equatable, Sendable {
    public let text: String
    public let score: Double
    public let pinyin: String
    public let consumed: Int

    public init(text: String, score: Double, pinyin: String, consumed: Int) {
        self.text = text
        self.score = score
        self.pinyin = pinyin
        self.consumed = consumed
    }
}

/// 整句解码器：把连续拼音串按"词"切分，用 词频一元模型 + 词级 bigram 语言模型 做 Beam Search，
/// 输出完整覆盖整串输入的 N-best 中文候选；同时输出前两个音节内的"分段候选"，
/// 让用户可以先选一个字/词（如 宇），再继续选剩余拼音（shu → 叔）。
///
/// 打分：每个词的 log P(w | prev) = log( λ·P_bg(w|prev) + (1-λ)·P_uni(w) )。
/// 若词典没有 bigram 表或 prev 无 bigram 记录，则退化为纯一元 P_uni(w)；
/// 若 prev 在 bigram 词表里但该搭配从未出现，则退回一元 P_uni(w)（不惩罚）。
///
/// 匹配方式：词典里的词以"去掉单引号的拼音"为键（如 xi'an 与 xian 都是 "xian"），
/// 直接对输入串做子串匹配，因此天然兼容 "xian"（先/西安）与 "fangan"（方案/反感/发难）这类歧义。
public final class PinyinDecoder {
    private let lexicon: Lexicon
    private let logTotal: Double
    private var maxKeyLength: Int { lexicon.maxKeyLength }
    private let beamWidth: Int
    private let bigram: BigramModel?

    /// 每多一个词的额外长度奖励（0 表示纯概率；调大更倾向于长词）。
    public var perCharBonus: Double = 0.0
    /// 每个词的分段惩罚（nats）：抑制"与属/于书"这类高拼硬凑，让真词（榆树/玉树）优先。
    public var wordPenalty: Double = 2.0
    /// 单字成词的额外惩罚：避免两个高频单字拼出的组合压过真正的双字词（默认关闭，靠候选分层处理）。
    public var singleCharPenalty: Double = 0.0
    /// bigram 插值权重上限 λ：λ_eff = λ·c/(c+κ)，P(w|prev) = λ_eff·P_bg + (1-λ_eff)·P_uni；0 关闭 bigram。
    public var bigramLambda: Double = 0.9 {
        didSet { recomputeLambda() }
    }
    /// bigram 证据强度平滑系数 κ：搭配出现次数 c 越小，λ_eff 越低（越依赖一元模型）
    public var bigramKappa: Double = 2.0
    /// 前词在 bigram 词表内、但该搭配从未见过时的对数折扣（0 = 不惩罚，退回一元模型）
    public var bigramMissPenalty: Double = 0.0
    /// 字符级 bigram 重排权重（0 = 关闭）；仅对音节数 >= charBigramMinSyllables 的整句输入生效
    public var charBigramWeight: Double = 0.2
    /// 启用字符级 bigram 重排的最小音节数（短词不重排，避免常用字组合偏好压过词频）
    public var charBigramMinSyllables: Int = 4
    /// 预计算的 1 / 总词频，用于线性域一元概率 P_uni = freq × invTotal
    private let invTotal: Double
    /// 返回的完整候选最大数（引擎保留，UI 再分页）。
    public var maxCandidates: Int = 30
    /// 分段候选最大数（只覆盖前 1–2 个音节）。
    public var maxPrefixCandidates: Int = 30
    /// 分段候选最多覆盖到前几个音节。
    public var maxPrefixSyllables: Int = 2

    private var useBigram: Bool = false

    public init(lexicon: Lexicon, beamWidth: Int = 32, perCharBonus: Double = 0.0, wordPenalty: Double = 2.0) {
        self.lexicon = lexicon
        self.logTotal = log(max(lexicon.totalFrequency, 1))
        self.beamWidth = beamWidth
        self.bigram = lexicon.bigram
        self.perCharBonus = perCharBonus
        self.wordPenalty = wordPenalty
        self.invTotal = 1.0 / max(lexicon.totalFrequency, 1)
        recomputeLambda()
    }

    private func recomputeLambda() {
        let l = min(max(bigramLambda, 0), 1)
        useBigram = bigram != nil && l > 0
    }

    /// 给定前词的 bigram id 与当前词的一元概率，返回插值后的 log P(w | prev)。
    /// prev 取值约定：`-2` = 句首；`-1` = 前词不在 bigram 词表；`>= 0` = 前词的 bigram 词表 id。
    /// 平滑：λ_eff = λ·c/(c+κ)，搭配越少见越依赖一元概率；没见过的搭配直接用一元概率（不惩罚）。
    @inline(__always)
    private func interpolatedLogP(prev: Int32, next: Int32, uniLogP: Double, pUni: Double) -> Double {
        guard useBigram, prev >= 0, let bigram else { return uniLogP }
        guard let hit = bigram.lookup(prev: prev, next: next) else {
            // 前词在 bigram 词表内但该搭配从未出现：给一个可调的小折扣，让「语料里见过的搭配」比「没见过的」更有优势
            return next >= 0 ? uniLogP - bigramMissPenalty : uniLogP
        }
        let c = Double(hit.count)
        let t = Double(hit.total)
        let le = bigramLambda * c / (c + bigramKappa)
        let p = le * (c / t) + (1 - le) * pUni
        return p > 0 ? log(p) : uniLogP
    }

    private struct Partial {
        var score: Double
        var text: String
        var pinyin: String
        /// 路径里是否包含至少一个多字词（用于把"真词候选"排在纯单字硬凑前面）
        var hasWord: Bool
        /// 路径最后一个词的 bigram 词表 id（-1 表示句首或不在 bigram 词表）
        var lastBigramId: Int32
    }

    /// 输入只接受 a-z；含其他字符时返回空候选。
    public func decode(_ raw: String) -> [Candidate] {
        let bytes = Array(raw.utf8)
        let n = bytes.count
        guard n > 0 else { return [] }
        return bytes.withUnsafeBufferPointer { buf in
            decode(bytes: buf.baseAddress!, n: n)
        }
    }

    private func decode(bytes: UnsafePointer<UInt8>, n: Int) -> [Candidate] {
        var beams = [[Partial]](repeating: [], count: n + 1)
        beams[0] = [Partial(score: 0, text: "", pinyin: "", hasWord: false, lastBigramId: -2)]

        // 复用的边打分缓冲，避免每 (i, len) 分配数组
        var uniLogP: [Double] = []
        var pUniArr: [Double] = []
        var adjust: [Double] = []
        var bigramIds: [Int32] = []
        uniLogP.reserveCapacity(48)
        pUniArr.reserveCapacity(48)
        adjust.reserveCapacity(48)
        bigramIds.reserveCapacity(48)

        for i in 0..<n {
            let partials = beams[i]
            guard !partials.isEmpty else { continue }
            let maxLen = min(maxKeyLength, n - i)
            guard maxLen > 0 else { continue }

            for len in 1...maxLen {
                guard let entries = lexicon.lookupBytes(bytes + i, len) else { continue }
                let j = i + len
                uniLogP.removeAll(keepingCapacity: true)
                pUniArr.removeAll(keepingCapacity: true)
                adjust.removeAll(keepingCapacity: true)
                bigramIds.removeAll(keepingCapacity: true)
                for entry in entries {
                    uniLogP.append(log(entry.freq) - logTotal)
                    pUniArr.append(entry.freq * invTotal)
                    adjust.append(
                        perCharBonus * Double(entry.charCount - 1)
                        - wordPenalty
                        - (entry.charCount == 1 ? singleCharPenalty : 0)
                    )
                    bigramIds.append(entry.bigramId)
                }

                for p in partials {
                    let prevId = p.lastBigramId
                    for idx in entries.indices {
                        let entry = entries[idx]
                        let logP = interpolatedLogP(prev: prevId, next: bigramIds[idx], uniLogP: uniLogP[idx], pUni: pUniArr[idx])
                        let separator = p.pinyin.isEmpty ? "" : "'"
                        beams[j].append(Partial(
                            score: p.score + logP + adjust[idx],
                            text: p.text + entry.word,
                            pinyin: p.pinyin + separator + entry.pinyin,
                            hasWord: p.hasWord || entry.charCount >= 2,
                            lastBigramId: entry.bigramId
                        ))
                    }
                }
            }

            // 限制后继桶大小，保证长输入的延迟有上界
            let limit = min(n, i + maxKeyLength)
            if i + 1 <= limit {
                for j in (i + 1)...limit where beams[j].count > beamWidth * 4 {
                    beams[j] = trim(beams[j], to: beamWidth * 2)
                }
            }
        }

        // 候选分层：
        // - 单音节输入（如 xian）：按分数直接排；
        // - 多音节输入：真词候选（页 1，最多 9 个）→ 分段候选（可逐字选）→ 纯单字硬凑的完整候选。
        let rawString = String(decoding: UnsafeBufferPointer(start: bytes, count: n), as: UTF8.self)
        // v 符号模式：v → 常用符号；vno → の；vxing → ★ …
        if rawString.first == "v" {
            return symbolCandidates(rawString)
        }
        let prefix = prefixCandidates(bytes: bytes, n: n, beams: beams)
        let isSingleSyllable = lexicon.isSyllable(rawString)
        let trimmedFull = trim(beams[n], to: 128)
        // 字符级 bigram 重排：只对整句（音节数够多）生效，修正「正在河水/正在喝水」「比拟的小/比你的小」这类局部搭配
        var full = trimmedFull
        if let cb = lexicon.charBigram, charBigramWeight > 0,
           n >= 8, syllableCount(bytes: bytes, n: n) >= charBigramMinSyllables {
            full = trimmedFull.map { p in (p, p.score + charBigramWeight * cb.score(p.text)) }
                .sorted { $0.1 > $1.1 }
                .map { $0.0 }
        }
        // 未完成拼音预测：n → 你好/你/年…，nih → 你好；
        // 输入已是完整音节（ni）时只取以该音节为首音节的词（你好/你们/你的…），避免 年(nian) 这类字母前缀巧合混进来
        let predicted = predictionCandidates(bytes: bytes, n: n, completeSyllable: isSingleSyllable ? rawString : nil)

        // 整串无法按完整拼音切分（如 xx / zg / nh / bj / nih）：回退到前缀预测 + 简拼解码
        if full.isEmpty, prefix.isEmpty, !isSingleSyllable {
            var combined: [Candidate] = []
            var seenCombined = Set<String>()
            func addCombined(_ c: Candidate) {
                if seenCombined.insert(c.text).inserted { combined.append(c) }
            }
            for c in predicted { addCombined(c) }
            for c in abbreviationCandidates(bytes: bytes, n: n) { addCombined(c) }
            if !combined.isEmpty { return combined }
        }

        var result: [Candidate] = []
        result.reserveCapacity(maxCandidates + maxPrefixCandidates)
        var seen = Set<String>()
        func appendUnique(_ c: Candidate) {
            guard seen.insert(c.text).inserted else { return }
            result.append(c)
        }

        if isSingleSyllable {
            var added = 0
            var predictionsInserted = false
            // 单音节输入（ni）：前 3 个全拼候选之后插入以该音节开头的常用词（你好/你们…）
            let predictionInsertAt = 3
            for p in full {
                guard added < maxCandidates else { break }
                let c = Candidate(text: p.text, score: p.score, pinyin: p.pinyin, consumed: n)
                let before = result.count
                appendUnique(c)
                if result.count > before { added += 1 }
                if !predictionsInserted, added >= predictionInsertAt {
                    for pc in predicted { appendUnique(pc) }
                    predictionsInserted = true
                }
            }
            if !predictionsInserted {
                for pc in predicted { appendUnique(pc) }
            }
            for c in prefix { appendUnique(c) }
        } else {
            var strongFull: [Candidate] = []
            var weakFull: [Candidate] = []
            for p in full {
                let c = Candidate(text: p.text, score: p.score, pinyin: p.pinyin, consumed: n)
                if p.hasWord {
                    strongFull.append(c)
                } else {
                    weakFull.append(c)
                }
            }
            let strongLimit = prefix.isEmpty ? maxCandidates : min(maxCandidates, 9)
            var added = 0
            for c in strongFull {
                guard added < strongLimit else { break }
                let before = result.count
                appendUnique(c)
                if result.count > before { added += 1 }
            }
            for c in prefix { appendUnique(c) }
            for c in weakFull where result.count < maxCandidates + maxPrefixCandidates {
                appendUnique(c)
            }
            // 完整解析之后追加同前缀的联想词（如 nihao → 你好坏/擬好；women → 我们的）
            for c in predicted where result.count < maxCandidates + maxPrefixCandidates {
                appendUnique(c)
            }
        }
        return result
    }

    /// 未完成拼音预测：查前缀索引（1–5 字母），返回以该前缀开头的常用词。
    /// - completeSyllable 非空（输入已是完整音节，如 "ni"）时，只保留拼音首音节恰好等于它的词。
    private func predictionCandidates(bytes: UnsafePointer<UInt8>, n: Int, completeSyllable: String?) -> [Candidate] {
        guard n >= 1, n <= 5, let entries = lexicon.lookupPrefixBytes(bytes, n), !entries.isEmpty else { return [] }
        var result: [Candidate] = []
        var seen = Set<String>()
        result.reserveCapacity(entries.count)
        func collect(boundaryOnly: Bool) {
            for e in entries {
                if boundaryOnly, let syllable = completeSyllable {
                    let first = e.pinyin.split(separator: "'", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? e.pinyin
                    guard first == syllable else { continue }
                }
                guard seen.insert(e.word).inserted else { continue }
                result.append(Candidate(text: e.word, score: -1.0 - Double(result.count) * 0.01, pinyin: e.pinyin, consumed: n))
            }
        }
        if completeSyllable != nil {
            collect(boundaryOnly: true)
            if result.isEmpty { collect(boundaryOnly: false) }
        } else {
            collect(boundaryOnly: false)
        }
        return result
    }

    /// v 符号模式候选：raw 以 "v" 开头，余下部分按别名过滤符号。
    private func symbolCandidates(_ raw: String) -> [Candidate] {
        let query = String(raw.dropFirst())
        let items = lexicon.matchingSymbols(query: query)
        guard !items.isEmpty else { return [] }
        return items.enumerated().map { idx, item in
            Candidate(text: item.text, score: -Double(idx) * 0.01, pinyin: "v" + query, consumed: raw.count)
        }
    }

    /// 简拼解码：整串输入按"词的声母首字母"切分。
    /// 如 xx → 谢谢/学校/学习…；xxlb → 谢谢老板（xx + lb）。
    /// 只在完整拼音无法切分时启用，保证全拼永远优先。
    private func abbreviationCandidates(bytes: UnsafePointer<UInt8>, n: Int) -> [Candidate] {
        guard n >= 2, lexicon.maxAbbrLength >= 2 else { return [] }

        var beams = [[Partial]](repeating: [], count: n + 1)
        beams[0] = [Partial(score: 0, text: "", pinyin: "", hasWord: true, lastBigramId: -2)]

        for i in 0..<n {
            let partials = beams[i]
            guard !partials.isEmpty else { continue }
            let remaining = n - i
            guard remaining >= 2 else { continue }
            let maxLen = min(lexicon.maxAbbrLength, remaining)
            for len in 2...maxLen {
                guard let entries = lexicon.lookupAbbreviationBytes(bytes + i, len) else { continue }
                let j = i + len
                for p in partials {
                    for entry in entries {
                        let logP = interpolatedLogP(prev: p.lastBigramId, next: entry.bigramId, uniLogP: log(entry.freq) - logTotal, pUni: entry.freq * invTotal)
                        let separator = p.pinyin.isEmpty ? "" : "'"
                        beams[j].append(Partial(
                            score: p.score + logP - wordPenalty,
                            text: p.text + entry.word,
                            pinyin: p.pinyin + separator + entry.pinyin,
                            hasWord: true,
                            lastBigramId: entry.bigramId
                        ))
                    }
                }
                if beams[j].count > beamWidth * 4 {
                    beams[j] = trim(beams[j], to: beamWidth * 2)
                }
            }
        }

        var result: [Candidate] = []
        var seen = Set<String>()
        for p in trim(beams[n], to: 128) {
            guard seen.insert(p.text).inserted else { continue }
            result.append(Candidate(text: p.text, score: p.score, pinyin: p.pinyin, consumed: n))
            if result.count >= maxCandidates { break }
        }
        return result
    }

    private func prefixCandidates(bytes: UnsafePointer<UInt8>, n: Int, beams: [[Partial]]) -> [Candidate] {
        guard n > 1, maxPrefixCandidates > 0 else { return [] }
        let maxSylLen = max(1, lexicon.maxSyllableLength)
        guard maxSylLen > 0, lexicon.syllableCount > 0 else { return [] }

        // 前向最少音节数：minSyl[k] = raw[0..<k] 最少切成几个音节
        let inf = Int.max / 4
        var minSyl = [Int](repeating: inf, count: n + 1)
        minSyl[0] = 0
        for i in 0..<n where minSyl[i] < inf {
            let maxLen = min(maxSylLen, n - i)
            guard maxLen > 0 else { continue }
            for len in 1...maxLen {
                if lexicon.isSyllableBytes(bytes + i, len) {
                    minSyl[i + len] = min(minSyl[i + len], minSyl[i] + 1)
                }
            }
        }

        // 反向可切分性：segFrom[k] = raw[k...] 能否完整切成音节
        var segFrom = [Bool](repeating: false, count: n + 1)
        segFrom[n] = true
        if n >= 1 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                let maxLen = min(maxSylLen, n - i)
                guard maxLen > 0 else { continue }
                for len in 1...maxLen {
                    if lexicon.isSyllableBytes(bytes + i, len), segFrom[i + len] {
                        segFrom[i] = true
                        break
                    }
                }
            }
        }

        var collected: [Candidate] = []
        for k in 1..<n {
            guard minSyl[k] <= maxPrefixSyllables, segFrom[k], !beams[k].isEmpty else { continue }
            let top = trim(beams[k], to: 30)
            for p in top where p.hasWord || p.text.count == 1 {
                collected.append(Candidate(text: p.text, score: p.score, pinyin: p.pinyin, consumed: k))
            }
        }

        collected.sort { $0.score > $1.score }
        var unique: [Candidate] = []
        var seen = Set<String>()
        unique.reserveCapacity(maxPrefixCandidates)
        for c in collected {
            guard seen.insert(c.text).inserted else { continue }
            unique.append(c)
            if unique.count >= maxPrefixCandidates { break }
        }
        return unique
    }

    /// 把拼音串切成合法音节的最少音节数（只用于判断是否走字符 bigram 重排）
    private func syllableCount(bytes: UnsafePointer<UInt8>, n: Int) -> Int {
        let inf = Int.max / 4
        var dp = [Int](repeating: inf, count: n + 1)
        dp[0] = 0
        let maxSylLen = max(1, lexicon.maxSyllableLength)
        if n > 0 {
            for i in 0..<n where dp[i] < inf {
                let maxLen = min(maxSylLen, n - i)
                guard maxLen > 0 else { continue }
                for len in 1...maxLen where lexicon.isSyllableBytes(bytes + i, len) {
                    let j = i + len
                    if dp[i] + 1 < dp[j] { dp[j] = dp[i] + 1 }
                }
            }
        }
        return dp[n] >= inf ? 0 : dp[n]
    }

    private func trim(_ list: [Partial], to limit: Int) -> [Partial] {
        guard list.count > limit else { return list.sorted { $0.score > $1.score } }
        return Array(list.sorted { $0.score > $1.score }.prefix(limit))
    }
}
