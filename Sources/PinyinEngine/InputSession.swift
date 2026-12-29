import Foundation

/// 与 UI 无关的输入会话状态机：维护拼音缓冲、候选列表、当前高亮与分页。
/// 演示 App 和 IMK 输入法控制器共用这一层，保证两条链路的选词/翻页逻辑一致。
///
/// 支持"分段上屏"：选中只覆盖前缀的候选（consumed < raw.count）时，
/// 上屏该段并把剩余拼音留在缓冲里继续组合；连续分段记录下来的片段会拼成一个新词
/// 通过 onLearnWord 交给上层记住（下次可直接整词出现）。
public final class InputSession {
    public private(set) var raw: String = ""
    public private(set) var candidates: [Candidate] = []
    public private(set) var selectedIndex: Int = 0
    public let pageSize: Int

    /// 多行展开：↓ 展开为网格。列数默认 9 并对应数字键 1–9；
    /// 候选文字较长时由界面按可用宽度调小列数（setGridColumns），保证候选能完整显示、不都截成同一个省略号。
    public private(set) var gridColumns = 9
    public let gridRows = 5
    public private(set) var isExpanded = false

    /// 界面在展开时根据候选长度与窗口可用宽度设置列数（1...9）。
    public func setGridColumns(_ count: Int) {
        gridColumns = min(max(1, count), 9)
    }

    /// 用户通过分段选词拼出新词时回调（word, pinyin），由上层写入用户词库。
    public var onLearnWord: ((String, String) -> Void)?

    private let decoder: PinyinDecoder
    /// 本次组合里已经分段上屏的片段（用于拼成新词学习）。
    private var pendingPieces: [(text: String, pinyin: String)] = []

    public init(decoder: PinyinDecoder, pageSize: Int = 9) {
        self.decoder = decoder
        self.pageSize = pageSize
    }

    public var isEmpty: Bool { raw.isEmpty }

    // MARK: - 分页与选择

    /// 单行模式下每页 9 个；展开为网格后每页 gridColumns × gridRows 个。
    public var displayPageSize: Int { isExpanded ? gridColumns * gridRows : pageSize }

    public var currentPage: Int { selectedIndex / displayPageSize }
    public var pageCount: Int { max(1, (candidates.count + displayPageSize - 1) / displayPageSize) }
    public var pageStart: Int { currentPage * displayPageSize }
    public var pageEnd: Int { min(candidates.count, pageStart + displayPageSize) }

    /// 当前页的候选（保持全局下标，便于 UI 显示序号与高亮）。
    public var pageItems: [(index: Int, candidate: Candidate)] {
        guard !candidates.isEmpty else { return [] }
        return (pageStart..<pageEnd).map { ($0, candidates[$0]) }
    }

    public var selectedCandidate: Candidate? {
        guard selectedIndex < candidates.count else { return nil }
        return candidates[selectedIndex]
    }

    /// 是否存在可逐字分段选择的候选。
    public var hasPartialCandidates: Bool {
        candidates.contains { $0.consumed > 0 && $0.consumed < raw.count }
    }

    // MARK: - 输入

    /// 追加字母（a-z）；返回是否被当前输入法消费。
    @discardableResult
    public func handleLetter(_ ch: Character) -> Bool {
        guard ch.isASCII, ch.isLetter else { return false }
        raw.append(contentsOf: ch.lowercased())
        refresh()
        return true
    }

    /// 删除缓冲末尾字符；空缓冲返回 false（交给系统做删除）。
    @discardableResult
    public func handleBackspace() -> Bool {
        guard !raw.isEmpty else { return false }
        raw.removeLast()
        if raw.isEmpty {
            // 拼音全删掉了，分段片段也作废，展开状态一并复位
            pendingPieces.removeAll()
            isExpanded = false
        }
        refresh()
        return true
    }

    // MARK: - 上屏

    /// 上屏当前高亮候选。若只是分段候选，返回该段文本且会话继续（isEmpty == false）。
    public func commitSelected() -> String? {
        guard let selected = selectedCandidate else { return commitRaw() }
        return commitCandidate(selected)
    }

    /// 结束本次组合并上屏：若高亮是完整候选则走正常上屏（保留用户词学习）；
    /// 若高亮是分段候选，则先上屏该段，再自动补完剩余拼音的首选完整候选（或原始拼音），确保会话彻底清空且不误学词。
    public func commitToFinish() -> String? {
        guard !raw.isEmpty else { return nil }
        guard let selected = selectedCandidate else { return commitRaw() }
        if selected.consumed >= raw.count {
            return commitCandidate(selected, learn: true)
        }
        var parts: [String] = []
        if let first = commitCandidate(selected, learn: false) {
            parts.append(first)
        }
        while !raw.isEmpty {
            if let next = candidates.first(where: { $0.consumed >= raw.count }),
               let text = commitCandidate(next, learn: false) {
                parts.append(text)
            } else if let rest = commitRaw() {
                parts.append(rest)
            } else {
                break
            }
        }
        pendingPieces.removeAll()
        return parts.isEmpty ? nil : parts.joined()
    }

