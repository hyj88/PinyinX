import Foundation
import PinyinEngine

// 引擎命令行检查工具：
//   PinyinXCheck nihao zhongguo "woyaoxuexipinyin"
//   PinyinXCheck --all yushu          // 打印全部候选（含分段候选与剩余拼音）
//   PinyinXCheck --simulate yushu --picks 宇,叔   // 模拟分段选词 + 用户词学习
//   PinyinXCheck --grid yu            // 验证 ↓ 展开多行网格的导航/数字选词/收起
//   PinyinXCheck --bench
//   PINYINX_LEXICON=/path/to/lexicon.bin PinyinXCheck ...

var lexiconPath = ProcessInfo.processInfo.environment["PINYINX_LEXICON"] ?? (FileManager.default.fileExists(atPath: "data/lexicon.bin") ? "data/lexicon.bin" : "data/lexicon.tsv")
var inputs: [String] = []
var benchMode = false
var showAll = false
var simulateRaw: String?
var simulatePicks: [String] = []
var gridRaw: String?
var sogouPath: String?

var argIndex = 1
let allArgs = CommandLine.arguments
while argIndex < allArgs.count {
    let arg = allArgs[argIndex]
    if arg == "--sogou", argIndex + 1 < allArgs.count {
        sogouPath = allArgs[argIndex + 1]
        argIndex += 2
        continue
    }
    if arg == "--lexicon", argIndex + 1 < allArgs.count {
        lexiconPath = allArgs[argIndex + 1]
        argIndex += 2
        continue
    }
    if arg == "--bench" {
        benchMode = true
        argIndex += 1
        continue
    }
    if arg == "--all" {
        showAll = true
        argIndex += 1
        continue
    }
    if arg == "--simulate", argIndex + 1 < allArgs.count {
        simulateRaw = allArgs[argIndex + 1]
        argIndex += 2
        continue
    }
    if arg == "--picks", argIndex + 1 < allArgs.count {
        simulatePicks = allArgs[argIndex + 1].split(separator: ",").map(String.init)
        argIndex += 2
        continue
    }
    if arg == "--grid", argIndex + 1 < allArgs.count {
        gridRaw = allArgs[argIndex + 1]
        argIndex += 2
        continue
    }
    inputs.append(arg)
    argIndex += 1
}

func now() -> CFAbsoluteTime { CFAbsoluteTimeGetCurrent() }

let loadStart = now()
let lexicon: Lexicon
do {
    lexicon = try Lexicon(contentsOf: URL(fileURLWithPath: lexiconPath))
} catch {
    FileHandle.standardError.write("无法加载词典 \(lexiconPath): \(error)\n".data(using: .utf8)!)
    exit(1)
}
let loadMs = (now() - loadStart) * 1000
print(String(format: "词典加载: %d 条 / %d 个拼音桶, 总词频 %.0f, 最长拼音键 %d, 音节 %d, 耗时 %.1f ms",
             lexicon.entryCount, lexicon.bucketCount, lexicon.totalFrequency, lexicon.maxKeyLength,
             lexicon.syllableCount, loadMs))
print("  (路径: \(lexiconPath))")

let decoder = PinyinDecoder(lexicon: lexicon)
if let p = ProcessInfo.processInfo.environment["PINYINX_PENALTY"], let v = Double(p) {
    decoder.wordPenalty = v
}
if let p = ProcessInfo.processInfo.environment["PINYINX_SINGLE_PENALTY"], let v = Double(p) {
    decoder.singleCharPenalty = v
}
if let p = ProcessInfo.processInfo.environment["PINYINX_BIGRAM_LAMBDA"], let v = Double(p) {
    decoder.bigramLambda = v
}
if let p = ProcessInfo.processInfo.environment["PINYINX_BIGRAM_KAPPA"], let v = Double(p) {
    decoder.bigramKappa = v
}
if let p = ProcessInfo.processInfo.environment["PINYINX_BIGRAM_MISS"], let v = Double(p) {
    decoder.bigramMissPenalty = v
}
if let p = ProcessInfo.processInfo.environment["PINYINX_CHAR_W"], let v = Double(p) {
    decoder.charBigramWeight = v
}
if let p = ProcessInfo.processInfo.environment["PINYINX_CHAR_MINSYL"], let v = Int(p) {
    decoder.charBigramMinSyllables = v
}
if let p = ProcessInfo.processInfo.environment["PINYINX_PERCHAR"], let v = Double(p) {
    decoder.perCharBonus = v
}
if let p = ProcessInfo.processInfo.environment["PINYINX_TYPO"], let v = Double(p) {
    decoder.typoCorrectionEnabled = v != 0
}
if let p = ProcessInfo.processInfo.environment["PINYINX_TYPO_PENALTY"], let v = Double(p) {
    decoder.typoPenalty = v
}
if let p = ProcessInfo.processInfo.environment["PINYINX_TYPO_MAXCOST"], let v = Double(p) {
    decoder.typoMaxCost = v
}
if let p = ProcessInfo.processInfo.environment["PINYINX_TYPO_MAXPATHS"], let v = Int(p) {
    decoder.typoMaxPaths = v
}
if let p = ProcessInfo.processInfo.environment["PINYINX_TYPO_MINLEN"], let v = Int(p) {
    decoder.typoMinLetters = v
}
if let p = ProcessInfo.processInfo.environment["PINYINX_TYPO_MARGIN"], let v = Double(p) {
    decoder.typoGateMargin = v
}
if let p = ProcessInfo.processInfo.environment["PINYINX_TYPO_PARTIAL"], let v = Double(p) {
    decoder.typoPartialBaseline = v
}
if let p = ProcessInfo.processInfo.environment["PINYINX_TYPO_SKIP_ABOVE"], let v = Double(p) {
    decoder.typoSkipAboveBaseline = v
}

