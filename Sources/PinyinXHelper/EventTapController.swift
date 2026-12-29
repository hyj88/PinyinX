import AppKit
import CoreGraphics

/// 全局按键拦截：用 CGEventTap 在会话层监听 keyDown / keyUp / flagsChanged。
/// - 只有辅助功能已授权时才能创建成功；
/// - 双击 Shift（按下到抬起 ≤ 0.45s，且中间没有其他按键）触发 onDoubleShift；
/// - 被消费的按键，其对应的 keyUp 也会一并吞掉，避免应用收到“无头”抬起事件。
final class EventTapController {
    /// 返回 true 表示消费该按键（不再传给前台应用）。
    var onKeyDown: ((NSEvent) -> Bool)?
    var onDoubleShift: (() -> Void)?
    /// tap 被系统超时禁用后回调（用于清理组合态）。
    var onTapDisabled: (() -> Void)?

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var swallowedKeyCodes = Set<CGKeyCode>()

    private var shiftIsDown = false
    private var shiftDownAt: CFTimeInterval = 0
    private var shiftTapCandidate = false
    private var lastShiftTapAt: CFTimeInterval = 0
    private let shiftTapMaxDuration: CFTimeInterval = 0.35
    private let doubleShiftInterval: CFTimeInterval = 0.45

    var isRunning: Bool {
        guard let tap else { return false }
        return CGEvent.tapIsEnabled(tap: tap)
    }

    /// 启动或重新启用事件拦截；返回当前是否可用。
    @discardableResult
    func ensureRunning() -> Bool {
        if let tap {
            if !CGEvent.tapIsEnabled(tap: tap) {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return CGEvent.tapIsEnabled(tap: tap)
        }
        return start()
    }

    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                          place: .headInsertEventTap,
                                          options: .defaultTap,
                                          eventsOfInterest: mask,
                                          callback: pinyinxEventTapCallback,
                                          userInfo: refcon) else {
            return false
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.runLoopSource = source
        return true
    }

    func stop() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        tap = nil
        runLoopSource = nil
        resetState()
    }

    func resetState() {
        swallowedKeyCodes.removeAll()
        shiftIsDown = false
        shiftTapCandidate = false
        lastShiftTapAt = 0
    }

    fileprivate func process(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)

        // 自己注入的文字事件直接放行，避免回环
        if event.getIntegerValueField(.eventSourceUserData) == TextInjector.magic {
            return pass
        }

        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            resetState()
            onTapDisabled?()
            return pass

        case .keyDown:
            shiftTapCandidate = false
            lastShiftTapAt = 0
            if let nsEvent = NSEvent(cgEvent: event), onKeyDown?(nsEvent) == true {
                swallowedKeyCodes.insert(CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode)))
                return nil
            }
            return pass

        case .keyUp:
            let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
            if swallowedKeyCodes.remove(keyCode) != nil {
                return nil
            }
            return pass

        case .flagsChanged:
            let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
            let isShiftKey = keyCode == 56 || keyCode == 60
            guard isShiftKey else {
                // 其他修饰键变化时，取消“单独按 Shift”和双击判定
                shiftTapCandidate = false
                lastShiftTapAt = 0
                return pass
            }
            let down = event.flags.contains(.maskShift)
            simulateShiftTransition(down: down, at: CACurrentMediaTime())
            return pass

        default:
            return pass
        }
    }

    /// 处理一次 Shift 按下/抬起转换（供真实事件回调与自检共用）。
    func simulateShiftTransition(down: Bool, at now: CFTimeInterval) {
        if down && !shiftIsDown {
            shiftIsDown = true
            shiftDownAt = now
            shiftTapCandidate = true
        } else if !down && shiftIsDown {
            shiftIsDown = false
            let held = now - shiftDownAt
            let isTap = shiftTapCandidate && held <= shiftTapMaxDuration
            shiftTapCandidate = false
            if isTap {
                if lastShiftTapAt > 0 && (now - lastShiftTapAt) <= doubleShiftInterval {
                    lastShiftTapAt = 0
                    onDoubleShift?()
                } else {
                    lastShiftTapAt = now
                }
            } else {
                lastShiftTapAt = 0
            }
        }
    }
}

private func pinyinxEventTapCallback(proxy: CGEventTapProxy,
                                     type: CGEventType,
                                     event: CGEvent,
                                     userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let controller = Unmanaged<EventTapController>.fromOpaque(userInfo).takeUnretainedValue()
    return controller.process(type: type, event: event)
}
