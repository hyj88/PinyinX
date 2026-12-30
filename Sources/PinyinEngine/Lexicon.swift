import Foundation
import CoreFoundation

/// 词典条目：词、词级拼音（音节间用单引号分隔，不带声调）、词频。
public struct LexiconEntry: Sendable {
    public let word: String
    public let pinyin: String
    public let freq: Double
    /// 词长（汉字个数），用于打分时的长度偏置
    public let charCount: Int
    /// 该词在 bigram 词表里的 id（-1 表示不在 bigram 词表 / 纯 TSV 模式）。运行时与 bigram 表对齐用。
    public let bigramId: Int32

    public init(word: String, pinyin: String, freq: Double, bigramId: Int32 = -1) {
        self.word = word
        self.pinyin = pinyin
        self.freq = freq
        self.charCount = word.count
        self.bigramId = bigramId
    }
}

/// 用户数据（自学习用户词）的导入方式
public enum UserDictionaryImportMode: Sendable {
    /// 合并：保留现有用户词，同名词覆盖权重
    case merge
    /// 替换：清空现有用户词后再导入
    case replace
}

/// 一次用户词库导入的结果统计
public struct UserDictionaryImportSummary: Sendable {
    /// 文件中解析出的有效词条数
    public let fileEntries: Int
    /// 新增词条数
    public let added: Int
    /// 覆盖已有词条数
    public let updated: Int
    /// 无法解析而跳过的行数
    public let skipped: Int
    /// `.replace` 模式下被清空的旧词条数（`.merge` 为 0）
    public let replacedCount: Int
}

public enum UserDictionaryImportError: Error, LocalizedError {
    case unreadable
    case noValidEntries(skipped: Int)

    public var errorDescription: String? {
        switch self {
        case .unreadable:
            return "文件读不出来，或编码不是 UTF-8 / UTF-16 / GB18030。"
        case .noValidEntries(let skipped):
            return "文件里没有可导入的词条（跳过 \(skipped) 行）。每行格式应为：词<TAB>拼音[<TAB>权重]。"
        }
    }
}

/// 词典：支持两种来源
/// 1. 二进制 `lexicon.bin`（正式路径，mmap 直接索引、条目录用时物化，加载毫秒级）；
/// 2. TSV 文本（`word \t pinyin \t freq`，开发/调试回退，全量解析，秒级）。
///
/// 两种模式都按"去掉分隔符的拼音"建哈希索引（如 你好 ni'hao → "nihao"，西安 xi'an → "xian"），
/// 同一拼音串的多个词按词频降序，桶内最多保留 48 条；简拼索引按声母首字母建桶，桶内最多 64 条。
public final class Lexicon {
    // MARK: - 存储

    /// 二进制词典的段偏移与索引参数
    private struct BinaryTable {
        let data: Data
        let entryCount: Int
        let entryRecordsOff: Int
        let blobOff: Int
        let bucketCount: Int
        let hashMask: Int
        let hashTableOff: Int
        let bucketRecordsOff: Int
        let bucketKeysOff: Int
        let bucketItemsOff: Int
        let abbrBucketCount: Int
        let abbrHashTableOff: Int
        let abbrHashMask: Int
        let abbrRecordsOff: Int
        let abbrKeysOff: Int
        let abbrItemsOff: Int
    }

    /// TSV 模式的全量哈希表（二进制模式为 nil）
    private var buckets: [String: [LexiconEntry]]?
    private var abbrBuckets: [String: [LexiconEntry]]?
    private var syllableSet: Set<String> = []
    private var binary: BinaryTable?

    public private(set) var entryCount: Int = 0
    public private(set) var totalFrequency: Double = 0
    public private(set) var maxKeyLength: Int = 0
    public private(set) var maxCharCount: Int = 0
    /// 简拼键的最大长度（声母个数）
    public private(set) var maxAbbrLength: Int = 0
    public private(set) var maxSyllableLength: Int = 0
    /// 合法音节（小写、无分隔符、无声调）的数量
    public private(set) var syllableCount: Int = 0
    /// 与词典一起打包的词级 bigram 模型（TSV 模式为 nil）
    public private(set) var bigram: BigramModel?

    /// 每个拼音桶最多保留的条目数（按词频取前 N）
    private static let bucketLimit = 48
    /// 每个简拼桶最多保留的条目数
    private static let abbrBucketLimit = 64
    /// 简拼键最大长度（声母个数）
    private static let abbrMaxKeyLength = 8
    /// 口语高频但词频语料低估的词：仅用于简拼候选排序加权（不影响全拼）。
    /// 注意：Tools/pack_lexicon.py 的 ABBR_BOOST 必须与此保持一致。
    private static let abbrSpokenBoost: [String: Double] = [
        "谢谢": 200,
        "你好": 40,
        "哈哈": 8,
        "晚安": 80,
        "早上好": 200,
        "不客气": 500,
        "没关系": 20,
        "没问题": 500,
    ]
    private static let binaryMagic: [UInt8] = Array("PYLXLB02".utf8)

