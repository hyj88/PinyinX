import AppKit
import InputMethodKit
import PinyinEngine

/// 输入法进程级代理：只负责创建并且一直持有 IMKServer。
/// controller 类由 Info.plist 中的 InputMethodServerControllerClass 指定。
@objc(PinyinXAppDelegate)
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var server: IMKServer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 启动即后台加载词典，切换到本输入法时通常已就绪
        PinyinEngineService.shared.startLoadingIfNeeded()

        let info = Bundle.main.infoDictionary
        let connectionName = info?["InputMethodConnectionName"] as? String ?? "PinyinX_1_Connection"
        let bundleID = Bundle.main.bundleIdentifier ?? "com.pinyinx.inputmethod"

        server = IMKServer(name: connectionName, bundleIdentifier: bundleID)
        NSLog("[PinyinX] IMKServer started: connection=%@ bundle=%@", connectionName, bundleID)
    }
}
