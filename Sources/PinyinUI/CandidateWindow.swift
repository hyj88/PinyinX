import AppKit
import PinyinEngine

/// 候选窗容器：无边框、非激活浮动面板 + 毛玻璃背景 + 圆角。
/// 面板永远不会成为 key window，输入焦点始终留在宿主窗口。
public final class CandidatePanel: NSPanel {
    public var onSelect: ((Int) -> Void)?

    private let effectView = NSVisualEffectView()
    private let barView = CandidateBarView()

    public init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 240, height: 60),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered,
                   defer: true)
        isFloatingPanel = true
        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        effectView.material = .popover
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 14
        effectView.layer?.masksToBounds = true
        effectView.layer?.borderWidth = 0.5
        effectView.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.5).cgColor
        effectView.autoresizingMask = [.width, .height]

        barView.onClick = { [weak self] index in self?.onSelect?(index) }
        effectView.addSubview(barView)
        contentView = effectView
    }

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }

    /// 在 anchor（屏幕坐标系的光标矩形）下方展示候选；放不下时显示在上方。
    public func show(items: [(index: Int, candidate: Candidate)],
                     selectedIndex: Int,
                     rawPinyin: String,
                     page: Int,
                     pageCount: Int,
                     expanded: Bool = false,
                     gridColumns: Int = 9,
                     anchor: NSRect) {
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchor) }) ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        let visible = screen.visibleFrame
        let maxWidth = CandidateBarView.maxWidth(for: anchor)
        let size = barView.configure(items: items,
                                     selectedIndex: selectedIndex,
                                     rawPinyin: rawPinyin,
                                     page: page,
                                     pageCount: pageCount,
                                     expanded: expanded,
                                     gridColumns: gridColumns,
                                     maxWidth: maxWidth)

        var x = anchor.minX - 6
        x = min(max(visible.minX + 8, x), visible.maxX - size.width - 8)
        var y = anchor.minY - 8 - size.height
        if y < visible.minY + 8 {
            y = anchor.maxY + 8
            if y + size.height > visible.maxY - 8 {
                y = max(visible.minY + 8, visible.maxY - 8 - size.height)
            }
        }

        let newFrame = NSRect(x: x, y: y, width: size.width, height: size.height)
        setFrame(newFrame, display: true)
        effectView.frame = NSRect(origin: .zero, size: size)
        barView.frame = NSRect(origin: .zero, size: size)

        if !isVisible {
            orderFrontRegardless()
        }
        invalidateShadow()
    }

    public func hide() {
        orderOut(nil)
    }
}