    /// 上屏当前页第 slot 个候选（0-based，对应数字键 1-9）。
    /// 展开为网格时，数字键选择"当前高亮行"的第 slot+1 列。
    public func commit(pageSlot slot: Int) -> String? {
        let base: Int
        if isExpanded {
            guard slot < gridColumns else { return nil }
            let rowInPage = (selectedIndex - pageStart) / gridColumns
            base = pageStart + rowInPage * gridColumns
        } else {
            base = pageStart
        }
        let index = base + slot
        guard index >= 0, index < pageEnd else { return nil }
        return commitCandidate(candidates[index])
    }

    /// 上屏指定全局下标的候选（鼠标点击候选窗用）。
    public func commit(globalIndex index: Int) -> String? {
        guard index >= 0, index < candidates.count else { return nil }
        return commitCandidate(candidates[index])
    }

    /// 不上屏任何候选，直接把输入缓冲原样上屏（回车场景）。
    public func commitRaw() -> String? {
        guard !raw.isEmpty else { return nil }
        let text = raw
        clear()
        return text
    }

    /// 取消本次输入（Esc / 失焦）。
    @discardableResult
    public func cancel() -> Bool {
        guard !raw.isEmpty else { return false }
        clear()
        return true
    }

    // MARK: - 翻页与移动高亮

    @discardableResult
    public func nextPage() -> Bool {
        let next = pageStart + displayPageSize
        guard next < candidates.count else { return false }
        selectedIndex = next
        return true
    }

    @discardableResult
    public func previousPage() -> Bool {
        guard currentPage > 0 else { return false }
        selectedIndex = pageStart - displayPageSize
        return true
    }

    @discardableResult
    public func moveSelection(by delta: Int) -> Bool {
        guard !candidates.isEmpty else { return false }
        let next = min(max(0, selectedIndex + delta), candidates.count - 1)
        guard next != selectedIndex else { return false }
        selectedIndex = next
        return true
    }

    // MARK: - 多行网格（↓ 展开）

    /// ↓：未展开时展开为多行网格；已展开时下移一行（到最后一行则不动，可借 _ / = 翻页）。
    @discardableResult
    public func moveDown() -> Bool {
        guard !candidates.isEmpty else { return false }
        if !isExpanded {
            isExpanded = true
            return true
        }
        let target = selectedIndex + gridColumns
        guard target < candidates.count else { return false }
        selectedIndex = target
        return true
    }

    /// ↑：已展开时上移一行（跨页回卷到上一页末行）；在全局第一行时收起为单行。
    @discardableResult
    public func moveUp() -> Bool {
        guard !candidates.isEmpty, isExpanded else { return false }
        if selectedIndex >= gridColumns {
            selectedIndex -= gridColumns
            return true
        }
        isExpanded = false
        return true
    }

    /// Esc：展开状态下先收起，再按一次才取消输入。
    @discardableResult
    public func handleEscape() -> Bool {
        if isExpanded {
            isExpanded = false
            return true
        }
        return cancel()
    }

    // MARK: - 内部

    private func commitCandidate(_ candidate: Candidate, learn: Bool = true) -> String? {
        // 完整候选：结束本次组合；如果之前有分段片段，合成一个新词记住
        if candidate.consumed >= raw.count {
            if learn {
                finalizeLearning(with: candidate)
            } else {
                pendingPieces.removeAll()
            }
            clear()
            return candidate.text
        }

        // 分段候选：只上屏前缀，剩余拼音继续组合并刷新候选
        if learn {
            pendingPieces.append((text: candidate.text, pinyin: candidate.pinyin))
        }
        raw = String(raw.dropFirst(candidate.consumed))
        refresh()
        return candidate.text
    }

    private func finalizeLearning(with last: Candidate) {
        guard !pendingPieces.isEmpty else { return }
        let pieces = pendingPieces
        pendingPieces.removeAll()
        let word = pieces.map { $0.text }.joined() + last.text
        let pinyin = (pieces.map { $0.pinyin } + [last.pinyin]).joined(separator: "'")
        guard word.count >= 2 else { return }
        // 只学习词长与音节数一致、且都是纯汉字的组合，避免把整句/标点学进去
        let syllables = pinyin.split(separator: "'").count
        guard syllables == word.count, word.allSatisfy({ $0.unicodeScalars.allSatisfy { $0.value >= 0x4E00 && $0.value <= 0x9FFF } }) else {
            return
        }
        onLearnWord?(word, pinyin)
    }

    private func refresh() {
        candidates = raw.isEmpty ? [] : decoder.decode(raw)
        selectedIndex = 0
    }

    private func clear() {
        raw = ""
        candidates = []
        selectedIndex = 0
        isExpanded = false
        pendingPieces.removeAll()
    }
}
