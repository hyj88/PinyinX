import Foundation
import CoreGraphics

/// 把文本以 Unicode 字符串的形式注入当前焦点应用（不经过键位映射，中文直接上屏）。
/// 单个合成事件最多携带 20 个 UTF-16 单元，长文本自动分片。
enum TextInjector {
    /// 给注入事件打标记，事件拦截回调遇到该标记直接放行，避免把自己的输出当成按键再处理。
    static let magic: Int64 = 0x5059_4E58 // "PYNX"

    static func insert(_ text: String) {
        guard !text.isEmpty else { return }
        let source = CGEventSource(stateID: .privateState)
        let units = Array(text.utf16)
        var offset = 0
        while offset < units.count {
            var end = min(offset + 20, units.count)
            // 不要把代理对（emoji 等）拆到两个事件里
            if end < units.count {
                let last = units[end - 1]
                if last >= 0xD800 && last <= 0xDBFF { end -= 1 }
            }
            if end <= offset { end = min(offset + 2, units.count) }
            var chunk = Array(units[offset..<end])
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { break }
            down.flags = []
            up.flags = []
            down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
            down.setIntegerValueField(.eventSourceUserData, value: magic)
            up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
            up.setIntegerValueField(.eventSourceUserData, value: magic)
            down.post(tap: .cgSessionEventTap)
            up.post(tap: .cgSessionEventTap)
            offset = end
        }
    }
}

/// 中文模式下常用标点转全角，避免受系统当前输入源影响。
enum Punctuation {
    static func map(_ ch: Character) -> String? {
        switch ch {
        case ",": return "，"
        case ".": return "。"
        case "?": return "？"
        case "!": return "！"
        case ":": return "："
        case ";": return "；"
        case "(": return "（"
        case ")": return "）"
        default: return nil
        }
    }

    static func fullWidth(_ text: String) -> String {
        guard text.count == 1, let ch = text.first, let mapped = map(ch) else { return text }
        return mapped
    }
}
