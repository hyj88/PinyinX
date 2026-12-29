import AppKit

// PinyinX 辅助输入：不注册为系统输入法，通过辅助功能权限做全局按键拦截与文本注入。
// 以“菜单栏小工具”的形态运行（不显示 Dock 图标）。
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = HelperAppDelegate()
app.delegate = delegate
app.run()
