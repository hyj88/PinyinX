import AppKit
import Foundation

// 命令行检查更新：PinyinXHelper --check-update（供装好后的 App 包内可执行文件直接调用）
if CommandLine.arguments.contains("--check-update") {
    let current = UpdateChecker.currentVersion
    print("当前版本：\(current)")
    let semaphore = DispatchSemaphore(value: 0)
    var exitCode: Int32 = 0
    // --source api|atom|auto：指定检查更新的来源（默认 auto：API 优先，失败自动退回 atom）
    var source = "auto"
    if let idx = CommandLine.arguments.firstIndex(of: "--source"), idx + 1 < CommandLine.arguments.count {
        source = CommandLine.arguments[idx + 1].lowercased()
    }
    Task {
        do {
            let release: UpdateChecker.ReleaseInfo
            switch source {
            case "api":
                release = try await UpdateChecker.fetchLatestViaAPI()
            case "atom":
                release = try await UpdateChecker.fetchLatestViaAtom()
            default:
                release = try await UpdateChecker.fetchLatest()
            }
            print("来源：\(source)")
            print("最新版本：\(release.version)（tag \(release.tag)）")
            if let pkg = release.pkgURL {
                var size = ""
                if let bytes = release.pkgSize { size = "，\(UpdateChecker.formatBytes(bytes))" }
                print("安装包：\(pkg.absoluteString)\(size)")
            } else {
                print("安装包：该 Release 未上传 .pkg 附件")
            }
            print("发布页：\(release.htmlURL.absoluteString)")
            if UpdateChecker.isNewer(release.version, than: current) {
                print("结果：有更新 \(current) → \(release.version)")
            } else {
                print("结果：已是最新")
            }
            // 附带 --download-update 时顺便把安装包下载到更新缓存目录并校验大小（方便命令行验证下载链路）
            if CommandLine.arguments.contains("--download-update"), let pkg = release.pkgURL {
                let name = UpdateChecker.safeFileName(release.pkgName, fallback: "PinyinX-\(release.version).pkg")
                let dest = UpdateChecker.updatesDirectory.appendingPathComponent(name)
                let handle = UpdateChecker.DownloadHandle()
                var lastPrint: Int64 = 0
                let fileURL = try await UpdateChecker.download(pkg, to: dest, expectedSize: release.pkgSize, handle: handle) { written, total in
                    // 每变化 20% 打一行进度（CLI 日志不要太吵）
                    let pct = total > 0 ? written * 100 / total : 0
                    if pct >= lastPrint + 20 || written == total {
                        lastPrint = pct
                        let totalText = total > 0 ? UpdateChecker.formatBytes(total) : "大小未知"
                        print("下载中 \(pct)%（\(UpdateChecker.formatBytes(written)) / \(totalText)）")
                    }
                }
                let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                print("已下载：\(fileURL.path)（\(UpdateChecker.formatBytes(size))）")
                if let expected = release.pkgSize, expected != size {
                    print("大小不一致：Release 里是 \(expected) 字节，实际 \(size) 字节")
                    exitCode = 1
                }
            }
        } catch {
            print("检查失败：\(error.localizedDescription)")
            exitCode = 1
        }
        semaphore.signal()
    }
    semaphore.wait()
    exit(exitCode)
}

// PinyinX 辅助输入：不注册为系统输入法，通过辅助功能权限做全局按键拦截与文本注入。
// 以“菜单栏小工具”的形态运行（不显示 Dock 图标）。
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = HelperAppDelegate()
app.delegate = delegate
app.run()
