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
    /// 非 nil 表示这个候选来自误输入纠正：值为误击代价（0.5 = 相邻重复键 … 1.4 = 远键），pinyin 为修正后的拼音
    public let typoCost: Double?

    public init(text: String, score: Double, pinyin: String, consumed: Int, typoCost: Double? = nil) {
        self.text = text
        self.score = score
        self.pinyin = pinyin
        self.consumed = consumed
        self.typoCost = typoCost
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
    // MARK: 误输入纠正（音节级误击模型）
    /// 是否启用误输入纠正（默认开）
    public var typoCorrectionEnabled: Bool = true
    /// 每次误击代价折算成的对数分惩罚（nats）：越大越保守，越不容易把正常输入改掉
    public var typoPenalty: Double = 6.5
    /// 允许的最大累计误击代价（2 ≈ 一句话里错两处；单处误击通常 ≤ 1.4）
    public var typoMaxCost: Double = 2.0
    /// 每次最多尝试几条修正路径
    public var typoMaxPaths: Int = 3
    /// 触发纠正的最少字母数（太短的输入只走已有的前缀预测/简拼）
    public var typoMinLetters: Int = 3
    /// 修正路径至少几个音节
    public var typoMinSyllables: Int = 2
    /// 已有精确切分时，修正路径的估分要超过「当前最优候选每音节分数 - 本余量」才值得重解码
    public var typoGateMargin: Double = 2.6
    /// 输入仍是「没打完的正常拼音」（如 haidilap）时，只有当修正路径每音节估分高于本值才启用纠错
    public var typoPartialBaseline: Double = -9.5
    /// 精确切分的最优候选每音节分高于本值时，说明当前输入已经很有把握，直接跳过纠错网格（省延迟）
    public var typoSkipAboveBaseline: Double = -6.2
    /// 懒加载的音节误击反查表
    private var typoTable: SyllableTypoTable?
    private let typoTableLock = NSLock()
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
        /// 非 nil 表示该候选经由误输入纠正得到，值为误击代价
        var typoCost: Double? = nil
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

    /// 对原始字母串跑一遍分词 Beam Search，返回每个前缀位置上的候选路径。
    private func buildBeams(bytes: UnsafePointer<UInt8>, n: Int) -> [[Partial]] {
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
        return beams
    }

    private func decode(bytes: UnsafePointer<UInt8>, n: Int) -> [Candidate] {
        // 候选分层：
        // - 单音节输入（如 xian）：按分数直接排；
        // - 多音节输入：真词候选（页 1，最多 9 个）→ 分段候选（可逐字选）→ 纯单字硬凑的完整候选。
        let rawString = String(decoding: UnsafeBufferPointer(start: bytes, count: n), as: UTF8.self)
        // v 符号模式：v → 常用符号；vno → の；vxing → ★ …
        if rawString.first == "v" {
            return symbolCandidates(rawString)
        }
        let beams = buildBeams(bytes: bytes, n: n)
        let prefix = prefixCandidates(bytes: bytes, n: n, beams: beams)
        let isSingleSyllable = lexicon.isSyllable(rawString)
        let trimmedFull = trim(beams[n], to: 128)
        // 字符级 bigram 重排：只对整句（音节数够多）生效，修正「正在河水/正在喝水」「比拟的小/比你的小」这类局部搭配
        let minSyllables = syllableCount(bytes: bytes, n: n)
        var full = rerankCharBigram(trimmedFull, letterCount: n, syllables: minSyllables)
        // 误输入纠正：按「音节级误击模型」把敲错的字母修正后重新解码，代价折成分数罚分，与原候选一起排序。
        // 两档门控：
        // 1) 输入切不开（minSyllables == 0）：若还是「正常打字没打完」的尾巴（如 zhongg）就跳过，否则必然纠错；
        // 2) 输入能切分（如 zeli / woxiangbi）：先让修正路径用廉价先验估分，只有估分能压过当前最优候选的才真正重解码，
        //    正常输入（nihao / zhongguo）的修正路径估分都更差，不会触发重解码，只有一次很轻的网格 DP。
        if typoCorrectionEnabled, !isSingleSyllable, n >= typoMinLetters {
            let typingPrefix = isTypingPrefix(bytes: bytes, n: n)
            // 三档：
            // - 能切分（minSyllables > 0）：用当前最优候选的每音节分做基准；
            // - 切不开且不是正常打字（真误击）：全部修正路径都值得重解码；
            // - 切不开但看起来是「还没打完」（如 haidilap）：只有修正估分足够强的才启用。
            var baseline: Double? = nil
            var proceed = true
            var rejectCompletion = false
            if minSyllables > 0 {
                baseline = full.isEmpty ? nil : full[0].score / Double(max(1, minSyllables))
                if let b = baseline, b > typoSkipAboveBaseline { proceed = false }
            } else if typingPrefix {
                // 正常打到一半（如 woxiangn / haidilap）：
                // 先看「已打完的完整音节前缀」本身是否已经是强结果（woxiang → 我想，每音节分很高）。
                // 是的话说明用户只是还没打完，跳过纠错（否则会为了补全尾巴把 n 硬纠成别的音节）；
                // 前缀本身很弱/不成词时（haidila 每音节分低）才按可能误击处理（haidilap → 海底捞）。
                var strongHead = false
                if let head = typingPrefixHead(bytes: bytes, n: n), head.end > 0, !beams[head.end].isEmpty {
                    let perSyllable = beams[head.end][0].score / Double(max(1, head.syllableCount))
                    strongHead = perSyllable > typoSkipAboveBaseline
                }
                // 末尾连按两下同一个键（jiashangg / cepingg）是高置信重复键误击，继续纠错；
                // 其它强前缀（woxiangn 只是还没打完）跳过纠错，避免把尾字母硬删/硬补。
                let duplicateTail = n >= 2 && bytes[n - 1] == bytes[n - 2]
                if strongHead && !duplicateTail {
                    proceed = false
                } else {
                    baseline = typoPartialBaseline
                    rejectCompletion = true
                }
            }
            if proceed {
                let corrected = typoCorrectedPartials(bytes: bytes, n: n, baselinePerSyllable: baseline,
                                                      rejectPrefixCompletion: rejectCompletion)
                if !corrected.isEmpty {
                    full.append(contentsOf: corrected)
                    full.sort { $0.score > $1.score }
                    if full.count > 160 { full.removeLast(full.count - 160) }
                }
            }
        }
        // 未完成拼音预测：n → 你好/你/年…，nih → 你好；
        // 输入已是完整音节（ni）时只取以该音节为首音节的词（你好/你们/你的…），避免 年(nian) 这类字母前缀巧合混进来
        let typingPrefixForFallback = full.isEmpty && prefix.isEmpty && !isSingleSyllable && n > 5
            && isTypingPrefix(bytes: bytes, n: n)
        let predicted = predictionCandidates(
            bytes: bytes,
            n: n,
            completeSyllable: isSingleSyllable ? rawString : nil,
            scoreBase: full.last?.score
        )

        // 整串无法按完整拼音切分（如 xx / zg / nh / bj / nih）：
        // 若仍在正常拼写长拼音途中（如 zhongg），优先按前 5 字母查前缀索引并过滤匹配全串，避免误退化成乱码简拼。
        if full.isEmpty, prefix.isEmpty, !isSingleSyllable {
            var combined: [Candidate] = []
            var seenCombined = Set<String>()
            func addCombined(_ c: Candidate) {
                if seenCombined.insert(c.text).inserted { combined.append(c) }
            }
            for c in predicted { addCombined(c) }
            if typingPrefixForFallback {
                for c in longPrefixCandidates(rawString) { addCombined(c) }
                // 长拼音打到一半（woxiangn）：把已打完的完整音节前缀候选以分段形式给出，尾部未打完的字母留在「余:」提示里
                for c in typingPrefixHeadCandidates(bytes: bytes, n: n, beams: beams) { addCombined(c) }
                if !combined.isEmpty { return combined }
                return []
            }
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
            // 单音节输入（ni/xian/xiang）：前 5 个全拼候选之后插入以该音节开头的常用词（你好/你们…），
            // 保证常见精确单字不被联想词挤出前排
            let predictionInsertAt = 5
            for p in full {
                guard added < maxCandidates else { break }
                let c = Candidate(text: p.text, score: p.score, pinyin: p.pinyin, consumed: n, typoCost: p.typoCost)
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
                let c = Candidate(text: p.text, score: p.score, pinyin: p.pinyin, consumed: n, typoCost: p.typoCost)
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

    /// 超过 5 字母、正在打字中途的输入（woxiangn）：把「已打完的完整音节前缀」的候选以分段形式给出
    /// （consumed = 已经完整切完的字母数），剩下的尾部字母由候选窗以「余:n」提示，既不误纠也不吞字。
    private func typingPrefixHeadCandidates(bytes: UnsafePointer<UInt8>, n: Int, beams: [[Partial]]) -> [Candidate] {
        guard let head = typingPrefixHead(bytes: bytes, n: n), head.end > 0, head.end < n,
              head.syllableCount <= maxPrefixSyllables else { return [] }
        let top = trim(beams[head.end], to: 30)
        var out: [Candidate] = []
        out.reserveCapacity(9)
        for p in top where p.hasWord || p.text.count == 1 {
            out.append(Candidate(text: p.text, score: p.score, pinyin: p.pinyin, consumed: head.end))
            if out.count >= 9 { break }
        }
        return out
    }

    /// 未完成拼音预测：查前缀索引（1–5 字母），返回以该前缀开头的常用词。
    /// - completeSyllable 非空（输入已是完整音节，如 "ni" / "xian"）时，只保留首音节等于它、且长度更长的词
    ///   （避免与精确单字重复，也不再给精确单字塞假分数）。
    private func predictionCandidates(bytes: UnsafePointer<UInt8>, n: Int, completeSyllable: String?, scoreBase: Double?) -> [Candidate] {
        guard n >= 1, n <= 5, let entries = lexicon.lookupPrefixBytes(bytes, n), !entries.isEmpty else { return [] }
        let baseScore = scoreBase.map { $0 - 0.5 } ?? -1.0
        var result: [Candidate] = []
        var seen = Set<String>()
        result.reserveCapacity(entries.count)
        func collect(boundaryOnly: Bool) {
            for e in entries {
                if let syllable = completeSyllable {
                    // 精确单字已由 full 给出真实分数，预测层只补多音节联想词
                    if e.charCount == 1 && e.pinyin == syllable { continue }
                    if boundaryOnly {
                        let first = e.pinyin.split(separator: "'", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? e.pinyin
                        guard first == syllable else { continue }
                    }
                }
                guard seen.insert(e.word).inserted else { continue }
                result.append(Candidate(text: e.word, score: baseScore - Double(result.count) * 0.01, pinyin: e.pinyin, consumed: n))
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

    /// 超过 5 字母的未完成拼音（如 zhongg）：借前 5 字母前缀桶过滤出真正以 rawString 开头的词，
    /// 避免误回退到乱码简拼。
    private func longPrefixCandidates(_ rawString: String) -> [Candidate] {
        guard rawString.count > 5 else { return [] }
        let head = String(rawString.prefix(5))
        guard let entries = lexicon.lookupPrefix(head), !entries.isEmpty else { return [] }
        var result: [Candidate] = []
        var seen = Set<String>()
        for e in entries {
            let key = e.pinyin.replacingOccurrences(of: "'", with: "")
            guard key.hasPrefix(rawString) else { continue }
            guard seen.insert(e.word).inserted else { continue }
            result.append(Candidate(text: e.word, score: -1.0 - Double(result.count) * 0.01, pinyin: e.pinyin, consumed: rawString.count))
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

    // MARK: - 误输入纠正（音节级误击模型）

    /// 字符级 bigram 重排（只对音节数够多的整句生效；短词不重排，避免常用字组合偏好压过词频）
    private func rerankCharBigram(_ list: [Partial], letterCount: Int, syllables: Int) -> [Partial] {
        guard let cb = lexicon.charBigram, charBigramWeight > 0,
              letterCount >= 8, syllables >= charBigramMinSyllables else { return list }
        return list.map { p in (p, p.score + charBigramWeight * cb.score(p.text)) }
            .sorted { $0.1 > $1.1 }
            .map { $0.0 }
    }

    /// 音节前缀集合（轻量，只由 409 个音节生成；用于判断输入是否处于「正常打字、还没打完」的状态）
    private var syllablePrefixCache: Set<String>?
    private func ensureSyllablePrefixes() -> Set<String> {
        typoTableLock.lock()
        defer { typoTableLock.unlock() }
        if let cached = syllablePrefixCache { return cached }
        var set = Set<String>()
        set.reserveCapacity(4096)
        for s in lexicon.allSyllables() {
            var cur = ""
            for ch in s {
                cur.append(ch)
                set.insert(cur)
            }
        }
        syllablePrefixCache = set
        return set
    }

    /// 预热误输入纠正所需的索引（音节前缀集合 + 音节误击反查表，约几十毫秒）。
    /// App 可在启动后在后台线程调用，避免用户第一次敲错时临时构建造成卡顿。
    public func prepareTypoCorrection() {
        guard typoCorrectionEnabled else { return }
        _ = ensureSyllablePrefixes()
        _ = ensureTypoTable()
    }

    /// 输入是「完整音节 + 一个还没打完的音节前缀」时，返回完整音节部分的结束位置与音节数（如 woxiangn → (8, 2)）。
    /// 不是这种形态（完全切不开且尾巴也不是任何音节前缀）返回 nil。
    private func typingPrefixHead(bytes: UnsafePointer<UInt8>, n: Int) -> (end: Int, syllableCount: Int)? {
        let prefixes = ensureSyllablePrefixes()
        let maxSyl = lexicon.maxSyllableLength
        guard n > 1, maxSyl > 0 else { return nil }
        let inf = Int.max / 4
        var minSyl = [Int](repeating: inf, count: n + 1)
        minSyl[0] = 0
        for i in 0..<n where minSyl[i] < inf {
            let maxLen = min(maxSyl, n - i)
            if maxLen > 0 {
                for len in 1...maxLen where lexicon.isSyllableBytes(bytes + i, len) {
                    minSyl[i + len] = min(minSyl[i + len], minSyl[i] + 1)
                }
            }
            let tailLen = n - i
            if i > 0, tailLen > 0, tailLen <= maxSyl {
                let tail = String(decoding: UnsafeBufferPointer(start: bytes + i, count: tailLen), as: UTF8.self)
                if prefixes.contains(tail) { return (i, minSyl[i]) }
            }
        }
        return nil
    }

    /// 输入是否还能解释为「若干个完整音节 + 一个尚未打完的音节前缀」。
    /// 正常打字（nihao / zhongg / wox）都返回 true；敲错键导致切不开（nihso / zhonggo / nhao）返回 false。
    private func isTypingPrefix(bytes: UnsafePointer<UInt8>, n: Int) -> Bool {
        let prefixes = ensureSyllablePrefixes()
        let maxSyl = lexicon.maxSyllableLength
        var reachable = [Bool](repeating: false, count: n + 1)
        reachable[0] = true
        for i in 0..<n where reachable[i] {
            let maxLen = min(maxSyl, n - i)
            if maxLen > 0 {
                for len in 1...maxLen where lexicon.isSyllableBytes(bytes + i, len) {
                    reachable[i + len] = true
                }
            }
            let tailLen = n - i
            if tailLen <= maxSyl {
                let tail = String(decoding: UnsafeBufferPointer(start: bytes + i, count: tailLen), as: UTF8.self)
                if prefixes.contains(tail) { return true }
            }
        }
        return reachable[n]
    }

    /// 修正路径的廉价语言先验（不跑 beam，只用词桶查询估一个对数分，量纲与解码打分一致）：
    /// 整串能成词用该词词频；否则尝试按音节切成两段词；再否则按每个音节单字词频累加。
    private func cheapPathPrior(_ parts: [String]) -> Double {
        let lt = logTotal
        if let top = lexicon.lookup(parts.joined())?.first {
            return log(top.freq) - lt
        }
        var best = -Double.infinity
        if parts.count >= 2 {
            for k in 1..<parts.count {
                let a = parts[0..<k].joined()
                let b = parts[k...].joined()
                if let ea = lexicon.lookup(a)?.first, let eb = lexicon.lookup(b)?.first {
                    best = max(best, log(ea.freq) + log(eb.freq) - 2 * lt)
                }
            }
        }
        if best > -Double.infinity { return best }
        var sum = 0.0
        var hit = 0
        for s in parts {
            if let e = lexicon.lookup(s)?.first {
                sum += log(e.freq) - lt
                hit += 1
            }
        }
        return hit > 0 ? sum : -100
    }

    /// 懒加载音节误击反查表（只在实际需要纠错时才构建，避免拖慢启动）
    private func ensureTypoTable() -> SyllableTypoTable {
        typoTableLock.lock()
        defer { typoTableLock.unlock() }
        if let t = typoTable { return t }
        let t = SyllableTypoTable(syllables: lexicon.allSyllables())
        typoTable = t
        return t
    }

    private struct TypoPath {
        let canonical: String
        let cost: Double
        let syllableCount: Int
        /// 最后一步是否只是「把没打完的音节补全」（原样前缀 → 更长音节），例如 zhongg → zhongge
        let prefixCompletion: Bool
    }

    private struct TypoState {
        let cost: Double
        let parts: [String]
        let canonical: String
        var tailSpan: String = ""
        var tailSyllable: String = ""
    }

    /// 把某条修正后的拼音串重新解码，得到完整候选并扣掉误击代价；返回的候选带 typoCost。
    private func typoCorrectedPartials(bytes: UnsafePointer<UInt8>, n: Int, baselinePerSyllable: Double?,
                                       rejectPrefixCompletion: Bool = false) -> [Partial] {
        let raw = Array(UnsafeBufferPointer(start: bytes, count: n))
        let paths = syllableCorrectionPaths(raw, baselinePerSyllable: baselinePerSyllable,
                                            rejectPrefixCompletion: rejectPrefixCompletion)
        guard !paths.isEmpty else { return [] }
        var out: [Partial] = []
        out.reserveCapacity(96)
        for path in paths {
            let cbytes = Array(path.canonical.utf8)
            let ccount = cbytes.count
            guard ccount >= 2 else { continue }
            let cbeams = cbytes.withUnsafeBufferPointer { buf -> [[Partial]] in
                buildBeams(bytes: buf.baseAddress!, n: ccount)
            }
            var list = trim(cbeams[ccount], to: 64)
            guard !list.isEmpty else { continue }
            list = rerankCharBigram(list, letterCount: ccount, syllables: path.syllableCount)
            let penalty = typoPenalty * path.cost
            for var p in list {
                p.score -= penalty
                p.typoCost = path.cost
                out.append(p)
            }
        }
        out.sort { $0.score > $1.score }
        if out.count > 96 { out.removeLast(out.count - 96) }
        return out
    }

    /// 在「音节网格」上做 DP：每个位置可以按精确音节（代价 0）或误击表中的修正音节（带代价）前进，
    /// 返回代价最小的若干条修正拼音串（不含代价 0 的原串）。
    private func syllableCorrectionPaths(_ raw: [UInt8], baselinePerSyllable: Double?,
                                         rejectPrefixCompletion: Bool = false) -> [TypoPath] {
        let n = raw.count
        guard n >= typoMinLetters, typoMaxCost > 0, typoMaxPaths > 0 else { return [] }
        let table = ensureTypoTable()
        let maxSpan = min(lexicon.maxSyllableLength + 1, n)
        guard maxSpan >= 1 else { return [] }

        var dp = [[TypoState]](repeating: [], count: n + 1)
        dp[0] = [TypoState(cost: 0, parts: [], canonical: "")]
        let perPosLimit = 24
        let eps = 1e-9

        func prune(_ j: Int) {
            let list = dp[j]
            guard list.count > perPosLimit else { return }
            // 同一修正串只留代价最低的一条
            var best: [String: TypoState] = [:]
            best.reserveCapacity(list.count)
            for st in list {
                if let old = best[st.canonical] {
                    if st.cost < old.cost { best[st.canonical] = st }
                } else {
                    best[st.canonical] = st
                }
            }
            let sorted = best.values.sorted { $0.cost == $1.cost ? $0.canonical < $1.canonical : $0.cost < $1.cost }
            dp[j] = Array(sorted.prefix(perPosLimit))
        }

        for i in 0..<n {
            prune(i)
            let states = dp[i]
            guard !states.isEmpty else { continue }
            let spanLimit = min(maxSpan, n - i)
            for len in 1...spanLimit {
                let j = i + len
                let span = String(decoding: raw[i..<j], as: UTF8.self)
                let exact = lexicon.isSyllable(span)
                let alts = table.corrections(for: span)
                if !exact && alts == nil { continue }
                for st in states {
                    if exact {
                        dp[j].append(TypoState(cost: st.cost, parts: st.parts + [span], canonical: st.canonical + span,
                                               tailSpan: span, tailSyllable: span))
                    }
                    if let alts {
                        for alt in alts {
                            let c = st.cost + alt.cost
                            guard c <= typoMaxCost + eps else { continue }
                            dp[j].append(TypoState(cost: c, parts: st.parts + [alt.syllable], canonical: st.canonical + alt.syllable,
                                                   tailSpan: span, tailSyllable: alt.syllable))
                        }
                    }
                }
                if dp[j].count > perPosLimit * 4 { prune(j) }
            }
        }
        prune(n)

        let rawString = String(decoding: raw, as: UTF8.self)
        var candidates: [(path: TypoPath, estimate: Double)] = []
        var seen = Set<String>()
        for st in dp[n] {
            guard st.cost > 1e-6, st.cost <= typoMaxCost + eps else { continue }
            guard st.parts.count >= typoMinSyllables, st.canonical != rawString else { continue }
            guard seen.insert(st.canonical).inserted else { continue }
            // 部分打字门控下，排除「只是把最后一个没打完的音节补全」的路径（zhongg → zhongge）：
            // 那是正常继续打字，不是误击；注意不能误伤「末尾多按一记」（cepingg → ceping 是合法的重复键误击）。
            let prefixCompletion = st.tailSyllable.count > st.tailSpan.count && st.tailSyllable.hasPrefix(st.tailSpan)
            if rejectPrefixCompletion && prefixCompletion { continue }
            let prior = cheapPathPrior(st.parts)
            // 估分 = 每音节平均语言先验 - 误击罚分；用来在众多修正路径里挑最值得解码的几条
            let estimate = prior / Double(st.parts.count) - typoPenalty * st.cost
            candidates.append((TypoPath(canonical: st.canonical, cost: st.cost, syllableCount: st.parts.count,
                                        prefixCompletion: prefixCompletion), estimate))
        }
        candidates.sort { $0.estimate > $1.estimate || ($0.estimate == $1.estimate && $0.path.canonical < $1.path.canonical) }
        // 有精确切分时只在估分能压过当前最优候选时才算「值得重解码」（留 typoGateMargin 的余量）
        let threshold = baselinePerSyllable.map { $0 - typoGateMargin }
        let qualified = candidates.filter { c in threshold == nil || c.estimate > threshold! }
        if ProcessInfo.processInfo.environment["PINYINX_TYPO_DEBUG"] != nil {
            FileHandle.standardError.write("TYPO baseline=\(baselinePerSyllable.map { String(format: "%.2f", $0) } ?? "nil") paths=\(candidates.count) qualified=\(qualified.count)\n".data(using: .utf8)!)
            for c in candidates.prefix(8) {
                FileHandle.standardError.write(String(format: "TYPO path cost=%.2f est=%.2f syl=%d %@%@\n", c.path.cost, c.estimate, c.path.syllableCount, c.path.canonical, threshold == nil || c.estimate > threshold! ? " *" : "").data(using: .utf8)!)
            }
        }
        return Array(qualified.prefix(typoMaxPaths).map { $0.path })
    }

    private func trim(_ list: [Partial], to limit: Int) -> [Partial] {
        guard list.count > limit else { return list.sorted { $0.score > $1.score } }
        return Array(list.sorted { $0.score > $1.score }.prefix(limit))
    }
}
