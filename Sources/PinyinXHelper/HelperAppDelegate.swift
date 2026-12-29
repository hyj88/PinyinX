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

    // MARK: - 生命周期

    func applicationDidFinishLaunching(_ notification: Notification) {
        selfTest = CommandLine.arguments.contains("--self-test")
        if selfTest {
            loadEngine()
            return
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
                let loadedUser = lexicon.loadUserDictionary(from: userPath)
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
            ("yushu", "宇叔"),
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

        // 大写字母回归：Shift+字母 / Caps Lock 应直接输出大写字母，不进入拼音缓冲
        func keyEvent(chars: String, ignoring: String, flags: NSEvent.ModifierFlags) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                             windowNumber: 0, context: nil, characters: chars,
                             charactersIgnoringModifiers: ignoring, isARepeat: false, keyCode: 0)!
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
        // 小写字母仍正常进入拼音缓冲
        _ = composer.session.cancel()
        let lower = keyEvent(chars: "a", ignoring: "a", flags: [])
        if case .handled = composer.handle(event: lower), composer.session.raw == "a" {
            hlog("self-test lowercase a -> handled(raw=a) OK")
        } else {
            hlog("self-test lowercase a -> FAIL")
            ok = false
        }

        // 用户数据导出 / 导入回归（只动内存与临时目录，不碰真实用户词库文件）
        if let lexicon {
            let exportText = lexicon.exportUserDictionaryText()
            let exportOK = exportText.contains("# PinyinX 用户词库导出 v1")
                && exportText.contains("宇叔\tyu'shu\t")
            hlog("self-test export user data -> \(lexicon.userWordCount) words \(exportOK ? "OK" : "FAIL")")
            if !exportOK { ok = false }

            let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("PinyinXSelfTest-\(getpid())", isDirectory: true)
            try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            let before = lexicon.userWordCount

            // 合并导入：2 条有效（2 列 / 3 列各一条），2 行无效被跳过
            let mergeFile = tmpDir.appendingPathComponent("merge.tsv")
            try? "# 注释\r\n词条甲\tci'tiao'jia\r\n词条乙\tci'tiao'yi\t123\r\n只有一列\r\n坏拼音\t123abc\t5\r\n"
                .write(to: mergeFile, atomically: true, encoding: .utf8)
            var mergeOK = false
            if let s = try? lexicon.importUserDictionary(from: mergeFile, mode: .merge) {
                mergeOK = s.fileEntries == 2 && s.added == 2 && s.updated == 0 && s.skipped == 2
                    && s.replacedCount == 0
                    && lexicon.userWordCount == before + 2
                    && lexicon.lookup("citiaojia")?.first?.word == "词条甲"
                    && lexicon.lookup("citiaoyi")?.first?.word == "词条乙"
                    && lexicon.lookupAbbreviation("ctj")?.contains(where: { $0.word == "词条甲" }) == true
                    && lexicon.exportUserDictionaryText().contains("词条甲\tci'tiao'jia\t")
            }
            hlog("self-test import user data (merge) -> \(mergeOK ? "OK" : "FAIL")")
            if !mergeOK { ok = false }

            // 合并导入同名覆盖：更新计数 +1，总数不变
            let updateFile = tmpDir.appendingPathComponent("update.tsv")
            try? "词条甲 ci'tiao'jia 5\n".write(to: updateFile, atomically: true, encoding: .utf8)
            var updateOK = false
            if let s = try? lexicon.importUserDictionary(from: updateFile, mode: .merge) {
                updateOK = s.fileEntries == 1 && s.added == 0 && s.updated == 1 && s.skipped == 0
                    && lexicon.userWordCount == before + 2
                    && lexicon.lookup("citiaojia")?.first?.word == "词条甲"
            }
            hlog("self-test import user data (update) -> \(updateOK ? "OK" : "FAIL")")
            if !updateOK { ok = false }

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

            try? FileManager.default.removeItem(at: tmpDir)
        }

        hlog("self-test \(ok ? "PASS" : "FAIL")")
        exit(ok ? 0 : 1)
    }

    // MARK: - 状态栏与菜单

    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.toolTip = "中文输入法"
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
        var tip = "中文输入法 · " + (mode == .chinese ? "中文输入" : "英文输入（直通）")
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

        let hint = NSMenuItem(title: "双击 Shift 切换中 / 英", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.addItem(hint)
        menu.addItem(.separator())

        let exportItem = NSMenuItem(title: "导出用户数据…", action: #selector(exportUserData), keyEquivalent: "")
        exportItem.target = self
        exportItem.isEnabled = engineReady && lexicon != nil
        menu.addItem(exportItem)

        let importItem = NSMenuItem(title: "导入用户数据…", action: #selector(importUserData), keyEquivalent: "")
        importItem.target = self
        importItem.isEnabled = engineReady && lexicon != nil
        menu.addItem(importItem)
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
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-n", Bundle.main.bundleURL.path]
        try? task.run()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
    }

    @objc private func quitHelper() {
        NSApp.terminate(nil)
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

        var mode: UserDictionaryImportMode = .merge
        if lexicon.userWordCount > 0 {
            let alert = NSAlert()
            alert.messageText = "如何导入？"
            alert.informativeText = "当前已有 \(lexicon.userWordCount) 个用户词。\n「合并导入」保留现有词，并加入文件里的词（同名词以文件为准）；\n「替换现有」先清空现有用户词，再导入文件里的词。"
            alert.addButton(withTitle: "合并导入")
            alert.addButton(withTitle: "替换现有")
            alert.addButton(withTitle: "取消")
            switch alert.runModal() {
            case .alertFirstButtonReturn: mode = .merge
            case .alertSecondButtonReturn: mode = .replace
            default: return
            }
        }

        do {
            let summary = try lexicon.importUserDictionary(from: url, mode: mode)
            let saved = lexicon.saveUserDictionary(to: Lexicon.defaultUserDictionaryURL)
            updateStatusItem()
            hlog("import user data: entries=\(summary.fileEntries) added=\(summary.added) updated=\(summary.updated) skipped=\(summary.skipped) replaced=\(summary.replacedCount) saved=\(saved)")
            var lines = [
                "读取 \(summary.fileEntries) 条：新增 \(summary.added) 条，更新 \(summary.updated) 条。",
                "当前共有 \(lexicon.userWordCount) 个用户词。",
            ]
            if summary.replacedCount > 0 {
                lines.insert("已先清空原有 \(summary.replacedCount) 个用户词。", at: 0)
            }
            if summary.skipped > 0 {
                lines.append("跳过无法解析的行：\(summary.skipped) 行。")
            }
            if !saved {
                lines.append("⚠️ 已立即生效，但写入用户词库文件失败，重启后可能丢失。")
            }
            showInfo("导入完成", lines.joined(separator: "\n"))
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
        cancelComposition()
    }

    // MARK: - 按键处理

    /// 返回 true 表示消费该按键。
    private func handleKeyDown(_ event: NSEvent) -> Bool {
        guard mode == .chinese, isTrusted, let composer else { return false }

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

        // 未组合时：中文标点直接映射为全角，不依赖系统当前输入源
        if !composer.isComposing, let mapped = chinesePunctuation(for: event) {
            TextInjector.insert(mapped)
            return true
        }

        switch composer.handle(event: event) {
        case .ignored:
            if composer.isComposing {
                // Tab、功能键等未处理按键：先把当前高亮上屏，再放行该键
                finishComposition()
            }
            return false

        case .handled:
            refreshPanel()
            return true

        case .commit(let text):
            TextInjector.insert(text)
            refreshPanel()
            return true

        case .commitContinue(let text):
            TextInjector.insert(text)
            refreshPanel()
            return true

        case .commitThenPassthrough(let text):
            // 把候选文本和紧随其后的标点合并注入，保证顺序且不受系统输入源干扰
            let punctuation = chinesePunctuation(for: event) ?? (event.characters ?? "")
            TextInjector.insert(text + punctuation)
            refreshPanel()
            return true
        }
    }

    private func chinesePunctuation(for event: NSEvent) -> String? {
        guard let chars = event.characters, chars.count == 1, let ch = chars.first else { return nil }
        return Punctuation.map(ch)
    }

    /// 把当前高亮候选上屏（若仍在组合中）；用于切模式、切应用、遇到未处理按键时收尾。
    private func finishComposition() {
        guard let composer, composer.isComposing else {
            hidePanel()
            return
        }
        if let text = composer.session.commitSelected(), !text.isEmpty {
            TextInjector.insert(text)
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
        }
        refreshPanel()
    }
}
