import AppKit
import ApplicationServices

/// 通过辅助功能 API 读取焦点元素中光标（选区）的屏幕矩形，供候选窗跟随定位。
enum AccessibilityCaret {
    static func screenRect() -> NSRect? {
        guard AXIsProcessTrusted() else { return nil }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.15)

        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef else { return nil }
        let element = focusedRef as! AXUIElement

        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rangeRef else { return nil }

        var boundsRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString, rangeRef, &boundsRef) == .success,
              let boundsRef else { return nil }

        var cgRect = CGRect.zero
        guard AXValueGetValue(boundsRef as! AXValue, .cgRect, &cgRect) else { return nil }
        guard cgRect.origin.x.isFinite, cgRect.origin.y.isFinite,
              cgRect.height.isFinite, cgRect.height > 0, cgRect.height < 400,
              cgRect.width.isFinite, abs(cgRect.width) < 4000 else { return nil }

        // AX 坐标原点在主屏左上角，AppKit 原点在主屏左下角
        guard let primary = NSScreen.screens.first else { return nil }
        let flippedY = primary.frame.height - cgRect.maxY
        return NSRect(x: cgRect.minX, y: flippedY, width: max(cgRect.width, 2), height: cgRect.height)
    }

    /// 光标前文环境，用于判断标点该出全角还是半角。
    enum CaretContext {
        /// 拿到了光标前一个字符
        case previous(Character)
        /// AX 正常工作，但光标已在整个文本最前面（前面没有字符）
        case atStart
        /// 当前应用不支持 AX 文本读取、没有焦点元素，或未授权
        case unavailable
    }

    /// 读取焦点元素中光标前一个字符。只在按标点时调用，避免影响普通输入延迟。
    static func contextBeforeCaret() -> CaretContext {
        guard AXIsProcessTrusted() else { return .unavailable }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.05)

        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef else { return .unavailable }
        let element = focusedRef as! AXUIElement

        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rangeRef else { return .unavailable }
        var range = CFRange()
        guard AXValueGetValue(rangeRef as! AXValue, .cfRange, &range) else { return .unavailable }
        guard range.location > 0 else { return .atStart }

        var prevRange = CFRange(location: range.location - 1, length: 1)
        guard let axRange = AXValueCreate(.cfRange, &prevRange) else { return .unavailable }
        var textRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString, axRange, &textRef) == .success,
              let text = textRef as? String else { return .unavailable }
        // 前一个 UTF-16 单元若是 emoji 高代理项，取不到完整字符，按“未知”处理
        guard text.count == 1, let ch = text.first else { return .unavailable }
        return .previous(ch)
    }
}
