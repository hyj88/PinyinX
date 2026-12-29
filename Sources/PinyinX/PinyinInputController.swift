import AppKit
import InputMethodKit
import PinyinEngine
import PinyinUI

/// IMK 输入控制器：把系统按键事件交给共享的 InputComposer / InputSession，
/// 用 marked text 显示正在输入的拼音，用自绘 CandidatePanel 显示候选窗（支持 ↓ 多行网格），
/// 选词后通过 IMKTextInput 插入宿主 App。与演示 App 共用同一套引擎和 UI 层。
@objc(PinyinInputController)
final class PinyinInputController: IMKInputController {
    private var composer: InputComposer?
    private var panel: CandidatePanel?

    override init!(server: IMKServer!, delegate: Any!, client inputClient: Any!) {
        super.init(server: server, delegate: delegate, client: inputClient)
        PinyinEngineService.shared.startLoadingIfNeeded()
        composer = PinyinEngineService.shared.makeComposer()
    }

    private func ensurePanel() -> CandidatePanel {
        if let panel { return panel }
        let p = CandidatePanel()
        p.onSelect = { [weak self] index in self?.handlePanelClick(index) }
        panel = p
        return p
    }

    private func ensureComposer() -> InputComposer? {
        if let composer { return composer }
        composer = PinyinEngineService.shared.makeComposer()
        return composer
    }

    // MARK: - 按键处理

    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let event, event.type == .keyDown else { return false }
        // 带 Command / Control / Option 的组合键一律交还系统（复制、粘贴等）
        let actionModifiers = event.modifierFlags.intersection([.command, .control, .option])
        guard actionModifiers.isEmpty else { return false }
        guard let client = sender as? IMKTextInput else { return false }
        guard let composer = ensureComposer() else {
            PinyinEngineService.shared.startLoadingIfNeeded()
            return false
        }

        switch composer.handle(event: event) {
        case .ignored:
            return false

        case .handled:
            syncMarkedText(client, composer: composer)
            refreshPanel(client, composer: composer)
            return true

        case .commit(let text):
            client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            clearMarkedText(client)
            hidePanel()
            return true

        case .commitContinue(let text):
            client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            syncMarkedText(client, composer: composer)
            refreshPanel(client, composer: composer)
            return true

        case .commitThenPassthrough(let text):
            client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            if composer.session.isEmpty {
                clearMarkedText(client)
                hidePanel()
            } else {
                syncMarkedText(client, composer: composer)
                refreshPanel(client, composer: composer)
            }
            // 返回 false：让当前标点等按键继续交给宿主 App 正常输入
            return false
        }
    }

    // MARK: - 外部状态回调

    override func composedString(_ sender: Any!) -> Any! {
        composer?.raw ?? ""
    }

    /// 用户点击别处 / 宿主请求结束组合：丢弃未上屏的拼音。
    override func commitComposition(_ sender: Any!) {
        guard let composer, !composer.session.isEmpty else {
            super.commitComposition(sender)
            return
        }
        composer.session.cancel()
        hidePanel()
        if let client = self.client() {
            clearMarkedText(client)
        }
    }

    override func deactivateServer(_ sender: Any!) {
        composer?.session.cancel()
        hidePanel()
        if let client = sender as? IMKTextInput {
            clearMarkedText(client)
        } else if let client = self.client() {
            clearMarkedText(client)
        }
        super.deactivateServer(sender)
    }

    override func hidePalettes() {
        hidePanel()
    }

    // MARK: - 候选窗

    private func refreshPanel(_ client: IMKTextInput, composer: InputComposer) {
        let session = composer.session
        guard !session.isEmpty else {
            hidePanel()
            return
        }
        let anchor = caretAnchor(client: client)
        // 展开多行网格时按候选文字长度自适应列数（与演示 App 相同逻辑）
        if session.isExpanded {
            let columns = CandidateBarView.preferredGridColumns(
                for: session.candidates,
                maxWidth: CandidateBarView.maxWidth(for: anchor)
            )
            session.setGridColumns(columns)
        }
        ensurePanel().show(items: session.pageItems,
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
        guard let composer, let client = self.client() else { return }
        if let text = composer.session.commit(globalIndex: index) {
            client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        if composer.session.isEmpty {
            clearMarkedText(client)
            hidePanel()
        } else {
            syncMarkedText(client, composer: composer)
            refreshPanel(client, composer: composer)
        }
    }

    // MARK: - 文本与光标

    private func syncMarkedText(_ client: IMKTextInput, composer: InputComposer) {
        let raw = composer.session.raw
        if raw.isEmpty {
            clearMarkedText(client)
            return
        }
        client.setMarkedText(
            raw,
            selectionRange: NSRange(location: raw.utf16.count, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
    }

    private func clearMarkedText(_ client: IMKTextInput) {
        client.setMarkedText(
            "",
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
    }

    /// 通过 IMKTextInput 查询光标所在行矩形（屏幕坐标），作为候选窗锚点。
    private func caretAnchor(client: IMKTextInput) -> NSRect {
        var lineRect = NSRect.zero
        let sel = client.selectedRange()
        let index: Int
        if sel.location != NSNotFound && sel.location != NSIntegerMax && sel.location >= 0 {
            index = sel.location
        } else {
            index = 0
        }
        _ = client.attributes(forCharacterIndex: index, lineHeightRectangle: &lineRect)
        if lineRect.origin.x.isFinite, lineRect.origin.y.isFinite,
           lineRect.height > 0, lineRect.height < 400,
           lineRect.width >= 0, lineRect.width < 400 {
            return lineRect
        }
        // 兜底：部分 App 不支持 TSMDocumentAccess，用鼠标位置近似
        let mouse = NSEvent.mouseLocation
        return NSRect(x: mouse.x, y: mouse.y - 22, width: 2, height: 22)
    }
}