if let sogouPath {
    let url = URL(fileURLWithPath: sogouPath)
    do {
        let entries = try SogouDictionary.parse(data: Data(contentsOf: url))
        print("\n== 搜狗词库解析：\(sogouPath) ==")
        print("解析 \(entries.count) 条")
        for e in entries.prefix(12) {
            print("  \(e.word)\t\(e.pinyin ?? "(无拼音)")\t\(e.freq.map { String(format: "%.0f", $0) } ?? "-")")
        }
        let before = lexicon.userWordCount
        let summary = try lexicon.importSogouDictionary(from: url, mode: .merge)
        print("导入：文件 \(summary.fileEntries) 条，新增 \(summary.added)，更新 \(summary.updated)，自动注音 \(summary.derivedPinyin)，跳过 \(summary.skipped)，用户词 \(before) → \(lexicon.userWordCount)")
        for item in lexicon.userWordList.prefix(5) {
            print("  规范化后：\(item.word)\t\(item.pinyin)")
        }
        if let first = entries.first, let py = first.pinyin {
            let key = py.replacingOccurrences(of: "'", with: "")
            print("查询 \(key) 首个候选：\(lexicon.lookup(key)?.first?.word ?? "(无)")（期望 \(first.word)）")
        }
        // 导入大量用户词后的解码延迟（验证用户词索引仍是 O(1)）
        let dec = PinyinDecoder(lexicon: lexicon)
        let samples = ["nihao", "zhongguo", "jintiantianqi", "ceshi", "n", "vno"]
        for s in samples { _ = dec.decode(s) }
        let t = now()
        for _ in 0..<200 { for s in samples { _ = dec.decode(s) } }
        let avg = (now() - t) * 1000 / 200.0
        print(String(format: "导入后解码均耗时（6 个输入/组）：%.2f ms/组", avg))
    } catch {
        print("搜狗词库解析失败：\(error.localizedDescription)")
        exit(1)
    }
    exit(0)
}

if let simulateRaw {
    runSimulation(raw: simulateRaw, picks: simulatePicks, decoder: decoder, lexicon: lexicon)
    exit(0)
}

if let gridRaw {
    runGridDemo(raw: gridRaw, decoder: decoder)
    exit(0)
}

if inputs.isEmpty && !benchMode {
    inputs = [
        "nihao", "zhongguo", "jintiantianqi", "woyaoxuexipinyin",
        "mingtianqugongyuanwan", "zheshiyigeceshi", "xian", "fangan",
        "yinhang", "chongqing", "zhangda", "shijieshang", "rengongzhineng",
    ]
}

if benchMode {
    let samples = [
        "nihao", "zhongguo", "jintiantianqi", "woyaoxuexipinyin",
        "mingtianqugongyuanwan", "zheshiyigeceshi", "woxihuannidexiaolian",
        "zuijindetianqizhenbucuo", "qingniyongyouxiangfabiaowenzhang",
        "rengongzhinengzhengzaigaibianwomen",
    ]
    // 预热
    for s in samples { _ = decoder.decode(s) }
    var times: [Double] = []
    print("\n== Bench ==")
    for s in samples {
        let t = now()
        let result = decoder.decode(s)
        let ms = (now() - t) * 1000
        times.append(ms)
        print(String(format: "  %.2f ms  %-32s → %@", ms, (s as NSString).utf8String!, result.first?.text ?? "(none)"))
    }
    let avg = times.reduce(0, +) / Double(times.count)
    let sorted = times.sorted()
    let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
    print(String(format: "平均 %.2f ms, p95 %.2f ms, 最大 %.2f ms", avg, p95, sorted.last ?? 0))
} else {
    for raw in inputs {
        let input = raw.lowercased()
        let t = now()
        let candidates = decoder.decode(input)
        let ms = (now() - t) * 1000
        if candidates.isEmpty {
            print(String(format: "\n[%@] 无候选 (%.2f ms)", input, ms))
            continue
        }
        let shown = showAll ? candidates : Array(candidates.prefix(9))
        print(String(format: "\n[%@] %d 个候选 (显示 %d 个, %.2f ms)", input, candidates.count, shown.count, ms))
        for (idx, c) in shown.enumerated() {
            let typoNote = c.typoCost.map { String(format: "  修正代价%.1f", $0) } ?? ""
            if c.consumed < input.count {
                let rest = String(input.dropFirst(c.consumed))
                print(String(format: "  %d. %@  [%@]  余:%@  %.2f%@", idx + 1, c.text, c.pinyin, rest, c.score, typoNote))
            } else {
                print(String(format: "  %d. %@  [%@]  %.2f%@", idx + 1, c.text, c.pinyin, c.score, typoNote))
            }
        }
    }
}

