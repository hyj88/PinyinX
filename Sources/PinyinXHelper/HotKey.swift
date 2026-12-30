import AppKit

/// 全局快捷键匹配。
/// 中 / 英切换用 ⌥Space（Option + Space）。
/// 不用 Ctrl+Space：那条被系统「选择上一个输入源」占用，同一按会顺带把系统输入源切到简体拼音，
/// 英文直通模式下就会打出中文；⌥Space 在系统和常用 App 里都没有绑定。
enum HotKey {
    static let toggleKeyCode: UInt16 = 49 // Space

    static func isModeToggle(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        guard keyCode == toggleKeyCode else { return false }
        let mods = flags.intersection([.control, .option, .command, .shift])
        return mods == [.option]
    }
}
