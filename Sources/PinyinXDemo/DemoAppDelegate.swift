import AppKit
import PinyinEngine
import PinyinUI

/// 演示 App 的代理：搭建窗口、后台加载词典、把本地键盘事件交给 InputComposer，
/// 候选窗用自绘 CandidatePanel，并把选中的文本插入 NSTextView。
final class DemoAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow!
    private var textView: NSTextView!
    private var statusLabel: NSTextField!
    private var panel: CandidatePanel!
    private var composer: InputComposer?
    private var keyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildUI()
        loadEngine()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // MARK: - UI

    private func buildUI() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 480),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered,
                              defer: false)
        window.title = "PinyinX 演示"
        window.minSize = NSSize(width: 520, height: 320)
        window.center()
        window.delegate = self
        window.setFrameAutosaveName("PinyinXDemoWindow")

        let root = NSView()
        window.contentView = root

        let header = NSTextField(labelWithString: "输入拼音 · 空格/数字选词 · = / - 翻页 · ← → 移动 · ↓ 展开多行候选（↑ 收起）· 带剩余拼音的候选可分段选字 · 回车上屏拼音 · Esc 取消")
        header.font = .systemFont(ofSize: 12)
        header.textColor = .secondaryLabelColor
        header.lineBreakMode = .byTruncatingTail
        header.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(header)

        let status = NSTextField(labelWithString: "正在加载词典…")
        status.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        status.textColor = .tertiaryLabelColor
        status.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(status)
        statusLabel = status

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 12
        scroll.layer?.masksToBounds = true
        scroll.layer?.borderWidth = 1
        scroll.layer?.borderColor = NSColor.separatorColor.cgColor
        root.addSubview(scroll)

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 700, height: 360))
        textView.isRichText = false
        textView.allowsUndo = true
        textView.font = .systemFont(ofSize: 22)
        textView.textColor = .labelColor
        textView.backgroundColor = .clear
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 14, height: 14)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticTextCompletionEnabled = false
        scroll.documentView = textView
        self.textView = textView

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            header.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -20),

            status.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 5),
            status.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            status.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -20),

            scroll.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
        ])

        self.window = window
        self.panel = CandidatePanel()
        panel.onSelect = { [weak self] index in self?.handlePanelClick(index) }

        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(textView)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - 引擎

    private func loadEngine() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let start = CFAbsoluteTimeGetCurrent()
            // 打包后的 App 从 Bundle 取词典；开发期直接跑二进制时回退到工作目录 data/lexicon.tsv
            let bundled = Bundle.main.path(forResource: "lexicon", ofType: "bin") ?? Bundle.main.path(forResource: "lexicon", ofType: "tsv")
            let fallback = FileManager.default.currentDirectoryPath + "/data/lexicon.bin"
            let path = bundled ?? fallback
            let lexicon = try? Lexicon(contentsOf: URL(fileURLWithPath: path))
            let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000

            DispatchQueue.main.async {
                guard let self else { return }
                guard let lexicon else {
                    self.statusLabel.stringValue = "词典加载失败：\(path)"
                    return
                }
                let decoder = PinyinDecoder(lexicon: lexicon)
                let session = InputSession(decoder: decoder, pageSize: 9)
                let userPath = Lexicon.defaultUserDictionaryURL
                let loadedUserWords = lexicon.loadUserDictionary(from: userPath)
                session.onLearnWord = { word, pinyin in
                    lexicon.addUserWord(word, pinyin: pinyin)
                    lexicon.saveUserDictionary(to: userPath)
                }
                self.composer = InputComposer(session: session)
                self.statusLabel.stringValue = String(
                    format: "就绪 · %d 个词条 · 用户词 %d 个 · 词典加载 %.0f ms",
                    lexicon.entryCount, loadedUserWords, elapsed
                )
                self.installKeyMonitor()
                self.runDebugScriptIfNeeded()
            }
        }
    }

    /// 调试/自动化验证：启动参数 `--type nihao` 会沿真实会话路径喂入字母并刷新候选窗；
    /// 追加 `--commit` 则再按空格上屏首选候选；`--picks 宇,叔` 模拟依次点选指定候选。
    /// 仅用于开发期 UI 检查。
    private func runDebugScriptIfNeeded() {
        let args = CommandLine.arguments
        guard let typeIndex = args.firstIndex(of: "--type"), typeIndex + 1 < args.count else { return }
        let text = args[typeIndex + 1]
        let shouldCommit = args.contains("--commit")
        var pickNames: [String] = []
        if let pickIndex = args.firstIndex(of: "--picks"), pickIndex + 1 < args.count {
            pickNames = args[pickIndex + 1].split(separator: ",").map(String.init)
        }
        // `--down N`：模拟连按 N 次 ↓（第 1 次展开多行网格，其余在行间下移）
        var downPresses = 0
        if let downIndex = args.firstIndex(of: "--down"), downIndex + 1 < args.count {
            downPresses = Int(args[downIndex + 1]) ?? 0
        }
        // `--up N`：模拟连按 N 次 ↑
        var upPresses = 0
        if let upIndex = args.firstIndex(of: "--up"), upIndex + 1 < args.count {
            upPresses = Int(args[upIndex + 1]) ?? 0
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, let composer = self.composer else { return }
            for ch in text {
                _ = composer.session.handleLetter(ch)
            }
            self.refreshPanel()
            if downPresses > 0 {
                for _ in 0..<downPresses { _ = composer.session.moveDown() }
                self.refreshPanel()
            }
            if upPresses > 0 {
                for _ in 0..<upPresses { _ = composer.session.moveUp() }
                self.refreshPanel()
            }
            if shouldCommit, let committed = composer.session.commitSelected() {
                self.insert(committed)
                self.refreshPanel()
            }
            for name in pickNames {
                guard let idx = composer.session.candidates.firstIndex(where: { $0.text == name }) else {
                    NSLog("[PinyinXDemo] pick %@ not found", name)
                    continue
                }
                if let committed = composer.session.commit(globalIndex: idx) {
                    self.insert(committed)
                    self.refreshPanel()
                }
            }
        }
    }

    // MARK: - 键盘

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let composer = self.composer, event.window === self.window else {
                return event
            }
            switch composer.handle(event: event) {
            case .ignored:
                return event
            case .handled:
                self.refreshPanel()
                return nil
            case .commit(let text):
                self.insert(text)
                self.hidePanel()
                return nil
            case .commitContinue(let text):
                self.insert(text)
                self.refreshPanel()
                return nil
            case .commitThenPassthrough(let text):
                self.insert(text)
                if composer.session.isEmpty {
                    self.hidePanel()
                } else {
                    self.refreshPanel()
                }
                return event
            }
        }
    }

    private func insert(_ text: String) {
        let range = textView.selectedRange()
        textView.insertText(text, replacementRange: range)
        textView.scrollRangeToVisible(textView.selectedRange())
    }

    // MARK: - 候选窗

    private func refreshPanel() {
        guard let composer else { return }
        let session = composer.session
        guard !session.isEmpty else {
            hidePanel()
            return
        }
        let anchor = caretScreenRect() ?? fallbackAnchor()
        // 展开多行网格时按候选文字长度自适应列数（长句自动用更少列，保证完整显示）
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

    private func handlePanelClick(_ index: Int) {
        guard let composer else { return }
        if let text = composer.session.commit(globalIndex: index) {
            insert(text)
        }
        if composer.session.isEmpty {
            hidePanel()
        } else {
            refreshPanel()
        }
        window.makeFirstResponder(textView)
    }

    /// 光标在屏幕坐标系中的矩形，候选窗据此定位。
    private func caretScreenRect() -> NSRect? {
        let insertion = textView.selectedRange().location
        var actual = NSRange()
        let rect = textView.firstRect(forCharacterRange: NSRange(location: insertion, length: 0), actualRange: &actual)
        guard rect.origin.x.isFinite, rect.origin.y.isFinite, rect.height > 0, rect.height < 400,
              rect.width >= 0, rect.width < 400 else {
            return nil
        }
        return rect
    }

    private func fallbackAnchor() -> NSRect {
        let inWindow = textView.convert(NSRect(x: 16, y: 12, width: 2, height: 22), to: nil)
        return window.convertToScreen(inWindow)
    }

    // MARK: - 窗口事件

    func windowDidResignKey(_ notification: Notification) {
        _ = composer?.session.cancel()
        hidePanel()
    }
}