func runGridDemo(raw: String, decoder: PinyinDecoder) {
    let session = InputSession(decoder: decoder, pageSize: 9)
    for ch in raw { session.handleLetter(ch) }
    print("\n== 多行网格演示：\(raw) ==")
    print("单行: 页 \(session.currentPage + 1)/\(session.pageCount), 本页 \(session.pageItems.count) 项, 高亮 #\(session.selectedIndex + 1) \(session.selectedCandidate?.text ?? "-")")

    // 第 1 次 ↓：展开
    _ = session.moveDown()
    print("↓ 展开: isExpanded=\(session.isExpanded), 列=\(session.gridColumns), 行=\(session.gridRows), 本页 \(session.pageItems.count) 项, 页 \(session.currentPage + 1)/\(session.pageCount)")
    let gridText = session.pageItems.map { $0.candidate.text }.joined(separator: " ")
    print("  网格内容: \(gridText)")

    // 第 2、3 次 ↓：下移两行
    _ = session.moveDown()
    _ = session.moveDown()
    let row = (session.selectedIndex - session.pageStart) / session.gridColumns
    let col = (session.selectedIndex - session.pageStart) % session.gridColumns
    print("↓↓↓ 下移两行: 高亮 #\(session.selectedIndex + 1) 行\(row + 1) 列\(col + 1) \(session.selectedCandidate?.text ?? "-")")

    // 展开模式下的数字键：选择当前高亮行的第 3 列
    let rowBase = session.pageStart + row * session.gridColumns
    if rowBase + 2 < session.candidates.count {
        let digitPick = session.candidates[rowBase + 2].text
        print("数字键 3 应选中: \(digitPick)（当前高亮行第 3 列）")
        if let committed = session.commit(pageSlot: 2) {
            print("提交结果: \(committed)  \(committed == digitPick ? "✓" : "✗")  会话结束=\(session.isEmpty)")
        }
    } else {
        print("当前行不足 3 项，跳过数字键 3 校验")
    }

    // 收起路径：重新输入并验证 ↑ 行移动与顶部收起、Esc 先收起再取消
    for ch in raw { session.handleLetter(ch) }
    _ = session.moveDown()          // 展开
    _ = session.moveDown()          // 行 2
    _ = session.moveUp()            // 回到行 1
    print("↑ 回到第一行: 高亮 #\(session.selectedIndex + 1) 展开=\(session.isExpanded)")
    _ = session.moveUp()            // 第一行 ↑ → 收起
    print("第一行再 ↑: 展开=\(session.isExpanded) 高亮 #\(session.selectedIndex + 1) 单行本页 \(session.pageItems.count) 项")
    _ = session.moveDown()          // 再次展开
    let esc1 = session.handleEscape()
    let stillComposing = !session.isEmpty
    print("Esc 第 1 次: handled=\(esc1) 展开=\(session.isExpanded) 仍在组合=\(stillComposing)")
    _ = session.handleEscape()
    print("Esc 第 2 次: 仍在组合=\(!session.isEmpty), 展开=\(session.isExpanded)")
}

func runSimulation(raw: String, picks: [String], decoder: PinyinDecoder, lexicon: Lexicon) {
    let session = InputSession(decoder: decoder, pageSize: 9)
    var learned: [(String, String)] = []
    session.onLearnWord = { word, pinyin in
        learned.append((word, pinyin))
        lexicon.addUserWord(word, pinyin: pinyin)
    }
    print("\n== 模拟输入 \(raw) ==")
    for ch in raw { session.handleLetter(ch) }
    print("首屏候选:", session.pageItems.map { $0.candidate.text }.joined(separator: " / "))
    print("分段候选:", session.candidates.filter { $0.consumed < raw.count }
        .prefix(12).map { "\($0.text)(余\(raw.dropFirst($0.consumed)))" }.joined(separator: " / "))
    for name in picks {
        guard let idx = session.candidates.firstIndex(where: { $0.text == name }) else {
            print("✗ 找不到候选「\(name)」")
            break
        }
        let c = session.candidates[idx]
        if let committed = session.commit(globalIndex: idx) {
            print("选中「\(committed)」 consumed=\(c.consumed) 剩余拼音=\(session.raw.isEmpty ? "(无)" : session.raw)")
        }
    }
    if learned.isEmpty {
        print("未学习到用户词（组合未完成或片段不合法）")
    } else {
        for (w, p) in learned {
            print("学习用户词: \(w)  [\(p)]  用户词总数=\(lexicon.userWordCount)")
        }
        let again = decoder.decode(raw)
        print("再次输入 \(raw) 的首屏:", again.prefix(5).map { $0.text }.joined(separator: " / "))
    }
}
