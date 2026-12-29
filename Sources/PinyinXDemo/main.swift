import AppKit

// 演示 App 入口：普通前台应用，不需要系统输入源登记。
// 词典加载完成后由本地按键监听接管字母输入流程。
let app = NSApplication.shared
let delegate = DemoAppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
