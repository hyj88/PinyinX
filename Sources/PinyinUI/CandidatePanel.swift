import AppKit
import PinyinEngine

/// 自绘候选窗视图：上方一行拼音提示 + 页码，下方候选。
/// - 单行模式：候选横向排列，高亮项带圆角底色。
/// - 多行网格模式（按 ↓ 展开）：候选按 9 列 × N 行排列，每列宽度一致，
///   每项序号对应该列的数字键（1–9），方便在大量单字里快速定位。
/// 使用 flipped 坐标，便于按行布局。
public final class CandidateBarView: NSView {
    public var onClick: ((Int) -> Void)?

    private var items: [(index: Int, candidate: Candidate)] = []
    private var selectedIndex: Int = 0
    private var rawPinyin: String = ""
    private var page: Int = 0
    private var pageCount: Int = 1
    private var isGrid: Bool = false
    private var gridColumns: Int = 9
    private var visibleItems: [(index: Int, slot: Int, number: Int, text: String, hint: String?, rect: NSRect)] = []
    private var cachedSize: NSSize = NSSize(width: 240, height: 52)

    private let hintFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
    private let remainderFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
    private let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold)
    private let pageFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    private let itemFont = NSFont.systemFont(ofSize: 19, weight: .regular)
    private let selectedItemFont = NSFont.systemFont(ofSize: 19, weight: .semibold)
    private let gridItemFont = NSFont.systemFont(ofSize: 17, weight: .regular)
    private let gridSelectedItemFont = NSFont.systemFont(ofSize: 17, weight: .semibold)

    // 布局常量
    private let horizontalPadding: CGFloat = 12
    private let topPadding: CGFloat = 8
    private let bottomPadding: CGFloat = 8
    private let hintHeight: CGFloat = 16
    private let hintGap: CGFloat = 3
    private let itemHeight: CGFloat = 34
    private let gridItemHeight: CGFloat = 32
    private let itemGap: CGFloat = 2
    private let itemInnerPadding: CGFloat = 9
    private let numberWidth: CGFloat = 12
    private let numberGap: CGFloat = 4
    private let maxItemTextWidth: CGFloat = 190
    private let maxGridCellWidth: CGFloat = 260

    /// 展开为网格时按候选文字长度选择列数：从 9 列往下试，直到每列能完整放下最长的候选文字。
    /// 长句候选（如 9 个字）会自动变成 4–5 列，避免所有候选都显示成"今天晚…"。
    public static func preferredGridColumns(for candidates: [Candidate], maxWidth: CGFloat) -> Int {
        guard !candidates.isEmpty else { return 9 }
        let font = NSFont.systemFont(ofSize: 17, weight: .regular)
        let overhead: CGFloat = 9 * 2 + 12 + 4 // 左右内边距 + 序号宽 + 间距
        var requiredCell: CGFloat = 0
        for c in candidates {
            let text = min(ceil((c.text as NSString).size(withAttributes: [.font: font]).width) + 2, 190)
            requiredCell = max(requiredCell, text + overhead)
        }
        let available = maxWidth - 12 * 2
        let gap: CGFloat = 2
        for cols in stride(from: 9, through: 1, by: -1) {
            let fitted = floor((available - gap * CGFloat(cols - 1)) / CGFloat(cols))
            let cell = min(fitted, 260)
            if cell >= requiredCell { return cols }
        }
        return 1
    }

    /// 与 CandidatePanel 一致的可用宽度（屏幕宽度减去左右留白，且不超过 1100）。
    public static func maxWidth(for anchor: NSRect) -> CGFloat {
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchor) }) ?? NSScreen.main ?? NSScreen.screens.first
        let visibleWidth = screen?.visibleFrame.width ?? 1100
        return max(260, min(1100, visibleWidth - 32))
    }

    public override var isFlipped: Bool { true }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// 更新内容并重新计算尺寸；返回面板应使用的尺寸。
    public func configure(items: [(index: Int, candidate: Candidate)],
                          selectedIndex: Int,
                          rawPinyin: String,
                          page: Int,
                          pageCount: Int,
                          expanded: Bool,
                          gridColumns: Int,
                          maxWidth: CGFloat) -> NSSize {
        self.items = items
        self.selectedIndex = selectedIndex
        self.rawPinyin = rawPinyin
        self.page = page
        self.pageCount = pageCount
        self.isGrid = expanded
        self.gridColumns = max(1, gridColumns)

        let size = computeSize(maxWidth: maxWidth)
        cachedSize = size
        frame = NSRect(origin: .zero, size: size)
        computeVisibleItems(size: size)
        needsDisplay = true
        return size
    }

    // MARK: - 布局

    private func textWidth(_ text: String, font: NSFont) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width
    }

    private func itemWidth(for candidate: Candidate) -> CGFloat {
        let raw = textWidth(candidate.text, font: itemFont)
        var width = itemInnerPadding * 2 + numberWidth + numberGap + min(ceil(raw), maxItemTextWidth)
        if let hint = remainderHint(for: candidate) {
            width += 4 + ceil(textWidth(hint, font: remainderFont))
        }
        return width
    }

    /// 分段候选（只消耗前缀）在候选词后用浅色小字显示剩余拼音，如 "宇 shu"；
    /// 误输入纠正得到的候选标一个「修正」小字，提示这是按误击模型改过拼音的结果。
    private func remainderHint(for candidate: Candidate) -> String? {
        if candidate.typoCost != nil, candidate.consumed >= rawPinyin.count { return "修正" }
        guard candidate.consumed > 0, candidate.consumed < rawPinyin.count else { return nil }
        return String(rawPinyin.dropFirst(candidate.consumed))
    }

    private struct LayoutMetrics {
        var itemWidths: [CGFloat]   // 单行：每项宽度；网格：每列统一宽度（取前 columns 个）
        var chosen: Int             // 实际可见的候选数
        var totalWidth: CGFloat
        var height: CGFloat
        var columns: Int
        var isGrid: Bool
        var cellWidth: CGFloat
        var rows: Int
        var rowHeight: CGFloat
    }

    private func metrics(maxWidth: CGFloat) -> LayoutMetrics {
        let available = maxWidth - horizontalPadding * 2

        if isGrid {
            let columns = gridColumns
            let gapTotal = itemGap * CGFloat(columns - 1)
            let fitted = floor((available - gapTotal) / CGFloat(columns))
            let cell = min(max(64, fitted), maxGridCellWidth)
            let gridWidth = cell * CGFloat(columns) + gapTotal + horizontalPadding * 2
            let rowHeight = gridItemHeight
            let rows = items.isEmpty ? 0 : (items.count + columns - 1) / columns
            let itemsHeight = rows > 0
                ? CGFloat(rows) * rowHeight + CGFloat(rows - 1) * itemGap
                : 0
            let height = topPadding + hintHeight + (rows > 0 ? hintGap + itemsHeight : 0) + bottomPadding
            return LayoutMetrics(itemWidths: [CGFloat](repeating: cell, count: columns),
                                 chosen: items.count,
                                 totalWidth: min(maxWidth, max(200, gridWidth)),
                                 height: height,
                                 columns: columns,
                                 isGrid: true,
                                 cellWidth: cell,
                                 rows: rows,
                                 rowHeight: rowHeight)
        }

        var widths: [CGFloat] = []
        widths.reserveCapacity(items.count)
        for item in items { widths.append(itemWidth(for: item.candidate)) }

        var used: CGFloat = 0
        var chosen = 0
        for (i, w) in widths.enumerated() {
            let need = used + (i == 0 ? 0 : itemGap) + w
            if i > 0 && need > available { break }
            chosen = i + 1
            used = need
        }
        let width = max(200, used + horizontalPadding * 2)
        let hasItems = chosen > 0
        let height = topPadding + hintHeight + (hasItems ? hintGap + itemHeight : 0) + bottomPadding
        return LayoutMetrics(itemWidths: widths,
                             chosen: chosen,
                             totalWidth: width,
                             height: height,
                             columns: max(1, chosen),
                             isGrid: false,
                             cellWidth: 0,
                             rows: hasItems ? 1 : 0,
                             rowHeight: itemHeight)
    }

    private func computeSize(maxWidth: CGFloat) -> NSSize {
        let m = metrics(maxWidth: maxWidth)
        return NSSize(width: min(maxWidth, m.totalWidth), height: m.height)
    }

    private func computeVisibleItems(size: NSSize) {
        visibleItems = []
        guard !items.isEmpty else { return }
        let m = metrics(maxWidth: size.width)
        let rowY = topPadding + hintHeight + hintGap

        if m.isGrid {
            for slot in 0..<items.count {
                let item = items[slot]
                let row = slot / m.columns
                let col = slot % m.columns
                let rect = NSRect(
                    x: horizontalPadding + CGFloat(col) * (m.cellWidth + itemGap),
                    y: rowY + CGFloat(row) * (m.rowHeight + itemGap),
                    width: m.cellWidth,
                    height: m.rowHeight
                )
                visibleItems.append((index: item.index, slot: slot, number: col + 1,
                                     text: item.candidate.text, hint: remainderHint(for: item.candidate),
                                     rect: rect))
            }
            return
        }

        var x = horizontalPadding
        for slot in 0..<m.chosen {
            let w = m.itemWidths[slot]
            let item = items[slot]
            let rect = NSRect(x: x, y: rowY, width: w, height: itemHeight)
            visibleItems.append((index: item.index, slot: slot, number: slot + 1,
                                 text: item.candidate.text, hint: remainderHint(for: item.candidate), rect: rect))
            x += w + itemGap
        }
    }

    // MARK: - 绘制

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let size = bounds.size
        computeVisibleItems(size: size)

        // 拼音提示行
        if !rawPinyin.isEmpty {
            let hint = rawPinyin + "▏"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: hintFont,
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
            (hint as NSString).draw(at: NSPoint(x: horizontalPadding, y: topPadding), withAttributes: attrs)
        }

        // 页码（展开为网格时显示网格页，并提示 ↑/Esc 可收起）
        if pageCount > 1 || isGrid {
            let pageText: String
            if isGrid {
                pageText = pageCount > 1 ? "\(page + 1)/\(pageCount) · ↑/Esc 收起" : "↑/Esc 收起"
            } else {
                pageText = "\(page + 1)/\(pageCount)"
            }
            let attrs: [NSAttributedString.Key: Any] = [
                .font: pageFont,
                .foregroundColor: NSColor.tertiaryLabelColor,
            ]
            let w = textWidth(pageText, font: pageFont)
            (pageText as NSString).draw(at: NSPoint(x: size.width - horizontalPadding - w, y: topPadding + 1),
                                       withAttributes: attrs)
        }

        // 网格模式：给当前高亮所在整行铺一层极浅的灰色，避免上下移动时看串行
        if isGrid, let selectedEntry = visibleItems.first(where: { $0.index == selectedIndex }) {
            let rowRect = NSRect(
                x: horizontalPadding - 4,
                y: selectedEntry.rect.minY - 2,
                width: size.width - (horizontalPadding - 4) * 2,
                height: selectedEntry.rect.height + 4
            )
            let rowPath = NSBezierPath(roundedRect: rowRect, xRadius: 8, yRadius: 8)
            NSColor.labelColor.withAlphaComponent(0.08).setFill()
            rowPath.fill()
        }

        // 候选
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        for entry in visibleItems {
            let isSelected = entry.index == selectedIndex
            let rect = entry.rect

            if isSelected {
                let path = NSBezierPath(roundedRect: rect, xRadius: isGrid ? 8 : 9, yRadius: isGrid ? 8 : 9)
                NSColor.controlAccentColor.setFill()
                path.fill()
            }

            // 序号（网格模式下是该列对应的数字键 1–9）：未选中用强调色加粗，选中用纯白
            let numberText = "\(entry.number)"
            let numberColor: NSColor = isSelected ? .white : .controlAccentColor
            let numberAttrs: [NSAttributedString.Key: Any] = [.font: numberFont, .foregroundColor: numberColor]
            let numSize = (numberText as NSString).size(withAttributes: numberAttrs)
            let numY = rect.midY - numSize.height / 2
            (numberText as NSString).draw(at: NSPoint(x: rect.minX + itemInnerPadding, y: numY),
                                         withAttributes: numberAttrs)

            // 候选文本
            let font = isGrid
                ? (isSelected ? gridSelectedItemFont : gridItemFont)
                : (isSelected ? selectedItemFont : itemFont)
            let textColor: NSColor = isSelected ? .white : .labelColor
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: textColor,
                .paragraphStyle: paragraph,
            ]
            let textArea = NSRect(
                x: rect.minX + itemInnerPadding + numberWidth + numberGap,
                y: rect.minY,
                width: rect.width - itemInnerPadding * 2 - numberWidth - numberGap,
                height: rect.height
            )

            // 分段候选：右侧浅色小字提示剩余拼音，为它预留空间后再绘制正文。
            // 网格模式下列宽固定，剩余拼音较长时按列宽截断（尾部省略号），绝不溢出到相邻列。
            var textDrawWidth = textArea.width
            var hintDraw: (text: String, attrs: [NSAttributedString.Key: Any], size: CGSize)?
            if let hint = entry.hint, !hint.isEmpty {
                let hintAttrs: [NSAttributedString.Key: Any] = [
                    .font: remainderFont,
                    .foregroundColor: isSelected
                        ? NSColor.white.withAlphaComponent(0.75)
                        : NSColor.secondaryLabelColor,
                ]
                let hintSize = (hint as NSString).size(withAttributes: hintAttrs)
                if isGrid {
                    // 给候选正文至少留 ~1.5 个字的宽度，余下空间给提示（放不下就整体省略）
                    let textMin: CGFloat = 26
                    let hintMax = textArea.width - textMin - 4
                    if hintMax >= 16 {
                        let shownWidth = min(ceil(hintSize.width), hintMax)
                        let hintParagraph = NSMutableParagraphStyle()
                        hintParagraph.lineBreakMode = .byTruncatingTail
                        var attrs = hintAttrs
                        attrs[.paragraphStyle] = hintParagraph
                        textDrawWidth = max(textMin, textArea.width - shownWidth - 4)
                        hintDraw = (hint, attrs, CGSize(width: shownWidth, height: hintSize.height))
                    } else {
                        hintDraw = nil
                        textDrawWidth = textArea.width
                    }
                } else {
                    textDrawWidth = max(8, textArea.width - hintSize.width - 4)
                    hintDraw = (hint, hintAttrs, hintSize)
                }
            }

            let textH = ceil(font.ascender - font.descender + font.leading)
            let textRect = NSRect(
                x: textArea.minX,
                y: rect.midY - textH / 2,
                width: textDrawWidth,
                height: textH + 1
            )
            (entry.text as NSString).draw(in: textRect, withAttributes: attrs)

            if let hintDraw {
                let drawnWidth = min(ceil(textWidth(entry.text, font: font)), textDrawWidth, maxItemTextWidth)
                let hintRect = NSRect(
                    x: textArea.minX + drawnWidth + 4,
                    y: rect.midY - hintDraw.size.height / 2,
                    width: max(1, hintDraw.size.width),
                    height: hintDraw.size.height + 1
                )
                (hintDraw.text as NSString).draw(in: hintRect, withAttributes: hintDraw.attrs)
            }
        }
    }

    // MARK: - 鼠标

    public override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        for entry in visibleItems where entry.rect.contains(point) {
            onClick?(entry.index)
            return
        }
    }
}
