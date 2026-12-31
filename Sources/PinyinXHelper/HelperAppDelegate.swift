import AppKit
import ApplicationServices
import Carbon
import PinyinEngine
import PinyinUI
import UniformTypeIdentifiers

/// 辅助输入 App 的主控：状态栏菜单、引擎加载、事件拦截 → 组合器 → 文本注入。
final class HelperAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    enum InputMode {
        case chinese
        case english
    }

    private var statusItem: NSStatusItem?
    private var menu: NSMenu?
    private var panel: CandidatePanel?
    private var lexicon: Lexicon?
    private var composer: InputComposer?
    private let tapController = EventTapController()
    private var timer: Timer?
    private var engineReady = false
    private var selfTest = false

    private(set) var mode: InputMode = .chinese
    private var isTrusted = false
    private var permissionPromptShown = false
    private var lastFrontmostPID: pid_t = 0
    /// 最近一次真正落到光标处的内容的最后一个字符。
    /// 只在 AX 读不到光标前文（部分终端 / 老应用）时作为标点判断的兜底。
    private var lastEmittedChar: Character?

    // MARK: - 生命周期

    func applicationDidFinishLaunching(_ notification: Notification) {
        selfTest = CommandLine.arguments.contains("--self-test")
        if selfTest {
            loadEngine()
            return
        }

        // 单实例保护：避免重复启动导致多个 CGEventTap 同时拦截按键
        if let bundleID = Bundle.main.bundleIdentifier {
            let myPID = ProcessInfo.processInfo.processIdentifier
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != myPID }
            if !others.isEmpty {
                hlog("another instance already running (pids=\(others.map { $0.processIdentifier })); exiting")
                NSApp.terminate(nil)
                return
            }
        }

        buildStatusItem()
        let candidatePanel = CandidatePanel()
        candidatePanel.onSelect = { [weak self] index in self?.handlePanelClick(index) }
        panel = candidatePanel

        tapController.onKeyDown = { [weak self] event in self?.handleKeyDown(event) ?? false }
        tapController.onDoubleShift = { [weak self] in self?.toggleMode() }
        tapController.onTapDisabled = { [weak self] in
            hlog("tap disabled by system")
            self?.cancelComposition()
        }

        lastFrontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(frontmostAppChanged(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )

        isTrusted = AXIsProcessTrusted()
        if isTrusted {
            hlog("tap start -> \(tapController.ensureRunning())")
        } else {
            // 授权弹窗需要应用处于活跃状态；accessory 应用需显式激活
            NSApp.activate(ignoringOtherApps: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.promptPermission()
            }
        }
        updateStatusItem()

        // 轮询授权状态与安全输入：用户可能刚在系统设置里勾选，免重启即生效
        let t = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        hlog("launched trusted=\(isTrusted)")

        loadEngine()
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        tapController.stop()
    }

    // MARK: - 引擎

    private func loadEngine() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let start = CFAbsoluteTimeGetCurrent()
            let bundled = Bundle.main.path(forResource: "lexicon", ofType: "bin") ?? Bundle.main.path(forResource: "lexicon", ofType: "tsv")
            let fallback = FileManager.default.currentDirectoryPath + "/data/lexicon.bin"
            let path = bundled ?? fallback
            let lexicon = try? Lexicon(contentsOf: URL(fileURLWithPath: path))
            let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000

            DispatchQueue.main.async {
                guard let self else { return }
                guard let lexicon else {
                    hlog("lexicon load failed: path=\(path)")
                    return
                }
                let userPath = Lexicon.defaultUserDictionaryURL
                let loadedUser = self.selfTest ? 0 : lexicon.loadUserDictionary(from: userPath)
                let decoder = PinyinDecoder(lexicon: lexicon)
                let session = InputSession(decoder: decoder, pageSize: 9)
                session.onLearnWord = { word, pinyin in
                    lexicon.addUserWord(word, pinyin: pinyin)
                    lexicon.saveUserDictionary(to: userPath)
                }
                self.lexicon = lexicon
                self.composer = InputComposer(session: session)
                self.engineReady = true
                hlog(String(format: "engine ready: %d entries, %d user words, load %.0f ms",
                            lexicon.entryCount, loadedUser, elapsed))
                if self.selfTest {
                    self.runSelfTest()
                } else {
                    self.updateStatusItem()
                }
            }
        }
    }

    private func runSelfTest() {
        guard let composer else { exit(1) }
        let samples: [(String, String)] = [
            ("nihao", "你好"),
            ("zhongguo", "中国"),
            ("jintiantianqi", "今天天气"),
            ("xx", "谢谢"),
        ]
        var ok = true
        for (raw, expected) in samples {
            _ = composer.session.cancel()
            for ch in raw { _ = composer.session.handleLetter(ch) }
            let got = composer.session.candidates.first?.text ?? "nil"
            hlog("self-test \(raw) -> \(got) expected=\(expected)")
            if got != expected { ok = false }
        }

        // 大写字母与 Shift+符号 回归：Shift+字母 / Caps Lock / Shift+数字符号 不应被错误吞掉
        func keyEvent(chars: String, ignoring: String, flags: NSEvent.ModifierFlags, keyCode: UInt16 = 0) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                             windowNumber: 0, context: nil, characters: chars,
                             charactersIgnoringModifiers: ignoring, isARepeat: false, keyCode: keyCode)!
        }
        func checkUppercase(_ label: String, idle: Bool, event: NSEvent, expected: String, expectPassthrough: Bool) {
            _ = composer.session.cancel()
            if !idle {
                for ch in "nihao" { _ = composer.session.handleLetter(ch) }
            }
            let result = composer.handle(event: event)
            var passed = false
            var detail = "?"
            switch result {
            case .commit(let text):
                detail = "commit(\(text))"
                passed = !expectPassthrough && text == expected && composer.session.isEmpty
            case .commitThenPassthrough(let text):
                detail = "commitThenPassthrough(\(text) + 字面量)"
                passed = expectPassthrough && text == expected && composer.session.isEmpty
            case .handled:
                detail = "handled(raw=\(composer.session.raw))"
            case .ignored:
                detail = "ignored"
            case .commitContinue(let text):
                detail = "commitContinue(\(text))"
            }
            hlog("self-test \(label) -> \(detail) expected=\(expected) \(passed ? "OK" : "FAIL")")
            if !passed { ok = false }
        }
        // 空闲时 Shift+A：输出大写 A，不产生组合
        checkUppercase("Shift+A idle", idle: true,
                       event: keyEvent(chars: "A", ignoring: "A", flags: .shift),
                       expected: "A", expectPassthrough: false)
        // Caps Lock + a（characters 大写、ignoring 小写）
        checkUppercase("CapsLock+a idle", idle: true,
                       event: keyEvent(chars: "A", ignoring: "a", flags: .capsLock),
                       expected: "A", expectPassthrough: false)
        // 组合中 Shift+A：先上屏当前候选「你好」，再把 A 交给上层输出
        checkUppercase("Shift+A while composing", idle: false,
                       event: keyEvent(chars: "A", ignoring: "A", flags: .shift),
                       expected: "你好", expectPassthrough: true)
        // 组合中 Shift+1(!) / Shift+- (_) / Shift+= (+) / Shift+' (")：应先提交「你好」再透传符号
        checkUppercase("Shift+1 (!) while composing", idle: false,
                       event: keyEvent(chars: "!", ignoring: "1", flags: .shift),
                       expected: "你好", expectPassthrough: true)
        checkUppercase("Shift+- (_) while composing", idle: false,
                       event: keyEvent(chars: "_", ignoring: "-", flags: .shift),
                       expected: "你好", expectPassthrough: true)
        checkUppercase("Shift+= (+) while composing", idle: false,
                       event: keyEvent(chars: "+", ignoring: "=", flags: .shift),
                       expected: "你好", expectPassthrough: true)
        checkUppercase("Shift+' (\") while composing", idle: false,
                       event: keyEvent(chars: "\"", ignoring: "'", flags: .shift),
                       expected: "你好", expectPassthrough: true)
        // 组合中选中分段候选后按逗号：应结束整个组合（不能留剩余拼音）
        _ = composer.session.cancel()
        for ch in "yushu" { _ = composer.session.handleLetter(ch) }
        if let partialIdx = composer.session.candidates.firstIndex(where: { $0.consumed < 5 }) {
            composer.session.moveSelection(by: partialIdx)
            let res = composer.handle(event: keyEvent(chars: ",", ignoring: ",", flags: []))
            var partialOK = false
            if case .commitThenPassthrough(let text) = res {
                partialOK = !text.isEmpty && composer.session.isEmpty
            }
            hlog("self-test partial commit on punctuation -> \(partialOK ? "OK" : "FAIL")")
            if !partialOK { ok = false }
        }
        // 数字后标点保持半角回归：0.5 / 1,000 / 10:30 不应变成 0。5 / 1，000 / 10：30
        do {
            struct Case { let ch: Character; let prev: Character?; let want: String? }
            let cases: [Case] = [
                Case(ch: ".", prev: "0", want: "."), Case(ch: ".", prev: "5", want: "."),
                Case(ch: ",", prev: "1", want: ","), Case(ch: ":", prev: "0", want: ":"),
                Case(ch: ";", prev: "2", want: ";"),
                Case(ch: ".", prev: "你", want: "。"), Case(ch: ".", prev: nil, want: "。"),
                Case(ch: ",", prev: "好", want: "，"), Case(ch: "?", prev: "0", want: "？"),
                Case(ch: "!", prev: "0", want: "！"), Case(ch: ":", prev: "a", want: "："),
                Case(ch: "(", prev: "0", want: "（"),
                Case(ch: "\\", prev: nil, want: "、"), Case(ch: "\\", prev: "你", want: "、"),
                Case(ch: "\\", prev: "0", want: "、"),
            ]
            var punctOK = true
            for c in cases where Punctuation.output(for: c.ch, previous: c.prev) != c.want {
                hlog("self-test punctuation \(c.ch) after \(c.prev.map(String.init) ?? "nil") -> \(Punctuation.output(for: c.ch, previous: c.prev) ?? "nil") expected=\(c.want ?? "nil") FAIL")
                punctOK = false
            }
            hlog("self-test punctuation after-digit half-width (\(cases.count) cases) -> \(punctOK ? "OK" : "FAIL")")
            if !punctOK { ok = false }
        }

        // 未完成拼音预测 + v 符号模式（0.6.0）
        if let lexicon {
            let dec = PinyinDecoder(lexicon: lexicon)
            let nTexts = dec.decode("n").map { $0.text }
            let nihTexts = dec.decode("nih").map { $0.text }
            let niTexts = dec.decode("ni").map { $0.text }
            let predictOK = nTexts.contains("你好") && nTexts.count >= 10
                && nihTexts.first == "你好"
                && niTexts.first == "你" && niTexts.prefix(9).contains("你好")
                && !niTexts.prefix(9).contains("年")
            hlog("self-test prefix prediction n/nih/ni -> n含你好=\(nTexts.contains("你好")) nih首=\(nihTexts.first ?? "-") ni首=\(niTexts.first ?? "-") \(predictOK ? "OK" : "FAIL")")
            if !predictOK { ok = false }

            let vTexts = dec.decode("v").map { $0.text }
            let vno = dec.decode("vno").first?.text
            let vxing = dec.decode("vxing").map { $0.text }
            let symOK = vTexts.first == "の" && vTexts.count > 100
                && vno == "の" && vxing.contains("★") && vxing.contains("☆")
            hlog("self-test v symbol mode -> v首=\(vTexts.first ?? "-") v共\(vTexts.count) vno=\(vno ?? "-") vxing含星=\(vxing.contains("★")) \(symOK ? "OK" : "FAIL")")
            if !symOK { ok = false }

            // 搜狗文本词库导入（含拼音带空格、带词频、纯词表自动注音、自定义短语）
            let sogouTmp = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("PinyinXSelfTest-Sogou-\(getpid())", isDirectory: true)
            try? FileManager.default.createDirectory(at: sogouTmp, withIntermediateDirectories: true)
            let sogouTxt = sogouTmp.appendingPathComponent("sogou.txt")
            let sogouContent = """
            # 搜狗导出的用户词库
            测词甲,ce'ci'jia
            测词乙 ce ci yi 99
            测词丙
            测词丁,ce'ci'ding,5
            ce'shi,1=测词戊
            """
            try? sogouContent.write(to: sogouTxt, atomically: true, encoding: .utf8)
            var sogouTextOK = false
            if let s = try? lexicon.importSogouDictionary(from: sogouTxt, mode: .merge) {
                sogouTextOK = s.fileEntries == 5 && s.added == 5 && s.skipped == 0 && s.derivedPinyin == 1
                    && lexicon.lookup("ceciding")?.first?.word == "测词丁"
                    && lexicon.lookup("ceciyi")?.first?.word == "测词乙"
                    && lexicon.lookup("cecibing")?.first?.word == "测词丙"
                    && lexicon.lookup("ceshi")?.first?.word == "测词戊"
                    && lexicon.lookupAbbreviation("ccj")?.contains(where: { $0.word == "测词甲" }) == true
                    && lexicon.exportUserDictionaryText().contains("测词丙\tce'ci'bing\t")
            }
            hlog("self-test import sogou text -> \(sogouTextOK ? "OK" : "FAIL")")
            if !sogouTextOK { ok = false }

            // 搜狗 SGPU 备份二进制解析（构造一条「测完 ce'ci」词条）
            do {
                func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
                func le32(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)] }
                var data = [UInt8](repeating: 0, count: 0x50)
                data[0] = 0x53; data[1] = 0x47; data[2] = 0x50; data[3] = 0x55
                let ce = SogouDictionary.sgpuPinyinTable.firstIndex(of: "ce") ?? 0
                let ci = SogouDictionary.sgpuPinyinTable.firstIndex(of: "ci") ?? 0
                let wordUnits = Array("测完".utf16)
                var rec: [UInt8] = [0, 0]  // rank
                rec += [UInt8](repeating: 0, count: 7) // pos+2..8
                rec += le16(4)            // pos+9: pinyinBytes = 2 codes * 2
                rec += le16(ce) + le16(ci) // pos+11: indices
                rec += [0, 0]             // pos+15: 保留 2 字节（wordSize 在 pos+13+2*n）
                rec += le16(wordUnits.count * 2) // wordSize
                for u in wordUnits { rec += le16(Int(u)) }
                let idxBegin = 0x50, dictBegin = 0x54
                data.replaceSubrange(0x38..<0x3C, with: le32(idxBegin))
                data.replaceSubrange(0x3C..<0x40, with: le32(4))
                data.replaceSubrange(0x40..<0x44, with: le32(1))
                data.replaceSubrange(0x44..<0x48, with: le32(dictBegin))
                data.replaceSubrange(0x4C..<0x50, with: le32(rec.count))
                data += le32(0)
                data += rec
                let parsed = try SogouDictionary.parse(data: Data(data))
                let sgpuOK = parsed.count == 1 && parsed.first?.word == "测完" && parsed.first?.pinyin == "ce'ci"
                hlog("self-test sogou SGPU parse -> count=\(parsed.count) word=\(parsed.first?.word ?? "-") py=\(parsed.first?.pinyin ?? "-") \(sgpuOK ? "OK" : "FAIL")")
                if !sgpuOK { ok = false }
            } catch {
                hlog("self-test sogou SGPU parse -> error \(error) FAIL")
                ok = false
            }
            try? FileManager.default.removeItem(at: sogouTmp)
        }

        // 小写字母仍正常进入拼音缓冲
        _ = composer.session.cancel()
        let lower = keyEvent(chars: "a", ignoring: "a", flags: [])
        if case .handled = composer.handle(event: lower), composer.session.raw == "a" {
            hlog("self-test lowercase a -> handled(raw=a) OK")
        } else {
            hlog("self-test lowercase a -> FAIL")
            ok = false
        }

        // 双击 Shift 检测回归（纯逻辑测试：单击不触发，双击触发）
        do {
            let tap = EventTapController()
            var toggles = 0
            tap.onDoubleShift = { toggles += 1 }
            tap.simulateShiftTransition(down: true, at: 1.0)
            tap.simulateShiftTransition(down: false, at: 1.08)
            let singleOK = (toggles == 0)
            tap.simulateShiftTransition(down: true, at: 1.25)
            tap.simulateShiftTransition(down: false, at: 1.32)
            let doubleOK = (toggles == 1)
            // 超过间隔再按一次不应触发
            tap.simulateShiftTransition(down: true, at: 2.50)
            tap.simulateShiftTransition(down: false, at: 2.55)
            let resetOK = (toggles == 1)
            let shiftOK = singleOK && doubleOK && resetOK
            hlog("self-test double-shift -> single=\(singleOK) double=\(doubleOK) reset=\(resetOK) \(shiftOK ? "OK" : "FAIL")")
            if !shiftOK { ok = false }
        }

        // 中英文切换快捷键匹配：⌥Space 触发；单独的 Space / Ctrl+Space / ⌥⌘Space / ⌥A 都不触发
        do {
            let hkOK = HotKey.isModeToggle(keyCode: 49, flags: [.option])
                && HotKey.isModeToggle(keyCode: 49, flags: [.option, .capsLock])
                && !HotKey.isModeToggle(keyCode: 49, flags: [])
                && !HotKey.isModeToggle(keyCode: 49, flags: [.control])
                && !HotKey.isModeToggle(keyCode: 49, flags: [.option, .command])
                && !HotKey.isModeToggle(keyCode: 49, flags: [.option, .shift])
                && !HotKey.isModeToggle(keyCode: 0, flags: [.option])
            hlog("self-test mode-toggle hotkey (⌥Space) -> \(hkOK ? "OK" : "FAIL")")
            if !hkOK { ok = false }
        }

        // 用户数据导出 / 导入回归（只动内存与临时目录，不碰真实用户词库文件）
        if let lexicon {
            lexicon.clearUserDictionary()
            lexicon.addUserWord("宇叔", pinyin: "yu'shu")
            let yushuTop1 = composer.session.cancel() == false || true
            _ = yushuTop1
            for ch in "yushu" { _ = composer.session.handleLetter(ch) }
            let seedOK = composer.session.candidates.first?.text == "宇叔"
            _ = composer.session.cancel()
            hlog("self-test seeded user word yushu -> 宇叔 \(seedOK ? "OK" : "FAIL")")
            if !seedOK { ok = false }

            let exportText = lexicon.exportUserDictionaryText()
            let exportOK = exportText.contains("# PinyinX 用户词库导出 v1")
                && exportText.contains("宇叔\tyu'shu\t")
            hlog("self-test export user data -> \(lexicon.userWordCount) words \(exportOK ? "OK" : "FAIL")")
            if !exportOK { ok = false }

            let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("PinyinXSelfTest-\(getpid())", isDirectory: true)
            try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            let before = lexicon.userWordCount

            // 合并导入：2 条有效（2 列 / 3 列各一条），3 行无效被跳过（含纯引号拼音 '''）
            let mergeFile = tmpDir.appendingPathComponent("merge.tsv")
            try? "# 注释\r\n词条甲\tci'tiao'jia\r\n词条乙\tci'tiao'yi\t123\r\n只有一列\r\n坏拼音\t123abc\t5\r\n纯引号\t'''\t5\r\n"
                .write(to: mergeFile, atomically: true, encoding: .utf8)
            var mergeOK = false
            if let s = try? lexicon.importUserDictionary(from: mergeFile, mode: .merge) {
                mergeOK = s.fileEntries == 2 && s.added == 2 && s.updated == 0 && s.skipped == 3
                    && s.replacedCount == 0
                    && lexicon.userWordCount == before + 2
                    && lexicon.lookup("citiaojia")?.first?.word == "词条甲"
                    && lexicon.lookup("citiaoyi")?.first?.word == "词条乙"
                    && lexicon.lookupAbbreviation("ctj")?.contains(where: { $0.word == "词条甲" }) == true
                    && lexicon.exportUserDictionaryText().contains("词条甲\tci'tiao'jia\t")
            }
            hlog("self-test import user data (merge) -> \(mergeOK ? "OK" : "FAIL")")
            if !mergeOK { ok = false }

            // 合并导入同名覆盖（且改拼音）：更新计数 +1，旧拼音桶/简拼桶必须清理干净
            let updateFile = tmpDir.appendingPathComponent("update.tsv")
            try? "词条甲 ci'tiao'bing 5\n".write(to: updateFile, atomically: true, encoding: .utf8)
            var updateOK = false
            if let s = try? lexicon.importUserDictionary(from: updateFile, mode: .merge) {
                updateOK = s.fileEntries == 1 && s.added == 0 && s.updated == 1 && s.skipped == 0
                    && lexicon.userWordCount == before + 2
                    && lexicon.lookup("citiaobing")?.first?.word == "词条甲"
                    && lexicon.lookup("citiaojia")?.contains(where: { $0.word == "词条甲" }) != true
                    && lexicon.lookupAbbreviation("ctb")?.contains(where: { $0.word == "词条甲" }) == true
                    && lexicon.lookupAbbreviation("ctj")?.contains(where: { $0.word == "词条甲" }) != true
            }
            hlog("self-test import user data (update+rekey) -> \(updateOK ? "OK" : "FAIL")")
            if !updateOK { ok = false }

            // 用户词覆盖基础词时保留 bigramId
            if let baseNiHao = lexicon.lookup("nihao")?.first(where: { $0.word == "你好" }), baseNiHao.bigramId >= 0 {
                lexicon.addUserWord("你好", pinyin: "ni'hao")
                let mergedBid = lexicon.lookup("nihao")?.first(where: { $0.word == "你好" })?.bigramId ?? -1
                let bidOK = mergedBid == baseNiHao.bigramId
                hlog("self-test mergeUser preserves bigramId -> \(mergedBid) expected=\(baseNiHao.bigramId) \(bidOK ? "OK" : "FAIL")")
                if !bidOK { ok = false }
            }

            // 替换导入：只留文件里的 1 条，旧用户词（含 宇叔）全部消失
            let replaceFile = tmpDir.appendingPathComponent("replace.tsv")
            try? "替换词\tti'huan'ci\n".write(to: replaceFile, atomically: true, encoding: .utf8)
            var replaceOK = false
            let beforeReplace = lexicon.userWordCount
            if let s = try? lexicon.importUserDictionary(from: replaceFile, mode: .replace) {
                replaceOK = s.replacedCount == beforeReplace && s.added == 1
                    && lexicon.userWordCount == 1
                    && lexicon.lookup("tihuanci")?.first?.word == "替换词"
                    && lexicon.lookupAbbreviation("thc")?.contains(where: { $0.word == "替换词" }) == true
                    && lexicon.lookup("yushu")?.first?.word != "宇叔"
            }
            hlog("self-test import user data (replace) -> \(replaceOK ? "OK" : "FAIL")")
            if !replaceOK { ok = false }

            // 空文件 / 全是无效行：必须报错且不能清空现有用户词
            let badFile = tmpDir.appendingPathComponent("bad.tsv")
            try? "# 只有注释\n没有拼音\n".write(to: badFile, atomically: true, encoding: .utf8)
            var badOK = false
            do {
                _ = try lexicon.importUserDictionary(from: badFile, mode: .replace)
            } catch {
                badOK = lexicon.userWordCount == 1 && lexicon.lookup("tihuanci")?.first?.word == "替换词"
            }
            hlog("self-test import user data (invalid file keeps words) -> \(badOK ? "OK" : "FAIL")")
            if !badOK { ok = false }

            // loadUserDictionary 忽略 inf / 注释行
            let infFile = tmpDir.appendingPathComponent("inf.tsv")
            try? "# comment\t1\t2\n坏权重\thuai'quan'zhong\tinf\n正常词\tzheng'chang'ci\t10\n"
                .write(to: infFile, atomically: true, encoding: .utf8)
            lexicon.clearUserDictionary()
            let loadedInf = lexicon.loadUserDictionary(from: infFile)
            let infOK = loadedInf == 1 && lexicon.lookup("zhengchangci")?.first?.word == "正常词"
                && lexicon.lookup("huaiquanzhong")?.contains(where: { $0.word == "坏权重" }) != true
            hlog("self-test loadUserDictionary skips inf/comments -> \(infOK ? "OK" : "FAIL")")
            if !infOK { ok = false }

            // 删除用户词：全拼桶和简拼桶都要清干净，重复删返回 false
            lexicon.clearUserDictionary()
            lexicon.addUserWord("宇叔", pinyin: "yu'shu")
            let removedOnce = lexicon.removeUserWord("宇叔")
            let removedTwice = lexicon.removeUserWord("宇叔")
            let removeOK = removedOnce && !removedTwice
                && lexicon.userWordCount == 0
                && lexicon.lookup("yushu")?.contains(where: { $0.word == "宇叔" }) != true
                && lexicon.lookupAbbreviation("ys")?.contains(where: { $0.word == "宇叔" }) != true
            hlog("self-test removeUserWord -> removed=\(removedOnce)/\(removedTwice) left=\(lexicon.userWordCount) \(removeOK ? "OK" : "FAIL")")
            if !removeOK { ok = false }

            try? FileManager.default.removeItem(at: tmpDir)
        }

        // TSV 模式清空用户词不误删基础词典同名词 & PinyinDecoder 动态 maxKeyLength
        if let tsvLex = try? Lexicon(tsv: "你好\tni'hao\t100\n你\tni\t50\n好\thao\t50\n") {
            let dec = PinyinDecoder(lexicon: tsvLex)
            tsvLex.addUserWord("你好", pinyin: "ni'hao")
            tsvLex.clearUserDictionary()
            let tsvClearOK = tsvLex.lookup("nihao")?.first?.word == "你好"
            let longWord = "超长测试词"
            let longPy = "chao'chang'ce'shi'ci"
            tsvLex.addUserWord(longWord, pinyin: longPy)
            let dynMaxOK = dec.decode("chaochangceshici").first?.text == longWord
            hlog("self-test tsv clearUserDictionary & dynamic maxKeyLength -> clear=\(tsvClearOK) dynMax=\(dynMaxOK) \(tsvClearOK && dynMaxOK ? "OK" : "FAIL")")
            if !(tsvClearOK && dynMaxOK) { ok = false }
        }

        hlog("self-test \(ok ? "PASS" : "FAIL")")
        exit(ok ? 0 : 1)
    }

    // MARK: - 状态栏与菜单

    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.toolTip = "PinyinX"
        let m = NSMenu()
        m.delegate = self
        m.autoenablesItems = false
        item.menu = m
        statusItem = item
        menu = m
    }

    private func updateStatusItem() {
        guard let button = statusItem?.button else { return }
        let title = mode == .chinese ? "中" : "英"
        let color: NSColor = isTrusted ? .labelColor : .systemOrange
        button.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: color,
        ])
        var tip = "PinyinX · " + (mode == .chinese ? "中文输入" : "英文输入（直通）")
        if !isTrusted {
            tip += " · 未授权辅助功能"
        } else if !engineReady {
            tip += " · 词典加载中"
        }
        button.toolTip = tip
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        if !isTrusted {
            let warn = NSMenuItem(title: "⚠️ 未授权辅助功能，点此前往系统设置", action: #selector(openPermissionSettings), keyEquivalent: "")
            warn.target = self
            menu.addItem(warn)
            menu.addItem(.separator())
        }

        let infoText: String
        if engineReady, let lexicon {
            infoText = "词典已就绪：\(lexicon.entryCount) 条 · 用户词 \(lexicon.userWordCount) 个"
        } else {
            infoText = "词典加载中…"
        }
        let info = NSMenuItem(title: infoText, action: nil, keyEquivalent: "")
        info.isEnabled = false
        menu.addItem(info)
        menu.addItem(.separator())

        let cn = NSMenuItem(title: "中文输入（拼音）", action: #selector(selectChinese), keyEquivalent: "")
        cn.target = self
        cn.state = mode == .chinese ? .on : .off
        menu.addItem(cn)

        let en = NSMenuItem(title: "英文输入（直接放行）", action: #selector(selectEnglish), keyEquivalent: "")
        en.target = self
        en.state = mode == .english ? .on : .off
        menu.addItem(en)

        let hint = NSMenuItem(title: "切换中 / 英：⌥Space 或 双击 Shift", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.addItem(hint)

        let symbolHint = NSMenuItem(title: "特殊符号：按 v 进入符号（vno → の，vxing → ★）", action: nil, keyEquivalent: "")
        symbolHint.isEnabled = false
        menu.addItem(symbolHint)
        menu.addItem(.separator())

        let exportItem = NSMenuItem(title: "导出用户数据…", action: #selector(exportUserData), keyEquivalent: "")
        exportItem.target = self
        exportItem.isEnabled = engineReady && lexicon != nil
        menu.addItem(exportItem)

        let importItem = NSMenuItem(title: "导入用户数据…", action: #selector(importUserData), keyEquivalent: "")
        importItem.target = self
        importItem.isEnabled = engineReady && lexicon != nil
        menu.addItem(importItem)

        let sogouItem = NSMenuItem(title: "导入搜狗词库…", action: #selector(importSogouData), keyEquivalent: "")
        sogouItem.target = self
        sogouItem.isEnabled = engineReady && lexicon != nil
        menu.addItem(sogouItem)

        // 用户词库：列出学到的词，点一下就删掉（误选的垃圾词不用再去改 tsv）
        let words = lexicon?.userWordList ?? []
        let dictItem = NSMenuItem(title: "用户词库（\(words.count)）", action: nil, keyEquivalent: "")
        dictItem.isEnabled = engineReady && lexicon != nil
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        if words.isEmpty {
            let empty = NSMenuItem(title: "还没有学到新词", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
        } else {
            // 导入搜狗词库后可能有上万条：菜单只列前 200 条，避免展开卡顿
            for item in words.prefix(200) {
                let it = NSMenuItem(title: "删除  \(item.word)   \(item.pinyin)", action: #selector(deleteUserWord(_:)), keyEquivalent: "")
                it.target = self
                it.representedObject = item.word
                submenu.addItem(it)
            }
            if words.count > 200 {
                let more = NSMenuItem(title: "…另有 \(words.count - 200) 个词（可导出后编辑）", action: nil, keyEquivalent: "")
                more.isEnabled = false
                submenu.addItem(more)
            }
        }
        dictItem.submenu = submenu
        menu.addItem(dictItem)
        menu.addItem(.separator())

        let restart = NSMenuItem(title: "重启助手", action: #selector(restartHelper), keyEquivalent: "")
        restart.target = self
        menu.addItem(restart)

        let quit = NSMenuItem(title: "退出 PinyinX 助手", action: #selector(quitHelper), keyEquivalent: "")
        quit.target = self
        menu.addItem(quit)
    }

    @objc private func selectChinese() { setMode(.chinese) }
    @objc private func selectEnglish() { setMode(.english) }

    @objc private func openPermissionSettings() {
        promptPermission()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func restartHelper() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        let pid = ProcessInfo.processInfo.processIdentifier
        let bundlePath = Bundle.main.bundleURL.path
        task.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.05; done; /usr/bin/open \"$2\"", "_", "\(pid)", bundlePath]
        try? task.run()
        NSApp.terminate(nil)
    }

    @objc private func quitHelper() {
        NSApp.terminate(nil)
    }

    /// 从用户词库里删掉一个词（立即生效并落盘）。
    @objc private func deleteUserWord(_ sender: NSMenuItem) {
        guard let word = sender.representedObject as? String, let lexicon else { return }
        let removed = lexicon.removeUserWord(word)
        let saved = removed ? lexicon.saveUserDictionary(to: Lexicon.defaultUserDictionaryURL) : false
        hlog("delete user word \"\(word)\": removed=\(removed) saved=\(saved) left=\(lexicon.userWordCount)")
        updateStatusItem()
    }

    // MARK: - 用户数据导入 / 导出（迁移）

    private static func dayStamp() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd"
        return f.string(from: Date())
    }

    private func showInfo(_ title: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    @objc private func exportUserData() {
        guard let lexicon else { return }
        let panel = NSSavePanel()
        panel.title = "导出用户数据"
        panel.message = "把自学习和添加的用户词导出为文本文件，可在另一台 Mac 上导入。"
        panel.prompt = "导出"
        panel.nameFieldStringValue = "PinyinX-用户词库-\(Self.dayStamp()).tsv"
        panel.allowedContentTypes = [UTType(filenameExtension: "tsv") ?? .plainText]
        panel.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try lexicon.exportUserDictionaryText().write(to: url, atomically: true, encoding: .utf8)
            hlog("export user data: \(lexicon.userWordCount) words -> \(url.path)")
            showInfo("导出完成", "已导出 \(lexicon.userWordCount) 个用户词到：\n\(url.path)")
        } catch {
            hlog("export user data failed: \(error.localizedDescription)")
            showInfo("导出失败", error.localizedDescription)
        }
    }

    /// 询问合并还是替换：当前没有用户词时直接合并。
    private func askImportMode(lexicon: Lexicon) -> UserDictionaryImportMode? {
        guard lexicon.userWordCount > 0 else { return .merge }
        let alert = NSAlert()
        alert.messageText = "如何导入？"
        alert.informativeText = "当前已有 \(lexicon.userWordCount) 个用户词。\n「合并导入」保留现有词，并加入文件里的词（同名词以文件为准）；\n「替换现有」先清空现有用户词，再导入文件里的词。"
        alert.addButton(withTitle: "合并导入")
        alert.addButton(withTitle: "替换现有")
        alert.addButton(withTitle: "取消")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .merge
        case .alertSecondButtonReturn: return .replace
        default: return nil
        }
    }

    private func presentImportSummary(_ summary: UserDictionaryImportSummary, lexicon: Lexicon, saved: Bool, title: String) {
        var lines = [
            "读取 \(summary.fileEntries) 条：新增 \(summary.added) 条，更新 \(summary.updated) 条。",
            "当前共有 \(lexicon.userWordCount) 个用户词。",
        ]
        if summary.derivedPinyin > 0 {
            lines.append("其中 \(summary.derivedPinyin) 条原文件没有拼音，已按单字读音自动注音。")
        }
        if summary.replacedCount > 0 {
            lines.insert("已先清空原有 \(summary.replacedCount) 个用户词。", at: 0)
        }
        if summary.skipped > 0 {
            lines.append("跳过无法解析或注音的词条：\(summary.skipped) 条。")
        }
        if !saved {
            lines.append("⚠️ 已立即生效，但写入用户词库文件失败，重启后可能丢失。")
        }
        showInfo(title, lines.joined(separator: "\n"))
    }

    @objc private func importSogouData() {
        guard let lexicon else { return }
        let panel = NSOpenPanel()
        panel.title = "导入搜狗词库"
        panel.message = "选择搜狗输入法用户词库备份（SGPU 二进制），或导出的文本词库 / 自定义短语（每行「词,拼音」或纯词表，UTF-8 / UTF-16 / GB18030 均可）。"
        panel.prompt = "导入"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.plainText, .data]
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let mode = askImportMode(lexicon: lexicon) else { return }

        do {
            let summary = try lexicon.importSogouDictionary(from: url, mode: mode)
            let saved = lexicon.saveUserDictionary(to: Lexicon.defaultUserDictionaryURL)
            updateStatusItem()
            hlog("import sogou dictionary: entries=\(summary.fileEntries) added=\(summary.added) updated=\(summary.updated) derived=\(summary.derivedPinyin) skipped=\(summary.skipped) replaced=\(summary.replacedCount) saved=\(saved)")
            presentImportSummary(summary, lexicon: lexicon, saved: saved, title: "导入完成")
        } catch {
            hlog("import sogou dictionary failed: \(error.localizedDescription)")
            showInfo("导入失败", error.localizedDescription)
        }
    }

    @objc private func importUserData() {
        guard let lexicon else { return }
        let panel = NSOpenPanel()
        panel.title = "导入用户数据"
        panel.message = "选择之前导出的用户词库文件（.tsv）。也兼容每行「词 拼音 [权重]」的纯文本，UTF-8 / UTF-16 / GB18030 均可。"
        panel.prompt = "导入"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [UTType(filenameExtension: "tsv") ?? .plainText, .plainText, .commaSeparatedText]
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let mode = askImportMode(lexicon: lexicon) else { return }

        do {
            let summary = try lexicon.importUserDictionary(from: url, mode: mode)
            let saved = lexicon.saveUserDictionary(to: Lexicon.defaultUserDictionaryURL)
            updateStatusItem()
            hlog("import user data: entries=\(summary.fileEntries) added=\(summary.added) updated=\(summary.updated) skipped=\(summary.skipped) replaced=\(summary.replacedCount) saved=\(saved)")
            presentImportSummary(summary, lexicon: lexicon, saved: saved, title: "导入完成")
        } catch {
            hlog("import user data failed: \(error.localizedDescription)")
            showInfo("导入失败", error.localizedDescription)
        }
    }

    // MARK: - 中 / 英模式

    private func toggleMode() {
        setMode(mode == .chinese ? .english : .chinese)
    }

    private func setMode(_ newMode: InputMode) {
        guard newMode != mode else { return }
        if mode == .chinese {
            finishComposition()
        }
        mode = newMode
        updateStatusItem()
        hlog("mode -> \(newMode == .chinese ? "chinese" : "english")")
    }

    // MARK: - 授权轮询

    private func promptPermission() {
        guard !permissionPromptShown else { return }
        permissionPromptShown = true
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    private func poll() {
        let trusted = AXIsProcessTrusted()
        if trusted != isTrusted {
            isTrusted = trusted
            if trusted {
                hlog("accessibility granted; tap=\(tapController.ensureRunning())")
            } else {
                tapController.stop()
                cancelComposition()
                hlog("accessibility revoked; tap stopped")
            }
            updateStatusItem()
        } else if trusted && !tapController.isRunning {
            // tap 被系统超时禁用后自动恢复
            let ok = tapController.ensureRunning()
            if ok { hlog("tap re-enabled") }
        }

        // 密码框等安全输入区域：系统不再把按键交给事件监听，及时收起候选窗
        if mode == .chinese, IsSecureEventInputEnabled(), composer?.isComposing == true {
            cancelComposition()
        }
    }

    @objc private func frontmostAppChanged(_ note: Notification) {
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        let pid = app?.processIdentifier ?? 0
        guard pid != lastFrontmostPID else { return }
        lastFrontmostPID = pid
        lastEmittedChar = nil
        cancelComposition()
    }

    // MARK: - 按键处理

    /// 返回 true 表示消费该按键。
    private func handleKeyDown(_ event: NSEvent) -> Bool {
        guard isTrusted, let composer else { return false }

        // 中 / 英切换快捷键：⌥Space（英文模式下也要能按回来，所以放在中文模式判断之前）
        if HotKey.isModeToggle(keyCode: event.keyCode, flags: event.modifierFlags) {
            if !event.isARepeat {
                if composer.isComposing { finishComposition() }
                toggleMode()
            }
            return true
        }

        guard mode == .chinese else {
            // 英文直通时也记录末字符：AX 读不到前文的应用里，切回中文后紧接的标点仍能判断对
            notePassedThrough(event)
            return false
        }

        if IsSecureEventInputEnabled() {
            cancelComposition()
            return false
        }

        // 带 Command / Control / Option 的快捷键交还系统，同时放弃当前组合
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        if !mods.isEmpty {
            cancelComposition()
            return false
        }

        // 未组合时：中文标点直接映射为全角，不依赖系统当前输入源；
        // 数字后的 . , : ; 保持半角（0.5 / 1,000 / 10:30）
        if !composer.isComposing, let mapped = chinesePunctuation(for: event, previous: punctuationContext()) {
            TextInjector.insert(mapped)
            lastEmittedChar = mapped.last
            return true
        }

        switch composer.handle(event: event) {
        case .ignored:
            if composer.isComposing {
                // Tab、功能键等未处理按键：先把当前高亮上屏，再放行该键
                finishComposition()
            }
            notePassedThrough(event)
            return false

        case .handled:
            refreshPanel()
            return true

        case .commit(let text):
            TextInjector.insert(text)
            lastEmittedChar = text.last
            refreshPanel()
            return true

        case .commitContinue(let text):
            TextInjector.insert(text)
            lastEmittedChar = text.last
            refreshPanel()
            return true

        case .commitThenPassthrough(let text):
            // 把候选文本和紧随其后的标点合并注入，保证顺序且不受系统输入源干扰
            // 这里光标前一个字符就是刚上屏的候选文本，直接拿它的末字判断
            let punctuation = chinesePunctuation(for: event, previous: text.last) ?? (event.characters ?? "")
            TextInjector.insert(text + punctuation)
            lastEmittedChar = punctuation.last
            refreshPanel()
            return true
        }
    }

    private func chinesePunctuation(for event: NSEvent, previous: Character?) -> String? {
        guard let chars = event.characters, chars.count == 1, let ch = chars.first else { return nil }
        return Punctuation.output(for: ch, previous: previous)
    }

    /// 标点判断用的“光标前一个字符”：优先问系统要真实前文，读不到时退回自己记录的末字符。
    private func punctuationContext() -> Character? {
        switch AccessibilityCaret.contextBeforeCaret() {
        case .previous(let ch): return ch
        case .atStart: return nil
        case .unavailable: return lastEmittedChar
        }
    }

    /// 透传给前台应用的按键（数字、符号等）：更新/清空末字符记录。
    private func notePassedThrough(_ event: NSEvent) {
        // 快捷键（复制、粘贴、撤销等）可能改变光标前内容，记录作废
        if !event.modifierFlags.intersection([.command, .control]).isEmpty {
            lastEmittedChar = nil
            return
        }
        if let chars = event.characters, chars.count == 1, let ch = chars.first,
           ch.isASCII, !ch.isNewline, ch != "\u{7F}" {
            lastEmittedChar = ch
        } else {
            // 退格、方向键、回车、Tab、Esc 等：光标位置可能变化，记录作废
            lastEmittedChar = nil
        }
    }

    /// 把当前高亮候选上屏并结束组合（若仍在组合中）；用于切模式、遇到未处理按键时收尾。
    private func finishComposition() {
        guard let composer, composer.isComposing else {
            hidePanel()
            return
        }
        if let text = composer.session.commitToFinish(), !text.isEmpty {
            TextInjector.insert(text)
            lastEmittedChar = text.last
        }
        refreshPanel()
    }

    private func cancelComposition() {
        if composer?.session.isEmpty == false {
            _ = composer?.session.cancel()
        }
        hidePanel()
    }

    // MARK: - 候选窗

    private func refreshPanel() {
        guard let composer, let panel else { hidePanel(); return }
        let session = composer.session
        guard !session.isEmpty else {
            hidePanel()
            return
        }
        let anchor = AccessibilityCaret.screenRect() ?? fallbackAnchor()
        if session.isExpanded {
            let columns = CandidateBarView.preferredGridColumns(
                for: session.candidates,
                maxWidth: CandidateBarView.maxWidth(for: anchor)
            )
            session.setGridColumns(columns)
        }
        panel.show(items: session.pageItems,
                   selectedIndex: session.selectedIndex,
                   rawPinyin: session.raw,
                   page: session.currentPage,
                   pageCount: session.pageCount,
                   expanded: session.isExpanded,
                   gridColumns: session.gridColumns,
                   anchor: anchor)
    }

    private func hidePanel() {
        panel?.hide()
    }

    private func fallbackAnchor() -> NSRect {
        // 读不到光标位置时退化为鼠标附近，保证候选窗始终可见
        let p = NSEvent.mouseLocation
        return NSRect(x: p.x, y: p.y - 18, width: 2, height: 20)
    }

    private func handlePanelClick(_ index: Int) {
        guard let composer else { return }
        if let text = composer.session.commit(globalIndex: index), !text.isEmpty {
            TextInjector.insert(text)
            lastEmittedChar = text.last
        }
        refreshPanel()
    }
}
