import AppKit
import Carbon

// 自注册入口：安装脚本在拷贝完 bundle 后调用
// `PinyinX.app/Contents/MacOS/PinyinX --register-input-source`，
// 等价于系统安装器里的 --register-input-source 步骤。
if CommandLine.arguments.contains("--register-input-source") {
    let url = Bundle.main.bundleURL as CFURL
    let status = TISRegisterInputSource(url)
    FileHandle.standardError.write(
        "TISRegisterInputSource status=\(status) bundle=\(Bundle.main.bundlePath)\n".data(using: .utf8)!
    )
    exit(status == 0 ? 0 : 1)
}

// 输入法进程入口：启动 NSApplication 并交给 AppDelegate 拉起 IMKServer。
// 不使用 NSApplicationMain，因为本工程没有 nib；delegate 由全局变量强持有。
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.prohibited)
app.run()
