import Foundation

/// 音节级「误击模型」：给定用户实际敲出的字母片段（可能拼错），反查它可能原本想打的合法音节及误击代价。
///
/// 误击类型（代价单位 = 1 次按键失误，解码时再乘 `typoPenalty` 折算成分数）：
/// - 左右邻键按错（如想按 S 却按了 A / D）：0.7
/// - 同手上下/斜邻键按错（如 S 按成 W / E / Z / X）：0.9
/// - 远键按错：1.4
/// - 多按一记（相邻重复字母，如 hao → haoo / hhao）：0.5
/// - 多按了一个别的字母：0.9
/// - 漏按一个字母（如 guo → go、ni → n）：0.9
/// - 相邻两字母颠倒（如 nihao → niaho）：0.8
/// - 模糊音（zh↔z / ch↔c / sh↔s / n↔l / in↔ing / en↔eng / an↔ang / ian↔iang / uan↔uang）：0.7
///
/// 音节是封闭集合（词典里的 409 个合法音节），所以可以离线把「每个音节的 1 次误击变异」全部展开成反查表，
/// 运行时只需对输入片段做 O(1) 字典查询，不需要做通用的编辑距离搜索。
public final class SyllableTypoTable {
    public struct Correction: Equatable, Sendable {
        public let syllable: String
        public let cost: Double
    }

    /// 误击代价常量（供测试与调参引用）
    public enum Cost {
        public static let horizontalNeighbor = 0.7   // 左右邻键（如想按 S 却按了 A / D）
        public static let otherNeighbor = 0.9        // 同手上下/斜邻键（如 S 按成 W / E / Z / X）
        public static let farKey = 1.4               // 远键
        public static let duplicateKey = 0.5         // 相邻重复字母（多按一记）
        public static let extraKey = 0.9             // 多按了别的字母
        public static let missingKey = 0.8           // 漏按一个字母
        public static let transpose = 0.85           // 相邻颠倒
        public static let fuzzySound = 0.7           // 模糊音
    }

    /// 实际敲出的片段 → 可能想打的音节（按代价升序）
    private let table: [String: [Correction]]
    /// 全部合法音节的前缀集合（含完整音节本身），用于判断「输入是不是还没打完的正常拼音」
    private let prefixes: Set<String>
    public var keyCount: Int { table.count }

    private let total: Int
    public var totalCorrections: Int { total }

    public init(syllables: [String]) {
        let set = Set(syllables)
        let letters: [Character] = Array("abcdefghijklmnopqrstuvwxyz")
        // 先扁平存 "typed\u{1}syllable" → 最小代价，避免嵌套字典的写时复制开销
        var flat: [String: Double] = [:]
        flat.reserveCapacity(syllables.count * 220)

        @inline(__always)
        func record(_ typed: String, _ syllable: String, _ cost: Double) {
            let key = typed + "\u{1}" + syllable
            if let old = flat[key] {
                if cost < old { flat[key] = cost }
            } else {
                flat[key] = cost
            }
        }

        for s in syllables {
            let chars = Array(s)
            let len = chars.count
            guard len >= 1 else { continue }

            // 1) 漏按一个字母：typed 比音节少一个字母
            if len > 1 {
                for k in 0..<len {
                    var t = chars
                    t.remove(at: k)
                    record(String(t), s, Cost.missingKey)
                }
            }

            // 2) 多按一个字母：typed 比音节多一个字母
            for k in 0...len {
                for c in letters {
                    var t = chars
                    t.insert(c, at: k)
                    let dup = (k > 0 && chars[k - 1] == c) || (k < len && chars[k] == c)
                    record(String(t), s, dup ? Cost.duplicateKey : Cost.extraKey)
                }
            }

            // 3) 按错键：typed 与音节同长度、一个字母不同（代价取决于两键在 QWERTY 上的距离）
            for k in 0..<len {
                for c in letters where c != chars[k] {
                    let cost = Self.keySubstitutionCost(chars[k], c)
                    var t = chars
                    t[k] = c
                    record(String(t), s, cost)
                }
            }

            // 4) 相邻两字母颠倒
            if len > 1 {
                for k in 0..<(len - 1) where chars[k] != chars[k + 1] {
                    var t = chars
                    t.swapAt(k, k + 1)
                    record(String(t), s, Cost.transpose)
                }
            }

            // 5) 模糊音（整音节替换）
            for variant in Self.fuzzyVariants(of: s) where set.contains(variant) {
                record(variant, s, Cost.fuzzySound)
            }
        }

        // 按 typed 分组，组内按代价升序
        var grouped: [String: [(String, Double)]] = [:]
        grouped.reserveCapacity(64_000)
        for (key, cost) in flat {
            guard let sep = key.firstIndex(of: "\u{1}") else { continue }
            let typed = String(key[key.startIndex..<sep])
            let syllable = String(key[key.index(after: sep)...])
            grouped[typed, default: []].append((syllable, cost))
        }
        var result: [String: [Correction]] = [:]
        result.reserveCapacity(grouped.count)
        var total = 0
        for (typed, list) in grouped {
            let sorted = list.sorted { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 < $1.1 }
            result[typed] = sorted.map { Correction(syllable: $0.0, cost: $0.1) }
            total += sorted.count
        }
        self.table = result
        self.total = total
        var pref = Set<String>()
        pref.reserveCapacity(4096)
        for s in syllables {
            var cur = ""
            for ch in s {
                cur.append(ch)
                pref.insert(cur)
            }
        }
        self.prefixes = pref
    }

