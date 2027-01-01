import Foundation
import CoreFoundation

/// 搜狗输入法用户词库解析：
/// 1. 新版备份二进制 SGPU（搜狗「词库管理 → 备份用户词库」/ sgpybin）；
/// 2. 导出的文本词库（词,拼音 / 词 拼音 / 拼音 词 词频 / 纯词表，UTF-8、UTF-16、GB18030）；
/// 3. 自定义短语（nihao,1=你好 / nihao=1,你好）。
///
/// 解析结果只包含「词 + 可选拼音 + 可选词频」；没有拼音的词条由 Lexicon 用单字默认读音兜底注音。
public enum SogouDictionary {
    public struct Entry: Sendable {
        public let word: String
        /// 已规范化的拼音（小写 a-z；音节间用单引号分隔；源文件未分音节时不含引号）
        public let pinyin: String?
        public let freq: Double?

        public init(word: String, pinyin: String?, freq: Double? = nil) {
            self.word = word
            self.pinyin = pinyin
            self.freq = freq
        }
    }

    // MARK: - 入口

    /// 自动识别二进制 SGPU 或文本格式。
    public static func parse(data: Data) throws -> [Entry] {
        guard !data.isEmpty else { return [] }
        if data.count >= 4, data[data.startIndex] == 0x53, data[data.startIndex + 1] == 0x47,
           data[data.startIndex + 2] == 0x50, data[data.startIndex + 3] == 0x55 {
            return try parseSGPU(data)
        }
        // 搜狗细胞词库（.scel）：40 15 00 00 开头，暂不支持
        if data.count >= 4, data[data.startIndex] == 0x40, data[data.startIndex + 1] == 0x15 {
            throw UserDictionaryImportError.unsupportedFormat("暂不支持搜狗细胞词库（.scel）。请在搜狗输入法「词库管理」里把用户词库导出为文本或备份（SGPU）后再导入。")
        }
        guard let text = decodeText(data) else {
            throw UserDictionaryImportError.unreadable
        }
        return parseText(text)
    }