    /// 用户词（自学习词库）：word -> (pinyin, freq)
    private var userWords: [String: (pinyin: String, freq: Double)] = [:]
    /// 用户词覆盖层（按去分隔符拼音键；条数很少，查找时线性扫描字节比较）
    private var userBuckets: [([UInt8], [LexiconEntry])] = []
    private var userAbbrBuckets: [([UInt8], [LexiconEntry])] = []
    /// 词典中最大的单条词频：用户词默认权重以它为基准，保证无论词频尺度怎么变，用户词都能排在前面
    private var maxEntryFrequency: Double = 0

    /// 默认用户词库位置：~/Library/Application Support/PinyinX/user_lexicon.tsv
    public static var defaultUserDictionaryURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("PinyinX", isDirectory: true)
            .appendingPathComponent("user_lexicon.tsv")
    }

    // MARK: - 加载

    /// 自动识别：文件以二进制 magic 开头则走 mmap 二进制加载，否则按 TSV 解析。
    public init(contentsOf url: URL) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        if data.count >= 8, Array(data.prefix(8)) == Self.binaryMagic {
            try loadBinary(data)
        } else {
            let content = String(decoding: data, as: UTF8.self)
            try parse(content)
        }
    }

    public init(tsv: String) throws {
        try parse(tsv)
    }

    /// 显式二进制加载
    public init(binaryData data: Data) throws {
        try loadBinary(data)
    }

    private func loadBinary(_ data: Data) throws {
        enum LoadError: Error { case badMagic, truncated, invalid }
        guard data.count >= 208 else { throw LoadError.truncated }
        guard Array(data.prefix(8)) == Self.binaryMagic else { throw LoadError.badMagic }
        var entryCount = 0, bucketCount = 0, hashSize = 0, abbrCount = 0
        var entryRecordsOff = 0, blobOff = 0, bucketRecordsOff = 0, hashTableOff = 0
        var bucketKeysOff = 0, bucketItemsOff = 0, abbrRecordsOff = 0, abbrKeysOff = 0, abbrItemsOff = 0
        var rowOffOff = 0, nextIdsOff = 0, pairCountsOff = 0, rowTotalsOff = 0, abbrHashOff = 0, abbrHashSize = 0
        data.withUnsafeBytes { raw in
            let base = raw.baseAddress!
            func u32(_ off: Int) -> Int { Int(UInt32(littleEndian: base.loadUnaligned(fromByteOffset: off, as: UInt32.self))) }
            func u64(_ off: Int) -> Int { Int(UInt64(littleEndian: base.loadUnaligned(fromByteOffset: off, as: UInt64.self))) }
            func f64(_ off: Int) -> Double { Double(bitPattern: UInt64(littleEndian: base.loadUnaligned(fromByteOffset: off, as: UInt64.self))) }
            entryCount = u32(16)
            bucketCount = u32(24)
            hashSize = u32(32)
            self.syllableCount = u32(36)
            abbrCount = u32(40)
            self.maxKeyLength = u32(48)
            self.maxCharCount = u32(52)
            self.maxSyllableLength = u32(56)
            self.maxAbbrLength = u32(60)
            self.totalFrequency = f64(64)
            self.maxEntryFrequency = f64(72)
            self.bigramVocabCount = u32(80)
            self.bigramPairCount = u32(84)
            abbrHashSize = u32(88)
            entryRecordsOff = u64(96)
            blobOff = u64(104)
            bucketRecordsOff = u64(112)
            hashTableOff = u64(120)
            bucketKeysOff = u64(128)
            bucketItemsOff = u64(136)
            abbrRecordsOff = u64(144)
            abbrKeysOff = u64(152)
            abbrItemsOff = u64(160)
            rowOffOff = u64(168)
            nextIdsOff = u64(176)
            pairCountsOff = u64(184)
            rowTotalsOff = u64(192)
            abbrHashOff = u64(200)
        }
        func checkRange(_ off: Int, _ bytes: Int) throws {
            guard off >= 0, bytes >= 0, off <= data.count, bytes <= data.count - off else {
                throw LoadError.truncated
            }
        }
        guard hashSize > 0, (hashSize & (hashSize - 1)) == 0 else { throw LoadError.invalid }
        guard abbrHashSize == 0 || (abbrHashSize & (abbrHashSize - 1)) == 0 else { throw LoadError.invalid }
        try checkRange(entryRecordsOff, entryCount * 20)
        try checkRange(bucketRecordsOff, bucketCount * 16)
        try checkRange(hashTableOff, hashSize * 4)
        try checkRange(abbrRecordsOff, abbrCount * 16)
        try checkRange(abbrHashOff, abbrHashSize * 4)
        self.entryCount = entryCount
        binary = BinaryTable(
            data: data,
            entryCount: entryCount,
            entryRecordsOff: entryRecordsOff,
            blobOff: blobOff,
            bucketCount: bucketCount,
            hashMask: max(0, hashSize - 1),
            hashTableOff: hashTableOff,
            bucketRecordsOff: bucketRecordsOff,
            bucketKeysOff: bucketKeysOff,
            bucketItemsOff: bucketItemsOff,
            abbrBucketCount: abbrCount,
            abbrHashTableOff: abbrHashOff,
            abbrHashMask: max(0, abbrHashSize - 1),
            abbrRecordsOff: abbrRecordsOff,
            abbrKeysOff: abbrKeysOff,
            abbrItemsOff: abbrItemsOff
        )
        if bigramPairCount > 0, bigramVocabCount > 0 {
            let rowCount = bigramVocabCount + 1
            try checkRange(rowOffOff, rowCount * 4)
            try checkRange(nextIdsOff, bigramPairCount * 4)
            try checkRange(pairCountsOff, bigramPairCount * 4)
            try checkRange(rowTotalsOff, bigramVocabCount * 4)
            var rowOffsets = [UInt32](repeating: 0, count: rowCount)
            var nextIds = [UInt32](repeating: 0, count: bigramPairCount)
            var pairCounts = [UInt32](repeating: 0, count: bigramPairCount)
            var rowTotals = [UInt32](repeating: 0, count: bigramVocabCount)
            data.withUnsafeBytes { raw in
                let base = raw.baseAddress!
                rowOffsets.withUnsafeMutableBytes { _ = memcpy($0.baseAddress!, base + rowOffOff, rowCount * 4) }
                nextIds.withUnsafeMutableBytes { _ = memcpy($0.baseAddress!, base + nextIdsOff, bigramPairCount * 4) }
                pairCounts.withUnsafeMutableBytes { _ = memcpy($0.baseAddress!, base + pairCountsOff, bigramPairCount * 4) }
                rowTotals.withUnsafeMutableBytes { _ = memcpy($0.baseAddress!, base + rowTotalsOff, bigramVocabCount * 4) }
            }
            bigram = BigramModel(rowOffsets: rowOffsets, nextIds: nextIds, counts: pairCounts, rowTotals: rowTotals)
        }
    }

    private var bigramVocabCount = 0
    private var bigramPairCount = 0

    // MARK: - TSV 解析（开发/调试回退）

    private func parse(_ content: String) throws {
        var rawBuckets: [String: [LexiconEntry]] = [:]
        rawBuckets.reserveCapacity(250_000)

        var total = 0.0
        var count = 0
        var maxFreq = 0.0
        content.enumerateLines { line, _ in
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { return }
            let word = String(parts[0])
            let pinyin = String(parts[1])
            guard let freq = Double(parts[2]), freq > 0 else { return }

            let key = pinyin.replacingOccurrences(of: "'", with: "")
            guard !key.isEmpty else { return }

            let entry = LexiconEntry(word: word, pinyin: pinyin, freq: freq)
            rawBuckets[key, default: []].append(entry)
            total += freq
            count += 1
            maxFreq = max(maxFreq, freq)
        }

        // 1. 收集音节表（单字条目所在的拼音键）
        var syllables = Set<String>()
        var maxSylLen = 0
        for (key, list) in rawBuckets {
            for entry in list where entry.charCount == 1 {
                syllables.insert(key)
                maxSylLen = max(maxSylLen, key.count)
            }
        }

        // 2. 桶内按词频降序裁剪
        var kept: [String: [LexiconEntry]] = [:]
        kept.reserveCapacity(rawBuckets.count)
        var maxKey = 0
        var maxChars = 0
        for (key, list) in rawBuckets {
            maxKey = max(maxKey, key.count)
            let sorted = list.sorted { $0.freq > $1.freq }
            let limited = sorted.count > Self.bucketLimit ? Array(sorted.prefix(Self.bucketLimit)) : sorted
            for entry in limited {
                maxChars = max(maxChars, entry.charCount)
            }
            kept[key] = limited
        }

        buckets = kept
        totalFrequency = total
        entryCount = count
        maxKeyLength = maxKey
        maxCharCount = maxChars
        syllableSet = syllables
        maxSyllableLength = maxSylLen
        syllableCount = syllables.count
        maxEntryFrequency = maxFreq

        // 3. 构建简拼索引（词级拼音每个音节取首字母，如 xie'xie → "xx"）
        buildAbbreviationIndex(from: rawBuckets)
    }

    /// 由词级拼音生成简拼键：每个音节取首字母；音节数与汉字数不一致、或含非字母音节时返回 nil。
    private static func abbreviationKey(forPinyin pinyin: String, charCount: Int) -> String? {
        let syllables = pinyin.split(separator: "'")
        guard syllables.count == charCount, syllables.count >= 2 else { return nil }
        var key = ""
        key.reserveCapacity(syllables.count)
        for syllable in syllables {
            guard let first = syllable.first, first.isASCII, first.isLetter else { return nil }
            key.append(first)
        }
        guard key.count <= abbrMaxKeyLength else { return nil }
        return key
    }

    private func buildAbbreviationIndex(from rawBuckets: [String: [LexiconEntry]]) {
        var collected: [String: [LexiconEntry]] = [:]
        collected.reserveCapacity(80_000)
        for list in rawBuckets.values {
            for entry in list where entry.charCount >= 2 {
                guard let key = Self.abbreviationKey(forPinyin: entry.pinyin, charCount: entry.charCount) else { continue }
                let boost = Self.abbrSpokenBoost[entry.word] ?? 1
                let weighted = LexiconEntry(word: entry.word, pinyin: entry.pinyin, freq: entry.freq * boost)
                collected[key, default: []].append(weighted)
            }
        }

        var index: [String: [LexiconEntry]] = [:]
        index.reserveCapacity(collected.count)
        var maxLen = 0
        for (key, list) in collected {
            let sorted = list.sorted { $0.freq > $1.freq }
            var unique: [LexiconEntry] = []
            unique.reserveCapacity(min(sorted.count, Self.abbrBucketLimit))
            var seenWords = Set<String>()
            for entry in sorted where seenWords.insert(entry.word).inserted {
                unique.append(entry)
                if unique.count >= Self.abbrBucketLimit { break }
            }
            index[key] = unique
            maxLen = max(maxLen, key.count)
        }
        abbrBuckets = index
        maxAbbrLength = maxLen
    }

    // MARK: - 查询

    /// 拼音桶数量
    public var bucketCount: Int { binary?.bucketCount ?? buckets?.count ?? 0 }

    /// 用户词数量
    public var userWordCount: Int { userWords.count }

    /// 简拼桶数量
    public var abbrBucketCount: Int { binary?.abbrBucketCount ?? abbrBuckets?.count ?? 0 }

    @inline(__always)
    private func readU32(_ base: UnsafeRawPointer, _ off: Int) -> Int {
        Int(UInt32(littleEndian: base.loadUnaligned(fromByteOffset: off, as: UInt32.self)))
    }

    @inline(__always)
    private func readU16(_ base: UnsafeRawPointer, _ off: Int) -> Int {
        Int(UInt16(littleEndian: base.loadUnaligned(fromByteOffset: off, as: UInt16.self)))
    }

    /// 从二进制表取条目。boost 用于简拼的加权词频。
    @inline(__always)
    private func binaryEntry(_ bin: BinaryTable, base: UnsafeRawPointer, id: Int, boost: Double) -> LexiconEntry {
        let rec = base + bin.entryRecordsOff + id * 20
        let wordOff = readU32(rec, 0)
        let pyOff = readU32(rec, 4)
        let wordLen = readU16(rec, 8)
        let pyLen = readU16(rec, 10)
        let freq = Double(Float(bitPattern: UInt32(littleEndian: rec.loadUnaligned(fromByteOffset: 12, as: UInt32.self))))
        let bigramId = Int32(littleEndian: rec.loadUnaligned(fromByteOffset: 16, as: Int32.self))
        let blob = base + bin.blobOff
        let word = String(decoding: UnsafeRawBufferPointer(start: blob + wordOff, count: wordLen), as: UTF8.self)
        let pinyin = String(decoding: UnsafeRawBufferPointer(start: blob + pyOff, count: pyLen), as: UTF8.self)
        return LexiconEntry(word: word, pinyin: pinyin, freq: boost == 1 ? freq : freq * boost, bigramId: bigramId)
    }

    /// 二进制：按字节键查拼音桶
    private func binaryBucketLookup(_ bin: BinaryTable, base: UnsafeRawPointer, ptr: UnsafePointer<UInt8>, len: Int) -> Int? {
        var h: UInt64 = 0xCBF29CE484222325
        for i in 0..<len {
            h = (h ^ UInt64(ptr[i])) &* 0x100000001B3
        }
        var slot = Int(truncatingIfNeeded: h) & bin.hashMask
        let tableBase = base + bin.hashTableOff
        let recBase = base + bin.bucketRecordsOff
        let keysBase = base + bin.bucketKeysOff
        var probes = 0
        while probes <= bin.hashMask {
            let v = readU32(tableBase, slot * 4)
            if v == 0 { return nil }
            let bi = v - 1
            let rec = recBase + bi * 16
            let keyOff = readU32(rec, 0)
            let keyLen = readU16(rec, 4)
            if keyLen == len && memcmp(keysBase + keyOff, ptr, len) == 0 {
                return bi
            }
            slot = (slot + 1) & bin.hashMask
            probes += 1
        }
        return nil
    }

    /// 按字节键查全拼桶（key 为去掉单引号的拼音，如 "nihao"）
    public func lookupBytes(_ ptr: UnsafePointer<UInt8>, _ len: Int) -> [LexiconEntry]? {
        var baseEntries: [LexiconEntry]? = nil
        if let bin = binary {
            let found: [LexiconEntry]? = bin.data.withUnsafeBytes { raw -> [LexiconEntry]? in
                let base = raw.baseAddress!
                guard let bi = binaryBucketLookup(bin, base: base, ptr: ptr, len: len) else { return nil }
                let rec = base + bin.bucketRecordsOff + bi * 16
                let start = readU32(rec, 8)
                let count = readU16(rec, 12)
                guard count > 0 else { return nil }
                var list: [LexiconEntry] = []
                list.reserveCapacity(count)
                let itemsBase = base + bin.bucketItemsOff
                for k in 0..<count {
                    let eid = readU32(itemsBase, (start + k) * 4)
                    list.append(binaryEntry(bin, base: base, id: eid, boost: 1))
                }
                return list
            }
            baseEntries = found
        } else if let buckets {
            let key = String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
            baseEntries = buckets[key]
        }
        guard !userBuckets.isEmpty else { return baseEntries }
        return mergeUser(base: baseEntries, userBuckets: userBuckets, limit: Self.bucketLimit, ptr: ptr, len: len)
    }

    /// 二进制：按字节键查简拼桶
    private func binaryAbbrLookup(_ bin: BinaryTable, base: UnsafeRawPointer, ptr: UnsafePointer<UInt8>, len: Int) -> [LexiconEntry]? {
        var h: UInt64 = 0xCBF29CE484222325
        for i in 0..<len {
            h = (h ^ UInt64(ptr[i])) &* 0x100000001B3
        }
        var slot = Int(truncatingIfNeeded: h) & bin.abbrHashMask
        let tableBase = base + bin.abbrHashTableOff
        let recBase = base + bin.abbrRecordsOff
        let keysBase = base + bin.abbrKeysOff
        var probes = 0
        while probes <= bin.abbrHashMask {
            let v = readU32(tableBase, slot * 4)
            if v == 0 { return nil }
            let bi = v - 1
            let rec = recBase + bi * 16
            let keyOff = readU32(rec, 0)
            let keyLen = readU16(rec, 4)
            if keyLen == len && memcmp(keysBase + keyOff, ptr, len) == 0 {
                let start = readU32(rec, 8)
                let count = readU16(rec, 12)
                guard count > 0 else { return nil }
                var list: [LexiconEntry] = []
                list.reserveCapacity(count)
                let itemsBase = base + bin.abbrItemsOff
                for k in 0..<count {
                    let eid = readU32(itemsBase, (start + k) * 4)
                    let e = binaryEntry(bin, base: base, id: eid, boost: 1)
                    let boost = Self.abbrSpokenBoost[e.word] ?? 1
                    list.append(boost == 1 ? e : LexiconEntry(word: e.word, pinyin: e.pinyin, freq: e.freq * boost, bigramId: e.bigramId))
                }
                return list
            }
            slot = (slot + 1) & bin.abbrHashMask
            probes += 1
        }
        return nil
    }

    /// 简拼查询（字节）：key 为声母首字母串，例如 "xx"、"zg"
    public func lookupAbbreviationBytes(_ ptr: UnsafePointer<UInt8>, _ len: Int) -> [LexiconEntry]? {
        var baseEntries: [LexiconEntry]? = nil
        if let bin = binary {
            baseEntries = bin.data.withUnsafeBytes { raw in
                binaryAbbrLookup(bin, base: raw.baseAddress!, ptr: ptr, len: len)
            }
        } else if let abbrBuckets {
            let key = String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
            baseEntries = abbrBuckets[key]
        }
        guard !userAbbrBuckets.isEmpty else { return baseEntries }
        return mergeUser(base: baseEntries, userBuckets: userAbbrBuckets, limit: Self.abbrBucketLimit, ptr: ptr, len: len)
    }

    /// 合并用户词覆盖层：用户词优先，同名词去重（并保留基础词典的 bigramId），按权重降序取前 N。
    private func mergeUser(base: [LexiconEntry]?, userBuckets: [([UInt8], [LexiconEntry])], limit: Int, ptr: UnsafePointer<UInt8>, len: Int) -> [LexiconEntry]? {
        var userList: [LexiconEntry]? = nil
        for (keyBytes, list) in userBuckets where keyBytes.count == len {
            let same = keyBytes.withUnsafeBufferPointer { memcmp($0.baseAddress!, ptr, len) == 0 }
            if same { userList = list; break }
        }
        guard let userList else { return base }
        guard let baseList = base else { return userList }
        var baseBigramIds: [String: Int32] = [:]
        for entry in baseList where entry.bigramId >= 0 {
            baseBigramIds[entry.word] = entry.bigramId
        }
        let userWords = Set(userList.map { $0.word })
        var merged = userList.map { entry -> LexiconEntry in
            if entry.bigramId >= 0 { return entry }
            guard let bid = baseBigramIds[entry.word] else { return entry }
            return LexiconEntry(word: entry.word, pinyin: entry.pinyin, freq: entry.freq, bigramId: bid)
        }
        merged.append(contentsOf: baseList.filter { !userWords.contains($0.word) })
        merged.sort { $0.freq > $1.freq }
        if merged.count > limit { merged = Array(merged.prefix(limit)) }
        return merged
    }

    /// key 为去掉单引号的拼音串，例如 "nihao"。
    public func lookup(_ key: String) -> [LexiconEntry]? {
        var k = key
        return k.withUTF8 { buf in lookupBytes(buf.baseAddress!, buf.count) }
    }

    /// 简拼查询：key 为声母首字母串，例如 "xx"（谢谢/学校/学习 …）、"zg"（中国/这个 …）。
    public func lookupAbbreviation(_ key: String) -> [LexiconEntry]? {
        var k = key
        return k.withUTF8 { buf in lookupAbbreviationBytes(buf.baseAddress!, buf.count) }
    }

    /// 判断字节串是否为合法音节（单字拼音）
    public func isSyllableBytes(_ ptr: UnsafePointer<UInt8>, _ len: Int) -> Bool {
        if let bin = binary {
            return bin.data.withUnsafeBytes { raw -> Bool in
                let base = raw.baseAddress!
                guard let bi = binaryBucketLookup(bin, base: base, ptr: ptr, len: len) else { return false }
                let rec = base + bin.bucketRecordsOff + bi * 16
                let flags = rec.loadUnaligned(fromByteOffset: 6, as: UInt8.self)
                return flags & 1 != 0
            }
        }
        let key = String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
        return syllableSet.contains(key)
    }

    public func isSyllable(_ s: String) -> Bool {
        var k = s
        return k.withUTF8 { buf in isSyllableBytes(buf.baseAddress!, buf.count) }
    }

    // MARK: - 用户词库

    /// 加载用户词库；文件不存在不是错误。
    @discardableResult
    public func loadUserDictionary(from url: URL = Lexicon.defaultUserDictionaryURL) -> Int {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
        var loaded = 0
        content.enumerateLines { line, _ in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { return }
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3,
                  let freq = Double(parts[2]), freq.isFinite, freq > 0 else { return }
            let word = String(parts[0])
            let pinyin = String(parts[1])
            let key = pinyin.replacingOccurrences(of: "'", with: "")
            guard !word.isEmpty, !key.isEmpty else { return }
            // 词库重建后词频尺度会变，旧词库文件里存的绝对权重可能已经偏小；
            // 用户词一律至少拿到当前默认权重，保证学过的词仍在同音候选里排第一。
            let effective = max(freq, self.defaultUserWordFrequency())
            self.insertUserWord(word: word, pinyin: pinyin, freq: effective)
            loaded += 1
        }
        return loaded
    }

    /// 记住一个用户词（权重高到足以让它在同拼音候选里排第一）。
    @discardableResult
    public func addUserWord(_ word: String, pinyin: String, freq: Double? = nil) -> Bool {
        let key = pinyin.replacingOccurrences(of: "'", with: "")
        guard !word.isEmpty, !key.isEmpty else { return false }
        let weight = freq ?? defaultUserWordFrequency()
        guard weight.isFinite, weight > 0 else { return false }
        insertUserWord(word: word, pinyin: pinyin, freq: weight)
        return true
    }

    /// 删除一个用户词（只改内存；需要持久化请随后调用 `saveUserDictionary`）。
    /// 返回 false 表示本来就没有这个词。
    @discardableResult
    public func removeUserWord(_ word: String) -> Bool {
        guard let old = userWords[word] else { return false }
        removeUserWordFromBuckets(word: word, pinyin: old.pinyin)
        userWords.removeValue(forKey: word)
        return true
    }

    /// 把用户词库写回磁盘（调用方保证目录可写）。
    @discardableResult
    public func saveUserDictionary(to url: URL = Lexicon.defaultUserDictionaryURL) -> Bool {
        let dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let lines = userWords
                .sorted { $0.value.freq > $1.value.freq }
                .map { "\($0.key)\t\($0.value.pinyin)\t\($0.value.freq)" }
            let text = lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
            try text.write(to: url, atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }

    // MARK: - 用户数据导出 / 导入（迁移用）

    /// 当前用户词快照，按权重降序
    public var userWordList: [(word: String, pinyin: String, freq: Double)] {
        userWords.map { (word: $0.key, pinyin: $0.value.pinyin, freq: $0.value.freq) }
            .sorted { $0.freq > $1.freq }
    }

    /// 导出为用户可读、可迁移的文本：带 `#` 注释头，正文每行 `词<TAB>拼音<TAB>权重`。
    /// 与 `user_lexicon.tsv` 正文格式一致，因此导出的文件也能直接当用户词库使用。
    public func exportUserDictionaryText(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let snapshot = userWordList
        var lines: [String] = [
            "# PinyinX 用户词库导出 v1",
            "# 导出时间：\(formatter.string(from: date))",
            "# 词条数：\(snapshot.count)",
            "# 每行格式：词<TAB>拼音<TAB>权重；以 # 开头为注释，导入时忽略",
        ]
        for item in snapshot {
            // 权重取整：导出文件给人看也整洁，导入时会按当前词典尺度重新兜底
            lines.append("\(item.word)\t\(item.pinyin)\t\(String(format: "%.0f", item.freq))")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// 清空当前内存中的用户词（不写磁盘；需要持久化请随后调用 `saveUserDictionary`）。
    /// 二进制与 TSV 模式都把用户词放在独立覆盖层，因此清空不会影响基础词典条目。
    public func clearUserDictionary() {
        userWords.removeAll()
        userBuckets.removeAll()
        userAbbrBuckets.removeAll()
    }

    /// 导入用户词库文件（导出文件或任何 `词<TAB>拼音[<TAB>权重]` 的纯文本）。
    /// - `.merge`：保留现有用户词，同名（同「词」）覆盖权重；
    /// - `.replace`：先清空现有用户词再导入（文件无有效词条时直接报错、不清空）。
    /// 只改内存，不写磁盘；无论成功失败都不会破坏已有用户词。
    @discardableResult
    public func importUserDictionary(from url: URL, mode: UserDictionaryImportMode = .merge) throws -> UserDictionaryImportSummary {
        guard let data = try? Data(contentsOf: url), let text = Self.decodeUserData(data) else {
            throw UserDictionaryImportError.unreadable
        }
        var parsed: [(word: String, pinyin: String, freq: Double?)] = []
        var skipped = 0
        for rawLine in text.split(whereSeparator: \.isNewline) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("\u{FEFF}") {
                line.removeFirst()
                line = line.trimmingCharacters(in: .whitespaces)
            }
            if line.isEmpty || line.hasPrefix("#") { continue }
            var fields = line.split(separator: "\t", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            if fields.count < 2 {
                // 兼容手工输入的「词 拼音 [权重]」，用空格/逗号/分号分隔
                fields = line.split(whereSeparator: { " \t,;，；".contains($0) }).map(String.init)
            }
            guard fields.count >= 2 else { skipped += 1; continue }
            let word = fields[0]
            let pinyin = fields[1].lowercased().replacingOccurrences(of: " ", with: "")
            let key = pinyin.replacingOccurrences(of: "'", with: "")
            guard !word.isEmpty, word.count <= 16, !key.isEmpty,
                  pinyin.allSatisfy({ ($0 >= "a" && $0 <= "z") || $0 == "'" }) else {
                skipped += 1
                continue
            }
            var freq: Double? = nil
            if fields.count >= 3, !fields[2].isEmpty {
                guard let f = Double(fields[2]), f.isFinite, f > 0 else { skipped += 1; continue }
                freq = f
            }
            parsed.append((word, pinyin, freq))
        }
        guard !parsed.isEmpty else {
            throw UserDictionaryImportError.noValidEntries(skipped: skipped)
        }

        var replacedCount = 0
        if mode == .replace {
            replacedCount = userWords.count
            clearUserDictionary()
        }
        var added = 0
        var updated = 0
        let floorWeight = defaultUserWordFrequency()
        for item in parsed {
            if userWords[item.word] != nil { updated += 1 } else { added += 1 }
            // 与 loadUserDictionary 一致：用户词至少拿到当前默认权重，避免旧尺度文件权重偏小
            let weight = max(item.freq ?? floorWeight, floorWeight)
            insertUserWord(word: item.word, pinyin: item.pinyin, freq: weight)
        }
        return UserDictionaryImportSummary(
            fileEntries: parsed.count,
            added: added,
            updated: updated,
            skipped: skipped,
            replacedCount: replacedCount
        )
    }

    private static func decodeUserData(_ data: Data) -> String? {
        if data.isEmpty { return "" }
        if let s = String(data: data, encoding: .utf8) { return s }
        if let s = String(data: data, encoding: .utf16) { return s }
        // GB18030 兜底：中文环境下手写/表格另存的文本常见编码
        let cfEnc = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        if let s = String(data: data, encoding: String.Encoding(rawValue: cfEnc)) { return s }
        return nil
    }

    private func defaultUserWordFrequency() -> Double {
        // 以词典里最高词频为基准（旧词库没有 maxEntryFrequency 时兜底 1_000_000）
        max(maxEntryFrequency * 5, 1_000_000)
    }

    private func insertUserWord(word: String, pinyin: String, freq: Double) {
        let key = pinyin.replacingOccurrences(of: "'", with: "")
        guard !key.isEmpty else { return }
        if let old = userWords[word], old.pinyin != pinyin {
            removeUserWordFromBuckets(word: word, pinyin: old.pinyin)
        }
        let entry = LexiconEntry(word: word, pinyin: pinyin, freq: freq)
        let keyBytes = Array(key.utf8)
        mergeIntoUserBucket(&userBuckets, keyBytes: keyBytes, entry: entry, limit: Self.bucketLimit)
        userWords[word] = (pinyin, freq)
        maxKeyLength = max(maxKeyLength, key.count)
        maxCharCount = max(maxCharCount, entry.charCount)

        // 用户词同步加入简拼索引，学过的词用声母也能打出来（如 宇叔 → ys）
        if let abbrKey = Self.abbreviationKey(forPinyin: pinyin, charCount: entry.charCount) {
            let abbrBytes = Array(abbrKey.utf8)
            mergeIntoUserBucket(&userAbbrBuckets, keyBytes: abbrBytes, entry: entry, limit: Self.abbrBucketLimit)
            maxAbbrLength = max(maxAbbrLength, abbrKey.count)
        }
    }

    private func removeUserWordFromBuckets(word: String, pinyin: String) {
        let oldKey = pinyin.replacingOccurrences(of: "'", with: "")
        if !oldKey.isEmpty {
            removeWord(word, from: &userBuckets, keyBytes: Array(oldKey.utf8))
        }
        if let oldAbbr = Self.abbreviationKey(forPinyin: pinyin, charCount: word.count) {
            removeWord(word, from: &userAbbrBuckets, keyBytes: Array(oldAbbr.utf8))
        }
    }

    private func removeWord(_ word: String, from buckets: inout [([UInt8], [LexiconEntry])], keyBytes: [UInt8]) {
        guard let idx = buckets.firstIndex(where: { $0.0 == keyBytes }) else { return }
        var list = buckets[idx].1
        list.removeAll { $0.word == word }
        if list.isEmpty {
            buckets.remove(at: idx)
        } else {
            buckets[idx].1 = list
        }
    }

    private func mergeIntoUserBucket(_ buckets: inout [([UInt8], [LexiconEntry])], keyBytes: [UInt8], entry: LexiconEntry, limit: Int) {
        if let idx = buckets.firstIndex(where: { $0.0 == keyBytes }) {
            var list = buckets[idx].1
            list.removeAll { $0.word == entry.word }
            list.append(entry)
            list.sort { $0.freq > $1.freq }
            if list.count > limit { list = Array(list.prefix(limit)) }
            buckets[idx].1 = list
        } else {
            buckets.append((keyBytes, [entry]))
        }
    }
}
