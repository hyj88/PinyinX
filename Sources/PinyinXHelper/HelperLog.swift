import Foundation

/// 简易文件日志：写到 ~/Library/Application Support/PinyinX/helper.log，同时输出到系统日志。
/// 注意：日志里绝不记录用户输入的具体内容，只记录生命周期与状态。
func hlog(_ message: String) {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss.SSS"
    let line = "[\(formatter.string(from: Date()))] \(message)\n"

    let dir = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Application Support/PinyinX", isDirectory: true)
    let file = dir.appendingPathComponent("helper.log")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    if let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
       let size = attrs[.size] as? Int, size > 512 * 1024 {
        try? FileManager.default.removeItem(at: file)
    }
    if let handle = try? FileHandle(forWritingTo: file) {
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        _ = try? handle.write(contentsOf: Data(line.utf8))
    } else {
        try? Data(line.utf8).write(to: file)
    }
    NSLog("[PinyinXHelper] %@", message)
}
