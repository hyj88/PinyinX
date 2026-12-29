import AppKit
import PinyinEngine

/// 按键处理结果：演示 App 与 IMK 控制器共用的协议语义。
public enum InputEventResult {
    /// 不消费，原样交给上层/系统
    case ignored
    /// 已消费，会话状态已更新（需要刷新候选窗）
    case handled
    /// 已消费并提交文本（上屏后隐藏候选窗）
    case commit(String)
    /// 已消费并上屏了分段文本，但剩余拼音仍在组合中（候选窗继续显示）
    case commitContinue(String)
    /// 先提交文本，再把当前按键交给上层继续处理（标点等场景）
    case commitThenPassthrough(String)
}

/// 输入会话与键盘事件之间的中间层：把 NSEvent 翻译成 InputSession 操作。
public final class InputComposer {
    public let session: InputSession

    public init(session: InputSession) {
        self.session = session
    }

    public var raw: String { session.raw }
    public var isComposing: Bool { !session.isEmpty }

    public func handle(event: NSEvent) -> InputEventResult {
        guard event.type == .keyDown else { return .ignored }
        // Command / Control / Option 组合键一律交还系统（复制粘贴、快捷键等）
        let actionModifiers = event.modifierFlags.intersection([.command, .control, .option])
        guard actionModifiers.isEmpty else { return .ignored }

        let chars = event.charactersIgnoringModifiers ?? ""
        let literal = event.characters ?? chars
        let hasShift = event.modifierFlags.contains(.shift)

        // 0. 大写字母（Shift + 字母，或 Caps Lock 打开）：按字面量直接输出，不进入拼音缓冲。
        //    Caps Lock 时 characters 为大写、charactersIgnoringModifiers 为小写，也走这里。
        if literal.count == 1, let ch = literal.first, ch.isASCII, ch.isLetter, ch.isUppercase {
            guard !session.isEmpty else { return .commit(literal) }
            if let committed = session.commitToFinish(), !committed.isEmpty {
                return .commitThenPassthrough(committed)
            }
            return .commit(literal)
        }

        // 1. 字母：进入拼音缓冲
        if chars.count == 1, let ch = chars.first, ch.isASCII, ch.isLetter {
            session.handleLetter(ch)
            return .handled
        }

        let composing = !session.isEmpty

        // 2. 数字键：组合状态下选择当前页第 n 个候选（用 literal 避免吞掉 Shift+1=! 等符号）
        if composing, !hasShift, literal.count == 1, let ch = literal.first, let digit = ch.wholeNumberValue, (1...9).contains(digit) {
            if let text = session.commit(pageSlot: digit - 1) {
                return session.isEmpty ? .commit(text) : .commitContinue(text)
            }
            return .handled // 当前页没有这个槽位，组合状态下吞掉数字键
        }

        // 3. 翻页键：- 上一页，= 下一页（用 literal 避免吞掉 Shift+-=_ 与 Shift+=+）
        if composing, literal == "-" {
            session.previousPage()
            return .handled
        }
        if composing, literal == "=" {
            session.nextPage()
            return .handled
        }

        // 拼音分词符：很多输入法用 ' 分隔音节（如 yu'shu），这里吞掉不产生动作（不拦截 Shift+'="）
        if composing, literal == "'" {
            return .handled
        }

        // 4. 控制键
        switch event.keyCode {
        case 51, 117: // Delete / Forward Delete
            return session.handleBackspace() ? .handled : .ignored

        case 49: // Space：上屏当前高亮候选
            if composing, let text = session.commitSelected() {
                return session.isEmpty ? .commit(text) : .commitContinue(text)
            }
            return .ignored

        case 36, 76: // Return / Keypad Enter：上屏原始拼音
            if let text = session.commitRaw() { return .commit(text) }
            return .ignored

        case 53: // Esc：展开状态先收起，再按一次取消输入
            return session.handleEscape() ? .handled : .ignored

        case 123: // ← 移动高亮
            if composing { session.moveSelection(by: -1); return .handled }
            return .ignored

        case 124: // → 移动高亮
            if composing { session.moveSelection(by: 1); return .handled }
            return .ignored

        case 125: // ↓ 展开多行候选 / 网格内下移一行
            if composing { _ = session.moveDown(); return .handled }
            return .ignored

        case 126: // ↑ 网格内上移一行 / 第一行时收起
            if composing { _ = session.moveUp(); return .handled }
            return .ignored

        default:
            break
        }

        // 5. 其他可打印字符（标点等，含 Shift+1=!、Shift+9=(、Shift+0=) 等）：先完整结束当前组合，再透传该字符
        if composing, literal.count == 1, let ch = literal.first, !ch.isLetter, !ch.isNumber, !ch.isWhitespace {
            if let text = session.commitToFinish() { return .commitThenPassthrough(text) }
        }

        return .ignored
    }
}
