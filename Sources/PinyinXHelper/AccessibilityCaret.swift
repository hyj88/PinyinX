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
}