    /// typed 是否是某个合法音节（或合法音节本身完整）的前缀
    @inline(__always)
    public func isSyllablePrefix(_ typed: String) -> Bool {
        prefixes.contains(typed)
    }

    /// 给定实际敲出的字母片段，返回它可能对应的音节与代价；没有误击候选时返回 nil。
    @inline(__always)
    public func corrections(for typed: String) -> [Correction]? {
        table[typed]
    }

    // MARK: - QWERTY 键位距离

    /// 三行键位及横向错位（以键宽为 1，标准 QWERTY 错位：上排 0、中排 0.25、下排 0.75）
    private static let keyRows: [[Character]] = [
        Array("qwertyuiop"),
        Array("asdfghjkl"),
        Array("zxcvbnm"),
    ]
    private static let rowOffset: [Double] = [0.0, 0.25, 0.75]
    private static let keyPositions: [Character: (x: Double, y: Double)] = {
        var map: [Character: (x: Double, y: Double)] = [:]
        for (row, keys) in keyRows.enumerated() {
            for (col, ch) in keys.enumerated() {
                map[ch] = (Double(col) + rowOffset[row], Double(row))
            }
        }
        return map
    }()

    /// 把 intended 按成了 typed 的代价：左右邻 0.7、同手斜/上下邻 0.9、远键 1.4。
    /// 例如想按 S（中排第 2 键）却按了 A / D → 0.7；按了 W / E / Z / X → 0.9。
    public static func keySubstitutionCost(_ intended: Character, _ typed: Character) -> Double {
        guard let a = keyPositions[intended], let b = keyPositions[typed] else { return Cost.farKey }
        let dx = abs(a.x - b.x)
        let dy = abs(a.y - b.y)
        if dy == 0 && dx <= 1.001 { return Cost.horizontalNeighbor }
        let dist = (dx * dx + dy * dy).squareRoot()
        if dy <= 1 && dist <= 1.3 { return Cost.otherNeighbor }
        return Cost.farKey
    }

    /// 模糊音变体：前后鼻音、平翘舌、n/l 声母等整音节替换（结果还需是合法音节才收录）
    static func fuzzyVariants(of s: String) -> [String] {
        var out: [String] = []
        // 平翘舌：zh↔z、ch↔c、sh↔s
        for (long, short) in [("zh", "z"), ("ch", "c"), ("sh", "s")] {
            if s.hasPrefix(long) {
                out.append(short + s.dropFirst(long.count))
            } else if s.hasPrefix(short) {
                out.append(long + s.dropFirst(short.count))
            }
        }
        // n↔l 声母
        if s.hasPrefix("n") { out.append("l" + s.dropFirst()) }
        if s.hasPrefix("l") { out.append("n" + s.dropFirst()) }
        // 前后鼻音 / 韵尾
        for (a, b) in [("iang", "ian"), ("ian", "iang"), ("uang", "uan"), ("uan", "uang"),
                       ("ing", "in"), ("in", "ing"), ("eng", "en"), ("en", "eng"),
                       ("ang", "an"), ("an", "ang")] {
            if s.hasSuffix(a) {
                out.append(String(s.dropLast(a.count)) + b)
            }
        }
        return out
    }
}