    public static func parseText(_ text: String) -> [Entry] {
        var result: [Entry] = []
        result.reserveCapacity(256)
        for rawLine in text.split(whereSeparator: \.isNewline) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("\u{FEFF}") {
                line.removeFirst()
                line = line.trimmingCharacters(in: .whitespaces)
            }
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("//") { continue }
            if let entry = parseLine(line) {
                result.append(entry)
            }
        }
        return result
    }

    // MARK: - 文本解析

    private static func parseLine(_ line: String) -> Entry? {
        // 自定义短语：code,1=词 或 code=1,词
        if let eqIndex = line.firstIndex(of: "=") {
            let left = String(line[..<eqIndex])
            let right = String(line[line.index(after: eqIndex)...])
            if let entry = parsePhrase(left: left, right: right) {
                return entry
            }
        }
        // 先按常见分隔符切段（逗号 / Tab / 分号 / 竖线）
        let rawChunks = line.split(whereSeparator: { ",\t，;；|".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !rawChunks.isEmpty else { return nil }

        // 每段内部可能还夹着空格（"你好 ni hao" / "zhongguo 中国 98765"），再按空白细分为 token
        var word: String?
        var pinyinParts: [String] = []
        var freq: Double?
        for chunk in rawChunks {
            let tokens = chunk.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\u{3000}" }).map(String.init)
            for token in tokens {
                if let py = normalizePinyin(token) {
                    // 保留相邻重复音节（如 谢谢 xie xie / 爸爸 ba ba）
                    pinyinParts.append(py)
                } else if isWordToken(token) {
                    if word != nil {
                        // 一行里出现两个以上的词：多为表头/说明文字，放弃整行
                        return nil
                    }
                    word = token
                } else if let f = Double(token), f.isFinite, f >= 0 {
                    if freq == nil { freq = f }
                } else {
                    // 不认识的片段（说明文字等）：整行视为无效
                    return nil
                }
            }
        }
        guard let word, !word.isEmpty else { return nil }
        let pinyin = pinyinParts.isEmpty ? nil : pinyinParts.joined(separator: "'")
        return Entry(word: word, pinyin: pinyin, freq: freq)
    }

    private static func parsePhrase(left: String, right: String) -> Entry? {
        // 左侧 "nihao,1" / 右侧 "你好"；或左侧 "nihao" / 右侧 "1,你好"
        func splitFields(_ s: String) -> [String] {
            s.split(whereSeparator: { $0 == "," || $0 == "，" }).map { $0.trimmingCharacters(in: .whitespaces) }
        }
        let lf = splitFields(left)
        let rf = splitFields(right)
        var code: String?
        var word: String?
        if lf.count == 2, Int(lf[1]) != nil, rf.count == 1 {
            code = lf[0]
            word = rf[0]
        } else if lf.count == 1, rf.count == 2, Int(rf[0]) != nil {
            code = lf[0]
            word = rf[1]
        } else {
            return nil
        }
        guard let word, !word.isEmpty, word.count <= 32,
              word.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else { return nil }
        let pinyin = code.flatMap { normalizePinyin($0) }
        return Entry(word: word, pinyin: pinyin, freq: nil)
    }

    /// 是否像「词」：至少包含一个非 ASCII 字符（汉字/假名等）
    private static func isWordToken(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 32 else { return false }
        return s.unicodeScalars.contains { $0.value >= 0x80 }
    }

    /// 规范化拼音：小写、去声调符号与声调数字、ü/u: → v、lue/nue → lve/nve，
    /// 空格/横线/撇号统一成音节分隔符 `'`（无分隔符则保持连写）。
    public static func normalizePinyin(_ raw: String) -> String? {
        let lowered = raw.lowercased()
        var out = String()
        out.reserveCapacity(lowered.count)
        var lastWasSep = false
        for ch in lowered {
            if let mapped = toneMap[ch] {
                out.append(mapped)
                lastWasSep = false
                continue
            }
            switch ch {
            case "a"..."z":
                out.append(ch)
                lastWasSep = false
            case "ü":
                out.append("v")
                lastWasSep = false
            case ":", "：":
                // u: 的冒号 —— 把前面的 u 改成 v
                if out.last == "u" {
                    out.removeLast()
                    out.append("v")
                }
            case "'", "’", "‘", " ", "\t", "-", "_", "·", "・":
                if !out.isEmpty, !lastWasSep {
                    out.append("'")
                    lastWasSep = true
                }
            case "0"..."5":
                // 声调数字
                continue
            default:
                // 其它字符（汉字、标点、字母数字混排）→ 不是拼音
                return nil
            }
        }
        while out.hasSuffix("'") { out.removeLast() }
        guard !out.isEmpty else { return nil }
        // 修正 lue/nue（词典里用 lve/nve）
        let parts = out.split(separator: "'", omittingEmptySubsequences: true).map(String.init)
        let fixed = parts.map { p -> String in
            switch p {
            case "lue": return "lve"
            case "nue": return "nve"
            default: return p
            }
        }
        return fixed.joined(separator: "'")
    }

    private static let toneMap: [Character: Character] = [
        "ā": "a", "á": "a", "ǎ": "a", "à": "a",
        "ē": "e", "é": "e", "ě": "e", "è": "e",
        "ī": "i", "í": "i", "ǐ": "i", "ì": "i",
        "ō": "o", "ó": "o", "ǒ": "o", "ò": "o",
        "ū": "u", "ú": "u", "ǔ": "u", "ù": "u",
        "ǖ": "v", "ǘ": "v", "ǚ": "v", "ǜ": "v",
        "ń": "n", "ň": "n", "ǹ": "n", "ḿ": "m",
    ]

    private static func decodeText(_ data: Data) -> String? {
        // 只在显式 UTF-16 BOM 存在时才按 UTF-16 解码，避免任意偶数长度二进制被误解码成乱码
        if data.count >= 2 {
            let b0 = data[data.startIndex]
            let b1 = data[data.startIndex + 1]
            if (b0 == 0xFF && b1 == 0xFE) || (b0 == 0xFE && b1 == 0xFF) {
                return String(data: data, encoding: .utf16)
            }
        }
        if let s = String(data: data, encoding: .utf8) {
            // 含 NUL 的“文本”大概率是其它二进制格式
            if s.utf8.contains(0) { return nil }
            return s
        }
        guard !data.contains(0) else { return nil }
        let cfEnc = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        if let s = String(data: data, encoding: String.Encoding(rawValue: cfEnc)) { return s }
        return nil
    }

    // MARK: - SGPU 二进制（sgpybin）

    /// 搜狗备份里的音节编号表（与 imewlconverter 的 PINYIN_DATA 一致：411 个音节 + 26 字母 + 10 数字 + '#'，共 450 项）。
    public static let sgpuPinyinTable: [String] = [
        "a", "ai", "an", "ang", "ao", "ba", "bai", "ban", "bang", "bao", "bei", "ben", "beng", "bi", "bian", "biao",
        "bie", "bin", "bing", "bo", "bu", "ca", "cai", "can", "cang", "cao", "ce", "cen", "ceng", "cha", "chai", "chan",
        "chang", "chao", "che", "chen", "cheng", "chi", "chong", "chou", "chu", "chua", "chuai", "chuan", "chuang", "chui", "chun", "chuo",
        "ci", "cong", "cou", "cu", "cuan", "cui", "cun", "cuo", "da", "dai", "dan", "dang", "dao", "de", "dei", "den",
        "deng", "di", "dia", "dian", "diao", "die", "ding", "diu", "dong", "dou", "du", "duan", "dui", "dun", "duo", "e",
        "ei", "en", "eng", "er", "fa", "fan", "fang", "fei", "fen", "feng", "fiao", "fo", "fou", "fu", "ga", "gai",
        "gan", "gang", "gao", "ge", "gei", "gen", "geng", "gong", "gou", "gu", "gua", "guai", "guan", "guang", "gui", "gun",
        "guo", "ha", "hai", "han", "hang", "hao", "he", "hei", "hen", "heng", "hong", "hou", "hu", "hua", "huai", "huan",
        "huang", "hui", "hun", "huo", "ji", "jia", "jian", "jiang", "jiao", "jie", "jin", "jing", "jiong", "jiu", "ju", "juan",
        "jue", "jun", "ka", "kai", "kan", "kang", "kao", "ke", "kei", "ken", "keng", "kong", "kou", "ku", "kua", "kuai",
        "kuan", "kuang", "kui", "kun", "kuo", "la", "lai", "lan", "lang", "lao", "le", "lei", "leng", "li", "lia", "lian",
        "liang", "liao", "lie", "lin", "ling", "liu", "lo", "long", "lou", "lu", "luan", "lve", "lun", "luo", "lv", "ma",
        "mai", "man", "mang", "mao", "me", "mei", "men", "meng", "mi", "mian", "miao", "mie", "min", "ming", "miu", "mo",
        "mou", "mu", "na", "nai", "nan", "nang", "nao", "ne", "nei", "nen", "neng", "ni", "nian", "niang", "niao", "nie",
        "nin", "ning", "niu", "nong", "nou", "nu", "nuan", "nve", "nun", "nuo", "nv", "o", "ou", "pa", "pai", "pan",
        "pang", "pao", "pei", "pen", "peng", "pi", "pian", "piao", "pie", "pin", "ping", "po", "pou", "pu", "qi", "qia",
        "qian", "qiang", "qiao", "qie", "qin", "qing", "qiong", "qiu", "qu", "quan", "que", "qun", "ran", "rang", "rao", "re",
        "ren", "reng", "ri", "rong", "rou", "ru", "rua", "ruan", "rui", "run", "ruo", "sa", "sai", "san", "sang", "sao",
        "se", "sen", "seng", "sha", "shai", "shan", "shang", "shao", "she", "shei", "shen", "sheng", "shi", "shou", "shu", "shua",
        "shuai", "shuan", "shuang", "shui", "shun", "shuo", "si", "song", "sou", "su", "suan", "sui", "sun", "suo", "ta", "tai",
        "tan", "tang", "tao", "te", "tei", "teng", "ti", "tian", "tiao", "tie", "ting", "tong", "tou", "tu", "tuan", "tui",
        "tun", "tuo", "wa", "wai", "wan", "wang", "wei", "wen", "weng", "wo", "wu", "xi", "xia", "xian", "xiang", "xiao",
        "xie", "xin", "xing", "xiong", "xiu", "xu", "xuan", "xue", "xun", "ya", "yan", "yang", "yao", "ye", "yi", "yin",
        "ying", "yo", "yong", "you", "yu", "yuan", "yue", "yun", "za", "zai", "zan", "zang", "zao", "ze", "zei", "zen",
        "zeng", "zha", "zhai", "zhan", "zhang", "zhao", "zhe", "zhei", "zhen", "zheng", "zhi", "zhong", "zhou", "zhu", "zhua", "zhuai",
        "zhuan", "zhuang", "zhui", "zhun", "zhuo", "zi", "zong", "zou", "zu", "zuan", "zui", "zun", "zuo", "a", "b", "c",
        "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n", "o", "p", "q", "r", "s",
        "t", "u", "v", "w", "x", "y", "z", "0", "1", "2", "3", "4", "5", "6", "7", "8",
        "9", "#",
    ]

    static func parseSGPU(_ data: Data) throws -> [Entry] {
        guard data.count >= 0x50 else {
            throw UserDictionaryImportError.corruptFile("SGPU 文件过短")
        }
        return try data.withUnsafeBytes { raw -> [Entry] in
            let base = raw.bindMemory(to: UInt8.self)
            func u16(_ off: Int) -> Int {
                Int(UInt16(base[off])) | (Int(UInt16(base[off + 1])) << 8)
            }
            func u32(_ off: Int) -> Int {
                Int(UInt32(base[off])) | (Int(UInt32(base[off + 1])) << 8)
                    | (Int(UInt32(base[off + 2])) << 16) | (Int(UInt32(base[off + 3])) << 24)
            }
            let idxBegin = u32(0x38)
            let idxSize = u32(0x3C)
            let count = u32(0x40)
            let dictBegin = u32(0x44)
            let dictUsed = u32(0x4C)
            guard count >= 0, count <= 2_000_000 else {
                throw UserDictionaryImportError.corruptFile("SGPU 词条数异常：\(count)")
            }
            guard idxSize >= count * 4 else {
                throw UserDictionaryImportError.corruptFile("SGPU 索引区长度小于词条数所需空间")
            }
            guard idxBegin >= 0, idxBegin <= data.count, count * 4 <= data.count - idxBegin,
                  dictBegin >= 0, dictBegin <= data.count, dictUsed <= data.count - dictBegin else {
                throw UserDictionaryImportError.corruptFile("SGPU 索引或词条区越界")
            }
            let dictEnd = dictBegin + dictUsed
            var entries: [Entry] = []
            entries.reserveCapacity(count)
            for i in 0..<count {
                let off = u32(idxBegin + 4 * i)
                let pos = dictBegin + off
                guard off >= 0, pos >= dictBegin, pos + 13 <= dictEnd else { continue }
                let pinyinBytes = u16(pos + 9)
                let n = pinyinBytes / 2
                guard n >= 0, n <= 64, pos + 13 + 2 * n <= dictEnd else { continue }
                var syllables: [String] = []
                syllables.reserveCapacity(n)
                var validPinyin = true
                for j in 0..<n {
                    let code = u16(pos + 11 + 2 * j)
                    if code < sgpuPinyinTable.count {
                        syllables.append(sgpuPinyinTable[code])
                    } else {
                        // 遇到未知音节码时整体作废，交由上层按单字默认读音兜底，避免产出残缺拼音
                        validPinyin = false
                        break
                    }
                }
                let wordPos = pos + 13 + 2 * n
                guard wordPos + 2 <= dictEnd else { continue }
                let wordSize = u16(wordPos)
                guard wordSize >= 2, wordSize % 2 == 0, wordPos + 2 + wordSize <= dictEnd else { continue }
                let start = wordPos + 2
                let unitCount = wordSize / 2
                var units: [UInt16] = []
                units.reserveCapacity(unitCount)
                for k in 0..<unitCount {
                    units.append(UInt16(base[start + 2 * k]) | (UInt16(base[start + 2 * k + 1]) << 8))
                }
                let word = String(decoding: units, as: UTF16.self)
                let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let pinyin = (validPinyin && !syllables.isEmpty) ? syllables.joined(separator: "'") : nil
                entries.append(Entry(word: trimmed, pinyin: pinyin, freq: nil))
            }
            return entries
        }
    }
}
